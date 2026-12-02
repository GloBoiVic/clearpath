# Architecture

Clearpath is one menu-bar app that runs as the signed-in user. It reads the address of every open tab in Safari, Chrome and Brave through Apple Events and sends a tab on a blocked site to a page bundled with the app. It changes nothing in the Mac's networking: no DNS, proxy, VPN, certificate, profile, root daemon or system extension ([#84](https://github.com/GloBoiVic/clearpath/pull/84)).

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

## Partner email

The pairing service writes each email as an `.eml` file in the `mail/` outbox of its state directory: an invitation at the top level, and a removal request, decision or alert as a folder per batch. Without SMTP settings that is all it does, which is how the tests and local runs work.

With `--smtp-config <file>`, a background thread also sends the outbox over SMTP. The file is JSON:

```json
{"host": "smtp.gmail.com", "port": 587, "security": "starttls",
 "username": "<account>@gmail.com", "password": "<app password>", "from": "<account>@gmail.com"}
```

- **The file.** It must be a regular file, not a link, owned by the service user and closed to everyone else (mode `600`). Otherwise, or when a value is missing, unknown or invalid, the service doesn't start, and the error never quotes the file.
- **Security.** `starttls` upgrades port 587 before logging in, and `tls` starts encrypted, usually on port 465. The certificate and host name are checked against the system's trusted roots. A server that doesn't offer STARTTLS never receives the login. The password exists only in the file and in memory: never on the command line, in logs or in errors. A failure logs one fixed sentence, such as *Email delivery failed: the mail server refused the login. Retrying in 60 seconds.*, and never the server's reply.
- **Delivery.** Each message is sent from the configured address as *Clearpath*, to its one recipient, and its file is removed only after the server accepts it. A refused message stays and waits on its own, a minute doubling to an hour, while other mail keeps sending. A failed connection or login holds the whole outbox on the same schedule. Gmail's limit of 500 messages a day shows up as a refusal. TLS 1.2 is the minimum.
- **Duplicates.** Delivery is at least once. A crash after the server accepts a message and before its file is removed sends the file again: the same text and the same single-use link, so the partner sees a repeated email and nothing else changes. An empty batch folder stays for seven days, so a batch whose database transaction failed after the folder was written is not written and sent again.
- **Addresses.** A partner address is a plain `local@domain`: an unquoted local part of up to 64 characters, and a domain with at least two labels, stored in lower case, with international names in their ASCII form. Addresses with spaces, quotes, IP literals or a display name are refused.

## Known limits

Measured in a disposable macOS 27.2 VM with Safari 27.2, Chrome 158 and Brave 158 ([#84](https://github.com/GloBoiVic/clearpath/pull/84)). Items that mention the trial come from a daily-use Mac in the real-world trial ([#54](https://github.com/GloBoiVic/clearpath/issues/54)):

- **A blocked page can show briefly before the redirect.** Median time to the block page was 0.77 s in Safari, 0.69 s in Chrome and 0.51 s in Brave for the frontmost browser. It can take up to about 5 s in a background browser.
- **Safari's tab race.** Safari addresses tabs by position. In 1,000 randomized steps, 5 same-tab navigations raced the redirect. Chrome and Brave had none.
- **Resources.** About 130 MB of memory with the full list, and 0.8–2.6% of one core. On the trial Mac, about 47 MB and 0.5% of one core on average once the list had loaded, with a peak of about 180 MB at install.
- **Focus.** Redirecting a tab in a background Chrome or Brave window brings that browser to the front. Safari doesn't. The two-day trial reported no problems, but no blocked sites were opened there, so it didn't really exercise this.
- **Coverage.** Firefox and other browsers can't be checked. Brave's Tor windows are left as they are and their protection is unverified.
- **Friction.** The user can quit Clearpath, turn off its Automation permission or edit the block list without an administrator password. Deleting `policy.json` loses the user's own blocks; the community list downloads again at once, and status stays incomplete until it has. Moving the Mac's clock forward shortens the seven-day wait. Honest status is the counterweight. Stronger removal friction is deferred. Partner alerts are in development ([#92](https://github.com/GloBoiVic/clearpath/issues/92)).
- **Undelivered partner email.** A decision window starts when its email reaches the outbox, not when the mail server accepts it, so a long sending failure can let a request time out unseen ([#96](https://github.com/GloBoiVic/clearpath/issues/96)).
- **Pasted addresses.** **Block a site** keeps only the host of a pasted address, so an address that points to one page blocks the whole site. Kept as a known issue ([#87](https://github.com/GloBoiVic/clearpath/issues/87)).
- **Signing.** An ad-hoc signature can change between builds. In the VM, rebuilding didn't ask for permission again.

## Code map

| Path | What |
|---|---|
| `native/Sources/ClearpathCore` | Block list format and matching, the user's store, removals, community list |
| `native/Sources/ClearpathBrowser` | Browser scripts, tab decisions, the monitor and the status report |
| `native/Sources/Clearpath` | The menu-bar app: panel, windows, setup and Leave Clearpath |
| `app/` | Bundle resources: `Info.plist`, icon and block page |
| `clearpath/` | The partner pairing service in Python, not yet connected to the app. `mail.py` holds partner addresses and SMTP delivery |
| `scripts/vm/` | Helpers for driving a disposable VM |

The adapter and registry shape in `Browsers.swift` follows [AppJail](https://github.com/devsemih/appjail) (MIT, Semih Aslan). Digital Habits' `dh-blocker` has no license, so only its ideas were used, not its code.

## History

Clearpath first filtered DNS through a root LaunchDaemon on `127.0.0.1:53` with a browser configuration profile. In the real-world trial it looped with Tailscale MagicDNS and took the Mac offline ([#73](https://github.com/GloBoiVic/clearpath/issues/73), [#74](https://github.com/GloBoiVic/clearpath/issues/74)). Installing with a VPN already on rolled back ([#81](https://github.com/GloBoiVic/clearpath/issues/81)). Browser automation replaced it ([#86](https://github.com/GloBoiVic/clearpath/pull/86)), and the DNS code was removed. It remains in Git history.
