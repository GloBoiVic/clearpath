#!/bin/bash
# Install or update the Clearpath partner service on a Debian 13 server, from one pinned commit.
#
#   sudo bash install.sh <full 40-character commit SHA>
#
# Run it again with a newer commit to update, or an older one to roll back. It needs Tailscale
# connected first (docs/DEPLOY.md, Part 1). It never asks for or handles a secret: the Gmail app
# password goes in with `sudo clearpath-admin smtp` afterwards.
set -euo pipefail
umask 022

REPOSITORY=GloBoiVic/clearpath
RAW=https://raw.githubusercontent.com/$REPOSITORY
PREFIX=/opt/clearpath
CONFIG=/etc/clearpath
KEEP_RELEASES=3

die() { echo "install: $*" >&2; exit 1; }
fetch() { curl -fsS --proto '=https' --tlsv1.2 --retry 3 --max-time 60 "$@"; }

[[ $# -eq 1 && $1 =~ ^[0-9a-f]{40}$ ]] || die "Usage: sudo bash install.sh <full 40-character commit SHA>"
commit=$1
[[ $EUID -eq 0 ]] || die "Run it with sudo."
# shellcheck source=/dev/null
. /etc/os-release
[[ ${ID:-} == debian && ${VERSION_ID:-} == 13 ]] || die "This installer is for Debian 13."

echo "Installing packages and turning on automatic security updates…"
export DEBIAN_FRONTEND=noninteractive
fetch https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg -o /usr/share/keyrings/tailscale-archive-keyring.gpg.new
mv /usr/share/keyrings/tailscale-archive-keyring.gpg.new /usr/share/keyrings/tailscale-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/debian trixie main" \
    > /etc/apt/sources.list.d/tailscale.list
apt-get update -q
apt-get install -y -q --no-install-recommends ca-certificates curl needrestart python3 tailscale unattended-upgrades

# Tailscale must be connected, since the public address comes from it.
dns_name=$(tailscale status --json 2>/dev/null | python3 -I -c '
import json, sys
status = json.load(sys.stdin)
if status.get("BackendState") == "Running":
    print(status.get("Self", {}).get("DNSName", "").rstrip("."))
') || true
[[ $dns_name =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.ts\.net$ ]] ||
    die "Tailscale isn't connected. Finish Part 1 of docs/DEPLOY.md first."
origin=https://$dns_name

echo "Fetching Clearpath at $commit…"
release=$PREFIX/releases/$commit
install -d -m 0755 "$PREFIX/releases"
if [[ ! -d $release ]]; then
    staging=$(mktemp -d "$PREFIX/releases/.staging.XXXXXX")
    trap 'rm -rf "$staging"' EXIT
    fetch "$RAW/$commit/deploy/files.txt" -o "$staging/.files"
    while IFS= read -r path; do
        [[ -z $path || $path == \#* ]] && continue
        [[ $path =~ ^(clearpath|deploy)/[A-Za-z0-9_.-]+$ && $path != */.* ]] || die "Unexpected path in the file list."
        install -d -m 0755 "$staging/${path%/*}"
        fetch "$RAW/$commit/$path" -o "$staging/$path"
    done < "$staging/.files"
    rm "$staging/.files"
    python3 -I -m compileall -q "$staging/clearpath" "$staging/deploy" >/dev/null ||
        die "The fetched code doesn't compile. Nothing was changed."
    chmod -R u=rwX,go=rX "$staging"
    chmod 0755 "$staging/deploy/admin.sh" "$staging/deploy/install.sh"
    mv "$staging" "$release"
    trap - EXIT
fi

echo "Setting up the service…"
if ! id clearpath >/dev/null 2>&1; then
    useradd --system --user-group --home-dir /nonexistent --no-create-home --shell /usr/sbin/nologin clearpath
fi
install -d -m 0750 -o root -g clearpath "$CONFIG"
# The paired Mac trusts one address for good, so a different one stops here.
if [[ -f $CONFIG/clearpath.env ]] && ! grep -qxF "CLEARPATH_PUBLIC_ORIGIN=$origin" "$CONFIG/clearpath.env"; then
    die "The public address is now $origin, which isn't the one recorded in $CONFIG/clearpath.env. See docs/RUNBOOK.md, Public address."
fi
echo "CLEARPATH_PUBLIC_ORIGIN=$origin" > "$CONFIG/clearpath.env"
chmod 0644 "$CONFIG/clearpath.env"

install -m 0644 "$release/deploy/52clearpath-upgrades" /etc/apt/apt.conf.d/52clearpath-upgrades
install -d -m 0755 /etc/needrestart/conf.d
install -m 0644 "$release/deploy/needrestart.conf" /etc/needrestart/conf.d/clearpath.conf
install -m 0644 "$release/deploy/clearpath.service" /etc/systemd/system/clearpath.service
install -m 0644 "$release/deploy/clearpath-backup.service" /etc/systemd/system/clearpath-backup.service
install -m 0644 "$release/deploy/clearpath-backup.timer" /etc/systemd/system/clearpath-backup.timer
install -d -m 0755 /etc/systemd/system/tailscaled.service.d
restart_tailscale=false
if ! cmp -s "$release/deploy/tailscaled.conf" /etc/systemd/system/tailscaled.service.d/clearpath.conf; then
    install -m 0644 "$release/deploy/tailscaled.conf" /etc/systemd/system/tailscaled.service.d/clearpath.conf
    restart_tailscale=true
fi
systemctl daemon-reload
systemctl enable --quiet --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer
if $restart_tailscale; then
    systemctl restart tailscaled.service
    sleep 5
fi

ln -sfn "releases/$commit" "$PREFIX/current.new"
mv -T "$PREFIX/current.new" "$PREFIX/current"
ln -sfn "$PREFIX/current/deploy/admin.sh" /usr/local/sbin/clearpath-admin

# Keep the newest releases, and always the current one, for rolling back.
find "$PREFIX/releases" -mindepth 1 -maxdepth 1 -type d -regex '.*/[0-9a-f]\{40\}' -printf '%T@ %f\n' |
    sort -rn | tail -n +$((KEEP_RELEASES + 1)) | cut -d' ' -f2 | while read -r old; do
        [[ $old == "$commit" ]] || rm -rf "${PREFIX:?}/releases/$old"
    done

if [[ -f $CONFIG/smtp.json ]]; then
    clearpath-admin start
else
    echo "Installed. Next, set up email: sudo clearpath-admin smtp"
fi
