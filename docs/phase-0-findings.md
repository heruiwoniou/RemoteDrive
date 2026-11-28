# RemoteDrive Phase 0 Validation Report

> Status: Completed  
> Validation environment: macOS 26.6.2 arm64 virtual machine (VirtualBuddy), user `macvm`  
> Component versions: FUSE-T 1.2.9 + sshfs 1.0.2 (FUSE library 2.9.9 / SSHFS 2.9)  
> Validation date: 2026-11-27

## 1. Summary of Conclusions

The goal of Phase 0 was to validate whether "a sparsebundle as the RemoteDrive volume in Finder, with sshfs sub-mounts underneath it" is feasible. The conclusion is **feasible**, and it has already been validated end to end in the virtual machine:

1. The APFS sparsebundle is named `RemoteDrive`. After mounting it with `hdiutil attach`, it **automatically appears under "Locations" in the Finder sidebar**.
2. sshfs sub-mounts are placed at `/Volumes/RemoteDrive/<name>`. With `-o nobrowse`, they do **not** appear as independent volumes in the Finder sidebar; Finder sees only the single `RemoteDrive` volume.
3. Finder can directly browse remote files in the sub-mounts; expanding `RemoteDrive` shows the connection directories and their contents.
4. The sequence of a foreground `sshfs -f` process, SIGTERM unmount, and `hdiutil detach` can achieve a clean exit.
5. After killing the SSH transport process, `sshfs -o reconnect` can automatically re-establish the connection and keep the mount usable.
6. When authentication fails or the remote path does not exist, FUSE-T's sshfs **hangs instead of exiting**. Therefore SSH ControlMaster must be used for pre-authentication and path preflight, and then sshfs reuses the established connection.
7. The reliable fallback for forced unmount is `umount -f <mountpoint>`; `diskutil unmount force` may enter an uninterruptible wait (`U` state) and hang on a stale NFS mount.

These conclusions have directly shaped the architecture: **sshfs no longer handles passwords/host keys itself; instead, an authenticated SSH ControlMaster is established first, and sshfs is responsible only for the filesystem layer**.

## 2. Installation and Signature Verification

Downloaded and verified two official pkg files in the guest:

```text
fuse-t-macos-installer-1.2.9.pkg
  SHA-256 a1b893740ded8ea034f1acc522ded1144f4a567a1f416daef8c1441cf2662f7f
  signed by Developer ID Installer: alex fishman (6DY7Z4SVDZ)
  notarized by Apple

sshfs-macos-installer-1.0.2.pkg
  SHA-256 8875fe7a932893cef6333288ccf6f6e3844d3fd6825ea39e878b020466d259ca
  signed by the same Developer ID Installer
  notarized by Apple
```

Installed contents:

- `/Library/Application Support/fuse-t/`: `bin/go-nfsv4`, `lib/libfuse-t-1.2.9.dylib`, headers, pkgconfig.
- `/Library/Frameworks/fuse_t.framework`.
- `/usr/local/bin/sshfs` (FUSE-T-specific build).

Installation requires administrator privileges. When invoking `osascript ... with administrator privileges` through an SSH background session, if the screen is locked, it returns `-60007 interaction not allowed`; running `sudo installer` in a Terminal window in the VM allows the password to be entered normally. After installation:

```text
$ /usr/local/bin/sshfs -V
FUSE library version: 2.9.9
fuse: no mount point
SSHFS version 2.9
```

FUSE-T sshfs runtime process structure:

```text
sshfs -f ... /Volumes/RemoteDrive/<name>
└── go-nfsv4 --volname <name> --dontbrowse=true /Volumes/RemoteDrive/<name>
```

`sshfs` internally starts another `ssh -x -a ...` transport process. `go-nfsv4` is FUSE-T's local NFS server, which appears to the system as an NFS volume.

## 3. Finder "Locations" Validation

### 3.1 Creating and Mounting the sparsebundle

```bash
IMG="$HOME/RemoteDrive.sparsebundle"
hdiutil create -size 1g -fs APFS -volname RemoteDrive \
  -type SPARSEBUNDLE "$IMG" -quiet
hdiutil attach "$IMG" -noautoopen
```

Result:

```text
/dev/disk6s1 on /Volumes/RemoteDrive (apfs, local, nodev, nosuid,
  journaled, noowners, mounted by macvm)
```

`/Volumes` itself is not writable, and an ordinary user cannot pre-create `/Volumes/RemoteDrive`. Therefore do not use an explicit `-mountpoint`; instead, rely on `hdiutil` automatically mounting at `/Volumes/RemoteDrive` based on the volume name.

### 3.2 Sidebar Result

Before mounting, the entries under `Locations` in the Finder sidebar:

```text
Recents, Shared, Favorites, Applications, Desktop, Documents, Downloads,
Locations, iCloud Drive, macvm, Macintosh HD, Guest, AirDrop, ...
```

After mounting:

```text
..., Locations, iCloud Drive, macvm, Macintosh HD, Guest, RemoteDrive, AirDrop, ...
```

**RemoteDrive appears in Locations**. When using `hdiutil attach ... -nobrowse`, it does not appear. Therefore the product's sparsebundle must **not** include `-nobrowse`; only sshfs sub-mounts add `-o nobrowse`.

After unmounting, RemoteDrive disappears from the sidebar; after re-attaching, it appears again, and the behavior is repeatable.

### 3.3 Browsing a Sub-mount in Finder

After mounting sshfs on `/Volumes/RemoteDrive/loopback`, open that directory in Finder:

- The Finder window title is `loopback`;
- Locations in the sidebar still contains only `RemoteDrive`, with no independent `loopback` volume;
- The content list shows files in the remote directory (`rd-write-test.txt`, `remotedrive-phase0`, etc.);
- The `RemoteDrive` row has an Eject button.

This proves that the product form of "one RemoteDrive volume in Finder + multiple connection directories underneath" is viable.

## 4. sshfs Sub-mounts and Lifecycle

### 4.1 Mount Command

```bash
mkdir -p /Volumes/RemoteDrive/loopback
/usr/local/bin/sshfs -f \
  -o IdentityFile=/Users/macvm/.ssh/loopback \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o nobrowse \
  -o volname=loopback \
  -o reconnect \
  macvm@localhost:/Users/macvm/Downloads \
  /Volumes/RemoteDrive/loopback
```

Mount table:

```text
fuse-t:/loopback on /Volumes/RemoteDrive/loopback
  (nfs, nodev, nosuid, nobrowse, mounted by macvm)
```

Key points:

- `-o nobrowse` is accepted by FUSE-T and appears in the mount options;
- `-o volname=<name>` determines the volume label of `fuse-t:/<name>`;
- Read/write tests succeed;
- The mount point must be an existing empty directory.

### 4.2 SIGTERM Unmount

```bash
kill -TERM <sshfs-pid>
```

Result: sshfs exits within about 1 second, the NFS sub-mount disappears, and the mount point becomes an empty directory again. `hdiutil detach /Volumes/RemoteDrive` then succeeds.

### 4.3 Detaching the Parent Volume While Sub-mounts Exist

While the sshfs sub-mount is still active:

```text
$ hdiutil detach /Volumes/RemoteDrive
hdiutil: couldn't unmount "disk6" - Resource busy
```

Therefore the app must first unmount all sub-mounts, then detach the sparsebundle. Finder's Eject button is subject to the same restriction; the product needs to provide "Disconnect All" and consider intercepting Eject with DiskArbitration later.

### 4.4 SIGKILL and Stale Mount

If `go-nfsv4` is `SIGKILL`ed directly (instead of SIGTERMing sshfs):

- sshfs exits;
- The NFS mount remains in the system;
- Accessing the mount point hangs;
- The `diskutil unmount force` process enters `U` (uninterruptible wait) and hangs;
- `umount -f /Volumes/RemoteDrive/loopback` succeeds when executed as an ordinary user, and the mount disappears.

**Design conclusions**:

- Normal unmount only sends SIGTERM to sshfs;
- Do not actively SIGKILL `go-nfsv4`;
- If a stale mount occurs, the cleanup order is: SIGTERM sshfs → wait → SIGTERM `go-nfsv4 --volname <name>` → `umount -f`;
- `diskutil unmount force` must have a timeout and must not block the main thread; do not use `diskutil` as the only fallback.

### 4.5 Reconnect

With `-o reconnect`, find the `ssh -x -a ...` transport process started by sshfs and `kill -KILL` it:

- sshfs remains alive;
- A new `ssh` process and a new local port appear;
- The NFS mount remains;
- New writes/reads succeed.

This shows that network jitter or SSH transport interruptions can be recovered with `-o reconnect`. However, the app still needs a supervisor to monitor it; in ControlMaster mode, if the master dies, sshfs's ssh child process may not be able to recover on its own, and the master needs to be restarted and the mount recreated.

## 5. Authentication and Preflight (Key Findings)

### 5.1 FUSE-T sshfs Hangs on Failure

Two scenarios:

1. Password authentication fails (wrong password);
2. The remote path does not exist.

The symptoms are consistent:

- No mount is created;
- The `sshfs` process is still running;
- The `go-nfsv4` child process exists;
- `sample` shows the main thread in `fuse_unmount` → `wait4`, and another thread in `fuse_mount_core_wait` → `recvfrom`;
- It does not exit automatically, nor does it print a clear error.

This is fatal for a GUI app: "starting sshfs" cannot be treated as "connection succeeded". Timeouts and cleanup are mandatory.

### 5.2 Solution: SSH ControlMaster Pre-authentication

First use a regular `ssh` to establish a master connection, completing authentication and remote path checks; sshfs only reuses this connection.

```bash
SOCK=/tmp/rd-loop.sock
ssh -M -S "$SOCK" -N -f \
  -o IdentityFile=/Users/macvm/.ssh/loopback \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile=/path/to/app_known_hosts \
  -o ControlPersist=600 \
  -o ServerAliveInterval=15 \
  macvm@localhost

ssh -S "$SOCK" -O check macvm@localhost
# Master running (pid=...)

ssh -S "$SOCK" -o BatchMode=yes macvm@localhost \
  "test -d /Users/macvm/Downloads && echo DIR_OK"
```

Then:

```bash
/usr/local/bin/sshfs -f \
  -o ControlPath="$SOCK" \
  -o ControlMaster=no \
  -o BatchMode=yes \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile=/path/to/app_known_hosts \
  -o nobrowse -o volname=loopback -o reconnect \
  macvm@localhost:/Users/macvm/Downloads \
  /Volumes/RemoteDrive/loopback
```

Validation result: after the master is established, sshfs reuses the connection through `ControlPath`, the mount succeeds, and reads/writes succeed; in the process tree, sshfs's `ssh` child process can be seen with `-oControlPath=...`.

Preflight for password authentication:

```bash
DISPLAY=NONE SSH_ASKPASS=/path/to/askpass \
SSH_ASKPASS_REQUIRE=force \
ssh -M -S "$SOCK" -N -f \
  -o PubkeyAuthentication=no \
  -o PreferredAuthentications=password \
  -o NumberOfPasswordPrompts=1 \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile=/path/to/app_known_hosts \
  macvm@localhost
```

With a wrong password: `ssh` returns 255 directly, askpass is called once, the socket is not created, and **it does not hang**. The app can use this to display "authentication failed" without starting sshfs.

### 5.3 askpass Behavior

Validate directly with `ssh`:

```bash
DISPLAY=NONE SSH_ASKPASS=/tmp/rd-askpass.sh \
SSH_ASKPASS_REQUIRE=force \
ssh -o PubkeyAuthentication=no \
  -o PreferredAuthentications=password \
  -o NumberOfPasswordPrompts=1 \
  -o StrictHostKeyChecking=ask \
  -o UserKnownHostsFile=/tmp/known_hosts \
  macvm@localhost true
```

Prompt received by the askpass script:

```text
The authenticity of host 'localhost (::1)' can't be established.
ED25519 key fingerprint is: SHA256:76cyVjpanGAl7fzNH7LxG8m+4/7kqvVkpRvAGesNkg4
Are you sure you want to continue connecting (yes/no/[fingerprint])?

macvm@localhost's password:
```

After returning `yes`, the host key is written to known_hosts (for the default port 22, the entry is `localhost ssh-ed25519 ...`, not `[localhost]:22`). `ssh-keygen -F localhost -f <file>` can find it.

However, using askpass directly with FUSE-T sshfs triggers the hang described in 5.1 when the password is wrong. Therefore askpass is used only for **ControlMaster pre-authentication**, never directly for sshfs.

### 5.4 Comma Issue in FUSE-T Option Parsing

The following form:

```text
-o PreferredAuthentications=password,keyboard-interactive
```

is split apart by FUSE-T's option parser, reporting:

```text
fuse: unknown option `keyboard-interactive'
```

And process cleanup hangs. Workarounds:

- Pass only single-value authentication methods to sshfs (usually unnecessary, because sshfs uses ControlMaster);
- A regular `ssh` master can use comma-separated lists normally (it does not go through FUSE parsing).

### 5.5 Host Key Preflight

```bash
ssh-keyscan -T 5 -p 22 localhost > keys.txt
ssh-keygen -lf keys.txt
```

Example output:

```text
3072 SHA256:kc/lym13mCAqm8rXReebTzzWHG5pu8hkFCYtH4Vlr/I localhost (RSA)
256 SHA256:76cyVjpanGAl7fzNH7LxG8m+4/7kqvVkpRvAGesNkg4 localhost (ED25519)
256 SHA256:8tXrOfYEtcd9xS7pfYxjX6vVPNHdwHcz0zXv3P0yOto localhost (ECDSA)
```

Verification using the app's own known_hosts + `StrictHostKeyChecking=yes` succeeds. The product should manage its own known_hosts (for example `~/Library/Application Support/RemoteDrive/known_hosts`) and not rely on the user's `~/.ssh/known_hosts`.

## 6. Virtual Machine Test Environment Notes

- When the VM screen is locked, administrator authorization through Authorization Services fails (`-60007`), and `agent-desktop`'s AX also becomes unreadable. Unlock first, then run installation/UI tests.
- `caffeinate -d -u -t 7200` can keep the screen awake after unlocking, preventing the 5-minute automatic lock from interrupting tests.
- To launch GUI programs over SSH, use `open -a Terminal ...`; running `osascript`'s `do shell script with administrator privileges` directly in an SSH session is unreliable when the screen is locked or in a background session.
- agent-desktop's AX snapshot/click works in the VM; Finder's sidebar treeitem can be read directly for automated acceptance. Screenshots require Screen Recording permission, but AX is sufficient at this stage.

## 7. Direct Impact on Architecture

1. **Separate the authentication layer from the filesystem layer**: SSH ControlMaster handles authentication, host keys, and remote path checks; sshfs only handles mounting.
2. **The connection state machine must have timeouts**: `preflight → mounting → mounted`; if mounting does not appear in the mount table within 10 seconds, clean up and report an error.
3. **Fixed cleanup order**: SIGTERM sshfs → wait → clean up `go-nfsv4` → `umount -f` → `ssh -O exit`.
4. **Do not parse `mount` text**: use `getmntinfo`/`statfs` to determine mount points, avoiding whitespace/escaping issues.
5. **Detect Finder volume name conflicts**: if a volume named `RemoteDrive` already exists in the system, the sparsebundle mounts at `/Volumes/RemoteDrive 1`; the app must detect this and report an error rather than continuing to mount at the wrong path.
6. **Eject needs product-level handling**: Finder's Eject fails while sub-mounts are active; the MVP provides "Disconnect All", and DiskArbitration can be used to intercept it later.
7. **FUSE-T is a runtime dependency**: installation requires administrator privileges; commercial distribution requires a FUSE-T commercial license. The app should provide an installation wizard/detection rather than assuming it is installed.

## 8. Reproducible Minimal Acceptance Script (Concept)

The following commands are used for regression validation and contain no real passwords:

```bash
# 1. sparsebundle
hdiutil create -size 1g -fs APFS -volname RemoteDrive \
  -type SPARSEBUNDLE "$HOME/RemoteDrive.sparsebundle" -quiet
hdiutil attach "$HOME/RemoteDrive.sparsebundle" -noautoopen

# 2. loopback SSH key (test environment only)
ssh-keygen -q -t ed25519 -f "$HOME/.ssh/loopback" -N ""
cat "$HOME/.ssh/loopback.pub" >> "$HOME/.ssh/authorized_keys"
chmod 600 "$HOME/.ssh/authorized_keys"

# 3. ControlMaster
SOCK=/tmp/rd-loop.sock
ssh -M -S "$SOCK" -N -f \
  -o IdentityFile="$HOME/.ssh/loopback" \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile="$HOME/.ssh/known_hosts" \
  -o ControlPersist=600 \
  macvm@localhost
ssh -S "$SOCK" -O check macvm@localhost

# 4. sshfs
mkdir -p /Volumes/RemoteDrive/loopback
sshfs -f -o ControlPath="$SOCK" -o ControlMaster=no -o BatchMode=yes \
  -o nobrowse -o volname=loopback -o reconnect \
  macvm@localhost:"$HOME/Downloads" /Volumes/RemoteDrive/loopback

# 5. Verification
mount | grep loopback
ls /Volumes/RemoteDrive/loopback
# The Finder sidebar should show only RemoteDrive, not loopback

# 6. Unmount
kill -TERM "$(pgrep -f 'sshfs -f .*loopback' | head -1)"
ssh -S "$SOCK" -O exit macvm@localhost
hdiutil detach /Volumes/RemoteDrive
```
