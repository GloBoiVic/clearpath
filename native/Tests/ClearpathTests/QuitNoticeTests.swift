import ClearpathBrowser
import Darwin
import Foundation
import XCTest
@testable import Clearpath
@testable import ClearpathCore

/// The quit notice to the real partner service on loopback, with synthetic partners.
@MainActor
final class QuitNoticeTests: XCTestCase {
    private var service: PartnerServiceProcess!
    private let start = Date().timeIntervalSince1970

    override func setUp() async throws {
        service = try PartnerServiceProcess(clock: start)
        addTeardownBlock { [service] in service?.stop() }
    }

    /// Clearpath doesn't open again within the two minutes the service waits after a quit.
    private func staysQuit(_ client: PartnerClient) async throws {
        try service.setClock(start + 121)
        // Reading the partners' status also runs the service's pass that writes queued email.
        _ = try await client.status()
    }

    /// The subjects of the check-in emails the service wrote.
    private func checkInSubjects() throws -> [String] {
        let mail = service.state.appendingPathComponent("mail")
        return try FileManager.default.contentsOfDirectory(at: mail, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("check-in-") }
            .flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .compactMap { $0.split(separator: "\n").first { $0.hasPrefix("Subject: ") }.map(String.init) }
    }

    private func pairedStore() throws -> RuleStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = RuleStore(directory: folder)
        try store.savePartnerPairing(try service.pairing())
        return store
    }

    func test_quitting_a_paired_mac_emails_the_accepted_partners_when_it_stays_quit() async throws {
        let client = PartnerClient(pairing: try service.pairing())
        try await client.invite(.primary, email: "primary@example.test", revision: 0)
        try service.accept(.primary)
        try await client.invite(.backup, email: "backup@example.test", revision: 0)

        let notice = await Quitting.send(store: try pairedStore(), allowLoopbackHTTP: true)
        XCTAssertEqual(notice, .sent)
        XCTAssertEqual(try checkInSubjects(), [])
        try await staysQuit(client)
        XCTAssertEqual(try checkInSubjects(), ["Subject: Clearpath was quit"], "Only the accepted partner is told.")
    }

    func test_an_unpaired_mac_sends_nothing_and_an_unreadable_pairing_is_not_sent() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let unpaired = await Quitting.send(store: RuleStore(directory: folder), allowLoopbackHTTP: true)
        XCTAssertEqual(unpaired, .notPaired)
        let noStore = await Quitting.send(store: nil, allowLoopbackHTTP: true)
        XCTAssertEqual(noStore, .notSent)
        let unreadable = await QuitNotice.send(.failure(ClearpathError.failed("unreadable")))
        XCTAssertEqual(unreadable, .notSent)
        XCTAssertEqual(try checkInSubjects(), [])
    }

    func test_a_refused_key_or_a_stopped_service_is_not_sent() async throws {
        let origin = try service.pairing().origin.absoluteString
        let stranger = try PartnerPairing(code: "\(origin)#\(String(repeating: "k", count: 43))", allowLoopbackHTTP: true)
        let refused = await QuitNotice.send(.success(stranger))
        XCTAssertEqual(refused, .notSent)
        let pairing = try service.pairing()
        service.stop()
        let stopped = await QuitNotice.send(.success(pairing))
        XCTAssertEqual(stopped, .notSent)
    }

    func test_a_service_that_never_answers_is_given_up_on_at_the_limit() async throws {
        XCTAssertEqual(QuitNotice.limit, .seconds(3))
        // A loopback listener that accepts connections into its backlog and never answers.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, length) == 0 && Darwin.listen(listener, 4) == 0
                    && getsockname(listener, $0, &length) == 0
            }
        }
        XCTAssertTrue(bound)
        let port = Int(UInt16(bigEndian: address.sin_port))
        let silent = try PartnerPairing(code: "http://127.0.0.1:\(port)#\(String(repeating: "k", count: 43))",
                                        allowLoopbackHTTP: true)
        let start = ContinuousClock.now
        let notice = await QuitNotice.send(.success(silent), limit: .milliseconds(500))
        XCTAssertEqual(notice, .notSent)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), "Quitting doesn't wait for the 5-second timeout.")
    }

    func test_halted_check_ins_send_nothing_more_and_halting_does_not_wait() async throws {
        let store = try pairedStore()
        // Protection is still being checked, so this check-in waits to settle when it is halted.
        let checkIns = PartnerCheckIns(store: store, allowLoopbackHTTP: true, protection: ProtectionModel(), runs: nil)
        let waiting = Task { await checkIns.checkIn() }
        try await Task.sleep(for: .milliseconds(200))
        checkIns.halt()
        await waiting.value
        await checkIns.checkIn()
        XCTAssertEqual(try checkInSubjects(), [])
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [service.state.appendingPathComponent("pairing.sqlite3").path,
                             "SELECT IFNULL(last_received, 'never') FROM check_in"]
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines), "never")
    }

    /// Clearpath starting on a Mac where `store` was used before and its last run ended unaccounted for.
    private func startAfterForceQuit(_ store: RuleStore) throws -> RunTracker {
        try? FileManager.default.removeItem(at: store.runsFile)
        let runs = RunTracker(store: store)
        XCTAssertNotNil(runs.unreportedStop)
        return runs
    }

    private func acceptedPartner() async throws -> PartnerClient {
        let client = PartnerClient(pairing: try service.pairing())
        try await client.invite(.primary, email: "primary@example.test", revision: 0)
        try service.accept(.primary)
        return client
    }

    func test_the_check_in_after_a_force_quit_tells_the_partners_once() async throws {
        let client = try await acceptedPartner()
        try await client.checkIn(complete: true)
        let store = try pairedStore()
        let runs = try startAfterForceQuit(store)
        let protection = ProtectionModel()
        let checkIns = PartnerCheckIns(store: store, allowLoopbackHTTP: true, protection: protection, runs: runs,
                                       settle: 0)
        await checkIns.checkIn()
        XCTAssertNil(runs.unreportedStop)
        XCTAssertNil(store.runRecord()?.unreportedStop)
        await checkIns.checkIn()
        // Reading the partners' status also runs the service's pass that writes queued email.
        _ = try await client.status()
        XCTAssertEqual(try checkInSubjects(), ["Subject: Clearpath stopped unexpectedly"])
    }

    func test_a_check_in_that_fails_keeps_the_stop_for_the_next_one() async throws {
        let store = try pairedStore()
        let runs = try startAfterForceQuit(store)
        let stop = runs.unreportedStop
        service.stop()
        let checkIns = PartnerCheckIns(store: store, allowLoopbackHTTP: true, protection: ProtectionModel(), runs: runs,
                                       settle: 0)
        await checkIns.checkIn()
        XCTAssertEqual(runs.unreportedStop, stop)
        XCTAssertEqual(store.runRecord()?.unreportedStop, stop)
    }

    func test_a_quit_after_which_clearpath_reopens_itself_sends_one_email() async throws {
        let client = try await acceptedPartner()
        try await client.checkIn(complete: true)
        let notice = await Quitting.send(store: try pairedStore(), allowLoopbackHTTP: true)
        XCTAssertEqual(notice, .sent)
        try service.setClock(start + 6)
        try await client.checkIn(complete: true)
        try await staysQuit(client)
        XCTAssertEqual(try checkInSubjects(), ["Subject: Clearpath was quit and reopened"])
    }

    func test_quitting_before_a_stop_was_reported_tells_the_partners_of_both() async throws {
        let client = try await acceptedPartner()
        try await client.checkIn(complete: true)
        let store = try pairedStore()
        let stop = try XCTUnwrap(try startAfterForceQuit(store).unreportedStop)
        let notice = await Quitting.send(store: store, allowLoopbackHTTP: true, stop: (id: stop, complete: true))
        XCTAssertEqual(notice, .sent)
        try await staysQuit(client)
        XCTAssertEqual(try checkInSubjects().sorted(),
                       ["Subject: Clearpath stopped unexpectedly", "Subject: Clearpath was quit"])
    }

    func test_a_stop_that_cannot_be_reported_keeps_the_quit_from_being_sent() async throws {
        let client = try await acceptedPartner()
        try await client.checkIn(complete: true)
        // The service refuses this id, so the check-in fails while a quit notice would succeed.
        let refused = try XCTUnwrap(UUID(uuidString: "0B4F6A0E-3C2D-1E5F-8A9B-1C2D3E4F5A6B"))
        let notice = await Quitting.send(store: try pairedStore(), allowLoopbackHTTP: true,
                                         stop: (id: refused, complete: true))
        XCTAssertEqual(notice, .notSent)
        _ = try await client.status()
        XCTAssertEqual(try checkInSubjects(), [], "The service would take the stop to be this quit.")
    }

    /// Clearpath ended with a signal: what the record holds when the service is asked, and afterwards.
    private func endBySignal(sessionEnding: Bool, notice: QuitNotice) async throws -> (asked: RunRecord?, after: RunRecord) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = RuleStore(directory: folder)
        let runs = RunTracker(store: store)
        var asked: RunRecord?
        await Quitting.endedBySignal(runs, sessionEnding: { sessionEnding }) {
            asked = store.runRecord()
            return notice
        }
        return (asked, try XCTUnwrap(store.runRecord()))
    }

    func test_an_end_signal_tells_the_service_unless_the_login_session_is_ending() async throws {
        let logout = try await endBySignal(sessionEnding: true, notice: .sent)
        XCTAssertNil(logout.asked, "Nobody is told of a logout.")
        XCTAssertNotNil(logout.after.runs.first?.endedWithSession)

        let told = try await endBySignal(sessionEnding: false, notice: .sent)
        XCTAssertEqual(told.asked?.runs.count, 1)
        XCTAssertNil(told.asked?.runs.first?.endedWithSession, "One to report until the service has it.")
        XCTAssertEqual(told.after.runs, [])
        let unpaired = try await endBySignal(sessionEnding: false, notice: .notPaired)
        XCTAssertEqual(unpaired.after.runs, [])

        let untold = try await endBySignal(sessionEnding: false, notice: .notSent)
        XCTAssertEqual(untold.after.runs.count, 1, "The next start reports it.")
        XCTAssertNil(untold.after.runs.first?.endedWithSession)
    }

    func test_only_a_quit_the_user_chooses_tells_the_service() {
        let now = ContinuousClock.now
        // Quit Clearpath, Cmd-Q, or a quit request from another app with no reason.
        XCTAssertTrue(Quitting.notifies(quitReason: false, poweringOffSince: nil, now: now, quietly: false))
        // macOS logging out, restarting or shutting down gives a reason or announces it first.
        XCTAssertFalse(Quitting.notifies(quitReason: true, poweringOffSince: nil, now: now, quietly: false))
        XCTAssertFalse(Quitting.notifies(quitReason: false, poweringOffSince: now - .seconds(30), now: now,
                                         quietly: false))
        // A logout that was cancelled long ago doesn't hide a later quit.
        XCTAssertTrue(Quitting.notifies(quitReason: false, poweringOffSince: now - .seconds(121), now: now,
                                        quietly: false))
        // After Leave Clearpath, or when the copy in Applications takes over.
        XCTAssertFalse(Quitting.notifies(quitReason: false, poweringOffSince: nil, now: now, quietly: true))
    }
}
