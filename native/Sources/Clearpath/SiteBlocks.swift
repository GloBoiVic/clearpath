import ClearpathCore
import SwiftUI

/// The rules the Blocked sites window shows. The adult list is shown as a count, never domain by
/// domain; adult rules covered by an exception aren't active.
struct SiteRules: Equatable {
    /// Your sites as a count, like the adult list: Blocked sites never lists them one by one.
    static func yourSitesSummary(_ count: Int) -> String {
        switch count {
        case 0: return "No sites added yet."
        case 1: return "1 site"
        default: return "\(count.formatted()) sites"
        }
    }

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
        // A pasted address checks its host, as Block a site does.
        if input.contains("://"), let host = URL(string: input)?.host { input = host }
        guard let name = try? Policy.domain(input) else { return .invalid }
        if let rule = Self.closest(name, in: customRules) {
            return .custom(name, rule: rule, still: stillBlocked(name, without: rule))
        }
        if let rule = Self.closest(name, in: allowRules) { return .excepted(name, rule: rule) }
        if let rule = Self.closest(name, in: adult) { return .adult(name, rule: rule) }
        return .notBlocked(name)
    }

    /// What would still block `name` once your rule `rule` is removed, deciding in the same order.
    private func stillBlocked(_ name: String, without rule: String) -> StillBlocked? {
        if let other = Self.closest(name, in: customRules.subtracting([rule])) { return .custom(other) }
        if Self.closest(name, in: allowRules) != nil { return nil }
        return Self.closest(name, in: adult).map(StillBlocked.adult)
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
    /// `still` is what keeps blocking the site if `rule` is removed: removing it alone doesn't unblock it.
    case custom(String, rule: String, still: StillBlocked? = nil)
    case excepted(String, rule: String)
    case adult(String, rule: String)
    case notBlocked(String)

    var message: String {
        switch self {
        case .invalid: return "Enter a domain such as example.com."
        case .custom(let name, let rule, let still):
            let answer = name == rule ? "\(name) is one of your sites." : "\(name) is blocked by \(rule), one of your sites."
            switch still {
            case nil: return answer
            case .adult(let adult) where adult == name: return "\(answer) It’s also on the adult list."
            case .adult(let adult): return "\(answer) It’s also blocked by \(adult) on the adult list."
            case .custom(let other): return "\(answer) It’s also blocked by \(other), another of your sites."
            }
        case .excepted(let name, let rule):
            return name == rule ? "\(name) is an exception to the adult list, so it isn’t blocked."
                : "\(name) is covered by the exception \(rule), so it isn’t blocked."
        case .adult(let name, let rule):
            return name == rule ? "\(name) is on the adult list." : "\(name) is blocked by \(rule) on the adult list."
        case .notBlocked(let name): return "\(name) isn’t blocked."
        }
    }

    /// The one rule a removal request from this answer names, with its list.
    var removal: RemovalTarget? {
        switch self {
        case .custom(_, let rule, _): return RemovalTarget(domain: rule, rule: .custom)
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

    /// With `still`, removing the rule doesn't unblock the site, so the line says what still blocks it.
    /// `checked` names the site when it isn't the rule being removed.
    static func message(_ partners: Partners, still: StillBlocked? = nil, checked: String? = nil) -> String {
        let outcome = still == nil ? "unblocked" : "removed from your sites"
        let next: String
        switch partners {
        case .unpaired: next = "It’s \(outcome) in 7 days."
        case .accepted: next = "Your partners are emailed the site’s name and decide. With no answer, it’s \(outcome) after 7 days."
        case .noneAccepted: next = "No partner has accepted yet, so nobody is emailed. It’s \(outcome) after 7 days."
        case .unknown: next = "If you have partners, they’re emailed the site’s name and decide. With no answer, it’s \(outcome) after 7 days."
        }
        let site = checked ?? "it"
        switch still {
        case nil: return next
        case .adult: return "\(next) The adult list still blocks \(site)."
        case .custom(let other): return "\(next) \(other), another of your sites, still blocks \(site)."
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
    @Published private(set) var addMessage: String?
    /// Clears the last addition's result, so a window that opens doesn't show another one's.
    func clearAddMessage() { addMessage = nil }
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
        addMessage = nil
        let result = await Task.detached(priority: .userInitiated) { Result { try store.addList(domain) } }.value
        var saved = false
        switch result {
        case .success(let outcome):
            saved = !outcome.added.isEmpty && outcome.invalid.isEmpty
            var parts: [String] = []
            if outcome.added.count == 1 { parts.append("Added \(outcome.added[0]).") }
            if outcome.added.count > 1 { parts.append("Added \(outcome.added.count) sites.") }
            if !outcome.invalid.isEmpty {
                parts.append("Not added, not domains: \(outcome.invalid.prefix(10).joined(separator: ", "))\(outcome.invalid.count > 10 ? "…" : "").")
            }
            if outcome.added.isEmpty && outcome.invalid.isEmpty { parts.append("Enter a domain such as example.com.") }
            addMessage = parts.joined(separator: " ")
            if !outcome.added.isEmpty {
                onPolicyChange?()
                await readRules()
                await readRequests()
            }
        case .failure(let error):
            addMessage = (error as? ClearpathError)?.description ?? "Clearpath couldn’t add the site."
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

struct BlockSiteView: View {
    @ObservedObject var model: SiteBlockModel
    @FocusState private var domainFocused: Bool
    @State private var domain = ""

    var body: some View {
        Form {
            Section {
                TextField("Domain", text: $domain, prompt: Text("example.com"), axis: .vertical)
                    .lineLimit(1...8)
                    .focused($domainFocused)
                Button("Add block") {
                    let input = domain
                    Task {
                        if await model.add(input), domain == input { domain = "" }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.busy || domain.isEmpty)
                if let message = model.addMessage { Text(message).textSelection(.enabled) }
            } footer: {
                // A grouped form centres or trails a long footer otherwise.
                Text("A block covers the domain and its subdomains. To add a list, paste one site per line. \(Self.removalNote)")
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(SiteShortcuts.groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.sites, id: \.domain) { SiteShortcut(model: model, name: $0.name, domain: $0.domain) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, maxWidth: 440, minHeight: 360)
        .task {
            domainFocused = true
            await model.refresh()
        }
    }

    static let removalNote = "Removing a block later takes 7 days or a partner’s approval."
}

/// One-click blocks for sites the adult list leaves open, shared by Block a site and setup.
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

    @ObservedObject var model: SiteBlockModel

    var body: some View {
        ForEach(Self.groups, id: \.title) { group in
            Text(group.title).font(.headline)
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

struct BlockedSitesView: View {
    static let title = "Blocked sites"
    @ObservedObject var model: SiteBlockModel
    @ObservedObject var partners: PartnerModel
    @State private var checkInput = ""
    @State private var checked: SiteCheck?
    @State private var confirming: RemovalTarget?
    /// Partner status is being read again before the confirmation opens.
    @State private var reading: RemovalTarget?
    @State private var historyShown = false
    @State private var lastRefresh: ContinuousClock.Instant?

    var body: some View {
        Group {
            if let rules = model.rules {
                Form {
                    requests
                    yourSites(rules)
                    adultList(rules)
                    checkASite(rules)
                }
                .formStyle(.grouped)
            } else if let error = model.listError {
                Text(error).foregroundStyle(.secondary).padding()
            } else {
                ProgressView("Loading blocked sites…").padding()
            }
        }
        .frame(minWidth: 480, maxWidth: 480, minHeight: 420)
        .confirmationDialog(confirming.map { RemovalConfirmation.title($0.domain) } ?? "",
                            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { target in
            Button("Request removal") { Task { await model.requestRemoval(target.domain, rule: target.rule) } }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            // The status was read again just before the dialog opened: macOS fixes its message once shown.
            let partners = RemovalConfirmation.partners(partners.phase, current: true)
            if case .custom(let name, _, let still)? = checked, checked?.removal == target {
                Text(RemovalConfirmation.message(partners, still: still, checked: name == target.domain ? nil : name))
            } else {
                Text(RemovalConfirmation.message(partners))
            }
        }
        .task {
            await refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { await model.refreshRequests() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            // Coming back from the window's own confirmation doesn't ask the service again.
            guard (notification.object as? NSWindow)?.title == Self.title, confirming == nil, reading == nil,
                  lastRefresh.map({ ContinuousClock.now - $0 > .seconds(10) }) ?? true else { return }
            Task { await refresh() }
        }
    }

    private func refresh() async {
        lastRefresh = .now
        await model.refresh(includeRequests: true)
        await partners.refresh()
    }

    /// Reads partner status again, then opens the confirmation, so its line is current.
    private func confirm(_ target: RemovalTarget) {
        reading = target
        // Closing the confirmation makes the window key again; that needn't ask the service again.
        lastRefresh = .now
        Task {
            // A read already in progress may have started before a partner accepted.
            while partners.busy { try? await Task.sleep(for: .milliseconds(50)) }
            await partners.refresh()
            reading = nil
            confirming = target
        }
    }

    // MARK: Removal requests

    @ViewBuilder private var requests: some View {
        Section("Removal requests") {
            if let requests = model.requests {
                let open = requests.filter { !$0.finished }.reversed()
                let finished = requests.filter(\.finished).reversed()
                if open.isEmpty { Text("No open requests.").foregroundStyle(.secondary) }
                ForEach(Array(open)) { request in
                    requestRow(request)
                    noteLine(for: request.domain, at: .openRequest)
                }
                if let note = model.note, anchor(for: note.domain) == .section {
                    Text(note.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if !finished.isEmpty {
                    DisclosureGroup("History (\(finished.count))", isExpanded: $historyShown) {
                        ForEach(Array(finished)) {
                            requestRow($0).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            } else if let error = model.requestError {
                Text(error).foregroundStyle(.secondary)
            }
        }
    }

    private func requestRow(_ request: SiteRemoval) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(request.domain).textSelection(.enabled)
                let rule = request.rule == .custom ? "Your site" : "Adult list"
                Text("\(rule) · \(request.status)").foregroundStyle(.secondary)
            }
            if request.closable {
                Spacer()
                Button("Close request") { Task { await model.closeRequest(request) } }
                    .accessibilityLabel("Close the request for \(request.domain)")
                    .disabled(model.busy)
            }
        }
    }

    // MARK: Your sites

    private func yourSites(_ rules: SiteRules) -> some View {
        Section("Your sites") {
            Text(SiteRules.yourSitesSummary(rules.custom.count)).foregroundStyle(.secondary)
        }
    }

    // MARK: Adult list

    private func adultList(_ rules: SiteRules) -> some View {
        Section("Adult list") {
            Text(listSummary(rules)).foregroundStyle(.secondary)
            if !rules.allow.isEmpty {
                LabeledContent("Exceptions") {
                    Text(rules.allow.joined(separator: "\n")).textSelection(.enabled)
                }
            }
        }
    }

    // MARK: Check a site

    /// One field for both lists: whether a site is blocked, by which rule, and its removal.
    private func checkASite(_ rules: SiteRules) -> some View {
        Section("Check a site") {
            TextField("Site", text: $checkInput, prompt: Text("example.com"))
                .onSubmit { checked = checkInput.isEmpty ? nil : rules.check(checkInput) }
                .onChange(of: checkInput) { checked = nil }
                // A reload (a site added, a removal applied) answers the same question again. `initial`
                // also covers the field coming back after an unreadable list, so no old answer shows.
                .onChange(of: rules, initial: true) { _, rules in if checked != nil { checked = rules.check(checkInput) } }
            if let checked {
                HStack {
                    Text(checked.message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Spacer()
                    if let target = checked.removal { removal(target.domain, rule: target.rule) }
                }
                if let target = checked.removal { noteLine(for: target.domain, at: .check) }
            }
        }
    }

    private func listSummary(_ rules: SiteRules) -> String {
        let count = "\(rules.activeAdultCount.formatted()) sites"
        guard let updated = model.communityListUpdated else { return count }
        return "\(count) · updated \(updated.formatted(date: .abbreviated, time: .omitted))"
    }

    // MARK: Shared pieces

    /// "Requested" for a rule with an open request, otherwise Request removal…, which confirms first.
    @ViewBuilder private func removal(_ domain: String, rule: RemovalRule) -> some View {
        let requested = model.requests?.contains { !$0.finished && $0.rule == rule && $0.domain == domain } == true
        if requested {
            Text("Requested").foregroundStyle(.secondary)
        } else if reading == RemovalTarget(domain: domain, rule: rule) {
            ProgressView().controlSize(.small)
        } else {
            Button("Request removal…") { confirm(RemovalTarget(domain: domain, rule: rule)) }
                .accessibilityLabel("Request removal of \(domain)")
                .disabled(model.busy || model.requests == nil || reading != nil)
        }
    }

    private enum Anchor { case openRequest, check, section }

    /// The note shows under the open request it is about, else under the Check a site answer for its
    /// rule, else at the end of Removal requests.
    private func anchor(for domain: String) -> Anchor {
        if model.requests?.contains(where: { !$0.finished && $0.domain == domain }) == true { return .openRequest }
        if checked?.removal?.domain == domain { return .check }
        return .section
    }

    @ViewBuilder private func noteLine(for domain: String, at place: Anchor) -> some View {
        if let note = model.note, note.domain == domain, anchor(for: domain) == place {
            Text(note.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}
