#!/bin/bash
# Day-to-day administration of the deployed Clearpath partner service.
# Installed as /usr/local/sbin/clearpath-admin. Run it with sudo. See docs/RUNBOOK.md.
set -euo pipefail
umask 077

CODE=/opt/clearpath/current
CONFIG=/etc/clearpath
STATE=/var/lib/clearpath
BACKUPS=/var/backups/clearpath
PORT=8765
KEEP_BACKUPS=14
DOWNLOAD_WAIT=1800  # seconds a downloadable copy waits for Enter before it is deleted anyway

die() { echo "clearpath-admin: $*" >&2; exit 1; }

ops() { (cd "$CODE" && /usr/bin/python3 -B -E -s -m deploy.ops "$@"); }
# Anything that writes inside the service's own folder runs as the service, never as root.
ops_as_service() { (cd "$CODE" && runuser -u clearpath -- /usr/bin/python3 -B -E -s -m deploy.ops "$@"); }

origin() {
    local line
    line=$(grep -E '^CLEARPATH_PUBLIC_ORIGIN=https://' "$CONFIG/clearpath.env" 2>/dev/null) ||
        die "No public address is recorded. Run the installer first."
    echo "${line#CLEARPATH_PUBLIC_ORIGIN=}"
}

mail_status() { ops_as_service mail-status "$STATE" "$(origin)"; }

start() {
    [[ -f $CONFIG/smtp.json ]] || die "Email isn't set up yet. Run: sudo clearpath-admin smtp"
    origin >/dev/null
    systemctl enable --quiet clearpath.service clearpath-backup.timer
    systemctl restart clearpath.service
    systemctl start clearpath-backup.timer
    sleep 2
    if ! systemctl is-active --quiet clearpath.service ||
            [[ $(mail_status) == "not answering" ]]; then
        die "The service didn't start. See: sudo journalctl -u clearpath -n 20"
    fi
    tailscale funnel --bg --yes "$PORT" >/dev/null
    echo "The service is running at $(origin)"
}

smtp() {
    local sender password
    read -rp "Clearpath Gmail address: " sender
    read -rsp "App password (hidden as you type): " password
    echo
    id clearpath >/dev/null 2>&1 || die "Run the installer first."
    install -d -m 0750 -o root -g clearpath "$CONFIG"
    printf '%s\n%s\n' "$sender" "$password" | ops smtp-config "$CONFIG/smtp.json" ||
        die "Nothing was saved."
    password=
    # The service only reads a configuration owned by its own user and closed to everyone else.
    chown clearpath:clearpath "$CONFIG/smtp.json"
    echo "Saved. Only the service can read it."
    if [[ -f /etc/systemd/system/clearpath.service ]]; then start; fi
}

# Copy the state of the stopped service to a new backup. Sets $saved to its path. Called directly,
# never inside $( ): bash ignores set -e there, so a failed step would still look like a backup.
archive_stopped() {
    local destination
    install -d -m 0700 -o root -g root "$BACKUPS"
    destination=$BACKUPS/clearpath-$(date -u +%Y%m%dT%H%M%SZ).tar.gz
    # Roll back any transaction the stop cut short, as the service would when it next starts.
    ops_as_service settle "$STATE"
    ops archive "$STATE" "$destination"
    find "$BACKUPS" -maxdepth 1 -name 'clearpath-*.tar.gz' -type f -printf '%T@ %p\n' |
        sort -rn | tail -n +$((KEEP_BACKUPS + 1)) | cut -d' ' -f2- | xargs -r rm -f --
    saved=$destination
}

# Whether the service is running or about to: active, or waiting to restart after a failure.
running() {
    case $(systemctl is-active clearpath.service || true) in
        active | activating | reloading) return 0 ;;
        *) return 1 ;;
    esac
}

# Stop the service, copy its state to a new backup and start it again. Sets $saved to the backup's path.
make_backup() {
    # A stopped service gives a consistent copy of the database and the outbox together. Stopping
    # also cancels a pending restart. A service someone stopped on purpose stays stopped afterwards.
    local was_running=false
    if running; then was_running=true; fi
    systemctl stop clearpath.service
    if $was_running; then trap 'systemctl start clearpath.service' EXIT; fi
    archive_stopped
    if $was_running; then
        systemctl start clearpath.service
        trap - EXIT
    fi
}

backup() {
    make_backup
    echo "Saved on the server: $saved"
    # The nightly backup runs without sudo, so this only shows for a person.
    if [[ -n ${SUDO_USER:-} ]]; then
        echo "That folder can't be downloaded. To download a copy, run: sudo clearpath-admin download"
    fi
}

# Make a backup and put a copy in the home folder of whoever ran sudo, where the SSH window's
# Download file can reach it. The copy holds the owner key, so it is deleted when they press
# Enter, stop the command or close the window.
download() {
    local user=${SUDO_USER:-} home copy
    [[ -n $user && $user != root ]] || die "Run it with sudo from your own account."
    home=$(getent passwd "$user" | cut -d: -f6) || home=
    [[ -n $home && -d $home ]] || die "Couldn't find the home folder of $user."
    make_backup
    copy=$home/$(basename "$saved")
    # Bash runs this on a signal too, such as the hangup when the window closes. Expanded now:
    # the variable is gone by the time the script exits.
    trap "rm -f -- $(printf %q "$copy")" EXIT
    install -m 600 -o "$user" -g "$(id -g "$user")" "$saved" "$copy"
    echo "$copy"
    echo "In the SSH window, click Download file, paste the path above and click Download."
    echo "Press Enter once the download has finished, and this copy is deleted."
    echo "It is deleted anyway in $((DOWNLOAD_WAIT / 60)) minutes, or if you close the window."
    read -r -t "$DOWNLOAD_WAIT" || true
    rm -f -- "$copy"
    trap - EXIT
    echo "Deleted the copy. The backup stays on the server in $BACKUPS."
}

restore() {
    local source=${1:-} aside was_running=false
    [[ -f $source ]] || die "Usage: sudo clearpath-admin restore <backup file>"
    id clearpath >/dev/null 2>&1 || die "Run the installer first."
    aside=$STATE.before-restore-$(date -u +%Y%m%dT%H%M%SZ)
    if running; then was_running=true; fi
    systemctl stop clearpath.service
    rm -rf "$STATE.restoring"
    ops restore "$source" "$STATE.restoring" --uid "$(id -u clearpath)" --gid "$(id -g clearpath)" || {
        if $was_running; then systemctl start clearpath.service || true; fi
        die "Nothing was changed."
    }
    if [[ -e $STATE ]]; then
        mv "$STATE" "$aside"
        mv "$STATE.restoring" "$STATE"
        echo "Restored. The previous state is kept at $aside"
    else
        mv "$STATE.restoring" "$STATE"
        echo "Restored."
    fi
    if [[ -f $CONFIG/smtp.json ]]; then start; else echo "Next: sudo clearpath-admin smtp"; fi
}

rotate_owner_key() {
    local answer
    echo "A new owner key stops your paired Mac from reaching the service until you pair it again,"
    echo "which needs pairing.json deleted on the Mac first (docs/RUNBOOK.md, Rotate the owner key)."
    read -rp "Type rotate to continue: " answer
    [[ $answer == rotate ]] || die "Nothing was changed."
    systemctl stop clearpath.service
    trap 'systemctl start clearpath.service' EXIT
    archive_stopped
    ops_as_service new-owner-key "$STATE"
    trap - EXIT
    start
    echo "The owner key changed. Print the new pairing code with: sudo clearpath-admin pairing-code"
    echo "Backups made before now hold the old key: make a new off-server copy (docs/RUNBOOK.md, Back up)."
}

test_email() {
    local recipient=${1:-} status
    [[ -n $recipient ]] || die "Usage: sudo clearpath-admin test-email <an address you own>"
    ops_as_service test-email "$STATE" "$recipient"
    echo "Queued. It usually leaves within a minute."
    for _ in $(seq 12); do
        sleep 5
        if ! find "$STATE/mail" -maxdepth 1 -name 'test-*.eml' | grep -q .; then
            echo "Gmail accepted it. Check the inbox (and spam folder) of $recipient."
            return
        fi
    done
    status=$(mail_status)
    die "It hasn't gone yet (email is $status). See: sudo journalctl -u clearpath -n 20"
}

pairing_code() {
    echo "Anyone with this code can manage your partners. Paste it into Clearpath and keep it nowhere else." >&2
    (cd "$CODE" && runuser -u clearpath -- /usr/bin/python3 -B -E -s -m clearpath.pairing_code \
        --state-dir "$STATE" --public-origin "$(origin)")
}

hours_old() {
    if (( $1 == 1 )); then echo "1 hour old"; else echo "$1 hours old"; fi
}

status() {
    local latest age
    echo "Service:  $(systemctl is-active clearpath.service || true)"
    echo "Address:  $(origin)"
    echo "Email:    $(mail_status)"
    echo "Release:  $(basename "$(readlink -f "$CODE")")"
    latest=$(find "$BACKUPS" -maxdepth 1 -name 'clearpath-*.tar.gz' -type f 2>/dev/null | sort | tail -n 1) || true
    if [[ -n $latest ]]; then
        age=$(( ($(date +%s) - $(stat -c %Y "$latest")) / 3600 ))
        echo "Backup:   $latest, $(hours_old "$age")"
        if (( age > 36 )); then
            echo "          The nightly backup is failing. See: sudo journalctl -u clearpath-backup -n 20"
        fi
    else
        echo "Backup:   none yet"
    fi
    echo "Funnel:"
    tailscale funnel status
}

# Tests read the functions without running a command.
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0
[[ $EUID -eq 0 ]] || die "Run it with sudo."
case ${1:-} in
    start) start ;;
    smtp) smtp ;;
    backup) backup ;;
    download) download ;;
    restore) restore "${2:-}" ;;
    rotate-owner-key) rotate_owner_key ;;
    test-email) test_email "${2:-}" ;;
    pairing-code) pairing_code ;;
    status) status ;;
    *) die "Usage: sudo clearpath-admin start|status|smtp|backup|download|restore <file>|test-email <address>|rotate-owner-key|pairing-code" ;;
esac
