import Foundation
import XCTest
@testable import ClearpathCore

/// Which ends of a run count as a stop to report, with a record in a temporary folder.
final class RunRecordTests: XCTestCase {
    private var folder: URL!
    private var store: RuleStore!
    /// The process numbers that count as running.
    private var running: Set<Int32> = []
    private var session: String? = "boot/1"

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { [folder] in try? FileManager.default.removeItem(at: folder!) }
        store = RuleStore(directory: folder)
        running = []
        session = "boot/1"
    }

    /// Clearpath starting as process `pid`, as another process with its own store would.
    private func start(_ pid: Int32) -> RunTracker {
        running.insert(pid)
        let running = running
        return RunTracker(store: RuleStore(directory: folder), pid: pid, session: session) { running.contains($0.pid) }
    }

    private func record() throws -> RunRecord { try XCTUnwrap(store.runRecord()) }

    func test_the_first_run_after_installing_is_not_a_stop() throws {
        XCTAssertNil(start(1).unreportedStop)
        XCTAssertEqual(try record().runs.map(\.pid), [1])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: store.runsFile.path)[.posixPermissions] as? Int, 0o600)
    }

    func test_an_end_that_was_accounted_for_is_not_a_stop() throws {
        start(1).endAccountedFor()
        XCTAssertEqual(try record(), RunRecord())
        running = []
        XCTAssertNil(start(2).unreportedStop)
    }

    func test_a_run_that_is_gone_but_still_in_the_record_is_a_stop_until_the_service_has_it() throws {
        _ = start(1)
        running = []
        let second = start(2)
        let stop = try XCTUnwrap(second.unreportedStop)
        // An ordinary end before the service had it keeps it, with the same id.
        second.endAccountedFor()
        running = []
        let third = start(3)
        XCTAssertEqual(third.unreportedStop, stop)
        third.confirm(UUID())
        XCTAssertEqual(third.unreportedStop, stop, "Only the stop the service has is settled.")
        third.confirm(stop)
        XCTAssertNil(third.unreportedStop)
        third.endAccountedFor()
        running = []
        XCTAssertNil(start(4).unreportedStop)
    }

    func test_a_second_stop_is_reported_after_the_first() throws {
        _ = start(1)
        running = []
        let second = start(2)
        let first = try XCTUnwrap(second.unreportedStop)
        second.confirm(first)
        running = []
        let next = try XCTUnwrap(start(3).unreportedStop)
        XCTAssertNotEqual(next, first)
    }

    func test_a_logout_is_excused_only_once_that_login_session_is_over() throws {
        start(1).endWithSession()
        running = []
        session = "boot/2"
        XCTAssertNil(start(2).unreportedStop, "logged in again")
        XCTAssertEqual(try record().runs.map(\.pid), [2])

        // The logout was cancelled, so Clearpath ended in a session that went on.
        let second = start(3)
        second.endWithSession()
        running = [2]
        XCTAssertNotNil(start(4).unreportedStop)
    }

    func test_only_the_copy_macos_keeps_running_is_taken_for_it() throws {
        let alive: (RunRecord.Run) -> Bool = { [unowned self] in running.contains($0.pid) }
        _ = start(1)
        XCTAssertFalse(try record().keptCopyRuns(besides: 9, isRunning: alive), "opened by hand")
        running.insert(2)
        let kept = RunTracker(store: RuleStore(directory: folder), pid: 2, session: session, kept: true, isRunning: alive)
        XCTAssertTrue(try record().keptCopyRuns(besides: 9, isRunning: alive))
        XCTAssertFalse(try record().keptCopyRuns(besides: 2, isRunning: alive), "itself")
        running.remove(2)
        XCTAssertFalse(try record().keptCopyRuns(besides: 9, isRunning: alive), "ended")
        running.insert(2)
        kept.endAccountedFor()
        XCTAssertFalse(try record().keptCopyRuns(besides: 9, isRunning: alive))
        // This process, as the app records itself.
        XCTAssertFalse(store.keptCopyRuns())
    }

    func test_an_end_the_partners_were_not_told_of_is_a_stop_in_a_later_session_too() throws {
        let first = start(1)
        first.endWithSession()
        first.endUnaccountedFor()
        running = []
        session = "boot/2"
        XCTAssertNotNil(start(2).unreportedStop)
    }

    func test_a_session_macos_does_not_name_excuses_nothing() throws {
        session = nil
        start(1).endWithSession()
        running = []
        XCTAssertNotNil(start(2).unreportedStop)
        XCTAssertNotNil(RunRecord.currentSession())
        XCTAssertEqual(RunRecord.currentSession(), RunRecord.currentSession())
    }

    func test_a_record_that_can_be_neither_saved_nor_deleted_is_never_believed() throws {
        let immutable: (Bool) -> Void = { [store] in _ = chflags(store!.runsFile.path, $0 ? UInt32(UF_IMMUTABLE) : 0) }
        addTeardownBlock { [folder] in chmod(folder!.path, 0o700); immutable(false) }
        // Locked while it holds no run, as after an ordinary quit, then while it holds one that ended.
        for endsFirst in [true, false] {
            let first = start(1)
            if endsFirst { first.endAccountedFor() }
            running = []
            for lock in [{ immutable(true) }, { [folder] in _ = chmod(folder!.path, 0o500) }] {
                lock()
                let stops = ([2, 3, 4] as [Int32]).compactMap { pid -> UUID? in
                    let stop = start(pid).unreportedStop
                    running = []
                    return stop
                }
                XCTAssertEqual(Set(stops).count, 3, "a stop of its own at every start")
                immutable(false)
                chmod(folder.path, 0o700)
            }
        }
    }

    func test_a_copy_that_is_still_running_is_not_a_stop() throws {
        // The copy outside Applications opens the installed one, then quits for its own reasons.
        let outside = start(1)
        let installed = start(2)
        XCTAssertNil(installed.unreportedStop)
        XCTAssertEqual(try record().runs.map(\.pid), [1, 2])
        outside.endAccountedFor()
        XCTAssertEqual(try record().runs.map(\.pid), [2])
        // Force quitting the installed copy later is still noticed.
        running = []
        XCTAssertNotNil(start(3).unreportedStop)
    }

    func test_a_missing_record_counts_as_a_stop_once_clearpath_has_been_used() throws {
        _ = try store.policy()
        XCTAssertNotNil(start(1).unreportedStop, "a block list")
        try FileManager.default.removeItem(at: folder)
        try store.savePartnerPairing(try PartnerPairing(code: "https://partners.example.test#" + String(repeating: "k", count: 43)))
        XCTAssertNotNil(start(2).unreportedStop, "a pairing")
    }

    func test_an_unreadable_record_counts_as_a_stop_and_is_replaced() throws {
        let elsewhere = folder.appendingPathComponent("elsewhere")
        for damage in ["not JSON", "{}", #"{"runs":[{"pid":1}]}"#, "link"] {
            start(1).endAccountedFor()
            if damage == "link" {
                try FileManager.default.removeItem(at: store.runsFile)
                try Data(#"{"runs":[]}"#.utf8).write(to: elsewhere)
                try FileManager.default.createSymbolicLink(at: store.runsFile, withDestinationURL: elsewhere)
            } else {
                try Data(damage.utf8).write(to: store.runsFile)
            }
            running = []
            let stop = start(2).unreportedStop
            XCTAssertNotNil(stop, damage)
            // The link itself is removed, never written through, so the start after it reports again.
            if damage == "link" {
                XCTAssertFalse(store.exists(store.runsFile))
                XCTAssertEqual(try String(contentsOf: elsewhere, encoding: .utf8), #"{"runs":[]}"#)
            } else {
                XCTAssertEqual(try record().unreportedStop, stop, damage)
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func test_a_folder_that_cannot_be_used_counts_as_a_stop() throws {
        try Data().write(to: folder)
        XCTAssertNotNil(start(1).unreportedStop)
    }

    func test_after_leaving_nothing_recreates_the_folder() throws {
        let tracker = RunTracker(store: store, pid: 1, session: nil) { _ in true }
        store.close()
        try FileManager.default.removeItem(at: folder)
        tracker.endAccountedFor()
        tracker.confirm(UUID())
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNil(start(2).unreportedStop, "Installing again is a first run.")
    }

    func test_a_killed_process_is_told_from_a_running_one_and_from_a_later_one_with_its_number() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let started = try XCTUnwrap(RunRecord.startTime(of: process.processIdentifier))
        let run = RunRecord.Run(id: UUID(), pid: process.processIdentifier, started: started)
        XCTAssertTrue(RunRecord.isRunning(run))
        XCTAssertFalse(RunRecord.isRunning(RunRecord.Run(id: UUID(), pid: run.pid, started: started - 1)))
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        XCTAssertFalse(RunRecord.isRunning(run))
        // This process records itself, so another copy starting now finds it running.
        XCTAssertNil(RunTracker(store: store).unreportedStop)
        XCTAssertNil(RunTracker(store: RuleStore(directory: folder)).unreportedStop)
    }
}
