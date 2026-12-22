/// What the menu bar says about protection. It is on only when every running supported browser is
/// being checked, no unsupported browser is running, and the full block list is loaded.
public struct ProtectionReport: Equatable, Sendable {
    public enum Problem: Equatable, Sendable {
        case appIncomplete
        case blockListUnreadable
        case communityListMissing
        case checking(Browser)
        case needsPermission(Browser)
        case denied(Browser)
        case notChecking(Browser, String)
        case unsupported(String)
        /// macOS couldn't say which running apps are browsers.
        case browsersUnknown
        /// macOS won't open Clearpath again when it is quit or stops.
        case notKeptRunning

        public var message: String {
            switch self {
            case .appIncomplete:
                return "This copy of Clearpath is missing its block page, so nothing is blocked. Install Clearpath again."
            case .blockListUnreadable:
                return "Clearpath can’t read your block list, so blocking may be out of date or off."
            case .communityListMissing:
                return "The community blocklist hasn’t loaded yet. Only the sites you added are blocked."
            case .checking(let browser):
                return "Checking \(browser.name)…"
            case .needsPermission(let browser):
                return "Allow Clearpath to check \(browser.name)’s tabs."
            case .denied(let browser):
                return "\(browser.name) isn’t protected. Turn on Clearpath for \(browser.name) in System Settings → Privacy & Security → Automation."
            case .notChecking(let browser, let reason):
                return "\(browser.name) isn’t protected: \(reason)."
            case .unsupported(let name):
                return "\(name) is open, and Clearpath can’t check it."
            case .browsersUnknown:
                return "Clearpath can’t tell which browsers are open."
            case .notKeptRunning:
                return "Clearpath won’t reopen if it’s quit."
            }
        }
    }

    public let problems: [Problem]

    public var isOn: Bool { problems.isEmpty }

    /// Only first checks are outstanding.
    public var isChecking: Bool {
        !problems.isEmpty && problems.allSatisfy { if case .checking = $0 { return true } else { return false } }
    }

    public var headline: String {
        if problems.isEmpty { return "Protection is on" }
        return isChecking ? "Checking protection…" : "Protection is incomplete"
    }

    public init(problems: [Problem]) {
        self.problems = problems
    }

    /// - Parameters:
    ///   - blockPageAvailable: the app bundle has its block page; without it nothing can be redirected.
    ///   - blockListReadable: the block list loaded; when false, blocking may be out of date or off.
    ///   - communityListLoaded: the community list has loaded at least once.
    ///   - uncheckedRunning: running browsers Clearpath can't check, or `.unknown` when macOS couldn't say.
    ///   - keptRunning: Clearpath comes back when it is quit, or isn't installed yet.
    public init(browsers: [(Browser, BrowserStatus)], blockPageAvailable: Bool, blockListReadable: Bool,
                communityListLoaded: Bool, uncheckedRunning: UncheckedBrowsers, keptRunning: Bool) {
        var problems: [Problem] = []
        if !blockPageAvailable { problems.append(.appIncomplete) }
        if !blockListReadable { problems.append(.blockListUnreadable) }
        if blockListReadable && !communityListLoaded { problems.append(.communityListMissing) }
        for (browser, status) in browsers {
            switch status {
            case .notInstalled, .notRunning, .protected: break
            case .checking: problems.append(.checking(browser))
            case .needsPermission: problems.append(.needsPermission(browser))
            case .denied: problems.append(.denied(browser))
            case .failing(let reason): problems.append(.notChecking(browser, reason))
            }
        }
        switch uncheckedRunning {
        case .unknown: problems.append(.browsersUnknown)
        case .found(let names): problems += names.sorted().map(Problem.unsupported)
        }
        if !keptRunning { problems.append(.notKeptRunning) }
        self.problems = problems
    }
}
