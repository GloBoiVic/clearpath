import Carbon
import Foundation

public enum AutomationPermission: Equatable, Sendable {
    case granted
    case denied
    /// macOS hasn't asked the user yet.
    case notAsked
    case browserNotRunning
    case unknown(Int)

    /// Asks macOS whether Clearpath may send Apple Events to the browser. With `ask` false this never
    /// shows a prompt. With `ask` true it can block until the user answers, so call it off the main thread.
    public static func check(_ browser: Browser, ask: Bool) -> AutomationPermission {
        let target = NSAppleEventDescriptor(bundleIdentifier: browser.bundleIdentifier)
        guard let address = target.aeDesc else { return .unknown(-1) }
        let status = AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, ask)
        switch Int(status) {
        case 0: return .granted
        case -1743: return .denied
        case -1744: return .notAsked
        case -600: return .browserNotRunning
        default: return .unknown(Int(status))
        }
    }
}
