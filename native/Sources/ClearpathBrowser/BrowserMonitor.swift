import AppKit
import Foundation

public enum BrowserStatus: Equatable, Sendable {
    case notInstalled
    case notRunning
    /// Automation permission hasn't been asked for yet.
    case needsPermission
    case denied
    case protected
    case failing(String)
}

/// What the monitor did, for status and timing measurements. It never carries a URL or a domain.
public struct MonitorEvent: Sendable {
    public enum Kind: Sendable {
        case scanned(tabs: Int, milliseconds: Double)
        case blockedSeen
        case redirect(RedirectResult, milliseconds: Double)
    }

    public let time: Date
    public let browser: Browser
    public let mode: WindowMode
    public let kind: Kind
}

/// Watches the supported browsers and sends blocked tabs to the block page.
///
/// The frontmost supported browser is scanned when it becomes frontmost and then every
/// `frontmostInterval`; other running supported browsers every `backgroundInterval`. All Apple Events
/// go through one worker thread, one at a time. Tab URLs exist only inside one scan.
public final class BrowserMonitor {
    public var frontmostInterval: TimeInterval
    public var backgroundInterval: TimeInterval
    public var onStatus: ((Browser, BrowserStatus) -> Void)?
    public var onEvent: ((MonitorEvent) -> Void)?

    public private(set) var statuses: [Browser: BrowserStatus] = [:]

    private let decision: TabDecision
    private let blockPageAddress: String
    private let browsers: [Browser]
    private let worker = AppleEventWorker()
    private var adapters: [Browser: BrowserAdapter] = [:]   // worker thread only
    private var tracker = RedirectTracker()                 // worker thread only
    private var lastScan: [Browser: TimeInterval] = [:]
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
            self?.screensAsleep = false
            self?.tick()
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
        guard !busy, !screensAsleep else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        var due: [Browser] = []
        for browser in browsers where statuses[browser] != .notInstalled {
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleIdentifier).isEmpty else {
                update(browser, .notRunning)
                lastScan[browser] = nil
                continue
            }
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
                for (browser, status) in results { self.update(browser, status) }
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
            let started = Date()
            let tabs = try adapter.snapshot()
            emit(browser, .unknown, .scanned(tabs: tabs.count, milliseconds: Date().timeIntervalSince(started) * 1000))
            var seen = Set<TabKey>()
            for tab in tabs {
                seen.insert(tab.key)
                switch decision.verdict(for: tab.url) {
                case .block:
                    let now = ProcessInfo.processInfo.systemUptime
                    emit(browser, tab.mode, .blockedSeen)
                    guard tracker.shouldRedirect(tab.key, now: now) else { continue }
                    tracker.recordAttempt(tab.key, now: now)
                    let redirectStarted = Date()
                    let result = try adapter.redirect(tab, to: blockPageAddress)
                    emit(browser, tab.mode, .redirect(result, milliseconds: Date().timeIntervalSince(redirectStarted) * 1000))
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
            return .failing(failure.isTimeout ? "\(browser.name) didn’t answer in time" : failure.description)
        } catch {
            return .failing(String(describing: error))
        }
    }

    private func emit(_ browser: Browser, _ mode: WindowMode, _ kind: MonitorEvent.Kind) {
        guard let onEvent else { return }
        let event = MonitorEvent(time: Date(), browser: browser, mode: mode, kind: kind)
        DispatchQueue.main.async { onEvent(event) }
    }

    private func update(_ browser: Browser, _ status: BrowserStatus) {
        guard statuses[browser] != status else { return }
        statuses[browser] = status
        onStatus?(browser, status)
    }
}
