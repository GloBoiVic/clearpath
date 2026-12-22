import AppKit
import ClearpathCore

/// When the user quits Clearpath, the partner service is told, and emails the accepted partners within
/// minutes. Logging out, restarting or shutting down sends nothing, and neither does a quit Clearpath
/// makes for its own reasons. Force Quit and crashes can't send anything: the next start reports them,
/// and a notice that couldn't be sent (see `RunTracker`), and the missed-check-in alert follows 24 hours
/// after the last check-in.
@MainActor
enum Quitting {
    /// Set before Clearpath quits for its own reasons: after Leave Clearpath, which told the service
    /// already, and when another copy takes over from this one.
    static var quietly = false

    /// How long a logout, restart or shutdown that macOS announced counts as under way. One that is
    /// cancelled stops counting after this, so a later quit tells the partners again.
    nonisolated static let sessionEndingWindow: Duration = .seconds(120)

    /// Whether this quit tells the partner service. `quitReason` is whether macOS's quit request
    /// gave a reason, which it does only when the user logs out, restarts or shuts down.
    nonisolated static func notifies(quitReason: Bool, poweringOffSince: ContinuousClock.Instant?,
                                     now: ContinuousClock.Instant, quietly: Bool) -> Bool {
        if quietly || quitReason { return false }
        if let poweringOffSince, now - poweringOffSince < sessionEndingWindow { return false }
        return true
    }

    /// When the login session last began to end: macOS announced it, or its quit request gave a reason.
    /// Read off the main thread when Clearpath is ended with a signal.
    nonisolated static let sessionEndingSince = Locked<ContinuousClock.Instant?>(nil)

    nonisolated static var sessionEnding: Bool {
        !notifies(quitReason: false, poweringOffSince: sessionEndingSince.value, now: .now, quietly: false)
    }

    /// Clearpath was asked to end with a signal. macOS does that when the login session ends, a moment
    /// after its quit request and without waiting for it, so that is recorded first. Activity Monitor's
    /// Quit, `kill` and turning Clearpath off in Login Items do it too: unless the session is ending,
    /// the partner service is told as for any quit.
    nonisolated static func endedBySignal(_ runs: RunTracker, sessionEnding: () -> Bool,
                                          send: () async -> QuitNotice) async {
        runs.endWithSession()
        // Lets the main thread see a quit request that arrived just before the signal.
        for _ in 0..<5 {
            if sessionEnding() { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // No logout, so until the service has the notice, this end is one to report.
        runs.endUnaccountedFor()
        if await send() != .notSent { runs.endAccountedFor() }
    }

    /// Whether the event that asked Clearpath to quit says the session is ending.
    static var quitReason: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication else { return false }
        return event.attributeDescriptor(forKeyword: kAEQuitReason) != nil
    }

    /// Reads the pairing, then makes the one bounded attempt. Without a store the pairing can't
    /// be read, which counts as not sent.
    nonisolated static func send(store: RuleStore?, allowLoopbackHTTP: Bool,
                                 stop: (id: UUID, complete: Bool)? = nil) async -> QuitNotice {
        let pairing = await Task.detached(priority: .userInitiated) {
            Result<PartnerPairing?, Error> {
                guard let store else { throw ClearpathError.failed("Clearpath can’t find its folder.") }
                return try store.partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP)
            }
        }.value
        return await QuitNotice.send(pairing, stop: stop)
    }
}
