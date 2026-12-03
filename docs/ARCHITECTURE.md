# Architecture

Clearpath is one menu-bar app that runs as the signed-in user. It reads the address of every open tab in Safari, Chrome and Brave through Apple Events and sends a tab on a blocked site to a page bundled with the app. It changes nothing in the Mac's networking: no DNS, proxy, VPN, certificate, profile, root daemon or system extension ([#84](https://github.com/GloBoiVic/clearpath/pull/84)).

~~~mermaid
flowchart LR
    subgraph App[Clearpath.app, signed-in user]
        Monitor[Browser monitor] --> Decision[Tab decision]
        Decision --> Store[(Block list\n~/Library/Application Support/Clearpath)]
        Updater[Weekly list update] --> Store
        Partners[Partner screens] --> Pairing[(pairing.json)]
        CheckIns[Hourly check-in] --> Pairing
        Leave[Leave Clearpath] --> Pairing
    end
    Monitor <-- Apple Events --> Safari & Chrome & Brave
    Updater -- one HTTPS GET a week --> HaGeZi[HaGeZi NSFW list on GitHub]
    Partners -- HTTPS with the owner key, once paired --> Service[The user's partner service]
    CheckIns -- running, and whether protection is complete --> Service
    Leave -- one uninstall notice --> Service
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

`RuleStore` (`native/Sources/ClearpathCore`) keeps its files in `~/Library/Application Support/Clearpath`. The folder is mode 0700 and each file 0600.

| File | Holds |
|---|---|
| `policy.json` | `adult` (the community list), `custom` (the user's blocks), `allow` (exceptions to the adult list) |
| `site-removals.json` | Removal requests: their deadlines before pairing, and what the partner service reported after |
| `community-list.json` | When the community list last loaded, and its version |
| `pairing.json` | The partner service's origin and owner key, once paired (see [Partners](#partners)) |

Every write takes an exclusive lock on the folder, validates the whole edited list, writes beside the target, flushes and renames into place. A crash leaves the previous file, and nothing is written through a symbolic link. The first read creates an empty list. A list that exists but can't be read is reported and never replaced. A list with fewer community rules than the minimum counts as not loaded: status is incomplete and the community list downloads again at once. Leave Clearpath closes the store before deleting its folder, so nothing recreates it. The app notices edits made outside it and reloads within 2 s.

- **Adding** a block applies at once. Adding one of the user's own sites again cancels its removal request if that hasn't applied.
- **Removing** a block applies seven days after the request, on this Mac's clock, until the app is paired. Once paired, the partner service decides ([Removal requests](#removal-requests)). A custom block is deleted; an adult-list rule gets an exception. Up to 32 requests can be pending, and a closed request frees its place.
- **The community list** is HaGeZi's NSFW list, fetched once a week. It is one anonymous HTTPS request with no redirects, cookies, cache or credentials. A list that is malformed, outside its size limits (25,000 to 200,000 names, 4 MB), older than the current one (unless the block list has lost its community rules), or that changes more than a quarter at once is refused, and the last good list stays. Reddit, X and Tumblr are left out so the user can choose them. A failed update retries hourly.

## Partners

Partner accountability is in development. The app pairs once with the partner service in `clearpath/`, manages partners, checks in, sends removal requests and tells the service when Leave Clearpath removes it.

- **Pairing.** The pairing code is the service's HTTPS origin, `#` and its owner key, printed on the service's machine by `python3 -m clearpath.pairing_code`. **Connect** checks the code with the service before saving it, so a code that is refused or can't be checked saves nothing. Once a pairing exists, a new code is never sent anywhere. `PartnerPairing` accepts only an origin written as `https://host` with an optional port: no credentials, path, query or fragment. `http://127.0.0.1:<port>` is accepted only when a test asks for it, or in the build for the disposable-VM check, which is compiled with `-DCLEARPATH_LOOPBACK_PARTNER_SERVICE` ([TESTING.md](TESTING.md#partner-screens-in-the-vm)). `build.sh` and CI never set that switch, so the shipping app never accepts HTTP.
- **Stored once.** The pairing is saved in `pairing.json`, mode 0600, and never replaced. The screens offer no way to unpair or pair with another service, so a weak moment can't point the app elsewhere. A pairing file that can't be read, isn't private to the user or isn't valid is reported and kept. Leave Clearpath deletes it with the folder. The owner key never appears in a description, log or status text.
- **Requests.** `PartnerClient` sends the owner key as a bearer token to the paired origin only: no redirects, proxies, cookies, caches or stored credentials, only server trust is answered, timeouts are 5 seconds and an answer may be at most 16 KB. It accepts only the service's own shapes: both roles, the known statuses, and an address on every slot except an empty one. A slot's change names a new address or is a removal (`"remove": true`), never both or neither.
- **Screens.** **Partner settings** and **Setup → Partners** share one model and read partner status when they open and after each change. A service that can't be reached, refuses the owner key or answers unexpectedly shows one unavailable state with **Refresh**, never empty partner sections. A slot that changed since it was shown (409) keeps what is shown with a note, and so does an address the service refuses (400). When the service's email isn't going out, both screens say so above the partners ([Partner email](#partner-email)).
- **Changing and removing partners.** An accepted partner, or an invitation an earlier change approved, changes only through a decision: `POST /partners/<role>/change` with a new address, or `POST /partners/<role>/remove` with the slot's revision alone. Both open the same kind of request in `partner_changes`, where a removal has an empty address, and only one is open at a time. The accepted partners decide, including the one being replaced or removed, on **Review partner change** or **Review partner removal**. With no answer it applies after seven days. Applying a removal empties the slot, which can then be filled with an ordinary invitation. The slot keeps the removed partner's revision in `emptied_slots`, and the next invitation continues from it, so a request sent from a screen that still shows the removed partner gets a 409 instead of reaching whoever comes next. A database from before removals gains the empty table when the service opens it. The other role keeps its partner and its name: a backup isn't promoted when the primary goes. As with a replacement, the removed partner's open decision links stop working, their queued decision emails are dropped, requests left waiting only on their email start their seven days, and they get a notice that they are no longer a partner. On a timeout the other partner is told too. Removing the last partner is allowed through the same decision; afterwards removal requests apply after seven days with nobody emailed, as for a Mac that never had a partner.
- **Status.** Partner state never feeds the shield. **Protection is on** covers browser blocking only.
- **Check-ins.** While paired, `PartnerCheckIns` checks in when the app starts, right after pairing, and then every hour on the continuous clock, which counts sleep, so an hour that passed asleep checks in on waking. A check-in at start first waits up to a minute for **Checking protection…** to settle. It is a `GET /check-in` for a single-use revision, then a `POST` of `{"revision", "complete"}`: arriving says Clearpath is running, and `complete` is the shield's own judgement, so any problem, including **Checking protection…**, counts as incomplete. Nothing else is sent: no addresses, browsers, site names or counts. The service refuses any other body. A failed check-in leaves no status or log and is tried again at the next hour.
- **Alerts.** The service emails the accepted partners when 24 hours pass with no check-in, and when every check-in for 24 hours reported incomplete protection. That second alert is checked as each check-in arrives, so a Mac that is off gets the missed-check-in alert instead. It is sent once per stretch, and a complete check-in ends the stretch. A gap with no check-ins doesn't end it. The first accepted partner gets a full 24 hours before either alert.
- **Weekly note.** Every seven days while a partner is accepted, the service emails a note that says only whether Clearpath checked in during the last seven days. It is sent by the service, so a stopped service stops the note, which is how partners notice. After a stopped service, one note covers the last seven days.
- **Uninstall notice.** Leave Clearpath tells the partners rather than asking them, because the user can quit Clearpath or move it to the Trash without asking anyone, and the missed-check-in alert covers those routes ([Install and uninstall](#install-and-uninstall)). The notice is `POST /uninstall` with the owner key and an empty JSON object. The first one does three things in one transaction:
  - queues a **Clearpath was removed** email to each accepted partner;
  - stops the service expecting check-ins: no missed-check-in or incomplete-protection alert and no weekly note follows, and the check-in revision changes, so a check-in already under way can't land afterwards and restart the 24 hours;
  - closes every open removal request and partner change as denied, so its links stop working, nothing times out or applies, and no partner is replaced. A request that never applies is the fail-closed outcome, and the Mac that would apply it is gone.

  A repeated notice closes anything opened since and emails nobody again. A partner who accepts an invitation after the notice gets the notice then, so nobody becomes a partner of a removed Clearpath without hearing of it. A request email the service had not yet written to the outbox is dropped; one already there still goes, and its link answers that the request is no longer available. A check-in after a notice, from Clearpath installed and paired again, makes the service expect check-ins again from that check-in on, with a fresh 24 hours, a new incomplete-protection stretch and a new week for the weekly note.

### Removal requests

Whether a pairing exists decides who rules on a removal. `RuleStore` checks for `pairing.json` under the folder lock, so the check can't race a pairing being saved. A pairing that exists but can't be read, or whose presence can't be checked, counts as paired.

- **Before pairing,** a request gets a deadline seven days out on this Mac's clock, and `applyDueRemovals` applies it once that passes.
- **Once paired,** a request has no deadline, and only the partner service's answer applies it. Saving the pairing cancels open requests that had a deadline, and `applyDueRemovals` cancels any it still finds while a pairing exists, so none applies on this Mac's clock.
- **Sending.** **Request removal** saves the request first, then `reconcilePartnerRemovals` sends `POST /requests/site-removal` with a random lowercase v4 UUID and the domain. The app runs it again every minute while a request is open, and when **Blocked sites** opens or refreshes. Until the service confirms it, the request is sent again; the service treats a repeat with the same id and domain as a status check. Once confirmed, the app asks `GET /requests/site-removal/<id>`.
- **Backing off.** A request whose answer fails (an unknown id, an id held for another site, or any other answer the app doesn't accept) is asked about again a minute later, then two, doubling to once an hour. The schedule is kept in memory on a monotonic clock that counts sleep, so a restart asks at once and moving the Mac's clock changes nothing. Opening or refreshing **Blocked sites** asks about every open request at once. A service that can't be reached or refuses the owner key stops that pass, and the next pass a minute later tries again.
- **Outcomes.** Only a 200 JSON answer with the same id, the same domain and one of `pending`, `approved`, `denied` or `timed_out` counts. `approved` and `timed_out` apply the removal and mark it applied in one locked step; `denied` closes the request and keeps the block. The seven days of a `timed_out` answer are counted on the service's clock, from when the mail server accepted the partners' email ([Partner email](#partner-email)).
- **Failing closed.** No pairing, an unreadable pairing, a service that can't be reached, a refused owner key (401), an id the service holds for another site (409, or a reply with the same id and another domain), an unknown id (404 for a confirmed request), any other answer, or a reply about another request leaves the request open and the block in place. A combination of saved fields the app never writes, such as an approval that wasn't applied or a closed request without a problem, makes `site-removals.json` unreadable, so nothing applies.
- **Requests the service can't resolve.** An unknown id or an id held for another site is saved on the request as its `problem`, `unknown` (only for a confirmed request) or `disputed`, and **Blocked sites** shows it instead of waiting. The service's next accepted answer clears it, for example after its state is restored. Only a request with a problem can be closed: **Close request** marks it `closed` under the folder lock. Nothing is sent and no removal applies, the block stays, and the request no longer counts as pending, so **Request removal** makes a new request with a new id. A closed request is never asked about again, so an answer the service gives later for its id changes nothing. Saved requests from before this have no `problem` and read as before.
- **Adding a site back** drops its open request on this Mac only. The service still holds it and partners may still answer, but nothing applies a request the Mac no longer has.

## Privacy

Tab addresses exist only in memory for one scan. They are never stored, logged, shown or sent, and never placed in the block page. Clearpath's network requests are the weekly list download and, once paired, requests to the user's own partner service for partner status, the changes the user makes, the hourly check-in, removal requests and their outcomes, and the uninstall notice. A removal request carries the requested site and a random id. The uninstall notice carries nothing. None carries a tab address. It keeps no history, counts or attempts.

## Install and uninstall

`./build.sh` builds `artifacts/Clearpath.app`, ad-hoc signed, with bundle id `io.clearpath.Clearpath`. On first open outside Applications, **Set up protection** offers **Move to Applications**. That copies the app as the user, needs no administrator password, checks that the copy has the same code hash, and reopens it. From Applications it registers to open at login with `SMAppService`.

Each build has its own version: `CFBundleShortVersionString` is the base in `app/Info.plist` followed by a build number, and `CFBundleVersion` is that number. `scripts/build-version.sh` counts the commits, which only grows on `main`, and the bundle's `ClearpathCommit` names the commit, marked `-modified` when the app's sources (`app/`, `native/`, `clearpath/`, `build.sh`, `scripts/`) have changes on top, tracked or not. A shallow checkout, a folder that isn't the top of its own checkout, or a git error can't be counted and builds `0 unknown`: number 0 reads as older than every real build, and the guide treats it as a version it can't check. Finder's Get Info shows the version.

Updating replaces only the app. The block list, removal requests and pairing stay in `~/Library/Application Support/Clearpath`, which no build or install step touches; only Leave Clearpath deletes it. The app creates that folder whenever it is missing, including while it runs, so a folder deleted by hand and put back later loses to the new, empty one ([DEPLOY.md](DEPLOY.md#update-an-installed-clearpath)).

**Quit Clearpath** at the bottom of the menu-bar panel, and ⌘Q while the panel or a Clearpath window is focused, quit the app. Hiding Quit would protect nothing, since the user can stop Clearpath in [other ways](#known-limits).

**Leave Clearpath** asks for a typed sentence and a 60-second wait. It reads the pairing, then moves the app to the Trash first, so a failure removes nothing and tells no one. Once the app is in the Trash, it stops check-ins, waiting for one already being sent, closes the block list and, while paired, sends the partner service its [uninstall notice](#partners). That comes before the cleanup because the cleanup deletes `pairing.json`. The notice is one attempt with the partner client's 5-second timeout and is never retried. Whatever its result, the cleanup goes ahead:

1. unregisters the login item;
2. deletes the Clearpath folder and preferences;
3. resets its Automation permissions with `tccutil reset AppleEvents io.clearpath.Clearpath`.

While paired, the window says the partner service will be told, and the completion alert says whether it was. A pairing that can't be read, or a folder that can't be found, counts as paired, and the notice then counts as not sent. When the notice isn't sent, the accepted partners hear through the missed-check-in alert after 24 hours.

## Partner email

The pairing service writes each email as an `.eml` file in the `mail/` outbox of its state directory: an invitation at the top level, and a removal request, decision, alert, weekly note or uninstall notice as a folder per batch. Without SMTP settings that is all it does, so no decision window starts for a request with a partner. The tests and local runs stand in for the mail server with `tests/fixtures/mail_sink.py`, which accepts each message through the same send gate and leaves its file in the outbox.

With `--smtp-config <file>`, a background thread also sends the outbox over SMTP. The file is JSON:

```json
{"host": "smtp.gmail.com", "port": 587, "security": "starttls",
 "username": "<account>@gmail.com", "password": "<app password>", "from": "<account>@gmail.com"}
```

- **The file.** It must be a regular file, not a link, owned by the service user and closed to everyone else (mode `600`). Otherwise, or when a value is missing, unknown or invalid, the service doesn't start, and the error never quotes the file.
- **Security.** `starttls` upgrades port 587 before logging in, and `tls` starts encrypted, usually on port 465. The certificate and host name are checked against the system's trusted roots. A server that doesn't offer STARTTLS never receives the login. The password exists only in the file and in memory: never on the command line, in logs or in errors. A failure logs one fixed sentence, such as *Email delivery failed: the mail server refused the login. Retrying in 60 seconds.*, and never the server's reply.
- **Delivery.** Each message is sent from the configured address as *Clearpath*, to its one recipient, and its file is removed only after the server accepts it. A refused message stays and waits on its own, a minute doubling to an hour, while other mail keeps sending. A failed connection or login holds the whole outbox on the same schedule. Gmail's limit of 500 messages a day shows up as a refusal. TLS 1.2 is the minimum.
- **Decision windows.** A removal request's or partner change's seven days start when the mail server has accepted the email of every partner it went to, never when the email is written to the outbox. Until then nothing times out, so an email the server never took can't let a request apply, and the block stays. A partner's link works as soon as it arrives, before the seven days start. A partner replaced or removed meanwhile no longer counts, and a request with no partner starts its seven days at once. The sender records each acceptance in the database before removing the file. If that record fails, the message is sent again later rather than lost. Requests saved before this rule start again when the service upgrades: an email no longer in the outbox counts as accepted then, and one still waiting holds its request.
- **Held windows.** Decision windows run on the decision clock with held time taken out. A hold begins when the service fills either its connections or its slots for bodies sent without the owner key, because the next partner answer would then be refused ([Slow clients](#hosting)). It lasts while either is full and 60 seconds after, so the brief gaps while someone reopens connections don't end it, and it has no limit. While it lasts no window moves: nothing times out, and a request that starts its seven days then starts them when the hold ends. The service's loop writes a hold that begins or ends to `window_hold` within moments, and a pass that would time out requests first writes it, or times nothing out. A stopped service refuses everyone, so downtime is held too. The running service records in `window_hold` that it is running every 30 seconds on the decision clock and when it shuts down cleanly. When it starts, it holds from that record, or from an earlier hold still open, until 60 seconds after the start, and writes that hold before doing anything else. A stop without a clean shutdown therefore holds up to 30 seconds more than it was down. A service that is frozen or whose VM is suspended doesn't restart, so the running service also watches a clock that keeps counting through both: its loop looks every half second, and any stretch of more than 10 seconds in which it didn't run is held, until 60 seconds after it runs again. A single shorter pause mostly delays answers, since connections wait for it. Every restart holds about a minute, including the nightly backup and update reboots. Restoring a backup holds from the backup's record, so the restored windows don't count the time since the backup. A database from before holds gains the table, with no time held, when the service opens it, so its deadlines don't change. A database from before downtime was held gains the record empty, so its first start holds nothing for the stop before it. Check-ins and weekly notes aren't held.
- **Withdrawn mail.** Just before sending, the sender checks that a message is still wanted. An alert, weekly note, uninstall notice or decision email for someone who is no longer an accepted partner is removed unsent, so a replaced or removed partner isn't sent a removal link naming a site. A deadline-passed notice queued before the change still goes, since they were a partner when the request timed out. Invitations and notices about a change or removal always go. A change that lands while a message is being sent can still let that one message through.
- **Status.** `GET /mail`, with the owner key, answers `sending`, `failing` or `off`. It is `off` without SMTP settings. It is `failing` before the sender's first pass, after a failed connection or login, while a refused message waits, when any message has waited longer than 15 minutes, or when due mail couldn't be written to the outbox. `sending` means nothing has failed and nothing has waited longer than 15 minutes. The sender connects only when there is mail, so a revoked password shows as `failing` once the next email is queued. The app shows anything else on its partner screens, so the owner hears of it without relying on email.
- **Duplicates.** Delivery is at least once. A crash after the server accepts a message and before its file is removed sends the file again: the same text and the same single-use link, so the partner sees a repeated email and nothing else changes. An empty batch folder stays for seven days, so a batch whose database transaction failed after the folder was written is not written and sent again.
- **Addresses.** A partner address is a plain `local@domain`: an unquoted local part of up to 64 characters, and a domain with at least two labels, stored in lower case, with international names in their ASCII form. Addresses with spaces, quotes, IP literals or a display name are refused.

## Hosting

The partner service runs on a Google Cloud Always Free `e2-micro` VM with Debian 13. [DEPLOY.md](DEPLOY.md) sets it up step by step and [RUNBOOK.md](RUNBOOK.md) runs it.

- **No public IPv4.** Google charges for an external IPv4 address on a VM, free tier included, so the VM has only a free external IPv6 address and an internal IPv4 one. It can't reach IPv4-only hosts such as `github.com`, so the installer fetches the files listed in `deploy/files.txt` from `raw.githubusercontent.com` at one pinned commit.
- **Public HTTPS through Tailscale Funnel.** Funnel publishes `https://clearpath.<tailnet>.ts.net` over IPv4 and IPv6, so partners and the app need nothing installed. TLS ends in `tailscaled` on the VM, and Funnel's relays carry encrypted traffic they can't read. Funnel forwards to the service on `127.0.0.1:8765` and keeps the request's Host, so the service's trusted-host check holds and `--public-origin` names the `ts.net` address. The VM sits alone in a tailnet of its own, and `tailscaled` uploads no logs (`TS_NO_LOGS_NO_SUPPORT`).
- **Slow clients.** Funnel delivers a request's headers whole but streams its body as it arrives, so a client on the internet can send a body as slowly as it likes. Each connection carries one request. Its request line, headers and body must all arrive within 10 seconds, and the body must be as long as it declares, or the connection is closed unanswered and nothing in the request applies. Each connection is read on its own thread, up to 32 at once, and one more is closed at once rather than queued. Bodies sent without the owner key may hold only 16 of those, and one more gets a 503 at once, so slow bodies from anyone else can't keep out the app's check-ins, status reads and requests. The work of each request, and the service's own pass every 30 seconds, still runs one at a time under a lock, and the answer is sent after it, so the database and outbox see one request at a time. The mail sender thread runs beside them, as it always has. Someone who keeps 16 slow bodies open, reopening them every 10 seconds, can still keep partners' decision and invitation forms refused for as long as they keep it up, but decision windows hold meanwhile ([Held windows](#partner-email)), so it delays a request rather than applying it. A refused body gets a 503 page that tells the partner to open the link in their email again in a few minutes; since its body goes unread, the browser may show its own error instead. The decision page says the same when its check fails for any reason but a 403, and says the request is no longer available only on a 403. An invitation acceptance refused this way isn't held: invitations last seven days by the wall clock, and one that runs out is sent again from the partner screens.
- **Nothing listens on the internet.** The VM's only firewall rule allows SSH from Google's Identity-Aware Proxy, which requires the owner's Google login. Tailscale's connections are outbound. The VM has no Google Cloud service account, so a compromised process on it finds no cloud credentials to take.
- **The service** runs as the unprivileged `clearpath` user under a sandboxed systemd unit (`deploy/clearpath.service`): the code and `/etc/clearpath` are read-only to it, and only `/var/lib/clearpath`, its state folder, is writable. Its SMTP file is owned by that user with mode `600`, as the service requires.
- **Secrets** reach the server only through `sudo clearpath-admin`: the Gmail app password is typed at a hidden prompt and passed on standard input, never as an argument. The owner key is made by the service and printed only by `clearpath-admin pairing-code`.
- **Backups** run daily: the service stops for about a second, SQLite rolls back any transaction the stop cut short, and `deploy/ops.py` writes the owner key, database and outbox to a root-only archive. A backup and a restore accept exactly the same files. A restore checks the key and the database before handing the new folder to the service user, and keeps the replaced state beside it.
- **Root never writes inside the service's folder while the service could act on it.** Writes there, such as a new owner key or a test email, run as the service user. Backups and restores run as root only with the service stopped, or in a root-only folder.
- **Updates.** Debian's security and stable updates and Tailscale's packages install daily through `unattended-upgrades`. `needrestart` then restarts any service still using an old library or Python, and an update that needs a reboot, such as a new kernel, reboots the VM at 04:00 UTC. Clearpath itself updates only when the owner runs the installer with a new commit.

## Known limits

Measured in a disposable macOS 27.2 VM with Safari 27.2, Chrome 158 and Brave 158 ([#84](https://github.com/GloBoiVic/clearpath/pull/84)). Items that mention the trial come from a daily-use Mac in the real-world trial ([#54](https://github.com/GloBoiVic/clearpath/issues/54)):

- **A blocked page can show briefly before the redirect.** Median time to the block page was 0.77 s in Safari, 0.69 s in Chrome and 0.51 s in Brave for the frontmost browser. It can take up to about 5 s in a background browser.
- **Safari's tab race.** Safari addresses tabs by position. In 1,000 randomized steps, 5 same-tab navigations raced the redirect. Chrome and Brave had none.
- **Resources.** About 130 MB of memory with the full list, and 0.8–2.6% of one core. On the trial Mac, about 47 MB and 0.5% of one core on average once the list had loaded, with a peak of about 180 MB at install.
- **Focus.** Redirecting a tab in a background Chrome or Brave window brings that browser to the front. Safari doesn't. The two-day trial reported no problems, but no blocked sites were opened there, so it didn't really exercise this.
- **Coverage.** Firefox and other browsers can't be checked. Brave's Tor windows are left as they are and their protection is unverified.
- **Friction.** The user can quit Clearpath, turn off its Automation permission or edit the block list without an administrator password. Deleting `policy.json` loses the user's own blocks; the community list downloads again at once, and status stays incomplete until it has. Before pairing, moving the Mac's clock forward shortens the seven-day wait; once paired, only the service's clock counts. Deleting `pairing.json` by hand puts new requests back on the Mac's clock, though requests made while paired then never apply. Honest status is the counterweight. Stronger removal friction is deferred. Once paired, partners hear after 24 hours without a check-in or of incomplete protection, and at once when Leave Clearpath removes it. A check-in is the app's own report, so a user with the owner key from `pairing.json` could send check-ins without Clearpath running. Sending the uninstall notice with that key tells the partners Clearpath was removed, as uninstalling does.
- **Undelivered partner email.** A request whose partner email the server never accepts stays open, and the block stays, for as long as that lasts. A change replacing or removing a partner also goes to that partner, so it can't time out while their address is refused either. With a backup, the other partner can approve the change. With only one partner whose address the server keeps refusing, that partner can't be replaced or removed, and removals stay blocked until the address works ([#104](https://github.com/GloBoiVic/clearpath/issues/104)). The app shows that email isn't going out only while a partner screen is open.
- **A busy or stopped service.** Someone who keeps the partner service full, or stops it, delays every open request, and partners can't answer, for as long as they keep it up; the blocks stay meanwhile ([Held windows](#partner-email)). Partners notice a stopped service only by a missing weekly note. The service sees only refusals at its own connection and body slots and its own downtime. Partners kept out while it runs, such as by flooding Funnel or the VM's network or by Funnel being off, aren't detected or held. Whoever can change the server, such as by editing its database or its clock or by pausing the service again and again for less than 10 seconds at a time, isn't held by any of this.
- **Pasted addresses.** **Block a site** keeps only the host of a pasted address, so an address that points to one page blocks the whole site. Kept as a known issue ([#87](https://github.com/GloBoiVic/clearpath/issues/87)).
- **Pairing once.** If the partner service's owner key changes, the screens show the service as unavailable, and the app can pair again only after `pairing.json` is deleted by hand.
- **Signing.** An ad-hoc signature can change between builds. In the VM, rebuilding didn't ask for permission again.

## Code map

| Path | What |
|---|---|
| `native/Sources/ClearpathCore` | Block list format and matching, the user's store, removals, community list, partner pairing, client and removal requests |
| `native/Sources/ClearpathBrowser` | Browser scripts, tab decisions, the monitor and the status report |
| `native/Sources/Clearpath` | The menu-bar app: panel, windows, setup, partner screens, the hourly check-in and Leave Clearpath |
| `app/` | Bundle resources: `Info.plist`, icon and block page. The build also bundles `clearpath/partner-copy.json` |
| `clearpath/` | The partner pairing service in Python and its approved copy. `mail.py` holds partner addresses and SMTP delivery, and `pairing_code.py` prints the code the app pairs with |
| `deploy/` | The server deployment: installer, systemd units, `clearpath-admin` and its Python helpers ([Hosting](#hosting)) |
| `scripts/vm/` | Helpers for driving a disposable VM |

The adapter and registry shape in `Browsers.swift` follows [AppJail](https://github.com/devsemih/appjail) (MIT, Semih Aslan). Digital Habits' `dh-blocker` has no license, so only its ideas were used, not its code.

## History

Clearpath first filtered DNS through a root LaunchDaemon on `127.0.0.1:53` with a browser configuration profile. In the real-world trial it looped with Tailscale MagicDNS and took the Mac offline ([#73](https://github.com/GloBoiVic/clearpath/issues/73), [#74](https://github.com/GloBoiVic/clearpath/issues/74)). Installing with a VPN already on rolled back ([#81](https://github.com/GloBoiVic/clearpath/issues/81)). Browser automation replaced it ([#86](https://github.com/GloBoiVic/clearpath/pull/86)), and the DNS code was removed. It remains in Git history.
