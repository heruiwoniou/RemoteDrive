#!/bin/bash
# Quit-cleanliness loop for RemoteDrive.app (run inside the test VM).
#
#   Scripts/vm-quit-test.sh [runs]
#
# For each run: launch the app, wait for the autoConnect mount, SIGTERM it,
# time the process exit, then check that the teardown helper removed every
# submount and detached the volume.
#
# The helper's own watchdog is 180 s. Unmounting a dead FUSE-T mount usually
# takes 1-2 s but the kernel occasionally keeps it busy for ~60-80 s, so the
# post-quit wait below is 160 s: the invariant is "eventually no leftovers",
# not a fixed SLA.
#
# Keep at least one read-only autoConnect connection in the VM: a FUSE-T
# helper that outlives sshfs leaves an un-unmountable mount, and the read-only
# case (`--volname <name> -r --dontbrowse=true`) is how that bug used to slip
# through (docs/phase-2-app.md §5.12).

set -uo pipefail

APP="$HOME/Applications/RemoteDrive.app"
RUNS=${1:-3}
SUBMOUNTS=/Volumes/RemoteDrive/

submount_count() {
    mount | grep -c "^.* on ${SUBMOUNTS}"
}

# How many connections the app should mount by itself. Waiting for all of them
# matters: quitting while a second connection is still mounting leaves half a
# master behind and used to make this test flaky (and concealed the state).
expected_submounts() {
    python3 -I - "$HOME/Library/Application Support/RemoteDrive/connections.json" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    print(0)
else:
    print(sum(1 for c in data if c.get("autoConnect")))
PY
}

volume_present() {
    mount | grep -q " on /Volumes/RemoteDrive "
}

run_state() {
    ls "$HOME/.remotedrive/run" 2>/dev/null | tr '\n' ' '
}

stray_processes() {
    {
        pgrep -fl sshfs
        # sshfs and its FUSE-T helper both carry --dontbrowse=true; a helper
        # left behind is what keeps a dead mount alive.
        pgrep -fl -- "--dontbrowse=true"
        pgrep -fl remotedrive-unmount
    } 2>/dev/null | sort -u | tr '\n' ';'
}

now_ms() {
    python3 -I -c 'import time; print(int(time.time() * 1000))'
}

failures=0

for i in $(seq 1 "$RUNS"); do
    echo "== run $i"
    expected=$(expected_submounts)
    [ "$expected" -lt 1 ] && expected=1
    open "$APP"

    mounted=0
    for _ in $(seq 1 120); do
        if [ "$(submount_count)" -ge "$expected" ]; then mounted=1; break; fi
        sleep 0.25
    done
    if [ "$mounted" -ne 1 ]; then
        echo "  FAIL: expected $expected submount(s), got $(submount_count)"
        failures=$((failures + 1))
        pkill -x RemoteDrive
        sleep 2
        continue
    fi

    pid=$(pgrep -x RemoteDrive | head -1)
    echo "  pid=$pid submounts=$(submount_count) state=[$(run_state)]"

    started=$(now_ms)
    kill -TERM "$pid"
    while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
    elapsed=$(( $(now_ms) - started ))
    echo "  app exited in ${elapsed}ms"

    for _ in $(seq 1 640); do
        [ "$(submount_count)" -eq 0 ] && [ "$(run_state)" = "" ] && break
        sleep 0.25
    done
    sleep 0.5

    remaining=$(submount_count)
    volume="no"
    volume_present && volume="yes"
    state=$(run_state)
    strays=$(stray_processes)
    helper_log=$(tail -1 "$HOME/Library/Logs/RemoteDrive/unmount.log" 2>/dev/null)

    echo "  after: submounts=$remaining volume=$volume state=[$state] strays=[$strays]"
    echo "  helper: $helper_log"

    if [ "$remaining" -ne 0 ] || [ "$volume" = "yes" ] || [ -n "$state" ] || [ -n "$strays" ]; then
        echo "  FAIL: teardown incomplete"
        failures=$((failures + 1))
        pgrep -x RemoteDrive >/dev/null && pkill -x RemoteDrive
        sleep 1
    fi
done

echo
if [ "$failures" -eq 0 ]; then
    echo "PASS: $RUNS run(s) quit cleanly"
else
    echo "FAIL: $failures of $RUNS run(s) left something behind"
fi
exit "$failures"
