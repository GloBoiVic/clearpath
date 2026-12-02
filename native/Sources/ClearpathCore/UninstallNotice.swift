import Foundation

/// What Leave Clearpath could tell the partner service.
public enum UninstallNotice: Equatable, Sendable {
    /// The Mac isn't paired, so there is nobody to tell.
    case notPaired
    /// The service has the notice and emails the accepted partners.
    case sent
    /// The pairing couldn't be read, or the service couldn't be reached or didn't accept the notice.
    /// The accepted partners hear after 24 hours without a check-in instead.
    case notSent

    /// One attempt, bounded by the partner client's 5-second timeout and never retried, so it can't
    /// hold up the uninstall. `pairing` is read before anything is removed: a pairing that exists
    /// but can't be read is a failure, never "not paired".
    public static func send(_ pairing: Result<PartnerPairing?, Error>) async -> UninstallNotice {
        guard case .success(let pairing) = pairing else { return .notSent }
        guard let pairing else { return .notPaired }
        do {
            try await PartnerClient(pairing: pairing).reportUninstall()
            return .sent
        } catch {
            return .notSent
        }
    }
}
