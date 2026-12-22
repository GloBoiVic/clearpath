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

    private let day: TimeInterval = 24 * 60 * 60

    /// A list that tripled, with a few names that differ from day to day, as the real one did.
    private func grown(_ marker: Int) -> [String] {
        common + (1...50).map { "grown-\($0).example" } + ["daily-\(marker).example"]
    }

    private func refresh(_ http: CommunityHTTP, at now: Date) -> Result<Bool, ClearpathError> {
        do { return .success(try store.refreshCommunityList(from: http.source, now: { now })) } catch {
            return .failure(error as? ClearpathError ?? .failed("\(error)"))
        }
    }

    func test_a_list_that_grows_a_lot_is_used_once_it_has_shown_up_for_three_days() throws {
        let http = try CommunityHTTP(list(common, version: firstVersion))
        defer { http.stop() }
        try store.refreshCommunityList(from: http.source, now: { self.firstCheck })
        let due = firstCheck.addingTimeInterval(week)
        for number in 0..<3 {
            http.respond(list(grown(number), version: "2026.120\(number + 1).1200.00"))
            let now = due.addingTimeInterval(day * Double(number))
            XCTAssertEqual(refresh(http, at: now), .failure(CommunityListGrowth.waiting))
            // The hourly check asks the source again only the next day, and still says why it waits.
            XCTAssertEqual(refresh(http, at: now.addingTimeInterval(60 * 60)), .failure(CommunityListGrowth.waiting))
            XCTAssertEqual(http.requests.count, 2 + number)
            XCTAssertEqual(try store.policy().adult, Set(common), "The last good list stays meanwhile.")
            XCTAssertEqual(try store.communityListStatus()?.lastSuccess, firstCheck)
        }
        http.respond(list(grown(3), version: "2026.1204.1200.00"))
        XCTAssertEqual(refresh(http, at: due.addingTimeInterval(day * 3)), .success(true))
        XCTAssertEqual(try store.policy().adult, Set(grown(3)))
        XCTAssertFalse(store.exists(store.communityGrowthFile))
        XCTAssertEqual(try store.policy().custom, ["personal.example"])
    }

    func test_growth_that_is_not_seen_again_is_never_used() throws {
        let http = try CommunityHTTP(list(common, version: firstVersion))
        defer { http.stop() }
        try store.refreshCommunityList(from: http.source, now: { self.firstCheck })
        let due = firstCheck.addingTimeInterval(week)
        http.respond(list(grown(0), version: "2026.1201.1200.00"))
        XCTAssertEqual(refresh(http, at: due), .failure(CommunityListGrowth.waiting))
        // A different large list each day starts over every time.
        for number in 1...5 {
            let other = common + (1...50).map { "other-\(number)-\($0).example" }
            http.respond(list(other, version: "2026.120\(number + 1).1200.00"))
            XCTAssertEqual(refresh(http, at: due.addingTimeInterval(day * Double(number))), .failure(CommunityListGrowth.waiting))
            XCTAssertEqual(store.communityListGrowth()?.seen, 1)
        }
        // Put right at the source: used at once, and nothing is left waiting.
        let fixed = Array(common.dropFirst()) + ["replacement.example"]
        http.respond(list(fixed, version: "2026.1208.1200.00"))
        XCTAssertEqual(refresh(http, at: due.addingTimeInterval(day * 6)), .success(true))
        XCTAssertEqual(try store.policy().adult, Set(fixed))
        XCTAssertFalse(store.exists(store.communityGrowthFile))
    }

    func test_a_sudden_loss_is_refused_however_often_it_is_seen() throws {
        let http = try CommunityHTTP(list(common, version: firstVersion))
        defer { http.stop() }
        try store.refreshCommunityList(from: http.source, now: { self.firstCheck })
        // It also grew a lot, which must not let the loss through.
        http.respond(list(Array(common.prefix(18)) + (1...50).map { "grown-\($0).example" }, version: nextVersion))
        for number in 0..<6 {
            guard case .failure(let error) = refresh(http, at: firstCheck.addingTimeInterval(week + day * Double(number))) else {
                return XCTFail("accepted")
            }
            XCTAssertTrue(error.description.contains("lost too many sites"), error.description)
            // The hourly check repeats the reason without downloading the list again. Asking does.
            let requests = http.requests.count, soon = firstCheck.addingTimeInterval(week + day * Double(number) + 60 * 60)
            XCTAssertEqual(refresh(http, at: soon), .failure(error))
            XCTAssertEqual(http.requests.count, requests)
            XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, asked: true, now: { soon }))
            XCTAssertEqual(http.requests.count, requests + 1)
        }
        XCTAssertEqual(try store.policy().adult, Set(common))
        XCTAssertFalse(store.exists(store.communityGrowthFile))
    }

    func test_growth_needs_several_days_with_the_list_and_survives_days_without_the_mac() {
        let start = firstCheck, large = Set(grown(0))
        var growth = CommunityListGrowth(large, at: start)
        for _ in 0..<10 { growth = growth.seenAgain(large, at: start.addingTimeInterval(60)) }
        XCTAssertEqual(growth.seen, 1, "Checking again and again on one day counts once.")
        growth = growth.seenAgain(large, at: start.addingTimeInterval(day * 5))
        XCTAssertFalse(growth.isConfirmed(at: start.addingTimeInterval(day * 5)))
        growth = growth.seenAgain(large, at: start.addingTimeInterval(day * 6))
        XCTAssertTrue(growth.isConfirmed(at: start.addingTimeInterval(day * 6)))
        XCTAssertEqual(growth.seenAgain(large, at: start).seen, 1, "A clock that went back starts over.")
    }

    func test_an_unreadable_waiting_list_starts_over() throws {
        let http = try CommunityHTTP(list(common, version: firstVersion))
        defer { http.stop() }
        try store.refreshCommunityList(from: http.source, now: { self.firstCheck })
        try Data("not JSON".utf8).write(to: store.communityGrowthFile)
        http.respond(list(grown(0), version: nextVersion))
        XCTAssertEqual(refresh(http, at: firstCheck.addingTimeInterval(week)), .failure(CommunityListGrowth.waiting))
        XCTAssertEqual(store.communityListGrowth()?.seen, 1)
    }

    func test_a_block_list_that_lost_the_community_rules_does_not_wait_after_a_refusal() throws {
        let http = try CommunityHTTP(list(common, version: firstVersion))
        defer { http.stop() }
        try store.refreshCommunityList(from: http.source, now: { self.firstCheck })
        let due = firstCheck.addingTimeInterval(week)
        http.respond(list(grown(0), version: nextVersion))
        XCTAssertEqual(refresh(http, at: due), .failure(CommunityListGrowth.waiting))
        try FileManager.default.removeItem(at: store.policyFile)
        XCTAssertEqual(refresh(http, at: due.addingTimeInterval(60)), .success(true))
        XCTAssertEqual(try store.policy().adult, Set(grown(0)))
    }

    func test_an_unreadable_status_is_reported_without_a_download() throws {
        let http = try CommunityHTTP(list(common, version: firstVersion))
        defer { http.stop() }
        try Data("not JSON".utf8).write(to: store.communityListFile)
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, now: { self.firstCheck }))
        XCTAssertEqual(http.requests.count, 0)
    }

    func test_a_new_install_loads_a_list_of_any_allowed_size_at_once() throws {
        let http = try CommunityHTTP(list(grown(0), version: firstVersion))
        defer { http.stop() }
        XCTAssertEqual(refresh(http, at: firstCheck), .success(true))
    }

    func test_the_list_is_old_two_weeks_after_its_update_was_due() {
        let status = CommunityListStatus(lastSuccess: firstCheck, sourceVersion: firstVersion)
        XCTAssertFalse(status.isStale(at: firstCheck.addingTimeInterval(week * 3 - 1)))
        XCTAssertTrue(status.isStale(at: firstCheck.addingTimeInterval(week * 3)))
        XCTAssertTrue(status.isStale(at: firstCheck.addingTimeInterval(-1)), "recorded by a clock that was ahead")
    }

    /// The largest list allowed, with names a little longer than the real ones, fits the block list
    /// file and the download, and one name more is refused.
    func test_the_size_limits_hold_the_largest_list() throws {
        let source = CommunityListSource.hagezi, most = CommunityListSource.maximumDomainCount
        let names = (0..<most).map { "name-\($0 + 1_000_000).test" }
        let data = list(names, version: firstVersion)
        XCTAssertLessThanOrEqual(data.count, CommunityListSource.maximumBytes)
        let adult = try source.checkedDomains(source.parse(data).domains)
        XCTAssertEqual(adult.count, most)
        try store.withLock { try store.update(try store.lockedPolicy()) { $0["adult"] = adult.sorted() } }
        XCTAssertEqual(try store.policy().adult.count, most)
        // Waiting to be confirmed, it must also be read back.
        try store.write(JSONEncoder().encode(CommunityListGrowth(adult, at: firstCheck)), to: store.communityGrowthFile)
        XCTAssertEqual(store.communityListGrowth()?.domains.count, most)
        XCTAssertThrowsError(try source.parse(list(names + ["one-more.test"], version: firstVersion)))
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
        let status = try store.communityListStatus()
        let due = firstCheck.addingTimeInterval(week)
        let good = Array(common.dropFirst()) + ["replacement.example"]
        let refused = [
            Data(), Data([0xff]), list(["junk / URL"] + common, version: nextVersion),
            list(common + [common[0]], version: nextVersion),
            list(common, version: nextVersion, count: common.count + 1),
            list(Array(common.prefix(18)), version: nextVersion),
            list(Array(common.prefix(10)), version: nextVersion),
            list(good, version: firstVersion), list(common, version: "2026.1123.1200.00"),
        ]
        func expectUnchanged() throws {
            XCTAssertEqual(try Data(contentsOf: store.policyFile), policy)
            let now = try store.communityListStatus()
            XCTAssertEqual(now?.lastSuccess, status?.lastSuccess)
            XCTAssertEqual(now?.sourceVersion, status?.sourceVersion)
        }
        for body in refused {
            http.respond(body)
            XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, asked: true, now: { due }))
            try expectUnchanged()
        }
        let oversized = Data(repeating: 65, count: CommunityListSource.maximumBytes + 1)
        http.respond(oversized)
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, asked: true, now: { due })) {
            XCTAssertEqual($0 as? ClearpathError, CommunityListSource.invalid, "refused, so not downloaded again every hour")
        }
        try expectUnchanged()
        let chunked = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        http.setResponse(Data((chunked + String(oversized.count, radix: 16) + "\r\n").utf8) +
                         oversized + Data("\r\n0\r\n\r\n".utf8))
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, asked: true, now: { due })) {
            XCTAssertEqual($0 as? ClearpathError, CommunityListSource.invalid)
        }
        try expectUnchanged()

        let redirectTarget = try CommunityHTTP(list(good, version: nextVersion))
        defer { redirectTarget.stop() }
        http.setResponse(Data("HTTP/1.1 302 Found\r\nLocation: \(redirectTarget.source.url)\r\nContent-Length: 0\r\n\r\n".utf8))
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, asked: true, now: { due }))
        XCTAssertTrue(redirectTarget.requests.isEmpty)
        try expectUnchanged()
        http.stop()
        XCTAssertThrowsError(try store.refreshCommunityList(from: http.source, asked: true, now: { due }))
        try expectUnchanged()

        try store.refreshCommunityList(from: redirectTarget.source, asked: true, now: { due })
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
