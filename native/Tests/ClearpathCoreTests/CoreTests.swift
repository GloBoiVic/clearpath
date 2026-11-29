import XCTest
@testable import ClearpathCore

private func policy(adult: [String] = [], custom: [String] = [], allow: [String] = []) throws -> Policy {
    try Policy(data: JSONSerialization.data(withJSONObject: ["adult": adult, "custom": custom, "allow": allow]))
}

final class PolicyTests: XCTestCase {
    func testIDNAAndDomainValidation() throws {
        XCTAssertEqual(try Policy.domain("BÜCHER.example."), "xn--bcher-kva.example")
        for bad in ["*.example.com", "http://example.com", "", "a..com", "com", "a.com..", "a.com ", "127.0.0.1",
                    "x@y.com", "a_foo.com", String(repeating: "x", count: 64) + ".com"] {
            XCTAssertThrowsError(try Policy.domain(bad), bad)
        }
    }

    func testSubdomainsAndPrecedence() throws {
        let policy = try policy(adult: ["adult.example"], custom: ["private.sub.adult.example", "own.example"],
                                allow: ["sub.adult.example"])
        XCTAssertEqual(policy.decide("www.adult.example"), .block)
        XCTAssertEqual(policy.decide("sub.adult.example"), .allow)
        XCTAssertEqual(policy.decide("private.sub.adult.example"), .block)
        XCTAssertEqual(policy.decide("deep.own.example"), .block)
        XCTAssertEqual(policy.decide("notadult.example"), .allow)
        XCTAssertEqual(policy.decide("192.0.2.1"), .allow)
    }

    func testRejectsAmbiguousOrUnexpectedJSON() throws {
        for bad in ["{}", "[]", #"{"adult":[],"adult":[],"custom":[],"allow":[]}"#,
                    #"{"adult":[],"adult":[],"custom":[],"allow":[]}"#, #"{"adult":["#,
                    #"{"adult":[],"custom":[],"allow":[],"safesearch":{}}"#,
                    #"{"adult":["not a domain"],"custom":[],"allow":[]}"#] {
            XCTAssertThrowsError(try Policy(data: Data(bad.utf8)), bad)
        }
        XCTAssertNoThrow(try Policy(data: Data([0xEF, 0xBB, 0xBF]) + Data(#"{"adult":[],"custom":[],"allow":[]}"#.utf8)))
    }
}

final class RuleStoreTests: XCTestCase {
    private var directory: URL!
    private var store: RuleStore!
    private let start = Date(timeIntervalSince1970: 1_795_521_600)

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clearpath-store-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        directory = root.appendingPathComponent("Clearpath")
        store = RuleStore(directory: directory)
    }

    private func setList(adult: [String], allow: [String] = []) throws {
        let current = try store.policy()
        try store.withLock {
            try store.update(current) { $0["adult"] = adult; $0["allow"] = allow }
        }
    }

    func test_the_first_read_creates_an_empty_private_list() throws {
        XCTAssertEqual(try store.policy().custom, [])
        let info = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((info[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let file = try FileManager.default.attributesOfItem(atPath: store.policyFile.path)
        XCTAssertEqual((file[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func test_a_widened_folder_is_made_private_again() throws {
        _ = try store.policy()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try store.add("example.org")
        let info = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((info[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func test_adding_a_block_applies_at_once_and_keeps_one_spelling() throws {
        XCTAssertEqual(try store.add("Example.ORG."), "example.org")
        XCTAssertEqual(try store.add("example.org"), "example.org")
        XCTAssertEqual(try store.policy().custom, ["example.org"])
        XCTAssertEqual(try store.policy().decide("www.example.org"), .block)
        for bad in ["", "not a domain", "https://example.org", "127.0.0.1", String(repeating: "a", count: 2000)] {
            XCTAssertThrowsError(try store.add(bad), bad) { error in
                XCTAssertEqual(error as? ClearpathError, .refused("Enter a domain such as example.com."))
            }
        }
    }

    func test_a_pasted_list_adds_every_valid_site_in_one_step() throws {
        let pasted = """
        # Synthetic list
        https://www.example.org/some/page
        example.net, Example.NET
        http://sub.example.com:8080 not a domain
        example.org
        """
        let result = try store.addList(pasted)
        XCTAssertEqual(result.added, ["www.example.org", "example.net", "sub.example.com", "example.org"])
        XCTAssertEqual(result.invalid, ["not", "a", "domain"])
        XCTAssertEqual(try store.policy().custom, ["www.example.org", "example.net", "sub.example.com", "example.org"])
        XCTAssertEqual(try store.addList("example.net\nexample.org").added, ["example.net", "example.org"])
        XCTAssertEqual(try store.policy().custom.count, 4)
    }

    func test_blocks_and_pending_removals_survive_a_restart() throws {
        try store.add("example.org")
        try store.add("example.net")
        try store.requestRemoval("example.net", rule: .custom, now: start)
        // A new store on the same folder stands in for the app quitting and opening again.
        let restarted = RuleStore(directory: directory)
        XCTAssertEqual(try restarted.policy().custom, ["example.org", "example.net"])
        XCTAssertEqual(try restarted.removals().map(\.domain), ["example.net"])
        XCTAssertFalse(try restarted.applyDueRemovals(now: start.addingTimeInterval(6 * 24 * 60 * 60)))
        XCTAssertTrue(try RuleStore(directory: directory).applyDueRemovals(now: start.addingTimeInterval(7 * 24 * 60 * 60)))
        XCTAssertEqual(try RuleStore(directory: directory).policy().custom, ["example.org"])
    }

    func test_an_unreadable_list_is_an_error_and_is_never_replaced() throws {
        try store.add("example.org")
        let garbage = Data("{not json".utf8)
        try garbage.write(to: store.policyFile)
        XCTAssertThrowsError(try store.policy())
        XCTAssertThrowsError(try store.add("example.net"))
        XCTAssertThrowsError(try store.requestRemoval("example.org", rule: .custom, now: start))
        XCTAssertEqual(try Data(contentsOf: store.policyFile), garbage)
    }

    func test_a_symbolic_link_is_never_written_through() throws {
        try store.add("example.org")
        let elsewhere = directory.deletingLastPathComponent().appendingPathComponent("elsewhere.json")
        try Data().write(to: elsewhere)
        try FileManager.default.removeItem(at: store.policyFile)
        try FileManager.default.createSymbolicLink(at: store.policyFile, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try store.add("example.net"))
        XCTAssertEqual(try Data(contentsOf: elsewhere), Data())
    }

    func test_a_custom_block_is_removed_only_after_seven_days() throws {
        try store.add("example.org")
        try store.requestRemoval("example.org", rule: .custom, now: start)
        try store.requestRemoval("example.org", rule: .custom, now: start)
        XCTAssertEqual(try store.removals().count, 1)
        XCTAssertEqual(try store.removals().first?.deadline, start.addingTimeInterval(7 * 24 * 60 * 60))

        XCTAssertFalse(try store.applyDueRemovals(now: start.addingTimeInterval(7 * 24 * 60 * 60 - 1)))
        XCTAssertEqual(try store.policy().decide("example.org"), .block)
        XCTAssertTrue(try store.applyDueRemovals(now: start.addingTimeInterval(7 * 24 * 60 * 60)))
        XCTAssertEqual(try store.policy().decide("example.org"), .allow)
        XCTAssertEqual(try store.removals().map(\.applied), [true])
        XCTAssertFalse(try store.applyDueRemovals(now: start.addingTimeInterval(8 * 24 * 60 * 60)))
    }

    func test_an_adult_rule_is_removed_by_an_exception_after_seven_days() throws {
        try setList(adult: ["adult.example", "other.example"])
        XCTAssertThrowsError(try store.requestRemoval("example.org", rule: .adult, now: start))
        try store.requestRemoval("adult.example", rule: .adult, now: start)
        try store.applyDueRemovals(now: start.addingTimeInterval(7 * 24 * 60 * 60))
        let policy = try store.policy()
        XCTAssertEqual(policy.allow, ["adult.example"])
        XCTAssertEqual(policy.decide("www.adult.example"), .allow)
        XCTAssertEqual(policy.decide("other.example"), .block)
        XCTAssertThrowsError(try store.requestRemoval("adult.example", rule: .adult, now: start))
    }

    func test_adding_a_site_back_cancels_its_pending_removal() throws {
        try store.add("example.org")
        try store.requestRemoval("example.org", rule: .custom, now: start)
        try store.add("example.org")
        XCTAssertEqual(try store.removals(), [])
        try store.applyDueRemovals(now: start.addingTimeInterval(30 * 24 * 60 * 60))
        XCTAssertEqual(try store.policy().decide("example.org"), .block)
    }

    func test_inactive_rules_and_a_full_request_list_are_refused() throws {
        XCTAssertThrowsError(try store.requestRemoval("example.org", rule: .custom, now: start))
        for index in 0..<RuleStore.pendingLimit { try store.add("site-\(index).example") }
        try store.add("one-more.example")
        for index in 0..<RuleStore.pendingLimit {
            try store.requestRemoval("site-\(index).example", rule: .custom, now: start)
        }
        XCTAssertThrowsError(try store.requestRemoval("one-more.example", rule: .custom, now: start)) { error in
            XCTAssertEqual(error as? ClearpathError, .refused("The pending request list is full."))
        }
    }

    func test_a_closed_store_refuses_everything_and_never_recreates_its_folder() throws {
        try store.add("example.org")
        store.close()
        try FileManager.default.removeItem(at: directory)
        XCTAssertThrowsError(try store.policy())
        XCTAssertThrowsError(try store.add("example.net"))
        XCTAssertThrowsError(try store.removals())
        XCTAssertThrowsError(try store.applyDueRemovals(now: start))
        XCTAssertThrowsError(try store.communityListStatus())
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func test_unreadable_removal_requests_keep_every_block() throws {
        try store.add("example.org")
        try store.requestRemoval("example.org", rule: .custom, now: start)
        try Data("[{".utf8).write(to: store.removalsFile)
        XCTAssertThrowsError(try store.removals())
        XCTAssertThrowsError(try store.applyDueRemovals(now: start.addingTimeInterval(30 * 24 * 60 * 60)))
        XCTAssertEqual(try store.policy().decide("example.org"), .block)
    }
}
