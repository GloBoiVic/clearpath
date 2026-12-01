# Architecture

Clearpath is one menu-bar app that runs as the signed-in user. It reads the address of every open tab in Safari, Chrome and Brave through Apple Events and sends a tab on a blocked site to a page bundled with the app. It changes nothing in the Mac's networking: no DNS, proxy, VPN, certificate, profile, root daemon or system extension (Victor, 2026-11-29, [#84](https://github.com/GloBoiVic/clearpath/pull/84)).

~~~mermaid
flowchart LR
    subgraph App[Clearpath.app, signed-in user]
        Monitor[Browser monitor] --> Decision[Tab decision]
        Decision --> Store[(Block list\n~/Library/Application Support/Clearpath)]
        Updater[Weekly list update] --> Store
    end
    Monitor <-- Apple Events --> Safari & Chrome & Brave
    Updater -- one HTTPS GET a week --> HaGeZi[HaGeZi NSFW list on GitHub]
~~~

## Blocking

`BrowserMonitor` (`native/Sources/ClearpathBrowser`) scans the frontmost supported browser as soon as it comes to the front and then every 0.5 s, and every other running supported browser every 5 s. It pauses while the screens sleep. All Apple Events go through one worker thread, one at a time, because concurrent sends can deadlock.

Each browser has one AppleScript, compiled once. Its handlers take URLs as parameters, so no address is ever placed in script source. Every handler checks `is running`, so a scan never launches a browser, and bounds each event with a 2-second timeout. A scan reads every tab of every window, addressed by window id:

- Chrome and Brave: `properties of every tab` in one event, so an id and a URL can't be paired wrongly. Each row also has the window's mode, normal or incognito.
- Safari: tabs by position.

A scan error fails the whole scan, except a window that closed during it.

`TabDecision` takes the host of an `http` or `https` address and asks the block list. A rule covers the domain and its subdomains. International names match in either form. Clearpath ignores other schemes, `localhost`, `.localhost` and `.local` names, and its own block page, which it recognises by file path so a redirect never loops. IP addresses never match.

A blocked tab is redirected by compare-and-set: the handler re-reads the tab's URL and sets the block page only if it still shows the blocked address. These are two Apple Events, not one atomic step, so a tab that changes in between is left alone and checked on the next scan. `RedirectTracker` gives a redirect 1 s to land, and backs off for 5 s after three attempts in 10 s (a "Leave site?" dialog the user cancels). Going Back to a blocked page later is redirected again at once.

The block page `app/blocked.html` is static: no script, no query string and no trace of the blocked address.

## Status

The menu bar says **Protection is on** only when all of these hold:

- every running supported browser was scanned successfully;
- no unsupported browser is running;
- the block list is readable;
- the community list has loaded, and the block list still holds its rules.

Anything else says **Protection is incomplete** and names the problem. It shows **Checking protection…** until the first scans finish.

- **Automation permission** is checked per browser with `AEDeterminePermissionToAutomateTarget` without prompting. The scan loop never raises a prompt, because an open prompt would stall every browser's scan. Clearpath asks once per run, when a browser that needs permission is open, and the panel and setup window offer **Allow…**. A denied browser links to System Settings → Privacy & Security → Automation.
- **Stale status.** A browser shown as protected whose last scan finished more than 20 s ago (three background intervals plus five seconds) is reported as not protected. A stuck scan or a stopped timer therefore never leaves a stale green shield. After the screens wake, scans get one interval to resume before the check applies.
- **Unsupported browsers.** While Firefox, Edge, Arc, Opera, Vivaldi, Tor Browser, DuckDuckGo, Orion, Zen, Safari Technology Preview or a Chrome or Brave beta channel is running, protection is incomplete.
- Status text carries only an AppleScript error number, never its message, which could quote a tab's address.

## Block list

`RuleStore` (`native/Sources/ClearpathCore`) keeps three files in `~/Library/Application Support/Clearpath`. The folder is mode 0700 and each file 0600.

| File | Holds |
|---|---|
| `policy.json` | `adult` (the community list), `custom` (the user's blocks), `allow` (exceptions to the adult list) |
| `site-removals.json` | Removal requests and their deadlines |
| `community-list.json` | When the community list last loaded, and its version |

Every write takes an exclusive lock on the folder, validates the whole edited list, writes beside the target, flushes and renames into place. A crash leaves the previous file, and nothing is written through a symbolic link. The first read creates an empty list. A list that exists but can't be read is reported and never replaced. A list with fewer community rules than the minimum counts as not loaded: status is incomplete and the community list downloads again at once. Leave Clearpath closes the store before deleting its folder, so nothing recreates it. The app notices edits made outside it and reloads within 2 s.

- **Adding** a block applies at once. Adding one of the user's own sites again cancels its removal request if that hasn't applied.
- **Removing** a block applies seven days after the request, on this Mac's clock. A custom block is deleted; an adult-list rule gets an exception. Up to 32 requests can be pending.
- **The community list** is HaGeZi's NSFW list, fetched once a week. It is one anonymous HTTPS request with no redirects, cookies, cache or credentials. A list that is malformed, outside its size limits (25,000 to 200,000 names, 4 MB), older than the current one (unless the block list has lost its community rules), or that changes more than a quarter at once is refused, and the last good list stays. Reddit, X and Tumblr are left out so the user can choose them. A failed update retries hourly.

## Privacy

Tab addresses exist only in memory for one scan. They are never stored, logged, shown or sent, and never placed in the block page. The only network request Clearpath makes is the weekly list download. It keeps no history, counts or attempts.

## Install and uninstall

`./build.sh` builds `artifacts/Clearpath.app`, ad-hoc signed, with bundle id `io.clearpath.Clearpath`. On first open outside Applications, **Set up protection** offers **Move to Applications**. That copies the app as the user, needs no administrator password, checks that the copy has the same code hash, and reopens it. From Applications it registers to open at login with `SMAppService`.

**Leave Clearpath** asks for a typed sentence and a 60-second wait. It then moves the app to the Trash first, so a failure removes nothing, and then:

1. unregisters the login item;
2. deletes the Clearpath folder and preferences;
3. resets its Automation permissions with `tccutil reset AppleEvents io.clearpath.Clearpath`.

## Known limits

Measured in a disposable macOS 27.2 VM with Safari 27.2, Chrome 158 and Brave 158 ([#84](https://github.com/GloBoiVic/clearpath/pull/84)), and accepted by Victor on 2026-11-29. Items marked with the trial come from Victor's Mac ([#54](https://github.com/GloBoiVic/clearpath/issues/54), 2026-12-01):

- **A blocked page can show briefly before the redirect.** Median time to the block page was 0.77 s in Safari, 0.69 s in Chrome and 0.51 s in Brave for the frontmost browser. It can take up to about 5 s in a background browser.
- **Safari's tab race.** Safari addresses tabs by position. In 1,000 randomized steps, 5 same-tab navigations raced the redirect. Chrome and Brave had none.
- **Resources.** About 130 MB of memory with the full list, and 0.8–2.6% of one core. On Victor's Mac in the trial ([#54](https://github.com/GloBoiVic/clearpath/issues/54)), about 47 MB and 0.5% of one core on average once the list had loaded, with a peak of about 180 MB at install.
- **Focus.** Redirecting a tab in a background Chrome or Brave window brings that browser to the front. Safari doesn't. Victor reported no problems in the two-day trial, but he wasn't opening blocked sites, so the trial didn't really exercise this.
- **Coverage.** Firefox and other browsers can't be checked. Brave's Tor windows are left as they are and their protection is unverified.
- **Friction.** The user can quit Clearpath, turn off its Automation permission or edit the block list without an administrator password. Deleting `policy.json` loses the user's own blocks; the community list downloads again at once, and status stays incomplete until it has. Moving the Mac's clock forward shortens the seven-day wait. Honest status is the counterweight. Stronger removal friction and partner alerts are deferred; partner alerts start with [#88](https://github.com/GloBoiVic/clearpath/issues/88).
- **Pasted addresses.** **Block a site** keeps only the host of a pasted address, so an address that points to one page blocks the whole site. Kept as a known issue ([#87](https://github.com/GloBoiVic/clearpath/issues/87)).
- **Signing.** An ad-hoc signature can change between builds. In the VM, rebuilding didn't ask for permission again.

## Code map

| Path | What |
|---|---|
| `native/Sources/ClearpathCore` | Block list format and matching, the user's store, removals, community list |
| `native/Sources/ClearpathBrowser` | Browser scripts, tab decisions, the monitor and the status report |
| `native/Sources/Clearpath` | The menu-bar app: panel, windows, setup and Leave Clearpath |
| `app/` | Bundle resources: `Info.plist`, icon and block page |
| `clearpath/` | The partner pairing service in Python, parked until Victor restarts partner work |
| `scripts/vm/` | Helpers for driving a disposable VM |

The adapter and registry shape in `Browsers.swift` follows [AppJail](https://github.com/devsemih/appjail) (MIT, Semih Aslan). Digital Habits' `dh-blocker` has no license, so only its ideas were used, not its code.

## History

Clearpath first filtered DNS through a root LaunchDaemon on `127.0.0.1:53` with a browser configuration profile. In the real-world trial it looped with Tailscale MagicDNS and took the Mac offline ([#73](https://github.com/GloBoiVic/clearpath/issues/73), [#74](https://github.com/GloBoiVic/clearpath/issues/74)). Installing with a VPN already on rolled back ([#81](https://github.com/GloBoiVic/clearpath/issues/81)). Browser automation replaced it on 2026-11-29, and the DNS code was removed. It remains in Git history.
