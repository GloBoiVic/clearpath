import ClearpathBrowser
import ClearpathCore
import Foundation

/// While paired, checks in with the partner service at start and then hourly. The wait runs on
/// the continuous clock, which counts sleep, so an hour that passed asleep checks in on waking.
@MainActor
final class PartnerCheckIns {
    static let interval: Duration = .seconds(60 * 60)
    /// How long a check-in waits for the first protection checks to settle.
    nonisolated static let settle = 60

    private let store: RuleStore?
    private let allowLoopbackHTTP: Bool
    private let protection: ProtectionModel
    private let runs: RunTracker?
    private let settle: Int
    private var sending = false
    /// Leave Clearpath stopped check-ins before telling the partner service.
    private var stopped = false
    /// A check-in was asked for while one was being sent, for example right after pairing.
    private var again = false

    init(store: RuleStore?, allowLoopbackHTTP: Bool, protection: ProtectionModel, runs: RunTracker?,
         settle: Int = PartnerCheckIns.settle) {
        self.store = store
        self.allowLoopbackHTTP = allowLoopbackHTTP
        self.protection = protection
        self.runs = runs
        self.settle = settle
    }

    func start() {
        Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkIn()
                try? await Task.sleep(for: Self.interval, clock: .continuous)
            }
        }
    }

    /// The one protection fact a check-in carries: the shield's own judgement, so "Checking
    /// protection…" and every problem count as incomplete.
    nonisolated static func complete(_ report: ProtectionReport) -> Bool {
        report.isOn
    }

    /// Stops check-ins for good and waits for one being sent, so none can reach the partner service
    /// after Leave Clearpath's uninstall notice and start its 24 hours again.
    func stop() async {
        halt()
        while sending {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Stops check-ins for good without waiting, for quitting, which must not wait on the network.
    func halt() {
        stopped = true
    }

    /// Sends one check-in if paired, with an unexpected stop the service doesn't have yet. A failure
    /// is retried at the next hour; the partners hear only after 24 hours without one. Nothing about
    /// it is logged, and only that the service has the stop is stored.
    func checkIn() async {
        guard let store, !stopped else { return }
        guard !sending else {
            again = true
            return
        }
        sending = true
        repeat {
            again = false
            await send(store)
        } while again && !stopped
        sending = false
    }

    private func send(_ store: RuleStore) async {
        var waited = 0
        while protection.report.isChecking && waited < settle && !stopped {
            try? await Task.sleep(for: .seconds(1))
            waited += 1
        }
        guard !stopped else { return }
        let allowLoopbackHTTP = allowLoopbackHTTP
        let pairing = await Task.detached(priority: .utility) {
            try? store.partnerPairing(allowLoopbackHTTP: allowLoopbackHTTP)
        }.value
        guard let pairing else { return }
        let stop = runs?.unreportedStop
        do {
            try await PartnerClient(pairing: pairing).checkIn(complete: Self.complete(protection.report), stopped: stop)
        } catch {
            return
        }
        if let stop, let runs { await Task.detached(priority: .utility) { runs.confirm(stop) }.value }
    }
}
