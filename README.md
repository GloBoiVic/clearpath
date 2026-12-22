# Clearpath

Clearpath is a free, open-source macOS menu-bar app that blocks adult websites in Safari, Chrome, Brave, Edge and Vivaldi, without spyware. It reads each open tab's address through Apple Events and sends a tab on a blocked site to a page bundled with the app. Addresses stay in memory for one check and are never saved or sent. Clearpath changes nothing in the Mac's networking, so VPNs, Tailscale, Docker and private browsing keep working.

See the [product brief](docs/BRIEF.md), the [architecture](docs/ARCHITECTURE.md) and the [design](docs/DESIGN.md).

## Build

On macOS 26 or later with the Swift toolchain:

```sh
./build.sh --build-only
```

This builds `artifacts/Clearpath.app`, ad-hoc signed, and changes nothing else. `./build.sh` without the flag also opens it. Opening the app starts protection: it creates `~/Library/Application Support/Clearpath`, downloads the community list and asks macOS for Automation permission for any open supported browser. Moving it to Applications and opening it at login are steps in its setup assistant. Agents ask the owner before doing any of this on a real Mac (`AGENTS.md` → Authorization).

## Use

- **Set up Clearpath** opens on first run, one step at a time: **Install** moves Clearpath to Applications, where macOS keeps it running; **Browsers** asks macOS to let Clearpath check Safari, Chrome, Brave, Edge and Vivaldi (macOS asks once per browser while that browser is open, so **Open** starts one that isn't running); **Sites** offers one-click blocks for Reddit, X, Tumblr and other search engines, or **Skip**; **Partners** connects a partner service and invites a partner, or continues without one; **Done** says honestly what is protected. Steps already done are skipped. Until setup is finished, the panel's **Settings** opens it.
- **Settings** has **General** (keeping Clearpath running, the community blocklist, the version and **Leave Clearpath…**), **Browsers** and **Partners**. Before Clearpath runs from Applications, the panel's **Settings** opens setup instead.
- The shield shows **Protection is on** when every open supported browser is being checked, the community blocklist has loaded and macOS will reopen Clearpath if it's quit. Otherwise it says what's missing, such as a browser that needs permission or an open browser Clearpath can't check, like Firefox.
- **Block a site** in the panel blocks a domain and its subdomains at once. In **Blocked sites**, **Check a site** says whether one domain is blocked and by which rule. The window shows your own sites and the adult list as counts, never site by site, lists your removal requests, with finished ones under **History**, and blocks a pasted list or a mixed site such as Reddit. **Request removal…** says what happens next and asks first. The panel's **Blocked sites** row shows how many requests are pending. A removal applies seven days after you request it, or, once Clearpath is paired with a partner service, when a partner approves it or seven days pass with no answer.
- The community list is [HaGeZi's NSFW list](https://github.com/hagezi/dns-blocklists), downloaded once a week, or once a day while an update is refused or being checked. Reddit, X and Tumblr stay open unless you block them.
- **Partners** opens **Settings → Partners**. It connects Clearpath once to your partner service with its pairing code, then shows one row per partner: **Invite…**, **Resend**, **Change email…** or **Change…** opens a sheet for that task. Partner status never changes the shield.
- **Clearpath keeps running.** From Applications, macOS opens it at login and again within seconds if it's quit or stops, so there is no Quit in its menu. You can turn that off in **System Settings → General → Login Items & Extensions**; Clearpath then says protection is incomplete. Once paired, partners hear when Clearpath was quit or stopped.
- **Updating:** open the newer build and click **Update**.
- **Leave Clearpath…**, in **Settings → General** once Clearpath runs from Applications, removes the app, what keeps it running, its block list and its Automation permissions after a typed sentence and a 60-second wait. It needs no administrator password. Once paired, it tells your partner service, which emails any partners you have that Clearpath was removed.

Your block list is in `~/Library/Application Support/Clearpath`.

## Develop

```sh
python3 -m venv .venv
swift test --package-path native --scratch-path artifacts/native-build
.venv/bin/python -m unittest discover -s tests -v
```

`AGENTS.md` → Verification lists the checks each change needs. Anything that touches browsers, permissions, install or uninstall is checked in a disposable macOS VM first ([docs/TESTING.md](docs/TESTING.md)), never on a real Mac.

## Partner service (in development)

`clearpath/` holds a Python pairing service for accountability partners: invitations, removal approvals and missed check-ins. It writes each email to a local outbox and, when given SMTP settings, sends it ([docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#partner-email)). Partner accountability is in development ([milestone](https://github.com/GloBoiVic/clearpath/milestone/2)). The app pairs with the service, manages partners, checks in hourly and sends removal requests. Its tests run with the Python suite.

The pairing code is the service's public HTTPS origin, `#` and its owner key. Print it on the service's machine and paste it into **Partners** once:

```sh
python3 -m clearpath.pairing_code --state-dir <state folder> --public-origin https://<host>
```

Anyone with the code can manage your partners, so keep it nowhere else.

To put the service online at no cost, on Google Cloud's free tier behind Tailscale Funnel, follow the step-by-step [deployment guide](docs/DEPLOY.md). The [runbook](docs/RUNBOOK.md) covers updates, backups, key rotation and tearing it down.

## Contributing

Work from a GitHub issue and deliver changes through pull requests. `AGENTS.md` holds the project's rules for agents and people alike.

## License

MIT. See [LICENSE](LICENSE).
