#if DEBUG
import AppKit
import ClearpathBrowser
@testable import ClearpathCore
import SwiftUI
import XCTest
@testable import Clearpath

/// Draws the app's screens with made-up data into PNG files, in light and dark, so their look can be
/// checked without running Clearpath. It runs only when CLEARPATH_SCREENSHOTS names a folder:
///
///     CLEARPATH_SCREENSHOTS=artifacts/screenshots swift test --package-path native \
///         --scratch-path artifacts/native-build --filter ScreenshotTests
///
/// The windows are drawn off screen, nothing is registered, and the block list is a temporary folder.
/// macOS draws Liquid Glass only for a window on screen, so the panel gets a plain background and glass
/// buttons plain ones.
@MainActor
final class ScreenshotTests: XCTestCase {
    private var output: URL!
    private var folder: URL!

    override func setUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["CLEARPATH_SCREENSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set CLEARPATH_SCREENSHOTS to a folder to draw the screens.")
        }
        output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    override func tearDown() async throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    // MARK: Made-up data

    private static let safari = Browser.supported[0], chrome = Browser.supported[1]
    private static let brave = Browser.supported[2], edge = Browser.supported[3], vivaldi = Browser.supported[4]

    private let list = CommunityListStatus(lastSuccess: Date(), sourceVersion: "2026.1221.1200.00")

    private func protection(_ problems: [ProtectionReport.Problem] = [], _ browsers: [Browser: BrowserStatus]? = nil,
                            listLoaded: Bool = true, listError: String? = nil) -> ProtectionModel {
        ProtectionModel(showing: ProtectionReport(problems: problems), browsers: browsers ?? [
            Self.safari: .protected, Self.chrome: .notRunning, Self.brave: .notRunning, Self.edge: .protected,
            Self.vivaldi: .notInstalled,
        ], communityList: listLoaded ? list : nil, listError: listError)
    }

    /// A block list in a temporary folder with 12 sites, an adult list and one pending removal.
    private func sites(removals: Bool = true) async throws -> SiteBlockModel {
        let store = RuleStore(directory: folder)
        let model = SiteBlockModel(store: store)
        let added = await model.add((1...10).map { "site\($0).test" }.joined(separator: "\n") + "\nexample.org\nreddit.com")
        XCTAssertTrue(added)
        try store.update(store.policy()) { $0["adult"] = (1...82_413).map { "adult\($0).test" } }
        try store.write(RuleStore.encoder.encode(list), to: store.communityListFile)
        if removals {
            await model.requestRemoval("site1.test", rule: .custom)
        }
        await model.refresh()
        await model.refreshRequests()
        model.clearAddResult()
        return model
    }

    private func partners(_ primary: String = #"{"email":"alex@example.com","revision":1,"status":"pending"}"#,
                          mail: PartnerMail = .sending) throws -> PartnerModel {
        let decoder = JSONDecoder()
        let slots = [PartnerRole.primary: try decoder.decode(PartnerSlot.self, from: Data(primary.utf8)),
                     .backup: try decoder.decode(PartnerSlot.self, from: Data(#"{"revision":0,"status":"empty"}"#.utf8))]
        return PartnerModel(showing: .ready(PartnerStatus(
            slots: slots, setup: PartnerSetup(complete: false, solo: false), mail: mail)))
    }

    private func partnerCopy() throws -> PartnerCopy {
        let file = PartnerServiceProcess.root.appendingPathComponent("clearpath/partner-copy.json")
        return try XCTUnwrap(PartnerCopy(data: try Data(contentsOf: file)))
    }

    // MARK: Screens

    func testPanel() async throws {
        let model = try await sites()
        func panel(_ protection: ProtectionModel, _ sites: SiteBlockModel, quit: (() -> Void)? = nil) -> some View {
            Panel(protection: protection, siteBlocks: sites, visibility: PanelVisibility(), openBlockedSites: {},
                  openPartners: {}, openSettings: {}, quit: quit)
        }
        try await draw("panel-on", panel(protection(), model))
        try await draw("panel-two-browsers", panel(protection([], [
            Self.safari: .protected, Self.chrome: .notInstalled, Self.brave: .notRunning, Self.edge: .notInstalled,
            Self.vivaldi: .notInstalled,
        ]), model))
        try await draw("panel-incomplete", panel(protection([.needsPermission(Self.chrome), .notKeptRunning], [
            Self.safari: .protected, Self.chrome: .needsPermission, Self.brave: .notRunning, Self.edge: .notRunning,
            Self.vivaldi: .notInstalled,
        ]), model))
        try await draw("panel-five-browsers", panel(protection([
            .communityListMissing, .denied(Self.brave), .notChecking(Self.vivaldi, "it stopped answering"), .unsupported("Firefox"),
        ], [
            Self.safari: .protected, Self.chrome: .protected, Self.brave: .denied, Self.edge: .checking,
            Self.vivaldi: .failing("it stopped answering"),
        ], listLoaded: false), model))
        try await draw("panel-checking", panel(protection([.checking(Self.safari)], [
            Self.safari: .checking, Self.chrome: .notRunning, Self.brave: .notInstalled, Self.edge: .notInstalled,
            Self.vivaldi: .notInstalled,
        ]), model, quit: {}))
        _ = await model.add("example.net")
        try await draw("panel-blocked-a-site", panel(protection(), model))
        _ = await model.add("not-a-site")
        try await draw("panel-not-a-site", panel(protection(), model))
    }

    func testSetup() async throws {
        let model = try await sites(removals: false), copy = try partnerCopy()
        func setup(_ steps: [SetupFlow.Step], at index: Int = 0, _ protection: ProtectionModel, _ partners: PartnerModel,
                   location: SetupInstaller.Location? = nil) -> SetupAssistant {
            let flow = SetupFlow(steps: steps)
            for _ in 0..<index { flow.next() }
            return SetupAssistant(flow: flow, protection: protection, partners: partners, siteBlocks: model,
                                  showing: location, version: "0.2.96", installed: true, copy: copy, close: {})
        }
        let all: [SetupFlow.Step] = [.install, .browsers, .sites, .partners, .done]
        let fine = protection(), invited = try partners()
        let incomplete = protection([.needsPermission(Self.chrome), .notKeptRunning, .communityListMissing, .unsupported("Firefox")], [
            Self.safari: .protected, Self.chrome: .needsPermission, Self.brave: .notRunning, Self.edge: .notRunning,
            Self.vivaldi: .notInstalled,
        ], listLoaded: false)
        try await draw("setup-install", setup(all, fine, invited, location: .copyToApplications), title: SetupAssistant.title)
        try await draw("setup-update", setup([.install, .done], fine, invited, location: .otherBuild(installed: "0.2.80", newer: false)),
                       title: SetupAssistant.title)
        try await draw("setup-older", setup([.install, .done], fine, invited, location: .otherBuild(installed: "0.2.120", newer: true)),
                       title: SetupAssistant.title)
        try await draw("setup-browsers", setup(all, at: 1, incomplete, invited), title: SetupAssistant.title)
        try await draw("setup-sites", setup(all, at: 2, fine, invited), title: SetupAssistant.title)
        try await draw("setup-partners", setup(all, at: 3, fine, invited), title: SetupAssistant.title)
        try await draw("setup-done", setup(all, at: 4, fine, invited), title: SetupAssistant.title)
        try await draw("setup-done-incomplete", setup(all, at: 4, incomplete, try partners(mail: .failing)), title: SetupAssistant.title)
        try await draw("setup-done-attention", setup(all, at: 4, protection([.needsPermission(Self.chrome)], [
            Self.safari: .protected, Self.chrome: .needsPermission,
        ]), invited), title: SetupAssistant.title)
    }

    func testSettings() async throws {
        try await draw("settings-general", GeneralSettings(protection: protection(), installed: true, version: "0.2.96", openUninstall: {})
            .frame(width: 520, height: 300), title: "General")
        try await draw("settings-general-problems", GeneralSettings(
            protection: protection([.communityListMissing, .notKeptRunning], listLoaded: false,
                                   listError: "Clearpath couldn’t reach the community list."),
            installed: true, version: "0.2.96", openUninstall: {})
            .frame(width: 520, height: 400), title: "General")
    }

    func testBlockedSites() async throws {
        let model = try await sites(), partners = try partners()
        try await draw("blocked-sites", BlockedSitesView(model: model, partners: partners, checking: "example.org")
            .frame(height: 760), title: BlockedSitesView.title)
        try await draw("blocked-sites-adult", BlockedSitesView(model: model, partners: partners, checking: "shop.adult7.test")
            .frame(height: 760), title: BlockedSitesView.title)
    }

    // MARK: Drawing

    /// Draws a view in a window, or on the panel's plain background when it has no title.
    private func draw(_ name: String, _ view: some View, title: String? = nil) async throws {
        let window: NSWindow
        if let title {
            window = SettingsWindow.make(title, view.environment(\.controlActiveState, .key).environment(\.drawsGlass, false), height: 0)
            if let setup = view as? SetupAssistant { SetupDots.add(to: window, setup.flow) }
        } else {
            window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: view.environment(\.controlActiveState, .key).environment(\.drawsGlass, false)
                .background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = hosting
            window.setContentSize(hosting.fittingSize)
        }
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        // Lets the view's tasks run and the shield's path finish drawing itself.
        try await settle(window, for: .milliseconds(1_200))
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            window.appearance = NSAppearance(named: appearance)
            try await settle(window, for: .milliseconds(200))
            let content = try XCTUnwrap(title == nil ? window.contentView : window.contentView?.superview)
            let size = content.bounds.size
            let image = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            image.size = size
            window.appearance?.performAsCurrentDrawingAppearance { content.cacheDisplay(in: content.bounds, to: image) }
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("\(name)-\(suffix).png"))
        }
        window.close()
    }

    private func settle(_ window: NSWindow, for time: Duration) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: time)
        window.contentView?.layoutSubtreeIfNeeded()
    }
}
#endif
