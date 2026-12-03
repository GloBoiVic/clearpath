import AppKit
import Foundation

/// An app: one that macOS lists as able to open web addresses, or one that is running.
public struct AppIdentity: Equatable, Sendable {
    /// Nil when the app's bundle can't be read.
    public let bundleIdentifier: String?
    /// Where the app is. Nil for a running app that has no bundle.
    public let bundleURL: URL?
    public let name: String

    public init(bundleIdentifier: String?, bundleURL: URL?, name: String) {
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.name = name
    }
}

/// Browsers Clearpath can't check, or that it couldn't find out which.
public enum UncheckedBrowsers: Equatable, Sendable {
    /// macOS couldn't say which apps open web addresses. Never read as "none".
    case unknown
    /// Their names, sorted. Empty when there are none.
    case found([String])
}

/// Finds browsers Clearpath can't check. A browser is any app Launch Services lists as able to open
/// `http` or `https` addresses, except the supported browsers, which the monitor checks, and the link
/// forwarders below. Unreadable answers fail closed: an app whose bundle can't be read is a browser
/// named by its file, and an empty or missing list is `.unknown`.
public enum BrowserDetection {
    /// Apps that register for web addresses only to pass each link on to a browser the user picks.
    /// They never load the addresses they are handed, so a running one leaves nothing unchecked. Add an
    /// app here only after review confirms it never shows the pages it is handed. Matching is by bundle
    /// identifier alone, so an app that copies one of these identifiers isn't detected.
    public static let linkForwarders: [String: String] = [
        "com.sindresorhus.Velja": "Velja",
        "com.choosyosx.Choosy": "Choosy",
        "net.kassett.finicky": "Finicky",
        "com.browserosaurus": "Browserosaurus",
    ]

    /// Installed browsers Clearpath can't check.
    /// - Parameter webApps: what Launch Services lists for `http` and `https`, or nil when it couldn't say.
    public static func installed(webApps: [AppIdentity]?) -> UncheckedBrowsers {
        guard let webApps, !webApps.isEmpty else { return .unknown }
        return .found(names(webApps.filter(isUnchecked)))
    }

    /// Running browsers Clearpath can't check. A running app is a browser when Launch Services lists it,
    /// matched by bundle identifier or by location, or when it is on `Browser.unsupported`.
    public static func running(_ apps: [AppIdentity], webApps: [AppIdentity]?) -> UncheckedBrowsers {
        guard let webApps, !webApps.isEmpty else { return .unknown }
        let ids = Set(webApps.compactMap(\.bundleIdentifier))
        let locations = Set(webApps.compactMap { $0.bundleURL.map(location) })
        let browsers = apps.filter { app in
            if let id = app.bundleIdentifier, ids.contains(id) || Browser.unsupported[id] != nil { return true }
            if let url = app.bundleURL, locations.contains(location(url)) { return true }
            return false
        }
        return .found(names(browsers.filter(isUnchecked)))
    }

    /// Merges Launch Services' answers for `http` and `https`, one list of apps per scheme. Nil when any
    /// answer is empty: Safari is always registered, so an empty answer means macOS didn't answer.
    public static func merge(_ answers: [[AppIdentity]]) -> [AppIdentity]? {
        var found: [AppIdentity] = []
        var seen = Set<String>()
        for answer in answers {
            guard !answer.isEmpty else { return nil }
            for app in answer {
                let key = app.bundleURL.map(location) ?? app.bundleIdentifier ?? app.name
                if seen.insert(key).inserted { found.append(app) }
            }
        }
        return found.isEmpty ? nil : found
    }

    /// A path without a trailing slash or symbolic links, so both sources name a bundle the same way.
    private static func location(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static let supportedIds = Set(Browser.supported.map(\.bundleIdentifier))

    private static func isUnchecked(_ app: AppIdentity) -> Bool {
        guard let id = app.bundleIdentifier else { return true }
        return !supportedIds.contains(id) && linkForwarders[id] == nil
    }

    private static func names(_ apps: [AppIdentity]) -> [String] {
        Set(apps.map { app in app.bundleIdentifier.flatMap { Browser.unsupported[$0] } ?? app.name }).sorted()
    }
}

/// Reads Launch Services and the running apps on this Mac.
public enum LaunchServices {
    /// Apps registered to open `http` or `https` addresses, or nil when macOS returns no app for either scheme.
    /// Read on every refresh rather than cached, so a browser registered a moment ago is never missed.
    public static func webApps() -> [AppIdentity]? {
        var answers: [[AppIdentity]] = []
        for scheme in ["http", "https"] {
            // Launch Services matches on the scheme only. Nothing is loaded or looked up.
            guard let address = URL(string: "\(scheme)://example.com/") else { return nil }
            answers.append(NSWorkspace.shared.urlsForApplications(toOpen: address).map { url in
                AppIdentity(bundleIdentifier: Bundle(url: url)?.bundleIdentifier, bundleURL: url,
                            name: url.deletingPathExtension().lastPathComponent)
            })
        }
        return BrowserDetection.merge(answers)
    }

    public static func runningApps() -> [AppIdentity] {
        NSWorkspace.shared.runningApplications.map { app in
            AppIdentity(bundleIdentifier: app.bundleIdentifier, bundleURL: app.bundleURL,
                        name: app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "An app")
        }
    }

    /// Installed browsers Clearpath can't check, for **Set up protection**.
    public static func uncheckedInstalled() -> UncheckedBrowsers {
        BrowserDetection.installed(webApps: webApps())
    }

    /// Running browsers Clearpath can't check, for the shield.
    public static func uncheckedRunning() -> UncheckedBrowsers {
        BrowserDetection.running(runningApps(), webApps: webApps())
    }
}
