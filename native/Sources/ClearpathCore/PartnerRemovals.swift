import Foundation

extension PartnerClient {
    /// Sends a removal request the service hasn't confirmed, or asks for the outcome of one it has.
    /// The service treats a repeated send of the same request as a status check. Only an answer
    /// about this exact request counts: anything else is `unavailable`, and an id the service holds
    /// for another site is a `conflict`.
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
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.id == id, reply.domain == domain,
              let outcome = RemovalOutcome(rawValue: reply.outcome), outcome != .cancelled else {
            throw PartnerServiceError.unavailable
        }
        return outcome
    }
}

extension RuleStore {
    /// Sends each open request the partner service decides and asks for its outcome. An approved
    /// or timed-out request is applied, and a denied one is closed with its block kept. Anything
    /// else (no pairing, an unreadable pairing, a service that can't be reached, refuses the owner
    /// key or answers unexpectedly) leaves the request open and every block in place.
    /// Returns whether the block list changed.
    @discardableResult
    public func reconcilePartnerRemovals(allowLoopbackHTTP: Bool = false) async -> Bool {
        guard let open = try? removals().filter({ $0.partnerDecides && !$0.finished }), !open.isEmpty,
              let pairing = try? partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP) else { return false }
        let client = PartnerClient(pairing: pairing)
        var changed = false
        for removal in open {
            do {
                let outcome = try await client.removalOutcome(for: removal)
                if try recordPartnerOutcome(removal.id, outcome) { changed = true }
            } catch PartnerServiceError.conflict, PartnerServiceError.unavailable {
                continue
            } catch {
                // Unreachable, refused or cancelled: the next request would fail the same way.
                break
            }
        }
        return changed
    }
}
