import ClearpathCore
import SwiftUI

/// The approved partner copy, `clearpath/partner-copy.json`, shared with the partner service.
struct PartnerCopy {
    enum Key: String, CaseIterable {
        case primary, backup, recommendation, send, replace, refresh, empty, pending, expired, accepted, email
        case failure, invalidEmail, conflict, changeEmail, requestChange, changeRule, changePending, changeDenied
        case requestRemoval, removalConfirm, removalDetail, removalPending, removalDenied
        case partners, soloWarning, soloAcknowledge, finish, complete
        case inviteAction, resendAction, replaceAction, changeAction, removeAction, finishPartners
        case service, pairingIntro, pairingCode, connect, pairingInvalid, pairingRefused, pairingUnreachable
        case pairingNotSaved
        case checking, unavailableTitle, unavailableUnreachable, unavailableRefused, unavailablePairing
        case mailTitle, mailFailing, mailOff
    }

    /// Shown in place of the partner screens when the bundle has no copy.
    static let missing = "This copy of Clearpath is missing its partner text. Install Clearpath again."
    static let bundled: PartnerCopy? = Bundle.main.url(forResource: "partner-copy", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }.flatMap(PartnerCopy.init(data:))

    private let settings: [String: String]

    /// Nil unless every key the app uses is present.
    init?(data: Data) {
        struct File: Decodable { let settings: [String: String] }
        guard let file = try? JSONDecoder().decode(File.self, from: data),
              Key.allCases.allSatisfy({ file.settings[$0.rawValue] != nil }) else { return nil }
        settings = file.settings
    }

    subscript(key: Key) -> String { settings[key.rawValue]! }
    subscript(role: PartnerRole) -> String { self[role == PartnerRole.primary ? Key.primary : Key.backup] }
}

/// The app's view of the partner service. Setup and Settings → Partners share one model.
/// Partner state never feeds the shield: protection status covers browser blocking only.
@MainActor
final class PartnerModel: ObservableObject {
    enum Phase: Equatable {
        case checking
        case unpaired
        case unavailable(PartnerCopy.Key)
        case ready(PartnerStatus)
    }

    @Published private(set) var phase = Phase.checking
    @Published private(set) var busy = false
    /// A one-line result of the last action, from the approved copy. The screen shows it under the
    /// field or button it is about.
    @Published private(set) var feedback: PartnerCopy.Key?
    @Published var code = ""
    /// Runs once this Mac is paired, so the first check-in needn't wait for the hour.
    var onPaired: (() -> Void)?

    private let store: RuleStore?
    private let allowLoopbackHTTP: Bool

    /// A build for the disposable-VM check sets `CLEARPATH_LOOPBACK_PARTNER_SERVICE` so it can pair
    /// with the service on the guest's loopback. `build.sh` and CI never set it, so the app refuses HTTP.
    static let loopbackForVMCheck: Bool = {
        #if CLEARPATH_LOOPBACK_PARTNER_SERVICE
        return true
        #else
        return false
        #endif
    }()

    /// `allowLoopbackHTTP` is for tests and the VM-check build only.
    init(store: RuleStore?, allowLoopbackHTTP: Bool = false) {
        self.store = store
        self.allowLoopbackHTTP = allowLoopbackHTTP
    }

    var status: PartnerStatus? {
        if case .ready(let status) = phase { return status }
        return nil
    }

    func refresh() async {
        _ = await perform { _ in }
    }

    /// Checks the code with the service and saves it only if the service accepts it. Once a
    /// pairing exists, a new code is never sent anywhere.
    func pair() async {
        guard !busy, let store else { return }
        busy = true
        defer { busy = false }
        let allowLoopbackHTTP = allowLoopbackHTTP
        let existing = await Task.detached(priority: .userInitiated) {
            Result { try store.partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP) }
        }.value
        guard case .success(nil) = existing else {
            code = ""
            feedback = nil
            await load()
            return
        }
        let pairing: PartnerPairing
        do {
            pairing = try PartnerPairing(code: code, allowLoopbackHTTP: allowLoopbackHTTP)
        } catch {
            feedback = .pairingInvalid
            return
        }
        let status: PartnerStatus
        do {
            status = try await PartnerClient(pairing: pairing).status()
        } catch PartnerServiceError.refused {
            feedback = .pairingRefused
            return
        } catch is CancellationError {
            return
        } catch {
            feedback = .pairingUnreachable
            return
        }
        do {
            try await Task.detached(priority: .userInitiated) { try store.savePartnerPairing(pairing) }.value
            code = ""
            feedback = nil
            show(status)
            onPaired?()
        } catch {
            // Another copy of Clearpath may have paired first; otherwise say the save failed.
            await load()
            if phase == .unpaired { feedback = .pairingNotSaved } else { code = ""; feedback = nil }
        }
    }

    /// Clears the last action's result, for example when a sheet opens for a new action.
    func clearFeedback() {
        feedback = nil
    }

    /// Sends or replaces an invitation, or with `change` asks to change a partner who changes only
    /// through approval. The caller says which, from the task the user chose, so a reload in the
    /// meantime can't turn one into the other. Returns whether the service accepted it.
    @discardableResult
    func submit(_ role: PartnerRole, slot: PartnerSlot, email: String, change: Bool) async -> Bool {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return false }
        return await perform { client in
            if change {
                try await client.requestChange(role, email: address, revision: slot.revision)
            } else {
                try await client.invite(role, email: address, revision: slot.revision)
            }
        }
    }

    /// Asks to remove an accepted partner, with nobody in their place.
    @discardableResult
    func remove(_ role: PartnerRole, slot: PartnerSlot) async -> Bool {
        guard slot.locked else { return false }
        return await perform { try await $0.requestRemoval(role, revision: slot.revision) }
    }

    /// Sends an invitation again to the same address.
    @discardableResult
    func resend(_ role: PartnerRole, slot: PartnerSlot) async -> Bool {
        guard let address = slot.email else { return false }
        return await perform { try await $0.invite(role, email: address, revision: slot.revision) }
    }

    @discardableResult
    func finish(solo: Bool) async -> Bool {
        await perform { try await $0.finishSetup(solo: solo) }
    }

    /// Runs one action against the paired service, then reloads, and returns whether the service
    /// accepted it. A conflict or a refused address keeps what is shown with a note; any other
    /// failure shows the unavailable state.
    private func perform(_ action: @escaping (PartnerClient) async throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        guard case .ready = phase, let client = await client() else {
            feedback = nil
            await load()
            return false
        }
        do {
            try await action(client)
            feedback = nil
            await load()
            return true
        } catch PartnerServiceError.conflict {
            feedback = .conflict
        } catch PartnerServiceError.invalidInput {
            feedback = .invalidEmail
        } catch is CancellationError {
            // The window that asked closed; what is shown stays until the next refresh.
        } catch {
            phase = .unavailable(Self.unavailable(error))
        }
        return false
    }

    private func client() async -> PartnerClient? {
        guard let store else { return nil }
        let allowLoopbackHTTP = allowLoopbackHTTP
        let pairing = try? await Task.detached(priority: .userInitiated) {
            try store.partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP)
        }.value
        return pairing.map(PartnerClient.init(pairing:))
    }

    private func load() async {
        guard let store else {
            phase = .unavailable(.unavailablePairing)
            return
        }
        let allowLoopbackHTTP = allowLoopbackHTTP
        let pairing: PartnerPairing?
        do {
            pairing = try await Task.detached(priority: .userInitiated) {
                try store.partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP)
            }.value
        } catch {
            phase = .unavailable(.unavailablePairing)
            return
        }
        guard let pairing else {
            phase = .unpaired
            return
        }
        do {
            show(try await PartnerClient(pairing: pairing).status())
        } catch is CancellationError {
            // The window that asked closed. What is shown stays, but a first check that never
            // finished runs again, so another open window doesn't keep a spinner.
            if phase == .checking { Task { [weak self] in await self?.refresh() } }
        } catch {
            phase = .unavailable(Self.unavailable(error))
        }
    }

    private func show(_ status: PartnerStatus) {
        phase = .ready(status)
    }

    private static func unavailable(_ error: Error) -> PartnerCopy.Key {
        error as? PartnerServiceError == .refused ? .unavailableRefused : .unavailableUnreachable
    }
}


/// What one partner row offers, from the slot the service reports.
struct PartnerActions: Equatable {
    enum Sheet: String, Identifiable {
        /// A new invitation: an empty slot, or an expired one the user may redirect.
        case invite
        /// Replaces a pending invitation the user may still redirect.
        case replace
        /// Asks to change or remove a partner who can only change through approval.
        case change
        var id: String { rawValue }
        /// The service request this task makes: a partner change, or an invitation.
        var requestsChange: Bool { self == .change }
        /// Remove this partner… is part of the task only for a partner who changes through approval.
        func offersRemoval(_ slot: PartnerSlot) -> Bool { self == .change && slot.locked }
    }

    /// A task as the user opened it: the slot is kept as it was then, so the sheet acts on what it shows.
    struct Opened: Identifiable {
        let kind: Sheet
        let slot: PartnerSlot
        var id: String { kind.rawValue }
    }

    var resend = false
    var sheet: Sheet?

    init(_ slot: PartnerSlot) {
        // A pending change or removal waits for the partners; nothing else can be asked meanwhile.
        if slot.change?.outcome == .pending { return }
        switch slot.status {
        case .empty:
            sheet = .invite
        case .accepted:
            sheet = .change
        case .pending:
            resend = true
            sheet = slot.locked ? .change : .replace
        case .expired:
            resend = slot.locked
            sheet = slot.locked ? .change : .invite
        }
    }
}

/// One partner: role, address and status, with one button that opens a sheet for the task.
struct PartnerRow: View {
    @ObservedObject var model: PartnerModel
    let role: PartnerRole
    let slot: PartnerSlot
    let copy: PartnerCopy
    @State private var task: PartnerActions.Opened?
    /// Why Resend didn't go through, shown under this row.
    @State private var resendError: PartnerCopy.Key?

    var body: some View {
        let actions = PartnerActions(slot)
        VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(copy[role])
                if let address = slot.email {
                    Text(address).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Label {
                    Text(copy[statusKey]).foregroundStyle(.secondary)
                } icon: {
                    // Color goes on the symbol; the words keep the label color.
                    Image(systemName: statusSymbol).foregroundStyle(statusColor)
                }
                if let change = slot.change {
                    Label(copy[changeKey(change)], systemImage: change.outcome == .pending ? "clock" : "xmark.circle")
                        .foregroundStyle(.secondary)
                    if let address = change.email {
                        Text(address).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if role == .backup, slot.status == .empty {
                    Text(copy[.recommendation]).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if actions.resend {
                Button(copy[.resendAction]) {
                    resendError = nil
                    Task {
                        if !(await model.resend(role, slot: slot)) {
                            resendError = model.feedback
                            model.clearFeedback()
                            // A row has nothing to close, so it shows the partners as they are now.
                            if resendError == .conflict { await model.refresh() }
                        }
                    }
                }
                .disabled(model.busy)
                .accessibilityLabel("\(copy[.resendAction]): \(copy[role])")
            }
            if let kind = actions.sheet {
                Button(copy[label(kind)]) {
                    resendError = nil
                    task = PartnerActions.Opened(kind: kind, slot: slot)
                }
                .disabled(model.busy)
                .accessibilityLabel("\(copy[label(kind)]) \(copy[role])")
            }
        }
        if let resendError { FieldError(text: copy[resendError]) }
        }
        .onChange(of: slot) { if resendError != .conflict { resendError = nil } }
        .sheet(item: $task) { task in
            PartnerSheet(model: model, role: role, slot: task.slot, kind: task.kind, copy: copy)
        }
    }

    private func label(_ kind: PartnerActions.Sheet) -> PartnerCopy.Key {
        switch kind {
        case .invite: return .inviteAction
        case .replace: return .replaceAction
        case .change: return .changeAction
        }
    }

    private var statusColor: Color {
        switch slot.status {
        case .accepted: return .green
        case .expired: return .orange
        case .empty, .pending: return .secondary
        }
    }

    private var statusSymbol: String {
        switch slot.status {
        case .accepted: return "checkmark.circle"
        case .empty: return "person.crop.circle.badge.plus"
        case .pending, .expired: return "envelope"
        }
    }

    private func changeKey(_ change: PartnerSlot.Change) -> PartnerCopy.Key {
        switch (change.remove, change.outcome) {
        case (false, .pending): return .changePending
        case (false, .denied): return .changeDenied
        case (true, .pending): return .removalPending
        case (true, .denied): return .removalDenied
        }
    }

    private var statusKey: PartnerCopy.Key {
        switch slot.status {
        case .empty: return .empty
        case .pending: return .pending
        case .expired: return .expired
        case .accepted: return .accepted
        }
    }
}

/// One partner task: its field, the error under it, Cancel and the action.
private struct PartnerSheet: View {
    @ObservedObject var model: PartnerModel
    let role: PartnerRole
    let slot: PartnerSlot
    let kind: PartnerActions.Sheet
    let copy: PartnerCopy
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var confirmingRemoval = false
    /// This sheet's own error, so a reload or another window can't clear it or show one here.
    @State private var error: PartnerCopy.Key?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(copy[role]).font(.headline)
            if kind != .invite, let address = slot.email {
                Text(address).foregroundStyle(.secondary).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField(copy[kind == .change ? .changeEmail : .email], text: $email)
                    .textContentType(.emailAddress)
                    .focused($focused)
                    .onSubmit(submit)
                if let error {
                    FieldError(text: copy[error])
                }
            }
            if kind == .change {
                Text(copy[.changeRule]).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if kind.offersRemoval(slot) {
                    Button(copy[.removeAction]) { confirmingRemoval = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                Button(copy[action], action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .disabled(model.busy)
        .onAppear { focused = true }
        .confirmationDialog(copy[.removalConfirm], isPresented: $confirmingRemoval) {
            Button(copy[.requestRemoval], role: .destructive) {
                error = nil
                Task {
                    if await model.remove(role, slot: slot) { dismiss() } else { error = model.feedback }
                    model.clearFeedback()
                }
            }
        } message: {
            Text(removalMessage)
        }
    }

    private var action: PartnerCopy.Key {
        switch kind {
        case .invite: return .send
        case .replace: return .replace
        case .change: return .requestChange
        }
    }

    private func submit() {
        guard !model.busy, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        error = nil
        Task {
            if await model.submit(role, slot: slot, email: email, change: kind.requestsChange) {
                dismiss()
            } else {
                error = model.feedback
            }
            model.clearFeedback()
        }
    }

    /// A slot that changed since it was shown keeps what is shown until the sheet closes; then the
    /// partners are read again.
    private func close() {
        let stale = error == .conflict
        dismiss()
        if stale { Task { await model.refresh() } }
    }

    /// Removing the last accepted partner also repeats the solo warning.
    private var removalMessage: String {
        let others = model.status?.slots.contains { $0.key != role && $0.value.status == .accepted } ?? false
        return others ? copy[.removalDetail] : copy[.removalDetail] + " " + copy[.soloWarning]
    }
}

/// An error line under the field or button it is about.
struct FieldError: View {
    let text: String

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
        }
    }
}

/// Connects the app to the service once with a pairing code. Its error shows under the field.
private struct PairingFields: View {
    @ObservedObject var model: PartnerModel
    let copy: PartnerCopy

    var body: some View {
        Text(copy[.pairingIntro]).fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 4) {
            SecureField(copy[.pairingCode], text: $model.code)
                .onSubmit { Task { await model.pair() } }
            if let feedback = model.feedback {
                FieldError(text: copy[feedback])
            }
        }
        Button(copy[.connect]) { Task { await model.pair() } }
            .buttonStyle(.borderedProminent)
            .disabled(model.busy || model.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

/// The service can't be used. One explanation and Refresh, with no partner rows.
private struct Unavailable: View {
    @ObservedObject var model: PartnerModel
    let reason: PartnerCopy.Key
    let copy: PartnerCopy

    var body: some View {
        Label {
            Text(copy[.unavailableTitle])
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        }
        Text(copy[reason]).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Button(copy[.refresh]) { Task { await model.refresh() } }
    }
}

/// The service's email isn't going out. Shown above the partners, since they hear nothing until it is.
private struct MailWarning: View {
    let mail: PartnerMail
    let copy: PartnerCopy

    var body: some View {
        if mail != .sending {
            Label {
                Text(copy[.mailTitle])
            } icon: {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Text(copy[mail == .off ? .mailOff : .mailFailing])
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct Checking: View {
    let copy: PartnerCopy

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(copy[.checking]).foregroundStyle(.secondary)
        }
    }
}

/// Settings → Partners: pairing before a pairing exists, then one row per partner.
struct PartnerSettingsView: View {
    @ObservedObject var model: PartnerModel
    /// Opens the rest of partner setup while it isn't finished.
    let finishPartnerSetup: () -> Void
    var copy = PartnerCopy.bundled

    var body: some View {
        Group {
            if let copy {
                Form {
                    switch model.phase {
                    case .checking:
                        Section { Checking(copy: copy) }
                    case .unpaired:
                        Section(copy[.service]) { PairingFields(model: model, copy: copy) }
                    case .unavailable(let reason):
                        Section(copy[.service]) { Unavailable(model: model, reason: reason, copy: copy) }
                    case .ready(let status):
                        if status.mail != .sending {
                            Section(copy[.service]) { MailWarning(mail: status.mail, copy: copy) }
                        }
                        Section(copy[.partners]) {
                            ForEach(PartnerRole.allCases) { role in
                                if let slot = status.slots[role] {
                                    PartnerRow(model: model, role: role, slot: slot, copy: copy)
                                }
                            }
                        }
                        if !status.setup.complete {
                            Section {
                                Button(copy[.finishPartners], action: finishPartnerSetup)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            } else {
                Text(PartnerCopy.missing).padding(24)
            }
        }
        .task { await model.refresh() }
    }
}

/// Setup → Partners: pair, invite partners, then finish setup with or without one.
struct SetupPartners: View {
    @ObservedObject var model: PartnerModel
    var copy = PartnerCopy.bundled
    @State private var acknowledged = false
    @State private var finishError: PartnerCopy.Key?

    var body: some View {
        if let copy {
            Section(copy[.partners]) {
                switch model.phase {
                case .checking:
                    Checking(copy: copy)
                case .unpaired:
                    PairingFields(model: model, copy: copy)
                    Text(copy[.soloWarning]).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                case .unavailable(let reason):
                    Unavailable(model: model, reason: reason, copy: copy)
                case .ready(let status):
                    MailWarning(mail: status.mail, copy: copy)
                    ForEach(PartnerRole.allCases) { role in
                        if let slot = status.slots[role] {
                            PartnerRow(model: model, role: role, slot: slot, copy: copy)
                        }
                    }
                    if status.setup.complete {
                        Label(copy[.complete], systemImage: "lock")
                    } else {
                        Text(copy[.soloWarning]).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if status.solo {
                            Toggle(copy[.soloAcknowledge], isOn: $acknowledged).toggleStyle(.checkbox)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Button(copy[.finish]) {
                                finishError = nil
                                Task {
                                    if !(await model.finish(solo: status.solo)) {
                                        finishError = model.feedback
                                        model.clearFeedback()
                                        if finishError == .conflict { await model.refresh() }
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(status.solo && !acknowledged)
                            if let finishError {
                                FieldError(text: copy[finishError])
                            }
                        }
                    }
                }
            }
            .disabled(model.busy)
            .task { await model.refresh() }
        } else {
            Section { Text(PartnerCopy.missing) }
        }
    }
}
