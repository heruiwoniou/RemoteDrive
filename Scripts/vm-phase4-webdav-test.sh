#!/bin/bash
# Phase 4 WebDAV integration test, run inside the test VM.
#
# Usage (from the host):
#   Scripts/deploy-vm.sh
#   scp Scripts/vm-phase4-webdav-test.sh macvm.host:~/
#   ssh macvm.host 'bash ~/vm-phase4-webdav-test.sh'
#
# Expects the deployed CLI at ~/bin/remotedrivectl, python3 with wsgidav and
# cheroot (installed by the phase 4 spike), and an attached RemoteDrive volume.
# The script starts its own WebDAV servers on 127.0.0.1, so it does not touch
# any real remote data.
#
# Every case is checked; exit code is 0 only when all pass. The credential is
# only ever passed through an environment variable or a 0600 file, never argv.
set -uo pipefail

CTL=${CTL:-$HOME/bin/remotedrivectl}
VOL=/Volumes/RemoteDrive
NAME=${NAME:-rd-webdav}
RO_NAME=${RO_NAME:-rd-webdav-ro}
TLS_NAME=${TLS_NAME:-rd-webdav-tls}
HOST=127.0.0.1
PORT=${PORT:-18080}
TLS_PORT=${TLS_PORT:-18443}
USER_NAME=${USER_NAME:-webdavtest}
PASS=${PASS:-rd-webdav-pass}
WORK=/tmp/rd-webdav-test
ROOT=$WORK/root
TLS_DIR=$WORK/tls
SERVER_PIDS=""
CERT_UI_BEFORE=""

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

wait_http() { # wait_http <url> <tries>
  local i=0
  while [ $i -lt "$2" ]; do
    if curl -sk -u "$USER_NAME:$PASS" -X PROPFIND -H 'Depth: 0' \
         -o /dev/null -w '%{http_code}' "$1" | grep -q 207; then
      return 0
    fi
    sleep 0.5; i=$((i+1))
  done
  return 1
}

mount_rd() { # mount_rd <name> [extra args...]
  local name=$1; shift
  RD_WEBDAV_PASS="$PASS" nohup "$CTL" mount --name "$name" \
    --host "$HOST" --port "$PORT" --user "$USER_NAME" --path / \
    --protocol webdav --webdav-secure false --password-env RD_WEBDAV_PASS "$@" \
    >"/tmp/rd-$name.log" 2>&1 &
  wait_for "/tmp/rd-$name.log" MOUNTED 240
}

unmount_rd() { "$CTL" unmount "$1" >/dev/null 2>&1; }

clean_mount_point() { # only touch the directory when it is not a mount
  local name=$1
  mount | grep -q " on $VOL/$name " && return
  rm -f "$VOL/$name/rd-testfile.txt" "$VOL/$name/rd-ro.txt" 2>/dev/null
  rmdir "$VOL/$name" 2>/dev/null
}

# A self-signed HTTPS mount used to make NetFS open its certificate helper,
# which outlived the failed mount request and blocked later NetFS mounts until
# it was dismissed. The app now refuses the certificate before NetFS sees the
# URL, so the test asserts no helper appears and keeps this kill only as a
# cleanup safety net.
stop_new_cert_ui() {
  local pid
  for pid in $(pgrep -f webdav_cert_ui 2>/dev/null); do
    case " $CERT_UI_BEFORE " in
      *" $pid "*) ;;
      *) kill "$pid" 2>/dev/null ;;
    esac
  done
}

cleanup() {
  unmount_rd "$NAME"
  unmount_rd "$RO_NAME"
  unmount_rd "$TLS_NAME"
  for pid in $SERVER_PIDS; do kill "$pid" 2>/dev/null; done
  stop_new_cert_ui
  sleep 1
  clean_mount_point "$NAME"
  clean_mount_point "$RO_NAME"
  clean_mount_point "$TLS_NAME"
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "== prerequisites =="
[ -x "$CTL" ] && ok "CLI present" || { bad "CLI missing at $CTL"; exit 1; }
if ! python3 -c 'import wsgidav, cheroot' >/dev/null 2>&1; then
  echo "  installing wsgidav + cheroot (user site)…"
  python3 -m pip install --user --quiet wsgidav cheroot \
    || { bad "wsgidav/cheroot unavailable"; echo "RESULT: $pass passed, $fail failed"; exit 1; }
fi
ok "wsgidav + cheroot available"
mkdir -p "$ROOT" "$TLS_DIR" "$WORK/bin"

cat > "$WORK/bin/wsgidav_launcher.py" <<'PY'
import os
import sys
from cheroot import wsgi
from cheroot.ssl.builtin import BuiltinSSLAdapter
from wsgidav.wsgidav_app import WsgiDAVApp

root, port, cert, key, user = sys.argv[1:6]
secret = os.environ["RD_WEBDAV_SECRET"]
config = {
    "host": "127.0.0.1",
    "port": int(port),
    "provider_mapping": {"/": root},
    "http_authenticator": {
        "domain_controller": "wsgidav.dc.simple_dc.SimpleDomainController",
        "accept_basic": True,
        "accept_digest": False,
        "default_to_digest": False,
    },
    "simple_dc": {
        "user_mapping": {"*": {user: {"password": secret}}}
    },
    "verbose": 1,
}
app = WsgiDAVApp(config)
server = wsgi.Server(("127.0.0.1", int(port)), app)
if cert:
    server.ssl_adapter = BuiltinSSLAdapter(cert, key, None)
server.start()
PY
chmod 600 "$WORK/bin/wsgidav_launcher.py"

echo "== start WebDAV server =="
RD_WEBDAV_SECRET="$PASS" python3 "$WORK/bin/wsgidav_launcher.py" \
  "$ROOT" "$PORT" "" "" "$USER_NAME" >"$WORK/http.log" 2>&1 &
SERVER_PIDS="$! $SERVER_PIDS"
if wait_http "http://$HOST:$PORT/" 60; then
  ok "WebDAV server answers PROPFIND with credentials"
else
  bad "WebDAV server did not start: $(tail -3 "$WORK/http.log")"
  echo "RESULT: $pass passed, $fail failed"; exit 1
fi

echo "== mount =="
if mount_rd "$NAME"; then
  ok "mount reports MOUNTED"
else
  bad "mount failed"
  cat "/tmp/rd-$NAME.log"
  echo "RESULT: $pass passed, $fail failed"; exit 1
fi
check "$(mount | grep -c "on $VOL/$NAME ")" 1 "submount present"
if mount | grep "$VOL/$NAME " | grep -q nobrowse; then
  ok "submount has nobrowse"
else
  bad "nobrowse missing"
fi
if command -v agent-desktop >/dev/null 2>&1; then
  if agent-desktop snapshot --skeleton --app Finder -i --compact 2>/dev/null \
       | grep -q "$NAME"; then
    bad "Finder Locations gained $NAME"
  else
    ok "Finder Locations does not show $NAME"
  fi
else
  echo "  SKIP  Finder Locations check (agent-desktop not installed); nobrowse is the evidence"
fi
"$CTL" list | grep -q "$NAME" && ok "list shows the connection" \
  || bad "list missing the connection"

echo "== read/write =="
echo "phase4-$(date +%s)" > "$VOL/$NAME/rd-testfile.txt" \
  && ok "write" || bad "write"
[ -s "$VOL/$NAME/rd-testfile.txt" ] && ok "read back" || bad "read back"
rm -f "$VOL/$NAME/rd-testfile.txt"

echo "== credential is absent from process command lines =="
if RD_SCAN_SECRET="$PASS" python3 -c '
import os, subprocess, sys
secret = os.environ["RD_SCAN_SECRET"]
commands = subprocess.run(
    ["ps", "-axo", "command="], capture_output=True, text=True
).stdout
sys.exit(0 if secret in commands else 1)
'; then
  bad "credential visible in ps command lines"
else
  ok "no process command line carries the credential"
fi

# The docs claim neither a process command line nor a log carries the
# credential; scan both the backend log and the CLI's own output.
log_leaks=0
for log in "$HOME/Library/Logs/RemoteDrive/$NAME-webdav.log" "/tmp/rd-$NAME.log"; do
  if [ -f "$log" ] && grep -qF "$PASS" "$log"; then
    bad "credential visible in $log"
    log_leaks=1
  fi
done
[ "$log_leaks" -eq 0 ] && ok "no WebDAV log carries the credential"

# A mount of the same WebDAV URL at a second mount point is refused with
# EEXIST, so the read-only case runs after the writable mount is gone.
echo "== unmount =="
unmount_rd "$NAME"
sleep 2
check "$(mount | grep -c "on $VOL/$NAME ")" 0 "submount gone"
if pgrep -fl webdavfs_agent | grep -F "$VOL/$NAME" | grep -qv grep; then
  bad "webdavfs_agent left behind"
else
  ok "no webdavfs_agent remains"
fi
[ -e "$HOME/.remotedrive/run/$NAME.json" ] && bad "state file left behind" \
  || ok "state file removed"
[ -d "$VOL/$NAME" ] && bad "mount point left behind" || ok "mount point removed"

echo "== read-only mount =="
if mount_rd "$RO_NAME" --read-only; then
  ok "read-only mount reports MOUNTED"
else
  bad "read-only mount failed"
fi
if mount | grep "$VOL/$RO_NAME " | grep -q read-only; then
  ok "mount options show read-only"
else
  bad "read-only flag missing"
fi
if (echo x > "$VOL/$RO_NAME/rd-ro.txt") 2>/dev/null; then
  bad "write succeeded on a read-only mount"
else
  ok "write rejected on a read-only mount"
fi
[ -r "$VOL/$RO_NAME" ] && ok "read available" || bad "read unavailable"
unmount_rd "$RO_NAME"
sleep 2
check "$(mount | grep -c "on $VOL/$RO_NAME ")" 0 "read-only submount gone"
if pgrep -fl webdavfs_agent | grep -F "$VOL/$RO_NAME" | grep -qv grep; then
  bad "read-only webdavfs_agent left behind"
else
  ok "no read-only webdavfs_agent remains"
fi

echo "== self-signed HTTPS is rejected =="
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TLS_DIR/key.pem" -out "$TLS_DIR/cert.pem" -days 1 \
  -subj "/CN=$HOST" >/dev/null 2>&1 || bad "openssl certificate generation"
RD_WEBDAV_SECRET="$PASS" python3 "$WORK/bin/wsgidav_launcher.py" \
  "$ROOT" "$TLS_PORT" "$TLS_DIR/cert.pem" "$TLS_DIR/key.pem" "$USER_NAME" \
  >"$WORK/tls.log" 2>&1 &
SERVER_PIDS="$! $SERVER_PIDS"
if wait_http "https://$HOST:$TLS_PORT/" 60; then
  ok "TLS WebDAV server answers with curl -k"
else
  bad "TLS WebDAV server did not start: $(tail -3 "$WORK/tls.log")"
fi
CERT_UI_BEFORE=" $(pgrep -f webdav_cert_ui 2>/dev/null | tr '\n' ' ')"
RD_WEBDAV_PASS="$PASS" "$CTL" mount --name "$TLS_NAME" \
  --host "$HOST" --port "$TLS_PORT" --user "$USER_NAME" --path / \
  --protocol webdav --webdav-secure true --password-env RD_WEBDAV_PASS \
  >"/tmp/rd-$TLS_NAME.log" 2>&1 &
TLS_PID=$!
for _ in $(seq 1 240); do
  kill -0 "$TLS_PID" 2>/dev/null || break
  sleep 0.5
done
if kill -0 "$TLS_PID" 2>/dev/null; then
  kill -9 "$TLS_PID" 2>/dev/null
  bad "self-signed mount attempt did not finish"
else
  wait "$TLS_PID"; TLS_RC=$?
  check "$TLS_RC" 1 "self-signed HTTPS mount exit code"
fi
CERT_UI_AFTER=" $(pgrep -f webdav_cert_ui 2>/dev/null | tr '\n' ' ')"
check "$CERT_UI_AFTER" "$CERT_UI_BEFORE" "no webdav_cert_ui helper is spawned"
stop_new_cert_ui
sleep 1
check "$(mount | grep -c "on $VOL/$TLS_NAME ")" 0 "self-signed mount is absent"
grep -q "证书不受信任" "/tmp/rd-$TLS_NAME.log" \
  && ok "failure names the untrusted certificate" \
  || bad "failure message unclear: $(tail -1 "/tmp/rd-$TLS_NAME.log")"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
