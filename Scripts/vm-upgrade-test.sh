#!/bin/bash
# Upgrade-preservation test (run inside the test VM).
#
#   Scripts/vm-upgrade-test.sh --new-app <path to the new RemoteDrive.app>
#
# Requires an installed, configured app with at least one connection. The
# script records the connection settings, secret files and launch behavior,
# quits the installed app, swaps in the new bundle, relaunches it, and checks
# that:
#
#   - connections.json is unchanged (all user-visible fields);
#   - the 0600 secret files (ad-hoc builds) are unchanged;
#   - the autoConnect connections mount again;
#   - the app reports the new version;
#   - quitting the new build leaves no submounts or helper processes.
#
# Stage the new bundle inside the VM first, for example:
#   Scripts/install-vm-app.sh macvm.host release   # builds + installs
#   # or copy it to ~/RemoteDrive.new.app and pass that path
#
# Connections stored in the Keychain cannot be verified non-interactively
# (reading them would raise a Keychain access prompt); only the secrets/ files
# of ad-hoc builds are compared.
set -uo pipefail

NEW_APP=""
while [ $# -gt 0 ]; do
    case "$1" in
        --new-app) NEW_APP=${2:?--new-app needs a path}; shift 2 ;;
        -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

APP="$HOME/Applications/RemoteDrive.app"
DATA="$HOME/Library/Application Support/RemoteDrive"
SECRETS="$DATA/secrets"
SUBMOUNTS=/Volumes/RemoteDrive/

die() { echo "FAIL: $*" >&2; exit 1; }

[ -d "$APP" ] || die "no installed app at $APP"
[ -n "$NEW_APP" ] && [ -d "$NEW_APP" ] || die "pass --new-app /path/to/RemoteDrive.app"
[ -f "$DATA/connections.json" ] || die "no connections.json; configure the current install first"

expected_submounts() {
    python3 -I - "$DATA/connections.json" <<'PY'
import json, sys
print(sum(1 for c in json.load(open(sys.argv[1])) if c.get("autoConnect")))
PY
}

submount_count() {
    mount | grep -c "^.* on ${SUBMOUNTS}"
}

stray_processes() {
    {
        pgrep -fl sshfs
        pgrep -fl -- "--dontbrowse=true"
        pgrep -fl remotedrive-unmount
    } 2>/dev/null | sort -u | tr '\n' ';'
}

version_of() {
    /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Info.plist" 2>/dev/null
}

quit_app() {
    osascript -e 'tell application "RemoteDrive" to quit' >/dev/null 2>&1
    for _ in $(seq 1 120); do
        pgrep -x RemoteDrive >/dev/null 2>&1 || return 0
        sleep 0.5
    done
    pkill -TERM -x RemoteDrive
    for _ in $(seq 1 60); do
        pgrep -x RemoteDrive >/dev/null 2>&1 || return 0
        sleep 0.5
    done
    return 1
}

wait_for_submounts() {
    local want=$1
    for _ in $(seq 1 160); do
        [ "$(submount_count)" -ge "$want" ] && return 0
        sleep 0.5
    done
    return 1
}

# Compare the fields the user can edit; ignore anything the app adds later.
compare_connections() {
    python3 -I - "$1" "$2" <<'PY'
import json, sys
FIELDS = ("id", "name", "host", "port", "user", "remotePath", "authMethod",
          "readOnly", "autoConnect", "sshConfigAlias")
def norm(path):
    data = json.load(open(path))
    return sorted(tuple(str(item.get(f)) for f in FIELDS) for item in data)
old, new = norm(sys.argv[1]), norm(sys.argv[2])
if old != new:
    print("  old:", old)
    print("  new:", new)
    sys.exit(1)
PY
}

SECRET_SNAPSHOT=$(mktemp)
CONN_SNAPSHOT=$(mktemp)
trap 'rm -f "$SECRET_SNAPSHOT" "$CONN_SNAPSHOT"' EXIT

old_version=$(version_of "$APP")
new_version=$(version_of "$NEW_APP")
expected=$(expected_submounts)

echo "upgrade: $old_version -> $new_version"
echo "staged app: $NEW_APP"

# 1. Snapshot the state that must survive.
cp "$DATA/connections.json" "$CONN_SNAPSHOT"
if [ -d "$SECRETS" ]; then
    (cd "$SECRETS" && shasum -a 256 ./* 2>/dev/null | sort) > "$SECRET_SNAPSHOT"
    echo "secret files: $(wc -l < "$SECRET_SNAPSHOT" | tr -d ' ')"
fi

# 2. Stop the installed version cleanly.
pgrep -x RemoteDrive >/dev/null 2>&1 && {
    quit_app || die "installed app did not quit"
    for _ in $(seq 1 160); do
        [ "$(submount_count)" -eq 0 ] && break
        sleep 0.5
    done
    [ "$(submount_count)" -eq 0 ] || die "old build left submounts after quit"
}

# 3. Swap the bundle through a temporary name (LaunchServices caches the path).
STAGE="$HOME/RemoteDrive.$$.app"
rm -rf "$STAGE"
cp -R "$NEW_APP" "$STAGE" || die "could not stage the new bundle"
rm -rf "$APP" || die "could not remove the old bundle"
mv "$STAGE" "$APP" || die "could not move the new bundle into place"

# 4. Launch and wait for the autoConnect connections.
open "$APP" || die "could not launch the new build"
if [ "$expected" -ge 1 ]; then
    wait_for_submounts "$expected" || die "expected $expected submount(s), got $(submount_count)"
fi

# 5. Compare preserved state.
compare_connections "$CONN_SNAPSHOT" "$DATA/connections.json" || die "connection settings changed"
if [ -d "$SECRETS" ]; then
    (cd "$SECRETS" && shasum -a 256 ./* 2>/dev/null | sort) > "$SECRET_SNAPSHOT.new"
    cmp -s "$SECRET_SNAPSHOT" "$SECRET_SNAPSHOT.new" || die "secret files changed"
    rm -f "$SECRET_SNAPSHOT.new"
fi

running_version=$(version_of "$APP")
[ "$running_version" = "$new_version" ] || die "installed version is $running_version, expected $new_version"

echo "mounted $expected autoConnect connection(s) on $new_version"

# 6. Quit the new build and check teardown.
quit_app || die "new build did not quit"
for _ in $(seq 1 320); do
    [ "$(submount_count)" -eq 0 ] && [ -z "$(ls "$HOME/.remotedrive/run" 2>/dev/null)" ] && break
    sleep 0.5
done
remaining=$(submount_count)
strays=$(stray_processes)
volume="no"
mount | grep -q " on /Volumes/RemoteDrive " && volume="yes"
echo "after quit: submounts=$remaining volume=$volume strays=[$strays]"
[ "$remaining" -eq 0 ] || die "submounts left after quit"
[ "$volume" = "no" ] || die "volume left attached after quit"
[ -z "$strays" ] || die "helper processes left after quit"

echo "PASS: upgrade $old_version -> $new_version preserved connections, secrets and mount behavior"
