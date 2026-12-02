import ClearpathCore
import SwiftUI

/// The approved partner copy, `clearpath/partner-copy.json`, shared with the partner service.
struct PartnerCopy {
    enum Key: String, CaseIterable {
        case primary, backup, recommendation, send, replace, refresh, empty, pending, expired, accepted, email
        case failure, invalidEmail, conflict, changeEmail, requestChange, changeRule, changePending, changeDenied
        case requestRemoval, removalConfirm, removalDetail, removalPending, removalDenied
        case partners, soloWarning, soloAcknowledge, finish, complete
        case title, service, pairingIntro, pairingCode, connect, pairingInvalid, pairingRefused, pairingUnreachable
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

/// The app's view of the partner service. Setup and Partner settings share one model.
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
    /// A one-line result of the last action, from the approved copy.
    @Published private(set) var feedback: PartnerCopy.Key?
    @Published var email: [PartnerRole: String] = [:]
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
        await perform { _ in }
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

    /// Sends or replaces an invitation, or asks to change an accepted partner.
    func submit(_ role: PartnerRole, slot: PartnerSlot) async {
        let address = (email[role] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        await perform { client in
            if slot.locked {
                try await client.requestChange(role, email: address, revision: slot.revision)
            } else {
                try await client.invite(role, email: address, revision: slot.revision)
            }
        }
    }

    /// Asks to remove an accepted partner, with nobody in their place.
    func remove(_ role: PartnerRole, slot: PartnerSlot) async {
        guard slot.locked else { return }
        await perform { try await $0.requestRemoval(role, revision: slot.revision) }
    }

    /// Sends an approved invitation again to the same address.
    func resend(_ role: PartnerRole, slot: PartnerSlot) async {
        guard let address = slot.email else { return }
        await perform { try await $0.invite(role, email: address, revision: slot.revision) }
    }

    func finish(solo: Bool) async {
        await perform { try await $0.finishSetup(solo: solo) }
    }

    /// Runs one action against the paired service, then reloads. A conflict or a refused address
    /// keeps what is shown with a note; any other failure shows the unavailable state.
    private func perform(_ action: @escaping (PartnerClient) async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard case .ready = phase, let client = await client() else {
            feedback = nil
            await load()
            return
        }
        do {
            try await action(client)
            feedback = nil
            await load()
        } catch PartnerServiceError.conflict {
            feedback = .conflict
        } catch PartnerServiceError.invalidInput {
            feedback = .invalidEmail
        } catch is CancellationError {
            // The window that asked closed; what is shown stays until the next refresh.
        } catch {
            phase = .unavailable(Self.unavailable(error))
        }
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

    /// Shows the status. A field keeps what was typed unless its slot changed.
    private func show(_ status: PartnerStatus) {
        let previous = self.status
        for role in PartnerRole.allCases {
            let slot = status.slots[role]
            guard previous == nil || previous?.slots[role] != slot else { continue }
            email[role] = slot?.locked == true ? "" : slot?.email ?? ""
        }
        phase = .ready(status)
    }

    private static func unavailable(_ error: Error) -> PartnerCopy.Key {
        error as? PartnerServiceError == .refused ? .unavailableRefused : .unavailableUnreachable
    }
}

/// One partner's status, with the invitation, change or removal request that fits it.
private struct PartnerRow: View {
    @ObservedObject var model: PartnerModel
    let role: PartnerRole
    let slot: PartnerSlot
    let copy: PartnerCopy
    @State private var confirmingRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(copy[statusKey], systemImage: slot.status == .accepted ? "checkmark.circle" : "envelope")
                .foregroundStyle(.secondary)
            if slot.locked, let address = slot.email {
                Text(address).textSelection(.enabled)
            }
            if slot.locked, slot.status != .accepted, slot.change?.outcome != .pending {
                Button(copy[slot.status == .expired ? .send : .replace]) {
                    Task { await model.resend(role, slot: slot) }
                }
            }
            if let change = slot.change {
                Label(copy[changeKey(change)], systemImage: change.outcome == .pending ? "clock" : "xmark.circle")
                    .foregroundStyle(.secondary)
                if let address = change.email {
                    Text(address).foregroundStyle(.secondary)
                }
            }
            if slot.change?.outcome != .pending {
                let address = Binding(get: { model.email[role] ?? "" }, set: { model.email[role] = $0 })
                TextField(copy[slot.locked ? .changeEmail : .email], text: address)
                    .textContentType(.emailAddress)
                HStack {
                    Button(copy[slot.locked ? .requestChange : slot.status == .empty ? .send : .replace]) {
                        Task { await model.submit(role, slot: slot) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(address.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if slot.locked {
                        Button(copy[.requestRemoval]) { confirmingRemoval = true }
                    }
                }
            }
            if slot.locked {
                Text(copy[.changeRule]).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .confirmationDialog(copy[.removalConfirm], isPresented: $confirmingRemoval) {
            Button(copy[.requestRemoval], role: .destructive) {
                Task { await model.remove(role, slot: slot) }
            }
        } message: {
            Text(removalMessage)
        }
    }

    /// Removing the last accepted partner also repeats the solo warning.
    private var removalMessage: String {
        let others = model.status?.slots.contains { $0.key != role && $0.value.status == .accepted } ?? false
        return others ? copy[.removalDetail] : copy[.removalDetail] + " " + copy[.soloWarning]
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

/// Connects the app to the service once with a pairing code.
private struct PairingFields: View {
    @ObservedObject var model: PartnerModel
    let copy: PartnerCopy

    var body: some View {
        Text(copy[.pairingIntro]).fixedSize(horizontal: false, vertical: true)
        SecureField(copy[.pairingCode], text: $model.code)
            .onSubmit { Task { await model.pair() } }
        Button(copy[.connect]) { Task { await model.pair() } }
            .buttonStyle(.borderedProminent)
            .disabled(model.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Feedback(model: model, copy: copy)
    }
}

/// The service can't be used. One explanation and Refresh, with no partner sections.
private struct Unavailable: View {
    @ObservedObject var model: PartnerModel
    let reason: PartnerCopy.Key
    let copy: PartnerCopy

    var body: some View {
        Label(copy[.unavailableTitle], systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange)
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
            Label(copy[.mailTitle], systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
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

private struct Feedback: View {
    @ObservedObject var model: PartnerModel
    let copy: PartnerCopy

    var body: some View {
        if let feedback = model.feedback {
            Text(copy[feedback]).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Partner settings: a section per role, or one section for pairing or an unavailable service.
struct PartnerSettingsView: View {
    @ObservedObject var model: PartnerModel
    var copy = PartnerCopy.bundled

    var body: some View {
        Group {
            if let copy {
                Form {
                    switch model.phase {
                    case .checking:
                        Section(copy[.service]) { Checking(copy: copy) }
                    case .unpaired:
                        Section(copy[.service]) { PairingFields(model: model, copy: copy) }
                    case .unavailable(let reason):
                        Section(copy[.service]) { Unavailable(model: model, reason: reason, copy: copy) }
                    case .ready(let status):
                        if status.mail != .sending {
                            Section(copy[.service]) { MailWarning(mail: status.mail, copy: copy) }
                        }
                        ForEach(PartnerRole.allCases) { role in
                            Section(copy[role]) {
                                if let slot = status.slots[role] {
                                    PartnerRow(model: model, role: role, slot: slot, copy: copy)
                                }
                                if role == .backup {
                                    Text(copy[.recommendation]).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Section {
                            Feedback(model: model, copy: copy)
                            Button(copy[.refresh]) { Task { await model.refresh() } }
                        }
                    }
                }
                .formStyle(.grouped)
                .disabled(model.busy)
            } else {
                Text(PartnerCopy.missing).padding(24)
            }
        }
        .frame(width: 480)
        .task { await model.refresh() }
    }
}

/// Setup → Partners: invite partners, then finish setup with or without one.
struct SetupPartners: View {
    @ObservedObject var model: PartnerModel
    var copy = PartnerCopy.bundled
    @State private var acknowledged = false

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
                            Text(copy[role]).font(.headline)
                            PartnerRow(model: model, role: role, slot: slot, copy: copy)
                        }
                    }
                    Text(copy[.recommendation]).foregroundStyle(.secondary)
                    if status.setup.complete {
                        Label(copy[.complete], systemImage: "lock")
                    } else {
                        Text(copy[.soloWarning]).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if status.solo {
                            Toggle(copy[.soloAcknowledge], isOn: $acknowledged).toggleStyle(.checkbox)
                        }
                        Button(copy[.finish]) { Task { await model.finish(solo: status.solo) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(status.solo && !acknowledged)
                    }
                    Feedback(model: model, copy: copy)
                    Button(copy[.refresh]) { Task { await model.refresh() } }
                }
            }
            .disabled(model.busy)
            .task { await model.refresh() }
        } else {
            Section { Text(PartnerCopy.missing) }
        }
    }
}
