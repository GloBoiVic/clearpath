import AppKit
import ClearpathCore
import Darwin
import Security

/// Where Clearpath runs from. It belongs in Applications, where macOS keeps it running.
enum SetupInstaller {
    static let destination = URL(fileURLWithPath: "/Applications/Clearpath.app", isDirectory: true)

    enum Location: Equatable {
        case installHere, copyToApplications, reopenInstalledCopy, conflict, unverified
        /// Another build of Clearpath is in Applications: an older one this copy can update, or a newer one.
        case otherBuild(installed: String, newer: Bool)
    }

    static var runningFromApplications: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path == destination.path
    }

    static func location() -> Location {
        guard let hash = runningCodeHash, verifies(Bundle.main.bundleURL, hash: hash) else { return .unverified }
        var info = stat()
        if lstat(destination.path, &info) == -1 {
            return errno == ENOENT && !runningFromApplications ? .copyToApplications : .unverified
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { return .conflict }
        guard verifies(destination, hash: hash) else {
            guard let installed = clearpath(destination) else { return .conflict }
            return .otherBuild(installed: installed.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
                               newer: buildNumber(installed) > buildNumber(.main))
        }
        return runningFromApplications ? .installHere : .reopenInstalledCopy
    }

    @MainActor
    static func reopenInApplications(updated: Bool = false) async throws {
        guard location() == .reopenInstalledCopy else { throw CocoaError(.fileReadCorruptFile) }
        // After an update macOS starts the new build by itself, so give it a moment.
        for _ in 0..<12 where updated && otherInstances().isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
        }
        if let installed = otherInstances().first {
            NSRunningApplication(processIdentifier: installed)?.activate()
        } else {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            // An update set it before the old copy ended, and macOS's copy may have used it already.
            if !updated { UserDefaults.standard.set(true, forKey: KeepRunning.continueSetupKey) }
            _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
        }
        // The copy in Applications carries on, so this isn't the user quitting Clearpath.
        Quitting.quietly = true
        NSApp.terminate(nil)
    }

    /// After **Not now**, this copy quits only when the installed one runs and carries on. Otherwise it
    /// may be the only Clearpath left, so it keeps running, and quitting it later tells the partners.
    static func declineUpdate(installedRuns: Bool, quitQuietly: () -> Void) {
        if installedRuns { quitQuietly() }
    }

    /// This user's processes running from Clearpath in Applications, other than this one. They come from
    /// the kernel: right after an update, `NSRunningApplication` can miss a copy that just started or
    /// give it the place of another copy.
    static func otherInstances() -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(0, count)).filter {
            // Only this user's processes have a start time here.
            $0 != getpid() && RuleStore.processStart(of: $0) != nil
                && executable(of: $0)?.hasPrefix(destination.path + "/") == true
        }
    }

    static var installedIsClearpath: Bool { clearpath(destination) != nil }

    /// The file a running process was started from, wherever it is now. Nil when it has ended.
    static func executable(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? String(cString: path) : nil
    }

    /// Replaces the Clearpath in Applications with this one and lets the running one end, then opens
    /// this build there. The old app goes to the Trash. Nothing in Clearpath's folder is touched.
    /// Returns a sentence for the user when it couldn't, which says where the old app is.
    @MainActor
    static func update() async -> String? {
        // With their start times, so a later process with the same number is never asked to end.
        let old = otherInstances().map { (pid: $0, started: RuleStore.processStart(of: $0)) }
        if let problem = await Task.detached(priority: .userInitiated, operation: replaceInstalledCopy).value {
            return problem
        }
        UserDefaults.standard.set(true, forKey: KeepRunning.continueSetupKey)
        // The old one tells the partner service it was quit, which takes a few seconds at most.
        let running = { old.filter { $0.started != nil && RuleStore.processStart(of: $0.pid) == $0.started } }
        running().forEach { NSRunningApplication(processIdentifier: $0.pid)?.terminate() }
        for _ in 0..<40 where !running().isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
        }
        running().forEach { kill($0.pid, SIGKILL) }
        do { try await reopenInApplications(updated: true) } catch {
            return "Clearpath was updated but couldn’t open. Open it from Applications."
        }
        return nil
    }

    /// Puts a checked copy beside the installed one before swapping them, so a failure leaves a
    /// working Clearpath in Applications.
    private static func replaceInstalledCopy() -> String? {
        guard case .otherBuild = location(), let hash = runningCodeHash else {
            return "Clearpath couldn’t verify this app or the one in Applications. Nothing was changed."
        }
        let files = FileManager.default
        let staged = destination.deletingLastPathComponent()
            .appendingPathComponent(".Clearpath-\(UUID().uuidString).app", isDirectory: true)
        defer { try? files.removeItem(at: staged) }
        do { try files.copyItem(at: Bundle.main.bundleURL, to: staged) } catch {
            return "Clearpath couldn’t copy itself to Applications. Nothing was changed."
        }
        guard verifies(staged, hash: hash) else {
            return "The copy in Applications didn’t match this app. Nothing was changed."
        }
        var trashed: NSURL?
        do { try files.trashItem(at: destination, resultingItemURL: &trashed) } catch {
            return "Clearpath couldn’t move the old version to the Trash. Nothing was changed."
        }
        do { try files.moveItem(at: staged, to: destination) } catch {
            if let trashed, (try? files.moveItem(at: trashed as URL, to: destination)) != nil {
                return "Clearpath couldn’t replace the version in Applications. Nothing was changed."
            }
            return "Clearpath couldn’t put the new version in Applications, and the old one is in the Trash. Try again."
        }
        return location() == .reopenInstalledCopy ? nil
            : "The copy in Applications didn’t match this app. Move it to the Trash and try again."
    }

    /// Copies this app into Applications as the signed-in user, then checks the copy is this exact build.
    /// Returns a sentence for the user when it couldn't.
    static func copyToApplications() -> String? {
        guard location() == .copyToApplications else {
            return "Clearpath couldn’t verify this app or its location. Nothing was copied."
        }
        do {
            try FileManager.default.copyItem(at: Bundle.main.bundleURL, to: destination)
        } catch {
            return "Clearpath couldn’t copy itself to Applications. Drag Clearpath into Applications in Finder, then open it there."
        }
        guard location() == .reopenInstalledCopy else {
            return "The copy in Applications didn’t match this app. Move it to the Trash and try again."
        }
        return nil
    }

    /// An app bundle that says it is Clearpath. Used only to choose what setup offers: an update
    /// moves it to the Trash, and it is never opened.
    private static func clearpath(_ url: URL) -> Bundle? {
        guard let identifier = Bundle.main.bundleIdentifier, let bundle = Bundle(url: url),
              bundle.bundleIdentifier == identifier else { return nil }
        return bundle
    }

    /// The commit count from `scripts/build-version.sh`. Zero when a build couldn't be counted.
    private static func buildNumber(_ bundle: Bundle) -> Int {
        (bundle.infoDictionary?["CFBundleVersion"] as? String).flatMap(Int.init) ?? 0
    }

    private static var runningCodeHash: String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              hash.count == 20 else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private static func verifies(_ url: URL, hash: String) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess
            && SecRequirementCreateWithString("cdhash H\"\(hash)\"" as CFString, [], &requirement) == errSecSuccess
            && code.map { SecStaticCodeCheckValidity($0, flags, requirement) == errSecSuccess } == true
    }
}
