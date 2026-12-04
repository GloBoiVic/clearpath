import Darwin
import Foundation
import Network
import XCTest
@testable import Clearpath
@testable import ClearpathCore

final class PartnerCopyTests: XCTestCase {
    func test_the_approved_copy_has_every_text_the_app_shows() throws {
        let file = PartnerServiceProcess.root.appendingPathComponent("clearpath/partner-copy.json")
        let copy = try XCTUnwrap(PartnerCopy(data: try Data(contentsOf: file)))
        XCTAssertEqual(copy[.send], "Send invitation")
        XCTAssertEqual(copy[PartnerRole.backup], "Backup partner")
        XCTAssertNil(PartnerCopy(data: Data(#"{"settings":{"send":"Send invitation"}}"#.utf8)))
    }
}

/// The partner screens' model against the real service on loopback, with synthetic partners.
@MainActor
final class PartnerModelTests: XCTestCase {
    private var service: PartnerServiceProcess!
    private var folder: URL!
    private var store: RuleStore!
    private var model: PartnerModel!

    override func setUp() async throws {
        service = try PartnerServiceProcess()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = RuleStore(directory: folder)
        model = PartnerModel(store: store, allowLoopbackHTTP: true)
        addTeardownBlock { [service, folder] in
            service?.stop()
            try? FileManager.default.removeItem(at: folder!)
        }
    }

    private func code(key: String? = nil) throws -> String {
        let key = try key ?? String(contentsOf: service.state.appendingPathComponent("owner-key"), encoding: .ascii)
        return "http://127.0.0.1:\(service.port)#\(key)"
    }

    func test_pairs_once_only_with_a_code_the_service_accepts() async throws {
        await model.refresh()
        XCTAssertEqual(model.phase, .unpaired)

        model.code = "not a code"
        await model.pair()
        XCTAssertEqual(model.feedback, .pairingInvalid)

        model.code = try code(key: String(repeating: "k", count: 43))
        await model.pair()
        XCTAssertEqual(model.feedback, .pairingRefused)
        XCTAssertNil(try store.partnerPairing(allowLoopbackHTTP: true))

        model.code = try code()
        await model.pair()
        XCTAssertNotNil(model.status)
        XCTAssertNil(model.feedback, "the earlier refusal must not stay on screen")
        XCTAssertEqual(model.code, "")
        XCTAssertEqual(try store.partnerPairing(allowLoopbackHTTP: true)?.origin.port, service.port)

        // Another model, as after a restart, loads the saved pairing.
        let restarted = PartnerModel(store: store, allowLoopbackHTTP: true)
        await restarted.refresh()
        XCTAssertEqual(restarted.status?.slots[.primary]?.status, .empty)
    }

    func test_the_shipping_app_refuses_a_loopback_pairing() async throws {
        XCTAssertFalse(PartnerModel.loopbackForVMCheck)
        let app = PartnerModel(store: store)
        app.code = try code()
        await app.pair()
        XCTAssertEqual(app.feedback, .pairingInvalid)
        XCTAssertNil(try store.partnerPairing(allowLoopbackHTTP: true))

        try store.savePartnerPairing(try PartnerPairing(code: try code(), allowLoopbackHTTP: true))
        await app.refresh()
        XCTAssertEqual(app.phase, .unavailable(.unavailablePairing))
    }

    func test_invites_replaces_and_requests_a_change() async throws {
        model.code = try code()
        await model.pair()

        let sent = await model.submit(.primary, slot: try XCTUnwrap(model.status?.slots[.primary]), email: "primary@example.test", change: false)
        XCTAssertTrue(sent)
        var primary = try XCTUnwrap(model.status?.slots[.primary])
        XCTAssertEqual(primary.status, .pending)

        let refused = await model.submit(.backup, slot: try XCTUnwrap(model.status?.slots[.backup]), email: "not an address", change: false)
        XCTAssertFalse(refused)
        XCTAssertEqual(model.feedback, .invalidEmail)
        XCTAssertEqual(model.status?.slots[.backup]?.status, .empty)

        let same = await model.submit(.backup, slot: try XCTUnwrap(model.status?.slots[.backup]), email: "PRIMARY@example.test", change: false)
        XCTAssertFalse(same)
        XCTAssertEqual(model.feedback, .samePartner)
        XCTAssertEqual(model.status?.slots[.backup]?.status, .empty)
        model.clearFeedback()

        // A slot that changed since it was shown is a conflict, and what's shown stays.
        let stale = primary
        await model.submit(.primary, slot: stale, email: "replacement@example.test", change: false)
        XCTAssertNil(model.feedback)
        let conflicted = await model.submit(.primary, slot: stale, email: "replacement@example.test", change: false)
        XCTAssertFalse(conflicted)
        XCTAssertEqual(model.feedback, .conflict)
        XCTAssertNotNil(model.status)

        try service.accept(.primary)
        await model.refresh()
        XCTAssertNil(model.feedback)
        primary = try XCTUnwrap(model.status?.slots[.primary])
        XCTAssertEqual(primary.status, .accepted)

        // A sheet opened to replace the invitation, still open when the partner accepted, sends an
        // invitation, never a partner change, and the service refuses it.
        let invitationAfterAcceptance = await model.submit(.primary, slot: primary, email: "next@example.test", change: false)
        XCTAssertFalse(invitationAfterAcceptance)
        XCTAssertNil(model.status?.slots[.primary]?.change)
        model.clearFeedback()

        await model.submit(.primary, slot: primary, email: "next@example.test", change: true)
        XCTAssertEqual(model.status?.slots[.primary]?.change?.email, "next@example.test")
        XCTAssertEqual(model.status?.slots[.primary]?.change?.outcome, .pending)
    }

    func test_requests_removal_of_an_accepted_partner() async throws {
        model.code = try code()
        await model.pair()
        await model.submit(.backup, slot: try XCTUnwrap(model.status?.slots[.backup]), email: "backup@example.test", change: false)
        // An unaccepted invitation isn't removed through approval.
        await model.remove(.backup, slot: try XCTUnwrap(model.status?.slots[.backup]))
        XCTAssertNil(model.status?.slots[.backup]?.change)

        try service.accept(.backup)
        await model.refresh()
        let backup = try XCTUnwrap(model.status?.slots[.backup])
        await model.remove(.backup, slot: backup)
        XCTAssertNil(model.feedback)
        XCTAssertEqual(model.status?.slots[.backup]?.change?.remove, true)
        XCTAssertEqual(model.status?.slots[.backup]?.change?.outcome, .pending)
        XCTAssertEqual(model.status?.slots[.backup]?.status, .accepted)
        // A second request while one is open is a conflict.
        await model.remove(.backup, slot: try XCTUnwrap(model.status?.slots[.backup]))
        XCTAssertEqual(model.feedback, .conflict)

        XCTAssertEqual(try service.decidePartnerRemoval(role: .backup, approve: false), 200)
        await model.refresh()
        XCTAssertEqual(model.status?.slots[.backup]?.change?.outcome, .denied)
        await model.remove(.backup, slot: try XCTUnwrap(model.status?.slots[.backup]))
        XCTAssertEqual(try service.decidePartnerRemoval(role: .backup, approve: true), 200)
        await model.refresh()
        XCTAssertEqual(model.status?.slots[.backup]?.status, .empty)
        XCTAssertEqual(model.status?.solo, true)
    }

    func test_finishes_setup_solo_or_with_a_partner() async throws {
        model.code = try code()
        await model.pair()
        XCTAssertEqual(model.status?.solo, true)
        await model.finish(solo: true)
        XCTAssertEqual(model.status?.setup, PartnerSetup(complete: true, solo: true))
    }

    func test_an_unreachable_or_refusing_service_shows_the_unavailable_state() async throws {
        model.code = try code()
        await model.pair()
        XCTAssertNotNil(model.status)

        service.stop()
        await model.refresh()
        XCTAssertEqual(model.phase, .unavailable(.unavailableUnreachable))
        XCTAssertNil(model.status)

        await model.refresh()
        XCTAssertEqual(model.phase, .unavailable(.unavailableUnreachable))
    }

    func test_a_pairing_that_cant_be_saved_says_so() async throws {
        await model.refresh()
        XCTAssertEqual(model.phase, .unpaired)
        chmod(folder.path, 0o500)
        defer { chmod(folder.path, 0o700) }
        model.code = try code()
        await model.pair()
        XCTAssertEqual(model.phase, .unpaired)
        XCTAssertEqual(model.feedback, .pairingNotSaved)
        XCTAssertFalse(model.code.isEmpty, "the code stays so the owner can try again")
    }

    func test_pairing_again_while_paired_sends_nothing() async throws {
        model.code = try code()
        await model.pair()
        let listener = try NWListener(using: .tcp, on: .any)
        let connections = ConnectionCount()
        listener.newConnectionHandler = { connection in connections.add(); connection.cancel() }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: .global())
        defer { listener.cancel() }
        XCTAssertEqual(ready.wait(timeout: .now() + 3), .success)
        model.code = "http://127.0.0.1:\(listener.port!.rawValue)#\(String(repeating: "k", count: 43))"
        await model.pair()
        XCTAssertEqual(connections.value, 0)
        XCTAssertEqual(try store.partnerPairing(allowLoopbackHTTP: true)?.origin.port, service.port)
        XCTAssertNotNil(model.status)
    }

    func test_resends_a_pending_invitation_to_the_same_address() async throws {
        model.code = try code()
        await model.pair()
        await model.submit(.primary, slot: try XCTUnwrap(model.status?.slots[.primary]), email: "primary@example.test", change: false)
        let pending = try XCTUnwrap(model.status?.slots[.primary])
        let resent = await model.resend(.primary, slot: pending)
        XCTAssertTrue(resent)
        XCTAssertEqual(model.status?.slots[.primary]?.email, "primary@example.test")
        XCTAssertEqual(model.status?.slots[.primary]?.status, .pending)
        // The slot moved on, so resending what was shown before is a conflict.
        let stale = await model.resend(.primary, slot: pending)
        XCTAssertFalse(stale)
        XCTAssertEqual(model.feedback, .conflict)
        model.clearFeedback()
        XCTAssertNil(model.feedback)
    }

    func test_a_cancelled_first_check_runs_again() async throws {
        try store.savePartnerPairing(try PartnerPairing(code: try code(), allowLoopbackHTTP: true))
        let closed = Task { await model.refresh() }
        closed.cancel()
        await closed.value
        for _ in 0..<50 where model.status == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(model.status?.slots[.primary]?.status, .empty)
    }

    func test_pairing_with_an_unreachable_service_saves_nothing() async throws {
        let pairing = try code()
        service.stop()
        model.code = pairing
        await model.pair()
        XCTAssertEqual(model.feedback, .pairingUnreachable)
        XCTAssertEqual(model.phase, .checking)
        XCTAssertNil(try store.partnerPairing(allowLoopbackHTTP: true))
    }

    func test_a_pairing_the_service_no_longer_accepts_is_unavailable_and_kept() async throws {
        let other = try PartnerPairing(code: try code(key: String(repeating: "k", count: 43)), allowLoopbackHTTP: true)
        try store.savePartnerPairing(other)
        await model.refresh()
        XCTAssertEqual(model.phase, .unavailable(.unavailableRefused))
        XCTAssertEqual(try store.partnerPairing(allowLoopbackHTTP: true), other)
    }
}

private final class ConnectionCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
