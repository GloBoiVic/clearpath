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
        /// The login session this run quit in because macOS was ending it. A logout, restart or
        /// shutdown excuses the run only once that session is over, since it can be cancelled.
        var endedWithSession: String?
        /// macOS started this run from Applications and starts Clearpath again when it ends.
        var kept: Bool?
    }

    var runs: [Run] = []
    /// The latest run that ended unaccounted for, until the partner service has it.
    var unreportedStop: UUID?

    /// Adds `run`, and turns runs that ended unaccounted for into the stop to report. One report
    /// covers several, since the partner service measures from the last check-in.
    mutating func begin(_ run: Run, session: String?, isRunning: (Run) -> Bool) {
        let stopped = runs.last { run in
            guard !isRunning(run) else { return false }
            guard let ended = run.endedWithSession, let session else { return true }
            return ended == session
        }
        if let stopped { unreportedStop = stopped.id }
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

    /// Whether macOS's own copy runs, other than process `pid`.
    func keptCopyRuns(besides pid: Int32, isRunning: (Run) -> Bool) -> Bool {
        runs.contains { $0.kept == true && $0.pid != pid && isRunning($0) }
    }

    /// This login session: the boot, and the number the kernel gave the login. Nil when macOS doesn't say.
    static func currentSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var boot = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0) == 0 else { return nil }
        var audit = auditinfo_addr_t()
        guard getaudit_addr(&audit, Int32(MemoryLayout<auditinfo_addr_t>.size)) == 0 else { return nil }
        return "\(String(cString: boot))/\(audit.ai_asid)"
    }
}

/// This run of Clearpath in the record, and the stop the next check-in reports.
public final class RunTracker: @unchecked Sendable {
    private let store: RuleStore
    private let id: UUID
    private let session: String?
    private let lock = NSLock()
    private var stop: UUID?

    /// Call once, before anything else creates the block list: a Mac with a block list or a pairing
    /// but no record it can read has run Clearpath before, and how that run ended is unknown, so it
    /// counts as a stop to report. The first run after installing has neither. `kept` when macOS
    /// started this copy and starts it again, so other copies can make way for it.
    public convenience init(store: RuleStore, kept: Bool = false) {
        self.init(store: store, pid: getpid(), session: RunRecord.currentSession(), kept: kept,
                  isRunning: RunRecord.isRunning)
    }

    init(store: RuleStore, pid: Int32, session: String?, kept: Bool = false, isRunning: (RunRecord.Run) -> Bool) {
        self.store = store
        self.session = session
        id = UUID()
        let run = RunRecord.Run(id: id, pid: pid, started: RunRecord.startTime(of: pid) ?? 0, kept: kept ? true : nil)
        var found: UUID?
        do {
            try store.withLock {
                var record = store.runRecord() ?? RunRecord(unreportedStop: store.usedBefore ? UUID() : nil)
                record.begin(run, session: session, isRunning: isRunning)
                found = record.unreportedStop
                do { try store.save(record) } catch {
                    // Without a record, the next start can't tell how this run ended and reports it.
                    // One that can't be deleted either, such as a locked file, says the same at every
                    // start, so it can't be believed: each start reports a stop of its own.
                    if unlink(store.runsFile.path) != 0, errno != ENOENT { found = UUID() }
                }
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

    /// macOS is logging out, restarting or shutting down. If that is cancelled, this run ended
    /// without the partners hearing of it, and the next start in the same login session reports it.
    public func endWithSession() { markEnd(session) }

    /// The partners weren't told of this end, so the next start reports it, in any login session.
    public func endUnaccountedFor() { markEnd(nil) }

    private func markEnd(_ session: String?) {
        edit { [id] record in
            guard let index = record.runs.firstIndex(where: { $0.id == id }) else { return }
            record.runs[index].endedWithSession = session
        }
    }

    /// A change that can't be saved leaves the record as it was, so an ordinary end may be reported as
    /// a stop. The service ignores a stop it already has.
    private func edit(_ change: (inout RunRecord) -> Void) {
        try? store.withLock {
            guard var record = store.runRecord() else { return }
            change(&record)
            try store.save(record)
        }
    }
}

extension RuleStore {
    /// Whether the copy macOS keeps running is running now, for this user, other than this process.
    public func keptCopyRuns() -> Bool {
        runRecord()?.keptCopyRuns(besides: getpid(), isRunning: RunRecord.isRunning) == true
    }

    /// When the kernel started process `pid`, or nil when this user has no such process.
    public static func processStart(of pid: Int32) -> UInt64? { RunRecord.startTime(of: pid) }

    var runsFile: URL { directory.appendingPathComponent("runs.json") }

    /// Whether Clearpath left a block list or a pairing here. One whose presence can't be checked counts.
    var usedBefore: Bool {
        var info = stat()
        return paired() || lstat(policyFile.path, &info) == 0 || errno != ENOENT
            || lstat(runsFile.path, &info) == 0
    }

    /// Call with the lock held to change it. Nil when there is no record or it can't be read.
    func runRecord() -> RunRecord? {
        try? Self.decoder.decode(RunRecord.self, from: readFile(runsFile))
    }

    func save(_ record: RunRecord) throws {
        try write(Self.encoder.encode(record), to: runsFile)
    }
}
