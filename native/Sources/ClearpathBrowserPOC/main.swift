import AppKit
import ClearpathBrowser
import ClearpathCore
import Foundation

// Feasibility proof of concept: watch Safari, Chrome and Brave through Apple Events and send tabs on
// blocked domains to a bundled block page. No URL is stored or sent anywhere.
//
//   ClearpathBrowserPOC.app/Contents/MacOS/clearpath-browser-poc --policy FILE
//       [--frontmost-interval SECONDS] [--background-interval SECONDS] [--timing-log FILE]
//
// --timing-log is for measurements only: it records times, browser, window mode and results,
// never a URL or domain. Times of blocked visits, including in private windows, are still personal
// data, so it is off unless asked for, and it refuses to overwrite an existing file.

struct Options {
    var policy: String?
    var frontmostInterval: TimeInterval = 0.5
    var backgroundInterval: TimeInterval = 5
    var timingLog: String?
    var race: String?
    var raceSteps = 500

    init(_ arguments: [String]) {
        var iterator = arguments.dropFirst().makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--policy": policy = iterator.next()
            case "--frontmost-interval": frontmostInterval = iterator.next().flatMap(TimeInterval.init) ?? frontmostInterval
            case "--background-interval": backgroundInterval = iterator.next().flatMap(TimeInterval.init) ?? backgroundInterval
            case "--timing-log": timingLog = iterator.next()
            case "--race": race = iterator.next()
            case "--race-steps": raceSteps = min(5000, max(1, iterator.next().flatMap(Int.init) ?? raceSteps))
            default: break
            }
        }
    }
}

final class TimingLog {
    private let handle: FileHandle

    /// Creates a new file only: an existing file at the path is never overwritten.
    init?(path: String) {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func write(_ event: MonitorEvent) {
        let time = String(format: "%.3f", event.time.timeIntervalSince1970)
        let detail: String
        switch event.kind {
        case .scanned(let tabs, let ms): detail = "event=scan tabs=\(tabs) ms=\(String(format: "%.1f", ms))"
        case .blockedSeen: detail = "event=blocked-seen"
        case .redirect(let result, let ms): detail = "event=redirect result=\(result.rawValue) ms=\(String(format: "%.1f", ms))"
        }
        handle.write(Data("t=\(time) browser=\(event.browser.name) mode=\(event.mode.rawValue) \(detail)\n".utf8))
    }
}

final class StatusMenu: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let monitor: BrowserMonitor?
    private let problem: String?

    init(monitor: BrowserMonitor?, problem: String?) {
        self.monitor = monitor
        self.problem = problem
        super.init()
        item.button?.title = "CP"
        rebuild()
    }

    func rebuild() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Clearpath browser POC", action: nil, keyEquivalent: "")
        if let problem {
            menu.addItem(withTitle: problem, action: nil, keyEquivalent: "")
        }
        var allProtected = problem == nil
        for browser in Browser.supported {
            let status = monitor?.statuses[browser] ?? .notInstalled
            menu.addItem(withTitle: "\(browser.name): \(Self.describe(status))", action: nil, keyEquivalent: "")
            switch status {
            case .needsPermission:
                allProtected = false
                let ask = NSMenuItem(title: "Allow checking \(browser.name)…", action: #selector(askPermission(_:)), keyEquivalent: "")
                ask.target = self
                ask.representedObject = browser.bundleIdentifier
                menu.addItem(ask)
            case .denied:
                allProtected = false
                let open = NSMenuItem(title: "Open Automation settings…", action: #selector(openSettings), keyEquivalent: "")
                open.target = self
                menu.addItem(open)
            case .failing:
                allProtected = false
            case .protected, .notRunning, .notInstalled:
                break
            }
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        item.button?.title = allProtected ? "CP" : "CP!"
    }

    static func describe(_ status: BrowserStatus) -> String {
        switch status {
        case .notInstalled: return "not installed"
        case .notRunning: return "not running"
        case .needsPermission: return "needs Automation permission"
        case .denied: return "Automation permission denied, not protected"
        case .protected: return "protected"
        case .failing(let reason): return "can’t check, not protected (\(reason))"
        }
    }

    @objc private func askPermission(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let browser = Browser.supported.first(where: { $0.bundleIdentifier == id }) else { return }
        monitor?.requestPermission(browser)
    }

    @objc private func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }
}

let options = Options(CommandLine.arguments)

if let race = options.race {
    // Test-only driver for the wrong-tab measurement. See RaceDriver.swift.
    exit(RaceDriver.run(browserName: race, steps: options.raceSteps))
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

var monitor: BrowserMonitor?
var problem: String?
var log: TimingLog?
if let path = options.timingLog {
    log = TimingLog(path: path)
    if log == nil { FileHandle.standardError.write(Data("timing log not created: the file exists or can't be written\n".utf8)) }
}

if let blockPage = Bundle.main.url(forResource: "blocked", withExtension: "html") {
    do {
        guard let policyPath = options.policy else { throw PolicyError.invalidSchema }
        let started = Date()
        let policy = try Policy(file: URL(fileURLWithPath: policyPath))
        let loadMs = Date().timeIntervalSince(started) * 1000
        FileHandle.standardError.write(Data("policy loaded: \(policy.adult.count + policy.custom.count) rules in \(String(format: "%.0f", loadMs)) ms\n".utf8))
        monitor = BrowserMonitor(decision: TabDecision(policy: policy, blockPage: blockPage),
                                 frontmostInterval: options.frontmostInterval,
                                 backgroundInterval: options.backgroundInterval)
    } catch {
        problem = "No valid policy, nothing is blocked"
    }
} else {
    problem = "Block page missing, nothing is blocked"
}

let menu = StatusMenu(monitor: monitor, problem: problem)
// Ask macOS once per run for each browser it hasn't asked about, when that browser is running.
var asked = Set<Browser>()
monitor?.onStatus = { browser, status in
    menu.rebuild()
    if status == .needsPermission, !asked.contains(browser) {
        asked.insert(browser)
        monitor?.requestPermission(browser)
    }
}
monitor?.onEvent = { event in log?.write(event) }
monitor?.start()
app.run()
