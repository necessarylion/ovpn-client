#!/bin/bash
#
# Removes everything OVPN Client installs outside its own app bundle, so a test run
# can start from a clean slate. Safe to run when nothing is installed.
#
# Paths mirror HelperConstants in Sources/OVPNShared/Protocol.swift and the install
# script in Sources/OVPNClient/HelperInstaller.swift.
#
# Usage: Scripts/uninstall.sh [--all]
#
set -euo pipefail

LABEL="com.ovpnclient.helper"
BUNDLE_ID="com.ovpnclient.app"
INSTALL_ROOT="/Library/Application Support/OVPNClient"
LAUNCH_DAEMON_PLIST="/Library/LaunchDaemons/com.ovpnclient.helper.plist"
SOCKET_PATH="/var/run/ovpnclient.sock"
HELPER_LOG="/var/log/ovpnclient-helper.log"
USER_SUPPORT="$HOME/Library/Application Support/OVPNClient"

REMOVE_USER_DATA=false

usage() {
    cat <<'USAGE'
usage: uninstall.sh [--all]

Removes the privileged helper, its LaunchDaemon, its socket and its root-owned
payload. Requires an admin password (uses sudo).

  --all   Also remove this user's imported profiles and Keychain credentials
          (~/Library/Application Support/OVPNClient, generic passwords for
          service "com.ovpnclient.app").
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --all) REMOVE_USER_DATA=true ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown argument '$1'" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

step() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }

# --------------------------------------------------------------- launchd ---

# Ask once, up front, so a later sudo failure genuinely means "not installed" rather
# than "the user dismissed the password prompt".
step "Requesting administrator privileges"
sudo -v || { echo "error: administrator privileges are required" >&2; exit 1; }
info "granted"

step "Stopping the helper daemon ($LABEL)"
if sudo launchctl bootout "system/$LABEL" 2>/dev/null; then
    info "booted out system/$LABEL"
else
    info "not loaded — nothing to boot out"
fi
# Older installs may have been loaded with the legacy subcommand.
sudo launchctl unload "$LAUNCH_DAEMON_PLIST" 2>/dev/null || true

# ------------------------------------------------------------ system files ---

remove_as_root() {
    local target="$1" label="$2"
    if [ -e "$target" ] || [ -L "$target" ]; then
        info "removing $label: $target"
        sudo rm -rf "$target"
    else
        info "not present: $target"
    fi
}

step "Removing system files"
remove_as_root "$LAUNCH_DAEMON_PLIST" "LaunchDaemon plist"
remove_as_root "$SOCKET_PATH" "helper socket"
remove_as_root "$INSTALL_ROOT" "helper payload"
remove_as_root "$HELPER_LOG" "helper log"

# -------------------------------------------------------------- user data ---

if [ "$REMOVE_USER_DATA" = true ]; then
    step "Removing this user's data"
    if [ -e "$USER_SUPPORT" ]; then
        info "removing profiles: $USER_SUPPORT"
        rm -rf "$USER_SUPPORT"
    else
        info "not present: $USER_SUPPORT"
    fi

    removed_items=0
    while security delete-generic-password -s "$BUNDLE_ID" >/dev/null 2>&1; do
        removed_items=$((removed_items + 1))
    done
    info "removed $removed_items Keychain item(s) for service $BUNDLE_ID"
else
    step "Keeping this user's data"
    info "$USER_SUPPORT (pass --all to remove it)"
fi

printf '\nDone. OVPN Client is uninstalled.\n'
printf 'The app bundle itself (dist/OVPN Client.app or /Applications) is untouched.\n'
