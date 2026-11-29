import ClearpathCore
import Foundation

public enum TabVerdict: Equatable, Sendable {
    /// Not a web page Clearpath judges: new tab pages, browser settings, local files, localhost.
    case ignore
    case allow
    case block
    /// Clearpath's own block page.
    case blockPage
}

/// Decides what to do with a tab from its URL. The URL isn't kept.
public struct TabDecision: Sendable {
    public let policy: Policy
    public let blockPage: URL

    public init(policy: Policy, blockPage: URL) {
        self.policy = policy
        self.blockPage = blockPage
    }

    public func verdict(for address: String) -> TabVerdict {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased() else { return .ignore }
        if scheme == "file" {
            return Self.samePath(url, blockPage) ? .blockPage : .ignore
        }
        guard scheme == "http" || scheme == "https", var host = url.host?.lowercased(), !host.isEmpty else {
            return .ignore
        }
        if host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return .ignore }
        // IP literals never match: the policy's domain check rejects them.
        return policy.decide(host) == .block ? .block : .allow
    }

    private static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// Paces redirects per tab. A tab that still shows the blocked page right after a redirect is given a
/// moment for the navigation to land; a tab that keeps coming back (for example a "Leave site?" dialog
/// the user cancels) backs off instead of being hammered every scan. Going Back to a blocked page
/// later is redirected again at once.
public struct RedirectTracker: Sendable {
    public var settle: TimeInterval = 1.0
    public var burstLimit = 3
    public var burstWindow: TimeInterval = 10
    public var backoff: TimeInterval = 5

    private var attempts: [TabKey: [TimeInterval]] = [:]

    public init() {}

    public func shouldRedirect(_ key: TabKey, now: TimeInterval) -> Bool {
        guard let times = attempts[key], let last = times.last else { return true }
        if now - last < settle { return false }
        let recent = times.filter { now - $0 < burstWindow }
        if recent.count >= burstLimit && now - last < backoff { return false }
        return true
    }

    public mutating func recordAttempt(_ key: TabKey, now: TimeInterval) {
        var times = attempts[key, default: []].filter { now - $0 < burstWindow }
        times.append(now)
        attempts[key] = times
    }

    /// A tab now showing an allowed page starts fresh.
    public mutating func clear(_ key: TabKey) { attempts[key] = nil }

    /// Forget tabs that no longer exist.
    public mutating func retain(_ keys: Set<TabKey>) {
        attempts = attempts.filter { keys.contains($0.key) }
    }
}
