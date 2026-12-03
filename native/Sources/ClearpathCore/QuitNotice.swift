import Foundation

/// What quitting Clearpath could tell the partner service.
public enum QuitNotice: Equatable, Sendable {
    /// The Mac isn't paired, so there is nobody to tell.
    case notPaired
    /// The service has the notice and emails the accepted partners.
    case sent
    /// The pairing couldn't be read, or the service couldn't be reached in time or didn't accept the
    /// notice. The accepted partners hear after 24 hours without a check-in instead.
    case notSent

    /// How long quitting waits for the service at most. Quitting goes ahead after it either way.
    public static let limit: Duration = .seconds(3)

    /// One attempt, never retried, and given up after `limit`, so it can't hold up quitting.
    /// A pairing that exists but can't be read is a failure, never "not paired".
    public static func send(_ pairing: Result<PartnerPairing?, Error>, limit: Duration = limit) async -> QuitNotice {
        guard case .success(let pairing) = pairing else { return .notSent }
        guard let pairing else { return .notPaired }
        return await withTaskGroup(of: QuitNotice.self) { group in
            group.addTask {
                do {
                    try await PartnerClient(pairing: pairing).reportQuit()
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
