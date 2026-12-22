import AppKit
import ClearpathBrowser
import ClearpathCore
import Darwin

/// Runs protection: the browser monitor, the block list it uses, removal requests and the weekly
/// community list. Everything here stays on this Mac; tab addresses never leave the monitor's scan.
@MainActor
final class ProtectionModel: ObservableObject {
    @Published private(set) var report = ProtectionReport(problems: Browser.supported.map { .checking($0) })
    @Published private(set) var browsers: [Browser: BrowserStatus] = [:]
    @Published private(set) var communityList: CommunityListStatus?
    @Published private(set) var listError: String?
    @Published private(set) var updatingList = false
    /// Runs after anything the menu bar shows changes.
    var onChange: (() -> Void)?

    let store: RuleStore?
    private let blockPage = Bundle.main.url(forResource: "blocked", withExtension: "html")
    private var monitor: BrowserMonitor?
    private var policyStamp: [Int]?
    private var blockListReadable = false
    /// The block list holds the community list, not just a record that it once loaded.
    private var communityRulesPresent = false
    private var loadingPolicy = false
    /// Until the first load finishes, the menu bar keeps saying it is checking.
    private var loadedOnce = false
    private var asked: Set<Browser> = []
    private var keptRunningKnown: (value: Bool, at: ContinuousClock.Instant)?

    init() {
        store = try? RuleStore(directory: RuleStore.userDirectory())
    }

    #if DEBUG
    /// A model that shows a fixed state and checks nothing, for the screenshots in `ScreenshotTests`.
    init(showing report: ProtectionReport, browsers: [Browser: BrowserStatus], communityList: CommunityListStatus?,
         listError: String? = nil) {
        store = nil
        self.report = report
        self.browsers = browsers
        self.communityList = communityList
        self.listError = listError
    }
    #endif

    func start() {
        if let blockPage {
            let monitor = BrowserMonitor(decision: TabDecision(policy: .empty, blockPage: blockPage))
            monitor.onStatus = { [weak self, weak monitor] browser, status in
                guard let self else { return }
                // Ask macOS once per run for a browser it hasn't asked about. The prompt shows while it runs.
                if status == .needsPermission, !asked.contains(browser) {
                    asked.insert(browser)
                    monitor?.requestPermission(browser)
                }
                refresh()
            }
            self.monitor = monitor
            monitor.start()
        }
        reloadPolicy()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        Task {
            while !Task.isCancelled {
                await applyDueRemovals()
                await updateCommunityList()
                try? await Task.sleep(for: .seconds(60 * 60))
            }
        }
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await applyDueRemovals()
            }
        }
    }

    func requestPermission(_ browser: Browser) {
        monitor?.requestPermission(browser)
    }

    /// Opens an installed browser, so macOS asks for permission while the user is setting up.
    /// Returns false when macOS can't find or open it.
    func open(_ browser: Browser) async -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleIdentifier) else {
            return false
        }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return true
        } catch {
            return false
        }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Recomputes what the menu bar shows, reloading the block list if its file changed.
    func refresh() {
        if stamp() != policyStamp { reloadPolicy() }
        guard loadedOnce else { return }
        var current: [Browser: BrowserStatus] = [:]
        for browser in Browser.supported {
            current[browser] = monitor?.status(of: browser) ?? .failing("Clearpath isn’t running its checks")
        }
        let next = ProtectionReport(browsers: Browser.supported.map { ($0, current[$0]!) },
                                    blockPageAvailable: blockPage != nil,
                                    blockListReadable: blockListReadable,
                                    communityListLoaded: communityList != nil && communityRulesPresent,
                                    uncheckedRunning: LaunchServices.uncheckedRunning(),
                                    keptRunning: keptRunning())
        guard next != report || current != browsers else { return }
        report = next
        browsers = current
        onChange?()
    }

    /// Whether Clearpath comes back when it is quit. Asking macOS takes a few milliseconds, so the
    /// answer is kept for 10 seconds.
    private func keptRunning() -> Bool {
        if let known = keptRunningKnown, known.at.duration(to: .now) < .seconds(10) { return known.value }
        let value = KeepRunning.comesBack(installed: SetupInstaller.runningFromApplications, setUp: SetupFlow.finished || store?.paired() != false,
                                          startedByMacOS: KeepRunning.startedByMacOS, state: KeepRunning.state)
        keptRunningKnown = (value, .now)
        return value
    }

    /// Loads the block list into the monitor. An unreadable list keeps the last good one in the
    /// monitor and reports that blocking may be out of date or off; the file is never replaced.
    func reloadPolicy() {
        guard let store else {
            blockListReadable = false
            loadedOnce = true
            return
        }
        guard !loadingPolicy else { return }
        loadingPolicy = true
        let stampBefore = stamp()
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                (Result { try store.policy() }, Result { try store.communityListStatus() })
            }.value
            loadingPolicy = false
            policyStamp = stampBefore
            switch result.0 {
            case .success(let policy):
                blockListReadable = true
                communityRulesPresent = policy.adult.count >= CommunityListSource.hagezi.minimumDomainCount
                monitor?.update(policy: policy)
                // A list that lost its community rules downloads them again now, not at the weekly date.
                if !communityRulesPresent { Task { await updateCommunityList() } }
            case .failure:
                blockListReadable = false
            }
            communityList = try? result.1.get()
            loadedOnce = true
            refresh()
        }
    }

    /// `asked` when the user chose **Try again**, which downloads a list refused earlier today again.
    func updateCommunityList(asked: Bool = false) async {
        guard let store, !updatingList else { return }
        updatingList = true
        let result = await Task.detached(priority: .utility) { Result { try store.refreshCommunityList(asked: asked) } }.value
        updatingList = false
        switch result {
        case .success(let changed):
            listError = nil
            if changed { reloadPolicy() }
        case .failure(let error):
            listError = (error as? ClearpathError)?.description ?? "Clearpath couldn’t update the community list."
        }
        communityList = try? store.communityListStatus()
        refresh()
    }

    /// Applies requests made before pairing whose seven days have passed on this Mac, and asks the
    /// partner service about the ones it decides. Only open partner requests reach the network.
    private func applyDueRemovals() async {
        guard let store else { return }
        let allowLoopbackHTTP = PartnerModel.loopbackForVMCheck
        let changed = await Task.detached(priority: .utility) {
            let local = (try? store.applyDueRemovals(now: Date())) == true
            let partner = await store.reconcilePartnerRemovals(allowLoopbackHTTP: allowLoopbackHTTP)
            return local || partner
        }.value
        if changed { reloadPolicy() }
    }

    /// The block list file's identity, size and change time, to notice edits made outside the app.
    private func stamp() -> [Int]? {
        guard let path = store?.policyFile.path else { return nil }
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return [Int(info.st_dev), Int(info.st_ino), Int(info.st_size),
                Int(info.st_mtimespec.tv_sec), Int(info.st_mtimespec.tv_nsec)]
    }
}
