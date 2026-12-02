import Darwin
import Foundation
import XCTest
@testable import Clearpath
@testable import ClearpathCore

private let day: TimeInterval = 24 * 60 * 60

/// Removal requests the partner service decides, against the real service on loopback with a
/// fixture decision clock, synthetic partners and the service's local outbox.
@MainActor
final class PartnerRemovalTests: XCTestCase {
    private let serviceStart: TimeInterval = 2_000_000_000
    private var service: PartnerServiceProcess!
    private var folder: URL!
    private var store: RuleStore!
    private var model: SiteBlockModel!

    override func setUp() async throws {
        service = try PartnerServiceProcess(clock: serviceStart)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = RuleStore(directory: folder)
        model = SiteBlockModel(store: store, allowLoopbackHTTP: true)
        addTeardownBlock { [service, folder] in
            service?.stop()
            try? FileManager.default.removeItem(at: folder!)
        }
    }

    /// Pairs the store with the service and gives it an accepted primary partner.
    private func pairWithAcceptedPartner() async throws {
        let pairing = try service.pairing()
        try store.savePartnerPairing(pairing)
        try await PartnerClient(pairing: pairing).invite(.primary, email: "primary@example.test", revision: 0)
        try service.accept(.primary)
    }

    private func assertReconcile(changed expected: Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let changed = await store.reconcilePartnerRemovals(allowLoopbackHTTP: true)
        XCTAssertEqual(changed, expected, "block list changed", file: file, line: line)
    }

    private func request(_ domain: String) throws -> SiteRemoval {
        try XCTUnwrap(store.removals().last { $0.domain == domain })
    }

    private func blocked(_ domain: String) throws -> Bool {
        try store.policy().decide(domain) == .block
    }

    func test_an_approved_request_applies_and_the_email_names_the_site() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        await model.refresh(includeRequests: true)
        await model.requestRemoval("example.org", rule: .custom)

        var removal = try request("example.org")
        XCTAssertTrue(removal.partnerDecides)
        XCTAssertNil(removal.deadline)
        XCTAssertTrue(removal.submitted)
        XCTAssertEqual(removal.outcome, .pending)
        XCTAssertEqual(removal.status, "Waiting for a partner")
        XCTAssertEqual(model.removalMessage, removal.requestedMessage)
        XCTAssertEqual(model.pendingCount, 1)
        XCTAssertTrue(try XCTUnwrap(service.removalMail(removal.id)["primary"]).contains("unblock example.org"))

        // This Mac's clock never applies it, however far it moves.
        XCTAssertFalse(try store.applyDueRemovals(now: Date().addingTimeInterval(365 * day)))
        await assertReconcile(changed: false)
        XCTAssertTrue(try blocked("example.org"))

        XCTAssertEqual(try service.decide(removal.id, role: .primary, approve: true), 200)
        await assertReconcile(changed: true)
        XCTAssertFalse(try blocked("example.org"))
        removal = try request("example.org")
        XCTAssertEqual(removal.outcome, .approved)
        XCTAssertTrue(removal.applied)
        XCTAssertEqual(removal.status, "Removed")
        await assertReconcile(changed: false)
    }

    func test_a_denied_request_keeps_the_block_and_can_be_asked_again() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        await model.requestRemoval("example.org", rule: .custom)
        let first = try request("example.org")

        XCTAssertEqual(try service.decide(first.id, role: .primary, approve: false), 200)
        // The first valid response is final.
        XCTAssertEqual(try service.decide(first.id, role: .primary, approve: true), 403)
        await model.refresh(includeRequests: true)
        let denied = try request("example.org")
        XCTAssertEqual(denied.outcome, .denied)
        XCTAssertTrue(denied.finished)
        XCTAssertFalse(denied.applied)
        XCTAssertEqual(denied.status, "Denied, still blocked")
        XCTAssertEqual(model.pendingCount, 0)
        XCTAssertTrue(try blocked("example.org"))

        let again = try store.requestRemoval("example.org", rule: .custom, now: Date())
        XCTAssertNotEqual(again.id, first.id)
        await assertReconcile(changed: false)
        XCTAssertTrue(try request("example.org").submitted)
    }

    func test_an_unanswered_adult_rule_request_applies_after_seven_days_on_the_service_clock() async throws {
        try await pairWithAcceptedPartner()
        _ = try store.policy()
        try store.withLock { try store.update(try store.lockedPolicy()) { $0["adult"] = ["adult.example"] } }
        await model.requestRemoval("adult.example", rule: .adult)
        XCTAssertTrue(try request("adult.example").submitted)

        try service.setClock(serviceStart + 7 * day - 1)
        await assertReconcile(changed: false)
        XCTAssertEqual(try request("adult.example").outcome, .pending)
        XCTAssertTrue(try blocked("www.adult.example"))

        try service.setClock(serviceStart + 7 * day)
        await assertReconcile(changed: true)
        let removal = try request("adult.example")
        XCTAssertEqual(removal.outcome, .timedOut)
        XCTAssertTrue(removal.applied)
        XCTAssertEqual(try store.policy().allow, ["adult.example"])
        XCTAssertFalse(try blocked("www.adult.example"))
    }

    func test_an_unreachable_service_keeps_the_block_and_sends_the_request_later() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        service.stop()

        await model.requestRemoval("example.org", rule: .custom)
        let removal = try request("example.org")
        XCTAssertTrue(removal.partnerDecides)
        XCTAssertFalse(removal.submitted)
        XCTAssertEqual(removal.status, "Waiting to reach the partner service")
        XCTAssertEqual(model.removalMessage, removal.requestedMessage)
        await assertReconcile(changed: false)
        XCTAssertFalse(try store.applyDueRemovals(now: Date().addingTimeInterval(365 * day)))
        XCTAssertTrue(try blocked("example.org"))
        XCTAssertEqual(try request("example.org"), removal)
    }

    func test_an_id_the_service_holds_for_another_site_keeps_the_block() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        let removal = try store.requestRemoval("example.org", rule: .custom, now: Date())
        // The service already holds this id for another site: contradictory, so nothing changes.
        XCTAssertEqual(try service.ownerRequest("POST", "/requests/site-removal",
                                                json: #"{"id":"\#(removal.id.uuidString.lowercased())","domain":"example.net"}"#), 200)
        await assertReconcile(changed: false)
        XCTAssertEqual(try request("example.org"), removal)
        XCTAssertTrue(try blocked("example.org"))
    }

    func test_a_request_the_service_doesnt_know_stays_open() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        let id = UUID()
        try Data(#"[{"applied":false,"domain":"example.org","id":"\#(id.uuidString)","outcome":"pending","rule":"custom","submitted":true}]"#.utf8)
            .write(to: store.removalsFile)
        await assertReconcile(changed: false)
        XCTAssertEqual(try request("example.org").outcome, .pending)
        XCTAssertTrue(try blocked("example.org"))
    }

    func test_a_wrong_owner_key_is_refused_and_changes_nothing() async throws {
        let origin = try service.pairing().origin.absoluteString
        try store.savePartnerPairing(try PartnerPairing(code: "\(origin)#\(String(repeating: "k", count: 43))", allowLoopbackHTTP: true))
        try store.add("example.org")
        await model.requestRemoval("example.org", rule: .custom)
        XCTAssertFalse(try request("example.org").submitted)
        XCTAssertTrue(try blocked("example.org"))
    }

    func test_adding_the_site_back_cancels_the_request_and_a_later_approval_changes_nothing() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        await model.requestRemoval("example.org", rule: .custom)
        let removal = try request("example.org")
        _ = await model.add("example.org")
        XCTAssertEqual(try store.removals(), [])

        XCTAssertEqual(try service.decide(removal.id, role: .primary, approve: true), 200)
        await assertReconcile(changed: false)
        XCTAssertTrue(try blocked("example.org"))
    }

    func test_requests_made_before_pairing_are_cancelled_and_never_apply() async throws {
        try store.add("example.org")
        try store.add("example.net")
        let start = Date()
        let local = try store.requestRemoval("example.org", rule: .custom, now: start)
        XCTAssertEqual(local.deadline, start.addingTimeInterval(RuleStore.removalDelay))
        XCTAssertFalse(local.partnerDecides)

        try store.savePartnerPairing(try service.pairing())
        XCTAssertEqual(try request("example.org").outcome, .cancelled)
        XCTAssertEqual(try request("example.org").status, "Cancelled when you paired")
        XCTAssertFalse(try store.applyDueRemovals(now: start.addingTimeInterval(30 * day)))
        XCTAssertTrue(try blocked("example.org"))

        // A pairing file that appeared without the app cancels them too.
        try FileManager.default.removeItem(at: store.pairingFile)
        let other = try store.requestRemoval("example.net", rule: .custom, now: start)
        XCTAssertFalse(other.partnerDecides)
        try Data("{}".utf8).write(to: store.pairingFile)
        XCTAssertFalse(try store.applyDueRemovals(now: start.addingTimeInterval(30 * day)))
        XCTAssertEqual(try request("example.net").outcome, .cancelled)
        XCTAssertTrue(try blocked("example.net"))
    }

    func test_an_unreadable_pairing_makes_requests_wait_for_the_service() async throws {
        try store.add("example.org")
        try Data("not a pairing".utf8).write(to: store.pairingFile)
        await model.requestRemoval("example.org", rule: .custom)
        let removal = try request("example.org")
        XCTAssertTrue(removal.partnerDecides)
        XCTAssertFalse(removal.submitted)
        await assertReconcile(changed: false)
        XCTAssertFalse(try store.applyDueRemovals(now: Date().addingTimeInterval(365 * day)))
        XCTAssertTrue(try blocked("example.org"))
    }

    func test_without_a_pairing_removals_still_wait_seven_days_on_this_mac() async throws {
        try store.add("example.org")
        await model.requestRemoval("example.org", rule: .custom)
        let removal = try request("example.org")
        XCTAssertFalse(removal.partnerDecides)
        XCTAssertEqual(model.removalMessage, "Removal requested for example.org. It applies in seven days.")
        await assertReconcile(changed: false)
        let deadline = try XCTUnwrap(removal.deadline)
        XCTAssertFalse(try store.applyDueRemovals(now: deadline.addingTimeInterval(-1)))
        XCTAssertTrue(try store.applyDueRemovals(now: deadline))
        XCTAssertFalse(try blocked("example.org"))
    }
}

final class SiteRemovalFileTests: XCTestCase {
    private var folder: URL!
    private var store: RuleStore!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = RuleStore(directory: folder)
        try store.add("example.org")
        addTeardownBlock { [folder] in try? FileManager.default.removeItem(at: folder!) }
    }

    private func write(_ entry: String) throws {
        try Data("[\(entry)]".utf8).write(to: store.removalsFile)
    }

    func test_requests_saved_before_partner_removals_still_read_and_apply() throws {
        let id = UUID()
        try write(#"{"applied":false,"deadline":"2026-01-01T00:00:00Z","domain":"example.org","id":"\#(id.uuidString)","rule":"custom"}"#)
        let removal = try XCTUnwrap(store.removals().first)
        XCTAssertEqual(removal.id, id)
        XCTAssertFalse(removal.partnerDecides)
        XCTAssertEqual(removal.outcome, .pending)
        XCTAssertTrue(try store.applyDueRemovals(now: Date()))
        XCTAssertEqual(try store.policy().decide("example.org"), .allow)
    }

    func test_combinations_the_app_never_writes_keep_every_block() throws {
        let id = UUID().uuidString
        let entries = [
            // A request waiting on this Mac's clock that the service also holds.
            #"{"applied":false,"deadline":"2026-01-01T00:00:00Z","domain":"example.org","id":"\#(id)","rule":"custom","submitted":true}"#,
            // An approval that was never applied.
            #"{"applied":false,"domain":"example.org","id":"\#(id)","outcome":"approved","rule":"custom","submitted":true}"#,
            // Applied after a denial.
            #"{"applied":true,"domain":"example.org","id":"\#(id)","outcome":"denied","rule":"custom","submitted":true}"#,
            // A decision on a request the service never confirmed.
            #"{"applied":false,"domain":"example.org","id":"\#(id)","outcome":"denied","rule":"custom"}"#,
            // An unknown outcome and a domain that isn't normalized.
            #"{"applied":false,"domain":"example.org","id":"\#(id)","outcome":"maybe","rule":"custom","submitted":true}"#,
            #"{"applied":false,"deadline":"2026-01-01T00:00:00Z","domain":"Example.org","id":"\#(id)","rule":"custom"}"#,
        ]
        for entry in entries {
            try write(entry)
            XCTAssertThrowsError(try store.removals(), entry)
            XCTAssertThrowsError(try store.applyDueRemovals(now: Date()), entry)
            XCTAssertEqual(try store.policy().decide("example.org"), .block, entry)
        }
    }

    func test_only_an_answer_about_this_exact_request_counts() throws {
        let id = UUID().uuidString.lowercased()
        func outcome(_ json: String) throws -> RemovalOutcome {
            try PartnerClient.removalOutcome(Data(json.utf8), id: id, domain: "example.org")
        }
        XCTAssertEqual(try outcome(#"{"id":"\#(id)","domain":"example.org","outcome":"approved"}"#), .approved)
        XCTAssertEqual(try outcome(#"{"id":"\#(id)","domain":"example.org","outcome":"timed_out"}"#), .timedOut)
        for reply in [
            #"{"id":"\#(UUID().uuidString.lowercased())","domain":"example.org","outcome":"approved"}"#,
            #"{"id":"\#(id)","domain":"example.net","outcome":"approved"}"#,
            #"{"id":"\#(id)","domain":"example.org","outcome":"cancelled"}"#,
            #"{"id":"\#(id)","domain":"example.org","outcome":"yes"}"#,
            #"{"id":"\#(id)","domain":"example.org"}"#,
            #"[]"#, "",
        ] {
            XCTAssertThrowsError(try outcome(reply), reply) {
                XCTAssertEqual($0 as? PartnerServiceError, .unavailable)
            }
        }
    }
}
