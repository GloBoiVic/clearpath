# Clearpath

A free, open-source macOS app that blocks adult and NSFW websites in Safari, Chrome, Brave, Edge and Vivaldi, without spyware.

## Mission

Adult content is one search away on the open web. Clearpath puts friction between the user and that content, so that at a moment of weakness the site is blocked. An accountability partner is the planned counterweight to bypass, and is in development.

**Core rule:** using the Mac with Clearpath feels identical to using it without, except adult and NSFW sites are blocked. Development work, VPNs, Tailscale, Docker, local networking, private browsing and normal browsing keep working. There is no pause.

**Privacy rule:** no browsing data, screenshots, history, blocked attempts or counts are stored or leave the Mac. Tab addresses exist in memory for one check only.

## Problem and user

Someone who wants reliable, voluntary protection from adult content on their own Mac, with a person they trust holding them accountable, and without a company watching their screen.

## Replaces

Covenant Eyes and similar paid accountability services, which charge a subscription and send screenshots of the user's screen to their servers. Also Screen Time content limits.

## The app

Clearpath is for personal use: one person, on their own Mac, who keeps their admin account. It passed a real-world trial on a daily-use Mac ([#54](https://github.com/GloBoiVic/clearpath/issues/54)). How it works is in [ARCHITECTURE.md](ARCHITECTURE.md).

**The promise.** Reasonable friction, not a wall. Clearpath doesn't fight an anti-tamper arms race: the user can stop macOS from reopening it, turn off its permission or edit its list. When it can't confirm protection, it says so plainly.

**What gets blocked**
- A community adult blocklist ([HaGeZi NSFW](https://github.com/hagezi/dns-blocklists)), updated automatically every week, plus sites the user adds. An update that loses many sites at once is refused, and one that adds many is used after it has shown up for about three days. A rule covers the domain and its subdomains.
- Mixed sites that expose NSFW content (Reddit, X, Tumblr) stay open by default and are one click away from the user's block list, as are other search engines (Brave Search, Startpage).
- A blocked tab goes to a page bundled with the app that says **Blocked by Clearpath**. The page carries nothing about the blocked address.

**Browsers.** Safari, Chrome, Brave, Edge and Vivaldi, in normal and private windows, including Brave's Tor windows. Firefox is out of the current scope, and Arc and Opera stay unsupported. Any app macOS lists as able to open web addresses counts as a browser, except a short reviewed list of apps that only pass links on to a browser. While a browser Clearpath can't check is open, the menu bar says protection is incomplete. A browser that is installed but not open doesn't change the shield.

**Status.** The menu-bar shield says **Protection is on** only when every open supported browser is being checked, the community list has loaded and macOS will reopen Clearpath if it is quit. Otherwise it names what is missing and how to fix it, such as a browser that needs Automation permission.

**The one-way lock.** Adding a block is instant. Removing one (an adult-list rule or the user's own site) applies seven days after the request, on the Mac's clock, until the app is paired with a partner service. Once paired, the service decides ([below](#in-development-partner-accountability)). Adding one of the user's own sites again cancels its request.

**Leaving.** **Leave Clearpath** asks the user to type **I understand I am removing Clearpath** and wait 60 seconds. It then removes the app, what keeps it running, its block list and its Automation permissions. No administrator password is needed. Once paired, it also tells the partner service, which emails the partners ([below](#in-development-partner-accountability)).

**The app.** A menu-bar app with no Dock icon. It runs as the signed-in user. Once it is in Applications, macOS opens it at login and again within seconds whenever it is quit or stops ([#150](https://github.com/GloBoiVic/clearpath/issues/150)), with or without a partner. There is no Quit there: **Leave Clearpath** is the way out. The user can still turn this off in macOS's Login Items; Clearpath then says protection is incomplete, and why. Its panel shows whether protection is on, what needs the user, the installed browsers and pending removals, and blocks a site in place. It opens windows for setup, settings, Blocked sites and Leave Clearpath.

## In development: partner accountability

Tracked in the [Partner accountability milestone](https://github.com/GloBoiVic/clearpath/milestone/2). The app pairs once with the partner service in `clearpath/` and invites, changes and removes partners from its partner screens ([#88](https://github.com/GloBoiVic/clearpath/issues/88)). It checks in with the service ([#92](https://github.com/GloBoiVic/clearpath/issues/92)) and, once paired, sends it removal requests ([#91](https://github.com/GloBoiVic/clearpath/issues/91)).

- **Partners.** A primary partner and an optional, strongly recommended backup, invited by email. Partners need no account.
- **Decisions.**
  - A removal request, a partner change or a partner removal is emailed to the accepted partners. A removal email names the requested site.
  - Opening the link only shows the request. The partner then taps **Approve** or **Deny**, so a mail scanner that opens the link decides nothing.
  - The first valid response is final. With no response, the request applies after seven days on the service's clock, counted from when the mail server accepted every partner's email, so a request whose email can't be sent stays blocked. The app's partner screens say when email isn't going out.
  - The seven days don't count time when partners' answers may have been refused because the service was full or stopped, as when someone keeps it busy on purpose or stops or suspends its server. That time is added to the window, however long it lasts, so nobody can make a request apply by keeping the service full or stopping it. A partner turned away is told to open the link again in a few minutes.
- **Removal requests once paired.**
  - The service decides every removal request, whether or not a partner has accepted. With no accepted partner, nobody is emailed and the request applies after seven days on the service's clock.
  - **Blocked sites** shows a request as waiting for a partner, denied with the block kept, or removed.
  - When the service can't be reached, refuses the pairing or answers unexpectedly, the request stays open and the block stays. The app never applies a removal on its own clock while paired.
  - When the service doesn't have a request, or has its id for another site, **Blocked sites** says so and the user can close the request. Closing keeps the block and frees the request's place, so removal can be requested again.
  - Requests made before pairing are cancelled when the app pairs, and can be made again.
  - Adding one of the user's own sites again cancels its request on the Mac only. A partner who answers later changes nothing.
- **Changing partners.**
  - An accepted partner is replaced through that approval, from the other partner or the one being replaced, and the replaced partner is told.
  - A replaced partner's open links stop working when the change applies. Requests still open then wait for the remaining partner or seven days.
  - An invitation created by an approved change is locked to the approved address. Invitations sent during setup can be corrected until they are accepted.
  - An accepted partner can be removed with nobody in their place through the same approval, from the other partner or the one being removed, and the removed partner is told. Their open links stop working when the removal applies, as for a replacement.
  - Removing the primary leaves the backup as the backup, and the empty slot takes a new invitation. Removing the only partner is allowed: afterwards, as without a partner, removal requests apply after seven days and nobody is told.
- **Check-ins.**
  - While paired, the app checks in at start and then hourly with two facts only: Clearpath is running, and whether protection is complete, the same judgement as the shield. After Clearpath stopped without the partners being told, the next check-in adds that fact, once.
  - Partners are alerted after 24 hours with no check-in, two minutes after the user quits Clearpath, and again when it opens after that, with how long it was off. When it reopens within the two minutes, one email says both. When Clearpath stopped any other way, they hear when it opens again.
  - Partners are alerted when every check-in for 24 hours reported incomplete protection, once per stretch of incomplete protection.
  - Partners get a weekly note that says only whether Clearpath checked in that week.
- **Hosting.**
  - The person who uses Clearpath hosts the service and its email account, at $0 ([#24](https://github.com/GloBoiVic/clearpath/issues/24)).
  - With deliberate effort they could stop the service or read a partner's link. The weekly note makes a stopped service visible.
  - A check-in reports what the app says. With the owner key from the Mac, they could also send check-ins that say protection is complete without Clearpath running.
- **Without a partner service,** removals wait seven days on the Mac's clock. Without a partner, nobody is told when Clearpath is removed.
- **Quitting Clearpath with a partner** ([#117](https://github.com/GloBoiVic/clearpath/issues/117)).
  - Clearpath normally reopens itself within seconds of a quit, for example from Activity Monitor. The partner service waits two minutes, and each accepted partner then gets one email: Clearpath was quit, and opened itself again after so many seconds.
  - When it doesn't open again in two minutes, for example because the user turned it off in Login Items, the partners get an email that Clearpath was quit. Quitting can't be prevented, and this doesn't try to: it decides only how soon partners hear.
  - The **Update** button quits the old version and opens the new one, so partners get the same one email.
  - Logging out, restarting or shutting down sends nothing.
  - One notice per quit, and none again until Clearpath has checked in since.
  - Clearpath's first check-in after a quit the partners were told of emails them, if they are still accepted: Clearpath is running again, how long since the quit on the service's clock, and whether protection is on. The Mac may have been off for part of that time, and the email says so. Without it, a short quit would look the same as a long one ([#148](https://github.com/GloBoiVic/clearpath/issues/148)).
  - Quits and stops that Clearpath comes back from in the hour after the first are counted instead of emailed one by one. Once an hour while they go on, one email says how many there were and how long Clearpath was off in all, at most.
  - Quitting never waits on the network for more than a few seconds. A notice that can't be sent, Force Quit and a crash are told when Clearpath opens again (below), or by the missed-check-in alert after 24 hours, which is unchanged.
- **Stopping without a notice** ([#149](https://github.com/GloBoiVic/clearpath/issues/149)).
  - Force Quit, a crash, a power loss, and a quit whose notice couldn't be sent tell nobody at the time. Clearpath's next check-in reports it, and each accepted partner gets one email: Clearpath stopped unexpectedly, is running again, and how long it was off at most.
  - The longest it can have been off is the time since the last check-in, on the service's clock, so editing files or the clock on the Mac can't shorten it.
  - Restarting the Mac afterwards doesn't excuse it. When Clearpath can't tell how its last run ended, it counts as an unexpected stop. The first run after installing doesn't.
  - An ordinary logout, restart or shutdown, Leave Clearpath and moving to Applications report nothing. A logout that was cancelled after Clearpath had quit does. A quit the partners were already told of isn't told twice.
- **Leaving Clearpath with a partner** ([#22](https://github.com/GloBoiVic/clearpath/issues/22)).
  - Leave Clearpath stays immediate: the same sentence and 60-second wait, then the partner service emails each accepted partner that Clearpath was removed, and the uninstall goes ahead. Partners are told, not asked, because the user can turn Clearpath off or move it to the Trash without asking anyone, and the missed-check-in alert covers those routes.
  - If the service can't be told, the uninstall still goes ahead, and partners hear through the missed-check-in alert after 24 hours.
  - After the notice the service sends no more check-in alerts or weekly notes, until Clearpath checks in again. Open removal requests and partner changes close with nothing applied and nobody replaced or removed.

## Deferred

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

- **On the Mac:** the block list (adult list, the user's blocks, allow exceptions), removal requests, when the community list last loaded or was refused, a larger list while it is being checked, which runs of Clearpath haven't ended normally (a random id, process number, start time and login session each, and whether macOS keeps it running) and, once paired, the partner service's address and owner key, in `~/Library/Application Support/Clearpath`. No history, log, counts, analytics or account.
- **Sent today:** one anonymous request a week to download the community list, one a day while an update is refused or a list that grew a lot is being checked, or one an hour while a download fails or no list is loaded. Once paired, the partner screens also ask the user's own partner service for partner status and send the invitations and changes the user makes, the app checks in with it hourly, adding a random id once after an unexpected stop, it tells it when the user quits Clearpath, it sends each removal request (its site and a random id) and asks for its outcome every minute until it is decided, backing off to once an hour while the service's answers about it keep failing, and Leave Clearpath tells it once that Clearpath is being removed. Nothing else.

## Done when

On a daily-use Mac, for a full day of normal use, Safari, Chrome and Brave block blocked sites in normal and private windows. Development tools, VPNs, Tailscale and local networking work as before. A removal applies only after seven days, the shield never shows protection that isn't there, and Leave Clearpath removes everything. All of this is proven in a disposable macOS VM before it touches a real Mac. The trial also watched for a background browser jumping to the front when a tab is redirected.

## Money

Free and open source (MIT). No paid Apple Developer Program for now. Cost is $0.

## Decisions

This brief states the rules that result from decisions. Who decided, when and why is recorded in the pull requests with the [`decision` label](https://github.com/GloBoiVic/clearpath/pulls?q=label%3Adecision).
