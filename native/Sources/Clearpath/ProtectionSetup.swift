import AppKit
import ClearpathBrowser
import ServiceManagement
import SwiftUI

struct ProtectionSetup: View {
    @ObservedObject var protection: ProtectionModel
    @ObservedObject var partners: PartnerModel
    let openUninstall: () -> Void
    @State private var location: SetupInstaller.Location?
    @State private var loginStatus = SMAppService.Status.notFound
    @State private var loginFailed = false
    @State private var feedback: String?
    @State private var copying = false

    var body: some View {
        Form {
            installation
            browsers
            communityList
            SetupPartners(model: partners)
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .task {
            await checkLocation()
            if ProcessInfo.processInfo.arguments.contains(SetupInstaller.continuation), location == .installHere {
                registerLoginItem()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SetupInstaller.loginItem.status
        }
    }

    private var installation: some View {
        Section("Clearpath") {
            switch location {
            case .copyToApplications:
                Text("Clearpath runs from Applications and opens at login. It needs no administrator password.")
                Button("Move to Applications", action: copy)
                    .buttonStyle(.borderedProminent)
                    .disabled(copying)
            case .reopenInstalledCopy:
                Text("Clearpath is in Applications.")
                Button("Open Clearpath in Applications") { Task { await reopenInstalledCopy() } }
            case .conflict:
                Text("A different item already exists at Applications → Clearpath. Open that app from Finder or move the item before retrying.")
            case .unverified:
                Text("This build of Clearpath could not be verified. Build a fresh copy before installing.")
            case .installHere:
                LabeledContent("Open at login", value: loginStatus == .enabled ? "On" : "Off")
                if loginStatus == .requiresApproval {
                    Button("Open Login Items Settings", action: SMAppService.openSystemSettingsLoginItems)
                } else if loginStatus != .enabled {
                    Button("Turn on open at login", action: registerLoginItem)
                }
                if loginFailed, loginStatus != .enabled, loginStatus != .requiresApproval {
                    Text("Clearpath couldn’t register to open at login. Try again.")
                }
            case nil:
                Text("Checking where Clearpath is installed…")
            }
            if let feedback { Text(feedback).textSelection(.enabled) }
            // Uninstalling needs only Clearpath running from Applications, whatever the install check says.
            if SetupInstaller.runningFromApplications {
                Button("Leave Clearpath…", action: openUninstall)
            }
        }
    }

    private var browsers: some View {
        Section {
            ForEach(Browser.supported, id: \.bundleIdentifier) { browser in
                BrowserRow(browser: browser, status: protection.browsers[browser], protection: protection)
            }
        } header: {
            Text("Browsers")
        } footer: {
            Text("Clearpath checks the tabs of Safari, Chrome, Brave, Edge and Vivaldi, including private windows and Brave’s Tor windows, and sends a blocked site to its block page. A blocked site can show for a moment first. Clearpath can’t check Firefox, Arc, Opera or other browsers, and says protection is incomplete while one is open. Addresses are never saved or sent anywhere.")
        }
    }

    private var communityList: some View {
        Section("Community blocklist") {
            if let list = protection.communityList {
                LabeledContent("Last updated", value: list.lastSuccess.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Version", value: list.sourceVersion)
            } else {
                Text("Not loaded yet. Only the sites you add are blocked until it loads.")
            }
            if let error = protection.listError {
                Text(error).foregroundStyle(.secondary)
            }
            if protection.updatingList {
                ProgressView("Downloading the community blocklist…")
            } else if protection.communityList == nil || protection.listError != nil {
                Button("Try again") { Task { await protection.updateCommunityList() } }
            }
            Text("Clearpath downloads the HaGeZi NSFW list once a week. Reddit, X and Tumblr stay open unless you block them.")
                .foregroundStyle(.secondary)
        }
    }

    private func checkLocation() async {
        location = await Task.detached(priority: .userInitiated) { SetupInstaller.location() }.value
        loginStatus = SetupInstaller.loginItem.status
    }

    private func copy() {
        guard !copying else { return }
        copying = true
        feedback = nil
        Task {
            if let problem = await Task.detached(priority: .userInitiated, operation: SetupInstaller.copyToApplications).value {
                feedback = problem
            } else {
                await reopenInstalledCopy()
            }
            await checkLocation()
            copying = false
        }
    }

    private func reopenInstalledCopy() async {
        do {
            try await SetupInstaller.reopenInApplications()
        } catch {
            feedback = "Clearpath couldn’t reopen from Applications. Open Clearpath from Finder to continue setup."
        }
    }

    private func registerLoginItem() {
        let service = SetupInstaller.loginItem
        if service.status == .notRegistered || service.status == .notFound {
            do { try service.register(); loginFailed = false } catch { loginFailed = true }
        }
        loginStatus = service.status
    }
}

/// A browser's protection status with the action that fixes it, if any.
struct BrowserRow: View {
    let browser: Browser
    let status: BrowserStatus?
    @ObservedObject var protection: ProtectionModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(status == .protected ? Color.green : .secondary)
            Text(browser.name)
            Spacer()
            switch status {
            case .needsPermission?:
                Button("Allow…") { protection.requestPermission(browser) }
                    .accessibilityLabel("Allow Clearpath to check \(browser.name)")
            case .denied?:
                Button("Open Settings…", action: protection.openAutomationSettings)
                    .accessibilityLabel("Open Automation settings for \(browser.name)")
            default:
                Text(value).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch status {
        case .protected?: return "checkmark.shield"
        case .notRunning?, .notInstalled?, nil: return "shield"
        default: return "exclamationmark.shield"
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
