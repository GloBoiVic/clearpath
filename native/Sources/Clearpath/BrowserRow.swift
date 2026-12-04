import ClearpathBrowser
import SwiftUI

/// A browser's protection status with the action that fixes it, if any.
struct BrowserRow: View {
    let browser: Browser
    let status: BrowserStatus?
    @ObservedObject var protection: ProtectionModel
    /// Offers Open for an installed browser that isn't open, so macOS asks for permission then.
    var offersOpen = false
    @State private var openFailed = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(symbolColor)
            Text(browser.name)
            Spacer()
            switch status {
            case .needsPermission?:
                Button("Allow…") { protection.requestPermission(browser) }
                    .accessibilityLabel("Allow Clearpath to check \(browser.name)")
            case .denied?:
                Button("Open Settings…", action: protection.openAutomationSettings)
                    .accessibilityLabel("Open Automation settings for \(browser.name)")
            case .notRunning? where offersOpen && openFailed:
                Text("Couldn’t open \(browser.name)").foregroundStyle(.secondary)
            case .notRunning? where offersOpen:
                Button("Open \(browser.name)") { Task { openFailed = !(await protection.open(browser)) } }
            default:
                Text(value).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        // A browser opened or quit by hand gets its Open button back.
        .onChange(of: status) { openFailed = false }
    }

    private var symbol: String {
        switch status {
        case .protected?: return "checkmark.shield"
        case .notRunning?, .notInstalled?, nil: return "shield"
        default: return "exclamationmark.shield"
        }
    }

    /// Green when protected, orange when the browser needs something, otherwise the secondary color.
    private var symbolColor: Color {
        switch status {
        case .protected?: return .green
        case .needsPermission?, .denied?, .failing?: return .orange
        case .notRunning?, .notInstalled?, .checking?, nil: return .secondary
        }
    }

    private var value: String {
        switch status {
        case .protected?: return "Protected"
        case .notRunning?: return "Not open"
        case .notInstalled?: return "Not installed"
        case .checking?, nil: return "Checking…"
        case .needsPermission?: return "Needs permission"
        case .denied?: return "Not allowed"
        case .failing?: return "Can’t check"
        }
    }
}
