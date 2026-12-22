import ClearpathCore
import SwiftUI

/// The rules the Blocked sites window shows. The adult list is shown as a count, never domain by
/// domain; adult rules covered by an exception aren't active.
struct SiteRules: Equatable {
    let custom: [String]
    let allow: [String]
    let activeAdultCount: Int
    private let adult: Set<String>
    private let customRules: Set<String>
    private let allowRules: Set<String>

    init(_ policy: Policy) {
        custom = policy.custom.sorted()
        allow = policy.allow.sorted()
        adult = policy.adult
        customRules = policy.custom
        allowRules = policy.allow
        activeAdultCount = policy.allow.isEmpty ? policy.adult.count
            : policy.adult.reduce(0) { $0 + (Policy.matches($1, rules: policy.allow) ? 0 : 1) }
    }

    /// Whether one domain is blocked, and by which rule, in the order the browser check decides.
    func check(_ input: String) -> SiteCheck {
        var input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // A pasted address checks its host, as blocking a site does.
        if input.contains("://"), let host = URL(string: input)?.host { input = host }
        guard let name = try? Policy.domain(input) else { return .invalid }
        if let rule = Self.closest(name, in: customRules) {
            return .custom(name, rule: rule, still: stillBlocked(name, without: rule))
        }
        if let rule = Self.closest(name, in: allowRules) { return .excepted(name, rule: rule) }
        if let rule = Self.closest(name, in: adult) { return .adult(name, rule: rule) }
        return .notBlocked(name)
    }

    /// What would still block `name` once your rule `rule` is removed, deciding in the same order. The
    /// adult list comes first: with no exception it blocks the site even after all your rules for it are
    /// gone, so pointing at another of your sites would lead nowhere.
    private func stillBlocked(_ name: String, without rule: String) -> StillBlocked? {
        if Self.closest(name, in: allowRules) == nil, let adultRule = Self.closest(name, in: adult) {
            return .adult(adultRule)
        }
        return Self.closest(name, in: customRules.subtracting([rule])).map(StillBlocked.custom)
    }

    /// The most specific rule that covers `name`: the name itself, then each parent domain.
    private static func closest(_ name: String, in rules: Set<String>) -> String? {
        var suffix = name[...]
        while true {
            if rules.contains(String(suffix)) { return String(suffix) }
            guard let dot = suffix.firstIndex(of: ".") else { return nil }
            suffix = suffix[suffix.index(after: dot)...]
        }
    }
}

/// The rule that would still block a site after one of your sites' rules is removed.
enum StillBlocked: Equatable {
    case custom(String)
    case adult(String)
}

/// The answer to Check a site. Only the domain typed and the rules that cover it are shown.
enum SiteCheck: Equatable {
    case invalid
    /// `still` is what keeps blocking the site if `rule` is removed. Then no removal is offered: one that
    /// unblocks nothing would be a false promise, and the adult list is never changed to make it work.
    case custom(String, rule: String, still: StillBlocked? = nil)
    case excepted(String, rule: String)
    case adult(String, rule: String)
    case notBlocked(String)

    /// Whether the site is blocked. Nil when what was typed isn't a site.
    var blocked: Bool? {
        switch self {
        case .invalid: return nil
        case .custom, .adult: return true
        case .excepted, .notBlocked: return false
        }
    }

    /// The answer itself.
    var title: String {
        switch self {
        case .invalid: return "Enter a domain such as example.com."
        case .custom(let name, _, _), .adult(let name, _): return "\(name) is blocked"
        case .excepted(let name, _), .notBlocked(let name): return "\(name) isn’t blocked"
        }
    }

    /// Which rule decides, and what else keeps the site blocked.
    var detail: String? {
        switch self {
        case .invalid, .notBlocked: return nil
        case .custom(let name, let rule, let still):
            let answer = name == rule ? "It’s one of your sites." : "It’s covered by \(rule), one of your sites."
            switch still {
            case nil: return answer
            case .adult(let adult) where adult == name || adult == rule: return "\(answer) It’s also on the adult list, so it stays blocked."
            case .adult(let adult): return "\(answer) It’s also covered by \(adult) on the adult list, so it stays blocked."
            case .custom(let other): return "\(answer) It’s also covered by \(other), another of your sites. Remove that first."
            }
        case .excepted(let name, let rule):
            return name == rule ? "It’s an exception to the adult list." : "It’s covered by \(rule), an exception to the adult list."
        case .adult(let name, let rule):
            return name == rule ? "It’s on the adult list." : "It’s covered by \(rule) on the adult list."
        }
    }

    /// The one rule a removal request from this answer names, with its list.
    var removal: RemovalTarget? {
        switch self {
        case .custom(_, let rule, nil): return RemovalTarget(domain: rule, rule: .custom)
        case .custom: return nil
        case .adult(_, let rule): return RemovalTarget(domain: rule, rule: .adult)
        case .invalid, .excepted, .notBlocked: return nil
        }
    }
}

/// What a removal request leads to, said before anything is sent.
enum RemovalConfirmation {
    /// Whether this Mac is paired, and whether a partner has accepted, as far as Clearpath knows.
    enum Partners { case unpaired, accepted, noneAccepted, unknown }

    static func title(_ domain: String) -> String { "Request removal of \(domain)?" }

    static func message(_ partners: Partners) -> String {
        switch partners {
        case .unpaired: return "It’s unblocked in 7 days."
        case .accepted: return "Your partners are emailed the site’s name and decide. With no answer, it’s unblocked after 7 days."
        case .noneAccepted: return "No partner has accepted yet, so nobody is emailed. It’s unblocked after 7 days."
        case .unknown: return "If you have partners, they’re emailed the site’s name and decide. With no answer, it’s unblocked after 7 days."
        }
    }

    /// `current` is false until partner status has been read again for this confirmation, since a
    /// partner may have accepted since the window last read it. Until then the line hedges.
    static func partners(_ phase: PartnerModel.Phase, current: Bool) -> Partners {
        switch phase {
        case .unpaired: return current ? .unpaired : .unknown
        case .ready(let status) where current:
            return status.slots.values.contains { $0.status == .accepted } ? .accepted : .noneAccepted
        case .ready, .checking, .unavailable: return .unknown
        }
    }
}

extension SiteRemoval {
    var status: String {
        if applied { return "Removed" }
        switch outcome {
        case .denied: return "Denied, still blocked"
        case .cancelled: return "Cancelled when you paired"
        case .closed: return "Closed, still blocked"
        case .pending, .approved, .timedOut: break
        }
        switch problem {
        case .unknown: return "The partner service doesn’t have this request"
        case .disputed: return "The partner service has this request for another site"
        case nil: break
        }
        if let deadline { return "Applies \(deadline.formatted(date: .abbreviated, time: .shortened))" }
        return submitted ? "Waiting for a partner" : "Waiting to reach the partner service"
    }

    /// What Request removal says once the request is saved.
    var requestedMessage: String {
        guard partnerDecides else { return "Removal requested for \(domain). It applies in seven days." }
        return submitted
            ? "Removal requested for \(domain). Your partners decide, or it applies after seven days with no answer."
            : "Removal requested for \(domain). Clearpath will send it when it can reach the partner service."
    }
}

struct Note: Equatable {
    let domain: String
    let text: String
    /// The request a "Removal requested" note is about; the note goes once that request finishes.
    var request: UUID?
}

@MainActor
final class SiteBlockModel: ObservableObject {
    @Published private(set) var rules: SiteRules?
    /// When the community list last loaded, for the adult list's summary line.
    @Published private(set) var communityListUpdated: Date?
    @Published private(set) var listError: String?
    @Published private(set) var busy = false
    /// What the last addition did. `saved` when every site in it is blocked.
    struct AddResult: Equatable {
        let text: String
        let saved: Bool
    }
    @Published private(set) var addResult: AddResult?
    /// Clears the last addition's result, so a window that opens doesn't show another one's.
    func clearAddResult() { addResult = nil }
    @Published private(set) var requests: [SiteRemoval]?
    @Published private(set) var requestError: String?
    /// The result of the last request or close, shown under the row it is about.
    @Published private(set) var note: Note?

    private let store: RuleStore?
    private let allowLoopbackHTTP: Bool
    /// Runs after the block list changes, so protection picks it up at once.
    var onPolicyChange: (() -> Void)?

    /// `allowLoopbackHTTP` is for tests and the VM-check build only, as in `PartnerModel`.
    init(store: RuleStore?, allowLoopbackHTTP: Bool = false) {
        self.store = store
        self.allowLoopbackHTTP = allowLoopbackHTTP
    }

    var pendingCount: Int? { requests?.filter { !$0.finished }.count }

    /// With `includeRequests`, also asks the partner service about open requests it decides.
    func refresh(includeRequests: Bool = false) async {
        guard !busy else { return }
        busy = true
        await readRules()
        if includeRequests {
            // The last request's note may be out of date, such as one saying it isn't sent yet.
            note = nil
            await readRequests()
            if await reconcile(ignoringBackoff: true) {
                onPolicyChange?()
                await readRules()
            }
            await readRequests()
        }
        busy = false
    }

    func refreshRequests() async {
        guard !busy else { return }
        busy = true
        let previouslyApplied = Set(requests?.filter(\.applied).map(\.id) ?? [])
        await readRequests()
        if rules != nil, previouslyApplied != Set(requests?.filter(\.applied).map(\.id) ?? []) { await readRules() }
        busy = false
    }

    func add(_ domain: String) async -> Bool {
        guard !busy, !domain.isEmpty, let store else { return false }
        busy = true
        addResult = nil
        let result = await Task.detached(priority: .userInitiated) { Result { try store.addList(domain) } }.value
        var saved = false
        switch result {
        case .success(let outcome):
            saved = !outcome.added.isEmpty && outcome.invalid.isEmpty
            var parts: [String] = []
            if outcome.added.count == 1 { parts.append("\(outcome.added[0]) is blocked.") }
            if outcome.added.count > 1 { parts.append("\(outcome.added.count) sites are blocked.") }
            if outcome.invalid.count == 1 {
                parts.append("\(outcome.invalid[0]) isn’t a domain, so it isn’t blocked.")
            } else if !outcome.invalid.isEmpty {
                parts.append("Not blocked, because these aren’t domains: \(outcome.invalid.prefix(10).joined(separator: ", "))\(outcome.invalid.count > 10 ? "…" : "").")
            }
            if outcome.added.isEmpty && outcome.invalid.isEmpty { parts.append("Enter a domain such as example.com.") }
            addResult = AddResult(text: parts.joined(separator: " "), saved: saved)
            if !outcome.added.isEmpty {
                onPolicyChange?()
                await readRules()
                await readRequests()
            }
        case .failure(let error):
            addResult = AddResult(text: (error as? ClearpathError)?.description ?? "Clearpath couldn’t block the site.", saved: false)
        }
        busy = false
        return saved
    }

    func requestRemoval(_ domain: String, rule: RemovalRule) async {
        // The user confirmed this request, so it waits for a refresh in progress instead of
        // being dropped.
        await waitUntilIdle()
        guard let store else {
            note = Note(domain: domain, text: "Clearpath can’t find its folder, so it can’t request this removal.")
            return
        }
        busy = true
        note = nil
        let result = await Task.detached(priority: .userInitiated) {
            Result { try store.requestRemoval(domain, rule: rule, now: Date()) }
        }.value
        switch result {
        case .success(var request):
            if request.partnerDecides, !request.submitted {
                if await reconcile() { onPolicyChange?(); await readRules() }
                let id = request.id
                request = await Task.detached(priority: .userInitiated) {
                    try? store.removals().first { $0.id == id }
                }.value ?? request
            }
            note = Note(domain: domain, text: request.requestedMessage, request: request.id)
        case .failure(let error):
            note = Note(domain: domain, text: (error as? ClearpathError)?.description ?? "Clearpath couldn’t request this removal.")
        }
        await readRequests()
        busy = false
    }

    /// Closes a request the partner service can't resolve. Its block stays.
    func closeRequest(_ request: SiteRemoval) async {
        await waitUntilIdle()
        guard let store else {
            note = Note(domain: request.domain, text: "Clearpath can’t find its folder, so it can’t close this request.")
            return
        }
        busy = true
        note = nil
        let id = request.id
        let result = await Task.detached(priority: .userInitiated) { Result { try store.closeRemoval(id) } }.value
        switch result {
        case .success:
            note = Note(domain: request.domain,
                        text: "Closed the request for \(request.domain). It stays blocked, and you can request removal again.")
        case .failure(let error):
            note = Note(domain: request.domain,
                        text: (error as? ClearpathError)?.description ?? "Clearpath couldn’t close this request.")
        }
        await readRequests()
        busy = false
    }

    private func waitUntilIdle() async {
        while busy { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Returns whether the block list changed. The user asked, so `ignoringBackoff` asks about every
    /// open request now.
    private func reconcile(ignoringBackoff: Bool = false) async -> Bool {
        guard let store else { return false }
        let allowLoopbackHTTP = allowLoopbackHTTP
        return await Task.detached(priority: .userInitiated) {
            await store.reconcilePartnerRemovals(allowLoopbackHTTP: allowLoopbackHTTP, ignoringBackoff: ignoringBackoff)
        }.value
    }

    private func readRequests() async {
        guard let store else { requests = nil; requestError = "Removal requests are unavailable."; return }
        requests = await Task.detached(priority: .userInitiated) { try? store.removals() }.value
        requestError = requests == nil ? "Clearpath can’t read your removal requests." : nil
        if let id = note?.request, requests?.contains(where: { $0.id == id && $0.finished }) == true { note = nil }
    }

    private func readRules() async {
        guard let store else { rules = nil; listError = "Clearpath can’t find its folder."; return }
        let read = await Task.detached(priority: .userInitiated) {
            ((try? store.policy()).map(SiteRules.init), try? store.communityListStatus())
        }.value
        rules = read.0
        communityListUpdated = read.1?.lastSuccess
        listError = rules == nil ? "Clearpath can’t read your block list." : nil
    }
}

/// One-click blocks for sites the adult list leaves open, shared by Blocked sites and setup.
struct SiteShortcuts: View {
    struct Site { let name: String; let domain: String }
    struct Group { let title: String; let sites: [Site] }

    static let groups = [
        Group(title: "Mixed sites", sites: [
            Site(name: "Reddit", domain: "reddit.com"), Site(name: "X", domain: "x.com"),
            Site(name: "Tumblr", domain: "tumblr.com"),
        ]),
        Group(title: "Other search engines", sites: [
            Site(name: "Brave Search", domain: "search.brave.com"), Site(name: "Startpage", domain: "startpage.com"),
        ]),
    ]

    static let removalNote = "Removing a block later takes 7 days or a partner’s approval."

    @ObservedObject var model: SiteBlockModel

    var body: some View {
        ForEach(Self.groups, id: \.title) { group in
            Text(group.title).fontWeight(.semibold)
            ForEach(group.sites, id: \.domain) { SiteShortcut(model: model, name: $0.name, domain: $0.domain) }
        }
    }

    /// Whether any shortcut's site is blocked, so setup offers Continue instead of Skip.
    @MainActor
    static func anyAdded(_ model: SiteBlockModel) -> Bool {
        groups.flatMap(\.sites).contains { model.rules?.custom.contains($0.domain) == true }
    }
}

struct SiteShortcut: View {
    @ObservedObject var model: SiteBlockModel
    let name: String
    let domain: String

    var body: some View {
        let added = model.rules?.custom.contains(domain) == true
        HStack(alignment: .firstTextBaseline) {
            // One line per site, so the setup assistant's Sites step fits its fixed window.
            Text(name)
            Text(domain).foregroundStyle(.secondary)
            Spacer()
            Button(added ? "Added" : "Block") { Task { await model.add(domain) } }
                .accessibilityLabel(added ? "\(name) block added" : "Block \(name)")
                .disabled(model.busy || added)
        }
    }
}

/// A removal the user is about to request: the rule's domain and which list it is on.
struct RemovalTarget: Identifiable, Equatable {
    let domain: String
    let rule: RemovalRule
    var id: String { "\(rule)-\(domain)" }
}

