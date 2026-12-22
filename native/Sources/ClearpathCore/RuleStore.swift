import Darwin
import Foundation

public enum ClearpathError: Error, Equatable, CustomStringConvertible {
    /// Clearpath turned the request down. The text is a sentence for the user.
    case refused(String)
    case failed(String)

    public var description: String {
        switch self {
        case .refused(let message), .failed(let message): return message
        }
    }
}

public enum RemovalRule: String, Codable, Sendable {
    case custom, adult
}

public enum RemovalOutcome: String, Codable, Sendable {
    /// The partner service's outcomes.
    case pending, approved, denied, timedOut = "timed_out"
    /// A request made before pairing, stopped when the app paired: once paired, only the partner
    /// service decides.
    case cancelled
    /// A request the partner service couldn't resolve, closed by the user. Nothing applied.
    case closed

    /// An answer the partner service can give about a request.
    var fromService: Bool { self != .cancelled && self != .closed }
}

/// Why the partner service can't resolve a request it decides.
public enum RemovalProblem: String, Codable, Sendable {
    /// The service has no request with this id (404), for example because its state was reset.
    case unknown
    /// The service holds this id for another site (409).
    case disputed
}

/// A request to remove a block.
///
/// Before the app is paired, it applies once its deadline passes on this Mac's clock. Once paired,
/// the partner service decides: the request has no deadline and applies only when the service
/// reports it approved, or timed out on the service's clock.
public struct SiteRemoval: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let domain: String
    public let rule: RemovalRule
    /// Nil when the partner service decides.
    public let deadline: Date?
    /// The partner service confirmed it holds the request.
    public internal(set) var submitted = false
    public internal(set) var outcome = RemovalOutcome.pending
    public internal(set) var applied = false
    /// The partner service's last answer says it can't resolve this request. Its next outcome clears it.
    public internal(set) var problem: RemovalProblem?

    init(id: UUID, domain: String, rule: RemovalRule, deadline: Date?) {
        self.id = id
        self.domain = domain
        self.rule = rule
        self.deadline = deadline
    }

    public var partnerDecides: Bool { deadline == nil }
    /// Nothing more happens to it.
    public var finished: Bool { applied || outcome == .denied || outcome == .cancelled || outcome == .closed }
    /// The user can close it: the service can't resolve it, so it would otherwise stay open.
    public var closable: Bool { partnerDecides && !finished && problem != nil }

    enum CodingKeys: String, CodingKey {
        case id, domain, rule, deadline, submitted, outcome, applied, problem
    }

    /// Reads requests saved before partner removals too. A combination the app never writes is
    /// an error, so the whole file is unreadable and every block stays.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        domain = try values.decode(String.self, forKey: .domain)
        rule = try values.decode(RemovalRule.self, forKey: .rule)
        deadline = try values.decodeIfPresent(Date.self, forKey: .deadline)
        submitted = try values.decodeIfPresent(Bool.self, forKey: .submitted) ?? false
        outcome = try values.decodeIfPresent(RemovalOutcome.self, forKey: .outcome) ?? .pending
        applied = try values.decode(Bool.self, forKey: .applied)
        problem = try values.decodeIfPresent(RemovalProblem.self, forKey: .problem)
        // Only an open request can have a problem, and only one with a problem can be closed.
        let consistent = (try? Policy.domain(domain)) == domain
            && (partnerDecides
                ? outcome != .cancelled && (applied == (outcome == .approved || outcome == .timedOut))
                    && (submitted || outcome == .pending || outcome == .closed)
                    && (problem == nil ? outcome != .closed : outcome == .pending || outcome == .closed)
                    && (problem != .unknown || submitted)
                : !submitted && problem == nil && (outcome == .pending || (outcome == .cancelled && !applied)))
        guard consistent else {
            throw DecodingError.dataCorruptedError(forKey: .outcome, in: values, debugDescription: "Inconsistent request")
        }
    }
}

/// The user's block list and removal requests, kept in a folder only the user can read.
///
/// Adding a block applies at once. Removing one waits seven days. Every write validates the whole
/// list and replaces the file atomically, so a crash leaves the previous list in place.
public final class RuleStore: @unchecked Sendable {
    public static let removalDelay: TimeInterval = 7 * 24 * 60 * 60
    static let pendingLimit = 32
    static let finishedKept = 50
    let removalBackoff = RemovalBackoff()

    public let directory: URL
    public var policyFile: URL { directory.appendingPathComponent("policy.json") }
    var removalsFile: URL { directory.appendingPathComponent("site-removals.json") }
    var communityListFile: URL { directory.appendingPathComponent("community-list.json") }
    var communityGrowthFile: URL { directory.appendingPathComponent("community-list-growth.json") }

    private let closedLock = NSLock()
    private var closed = false

    public init(directory: URL) {
        self.directory = directory
    }

    /// Refuses every later call, so nothing recreates the folder once Leave Clearpath deletes it.
    public func close() {
        closedLock.withLock { closed = true }
    }

    /// `~/Library/Application Support/Clearpath`.
    public static func userDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("Clearpath", isDirectory: true)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// The block list. The first read creates an empty one. A list that exists but can't be read
    /// is an error and is never replaced.
    public func policy() throws -> Policy {
        try prepareDirectory()
        if !exists(policyFile) {
            try withLock { _ = try lockedPolicy() }
        }
        return try readPolicy()
    }

    /// Call with the lock held.
    func lockedPolicy() throws -> Policy {
        if !exists(policyFile) { try write(Policy.empty.data, to: policyFile, exclusive: true) }
        return try readPolicy()
    }

    private func readPolicy() throws -> Policy {
        do {
            return try Policy(file: policyFile)
        } catch {
            throw ClearpathError.failed("Clearpath can’t read your block list.")
        }
    }

    /// Adds a custom block and returns the domain as saved.
    @discardableResult
    public func add(_ input: String) throws -> String {
        let domain = try Self.validDomain(input)
        try add([domain])
        return domain
    }

    /// Adds every site in pasted text: one per line, or separated by spaces or commas. A full web
    /// address counts as its host. Lines starting with `#` are skipped. Valid sites are added in one
    /// write; the rest are returned as entered.
    public func addList(_ text: String) throws -> (added: [String], invalid: [String]) {
        var domains: [String] = []
        var invalid: [String] = []
        for entry in Self.entries(text) {
            if let domain = try? Self.validDomain(entry) { domains.append(domain) } else { invalid.append(entry) }
        }
        try add(domains)
        return (Array(NSOrderedSet(array: domains)) as! [String], invalid)
    }

    static func entries(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .flatMap { $0.split(whereSeparator: { $0 == "," || $0.isWhitespace }) }
            .map { entry in
                let text = String(entry)
                guard text.contains("://") else { return text }
                return URL(string: text)?.host ?? text
            }
    }

    private func add(_ domains: [String]) throws {
        guard !domains.isEmpty else { return }
        try withLock {
            let policy = try lockedPolicy()
            // Adding a site again cancels a request to remove it that hasn't applied yet.
            let added = Set(domains)
            var requests = try removals()
            let before = requests.count
            // With a partner service, only this Mac's copy is dropped: an answer that comes later
            // finds no request and changes nothing.
            requests.removeAll { !$0.finished && $0.rule == .custom && added.contains($0.domain) }
            if requests.count != before { try save(requests) }
            let new = Array(NSOrderedSet(array: domains.filter { !policy.custom.contains($0) })) as! [String]
            guard !new.isEmpty else { return }
            try update(policy) { document in
                guard var custom = document["custom"] as? [String] else { throw PolicyError.invalidSchema }
                custom += new
                document["custom"] = custom
            }
        }
    }

    /// Records a request and returns it, or the open request for the same rule. Before pairing it
    /// applies after seven days on this Mac's clock. Once paired the partner service decides, and
    /// `reconcilePartnerRemovals` sends it.
    @discardableResult
    public func requestRemoval(_ input: String, rule: RemovalRule, now: Date) throws -> SiteRemoval {
        let domain = try Self.validDomain(input)
        var result: SiteRemoval?
        try withLock {
            let policy = try lockedPolicy()
            var requests = try removals()
            let paired = paired()
            let retired = paired && Self.retireLocalRemovals(&requests)
            if let open = requests.first(where: { !$0.finished && $0.rule == rule && $0.domain == domain }) {
                if retired { try save(requests) }
                result = open
                return
            }
            switch rule {
            case .custom:
                guard policy.custom.contains(domain) else {
                    throw ClearpathError.refused("This custom block is no longer active.")
                }
            case .adult:
                guard policy.adult.contains(domain), !Policy.matches(domain, rules: policy.allow) else {
                    throw ClearpathError.refused("This adult list block is no longer active.")
                }
            }
            guard requests.filter({ !$0.finished }).count < Self.pendingLimit else {
                if retired { try save(requests) }
                throw ClearpathError.refused("The pending request list is full.")
            }
            let kept = Set(requests.filter(\.finished).suffix(Self.finishedKept).map(\.id))
            requests.removeAll { $0.finished && !kept.contains($0.id) }
            let request = SiteRemoval(id: UUID(), domain: domain, rule: rule,
                                      deadline: paired ? nil : now.addingTimeInterval(Self.removalDelay))
            requests.append(request)
            try save(requests)
            result = request
        }
        return result!
    }

    public func removals() throws -> [SiteRemoval] {
        try prepareDirectory()
        guard exists(removalsFile) else { return [] }
        guard let data = try? readFile(removalsFile),
              let requests = try? Self.decoder.decode([SiteRemoval].self, from: data) else {
            throw ClearpathError.failed("Clearpath can’t read your removal requests.")
        }
        return requests
    }

    /// Applies every request made before pairing whose deadline has passed on this Mac's clock.
    /// Once paired, none applies here: they are cancelled instead. Returns whether the block list changed.
    @discardableResult
    public func applyDueRemovals(now: Date) throws -> Bool {
        var changed = false
        try withLock {
            var requests = try removals()
            if paired() {
                if Self.retireLocalRemovals(&requests) { try save(requests) }
                return
            }
            let due = requests.indices.filter {
                guard let deadline = requests[$0].deadline else { return false }
                return !requests[$0].finished && deadline <= now
            }
            guard !due.isEmpty else { return }
            for index in due {
                if try apply(requests[index]) { changed = true }
                requests[index].applied = true
            }
            // The list is written first, so a crash in between only re-applies a removal already made.
            try save(requests)
        }
        return changed
    }

    /// Records the partner service's outcome for a request it decides, and applies an approved or
    /// timed-out one. A request that is finished, gone or not the service's to decide is left alone.
    /// Returns whether the block list changed.
    @discardableResult
    func recordPartnerOutcome(_ id: UUID, _ outcome: RemovalOutcome) throws -> Bool {
        guard outcome.fromService else { return false }
        var changed = false
        try withLock {
            var requests = try removals()
            guard paired(),
                  let index = requests.firstIndex(where: { $0.id == id && $0.partnerDecides && !$0.finished }) else { return }
            let before = requests[index]
            requests[index].submitted = true
            requests[index].outcome = outcome
            requests[index].problem = nil
            if outcome == .approved || outcome == .timedOut {
                changed = try apply(requests[index])
                requests[index].applied = true
            }
            if requests[index] != before { try save(requests) }
        }
        return changed
    }

    /// Records that the partner service can't resolve an open request it decides. Nothing applies.
    func recordPartnerProblem(_ id: UUID, _ problem: RemovalProblem) throws {
        try withLock {
            var requests = try removals()
            guard paired(),
                  let index = requests.firstIndex(where: { $0.id == id && $0.partnerDecides && !$0.finished }),
                  requests[index].problem != problem,
                  // Only a request the service confirmed can be unknown to it.
                  problem != .unknown || requests[index].submitted else { return }
            requests[index].problem = problem
            try save(requests)
        }
    }

    /// Closes a request the partner service can't resolve. Its block stays, nothing is sent, and its
    /// place among the pending requests is freed, so the user can request removal again.
    public func closeRemoval(_ id: UUID) throws {
        try withLock {
            var requests = try removals()
            guard let index = requests.firstIndex(where: { $0.id == id }), requests[index].closable else {
                throw ClearpathError.refused("This request can’t be closed.")
            }
            requests[index].outcome = .closed
            try save(requests)
        }
    }

    /// A pairing that exists, even one that can't be read, means the partner service decides. Only
    /// a pairing that is certainly absent leaves removals on this Mac's clock.
    public func paired() -> Bool {
        var info = stat()
        return lstat(pairingFile.path, &info) == 0 || errno != ENOENT
    }

    /// Call with the lock held. Cancels open requests that were waiting on this Mac's clock.
    static func retireLocalRemovals(_ requests: inout [SiteRemoval]) -> Bool {
        var changed = false
        for index in requests.indices where !requests[index].partnerDecides && !requests[index].finished {
            requests[index].outcome = .cancelled
            changed = true
        }
        return changed
    }

    /// Call with the lock held. Removes the block the request names, if it is still there.
    private func apply(_ request: SiteRemoval) throws -> Bool {
        let policy = try lockedPolicy()
        switch request.rule {
        case .custom where policy.custom.contains(request.domain):
            try update(policy) { document in
                guard let rules = document["custom"] as? [String] else { throw PolicyError.invalidSchema }
                document["custom"] = try rules.filter { try Policy.domain($0) != request.domain }
            }
            return true
        case .adult where !policy.allow.contains(request.domain):
            try update(policy) { document in
                guard var rules = document["allow"] as? [String] else { throw PolicyError.invalidSchema }
                rules.append(request.domain)
                document["allow"] = rules
            }
            return true
        default:
            return false
        }
    }

    // MARK: Files

    static func validDomain(_ input: String) throws -> String {
        guard input.utf8.count <= 1024, let domain = try? Policy.domain(input) else {
            throw ClearpathError.refused("Enter a domain such as example.com.")
        }
        return domain
    }

    /// Call with the lock held. Validates the whole edited list before replacing the file.
    func update(_ policy: Policy, editing: (inout [String: Any]) throws -> Void) throws {
        guard var document = try JSONSerialization.jsonObject(with: policy.data) as? [String: Any] else {
            throw PolicyError.invalidSchema
        }
        try editing(&document)
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        do {
            _ = try Policy(data: data)
        } catch PolicyError.tooLarge {
            throw ClearpathError.refused("Your block list is too large to add another site.")
        }
        try write(data, to: policyFile)
    }

    func save(_ requests: [SiteRemoval]) throws {
        try write(Self.encoder.encode(requests), to: removalsFile)
    }

    func prepareDirectory() throws {
        // The check and the creation share the lock, so a call already past the check when close()
        // runs can't recreate the folder after Leave Clearpath deletes it.
        try closedLock.withLock {
            guard !closed else { throw ClearpathError.refused("Clearpath is being removed.") }
            if !exists(directory) {
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                } catch {
                    throw ClearpathError.failed("Clearpath can’t create its folder at \(directory.path).")
                }
            }
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw ClearpathError.failed("Clearpath’s folder at \(directory.path) isn’t a folder you own.")
        }
        if info.st_mode & 0o077 != 0, chmod(directory.path, 0o700) != 0 {
            throw ClearpathError.failed("Clearpath can’t make its folder private.")
        }
    }

    /// Serializes writers, including a second copy of the app.
    func withLock(_ operation: () throws -> Void) throws {
        try prepareDirectory()
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw ClearpathError.failed("Clearpath can’t open its folder.") }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw ClearpathError.failed("Clearpath can’t lock its folder.") }
        try operation()
    }

    func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    func readFile(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ClearpathError.failed("Clearpath can’t read \(url.lastPathComponent).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Policy.sizeLimit else {
            throw ClearpathError.failed("Clearpath can’t read \(url.lastPathComponent).")
        }
        return try handle.readToEnd() ?? Data()
    }

    /// Writes beside the target, flushes, then renames into place (or, when `exclusive`, links into
    /// place so an existing file is never replaced). Never writes through a symbolic link.
    func write(_ data: Data, to url: URL, exclusive: Bool = false) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
        unlink(temp.path)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ClearpathError.failed("Clearpath can’t save \(url.lastPathComponent).") }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
        let flushed = fsync(fd) == 0
        Darwin.close(fd)
        defer { unlink(temp.path) }
        guard written == data.count, flushed else { throw ClearpathError.failed("Clearpath can’t save \(url.lastPathComponent).") }
        var info = stat()
        let replaced = exclusive ? link(temp.path, url.path) == 0
            : !(lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK) && rename(temp.path, url.path) == 0
        guard replaced else { throw ClearpathError.failed("Clearpath can’t save \(url.lastPathComponent).") }
    }
}
