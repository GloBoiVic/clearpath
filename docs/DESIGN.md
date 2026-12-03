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

Use the system font throughout. Give the protection headline semibold weight and secondary values regular weight. Start the popover at 320 pt wide with 16 pt side insets. Use 8 pt between a symbol and its label and 12 pt between groups. Allow long status text to wrap. Use the system popover shadow, one separator between status and actions, and one above **Quit Clearpath**.

## App icon

The Finder icon uses a white shield with a winding blue path on a rounded blue tile. The app bundle uses `app/AppIcon.icns`.

## Menu-bar panel

The menu-bar mark is a monochrome path inside a shield when protection is on, and an empty shield with **!** when it isn't (**?** while the first checks run). Give it an accessibility label with the headline. The panel opens with **Clearpath**, then **Protection is on** with a green check when every open supported browser is being checked and the community list has loaded. Otherwise it shows **Protection is incomplete** in orange, or **Checking protection…** at launch. Problems the browser rows don't show appear as secondary text below the headline, for example **Firefox is open, and Clearpath can’t check it.** When macOS can't say which apps are browsers, the line is **Clearpath can’t tell which browsers are open.** An installed browser that isn't open never changes the headline.

Below the headline come one status row each for **Safari**, **Chrome**, **Brave**, **Edge** and **Vivaldi**, then **Pending removals**. A browser row shows **Protected**, **Not open**, **Not installed**, **Checking…** or **Can’t check**. When the browser needs permission it shows an **Allow…** button instead; when the permission is off it shows **Open Settings…**. Place **Block a site** directly below the divider, followed by **Blocked sites**, **Partners**, **Set up protection** and, when running from Applications, **Leave Clearpath**. A second divider separates **Quit Clearpath**, the last row, with a power symbol and a trailing secondary **⌘Q**. It has no chevron, since it opens nothing. ⌘Q also quits while the panel or a Clearpath window is focused.

The panel opens just below the menu bar with its left edge at the shield, so it extends to the right. When there is no room on the right, it flips so its right edge meets the shield's right edge, and it always stays on the icon's screen. It has no arrow and uses the popover material. Clicking outside it or pressing Escape closes it.

Use words and symbols together for status. Keep browsing history, blocked-attempt counts and pause controls out of every view.

## Block page

A blocked tab shows a static page bundled with the app, `app/blocked.html`: **Blocked by Clearpath** and **This site is on your block list.**, centred, in the system font, following light and dark appearance. It never shows or carries the blocked address. Brave's Tor windows refuse local pages, so there the tab shows Brave's own **This page has been blocked by Brave** error instead; the blocked site is still gone.

## Screens

| Job | Surface |
|---|---|
| Install, open at login, browser permissions, community list | Setup window |
| Check protection, add a site, see pending removals | Menu-bar panel |
| Manage blocks and request removals | Blocked-sites window |
| Pair with the partner service, invite, change and remove partners | Partner settings window and Setup → Partners |
| Leave Clearpath | Uninstall window |

~~~mermaid
flowchart LR
    Setup --> Panel[Menu-bar panel]
    Panel --> Add[Block a site]
    Panel --> Sites[Blocked sites]
    Panel --> Partners[Partner settings]
    Panel --> Uninstall
~~~

Setup, Block a site, Blocked sites, Partner settings and Leave Clearpath open as their own windows. Cmd-W closes them. Escape does nothing there and makes no sound, as in other Mac settings windows.

### Site blocks

**Block a site** opens a grouped form with a domain field and one-click shortcuts. Reddit, X and Tumblr appear under **Mixed sites**. Brave Search and Startpage appear under **Other search engines**. Each shortcut shows the domain it covers. Show the result of the addition beside the field and mark saved shortcuts as **Added**.

**Blocked sites** lists removal requests, the user's custom blocks, active adult list rules and any exceptions to the adult list. Each active rule can be selected for **Request removal**. Show **Requested** on a rule with a pending request. Before pairing, a pending request shows **Applies** with the date and time its seven days end. Once paired, it shows **Waiting for a partner**, or **Waiting to reach the partner service** until the service has it; a denied one shows **Denied, still blocked**, and a request cancelled by pairing shows **Cancelled when you paired**. An applied one shows **Removed**. When the service says it doesn't have the request, it shows **The partner service doesn’t have this request**, and when the service has its id for another site, **The partner service has this request for another site**. Those two show a borderless **Close request** button at the end of the row; a closed one shows **Closed, still blocked**, and the line below the list says **Closed the request for** the site, **It stays blocked, and you can request removal again.** If the request can no longer be closed, it says **This request can’t be closed.** After **Request removal**, the line below the list says what happens next: **It applies in seven days.** before pairing, and **Your partners decide, or it applies after seven days with no answer.** once paired, or that Clearpath will send it when it can reach the service. The panel's **Pending removals** count reflects requests that haven't applied, been denied, been cancelled or been closed. Refresh the rules when the window opens and after a successful change.

### Setup

Use native grouped sections for **Clearpath**, **Browsers**, **Community blocklist** and **Partners**.

- **Clearpath.** Outside Applications it explains that Clearpath runs from Applications and opens at login without an administrator password, and offers **Move to Applications**. In Applications it shows **Open at login** with **Turn on open at login**, or **Open Login Items Settings** when macOS needs approval.
- **Browsers.** The same rows as the panel. A footer says which browsers Clearpath checks, including private windows and Brave's Tor windows, and that a blocked site can show for a moment first. It says Firefox, Arc, Opera and other browsers aren't checked and make protection incomplete while open, and that addresses are never saved or sent.
- **Community blocklist.** Shows when the list last updated and its version, or that it hasn't loaded and only the user's sites are blocked until it does. **Try again** appears when it hasn't loaded or the last update failed.
- **Partners.** See [Partner screens](#partner-screens).

### Uninstall window

**Leave Clearpath** explains what uninstall removes and shows the exact confirmation sentence, **I understand I am removing Clearpath**, above the text input. Show the 60-second countdown when the sentence matches and reset it when the text changes. Enable **Uninstall now** when the countdown finishes. Show progress and any step the user must finish by hand in the window. Confirm completion before quitting.

While paired, add one line below the explanation: *Clearpath will also tell your partner service. It emails any partners you have that Clearpath was removed, and closes open requests.* The completion alert, or the steps left by hand, then adds *Your partner service was told and will email any partners you have.* or *Clearpath couldn’t tell your partner service. If you have partners, they’ll hear after 24 hours without a check-in.* Without a pairing, the window and alert say nothing about partners.

## Partner screens

The copy is in `clearpath/partner-copy.json`, which the build bundles with the app. Partner state never changes the shield or the panel's headline.

- **Pairing.** Before the app is paired, Partner settings shows one **Partner service** section and Setup → Partners shows the same fields above the solo warning: an explanation, a secure **Pairing code** field and **Connect**. A code that isn't valid, is refused or can't be checked shows its own line under the field and saves nothing. Once paired, the fields don't appear again.
- **Unavailable.** When the service can't be reached, refuses the pairing or answers unexpectedly, the section shows **Partner service unavailable** with an orange warning symbol, one line on why, and **Refresh**. No partner sections are shown empty.
- **Email not going out.** When the service says its email isn't going out, Partner settings shows a **Partner service** section above the partners, and Setup → Partners shows the same lines above its rows: **Partner email isn’t going out** with an orange warning symbol, then one line on why. When sending fails it says the service can't send email right now, that invitations, requests and alerts are waiting unsent, that a request's seven days start only once its email is sent, and that the service's log says why. Without an email account it says so in the same way. Nothing shows while email is going out.
- **Setup → Partners** repeats the Partner settings rows for each role, then **A backup partner is strongly recommended.** and the solo warning: **Without a partner, nobody is told when you remove a block or undo Clearpath. You can undo Clearpath without anyone knowing.** With no invited or accepted partner, **Finish setup** stays disabled until the user checks **I understand I can undo Clearpath without anyone knowing**.
- **Partner settings** has grouped sections for **Primary partner** and **Backup partner**, with a labeled email input and an invitation status. Use **Send invitation** for an empty slot and **Replace invitation** for an unaccepted invite. Accepted slots show their status and address, a **New partner email** input, **Request change** with **Request removal** beside it, and **Changing or removing an accepted partner needs approval from the other partner or the one being replaced or removed, or 7 days with no answer. That partner is told.** A pending request shows **Change requested** or **Removal requested**; a denied one shows **Change denied** or **Removal denied**. **Request removal** first asks **Request removal of this partner?** in a confirmation dialog: **Your partners are emailed now to approve it, and you can't take the request back. Nobody is invited in their place.** When no other partner has accepted, the dialog adds the solo warning. Its **Request removal** button is destructive.
- **Quit notice.** When the user quits Clearpath while paired, each accepted partner gets **Clearpath was quit**: *Clearpath was quit. It normally opens again at the next login. If it hasn't checked in for 24 hours, you'll get another email. Please check in with the person you support.* Quitting shows nothing more in the app.
- **Emails and pages.** A removal email includes the requested site and the decision deadline. Its link opens a confirmation page with the site and **Approve** and **Deny**. A partner-change email names the role and both addresses, and its link opens **Review partner change**. A partner-removal email names the role and the partner's address and says nobody takes their place, and its link opens **Review partner removal**. The invitation page offers **Accept invitation** without an account. A used, invalid or expired link shows **This request is no longer available.** When the service is too busy to take a partner's answer, or the decision page can't check its link for any other reason, the page shows **Clearpath is busy right now. Open the link in your email again in a few minutes.**

## Main screen

Menu-bar panel. SwiftUI screen in `native/Sources/Clearpath/Clearpath.swift`.

## Decisions

Who decided and when is recorded in the pull requests with the [`decision` label](https://github.com/GloBoiVic/clearpath/pulls?q=label%3Adecision).

| Decision | Why |
|---|---|
| Clearpath identity, native controls and path-in-a-shield mark | Recognizable in the menu bar and familiar to operate |
| Blue Finder icon with a winding path through a white shield | Carries the menu-bar mark into the app icon |
| Control Center and System Settings references, comfortable density | Protection, partner status and the primary action are visible at a glance |
| System appearance and accent | Respects the Mac’s preferences |
| Initial dimensions and reference colors | Gives the first SwiftUI panel measurable starting values |
| Pairing fields, the unavailable state and the panel's **Partners** row, as written above and in `clearpath/partner-copy.json` | Pairs once without showing the owner key, and says plainly when the service can't be used instead of showing empty sections |
| Setup Partners section, solo warning and acknowledgement, partner change and removal controls, and partner-change and partner-removal email copy, as written above and in `clearpath/partner-copy.json` | Finishes setup with or without a partner and changes or removes an accepted partner through approval |
| Panel opens below the menu bar, extending right from the shield, and flips left near the screen edge | Opens beside the shield rather than straight down, without covering the menu bar |
| Settings windows close with Cmd-W, not Escape, and Escape is silent | Follows the Mac convention and avoids losing half-typed text |
| **Clearpath was quit** email copy, as written above and in `clearpath/partner-copy.json` | Tells partners at once without alarming them, and says the 24-hour alert still follows |
| A visible **Quit Clearpath** row at the bottom of the panel | Hiding Quit protects nothing, since the user can stop Clearpath in other ways, and an owner who can't find Quit can't update the app safely |
| Browser status rows, **Protection is incomplete**, the problem lines in `native/Sources/ClearpathBrowser/Protection.swift`, the setup sections and the Leave Clearpath text above | Status for browser automation says per browser what is protected and how to fix what isn't |
