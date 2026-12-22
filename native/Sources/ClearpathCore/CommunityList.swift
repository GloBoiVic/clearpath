import Foundation

public struct CommunityListStatus: Codable, Equatable, Sendable {
    public let lastSuccess: Date
    public let sourceVersion: String
    /// The last list Clearpath turned down since then, if any.
    var refusal: Refusal?

    /// The source answered with a list Clearpath doesn't use. Asking again within the day would only
    /// download the same one, so the hourly check repeats the reason instead.
    struct Refusal: Codable, Equatable, Sendable {
        let at: Date
        let reason: String

        func isRecent(at now: Date) -> Bool {
            now >= at && now.timeIntervalSince(at) < CommunityListGrowth.nearlyADay
        }
    }

    func isDue(at now: Date) -> Bool {
        now < lastSuccess || now.timeIntervalSince(lastSuccess) >= 7 * 24 * 60 * 60
    }

    /// Updates have failed or been refused for two weeks after the weekly one was due. A success in
    /// the future was recorded by a clock that was wrong, so it says nothing.
    public func isStale(at now: Date) -> Bool {
        now < lastSuccess || now.timeIntervalSince(lastSuccess) >= 21 * 24 * 60 * 60
    }
}

/// A list that grew by more than a quarter at once, kept until it has shown up on several days. A
/// hijacked or broken list could block sites that aren't adult, and is likely to be put right by then.
struct CommunityListGrowth: Codable, Equatable {
    /// A little under a day, so an hourly check doesn't drift an hour later every day.
    static let nearlyADay: TimeInterval = 23 * 60 * 60 - 60
    /// How long the larger list must keep showing up, and how many times, a day apart, at least.
    static let period: TimeInterval = 3 * nearlyADay
    static let sightings = 3
    static let waiting = ClearpathError.refused(
        "The community blocklist grew a lot, so Clearpath is checking it for a few days before using it.")

    let firstSeen: Date
    var lastSeen: Date
    var seen: Int
    let domains: Set<String>

    init(_ domains: Set<String>, at now: Date) {
        (firstSeen, lastSeen, seen, self.domains) = (now, now, 1, domains)
    }

    /// The same larger list again, give or take the daily changes. Anything else starts over.
    func seenAgain(_ found: Set<String>, at now: Date) -> CommunityListGrowth {
        guard now >= lastSeen, Self.added(found, to: domains) <= domains.count / 4,
              Self.added(domains, to: found) <= domains.count / 4 else { return Self(found, at: now) }
        var next = self
        if now.timeIntervalSince(lastSeen) >= Self.nearlyADay { (next.lastSeen, next.seen) = (now, seen + 1) }
        return next
    }

    func isConfirmed(at now: Date) -> Bool {
        seen >= Self.sightings && now.timeIntervalSince(firstSeen) >= Self.period
    }

    static func added(_ new: Set<String>, to old: Set<String>) -> Int {
        new.count - new.intersection(old).count
    }
}

/// The HaGeZi NSFW list, downloaded weekly as one anonymous request.
public struct CommunityListSource: Sendable {
    public static let hagezi = Self(
        url: URL(string: "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/nsfw-onlydomains.txt")!,
        minimumDomainCount: 25_000
    )
    static let maximumBytes = 12 * 1024 * 1024
    static let maximumDomainCount = 600_000
    /// Mixed sites stay open by default; the user can block them in one click.
    static let mixedSites: Set<String> = [
        "reddit.com", "redd.it", "redditmedia.com", "redditstatic.com",
        "x.com", "twitter.com", "t.co", "twimg.com", "tumblr.com",
    ]

    let url: URL
    /// Fewer community rules than this in the block list means the list isn't really loaded.
    public let minimumDomainCount: Int

    static func validVersion(_ version: String) -> Bool {
        version.range(of: #"^[0-9]{4}\.[0-9]{4}\.[0-9]{4}\.[0-9]{2}$"#, options: .regularExpression) != nil
    }

    static let invalid = ClearpathError.refused("The community list is incomplete, malformed or outside its size limits.")

    func parse(_ data: Data) throws -> (version: String, domains: Set<String>) {
        let invalid = Self.invalid
        guard let text = String(data: data, encoding: .utf8) else { throw invalid }
        let lines = text.split(whereSeparator: \.isNewline)
        let header = lines.prefix { $0.hasPrefix("#") }
        let versions = header.filter { $0.hasPrefix("# Version: ") }
        let counts = header.filter { $0.hasPrefix("# Number of entries: ") }
        guard versions.count == 1, counts.count == 1,
              let count = Int(counts[0].dropFirst("# Number of entries: ".count)),
              (minimumDomainCount...Self.maximumDomainCount).contains(count) else { throw invalid }
        let version = String(versions[0].dropFirst("# Version: ".count))
        guard Self.validVersion(version) else { throw invalid }

        let rows = lines.dropFirst(header.count)
        guard rows.count == count else { throw invalid }
        var domains = Set<String>(minimumCapacity: count)
        for row in rows {
            guard row.utf8.count <= 254, let domain = try? Policy.domain(String(row)),
                  domains.insert(domain).inserted else { throw invalid }
        }
        return (version, domains)
    }

    func checkedDomains(_ domains: Set<String>) throws -> Set<String> {
        let adult = domains.filter { !Policy.matches($0, rules: Self.mixedSites) }
        guard adult.count >= minimumDomainCount else {
            throw ClearpathError.refused("Too few community domains remain after exclusions.")
        }
        return adult
    }
}

extension RuleStore {
    /// Downloads the community list when a week has passed since the last success, when it has never
    /// loaded, or when the block list has lost it (for example a deleted `policy.json`). A list that is
    /// malformed, older, or loses more than a quarter at once is refused and the last good list
    /// stays. One that grows by more than a quarter waits until it has shown up on several days. A
    /// refused or waiting list is downloaded again a day later, or when the user `asked`. Returns
    /// whether the block list changed.
    @discardableResult
    public func refreshCommunityList(from source: CommunityListSource = .hagezi, asked: Bool = false,
                                     now: () -> Date = Date.init) throws -> Bool {
        guard try isDue(source, asked: asked, at: now()) else { return false }
        do {
            return try downloadCommunityList(from: source, now: now)
        } catch let error as ClearpathError {
            if case .refused(let reason) = error { try? recordRefusal(reason, at: now()) }
            throw error
        }
    }

    private func downloadCommunityList(from source: CommunityListSource, now: () -> Date) throws -> Bool {
        // Download before taking the lock, so adding a block never waits for the network.
        let staged = try source.parse(CommunityListDownload.fetch(source.url))
        var changed = false
        try withLock {
            let checkedAt = now()
            let status = try communityListStatus()
            let policy = try lockedPolicy()
            let missing = policy.adult.count < source.minimumDomainCount
            guard missing || status?.isDue(at: checkedAt) != false else { return }
            let adult = try source.checkedDomains(staged.domains)
            if let status, !missing {
                guard staged.version >= status.sourceVersion,
                      staged.version != status.sourceVersion || adult == policy.adult else {
                    throw ClearpathError.refused("The community source returned an older or conflicting version.")
                }
            }
            if adult != policy.adult {
                if policy.adult.count >= source.minimumDomainCount {
                    let limit = policy.adult.count / 4
                    guard CommunityListGrowth.added(policy.adult, to: adult) <= limit else {
                        throw ClearpathError.refused("The community blocklist lost too many sites since the last version, so Clearpath kept the last one.")
                    }
                    if CommunityListGrowth.added(adult, to: policy.adult) > limit {
                        let growth = communityListGrowth()?.seenAgain(adult, at: checkedAt)
                            ?? CommunityListGrowth(adult, at: checkedAt)
                        guard growth.isConfirmed(at: checkedAt) else {
                            try write(JSONEncoder().encode(growth), to: communityGrowthFile)
                            throw CommunityListGrowth.waiting
                        }
                    }
                }
                try update(policy) { $0["adult"] = adult.sorted() }
                changed = true
            }
            // The date advances only after the list is saved.
            let updated = CommunityListStatus(lastSuccess: checkedAt, sourceVersion: staged.version)
            try write(Self.encoder.encode(updated), to: communityListFile)
            unlink(communityGrowthFile.path)
        }
        return changed
    }

    private func isDue(_ source: CommunityListSource, asked: Bool, at now: Date) throws -> Bool {
        guard let status = try communityListStatus() else { return true }
        // A block list that lost the community rules never waits, not even after a refusal.
        if try policy().adult.count < source.minimumDomainCount { return true }
        guard status.isDue(at: now) else { return false }
        if !asked, let refusal = status.refusal, refusal.isRecent(at: now) { throw ClearpathError.refused(refusal.reason) }
        return true
    }

    /// Before the list has ever loaded there is nothing to record it in, and the hourly check asks again.
    private func recordRefusal(_ reason: String, at now: Date) throws {
        try withLock {
            guard var status = try communityListStatus() else { return }
            status.refusal = .init(at: now, reason: reason)
            try write(Self.encoder.encode(status), to: communityListFile)
        }
    }

    /// Nil when no larger list is waiting. One that can't be read starts over.
    func communityListGrowth() -> CommunityListGrowth? {
        guard exists(communityGrowthFile) else { return nil }
        return try? JSONDecoder().decode(CommunityListGrowth.self, from: readFile(communityGrowthFile))
    }

    /// When the community list last loaded, or nil if it never has.
    public func communityListStatus() throws -> CommunityListStatus? {
        try prepareDirectory()
        guard exists(communityListFile) else { return nil }
        guard let data = try? readFile(communityListFile),
              let status = try? Self.decoder.decode(CommunityListStatus.self, from: data),
              CommunityListSource.validVersion(status.sourceVersion) else {
            throw ClearpathError.failed("Clearpath can’t read when the community list last loaded.")
        }
        return status
    }
}

/// Streams into a bounded buffer using one anonymous request, without redirects, cookies or caches.
private final class CommunityListDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let finished = DispatchSemaphore(value: 0)
    private var data = Data()
    private var accepted = false
    private var succeeded = false
    private var tooLarge = false

    static func fetch(_ url: URL) throws -> Data {
        let download = CommunityListDownload()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "Clearpath", "Accept": "text/plain"]
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: url).resume()
        let finished = download.finished.wait(timeout: .now() + 121) == .success
        if finished, download.tooLarge { throw CommunityListSource.invalid }
        guard finished, download.succeeded else {
            throw ClearpathError.failed("Clearpath couldn’t download the community list.")
        }
        return download.data
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        completionHandler(method == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let isList = (response as? HTTPURLResponse)?.statusCode == 200 && response.mimeType == "text/plain"
        tooLarge = isList && response.expectedContentLength > Int64(CommunityListSource.maximumBytes)
        accepted = isList && !tooLarge
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard accepted, chunk.count <= CommunityListSource.maximumBytes - data.count else {
            tooLarge = tooLarge || accepted
            accepted = false
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        succeeded = accepted && error == nil
        finished.signal()
    }
}
