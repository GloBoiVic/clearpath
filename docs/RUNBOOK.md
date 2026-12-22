# Partner service runbook

How to run the deployed partner service day to day. [DEPLOY.md](DEPLOY.md) sets it up the first time. Every command here runs in the VM's SSH window: Google Cloud console → **Compute Engine** → **VM instances** → **SSH** on `clearpath`. That works from any browser, so nothing depends on your Mac being online.

## How it's hosted

| Piece | Where | Notes |
| --- | --- | --- |
| VM | Google Cloud project `clearpath`, `e2-micro` in `us-central1`, Debian 13, 30 GB standard disk | Always Free. No external IPv4 address, which would cost about $3.65 a month. A free external IPv6 address. No service account. |
| Network | VPC `clearpath-net`, one firewall rule: SSH from Google's IAP range `35.235.240.0/20` | Nothing on the internet can open a connection to the VM. |
| Public address | `https://clearpath.<tailnet>.ts.net` through Tailscale Funnel | TLS ends in `tailscaled` on the VM with a Let's Encrypt certificate it renews itself. Funnel's relays pass encrypted traffic they can't read. Reachable over IPv4 and IPv6 without Tailscale. |
| Tailnet | Its own tailnet, signed in with the Clearpath Gmail account, holding only the VM | Kept apart from any other Tailscale devices you own. Don't add other devices to it. `tailscaled` uploads no logs to Tailscale. |
| Service | `clearpath.service`, run by the unprivileged `clearpath` user, listening on `127.0.0.1:8765` only | Funnel forwards to it and keeps the request's Host, so the service still refuses any host but its own. |
| Code | `/opt/clearpath/releases/<commit>`, with `/opt/clearpath/current` pointing at the running one | Owned by root, read-only to the service. The last three releases are kept. |
| State | `/var/lib/clearpath`: `owner-key`, `pairing.sqlite3`, `mail/` (the outbox) | Private to the `clearpath` user. |
| Settings | `/etc/clearpath/clearpath.env` (public address), `/etc/clearpath/smtp.json` (Gmail login) | `smtp.json` is readable only by the service user. The service can't change either file. |
| Backups | `/var/backups/clearpath`, daily at 03:00–03:30 UTC, 14 kept | Root only. Keep a monthly copy off the server ([Back up](#back-up)). |
| Updates | Debian security and stable updates and Tailscale updates install daily | `needrestart` restarts services using an updated library. An update that needs a reboot, such as a new kernel, reboots the VM at 04:00 UTC. The service and Funnel start again on their own. |
| Email | Gmail SMTP, `smtp.gmail.com:587` with STARTTLS, an app password | Gmail allows 500 messages a day. |

`sudo clearpath-admin` is the one command for the service. `sudo clearpath-admin status` shows whether it runs, whether email is going out, which release runs, the latest backup and the Funnel setup.

## Deploy

Follow [DEPLOY.md](DEPLOY.md), Parts 1 and 2.

## Update

1. Copy the full commit SHA of the version you want: always a commit listed at `github.com/GloBoiVic/clearpath/commits/main`. GitHub also serves commits from other people's forks under this repository's address, so a SHA from anywhere else could be code nobody reviewed.
2. In the SSH window:

   ```bash
   c=PASTE-THE-SHA
   curl -fsSL "https://raw.githubusercontent.com/GloBoiVic/clearpath/$c/deploy/install.sh" -o install.sh
   sudo bash install.sh "$c"
   ```

You should see `The service is running at https://…`. The installer fetches each file from `raw.githubusercontent.com` at that commit, checks the Python compiles, switches `/opt/clearpath/current` and restarts the service. `github.com` itself can't be reached from the VM, because it has no IPv6 and the VM has no IPv4 route out.

**Update the service before the app.** A newer Clearpath can send something an older service refuses, and its check-ins then fail until the service is updated. Then open the new app and click **Update** ([DEPLOY.md](DEPLOY.md#update-an-installed-clearpath)).

**Roll back** the same way with the earlier commit's SHA. `sudo clearpath-admin status` shows the running one under `Release`.

Migrations: the service upgrades its own database when it starts. Take a backup first (`sudo clearpath-admin backup`) before an update a pull request says changes the stored data. Rolling back across such an update means restoring that backup.

## Restart and logs

```bash
sudo systemctl restart clearpath
sudo clearpath-admin status
sudo journalctl -u clearpath -n 50
```

The service logs only fixed sentences, such as *Email delivery failed: the mail server refused the login.* It never logs addresses, links, keys or request details.

## Back up

The server makes a backup every night and keeps 14. The nightly backup starts once the Gmail details are entered with `sudo clearpath-admin smtp`; until then the service and the backup timer are both off. Each backup stops the service for about a second, so the database and the outbox are copied together. A service you stopped on purpose stays stopped. If the state folder holds anything unexpected, the backup stops with a message rather than making a copy that couldn't be restored. `sudo clearpath-admin status` shows the latest backup's age and says so when the nightly backup has stopped working.

**Make one now:** `sudo clearpath-admin backup` saves one on the server and prints its path. That folder is readable only by root, so the SSH window can't download from it.

**Keep a copy off the server, once a month and before risky changes:**

1. `sudo clearpath-admin download` makes a backup, puts a copy in your home folder and prints its path.
2. In the SSH window, click **Download file**, paste the printed path and click **Download**.
3. Once the download has finished, press Enter in the SSH window. The copy in your home folder is deleted. It is also deleted if you stop the command, close the window or leave it for 30 minutes.
4. On your Mac, move the file into encrypted storage, such as an encrypted disk image or your password manager's file storage ([DEPLOY.md](DEPLOY.md#24-make-your-first-backup-copy), step 24, shows how). Then delete it from Downloads and empty the Trash.

A backup holds the owner key and your partners' addresses. Anyone with it can manage your partners, so treat it like a password.

## Restore

**On the same VM**, from one of its own backups:

```bash
ls /var/backups/clearpath
sudo clearpath-admin restore /var/backups/clearpath/clearpath-<time>.tar.gz
```

**From a downloaded copy:** in the SSH window click **Upload file**, choose the backup, then run `sudo clearpath-admin restore ~/clearpath-<time>.tar.gz` and `rm ~/clearpath-*.tar.gz`.

The restore checks the file first: only the owner key, the database and the outbox, a valid key and an undamaged database. Anything else stops it with nothing changed. The state it replaces is kept beside it in `/var/lib/clearpath.before-restore-<time>`. Delete that folder once you're happy, since it holds an owner key too.

What a restore brings back: the owner key the backup holds; partners and their status; open requests and their seven-day windows, which don't count the time since the backup (for backups made by a version that holds downtime; an older backup's windows count it); and any email that was waiting. Email already sent after the backup may be sent again, and changes made after it are lost. A backup made before an owner key rotation brings back the old key, and the paired Mac then can't reach the service until it pairs again.

## Rebuild on a new VM

If the VM or its disk is lost:

1. At `login.tailscale.com/admin/machines`, remove the old `clearpath` machine, so the new one can take the same name.
2. Follow [DEPLOY.md](DEPLOY.md) steps 7 to 11 to create the VM and connect it with `--hostname=clearpath`. In step 10, sign in to the existing Clearpath tailnet rather than creating one: open the login link signed in as the Clearpath Gmail account.
3. Run `tailscale status` and check the address is exactly the old one. If it reads `clearpath-1`, rename the machine to `clearpath` in the admin console and run `sudo tailscale up --hostname=clearpath --accept-dns=false` again.
4. Install (DEPLOY.md step 19), restore your latest off-server backup ([Restore](#restore)), then enter the Gmail details (step 20).

## Public address

The paired Mac trusts one address for good: `https://clearpath.<tailnet>.ts.net`. It changes if the tailnet is renamed, the machine is renamed, or a new machine takes a different name. So:

- Don't rename the tailnet or the machine after pairing.
- The installer refuses to continue when Tailscale reports a different address from the one recorded in `/etc/clearpath/clearpath.env`, so a changed address never goes unnoticed.

If the address has changed for good, Clearpath on the Mac has to pair again: delete `~/Library/Application Support/Clearpath/pairing.json`, quit Clearpath in Activity Monitor, and pair with the new code once it has reopened itself. Before deleting it, make sure no removal request is open in **Blocked sites**: requests made while paired never apply once the pairing is gone ([ARCHITECTURE.md](ARCHITECTURE.md#known-limits)). Then delete `/etc/clearpath/clearpath.env`, rerun the installer and print the new pairing code.

## Rotate the owner key

Rotate it if the pairing code or a backup may have been seen by someone else.

1. On the Mac, check no removal request is open in **Blocked sites**.
2. On the server: `sudo clearpath-admin rotate-owner-key` and type `rotate`. It makes a backup, writes a new key and restarts the service. The old key stops working at once.
3. On the Mac, delete `~/Library/Application Support/Clearpath/pairing.json`, then quit Clearpath in Activity Monitor. The app can't pair again while that file exists.
4. Clearpath reopens itself. Pair with the new code: `sudo clearpath-admin pairing-code` ([DEPLOY.md](DEPLOY.md#part-3-pair-your-mac), Part 3).

Partners, their status and open partner changes stay as they were. Every backup made before the rotation, on the server and off it, still holds the old key: make a new off-server copy now and delete the older ones you keep.

## Rotate the Gmail app password

Do this if the app password may have leaked, or after changing the Clearpath Gmail account's password, which revokes every app password.

1. Create a new app password at `myaccount.google.com/apppasswords` while signed in to the Clearpath account ([DEPLOY.md](DEPLOY.md#17-create-the-gmail-app-password), step 17).
2. On the server: `sudo clearpath-admin smtp`, enter the address and the new app password. It replaces the old settings and restarts the service.
3. On the same Google page, delete the old app password.
4. `sudo clearpath-admin status` should show `Email: sending`. Mail that waited meanwhile goes out now; no decision window started while it waited.

If email stops (`Email: failing`, or the app's partner screens say email isn't going out), the most common cause is a revoked app password. Check `sudo journalctl -u clearpath -n 20` and rotate it.

## Tailscale

- **Key expiry** is turned off for the machine (DEPLOY.md step 11). If it ever expires, `tailscale status` says so: run `sudo tailscale up --hostname=clearpath --accept-dns=false` and open the link signed in as the Clearpath account.
- **Funnel** is set by `clearpath-admin start` and survives restarts. `sudo tailscale funnel status` shows it. To take the service off the internet without stopping it: `sudo tailscale funnel reset`. To put it back: `sudo clearpath-admin start`.
- **Isolation.** The tailnet holds only this VM. Don't install Tailscale on other devices with the Clearpath account, and don't turn on Tailscale SSH for this machine.

## Costs

The `Clearpath $1` budget emails you when anything costs money, usually within a day of the charge. The free tier covers one `e2-micro`, 30 GB of standard disk and 1 GB of outbound traffic a month from these US regions. Things that would cost money: adding an external IPv4 address, a balanced or SSD disk, snapshots, a second VM, or a region other than `us-central1`, `us-west1` or `us-east1`. [DEPLOY.md](DEPLOY.md#part-5-check-the-first-bill-is-0), Part 5, shows how to read the bill.

## Tear down

1. **Tell the partners first.** In Clearpath, use **Leave Clearpath**, which emails the partners that Clearpath was removed. Or, to keep Clearpath without partners, tell them yourself. Once the service is gone, nobody hears anything more.
2. Optional: download a last backup ([Back up](#back-up)).
3. **Google Cloud:** ☰ → **IAM & Admin** → **Settings** → **Shut down**, and type the project ID. This stops billing for the project at once and deletes the VM, disk, network and backups after 30 days. To stop paying anything at all, also close the billing account under **Billing** → **Account management**.
4. **Tailscale:** at `login.tailscale.com/admin/settings/general`, **Delete tailnet**.
5. **Gmail:** delete the app password at `myaccount.google.com/apppasswords`. The account's Sent folder holds the emails the service sent, decision links included. Delete the account if you no longer need it.
6. **Mac:** if you kept Clearpath, it shows the partner service as unavailable until `pairing.json` is deleted ([Public address](#public-address)).
