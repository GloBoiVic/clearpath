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
2. Go to `myaccount.google.com/security`, open **2-Step Verification** and turn it on with your phone.

You should see **2-Step Verification: On** on the Security page. Don't create an app password yet; that comes in Part 2.

### 2. Create the Google Cloud account

Use your own main Google account here, not the Clearpath one, so billing alerts reach an inbox you read.

1. Go to `console.cloud.google.com` and sign in.
2. Click **Start free** (or **Try for free**). Choose your country, read and accept the terms, and enter your payment card. Google starts a 90-day free trial with $300 of credit.
3. Click **Activate full account** (or **Upgrade** in the banner at the top) and confirm. Without this, Google stops every resource when the 90-day trial ends. Activating keeps the Always Free tier and the remaining credit. Charges beyond the free tier and credit would go to your card, which is what the budget alert in the next step watches for.

You should see the console's welcome page with no trial banner asking you to upgrade.

### 3. Add a $1 budget alert

1. Open the menu (☰) → **Billing** → **Budgets & alerts** → **Create budget**.
2. **Name:** `Clearpath $1`. **Time range:** Monthly. **Projects:** All. **Services:** All.
3. Under **Credits**, untick every credit type (Discounts, Promotions and others). The free-trial credit would otherwise hide real charges.
4. Click **Next**. **Budget type:** Specified amount. **Target amount:** `1`.
5. Click **Next**. Keep the thresholds at 50%, 90% and 100% of actual spend, and keep **Email alerts to billing admins and users** ticked.
6. Click **Finish**.

You should see `Clearpath $1` in the budget list with $0.00 spent.

### 4. Create the project

1. At the top of the console, click the project picker → **New project**. **Name:** `clearpath`. Click **Create**, then select the new project in the picker.
2. Open ☰ → **Compute Engine** → **VM instances**. If asked, click **Enable** for the Compute Engine API and wait a minute or two.

You should see an empty **VM instances** page for the `clearpath` project.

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

1. Open ☰ → **VPC network** → **Firewall** → **Create firewall rule**.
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
7. Leave everything else as it is. The monthly estimate on the right (around $7) doesn't subtract the free tier, so ignore it.
8. Click **Create**.

You should see `clearpath` with a green tick after a minute. Its **External IP** column shows an IPv6 address or nothing, never an IPv4 address.

### 8. Open a terminal on the VM

1. In the `clearpath` row, click **SSH**.
2. A new browser window opens. If it asks to authorize SSH-in-browser, click **Authorize**. It may say it is connecting through Cloud Identity-Aware Proxy; that is expected.

You should see a prompt ending in `@clearpath:~$`. Every command below is pasted into this window. To paste, use ⌘V, or the clipboard button if ⌘V doesn't work.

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
