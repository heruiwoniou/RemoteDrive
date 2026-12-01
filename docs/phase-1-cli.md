# Phase 1: Core Library + CLI (Implemented and Verified)

> Validation environment: macOS 26.6.2 arm64 VM + FUSE-T 1.2.9 + sshfs 1.0.2 (SSHFS 2.9 / FUSE 2.9.9), Swift 6.3.3 (CommandLineTools, no Xcode).
> Upstream Phase 0 conclusions: [phase-0-findings.md](phase-0-findings.md).

## 1. Deliverables

```text
Package.swift                         SwiftPM, products: RemoteDriveCore + remotedrivectl
Sources/RemoteDriveCore/
  Paths.swift            Various paths; the runtime directory deliberately contains no spaces (see §4.1)
  Connection.swift       Connection model + validation
  ConnectionName.swift   Name sanitize / deduplication
  ConnectionStore.swift  connections.json (0600, atomic write)
  KnownHosts.swift       App-private known_hosts, ssh-keyscan parsing, fingerprint verification
  AskpassProtocol.swift  Fixed-length protocol for askpass (magic "RDAP" v1)
  ProcessRunner.swift    Shell-free subprocess execution, timeouts, stdout/stderr capture
  MountTable.swift       getmntinfo bridge
  SparsebundleManager.swift  sparsebundle create/attach/detach
  SSHMaster.swift        ControlMaster start/stop, remote path preflight
  SSHFSSession.swift     sshfs mount/unmount, readiness polling
  CleanupService.swift   Process termination, helper cleanup, umount -f, stale master cleanup
  RunState.swift         Run state (0600 JSON)
Sources/remotedrivectl/main.swift   CLI + foreground supervisor
Scripts/deploy-vm.sh                 Build and deploy to the test VM
Scripts/vm-phase1-test.sh            26 integration tests inside the VM
```

`swift build` compiles directly on hosts with only CommandLineTools; `remotedrivectl selftest`
covers name rules, known_hosts parsing, askpass encoding/decoding, connection storage, and mount table reading.

## 2. CLI

```bash
remotedrivectl doctor
remotedrivectl selftest
remotedrivectl name <raw>

remotedrivectl hostkey scan  --host H [--port P] [--type T] [--timeout S]
remotedrivectl hostkey trust --host H [--port P] [--type T]

remotedrivectl sparsebundle status|create|attach|detach

remotedrivectl mount --name N --host H --user U --path P \
    [--port P] [--key PATH] [--protocol ssh|sftp|webdav|ftp] [--trust-host-key] \
    [--read-only] [--no-reconnect] [--timeout S] [--server-alive-interval S] \
    [--askpass-from-env VAR] [--webdav-secure true|false] [--password-env VAR]
remotedrivectl mount --name N --ssh-config ALIAS --path P [other options]
remotedrivectl ssh-hosts
remotedrivectl list
remotedrivectl unmount <name>
```

`--protocol` defaults to `ssh`. `sftp` uses the same sshfs transport (sshfs speaks the SFTP
subsystem), so host-key, key/agent/askpass credential and reconnect behavior are identical.
`webdav` and `ftp` mount through the system's NetFS stack, so they need no FUSE-T or sshfs: the
CLI takes the credential from the environment variable named by `--password-env`
(never from argv), WebDAV selects HTTP or HTTPS with `--webdav-secure true|false`, and FTP is
read-only by construction and rejects the SSH-only flags (`--ssh-config`, `--key`,
`--trust-host-key`, `--askpass-from-env`).

`--ssh-config ALIAS` connects using a host alias from `~/.ssh/config`: HostName/User/Port/
IdentityFile/ProxyJump/Include are all applied by ssh itself, and the host key is verified using the user's
`~/.ssh/known_hosts` (mutually exclusive with `--host/--user`). `ssh-hosts` lists concrete hosts in the config
and the results of `ssh -G` resolution. See [phase-2-app.md §5.10](phase-2-app.md).

`mount` runs the supervisor in the foreground: Ctrl-C / SIGTERM / SIGHUP all go through the unified cleanup path.

The ordering of steps in `mount` is deliberate:

1. If a connection with the same name is already running, **reject first** (to avoid overwriting a socket / mount point in use);
2. Reject if the mount point is non-empty and not mounted;
3. Attach the sparsebundle;
4. Verify the host key (if unknown, report an error and exit; only `--trust-host-key` writes it);
5. Start ControlMaster (authentication, host key, and keepalive are all completed in this step);
6. Preflight the remote directory through the master (existence and writability are checked separately);
7. Start sshfs (`ControlMaster=no`, `BatchMode=yes`, reusing the socket);
8. Poll the mount table until ready, write RunState, and enter the supervisor.

Failure at any step rolls back: unmount sshfs, exit the master, and delete the socket, leaving no stray processes.

For `--protocol webdav|ftp`, steps 4–7 are replaced by one NetFS mount: there is no host key to
verify and no ControlMaster; the user and credential reach `NetFSMountURLAsync` in memory (FTP
only via the URL userinfo, which is never logged), the mount waits for the mount-table entry, and
`unmount` uses the same forced-unmount path.

## 3. Validation Results

Running `Scripts/vm-phase1-test.sh` in the VM, **all 26 items pass**:

| Group | Checkpoints |
|---|---|
| Basic mount | MOUNTED output, sub-mount appears in the mount table, includes `nobrowse`, `/Volumes` contains only `RemoteDrive` |
| Read/write | Write a file, read it back, delete it |
| list | List connections from run state |
| Duplicate mount | Second mount exits with code 1; the original mount is unaffected |
| Disconnect/reconnect | After killing the ssh transport process the mount remains usable, a new transport is started automatically, and writes succeed |
| Read-only mount | Mount options include `read-only`; writes are rejected; reads work |
| Unknown host key | Exit code 1; prints the fingerprint and suggests `--trust-host-key` |
| Bad remote path | Fails within 1 second with a clear "remote directory does not exist" error; does not start sshfs and does not hang |
| Unmount cleanup | Sub-mount disappears; state/socket/mount point are all deleted; no leftover sshfs/master processes |

Additional manual validation:

- `sparsebundle detach` (when idle) succeeds; with sub-mounts present `hdiutil` returns `Resource busy`, and the CLI reports an error without damaging the volume.
- After the sparsebundle is detached, a subsequent `mount` attaches it first and then mounts.
- `hostkey trust` is idempotent: when already present, it reports "already trusted, no update needed".
- Scanning an unreachable port returns "cannot connect to host: SSH port unreachable", without throwing raw `Broken pipe` noise.

## 4. New Findings (Not Covered in Phase 0)

### 4.1 Runtime Files Must Live on Paths Without Spaces

OpenSSH's `-o Option=value` and FUSE-T's option parser **both truncate at spaces**:
`-o UserKnownHostsFile=/Users/x/Library/Application Support/...` is treated as
`/Users/x/Library/Application`, resulting in "No ED25519 host key is known".

Therefore socket, known_hosts, and run state are all placed under `~/.remotedrive` (overridable with
`REMOTEDRIVE_RUNTIME`); only the sparsebundle / connections.json remain in
`~/Library/Application Support/RemoteDrive`. `SSHFSSession` still rejects control / known_hosts paths containing
spaces as a fallback.

### 4.2 The Result of `ssh -O check` Goes to stderr

"Master running (pid=...)" is written to **stderr**. Looking only at stdout makes every `-O check`
incorrectly report failure—the initial Phase 1 version hit this pitfall, manifesting as "ControlMaster is not running".

### 4.3 `ssh -f` Returns Before the Socket Is Ready

When `ssh -f` exits, the control socket may not be ready yet. After starting, briefly poll `-O check`
(currently 5 seconds at 100ms intervals); otherwise it fails randomly.

### 4.4 FUSE-T Accepts `-o ro`

`read-only` appears in the mount table, writes return "Read-only file system", and reads work normally.
Read-only mode can be exposed directly as a connection option in Phase 2.

### 4.5 Masters Whose Socket File Is Deleted Leak Forever

`-O exit` can only reach the master through the socket. If the socket file is deleted first (crash, manual cleanup,
old-version logic), the master process can never exit gracefully. Now `SSHMaster.start` / `stop`
both scan for `/usr/bin/ssh -M ... <socketPath>` by command line and terminate such orphan processes.

### 4.6 Overwriting a Running Binary "Poisons" That Path

After directly overwriting an executable that is **currently being executed by a process** with `scp`/`cp`,
macOS sends SIGKILL on subsequent execs of that inode (exit 137), even if the file contents are completely correct
and `codesign` is fine. Copying to a new path and executing works normally.

Deployment was changed to: copy first to a temporary name in the same directory, then overwrite with `mv` (new inode).
See `Scripts/deploy-vm.sh`.

### 4.7 A Duplicate Mount Destroys the Old Connection Before Failing

In the early implementation, a second mount of the same connection would first delete the old socket and start a new
master, and only then fail at "mount point is not empty", interrupting the working connection. Now duplicate mounts
are rejected at the very beginning of the flow using RunState + process liveness checks.

## 5. Not Yet Covered

- **Full flow for password / keyboard-interactive authentication**: the core library already supports it (`ConnectionAuth`,
  askpass environment variables, `AskpassProtocol`), but the CLI has no askpass helper process and can only use
  key / agent. The **failure branch** of the password path was validated in Phase 0 with ControlMaster
  (when authentication fails, the master returns non-zero and sshfs is never started); the success branch must wait
  for the Phase 2 askpass server.
- **Unit tests**: the host has only CommandLineTools, with neither XCTest nor swift-testing,
  so `remotedrivectl selftest` is used instead; after installing Xcode, this should migrate to a formal test target.
- **Finder Eject coordination**: while sub-mounts are active, `hdiutil detach` reports Resource busy; this needs
  DiskArbitration in Phase 3 to intercept and disconnect sub-mounts first.
- **Automatic reconnect / sleep-wake**: `-o reconnect` has been validated to survive the transport process being killed;
  the timeout behavior of sshfs requests after sleep-wake and long network outages has not been tested yet.
- **Launch at login, menu bar UI**: belongs to Phase 2.

## 6. Reproducing in the VM

```bash
# Host: build and deploy (using rename to avoid the pitfall in §4.6)
Scripts/deploy-vm.sh macvm.host

# VM: run integration tests
scp Scripts/vm-phase1-test.sh macvm.host:/tmp/
ssh macvm.host 'bash /tmp/vm-phase1-test.sh'
```

Prerequisites: FUSE-T + sshfs installed, `~/.ssh/loopback` authorized, and the sparsebundle already created by
`remotedrivectl sparsebundle create`.
