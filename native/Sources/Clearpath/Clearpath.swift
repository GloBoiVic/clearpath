import AppKit
import ClearpathBrowser
import SwiftUI

struct Panel: View {
    @ObservedObject var protection: ProtectionModel
    @ObservedObject var siteBlocks: SiteBlockModel
    let openBlockSite: () -> Void
    let openBlockedSites: () -> Void
    let openPartners: () -> Void
    let openSettings: () -> Void
    /// Only before Clearpath is in Applications. From there macOS opens it again, so quitting is no
    /// way out: Leave Clearpath is.
    let quit: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Clearpath").font(.headline)
            HStack(spacing: 8) {
                Image(systemName: protection.report.isOn ? "checkmark.shield" : "exclamationmark.shield")
                    .foregroundStyle(protection.report.isOn ? Color.green : Color.orange)
                Text(protection.report.headline)
            }
            .font(.system(size: 17, weight: .semibold))
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            // Outside Applications the fix is moving there, which Settings offers.
            if protection.report.problems.contains(.notKeptRunning), quit == nil { KeepRunningButton() }
            // Status rows are content: an inset group on a solid background inside the glass panel.
            RowGroup {
                ForEach(Browser.supported, id: \.bundleIdentifier) { browser in
                    BrowserRow(browser: browser, status: protection.browsers[browser], protection: protection)
                }
                destination("Pending removals", icon: "tray", value: siteBlocks.pendingCount.map(String.init) ?? "Unavailable",
                            action: openBlockedSites)
            }
            Divider()
            Button(action: openBlockSite) {
                Label("Block a site", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            destination("Blocked sites", icon: "globe", action: openBlockedSites)
            destination(PartnerCopy.bundled?[.partners] ?? "Partners", icon: "person.2", action: openPartners)
            destination("Settings", icon: "gearshape", action: openSettings)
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

    /// Problems the browser rows don't already show, and an old community list. That one still
    /// blocks everything on it, so it doesn't make protection incomplete.
    private var notes: [String] {
        let problems = protection.report.problems.compactMap { problem in
            switch problem {
            case .checking, .needsPermission, .denied: return nil as String?
            default: return problem.message
            }
        }
        guard let list = protection.communityList, list.isStale(at: .now) else { return problems }
        // A date in the future comes from a clock that was wrong, so it isn't shown.
        let since = list.lastSuccess > .now ? "recently"
            : "since \(list.lastSuccess.formatted(date: .abbreviated, time: .omitted))"
        return problems + ["The community blocklist hasn’t updated \(since). Newer sites on it aren’t blocked."]
    }

    /// A row that opens a window, with an optional trailing value before its chevron.
    private func destination(_ title: String, icon: String, value: String? = nil,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
                Text(title)
                Spacer()
                if let value { Text(value).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }.contentShape(Rectangle())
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
