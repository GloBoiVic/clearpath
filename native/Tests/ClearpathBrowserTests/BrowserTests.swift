import AppKit
import ClearpathCore
import XCTest
@testable import ClearpathBrowser

final class TabDecisionTests: XCTestCase {
    private let blockPage = URL(fileURLWithPath: "/tmp/ClearpathBrowserPOC.app/Contents/Resources/blocked.html")

    private func decision(adult: [String] = ["blocked.test"], custom: [String] = ["mine.test"], allow: [String] = ["ok.blocked.test"]) throws -> TabDecision {
        let json: [String: Any] = ["adult": adult, "custom": custom, "allow": allow, "safesearch": [String: String]()]
        let policy = try Policy(data: JSONSerialization.data(withJSONObject: json))
        return TabDecision(policy: policy, blockPage: blockPage)
    }

    func testBlocksListedDomainsAndTheirSubdomains() throws {
        let d = try decision()
        XCTAssertEqual(d.verdict(for: "https://blocked.test/"), .block)
        XCTAssertEqual(d.verdict(for: "http://www.blocked.test/path?q=1#x"), .block)
        XCTAssertEqual(d.verdict(for: "https://A.B.BLOCKED.TEST./"), .block)
        XCTAssertEqual(d.verdict(for: "https://mine.test:8443/"), .block)
        XCTAssertEqual(d.verdict(for: "https://user:pass@www.blocked.test/"), .block)
    }

    func testAllowsUnlistedLookalikesAndExceptions() throws {
        let d = try decision()
        XCTAssertEqual(d.verdict(for: "https://notblocked.test/"), .allow)
        XCTAssertEqual(d.verdict(for: "https://blocked.test.example/"), .allow)
        XCTAssertEqual(d.verdict(for: "https://ok.blocked.test/"), .allow)
        XCTAssertEqual(d.verdict(for: "https://example.com/?u=blocked.test"), .allow)
    }

    func testIgnoresNonWebPagesLocalHostsAndAddresses() throws {
        let d = try decision(adult: ["blocked.test", "localhost.test"])
        for address in ["", "about:blank", "chrome://newtab/", "brave://settings", "favorites://",
                        "file:///Users/someone/blocked.test.html", "http://localhost:3000/",
                        "http://app.localhost/", "http://printer.local/", "javascript:void(0)"] {
            XCTAssertEqual(d.verdict(for: address), .ignore, address)
        }
        XCTAssertEqual(d.verdict(for: "http://127.0.0.1/"), .allow)
        XCTAssertEqual(d.verdict(for: "http://[::1]:8080/"), .allow)
    }

    func testRecognisesItsOwnBlockPage() throws {
        let d = try decision()
        XCTAssertEqual(d.verdict(for: blockPage.absoluteString), .blockPage)
        XCTAssertEqual(d.verdict(for: "file:///tmp/ClearpathBrowserPOC.app/Contents/Resources/../Resources/blocked.html"), .blockPage)
        XCTAssertEqual(d.verdict(for: "https://blocked.test/#/tmp/ClearpathBrowserPOC.app/Contents/Resources/blocked.html"), .block)
    }

    func testMatchesInternationalNamesInEitherForm() throws {
        let d = try decision(adult: ["xn--bcher-kva.test"])
        XCTAssertEqual(d.verdict(for: "https://xn--bcher-kva.test/"), .block)
        XCTAssertEqual(d.verdict(for: "https://www.xn--bcher-kva.test/"), .block)
        XCTAssertEqual(d.verdict(for: "https://bücher.test/"), .block)
        XCTAssertEqual(d.verdict(for: "https://www.BÜCHER.test/page"), .block)
    }

    /// The full community list is ~100k names; this uses 150k synthetic ones.
    func testFullSizeListLoadsAndMatchesQuickly() throws {
        let names = (0..<150_000).map { "n\($0).blocked.test" }
        let data = try JSONSerialization.data(withJSONObject: ["adult": names, "custom": [String](), "allow": [String](), "safesearch": [String: String]()])
        var started = Date()
        let policy = try Policy(data: data)
        let loadSeconds = Date().timeIntervalSince(started)
        let d = TabDecision(policy: policy, blockPage: blockPage)
        let probes = (0..<20_000).map { $0 % 2 == 0 ? "https://www.n\($0 * 7).blocked.test/page" : "https://allowed\($0).example.com/page" }
        started = Date()
        var blocked = 0
        for probe in probes where d.verdict(for: probe) == .block { blocked += 1 }
        let perLookup = Date().timeIntervalSince(started) / Double(probes.count)
        XCTAssertEqual(blocked, probes.count / 2)
        print("full-list: entries=\(names.count) policyBytes=\(data.count) load=\(String(format: "%.3f", loadSeconds))s perLookup=\(String(format: "%.2f", perLookup * 1_000_000))us")
        XCTAssertLessThan(perLookup, 0.0001, "a lookup should take well under 100 µs")
    }
}

final class RedirectTrackerTests: XCTestCase {
    private let key = TabKey(browser: "b", window: .integer(1), tab: .integer(2))

    func testRedirectsAtOnceThenWaitsForTheNavigationToLand() {
        var tracker = RedirectTracker()
        XCTAssertTrue(tracker.shouldRedirect(key, now: 100))
        tracker.recordAttempt(key, now: 100)
        XCTAssertFalse(tracker.shouldRedirect(key, now: 100.5))
        XCTAssertTrue(tracker.shouldRedirect(key, now: 101.1))
    }

    func testBacksOffWhenATabKeepsReturning() {
        var tracker = RedirectTracker()
        for t in [100.0, 101.5, 103.0] {
            XCTAssertTrue(tracker.shouldRedirect(key, now: t))
            tracker.recordAttempt(key, now: t)
        }
        XCTAssertFalse(tracker.shouldRedirect(key, now: 104.5))
        XCTAssertFalse(tracker.shouldRedirect(key, now: 107.5))
        XCTAssertTrue(tracker.shouldRedirect(key, now: 108.1))
    }

    func testGoingBackLaterIsRedirectedAgainAtOnce() {
        var tracker = RedirectTracker()
        tracker.recordAttempt(key, now: 100)
        XCTAssertTrue(tracker.shouldRedirect(key, now: 130))
    }

    func testClearedAndClosedTabsStartFresh() {
        var tracker = RedirectTracker()
        tracker.recordAttempt(key, now: 100)
        tracker.clear(key)
        XCTAssertTrue(tracker.shouldRedirect(key, now: 100.1))
        tracker.recordAttempt(key, now: 100.2)
        tracker.retain([])
        XCTAssertTrue(tracker.shouldRedirect(key, now: 100.3))
    }
}

final class SnapshotTests: XCTestCase {
    private func row(_ window: NSAppleEventDescriptor, _ tab: NSAppleEventDescriptor, _ mode: String, _ url: String) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for (i, item) in [window, tab, NSAppleEventDescriptor(string: mode), NSAppleEventDescriptor(string: url)].enumerated() {
            list.insert(item, at: i + 1)
        }
        return list
    }

    func testParsesRowsKeepingTheBrowsersIdTypes() throws {
        let rows = NSAppleEventDescriptor.list()
        rows.insert(row(NSAppleEventDescriptor(int32: 7), NSAppleEventDescriptor(int32: 1), "unknown", "https://a.test/"), at: 1)
        rows.insert(row(NSAppleEventDescriptor(string: "1234"), NSAppleEventDescriptor(string: "99"), "incognito", ""), at: 2)
        let tabs = try Snapshot.parse(rows, browser: "x")
        XCTAssertEqual(tabs.count, 2)
        XCTAssertEqual(tabs[0].key.window, .integer(7))
        XCTAssertEqual(tabs[0].key.tab, .integer(1))
        XCTAssertEqual(tabs[0].url, "https://a.test/")
        XCTAssertEqual(tabs[1].key.window, .text("1234"))
        XCTAssertEqual(tabs[1].mode, .incognito)
        XCTAssertEqual(tabs[1].url, "")
        XCTAssertEqual(tabs[1].key.window.descriptor.stringValue, "1234")
        XCTAssertEqual(tabs[0].key.window.descriptor.int32Value, 7)
    }

    func testEmptySnapshotIsNoTabs() throws {
        XCTAssertEqual(try Snapshot.parse(NSAppleEventDescriptor.list(), browser: "x").count, 0)
    }

    func testMalformedRowsFailRatherThanReadAsNoTabs() {
        let rows = NSAppleEventDescriptor.list()
        rows.insert(NSAppleEventDescriptor(string: "not a row"), at: 1)
        XCTAssertThrowsError(try Snapshot.parse(rows, browser: "x"))
        XCTAssertThrowsError(try Snapshot.parse(NSAppleEventDescriptor(string: "text"), browser: "x"))
    }
}

final class ScriptTests: XCTestCase {
    func testHandlersReceiveURLsAsParametersNotSource() throws {
        let script = try BrowserScript(source: """
        on echo(a, b)
            return {a, b}
        end echo
        """)
        let hostile = "https://x.test/\" & (do shell script \"echo pwned\") & \""
        let result = try script.call("echo", [NSAppleEventDescriptor(string: hostile), NSAppleEventDescriptor(int32: 3)])
        XCTAssertEqual(result.atIndex(1)?.stringValue, hostile)
        XCTAssertEqual(result.atIndex(2)?.int32Value, 3)
    }

    func testScriptErrorsCarryTheirNumber() throws {
        let script = try BrowserScript(source: """
        on fail()
            error "nope" number -1712
        end fail
        """)
        XCTAssertThrowsError(try script.call("fail")) { error in
            XCTAssertEqual((error as? ScriptFailure)?.isTimeout, true)
        }
    }

    /// Compiling reads the browser's scripting dictionary but sends it nothing. Skipped when the
    /// browser isn't installed.
    func testBrowserScriptsCompile() throws {
        var compiled = 0
        for browser in Browser.supported where NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleIdentifier) != nil {
            XCTAssertNoThrow(try BrowserScript(source: browser.scriptSource), browser.name)
            compiled += 1
        }
        if compiled == 0 { throw XCTSkip("no supported browser installed") }
    }
}
