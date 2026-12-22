import AppKit
import ClearpathBrowser
import ClearpathCore
import Combine
import ServiceManagement
import SwiftUI

/// Which setup steps this run shows, and where the user is. Steps already done are skipped, and
/// the dots cover only the steps this run shows.
@MainActor
final class SetupFlow: ObservableObject {
    enum Step: Equatable { case install, browsers, sites, partners, done }

    /// Set once Finish setup succeeds. Until then, the panel's Settings opens this assistant.
    static let finishedKey = "setupFinished"
    static var finished: Bool { UserDefaults.standard.bool(forKey: finishedKey) }
    static func markFinished() { UserDefaults.standard.set(true, forKey: finishedKey) }

    let steps: [Step]
    @Published private(set) var index = 0
    /// This copy would update the one in Applications, so the window is about that.
    @Published var updating = false
    /// The user checked "I understand I can undo Clearpath without anyone knowing" in 3c.
    @Published var soloAcknowledged = false

    init(steps: [Step]) {
        self.steps = steps.isEmpty ? [.done] : steps
    }

    var step: Step { steps[index] }
    /// The dots in words.
    var progress: String { "Step \(index + 1) of \(steps.count)" }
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
    /// Fixed states for the screenshots. The app finds these out for itself.
    var showing: SetupInstaller.Location?
    var version = GeneralSettings.version
    var installed = SetupInstaller.runningFromApplications
    var copy = PartnerCopy.bundled
    let close: () -> Void

    var body: some View {
        Group {
            switch flow.step {
            case .install: InstallStep(flow: flow, close: close, version: version, showing: showing)
            case .browsers: BrowsersStep(flow: flow, protection: protection)
            case .sites: SitesStep(flow: flow, model: siteBlocks)
            case .partners: PartnersStep(flow: flow, model: partners, copy: copy)
            case .done: DoneStep(flow: flow, protection: protection, partners: partners, installed: installed, close: close, copy: copy)
            }
        }
        .frame(width: 560, height: 540)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await partners.refresh() }
        }
    }
}

/// Where the user is in setup, as dots in the title bar. VoiceOver reads the step, and says it again
/// whenever it changes.
struct SetupDots: View {
    @ObservedObject var flow: SetupFlow

    var body: some View {
        HStack(spacing: 5) {
            ForEach(flow.steps.indices, id: \.self) { index in
                Capsule()
                    .fill(index == flow.index ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
                    .frame(width: index == flow.index ? 18 : 7, height: 7)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxHeight: .infinity)
        // A run with one step has nowhere to go.
        .opacity(flow.steps.count > 1 ? 1 : 0)
        .accessibilityElement()
        .accessibilityLabel(flow.progress)
        .accessibilityHidden(flow.steps.count < 2)
        .onChange(of: flow.index) { AccessibilityNotification.Announcement(flow.progress).post() }
    }

    /// Adds the dots to the setup window, and keeps its title about what the assistant is doing.
    static func add(to window: NSWindow, _ flow: SetupFlow) {
        let accessory = Accessory()
        accessory.titleChanges = flow.$updating.sink { [weak window] in
            window?.title = $0 ? "Update Clearpath" : SetupAssistant.title
        }
        let dots = NSHostingView(rootView: SetupDots(flow: flow))
        dots.frame.size = NSSize(width: dots.fittingSize.width, height: 28)
        accessory.view = dots
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
    }

    private final class Accessory: NSTitlebarAccessoryViewController {
        var titleChanges: AnyCancellable?
    }
}

/// A step's content above, and Back and its next action in the bar at the bottom.
private struct StepLayout<Content: View, Action: View>: View {
    @ObservedObject var flow: SetupFlow
    let heading: String
    var detail: String?
    /// The large shield above a centered heading, for an update and the end of setup.
    var shield: ShieldMark.Mark?
    @ViewBuilder let content: Content
    @ViewBuilder let action: Action

    var body: some View {
        Group {
            if let shield {
                // The window has one size, so a long list of problems gets the panel's smaller header,
                // and scrolls only when that isn't enough.
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 12) {
                        ShieldMark(mark: shield, height: 80)
                        VStack(spacing: 4) {
                            title(20, .bold)
                            if let detail { StepDetail(text: detail, centered: true) }
                        }
                        content
                    }
                    .padding(24)
                    compact(shield)
                    ScrollView { compact(shield) }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    title(17, .semibold)
                    if let detail { StepDetail(text: detail) }
                    content
                }
                .padding(24)
            }
        }
        // Content taller than the window is cut at the bottom; it never pushes the bar off.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: shield == nil ? .topLeading : .center)
        .clipped()
        // The bar is the controls layer: its buttons are glass, grouped so glass never sits on glass.
        GlassGroup {
            HStack {
                if flow.canGoBack { Button("Back", action: flow.back) }
                Spacer()
                action
            }
            .glassButton()
            .controlSize(.large)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .layoutPriority(1)
    }

    private func compact(_ shield: ShieldMark.Mark) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                ShieldMark(mark: shield)
                VStack(alignment: .leading, spacing: 1) {
                    title(17, .semibold)
                    if let detail { StepDetail(text: detail) }
                }
                Spacer(minLength: 0)
            }
            content
        }
        .padding(24)
    }

    private func title(_ size: CGFloat, _ weight: Font.Weight) -> some View {
        Text(heading)
            .font(.system(size: size, weight: weight))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The text under a step's heading.
private struct StepDetail: View {
    let text: String
    var centered = false

    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(centered ? .center : .leading)
            .frame(maxWidth: centered ? 400 : nil)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension EnvironmentValues {
    /// Off for the screenshots in `ScreenshotTests`: macOS draws glass only for a window on screen.
    @Entry var drawsGlass = true
    /// The view sits on glass, as in the panel, so its groups need a solid color under their fill.
    @Entry var onGlass = false
}

/// Glass buttons side by side, grouped so glass never sits on glass.
private struct GlassGroup<Content: View>: View {
    @Environment(\.drawsGlass) private var drawsGlass
    @ViewBuilder let content: Content

    var body: some View {
        if drawsGlass { GlassEffectContainer { content } } else { content }
    }
}

private struct GlassButton: ViewModifier {
    @Environment(\.drawsGlass) private var drawsGlass
    let prominent: Bool

    func body(content: Content) -> some View {
        switch (drawsGlass, prominent) {
        case (true, true): content.buttonStyle(.glassProminent)
        case (true, false): content.buttonStyle(.glass)
        case (false, true): content.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        case (false, false): content.buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }
}

extension View {
    func glassButton(prominent: Bool = false) -> some View { modifier(GlassButton(prominent: prominent)) }
}

/// A group of rows, filled like the groups in Settings.
struct RowGroup<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.onGlass) private var onGlass
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // The fill is see-through, so a solid color under it keeps text readable on glass.
                if onGlass { shape.fill(Color(nsColor: .windowBackgroundColor)) }
                shape.fill(Color(nsColor: .quaternarySystemFill))
            }
            .overlay { if contrast == .increased { shape.strokeBorder(Color(nsColor: .separatorColor)) } }
    }
}

// MARK: Install

private struct InstallStep: View {
    @ObservedObject var flow: SetupFlow
    let close: () -> Void
    let version: String
    let showing: SetupInstaller.Location?
    @State private var location: SetupInstaller.Location?
    @State private var keepRunning = KeepRunning.state
    @State private var feedback: String?
    @State private var working = false

    var body: some View {
        StepLayout(flow: flow, heading: heading, detail: versions == nil ? detail : nil,
                   shield: versions == nil ? nil : .on) {
            if let versions {
                HStack(spacing: 12) {
                    Text(versions.installed).foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    Text(versions.new).fontWeight(.semibold)
                }
                .font(.system(size: 15)).monospacedDigit()
                .accessibilityElement()
                .accessibilityLabel("From version \(versions.installed) to version \(versions.new)")
                if let detail { StepDetail(text: detail, centered: true) }
            }
            if location == nil { ProgressView().controlSize(.small) }
            if location == .installHere, keepRunning != .on { KeepRunningButton() }
            if let feedback { FieldError(text: feedback) }
        } action: {
            switch location {
            case .copyToApplications:
                Button("Move to Applications", action: copy).glassButton(prominent: true).disabled(working)
            case .reopenInstalledCopy:
                Button("Open Clearpath in Applications") { Task { await reopen() } }
                    .glassButton(prominent: true).disabled(working)
            case .otherBuild(_, let newer):
                Button("Not now") {
                    close()
                    SetupInstaller.declineUpdate(installedRuns: !SetupInstaller.otherInstances().isEmpty) {
                        Quitting.quietly = true
                        NSApp.terminate(nil)
                    }
                }
                .disabled(working)
                Button(newer ? "Replace it" : "Update", action: update)
                    .glassButton(prominent: true).disabled(working)
            case .conflict:
                Button("Try again") { Task { await check() } }.glassButton(prominent: true)
            case .installHere:
                // While it isn't kept running, Done says so and offers the fix again.
                Button("Continue", action: flow.next).glassButton(prominent: true)
            case .unverified, nil:
                EmptyView()
            }
        }
        .onChange(of: location) { if case .otherBuild(_, false) = location { flow.updating = true } else { flow.updating = false } }
        .task { await check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            keepRunning = KeepRunning.state
        }
    }

    /// The version in Applications and this one, when this copy would replace it.
    private var versions: (installed: String, new: String)? {
        guard case .otherBuild(let installed, _) = location else { return nil }
        return (installed, version)
    }

    private var heading: String {
        switch location {
        case .copyToApplications, nil: return "Move Clearpath to Applications"
        case .reopenInstalledCopy: return "Clearpath is in Applications"
        case .otherBuild(_, false): return "A newer Clearpath is ready"
        case .otherBuild(_, true): return "A newer Clearpath is already in Applications"
        case .conflict: return "Something else is called Clearpath in Applications"
        case .unverified: return "This copy of Clearpath can’t be verified"
        case .installHere: return keepRunning == .on ? "Clearpath is installed" : "Keep Clearpath running"
        }
    }

    private var detail: String? {
        switch location {
        case nil: return "Checking where Clearpath is installed…"
        case .copyToApplications:
            return "It opens at login from there, and reopens if it’s quit. No administrator password is needed."
        case .reopenInstalledCopy: return "Open that copy to continue setup there."
        case .otherBuild(_, false):
            return "Your sites, requests and partners stay as they are. Clearpath is off for a few seconds, and your partners get one email about it."
        case .otherBuild(_, true):
            return "This one is older. Replace it only if you mean to go back to an older version."
        case .conflict:
            return "A different item already exists at Applications → Clearpath. Move it out of Applications, then click Try again."
        case .unverified: return "Build a fresh copy before installing."
        case .installHere:
            return keepRunning == .needsApproval
                ? "macOS needs your approval to open Clearpath at login and reopen it if it’s quit. Turn it on in Login Items."
                : "It opens at login, and reopens if it’s quit."
        }
    }

    private func check() async {
        if let showing { return location = showing }
        location = await Task.detached(priority: .userInitiated) { SetupInstaller.location() }.value
        keepRunning = KeepRunning.state
    }

    private func update() {
        guard !working else { return }
        working = true
        feedback = nil
        Task {
            feedback = await SetupInstaller.update()
            await check()
            working = false
        }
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
            Button("Continue", action: flow.next).glassButton(prominent: true)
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
            if let result = model.addResult { AddResultLine(result: result) }
            Text(SiteShortcuts.removalNote).foregroundStyle(.secondary)
        } action: {
            Button(SiteShortcuts.anyAdded(model) ? "Continue" : "Skip", action: flow.next)
                .glassButton(prominent: true)
        }
        .task {
            model.clearAddResult()
            await model.refresh()
        }
    }
}

// MARK: Partners

private struct PartnersStep: View {
    enum Path { case choose, connect, invite, solo }

    @ObservedObject var flow: SetupFlow
    @ObservedObject var model: PartnerModel
    let copy: PartnerCopy?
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
                Button("Continue", action: flow.next).glassButton(prominent: true)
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
                    .glassButton(prominent: true)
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
                    .glassButton(prominent: true)
                    .disabled(!(model.status.map { !$0.solo || $0.setup.complete } ?? false))
            }
        case .solo:
            StepLayout(flow: flow, heading: copy[.soloChoice], detail: copy[.soloWarning]) {
                Toggle(copy[.soloAcknowledge], isOn: $flow.soloAcknowledged).toggleStyle(.checkbox)
            } action: {
                Button("Continue", action: flow.next)
                    .glassButton(prominent: true)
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
    let installed: Bool
    let close: () -> Void
    let copy: PartnerCopy?
    @State private var finishError: String?

    var body: some View {
        StepLayout(flow: flow, heading: protection.report.headline, detail: detail, shield: .init(protection.report)) {
            if !problems.isEmpty {
                VStack(spacing: 8) {
                    ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                        ProblemRow(problem: problem, protection: protection, installed: installed)
                    }
                }
            }
            if let copy, case .ready(let status) = partners.phase, status.mail != .sending {
                RowGroup { MailWarning(mail: status.mail, copy: copy) }
            }
            RowGroup {
                keptRunning
                communityList
                if let line = DoneLines.partner(partners.phase, solo: flow.soloAcknowledged, copy: copy) {
                    check(line.text, done: line.done)
                }
            }
            Text(DoneLines.removal(paired: partners.phase != .unpaired, copy: copy))
                .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        } action: {
            VStack(alignment: .trailing, spacing: 4) {
                Button(copy?[.finish] ?? "Finish setup", action: finish)
                    .glassButton(prominent: true)
                    .disabled(!canFinish || partners.busy)
                if let finishError { FieldError(text: finishError) }
            }
        }
        .task { await partners.refresh() }
    }

    private var detail: String? {
        protection.report.isOn ? "Find Clearpath any time at the shield in your menu bar."
            : PanelSummary.sentence(protection.report, browsers: protection.browsers)
    }

    /// The problems the checklist below doesn't already show with their fix.
    private var problems: [ProtectionReport.Problem] {
        protection.report.problems.filter { ![.notKeptRunning, .communityListMissing, .blockListUnreadable].contains($0) }
    }

    @ViewBuilder private var keptRunning: some View {
        HStack {
            if !installed {
                check("Clearpath doesn’t run from Applications, so it won’t open at login or reopen", done: false)
            } else if protection.report.problems.contains(.notKeptRunning) {
                check(ProtectionReport.Problem.notKeptRunning.message, done: false)
                Spacer()
                KeepRunningButton(short: true)
            } else {
                check("Opens at login, and reopens if it’s quit", done: true)
            }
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
        } else if protection.report.problems.contains(.blockListUnreadable) {
            // Then even the user's own sites may not be blocked, and downloading the list again can't help.
            check(ProtectionReport.Problem.blockListUnreadable.message, done: false)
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
