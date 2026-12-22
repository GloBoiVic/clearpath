import ClearpathCore
import SwiftUI

/// The Blocked sites window: check a site, how much is blocked, removal requests, and blocking more.
struct BlockedSitesView: View {
    static let title = "Blocked sites"
    @ObservedObject var model: SiteBlockModel
    @ObservedObject var partners: PartnerModel
    @State private var checkInput: String
    /// What Check was pressed for. Typing on clears it, so an answer never stands beside another name.
    @State private var asked: String?
    @State private var list = ""
    @State private var confirming: RemovalTarget?
    /// Partner status is being read again before the confirmation opens.
    @State private var reading: RemovalTarget?
    @State private var historyShown = false
    @State private var lastRefresh: ContinuousClock.Instant?

    /// `checking` opens the window with that site checked.
    init(model: SiteBlockModel, partners: PartnerModel, checking: String? = nil) {
        self.model = model
        self.partners = partners
        _checkInput = State(initialValue: checking ?? "")
        _asked = State(initialValue: checking)
    }

    /// The rules may have changed since Check was pressed, so the answer always comes from the current ones.
    private var checked: SiteCheck? {
        guard let asked, let rules = model.rules else { return nil }
        return rules.check(asked)
    }

    var body: some View {
        Group {
            if let rules = model.rules {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        checkASite
                        counts(rules)
                        heading("Removal requests")
                        requests
                        heading("Block more sites")
                        blockMore
                    }
                    .padding(20)
                }
            } else if let error = model.listError {
                Text(error).foregroundStyle(.secondary).padding()
            } else {
                ProgressView("Loading blocked sites…").padding()
            }
        }
        .frame(minWidth: 520, maxWidth: 520, minHeight: 420, maxHeight: .infinity)
        .confirmationDialog(confirming.map { RemovalConfirmation.title($0.domain) } ?? "",
                            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { target in
            Button("Request removal") { Task { await model.requestRemoval(target.domain, rule: target.rule) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            // The status was read again just before the dialog opened: macOS fixes its message once shown.
            Text(RemovalConfirmation.message(RemovalConfirmation.partners(partners.phase, current: true)))
        }
        .task {
            model.clearAddResult()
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

    private func heading(_ text: String) -> some View {
        Text(text).fontWeight(.semibold).padding(.top, 6).accessibilityAddTraits(.isHeader)
    }

    // MARK: Check a site

    /// One field for both lists: whether a site is blocked, by which rule, and its removal.
    @ViewBuilder private var checkASite: some View {
        CapsuleField(label: "Check a site", prompt: "Check a site, like example.org", text: $checkInput, submit: check) {
            Button("Check", action: check)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .disabled(checkInput.isEmpty)
        }
        .onChange(of: checkInput) { if asked != checkInput { asked = nil } }
        if let checked {
            RowGroup {
                HStack(spacing: 10) {
                    Image(systemName: Self.symbol(checked)).foregroundStyle(checked.blocked == true ? .green : .secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(checked.title).textSelection(.enabled)
                        if let detail = checked.detail { Text(detail).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if let target = checked.removal { removal(target.domain, rule: target.rule) }
                }
                if let target = checked.removal { noteLine(for: target.domain, at: .check) }
            }
        }
    }

    private func check() {
        asked = checkInput.isEmpty ? nil : checkInput
    }

    private static func symbol(_ check: SiteCheck) -> String {
        switch check.blocked {
        case true?: return "checkmark.circle"
        case false?: return "minus.circle"
        case nil: return "questionmark.circle"
        }
    }

    // MARK: Counts

    /// Both lists as counts, never site by site.
    @ViewBuilder private func counts(_ rules: SiteRules) -> some View {
        HStack(spacing: 10) {
            CountTile(count: rules.custom.count, label: "Your sites")
            CountTile(count: rules.activeAdultCount, label: SiteRules.adultListLabel(updated: model.communityListUpdated))
        }
        if !rules.allow.isEmpty {
            RowGroup {
                LabeledContent("Exceptions to the adult list") {
                    Text(rules.allow.joined(separator: "\n")).textSelection(.enabled)
                }
            }
        }
    }

    // MARK: Removal requests

    private var requests: some View {
        RowGroup {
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
                    Divider()
                    DisclosureGroup("History (\(finished.count))", isExpanded: $historyShown) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(finished)) { requestRow($0) }
                        }
                        .padding(.top, 8)
                    }
                }
            } else if let error = model.requestError {
                Text(error).foregroundStyle(.secondary)
            }
        }
    }

    private func requestRow(_ request: SiteRemoval) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(request.domain).textSelection(.enabled)
                let rule = request.rule == .custom ? "Your site" : "Adult list"
                Text("\(rule) · \(request.status)").foregroundStyle(.secondary)
            }
            Spacer()
            if request.closable {
                Button("Close request") { Task { await model.closeRequest(request) } }
                    .accessibilityLabel("Close the request for \(request.domain)")
                    .disabled(model.busy)
            }
        }
    }

    // MARK: Block more sites

    /// A pasted list and the one-click blocks. The panel blocks a single site.
    @ViewBuilder private var blockMore: some View {
        RowGroup {
            HStack(alignment: .top, spacing: 8) {
                TextField("Sites to block", text: $list, prompt: Text("Paste a list, one site per line"), axis: .vertical)
                    .lineLimit(1...8)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(blockList)
                Button("Block", action: blockList)
                .accessibilityLabel("Block these sites")
                .disabled(model.busy || list.isEmpty)
            }
            if let result = model.addResult { AddResultLine(result: result) }
            Divider()
            SiteShortcuts(model: model)
        }
        Text("A block covers the domain and its subdomains. \(SiteShortcuts.removalNote)")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func blockList() {
        let input = list
        Task { if await model.add(input), list == input { list = "" } }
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

/// How many sites a list blocks.
private struct CountTile: View {
    let count: Int
    let label: String

    var body: some View {
        RowGroup {
            VStack(alignment: .leading, spacing: 2) {
                Text(count.formatted()).font(.system(size: 22, weight: .bold)).monospacedDigit()
                Text(label).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension SiteRules {
    static func adultListLabel(updated: Date?, now: Date = .now) -> String {
        guard let updated else { return "Adult list" }
        return "Adult list · updated \(updateDay(updated, now: now))"
    }
}

/// When a list last updated, within a sentence: "today", "yesterday" or the date.
func updateDay(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return "today" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
        return "yesterday"
    }
    return date.formatted(date: .abbreviated, time: .omitted)
}

/// A rounded text field with its action at the end.
struct CapsuleField<Action: View>: View {
    let label: String
    let prompt: String
    @Binding var text: String
    /// Counts the times the text was used up. Each change starts an empty field, ready to type in: in a
    /// window with the focus, macOS otherwise goes on showing what Return just sent.
    var used = 0
    let submit: () -> Void
    @ViewBuilder let action: Action
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField(label, text: $text, prompt: Text(prompt)).textFieldStyle(.plain).onSubmit(submit)
                .focused($focused)
                .onAppear {
                    guard used > 0 else { return }
                    // The field this one replaces still counts as focused, so that is let go first.
                    focused = false
                    Task { focused = true }
                }
                .id(used)
            action
        }
        .padding(.leading, 14)
        .padding(4)
        .background(Color(nsColor: .controlBackgroundColor), in: Capsule(style: .circular))
        .overlay(Capsule(style: .circular).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

/// What the last addition did, under the field it came from.
struct AddResultLine: View {
    let result: SiteBlockModel.AddResult

    var body: some View {
        Label {
            Text(result.text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } icon: {
            Image(systemName: result.saved ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(result.saved ? .green : .orange)
        }
    }
}
