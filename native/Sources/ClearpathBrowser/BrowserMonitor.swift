import AppKit
import ClearpathCore
import Foundation

public enum BrowserStatus: Equatable, Sendable {
    case notInstalled
    case notRunning
    /// Running, but not scanned yet.
    case checking
    /// Automation permission hasn't been asked for yet.
    case needsPermission
    case denied
    case protected
    case failing(String)

    static let stoppedChecking = "Clearpath stopped checking it"

    static func current(_ status: BrowserStatus, finished: TimeInterval?, now: TimeInterval,
                        staleAfter: TimeInterval) -> BrowserStatus {
        guard status == .protected else { return status }
        guard let finished, now - finished <= staleAfter else { return .failing(stoppedChecking) }
        return status
    }
}

/// Watches the supported browsers and sends blocked tabs to the block page.
///
/// The frontmost supported browser is scanned when it becomes frontmost and then every
/// `frontmostInterval`; other running supported browsers every `backgroundInterval`. All Apple Events
/// go through one worker thread, one at a time. Tab URLs exist only inside one scan.
///
/// Use it from the main thread.
public final class BrowserMonitor {
    public let frontmostInterval: TimeInterval
    public let backgroundInterval: TimeInterval
    public var onStatus: ((Browser, BrowserStatus) -> Void)?

    private(set) var statuses: [Browser: BrowserStatus] = [:]

    private let blockPageAddress: String
    private let browsers: [Browser]
    private let worker = AppleEventWorker()
    private var decision: TabDecision                       // worker thread only after init
    private var adapters: [Browser: BrowserAdapter] = [:]   // worker thread only
    private var tracker = RedirectTracker()                 // worker thread only
    private var lastScan: [Browser: TimeInterval] = [:]
    /// When each browser's last scan finished. A protected browser whose scans stop is not protected.
    private var lastFinished: [Browser: TimeInterval] = [:]
    private var busy = false
    private var screensAsleep = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    public init(decision: TabDecision, browsers: [Browser] = Browser.supported,
                frontmostInterval: TimeInterval = 0.5, backgroundInterval: TimeInterval = 5) {
        self.decision = decision
        self.blockPageAddress = decision.blockPage.absoluteString
        self.browsers = browsers
        self.frontmostInterval = frontmostInterval
        self.backgroundInterval = backgroundInterval
        worker.start()
    }

    /// Replaces the block list. Scans already queued finish with the old one.
    public func update(policy: Policy) {
        worker.enqueue { [weak self] in
            guard let self else { return }
            self.decision = TabDecision(policy: policy, blockPage: self.decision.blockPage)
        }
    }

    /// The browser's status now. A browser shown as protected whose last scan finished longer ago
    /// than three background intervals plus five seconds (20 seconds by default) is reported as
    /// failing, so a stuck scan or a stopped timer never leaves a stale "protected".
    public func status(of browser: Browser) -> BrowserStatus {
        let status = statuses[browser] ?? .notRunning
        guard status == .protected, !screensAsleep else { return status }
        let now = ProcessInfo.processInfo.systemUptime
        return BrowserStatus.current(status, finished: lastFinished[browser], now: now,
                                     staleAfter: backgroundInterval * 3 + 5)
    }

    /// Call on the main thread.
    public func start() {
        for browser in browsers {
            let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleIdentifier) != nil
            update(browser, installed ? .notRunning : .notInstalled)
        }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let browser = self.browsers.first(where: { $0.bundleIdentifier == app.bundleIdentifier }) else { return }
            self.lastScan[browser] = nil
            self.tick()
        })
        observers.append(center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = true
        })
        observers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.screensAsleep = false
            // Scans paused during sleep; give them one interval to resume before calling them stale.
            let now = ProcessInfo.processInfo.systemUptime
            for browser in self.lastFinished.keys { self.lastFinished[browser] = now }
            self.tick()
        })
        timer = Timer.scheduledTimer(withTimeInterval: frontmostInterval, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    /// Asks macOS for Automation permission for one browser. The prompt appears only while the browser runs.
    public func requestPermission(_ browser: Browser) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = AutomationPermission.check(browser, ask: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastScan[browser] = nil
                self.tick()
            }
        }
    }

    private func tick() {
        guard !screensAsleep else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        var due: [Browser] = []
        for browser in browsers {
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleIdentifier).isEmpty else {
                if statuses[browser] != .notInstalled { update(browser, .notRunning) }
                lastScan[browser] = nil
                lastFinished[browser] = nil
                continue
            }
            // Marked before the busy check, so a browser opened during a scan never reads as not open.
            if statuses[browser] == .notRunning || statuses[browser] == .notInstalled { update(browser, .checking) }
            if busy { continue }
            let interval = browser.bundleIdentifier == front ? frontmostInterval : backgroundInterval
            if let last = lastScan[browser], now - last < interval * 0.9 { continue }
            due.append(browser)
        }
        guard !due.isEmpty else { return }
        busy = true
        for browser in due { lastScan[browser] = now }
        worker.enqueue { [weak self] in
            guard let self else { return }
            var results: [(Browser, BrowserStatus)] = []
            for browser in due { results.append((browser, self.scan(browser))) }
            DispatchQueue.main.async {
                let finished = ProcessInfo.processInfo.systemUptime
                for (browser, result) in results {
                    // A browser that answers "not running" while macOS still lists it isn't checked.
                    let running = !NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleIdentifier).isEmpty
                    let status: BrowserStatus = result == .notRunning && running ? .checking : result
                    self.lastFinished[browser] = finished
                    self.update(browser, status)
                }
                self.busy = false
            }
        }
    }

    /// Worker thread only.
    private func scan(_ browser: Browser) -> BrowserStatus {
        // Never send an Apple Event that would raise a consent prompt from the scan loop: the
        // prompt would block every browser's scan until answered. Ask only through requestPermission.
        switch AutomationPermission.check(browser, ask: false) {
        case .notAsked: return .needsPermission
        case .denied: return .denied
        case .browserNotRunning: return .notRunning
        case .granted, .unknown: break
        }
        let adapter = adapters[browser] ?? BrowserAdapter(browser: browser)
        adapters[browser] = adapter
        do {
            let tabs = try adapter.snapshot()
            var seen = Set<TabKey>()
            for tab in tabs {
                seen.insert(tab.key)
                switch decision.verdict(for: tab.url) {
                case .block:
                    let now = ProcessInfo.processInfo.systemUptime
                    guard tracker.shouldRedirect(tab.key, now: now) else { continue }
                    tracker.recordAttempt(tab.key, now: now)
                    // A tab that changed in between is left alone and checked again next scan.
                    _ = try adapter.redirect(tab, to: blockPageAddress)
                case .allow, .ignore:
                    tracker.clear(tab.key)
                case .blockPage:
                    break
                }
            }
            tracker.retain(seen)
            return .protected
        } catch let failure as ScriptFailure {
            if failure.isDenied { return .denied }
            if failure.needsConsent { return .needsPermission }
            if failure.isNotRunning { return .notRunning }
            // Only the error number: an AppleScript message can quote a value, such as a tab's address.
            return .failing(failure.isTimeout ? "\(browser.name) didn’t answer in time" : "AppleScript error \(failure.number)")
        } catch {
            return .failing("an unexpected error")
        }
    }

    private func update(_ browser: Browser, _ status: BrowserStatus) {
        guard statuses[browser] != status else { return }
        statuses[browser] = status
        onStatus?(browser, status)
    }
}
