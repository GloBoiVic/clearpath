---
name: Clearpath
description: A quiet, familiar macOS 26 utility. Liquid Glass on the controls, solid content underneath, one job per window.
platform: "macOS 26 or later, Liquid Glass"
colors:
  # The app uses the native semantic colors. The hex pairs are reference values
  # for the web pages (block page, partner pages) and mockups. They are chosen
  # for contrast, so mockups differ slightly from the app's system colors.
  text: {native: labelColor, light: "#19191B", dark: "#F5F5F7"}
  secondary-text: {native: secondaryLabelColor, light: "#5B5B60", dark: "#B8B8BE"}
  separator: {native: separatorColor, light: "#D3D3D8", dark: "#49494E"}
  content-background: {native: "windowBackgroundColor, grouped form background", light: "#F5F5F7", dark: "#242426"}
  accent: {native: controlAccentColor, light: "#005CC5", dark: "#77B7FF"}
  healthy: {native: systemGreen, light: "#20733D", dark: "#75DC93"}
  attention: {native: systemOrange, light: "#914600", dark: "#FFB765"}
materials:
  glass: "System Liquid Glass, regular variant, on the controls layer only"
  content: "Solid system backgrounds for lists, status rows, fields and text"
typography:
  setup-title: {fontFamily: "macOS system", fontSize: 20, fontWeight: 700}
  display: {fontFamily: "macOS system", fontSize: 17, fontWeight: 600}
  body: {fontFamily: "macOS system", fontSize: 13, lineHeight: 1.4}
  label: {fontFamily: "macOS system", fontSize: 13}
  data: {fontFamily: "macOS system", fontSize: 13}
  web-body: {fontFamily: "system-ui", fontSize: 17, lineHeight: 1.45}
  web-title: {fontFamily: "system-ui", fontSize: 28, fontWeight: 700}
spacing: {xs: 4pt, sm: 8pt, md: 12pt, lg: 16pt, xl: 24pt}
rounded: {group: 12pt, glass: "system shapes (capsule buttons, concentric corners)"}
components:
  primary-action: "One prominent glass button per screen, system accent"
  shield: "The large shield mark: path when on, ! when incomplete, ? while checking"
  status-row: "Leading symbol and label, trailing status word, on a solid background"
  navigation-row: "Leading symbol, destination title and disclosure chevron"
  info-button: "ⓘ opens reference text in a popover; the text keeps its meaning"
  sheet: "One task, its fields, errors under each field, Cancel and the action"
---

# Clearpath design system

This document describes the design every Clearpath screen follows. Interface pull requests bring screens into line with it one at a time, and until a screen's pull request merges the app can still show that screen's earlier layout. Each screen's description below is what it should do.

## Principles

Clearpath feels quiet, familiar and reassuring. The menu-bar panel takes its groups and rows from Control Center. Settings follow System Settings and the standard Mac settings window.

- **One job per window, one obvious next step.** The main button is the next step. Everything else is secondary.
- **Status, tasks and reference are separate.** Status (is it working?) is short and at the top. Tasks (do something) get their own step or sheet. Reference (how it works) sits behind an **ⓘ** button: the text keeps its meaning but isn't shown all the time.
- **An error appears under the thing it's about,** never in a shared line at the bottom of a window.
- **Honesty.** No screen says protected unless the shield says **Protection is on**. "Setup complete" never stands in for "protected". When Clearpath can't confirm protection, it says it isn't protected.
- **Words and symbols together for status.** Color is a third cue, never the only one.
- Keep browsing history, blocked-attempt counts and pause controls out of every view.

## Liquid Glass and materials

Clearpath targets macOS 26 and later, with one look and no fallback for older systems. Most of Liquid Glass comes from building with the macOS 26 controls: buttons, toolbars, tabs, sheets and grouped forms take the new shapes and materials without custom work. Start there before drawing anything custom.

**Two layers.**

- **Controls layer: glass.** Things that float above content: the menu-bar panel's surface, the Settings toolbar and its tabs, the setup assistant's **Back**/**Continue** bar, and prominent buttons. Use the system glass (the regular variant) through native controls and button styles. Group neighbouring glass elements in one glass container, so glass never sits on glass.
- **Content layer: solid.** Lists, status rows, grouped forms, text fields, sheets' bodies and explanatory text sit on solid system backgrounds, so text stays readable over any wallpaper. Inside the glass panel, the status rows sit in an inset group with a solid background.

**Color on glass.** Don't tint glass, except the system accent on a prominent button. Status colors never tint a surface. On glass, color goes on the symbol and words use the label colors. In rows on solid backgrounds, a status word may take its status color when it keeps at least 4.5:1 contrast in both appearances; otherwise it uses the label color and the symbol carries the color.

**Reduce Transparency.** Native glass becomes frosted and far more opaque on its own; check readability there rather than assuming it. Any custom surface reads the setting and uses a solid window background instead. Nothing is readable only through translucency.

**Increase Contrast.** Use the system's high-contrast colors and borders, which native controls apply on their own. Custom separators and outlines use `separatorColor`, never a fixed hex. Status still reads from symbol and word with no color at all.

**Reduce Motion.** Glass transitions and morphing come from the system and follow the setting. Clearpath's one animation of its own, the shield's path (see [The shield](#the-shield)), is off.

**Checks.** Every interface pull request is checked in light and dark appearance, with **Reduce Transparency** on, with **Increase Contrast** on, and with the **Tinted** Liquid Glass appearance where the system offers it.

### Colors

Follow the Mac's light or dark appearance and accent preference. The app uses native semantic colors: `labelColor` and `secondaryLabelColor` for text, `separatorColor` for rules, `controlAccentColor` for the prominent action, `systemGreen` for healthy and `systemOrange` for attention, and the system window and grouped-form backgrounds for content. The hex pairs in the front matter aren't used in the app. They are the reference values for the block page, the partner pages and mockups, where native colors don't exist.

### Typography

Use the system font throughout. Give the protection headline semibold weight at 17 pt and secondary values regular weight. Under the large shield in setup it is bold at 20 pt. Counts in **Blocked sites** are bold at 22 pt. Body, labels and data are 13 pt; the words under the panel's browser icons and its answer line are 11 pt, or 10 pt with five browsers. Allow long status text to wrap. The web pages use the system font at 17 px, with 28 px bold titles.

### Spacing and shape

Use the spacing scale in the front matter. Use 8 pt between a symbol and its label, 12 pt between groups and 16 pt side insets. Navigation rows are about 30 pt tall. Inset groups have 12 pt corners and the light gray fill of the groups in Settings, over a solid color in the glass panel, with an outline only under **Increase Contrast**. Glass buttons and surfaces take the system's shapes: capsule buttons and corners concentric with their window, not fixed radii. The menu-bar panel is the exception: it is its own borderless window, so its glass sets the shape, with 16 pt corners.

## App icon

The Finder icon uses a white shield with a winding blue path on a rounded blue tile. The app bundle uses `app/AppIcon.icns`. The partner pages show the same icon at the top.

## The shield

The large shield leads the panel, the update screen and setup's **Done** step. It is the app icon's shield, drawn by the app: blue with the white winding path when protection is on, orange with **!** when it is incomplete, and gray with **?** while checking. The headline beside or under it always says the same in words, and VoiceOver reads the headline, not the shield. On the update screen the blue shield stands for the app and says nothing about protection.

**Its one animation.** When protection comes on, the path draws itself once, in about a second. Protection usually comes on while the panel is closed, so the path then draws the next time the panel opens. In setup it draws when the shield appears. Under **Reduce Motion** the path is simply there. Nothing else in Clearpath animates by itself.

## Screens

| Job | Surface |
|---|---|
| Check protection, block a site, see pending removals | Menu-bar panel |
| First-run install, browsers, mixed sites, partners | Setup assistant |
| Keeping Clearpath running, community list, version, browsers, partners, leaving | Settings window (General, Browsers, Partners) |
| Check a site, see how much is blocked, request and follow removals, block a list or a mixed site | Blocked sites window |
| Leave Clearpath | Leave Clearpath window, opened from Settings → General |
| Partners accept invitations and decide requests | Partner service web pages |

~~~mermaid
flowchart LR
    Launch["First launch"] --> Setup["Setup assistant"]
    Panel["Menu-bar panel"] --> Sites["Blocked sites"]
    Panel -->|"Partners: opens the Partners tab"| Settings["Settings: General, Browsers, Partners"]
    Panel -->|"Settings, setup finished"| Settings
    Panel -->|"Settings, setup not finished"| Setup
    Panel -->|"Settings, after a partly failed leave"| Leave
    Settings -->|"General: Leave Clearpath…"| Leave["Leave Clearpath"]
    Settings -->|"Partners: Finish partner setup"| Setup
~~~

The setup assistant, Settings, Blocked sites and Leave Clearpath open as their own windows. Cmd-W closes them. Escape does nothing there and makes no sound, as in other Mac settings windows. The Settings window can always be reached through the panel's **Partners** row, even before setup is finished, and so can **Leave Clearpath…** in it when Clearpath runs from Applications.

## Menu-bar panel

The menu-bar mark is a monochrome path inside a shield when protection is on, and an empty shield with **!** when it isn't (**?** while the first checks run). Give it an accessibility label with the headline.

The panel is a glass surface. The answer comes first: the large shield, the headline and one sentence.

- **Protection is on**, when every open supported browser is being checked, the community list has loaded and macOS will reopen Clearpath. The sentence names the browsers being checked, such as **Safari and Edge are being checked.**, or says **No supported browser is open.**
- **Protection is incomplete** otherwise, with how many things need the user, such as **Two things need you.**
- **Checking protection…** at launch, with no sentence.

**One row per problem** follows, each with an orange symbol, one line and its fix when Clearpath has one: **Allow…** for a browser's permission, **Open Settings…** when the permission is off, **Try again** when the community list hasn't loaded, and **Turn on** or **Turn on…** (which opens Login Items) when Clearpath won't reopen if it's quit. **Allow…** is prominent. A problem the user fixes elsewhere has no button, for example **Firefox is open, and Clearpath can’t check it.** and **Clearpath can’t tell which browsers are open.** When the community list hasn't updated for three weeks, a line without a symbol says since when and that newer sites on it aren't blocked; the headline doesn't change.

**Browsers** sit in one group: the icon macOS shows for each installed supported browser, a green check or orange **!** badge, the name and a status word: **Protected**, **Not open**, **Checking…** or **Not checked**. A browser that isn't open is dimmed and never changes the headline. Browsers that aren't installed are left out. One or two browsers stand side by side with their words beside the icon; from three on, the words go below. Clearpath carries no browser logos of its own.

**Blocking a site** happens in place: a field, **Block a site, like example.org**, with a round **+** button. The answer shows under it, such as **example.net is blocked.**, and goes when the panel closes.

Navigation rows follow: **Blocked sites**, with the number of open removal requests such as **1 pending** when there are any, **Partners**, which opens **Settings → Partners**, and **Settings**. Until setup is finished, **Settings** opens the setup assistant. When Leave Clearpath left steps for the user, it opens those steps. **Leave Clearpath** isn't in the panel. Once Clearpath is in Applications there is no Quit, since it would only reopen. Before that, a divider separates **Quit Clearpath**, the last row, with a power symbol and a trailing secondary **⌘Q**.

```
┌────────────────────────────────────┐
│ ┌──┐  Protection is on             │
│ │ S│  Safari and Edge are being    │
│ └\/┘  checked.                     │
│ ┌────────────────────────────────┐ │
│ │  [S]✓    [C]     [B]     [E]✓  │ │
│ │ Safari  Chrome  Brave   Edge   │ │
│ │Protected Not    Not   Protected│ │
│ │          open   open           │ │
│ └────────────────────────────────┘ │
│ ( Block a site, like example.org + )│
│   ✓ example.net is blocked.        │
│   Blocked sites       (1 pending) ›│
│   Partners                        ›│
│   Settings                        ›│
└────────────────────────────────────┘
```

Start the panel at 320 pt wide with 16 pt side insets. It opens just below the menu bar with its left edge at the shield, so it extends to the right. When there is no room on the right, it flips so its right edge meets the shield's right edge, and it always stays on the icon's screen. It has no arrow and uses the system shadow. Clicking outside it or pressing Escape closes it.

## Block page

A blocked tab shows a static page bundled with the app, `app/blocked.html`: **Blocked by Clearpath** and **This site is on your block list.**, centred, in the system font, following light and dark appearance. It never shows or carries the blocked address. Liquid Glass doesn't apply to it. Brave's Tor windows refuse local pages, so there the tab shows Brave's own **This page has been blocked by Brave** error instead; the blocked site is still gone.

## Setup assistant

First run uses a short assistant: one fixed-size window, about 560 pt wide, with no scrolling. Its title is **Set up Clearpath**, and dots at the end of the title bar show the step, counting only the steps this run shows. VoiceOver reads them as **Step 2 of 5** and announces each new step. A run with one step has no dots. At the bottom, **Back** and the step's next action are glass buttons grouped in one glass container, with no bar behind them, so glass never sits on glass. The steps are **Install**, **Browsers**, **Sites**, **Partners** and **Done**. The assistant skips steps that are already done, for example after an update, so it can open straight on **Done**.

**Install.** Skipped when Clearpath runs from Applications and macOS keeps it running. Outside Applications it says Clearpath opens at login from there and reopens if it's quit, and that no administrator password is needed, with **Move to Applications**. After the move, Clearpath reopens from Applications and goes to **Browsers**. When an older Clearpath is there, the window is titled **Update Clearpath** and shows the large shield, **A newer Clearpath is ready**, both versions as **0.2.80 → 0.2.96**, that sites, requests and partners stay, and that partners get one email, with **Update** and **Not now**, which closes the window. When the installed Clearpath is running, this copy also quits; otherwise it keeps running, so the Mac stays protected. When the installed one is newer, it says so, with **Replace it** for going back on purpose. When the user turned reopening off, the step shows **Open Login Items Settings**. The other install states keep their meaning: a copy already in Applications offers **Open Clearpath in Applications**, an item there that isn't Clearpath is named as a different item to move first, and a build that can't be verified is refused with the advice to build a fresh copy.

**Browsers.** Asks the user to open each browser they use and click Allow when macOS asks.

- One status row each for Safari, Chrome, Brave, Edge and Vivaldi. A browser that is installed but not open shows **Open** with its name, such as **Open Brave**, which opens it so macOS asks at the right moment. **Allow…** and **Open Settings…** work as in the panel.
- **Other browsers on this Mac** comes below the rows. It lists each installed browser Clearpath can't check by name as **Not checked** ([#123](https://github.com/GloBoiVic/clearpath/issues/123)), from `LaunchServices.uncheckedInstalled()`. With none, it says so. When macOS can't say which browsers are installed, it says Clearpath couldn't check, never that there are none. Being listed here doesn't change the shield.
- **What Clearpath checks ⓘ** holds the reference text: which browsers Clearpath checks, that a blocked site can show for a moment first, that private windows and Brave's Tor windows are checked too, that Firefox, Arc, Opera and other browsers aren't checked and make protection incomplete while open, and that addresses are never saved or sent.
- **Continue** always works. **Done** says honestly what isn't protected yet.

**Sites.** Optional. It offers the same one-click blocks as **Blocked sites**: Reddit, X and Tumblr under **Mixed sites**, Brave Search and Startpage under **Other search engines**, each showing the domain it covers and **Added** once saved. It says that removing a block later takes seven days or a partner's approval. The bar offers **Skip** until a site is added, then **Continue**.

**Partners.** First one choice, then one short screen.

```
  Add an accountability partner?
  A partner decides when you ask to unblock a site,
  and hears if Clearpath stops.

  [ Connect my partner service ]
  [ Continue without a partner ]
```

**Connect my partner service** leads as the prominent button, and **Continue without a partner** is a plain button below it: going without a partner stays one click away.

- **3a Connect.** Asks the user to paste the pairing code from their partner service, with a secure **Pairing code** field and **Connect**. A code that isn't valid, is refused or can't be checked shows its own line under the field and saves nothing; for a code that isn't one at all, the line says to paste the whole code, starting with https://. Once **Connect** succeeds, the assistant moves to 3b. Once paired, the pairing fields don't appear again, and choosing the partner path goes straight to 3b.
- **3b Invite.** A **Primary partner** email field with **Send invitation**. The backup field shows only after **+ Add a backup partner**, which says it is strongly recommended. An error shows under the field it's about. When partners are already invited or accepted, 3b shows their rows as in **Settings → Partners**. When the service says its email isn't going out, its lines show above the fields, as in **Settings → Partners**.
- **3c Without a partner.** Only on this path: the solo warning, **Without a partner, nobody is told when you remove a block or undo Clearpath. You can undo Clearpath without anyone knowing.**, and the checkbox **I understand I can undo Clearpath without anyone knowing**. **Continue** stays disabled until it is checked.

The path is the same before and after pairing, so "not now" is always possible. Setup can't finish with no invited or accepted partner unless the user checked the box in 3c.

**Done.** Says what's true now, never more than the panel. The large shield stands above a centered headline.

```
                      [ shield ! ]
               Protection is incomplete
                  One thing needs you.

  ! Chrome needs your permission.          [ Allow… ]

  ✓ Opens at login, and reopens if it’s quit
  ✓ Community blocklist loaded
  ✓ Invitation sent to alex@example.com

  Removing a block or changing an accepted partner now
  needs partner approval or a 7-day wait.
                              [ Back ]  [ Finish setup ]
```

- The shield and headline are the panel's. When protection is on, the line under it is **Find Clearpath any time at the shield in your menu bar.** Otherwise it is the panel's sentence, and the panel's problem rows follow with their fix buttons, except the two the checklist already shows.
- When the problems don't fit, the header becomes the panel's smaller one, and only when that isn't enough does the content scroll. **Back** and **Finish setup** always stay in place.
- A checklist of what is set: keeping Clearpath running, the community list, and the partner state (an invitation sent, a partner accepted, or continuing without a partner). A line that isn't true shows its fix instead of a check: a Clearpath that won't reopen shows **Turn on** or **Turn on…**. When the community list hasn't loaded, its line says so and that only the sites the user adds are blocked until it does, with **Try again**; it says loading only while a download is running. An invitation counts as sent only once the service has sent its email: while the service's email isn't going out, the line says the invitation is waiting, and the **Partner email isn’t going out** lines show above the checklist.
- One line on what removing a block now takes: seven days before pairing, and once paired, partner approval or seven days with no answer.
- **Finish setup** is the prominent button. It ends the assistant and, once paired, records setup on the partner service.

## Settings window

A standard Mac settings window with **General**, **Browsers** and **Partners** tabs in its glass toolbar. Its content sits on the grouped-form background. It reads its state when it opens and when it comes to the front, and after each change, so it has no **Refresh** button except on **Partner service unavailable**.

```
┌ Settings ─────────────────────────────────────────────────┐
│        [ General ]   [ Browsers ]   [ Partners ]          │
├───────────────────────────────────────────────────────────┤
│  Keep Clearpath running                        ✓ On       │
│  Opens at login, and reopens if it’s quit.                │
│  Community blocklist                       ✓ Loaded  ⓘ    │
│  Updated today                                            │
│  Version                                    0.2.152       │
│                                                           │
│  Leave Clearpath                     [ Leave Clearpath… ] │
│  Removes the app and everything it added.                 │
└───────────────────────────────────────────────────────────┘
```

- **General.**
  - **Keep Clearpath running**, with *Opens at login, and reopens if it’s quit.*, shows **✓ On**, or the button **Turn on**, or **Turn on…**, which opens Login Items, when it was turned off there.
  - **Community blocklist** shows **✓ Loaded** with when it last updated under it: *Updated today*, *yesterday* or the date. Its version is behind **ⓘ**. It follows the shield: when the list hasn't loaded, it shows **Not loaded** and that only the user's sites are blocked until it does. When the block list can't be read, it says that blocking may be out of date or off instead. **Try again** appears when it hasn't loaded or the last update failed. When the list grew a lot, the line under it says Clearpath is checking it for a few days before using it.
  - **Version** shows Clearpath's version.
  - **Leave Clearpath**, with *Removes the app and everything it added.* and the button **Leave Clearpath…**, is a group of its own at the bottom, when running from Applications. The button opens the Leave Clearpath window.
- **Browsers.** The same rows, **Other browsers on this Mac** and **ⓘ** as the assistant's **Browsers** step.
- **Partners.** See [Partner screens](#partner-screens).

## Blocked sites

```
┌ Blocked sites ────────────────────────────────────────────┐
│ ( example.org                                    [Check] )│
│  ✓ example.org is blocked             [ Request removal… ]│
│    It’s one of your sites.                                │
│ ┌ 12 ───────────────────┐ ┌ 82,413 ─────────────────────┐ │
│ │ Your sites            │ │ Adult list · updated today  │ │
│ └───────────────────────┘ └─────────────────────────────┘ │
│  Removal requests                                         │
│   example.net     Your site · Waiting for a partner       │
│   ▸ History (3)                                           │
│  Block more sites                                         │
│   [ Paste a list, one site per line            ] [Block]  │
│   Reddit  reddit.com                             [Block]  │
│   …                                                       │
└───────────────────────────────────────────────────────────┘
```

The window scrolls. From the top:

- **Check a site** covers both lists with one field. It answers in two lines: whether the domain is blocked, then why, naming the rule that covers it when that is a parent domain: one of your sites, on the adult list, or an exception to it. When another rule would still block it, the answer says so and offers no removal: one of your sites that is also on the adult list *stays blocked*, because a site you blocked yourself is never given an exception to the adult list, and one covered by a broader site of yours says to *Remove that first.* For a blocked site it offers **Request removal…** for that one rule only, and only when removing it would unblock the site, or **Requested** when that rule already has an open request; the confirmation names the rule. A pasted address is checked by its host. Changing the text clears the answer.
- **Two counts** as tiles: **Your sites**, and **Adult list** with when it updated. Neither is ever listed site by site. Exceptions to the adult list show as a short list below, only when there are any.
- **Removal requests** lists open requests with their status in the row. Finished ones (removed, denied, cancelled or closed) move under **History**.
- **Block more sites** takes a pasted list, one site per line, with the result under the field. Below it are the one-click blocks: Reddit, X and Tumblr under **Mixed sites**, Brave Search and Startpage under **Other search engines**, each showing the domain it covers and **Added** once saved. One line says that a block covers the domain and its subdomains and that *Removing a block later takes 7 days or a partner’s approval.* A single site is quicker to block in the panel.

**Request removal…** opens a confirmation, **Request removal of** the site, that says what happens next before anything is sent: once paired, *Your partners are emailed the site's name and decide. With no answer, it's unblocked after 7 days.*; paired with no accepted partner, that nobody is emailed and it's unblocked after 7 days; before pairing, *It's unblocked in 7 days.* **Request removal…** reads partner status again before the confirmation opens, showing a small progress indicator in its place meanwhile; when the status can't be read, the line says partners are emailed if there are any. It has **Cancel** and **Request removal**. When Clearpath can't reach the service, the result says Clearpath will send the request when it can.

**Request statuses.** Before pairing, a pending request shows **Applies** with the date and time its seven days end. Once paired, it shows **Waiting for a partner**, or **Waiting to reach the partner service** until the service has it; a denied one shows **Denied, still blocked**, and a request cancelled by pairing shows **Cancelled when you paired**. An applied one shows **Removed**. When the service says it doesn't have the request, it shows **The partner service doesn’t have this request**, and when the service has its id for another site, **The partner service has this request for another site**. Those two show a **Close request** button at the end of the row; a closed one shows **Closed, still blocked**, and the line under that row says **Closed the request for** the site, **It stays blocked, and you can request removal again.** If the request can no longer be closed, it says **This request can’t be closed.**

The panel's pending count reflects requests that haven't applied, been denied, been cancelled or been closed. Refresh the rules when the window opens or comes to the front, and after a successful change.

## Leave Clearpath

Open it from **Settings → General → Leave Clearpath…**. The window and its friction stay as they are. Its section is titled **Leave Clearpath**. It explains what uninstall removes and shows the exact confirmation sentence, **I understand I am removing Clearpath**, above the text input. The 60-second countdown starts when the sentence matches and resets when the text changes. It shows in the button, **Uninstall now (42 s)**, which is disabled until the countdown finishes and then reads **Uninstall now**. Show progress and any step the user must finish by hand in the window. Confirm completion before quitting.

While paired, add one line below the explanation: *Clearpath will also tell your partner service. It emails any partners you have that Clearpath was removed, and closes open requests.* The completion alert, or the steps left by hand, then adds *Your partner service was told and will email any partners you have.* or *Clearpath couldn’t tell your partner service. If you have partners, they’ll hear after 24 hours without a check-in.* Without a pairing, the window and alert say nothing about partners.

## Partner screens

The copy is in `clearpath/partner-copy.json`, which the build bundles with the app. Partner state never changes the shield or the panel's headline. New or changed partner copy, in the app or on the web pages, needs the owner's approval in the pull request that changes it. Wording marked as an example below shows the meaning, not final text.

**Settings → Partners.**

```
┌ Settings ─────────────────────────────────────────────────┐
│        [ General ]   [ Browsers ]   [ Partners ]          │
├───────────────────────────────────────────────────────────┤
│  ⚠ Partner email isn’t going out          (only when so)  │
│    One line on why.                                       │
│                                                           │
│  Primary   alex@example.com    ✓ Accepted    [ Change… ]  │
│  Backup    Not set · strongly recommended    [ Invite… ]  │
└───────────────────────────────────────────────────────────┘
```

- **Before pairing,** the tab shows the pairing field as in the assistant's 3a, with its errors under the field. Once paired, the field doesn't appear again. **Paired, with partner setup not finished,** it offers **Finish partner setup**, which opens the assistant's **Partners** and **Done** steps.
- **One row per partner.** **Primary** and **Backup**, each with the address and a status word, and one button that opens a sheet:
  - an empty slot shows **Not set** with **Invite…**, and the backup adds **A backup partner is strongly recommended.**;
  - a sent invitation shows **Invitation pending**, with **Resend** and **Change email…**, which replaces the invitation;
  - an accepted partner shows **Accepted** with **Change…**;
  - a pending request shows **Change requested** with the new address, or **Removal requested**, and no buttons;
  - a denied one shows **Change denied** or **Removal denied**;
  - an expired invitation shows **Invitation expired** with **Invite…**.
- **Sheets.** One task each, with the form, an error under the field it's about, **Cancel** and the action. **Invite…** takes an email and sends it with **Send invitation**; **Change email…** does the same with **Replace invitation**. **Change…** shows the current address, a **New partner email** field, the change rule once, **Changing or removing an accepted partner needs approval from the other partner or the one being replaced or removed, or 7 days with no answer. That partner is told.**, and **Request change**, with **Remove this partner…** at the leading edge. A version of the rule that names the people, for example that the backup partner or the current partner approves and the current partner is told, is new copy. A slot that changed since it was shown, or an address the service refuses, keeps what is shown and says so in the sheet. One person can't be both partners: an address the other slot already has shows **Your backup partner must be someone other than your primary partner.** under the field. Today's failure and conflict lines tell the user to refresh; with no **Refresh** outside the unavailable state, they are changed partner copy.
- **Removing a partner.** **Remove this partner…** asks **Request removal of this partner?** in a confirmation dialog: **Your partners are emailed now to approve it, and you can't take the request back. Nobody is invited in their place.** When no other partner has accepted, the dialog adds the solo warning. Its **Request removal** button is destructive.
- **Unavailable.** When the service can't be reached, refuses the pairing or answers unexpectedly, the tab shows **Partner service unavailable** with an orange warning symbol, one line on why, and **Refresh**. No partner rows are shown empty.
- **Email not going out.** When the service says its email isn't going out, a **Partner service** section above the rows shows **Partner email isn’t going out** with an orange warning symbol, then one line on why. When sending fails it says the service can't send email right now, that invitations, requests and alerts are waiting unsent, that a request's seven days start only once its email is sent, and that the service's log says why. Without an email account it says so in the same way. Nothing shows while email is going out.

**Quit notice.** When the user quits Clearpath while paired and it opens itself again within two minutes, each accepted partner gets **Clearpath was quit and reopened**: *It was quit, and opened itself again 8 seconds later. If this keeps happening, please check in with the person you support.* When it doesn't open again, they get **Clearpath was quit**: *When it opens again, you'll get an email saying how long it was off. If it hasn't checked in for 24 hours, you'll also get notified about that. Please check in with the person you support.* Quitting shows nothing more in the app.

**Reopening notice.** Clearpath's first check-in after a quit sends the same partners **Clearpath is running again**: *Clearpath opened again 47 minutes after it was quit. The Mac may have been off for some of that time.* Then *It reports that protection is on.* or *It reports that protection is incomplete, for example because a browser's permission is off.*, and *If that's longer than you'd expect, please check in with the person you support.* The time reads to the nearest minute, as minutes, then hours and minutes, then from a day on as days and hours, and *less than a minute* below half a minute.

**Unexpected-stop notice.** When Clearpath stopped without a quit notice reaching the partner service, such as after Force Quit or a crash, its next check-in sends each accepted partner **Clearpath stopped unexpectedly**: *It's running again. It was off for at most 47 minutes, the time since it last checked in.* Then *It may have stopped because it force quit, crashed, or the Mac lost power or its internet connection. Please check in with the person you support.* The time reads as in the reopening notice, but rounds up and is never below *1 minute*. The app shows nothing about it.

**Repeated-stops notice.** Stops and quits in the hour after such an email, or after **Clearpath was quit and reopened**, are combined into **Clearpath stopped again**: *In the last hour, it stopped or was quit 6 more times, and opened again. It was off for at most 11 minutes in all. Please check in with the person you support.* One of them reads *once more*.

**Emails.** A removal email includes the requested site and the decision deadline, and its link opens a confirmation page with the site. A partner-change email names the role and both addresses, and its link opens **Review partner change**. A partner-removal email names the role and the partner's address and says nobody takes their place, and its link opens **Review partner removal**.

### Partner web pages

Partners open these pages from email, usually on a phone. Every page uses one small shared stylesheet served by the partner service: the system font at the web sizes above, comfortable spacing, full-width buttons, the reference colors, and the phone's light or dark appearance. Liquid Glass doesn't apply. Each page starts with the Clearpath app icon and the name **Clearpath**. Serving the stylesheet and icon needs a change to the service's web security rules and gets a security review.

```
┌ phone ────────────────────────┐
│ [icon] Clearpath              │
│                               │
│ Review site removal           │
│ Confirm your decision on the  │
│ request to unblock            │
│ example.org. The block covers │
│ the domain and its subdomains.│
│                               │
│ [  Deny: keep it blocked   ]  │
│                               │
│                               │
│ [  Approve: unblock it     ]  │
│                               │
│ Your choice is final.         │
└───────────────────────────────┘
```

- **Decision pages** (**Review site removal**, **Review partner change**, **Review partner removal**) show the request, then **Deny** and **Approve** as full-width buttons with **Deny** first and clear space between them, so a mis-tap can't land on the other one. Near the buttons: *Your choice is final.* Opening the link only shows the request; the partner's tap decides. All page titles, **Review site removal** included, live in `clearpath/partner-copy.json`.
- **Invitation page.** **Accept invitation**, without an account, with two lines on what partners receive: requests to decide, alerts and a weekly note.
- **Result pages** say what happens next, for example *The site stays blocked.* after a denial.
- A used, invalid or expired link shows **This request is no longer available.** When the service is too busy to take a partner's answer, or the decision page can't check its link for any other reason, the page shows **Clearpath is busy right now. Open the link in your email again in a few minutes.**

The button labels, the invitation lines, the result lines and *Your choice is final.* are examples of the meaning. Their exact wording is approved with the pages' pull request.

### Partner emails

Every partner email looks like the partner pages, so a partner recognises Clearpath from the email through to the page. Each email carries two versions with the same words: plain text, complete on its own for mail apps and partners that read only text, and HTML styled as below. Mail apps show the HTML when they can.

```
┌ phone ────────────────────────┐
│ [icon]                        │
│                               │
│ Clearpath site removal        │
│ request                       │
│ Clearpath received a request  │
│ to unblock example.org.       │
│ The selected block covers the │
│ domain and its subdomains.    │
│ Open the link to confirm your │
│ decision within seven days. … │
│                               │
│ [   Review site removal    ]  │
└───────────────────────────────┘
```

- **Layout.** The app icon, then the subject as the title. Unlike the pages, the name **Clearpath** doesn't sit beside the icon, because every subject already starts with it; the icon's alternative text is **Clearpath** for mail apps that hide images. Each line of the plain text follows as its own paragraph. The text doesn't repeat the subject, which already serves as the title: **Clearpath was quit** starts *When it opens again*, and **Clearpath was removed** starts *It no longer blocks sites on this Mac*. One column at most 32rem wide with 16 px side insets, and the pages' type: the system font at 17 px and a 28 px bold title.
- **Colors.** The background and the text keep the mail app's own colors, so the background fills the app's whole window in light and dark and the text follows the app's dark appearance. Unlike the pages, the email paints no ground color of its own: mail apps paint it only as far as the content goes. The button takes the reference accent, in the phone's light or dark appearance where the mail app supports it.
- **One button.** An email with a link ends with one full-width button filled with the accent color, labelled with the page it opens: **Review invitation**, **Review site removal**, **Review partner change** or **Review partner removal**. The pages' buttons are outlined so that **Deny** and **Approve** look equal; an email has only one next step. The email ends with the button; the full link shows only in the plain text. Emails without a link, such as the alerts, the weekly note and the notices, have no button.
- **Nothing remote.** The icon travels inside the email as an inline image with no filename, so mail apps don't list it as an attachment. Opening an email loads nothing from a server, so it tells nobody anything, and the links carry no tracking.

## Main screen

Menu-bar panel. SwiftUI screen in `native/Sources/Clearpath/Clearpath.swift`.

## Decisions

Who decided and when is recorded in the pull requests with the [`decision` label](https://github.com/GloBoiVic/clearpath/pulls?q=label%3Adecision).

| Decision | Why |
|---|---|
| Clearpath identity, native controls and path-in-a-shield mark | Recognizable in the menu bar and familiar to operate |
| Blue Finder icon with a winding path through a white shield | Carries the menu-bar mark into the app icon |
| Control Center and System Settings references, comfortable density | Protection, partner status and the primary action are visible at a glance |
| System appearance and accent | Respects the Mac's preferences |
| Initial dimensions; hex reference colors kept for web pages and mockups only | Gives measurable starting values while native colors lead in the app |
| macOS 26 minimum with Liquid Glass on the controls layer only, solid content, and checks under Reduce Transparency and Increase Contrast | One look to build and check; text and status stay readable over any wallpaper |
| First-run setup assistant (Install, Browsers, Partners, Done), with **Open** for each browser and the no-partner checkbox before or after pairing | One thing at a time, permission prompts at the right moment, and "not now" always possible |
| Optional **Sites** step with **Skip** between Browsers and Partners | First install is when the user decides on mixed sites and other search engines |
| **Settings** window with General, Browsers and Partners, replacing Partner settings and later visits to setup; the panel's **Set up protection** becomes **Settings** and **Partners** opens Settings → Partners | Partner controls exist in one place, and later visits reach one thing without scrolling past setup |
| One row per partner, actions in sheets, errors under their field | A list of partners, not a form, and each error next to its cause |
| **Leave Clearpath** moves from the panel to Settings → General, retitled, with the countdown in the button | Rare and irreversible, so out of the daily panel, with its friction unchanged |
| **Blocked sites** shows your sites and the adult list as counts with one **Check a site**, finished requests under History, and **Request removal…** confirms first | Doesn't show a directory of tempting sites, the user's own included, to the person avoiding them, and says what happens next before an irreversible request |
| **Check a site** offers a removal only when it would unblock the site; one of your sites that is also on the adult list stays blocked | Never promises an unblock that won't happen, and never adds an exception to the community list for a site the user blocked themselves |
| **Blocked sites** carries the pending count and opens its detail; the places with one-click blocks note that removal takes time | The count leads to its detail, and a mistaken block isn't a surprise |
| The panel leads with a large shield, one sentence and a fix per problem, and blocks a site in place; the Block a site window is gone | The answer and the most common task take no reading and no extra window |
| Installed browsers show with the icon macOS has for them; browsers that aren't installed are left out | Recognized at a glance, without carrying other companies' logos |
| The shield's path draws itself once when protection comes on, never under Reduce Motion | One moment of reassurance, with no motion the user has to put up with |
| **Check a site** leads **Blocked sites**, the counts are tiles, and one-click blocks and pasted lists are at the bottom | Checking a site is what people open the window for |
| Partner web pages share a stylesheet, start with the app icon, keep **Deny** and **Approve** apart, say the answer is final and say what happens next | A partner's answer is final, so a phone tap must be deliberate and its result clear |
| Partner emails send plain text and an HTML version styled like the partner pages on the mail app's own background: the icon, carried inside the email, above the subject as the title with no repeated name, and one accent button labelled with the page it opens; the text doesn't repeat the subject, and **Review invitation** labels the invitation's button | A partner recognises Clearpath from the email to the page, plain-text readers lose nothing, and opening an email tells nobody anything |
| Pairing fields, the unavailable state and the panel's **Partners** row, as written above and in `clearpath/partner-copy.json` | Pairs once without showing the owner key, and says plainly when the service can't be used instead of showing empty sections |
| Solo warning and acknowledgement, partner change and removal controls, and partner-change and partner-removal email copy, as written above and in `clearpath/partner-copy.json` | Finishes setup with or without a partner and changes or removes an accepted partner through approval |
| Panel opens below the menu bar, extending right from the shield, and flips left near the screen edge | Opens beside the shield rather than straight down, without covering the menu bar |
| Settings windows close with Cmd-W, not Escape, and Escape is silent | Follows the Mac convention and avoids losing half-typed text |
| **Clearpath was quit** email copy, as written above and in `clearpath/partner-copy.json` | Tells partners at once without alarming them, and says the reopening email and the 24-hour alert follow |
| **Clearpath was quit and reopened** and **Clearpath stopped again** email copy, as written above and in `clearpath/partner-copy.json` | One email per event Clearpath recovers from, and one an hour when it keeps happening |
| **Clearpath is running again** email copy, as written above and in `clearpath/partner-copy.json` | A partner can tell a one-minute quit from a long one, and sees whether protection came back |
| **Clearpath stopped unexpectedly** email copy, as written above and in `clearpath/partner-copy.json` | Force Quit doesn't go unnoticed, and the email names innocent causes too, so it accuses nobody |
| No Quit once Clearpath is in Applications, **Update** in setup, and **Keep Clearpath running** in Settings | Quitting would only reopen it, updating needs no quitting, and the setting says what macOS does |
| Any app macOS lists for web addresses is a browser, except reviewed link forwarders; Edge and Vivaldi are checked; an installed browser that isn't open is listed in setup only and never changes the shield | Protection is never shown while an unchecked browser is open, without a daily false alarm for one that is merely installed |
| Browser status rows, **Protection is incomplete**, the problem lines in `native/Sources/ClearpathBrowser/Protection.swift`, the setup steps and the Leave Clearpath text above | Status for browser automation says per browser what is protected and how to fix what isn't |
