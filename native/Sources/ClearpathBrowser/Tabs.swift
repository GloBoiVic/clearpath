import Foundation

/// A window or tab identifier exactly as the browser returned it. Safari window ids are integers,
/// Chromium ids are text; the browser is addressed with the same type it gave.
public enum ScriptValue: Hashable, Sendable, CustomStringConvertible {
    case integer(Int32)
    case text(String)

    init?(_ descriptor: NSAppleEventDescriptor) {
        switch descriptor.descriptorType {
        case typeSInt32, typeSInt16:
            self = .integer(descriptor.int32Value)
        case typeUInt32, typeSInt64:
            // A wider id that doesn't fit is refused rather than cut short, which could address another tab.
            let data = descriptor.data
            let wide: Int64? = data.count == 8 ? data.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
                : data.count == 4 ? Int64(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) : nil
            guard let wide, let value = Int32(exactly: wide) else { return nil }
            self = .integer(value)
        default:
            guard let text = descriptor.stringValue else { return nil }
            self = .text(text)
        }
    }

    var descriptor: NSAppleEventDescriptor {
        switch self {
        case .integer(let value): return NSAppleEventDescriptor(int32: value)
        case .text(let value): return NSAppleEventDescriptor(string: value)
        }
    }

    public var description: String {
        switch self {
        case .integer(let value): return String(value)
        case .text(let value): return value
        }
    }
}

public enum WindowMode: String, Sendable {
    case normal, incognito, unknown
}

/// Identifies one tab for the life of a snapshot. On Safari the tab part is its position,
/// so it can point at a different tab after tabs move; the redirect re-checks the URL for that reason.
public struct TabKey: Hashable, Sendable {
    public let browser: String
    public let window: ScriptValue
    public let tab: ScriptValue
}

/// One tab as read from the browser. The URL lives only in memory for the current scan.
public struct TabState: Sendable {
    public let key: TabKey
    public let mode: WindowMode
    public let url: String
}

public enum RedirectResult: String, Sendable {
    /// The tab still showed the expected URL and was sent to the block page.
    case redirected
    /// The tab showed a different URL by the time it was checked, so it was left alone.
    case changed
    /// The window or tab no longer exists.
    case gone
    case notRunning
}

/// An AppleScript error, kept as its number only: the message can quote a value such as a tab's address.
public struct ScriptFailure: Error, Sendable, CustomStringConvertible {
    public let number: Int

    public var description: String { "AppleScript error \(number)" }

    /// errAEEventNotPermitted: the user said no in Automation settings.
    public var isDenied: Bool { number == -1743 }
    /// errAEEventWouldRequireUserConsent: the user hasn't been asked yet.
    public var needsConsent: Bool { number == -1744 }
    /// The browser quit or isn't reachable.
    public var isNotRunning: Bool { number == -600 || number == -609 || number == -10810 }
    public var isTimeout: Bool { number == -1712 }
}

enum Snapshot {
    /// Rows are `{windowId, tabKey, mode, url}` lists built by the browser scripts.
    static func parse(_ descriptor: NSAppleEventDescriptor, browser: String) throws -> [TabState] {
        guard descriptor.descriptorType == typeAEList else {
            throw ScriptFailure(number: -1700)
        }
        var tabs: [TabState] = []
        tabs.reserveCapacity(descriptor.numberOfItems)
        var index = 1
        while index <= descriptor.numberOfItems {
            defer { index += 1 }
            guard let row = descriptor.atIndex(index), row.numberOfItems == 4,
                  let windowItem = row.atIndex(1), let window = ScriptValue(windowItem),
                  let tabItem = row.atIndex(2), let tab = ScriptValue(tabItem)
            else { throw ScriptFailure(number: -1700) }
            let mode = WindowMode(rawValue: row.atIndex(3)?.stringValue ?? "") ?? .unknown
            let url = row.atIndex(4)?.stringValue ?? ""
            tabs.append(TabState(key: TabKey(browser: browser, window: window, tab: tab), mode: mode, url: url))
        }
        return tabs
    }
}
