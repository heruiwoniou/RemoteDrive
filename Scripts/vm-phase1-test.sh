#!/bin/bash
# Phase 1 CLI integration test, run inside the test VM.
#
# Usage (from the host):
#   Scripts/deploy-vm.sh && ssh macvm.host 'bash ~/rd-phase1-test.sh'
#
# Expects: FUSE-T + sshfs installed, loopback key at ~/.ssh/loopback,
# sparsebundle managed by remotedrivectl, and ~/Downloads as the test path.
#
# Every case is checked; exit code is 0 only when all pass.
set -uo pipefail

CTL=${CTL:-$HOME/bin/remotedrivectl}
HOST_ALIAS=${HOST_ALIAS:-localhost}
USER_NAME=${USER_NAME:-$(whoami)}
REMOTE_PATH=${REMOTE_PATH:-$HOME/Downloads}
KEY=${KEY:-$HOME/.ssh/loopback}
NAME=${NAME:-rdtest}
VOL=/Volumes/RemoteDrive
STATE=$HOME/.remotedrive/run/$NAME.json

pass=0
fail=0
ok()   { echo "  PASS  $1"; pass=$((pass+1)); }
bad()  { echo "  FAIL  $1"; fail=$((fail+1)); }
check(){ if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected '$2', got '$1')"; fi; }

wait_for() { # wait_for <file> <pattern> <tries>
  local i=0
  while [ $i -lt "$3" ]; do
    grep -q "$2" "$1" 2>/dev/null && return 0
    sleep 0.25; i=$((i+1))
  done
  return 1
}

mount_rd() { # mount_rd <name> [extra args...]
  local name=$1; shift
  nohup "$CTL" mount --name "$name" --host "$HOST_ALIAS" --user "$USER_NAME" \
    --path "$REMOTE_PATH" --key "$KEY" --trust-host-key "$@" >"/tmp/rd-$name.log" 2>&1 &
  wait_for "/tmp/rd-$name.log" MOUNTED 120
}

unmount_rd() { "$CTL" unmount "$1" >/dev/null 2>&1; }

cleanup() {
  unmount_rd "$NAME"
  unmount_rd ro
  sleep 1
}
trap cleanup EXIT

echo "== basic mount =="
mount_rd "$NAME" && ok "mount reports MOUNTED" || { bad "mount failed"; cat "/tmp/rd-$NAME.log"; exit 1; }
check "$(mount | grep -c "on $VOL/$NAME ")" 1 "submount present"
check "$(mount | grep "$VOL/$NAME " | grep -c nobrowse)" 1 "submount has nobrowse"
check "$(ls -1 /Volumes | grep -c "RemoteDrive$")" 1 "only RemoteDrive appears in /Volumes"

echo "== read/write =="
echo "phase1-$(date +%s)" > "$VOL/$NAME/rd-testfile.txt" && ok "write" || bad "write"
[ -s "$VOL/$NAME/rd-testfile.txt" ] && ok "read back" || bad "read back"
rm -f "$VOL/$NAME/rd-testfile.txt"

echo "== list =="
"$CTL" list | grep -q "$NAME" && ok "list shows connection" || bad "list missing connection"

echo "== duplicate mount is refused =="
"$CTL" mount --name "$NAME" --host "$HOST_ALIAS" --user "$USER_NAME" \
  --path "$REMOTE_PATH" --key "$KEY" --trust-host-key >/tmp/rd-dup.log 2>&1
check "$?" 1 "duplicate mount exit code"
check "$(mount | grep -c "on $VOL/$NAME ")" 1 "original mount survived duplicate attempt"

echo "== reconnect =="
SSHFS=$(sed -n 's/.*"sshfsPID" : \([0-9]*\).*/\1/p' "$STATE")
transport() {
  ps -axo pid=,command= | awk -v p="ControlPath=$HOME/.remotedrive/run/$NAME.sock" 'index($0,p)>0 && $2=="ssh" {print $1}' | head -1
}
CHILD=$(transport)
if [ -n "$CHILD" ]; then
  kill "$CHILD"; sleep 5
  check "$(mount | grep -c "on $VOL/$NAME ")" 1 "mount survives transport kill"
  NEW=$(transport)
  [ -n "$NEW" ] && [ "$NEW" != "$CHILD" ] && ok "transport re-established" || bad "no new transport"
  echo x > "$VOL/$NAME/rd-after.txt" && ok "write after reconnect" || bad "write after reconnect"
  rm -f "$VOL/$NAME/rd-after.txt"
else
  bad "could not find ssh transport process"
fi

echo "== read-only mount =="
mount_rd ro --read-only && ok "read-only mount" || bad "read-only mount"
if mount | grep "$VOL/ro " | grep -q read-only; then ok "mount options show read-only"; else bad "read-only flag missing"; fi
if (echo x > "$VOL/ro/rd-ro.txt") 2>/dev/null; then bad "write succeeded on read-only mount"; else ok "write rejected"; fi
[ -r "$VOL/ro" ] && ok "read available" || bad "read unavailable"
unmount_rd ro

echo "== askpass (passphrase-protected key) =="
PASSKEY=$HOME/.ssh/rd-passkey
if [ ! -f "$PASSKEY" ]; then
  ssh-keygen -t ed25519 -N "rd-test-passphrase" -f "$PASSKEY" -q -C rd-askpass-test
  cat "$PASSKEY.pub" >> "$HOME/.ssh/authorized_keys"
fi
RDPASS="rd-test-passphrase" nohup "$CTL" mount --name askpass --host "$HOST_ALIAS" --user "$USER_NAME" \
  --path "$REMOTE_PATH" --key "$PASSKEY" --trust-host-key --askpass-from-env RDPASS \
  >/tmp/rd-askpass.log 2>&1 &
wait_for /tmp/rd-askpass.log MOUNTED 120 && ok "seed passphrase answered via askpass socket" \
  || bad "askpass mount failed: $(tail -2 /tmp/rd-askpass.log)"
[ -e "$HOME/.remotedrive/run/askpass-askpass.sock" ] && ok "askpass socket present while mounted" \
  || bad "askpass socket missing"
unmount_rd askpass
sleep 2
[ -e "$HOME/.remotedrive/run/askpass-askpass.sock" ] && bad "askpass socket left behind" \
  || ok "askpass socket removed"

echo "== wrong passphrase fails without hanging =="
START=$(date +%s)
RDPASS="wrong" "$CTL" mount --name askfail --host "$HOST_ALIAS" --user "$USER_NAME" \
  --path "$REMOTE_PATH" --key "$PASSKEY" --trust-host-key --askpass-from-env RDPASS \
  >/tmp/rd-askfail.log 2>&1
check "$?" 1 "wrong passphrase exit code"
[ "$(( $(date +%s) - START ))" -lt 30 ] && ok "failed quickly" || bad "slow failure"
LEFT=$(ps -axo command | grep -E "sshfs -f -o ControlPath=$HOME/.remotedrive/run/askfail.sock" | grep -vc grep)
check "$LEFT" 0 "no sshfs started on auth failure"

echo "== unknown host key is refused =="
cp "$HOME/.remotedrive/known_hosts" /tmp/kh.$$ 2>/dev/null
: > "$HOME/.remotedrive/known_hosts"
"$CTL" mount --name kh --host "$HOST_ALIAS" --user "$USER_NAME" --path "$REMOTE_PATH" --key "$KEY" >/tmp/rd-kh.log 2>&1
check "$?" 1 "unknown key exit code"
grep -q "主机密钥未信任" /tmp/rd-kh.log && ok "explains untrusted key" || bad "missing explanation"
cp /tmp/kh.$$ "$HOME/.remotedrive/known_hosts" 2>/dev/null; rm -f /tmp/kh.$$

echo "== missing remote path fails fast =="
START=$(date +%s)
"$CTL" mount --name badpath --host "$HOST_ALIAS" --user "$USER_NAME" \
  --path "$HOME/definitely-missing-$$" --key "$KEY" --trust-host-key >/tmp/rd-bad.log 2>&1
RC=$?
ELAPSED=$(( $(date +%s) - START ))
check "$RC" 1 "missing path exit code"
grep -q "远端目录不存在" /tmp/rd-bad.log && ok "reports missing directory" || bad "wrong message: $(tail -1 /tmp/rd-bad.log)"
[ "$ELAPSED" -lt 15 ] && ok "fails in ${ELAPSED}s (no FUSE-T hang)" || bad "took ${ELAPSED}s"

echo "== crash recovery (cleanup) =="
nohup "$CTL" mount --name crashtest --host "$HOST_ALIAS" --user "$USER_NAME" \
  --path "$REMOTE_PATH" --key "$KEY" --trust-host-key >/tmp/rd-crash.log 2>&1 &
wait_for /tmp/rd-crash.log MOUNTED 120 || bad "crash-test mount failed"
CRASH_STATE=$HOME/.remotedrive/run/crashtest.json
SUP=$(sed -n 's/.*"supervisorPID" : \([0-9]*\).*/\1/p' "$CRASH_STATE")
SFS=$(sed -n 's/.*"sshfsPID" : \([0-9]*\).*/\1/p' "$CRASH_STATE")
kill -9 "$SUP" 2>/dev/null
"$CTL" cleanup >/tmp/rd-cleanup1.log 2>&1
grep -q "没有需要清理" /tmp/rd-cleanup1.log && ok "live mount left untouched" \
  || bad "cleanup touched a live mount"
kill -9 "$SFS" 2>/dev/null
sleep 2
"$CTL" cleanup >/tmp/rd-cleanup2.log 2>&1
sleep 2
check "$(mount | grep -c "on $VOL/crashtest ")" 0 "stale submount unmounted"
[ -e "$CRASH_STATE" ] && bad "crash state left behind" || ok "crash state removed"

echo "== unmount cleans up =="
unmount_rd "$NAME"
sleep 2
check "$(mount | grep -c "on $VOL/$NAME ")" 0 "submount gone"
[ -e "$STATE" ] && bad "state file left behind" || ok "state removed"
[ -e "$HOME/.remotedrive/run/$NAME.sock" ] && bad "socket left behind" || ok "socket removed"
[ -d "$VOL/$NAME" ] && bad "mountpoint left behind" || ok "mountpoint removed"
LEFT=$(ps -axo command | grep -E "sshfs -f -o ControlPath=$HOME/.remotedrive/run/$NAME.sock|ssh -M -S $HOME/.remotedrive/run/$NAME.sock" | grep -vc grep)
check "$LEFT" 0 "no sshfs/master processes left"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
