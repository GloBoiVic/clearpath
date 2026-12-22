# Deploy the partner service

A step-by-step guide for putting the partner service on the internet at no cost. You do every step yourself: you create the accounts, type every password and key, and run every command on the server. Nobody else ever sees a secret.

**How it is hosted.** The service runs on Google Cloud's Always Free `e2-micro` VM. The VM has no public IPv4 address, because Google charges about $3.65 a month for one. It has a free public IPv6 address instead, and Tailscale Funnel gives the service a public `https://<name>.ts.net` address that anyone can open from an IPv4 or IPv6 network, without installing anything. The HTTPS connection ends on your VM: Tailscale relays encrypted traffic it can't read. The VM accepts no connections from the internet at all; only Google's own SSH proxy, which needs your Google login, can reach it.

Google Cloud's console changes its wording from time to time. If a label below doesn't match exactly, pick the closest one and note the difference when you report back.

## Part 1: Prove the hosting works

This part sets up the real VM and checks, before anything else is built on it, that it can reach everything it needs over IPv6, that Tailscale Funnel serves a public page, and that both survive a reboot. It takes about an hour and costs nothing. Nothing in this part sends email or touches your Mac's settings.

You need your Mac, a phone for Google's 2-Step Verification, and a payment card for Google Cloud's billing account (Google requires one even for the free tier).

### 1. Create the Clearpath Gmail account

This account sends Clearpath's email and owns the Clearpath tailnet, which keeps the server apart from any Tailscale devices you already have.

1. In a private browser window, go to `accounts.google.com/signup` and create a new Google account, for example `clearpath.<something>@gmail.com`. Use a password you keep in your password manager.
2. Go to `myaccount.google.com/security` and turn on **2-Step Verification**. Use a passkey or a security key as the second step, not a text message, and add your main email address under **Recovery email**.

You should see **2-Step Verification: On** on the Security page. This account controls the server's public address through Tailscale, and the VM and billing too if you use it for Google Cloud, so protect it as well as your main account. Don't create an app password yet; that comes in Part 2.

### 2. Create the Google Cloud account

Use your own main Google account here, not the Clearpath one. The account that holds Google Cloud can open a root terminal on the VM, which holds the owner key and your partners' addresses, and can spend money on your card. Keeping both behind your main account means someone who gets into the Clearpath account can't reach them. Budget alerts also go to this account, so they reach an inbox you read.

If you already set up Google Cloud with the Clearpath account, it works, but that one account then controls the email, the public address, the VM and the billing. Protect it as well as your main account (step 1), and do step 4's last item so budget alerts also reach your main address.

1. Go to `console.cloud.google.com` and sign in.
2. Click **Start free** (or **Try for free**). Choose your country, read and accept the terms, and enter your payment card. Google may start a 90-day free trial with $300 of credit, or set up a **Paid account** with no credit. Either way the Always Free tier applies.
3. If you got the trial, click **Activate full account** (or **Upgrade** in the banner at the top) and confirm. Without this, Google stops every resource when the 90-day trial ends. Activating keeps the Always Free tier and the remaining credit. Charges beyond the free tier and credit would go to your card, which is what the budget alert in the next step watches for.

**Skip Google's guided Cloud Setup.** The console may offer to set up an organization, folders and several projects for you (**Cloud Setup** or a setup checklist). Close it or choose to skip it. It links five projects to billing, which is a new account's limit, so creating `clearpath` in step 4 then fails with a quota error. Its organization also applies policies such as `compute.disableVpcExternalIpv6`, which blocks the free IPv6 address this guide depends on.

If it already ran: open ☰ → **Billing** → **Account management**. It lists the projects linked to billing, possibly by ID (`cs-project-…`) rather than name. For each project the wizard made (`prod`, `nonprod`, `development`, `central-logging-monitoring`, and `My First Project` if you don't use it for anything else), click ⋮ → **Disable billing**. Then shut each one down: select it in the project picker, open ☰ → **IAM & Admin** → **Settings** → **Shut down**. The wizard's organization, its folders and its `google-mpf-…` projects can stay; with no billing they cost nothing. In step 4, create `clearpath` with **Location: No organization**.

You should see the console's welcome page with no trial banner asking you to upgrade.

### 3. Add a $1 budget alert

1. Open the menu (☰) → **Billing** → **Budgets & alerts** → **Create budget**.
2. **Name:** `Clearpath $1`. **Time range:** Monthly. **Projects:** All. **Services:** All.
3. Under **Savings**, untick **Promotional credits** and leave everything else ticked, **Free tier credits** in particular. Google applies the free tier as a credit, so without it the budget counts the VM at full price, about $6 a month, and alerts you for nothing. Promotional credit, such as the trial's $300, would hide real charges.
4. Click **Next**. **Budget type:** Specified amount. **Target amount:** `1`.
5. Click **Next**. Keep the thresholds at 50%, 90% and 100% of actual spend, and keep **Email alerts to billing admins and users** ticked.
6. Click **Finish**.

You should see `Clearpath $1` in the budget list with $0.00 spent.

### 4. Create the project

1. At the top of the console, click the project picker → **New project**. **Name:** `clearpath`. If a **Location** field appears, choose **No organization**. Click **Create**, then select the new project in the picker.
2. Open ☰ → **Compute Engine** → **VM instances**. If asked, click **Enable** for the Compute Engine API and wait a minute or two.
3. Delete the network called `default` that enabling Compute Engine just made. Its firewall rules let anyone on the internet try SSH, remote desktop and ping, and nothing here uses it. Open ☰ → **VPC network** → **VPC networks** → `default` → **Delete VPC network** (or ⋮ → **Delete**), type `default` if asked, and confirm. It takes a minute or two.
4. Only if you set up Google Cloud with the Clearpath account, send the budget alerts to your main address too:
   - Open ☰ → **Billing** → **Budgets & alerts** → `Clearpath $1`.
   - Under **Manage notifications**, tick **Link Monitoring email notifications to this budget**. **Select project:** `clearpath`.
   - Click **Manage notification channels**. In the tab that opens, click **Add new** next to **Email**, enter your main address and a display name such as `Owner`, and click **Save**. If asked to enable the Cloud Monitoring API, click **Enable**.
   - Back on the budget, refresh the **Notification channels** list, select `Owner`, and click **Save**.
   - Open `Clearpath $1` again and check that **Notification channels** shows `Owner`. In Cloud Monitoring's notification channels page, check the address letter by letter: Google doesn't tell you when an alert can't be delivered.

You should see an empty **VM instances** page for the `clearpath` project, and no `default` network under **VPC networks**.

### 5. Create the private network

The VM needs a network with IPv6, which Google's default network can't offer.

1. Open ☰ → **VPC network** → **VPC networks** → **Create VPC network**.
2. **Name:** `clearpath-net`.
3. **Subnet creation mode:** Custom. Under **New subnet**:
   - **Name:** `clearpath-subnet`
   - **Region:** `us-central1`
   - **IP stack type:** IPv4 and IPv6 (dual-stack)
   - **IPv4 range:** `10.10.0.0/24`
   - **IPv6 access type:** External
   - **Private Google Access:** Off
   - Click **Done**.
4. Under **Firewall rules**, leave every suggested rule **unticked** (allow-icmp, allow-rdp, allow-ssh, allow-custom).
5. Click **Create**.

You should see `clearpath-net` in the list with one subnet in `us-central1`.

### 6. Allow SSH only from Google's proxy

1. Open ☰ → **Network Security** → **Cloud NGFW** → **Firewall policies**, and in the **VPC firewall rules** section click **Create firewall rule**. Older consoles have it at ☰ → **VPC network** → **Firewall**.
2. **Name:** `clearpath-allow-ssh-from-iap`. **Network:** `clearpath-net`. **Direction:** Ingress. **Action:** Allow.
3. **Targets:** All instances in the network. **Source filter:** IPv4 ranges. **Source IPv4 ranges:** `35.235.240.0/20`.
4. **Protocols and ports:** Specified protocols and ports → tick **TCP** → `22`.
5. Click **Create**.

You should see this one rule for `clearpath-net`. That address range is Google's Identity-Aware Proxy, which lets in only people signed in to your Google Cloud project. Nothing else on the internet can open a connection to the VM.

### 7. Create the VM

1. Open ☰ → **Compute Engine** → **VM instances** → **Create instance**.
2. **Machine configuration:**
   - **Name:** `clearpath`
   - **Region:** `us-central1 (Iowa)`. **Zone:** `us-central1-a`.
   - **Series:** E2. **Machine type:** `e2-micro`.
3. **OS and storage** → **Change**:
   - **Operating system:** Debian. **Version:** Debian GNU/Linux 13 (trixie), x86/64.
   - **Boot disk type:** **Standard persistent disk**. The default, Balanced, is not free.
   - **Size:** `30` GB.
   - Click **Select**.
4. **Data protection:** choose **No backups**. Snapshots are billed; Part 2 sets up backups that cost nothing.
5. **Networking** → expand the network interface:
   - **Network:** `clearpath-net`. **Subnetwork:** `clearpath-subnet`.
   - **IP stack type:** IPv4 and IPv6 (dual-stack).
   - **External IPv4 address:** **None**. This is what keeps the bill at $0.
   - **External IPv6 address:** Ephemeral (Automatic).
   - Leave **Allow HTTP traffic** and **Allow HTTPS traffic** unticked.
   - Click **Done**.
6. **Observability:** untick **Install Ops Agent**.
7. **Security** → **Identity and API access** → **Service accounts**: choose **No service account**. Nothing on the VM needs Google Cloud access, so there's no credential for anyone to take from it.
8. Leave everything else as it is. The monthly estimate on the right (around $6) doesn't subtract the free tier, so ignore it.
9. Before clicking **Create**, check that each of these defaults has changed:

   | Setting | Form's default | Set to |
   | --- | --- | --- |
   | Machine type | `e2-medium` | `e2-micro` |
   | Zone | Any | `us-central1-a` |
   | Boot disk | Balanced, 10 GB | Standard persistent disk, 30 GB, Debian 13 |
   | Data protection | Snapshot schedule `default-schedule-1` | No backups |
   | Network (nic0) | `default`, if it still exists | `clearpath-net` |
   | IP stack type | IPv4 | IPv4 and IPv6 (dual-stack) |
   | External IPv4 address | Ephemeral | None |
   | Ops Agent | Ticked | Unticked |
   | Service account | Compute Engine default | No service account |

10. Click **Create**.

You should see `clearpath` with a green tick after a minute. Its **External IP** column shows an IPv6 address or nothing, never an IPv4 address.

If you created the VM before this guide asked for **No service account**, fix it now: click `clearpath` → **Stop**, wait for it to stop, click **Edit**, choose **No service account** under **Identity and API access**, click **Save**, then **Start**.

### 8. Open a terminal on the VM

1. In the `clearpath` row, click **SSH**.
2. A new browser window opens. If it asks to authorize SSH-in-browser, click **Authorize**. It may say it is connecting through Cloud Identity-Aware Proxy; that is expected.

You should see a prompt ending in `@clearpath:~$`. Every command below is pasted into this window. To paste, use ⌘V, or the clipboard button if ⌘V doesn't work. Paste each command yourself. When you report what a command printed, leave out any password, verification code, Tailscale login link (step 10) and the pairing code (Part 3): never share those with anyone.

### 9. Check what the VM can reach

Paste this whole block and press Return. It only opens connections and reads public pages. It logs in nowhere and sends no email.

```bash
check() { if curl "$1" -sS -o /dev/null --max-time 15 "$2" 2>/dev/null; then echo "reachable   $1 $2"; else echo "UNREACHABLE $1 $2"; fi; }
for url in https://deb.debian.org/debian/ https://security.debian.org/debian-security/ \
    https://pkgs.tailscale.com/stable/ https://controlplane.tailscale.com/ \
    https://acme-v02.api.letsencrypt.org/directory \
    https://raw.githubusercontent.com/GloBoiVic/clearpath/main/README.md; do
  check -6 "$url"
done
check -6 https://github.com/
check -4 https://github.com/
python3 - <<'EOF'
import smtplib, ssl
try:
    with smtplib.SMTP("smtp.gmail.com", 587, local_hostname="localhost", timeout=20) as smtp:
        smtp.starttls(context=ssl.create_default_context())
        print("reachable   smtp.gmail.com:587 with STARTTLS over", "IPv6" if ":" in smtp.sock.getpeername()[0] else "IPv4")
except Exception as error:
    print("UNREACHABLE smtp.gmail.com:587:", type(error).__name__)
EOF
```

You should see `reachable` for the first six lines and for Gmail over IPv6, and `UNREACHABLE` for the two `github.com` lines. GitHub has no IPv6, and the VM has no way out over IPv4, which is expected: updates come from `raw.githubusercontent.com` instead. Copy the whole output for your report.

### 10. Create the Clearpath tailnet and connect the VM

1. On your Mac, in a private browser window, go to `login.tailscale.com/start` and choose **Sign up with Google**. Pick the **Clearpath Gmail account** from step 1, not your own. This creates a separate tailnet that holds only the server.
2. If Tailscale's welcome screens ask you to add a device, don't install anything on your Mac. Leave that tab open.
3. In the VM's SSH window, paste:

   ```bash
   curl -fsSL https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg | sudo tee /usr/share/keyrings/tailscale-archive-keyring.gpg >/dev/null
   curl -fsSL https://pkgs.tailscale.com/stable/debian/trixie.tailscale-keyring.list | sudo tee /etc/apt/sources.list.d/tailscale.list
   sudo apt-get update && sudo apt-get install -y tailscale
   sudo tailscale up --hostname=clearpath --accept-dns=false
   ```

4. The last command prints `To authenticate, visit:` and a link. Open that link in the **same private window** where you're signed in as the Clearpath account, and click **Connect**.

You should see `Success.` in the SSH window, and `clearpath` listed at `login.tailscale.com/admin/machines`.

### 11. Keep the VM signed in and turn on HTTPS

1. At `login.tailscale.com/admin/machines`, click the **…** menu on `clearpath` → **Disable key expiry**. Otherwise the VM drops off Tailscale after 180 days.
2. Go to `login.tailscale.com/admin/dns`. Under **Tailnet DNS name** you'll see a name like `tail1234.ts.net`. If you'd like a more readable one, choose **Rename tailnet** now and pick one. Your Mac's pairing is tied to this name for good, so settle it before Part 2.
3. On the same page, check **MagicDNS** is on, and under **HTTPS Certificates** click **Enable HTTPS**.

You should see **Expiry disabled** on the machine, and HTTPS shown as enabled.

### 12. Serve a test page through Funnel

1. In the SSH window, paste:

   ```bash
   mkdir -p ~/funnel-test && echo 'Clearpath funnel test' > ~/funnel-test/index.html
   python3 -m http.server 8765 --bind 127.0.0.1 --directory ~/funnel-test >/dev/null 2>&1 &
   sudo tailscale funnel --bg 8765
   ```

2. If it prints a link asking you to enable Funnel for the tailnet, open it in the Clearpath private window, approve, and paste the last line again.

You should see `Available on the internet:` followed by `https://clearpath.<your tailnet>.ts.net/` and `proxy http://127.0.0.1:8765`. Note that address: it becomes the service's permanent public address.

### 13. Open the test page the way a partner would

Wait two or three minutes for the address and its certificate to appear. Then, on your Mac:

1. Open the address in Safari. You should see `Clearpath funnel test` with a normal padlock.
2. In Terminal, run this, with your address in place of the example. It forces an IPv4 connection, as from a network without IPv6:

   ```bash
   curl -4 https://clearpath.tail1234.ts.net/
   ```

   You should see `Clearpath funnel test`.
3. On your phone, turn Wi-Fi off and open the address over mobile data. You should see the same page.

The first visit can take up to a minute while the certificate is issued.

### 14. Check it survives a reboot

1. In the SSH window, run `sudo reboot`. The window disconnects.
2. Wait two minutes, then click **SSH** on the VM again.
3. Paste:

   ```bash
   tailscale status
   sudo tailscale funnel status
   python3 -m http.server 8765 --bind 127.0.0.1 --directory ~/funnel-test >/dev/null 2>&1 &
   ```

4. Run the `curl -4` command from step 13 on your Mac again.

You should see `clearpath` online in `tailscale status`, the same address in `funnel status`, and `Clearpath funnel test` from `curl -4`. The test page itself had to be started again by hand; the real service will start on its own.

### 15. Remove the test page

```bash
sudo tailscale funnel reset
kill %1 2>/dev/null; rm -r ~/funnel-test
```

Leave the VM running and Tailscale installed.

### 16. Report back

Send back, for each step, either "OK" or the exact message you saw, plus:

- the whole output of step 9;
- the public address from step 12;
- the output of `curl -4` before and after the reboot.

Never include a password, a verification code or a Tailscale login link. If something fails, stop at that step and report it; don't work around it.

## Part 2: Install the service

Do this once Part 1 has passed and the deployment pull request is merged. You'll need the Clearpath Gmail account's password and about half an hour.

### 17. Create the Gmail app password

1. In a private window, sign in to the **Clearpath Gmail account** and go to `myaccount.google.com/apppasswords`.
2. **App name:** `Clearpath server`. Click **Create**.
3. Google shows a 16-letter password in a box. Leave this window open; you'll paste it in step 20. Don't save it anywhere else.

If the page says app passwords aren't available, check that 2-Step Verification is on for this account (step 1).

### 18. Pick the version to install

1. Go to `github.com/GloBoiVic/clearpath/commits/main`.
2. Next to the top commit, click the copy icon. That copies its full 40-character commit SHA. Always take it from this page: a commit from anywhere else might not be one you've reviewed.

Every install and update names the exact commit it installs, so the server only ever runs code you chose.

### 19. Install

In the VM's SSH window (Part 1, step 8), paste this with your commit in place of `PASTE-THE-SHA`:

```bash
c=PASTE-THE-SHA
curl -fsSL "https://raw.githubusercontent.com/GloBoiVic/clearpath/$c/deploy/install.sh" -o install.sh
sudo bash install.sh "$c"
```

It takes a few minutes. You should see `Installed. Next, set up email: sudo clearpath-admin smtp`.

The installer adds the `clearpath` user that runs the service, installs the service and a daily backup, turns on automatic security updates (for Debian and for Tailscale), and records the public address from Tailscale. It never asks for a password. The service and the nightly backup stay off until you enter the Gmail details in step 20.

### 20. Enter the Gmail details

```bash
sudo clearpath-admin smtp
```

1. At `Clearpath Gmail address:`, type the Clearpath Gmail address and press Return.
2. At `App password`, paste the 16-letter password from step 17 and press Return. Nothing appears as you paste; that's expected.

You should see `Saved. Only the service can read it.` and then `The service is running at https://clearpath.<your tailnet>.ts.net`. Close the app-password window; Google won't show that password again, and you don't need it again.

### 21. Check the service

```bash
sudo clearpath-admin status
```

You should see:

- `Service: active`
- `Address:` your `https://clearpath.<your tailnet>.ts.net` address
- `Email: sending`
- `Release:` the commit you installed
- `Backup: none yet`, until the first backup, from step 24 or the nightly run. After that it shows the latest backup and its age, and warns if the nightly backup stops working.
- `Funnel` pointing at `http://127.0.0.1:8765`

Then, on your Mac:

1. Open `https://clearpath.<your tailnet>.ts.net/invitation.js` in Safari. You should see a few lines of JavaScript with a normal padlock. That page comes from the Clearpath service through Funnel.
2. In Terminal, run this with your address:

   ```bash
   curl -4 -sS -o /dev/null -w '%{http_code}\n' https://clearpath.tail1234.ts.net/invitation.js
   ```

   You should see `200`.

### 22. Send yourself a test email

Use an address you own, such as your personal email.

```bash
sudo clearpath-admin test-email you@example.com
```

You should see `Gmail accepted it.` within a minute, then find an email titled **Clearpath test email** from **Clearpath** in that inbox. It's styled like the partner emails, with the Clearpath icon above the title, so it shows how they look in that mail app. Gmail often puts a new sender's first email in **Spam**, so look there if it isn't in the inbox. If it's in Spam, open it and click **Not spam** (or **Report not spam**). Partners' first emails may land in Spam too; Part 4 covers telling them.

### 23. Check a reboot

1. Run `sudo reboot`. Wait two minutes, then click **SSH** on the VM again.
2. Run `sudo clearpath-admin status`.

You should see the same output as step 21: the service and Funnel came back on their own.

### 24. Make your first backup copy

The server backs itself up every night and keeps two weeks of copies, but those copies live on the same disk. Keep one copy off the server:

1. Make a backup now and put a copy where the SSH window can download it:

   ```bash
   sudo clearpath-admin download
   ```

2. Copy the path it prints. In the SSH window's toolbar, click **Download file** (the down-arrow button), paste the path, and click **Download**.
3. Once the download has finished, press Enter in the SSH window. That deletes the copy in your home folder, which also goes after 30 minutes or when the window closes; the backup itself stays on the server.
4. On your Mac, put the downloaded file somewhere encrypted, then delete it from Downloads and empty the Trash. Either:
   - **An encrypted disk image.** Open **Disk Utility** → **File** → **New Image** → **Blank Image…**. Name it `Clearpath backups`, set **Size** to `100 MB` and **Encryption** to **256-bit AES (recommended)**, choose a password and save that password in your password manager, then click **Save**. Double-click the image to open it, drag the backup in, and eject it. Next time, double-click the image, enter its password and add the new backup. When it asks for the password, leave **Remember password in my keychain** unticked, so the image stays locked behind its own password.
   - **Your password manager**, if it can store files, for example as a document or an attachment to an item.

The backup holds the owner key and your partners' addresses, so treat it like a password. Deleting the Downloads copy doesn't reach traces on the Mac's disk or copies Time Machine may already have made, so keep FileVault on (System Settings → Privacy & Security → FileVault) and use an encrypted Time Machine disk. Repeat this once a month; [RUNBOOK.md](RUNBOOK.md#back-up) has the details.

## Part 3: Pair your Mac

Pair only once Parts 1 and 2 have passed. Pairing is permanent: Clearpath never lets the app pair with a different address.

### Check which Clearpath you have

Pairing needs a Clearpath built from the same commit you installed on the service (step 18), or later. An older Clearpath may have no **Partners** item in its menu.

1. On your Mac, in a full clone of the repository (not one made with `--depth`), get that commit and build it, with your commit in place of `PASTE-THE-SHA`:

   ```bash
   git fetch origin
   git checkout PASTE-THE-SHA
   ./build.sh --build-only
   ```

   Its last lines say the version and the commit, in the form `Clearpath 0.2.<number> (<commit>)`. The commit is the first 12 characters of the SHA you pasted. When you're done with that build, run `git checkout main` to put the clone back on `main`.
2. If it says `Clearpath 0.2.0 (unknown)`, the build couldn't count the commits, because the clone is shallow or isn't a git clone. Its version can't be compared with anything: make a full clone with `git clone`, then go back to 1.
3. In Finder, open Applications, select **Clearpath** and choose **File → Get Info**. Compare **Version** with the one the build printed.
   - The same version: Clearpath is up to date. Go on to [Pair](#pair).
   - A lower version, plain **0.2** (every build before versions were numbered) or **0.2.0** (a build that couldn't be numbered): update it first, below.
   - A higher version: the installed app was built from a later commit than the service, for example a newer `main` or a branch. It may expect service features this service doesn't have yet. Either update the service to that later commit first (docs/RUNBOOK.md → Update), or replace the app with the build you just made, below. Going back to an older app is safe only while the block list's format is unchanged, which it has been since the partner feature; a release that changes it says so.
   - No Clearpath in Applications: open the new build from `artifacts/Clearpath.app` and use **Move to Applications** in its setup assistant.

### Update an installed Clearpath

Your own blocks and, once paired, the pairing live in `~/Library/Application Support/Clearpath`, not in the app. Replacing the app keeps them.

**Never delete, move or rename `~/Library/Application Support/Clearpath`**, not even to put it back later. While Clearpath is running it makes a new, empty folder within seconds, and putting the old one back then replaces or duplicates it. Your own blocks and the pairing are lost. If it has already happened, quit Clearpath, then put the folder back and choose **Replace** when Finder asks: that replaces the new, empty folder with yours. **Keep Both** leaves your blocks in a folder Clearpath never reads.

1. Quit Clearpath: open its menu from the shield in the menu bar and click **Quit Clearpath**. Once you're paired and a partner has accepted, quitting emails your partners **Clearpath was quit**, and reopening emails them **Clearpath is running again**, so tell them beforehand that you're updating. ⌘Q also works while that menu or a Clearpath window is open. Ctrl+Q doesn't.
2. In Applications, move the old **Clearpath** to the Trash. If you drag the new app in while the old one is still there, or still running, macOS refuses it.
3. Open the new build from `artifacts/Clearpath.app` and use **Move to Applications** in its setup assistant. Clearpath reopens from Applications, and the assistant shows only what still needs something, then **Done**. If it says **An older Clearpath is in Applications**, quit the old one, move it to the Trash and click **Try again**.
4. A build you made yourself isn't notarized, so macOS may refuse to open it the first time. Right after opening the build you just made, open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** beside the line about Clearpath, then confirm. Only do this for the Clearpath you built from `artifacts/`, never for an app you don't recognise.
5. Check that **Version** in **Settings → General** is the new one, and that **Your sites** in **Blocked sites** still shows the count of your sites.

### Pair

1. In the SSH window:

   ```bash
   sudo clearpath-admin pairing-code
   ```

2. It prints a warning, then one line: your address, `#` and the owner key. Select and copy that line.
3. In Clearpath on your Mac, open **Partners**, paste the code and click **Connect**.
4. Clear the line from the SSH window: run `clear`, then close the window.

**What success looks like.** **Settings → Partners** no longer shows the **Pairing code** field, for good. It has a **Primary partner** and a **Backup partner** row. Each says **Not set** with **Invite…**, which opens a sheet with an **Email** field and **Send invitation**. The backup row says **A backup partner is strongly recommended.** There is no **Partner email isn’t going out** warning and no **Partner service unavailable**.

If it doesn't look like that:

- **A line under the pairing code** (the code isn't valid, was refused, or the service couldn't be reached): nothing was saved. Check the service with `sudo clearpath-admin status` (step 21), then paste the code and click **Connect** again.
- **Partner service unavailable**: the pairing was saved, but Clearpath can't reach the service right now or can't read its pairing. Don't pair again, since the code field doesn't come back. Check the service with `sudo clearpath-admin status`, then click **Refresh**.

## Part 4: Check everything with addresses you own

Before you invite a real partner, run the whole partner flow with your own addresses. Gmail ignores anything after a `+`, so `yourname+primary@gmail.com` and `yourname+backup@gmail.com` both reach your own inbox. For sites, use test domains such as `example.com`, `example.net` and `example.org`.

Some checks take real time, up to seven days, so start them together and tick them off as they arrive. Gmail may put the service's emails in **Spam** at first: look there for anything that doesn't arrive, and mark it **Not spam**.

| Check | What to do | What you should see |
| --- | --- | --- |
| Invitation | In **Partners**, invite `yourname+primary@gmail.com` as primary and `yourname+backup@gmail.com` as backup. | Two invitation emails. |
| Acceptance | Open each invitation and accept. | Both partners shown as accepted in **Partners**. |
| Approve | Block `example.com`, then ask to remove it. Approve from one of the emails. | The block is removed. |
| Deny | Block `example.net`, ask to remove it, and deny. | The block stays, and the request closes. |
| Timeout | Block `example.org`, ask to remove it, and answer neither email. | After seven days, the block is removed and both partners get a notice. |
| Quit notice | Click **Quit Clearpath** in the menu. Reopen Clearpath from Applications a few minutes later. | Both partners get **Clearpath was quit** within a minute or two, then **Clearpath is running again** within a minute or two of reopening, saying it was off for a few minutes and protection is on. |
| Unexpected stop | In Activity Monitor, select Clearpath and choose **Force Quit**. Reopen Clearpath from Applications a few minutes later. | Nothing at first. Within a minute or two of reopening, both partners get **Clearpath stopped unexpectedly**, saying it was off for at most the time since its last check-in, up to about an hour. |
| Missed check-in | Quit Clearpath for 25 hours. | Both partners get **Clearpath was quit** at once, then a missed check-in alert about 24 hours after the last check-in. Reopen Clearpath afterwards: both get **Clearpath is running again**, saying it was off for a day and about an hour. |
| Incomplete protection | Leave Clearpath running with protection incomplete for 25 hours, for example with Firefox open. | Both partners get an incomplete-protection alert. |
| Weekly note | Wait a week from acceptance. | Both partners get the weekly note. |
| Restart | While the `example.org` request is waiting, run `sudo systemctl restart clearpath`, and on another day `sudo reboot`. | The request, its links and the partner list are unchanged. |

**Before you invite a real partner, tell them to expect email from the Clearpath Gmail address.** Ask them to look in their spam or junk folder if the invitation doesn't arrive, mark it as not spam, and add the address to their contacts so later emails reach the inbox. A removal request or alert that sits unread in spam is one they never answer: a removal request then applies on its own after seven days.

When everything has passed, replace the test partners with real ones through **Partners**. Each change emails your test address for approval, which you can approve yourself.

## Part 5: Check the first bill is $0

After the first full calendar month:

1. Open ☰ → **Billing** → **Reports**.
2. On the right: **Time range** = last month, **Projects** = `clearpath`, **Group by** = SKU. Under **Savings**, untick **Promotional credits** and keep **Free tier credits** ticked, so trial credit hides nothing while the free tier still counts.
3. Look at the total cost for the month.

You should see a total of $0.00. A SKU line may show a cost with an equal free-tier saving against it; that's the free tier at work. Look in particular for **External IP** charges (there should be none, since the VM has no IPv4 address), **Balanced PD** (there should be none), and network egress beyond 1 GB. Send a screenshot of the report if you're unsure. The `Clearpath $1` budget also emails you when spending passes 50 cents, usually within a day.
