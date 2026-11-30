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
- [x] XCTest / swift-testing (`swift test`, 173 tests)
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

## Phase 4 — Packaging and Distribution

**Goal**: An installer suitable for public release.

**In progress** (0.3.0-alpha developer preview): universal arm64/x86_64 build, `VERSION`-driven
versioning, `Scripts/build-dmg.sh` (now including the uninstaller), a tag-triggered GitHub release
workflow, MIT license, third-party notices, bilingual user-facing docs, a privacy policy, a
Developer ID signing/notarization script, a VM upgrade-preservation test, a label-driven changelog,
a release script that verifies the published DMG and an in-app update check (see `docs/release.md`).

**Tasks**:

- [ ] Developer ID certificate; sign the app/helper/bundled binaries individually; Hardened Runtime.
      **Deferred (decision, 2026-11-30)**: there is no Developer ID Application certificate (it needs
      an Apple Developer Program membership), and the 0.x preview stays ad-hoc signed. The scripts
      below are ready for whenever it is picked up.
- [ ] `notarytool` notarization + staple (wired into `Scripts/sign-and-notarize.sh`; deferred with
      the certificate).
- DMG or PKG:
  - [x] DMG with an `/Applications` shortcut, universal binary, SHA-256 checksum, uninstaller;
  - [ ] Option A: RemoteDrive.pkg bundles the FUSE-T/sshfs pkg and installs it in postinstall.
        **Not planned (decision, 2026-11-30)**: dependencies stay user-installed; the guided install
        is the only supported path.
  - [x] Option B: in-app guided download and install (phase-2 §5.23).
- [x] App icon: `swift Scripts/make-icon.swift` draws the menu-bar symbol's drive-and-link shape
      as `Resources/AppIcon.icns`; `Scripts/build-app.sh` ships it and `CFBundleIconFile` points at it.
- [x] FUSE-T license compliance — **resolved by policy (2026-11-30)**: the app never bundles or
      redistributes FUSE-T or sshfs, so neither FUSE-T's commercial-redistribution term nor sshfs's
      GPL-2 applies to our DMG; the guided install opens the official upstream packages and verifies
      their signature and SHA-256, and `THIRD_PARTY_NOTICES.md` states the position for both
      components. The users remain responsible for their own FUSE-T licence (free for personal use).
      Revisit if RemoteDrive itself is ever commercially distributed.
- [x] Update check: "检查更新…" ("Check for Updates…") in the menu and Settings, with an optional
      daily GitHub Releases request; the alert opens the release page. In-place installation
      (Sparkle 2) waits for Developer ID signing.
- [x] Uninstaller: `Scripts/uninstall.sh` quits the app, unmounts and detaches, removes the Login
      Item, logs and runtime state; `--purge` also deletes the connections, secrets, Keychain items
      and sparsebundle.
- [x] Privacy statement: `PRIVACY.md` / `PRIVACY.zh-CN.md` (no remote data collected; diagnostic
      logs stay local).
- [ ] Clean-VM test matrix: macOS 14/15/26, arm64 + Intel.
      **Reduced (decision, 2026-11-30)**: verified on the development Mac (macOS 26.7, arm64); other
      macOS releases and Intel hardware are covered by user feedback, while CI proves that the Intel
      slice builds.
- [x] Upgrade test: `Scripts/vm-upgrade-test.sh` checks that connections, secrets and autoConnect
      mounts survive a bundle swap; run it for every release.
- [x] Release tooling: `type/*` PR labels drive `Scripts/changelog.sh`; `Scripts/release.sh` runs the
      checks, commits the changelog, tags, waits for the workflow and verifies the DMG; the preview
      preamble is added by `Scripts/release-notes.sh`.

**Acceptance criteria** (as of the 2026-11-30 decisions):

- Clean macOS: double-click install → allow the ad-hoc build under Privacy & Security → admin
  authorization for FUSE-T and sshfs → first-launch wizard → successful mount.
- Ad-hoc preview: the DMG's `First Launch.txt` and the release preamble explain the gatekeeper
  prompt; no notarization is claimed. A notarized build is an acceptance criterion only if the
  Developer ID step is resumed.
- After uninstall there are no leftover LaunchAgent/Login Item/mounts.
- No component is redistributed: FUSE-T and sshfs are installed by the user from upstream
  (`THIRD_PARTY_NOTICES.md`).

**Estimate**: 1 week + time waiting for licenses/certificates.

---

## Phase 5 — Long-Term Evolution (Optional)

**Directions**:

1. **FSKit native filesystem**
   - A single `RemoteDrive` volume whose root dynamically aggregates multiple SSH connections;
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

1. Confirm before starting Phase 1:
   - FUSE-T license/distribution model;
   - Minimum macOS version;
   - Whether "non-sandboxed + outside the App Store distribution" is acceptable.
2. Set up the `RemoteDriveCore` Swift Package + `remotedrivectl`, productizing the Phase 0 scripts.
3. Run CLI integration tests on the VM; proceed to the SwiftUI App only after they pass.
