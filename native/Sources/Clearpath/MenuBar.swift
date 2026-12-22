import AppKit
import ClearpathBrowser
import ClearpathCore
import Combine
import SwiftUI

/// A borderless panel that closes on Escape or Cmd-W and can take keyboard focus.
final class MenuBarPanel: NSPanel {
    var onClose: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
    override func performClose(_ sender: Any?) { orderOut(nil) }
    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        onClose?()
    }
}

/// A settings window. Escape has nothing to cancel here, so it is ignored instead of
/// playing the alert sound. Cmd-W closes, as in other Mac windows.
final class SettingsWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        // Escape still reaches a field that is composing text (an input method's marked text).
        let composing = (firstResponder as? NSTextView)?.hasMarkedText() ?? false
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil, !composing { return }
        super.sendEvent(event)
    }

    /// The settings screens are scrolling forms with no natural height, so the window starts
    /// at least `height` tall. Its width is fixed by the view; it can be resized taller or shorter.
    static func make<Content: View>(_ title: String, _ view: Content, height: CGFloat = 480) -> SettingsWindow {
        let controller = NSHostingController(rootView: view)
        let fitting = controller.view.fittingSize  // measured before sizingOptions, which make it zero
        controller.sizingOptions = [.minSize, .maxSize]
        let window = SettingsWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: fitting.width, height: max(fitting.height, height)))
        window.title = title
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}

/// Where the panel's Settings row goes.
enum SettingsDestination: Equatable {
    /// Leave Clearpath put the app in the Trash but left steps for the user, so nothing else is of use.
    case leaving
    case settings
    /// Until setup is finished in Applications, the setup assistant is what comes next.
    case setup

    init(stepsLeft: Bool, installed: Bool, setUp: Bool) {
        self = stepsLeft ? .leaving : installed && setUp ? .settings : .setup
    }
}

/// Owns the shield in the menu bar, the panel it opens and the app's windows.
/// AppKit replaces SwiftUI's MenuBarExtra, which always drops its panel straight below the icon.
@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let protection = ProtectionModel()
    private lazy var siteBlocks = SiteBlockModel(store: protection.store, allowLoopbackHTTP: PartnerModel.loopbackForVMCheck)
    private lazy var partners = PartnerModel(store: protection.store, allowLoopbackHTTP: PartnerModel.loopbackForVMCheck)
    private lazy var checkIns = PartnerCheckIns(store: protection.store, allowLoopbackHTTP: PartnerModel.loopbackForVMCheck,
                                                protection: protection, runs: runs)
    /// Set first thing at launch, before the block list is created.
    private var runs: RunTracker?
    private var statusItem: NSStatusItem!
    private var panel: MenuBarPanel!
    private var hosting: NSHostingView<Panel>!
    private let panelVisibility = PanelVisibility()
    private var siteBlockChanges: AnyCancellable?
    private var windows: [String: NSWindow] = [:]
    private var settings: SettingsWindowController?
    /// Whether protection was complete when it last changed, for the thread that handles the end signal.
    private let protectionComplete = Locked(false)
    private var quitStarted = false
    private var quitAnswered = false
    /// How this quit goes into the run record. Until it's set, the next start reports a stop.
    private var recordQuit: ((RunTracker) -> Void)?
    /// macOS should leave Clearpath ended: the login session is ending, or this copy handed over or
    /// was removed.
    private var endsForGood = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        KeepRunning.store = protection.store
        if KeepRunning.startedByMacOS, !SetupInstaller.runningFromApplications {
            Task { await KeepRunning.startInstalledCopyInstead() }
            return
        }
        // In Applications, only the copy macOS starts comes back when it is quit, so any other hands
        // over to it before doing anything else. When it can't, this one runs and says so.
        guard SetupInstaller.runningFromApplications, !KeepRunning.startedByMacOS,
              KeepRunning.state != .needsApproval else { return launch() }
        Task {
            let again = ProcessInfo.processInfo.arguments.contains(KeepRunning.registerAgain)
            if await !KeepRunning.turnOnAndHandOver(again: again) { launch() }
        }
    }

    private func launch() {
        if KeepRunning.startedByMacOS {
            Task.detached(priority: .utility) { KeepRunning.removeOldLoginItem() }
        } else if SetupInstaller.runningFromApplications {
            // Turned on again in Login Items, macOS starts its own copy, so this one makes way for it.
            Task {
                repeat { try? await Task.sleep(for: .seconds(5)) } while !KeepRunning.makeWayIfKeptCopyRuns()
            }
        }
        runs = protection.store.map { RunTracker(store: $0, kept: KeepRunning.startedByMacOS) }
        if let runs {
            let store = protection.store, complete = protectionComplete, checkIns = checkIns
            KeepRunning.onEndSignal {
                await Quitting.endedBySignal(runs, sessionEnding: { Quitting.sessionEnding }) {
                    // No check-in follows the notice. The main thread may be busy, so nothing waits for it.
                    Task { @MainActor in checkIns.halt() }
                    return await Quitting.send(store: store, allowLoopbackHTTP: PartnerModel.loopbackForVMCheck,
                                               stop: runs.unreportedStop.map { (id: $0, complete: complete.value) })
                }
            }
        }
        siteBlocks.onPolicyChange = { [unowned self] in protection.reloadPolicy() }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseDown])
        }

        hosting = NSHostingView(rootView: Panel(
            protection: protection,
            siteBlocks: siteBlocks,
            visibility: panelVisibility,
            openBlockedSites: { [unowned self] in show("blocked-sites", BlockedSitesView.title, BlockedSitesView(model: siteBlocks, partners: partners), height: 680) },
            openPartners: { [unowned self] in showSettings(.partners) },
            openSettings: { [unowned self] in
                // A Mac whose partner service already recorded setup finished it before this version.
                // Leave Clearpath deleted the preferences, so nothing is written there again.
                if Uninstaller.stepsLeft == nil, partners.status?.setup.complete == true { SetupFlow.markFinished() }
                switch SettingsDestination(stepsLeft: Uninstaller.stepsLeft != nil,
                                           installed: SetupInstaller.runningFromApplications, setUp: SetupFlow.finished) {
                case .leaving: showUninstall()
                case .settings: showSettings(.general)
                case .setup: showSetup()
                }
            },
            quit: SetupInstaller.runningFromApplications ? nil : { NSApp.terminate(nil) }
        ))
        // The panel is a glass surface, the controls layer; its status rows sit on a solid group.
        // Native glass becomes frosted and more opaque under Reduce Transparency on its own.
        let background = NSGlassEffectView()
        background.style = .regular
        background.cornerRadius = 16
        background.contentView = hosting

        panel = MenuBarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: true)
        // Glass casts a shadow of its own that shows gray in the window's square corners, so it is cut to
        // the round shape. The window's shadow then follows that shape too.
        let shape = NSView()
        shape.wantsLayer = true
        shape.layer?.cornerRadius = background.cornerRadius
        shape.layer?.masksToBounds = true
        shape.addSubview(background)
        background.autoresizingMask = [.width, .height]
        panel.contentView = shape
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onClose = { [unowned self] in
            statusItem.button?.highlight(false)
            panelVisibility.isOpen = false
        }
        // The answer to blocking a site changes the panel's height.
        siteBlockChanges = siteBlocks.objectWillChange.sink { [weak self] in self?.refitPanel() }
        protection.onChange = { [weak self] in self?.protectionStateChanged() }
        protectionStateChanged()
        protection.start()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { _ in
            Quitting.sessionEndingSince.set(.now)
        }
        partners.onPaired = { [unowned self] in Task { await checkIns.checkIn() } }
        checkIns.start()
        Task { await siteBlocks.refreshRequests() }
        // Set by the copy that moved or updated Clearpath, whose setup this one goes on with.
        let continuing = UserDefaults.standard.bool(forKey: KeepRunning.continueSetupKey)
        if SetupInstaller.runningFromApplications { UserDefaults.standard.removeObject(forKey: KeepRunning.continueSetupKey) }
        if continuing || !SetupInstaller.runningFromApplications { showSetup() }
    }

    /// A quit the user chooses tells the partner service first (see `Quitting`). Quitting waits for
    /// one attempt of at most `QuitNotice.limit`, and a deadline answers in case anything holds it up.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitStarted else { return .terminateCancel }
        let quitReason = Quitting.quitReason
        if quitReason { Quitting.sessionEndingSince.set(.now) }
        guard Quitting.notifies(quitReason: quitReason, poweringOffSince: Quitting.sessionEndingSince.value,
                                now: .now, quietly: Quitting.quietly) else {
            endsForGood = true
            recordQuit = Quitting.quietly ? { $0.endAccountedFor() } : { $0.endWithSession() }
            return .terminateNow
        }
        quitStarted = true
        panel?.orderOut(nil)
        // No check-in follows the notice.
        checkIns.halt()
        let store = protection.store
        let stop = runs?.unreportedStop.map { (id: $0, complete: PartnerCheckIns.complete(protection.report)) }
        Task {
            let notice = await Quitting.send(store: store, allowLoopbackHTTP: PartnerModel.loopbackForVMCheck, stop: stop)
            // A notice that wasn't sent leaves this run in the record, so the next start reports it.
            if notice != .notSent { recordQuit = { $0.endAccountedFor() } }
            answerQuit()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in
            MainActor.assumeIsolated { self?.answerQuit() }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let runs { recordQuit?(runs) }
        // AppKit ends with exit code 0, which tells macOS not to open Clearpath again.
        if KeepRunning.startedByMacOS, !endsForGood { exit(KeepRunning.reopenExitCode) }
    }

    private func answerQuit() {
        guard !quitAnswered else { return }
        quitAnswered = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    /// Opens the setup assistant on the steps this run needs. `partnersOnly` shows Partners and Done.
    private func showSetup(partnersOnly: Bool = false) {
        let steps = SetupFlow.steps(
            installDone: SetupInstaller.runningFromApplications && KeepRunning.state == .on,
            browsersNeedAttention: SetupFlow.browsersNeedAttention(Browser.supported.map { protection.browsers[$0] }),
            finishedBefore: SetupFlow.finished, partnersOnly: partnersOnly)
        let flow = SetupFlow(steps: steps)
        show("setup", SetupAssistant.title, SetupAssistant(
            flow: flow, protection: protection, partners: partners, siteBlocks: siteBlocks,
            close: { [unowned self] in windows["setup"]?.close() })) { SetupDots.add(to: $0, flow) }
    }

    private func showSettings(_ tab: SettingsWindowController.Tab) {
        panel.orderOut(nil)
        // A closed window is rebuilt so its tabs load fresh, as the other windows do.
        if settings?.window.isVisible != true, settings?.window.isMiniaturized != true {
            settings = SettingsWindowController(
                protection: protection, partners: partners,
                openUninstall: { [unowned self] in showUninstall() },
                finishPartnerSetup: { [unowned self] in showSetup(partnersOnly: true) })
        }
        settings?.show(tab)
    }

    private func showUninstall() {
        show("uninstall", "Leave Clearpath", UninstallView(
            store: protection.store, allowLoopbackHTTP: PartnerModel.loopbackForVMCheck,
            stopCheckIns: { [unowned self] in await checkIns.stop() }))
    }

    @objc private func togglePanel() {
        if panel.isVisible { panel.orderOut(nil); return }
        // The last addition's answer doesn't wait in a panel opened again.
        siteBlocks.clearAddResult()
        guard positionPanel() else { return }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        statusItem.button?.highlight(true)
        panelVisibility.isOpen = true
        protection.refresh()
        Task { await siteBlocks.refreshRequests() }
    }

    private func protectionStateChanged() {
        protectionComplete.set(PartnerCheckIns.complete(protection.report))
        statusItem.button?.image = shieldImage(for: protection.report)
        statusItem.button?.setAccessibilityLabel("Clearpath. \(protection.report.headline).")
        refitPanel()
    }

    /// Fits the open panel to its content again, from the menu bar down, after what it shows changed.
    private func refitPanel() {
        // SwiftUI recomputes the height when a row appears or disappears.
        DispatchQueue.main.async { [weak self] in
            guard let self, panel.isVisible else { return }
            _ = positionPanel()
            panel.invalidateShadow()
        }
    }

    @discardableResult
    private func positionPanel() -> Bool {
        guard let button = statusItem.button, let barWindow = button.window,
              let screen = barWindow.screen ?? NSScreen.main else { return false }
        let icon = barWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let size = hosting.fittingSize
        panel.setFrame(NSRect(origin: panelOrigin(icon: icon, panel: size, screen: screen.visibleFrame), size: size),
                       display: panel.isVisible)
        return true
    }

    // Clicking anywhere outside the panel, including another app, takes focus from it.
    func windowDidResignKey(_ notification: Notification) {
        if panel.attachedSheet == nil { panel.orderOut(nil) }
    }

    /// `prepare` runs once on a window that was just made.
    private func show<Content: View>(_ id: String, _ title: String, _ view: Content, height: CGFloat = 480,
                                     prepare: (NSWindow) -> Void = { _ in }) {
        panel.orderOut(nil)
        // A closed window is rebuilt so its view loads fresh, as SwiftUI's Window scene did.
        let window: NSWindow
        if let open = windows[id], open.isVisible || open.isMiniaturized {
            window = open
            open.deminiaturize(nil)
        } else {
            window = SettingsWindow.make(title, view, height: height)
            prepare(window)
            windows[id] = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

@main
@MainActor
enum ClearpathMain {
    static func main() {
        let app = NSApplication.shared
        let controller = MenuBarController()
        app.delegate = controller
        app.mainMenu = shortcutMenu()
        // The app holds its delegate weakly, so keep the controller alive for the whole run.
        withExtendedLifetime(controller) { app.run() }
    }

    /// Never shown, since Clearpath has no menu bar of its own, but it gives the windows the
    /// standard shortcuts the SwiftUI app had: Cmd-W closes, editing keys work in fields. Cmd-Q and
    /// the panel's Quit Clearpath row are there only until Clearpath is in Applications.
    private static func shortcutMenu() -> NSMenu {
        func menu(_ title: String, _ items: [(String, Selector, String, NSEvent.ModifierFlags)]) -> NSMenuItem {
            let submenu = NSMenu(title: title)
            for (name, action, key, flags) in items {
                submenu.addItem(withTitle: name, action: action, keyEquivalent: key).keyEquivalentModifierMask = flags
            }
            let item = NSMenuItem()
            item.submenu = submenu
            return item
        }
        let main = NSMenu()
        main.addItem(menu("Clearpath", SetupInstaller.runningFromApplications ? [] : [
            ("Quit Clearpath", #selector(NSApplication.terminate(_:)), "q", .command),
        ]))
        main.addItem(menu("Edit", [
            ("Undo", Selector(("undo:")), "z", .command),
            ("Redo", Selector(("redo:")), "z", [.command, .shift]),
            ("Cut", #selector(NSText.cut(_:)), "x", .command),
            ("Copy", #selector(NSText.copy(_:)), "c", .command),
            ("Paste", #selector(NSText.paste(_:)), "v", .command),
            ("Select All", #selector(NSText.selectAll(_:)), "a", .command),
        ]))
        main.addItem(menu("Window", [("Close", #selector(NSWindow.performClose(_:)), "w", .command)]))
        return main
    }
}
