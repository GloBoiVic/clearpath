import AppKit
import ClearpathBrowser
import ClearpathCore
import ServiceManagement
import SwiftUI

/// The Settings window: General, Browsers and Partners as toolbar tabs, as in other Mac settings
/// windows. It is rebuilt each time it opens, so every tab reads its state fresh.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    enum Tab: Int { case general, browsers, partners }

    let window: SettingsWindow
    private let tabs = NSTabViewController()
    /// Runs when the window comes to the front, so what it shows is current.
    private let onBecomeKey: () -> Void

    init(protection: ProtectionModel, partners: PartnerModel, openUninstall: @escaping () -> Void,
         finishPartnerSetup: @escaping () -> Void) {
        onBecomeKey = { Task { await partners.refresh() } }
        tabs.tabStyle = .toolbar
        func item<Content: View>(_ label: String, _ symbol: String, _ view: Content) -> NSTabViewItem {
            let controller = NSHostingController(rootView: view.frame(width: 520))
            controller.sizingOptions = .preferredContentSize
            // The tab controller shows the selected tab's title as the window's.
            controller.title = label
            let item = NSTabViewItem(viewController: controller)
            item.label = label
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            return item
        }
        tabs.addTabViewItem(item("General", "gearshape",
                                 GeneralSettings(protection: protection, openUninstall: openUninstall)
                                    .frame(height: 300)))
        tabs.addTabViewItem(item("Browsers", "safari", BrowserSettings(protection: protection).frame(height: 440)))
        tabs.addTabViewItem(item(PartnerCopy.bundled?[.partners] ?? "Partners", "person.2",
                                 PartnerSettingsView(model: partners, finishPartnerSetup: finishPartnerSetup)
                                    .frame(height: 480)))
        window = SettingsWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        super.init()
        window.delegate = self
    }

    func show(_ tab: Tab) {
        tabs.selectedTabViewItemIndex = tab.rawValue
        if !window.isVisible { window.center() }
        window.deminiaturize(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        onBecomeKey()
    }
}

/// Settings → General: keeping Clearpath running, the community list, the version, and Leave Clearpath.
struct GeneralSettings: View {
    @ObservedObject var protection: ProtectionModel
    var installed = SetupInstaller.runningFromApplications
    var version = Self.version
    let openUninstall: () -> Void

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    if !installed {
                        Text("Off")
                    } else if protection.report.problems.contains(.notKeptRunning) {
                        KeepRunningButton(short: true)
                    } else {
                        done("On")
                    }
                } label: {
                    Text("Keep Clearpath running")
                    Text(installed ? "Opens at login, and reopens if it’s quit." : "Turns on once Clearpath is in Applications.")
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        if listLoaded { done("Loaded") } else { Text("Not loaded") }
                        InfoButton(label: "About the community blocklist", text: listDetails)
                    }
                } label: {
                    Text("Community blocklist")
                    Text(listSummary)
                }
                if let error = protection.listError {
                    FieldError(text: error)
                }
                if protection.updatingList {
                    ProgressView("Downloading the community blocklist…").controlSize(.small)
                } else if protection.listError != nil || !listLoaded && !unreadable {
                    Button("Try again") { Task { await protection.updateCommunityList(asked: true) } }
                }
                LabeledContent("Version", value: version)
            }
            if installed {
                Section {
                    LabeledContent {
                        Button("Leave Clearpath…", action: openUninstall)
                    } label: {
                        Text("Leave Clearpath")
                        Text("Removes the app and everything it added.")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The symbol carries the color; the word reads the same without it.
    private func done(_ text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.green)
        }
        .labelStyle(.titleAndIcon)
    }

    /// The shield's own condition, so this never says more than the panel does.
    private var listLoaded: Bool {
        DoneLines.listLoaded(statusPresent: protection.communityList != nil, report: protection.report)
    }

    private var listSummary: String {
        Self.listSummary(protection.communityList, report: protection.report)
    }

    /// With an unreadable block list even the user's own sites may not be blocked, so it says that instead.
    static func listSummary(_ list: CommunityListStatus?, report: ProtectionReport, now: Date = .now) -> String {
        if report.problems.contains(.blockListUnreadable) { return ProtectionReport.Problem.blockListUnreadable.message }
        guard DoneLines.listLoaded(statusPresent: list != nil, report: report), let list else {
            return "Only the sites you add are blocked until it loads."
        }
        return "Updated \(updateDay(list.lastSuccess, now: now))"
    }

    /// Downloading the community list again can't repair it.
    private var unreadable: Bool { protection.report.problems.contains(.blockListUnreadable) }

    private var listDetails: String {
        var lines = ["Clearpath downloads the HaGeZi NSFW list once a week, or once a day while an update is waiting or was refused. Reddit, X and Tumblr stay open unless you block them."]
        if let list = protection.communityList {
            lines.append("Version \(list.sourceVersion), updated \(list.lastSuccess.formatted(date: .abbreviated, time: .shortened)).")
        }
        return lines.joined(separator: "\n\n")
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    }
}

/// Settings → Browsers: a row per supported browser, with Open for a browser that isn't open.
struct BrowserSettings: View {
    @ObservedObject var protection: ProtectionModel

    var body: some View {
        Form {
            BrowserSection(protection: protection)
        }
        .formStyle(.grouped)
    }
}

/// The supported browsers, the other browsers on this Mac, and what Clearpath checks.
struct BrowserSection: View {
    @ObservedObject var protection: ProtectionModel

    var body: some View {
        Section("Browsers") {
            ForEach(Browser.supported, id: \.bundleIdentifier) { browser in
                BrowserRow(browser: browser, status: protection.browsers[browser], protection: protection,
                           offersOpen: true)
            }
        }
        Section("Other browsers on this Mac") {
            // #123 lists each installed browser Clearpath can't check here, by name.
            Text(Self.others)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Section {
            HStack(spacing: 8) {
                Text("What Clearpath checks")
                InfoButton(label: "What Clearpath checks", text: Self.checks)
                Spacer()
            }
        }
    }

    static let others = "Clearpath can’t check Firefox, Arc, Opera or other browsers, and says protection is incomplete while one is open."
    static let checks = "Clearpath checks the tabs of Safari, Chrome, Brave, Edge and Vivaldi, including private windows and Brave’s Tor windows, and sends a blocked site to its block page. A blocked site can show for a moment first. Clearpath can’t check Firefox, Arc, Opera or other browsers, and says protection is incomplete while one is open. Addresses are never saved or sent anywhere."
}

/// ⓘ: reference text in a popover. The text keeps its meaning but isn't shown all the time.
struct InfoButton: View {
    let label: String
    let text: String
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info.circle")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 300, alignment: .leading)
                .padding(16)
        }
    }
}
