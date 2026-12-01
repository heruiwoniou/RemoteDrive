#!/bin/bash
# Phase 4 FTP integration test, run inside the test VM.
#
# Usage (from the host):
#   Scripts/deploy-vm.sh
#   scp Scripts/vm-phase4-ftp-test.sh macvm.host:~/
#   ssh macvm.host 'bash ~/vm-phase4-ftp-test.sh'
#
# Expects the deployed CLI at ~/bin/remotedrivectl and python3 with pyftpdlib
# (installed on demand with pip --user). The script runs its own FTP server on
# 127.0.0.1, so it does not touch any real remote data.
#
# Every case is checked; exit code is 0 only when all pass. The credential is
# only ever passed through an environment variable or a 0600 file, never argv.
set -uo pipefail

CTL=${CTL:-$HOME/bin/remotedrivectl}
VOL=/Volumes/RemoteDrive
NAME=${NAME:-rd-ftp}
HOST=127.0.0.1
PORT=${PORT:-2121}
USER_NAME=${USER_NAME:-ftptest}
PASS=${PASS:-rd-webdav-pass}
WORK=/tmp/rd-webdav-test
ROOT=$WORK/root
SERVER_PIDS=""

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

wait_port() { # wait_port <host> <port> <tries>
  local i=0
  while [ $i -lt "$3" ]; do
    python3 - "$1" "$2" <<'PY' && return 0
import socket
import sys
try:
    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=1)
    s.close()
except OSError:
    sys.exit(1)
PY
    sleep 0.5; i=$((i+1))
  done
  return 1
}

mount_rd() { # mount_rd <name> [extra args...]
  local name=$1; shift
  RD_FTP_PASS="$PASS" nohup "$CTL" mount --name "$name" \
    --host "$HOST" --port "$PORT" --user "$USER_NAME" --path / \
    --protocol ftp --password-env RD_FTP_PASS "$@" \
    >"/tmp/rd-$name.log" 2>&1 &
  wait_for "/tmp/rd-$name.log" MOUNTED 240
}

unmount_rd() { "$CTL" unmount "$1" >/dev/null 2>&1; }

clean_mount_point() { # only touch the directory when it is not a mount
  local name=$1
  mount | grep -q " on $VOL/$name " && return
  rm -f "$VOL/$name/rd-testfile.txt" 2>/dev/null
  rmdir "$VOL/$name" 2>/dev/null
}

cleanup() {
  unmount_rd "$NAME"
  for pid in $SERVER_PIDS; do kill "$pid" 2>/dev/null; done
  sleep 1
  clean_mount_point "$NAME"
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "== prerequisites =="
[ -x "$CTL" ] && ok "CLI present" || { bad "CLI missing at $CTL"; exit 1; }
if ! python3 -c 'import pyftpdlib' >/dev/null 2>&1; then
  echo "  installing pyftpdlib (user site)…"
  python3 -m pip install --user --quiet pyftpdlib \
    || { bad "pyftpdlib unavailable"; echo "RESULT: $pass passed, $fail failed"; exit 1; }
fi
ok "pyftpdlib available"
mkdir -p "$ROOT" "$WORK/bin"
printf 'phase4-ftp-%s\n' "$(date +%s)" > "$ROOT/hello.txt"
READ_EXPECTED=$(cat "$ROOT/hello.txt")

# The launcher reads the credential from the environment: pyftpdlib's own
# command line options would put it in argv, where `ps` can see it.
cat > "$WORK/bin/ftpd_launcher.py" <<'PY'
import os
import sys
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler
from pyftpdlib.servers import FTPServer

root, port, user = sys.argv[1:4]
secret = os.environ["RD_FTP_SECRET"]
authorizer = DummyAuthorizer()
# "elr" = change directory, list, retrieve: read-only by construction.
authorizer.add_user(user, secret, root, perm="elr")
FTPHandler.authorizer = authorizer
FTPServer(("127.0.0.1", int(port)), FTPHandler).serve_forever()
PY
chmod 600 "$WORK/bin/ftpd_launcher.py"

echo "== start FTP server =="
RD_FTP_SECRET="$PASS" python3 "$WORK/bin/ftpd_launcher.py" \
  "$ROOT" "$PORT" "$USER_NAME" >"$WORK/ftpd.log" 2>&1 &
SERVER_PIDS="$! $SERVER_PIDS"
if wait_port "$HOST" "$PORT" 60; then
  ok "FTP server accepts connections on $HOST:$PORT"
else
  bad "FTP server did not start: $(tail -3 "$WORK/ftpd.log")"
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
if mount | grep "$VOL/$NAME " | grep -q read-only; then
  ok "submount is read-only"
else
  bad "read-only flag missing"
fi
if mount | grep "$VOL/$NAME " | grep -q nobrowse; then
  ok "submount has nobrowse"
else
  bad "nobrowse missing"
fi
"$CTL" list | grep -q "$NAME" && ok "list shows the connection" \
  || bad "list missing the connection"

echo "== listing and reading =="
if ls "$VOL/$NAME" 2>/dev/null | grep -q '^hello.txt$'; then
  ok "listing shows hello.txt"
else
  bad "listing did not show hello.txt"
fi
check "$(cat "$VOL/$NAME/hello.txt" 2>/dev/null)" "$READ_EXPECTED" "file contents read back"

echo "== read-only =="
if (echo x > "$VOL/$NAME/rd-testfile.txt") 2>/dev/null; then
  bad "write succeeded on an FTP mount"
else
  ok "write rejected on an FTP mount"
fi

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
if grep -qF "$PASS" "$HOME/Library/Logs/RemoteDrive/$NAME-ftp.log" 2>/dev/null; then
  bad "credential visible in the FTP log"
else
  ok "the FTP log does not contain the credential"
fi

echo "== unmount =="
unmount_rd "$NAME"
sleep 2
check "$(mount | grep -c "on $VOL/$NAME ")" 0 "submount gone"
if pgrep -fl ftpfs_agent | grep -F "$VOL/$NAME" | grep -qv grep; then
  bad "ftpfs_agent left behind"
else
  ok "no ftpfs_agent remains"
fi
[ -e "$HOME/.remotedrive/run/$NAME.json" ] && bad "state file left behind" \
  || ok "state file removed"
[ -d "$VOL/$NAME" ] && bad "mount point left behind" || ok "mount point removed"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
