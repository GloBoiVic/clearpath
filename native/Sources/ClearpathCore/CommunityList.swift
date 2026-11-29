import Foundation

public struct CommunityListStatus: Codable, Equatable, Sendable {
    public let lastSuccess: Date
    public let sourceVersion: String

    func isDue(at now: Date) -> Bool {
        now < lastSuccess || now.timeIntervalSince(lastSuccess) >= 7 * 24 * 60 * 60
    }
}

/// The HaGeZi NSFW list, downloaded weekly as one anonymous request.
public struct CommunityListSource: Sendable {
    public static let hagezi = Self(
        url: URL(string: "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/nsfw-onlydomains.txt")!,
        minimumDomainCount: 25_000
    )
    static let maximumBytes = 4 * 1024 * 1024
    static let maximumDomainCount = 200_000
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

    func parse(_ data: Data) throws -> (version: String, domains: Set<String>) {
        let invalid = ClearpathError.refused("The community list is incomplete, malformed or outside its size limits.")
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
    /// malformed, older, or changes more than a quarter at once is refused and the last good list
    /// stays. Returns whether the block list changed.
    @discardableResult
    public func refreshCommunityList(from source: CommunityListSource = .hagezi, now: () -> Date = Date.init) throws -> Bool {
        guard try isDue(source, at: now()) else { return false }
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
                    guard adult.subtracting(policy.adult).count <= limit,
                          policy.adult.subtracting(adult).count <= limit else {
                        throw ClearpathError.refused("The community list changed too much since the last version.")
                    }
                }
                try update(policy) { $0["adult"] = adult.sorted() }
                changed = true
            }
            // The date advances only after the list is saved.
            let updated = CommunityListStatus(lastSuccess: checkedAt, sourceVersion: staged.version)
            try write(Self.encoder.encode(updated), to: communityListFile)
        }
        return changed
    }

    private func isDue(_ source: CommunityListSource, at now: Date) throws -> Bool {
        guard let status = try communityListStatus(), !status.isDue(at: now) else { return true }
        return try policy().adult.count < source.minimumDomainCount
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
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: url).resume()
        guard download.finished.wait(timeout: .now() + 31) == .success, download.succeeded else {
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
        accepted = (response as? HTTPURLResponse)?.statusCode == 200 && response.mimeType == "text/plain" &&
            response.expectedContentLength <= Int64(CommunityListSource.maximumBytes)
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard accepted, chunk.count <= CommunityListSource.maximumBytes - data.count else {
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
