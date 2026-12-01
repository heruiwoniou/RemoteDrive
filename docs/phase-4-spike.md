# RemoteDrive Phase 4 Spike: Native WebDAV/FTP mounts and the credential route

> Status: Completed (with two caveats recorded in §7)
> Validation environment: macOS 26.6.2 (25G83) arm64 VM, user `macvm`
> Test servers: WsgiDAV 4.4.1 + Cheroot 11.1.2 (WebDAV), pyftpdlib 2.1.0 (FTP)
> Validation date: 2026-12-01

## 1. Summary

Both protocols can be mounted under `/Volumes/RemoteDrive` by the system's native NetFS stack
(`NetFSMountURLAsync`), with `nobrowse`, and both unmount cleanly without leaving a filesystem
agent behind:

- **WebDAV**: NetFS works with in-memory user/password arguments and WebDAV's native
  `webdav` fstype. The synchronous call (`NetFSMountURLSync`) returns `status=0` but blocks for
  ~90 seconds on macOS 26.6.2 even though the mount becomes usable in under 5 seconds. The async
  call has the same ~90 second completion delay, but `NetFSMountURLCancel` after a short deadline
  returns 0 and leaves a fully working mount. Tasks 5/6 must use async + cancel (or async + poll
  `MountTable`), never the synchronous call on a UI thread.
- **FTP**: NetFS works only when the credentials are carried in the URL userinfo passed as a
  `CFURL` to NetFS, with the user/password parameters set to `nil`. Passing the same
  credentials through the user/password parameters returns `status=1` and mounts
  nothing. The spawned `ftpfs_agent` command line contains no credentials, and no process command
  line contained the test credential. `mount_ftp` works but leaks the credential in
  `ftpfs_agent`'s argv, so it is disqualified for the product. The FTP mount is always read-only
  and reports fstype `nfs`.
- The legacy `mount_webdav` tool cannot take in-memory credentials: a URL with userinfo fails with
  exit 22 (`EINVAL`), and the tool exposes credentials in argv if they are ever passed that way.
  It is not the product route for WebDAV.
- Finder's Locations check was deferred during the spike because `agent-desktop` is not installed
  in the guest. The `nobrowse` flag in the mount table was the provisional evidence (§3, §4, §5).
  The manual check has since been performed without accessibility tooling: two native `autoConnect`
  mounts were created through the real app, Finder was opened at `/Volumes/RemoteDrive`, and the
  screenshot showed Locations listing only `RemoteDrive` (plus the built-in volumes), with neither
  `rd-native-dav` nor `rd-native-ftp` present (§6).

## 2. Test Servers

All experiments ran on the VM (`ssh macvm.host`), never on the developer Mac. Scratch was
`/tmp/p4-spike`; mounts were subdirectories of the existing `/Volumes/RemoteDrive` volume. The
RemoteDrive volume itself was never unmounted.

### 2.1 WebDAV (anonymous)

```bash
python3 -m pip install --user wsgidav cheroot pyftpdlib
mkdir -p /tmp/p4-spike/webdav
# `python3 -m wsgidav` fails on this host (4.4.1 wheel has no __main__ module):
#   No module named wsgidav.__main__; 'wsgidav' is a package and cannot be directly executed
nohup ~/Library/Python/3.9/bin/wsgidav --host=127.0.0.1 --port=8080 \
    --root=/tmp/p4-spike/webdav --auth=anonymous > /tmp/p4-spike/wsgidav.log 2>&1 &
curl -s -o /dev/null -w '%{http_code}\n' -X PROPFIND -H 'Depth: 0' http://127.0.0.1:8080/
```

Observed: `207`. Server log: `Running WsgiDAV/4.4.1 Cheroot/11.1.2 Python/3.9.6`.

### 2.2 WebDAV (authenticated, extra check)

A second WsgiDAV instance on port 8081 used `SimpleDomainController` with user `test` / credential
`test`. The CLI's `--auth` choice does not include a simple credential file, so it was started from
a small `WsgiDAVApp` launcher. `curl` results:

```text
no credentials  -> 401
test / test     -> 207
```

This server was used only to prove that the NetFS credential arguments are actually consumed.

### 2.3 FTP

```python
# /tmp/p4-spike/ftp.py
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler
from pyftpdlib.servers import FTPServer
auth = DummyAuthorizer()
auth.add_user("test", "test", "/tmp/p4-spike/ftp", perm="elradfmw")
handler = FTPHandler
handler.authorizer = auth
FTPServer(("127.0.0.1", 2121), handler).serve_forever()
```

```bash
nohup python3 /tmp/p4-spike/ftp.py > /tmp/p4-spike/ftp.log 2>&1 &
curl -s ftp://test:test@127.0.0.1:2121/
```

Observed: `curl` exits 0 and lists an empty directory.

## 3. WebDAV Results

### 3.1 `mount_webdav` (anonymous URL, `nobrowse`)

```bash
mkdir -p /Volumes/RemoteDrive/spike-webdav
mount_webdav -o nobrowse http://127.0.0.1:8080/ /Volumes/RemoteDrive/spike-webdav
mount | grep spike-webdav
echo hi > /Volumes/RemoteDrive/spike-webdav/a.txt
cat /Volumes/RemoteDrive/spike-webdav/a.txt
umount /Volumes/RemoteDrive/spike-webdav
pgrep -fl webdavfs_agent
```

Observed:

```text
http://127.0.0.1:8080/ on /Volumes/RemoteDrive/spike-webdav (webdav, nodev, noexec, nosuid, nobrowse, mounted by macvm)
hi
# umount exit 0; pgrep exit 1 (no agent)
```

The command blocked for 90 seconds (epoch `1796104262` to `1796104352`) even though the mount was
usable much earlier; the write landed.

The URL-with-userinfo form required by the task brief does **not** work:

```bash
mount_webdav -o nobrowse http://test:test@127.0.0.1:8080/ /Volumes/RemoteDrive/spike-webdav
# exit 22 (EINVAL), no mount
```

Conclusion: `mount_webdav` cannot supply in-memory credentials; its credential path is a UI/keychain
prompt, and a URL carrying userinfo is rejected anyway. It is not the route for the app.

### 3.2 NetFS synchronous

The brief's Swift snippet needed three mechanical fixes to compile with the SDK in use (Command
Line Tools `MacOSX26.5.sdk`; `xcrun --sdk macosx --show-sdk-version` reports `26.5`, `swiftc`
reports Swift 6.3.3, on the 26.6.2 OS): `URL(fileURLWithPath:)` is non-optional;
`CFMutableDictionaryRef` was renamed to `CFMutableDictionary`; and the dictionary literals must be
`NSMutableDictionary` (or another toll-free-bridged mutable dictionary). The compiled probe:

```swift
import Darwin
import Foundation
import NetFS

let args = CommandLine.arguments
// args: url user password mountpoint
let url = URL(string: args[1])! as CFURL
let mountpath = URL(fileURLWithPath: args[4]) as CFURL
let open = NSMutableDictionary()
open[kNAUIOptionKey as String] = kNAUIOptionNoUI
open[kNetFSAllowLoopbackKey as String] = true
let flags = MNT_DONTBROWSE | MNT_RDONLY
let mount = NSMutableDictionary()
mount[kNetFSMountAtMountDirKey as String] = true
mount[kNetFSMountFlagsKey as String] = NSNumber(value: flags)
mount[kNetFSSoftMountKey as String] = true
var mounts: Unmanaged<CFArray>?
let status = NetFSMountURLSync(url, mountpath, args[2] as CFString,
                               args[3] as CFString, open, mount, &mounts)
print("status=\(status)")
```

Read-only run (exact brief command):

```bash
swiftc -o /tmp/p4-spike/netfs-mount /tmp/p4-spike/netfs-mount.swift
/tmp/p4-spike/netfs-mount http://127.0.0.1:8080/ test test /Volumes/RemoteDrive/spike-webdav
```

Observed:

```text
status=0
# elapsed 21:19:22 -> 21:20:52 (~90 s)
http://127.0.0.1:8080/ on /Volumes/RemoteDrive/spike-webdav (webdav, nodev, noexec, nosuid, read-only, nobrowse, mounted by macvm)
```

With `MNT_RDONLY`, `touch` failed: `Read-only file system`. A second build with
`let flags = MNT_DONTBROWSE` (no read-only bit) mounted writable; `echo hi > rw.txt` and `cat`
succeeded. In both runs the agent command line was:

```text
webdavfs_agent -o noautomounted -o nobrowse -o nordonly -a4 -v127.0.0.1 http://127.0.0.1:8080/ /Volumes/RemoteDrive/spike-webdav
```

No user, credential, or URL userinfo is present. Removing `kNetFSSoftMountKey` or dropping
`nobrowse` did not change the ~90 second delay; the delay is in the WebDAV completion path, not in
those options.

Authenticated server check (`http://127.0.0.1:8081/`, user `test`, credential `test`):

```text
correct credentials -> status=0, mount created, write works
wrong credentials   -> status=80 (EAUTH) in 0.02 s, no mount
```

This proves the user/password arguments are actually used by NetFS, not ignored.

### 3.3 NetFS asynchronous + cancel (recommended route)

The async run used `flags = MNT_DONTBROWSE` (writable; no `MNT_RDONLY`),
`kNetFSMountAtMountDirKey = true`, `kNetFSSoftMountKey = true`,
`kNAUIOptionKey = kNAUIOptionNoUI`, and `kNetFSAllowLoopbackKey = true`. It returns immediately
(`initial=0`); the mount appears in under 5 seconds, but the completion block fires only after
~90 seconds. Cancelling at a 15 second deadline is safe:

```text
initial=0 requestID=Optional(0x...)
deadline elapsed=15.99; cancelling
cancel_status=0
http://127.0.0.1:8080/ on /Volumes/RemoteDrive/spike-webdav (webdav, nodev, noexec, nosuid, nobrowse, mounted by macvm)
```

The probe source (`netfs-async2`; `cf()` maps an empty argument to `nil`, which is required for
the FTP URL-userinfo form):

```swift
import Darwin
import Foundation
import NetFS

let args = CommandLine.arguments
// args: url user password mountpoint ; "" for user/password means nil
let url = URL(string: args[1])! as CFURL
let mountpath = URL(fileURLWithPath: args[4]) as CFURL
func cf(_ s: String) -> CFString? { s.isEmpty ? nil : (s as CFString) }
let open = NSMutableDictionary()
open[kNAUIOptionKey as String] = kNAUIOptionNoUI
open[kNetFSAllowLoopbackKey as String] = true
let flags = MNT_DONTBROWSE
let mount = NSMutableDictionary()
mount[kNetFSMountAtMountDirKey as String] = true
mount[kNetFSMountFlagsKey as String] = NSNumber(value: flags)
mount[kNetFSSoftMountKey as String] = true

var requestID: AsyncRequestID? = nil
let start = Date()
let status = NetFSMountURLAsync(url, mountpath, cf(args[2]), cf(args[3]), open, mount, &requestID,
                                DispatchQueue.main) { status, reqID, mounts in
    print("callback status=\(status) requestID=\(String(describing: reqID)) elapsed=\(Date().timeIntervalSince(start)) mounts=\(String(describing: mounts))")
    exit(0)
}
print("initial=\(status) requestID=\(String(describing: requestID))")
DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
    print("deadline elapsed=\(Date().timeIntervalSince(start)); requestID=\(String(describing: requestID))")
    if let rid = requestID {
        let cs = NetFSMountURLCancel(rid)
        print("cancel_status=\(cs)")
    } else {
        print("no requestID; nothing to cancel")
    }
    exit(0)
}
dispatchMain()
```

The probe itself does not detect the mountpoint. During the spike the shell polled
`mount | grep spike-webdav` every 5 seconds; the mount was present at `t=5s`. Tasks 5/6 must use
`MountTable` instead of `mount`/`stat`, per the repository constraint.

After the cancel, `echo post-cancel > post-cancel.txt` succeeded and `cat` returned the content.
`umount` returned 0 and `pgrep -fl webdavfs_agent` found nothing. A control run without cancel
showed the completion block at `elapsed=90.10` with `status=0` and the mountpoint array. Against a
closed port the async call failed immediately with `status=61` (connection refused), so the long
delay is specific to the successful WebDAV completion, not to connection setup.

Recommended shape for Task 5: call `NetFSMountURLAsync`, wait for the mountpoint to appear in
`MountTable`, then call `NetFSMountURLCancel` and treat the mount as ready. Do not `stat` the mount
before it appears (repository constraint), and do not block the UI on `NetFSMountURLSync`.

## 4. FTP Results

### 4.1 `mount_ftp`

```bash
mkdir -p /Volumes/RemoteDrive/spike-ftp
mount_ftp ftp://test:test@127.0.0.1:2121/ /Volumes/RemoteDrive/spike-ftp
mount | grep spike-ftp
touch /Volumes/RemoteDrive/spike-ftp/x.txt
umount /Volumes/RemoteDrive/spike-ftp
pgrep -fl ftpfs_agent
```

Observed:

```text
mount_ftp exit 0
ftp://test@127.0.0.1:2121/ on /Volumes/RemoteDrive/spike-ftp (nfs, nodev, nosuid, read-only, mounted by macvm)
touch: Read-only file system (exit 1)
umount exit 0; pgrep exit 1 (no agent)
```

`mount_ftp -o nobrowse ...` also works and adds `nobrowse` to the mount line. **However**, the
credential is exposed in the agent's argv:

```text
ftpfs_agent -o nobrowse ftp://test:test@127.0.0.1:2121/ /Volumes/RemoteDrive/spike-ftp
```

and this line was visible in `ps -axo command=`. `mount_ftp` is therefore disqualified for the
product; it also has no in-memory credential parameter.

### 4.2 NetFS

Working form (credentials in the URL userinfo, user/password arguments `nil`):

```bash
/tmp/p4-spike/netfs-async2 ftp://test:test@127.0.0.1:2121/ "" "" /Volumes/RemoteDrive/spike-ftp
```

Observed:

```text
callback status=0 elapsed=0.0296 mounts=Optional(<__NSSingleObjectArrayI ...>(
/Volumes/RemoteDrive/spike-ftp
))
ftp://test@127.0.0.1:2121/ on /Volumes/RemoteDrive/spike-ftp (nfs, nodev, nosuid, read-only, nobrowse, mounted by macvm)
```

The FTP mount is read-only by construction (`touch` fails), unmount returns 0, and the agent exits.
The agent argv is clean:

```text
ftpfs_agent -o noautomounted -o nobrowse -o noquarantine -p4 ftp://127.0.0.1:2121/ /Volumes/RemoteDrive/spike-ftp
```

While the NetFS FTP mount was active, the credential scan was run from a script on the VM so the
scan command itself did not carry the URL. Exact pipeline and output:

```bash
ps -axo pid=,command= | grep -F 'test:test' | grep -v grep
echo "exit=$?"
# observed: no output, exit=1

# same pipeline re-run after cleanup
ps -axo pid=,command= | grep -F 'test:test' | grep -v grep
echo "exit=$?"
# observed: no output, exit=1

log show --last 90m --info --debug --style compact --predicate 'process == "ftpfs_agent"' | grep -F 'test:test'
echo "exit=$?"
# observed: no output, exit=1
```

The unified-log predicate returned 0 `ftpfs_agent` records in the window, so this check is weaker
than searching populated logs; the primary evidence is the clean `ftpfs_agent` argv above.

Credential-argument variants:

| Call | Result |
| --- | --- |
| URL userinfo + `nil` user/password | `status=0`, mount created |
| URL userinfo + explicit user/password | `status=1`, no mount |
| URL without userinfo + explicit user/password | `status=1`, no mount |
| URL without userinfo + `nil` user/password | `-6600` (`kNetAuthErrorInternal` per `NetFS.h`), no mount |

So NetFS FTP needs the credential embedded in the URL object; the user/password
parameters are not a viable FTP credential path on this host. The URL is constructed in memory and
handed to `NetFSMountURLAsync`; NetFS strips the userinfo before spawning `ftpfs_agent`. Special
characters in real credentials will need percent-encoding when the URL is built (not tested).

## 5. Per-Protocol Table

| Protocol / route | fstype in `mount` | `nobrowse` evidence | Credential exposure | Read-only | Unmount / agent exit | Test server |
| --- | --- | --- | --- | --- | --- | --- |
| WebDAV — `NetFSMountURLAsync` (+cancel) | `webdav` | `nobrowse` in mount line; absent from Finder Locations (§6) | user/password arguments; `webdavfs_agent` argv has no credentials; `ps` scan clean; authenticated 8081 works, wrong credential gives 80 | `MNT_RDONLY` enforced (`Read-only file system`); writable without the bit | `umount` 0; `webdavfs_agent` gone | WsgiDAV 4.4.1 (anonymous 8080; authenticated 8081 for the credential check) |
| WebDAV — `mount_webdav` | `webdav` | `nobrowse` in mount line | no in-memory parameter; URL userinfo fails exit 22; would be argv-visible | writable (unless `-o rdonly`) | `umount` 0; agent gone; call blocks ~90 s | WsgiDAV 4.4.1 |
| FTP — `NetFSMountURLAsync` with URL userinfo | `nfs` | `nobrowse` in mount line; absent from Finder Locations (§6) | credential in the in-memory `CFURL` userinfo; `ftpfs_agent` argv and `ps` scan clean | always `read-only`; `touch` fails | `umount` 0; `ftpfs_agent` gone | pyftpdlib 2.1.0 |
| FTP — `mount_ftp` | `nfs` | `-o nobrowse` adds the flag | **credential visible in `ftpfs_agent` argv** (`ftp://test:test@...`) | always `read-only` | `umount` 0; agent gone | pyftpdlib 2.1.0 |

## 6. Finder Locations Check

`agent-desktop` is not installed in the guest, so the check was performed with plain screenshots
instead of accessibility tooling. Two `autoConnect` native connections (a WebDAV mount and a
read-only FTP mount) were installed in the real app's `connections.json`, the app was launched, both
sub-mounts were confirmed in `MountTable`, and Finder was opened at `/Volumes/RemoteDrive`.
`defaults read com.apple.finder ShowSidebar` was `1`, and the screenshot showed Finder's Locations
section listing `iCloud Drive`, the user's home, `Macintosh HD`, `Guest`, `RemoteDrive`, `AirDrop`
and `Trash` — **neither native sub-mount was listed**, while `/Volumes/RemoteDrive/<name>` stayed
browsable and the app reported both connections as connected.

The screenshot was taken twice (the original window and a fresh Finder window) with the same result.
The mount flag remains the underlying mechanism: `nobrowse` appears only when set, and both
`mount_webdav -o nobrowse` and the NetFS `MNT_DONTBROWSE` bit produce it.

## 7. Decision Gate

- **WebDAV**: NetFS mounts with in-memory credentials. Task 5 should use
  `NetFSMountURLAsync` + `NetFSMountURLCancel` and treat the mount as ready when it appears in
  `MountTable`. Do not use `NetFSMountURLSync` (90 s block) or `mount_webdav`.
- **FTP**: NetFS mounts, but only with the credential in the URL userinfo; the user/password
  parameter form returns `status=1`. The agent argv, process list, and `ftpfs_agent` log are clean,
  but the app would still construct a URL containing the credential in memory. If the project's
  rule against "URL userinfo" covers this in-process form, Task 6 must stop and ask the user
  whether to accept rclone as a guided-install dependency; rclone was not installed or tested in
  this spike. If the in-process URL is acceptable, NetFS can serve both protocols.
- **FTP URL handling**: the in-memory FTP URL containing the credential must never be written to
  `connections.json`, a log, the diagnostics report, or a process argv.
- **Never** use `mount_ftp` (credential in argv) or `mount_webdav` with userinfo (exit 22 and
  argv exposure).
- Product unmount must continue to go through `remotedrive-unmount`; this spike used `umount`
  directly only to observe the agent lifecycle.

## 8. Commands That Failed (Recorded)

- `python3 -m wsgidav ...` — `No module named wsgidav.__main__`; used the installed console script.
- `mount_webdav -o nobrowse http://test:test@127.0.0.1:8080/ ...` — exit 22 (`EINVAL`).
- `netfs-async2 webdav://127.0.0.1:8080/ ...` — initial `45` (unsupported scheme); `webdav://` is
  not the WebDAV scheme, use `http://` (or `https://`).
- `NetFSMountURLSync` / async completion against a healthy WebDAV server — blocks ~90 s before
  `status=0`; the mount is already usable at ~5 s.
- FTP with explicit user/password parameters — `status=1`, no mount.
- FTP with no URL userinfo and `nil` credentials — `-6600` (`kNetAuthErrorInternal` per `NetFS.h`).
