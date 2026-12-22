import ClearpathBrowser
import Foundation
import XCTest
@testable import Clearpath

final class KeepRunningTests: XCTestCase {
    func test_clearpath_comes_back_only_when_macos_started_it_and_still_keeps_it_running() {
        XCTAssertTrue(KeepRunning.comesBack(installed: true, startedByMacOS: true, state: .on))
        // Opened by hand, and no copy from macOS took over.
        XCTAssertFalse(KeepRunning.comesBack(installed: true, startedByMacOS: false, state: .on))
        // Turned off in Login Items.
        XCTAssertFalse(KeepRunning.comesBack(installed: true, startedByMacOS: true, state: .needsApproval))
        XCTAssertFalse(KeepRunning.comesBack(installed: true, startedByMacOS: true, state: .off))
        // Setup runs from Downloads first. It isn't installed, so it isn't expected to come back.
        XCTAssertTrue(KeepRunning.comesBack(installed: false, startedByMacOS: false, state: .off))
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

    @MainActor
    func test_a_build_outside_applications_never_registers_or_hands_over() async {
        // The tests don't run from /Applications, so this must change nothing on the Mac.
        XCTAssertFalse(SetupInstaller.runningFromApplications)
        let handedOver = await KeepRunning.turnOnAndHandOver()
        XCTAssertFalse(handedOver)
    }
}
