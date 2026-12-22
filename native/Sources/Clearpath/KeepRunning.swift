import AppKit
import os
import ServiceManagement
import SwiftUI

/// Keeps Clearpath running once it's in Applications. macOS opens it at login and again within
/// seconds whenever it ends, through a launch agent inside the app that the user can turn off in
/// System Settings → General → Login Items & Extensions.
///
/// Only the copy macOS starts this way comes back, so a copy opened any other way hands over to it.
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
    /// turned that off since. Outside Applications Clearpath isn't installed, so nothing is expected.
    nonisolated static func comesBack(installed: Bool, startedByMacOS: Bool, state: State) -> Bool {
        !installed || (startedByMacOS && state == .on)
    }

    /// Turns it on. A copy macOS didn't start then quits once the one macOS starts is running. Returns
    /// false when macOS refused or didn't start one, and this copy stays.
    static func turnOnAndHandOver() async -> Bool {
        guard SetupInstaller.runningFromApplications else { return false }
        if startedByMacOS {
            if state != .on { try? agent.register() }
            return state == .on
        }
        let again = ProcessInfo.processInfo.arguments.contains(registerAgain)
        if state == .on, !again, await takenOver(within: .seconds(8)) { return makeWay() }
        // Registered but not started, for example after the app was replaced: register again.
        if state == .on { try? await agent.unregister() }
        do { try agent.register() } catch { return false }
        return await takenOver(within: .seconds(8)) ? makeWay() : false
    }

    /// macOS finds the app to start by its identifier, so with another Clearpath on the disk, such as
    /// a build, a download or one in the Trash, it can start that one. It opens the copy in
    /// Applications, which registers itself again, and ends. Without one there, Clearpath isn't
    /// installed any more, so it only stops macOS from starting it.
    static func startInstalledCopyInstead() async {
        if FileManager.default.fileExists(atPath: SetupInstaller.destination.path) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = [registerAgain]
            _ = try? await NSWorkspace.shared.openApplication(at: SetupInstaller.destination, configuration: configuration)
        } else {
            signal(SIGTERM, SIG_IGN)
            try? await agent.unregister()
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

    /// Waits for another copy from Applications to run. That one is macOS's.
    private static func takenOver(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if !SetupInstaller.otherInstances().isEmpty { return true }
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
        endSignal.withLock { $0?.cancel(); $0 = nil }
        signal(SIGTERM, SIG_IGN)
        if state != .off { try? agent.unregister() }
        return state == .off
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
    @State private var state = KeepRunning.state
    @State private var working = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if state == .needsApproval {
                Button("Open Login Items Settings", action: SMAppService.openSystemSettingsLoginItems)
            } else {
                Button("Keep Clearpath running", action: turnOn).disabled(working)
            }
            if failed { FieldError(text: "Clearpath couldn’t turn this on. Try again.") }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state = KeepRunning.state
        }
    }

    private func turnOn() {
        working = true
        failed = false
        Task {
            if await !KeepRunning.turnOnAndHandOver() { failed = KeepRunning.state != .needsApproval }
            state = KeepRunning.state
            working = false
        }
    }
}
