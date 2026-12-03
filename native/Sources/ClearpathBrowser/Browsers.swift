import Foundation

/// A supported browser and the AppleScript that reads and redirects its tabs.
///
/// The adapter and registry shape follows AppJail (MIT, Semih Aslan); the scripts are Clearpath's own.
public struct Browser: Sendable, Hashable {
    public enum Family: Sendable { case safari, chromium }

    public let name: String
    public let bundleIdentifier: String
    public let family: Family

    public static let safari = Browser(name: "Safari", bundleIdentifier: "com.apple.Safari", family: .safari)
    public static let chrome = Browser(name: "Chrome", bundleIdentifier: "com.google.Chrome", family: .chromium)
    public static let brave = Browser(name: "Brave", bundleIdentifier: "com.brave.Browser", family: .chromium)
    public static let edge = Browser(name: "Edge", bundleIdentifier: "com.microsoft.edgemac", family: .chromium)
    public static let vivaldi = Browser(name: "Vivaldi", bundleIdentifier: "com.vivaldi.Vivaldi", family: .chromium)

    public static let supported: [Browser] = [.safari, .chrome, .brave, .edge, .vivaldi]

    /// The script for this browser. The bundle identifier is a fixed constant from the list above, the
    /// only value placed in the source; page URLs are passed to the handlers as parameters.
    var scriptSource: String {
        precondition(bundleIdentifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." })
        let app = "application id \"\(bundleIdentifier)\""
        switch family {
        case .safari: return Self.safariScript(app)
        case .chromium: return Self.chromiumScript(app)
        }
    }

    // Every handler checks `is running` so a script never launches the browser, and bounds each
    // Apple Event with a timeout. Errors are passed up, never read as "no tabs"; the only exception is
    // a window that closed mid-scan (-1728, -1719). Windows are addressed by id, never by index,
    // because their order changes.

    private static func chromiumScript(_ app: String) -> String {
        """
        on snapshot()
            set rows to {}
            if \(app) is running then
                with timeout of 2 seconds
                    tell \(app)
                        set windowIds to id of every window
                        repeat with windowRef in windowIds
                            set windowId to contents of windowRef
                            try
                                set windowMode to mode of window id windowId
                                -- One event for all tabs: separate id and URL reads could pair a URL with the wrong id.
                                set tabRecords to properties of every tab of window id windowId
                                repeat with tabRecord in tabRecords
                                    set tabURL to URL of tabRecord
                                    if tabURL is missing value then set tabURL to ""
                                    set end of rows to {windowId, id of tabRecord, windowMode as text, tabURL as text}
                                end repeat
                            on error errorMessage number errorNumber
                                -- Only a window that closed during the scan is skipped. Anything else fails the
                                -- whole scan, so the browser is never reported protected with unchecked tabs.
                                if errorNumber is not -1728 and errorNumber is not -1719 then error errorMessage number errorNumber
                            end try
                        end repeat
                    end tell
                end timeout
            end if
            return rows
        end snapshot

        on redirectTab(windowId, tabId, expectedURL, blockPageURL)
            if \(app) is running then
                with timeout of 2 seconds
                    tell \(app)
                        try
                            set currentURL to URL of tab id tabId of window id windowId
                        on error errorMessage number errorNumber
                            if errorNumber is -1712 or errorNumber is -1743 then error errorMessage number errorNumber
                            return "gone"
                        end try
                        if currentURL is missing value then return "changed"
                        considering case
                            if (currentURL as text) is not expectedURL then return "changed"
                        end considering
                        -- Not atomic: the tab can navigate between the read above and this write.
                        set URL of tab id tabId of window id windowId to blockPageURL
                        return "redirected"
                    end tell
                end timeout
            end if
            return "notRunning"
        end redirectTab

        on probe()
            if \(app) is running then
                with timeout of 2 seconds
                    tell \(app) to return count of windows
                end timeout
            end if
            return -1
        end probe
        """
    }

    private static func safariScript(_ app: String) -> String {
        """
        on snapshot()
            set rows to {}
            if \(app) is running then
                with timeout of 2 seconds
                    tell \(app)
                        set windowIds to id of every window
                        repeat with windowRef in windowIds
                            set windowId to contents of windowRef
                            try
                                set tabURLs to URL of every tab of window id windowId
                                set tabIndex to 0
                                repeat with urlRef in tabURLs
                                    set tabIndex to tabIndex + 1
                                    set tabURL to contents of urlRef
                                    if tabURL is missing value then set tabURL to ""
                                    set end of rows to {windowId, tabIndex, "unknown", tabURL as text}
                                end repeat
                            on error errorMessage number errorNumber
                                -- Only a window that closed during the scan is skipped. Anything else fails the
                                -- whole scan, so the browser is never reported protected with unchecked tabs.
                                if errorNumber is not -1728 and errorNumber is not -1719 then error errorMessage number errorNumber
                            end try
                        end repeat
                    end tell
                end timeout
            end if
            return rows
        end snapshot

        on redirectTab(windowId, tabIndex, expectedURL, blockPageURL)
            if \(app) is running then
                with timeout of 2 seconds
                    tell \(app)
                        try
                            set currentURL to URL of tab tabIndex of window id windowId
                        on error errorMessage number errorNumber
                            if errorNumber is -1712 or errorNumber is -1743 then error errorMessage number errorNumber
                            return "gone"
                        end try
                        if currentURL is missing value then return "changed"
                        -- Safari tabs have no id: the position may now hold another tab, so the URL must match.
                        considering case
                            if (currentURL as text) is not expectedURL then return "changed"
                        end considering
                        -- Not atomic: the tab can navigate between the read above and this write.
                        set URL of tab tabIndex of window id windowId to blockPageURL
                        return "redirected"
                    end tell
                end timeout
            end if
            return "notRunning"
        end redirectTab

        on probe()
            if \(app) is running then
                with timeout of 2 seconds
                    tell \(app) to return count of windows
                end timeout
            end if
            return -1
        end probe
        """
    }
}

/// Reads and redirects one browser's tabs. Use only on `AppleEventWorker`.
final class BrowserAdapter {
    let browser: Browser
    private var compiled: BrowserScript?

    init(browser: Browser) { self.browser = browser }

    private func script() throws -> BrowserScript {
        if let compiled { return compiled }
        let script = try BrowserScript(source: browser.scriptSource)
        compiled = script
        return script
    }

    func snapshot() throws -> [TabState] {
        try Snapshot.parse(script().call("snapshot"), browser: browser.bundleIdentifier)
    }

    func redirect(_ tab: TabState, to blockPage: String) throws -> RedirectResult {
        let result = try script().call("redirectTab", [
            tab.key.window.descriptor, tab.key.tab.descriptor,
            NSAppleEventDescriptor(string: tab.url), NSAppleEventDescriptor(string: blockPage)
        ])
        return RedirectResult(rawValue: result.stringValue ?? "") ?? .changed
    }

    /// Counts windows: a cheap call that fails with -1743 when Automation is denied.
    func probe() throws -> Int {
        Int(try script().call("probe").int32Value)
    }
}

extension Browser {
    /// Browsers Clearpath can't check, with the names it shows. Any running app that macOS lists as
    /// able to open web addresses is also unchecked (`BrowserDetection`); this list names the known
    /// ones and catches them even if macOS doesn't list them.
    public static let unsupported: [String: String] = [
        "org.mozilla.firefox": "Firefox",
        "org.mozilla.firefoxdeveloperedition": "Firefox Developer Edition",
        "org.mozilla.nightly": "Firefox Nightly",
        "org.torproject.torbrowser": "Tor Browser",
        "company.thebrowser.Browser": "Arc",
        "com.operasoftware.Opera": "Opera",
        "com.duckduckgo.macos.browser": "DuckDuckGo",
        "com.kagi.kagimacOS": "Orion",
        "app.zen-browser.zen": "Zen",
        "com.apple.SafariTechnologyPreview": "Safari Technology Preview",
        "com.google.Chrome.beta": "Chrome Beta",
        "com.google.Chrome.dev": "Chrome Dev",
        "com.google.Chrome.canary": "Chrome Canary",
        "com.brave.Browser.beta": "Brave Beta",
        "com.brave.Browser.nightly": "Brave Nightly",
        "com.microsoft.edgemac.Beta": "Edge Beta",
        "com.microsoft.edgemac.Dev": "Edge Dev",
        "com.microsoft.edgemac.Canary": "Edge Canary",
        "com.vivaldi.Vivaldi.snapshot": "Vivaldi Snapshot",
    ]
}
