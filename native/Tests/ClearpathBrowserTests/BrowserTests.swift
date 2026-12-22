import AppKit
import ClearpathCore
import XCTest
@testable import ClearpathBrowser

final class TabDecisionTests: XCTestCase {
    private let blockPage = URL(fileURLWithPath: "/tmp/Clearpath.app/Contents/Resources/blocked.html")

    private func decision(adult: [String] = ["blocked.test"], custom: [String] = ["mine.test"], allow: [String] = ["ok.blocked.test"]) throws -> TabDecision {
        let json: [String: Any] = ["adult": adult, "custom": custom, "allow": allow]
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
        XCTAssertEqual(d.verdict(for: "file:///tmp/Clearpath.app/Contents/Resources/../Resources/blocked.html"), .blockPage)
        XCTAssertEqual(d.verdict(for: "https://blocked.test/#/tmp/Clearpath.app/Contents/Resources/blocked.html"), .block)
    }

    func testMatchesInternationalNamesInEitherForm() throws {
        let d = try decision(adult: ["xn--bcher-kva.test"])
        XCTAssertEqual(d.verdict(for: "https://xn--bcher-kva.test/"), .block)
        XCTAssertEqual(d.verdict(for: "https://www.xn--bcher-kva.test/"), .block)
        XCTAssertEqual(d.verdict(for: "https://bücher.test/"), .block)
        XCTAssertEqual(d.verdict(for: "https://www.BÜCHER.test/page"), .block)
    }

    /// The largest community list allowed: 600k synthetic names. The real one held 315k in December 2026.
    func testFullSizeListLoadsAndMatchesQuickly() throws {
        let names = (0..<600_000).map { "n\($0).blocked.test" }
        let data = try JSONSerialization.data(withJSONObject: ["adult": names, "custom": [String](), "allow": [String]()])
        var started = Date()
        let policy = try Policy(data: data)
        let loadSeconds = Date().timeIntervalSince(started)
        let d = TabDecision(policy: policy, blockPage: blockPage)
        let probes = (0..<20_000).map { $0 % 2 == 0 ? "https://www.n\($0 * 7).blocked.test/page" : "https://allowed\($0).example.com/page" }
        // Warm up, then time five batches and keep the fastest. Other work on a shared runner only
        // ever adds time, so the fastest batch is the closest measure of the matching code itself.
        let batches = stride(from: 0, to: probes.count, by: 4_000).map { Array(probes[$0..<min($0 + 4_000, probes.count)]) }
        for probe in batches[0] { _ = d.verdict(for: probe) }
        let clock = ContinuousClock()
        var blocked = 0
        var perLookup = Double.infinity
        for batch in batches {
            var batchBlocked = 0
            let elapsed = clock.measure {
                for probe in batch where d.verdict(for: probe) == .block { batchBlocked += 1 }
            }
            blocked += batchBlocked
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            perLookup = min(perLookup, seconds / Double(batch.count))
        }
        XCTAssertEqual(blocked, probes.count / 2)
        print("full-list: entries=\(names.count) policyBytes=\(data.count) load=\(String(format: "%.3f", loadSeconds))s perLookup=\(String(format: "%.2f", perLookup * 1_000_000))us")
        // The frontmost browser is scanned every 0.5 s. At 200 µs a lookup, matching a 500-tab scan
        // takes at most 0.1 s, a fifth of that interval. CI normally measures 37–57 µs, and a runner
        // slowed about 3x once measured 117 µs, so the bound leaves room for a slow runner. Scanning
        // the list on each lookup, the regression this test exists to catch, costs far more.
        XCTAssertLessThan(perLookup, 0.0002, "a lookup should take well under 200 µs")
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

final class ScriptValueTests: XCTestCase {
    func testWideIdsThatDontFitAreRefusedNotCutShort() {
        var small = Int64(42), big = Int64(Int32.max) + 1, unsigned = UInt32.max
        XCTAssertEqual(ScriptValue(NSAppleEventDescriptor(descriptorType: typeSInt64, bytes: &small, length: 8)!), .integer(42))
        XCTAssertNil(ScriptValue(NSAppleEventDescriptor(descriptorType: typeSInt64, bytes: &big, length: 8)!))
        XCTAssertNil(ScriptValue(NSAppleEventDescriptor(descriptorType: typeUInt32, bytes: &unsigned, length: 4)!))
    }
}

final class ProtectionStatusTests: XCTestCase {
    func testAProtectedBrowserWhoseScansStopIsNotProtected() {
        XCTAssertEqual(BrowserStatus.current(.protected, finished: 100, now: 120, staleAfter: 20), .protected)
        XCTAssertEqual(BrowserStatus.current(.protected, finished: 100, now: 120.5, staleAfter: 20),
                       .failing(BrowserStatus.stoppedChecking))
        XCTAssertEqual(BrowserStatus.current(.protected, finished: nil, now: 1, staleAfter: 20),
                       .failing(BrowserStatus.stoppedChecking))
        XCTAssertEqual(BrowserStatus.current(.denied, finished: nil, now: 1_000, staleAfter: 20), .denied)
    }

    private func report(_ statuses: [BrowserStatus], blockPage: Bool = true, readable: Bool = true, list: Bool = true,
                        unchecked: UncheckedBrowsers = .found([]), kept: Bool = true) -> ProtectionReport {
        ProtectionReport(browsers: Array(zip(Browser.supported, statuses)), blockPageAvailable: blockPage,
                         blockListReadable: readable, communityListLoaded: list, uncheckedRunning: unchecked,
                         keptRunning: kept)
    }

    func testProtectionIsOnOnlyWhenEveryRunningBrowserIsCheckedAndTheListIsLoaded() {
        let on = report([.protected, .notRunning, .notInstalled])
        XCTAssertTrue(on.isOn)
        XCTAssertEqual(on.headline, "Protection is on")

        let starting = report([.checking, .protected, .notRunning])
        XCTAssertFalse(starting.isOn)
        XCTAssertTrue(starting.isChecking)
        XCTAssertEqual(starting.headline, "Checking protection…")

        let cases: [(ProtectionReport, ProtectionReport.Problem)] = [
            (report([.needsPermission, .notRunning, .notRunning]), .needsPermission(.safari)),
            (report([.notRunning, .denied, .notRunning]), .denied(.chrome)),
            (report([.notRunning, .notRunning, .failing("x")]), .notChecking(.brave, "x")),
            (report([.protected, .notRunning, .notRunning], list: false), .communityListMissing),
            (report([.protected, .notRunning, .notRunning], readable: false), .blockListUnreadable),
            (report([.protected, .notRunning, .notRunning], blockPage: false), .appIncomplete),
            (report([.protected, .notRunning, .notRunning], unchecked: .found(["Firefox"])), .unsupported("Firefox")),
            (report([.protected, .notRunning, .notRunning], unchecked: .unknown), .browsersUnknown),
            (report([.protected, .notRunning, .notRunning], kept: false), .notKeptRunning),
            (report([.notRunning, .notRunning, .notRunning, .denied, .protected]), .denied(.edge)),
            (report([.notRunning, .notRunning, .notRunning, .protected, .failing("x")]), .notChecking(.vivaldi, "x")),
            (report([.notRunning, .notRunning, .notRunning, .needsPermission, .notInstalled]), .needsPermission(.edge)),
        ]
        for (report, problem) in cases {
            XCTAssertFalse(report.isOn)
            XCTAssertFalse(report.isChecking)
            XCTAssertEqual(report.headline, "Protection is incomplete")
            XCTAssertEqual(report.problems, [problem])
        }
    }
}

final class BrowserDetectionTests: XCTestCase {
    private func app(_ id: String?, _ name: String, at path: String? = nil) -> AppIdentity {
        AppIdentity(bundleIdentifier: id, bundleURL: URL(fileURLWithPath: path ?? "/Applications/\(name).app"), name: name)
    }

    private lazy var safari = app("com.apple.Safari", "Safari")
    private lazy var chrome = app("com.google.Chrome", "Google Chrome")
    private lazy var edge = app("com.microsoft.edgemac", "Microsoft Edge")
    private lazy var vivaldi = app("com.vivaldi.Vivaldi", "Vivaldi")
    private lazy var firefox = app("org.mozilla.firefox", "Firefox")
    private lazy var orion = app("com.example.orion", "Orion")
    private lazy var velja = app("com.sindresorhus.Velja", "Velja")
    private lazy var choosy = app("com.choosyosx.Choosy", "Choosy")
    private lazy var notes = app("com.apple.Notes", "Notes")

    func testEdgeAndVivaldiAreCheckedLikeChromeAndBrave() {
        XCTAssertEqual(Browser.edge.family, .chromium)
        XCTAssertEqual(Browser.vivaldi.family, .chromium)
        XCTAssertTrue(Browser.supported.contains(.edge))
        XCTAssertTrue(Browser.supported.contains(.vivaldi))
        for browser in Browser.supported {
            XCTAssertNil(Browser.unsupported[browser.bundleIdentifier], browser.name)
            XCTAssertNil(BrowserDetection.linkForwarders[browser.bundleIdentifier], browser.name)
        }
    }

    // Installed

    func testSupportedBrowsersAreNotListedAsUnchecked() {
        XCTAssertEqual(BrowserDetection.installed(webApps: [safari, chrome, edge, vivaldi]), .found([]))
    }

    func testUnsupportedBrowsersAreListedByName() {
        XCTAssertEqual(BrowserDetection.installed(webApps: [safari, firefox, orion, chrome]),
                       .found(["Firefox", "Orion"]))
    }

    func testLinkForwardersAreNotBrowsers() {
        XCTAssertEqual(BrowserDetection.installed(webApps: [safari, velja, choosy]), .found([]))
    }

    func testTwoCopiesOfABrowserAreListedOnce() {
        let copy = app("org.mozilla.firefox", "Firefox", at: "/Users/test/Applications/Firefox.app")
        XCTAssertEqual(BrowserDetection.installed(webApps: [safari, firefox, copy]), .found(["Firefox"]))
    }

    func testAnUnreadableBundleIsABrowserNamedByItsFile() {
        let unreadable = app(nil, "Mystery")
        XCTAssertEqual(BrowserDetection.installed(webApps: [safari, unreadable]), .found(["Mystery"]))
    }

    func testAnEmptyAnswerForEitherSchemeMeansMacOSDidntAnswer() {
        XCTAssertNil(BrowserDetection.merge([[], [safari]]))
        XCTAssertNil(BrowserDetection.merge([[safari], []]))
        XCTAssertNil(BrowserDetection.merge([]))
        let copy = AppIdentity(bundleIdentifier: "com.apple.Safari", bundleURL: URL(fileURLWithPath: "/Applications/Safari.app/"),
                               name: "Safari")
        XCTAssertEqual(BrowserDetection.merge([[safari, chrome], [copy, firefox]]), [safari, chrome, firefox])
        XCTAssertEqual(BrowserDetection.installed(webApps: BrowserDetection.merge([[safari], []])), .unknown)
    }

    func testEdgeAndVivaldiPreviewChannelsAreNamedUnsupported() {
        let beta = app("com.microsoft.edgemac.Beta", "Microsoft Edge Beta")
        XCTAssertEqual(BrowserDetection.running([beta], webApps: [safari]), .found(["Edge Beta"]))
    }

    func testAnUnreadableOrEmptyAnswerIsUnknownNeverNone() {
        XCTAssertEqual(BrowserDetection.installed(webApps: nil), .unknown)
        XCTAssertEqual(BrowserDetection.installed(webApps: []), .unknown)
    }

    // Running

    func testRunningSupportedBrowsersLeaveNothingUnchecked() {
        XCTAssertEqual(BrowserDetection.running([safari, chrome, edge, vivaldi, notes],
                                                webApps: [safari, chrome, edge, vivaldi, firefox]), .found([]))
    }

    func testARunningUnsupportedBrowserIsNamed() {
        XCTAssertEqual(BrowserDetection.running([safari, orion, notes], webApps: [safari, orion]), .found(["Orion"]))
    }

    func testAnInstalledBrowserThatIsNotRunningIsNotReportedAsRunning() {
        XCTAssertEqual(BrowserDetection.running([safari, notes], webApps: [safari, firefox, orion]), .found([]))
    }

    func testARunningLinkForwarderIsNotABrowser() {
        XCTAssertEqual(BrowserDetection.running([safari, velja], webApps: [safari, velja]), .found([]))
    }

    func testAppsThatDontOpenWebAddressesAreNotBrowsers() {
        XCTAssertEqual(BrowserDetection.running([notes], webApps: [safari]), .found([]))
    }

    func testAKnownUnsupportedBrowserIsCaughtEvenIfMacOSDoesntListIt() {
        XCTAssertEqual(BrowserDetection.running([firefox], webApps: [safari]), .found(["Firefox"]))
    }

    func testARunningAppIsMatchedByLocationWhenItsBundleCantBeRead() {
        let listed = app(nil, "Mystery", at: "/Applications/Mystery.app")
        let running = AppIdentity(bundleIdentifier: nil, bundleURL: URL(fileURLWithPath: "/Applications/Mystery.app/"),
                                  name: "Mystery")
        XCTAssertEqual(BrowserDetection.running([running], webApps: [safari, listed]), .found(["Mystery"]))
    }

    func testRunningDetectionFailsClosedWhenMacOSCantSay() {
        XCTAssertEqual(BrowserDetection.running([safari], webApps: nil), .unknown)
        XCTAssertEqual(BrowserDetection.running([safari], webApps: []), .unknown)
    }

    func testTheProblemsMessages() {
        XCTAssertEqual(ProtectionReport.Problem.browsersUnknown.message, "Clearpath can’t tell which browsers are open.")
        XCTAssertEqual(ProtectionReport.Problem.unsupported("Orion").message, "Orion is open, and Clearpath can’t check it.")
    }
}
