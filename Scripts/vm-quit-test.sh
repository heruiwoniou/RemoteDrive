#!/bin/bash
# Quit-cleanliness loop for RemoteDrive.app (run inside the test VM).
#
#   Scripts/vm-quit-test.sh [runs]
#
# For each run: launch the app, wait for the autoConnect mount, SIGTERM it,
# time the process exit, then check that the teardown helper removed every
# submount and detached the volume.

set -uo pipefail

APP="$HOME/Applications/RemoteDrive.app"
RUNS=${1:-3}
SUBMOUNTS=/Volumes/RemoteDrive/

submount_count() {
    mount | grep -c "^.* on ${SUBMOUNTS}"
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
        pgrep -fl fuse-t
        pgrep -fl remotedrive-unmount
    } 2>/dev/null | tr '\n' ';'
}

now_ms() {
    python3 -I -c 'import time; print(int(time.time() * 1000))'
}

failures=0

for i in $(seq 1 "$RUNS"); do
    echo "== run $i"
    open "$APP"

    mounted=0
    for _ in $(seq 1 80); do
        if [ "$(submount_count)" -gt 0 ]; then mounted=1; break; fi
        sleep 0.25
    done
    if [ "$mounted" -ne 1 ]; then
        echo "  FAIL: no submount appeared"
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

    for _ in $(seq 1 80); do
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
