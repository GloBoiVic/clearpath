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

# Copy the state of the stopped service to a new backup and print its path.
archive_stopped() {
    local destination
    install -d -m 0700 -o root -g root "$BACKUPS"
    destination=$BACKUPS/clearpath-$(date -u +%Y%m%dT%H%M%SZ).tar.gz
    # Roll back any transaction the stop cut short, as the service would when it next starts.
    ops_as_service settle "$STATE"
    ops archive "$STATE" "$destination"
    find "$BACKUPS" -maxdepth 1 -name 'clearpath-*.tar.gz' -type f -printf '%T@ %p\n' |
        sort -rn | tail -n +$((KEEP_BACKUPS + 1)) | cut -d' ' -f2- | xargs -r rm -f --
    echo "$destination"
}

backup() {
    # A stopped service gives a consistent copy of the database and the outbox together.
    # A service someone stopped on purpose stays stopped afterwards.
    if systemctl is-active --quiet clearpath.service; then
        systemctl stop clearpath.service
        trap 'systemctl start clearpath.service' EXIT
        archive_stopped
        systemctl start clearpath.service
        trap - EXIT
    else
        archive_stopped
    fi
}

restore() {
    local source=${1:-} aside
    [[ -f $source ]] || die "Usage: sudo clearpath-admin restore <backup file>"
    id clearpath >/dev/null 2>&1 || die "Run the installer first."
    aside=$STATE.before-restore-$(date -u +%Y%m%dT%H%M%SZ)
    systemctl stop clearpath.service
    rm -rf "$STATE.restoring"
    ops restore "$source" "$STATE.restoring" --uid "$(id -u clearpath)" --gid "$(id -g clearpath)" || {
        systemctl start clearpath.service || true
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
    archive_stopped >/dev/null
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

status() {
    local latest
    echo "Service:  $(systemctl is-active clearpath.service || true)"
    echo "Address:  $(origin)"
    echo "Email:    $(mail_status)"
    echo "Release:  $(basename "$(readlink -f "$CODE")")"
    latest=$(find "$BACKUPS" -maxdepth 1 -name 'clearpath-*.tar.gz' -type f 2>/dev/null | sort | tail -n 1) || true
    echo "Backup:   ${latest:-none yet}"
    echo "Funnel:"
    tailscale funnel status
}

[[ $EUID -eq 0 ]] || die "Run it with sudo."
case ${1:-} in
    start) start ;;
    smtp) smtp ;;
    backup) backup ;;
    restore) restore "${2:-}" ;;
    rotate-owner-key) rotate_owner_key ;;
    test-email) test_email "${2:-}" ;;
    pairing-code) pairing_code ;;
    status) status ;;
    *) die "Usage: sudo clearpath-admin start|status|smtp|backup|restore <file>|test-email <address>|rotate-owner-key|pairing-code" ;;
esac
