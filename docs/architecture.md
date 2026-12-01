# RemoteDrive Architecture Design

> Goal: provide a menu-bar app on macOS that mounts all SSH/SFTP remote directories under a single location in Finder called **RemoteDrive**. The Finder sidebar shows only one volume, `RemoteDrive`; all connections appear as subdirectories. WebDAV and FTP support landed in Phase 4 ([roadmap.md](roadmap.md)).

## 1. Product Constraints

- After installation, `RemoteDrive` must appear under 「位置」 (Locations) in the Finder sidebar.
- All connections must live at `/Volumes/RemoteDrive/<connection name>`.
- Connection subdirectories must not appear as standalone volumes in the Finder sidebar.
- Support password, SSH key, and keyboard-interactive authentication; passwords are stored in the Keychain.
- Support reconnect after disconnect, wake from sleep, and launch at login.
- The app cannot be distributed on the Mac App Store (it needs to launch an external `sshfs`, mount volumes, and be non-sandboxed).
- Target systems: macOS 13+ (`SMAppService`); arm64 first, Intel depending on FUSE-T support.

## 2. Key Decisions

| Decision | Choice | Rationale |
|---|---|---|
| Volume in Finder | APFS sparsebundle, volume name `RemoteDrive` | Regular users can create/mount it; appears automatically in Finder Locations; no root required; validated in Phase 0 |
| Sub-mount | sshfs + `-o nobrowse` | Sub-mounts do not enter Finder Locations; Finder can still browse them normally |
| Protocols | SSH and SFTP over sshfs; WebDAV and FTP over the NetFS stack | sshfs already speaks SFTP, but the shared SSH preflight needs shell exec; for native mounts macOS ships NetFS (`mount_webdav`/`mount_ftp` are disqualified by their credential handling) |
| FUSE backend | FUSE-T 1.2.9 (MVP) | kext-free, relatively simple to install; validated in Phase 0 |
| Authentication | SSH ControlMaster pre-authentication + sshfs reuse | FUSE-T sshfs hangs on authentication failure/bad paths; ControlMaster can fail cleanly |
| Runtime privileges | No root | Both sparsebundle and FUSE-T NFS mounts are user-level; only installing FUSE-T requires admin |
| Sandbox | Off | A sandbox cannot launch `/usr/local/bin/sshfs` or mount volumes |
| Distribution | Ad-hoc signed 0.x preview; Developer ID + notarization deferred (2026-11-30) | Non-sandboxed, so the App Store does not allow it; the preview has no Developer ID certificate (`docs/release.md` §6) |
| File Provider | Not adopted | Copy model, no POSIX mount, no shell — does not match SFTP semantics |
| FSKit | Future evolution | User-space file system on macOS 15.4+; can replace FUSE-T + sparsebundle, but a large amount of work |

## 3. Overall Architecture

```text
Finder
└── Locations
    └── RemoteDrive                    ← /Volumes/RemoteDrive (APFS sparsebundle)
        ├── server-a                   ← sshfs/FUSE-T NFS submount, nobrowse
        ├── server-b
        └── ...

RemoteDrive.app (menu bar + main window)
├── App/UI
│   ├── MenuBarController (NSStatusItem)
│   ├── ConnectionListView / ConnectionEditor (SwiftUI)
│   ├── PreferencesView / PreferencesModel (settings window: 通用 (General) / 新建连接 (New Connection) / 高级 (Advanced))
│   ├── Supervisor (ReachabilityMonitor: NWPathMonitor + wake notification)
│   ├── VolumeEjectCoordinator (DiskArbitration approval: Finder eject coordination)
│   ├── SetupWizard (FUSE-T/sshfs detection and install guidance)
│   └── HostKeySheet / Copy Diagnostics buttons (footer + menu)
├── Core (RemoteDriveCore)
│   ├── ConnectionStore          // connection metadata, JSON
│   ├── Preferences              // global preferences (UserDefaults pref.*), defaults for new connections
│   ├── CredentialStore          // Keychain
│   ├── SparsebundleManager      // hdiutil create/attach/detach
│   ├── VolumeMonitor            // getmntinfo / statfs
│   ├── HostKeyStore             // app-managed known_hosts + ssh-keyscan
│   ├── SSHMaster                // ssh -M -S -N -f
│   ├── SSHFSSession             // sshfs -f + ControlPath
│   ├── ConnectionSupervisor     // state machine, timeouts, reconnect
│   ├── ReconnectPolicy          // backoff table: 2/4/8/16/32/60 seconds, at most 6 attempts
│   ├── VolumeEjectPolicy        // eject approval decisions and copy
│   ├── CleanupService           // SIGTERM / umount -f / helper cleanup
│   ├── MountPointProbe          // bounded rmdir probe (never readdir a dead mount point)
│   ├── DiskArbitrationUnmount   // DADiskUnmount fallback when umount is refused (dedicated thread + timeout)
│   ├── Diagnostics              // support report (versions, mount table, log tails) + redaction
│   └── LogRotation              // size-based rotation for unmount.log
├── Resources                    // en.lproj / zh-Hans.lproj Localizable.strings (copied into the app bundle)
└── Helpers
    └── RemoteDriveAskpass       // SSH_ASKPASS helper
        ↕ Unix socket (0600, peer UID check)
        AskpassServer (in app)
```

### 3.1 Data Flow: Connect

```text
User clicks Connect
  → Supervisor.ensureSparsebundle()
  → HostKeyStore.preflight(host, port)        // ssh-keyscan + known_hosts
  → SSHMaster.start(connection)               // askpass/key, -M -S
  → master -O check
  → remote path preflight (test -d / test -w)
  → ensure mountpoint empty
  → SSHFSSession.start(ControlPath, BatchMode=yes, nobrowse, volname)
  → VolumeMonitor.waitForMount(mountpoint, timeout: 10s)
  → state = .mounted
```

### 3.2 Data Flow: Disconnect

```text
User clicks Disconnect
  → SSHFSSession.stop()          // SIGTERM sshfs, wait 5s
  → if still alive: SIGKILL sshfs
  → if helper remains: SIGTERM go-nfsv4 --volname <name>
  → if mount still present: umount -f <mountpoint>
  → SSHMaster.stop()             // ssh -S <sock> -O exit
  → remove empty mountpoint
  → state = .disconnected
```

### 3.3 Data Flow: Quitting the App

```text
Disconnect all connections (parallel, bounded)
  → detach sparsebundle (hdiutil detach /Volumes/RemoteDrive)
  → stop askpass server
  → stop login item? (no; login item stays registered)
```

## 4. Core Components

### 4.1 SparsebundleManager

Responsibilities:

- Create the sparsebundle on first launch: `~/Library/Application Support/RemoteDrive/RemoteDrive.sparsebundle`, APFS, volume name `RemoteDrive`, 1 GB cap.
- Attach at launch: `hdiutil attach <path> -noautoopen` (**without** `-nobrowse`).
- Parse the attach output and confirm that the mount point is exactly `/Volumes/RemoteDrive`.
- Detect volume name conflicts: if a volume with the same name already exists, `hdiutil` mounts it at `/Volumes/RemoteDrive 1`; in that case, detach and report `volumeNameConflict`.
- Detach on quit, and wait until all sub-mounts have finished unmounting.
- Write `.metadata_never_index` at the root to reduce Spotlight indexing; optionally `tmutil addexclusion`.

What it does not do: it does not store remote data in the sparsebundle; the sparsebundle only carries the mount-point directories and a small amount of metadata.

### 4.2 ConnectionStore

Connection model:

```swift
struct Connection: Codable, Identifiable, Sendable {
    let id: UUID
    var name: String                 // display name, also the Finder subdirectory name
    var host: String
    var sshConfigAlias: String?      // when set, connect using the host alias from ~/.ssh/config
    var port: Int                    // default 22
    var username: String
    var remotePath: String
    var auth: AuthMethod             // .password, .key(path), .keyboardInteractive, .agent, .sshConfig
    var readOnly: Bool
    var autoConnect: Bool
    var reconnect: Bool
    var serverAliveInterval: Int
    var createdAt: Date
    var updatedAt: Date
}
```

When `sshConfigAlias` is present, `host/port/username` are only display values resolved by `ssh -G`;
the alias itself is what actually gets connected (ProxyJump/Include handled by ssh), see
[phase-2-app.md §5.10](phase-2-app.md). The field is optional, so older `connections.json`
files need no migration.

Storage: `~/Library/Application Support/RemoteDrive/connections.json`, atomic writes (write a temp file + rename), file permissions 0600.

Name rules:

- Unicode NFC;
- Reject `/`, `:`, NUL; replace `/` and `:` with `-`;
- Strip leading/trailing whitespace and dots;
- Reject empty, `.`, `..`;
- Maximum 64 characters;
- Directory name deduplication: `name`, `name (2)`, `name (3)`;
- Renaming only changes the display name; if mounted, prompt the user to disconnect first.

### 4.3 CredentialStore

- Keychain service: `com.remotedrive.credentials`;
- account: `<connection-uuid>`; passwords and key passphrases are stored separately (`password` / `passphrase`);
- Use the login keychain (the compatibility path rather than the data protection keychain) so that launch at login works without the user present;
- Do not write passwords into JSON, logs, or crash reports;
- askpass holds the password in memory only briefly and zeroes the buffer after use.

### 4.4 HostKeyStore

- File: `~/Library/Application Support/RemoteDrive/known_hosts`, 0600;
- First connection: `ssh-keyscan -T 5 -p <port> <host>`, collecting RSA/ECDSA/ED25519;
- `ssh-keygen -lf` computes the SHA256 fingerprint;
- The UI shows host, port, key type, and fingerprint; after the user confirms, append them to known_hosts;
- Known host key change: red warning, rejected by default; offer 「替换并继续」 (Replace and Continue) but clearly warn about MITM risk;
- All subsequent `ssh`/`sshfs` use `StrictHostKeyChecking=yes` + that known_hosts;
- Note that entries use `host` for the default port 22 and `[host]:port` for non-22 ports.

### 4.5 SSHMaster

Launch command (password authentication example):

```text
ssh -M -S <socket> -N -f
    -p <port>
    -o ConnectTimeout=10
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=3
    -o ControlPersist=yes
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile=<app_known_hosts>
    -o PubkeyAuthentication=no
    -o PreferredAuthentications=password
    -o NumberOfPasswordPrompts=1
    <user>@<host>
```

Environment:

```text
DISPLAY=NONE
SSH_ASKPASS=<app>/Contents/Helpers/RemoteDriveAskpass
SSH_ASKPASS_REQUIRE=force
REMOTEDRIVE_ASKPASS_TOKEN=<random UUID>
```

key authentication:

```text
-i <key path>
-o IdentitiesOnly=yes
-o PreferredAuthentications=publickey
```

If the key has a passphrase, askpass receives `Enter passphrase for key '...':`, and the app looks up the corresponding Keychain entry by token and returns it.

master lifecycle:

- One master per connection (MVP); later, masters could be shared by `(host, port, user, auth identity)`;
- `ControlPersist=yes` keeps the master alive after the last session ends;
- On disconnect, explicitly run `ssh -S <socket> -O exit <user>@<host>`;
- On quit, exit all masters.

### 4.6 SSHFSSession

Launch command:

```text
/usr/local/bin/sshfs -f
    -o ControlPath=<socket>
    -o ControlMaster=no
    -o BatchMode=yes
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile=<app_known_hosts>
    -o nobrowse
    -o volname=<name>
    -o reconnect
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=3
    <user>@<host>:<remotePath>
    /Volumes/RemoteDrive/<name>
```

Key points:

- **Do not pass authentication options** to sshfs; authentication is handled by the master;
- `BatchMode=yes` ensures sshfs never attempts interaction;
- `-f` keeps sshfs in the foreground, and the app holds its lifecycle via `Process`;
- Redirect stderr to the log pipe to preserve error messages;
- No shell is used; argv is passed directly via `Process.arguments`;
- If FUSE-T is missing or sshfs does not exist, return `fuseMissing`/`sshfsMissing` before launching.
- An SFTP connection reuses this backend and the same sshfs session unchanged. The
  preflight that expands `~` and checks the remote directory runs a command through the
  ControlMaster, so SFTP requires shell exec / a normal login shell; a server that only
  exposes the sftp subsystem is not supported.

### 4.7 VolumeMonitor / Readiness Detection

- Use `getmntinfo` (or `statfs`) to read the mount table;
- Compare the normalized `f_mntonname` with `/Volumes/RemoteDrive/<name>`;
- Do not parse the text output of the `mount` command (spaces/escaping are unreliable);
- Poll interval 100 ms, timeout 10 s;
- After the mount appears, do one lightweight `opendir`/`readdir` check on a background queue with a timeout, to avoid a stale mount blocking the main thread;
- If it times out: enter the cleanup flow and report `mountTimeout`.

### 4.8 CleanupService

Fixed order:

1. `SIGTERM` sshfs;
2. Wait up to 5 seconds;
3. If still alive, `SIGKILL` sshfs;
4. Find `go-nfsv4 --volname <name>` (match by token, so the `-r` of a read-only mount in between still matches), `SIGTERM`;
5. If that mount point is still in the mount table, run `/sbin/umount -f <mountpoint>`;
6. When `umount` is refused (returns EPERM on a dead mount), fall back to DiskArbitration's `DADiskUnmount(force)`,
   with `diskarbitrationd` unmounting with privileges; run this call on a separate thread with a timeout, and do not call
   Foundation APIs that `stat` inside it (`URL(fileURLWithPath:)` blocks forever on a dead mount);
7. `ssh -S <socket> -O exit`;
8. Remove the empty mount point directory: run `rmdir(2)` on a background queue and wait at most 3 seconds (dedupe by path). On a dead mount,
   `rmdir` itself may also block inside the kernel, so it must not be called synchronously.

Notes:

- Do not send SIGKILL to `go-nfsv4` (it causes a stale NFS mount);
- The exiting helper is serialized with a new instance: before each destructive step the helper re-reads `app.pid` and aborts
  if it finds another live instance (`aborted=newer-instance`); at launch the app first waits for the old helper to exit (up to 15 seconds) before attach/mount; - `diskutil unmount force` is only a last resort and must run in the background/with a timeout; in Phase 0 it once got stuck in the `U` state on a stale mount;
- The cleanup flow itself must be reentrant and idempotent.

### 4.9 ConnectionSupervisor

State machine:

```text
.disconnected
  → .preflighting     // sparsebundle, host key, master, path
  → .mounting         // sshfs launch
  → .mounted
  → .unmounting
  → .disconnected

Failure at any stage → .failed(reason) → cleanup → .disconnected
```

Error types:

```swift
enum ConnectionError: Error {
    case fuseMissing
    case sshfsMissing
    case sparsebundleUnavailable
    case volumeNameConflict
    case hostKeyUnknown(HostKeyInfo)
    case hostKeyChanged(HostKeyInfo)
    case authenticationFailed
    case remotePathMissing(String)
    case remotePathNotWritable(String)
    case mountTimeout
    case mountpointNotEmpty(String)
    case staleMount(String)
    case sshMasterFailed(Int32, String)
    case sshfsFailed(Int32, String)
}
```

Reconnect policy (implemented; details in phase-2 §5.14):

- `desired: Set<UUID>` records the connections the user wants mounted; entries are removed on manual disconnect, rejected host key, or app quit,
  and all automatic recovery only operates on this set;
- `NWPathMonitor` fires when the network returns to `.satisfied`; `NSWorkspace.didWakeNotification` listens for wake;
  both share a 2-second debounce;
- Periodic (30 s) health check: `engine.isRunning` for sshfs; `ssh -S <socket> -O check` for the master
  (background thread; the master is rebuilt only after two consecutive failed checks);
- An sshfs exit (not user-initiated) is reported immediately, with the last line of the sshfs log;
- Exponential backoff 2/4/8/16/32/60 seconds, at most 6 attempts (`ReconnectPolicy`); manual connects and system-recovery events
  reset the budget;
- If a retry hits `.staleMount`, do a targeted cleanup first (`clearLeftoverMount`, 20-second window), then reconnect;
- No automatic reconnect after the user disconnects manually.

### 4.10 AskpassServer / RemoteDriveAskpass

- At app launch, listen on `~/Library/Application Support/RemoteDrive/askpass.sock`, permissions 0600;
- The helper is invoked by OpenSSH via `SSH_ASKPASS`, with the prompt as the argument;
- The helper reads `REMOTEDRIVE_ASKPASS_TOKEN` and the socket path from the environment;
- Protocol (fixed width, avoiding the 64-bit length bug of the original sshfs-gui):

```text
helper → app:  magic "RDAP" (4) | version (1) | tokenLen (2, BE) | token | promptLen (4, BE) | promptUTF8
app → helper:  status (1) | secretLen (4, BE) | secretUTF8
```

- The app uses `getpeereid` to verify that the peer UID matches the current user;
- Timeout 60 s; user cancel returns status=1;
- The helper writes the secret to stdout and then immediately zeroes memory;
- Only passwords/passphrase are supported; host keys are preflighted by HostKeyStore and do not go through askpass.

## 5. Finder and Volume Management

### 5.1 Why a Sparsebundle

- Finder's 「位置」 only shows volumes; ordinary directories do not appear.
- File Provider's `~/Library/CloudStorage` domain is unsuitable for SFTP: copy model, opaque IDs, no POSIX, no shell.
- A sparsebundle is a user-level mountable APFS volume, and the volume name is the Finder display name.
- Sub-mounts are hidden with `nobrowse`, so Finder sees only the parent volume.

### 5.2 Volume Name Conflicts

If the system already has a `RemoteDrive` volume:

- `hdiutil attach` may mount it at `/Volumes/RemoteDrive 1`;
- The app detects that the actual mount point ≠ `/Volumes/RemoteDrive`, detaches immediately, and reports an error;
- Prompt the user to eject the same-named volume and retry;
- Do not use a random volume name, because the product requires a fixed name.

### 5.3 Eject Behavior

- While sub-mounts are active, Finder's Eject fails (Resource busy);
- Implemented (phase-2 §5.15): `VolumeEjectCoordinator` registers DiskArbitration's
  unmount/eject approval. When the parent volume still has sub-mounts, it returns a dissenter (in Chinese) and makes the app automatically 「全部断开」 (Disconnect All);
  on the user's second eject attempt the sub-mounts are already cleared, the approval passes, and the volume unmounts/ejects normally;
- On quit, the app always unmounts the sub-mounts first and then detaches the parent volume (the coordinator is deactivated before the helper starts).

### 5.4 Mount Point Directories

- On connect, create `/Volumes/RemoteDrive/<name>` with permissions 0700;
- If the directory already exists and is non-empty (ignoring `.DS_Store`), refuse to mount and show a prompt;
- After disconnect, delete the directory if it is empty; if the user put local files in it, keep it and warn;
- Do not mount into a hidden directory (the connection name would be invisible), and do not use UUID directory names.

## 6. Security Design

- **Ad-hoc signed 0.x preview**; Developer ID signing and notarization are deferred (`docs/release.md` §6). A stable build signs the app, the askpass helper and any bundled binaries individually.
- **No root at runtime**; only installing FUSE-T/sshfs requires admin.
- **Keychain** stores passwords/passphrase; never written to JSON/logs.
- **known_hosts is app-managed**; `StrictHostKeyChecking=yes` by default; host key changes are rejected by default.
- **argv never goes through a shell**; escape remote paths with strict POSIX single quotes before passing them to `ssh`, or use an SFTP stat preflight.
- **askpass socket** 0600 + peer UID check + random token.
- **Log redaction**: never log passwords, passphrases, or key contents; host/user may optionally be redacted.
- **FUSE mount options**: FUSE-T already includes `nodev,nosuid`; do not enable `allow_other`.
- **Read-only mode**: a connection can be marked read-only; on the sshfs side consider `-o ro` (FUSE-T support needs verification).

## 7. Packaging and Distribution

### 7.1 Runtime Dependencies

FUSE-T is a system-level dependency:

- `/Library/Application Support/fuse-t/`
- `/Library/Frameworks/fuse_t.framework`
- `/usr/local/bin/sshfs`

Two MVP options:

1. **Guided installation**: the app detects what is missing, shows the setup wizard, downloads/opens the official pkg, and the user enters the admin password. Simple to implement, but a mediocre experience.
2. **Unified installer**: RemoteDrive.pkg bundles the FUSE-T + sshfs pkg, and postinstall invokes `installer`; one admin authorization completes everything. Best experience, but requires handling FUSE-T licensing and nested pkgs.

Recommendation: do 1 for the MVP; bundling (2) was decided against on 2026-11-30
(`docs/release.md` §6), because dependencies stay user-installed.

### 7.2 FUSE-T License

- FUSE-T is free for non-commercial use; commercial distribution requires a commercial license.
- If RemoteDrive is distributed commercially (paid/closed source), you must purchase a FUSE-T commercial license, or bundle it where the license permits.
- macFUSE is the fallback (kext, free, high installation friction); FSKit is the long-term solution.

### 7.3 Notarization

- `codesign --deep` is not acceptable; sign the app, helper, and framework individually;
- `notarytool submit --wait`;
- staple;
- The DMG/PKG must also be signed;
- Test install/uninstall/upgrade on a clean macOS VM.

## 8. Testing Strategy

### 8.1 Unit Tests

- connection name sanitize / deduplication;
- known_hosts parsing (default port vs non-default port);
- askpass protocol encoding/decoding;
- mount table parsing (via a wrapper over `getmntinfo`, not text-dependent);
- state machine transitions;
- Keychain read/write (using a test service, never touching real credentials).

### 8.2 Integration Tests (macOS VM)

- sparsebundle create/attach/detach;
- Finder Locations appearing/disappearing (agent-desktop AX verification);
- sshfs sub-mount + nobrowse;
- SIGTERM unmount;
- authentication failure (master preflight) does not cause an sshfs hang;
- bad remote path preflight;
- reconnect after disconnect;
- recovering from a stale mount via `umount -f`;
- volume name conflict;
- names with spaces/Unicode;
- sleep/wake (can be simulated in the VM).

### 8.3 UI Tests

- agent-desktop drives Finder and System Settings;
- menu-bar status, connect/disconnect, error dialogs;
- first-launch wizard.

## 9. Risks and Alternatives

| Risk | Impact | Mitigation |
|---|---|---|
| FUSE-T hangs on failure | Connections hang, UI freezes | ControlMaster preflight + readiness timeout + forced cleanup |
| FUSE-T license | Commercial distribution blocked | Buy a commercial license / macFUSE / FSKit |
| macOS updates break FUSE-T | Compatibility | Version detection, CI VM matrix, quick dependency upgrades |
| Volume name conflict | Mounts at the wrong path | Validate after attach; error on conflict |
| Finder Eject fails | User confusion | Disconnect All + DiskArbitration later |
| stale NFS mount | Access hangs | Avoid SIGKILL on the helper; `umount -f` with a timeout fallback |
| Password authentication interaction | Launch at login cannot unlock automatically | At login, only auto-connect key-based/already-authorized credentials; password connections can be deferred |
| Non-sandboxed distribution | Cannot ship on the App Store (MAS) | Ad-hoc signed preview; Developer ID + notarization deferred (`docs/release.md` §6) |
| Intel support | FUSE-T/dependency compatibility | arm64 first, verify later |

### Alternative: FSKit

FSKit on macOS 15.4+ allows user-space file system extensions and can create real volumes, no longer requiring the FUSE-T + sparsebundle combination. Long term, "aggregating multiple SSH connections" could be implemented as a single FSKit file system:

- One volume `RemoteDrive`, with connections listed dynamically at the root;
- Each connection is a subtree;
- Finder sees only one volume, and Eject behavior is natural;
- No dependency on FUSE-T and no sparsebundle;
- But it requires a file system extension, the FSKit API, and possibly App Store/notarization restrictions — a large amount of work.

Not adopted in the MVP; it is the direction for Phase 5.

## 10. Open Decisions

1. **FUSE-T licensing and distribution**: commercial license? Unified installer or guided installation?
2. **Minimum system version**: macOS 13 / 14 / 15?
3. **Whether to support macFUSE as a fallback**: it would increase the test matrix and installation complexity.
4. **Default behavior for launch at login**: auto-connect everything, or only key-authenticated connections / those marked autoConnect?
5. **Volume name conflict policy**: always error, or allow `RemoteDrive 2` with a prompt? (The product requires a fixed name; erroring is recommended.)
6. **Depth of Eject interception**: does the MVP only do Disconnect All, or bring in DiskArbitration already in Phase 2?
7. **UI language**: Chinese-first with English in sync, or English first?
8. **Whether to include built-in SSH key management**: only select existing keys, or also generate/import keys and install them on the remote?
