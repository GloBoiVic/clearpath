import ClearpathBrowser
import Darwin
import Foundation
import XCTest
@testable import Clearpath
@testable import ClearpathCore

/// Leave Clearpath's notice to the real partner service on loopback, with synthetic partners.
@MainActor
final class UninstallNoticeTests: XCTestCase {
    private var service: PartnerServiceProcess!

    override func setUp() async throws {
        service = try PartnerServiceProcess()
        addTeardownBlock { [service] in service?.stop() }
    }

    /// The check-in emails the service wrote, as their raw text.
    private func checkInMail() throws -> [String] {
        let mail = service.state.appendingPathComponent("mail")
        return try FileManager.default.contentsOfDirectory(at: mail, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("check-in-") }
            .flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .map { try String(contentsOf: $0, encoding: .utf8) }
    }

    /// When the service last received a check-in, from its database.
    private func lastCheckIn() throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [service.state.appendingPathComponent("pairing.sqlite3").path,
                             "SELECT IFNULL(last_received, 'never') FROM check_in"]
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func test_a_paired_mac_tells_the_service_which_emails_the_accepted_partners() async throws {
        let client = PartnerClient(pairing: try service.pairing())
        try await client.invite(.primary, email: "primary@example.test", revision: 0)
        try service.accept(.primary)
        try await client.invite(.backup, email: "backup@example.test", revision: 0)

        let notice = await UninstallNotice.send(.success(try service.pairing()))
        XCTAssertEqual(notice, .sent)
        let mail = try checkInMail()
        XCTAssertEqual(mail.count, 1, "Only the accepted partner is told.")
        XCTAssertTrue(mail[0].contains("To: primary@example.test"))
        XCTAssertTrue(mail[0].contains("Subject: Clearpath was removed"))
    }

    func test_without_a_partner_the_service_accepts_the_notice_and_emails_nobody() async throws {
        let notice = await UninstallNotice.send(.success(try service.pairing()))
        XCTAssertEqual(notice, .sent)
        XCTAssertEqual(try checkInMail(), [])
    }

    func test_an_unpaired_mac_sends_nothing_and_an_unreadable_pairing_is_not_sent() async {
        let unpaired = await UninstallNotice.send(.success(nil))
        XCTAssertEqual(unpaired, .notPaired)
        let unreadable = await UninstallNotice.send(.failure(ClearpathError.failed("unreadable")))
        XCTAssertEqual(unreadable, .notSent)
        XCTAssertEqual(try checkInMail(), [])
    }

    func test_a_refused_key_or_a_stopped_service_is_not_sent() async throws {
        let origin = try service.pairing().origin.absoluteString
        let stranger = try PartnerPairing(code: "\(origin)#\(String(repeating: "k", count: 43))", allowLoopbackHTTP: true)
        let refused = await UninstallNotice.send(.success(stranger))
        XCTAssertEqual(refused, .notSent)
        let pairing = try service.pairing()
        service.stop()
        let stopped = await UninstallNotice.send(.success(pairing))
        XCTAssertEqual(stopped, .notSent)
    }

    func test_a_service_that_never_answers_is_given_up_on_within_the_timeout() async throws {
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
        let notice = await UninstallNotice.send(.success(silent))
        XCTAssertEqual(notice, .notSent)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(8))
    }

    func test_stopped_check_ins_send_nothing_more() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = RuleStore(directory: folder)
        try store.savePartnerPairing(try service.pairing())
        // Protection is still being checked, so this check-in waits to settle when it is stopped.
        let checkIns = PartnerCheckIns(store: store, allowLoopbackHTTP: true, protection: ProtectionModel(), runs: nil)
        let waiting = Task { await checkIns.checkIn() }
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        await checkIns.stop()
        await waiting.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        await checkIns.checkIn()
        XCTAssertEqual(try lastCheckIn(), "never")
    }

    func test_the_window_and_the_result_say_what_partners_are_told() {
        XCTAssertFalse(Uninstaller.paired(.success(nil)))
        XCTAssertTrue(Uninstaller.paired(.success(try! service.pairing())))
        XCTAssertTrue(Uninstaller.paired(.failure(ClearpathError.failed("unreadable"))))
        XCTAssertNil(Uninstaller.partnerLine(.notPaired))
        XCTAssertEqual(Uninstaller.partnerLine(.sent), "Your partner service was told and will email any partners you have.")
        XCTAssertEqual(Uninstaller.partnerLine(.notSent),
                       "Clearpath couldn’t tell your partner service. If you have partners, they’ll hear after 24 hours without a check-in.")
    }
}
