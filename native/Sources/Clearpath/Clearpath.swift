import AppKit
import ClearpathBrowser
import SwiftUI

/// The menu-bar panel: is it working, what needs the user, block a site, then the other windows.
struct Panel: View {
    @ObservedObject var protection: ProtectionModel
    @ObservedObject var siteBlocks: SiteBlockModel
    let openBlockedSites: () -> Void
    let openPartners: () -> Void
    let openSettings: () -> Void
    /// Only before Clearpath is in Applications. From there macOS opens it again, so quitting is no
    /// way out: Leave Clearpath is.
    let quit: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ShieldMark(mark: .init(protection.report))
                VStack(alignment: .leading, spacing: 1) {
                    Text(protection.report.headline).font(.system(size: 17, weight: .semibold))
                    if let sentence = PanelSummary.sentence(protection.report, browsers: protection.browsers) {
                        Text(sentence).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .padding(.bottom, 2)
            ForEach(Array(protection.report.problems.enumerated()), id: \.offset) { _, problem in fix(problem) }
            if let staleList { Text(staleList).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            // Status is content: a group on a solid background inside the glass panel.
            RowGroup { BrowserStrip(browsers: protection.browsers) }
            QuickBlock(model: siteBlocks)
            VStack(spacing: 0) {
                destination("Blocked sites", icon: "globe", pending: siteBlocks.pendingCount, action: openBlockedSites)
                destination(PartnerCopy.bundled?[.partners] ?? "Partners", icon: "person.2", action: openPartners)
                destination("Settings", icon: "gearshape", action: openSettings)
            }
            if let quit {
                Divider()
                Button(action: quit) {
                    HStack(spacing: 8) {
                        Image(systemName: "power").frame(width: 18).foregroundStyle(.secondary)
                        Text("Quit Clearpath")
                        Spacer()
                        Text("⌘Q").foregroundStyle(.secondary).accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    /// One row per problem, with its fix. First checks still under way aren't a problem.
    @ViewBuilder private func fix(_ problem: ProtectionReport.Problem) -> some View {
        switch problem {
        case .checking:
            EmptyView()
        case .needsPermission(let browser):
            FixRow(text: "\(browser.name) needs your permission.") {
                Button("Allow…") { protection.requestPermission(browser) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Allow Clearpath to check \(browser.name)")
            }
        case .denied(let browser):
            FixRow(text: "\(browser.name)’s permission is off.") {
                Button("Open Settings…", action: protection.openAutomationSettings)
                    .accessibilityLabel("Open Automation settings for \(browser.name)")
            }
        case .notKeptRunning:
            // Outside Applications the fix is moving there, which Settings offers.
            FixRow(text: problem.message) { if quit == nil { KeepRunningButton(short: true) } }
        default:
            FixRow(text: problem.message) { EmptyView() }
        }
    }

    /// An old community list still blocks everything on it, so it doesn't make protection incomplete.
    private var staleList: String? {
        guard let list = protection.communityList, list.isStale(at: .now) else { return nil }
        // A date in the future comes from a clock that was wrong, so it isn't shown.
        let since = list.lastSuccess > .now ? "recently"
            : "since \(list.lastSuccess.formatted(date: .abbreviated, time: .omitted))"
        return "The community blocklist hasn’t updated \(since). Newer sites on it aren’t blocked."
    }

    /// A row that opens a window, with the number of pending removals when there are any.
    private func destination(_ title: String, icon: String, pending: Int? = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
                Text(title)
                Spacer()
                if pending != 0 {
                    Text(pending.map { "\($0) pending" } ?? "Unavailable")
                        .font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

/// The menu-bar mark: a path through a shield when protection is on, otherwise a shield with "!"
/// (or "?" while checking). Drawn as a template image so the menu bar tints it.
func shieldImage(for report: ProtectionReport) -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
        guard let context = NSGraphicsContext.current else { return false }
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        if let symbol = NSImage(systemSymbolName: report.isOn ? "shield.fill" : "shield",
                                accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let size = symbol.size
            symbol.draw(in: NSRect(x: (18 - size.width) / 2, y: (18 - size.height) / 2,
                                   width: size.width, height: size.height),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if report.isOn {
            context.compositingOperation = .destinationOut
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 10, y: 3))
            path.curve(to: NSPoint(x: 10, y: 9), controlPoint: NSPoint(x: 2, y: 6))
            path.curve(to: NSPoint(x: 7, y: 15), controlPoint: NSPoint(x: 16, y: 11))
            path.lineWidth = 1.4
            path.stroke()
        } else {
            let mark = NSAttributedString(string: report.isChecking ? "?" : "!", attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold), .foregroundColor: NSColor.black,
            ])
            let size = mark.size()
            mark.draw(at: NSPoint(x: (18 - size.width) / 2, y: (18 - size.height) / 2))
        }
        return true
    }
    image.isTemplate = true
    return image
}
