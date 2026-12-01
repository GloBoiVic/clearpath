# Clearpath

A free, open-source macOS app that blocks adult and NSFW websites in Safari, Chrome and Brave, without spyware.

## Mission

Adult content is one search away on the open web. Clearpath puts friction between the user and that content, so that at a moment of weakness the site is blocked. An accountability partner is the planned counterweight to bypass, and is parked until Victor restarts it.

**Core rule:** using the Mac with Clearpath feels identical to using it without, except adult and NSFW sites are blocked. Development work, VPNs, Tailscale, Docker, local networking, private browsing and normal browsing keep working. There is no pause.

**Privacy rule:** no browsing data, screenshots, history, blocked attempts or counts are stored or leave the Mac. Tab addresses exist in memory for one check only.

## Problem and user

Someone who wants reliable, voluntary protection from adult content on their own Mac, with a person they trust holding them accountable, and without a company watching their screen. Today the user is Victor, on his own Mac.

## Replaces

Covenant Eyes and similar paid accountability services, which charge a subscription and send screenshots of the user's screen to their servers. Also Screen Time content limits.

## The trial build

The goal is to finish Clearpath and use it. The real-world trial ([#54](https://github.com/GloBoiVic/clearpath/issues/54)) passed on 2026-12-01, and Clearpath stays installed. It runs on Victor's Mac only, and he keeps his admin account. How it works is in [ARCHITECTURE.md](ARCHITECTURE.md).

**The promise.** Reasonable friction, not a wall. Clearpath doesn't fight an anti-tamper arms race: the user can quit it, turn off its permission or edit its list. When it can't confirm protection, it says so plainly.

**What gets blocked**
- A community adult blocklist ([HaGeZi NSFW](https://github.com/hagezi/dns-blocklists)), updated automatically every week, plus sites the user adds. A rule covers the domain and its subdomains.
- Mixed sites that expose NSFW content (Reddit, X, Tumblr) stay open by default and are one click away from the user's block list, as are other search engines (Brave Search, Startpage).
- A blocked tab goes to a page bundled with the app that says **Blocked by Clearpath**. The page carries nothing about the blocked address.

**Browsers.** Safari, Chrome and Brave, in normal and private windows. Firefox is out of the current scope. Brave's Tor windows are left as they are, and their protection is unverified. While a browser Clearpath can't check is open, the menu bar says protection is incomplete.

**Status.** The menu-bar shield says **Protection is on** only when every open supported browser is being checked and the community list has loaded. Otherwise it names what is missing and how to fix it, such as a browser that needs Automation permission.

**The one-way lock.** Adding a block is instant. Removing one (an adult-list rule or the user's own site) applies seven days after the request, on the Mac's clock. Adding one of the user's own sites again cancels its request.

**Leaving.** **Leave Clearpath** asks the user to type **I understand I am removing Clearpath** and wait 60 seconds. It then removes the app, its login item, its block list and its Automation permissions. No administrator password is needed.

**The app.** A menu-bar app with no Dock icon. It runs as the signed-in user and opens at login. Its panel shows status per browser, pending removals and **Block a site**. It opens windows for setup, the blocked-sites list and Leave Clearpath.

## Deferred

- **Partner accountability** (parked until Victor restarts it; starts with [#88](https://github.com/GloBoiVic/clearpath/issues/88)): partner approval of removals, alerts, missed check-ins and partner-approved uninstall. The pairing service in `clearpath/` is kept as it was, and the app doesn't connect to it.
- SafeSearch on Google, Bing and DuckDuckGo.
- Stronger removal friction.
- Firefox.

## Not in scope

- Distribution to other people, a public website or an installer for others.
- Discord or text-message alerts, and a community for finding a partner.
- YouTube Restricted Mode, and blocking adult content inside mixed sites without blocking the whole site.
- Any pause or temporary off switch.
- Changing the Mac's DNS, network settings, proxies or certificates; browser profiles; root services; reading page content.

## Data

- **On the Mac:** the block list (adult list, the user's blocks, allow exceptions), removal requests and when the community list last loaded, in `~/Library/Application Support/Clearpath`. No history, log, counts, analytics or account.
- **Sent:** one anonymous request a week to download the community list. Nothing else.

## Done when

On Victor's Mac, for a full day of normal use, Safari, Chrome and Brave block blocked sites in normal and private windows. Development tools, VPNs, Tailscale and local networking work as before. A removal applies only after seven days, the shield never shows protection that isn't there, and Leave Clearpath removes everything. All of this is proven in a disposable macOS VM before it touches Victor's Mac. The trial also watched for a background browser jumping to the front when a tab is redirected.

## Money

Free and open source (MIT). No paid Apple Developer Program for now (Victor, 2026-11-21). Cost is $0.

## Decisions

| Decision | Made by | Why |
|---|---|---|
| Onboard with the `python-tool` pack | agent | The code on `main` is Python; no pack fits a Swift + Python mix yet |
| Proof: unit tests and policy validation | agent | They are the repo's own checks and pass |
| The agent squash-merges once proof and review pass; PRs touching Hard stops, `AGENTS.md`, `.claude/`, `.githooks/` or the PR template wait for Victor | Victor, 2026-11-21 | |
| Extra Hard stops: changing this Mac's DNS or network settings; installing a configuration profile, system extension, certificate or browser policy; anything with `sudo`; sending queries to a public DNS server | Victor accepted the recommendation, 2026-11-21 | The repo's own docs already say host changes need his authorization |
| Repo stays public | Victor (existing setting) | It was already public before onboarding |
| V1 product as described under V1 above: Victor's Mac only, admin account kept, partner alerts instead of anti-tamper, one-way lock, no pause, no YouTube forcing, email only | Victor, 2026-11-21 | Friction at the moment of weakness, without spyware |
| No paid Apple Developer Program for now; V1 uses a local DNS service | Victor, 2026-11-21 | Get it built and running first |
| Menu-bar app for V1 | Victor, 2026-11-21 | Stays out of the way |
| First valid response is final | Victor, 2026-11-21 | Either partner can act immediately. A denial that arrives first stops the request. |
| Open the email link, then tap Approve or Deny | Victor, 2026-11-21 | Opening the link leaves the decision pending, including when a mail scanner opens it. |
| A replaced partner's open links stop working when the change applies; open requests then wait for the remaining partner or seven days | Victor accepted the recommendation, 2026-11-25 | A replaced person loses all say at once. The new partner gets only requests made after they accept. |
| Partner-change emails show both the current and the new partner's address | Victor accepted the recommendation, 2026-11-25 | Deciders know who is leaving and who is coming in. |
| An invitation created by an approved partner change is locked to the approved address. It can be resent to that address; a different address needs a new partner change. Invitations sent during setup stay freely correctable until accepted. | Victor accepted the recommendation, 2026-11-25 | Closes a loophole where the owner could re-point an approved invitation to an address they control |
| An accepted partner can be replaced, not removed without a replacement, for now ([#49](https://github.com/GloBoiVic/clearpath/issues/49)) | Victor accepted the recommendation, 2026-11-25 | Keeps the change to what #18 asked |
| Install Clearpath from the setup window | Victor, 2026-11-25 | The app moves to Applications, opens at login, and asks for the Mac password once. |
| Run the trial without a partner | Victor, 2026-11-25 | The trial setup can finish without a configured partner service. |
| Solo removals count seven days on the Mac's clock; documented as a known limit | Victor, 2026-11-26 | A solo install has no partner server to keep time. Moving the clock forward is no weaker than a solo admin uninstalling at once. |
| Ship Uninstall now for the trial | Victor, 2026-11-25 | “Build 'Uninstall now' as your way out. Everything gets removed: the app, the filter, and the browser settings. The partner-approved uninstall comes later.” |
| Allow clean uninstall and use the missed-check-in alert | Victor accepted the recommendation, 2026-11-21 | The service sends a specific uninstall email when it receives an event. The 24-hour alert covers a missed event. |
| Browser automation in Safari, Chrome and Brave becomes the production architecture, subject to the real-world trial. DNS infrastructure, privileged services, browser profiles and redundant implementations are retired once the replacement is integrated and verified. Defer SafeSearch. Firefox out of current scope. Brave's Tor windows unchanged, their protection documented as unverified. Bundled local block page approved. Measured memory and the Safari race limitation accepted for now. The V1 text above is superseded where it conflicts, until the migration PR rewrites this brief | Victor, 2026-11-29 ([#84](https://github.com/GloBoiVic/clearpath/pull/84)) | DNS filtering fought VPNs and took the Mac offline in the trial |
| Partner accountability development is frozen until the real-world trial succeeds | Victor, 2026-11-29 | Finish Clearpath and start using it |
| Align with Victor-kit 2.0. Browsing approved test websites in a disposable VM is ordinary browsing; direct DNS infrastructure experiments need their own approval. The approvals and merge policy in `AGENTS.md` replace the Hard stops and merge rule above | Victor, 2026-11-29; the merge policy is proposed in #85 and approved by Victor's merge | Separate everyday VM testing from DNS infrastructure work |
| Production migration: the app runs browser automation itself as the signed-in user, keeps its block list in a user-owned folder, keeps the seven-day removal wait and downloads the community list itself. The DNS filter, root services, browser profile, SafeSearch mappings and the proof-of-concept tools are removed | Victor approved the scope, 2026-11-29; built in the migration PR | One app with nothing privileged to install or recover |
| While partner work is frozen, the app has no partner screens. The Python pairing service stays as it was, with its tests | Agent, within the approved scope, 2026-11-29 | The partner screens only worked against a local test service, and their removal path ran through the retired root service |
| Moving to Applications copies the app as the user, with no administrator prompt. The bundle id becomes `io.clearpath.Clearpath` | Agent, 2026-11-29 | Nothing privileged is left to install. Nothing was installed under the old id outside VMs |
| A running browser Clearpath can't check, such as Firefox, makes the status incomplete | Agent, 2026-11-29 | Honest status: that browser isn't protected |
| The real-world trial passed: two days of normal use with blocking in Safari, Chrome and Brave, and Tailscale working as before. Clearpath stays installed. Partner accountability stays parked until Victor restarts it | Victor, 2026-12-01 ([#54](https://github.com/GloBoiVic/clearpath/issues/54)) | Victor judged the trial passed: no problems with Clearpath beyond his own import (#87) |
| Pasted page addresses that become whole-site blocks stay a known issue, worked on if it surfaces again | Victor, 2026-12-01 ([#87](https://github.com/GloBoiVic/clearpath/issues/87)) | The one case was his own import |

Earlier rows describe the DNS design. Where they conflict with the rows from 2026-11-29, the later rows apply. The row from 2026-12-01 replaces the freeze in the 2026-11-29 rows: partner work is parked until Victor restarts it.

Approved by Victor on 2026-11-21.
