import Darwin
import Foundation

extension PartnerClient {
    /// Sends a removal request the service hasn't confirmed, or asks for the outcome of one it has.
    /// The service treats a repeated send of the same request as a status check. Only an answer
    /// about this exact request counts: an id the service holds for another site is a `conflict`,
    /// a confirmed request it no longer has is `notFound`, and anything else is `unavailable`.
    public func removalOutcome(for removal: SiteRemoval) async throws -> RemovalOutcome {
        let id = removal.id.uuidString.lowercased()
        var request: URLRequest
        if removal.submitted {
            request = self.request("/requests/site-removal/\(id)")
        } else {
            request = self.request("/requests/site-removal")
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["id": id, "domain": removal.domain])
        }
        let (status, data, mimeType) = try await send(request)
        switch status {
        case 200: break
        case 401: throw PartnerServiceError.refused
        case 404 where removal.submitted: throw PartnerServiceError.notFound
        case 409: throw PartnerServiceError.conflict
        default: throw PartnerServiceError.unavailable
        }
        guard mimeType == "application/json" else { throw PartnerServiceError.unavailable }
        return try Self.removalOutcome(data, id: id, domain: removal.domain)
    }

    static func removalOutcome(_ data: Data, id: String, domain: String) throws -> RemovalOutcome {
        struct Reply: Decodable {
            let id: String
            let domain: String
            let outcome: String
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.id == id else {
            throw PartnerServiceError.unavailable
        }
        // The service holds this id for another site.
        guard reply.domain == domain else { throw PartnerServiceError.conflict }
        guard let outcome = RemovalOutcome(rawValue: reply.outcome), outcome.fromService else {
            throw PartnerServiceError.unavailable
        }
        return outcome
    }
}

/// When to ask the partner service again about a request whose answers keep failing: a minute
/// after the first failure, doubling to an hour. Kept in memory only, so the app asks again at
/// once after a restart. Times are seconds on a monotonic clock that counts sleep, which a change
/// to the Mac's clock doesn't move.
final class RemovalBackoff: @unchecked Sendable {
    static let firstWait: TimeInterval = 60
    static let longestWait: TimeInterval = 60 * 60

    /// Seconds on Darwin's `CLOCK_MONOTONIC`, which keeps counting while the Mac sleeps.
    static var now: TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }

    private let lock = NSLock()
    private var entries: [UUID: (failures: Int, next: TimeInterval)] = [:]

    static func wait(after failures: Int) -> TimeInterval {
        min(firstWait * pow(2, Double(min(max(failures, 1), 32) - 1)), longestWait)
    }

    func due(_ id: UUID, now: TimeInterval) -> Bool {
        lock.withLock { entries[id].map { now >= $0.next } ?? true }
    }

    func failed(_ id: UUID, now: TimeInterval) {
        lock.withLock {
            let failures = (entries[id]?.failures ?? 0) + 1
            entries[id] = (failures, now + Self.wait(after: failures))
        }
    }

    func answered(_ id: UUID) {
        lock.withLock { entries[id] = nil }
    }

    /// Forgets requests that are no longer open.
    func keep(_ ids: Set<UUID>) {
        lock.withLock { entries = entries.filter { ids.contains($0.key) } }
    }
}

extension RuleStore {
    /// Sends each open request the partner service decides and asks for its outcome. An approved
    /// or timed-out request is applied, and a denied one is closed with its block kept. Anything
    /// else (no pairing, an unreadable pairing, a service that can't be reached, refuses the owner
    /// key or answers unexpectedly) leaves the request open and every block in place. A request
    /// the service doesn't know or holds for another site is marked so the user can close it.
    ///
    /// A request whose answers keep failing is asked about less often, unless `ignoringBackoff`,
    /// which the Blocked sites window uses when it opens or refreshes. Returns whether the block
    /// list changed.
    @discardableResult
    public func reconcilePartnerRemovals(allowLoopbackHTTP: Bool = false,
                                         now: TimeInterval? = nil,
                                         ignoringBackoff: Bool = false) async -> Bool {
        let now = now ?? RemovalBackoff.now
        guard let open = try? removals().filter({ $0.partnerDecides && !$0.finished }) else { return false }
        removalBackoff.keep(Set(open.map(\.id)))
        guard !open.isEmpty, let pairing = try? partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP) else { return false }
        let client = PartnerClient(pairing: pairing)
        var changed = false
        for removal in open where ignoringBackoff || removalBackoff.due(removal.id, now: now) {
            let problem: RemovalProblem?
            do {
                let outcome = try await client.removalOutcome(for: removal)
                removalBackoff.answered(removal.id)
                if try recordPartnerOutcome(removal.id, outcome) { changed = true }
                continue
            } catch PartnerServiceError.notFound {
                problem = .unknown
            } catch PartnerServiceError.conflict {
                problem = .disputed
            } catch PartnerServiceError.unavailable {
                problem = nil
            } catch {
                // Unreachable, refused, cancelled or unsaved: the next request would fail the same way.
                break
            }
            removalBackoff.failed(removal.id, now: now)
            guard let problem else { continue }
            do {
                try recordPartnerProblem(removal.id, problem)
            } catch {
                break
            }
        }
        return changed
    }
}
