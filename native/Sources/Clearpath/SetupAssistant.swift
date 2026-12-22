import AppKit
import ClearpathBrowser
import ClearpathCore
import ServiceManagement
import SwiftUI

/// Which setup steps this run shows, and where the user is. Steps already done are skipped, and
/// the count shown ("Step 2 of 4") covers only the steps this run shows.
@MainActor
final class SetupFlow: ObservableObject {
    enum Step: Equatable { case install, browsers, sites, partners, done }

    /// Set once Finish setup succeeds. Until then, the panel's Settings opens this assistant.
    static let finishedKey = "setupFinished"
    static var finished: Bool { UserDefaults.standard.bool(forKey: finishedKey) }
    static func markFinished() { UserDefaults.standard.set(true, forKey: finishedKey) }

    let steps: [Step]
    @Published private(set) var index = 0
    /// The user checked "I understand I can undo Clearpath without anyone knowing" in 3c.
    @Published var soloAcknowledged = false

    init(steps: [Step]) {
        self.steps = steps.isEmpty ? [.done] : steps
    }

    var step: Step { steps[index] }
    var canGoBack: Bool { index > 0 }
    func next() { if index < steps.count - 1 { index += 1 } }
    func back() { if index > 0 { index -= 1 } }

    /// A browser whose status isn't known yet counts as needing attention, so an unknown state
    /// never skips the Browsers step.
    static func browsersNeedAttention(_ statuses: [BrowserStatus?]) -> Bool {
        statuses.contains { status in
            switch status {
            case nil, .checking?, .needsPermission?, .denied?: return true
            default: return false
            }
        }
    }

    /// The steps for this run. `partnersOnly` is Settings → Partners → Finish partner setup.
    static func steps(installDone: Bool, browsersNeedAttention: Bool, finishedBefore: Bool,
                      partnersOnly: Bool) -> [Step] {
        if partnersOnly { return [.partners, .done] }
        var steps: [Step] = []
        if !installDone { steps.append(.install) }
        if !finishedBefore || browsersNeedAttention { steps.append(.browsers) }
        if !finishedBefore { steps += [.sites, .partners] }
        return steps + [.done]
    }
}

/// First-run setup: Install, Browsers, Sites, Partners and Done, one fixed-size window with no
/// scrolling, and Back and the step's next action in the bar at the bottom.
struct SetupAssistant: View {
    static let title = "Set up Clearpath"
    @StateObject var flow: SetupFlow
    @ObservedObject var protection: ProtectionModel
    @ObservedObject var partners: PartnerModel
    @ObservedObject var siteBlocks: SiteBlockModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(Self.title).font(.headline)
                Spacer()
                Text("Step \(flow.index + 1) of \(flow.steps.count)").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .layoutPriority(1)
            switch flow.step {
            case .install: InstallStep(flow: flow)
            case .browsers: BrowsersStep(flow: flow, protection: protection)
            case .sites: SitesStep(flow: flow, model: siteBlocks)
            case .partners: PartnersStep(flow: flow, model: partners)
            case .done: DoneStep(flow: flow, protection: protection, partners: partners, close: close)
            }
        }
        .frame(width: 560, height: 540)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await partners.refresh() }
        }
    }
}

/// A step's content above, and Back and its next action in the bar at the bottom.
private struct StepLayout<Content: View, Action: View>: View {
    @ObservedObject var flow: SetupFlow
    let heading: String
    var detail: String?
    /// A status symbol before the heading, as the panel shows with its headline.
    var symbol: (name: String, color: Color)?
    @ViewBuilder let content: Content
    @ViewBuilder let action: Action

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol.name).foregroundStyle(symbol.color) }
                Text(heading).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 17, weight: .semibold))
            if let detail {
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            content
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Content taller than the window is cut at the bottom; it never pushes the bar off.
        .clipped()
        // The bar is the controls layer: its buttons are glass, grouped so glass never sits on glass.
        GlassEffectContainer {
            HStack {
                if flow.canGoBack { Button("Back", action: flow.back) }
                Spacer()
                action
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .layoutPriority(1)
    }
}

/// A group of rows on a solid background.
struct RowGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

// MARK: Install

private struct InstallStep: View {
    @ObservedObject var flow: SetupFlow
    @State private var location: SetupInstaller.Location?
    @State private var loginStatus = SetupInstaller.loginItem.status
    @State private var loginFailed = false
    @State private var feedback: String?
    @State private var working = false

    var body: some View {
        StepLayout(flow: flow, heading: heading, detail: detail) {
            if location == nil { ProgressView().controlSize(.small) }
            if loginFailed, location == .installHere, loginStatus != .enabled, loginStatus != .requiresApproval {
                FieldError(text: "Clearpath couldn’t register to open at login. Try again.")
            }
            if let feedback { FieldError(text: feedback) }
        } action: {
            switch location {
            case .copyToApplications:
                Button("Move to Applications", action: copy).buttonStyle(.glassProminent).disabled(working)
            case .reopenInstalledCopy:
                Button("Open Clearpath in Applications") { Task { await reopen() } }
                    .buttonStyle(.glassProminent).disabled(working)
            case .olderCopy, .conflict:
                Button("Try again") { Task { await check() } }.buttonStyle(.glassProminent)
            case .installHere where loginStatus == .enabled:
                Button("Continue", action: flow.next).buttonStyle(.glassProminent)
            case .installHere where loginStatus == .requiresApproval:
                // Done says honestly that Clearpath doesn't open at login yet, and offers the fix again.
                Button("Continue", action: flow.next)
                Button("Open Login Items Settings", action: SMAppService.openSystemSettingsLoginItems)
                    .buttonStyle(.glassProminent)
            case .installHere:
                Button("Continue", action: flow.next)
                Button("Turn on open at login") {
                    loginFailed = !SetupInstaller.registerLoginItem()
                    loginStatus = SetupInstaller.loginItem.status
                }
                .buttonStyle(.glassProminent)
            case .unverified, nil:
                EmptyView()
            }
        }
        .task { await check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SetupInstaller.loginItem.status
        }
    }

    private var heading: String {
        switch location {
        case .copyToApplications, nil: return "Move Clearpath to Applications"
        case .reopenInstalledCopy: return "Clearpath is in Applications"
        case .olderCopy: return "An older Clearpath is in Applications"
        case .conflict: return "Something else is called Clearpath in Applications"
        case .unverified: return "This copy of Clearpath can’t be verified"
        case .installHere: return loginStatus == .enabled ? "Clearpath is installed" : "Open Clearpath at login"
        }
    }

    private var detail: String? {
        switch location {
        case nil: return "Checking where Clearpath is installed…"
        case .copyToApplications:
            return "It runs from there and opens at login. No administrator password is needed."
        case .reopenInstalledCopy: return "Open that copy to continue setup there."
        case .olderCopy: return "Quit it and move it to the Trash, then click Try again."
        case .conflict:
            return "A different item already exists at Applications → Clearpath. Move it out of Applications, then click Try again."
        case .unverified: return "Build a fresh copy before installing."
        case .installHere:
            switch loginStatus {
            case .enabled: return "It runs from Applications and opens at login."
            case .requiresApproval: return "macOS needs your approval to open Clearpath at login. Turn it on in Login Items."
            default: return "Clearpath opens at login so protection starts when you sign in."
            }
        }
    }

    private func check() async {
        location = await Task.detached(priority: .userInitiated) { SetupInstaller.location() }.value
        loginStatus = SetupInstaller.loginItem.status
    }

    private func copy() {
        guard !working else { return }
        working = true
        feedback = nil
        Task {
            if let problem = await Task.detached(priority: .userInitiated, operation: SetupInstaller.copyToApplications).value {
                feedback = problem
            } else {
                await reopen()
            }
            await check()
            working = false
        }
    }

    private func reopen() async {
        do {
            try await SetupInstaller.reopenInApplications()
        } catch {
            feedback = "Clearpath couldn’t reopen from Applications. Open Clearpath from Finder to continue setup."
        }
    }
}

// MARK: Browsers

private struct BrowsersStep: View {
    @ObservedObject var flow: SetupFlow
    @ObservedObject var protection: ProtectionModel

    var body: some View {
        StepLayout(flow: flow, heading: "Let Clearpath check your browsers",
                   detail: "Open each browser you use, then click Allow when macOS asks.") {
            RowGroup {
                ForEach(Browser.supported, id: \.bundleIdentifier) { browser in
                    BrowserRow(browser: browser, status: protection.browsers[browser], protection: protection,
                               offersOpen: true)
                }
            }
            Text("Other browsers on this Mac").font(.headline).padding(.top, 4)
            // #123 lists each installed browser Clearpath can't check here, by name.
            Text(BrowserSection.others).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text("What Clearpath checks")
                InfoButton(label: "What Clearpath checks", text: BrowserSection.checks)
            }
        } action: {
            Button("Continue", action: flow.next).buttonStyle(.glassProminent)
        }
    }
}

// MARK: Sites

private struct SitesStep: View {
    @ObservedObject var flow: SetupFlow
    @ObservedObject var model: SiteBlockModel

    var body: some View {
        StepLayout(flow: flow, heading: "Block other sites with adult content?",
                   detail: "These sites mix adult content with everything else, so they aren’t on the adult list. Block any you can do without.") {
            RowGroup { SiteShortcuts(model: model) }
            if let message = model.addMessage { Text(message).foregroundStyle(.secondary) }
            Text(BlockSiteView.removalNote).foregroundStyle(.secondary)
        } action: {
            Button(SiteShortcuts.anyAdded(model) ? "Continue" : "Skip", action: flow.next)
                .buttonStyle(.glassProminent)
        }
        .task {
            model.clearAddMessage()
            await model.refresh()
        }
    }
}

// MARK: Partners

private struct PartnersStep: View {
    enum Path { case choose, connect, invite, solo }

    @ObservedObject var flow: SetupFlow
    @ObservedObject var model: PartnerModel
    var copy = PartnerCopy.bundled
    @State private var path: Path?
    @State private var showBackup = false

    var body: some View {
        if let copy {
            content(copy)
                .task {
                    await model.refresh()
                    if path == nil { path = Self.start(model.phase) }
                }
                .onChange(of: model.phase) {
                    // Once Connect succeeds, the assistant moves on to the invitations.
                    if path == .connect, model.status != nil { path = .invite }
                }
        } else {
            StepLayout(flow: flow, heading: PartnerCopy.missing) { EmptyView() } action: {
                Button("Continue", action: flow.next).buttonStyle(.glassProminent)
            }
        }
    }

    /// A paired Mac with a partner already invited goes straight to the invitations.
    static func start(_ phase: PartnerModel.Phase) -> Path {
        if case .ready(let status) = phase, !status.solo || status.setup.complete { return .invite }
        return .choose
    }

    @ViewBuilder private func content(_ copy: PartnerCopy) -> some View {
        switch path ?? .choose {
        case .choose:
            StepLayout(flow: flow, heading: copy[.partnerQuestion], detail: copy[.partnerQuestionDetail]) {
                VStack(alignment: .leading, spacing: 10) {
                    Button(copy[.connectChoice]) {
                        model.clearFeedback()
                        path = model.status == nil ? .connect : .invite
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    Button(copy[.soloChoice]) { path = .solo }
                        .controlSize(.large)
                }
                .padding(.top, 8)
            } action: {
                EmptyView()
            }
        case .connect:
            StepLayout(flow: flow, heading: copy[.connectChoice]) {
                switch model.phase {
                case .unavailable(let reason):
                    Unavailable(model: model, reason: reason, copy: copy)
                default:
                    PairingFields(model: model, copy: copy)
                }
            } action: {
                Button(copy[.soloChoice]) { path = .solo }
            }
        case .invite:
            StepLayout(flow: flow, heading: copy[.inviteHeading]) {
                invitations(copy)
            } action: {
                if model.status?.solo ?? true, !(model.status?.setup.complete ?? false) {
                    Button(copy[.soloChoice]) { path = .solo }
                }
                Button("Continue", action: flow.next)
                    .buttonStyle(.glassProminent)
                    .disabled(!(model.status.map { !$0.solo || $0.setup.complete } ?? false))
            }
        case .solo:
            StepLayout(flow: flow, heading: copy[.soloChoice], detail: copy[.soloWarning]) {
                Toggle(copy[.soloAcknowledge], isOn: $flow.soloAcknowledged).toggleStyle(.checkbox)
            } action: {
                Button("Continue", action: flow.next)
                    .buttonStyle(.glassProminent)
                    .disabled(!flow.soloAcknowledged)
            }
        }
    }

    @ViewBuilder private func invitations(_ copy: PartnerCopy) -> some View {
        switch model.phase {
        case .checking:
            Checking(copy: copy)
        case .unpaired:
            PairingFields(model: model, copy: copy)
        case .unavailable(let reason):
            Unavailable(model: model, reason: reason, copy: copy)
        case .ready(let status):
            MailWarning(mail: status.mail, copy: copy)
            RowGroup {
                ForEach(PartnerRole.allCases) { role in
                    if let slot = status.slots[role] {
                        if slot.status != .empty {
                            PartnerRow(model: model, role: role, slot: slot, copy: copy)
                        } else if role == .primary || showBackup {
                            InviteField(model: model, role: role, slot: slot, copy: copy)
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                Button(copy[.addBackup]) { showBackup = true }.buttonStyle(.link)
                                Text(copy[.recommendation]).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// An email field for an empty slot, with its error under it and Send invitation.
private struct InviteField: View {
    @ObservedObject var model: PartnerModel
    let role: PartnerRole
    let slot: PartnerSlot
    let copy: PartnerCopy
    @State private var email = ""
    @State private var error: PartnerCopy.Key?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(copy[role])
            HStack {
                TextField(copy[.email], text: $email, prompt: Text("name@example.com"))
                    .textContentType(.emailAddress)
                    .onSubmit(send)
                Button(copy[.send], action: send)
                    .disabled(model.busy || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error { FieldError(text: copy[error]) }
            if role == .backup { Text(copy[.recommendation]).foregroundStyle(.secondary) }
        }
    }

    private func send() {
        guard !model.busy, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        error = nil
        Task {
            if !(await model.submit(role, slot: slot, email: email, change: false)) { error = model.feedback }
            model.clearFeedback()
        }
    }
}

// MARK: Done

private struct DoneStep: View {
    @ObservedObject var flow: SetupFlow
    @ObservedObject var protection: ProtectionModel
    @ObservedObject var partners: PartnerModel
    let close: () -> Void
    var copy = PartnerCopy.bundled
    @State private var loginStatus = SetupInstaller.loginItem.status
    @State private var loginFailed = false
    @State private var finishError: String?

    var body: some View {
        StepLayout(flow: flow, heading: protection.report.headline,
                   symbol: protection.report.isOn ? ("checkmark.shield", .green) : ("exclamationmark.shield", .orange)) {
            ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                Text(problem).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            let fixes = Browser.supported.filter {
                protection.browsers[$0] == .needsPermission || protection.browsers[$0] == .denied
            }
            if !fixes.isEmpty {
                RowGroup {
                    ForEach(fixes, id: \.bundleIdentifier) { browser in
                        BrowserRow(browser: browser, status: protection.browsers[browser], protection: protection)
                    }
                }
            }
            if let copy, case .ready(let status) = partners.phase { MailWarning(mail: status.mail, copy: copy) }
            RowGroup {
                openAtLogin
                communityList
                if let line = DoneLines.partner(partners.phase, solo: flow.soloAcknowledged, copy: copy) {
                    check(line.text, done: line.done)
                }
            }
            Text(DoneLines.removal(paired: partners.phase != .unpaired, copy: copy))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } action: {
            VStack(alignment: .trailing, spacing: 4) {
                Button(copy?[.finish] ?? "Finish setup", action: finish)
                    .buttonStyle(.glassProminent)
                    .disabled(!canFinish || partners.busy)
                if let finishError { FieldError(text: finishError) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SetupInstaller.loginItem.status
        }
        .task { await partners.refresh() }
    }

    /// The headline's problem lines that the browser rows below don't already show.
    private var problems: [String] {
        protection.report.problems.compactMap { problem in
            switch problem {
            case .checking, .needsPermission, .denied: return nil
            default: return problem.message
            }
        }
    }

    @ViewBuilder private var openAtLogin: some View {
        HStack {
            if !SetupInstaller.runningFromApplications {
                check("Clearpath doesn’t run from Applications, so it won’t open at login", done: false)
            } else if loginStatus == .enabled {
                check("Opens at login", done: true)
            } else {
                check("Doesn’t open at login yet", done: false)
                Spacer()
                if loginStatus == .requiresApproval {
                    Button("Open Login Items Settings", action: SMAppService.openSystemSettingsLoginItems)
                } else {
                    Button("Turn on open at login") {
                        loginFailed = !SetupInstaller.registerLoginItem()
                        loginStatus = SetupInstaller.loginItem.status
                    }
                }
            }
        }
        if loginFailed, loginStatus != .enabled, loginStatus != .requiresApproval {
            FieldError(text: "Clearpath couldn’t register to open at login. Try again.")
        }
    }

    @ViewBuilder private var communityList: some View {
        if DoneLines.listLoaded(statusPresent: protection.communityList != nil, report: protection.report) {
            check("Community blocklist loaded", done: true)
            if let error = protection.listError {
                HStack {
                    FieldError(text: error)
                    Spacer()
                    if !protection.updatingList {
                        Button("Try again") { Task { await protection.updateCommunityList(asked: true) } }
                    }
                }
            }
        } else {
            HStack {
                check(protection.updatingList
                      ? "Loading the community blocklist… Only the sites you add are blocked until it loads."
                      : "The community blocklist hasn’t loaded. Only the sites you add are blocked until it does.",
                      done: false)
                Spacer()
                if !protection.updatingList {
                    Button("Try again") { Task { await protection.updateCommunityList(asked: true) } }
                }
            }
        }
    }

    private func check(_ text: String, done: Bool) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: done ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(done ? Color.green : Color.orange)
        }
    }

    private var action: DoneLines.Finish {
        DoneLines.finish(partners.phase, soloAcknowledged: flow.soloAcknowledged,
                         partnersShown: flow.steps.contains(.partners), finishedBefore: SetupFlow.finished)
    }

    private var canFinish: Bool {
        if case .wait = action { return false }
        return true
    }

    private func finish() {
        finishError = nil
        Task {
            switch action {
            case .wait:
                return
            case .unavailable(let reason):
                finishError = copy?[reason] ?? PartnerCopy.missing
                return
            case .record(let solo):
                guard await partners.finish(solo: solo) else {
                    let key = partners.feedback
                    partners.clearFeedback()
                    if case .unavailable(let reason) = partners.phase {
                        finishError = copy?[reason] ?? PartnerCopy.missing
                    } else {
                        // No reason means nothing was sent (another action was running, or the window closed), so nothing is claimed.
                        finishError = key.flatMap { copy?[$0] }
                        if key == .conflict { await partners.refresh() }
                    }
                    return
                }
            case .close:
                break
            }
            SetupFlow.markFinished()
            close()
        }
    }
}

/// The Done step's lines about partners and about removing a block.
enum DoneLines {
    struct Line: Equatable {
        let text: String
        let done: Bool
    }

    /// What Finish setup does.
    enum Finish: Equatable {
        /// Nothing to record: close the assistant.
        case close
        /// Record setup on the partner service, then close.
        case record(solo: Bool)
        /// Paired, but the service can't be used, so setup can't be recorded.
        case unavailable(PartnerCopy.Key)
        /// Not yet: no partner is invited or accepted and the solo box isn't checked, or the
        /// partner service is still being read.
        case wait
    }

    /// Setup can't finish with no invited or accepted partner unless the user checked the box in
    /// the without-a-partner screen. A run with no Partners step after setup finished before (an
    /// update) has nothing to decide or record.
    static func finish(_ phase: PartnerModel.Phase, soloAcknowledged: Bool, partnersShown: Bool,
                       finishedBefore: Bool) -> Finish {
        if finishedBefore && !partnersShown { return .close }
        switch phase {
        case .unpaired: return soloAcknowledged ? .close : .wait
        case .checking: return .wait
        case .unavailable(let reason): return .unavailable(reason)
        case .ready(let status):
            if status.setup.complete { return .close }
            return !status.solo || soloAcknowledged ? .record(solo: status.solo) : .wait
        }
    }

    /// The checklist's community list line uses the shield's own condition: the status record
    /// exists, and the block list is readable and holds the list.
    static func listLoaded(statusPresent: Bool, report: ProtectionReport) -> Bool {
        statusPresent && !report.problems.contains(.communityListMissing) && !report.problems.contains(.blockListUnreadable)
    }

    static func partner(_ phase: PartnerModel.Phase, solo: Bool, copy: PartnerCopy?) -> Line? {
        let alone = copy?[.doneSolo] ?? "Continuing without a partner"
        guard case .ready(let status) = phase else {
            return solo ? Line(text: alone, done: true) : nil
        }
        let slots = PartnerRole.allCases.compactMap { status.slots[$0] }
        if let accepted = slots.first(where: { $0.status == .accepted }), let address = accepted.email {
            return Line(text: (copy?[.doneAccepted] ?? "{email} accepted").replacingOccurrences(of: "{email}", with: address),
                        done: true)
        }
        if let pending = slots.first(where: { $0.status == .pending }), let address = pending.email {
            let sent = status.mail == .sending
            let text = copy?[sent ? .doneInvited : .doneWaiting]
                ?? (sent ? "Invitation sent to {email}" : "The invitation to {email} is waiting to be sent")
            return Line(text: text.replacingOccurrences(of: "{email}", with: address), done: sent)
        }
        return solo || status.setup.complete ? Line(text: alone, done: true) : nil
    }

    static func removal(paired: Bool, copy: PartnerCopy?) -> String {
        guard paired else { return "Removing a block now takes 7 days." }
        return copy?[.removalRule] ?? "Removing a block or changing an accepted partner now needs partner approval or a 7-day wait."
    }
}
