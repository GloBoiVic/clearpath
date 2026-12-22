import AppKit
import ClearpathBrowser
import SwiftUI

/// The words under the panel's headline.
enum PanelSummary {
    /// Which browsers are being checked, or how many things need the user. Nil while checking.
    static func sentence(_ report: ProtectionReport, browsers: [Browser: BrowserStatus]) -> String? {
        if report.isChecking { return nil }
        if report.isOn {
            let names = Browser.supported.filter { browsers[$0] == .protected }.map(\.name)
            guard !names.isEmpty else { return "No supported browser is open." }
            return "\(names.formatted(.list(type: .and))) \(names.count == 1 ? "is" : "are") being checked."
        }
        let count = report.problems.filter { if case .checking = $0 { return false } else { return true } }.count
        return count == 1 ? "One thing needs you." : "\(count) things need you."
    }

    /// The status word under a browser's icon.
    static func word(_ status: BrowserStatus?) -> String {
        switch status {
        case .protected?: return "Protected"
        case .notRunning?: return "Not open"
        case .notInstalled?: return "Not installed"
        case .checking?, nil: return "Checking…"
        case .needsPermission?, .denied?, .failing?: return "Not checked"
        }
    }
}

/// The installed supported browsers with their own icons, a badge and a status word each.
struct BrowserStrip: View {
    let browsers: [Browser: BrowserStatus]

    var body: some View {
        let shown = Browser.supported.filter { browsers[$0] != .notInstalled }
        Group {
            if shown.count <= 2 {
                HStack(spacing: 12) {
                    ForEach(shown, id: \.bundleIdentifier) { browser in
                        HStack(spacing: 8) {
                            icon(browser)
                            VStack(alignment: .leading, spacing: 0) { words(browser) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(shown, id: \.bundleIdentifier) { browser in
                        VStack(spacing: 2) {
                            icon(browser).padding(.bottom, 2)
                            words(browser)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    @ViewBuilder private func words(_ browser: Browser) -> some View {
        Text(browser.name).lineLimit(1)
        Text(PanelSummary.word(browsers[browser])).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
    }

    private func icon(_ browser: Browser) -> some View {
        let status = browsers[browser]
        return Image(nsImage: Self.icon(browser)).resizable().frame(width: 34, height: 34)
            .opacity(status == .notRunning ? 0.55 : 1)
            .overlay(alignment: .bottomTrailing) {
                switch status {
                case .protected?: badge("checkmark.circle.fill", .green)
                case .needsPermission?, .denied?, .failing?: badge("exclamationmark.circle.fill", .orange)
                default: EmptyView()
                }
            }
    }

    private func badge(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .bold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, color)
            .background(Color(nsColor: .controlBackgroundColor), in: Circle().inset(by: -1.5))
            .offset(x: 4, y: 3)
    }

    /// The icon macOS shows for the installed browser, so Clearpath carries no logos of its own.
    private static func icon(_ browser: Browser) -> NSImage {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleIdentifier) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "globe", accessibilityDescription: nil) ?? NSImage()
    }
}

/// One thing that needs the user, with the button that fixes it when Clearpath can offer one.
struct FixRow<Action: View>: View {
    let text: String
    @ViewBuilder let action: Action

    var body: some View {
        RowGroup {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text(text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                action
            }
        }
    }
}

/// Blocks a site without opening a window. The answer shows under the field.
struct QuickBlock: View {
    @ObservedObject var model: SiteBlockModel
    @State private var domain = ""
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Block a site", text: $domain, prompt: Text("Block a site, like example.org"))
                    .textFieldStyle(.plain)
                    .onSubmit(add)
                Button(action: add) { Image(systemName: "plus").fontWeight(.bold) }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Block this site")
                    .disabled(model.busy || domain.isEmpty)
            }
            .padding(.leading, 14)
            .padding(4)
            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor)))
            if let message = model.addMessage {
                Label {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: saved ? "checkmark.circle" : "exclamationmark.circle")
                        .foregroundStyle(saved ? .green : .orange)
                }
                .font(.system(size: 11))
                .padding(.leading, 14)
            }
        }
    }

    private func add() {
        let input = domain
        Task {
            saved = await model.add(input)
            if saved, domain == input { domain = "" }
        }
    }
}
