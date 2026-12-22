import AppKit
import ClearpathBrowser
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

/// Settings → General: open at login, the community list, the version, and Leave Clearpath.
struct GeneralSettings: View {
    @ObservedObject var protection: ProtectionModel
    let openUninstall: () -> Void
    @State private var loginStatus = SetupInstaller.loginItem.status
    @State private var loginFailed = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Open at login") { openAtLogin }
                if !SetupInstaller.runningFromApplications {
                    Text("Clearpath opens at login once it runs from Applications.").foregroundStyle(.secondary)
                } else if loginFailed, loginStatus != .enabled, loginStatus != .requiresApproval {
                    FieldError(text: "Clearpath couldn’t register to open at login. Try again.")
                }
            }
            Section {
                LabeledContent("Community blocklist") {
                    HStack(spacing: 8) {
                        Text(listSummary)
                        InfoButton(label: "About the community blocklist", text: listDetails)
                    }
                }
                if protection.communityList == nil {
                    Text("Only the sites you add are blocked until it loads.").foregroundStyle(.secondary)
                }
                if let error = protection.listError {
                    FieldError(text: error)
                }
                if protection.updatingList {
                    ProgressView("Downloading the community blocklist…").controlSize(.small)
                } else if protection.communityList == nil || protection.listError != nil {
                    Button("Try again") { Task { await protection.updateCommunityList(asked: true) } }
                }
            }
            Section {
                LabeledContent("Version", value: Self.version)
            }
            if SetupInstaller.runningFromApplications {
                Section {
                    HStack {
                        Spacer()
                        Button("Leave Clearpath…", action: openUninstall)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loginStatus = SetupInstaller.loginItem.status }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            loginStatus = SetupInstaller.loginItem.status
        }
    }

    @ViewBuilder private var openAtLogin: some View {
        if !SetupInstaller.runningFromApplications {
            Text("Off")
        } else if loginStatus == .enabled {
            Text("On")
        } else if loginStatus == .requiresApproval {
            Button("Open Login Items Settings", action: SMAppService.openSystemSettingsLoginItems)
        } else {
            Button("Turn on open at login") {
                loginFailed = !SetupInstaller.registerLoginItem()
                loginStatus = SetupInstaller.loginItem.status
            }
        }
    }

    private var listSummary: String {
        guard let list = protection.communityList else { return "Not loaded yet" }
        return "Updated \(list.lastSuccess.formatted(date: .abbreviated, time: .omitted))"
    }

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

/// Settings → Browsers: the same rows as the panel, with Open for a browser that isn't open.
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
