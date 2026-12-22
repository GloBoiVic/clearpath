import Foundation

/// What quitting Clearpath could tell the partner service.
public enum QuitNotice: Equatable, Sendable {
    /// The Mac isn't paired, so there is nobody to tell.
    case notPaired
    /// The service has the notice and emails the accepted partners.
    case sent
    /// The pairing couldn't be read, or the service couldn't be reached in time or didn't accept the
    /// notice. The accepted partners hear when Clearpath next opens, or after 24 hours without a
    /// check-in, whichever is first.
    case notSent

    /// How long quitting waits for the service at most. Quitting goes ahead after it either way.
    public static let limit: Duration = .seconds(3)

    /// One attempt, never retried, and given up after `limit`, so it can't hold up quitting.
    /// A pairing that exists but can't be read is a failure, never "not paired".
    ///
    /// `stop` is an earlier unexpected stop the service doesn't have yet. A last check-in reports it
    /// first, since the service takes a stop reported after a quit to be that quit. When that fails
    /// the quit isn't sent either, and the next start reports both as one stop.
    public static func send(_ pairing: Result<PartnerPairing?, Error>, stop: (id: UUID, complete: Bool)? = nil,
                            limit: Duration = limit) async -> QuitNotice {
        guard case .success(let pairing) = pairing else { return .notSent }
        guard let pairing else { return .notPaired }
        return await withTaskGroup(of: QuitNotice.self) { group in
            group.addTask {
                do {
                    let client = PartnerClient(pairing: pairing)
                    if let stop { try await client.checkIn(complete: stop.complete, stopped: stop.id) }
                    try await client.reportQuit()
                    return .sent
                } catch {
                    return .notSent
                }
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return .notSent
            }
            let first = await group.next() ?? .notSent
            group.cancelAll()
            return first
        }
    }
}
