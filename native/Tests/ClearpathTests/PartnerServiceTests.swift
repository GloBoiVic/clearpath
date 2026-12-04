import Foundation
import XCTest
@testable import ClearpathCore

private let key = String(repeating: "a", count: 21) + "-" + String(repeating: "B", count: 20) + "_"

/// The real partner service from `clearpath/partners.py`, on loopback, with synthetic partners.
final class PartnerServiceTests: XCTestCase {
    private var service: PartnerServiceProcess!
    private var client: PartnerClient!

    override func setUpWithError() throws {
        service = try PartnerServiceProcess()
        addTeardownBlock { [service] in service?.stop() }
        client = PartnerClient(pairing: try service.pairing())
    }

    func test_invites_partners_and_reports_their_status() async throws {
        var status = try await client.status()
        XCTAssertEqual(status.slots[.primary]?.status, .empty)
        XCTAssertEqual(status.slots[.backup]?.status, .empty)
        XCTAssertEqual(status.setup, PartnerSetup(complete: false, solo: false))
        XCTAssertTrue(status.solo)
        // The test service has no email account, and says so.
        XCTAssertEqual(status.mail, .off)

        try await client.invite(.primary, email: "primary@example.test", revision: 0)
        status = try await client.status()
        let primary = try XCTUnwrap(status.slots[.primary])
        XCTAssertEqual(primary.status, .pending)
        XCTAssertEqual(primary.email, "primary@example.test")
        XCTAssertFalse(primary.locked)
        XCTAssertFalse(status.solo)

        // Replacing an unaccepted invitation uses its revision; a stale one is a conflict.
        try await client.invite(.primary, email: "other@example.test", revision: primary.revision)
        await XCTAssertThrows(.conflict) { try await self.client.invite(.primary, email: "x@example.test", revision: primary.revision) }
        await XCTAssertThrows(.invalidInput) { try await self.client.invite(.backup, email: "not an address", revision: 0) }
        // One person can't hold both partner slots, whatever the case of the address.
        await XCTAssertThrows(.samePartner) { try await self.client.invite(.backup, email: "Other@Example.test", revision: 0) }
        let replaced = try await client.status()
        XCTAssertEqual(replaced.slots[.primary]?.email, "other@example.test")
    }

    func test_an_accepted_partner_changes_only_through_a_change_request() async throws {
        try await client.invite(.primary, email: "primary@example.test", revision: 0)
        try service.accept(.primary)
        var status = try await client.status()
        var primary = try XCTUnwrap(status.slots[.primary])
        XCTAssertEqual(primary.status, .accepted)
        XCTAssertTrue(primary.locked)

        await XCTAssertThrows(.conflict) { try await self.client.invite(.primary, email: "x@example.test", revision: primary.revision) }
        try await client.requestChange(.primary, email: "next@example.test", revision: primary.revision)
        status = try await client.status()
        primary = try XCTUnwrap(status.slots[.primary])
        XCTAssertEqual(primary.change, try JSONDecoder().decode(PartnerSlot.Change.self,
                                                                from: Data(#"{"email":"next@example.test","outcome":"pending"}"#.utf8)))
        await XCTAssertThrows(.conflict) { try await self.client.requestChange(.primary, email: "y@example.test", revision: primary.revision) }
    }

    func test_an_accepted_partner_is_removed_only_through_approval() async throws {
        await XCTAssertThrows(.conflict) { try await self.client.requestRemoval(.primary, revision: 0) }
        try await client.invite(.primary, email: "primary@example.test", revision: 0)
        let pending = try await client.status()
        let invited = try XCTUnwrap(pending.slots[.primary])
        await XCTAssertThrows(.conflict) { try await self.client.requestRemoval(.primary, revision: invited.revision) }
        try service.accept(.primary)
        var status = try await client.status()
        var primary = try XCTUnwrap(status.slots[.primary])

        await XCTAssertThrows(.conflict) { try await self.client.requestRemoval(.primary, revision: primary.revision - 1) }
        try await client.requestRemoval(.primary, revision: primary.revision)
        status = try await client.status()
        primary = try XCTUnwrap(status.slots[.primary])
        XCTAssertEqual(primary.status, .accepted)
        XCTAssertEqual(primary.change, try JSONDecoder().decode(PartnerSlot.Change.self,
                                                                from: Data(#"{"remove":true,"outcome":"pending"}"#.utf8)))
        XCTAssertNil(primary.change?.email)
        await XCTAssertThrows(.conflict) { try await self.client.requestRemoval(.primary, revision: primary.revision) }

        // The partner being removed approves, and the slot empties.
        XCTAssertEqual(try service.decidePartnerRemoval(role: .primary, approve: true), 200)
        let removed = try await client.status()
        XCTAssertEqual(removed.slots[.primary]?.status, .empty)
        XCTAssertNil(removed.slots[.primary]?.email)
        XCTAssertNil(removed.slots[.primary]?.change)
        // The emptied slot keeps the removed partner's revision, and the next invitation continues from it.
        XCTAssertEqual(removed.slots[.primary]?.revision, primary.revision)
        await XCTAssertThrows(.conflict) {
            try await self.client.invite(.primary, email: "next@example.test", revision: 0)
        }
        try await client.invite(.primary, email: "next@example.test", revision: primary.revision)
    }

    func test_a_change_must_name_an_address_exactly_when_it_is_not_a_removal() throws {
        func slot(_ change: String) throws -> PartnerSlot {
            try JSONDecoder().decode(PartnerSlot.self, from: Data(
                #"{"email":"p@example.test","revision":2,"status":"accepted","approved":false,"change":\#(change)}"#.utf8))
        }
        XCTAssertTrue(try slot(#"{"email":"n@example.test","outcome":"pending"}"#).plausible)
        XCTAssertTrue(try slot(#"{"remove":true,"outcome":"denied"}"#).plausible)
        XCTAssertFalse(try slot(#"{"remove":true,"email":"n@example.test","outcome":"pending"}"#).plausible)
        XCTAssertFalse(try slot(#"{"outcome":"pending"}"#).plausible)
        XCTAssertFalse(try slot(#"{"remove":false,"outcome":"pending"}"#).plausible)
    }

    func test_finishes_setup_once_solo_only_without_a_partner() async throws {
        await XCTAssertThrows(.conflict) { try await self.client.finishSetup(solo: false) }
        try await client.invite(.backup, email: "backup@example.test", revision: 0)
        await XCTAssertThrows(.conflict) { try await self.client.finishSetup(solo: true) }
        try await client.finishSetup(solo: false)
        let finished = try await client.status()
        XCTAssertEqual(finished.setup, PartnerSetup(complete: true, solo: false))
        await XCTAssertThrows(.conflict) { try await self.client.finishSetup(solo: false) }
    }

    func test_checks_in_with_the_service() async throws {
        // Each check-in uses the revision the service just handed out, so repeats keep working.
        try await client.checkIn(complete: false)
        try await client.checkIn(complete: true)
        try await client.checkIn(complete: true)
    }

    func test_a_wrong_owner_key_is_refused_and_a_stopped_service_is_unreachable() async throws {
        let origin = try service.pairing().origin.absoluteString
        let stranger = PartnerClient(pairing: try PartnerPairing(code: "\(origin)#\(key)", allowLoopbackHTTP: true))
        await XCTAssertThrows(.refused) { _ = try await stranger.status() }
        await XCTAssertThrows(.refused) { try await stranger.invite(.primary, email: "p@example.test", revision: 0) }
        await XCTAssertThrows(.refused) { try await stranger.checkIn(complete: true) }
        let unchanged = try await client.status()
        XCTAssertEqual(unchanged.slots[.primary]?.status, .empty)

        service.stop()
        await XCTAssertThrows(.unreachable) { _ = try await self.client.status() }
        await XCTAssertThrows(.unreachable) { try await self.client.checkIn(complete: true) }
    }
}

func XCTAssertThrows(_ expected: PartnerServiceError, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line,
                             _ body: () async throws -> Void) async {
    do {
        try await body()
        XCTFail("Expected \(expected). \(message)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? PartnerServiceError, expected, message, file: file, line: line)
    }
}

/// Runs `python -m clearpath.partners` from this repository's `.venv` on a free loopback port.
/// With `clock`, it runs `tests/fixtures/pairing_clock.py` instead, whose decision clock reads a
/// file the test sets.
final class PartnerServiceProcess {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let state: URL
    let port: Int
    private let process = Process()
    private let folder: URL
    private let clockFile: URL

    init(clock: TimeInterval? = nil) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        state = folder.appendingPathComponent("state")
        clockFile = folder.appendingPathComponent("clock")
        let python = Self.root.appendingPathComponent(".venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw ClearpathError.failed("Create the Python environment first: python3 -m venv .venv")
        }
        let output = Pipe()
        process.executableURL = python
        if let clock {
            try String(clock).write(to: clockFile, atomically: true, encoding: .ascii)
            process.arguments = ["tests/fixtures/pairing_clock.py", state.path, clockFile.path, "0"]
            process.environment = ["PYTHONPATH": Self.root.path]
        } else {
            process.arguments = ["-m", "clearpath.partners", "--state-dir", state.path, "--port", "0"]
        }
        process.currentDirectoryURL = Self.root
        process.standardOutput = output
        process.standardError = output
        try process.run()
        var line = Data()
        while !line.contains(10) {
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { break }
            line.append(chunk)
        }
        let text = String(decoding: line, as: UTF8.self)
        let prefix = clock == nil ? "Pairing service listening at http://127.0.0.1:" : ""
        guard text.hasPrefix(prefix), text.hasSuffix("\n"),
              let port = Int(text.dropFirst(prefix.count).dropLast()) else {
            process.terminate()
            throw ClearpathError.failed("The partner service didn't start: \(text)")
        }
        self.port = port
    }

    func pairing() throws -> PartnerPairing {
        let key = try String(contentsOf: state.appendingPathComponent("owner-key"), encoding: .ascii)
        return try PartnerPairing(code: "http://127.0.0.1:\(port)#\(key)", allowLoopbackHTTP: true)
    }

    /// Accepts the newest invitation for `role` the way a partner's browser does, with the token
    /// from the synthetic email.
    func accept(_ role: PartnerRole) throws {
        let mail = state.appendingPathComponent("mail")
        let messages = try FileManager.default.contentsOfDirectory(at: mail, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "eml" }
            .sorted { try! $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
                < $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate! }
        let tokens = try messages.compactMap { url -> String? in
            let text = try String(contentsOf: url, encoding: .utf8)
            return text.firstMatch(of: try Regex("/invite/\(role.rawValue)#([A-Za-z0-9_-]{43})"))?.output[1].substring.map(String.init)
        }
        let token = try XCTUnwrap(tokens.last)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/invite/\(role.rawValue)")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("token=\(token)".utf8)
        let done = DispatchSemaphore(value: 0)
        var status = 0
        URLSession(configuration: .ephemeral).dataTask(with: request) { _, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 5)
        XCTAssertEqual(status, 200)
    }

    /// Sets the decision clock of a service started with `clock`.
    func setClock(_ value: TimeInterval) throws {
        try String(value).write(to: clockFile, atomically: true, encoding: .ascii)
    }

    /// The emails the service wrote for one removal request, by role.
    func removalMail(_ id: UUID) throws -> [String: String] {
        let batch = state.appendingPathComponent("mail").appendingPathComponent(id.uuidString.lowercased())
        var mail: [String: String] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: batch, includingPropertiesForKeys: nil) {
            mail[file.deletingPathExtension().lastPathComponent] = try String(contentsOf: file, encoding: .utf8)
        }
        return mail
    }

    /// Approves or denies a removal request the way a partner's browser does, with the token from
    /// the synthetic email. Returns the HTTP status.
    @discardableResult
    func decide(_ id: UUID, role: PartnerRole, approve: Bool) throws -> Int {
        let text = try XCTUnwrap(removalMail(id)[role.rawValue])
        let token = try XCTUnwrap(text.firstMatch(of: try Regex("/decision#([A-Za-z0-9_-]{43})"))?.output[1].substring)
        return post("/decision/confirm", form: "token=\(token)&choice=\(approve ? "approve" : "deny")")
    }

    /// Approves or denies the newest partner removal the way a partner's browser does, with the
    /// token from the synthetic email to `role`. Returns the HTTP status.
    @discardableResult
    func decidePartnerRemoval(role: PartnerRole, approve: Bool) throws -> Int {
        let mail = state.appendingPathComponent("mail")
        let date = { (url: URL) in try! url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate! }
        let files = FileManager.default.enumerator(at: mail, includingPropertiesForKeys: [.contentModificationDateKey])!
            .compactMap { $0 as? URL }.filter { $0.lastPathComponent == role.rawValue + ".eml" }
            .sorted { date($0) < date($1) }
        let tokens = try files.compactMap { url -> String? in
            let text = try String(contentsOf: url, encoding: .utf8)
            return text.firstMatch(of: try Regex("/partner-removal#([A-Za-z0-9_-]{43})"))?.output[1].substring.map(String.init)
        }
        let token = try XCTUnwrap(tokens.last)
        return post("/decision/confirm", form: "token=\(token)&choice=\(approve ? "approve" : "deny")")
    }

    /// Sends a raw request with the owner key, as another client of the service would.
    func ownerRequest(_ method: String, _ path: String, json: String? = nil) throws -> Int {
        let key = try String(contentsOf: state.appendingPathComponent("owner-key"), encoding: .ascii)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(json.utf8)
        }
        return send(request)
    }

    private func post(_ path: String, form: String) -> Int {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form.utf8)
        return send(request)
    }

    private func send(_ request: URLRequest) -> Int {
        let done = DispatchSemaphore(value: 0)
        let status = Locked(0)
        URLSession(configuration: .ephemeral).dataTask(with: request) { _, response, _ in
            status.set((response as? HTTPURLResponse)?.statusCode ?? 0)
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 5)
        return status.value
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: folder)
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    func set(_ value: Value) { lock.withLock { stored = value } }
    var value: Value { lock.withLock { stored } }
}
