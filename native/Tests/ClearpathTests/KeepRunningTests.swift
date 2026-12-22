import ClearpathBrowser
import Foundation
import XCTest
@testable import Clearpath

final class KeepRunningTests: XCTestCase {
    func test_clearpath_comes_back_only_when_macos_started_it_and_still_keeps_it_running() {
        for setUp in [true, false] {
            XCTAssertTrue(KeepRunning.comesBack(installed: true, setUp: setUp, startedByMacOS: true, state: .on))
            // Opened by hand, and no copy from macOS took over.
            XCTAssertFalse(KeepRunning.comesBack(installed: true, setUp: setUp, startedByMacOS: false, state: .on))
            // Turned off in Login Items.
            XCTAssertFalse(KeepRunning.comesBack(installed: true, setUp: setUp, startedByMacOS: true, state: .needsApproval))
            XCTAssertFalse(KeepRunning.comesBack(installed: true, setUp: setUp, startedByMacOS: true, state: .off))
        }
        // Setup runs from Downloads first. It isn't installed yet, so it isn't expected to come back.
        XCTAssertTrue(KeepRunning.comesBack(installed: false, setUp: false, startedByMacOS: false, state: .off))
        // Taken out of Applications after setup, it doesn't come back.
        XCTAssertFalse(KeepRunning.comesBack(installed: false, setUp: true, startedByMacOS: false, state: .on))
    }

    /// Hands over with macOS's copy appearing at these looks, and reports what happened.
    @MainActor
    private func handOver(on: Bool, again: Bool = false, looks: [Bool], refused: Bool = false) async -> (taken: Bool, looked: Int, registered: Int) {
        var looked = 0, registered = 0
        let taken = await KeepRunning.handOver(on: on, again: again, takenOver: {
            looked += 1
            return looks[looked - 1]
        }, register: { _ in
            registered += 1
            return !refused
        })
        return (taken, looked, registered)
    }

    @MainActor
    func test_a_copy_hands_over_only_to_the_one_macos_started_and_registers_at_most_once() async {
        var result = await handOver(on: true, looks: [true])
        XCTAssertTrue(result == (true, 1, 0), "macOS's copy already runs.")
        result = await handOver(on: false, looks: [true])
        XCTAssertTrue(result == (true, 1, 1), "first install")
        result = await handOver(on: true, looks: [false, true])
        XCTAssertTrue(result == (true, 2, 1), "registered, but nothing started")
        result = await handOver(on: true, again: true, looks: [true])
        XCTAssertTrue(result == (true, 1, 1), "macOS had started another copy")
        // macOS keeps starting another copy: this one gives up after one try and runs itself.
        result = await handOver(on: true, again: true, looks: [false])
        XCTAssertTrue(result == (false, 1, 1))
        result = await handOver(on: true, looks: [false, false])
        XCTAssertTrue(result == (false, 2, 1))
        result = await handOver(on: false, looks: [], refused: true)
        XCTAssertTrue(result == (false, 0, 1), "refused by macOS")
    }

    func test_declining_an_update_quits_only_when_the_installed_copy_carries_on() {
        var quits = 0
        SetupInstaller.declineUpdate(installedRuns: true) { quits += 1 }
        XCTAssertEqual(quits, 1)
        // Turned off in Login Items: this copy may be the only one left, and a quiet quit tells nobody.
        SetupInstaller.declineUpdate(installedRuns: false) { quits += 1 }
        XCTAssertEqual(quits, 1)
    }

    @MainActor
    func test_a_copy_macos_started_elsewhere_opens_the_installed_one_only_if_none_runs() {
        XCTAssertEqual(KeepRunning.WrongCopy(installedIsClearpath: true, installedRuns: false), .openInstalled)
        XCTAssertEqual(KeepRunning.WrongCopy(installedIsClearpath: true, installedRuns: true), .leaveInstalledRunning)
        // Something else is called Clearpath in Applications, or nothing is.
        XCTAssertEqual(KeepRunning.WrongCopy(installedIsClearpath: false, installedRuns: false), .unregister)
    }

    func test_the_agent_opens_this_app_again_after_every_end_except_a_logout() throws {
        let file = PartnerServiceProcess.root.appendingPathComponent("app/\(KeepRunning.label).plist")
        let agent = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? NSDictionary)
        XCTAssertEqual(agent, [
            "Label": KeepRunning.label,
            "AssociatedBundleIdentifiers": "io.clearpath.Clearpath",
            "BundleProgram": "Contents/MacOS/Clearpath",
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "KeepAlive": ["SuccessfulExit": false],
            "StartInterval": 120,
            "ThrottleInterval": 5,
            "ExitTimeOut": 600,
        ] as NSDictionary)
        XCTAssertNotEqual(KeepRunning.reopenExitCode, 0, "macOS takes 0 to mean a logout.")
    }

    func test_a_process_is_placed_by_its_file_wherever_that_was_moved_until_it_ends() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let installed = folder.appendingPathComponent("installed"), trashed = folder.appendingPathComponent("trashed")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: installed)
        let process = Process()
        process.executableURL = installed
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate() }
        XCTAssertEqual(SetupInstaller.executable(of: process.processIdentifier)?.hasSuffix("/installed"), true)
        // As an update does: the old app goes to the Trash while it still runs.
        try FileManager.default.moveItem(at: installed, to: trashed)
        XCTAssertEqual(SetupInstaller.executable(of: process.processIdentifier)?.hasSuffix("/trashed"), true)
        process.terminate()
        process.waitUntilExit()
        XCTAssertNil(SetupInstaller.executable(of: process.processIdentifier))
    }

    @MainActor
    func test_a_build_outside_applications_never_registers_or_hands_over() async {
        // The tests don't run from /Applications, so this must change nothing on the Mac.
        XCTAssertFalse(SetupInstaller.otherInstances().contains(getpid()))
        XCTAssertFalse(SetupInstaller.runningFromApplications)
        let handedOver = await KeepRunning.turnOnAndHandOver()
        XCTAssertFalse(handedOver)
    }
}
