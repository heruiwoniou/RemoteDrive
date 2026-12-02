# RemoteDrive Phased Implementation Plan

> Prerequisite: Phase 0 has been validated on a macOS 26.6.2 VM + FUSE-T 1.2.9 + sshfs 1.0.2. See `docs/phase-0-findings.md` for details.

## Phase 0 — Feasibility Validation (Completed)

**Goal**: Confirm that the sparsebundle + sshfs sub-mount product shape is viable, and map out the FUSE-T pitfalls.

Completed:

- [x] sparsebundle create/attach/detach
- [x] `RemoteDrive` appears automatically in Finder Locations
- [x] sshfs sub-mount + `-o nobrowse` does not appear in the Finder sidebar
- [x] Browse sub-mount contents in Finder
- [x] Clean unmount on SIGTERM, parent volume detach
- [x] Reconnect after disconnect (kill the SSH transport)
- [x] askpass host key/password prompts
- [x] ControlMaster pre-authentication + remote path pre-check
- [x] Recovering a stale mount with `umount -f`
- [x] Failure modes documented (auth failure / hang on bad path)

**Output**: `docs/phase-0-findings.md`, `docs/architecture.md`.

---

## Phase 1 — Core Library + CLI Validation Tool (Completed; password auth deferred to Phase 2)

**Goal**: Turn the Phase 0 scripts into a testable Swift core library, without any UI. Exercise the full lifecycle through the CLI.

**Actual deliverables** (file names differ slightly from the original plan):

```text
Package.swift
Sources/
  RemoteDriveCore/
    Paths.swift            Path constants; runtime directory contains no spaces
    Connection.swift       Connection model + validation
    ConnectionName.swift   Name sanitize / dedup
    ConnectionStore.swift  connections.json
    KnownHosts.swift       known_hosts / fingerprint validation
    AskpassProtocol.swift  askpass helper protocol
    ProcessRunner.swift    Subprocess execution + timeout
    MountTable.swift       getmntinfo bridging
    SparsebundleManager.swift
    SSHMaster.swift        ControlMaster + remote path pre-check
    SSHFSSession.swift     sshfs mount/unmount
    CleanupService.swift   Process/helper/stale master cleanup
    RunState.swift         Run state
  remotedrivectl/main.swift
Scripts/
  deploy-vm.sh
  vm-phase1-test.sh
```

**Acceptance criteria** (verified item by item in the VM; 26 integration tests all green):

- [x] CLI completes sparsebundle create → attach → key-auth mount → read/write → unmount → detach
- [x] Only `RemoteDrive` appears under `/Volumes`, sub-mounts use `nobrowse` (the Finder sidebar was already verified with AX in Phase 0)
- [x] sshfs is not launched on auth failure / unknown host key, and no hung process is produced
- [x] A bad remote path fails at the pre-check stage (about 1 second), and sshfs is not launched
- [x] After unmount there is no leftover sshfs / `go-nfsv4` / stale mount / socket / state
- [x] Reconnect: after killing the SSH transport the mount remains usable and reconnects automatically
- [x] Read-only mounts work on FUSE-T
- [x] Duplicate mounts are rejected without affecting existing connections
- [x] Logic self-check `remotedrivectl selftest` (a stand-in for XCTest: the host has no Xcode)

**Not done / carried over to later phases**:

- The success path for password / keyboard-interactive needs an askpass helper process → Phase 2
- A proper unit-test target (requires Xcode / XCTest or swift-testing) → set up in Phase 2
- Finder Eject coordination (DiskArbitration) → Phase 3

**Output**: [phase-1-cli.md](phase-1-cli.md).

**Risk review**:

- The `getmntinfo` bridging and `Process` timeout/signal handling are in place;
- FUSE-T hang cleanup is avoided at the source via ControlMaster pre-authentication + pre-checking the remote path;
- The real new pitfalls were spaces in paths, `-O check` writing to stderr, the `ssh -f` readiness race,
  and overwriting a running binary "poisoning" the path; all are recorded in phase-1-cli.md.

---

## Phase 2 — App MVP (In Progress)

**Goal**: A menu-bar app usable day to day.

**Deliverables**:

- Xcode project (or SwiftPM + a hand-rolled .app bundle script): `RemoteDrive.app`, non-sandboxed, Hardened Runtime.
- Menu-bar icon + menu:
  - Connection list (status dot: 「已连接」 (connected) / 「连接中」 (connecting) / 「错误」 (error) / 「未连接」 (disconnected))
  - Connect / Disconnect / Reveal in Finder / Copy Path
  - Open RemoteDrive in Finder
  - Disconnect All
  - Preferences…
  - Quit
- Main window:
  - Connection list + add/edit/delete
  - Add-connection form: name, host, port, user, remote path, auth method, read-only, auto-connect
  - Password entry (saved in Keychain)
  - Host-key confirmation sheet (fingerprint)
  - First-launch wizard: detect FUSE-T/sshfs, download and install the missing package in-app (manual download links as the offline fallback); create the sparsebundle
- Lifecycle: attach the sparsebundle on launch; unmount everything + detach on quit; `SMAppService` login item.
- Keychain read/write; error prompts; basic logging.

**Current progress** (see [phase-2-app.md](phase-2-app.md) for details):

- [x] `RemoteDrive.app` assembly script, ad-hoc signing, VM install
- [x] Menu bar + main window + connection editor + host key/password sheet
- [x] Password storage (Keychain for signed builds, 0600 file for ad-hoc builds), askpass helper, first-launch environment check
- [x] Attach on launch + auto-connect; unmount everything and detach on quit/SIGTERM (handed to `remotedrive-unmount` on quit)
- [x] `StaleStateReconciler` cleans up leftover mounts and state after a crash
- [x] Automatic leftover-mount cleanup: when a connection hits `staleMount`, clean up that mount point
  precisely and then reconnect; fall back to DiskArbitration when `umount` is refused (phase-2 §5.12)
- [x] XCTest / swift-testing (`swift test`, 216 tests)
- [x] Login item (`SMAppService`, the toggle on the preferences 「通用」 (General) page)
- [x] `~/.ssh/config` host-alias connections (GUI editor + `remotedrivectl --ssh-config` / `ssh-hosts`)
- [x] Preferences window (General / New Connection / Advanced pages, including opening the main window at launch)
- [ ] Remaining GUI acceptance items: menu-bar menu, Finder 「位置」 (Locations) sidebar (needs manual work or screen-recording permission), auto-launch after logout (needs manual work)

**Acceptance criteria**:

- On a fresh macOS user: launch RemoteDrive → the setup page downloads and installs FUSE-T and sshfs → add a connection → password auth → RemoteDrive appears in Finder Locations → the connection's directory can be browsed/read/written.
- After disconnecting, the subdirectory disappears from Finder; after quitting the app, the RemoteDrive volume disappears.
- Passwords never appear in any logs/JSON.
- An unknown host key triggers a confirmation; a changed key is rejected by default.
- After auto-launch at login, attach automatically + connect the connections marked for auto-connect.
- After a crash/force quit and restart, stale mounts can be cleaned up and recovered.

**Estimate**: 2–3 weeks.

**Dependencies**: Xcode (the current machine only has CommandLineTools; install Xcode or build on another machine).

---

## Phase 3 — Robustness

**Goal**: Bring edge cases up to production quality.

**Tasks**:

- Disconnect/wake supervisor: **Completed** (phase-2 §5.14)
  - `NWPathMonitor`
  - `NSWorkspace.didWakeNotification`
  - Periodic master `-O check`
  - Exponential-backoff reconnect
  - Watch for sshfs process exit and report status (previously, after sshfs exited it just silently became
    「未连接」 (disconnected), and the user had to manually click 「连接」 (Connect))
- Concurrent mount/unmount of multiple connections; serialized sparsebundle detach: **Completed** (attach/detach is
  serialized inside `SparsebundleManager` with a recursive lock; the `no mountable file systems` failure on
  concurrent attach is fixed, see phase-2 §5.15).
- Volume-name collision detection with a user prompt: **Completed** (phase-2 §5.16; `SetupStatus.volumeIssue`
  shows the conflicting volume on the setup page instead of silently attaching as "RemoteDrive 1").
- Mount-point-not-empty detection; rename rules; Unicode/space/long-name tests: **Completed** (non-empty mount
  points are refused by `MountEngine`/`SSHFSSession`; rename/collision rules live in `ConnectionName`; unit tests
  cover spaces, CJK/emoji, NFC normalization, and the 64-character limit).
- Eject coordination: **Completed (MVP+)** (phase-2 §5.15)
  - MVP: menu Disconnect All + error prompt;
  - Advanced: DiskArbitration approval + a Chinese dissenter; when sub-mounts exist it automatically disconnects
    all connections, so the user's next eject succeeds (`DADiskUnmount` is still used to clean up a failed
    `umount`, see phase-2 §5.12).
- Diagnostics: **Completed (MVP+)** (phase-2 §5.16)
  - `os.Logger` (supervisor) + size-based rotation for `unmount.log` (256 KB, two archives)
  - Copy Diagnostics (version, FUSE-T version, mount table, recent logs, redacted; pasteboard + 0600 file)
  - Error recovery suggestions: partial (the setup page names volume-name conflicts, and connection failures
    include the last sshfs log line)
- Read-only connections; verify `-o ro`: **Completed** (verified on the VM: the mount lists, `touch` fails with
  `Read-only file system`, and the helper command line contains `-r`; see phase-2 §4).
- Localization (Chinese/English): **Completed (MVP)** (phase-2 §5.17): system-language selection, English and
  Simplified Chinese string tables, localized statuses/alerts/preferences/editor and the Finder dissenter.
  Low-level mount-layer error details remain Chinese.
- Mount-point probing without readdir: **Completed** (phase-2 §5.18): a dead FUSE-T dentry that has left
  `getmntinfo` used to block `contentsOfDirectory` forever and strand one autoConnect connection at
  "Preparing disk image…"; `MountPointProbe` uses a bounded `rmdir` probe and recreates the directory.
- UI polish: menu-bar status, progress, cancel, error recovery: **Completed (MVP)** — status symbols and
  per-stage progress were already present; a busy row now offers "取消连接" ("Cancel Connection") (§5.19),
  and the setup page names volume conflicts while connection failures include the sshfs log tail.

**Acceptance criteria**:

- After unplugging the network / waking from sleep, connections recover within a reasonable time or produce a clear error.
- Clicking Cancel during connect cancels cleanly.
- Volume-name collisions, non-empty mount points, and insufficient permissions all have understandable prompts.
- Finder Eject no longer confuses users (at minimum prompt them to Disconnect All first; automatic handling is better).
- The diagnostics bundle does not contain passwords.

**Estimate**: 1–2 weeks.

---

## Phase 4 — Multi-Protocol Support (WebDAV, FTP, SFTP) (Completed)

**Goal**: A connection is no longer tied to SSH. The same app mounts WebDAV and FTP
servers and offers SFTP as a first-class protocol, while keeping the Finder
presentation unchanged: one `RemoteDrive` volume and one subdirectory per
connection.

**Design direction**:

- `Connection` gains a `protocol` field (`ssh`, `sftp`, `webdav`, `ftp`). Existing
  `connections.json` files decode as `ssh`, so no migration is needed.
- `MountEngine` becomes a router over per-protocol backends:
  - **SSH** — the existing sshfs + ControlMaster path, unchanged;
  - **SFTP** — the same sshfs transport, because sshfs itself speaks SFTP. The
    separate type exists so the editor says what the server offers. sshfs still
    runs the SSH backend's shell preflight (remote path check and `$HOME`
    expansion over the ControlMaster), so SFTP requires shell exec / a normal
    login shell; a server that only exposes the sftp subsystem is out of scope;
  - **WebDAV** — macOS's built-in NetFS stack (`NetFSMountURLAsync`, no new
    dependency), http and https, read-only option, and `nobrowse` so only
    `RemoteDrive` appears in Finder. `mount_webdav` cannot take in-memory
    credentials (the spike disqualified it; see phase-4-spike.md);
  - **FTP** — also the built-in NetFS stack, read-only. `mount_ftp` leaks the
    credential in `ftpfs_agent`'s argv and is disqualified; write support or
    FTPS would need a FUSE-based helper (rclone), which is a separate
    decision.
- Credentials: WebDAV and FTP secrets live in the Keychain and must never appear
  in argv, logs, `connections.json`, or the diagnostics report. `mount_webdav`
  and `mount_ftp` have undocumented credential routes (interactive prompt vs URL
  userinfo), so the first task is a spike that pins one down without `ps`
  exposure before any editor work.
- Quit and unmount: `RunState` records the backend. On quit the app still only
  stops its own processes and hands unmounting to `remotedrive-unmount`, which
  learns native WebDAV/FTP mounts (and rclone, if it is ever added). The
  sparsebundle, run-state, stale-mount and no-readdir rules stay as they are.
- Health and reconnect: the sshfs `isRunning` check becomes backend-specific.
  Native mounts are watched through `MountTable`, WebDAVFS may dismount itself
  when the server stops responding, and FTP has no keepalive; each backend needs
  its own detection, while `ReconnectPolicy` stays shared.

**Tasks**:

- [x] Protocol field in `Connection`, the connection editor and validation; the
      store round-trips old files unchanged.
- [x] Backend abstraction in `MountEngine`/`RunState`; routing tests; diagnostics
      name the protocol and the correct log.
- [x] SFTP as an explicit protocol over the existing sshfs transport; verify
      password, key and agent auth on a server that allows shell exec (sshfs's
      preflight runs a command over the ControlMaster), not a shell-less sftp-only
      server.
- [x] WebDAV backend: NetFS launch, https certificates through the
      system trust store, read-only mounts, `nobrowse`, unmount/reconnect, and a
      VM test against a local WebDAV server (read, write, quit cleanup).
- [x] FTP backend: NetFS launch (read-only), a plaintext warning in the
      editor, passive-mode defaults, and a VM test against a local FTP server.
- [x] Cross-protocol acceptance: status, reconnect and wake recovery, Copy
      Diagnostics without secrets, and localization of the new editor fields and
      errors.

**Acceptance criteria**:

- A user can add, edit and connect SSH, SFTP, WebDAV and FTP connections from the
  same editor; existing SSH connections keep working without changes.
- Each protocol mounts at `/Volumes/RemoteDrive/<name>`, is browsable, and
  supports writes where the protocol does (not for read-only FTP, and not for
  read-only connections).
- Finder still lists only `RemoteDrive`; `nobrowse` is verified for the native
  mounts.
- Quit leaves no sub-mounts or helper processes; relaunch auto-connects as today.
- No credential ever appears in argv, logs, JSON or the diagnostics report; FTP
  connections warn that the protocol is unencrypted.
- WebDAV and FTP have VM integration tests against local servers, including a
  server that is down during connect and during use.

**Risks / open points**:

- `mount_webdav` and `mount_ftp` are legacy filesystems. Their credential options
  are undocumented and FTP is read-only, so the spike must prove mount, browse,
  `nobrowse` and unmount on the VM before the editor is wired.
- Write support and FTPS for FTP would require rclone (MIT) as a guided-install
  dependency; decide only if read-only FTP proves insufficient.
- WebDAV lock/redirect semantics and FTP's lack of file locking can surprise
  users; the editor must not promise more than the mount can do.

**Estimate**: 3–4 weeks (spike, backends, UI, VM tests). **Status**: completed; the spike
([phase-4-spike.md](phase-4-spike.md)) settled the NetFS credential route and the async
cancel/poll behavior, so the estimate held. The design direction's `mount_webdav`/`mount_ftp`
wording was superseded by `NetFSMountURLAsync` (see phase-2 §5.25, §5.26).

**Dependencies**: none new for WebDAV/FTP/SFTP; the built-in filesystems ship with
macOS 13+.

---

## Release and Distribution (0.3.0 preview)

Packaging is no longer a numbered phase. The release process is documented in
[release.md](release.md), and the preview artifacts are tracked there.

Delivered: a universal arm64/x86_64 DMG with an `/Applications` shortcut,
SHA-256 checksum, uninstaller and bilingual First Launch note; `VERSION`-driven
versioning; a tag-triggered GitHub release workflow; the MIT license,
third-party notices, bilingual user docs and a privacy policy; an
upgrade-preservation test; a label-driven changelog; `Scripts/release.sh`
verifying the published DMG; and an in-app update check that opens the release
page.

Decisions of 2026-11-30:

- **Developer ID signing and notarization: deferred.** There is no Apple
  Developer Program certificate; the 0.x preview stays ad-hoc signed and macOS
  asks the user to allow the download. `Scripts/sign-and-notarize.sh` and the
  notarization steps stay ready for whenever the step is resumed.
- **Bundling FUSE-T/sshfs: not planned.** The guided install opens the official
  upstream packages, so FUSE-T's commercial-redistribution term and sshfs's
  GPL-2 do not apply to this DMG; dependencies stay user-installed.
- **Clean-VM matrix: reduced.** Verified on the development Mac (macOS 26.7,
  arm64); other macOS releases and Intel hardware are covered by user feedback,
  while CI proves the Intel slice builds.
- **In-place updates (Sparkle): deferred** with Developer ID signing; the update
  check keeps opening the release page.

---

## Phase 5 — Long-Term Evolution (Optional)

**Directions**:

1. **FSKit native filesystem**
   - A single `RemoteDrive` volume whose root dynamically aggregates every connection (SSH, WebDAV, FTP);
   - No dependency on FUSE-T/sparsebundle;
   - Requires a filesystem extension and the FSKit API; a lot of work, but the best experience.
2. **Connection sharing**
   - Multiple paths for the same host/user share one ControlMaster;
   - Fewer authentications and connections.
3. **Transfer management**
   - Upload/download progress, resumable transfers, conflict handling.
4. **Finder integration**
   - Custom icons, status badges, quick actions.
5. **Enterprise features**
   - SSH config import, jump host/ProxyJump, 2FA, certificate auth.

---

## Suggested Next Steps

Phase 4 is complete, so the next work is either a Phase 5 direction above (FSKit, a shared
ControlMaster, transfer progress) or the deferred release steps (Developer ID signing,
Sparkle). For any multi-protocol change, repeat the per-protocol VM round in
[maintenance.md](maintenance.md) §2 and keep the native and SSH lifecycle wording separate.
