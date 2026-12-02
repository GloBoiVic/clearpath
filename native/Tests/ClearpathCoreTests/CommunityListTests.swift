import Network
import XCTest
@testable import ClearpathCore

final class CommunityListTests: XCTestCase {
    private let week: TimeInterval = 7 * 24 * 60 * 60
    private let firstVersion = "2026.1124.1200.00"
    private let nextVersion = "2026.1201.1200.00"
    private let common = (1...24).map { "adult-\($0).example" } + ["excepted.example"]
    private let firstCheck = Date(timeIntervalSince1970: 1_795_521_600)

    private var store: RuleStore!

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clearpath-community-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        store = RuleStore(directory: root.appendingPathComponent("Clearpath"))
        try store.add("Personal.Example.")
    }

    private func list(_ domains: [String], version: String, count: Int? = nil) -> Data {
        Data(("# Version: \(version)\n# Number of entries: \(count ?? domains.count)\n" +
              domains.joined(separator: "\n") + "\n").utf8)
    }

    func test_weekly_refresh_loads_the_list_catches_up_once_and_keeps_the_users_blocks() throws {
        let excluded = ["reddit.com", "media.redd.it", "twitter.com", "x.com", "a.tumblr.com"]
        let http = try CommunityHTTP(list(common + ["old-adult.example"] + excluded, version: firstVersion))
        defer { http.stop() }
        XCTAssertNil(try store.communityListStatus())

        XCTAssertTrue(try store.refreshCommunityList(from: http.source, now: { self.firstCheck }))
        var policy = try store.policy()
        XCTAssertEqual(policy.decide("www.old-adult.example"), .block)
        XCTAssertEqual(policy.decide("personal.example"), .block)
        for domain in ["www.reddit.com", "media.redd.it", "x.com", "a.tumblr.com"] {
            XCTAssertEqual(policy.decide(domain), .allow, domain)
        }
        XCTAssertEqual(try store.communityListStatus(), CommunityListStatus(lastSuccess: firstCheck, sourceVersion: firstVersion))

        // Not due yet: no request at all.
        let newList = list(common + ["new-adult.example"] + excluded, version: nextVersion)
        http.respond(newList)
        XCTAssertFalse(try store.refreshCommunityList(from: http.source, now: { self.firstCheck.addingTimeInterval(self.week - 1) }))
        XCTAssertEqual(http.requests.count, 1)

        // After missed weeks it catches up once. A block added while the download runs survives.
        let later = firstCheck.addingTimeInterval(week * 3)
        http.respond(newList) { [store] in
            do { try store!.add("added-during-download.example") }
            catch { XCTFail("A block added during the download was rejected: \(error)") }
        }
        XCTAssertTrue(try store.refreshCommunityList(from: http.source, now: { later }))
        XCTAssertFalse(try store.refreshCommunityList(from: http.source, now: { later }))
        XCTAssertEqual(http.requests.count, 2)
        for request in http.requests {
            XCTAssertTrue(request.hasPrefix("GET /community HTTP/1.1\r\n"))
            XCTAssertFalse(request.lowercased().contains("cookie:"))
            XCTAssertFalse(request.lowercased().contains("authorization:"))
        }
        policy = try store.policy()
        XCTAssertEqual(policy.decide("sub.new-adult.example"), .block)
        XCTAssertEqual(policy.decide("old-adult.example"), .allow)
        XCTAssertEqual(policy.custom, ["personal.example", "added-during-download.example"])
        XCTAssertEqual(try store.communityListStatus(), CommunityListStatus(lastSuccess: later, sourceVersion: nextVersion))
    }

    func test_a_block_list_that_lost_the_community_rules_downloads_them_again_before_the_weekly_date() throws {
        let http = try CommunityHTTP(list(common, version: firstVersion))
        defer { http.stop() }
        try store.refreshCommunityList(from: http.source, now: { self.firstCheck })
        let soon = firstCheck.addingTimeInterval(60)
        XCTAssertFalse(try store.refreshCommunityList(from: http.source, now: { soon }))
        XCTAssertEqual(http.requests.count, 1)

        // Deleted: the next read starts an empty list, and the same version is accepted again.
        try FileManager.default.removeItem(at: store.policyFile)
        XCTAssertEqual(try store.policy().adult, [])
        XCTAssertTrue(try store.refreshCommunityList(from: http.source, now: { soon }))
        XCTAssertEqual(try store.policy().adult.count, common.count)

        // Emptied by hand: the same.
        let current = try store.policy()
        try store.withLock { try store.update(current) { $0["adult"] = [String]() } }
        XCTAssertTrue(try store.refreshCommunityList(from: http.source, now: { soon }))
        XCTAssertEqual(try store.policy().adult.count, common.count)
        XCTAssertEqual(http.requests.count, 3)
    }

    func test_invalid_unreachable_and_implausible_updates_leave_the_last_good_list_and_retry_when_due() throws {
        let http = try CommunityHTTP(Data())
        defer { http.stop() }
        let seed = try Data(contentsOf: store.policyFile)
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, now: { self.firstCheck }))
        XCTAssertEqual(try Data(contentsOf: store.policyFile), seed)
        XCTAssertNil(try store.communityListStatus())
        http.respond(list(common, version: firstVersion))
        try store.refreshCommunityList(from: http.source, now: { self.firstCheck })
        let policy = try Data(contentsOf: store.policyFile)
        let status = try Data(contentsOf: store.communityListFile)
        let due = firstCheck.addingTimeInterval(week)
        let good = Array(common.dropFirst()) + ["replacement.example"]
        let refused = [
            Data(), Data([0xff]), list(["junk / URL"] + common, version: nextVersion),
            list(common + [common[0]], version: nextVersion),
            list(common, version: nextVersion, count: common.count + 1),
            list(Array(common.prefix(18)), version: nextVersion),
            list(Array(common.prefix(10)), version: nextVersion),
            list(common + (1...7).map { "spike-\($0).example" }, version: nextVersion),
            list(good, version: firstVersion), list(common, version: "2026.1123.1200.00"),
        ]
        func expectUnchanged() throws {
            XCTAssertEqual(try Data(contentsOf: store.policyFile), policy)
            XCTAssertEqual(try Data(contentsOf: store.communityListFile), status)
        }
        for body in refused {
            http.respond(body)
            XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, now: { due }))
            try expectUnchanged()
        }
        let oversized = Data(repeating: 65, count: CommunityListSource.maximumBytes + 1)
        http.respond(oversized)
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, now: { due }))
        try expectUnchanged()
        let chunked = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        http.setResponse(Data((chunked + String(oversized.count, radix: 16) + "\r\n").utf8) +
                         oversized + Data("\r\n0\r\n\r\n".utf8))
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, now: { due }))
        try expectUnchanged()

        let redirectTarget = try CommunityHTTP(list(good, version: nextVersion))
        defer { redirectTarget.stop() }
        http.setResponse(Data("HTTP/1.1 302 Found\r\nLocation: \(redirectTarget.source.url)\r\nContent-Length: 0\r\n\r\n".utf8))
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, now: { due }))
        XCTAssertTrue(redirectTarget.requests.isEmpty)
        try expectUnchanged()
        http.stop()
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, now: { due }))
        try expectUnchanged()

        try store.refreshCommunityList(from: redirectTarget.source, now: { due })
        XCTAssertEqual(try store.policy().adult, Set(good))
        XCTAssertEqual(try store.communityListStatus(), CommunityListStatus(lastSuccess: due, sourceVersion: nextVersion))
    }
}

final class CommunityHTTP {
    private final class Replies {
        var requests: [String] = []
        var response = Data()
        var onRequest: () -> Void = {}
    }
    private let replies = Replies()
    private let server: CommunityLoopback

    init(_ body: Data) throws {
        server = try CommunityLoopback(tcp: true) { [replies] data in
            replies.requests.append(String(decoding: data, as: UTF8.self))
            replies.onRequest()
            return replies.response
        }
        respond(body)
    }

    var requests: [String] { server.queue.sync { replies.requests } }
    var source: CommunityListSource {
        CommunityListSource(url: URL(string: "http://127.0.0.1:\(server.port.rawValue)/community")!, minimumDomainCount: 18)
    }

    func respond(_ body: Data, onRequest: @escaping () -> Void = {}) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        setResponse(Data(header.utf8) + body, onRequest: onRequest)
    }

    func setResponse(_ response: Data, onRequest: @escaping () -> Void = {}) {
        server.queue.sync { replies.response = response; replies.onRequest = onRequest }
    }

    func stop() { server.stop() }
}

final class CommunityLoopback {
    let queue = DispatchQueue(label: "io.clearpath.tests.community-fixture")
    let port: NWEndpoint.Port
    private let listener: NWListener

    init(tcp: Bool, reply: @escaping (Data) -> Data) throws {
        let parameters: NWParameters = tcp ? .tcp : .udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            if !tcp {
                connection.receiveMessage { data, _, _, _ in
                    guard let data else { connection.cancel(); return }
                    connection.send(content: reply(data), completion: .contentProcessed { _ in connection.cancel() })
                }
            } else {
                Self.receiveHTTP(connection, reply: reply)
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port else {
            listener.cancel()
            throw ClearpathError.failed("The loopback fixture could not listen.")
        }
        self.port = port
    }

    private static func receiveHTTP(_ connection: NWConnection, received: Data = Data(),
                                    reply: @escaping (Data) -> Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, ended, error in
            guard let data, error == nil else { connection.cancel(); return }
            let request = received + data
            if complete(request) {
                connection.send(content: reply(request), completion: .contentProcessed { _ in connection.cancel() })
            } else if request.count < 8192 && !ended {
                receiveHTTP(connection, received: request, reply: reply)
            } else {
                connection.cancel()
            }
        }
    }

    /// The headers have ended and so has the body that `Content-Length` announces, if any.
    private static func complete(_ request: Data) -> Bool {
        guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let headers = String(decoding: request[..<end.lowerBound], as: UTF8.self).lowercased()
        let length = headers.components(separatedBy: "\r\n")
            .first { $0.hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
        return request.count - end.upperBound >= length
    }

    func stop() { queue.sync { listener.cancel() } }
}
