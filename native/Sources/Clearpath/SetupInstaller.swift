import AppKit
import Darwin
import Security
import ServiceManagement

/// Where Clearpath runs from. It belongs in Applications, where it opens at login.
enum SetupInstaller {
    static let destination = URL(fileURLWithPath: "/Applications/Clearpath.app", isDirectory: true)
    static let continuation = "--continue-setup"
    static let loginItem = SMAppService.mainApp

    enum Location: Equatable {
        case installHere, copyToApplications, reopenInstalledCopy, conflict, unverified
        /// Another build of Clearpath is in Applications, such as the one an update replaces.
        case olderCopy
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
        guard verifies(destination, hash: hash) else { return isClearpath(destination) ? .olderCopy : .conflict }
        return runningFromApplications ? .installHere : .reopenInstalledCopy
    }

    @MainActor
    static func reopenInApplications() async throws {
        guard location() == .reopenInstalledCopy else { throw CocoaError(.fileReadCorruptFile) }
        let installed = NSWorkspace.shared.runningApplications.first {
            $0.bundleURL?.standardizedFileURL.path == destination.path
        }
        if let installed {
            installed.activate()
        } else {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = [continuation]
            _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
        }
        // The copy in Applications carries on, so this isn't the user quitting Clearpath.
        Quitting.quietly = true
        NSApp.terminate(nil)
    }

    /// Registers Clearpath to open at login if it isn't yet. Returns false when macOS refused.
    @MainActor
    static func registerLoginItem() -> Bool {
        let service = loginItem
        guard service.status == .notRegistered || service.status == .notFound else { return true }
        do { try service.register(); return true } catch { return false }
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

    /// Whether an app bundle says it is Clearpath. Used only to choose what setup says about it:
    /// nothing is copied over it or opened.
    private static func isClearpath(_ url: URL) -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        return Bundle(url: url)?.bundleIdentifier == identifier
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
