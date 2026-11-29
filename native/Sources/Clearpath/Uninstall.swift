import AppKit
import ClearpathCore
import ServiceManagement
import SwiftUI

struct UninstallView: View {
    let store: RuleStore?
    @State private var confirmation = UninstallConfirmation()
    @State private var running = false
    @State private var feedback: String?
    private let clock = ContinuousClock()

    var body: some View {
        Form {
            Section("Uninstall now") {
                Text("Clearpath will stop opening at login, delete your block list and removal requests, reset its Automation permissions and move the app to the Trash.")
                Text("Type this sentence to start the 60-second countdown.")
                Text(confirmation.sentence).fontWeight(.semibold)
                TextField("Confirmation sentence", text: Binding(
                    get: { confirmation.text },
                    set: { confirmation.update($0, at: clock.now) }
                ))
                .disabled(running)

                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let now = clock.now
                    if let seconds = confirmation.secondsRemaining(at: now), seconds > 0 {
                        Text("\(seconds) seconds remaining").monospacedDigit().foregroundStyle(.secondary)
                    }
                    if running {
                        ProgressView("Uninstalling Clearpath…")
                    } else {
                        Button("Uninstall now", role: .destructive, action: uninstall)
                            .disabled(!confirmation.allowsAuthorization(at: now))
                    }
                }
            }
            if let feedback {
                Section { Text(feedback).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
    }

    private func uninstall() {
        guard !running, confirmation.allowsAuthorization(at: clock.now) else { return }
        running = true
        feedback = nil
        Task {
            let problem = await Task.detached(priority: .userInitiated) { [store] in Uninstaller.run(store: store) }.value
            running = false
            if let problem {
                feedback = problem
                return
            }
            let alert = NSAlert()
            alert.messageText = "Clearpath was uninstalled"
            alert.informativeText = "The app is in the Trash. Nothing else of Clearpath is left on this Mac."
            alert.addButton(withTitle: "Done")
            alert.runModal()
            NSApp.terminate(nil)
        }
    }
}

/// Removes Clearpath for the signed-in user. Nothing here needs an administrator.
enum Uninstaller {
    /// Returns a sentence for the user when a step failed; later steps don't run.
    /// `store` is closed before its folder is deleted, so the app's timers can't recreate it.
    static func run(store: RuleStore?) -> String? {
        guard SetupInstaller.runningFromApplications, let bundleID = Bundle.main.bundleIdentifier else {
            return "Open Clearpath from Applications to uninstall it."
        }
        // The app goes first: if it can't move, nothing else is removed and protection stays as it was.
        do {
            try FileManager.default.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
        } catch {
            return "Clearpath couldn’t move itself to the Trash. Nothing was removed. Try again."
        }
        let item = SetupInstaller.loginItem
        if item.status == .enabled || item.status == .requiresApproval {
            try? item.unregister()
        }
        var problems: [String] = []
        if item.status == .enabled { problems.append("Remove Clearpath in System Settings → General → Login Items.") }
        store?.close()
        if let directory = try? RuleStore.userDirectory(), FileManager.default.fileExists(atPath: directory.path) {
            do { try FileManager.default.removeItem(at: directory) } catch {
                problems.append("Delete the folder \(directory.path).")
            }
        }
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        if !resetAutomation(bundleID) {
            problems.append("Turn off Clearpath in System Settings → Privacy & Security → Automation.")
        }
        guard problems.isEmpty else {
            return "Clearpath is in the Trash, but some steps need you: " + problems.joined(separator: " ")
        }
        return nil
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
