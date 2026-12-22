import Darwin
import Foundation
import XCTest
@testable import ClearpathCore

private let key = String(repeating: "a", count: 21) + "-" + String(repeating: "B", count: 20) + "_"

final class PartnerPairingTests: XCTestCase {
    func test_a_pairing_code_is_an_https_origin_and_the_owner_key() throws {
        let pairing = try PartnerPairing(code: "  https://partners.example.test#\(key)\n")
        XCTAssertEqual(pairing.origin.absoluteString, "https://partners.example.test")
        XCTAssertEqual(pairing.ownerKey, key)
        XCTAssertEqual(try PartnerPairing(code: "https://partners.example.test:8443#\(key)").origin.port, 8443)
    }

    func test_refuses_anything_else() {
        let codes = [
            "", key, "https://partners.example.test", "https://partners.example.test#",
            "https://partners.example.test#\(key)#x", "https://partners.example.test#\(key.dropLast())",
            "https://partners.example.test#\(key)a", "https://partners.example.test#\(key.dropLast())=",
            "http://partners.example.test#\(key)", "http://127.0.0.1:8765#\(key)", "ftp://partners.example.test#\(key)",
            "https://partners.example.test/#\(key)", "https://partners.example.test/path#\(key)",
            "https://partners.example.test?q#\(key)", "https://user@partners.example.test#\(key)",
            "https://user:pw@partners.example.test#\(key)", "https://partners.example.test:0#\(key)",
            "https://partners.example.test:99999#\(key)", "HTTPS://partners.example.test#\(key)",
            "https://part ners.example.test#\(key)", "https://partners..example.test#\(key)",
            "https://[::1]#\(key)", "https://partners.example.test:#\(key)", "partners.example.test#\(key)",
        ]
        for code in codes {
            XCTAssertThrowsError(try PartnerPairing(code: code), code) {
                XCTAssertEqual($0 as? PartnerServiceError, .invalidPairingCode)
            }
        }
    }

    func test_loopback_http_is_allowed_only_when_a_test_asks() throws {
        XCTAssertEqual(try PartnerPairing(code: "http://127.0.0.1:8765#\(key)", allowLoopbackHTTP: true).origin.port, 8765)
        for code in ["http://127.0.0.1#\(key)", "http://localhost:8765#\(key)", "http://127.0.0.2:8765#\(key)",
                     "http://partners.example.test:8765#\(key)"] {
            XCTAssertThrowsError(try PartnerPairing(code: code, allowLoopbackHTTP: true), code)
        }
    }

    func test_the_owner_key_never_appears_in_descriptions() throws {
        let pairing = try PartnerPairing(code: "https://partners.example.test#\(key)")
        var dumped = ""
        dump(pairing, to: &dumped)
        for text in [String(describing: pairing), String(reflecting: pairing), "\(pairing)", dumped] {
            XCTAssertFalse(text.contains(key), text)
            XCTAssertTrue(text.contains("partners.example.test"), text)
        }
    }
}

final class PartnerPairingStoreTests: XCTestCase {
    private var directory: URL!
    private var store: RuleStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = RuleStore(directory: directory)
        addTeardownBlock { [directory] in try? FileManager.default.removeItem(at: directory!) }
    }

    func test_saves_once_readable_only_by_the_user() throws {
        XCTAssertNil(try store.partnerPairing())
        let pairing = try PartnerPairing(code: "https://partners.example.test#\(key)")
        try store.savePartnerPairing(pairing)
        XCTAssertEqual(try store.partnerPairing(), pairing)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.pairingFile.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: directory.path))[.posixPermissions] as? Int, 0o700)

        let other = try PartnerPairing(code: "https://other.example.test#\(String(repeating: "c", count: 43))")
        XCTAssertThrowsError(try store.savePartnerPairing(other))
        XCTAssertEqual(try store.partnerPairing(), pairing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["pairing.json"])
    }

    func test_a_loopback_pairing_reads_only_in_tests() throws {
        try store.savePartnerPairing(try PartnerPairing(code: "http://127.0.0.1:8765#\(key)", allowLoopbackHTTP: true))
        XCTAssertNotNil(try store.partnerPairing(allowLoopbackHTTP: true))
        XCTAssertThrowsError(try store.partnerPairing())
    }

    func test_an_unreadable_shared_linked_or_invalid_pairing_fails_closed_and_is_kept() throws {
        let valid = Data(#"{"origin":"https://partners.example.test","ownerKey":"\#(key)"}"#.utf8)
        try store.savePartnerPairing(try PartnerPairing(code: "https://partners.example.test#\(key)"))

        chmod(store.pairingFile.path, 0o644)
        XCTAssertThrowsError(try store.partnerPairing())
        chmod(store.pairingFile.path, 0o600)
        XCTAssertNotNil(try store.partnerPairing())

        for contents in ["", "{}", #"{"origin":"https://partners.example.test","ownerKey":"short"}"#,
                         #"{"origin":"http://partners.example.test","ownerKey":"\#(key)"}"#,
                         String(repeating: " ", count: 5000)] {
            try Data(contents.utf8).write(to: store.pairingFile)
            XCTAssertThrowsError(try store.partnerPairing(), contents)
            XCTAssertThrowsError(try store.savePartnerPairing(try PartnerPairing(code: "https://partners.example.test#\(key)")))
            XCTAssertEqual(try Data(contentsOf: store.pairingFile), Data(contents.utf8))
        }

        let target = directory.appendingPathComponent("elsewhere.json")
        try valid.write(to: target)
        chmod(target.path, 0o600)
        try FileManager.default.removeItem(at: store.pairingFile)
        try FileManager.default.createSymbolicLink(at: store.pairingFile, withDestinationURL: target)
        XCTAssertThrowsError(try store.partnerPairing())
    }
}

/// Responses the real service never sends, from a loopback fixture.
final class PartnerClientResponseTests: XCTestCase {
    private var http: CommunityHTTP!
    private var client: PartnerClient!
    private let empty = #"{"primary":{"status":"empty","revision":0},"backup":{"status":"empty","revision":0}}"#

    override func setUpWithError() throws {
        http = try CommunityHTTP(Data())
        addTeardownBlock { [http] in http?.stop() }
        let port = http.source.url.port!
        client = PartnerClient(pairing: try PartnerPairing(code: "http://127.0.0.1:\(port)#\(key)", allowLoopbackHTTP: true))
    }

    private func reply(_ status: String, _ body: String, type: String = "application/json", extra: String = "") {
        http.setResponse(Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\n\(extra)Connection: close\r\n\r\n\(body)".utf8))
    }

    func test_sends_the_owner_key_only_to_the_paired_origin_without_cookies() async throws {
        reply("200 OK", empty)
        _ = try? await client.status()
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertTrue(request.hasPrefix("GET /partners HTTP/1.1\r\n"), request)
        XCTAssertTrue(request.contains("Authorization: Bearer \(key)\r\n"))
        XCTAssertFalse(request.lowercased().contains("cookie"))
    }

    func test_an_auth_challenge_is_an_error_not_a_cancellation() async throws {
        reply("401 Unauthorized", "", type: "text/plain", extra: "WWW-Authenticate: Basic realm=\"x\"\r\n")
        do {
            _ = try await client.status()
            XCTFail("Expected an error")
        } catch {
            XCTAssertNotNil(error as? PartnerServiceError, "\(error)")
        }
    }

    func test_never_follows_a_redirect() async throws {
        reply("302 Found", "", extra: "Location: http://127.0.0.1:\(http.source.url.port!)/elsewhere\r\n")
        await XCTAssertThrows(.unavailable) { _ = try await self.client.status() }
        XCTAssertEqual(http.requests.count, 1)
    }

    func test_a_check_in_sends_only_the_revision_and_whether_protection_is_complete() async throws {
        let revision = "0B4F6A0E-3C2D-4E5F-8A9B-1C2D3E4F5A6B"
        // The fixture gives every request the same answer, so the POST gets 200 instead of 204.
        reply("200 OK", #"{"revision":"\#(revision)"}"#)
        for complete in [false, true] {
            await XCTAssertThrows(.unavailable) { try await self.client.checkIn(complete: complete) }
        }
        let requests = http.requests
        XCTAssertEqual(requests.count, 4)
        for (index, complete) in [false, true].enumerated() {
            let get = requests[index * 2], post = requests[index * 2 + 1]
            XCTAssertTrue(get.hasPrefix("GET /check-in HTTP/1.1\r\n"), get)
            XCTAssertTrue(post.hasPrefix("POST /check-in HTTP/1.1\r\n"), post)
            XCTAssertTrue(post.contains("Authorization: Bearer \(key)\r\n"))
            let body = try XCTUnwrap(post.components(separatedBy: "\r\n\r\n").last)
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? NSDictionary)
            XCTAssertEqual(sent, ["revision": revision.lowercased(), "complete": complete] as NSDictionary)
        }
    }

    func test_a_check_in_after_an_unexpected_stop_adds_only_its_random_id() async throws {
        let revision = "0b4f6a0e-3c2d-4e5f-8a9b-1c2d3e4f5a6b", stop = UUID()
        reply("200 OK", #"{"revision":"\#(revision)"}"#)
        await XCTAssertThrows(.unavailable) { try await self.client.checkIn(complete: true, stopped: stop) }
        let body = try XCTUnwrap(http.requests.last?.components(separatedBy: "\r\n\r\n").last)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? NSDictionary)
        XCTAssertEqual(sent, ["revision": revision, "complete": true, "stopped": stop.uuidString.lowercased()] as NSDictionary)
    }

    func test_a_check_in_needs_a_revision_from_the_service() async throws {
        for body in ["{}", #"{"revision":"not-a-uuid"}"#, #"{"revision":7}"#] {
            reply("200 OK", body)
            await XCTAssertThrows(.unavailable, body) { try await self.client.checkIn(complete: true) }
        }
        XCTAssertTrue(http.requests.allSatisfy { $0.hasPrefix("GET ") }, "nothing was posted")
    }

    func test_reads_whether_partner_email_is_going_out_and_refuses_anything_else() async throws {
        for (body, expected) in [(#"{"status":"sending"}"#, PartnerMail.sending),
                                 (#"{"status":"failing"}"#, .failing), (#"{"status":"off"}"#, .off)] {
            reply("200 OK", body)
            let mail = try await client.mail()
            XCTAssertEqual(mail, expected)
        }
        XCTAssertTrue(http.requests.allSatisfy { $0.hasPrefix("GET /mail HTTP/1.1\r\n") })
        // An unknown or missing state is an unavailable service, never one that is sending.
        for body in [#"{"status":"unknown"}"#, #"{"status":true}"#, "{}", #"{"sending":true}"#] {
            reply("200 OK", body)
            await XCTAssertThrows(.unavailable, body) { _ = try await self.client.mail() }
        }
    }

    func test_refuses_malformed_oversized_and_implausible_answers() async throws {
        let answers: [(String, String, String)] = [
            ("200 OK", empty, "text/html"),
            ("200 OK", "not json", "application/json"),
            ("200 OK", #"{"primary":{"status":"empty","revision":0}}"#, "application/json"),
            ("200 OK", #"{"primary":{"status":"empty","revision":0},"backup":{"status":"empty","revision":0},"extra":{"status":"empty","revision":0}}"#, "application/json"),
            ("200 OK", #"{"primary":{"status":"pending","revision":1},"backup":{"status":"empty","revision":0}}"#, "application/json"),
            ("200 OK", #"{"primary":{"status":"empty","revision":0,"email":"a@example.test"},"backup":{"status":"empty","revision":0}}"#, "application/json"),
            ("200 OK", #"{"primary":{"status":"accepted","revision":-1,"email":"a@example.test"},"backup":{"status":"empty","revision":0}}"#, "application/json"),
            ("200 OK", #"{"primary":{"status":"lost","revision":0},"backup":{"status":"empty","revision":0}}"#, "application/json"),
            ("200 OK", String(repeating: " ", count: 20_000) + empty, "application/json"),
            ("500 Internal Server Error", "", "text/plain"),
        ]
        // An answer with no Content-Length is cut off at the limit while it streams.
        http.setResponse(Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n".utf8)
                         + Data(repeating: 32, count: 20_000) + Data(empty.utf8))
        await XCTAssertThrows(.unavailable, "streamed") { _ = try await self.client.status() }
        for (status, body, type) in answers {
            reply(status, body, type: type)
            await XCTAssertThrows(.unavailable, body.prefix(80).description) { _ = try await self.client.status() }
        }
    }
}

private func XCTAssertThrows(_ expected: PartnerServiceError, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line,
                             _ body: () async throws -> Void) async {
    do {
        try await body()
        XCTFail("Expected \(expected). \(message)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? PartnerServiceError, expected, message, file: file, line: line)
    }
}
