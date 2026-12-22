import Darwin
import Foundation

/// The runs of Clearpath that haven't ended in a way the partners hear about, or needn't, kept in
/// `runs.json`. Each run adds itself when it starts and takes itself out when it ends accounted for.
/// One that is still there but no longer running was force quit, crashed, lost power or couldn't
/// tell the partner service.
struct RunRecord: Codable, Equatable {
    /// One process. The start time tells it from a later process with the same number, across restarts too.
    struct Run: Codable, Equatable {
        let id: UUID
        let pid: Int32
        /// Microseconds since 1970, as the kernel recorded it.
        let started: UInt64
    }

    var runs: [Run] = []
    /// The latest run that ended unaccounted for, until the partner service has it.
    var unreportedStop: UUID?

    /// Adds `run`, and turns runs that ended unaccounted for into the stop to report. One report
    /// covers several, since the partner service measures from the last check-in.
    mutating func begin(_ run: Run, isRunning: (Run) -> Bool) {
        if let ended = runs.last(where: { !isRunning($0) }) { unreportedStop = ended.id }
        runs = runs.filter(isRunning) + [run]
    }

    /// When the kernel started process `pid`, or nil when this user has no such process.
    static func startTime(of pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    static func isRunning(_ run: Run) -> Bool {
        startTime(of: run.pid) == run.started
    }
}

/// This run of Clearpath in the record, and the stop the next check-in reports.
public final class RunTracker: @unchecked Sendable {
    private let store: RuleStore
    private let id: UUID
    private let lock = NSLock()
    private var stop: UUID?

    /// Call once, before anything else creates the block list: a Mac with a block list or a pairing
    /// but no record it can read has run Clearpath before, and how that run ended is unknown, so it
    /// counts as a stop to report. The first run after installing has neither.
    public convenience init(store: RuleStore) {
        self.init(store: store, pid: getpid(), isRunning: RunRecord.isRunning)
    }

    init(store: RuleStore, pid: Int32, isRunning: (RunRecord.Run) -> Bool) {
        self.store = store
        id = UUID()
        let run = RunRecord.Run(id: id, pid: pid, started: RunRecord.startTime(of: pid) ?? 0)
        var found: UUID?
        do {
            try store.withLock {
                var record = store.runRecord() ?? RunRecord(unreportedStop: store.usedBefore ? UUID() : nil)
                record.begin(run, isRunning: isRunning)
                found = record.unreportedStop
                // Without a record, the next start can't tell how this run ended and reports it.
                do { try store.save(record) } catch { unlink(store.runsFile.path) }
            }
        } catch {
            found = UUID()  // The folder can't be used, so how the last run ended is unknown.
        }
        stop = found
    }

    /// The stop the partner service hasn't confirmed yet.
    public var unreportedStop: UUID? { lock.withLock { stop } }

    /// The partner service has `reported`, so no later check-in repeats it.
    public func confirm(_ reported: UUID) {
        lock.withLock { if stop == reported { stop = nil } }
        edit { if $0.unreportedStop == reported { $0.unreportedStop = nil } }
    }

    /// This run is ending in a way the partners were told of, or needn't be. After Leave Clearpath
    /// the store is closed and the record is gone with the folder, so this does nothing.
    public func endAccountedFor() {
        edit { [id] record in record.runs.removeAll { $0.id == id } }
    }

    /// A change that can't be saved leaves the record as it was. At worst the service gets the same
    /// stop again, which it ignores, or an ordinary end is reported as a stop.
    private func edit(_ change: (inout RunRecord) -> Void) {
        try? store.withLock {
            guard var record = store.runRecord() else { return }
            change(&record)
            try store.save(record)
        }
    }
}

extension RuleStore {
    var runsFile: URL { directory.appendingPathComponent("runs.json") }

    /// Whether Clearpath left a block list or a pairing here. One whose presence can't be checked counts.
    var usedBefore: Bool {
        var info = stat()
        return paired() || lstat(policyFile.path, &info) == 0 || errno != ENOENT
            || lstat(runsFile.path, &info) == 0
    }

    /// Call with the lock held. Nil when there is no record or it can't be read.
    func runRecord() -> RunRecord? {
        try? Self.decoder.decode(RunRecord.self, from: readFile(runsFile))
    }

    func save(_ record: RunRecord) throws {
        try write(Self.encoder.encode(record), to: runsFile)
    }
}
