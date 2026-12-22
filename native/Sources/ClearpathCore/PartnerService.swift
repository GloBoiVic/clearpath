import Darwin
import Foundation

public enum PartnerRole: String, CaseIterable, Identifiable, Sendable {
    case primary, backup
    public var id: String { rawValue }
}

/// Why the partner service couldn't be used. None of these carry the owner key or a response body.
public enum PartnerServiceError: Error, Equatable, Sendable {
    /// The text isn't a pairing code: an HTTPS origin, `#` and a 43-character owner key.
    case invalidPairingCode
    /// No answer: the service is off, the network is down or the connection failed.
    case unreachable
    /// The service turned down the owner key.
    case refused
    /// The partners changed since the app last loaded them.
    case conflict
    /// The service rejected the submitted address.
    case invalidInput
    /// The address is the other partner's: one person can't hold both partner slots.
    case samePartner
    /// The service answered with something the app doesn't accept.
    case unavailable
    /// The service has no record of something it was sent before.
    case notFound
}

/// Where the partner service is and the owner key that authorizes this Mac. The key is never
/// printed: `description`, `debugDescription` and the mirror leave it out.
public struct PartnerPairing: Equatable, Sendable {
    public let origin: URL
    let ownerKey: String

    /// Parses `<origin>#<owner key>`. Only an HTTPS origin is accepted, unless a test allows
    /// `http://127.0.0.1:<port>` for the loopback service.
    public init(code: String, allowLoopbackHTTP: Bool = false) throws {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw PartnerServiceError.invalidPairingCode }
        try self.init(origin: String(parts[0]), ownerKey: String(parts[1]), allowLoopbackHTTP: allowLoopbackHTTP)
    }

    init(origin: String, ownerKey: String, allowLoopbackHTTP: Bool) throws {
        guard let url = Self.validOrigin(origin, allowLoopbackHTTP: allowLoopbackHTTP),
              Self.validKey(ownerKey) else {
            throw PartnerServiceError.invalidPairingCode
        }
        self.origin = url
        self.ownerKey = ownerKey
    }

    /// A scheme, a host and an optional port, written exactly that way: no credentials, path,
    /// query or fragment. The service compares the Host header with its own origin.
    static func validOrigin(_ text: String, allowLoopbackHTTP: Bool) -> URL? {
        guard text.count <= 255, let parts = URLComponents(string: text), let scheme = parts.scheme,
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.path.isEmpty, parts.query == nil, parts.fragment == nil,
              host.utf8.allSatisfy({ isAlphanumeric($0) || $0 == 46 || $0 == 45 }),
              host.first != ".", host.first != "-", host.last != "-", !host.contains(".."),
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              text == "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? ""),
              let url = parts.url else { return nil }
        let https = scheme == "https"
        let loopback = allowLoopbackHTTP && scheme == "http" && host == "127.0.0.1" && parts.port != nil
        return https || loopback ? url : nil
    }

    static func validKey(_ key: String) -> Bool {
        key.utf8.count == 43 && key.utf8.allSatisfy { isAlphanumeric($0) || $0 == 45 || $0 == 95 }
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
    }
}

extension PartnerPairing: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "PartnerPairing(origin: \(origin.absoluteString))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["origin": origin], displayStyle: .struct) }
}

/// One partner slot as the service reports it.
public struct PartnerSlot: Equatable, Sendable, Decodable {
    public enum Status: String, Decodable, Sendable {
        case empty, pending, expired, accepted
    }

    /// A requested replacement or removal of an accepted partner that hasn't applied.
    public struct Change: Equatable, Sendable, Decodable {
        public enum Outcome: String, Decodable, Sendable {
            case pending, denied
        }

        /// The replacement's address. A removal has none.
        public let email: String?
        /// The partner leaves with nobody in their place.
        public let remove: Bool
        public let outcome: Outcome

        enum CodingKeys: String, CodingKey {
            case email, remove, outcome
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            email = try values.decodeIfPresent(String.self, forKey: .email)
            remove = try values.decodeIfPresent(Bool.self, forKey: .remove) ?? false
            outcome = try values.decode(Outcome.self, forKey: .outcome)
        }

        /// A replacement names an address and a removal names none.
        var plausible: Bool { remove == (email == nil) }
    }

    public let email: String?
    public let revision: Int
    public let status: Status
    /// The invitation came from an approved partner change, so only a new change can redirect it.
    public let approved: Bool
    public let change: Change?

    enum CodingKeys: String, CodingKey {
        case email, revision, status, approved, change
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        email = try values.decodeIfPresent(String.self, forKey: .email)
        revision = try values.decode(Int.self, forKey: .revision)
        status = try values.decode(Status.self, forKey: .status)
        approved = try values.decodeIfPresent(Bool.self, forKey: .approved) ?? false
        change = try values.decodeIfPresent(Change.self, forKey: .change)
    }

    /// Invited or accepted, so finishing setup isn't solo.
    public var invited: Bool { status == .pending || status == .accepted }
    /// The address changes only through a partner change request.
    public var locked: Bool { status == .accepted || approved }

    /// The service's own shapes: an empty slot has no address, every other slot has one.
    var plausible: Bool {
        let addresses = [email, change?.email].compactMap { $0 }
        guard revision >= 0, addresses.allSatisfy(Self.plausibleAddress), change?.plausible ?? true else {
            return false
        }
        return status == .empty ? email == nil && change == nil && !approved : email != nil
    }

    private static func plausibleAddress(_ address: String) -> Bool {
        address.utf8.count <= 254 && address.contains("@")
            && address.unicodeScalars.allSatisfy { $0.value > 32 && $0.value < 127 }
    }
}

public struct PartnerSetup: Equatable, Sendable, Decodable {
    /// Setup was finished once on the service and can't be undone.
    public let complete: Bool
    /// It was finished without a partner.
    public let solo: Bool
}

/// Whether the partner service's email is going out. Partners learn of invitations, requests and
/// alerts only by email, and a request's seven days start only once its email is accepted.
public enum PartnerMail: String, Decodable, Sendable {
    /// The service sends email and none has been left waiting.
    case sending
    /// Sending failed, mail has waited too long, or the service can't tell.
    case failing
    /// The service has no email account set up, so mail stays unsent.
    case off
}

public struct PartnerStatus: Equatable, Sendable {
    public let slots: [PartnerRole: PartnerSlot]
    public let setup: PartnerSetup
    public let mail: PartnerMail

    /// No partner is invited or accepted, so finishing setup means going without one.
    public var solo: Bool { !slots.values.contains(where: \.invited) }
}

/// Talks to the partner service with the owner key. HTTPS only (loopback HTTP in tests), no
/// redirects, proxies, cookies, caches or stored credentials, and 5-second timeouts.
public struct PartnerClient: Sendable {
    static let responseLimit = 16 * 1024
    private let pairing: PartnerPairing

    public init(pairing: PartnerPairing) {
        self.pairing = pairing
    }

    public func status() async throws -> PartnerStatus {
        let slots = try await get("/partners", as: [String: PartnerSlot].self)
        guard Set(slots.keys) == Set(PartnerRole.allCases.map(\.rawValue)),
              slots.values.allSatisfy(\.plausible) else {
            throw PartnerServiceError.unavailable
        }
        let setup = try await get("/setup", as: PartnerSetup.self)
        return PartnerStatus(
            slots: Dictionary(uniqueKeysWithValues: PartnerRole.allCases.map { ($0, slots[$0.rawValue]!) }),
            setup: setup, mail: try await mail())
    }

    /// Whether the service's email is going out.
    public func mail() async throws -> PartnerMail {
        try await get("/mail", as: MailAnswer.self).status
    }

    private struct MailAnswer: Decodable {
        let status: PartnerMail
    }

    /// Invites a partner to an empty slot or replaces an unaccepted invitation.
    public func invite(_ role: PartnerRole, email: String, revision: Int) async throws {
        try await post("/partners/\(role.rawValue)", Submission(email: email, revision: revision))
    }

    /// Asks the partners to approve replacing an accepted partner.
    public func requestChange(_ role: PartnerRole, email: String, revision: Int) async throws {
        try await post("/partners/\(role.rawValue)/change", Submission(email: email, revision: revision))
    }

    /// Asks the partners to approve removing an accepted partner, with nobody in their place.
    public func requestRemoval(_ role: PartnerRole, revision: Int) async throws {
        try await post("/partners/\(role.rawValue)/remove", ["revision": revision])
    }

    /// Records setup on the service, once. `solo` must match whether any partner is invited.
    public func finishSetup(solo: Bool) async throws {
        try await post("/setup", ["solo": solo])
    }

    /// Checks in with two facts only: arriving says Clearpath is running, and `complete` says
    /// whether protection is complete. The service hands out a single-use revision first, so a
    /// replayed check-in can't reset its clock. After a run of Clearpath ended without telling the
    /// service, `stopped` adds that run's random id, so the service tells the partners once.
    public func checkIn(complete: Bool, stopped: UUID? = nil) async throws {
        let revision = try await get("/check-in", as: CheckInRevision.self).revision
        try await post("/check-in", CheckIn(revision: revision.uuidString.lowercased(), complete: complete,
                                             stopped: stopped?.uuidString.lowercased()),
                       expecting: 204)
    }

    /// Tells the service that Leave Clearpath is uninstalling Clearpath. The request carries nothing
    /// else. The service emails the accepted partners and stops expecting check-ins.
    public func reportUninstall() async throws {
        try await post("/uninstall", [String: String](), expecting: 204)
    }

    /// Tells the service that the user chose to quit Clearpath. The request carries nothing else.
    /// The service emails the accepted partners and keeps expecting check-ins.
    public func reportQuit() async throws {
        try await post("/quit", [String: String](), expecting: 204)
    }

    private struct CheckInRevision: Decodable {
        let revision: UUID
    }

    /// The whole check-in. Nothing else is sent: no addresses, browsers, sites, counts or times.
    /// `stopped` is left out when there is no stop to report.
    struct CheckIn: Encodable, Equatable {
        let revision: String
        let complete: Bool
        let stopped: String?
    }

    private struct Submission: Encodable {
        let email: String
        let revision: Int
    }

    private func get<Value: Decodable>(_ path: String, as type: Value.Type) async throws -> Value {
        let (status, data, mimeType) = try await send(request(path))
        switch status {
        case 200: break
        case 401: throw PartnerServiceError.refused
        default: throw PartnerServiceError.unavailable
        }
        guard mimeType == "application/json", let value = try? JSONDecoder().decode(type, from: data) else {
            throw PartnerServiceError.unavailable
        }
        return value
    }

    private func post(_ path: String, _ body: some Encodable, expecting success: Int = 201) async throws {
        var request = request(path)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        switch try await send(request).status {
        case success: return
        case 400: throw PartnerServiceError.invalidInput
        case 401: throw PartnerServiceError.refused
        case 409: throw PartnerServiceError.conflict
        case 422: throw PartnerServiceError.samePartner
        default: throw PartnerServiceError.unavailable
        }
    }

    func request(_ path: String) -> URLRequest {
        var endpoint = URLComponents(url: pairing.origin, resolvingAgainstBaseURL: false)!
        endpoint.path = path
        var request = URLRequest(url: endpoint.url!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(pairing.ownerKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Reads at most `responseLimit` bytes. A transport failure is `unreachable`; nothing about
    /// the request or the error is kept.
    func send(_ request: URLRequest) async throws -> (status: Int, data: Data, mimeType: String?) {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await PartnerSession.shared.bytes(for: request)
        } catch {
            throw Self.cancelled(error) ? CancellationError() : PartnerServiceError.unreachable
        }
        guard let http = response as? HTTPURLResponse,
              http.expectedContentLength <= Int64(Self.responseLimit) else {
            bytes.task.cancel()
            throw PartnerServiceError.unavailable
        }
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < Self.responseLimit else {
                    bytes.task.cancel()
                    throw PartnerServiceError.unavailable
                }
                data.append(byte)
            }
        } catch let error as PartnerServiceError {
            throw error
        } catch {
            throw Self.cancelled(error) ? CancellationError() : PartnerServiceError.unreachable
        }
        return (http.statusCode, data, http.mimeType)
    }

    /// The caller's task was cancelled, for example because its window closed. That says nothing
    /// about the service, so it isn't reported as unreachable. A request the session cancelled
    /// itself, such as a refused password or certificate challenge, is a failure, not this.
    private static func cancelled(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError
    }
}

/// The one session the partner client uses. A redirect is never followed, so the owner key only
/// goes to the paired origin, and only server trust is answered: no client certificates or passwords.
private final class PartnerSession: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable: false,
            kCFNetworkProxiesHTTPSEnable: false,
            kCFNetworkProxiesSOCKSEnable: false,
            kCFNetworkProxiesProxyAutoConfigEnable: false,
            kCFNetworkProxiesProxyAutoDiscoveryEnable: false,
        ] as [AnyHashable: Any]
        configuration.httpAdditionalHeaders = ["User-Agent": "Clearpath"]
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: PartnerSession(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        completionHandler(method == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}

extension RuleStore {
    static let pairingLimit = 4096
    var pairingFile: URL { directory.appendingPathComponent("pairing.json") }

    private struct StoredPairing: Codable {
        let origin: String
        let ownerKey: String
    }

    /// The saved pairing, or nil before the app is paired. A pairing that exists but can't be read,
    /// isn't private to this user or isn't valid is an error and is never replaced.
    public func partnerPairing(allowLoopbackHTTP: Bool = false) throws -> PartnerPairing? {
        try prepareDirectory()
        guard paired() else { return nil }
        let unreadable = ClearpathError.failed("Clearpath can’t read its pairing with the partner service.")
        let fd = open(pairingFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0, info.st_size <= Self.pairingLimit,
              let data = try? handle.read(upToCount: Self.pairingLimit + 1), data.count <= Self.pairingLimit,
              let stored = try? JSONDecoder().decode(StoredPairing.self, from: data),
              let pairing = try? PartnerPairing(origin: stored.origin, ownerKey: stored.ownerKey,
                                                allowLoopbackHTTP: allowLoopbackHTTP) else {
            throw unreadable
        }
        return pairing
    }

    /// Saves the pairing once, readable only by this user. An existing pairing is never replaced.
    public func savePartnerPairing(_ pairing: PartnerPairing) throws {
        let data = try JSONEncoder().encode(StoredPairing(origin: pairing.origin.absoluteString, ownerKey: pairing.ownerKey))
        try withLock {
            guard !exists(pairingFile) else {
                throw ClearpathError.refused("Clearpath is already paired with a partner service.")
            }
            try write(data, to: pairingFile, exclusive: true)
            // From now on the partner service decides removals. If this fails, `applyDueRemovals`
            // cancels them instead, and never applies one on this Mac's clock.
            if var requests = try? removals(), Self.retireLocalRemovals(&requests) { try? save(requests) }
        }
    }
}
