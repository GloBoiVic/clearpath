import AppKit
import ClearpathCore
import SwiftUI

struct UninstallView: View {
    let store: RuleStore?
    /// For tests and the VM-check build only, as in `PartnerModel`.
    let allowLoopbackHTTP: Bool
    let stopCheckIns: @MainActor () async -> Void
    @State private var confirmation = UninstallConfirmation()
    @State private var running = false
    @State private var feedback = Uninstaller.stepsLeft
    /// The app is in the Trash but some steps are left, so all this copy can still do is quit.
    @State private var onlyQuit = Uninstaller.stepsLeft != nil
    /// A pairing exists, or can't be ruled out, so the partner service will be told.
    @State private var paired = false
    private let clock = ContinuousClock()

    var body: some View {
        Form {
            Section("Leave Clearpath") {
                Text("Clearpath will stop opening by itself, delete your block list and removal requests, reset its Automation permissions and move the app to the Trash.")
                if paired {
                    Text(Uninstaller.pairedLine)
                }
                Text("Type this sentence to start the 60-second countdown.")
                Text(confirmation.sentence).fontWeight(.semibold)
                TextField("Confirmation sentence", text: Binding(
                    get: { confirmation.text },
                    set: { confirmation.update($0, at: clock.now) }
                ))
                .disabled(running)

                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let now = clock.now
                    if running {
                        ProgressView("Uninstalling Clearpath…")
                    } else {
                        Button(role: .destructive, action: uninstall) {
                            Text(confirmation.buttonTitle(at: now)).monospacedDigit()
                        }
                        .disabled(onlyQuit || !confirmation.allowsAuthorization(at: now))
                    }
                }
            }
            if let feedback {
                Section {
                    Text(feedback).textSelection(.enabled)
                    if onlyQuit { Button("Quit Clearpath", action: quit) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .task {
            // Without a store the pairing can't be read, which counts as paired, as in `run`.
            guard let store else {
                paired = true
                return
            }
            let allowLoopbackHTTP = allowLoopbackHTTP
            paired = await Task.detached(priority: .userInitiated) {
                Uninstaller.paired(Result { try store.partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP) })
            }.value
        }
    }

    private func uninstall() {
        guard !running, !onlyQuit, confirmation.allowsAuthorization(at: clock.now) else { return }
        running = true
        feedback = nil
        Task {
            let (problem, notice) = await Task.detached(priority: .userInitiated) { [store, allowLoopbackHTTP, stopCheckIns] in
                await Uninstaller.run(store: store, allowLoopbackHTTP: allowLoopbackHTTP, stopCheckIns: stopCheckIns)
            }.value
            let partners = notice.flatMap(Uninstaller.partnerLine)
            // Before the last message too: macOS ends this copy if that stays open for long.
            if notice != nil { await Uninstaller.removePreferencesFile() }
            running = false
            if let problem {
                feedback = [problem, partners].compactMap { $0 }.joined(separator: " ")
                onlyQuit = notice != nil
                if onlyQuit {
                    Uninstaller.stepsLeft = feedback
                    KeepRunning.stopIgnoringEndSignal()
                }
                return
            }
            let alert = NSAlert()
            alert.messageText = "Clearpath was uninstalled"
            alert.informativeText = ["The app is in the Trash. Nothing else of Clearpath is left on this Mac.", partners]
                .compactMap { $0 }.joined(separator: " ")
            alert.addButton(withTitle: "Done")
            alert.runModal()
            quit()
        }
    }

    private func quit() {
        Task {
            await Uninstaller.removePreferencesFile()
            // The service already has the uninstall notice.
            Quitting.quietly = true
            NSApp.terminate(nil)
        }
    }
}

/// Removes Clearpath for the signed-in user. Nothing here needs an administrator.
enum Uninstaller {
    /// What the user still has to do after the app went to the Trash, for a window opened again.
    @MainActor static var stepsLeft: String?

    static let pairedLine = "Clearpath will also tell your partner service. It emails any partners you have that Clearpath was removed, and closes open requests."

    /// Whether Leave Clearpath will tell a partner service. A pairing that can't be read counts as paired.
    static func paired(_ pairing: Result<PartnerPairing?, Error>) -> Bool {
        if case .success(nil) = pairing { return false }
        return true
    }

    /// What the user is told about their partners once Clearpath is in the Trash.
    static func partnerLine(_ notice: UninstallNotice) -> String? {
        switch notice {
        case .notPaired: nil
        case .sent: "Your partner service was told and will email any partners you have."
        case .notSent: "Clearpath couldn’t tell your partner service. If you have partners, they’ll hear after 24 hours without a check-in."
        }
    }

    /// Returns a sentence for the user when a step failed, and what the partner service was told
    /// once the app is in the Trash. A failed step stops the later ones, except that the uninstall
    /// notice never stops the cleanup.
    /// `store` is closed before its folder is deleted, so the app's timers can't recreate it.
    static func run(store: RuleStore?, allowLoopbackHTTP: Bool,
                    stopCheckIns: @MainActor () async -> Void) async -> (problem: String?, notice: UninstallNotice?) {
        guard SetupInstaller.runningFromApplications, let bundleID = Bundle.main.bundleIdentifier else {
            return ("Open Clearpath from Applications to uninstall it.", nil)
        }
        // Read before anything changes, since the cleanup deletes pairing.json.
        let pairing = Result<PartnerPairing?, Error> {
            guard let store else { throw ClearpathError.failed("Clearpath can’t find its folder.") }
            return try store.partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP)
        }
        // The app goes first: if it can't move, nothing else is removed, protection stays as it
        // was and the partners aren't told.
        do {
            try FileManager.default.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
        } catch {
            return ("Clearpath couldn’t move itself to the Trash. Nothing was removed. Try again.", nil)
        }
        // No check-in or other partner request may follow the notice.
        await stopCheckIns()
        store?.close()
        let notice = await UninstallNotice.send(pairing)
        return (removeTheRest(bundleID), notice)
    }

    /// Everything after the app: the folder, preferences, Automation permissions and what keeps Clearpath running.
    private static func removeTheRest(_ bundleID: String) -> String? {
        var problems: [String] = []
        if let directory = try? RuleStore.userDirectory(), FileManager.default.fileExists(atPath: directory.path) {
            do { try FileManager.default.removeItem(at: directory) } catch {
                problems.append("Delete the folder \(directory.path).")
            }
        }
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        if !resetAutomation(bundleID) {
            problems.append("Turn off Clearpath in System Settings → Privacy & Security → Automation.")
        }
        // Last, because macOS then ends this process: at once if it didn't ignore the request, or
        // after the agent's exit time.
        if !KeepRunning.turnOff() { problems.append("Turn off Clearpath in \(KeepRunning.settingsPath).") }
        guard problems.isEmpty else {
            return "Clearpath is in the Trash, but some steps need you: " + problems.joined(separator: " ")
        }
        return nil
    }

    /// macOS writes the emptied preferences back as an empty file, a moment after they are removed.
    /// This deletes that file until it stays gone for a second.
    @MainActor
    static func removePreferencesFile() async {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let file = library.appendingPathComponent("Preferences/\(bundleID).plist")
        var gone = 0
        for _ in 0..<20 where gone < 4 {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
            CFPreferencesAppSynchronize(bundleID as CFString)
            gone = FileManager.default.fileExists(atPath: file.path) ? 0 : gone + 1
            try? FileManager.default.removeItem(at: file)
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private static func resetAutomation(_ bundleID: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "AppleEvents", bundleID]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
