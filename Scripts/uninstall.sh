#!/bin/bash
# Uninstalls RemoteDrive from this Mac.
#
# Usage: Scripts/uninstall.sh [--app PATH] [--purge] [--yes] [--dry-run]
#
# Default removes the app, its login item, logs and runtime sockets. Connection
# settings, secrets, host keys and the sparsebundle are kept so a reinstall
# picks up where you left off.
#
# --purge also deletes:
#   ~/Library/Application Support/RemoteDrive  (connections, secrets, sparsebundle)
#   ~/.remotedrive                             (host keys, any leftover state)
#   Keychain items under service com.remotedrive.password
#   the com.remotedrive.app preferences
#
# --yes skips the confirmation; --dry-run prints the steps without doing them.
#
# Run it as the user who owns the installation, with the app not running.
set -euo pipefail

APP=""
PURGE=0
ASSUME_YES=0
DRY_RUN=0

while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP=${2:?--app needs a path}; shift 2 ;;
        --purge) PURGE=1; shift ;;
        --yes) ASSUME_YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$APP" ]; then
    for candidate in /Applications/RemoteDrive.app "$HOME/Applications/RemoteDrive.app"; do
        if [ -d "$candidate" ]; then
            APP=$candidate
            break
        fi
    done
fi
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
    echo "RemoteDrive.app not found; pass --app /path/to/RemoteDrive.app" >&2
    exit 1
fi

# Never delete a bundle that is not ours.
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$BUNDLE_ID" != "com.remotedrive.app" ]; then
    echo "refusing to remove $APP (bundle id: ${BUNDLE_ID:-unknown})" >&2
    exit 1
fi

DATA="$HOME/Library/Application Support/RemoteDrive"
LOGS="$HOME/Library/Logs/RemoteDrive"
RUNTIME="$HOME/.remotedrive"

echo "RemoteDrive uninstall"
echo "  app:    $APP"
echo "  logs:   $LOGS"
echo "  state:  $RUNTIME/run"
echo "  data:   $DATA ($([ "$PURGE" = 1 ] && echo 'delete' || echo 'keep'))"
if [ "$PURGE" = 1 ]; then
    echo "  purge:  connections, secrets, host keys, Keychain items, sparsebundle, preferences"
fi
if [ "$DRY_RUN" = 1 ]; then
    echo "  mode:   dry run"
fi

if [ "$ASSUME_YES" = 0 ] && [ "$DRY_RUN" = 0 ]; then
    printf 'Continue? Type yes: '
    read -r answer
    if [ "$answer" != "yes" ]; then
        echo "aborted"
        exit 1
    fi
fi

run() {
    echo "  + $*"
    if [ "$DRY_RUN" = 0 ]; then
        "$@" || true
    fi
}

# 1. Ask the app to quit, then fall back to SIGTERM and wait for teardown.
#    SIGTERM runs the same cleanup path as Quit. A dry run only reports it.
if pgrep -x RemoteDrive >/dev/null 2>&1; then
    if [ "$DRY_RUN" = 1 ]; then
        echo "  + would quit RemoteDrive ($(pgrep -x RemoteDrive | tr '\n' ' '))"
    else
        run osascript -e 'tell application id "com.remotedrive.app" to quit'
        for _ in $(seq 1 10); do
            pgrep -x RemoteDrive >/dev/null 2>&1 || break
            sleep 0.5
        done
        if pgrep -x RemoteDrive >/dev/null 2>&1; then
            run pkill -TERM -x RemoteDrive
            for _ in $(seq 1 120); do
                pgrep -x RemoteDrive >/dev/null 2>&1 || break
                sleep 0.5
            done
        fi
    fi
fi

# 2. Finish unmounting/detaching while the helper still exists.
HELPER="$APP/Contents/MacOS/remotedrive-unmount"
if [ -x "$HELPER" ] && mount | grep -q " on /Volumes/RemoteDrive"; then
    run "$HELPER" --all --detach
fi

# 3. Remove login-item registrations that point at this app.
while IFS= read -r label; do
    [ -n "$label" ] && run launchctl bootout "gui/$(id -u)/$label"
done < <(launchctl list 2>/dev/null | awk '/com\.remotedrive\.app/ {print $3}')

# 4. Purge: Keychain entries (read the ids before deleting the JSON below).
if [ "$PURGE" = 1 ] && [ -f "$DATA/connections.json" ]; then
    while IFS= read -r account; do
        [ -n "$account" ] && run security delete-generic-password \
            -s "com.remotedrive.password" -a "$account"
    done < <(python3 -I - "$DATA/connections.json" <<'PY'
import json, sys
try:
    for item in json.load(open(sys.argv[1])):
        print(item.get("id", ""))
except Exception:
    pass
PY
)
fi

# 5. Remove the app, logs and runtime sockets. Host keys stay with the
#    connections (only --purge deletes them).
run rm -rf "$APP"
run rm -rf "$LOGS"
run rm -rf "$RUNTIME/run"

# 6. Purge: host keys, connection data, secrets, sparsebundle, preferences.
if [ "$PURGE" = 1 ]; then
    run rm -rf "$RUNTIME"
    run rm -rf "$DATA"
    run defaults delete com.remotedrive.app
fi

echo "done"
if [ "$PURGE" = 0 ]; then
    echo "kept: $DATA and $RUNTIME/known_hosts"
    echo "      (use --purge to delete connections, secrets, host keys and the sparsebundle)"
fi
