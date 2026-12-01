---
name: Clearpath
description: A quiet, familiar macOS utility with comfortable spacing.
colors:
  ground: "#F5F5F7"
  ground-dark: "#242426"
  ink: "#19191B"
  ink-dark: "#F5F5F7"
  text: "#303033"
  text-dark: "#E5E5E7"
  muted: "#5B5B60"
  muted-dark: "#B8B8BE"
  rule: "#D3D3D8"
  rule-dark: "#49494E"
  accent: "#005CC5"
  accent-dark: "#77B7FF"
  healthy: "#20733D"
  healthy-dark: "#75DC93"
  attention: "#914600"
  attention-dark: "#FFB765"
typography:
  display: {fontFamily: "macOS system", fontSize: 17, fontWeight: 600}
  body: {fontFamily: "macOS system", fontSize: 13, lineHeight: 1.4}
  label: {fontFamily: "macOS system", fontSize: 13}
  data: {fontFamily: "macOS system", fontSize: 13}
spacing: {xs: 4pt, sm: 8pt, md: 12pt, lg: 16pt, xl: 24pt}
rounded: {sm: 6pt, md: 10pt}
components:
  primary-action: "Native prominent button, system accent"
  status-row: "Leading symbol and label, trailing value"
  navigation-row: "Leading symbol, destination title and disclosure chevron"
---

# Clearpath design system

## Appearance and layout

Clearpath feels quiet, familiar and reassuring. The menu-bar panel takes its status rows from Control Center. Setup and settings use the labeled groups found in System Settings. Follow the Mac’s light or dark appearance and accent preference. The hex pairs above are solid reference colors. Use native semantic colors, popover material, button styling and system accessibility settings at runtime.

Use the system font throughout. Give the protection headline semibold weight and secondary values regular weight. Start the popover at 320 pt wide with 16 pt side insets. Use 8 pt between a symbol and its label and 12 pt between groups. Allow long status text to wrap. Use the system popover shadow and one separator between status and actions.

## App icon

The Finder icon uses a white shield with a winding blue path on a rounded blue tile. The app bundle uses `app/AppIcon.icns`.

## Menu-bar panel

The menu-bar mark is a monochrome path inside a shield when protection is on, and an empty shield with **!** when it isn't (**?** while the first checks run). Give it an accessibility label with the headline. The panel opens with **Clearpath**, then **Protection is on** with a green check when every open supported browser is being checked and the community list has loaded. Otherwise it shows **Protection is incomplete** in orange, or **Checking protection…** at launch. Problems the browser rows don't show appear as secondary text below the headline, for example **Firefox is open, and Clearpath can’t check it.**

Below the headline come one status row each for **Safari**, **Chrome** and **Brave**, then **Pending removals**. A browser row shows **Protected**, **Not open**, **Not installed**, **Checking…** or **Can’t check**. When the browser needs permission it shows an **Allow…** button instead; when the permission is off it shows **Open Settings…**. Place **Block a site** directly below the divider, followed by **Blocked sites**, **Set up protection** and, when running from Applications, **Leave Clearpath**.

The panel opens just below the menu bar with its left edge at the shield, so it extends to the right. When there is no room on the right, it flips so its right edge meets the shield's right edge, and it always stays on the icon's screen. It has no arrow and uses the popover material. Clicking outside it or pressing Escape closes it.

Use words and symbols together for status. Keep browsing history, blocked-attempt counts and pause controls out of every view.

## Block page

A blocked tab shows a static page bundled with the app, `app/blocked.html`: **Blocked by Clearpath** and **This site is on your block list.**, centred, in the system font, following light and dark appearance. It never shows or carries the blocked address.

## Screens

| Job | Surface |
|---|---|
| Install, open at login, browser permissions, community list | Setup window |
| Check protection, add a site, see pending removals | Menu-bar panel |
| Manage blocks and request removals | Blocked-sites window |
| Leave Clearpath | Uninstall window |

~~~mermaid
flowchart LR
    Setup --> Panel[Menu-bar panel]
    Panel --> Add[Block a site]
    Panel --> Sites[Blocked sites]
    Panel --> Uninstall
~~~

Setup, Block a site, Blocked sites and Leave Clearpath open as their own windows. Cmd-W closes them. Escape does nothing there and makes no sound, as in other Mac settings windows.

### Site blocks

**Block a site** opens a grouped form with a domain field and one-click shortcuts. Reddit, X and Tumblr appear under **Mixed sites**. Brave Search and Startpage appear under **Other search engines**. Each shortcut shows the domain it covers. Show the result of the addition beside the field and mark saved shortcuts as **Added**.

**Blocked sites** lists removal requests, the user's custom blocks, active adult list rules and any exceptions to the adult list. Each active rule can be selected for **Request removal**. Show **Requested** on a rule with a pending request. A pending request shows **Applies** with the date and time its seven days end, and an applied one shows **Removed**. The panel's **Pending removals** count reflects requests that haven't applied. Refresh the rules when the window opens and after a successful change.

### Setup

Use native grouped sections for **Clearpath**, **Browsers** and **Community blocklist**.

- **Clearpath.** Outside Applications it explains that Clearpath runs from Applications and opens at login without an administrator password, and offers **Move to Applications**. In Applications it shows **Open at login** with **Turn on open at login**, or **Open Login Items Settings** when macOS needs approval.
- **Browsers.** The same rows as the panel. A footer says which browsers Clearpath checks and that a blocked site can show for a moment first. It says Firefox and other browsers aren't checked, Brave's Tor windows haven't been verified, and addresses are never saved or sent.
- **Community blocklist.** Shows when the list last updated and its version, or that it hasn't loaded and only the user's sites are blocked until it does. **Try again** appears when it hasn't loaded or the last update failed.

### Uninstall window

**Leave Clearpath** explains what uninstall removes and shows the exact confirmation sentence, **I understand I am removing Clearpath**, above the text input. Show the 60-second countdown when the sentence matches and reset it when the text changes. Enable **Uninstall now** when the countdown finishes. Show progress and any step the user must finish by hand in the window. Confirm completion before quitting.

## Parked: partner screens

Partner accountability is parked until Victor restarts it, and the app has no partner screens. When it resumes ([#88](https://github.com/GloBoiVic/clearpath/issues/88)), the approved design is the one below, with the copy in `clearpath/partner-copy.json`.

- **Setup → Partners** repeats the Partner settings rows for each role, then **A backup partner is strongly recommended.** and the solo warning: **Without a partner, nobody is told when you remove a block or undo Clearpath. You can undo Clearpath without anyone knowing.** With no invited or accepted partner, **Finish setup** stays disabled until the user checks **I understand I can undo Clearpath without anyone knowing**.
- **Partner settings** has grouped sections for **Primary partner** and **Backup partner**, with a labeled email input and an invitation status. Use **Send invitation** for an empty slot and **Replace invitation** for an unaccepted invite. Accepted slots show their status and address, a **New partner email** input, **Request change**, and **Changing an accepted partner needs approval from the other partner or the one being replaced, or 7 days with no answer. The replaced partner is told.** A pending request shows **Change requested**; a denied one shows **Change denied**.
- **Emails and pages.** A removal email includes the requested site and the decision deadline. Its link opens a confirmation page with the site and **Approve** and **Deny**. A partner-change email names the role and both addresses, and its link opens **Review partner change**. The invitation page offers **Accept invitation** without an account. A used, invalid or expired link shows **This request is no longer available.**

## Main screen

Menu-bar panel. SwiftUI screen in `native/Sources/Clearpath/Clearpath.swift`. Approved by Victor on 2026-11-21. Victor approved the visual direction of the light and dark mockup on 2026-11-21.

## Decisions

| Decision | Made by | Why |
|---|---|---|
| Clearpath identity, native controls and path-in-a-shield mark | Victor accepted the recommendation | Recognizable in the menu bar and familiar to operate |
| Blue Finder icon with a winding path through a white shield | Victor approved on 2026-11-21 | Carries the approved menu-bar mark into the app icon |
| Control Center and System Settings references, comfortable density | Victor accepted the recommendation | Protection, partner status and the primary action are visible at a glance |
| System appearance and accent | Victor accepted the recommendation | Respects the Mac’s preferences |
| Initial dimensions and reference colors | Agent | Gives the first SwiftUI panel measurable starting values |
| Setup Partners section, solo warning and acknowledgement, partner change controls, and partner-change email copy, as written above and in `clearpath/partner-copy.json` | Victor approved as drafted on 2026-11-25 | Finishes setup with or without a partner and changes an accepted partner through approval |
| Panel opens below the menu bar, extending right from the shield, and flips left near the screen edge | Victor chose on 2026-11-22 | Opens beside the shield rather than straight down, without covering the menu bar |
| Settings windows close with Cmd-W, not Escape, and Escape is silent | Victor decided on 2026-11-22 | Follows the Mac convention and avoids losing half-typed text |
| **Protection is on through your VPN** and **Your VPN is bypassing Clearpath** with its note (#76) | Victor approved the exact text on 2026-11-26 | Retired with DNS filtering on 2026-11-29: browser automation works the same with or without a VPN |
| Browser status rows, **Protection is incomplete**, the problem lines in `native/Sources/ClearpathBrowser/Protection.swift`, the setup sections and the Leave Clearpath text above | Agent, 2026-11-29; Victor reviews them with the migration PR | Status for browser automation says per browser what is protected and how to fix what isn't |

Approved by Victor on 2026-11-21.
