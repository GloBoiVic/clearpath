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
        return count == 1 ? "One thing needs you." : "\(number(count)) things need you."
    }

    /// Small numbers as words, as sentences write them.
    private static func number(_ count: Int) -> String {
        let words = ["Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"]
        return words.indices.contains(count - 2) ? words[count - 2] : count.formatted()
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
    @ObservedObject private var icons = BrowserIcons.shared

    private var shown: [Browser] { Browser.supported.filter { browsers[$0] != .notInstalled } }

    var body: some View {
        Group {
            if shown.count <= 2 {
                HStack(spacing: 12) {
                    ForEach(shown, id: \.bundleIdentifier) { browser in
                        HStack(spacing: 8) {
                            icon(browser)
                            VStack(alignment: .leading, spacing: 0) { words(browser, size: 11) }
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
                            // Five browsers leave room for a smaller word, on two lines if it needs them.
                            words(browser, size: shown.count > 4 ? 10 : 11)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .combine)
                    }
                }
                // The columns are wider than their icons, so they can reach into the group's side insets.
                .padding(.horizontal, -8)
            }
        }
        .onChange(of: shown, initial: true) { icons.load(shown) }
    }

    @ViewBuilder private func words(_ browser: Browser, size: CGFloat) -> some View {
        Text(browser.name).lineLimit(1)
        Text(PanelSummary.word(browsers[browser])).font(.system(size: size)).foregroundStyle(.secondary)
            .lineLimit(2).multilineTextAlignment(.center)
    }

    private func icon(_ browser: Browser) -> some View {
        let status = browsers[browser]
        return (icons.images[browser].map(Image.init(nsImage:)) ?? Image(systemName: "globe")).resizable().frame(width: 34, height: 34)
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
}

/// The icons macOS shows for the installed browsers, so Clearpath carries no logos of its own. macOS
/// answers from another process, so they load on their own queue: nothing in Clearpath waits for them,
/// and a globe stands in until they are there.
@MainActor
final class BrowserIcons: ObservableObject {
    static let shared = BrowserIcons()
    @Published private(set) var images: [Browser: NSImage] = [:]
    private var asked: Set<Browser> = []
    private let queue = DispatchQueue(label: "io.clearpath.browser-icons", qos: .userInitiated)

    func load(_ browsers: [Browser]) {
        for browser in browsers where asked.insert(browser).inserted {
            queue.async {
                let image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleIdentifier)
                    .map { NSWorkspace.shared.icon(forFile: $0.path) }
                DispatchQueue.main.async {
                    // One that wasn't found is asked for again the next time it shows.
                    if let image { self.images[browser] = image } else { self.asked.remove(browser) }
                }
            }
        }
    }
}

/// One thing that needs the user, with the button that fixes it when Clearpath can offer one. The
/// panel and setup's last step show the same rows.
struct ProblemRow: View {
    let problem: ProtectionReport.Problem
    @ObservedObject var protection: ProtectionModel
    /// Outside Applications the fix for a Clearpath that won't reopen is moving there, which setup offers.
    var installed = SetupInstaller.runningFromApplications
    @State private var turnOnFailed = false

    var body: some View {
        switch problem {
        case .checking:
            // A first check still under way isn't a problem.
            EmptyView()
        case .needsPermission(let browser):
            row("\(browser.name) needs your permission.") {
                Button("Allow…") { protection.requestPermission(browser) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Allow Clearpath to check \(browser.name)")
            }
        case .denied(let browser):
            row("\(browser.name)’s permission is off.") {
                Button("Open Settings…", action: protection.openAutomationSettings)
                    .accessibilityLabel("Open Automation settings for \(browser.name)")
            }
        case .communityListMissing:
            row(problem.message) {
                if protection.updatingList {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Try again") { Task { await protection.updateCommunityList(asked: true) } }
                        .accessibilityLabel("Try loading the community blocklist again")
                }
            }
        case .notKeptRunning:
            row(problem.message) { if installed { KeepRunningButton(short: true, failure: $turnOnFailed) } }
                // The error changes the row's height, and the open panel fits itself again on this.
                .onChange(of: turnOnFailed) { protection.onChange?() }
        default:
            row(problem.message) { EmptyView() }
        }
    }

    private func row(_ text: String, @ViewBuilder action: () -> some View) -> some View {
        RowGroup {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text(text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                action().fixedSize()
            }
            if turnOnFailed { FieldError(text: KeepRunningButton.failed) }
        }
    }
}

/// Blocks a site without opening a window. The answer shows under the field.
struct QuickBlock: View {
    @ObservedObject var model: SiteBlockModel
    @State private var domain = ""
    @State private var blocked = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CapsuleField(label: "Block a site", prompt: "Block a site, like example.org", text: $domain, used: blocked, submit: add) {
                Button(action: add) { Image(systemName: "plus").fontWeight(.bold) }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Block this site")
                    .disabled(model.busy || domain.isEmpty)
            }
            if let result = model.addResult {
                AddResultLine(result: result).font(.system(size: 11)).padding(.leading, 14)
            }
        }
    }

    private func add() {
        let input = domain
        Task {
            guard await model.add(input), domain == input else { return }
            domain = ""
            blocked += 1
        }
    }
}
