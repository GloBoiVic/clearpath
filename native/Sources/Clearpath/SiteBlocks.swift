import ClearpathCore
import SwiftUI

/// The rules the Blocked sites window lists. Adult rules covered by an exception aren't active.
struct SiteRules {
    let custom: [String]
    let allow: [String]
    let activeAdult: [String]

    init(_ policy: Policy) {
        custom = policy.custom.sorted()
        allow = policy.allow.sorted()
        activeAdult = policy.adult.filter { !Policy.matches($0, rules: policy.allow) }.sorted()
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

@MainActor
final class SiteBlockModel: ObservableObject {
    @Published private(set) var rules: SiteRules?
    @Published private(set) var listError: String?
    @Published private(set) var busy = false
    @Published private(set) var addMessage: String?
    @Published private(set) var requests: [SiteRemoval]?
    @Published private(set) var requestError: String?
    @Published private(set) var removalMessage: String?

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
            removalMessage = nil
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
        guard !busy, let store else { return }
        busy = true
        removalMessage = nil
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
            removalMessage = request.requestedMessage
        case .failure(let error):
            removalMessage = (error as? ClearpathError)?.description ?? "Clearpath couldn’t request this removal."
        }
        await readRequests()
        busy = false
    }

    /// Closes a request the partner service can't resolve. Its block stays.
    func closeRequest(_ request: SiteRemoval) async {
        guard !busy, let store else { return }
        busy = true
        removalMessage = nil
        let id = request.id
        let result = await Task.detached(priority: .userInitiated) { Result { try store.closeRemoval(id) } }.value
        switch result {
        case .success:
            removalMessage = "Closed the request for \(request.domain). It stays blocked, and you can request removal again."
        case .failure(let error):
            removalMessage = (error as? ClearpathError)?.description ?? "Clearpath couldn’t close this request."
        }
        await readRequests()
        busy = false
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
    }

    private func readRules() async {
        guard let store else { rules = nil; listError = "Clearpath can’t find its folder."; return }
        rules = await Task.detached(priority: .userInitiated) { (try? store.policy()).map(SiteRules.init) }.value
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
                Text("A block covers the domain and its subdomains. To add a list, paste one site per line. Removing a block later takes 7 days or a partner’s approval.")
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section("Mixed sites") {
                shortcut("Reddit", domain: "reddit.com")
                shortcut("X", domain: "x.com")
                shortcut("Tumblr", domain: "tumblr.com")
            }
            Section("Other search engines") {
                shortcut("Brave Search", domain: "search.brave.com")
                shortcut("Startpage", domain: "startpage.com")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, maxWidth: 440, minHeight: 360)
        .task {
            domainFocused = true
            await model.refresh()
        }
    }

    private func shortcut(_ name: String, domain: String) -> some View {
        let added = model.rules?.custom.contains(domain) == true
        return HStack {
            VStack(alignment: .leading) {
                Text(name)
                Text(domain).foregroundStyle(.secondary)
            }
            Spacer()
            Button(added ? "Added" : "Block") { Task { await model.add(domain) } }
                .accessibilityLabel(added ? "\(name) block added" : "Block \(name)")
                .disabled(model.busy || added)
        }
    }
}

struct BlockedSitesView: View {
    @ObservedObject var model: SiteBlockModel

    var body: some View {
        VStack {
            if let rules = model.rules {
                List {
                    requests
                    Section("Sites you added") {
                        if rules.custom.isEmpty { Text("No sites added yet.").foregroundStyle(.secondary) }
                        domains(rules.custom, rule: .custom)
                    }
                    Section("Adult list rules") {
                        let active = rules.activeAdult
                        if active.isEmpty { Text("No adult list rules.").foregroundStyle(.secondary) }
                        domains(active, rule: .adult)
                    }
                    if !rules.allow.isEmpty {
                        Section("Adult list exceptions") {
                            ForEach(rules.allow, id: \.self) { Text($0).textSelection(.enabled) }
                        }
                    }
                }
                .listStyle(.inset)
            } else if let error = model.listError {
                Text(error).foregroundStyle(.secondary).padding()
            } else {
                ProgressView("Loading blocked sites…")
            }
            HStack {
                if let message = model.removalMessage {
                    Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button("Refresh") { Task { await model.refresh(includeRequests: true) } }.disabled(model.busy)
            }
            .padding()
        }
        .frame(minWidth: 440, maxWidth: 440, minHeight: 320)
        .task {
            await model.refresh(includeRequests: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { await model.refreshRequests() }
            }
        }
    }

    private var requests: some View {
        Section("Removal requests") {
            if let requests = model.requests {
                if requests.isEmpty { Text("No removal requests.").foregroundStyle(.secondary) }
                ForEach(requests.reversed()) { request in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(request.domain).textSelection(.enabled)
                            let rule = request.rule == .custom ? "Custom block" : "Adult list rule"
                            Text("\(rule) · \(request.status)").foregroundStyle(.secondary)
                        }
                        if request.closable {
                            Spacer()
                            Button("Close request") { Task { await model.closeRequest(request) } }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Close the request for \(request.domain)")
                                .disabled(model.busy)
                        }
                    }
                }
            } else if let error = model.requestError {
                Text(error).foregroundStyle(.secondary)
            }
        }
    }

    private func domains(_ names: [String], rule: RemovalRule) -> some View {
        let pending = Set(model.requests?.filter { !$0.finished && $0.rule == rule }.map(\.domain) ?? [])
        return ForEach(names, id: \.self) { domain in
            HStack {
                Text(domain).textSelection(.enabled)
                Spacer()
                if pending.contains(domain) {
                    Text("Requested").foregroundStyle(.secondary)
                } else {
                    Button("Request removal") { Task { await model.requestRemoval(domain, rule: rule) } }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Request removal of \(domain)")
                        .disabled(model.busy || model.requests == nil)
                }
            }
        }
    }
}
