import Foundation

/// Test-only driver for the wrong-tab measurement. In a window of its own it keeps navigating tabs
/// between a control URL and a blocked URL, and closing and opening tabs, while the monitor runs in
/// another process. At the end it reads every tab back:
/// - a tab whose last navigation was to the control URL but that shows the block page, checked before every
///   step and at the end, was redirected wrongly;
/// - a tab whose last navigation was to the blocked URL but that doesn't show the block page was missed.
/// Uses only the synthetic hosts below and prints counts, never URLs.
public enum RaceDriver {
    public static let controlHost = "example.com"
    public static let blockedHost = "example.org"

    public static func run(browserName: String, steps: Int) -> Int32 {
        guard let browser = Browser.supported.first(where: { $0.name.lowercased() == browserName.lowercased() }) else {
            print("unknown browser \(browserName)")
            return 2
        }
        do {
            let result = try drive(browser, steps: steps)
            print("browser=\(browser.name) steps=\(steps) wrong=\(result.wrong) wrongOtherTab=\(result.otherTab) missed=\(result.missed) tabs=\(result.tabs) blockPageTabs=\(result.onBlockPage)")
            return result.wrong == 0 && result.missed == 0 ? 0 : 1
        } catch {
            print("browser=\(browser.name) error=\(error)")
            return 3
        }
    }

    private static func drive(_ browser: Browser, steps: Int) throws -> (wrong: Int, otherTab: Int, missed: Int, tabs: Int, onBlockPage: Int) {
        let script = try BrowserScript(source: source(for: browser))
        let control = { (n: Int) in "https://\(controlHost)/?race=\(n)" }
        let blocked = { (n: Int) in "https://\(blockedHost)/?race=\(n)" }
        let window = try script.call("newWindow", [NSAppleEventDescriptor(string: control(0))])
        // intended[i]: true when tab i+1 was last sent to the blocked URL.
        var intended = [false]
        for n in 1..<8 {
            _ = try script.call("openTab", [window, NSAppleEventDescriptor(string: control(n))])
            intended.append(false)
        }
        var generator = SystemRandomNumberGenerator()
        // flagged[i]: tab i+1 was already counted as wrongly redirected since the driver last set it.
        var flagged = Array(repeating: false, count: intended.count)
        // wasBlocked[i]: tab i+1 showed a blocked URL right before the driver's latest navigation of it.
        // A wrong redirect of such a tab is the tab's own blocked page racing the user's next navigation;
        // a wrong redirect of any other tab means the monitor hit a different tab.
        var wasBlocked = Array(repeating: false, count: intended.count)
        var wrong = 0, otherTab = 0
        // Before every step, read every tab: a control tab showing the block page was redirected wrongly,
        // even if a later step would overwrite it.
        func countWrong() throws -> NSAppleEventDescriptor {
            let urls = try script.call("readTabs", [window])
            for position in 0..<min(urls.numberOfItems, intended.count) where !intended[position] && !flagged[position] {
                if isBlockPage(urls.atIndex(position + 1)?.stringValue ?? "") {
                    flagged[position] = true
                    wrong += 1
                    if !wasBlocked[position] { otherTab += 1 }
                }
            }
            return urls
        }
        for step in 1...steps {
            _ = try countWrong()
            let index = Int.random(in: 0..<intended.count, using: &generator)
            switch Int.random(in: 0..<10, using: &generator) {
            case 0 where intended.count > 4:
                _ = try script.call("closeTab", [window, NSAppleEventDescriptor(int32: Int32(index + 1))])
                intended.remove(at: index)
                flagged.remove(at: index)
                wasBlocked.remove(at: index)
            case 1 where intended.count < 12:
                _ = try script.call("openTab", [window, NSAppleEventDescriptor(string: control(step))])
                intended.append(false)
                flagged.append(false)
                wasBlocked.append(false)
            default:
                let toBlocked = Bool.random(using: &generator)
                _ = try script.call("setTab", [window, NSAppleEventDescriptor(int32: Int32(index + 1)),
                                               NSAppleEventDescriptor(string: toBlocked ? blocked(step) : control(step))])
                wasBlocked[index] = intended[index]
                intended[index] = toBlocked
                flagged[index] = false
            }
            Thread.sleep(forTimeInterval: Double.random(in: 0...0.4, using: &generator))
        }
        // Let the monitor catch up: longer than one background scan interval.
        Thread.sleep(forTimeInterval: 7)
        let urls = try countWrong()
        var missed = 0, onBlockPage = 0
        for position in 0..<min(urls.numberOfItems, intended.count) {
            let blockPage = isBlockPage(urls.atIndex(position + 1)?.stringValue ?? "")
            if blockPage { onBlockPage += 1 }
            if !blockPage && intended[position] { missed += 1 }
        }
        _ = try? script.call("closeWindow", [window])
        return (wrong, otherTab, missed, intended.count, onBlockPage)
    }

    private static func isBlockPage(_ url: String) -> Bool {
        url.hasPrefix("file:") && url.hasSuffix("/blocked.html")
    }

    private static func source(for browser: Browser) -> String {
        let app = "application id \"\(browser.bundleIdentifier)\""
        let newWindow: String
        switch browser.family {
        case .safari:
            newWindow = """
                make new document with properties {URL:firstURL}
                return id of front window
            """
        case .chromium:
            newWindow = """
                set newWindow to make new window
                set URL of active tab of newWindow to firstURL
                return id of newWindow
            """
        }
        let newTab: String
        switch browser.family {
        case .safari: newTab = "make new tab at end of tabs of window id windowId with properties {URL:tabURL}"
        case .chromium: newTab = "make new tab at end of tabs of window id windowId with properties {URL:tabURL}"
        }
        return """
        on newWindow(firstURL)
            tell \(app)
        \(newWindow)
            end tell
        end newWindow

        on openTab(windowId, tabURL)
            tell \(app)
                \(newTab)
            end tell
        end openTab

        on setTab(windowId, tabIndex, tabURL)
            tell \(app) to set URL of tab tabIndex of window id windowId to tabURL
        end setTab

        on closeTab(windowId, tabIndex)
            tell \(app) to close tab tabIndex of window id windowId
        end closeTab

        on readTabs(windowId)
            tell \(app)
                set tabURLs to URL of every tab of window id windowId
            end tell
            set tabList to {}
            repeat with urlRef in tabURLs
                set tabURL to contents of urlRef
                if tabURL is missing value then set tabURL to ""
                set end of tabList to tabURL as text
            end repeat
            return tabList
        end readTabs

        on closeWindow(windowId)
            tell \(app) to close window id windowId
        end closeWindow
        """
    }
}
