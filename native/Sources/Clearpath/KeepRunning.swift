import AppKit
import ClearpathCore
import os
import ServiceManagement
import SwiftUI

/// Keeps Clearpath running once it's in Applications. macOS opens it at login and again within
/// seconds whenever it ends, through a launch agent inside the app that the user can turn off in
/// System Settings → General → Login Items & Extensions.
///
/// Only the copy macOS starts this way comes back, so a copy opened any other way hands over to it.
/// That copy says in the run record that it is the one, and no other copy is taken for it.
@MainActor
enum KeepRunning {
    nonisolated static let label = "io.clearpath.Clearpath.keep-running"
    nonisolated static let settingsPath = "System Settings → General → Login Items & Extensions"
    /// Tells a copy opened in Applications that macOS's registration points elsewhere.
    nonisolated static let registerAgain = "--register-again"
    /// Set by the copy that hands over, so the one that takes over goes on with setup.
    nonisolated static let continueSetupKey = "continueSetup"
    /// What this process exits with so that macOS opens it again. Zero means it shouldn't.
    nonisolated static let reopenExitCode: Int32 = 1

    /// Where macOS's copy says that it runs. Set at launch, before anything hands over.
    static var store: RuleStore?

    enum State: Equatable {
        case on, needsApproval, off
    }

    private nonisolated static var agent: SMAppService { .agent(plistName: "\(label).plist") }

    /// macOS started this process to keep Clearpath running, so it comes back when this one ends.
    nonisolated static let startedByMacOS = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label

    nonisolated static var state: State {
        switch agent.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        default: return .off
        }
    }

    /// Whether Clearpath comes back when it is quit: macOS started this process and the user hasn't
    /// turned that off since. Before setup is finished or the Mac is paired, a copy outside Applications isn't installed
    /// yet, so nothing is expected of it. After that, one that runs from elsewhere doesn't come back.
    nonisolated static func comesBack(installed: Bool, setUp: Bool, startedByMacOS: Bool, state: State) -> Bool {
        installed ? startedByMacOS && state == .on : !setUp
    }

    /// Turns it on. A copy macOS didn't start then quits once the one macOS starts is running. Returns
    /// false when macOS refused or didn't start one, and this copy stays, protects the Mac and says so.
    /// `again` when macOS's registration is known to point to another copy.
    static func turnOnAndHandOver(again: Bool = false) async -> Bool {
        guard SetupInstaller.runningFromApplications else { return false }
        if startedByMacOS {
            if state != .on { try? agent.register() }
            return state == .on
        }
        let taken = await handOver(on: state == .on, again: again, takenOver: { await takenOver(within: .seconds(8)) }) { on in
            // Registered but not started, for example after the app was replaced: register again.
            if on { try? await agent.unregister() }
            do { try agent.register(); return true } catch { return false }
        }
        return taken ? makeWay() : false
    }

    /// Registers at most once, so a macOS that keeps starting another copy can't keep this from
    /// ending with a Clearpath that runs. Returns whether macOS's copy took over.
    static func handOver(on: Bool, again: Bool, takenOver: () async -> Bool,
                         register: (_ on: Bool) async -> Bool) async -> Bool {
        if on, !again, await takenOver() { return true }
        guard await register(on) else { return false }
        return await takenOver()
    }

    /// Makes way for macOS's copy if it runs, without registering anything.
    static func makeWayIfKeptCopyRuns() -> Bool {
        store?.keptCopyRuns() == true ? makeWay() : false
    }

    /// What a copy does that macOS started from outside Applications.
    enum WrongCopy: Equatable {
        case openInstalled, leaveInstalledRunning, unregister

        init(installedIsClearpath: Bool, installedRuns: Bool) {
            self = !installedIsClearpath ? .unregister : installedRuns ? .leaveInstalledRunning : .openInstalled
        }
    }

    /// macOS finds the app to start by its identifier, so with another Clearpath on the disk, such as
    /// a build, a download or one in the Trash, it can start that one. It opens the copy in
    /// Applications, which registers itself again, unless one already runs there, and ends. Without
    /// one there, Clearpath isn't installed any more, so it only stops macOS from starting it.
    static func startInstalledCopyInstead() async {
        switch WrongCopy(installedIsClearpath: SetupInstaller.installedIsClearpath,
                         installedRuns: !SetupInstaller.otherInstances().isEmpty) {
        case .leaveInstalledRunning:
            break
        case .openInstalled:
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = [registerAgain]
            _ = try? await NSWorkspace.shared.openApplication(at: SetupInstaller.destination, configuration: configuration)
        case .unregister:
            unregisterFromThisCopy()
        }
        _ = makeWay()
    }

    /// The copy macOS started carries on, so this isn't the user quitting Clearpath.
    private static func makeWay() -> Bool {
        Quitting.quietly = true
        NSApp.terminate(nil)
        return true
    }

    private nonisolated static let endSignal = OSAllocatedUnfairLock<DispatchSourceSignal?>(uncheckedState: nil)

    /// Runs `ended` when macOS asks Clearpath to end with a signal, then ends. Off the main thread,
    /// which may be busy with a quit request that came just before.
    static func onEndSignal(_ ended: @escaping @Sendable () async -> Void) {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue(label: "io.clearpath.end", qos: .userInteractive))
        source.setEventHandler {
            Task.detached(priority: .userInitiated) {
                await ended()
                _exit(reopenExitCode)
            }
        }
        source.resume()
        endSignal.withLock { $0 = source }
    }

    /// Waits for macOS's copy to say that it runs.
    private static func takenOver(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if store?.keptCopyRuns() == true { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    /// Versions before this one opened at login as an ordinary login item. Both would open two copies.
    nonisolated static func removeOldLoginItem() {
        if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
            try? SMAppService.mainApp.unregister()
        }
    }

    /// For Leave Clearpath, as its last step: macOS asks the process it started to end, so this one
    /// ignores that and has the agent's exit time to show its last message.
    /// Returns whether nothing is left that opens Clearpath.
    nonisolated static func turnOff() -> Bool {
        removeOldLoginItem()
        unregisterFromThisCopy()
        return state == .off
    }

    /// For the copy macOS started itself. The asynchronous `unregister` would wait for this process to
    /// end, and macOS's request to end is ignored so that this one can finish.
    private nonisolated static func unregisterFromThisCopy() {
        endSignal.withLock { $0?.cancel(); $0 = nil }
        signal(SIGTERM, SIG_IGN)
        if state != .off { try? agent.unregister() }
    }

    /// Lets signals end this process again, when Leave Clearpath left steps for the user.
    nonisolated static func stopIgnoringEndSignal() {
        signal(SIGTERM, SIG_DFL)
    }
}

/// A value two threads share.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}

/// The fix for a Clearpath that won't come back when it is quit: macOS's settings when the user
/// turned it off there, and otherwise a button that turns it on.
struct KeepRunningButton: View {
    /// A shorter label where the row beside it already says what is wrong.
    var short = false
    /// Set where the caller has more room for the error than beside the button.
    var failure: Binding<Bool>?
    @State private var state = KeepRunning.state
    @State private var working = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if state == .needsApproval {
                Button(short ? "Turn on…" : "Open Login Items Settings", action: SMAppService.openSystemSettingsLoginItems)
            } else {
                Button(short ? "Turn on" : "Keep Clearpath running", action: turnOn).disabled(working)
            }
            if failed, failure == nil { FieldError(text: Self.failed) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state = KeepRunning.state
        }
    }

    static let failed = "Clearpath couldn’t turn this on. Try again."

    private func turnOn() {
        working = true
        failed = false
        Task {
            if await !KeepRunning.turnOnAndHandOver() { failed = KeepRunning.state != .needsApproval }
            failure?.wrappedValue = failed
            state = KeepRunning.state
            working = false
        }
    }
}
