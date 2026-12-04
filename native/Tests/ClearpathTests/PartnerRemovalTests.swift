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
        XCTAssertEqual(model.note?.text, removal.requestedMessage)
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
        // The window's regular read drops the "Removal requested" note once the request is answered.
        XCTAssertEqual(model.note?.request, first.id)
        await assertReconcile(changed: false)
        await model.refreshRequests()
        XCTAssertNil(model.note)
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
        XCTAssertEqual(model.note?.text, removal.requestedMessage)
        await assertReconcile(changed: false)
        XCTAssertFalse(try store.applyDueRemovals(now: Date().addingTimeInterval(365 * day)))
        XCTAssertTrue(try blocked("example.org"))
        XCTAssertEqual(try request("example.org"), removal)
    }

    /// Gives the store one adult-list rule, `adult.example`.
    private func addAdultRule() throws {
        _ = try store.policy()
        try store.withLock { try store.update(try store.lockedPolicy()) { $0["adult"] = ["adult.example"] } }
    }

    /// Saves an open request that the service confirmed but doesn't hold.
    private func saveUnknownRequest(_ domain: String, rule: RemovalRule) throws -> UUID {
        let id = UUID()
        try Data(#"[{"applied":false,"domain":"\#(domain)","id":"\#(id.uuidString)","outcome":"pending","rule":"\#(rule.rawValue)","submitted":true}]"#.utf8)
            .write(to: store.removalsFile)
        return id
    }

    /// Makes the service hold a request with this id, as if it had received it.
    private func serviceReceives(_ id: UUID, domain: String) throws {
        XCTAssertEqual(try service.ownerRequest("POST", "/requests/site-removal",
                                                json: #"{"id":"\#(id.uuidString.lowercased())","domain":"\#(domain)"}"#), 200)
    }

    func test_an_id_the_service_holds_for_another_site_can_be_closed_and_keeps_the_block() async throws {
        try await pairWithAcceptedPartner()
        try addAdultRule()
        let removal = try store.requestRemoval("adult.example", rule: .adult, now: Date())
        // The service already holds this id for another site: contradictory, so nothing applies.
        try serviceReceives(removal.id, domain: "example.net")
        await model.refresh(includeRequests: true)
        var stuck = try request("adult.example")
        XCTAssertEqual(stuck.problem, .disputed)
        XCTAssertFalse(stuck.submitted)
        XCTAssertEqual(stuck.outcome, .pending)
        XCTAssertTrue(stuck.closable)
        XCTAssertEqual(stuck.status, "The partner service has this request for another site")
        XCTAssertEqual(model.pendingCount, 1)
        XCTAssertTrue(try blocked("www.adult.example"))
        // Request removal keeps returning the stuck request until it is closed.
        XCTAssertEqual(try store.requestRemoval("adult.example", rule: .adult, now: Date()).id, removal.id)

        await model.closeRequest(stuck)
        stuck = try request("adult.example")
        XCTAssertEqual(stuck.outcome, .closed)
        XCTAssertTrue(stuck.finished)
        XCTAssertFalse(stuck.applied)
        XCTAssertFalse(stuck.closable)
        XCTAssertEqual(stuck.status, "Closed, still blocked")
        XCTAssertEqual(model.note?.text,
                       "Closed the request for adult.example. It stays blocked, and you can request removal again.")
        XCTAssertEqual(model.pendingCount, 0)
        XCTAssertEqual(try store.policy().allow, [])
        XCTAssertTrue(try blocked("www.adult.example"))
        // A closed request is never asked about or applied again.
        await assertReconcile(changed: false)
        XCTAssertEqual(try request("adult.example"), stuck)

        // A new request gets a new id, which the service takes.
        await model.requestRemoval("adult.example", rule: .adult)
        let again = try request("adult.example")
        XCTAssertNotEqual(again.id, removal.id)
        XCTAssertTrue(again.submitted)
        XCTAssertNil(again.problem)
        XCTAssertEqual(again.status, "Waiting for a partner")
    }

    func test_a_request_the_service_doesnt_know_can_be_closed_and_keeps_the_block() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        let id = try saveUnknownRequest("example.org", rule: .custom)
        await model.refresh(includeRequests: true)
        let stuck = try request("example.org")
        XCTAssertEqual(stuck.problem, .unknown)
        XCTAssertEqual(stuck.outcome, .pending)
        XCTAssertEqual(stuck.status, "The partner service doesn’t have this request")
        XCTAssertTrue(stuck.closable)
        XCTAssertTrue(try blocked("example.org"))

        await model.closeRequest(stuck)
        XCTAssertEqual(try request("example.org").outcome, .closed)
        XCTAssertTrue(try blocked("example.org"))
        // A later answer for the same id changes nothing: the request is closed on this Mac.
        try serviceReceives(id, domain: "example.org")
        XCTAssertEqual(try service.decide(id, role: .primary, approve: true), 200)
        await assertReconcile(changed: false)
        XCTAssertEqual(try request("example.org").outcome, .closed)
        XCTAssertTrue(try blocked("example.org"))
    }

    func test_only_a_request_the_service_cant_resolve_can_be_closed() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        await model.requestRemoval("example.org", rule: .custom)
        let waiting = try request("example.org")
        XCTAssertEqual(waiting.status, "Waiting for a partner")
        XCTAssertFalse(waiting.closable)
        XCTAssertThrowsError(try store.closeRemoval(waiting.id))
        await model.closeRequest(waiting)
        XCTAssertEqual(model.note?.text, "This request can’t be closed.")
        XCTAssertEqual(try request("example.org"), waiting)
        XCTAssertThrowsError(try store.closeRemoval(UUID()))
    }

    func test_a_request_the_service_knows_again_goes_back_to_waiting() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        let id = try saveUnknownRequest("example.org", rule: .custom)
        await assertReconcile(changed: false)
        XCTAssertEqual(try request("example.org").problem, .unknown)

        try serviceReceives(id, domain: "example.org")
        await model.refresh(includeRequests: true)
        let removal = try request("example.org")
        XCTAssertNil(removal.problem)
        XCTAssertFalse(removal.closable)
        XCTAssertEqual(removal.status, "Waiting for a partner")
        XCTAssertEqual(try service.decide(id, role: .primary, approve: true), 200)
        await assertReconcile(changed: true)
        XCTAssertFalse(try blocked("example.org"))
    }

    func test_asking_about_a_request_that_keeps_failing_backs_off() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        let id = try saveUnknownRequest("example.org", rule: .custom)
        func reconcile(at now: TimeInterval, ignoringBackoff: Bool = false) async {
            _ = await store.reconcilePartnerRemovals(allowLoopbackHTTP: true, now: now, ignoringBackoff: ignoringBackoff)
        }
        // Failures at 0 and 60: the next ask waits a minute, then two.
        await reconcile(at: 0)
        await reconcile(at: 60)
        XCTAssertEqual(try request("example.org").problem, .unknown)
        try serviceReceives(id, domain: "example.org")
        await reconcile(at: 179)
        XCTAssertEqual(try request("example.org").problem, .unknown, "asked before its wait ended")
        await reconcile(at: 180)
        XCTAssertNil(try request("example.org").problem)

        // Opening or refreshing Blocked sites asks at once.
        let other = try saveUnknownRequest("example.org", rule: .custom)
        await reconcile(at: 1000)
        try serviceReceives(other, domain: "example.org")
        await reconcile(at: 1001)
        XCTAssertEqual(try request("example.org").problem, .unknown)
        await reconcile(at: 1002, ignoringBackoff: true)
        XCTAssertNil(try request("example.org").problem)
    }

    func test_a_request_that_was_answered_is_asked_about_every_time() async throws {
        try await pairWithAcceptedPartner()
        try store.add("example.org")
        await model.requestRemoval("example.org", rule: .custom)
        let removal = try request("example.org")
        for now in [0.0, 1, 2] {
            _ = await store.reconcilePartnerRemovals(allowLoopbackHTTP: true, now: now)
        }
        XCTAssertEqual(try service.decide(removal.id, role: .primary, approve: false), 200)
        _ = await store.reconcilePartnerRemovals(allowLoopbackHTTP: true, now: 3)
        XCTAssertEqual(try request("example.org").outcome, .denied)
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
        XCTAssertEqual(model.note?.text, "Removal requested for example.org. It applies in seven days.")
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
            // Closed without a problem, closed and applied, and closed on this Mac's clock.
            #"{"applied":false,"domain":"example.org","id":"\#(id)","outcome":"closed","rule":"custom","submitted":true}"#,
            #"{"applied":true,"domain":"example.org","id":"\#(id)","outcome":"closed","problem":"unknown","rule":"custom","submitted":true}"#,
            #"{"applied":false,"deadline":"2026-01-01T00:00:00Z","domain":"example.org","id":"\#(id)","outcome":"closed","problem":"unknown","rule":"custom"}"#,
            // A problem on a decided request, on a request waiting on this Mac's clock, and an unknown problem.
            #"{"applied":true,"domain":"example.org","id":"\#(id)","outcome":"approved","problem":"unknown","rule":"custom","submitted":true}"#,
            #"{"applied":false,"domain":"example.org","id":"\#(id)","outcome":"denied","problem":"disputed","rule":"custom","submitted":true}"#,
            #"{"applied":false,"deadline":"2026-01-01T00:00:00Z","domain":"example.org","id":"\#(id)","problem":"unknown","rule":"custom"}"#,
            #"{"applied":false,"domain":"example.org","id":"\#(id)","outcome":"pending","problem":"gone","rule":"custom","submitted":true}"#,
            // An unknown request the service never confirmed: only a confirmed request can be unknown.
            #"{"applied":false,"domain":"example.org","id":"\#(id)","outcome":"pending","problem":"unknown","rule":"custom"}"#,
        ]
        for entry in entries {
            try write(entry)
            XCTAssertThrowsError(try store.removals(), entry)
            XCTAssertThrowsError(try store.applyDueRemovals(now: Date()), entry)
            XCTAssertEqual(try store.policy().decide("example.org"), .block, entry)
        }
    }

    func test_requests_saved_before_problems_read_and_new_fields_survive_a_save() throws {
        let open = UUID(), closed = UUID()
        try write(#"{"applied":false,"domain":"example.org","id":"\#(open.uuidString)","outcome":"pending","rule":"custom","submitted":true}"#
                  + #",{"applied":false,"domain":"example.org","id":"\#(closed.uuidString)","outcome":"closed","problem":"disputed","rule":"custom"}"#)
        var requests = try store.removals()
        XCTAssertNil(requests[0].problem)
        XCTAssertFalse(requests[0].closable)
        XCTAssertEqual(requests[1].outcome, .closed)
        XCTAssertEqual(requests[1].problem, .disputed)
        XCTAssertTrue(requests[1].finished)
        requests[0].problem = .unknown
        try store.save(requests)
        XCTAssertEqual(try store.removals(), requests)
        XCTAssertTrue(try store.removals()[0].closable)
        XCTAssertEqual(try store.policy().decide("example.org"), .block)
    }

    func test_closing_a_stuck_request_frees_its_pending_place() throws {
        try Data("{}".utf8).write(to: store.pairingFile)
        let domains = (0..<RuleStore.pendingLimit).map { "site\($0).example" }
        _ = try store.addList(domains.joined(separator: "\n"))
        try store.add("extra.example")
        for domain in domains { try store.requestRemoval(domain, rule: .custom, now: Date()) }
        XCTAssertThrowsError(try store.requestRemoval("extra.example", rule: .custom, now: Date())) {
            XCTAssertEqual($0 as? ClearpathError, .refused("The pending request list is full."))
        }
        let stuck = try XCTUnwrap(store.removals().first)
        // Never confirmed, so it can't be unknown to the service, only disputed.
        try store.recordPartnerProblem(stuck.id, .unknown)
        XCTAssertNil(try store.removals().first?.problem)
        try store.recordPartnerProblem(stuck.id, .disputed)
        try store.closeRemoval(stuck.id)
        XCTAssertEqual(try store.removals().filter { !$0.finished }.count, RuleStore.pendingLimit - 1)
        XCTAssertNoThrow(try store.requestRemoval("extra.example", rule: .custom, now: Date()))
        XCTAssertEqual(try store.policy().decide(stuck.domain), .block)
    }

    func test_backoff_waits_a_minute_doubling_to_an_hour() {
        XCTAssertEqual([1, 2, 3, 6, 7, 100].map(RemovalBackoff.wait(after:)), [60, 120, 240, 1920, 3600, 3600])
        let backoff = RemovalBackoff(), id = UUID()
        XCTAssertTrue(backoff.due(id, now: 0))
        backoff.failed(id, now: 0)
        XCTAssertFalse(backoff.due(id, now: 59))
        XCTAssertTrue(backoff.due(id, now: 60))
        backoff.failed(id, now: 60)
        XCTAssertFalse(backoff.due(id, now: 179))
        backoff.answered(id)
        XCTAssertTrue(backoff.due(id, now: 61))
        backoff.failed(id, now: 0)
        backoff.keep([])
        XCTAssertTrue(backoff.due(id, now: 1))
        let before = RemovalBackoff.now
        XCTAssertGreaterThan(before, 0)
        XCTAssertGreaterThanOrEqual(RemovalBackoff.now, before)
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
            #"{"id":"\#(id)","domain":"example.org","outcome":"cancelled"}"#,
            #"{"id":"\#(id)","domain":"example.org","outcome":"closed"}"#,
            #"{"id":"\#(id)","domain":"example.org","outcome":"yes"}"#,
            #"{"id":"\#(id)","domain":"example.org"}"#,
            #"[]"#, "",
        ] {
            XCTAssertThrowsError(try outcome(reply), reply) {
                XCTAssertEqual($0 as? PartnerServiceError, .unavailable)
            }
        }
        // The same id for another site is the service holding it for that site.
        XCTAssertThrowsError(try outcome(#"{"id":"\#(id)","domain":"example.net","outcome":"approved"}"#)) {
            XCTAssertEqual($0 as? PartnerServiceError, .conflict)
        }
    }
}
