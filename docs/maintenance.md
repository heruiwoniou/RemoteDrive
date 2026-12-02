# Maintenance and Updates

An operations manual for future maintainers: how to build, how to verify, which invariants must not be broken,
and where to look first when something goes wrong.
The per-phase design and pitfall notes live in [phase-0](phase-0-findings.md) / [phase-1](phase-1-cli.md) /
[phase-2](phase-2-app.md); this document keeps only the information needed "when you are about to touch something today".

## 1. Common Commands

```bash
swift build                     # All targets (Core, CLI, App, askpass, unmount helper)
swift test                      # swift-testing unit tests (currently 228)

Scripts/build-app.sh            # Assemble build/RemoteDrive.app (ad-hoc signed)
Scripts/build-dmg.sh            # Universal DMG + SHA-256 (SKIP_BUILD=1 to package the current app)
swift Scripts/make-icon.swift   # Regenerate Resources/AppIcon.icns (committed; no build dependency)
Scripts/changelog.sh            # Generate/check CHANGELOG entries from merged PRs and type/* labels
Scripts/release.sh              # Prepare and publish a release (see docs/release.md)
Scripts/release-notes.sh        # Prepend the preview preamble to a GitHub release
Scripts/sign-and-notarize.sh    # Developer ID signing + notarization (needs a certificate)
Scripts/uninstall.sh            # Uninstall from this Mac (--purge also deletes data)
Scripts/install-vm-app.sh       # Build and install to the test VM, ~ /Applications/RemoteDrive.app
Scripts/deploy-vm.sh            # Build and install the CLI + both helpers to the VM's ~/bin

swift run remotedrivectl doctor
swift run remotedrivectl mount --name dev --ssh-config dev --path ~/
swift run remotedrivectl unmount dev
swift run remotedrivectl ssh-hosts
```

VM (`macvm.host`, macOS 26 + FUSE-T 1.2.9 + sshfs 1.0.2):

```bash
ssh macvm.host 'open ~/Applications/RemoteDrive.app'                 # Launch the app
ssh macvm.host 'pkill -TERM -f "RemoteDrive.app/Contents/MacOS/RemoteDrive"'  # Normal quit cleanup
scp -q Scripts/vm-quit-test.sh macvm.host:bin/ && ssh macvm.host '~/bin/vm-quit-test.sh 3'
scp -q Scripts/vm-upgrade-test.sh macvm.host:bin/ && ssh macvm.host '~/bin/vm-upgrade-test.sh --new-app ~/RemoteDrive.new.app'
ssh macvm.host '~/bin/remotedrive-unmount --all --detach'            # Repair when the app is not running
```

GUI automation uses `~/bin/agent-desktop/agent-desktop` in the VM (the AX tree); add `--headed` when real
keyboard input is needed. `set-value` does not necessarily commit the binding for a SwiftUI TextField, so verify
changes with real input.

## 2. Minimum Verification After Every Change

1. `swift build` + `swift test`.
2. `Scripts/install-vm-app.sh`, launch the app, and confirm all autoConnect connections become 「已连接」 (connected).
3. At least one "quit → relaunch" round: after quitting there must be no leftover sub-mounts under
   `/Volumes/RemoteDrive/` and the volume must be detached; after relaunching everything reconnects automatically
   (`Scripts/vm-quit-test.sh` covers this one: it first counts the autoConnect connections in `connections.json`
   and only exits after **all** sub-mounts have appeared).
4. When you touch mount/cleanup/helper code, you **must** run through it again with a read-only connection: the
   helper command line for read-only mounts includes `-r`, and historically failing to match it left dead mounts
   behind (see phase-2 §5.12). `home.host` (read-only, autoConnect) is kept in the VM precisely for this regression.
5. When you touch CLI arguments or the core mount flow, run `Scripts/vm-phase1-test.sh` (35 integration tests).
   When you touch a native backend, also run the matching `Scripts/vm-phase4-webdav-test.sh` or
   `Scripts/vm-phase4-ftp-test.sh` (local server, `nobrowse`, read-only, credential absence and unmount).
6. When you touch preferences/launch behavior: change the defaults once and confirm they are written to
   `defaults read com.remotedrive.app`, and that a new connection is pre-filled with the new defaults; turn off
   「启动时打开主窗口」 (Open main window at launch), relaunch, and confirm no window appears, then use
   `open RemoteDrive.app` to confirm the window comes back. Before running the quit test, close any Finder window
   browsing RemoteDrive; otherwise cleanup falls back to DiskArbitration, which may take longer than the script's
   wait window.
7. When you touch the disconnect/wake supervisor: `kill -TERM` an sshfs and confirm the status shows the disconnect
   reason, the leftover mount is cleaned up, and it re-mounts within ~20 seconds; `kill` a ControlMaster and confirm
   the whole session is rebuilt after about two ticks (60 seconds); then disconnect once manually from the menu bar
   and confirm there is no automatic reconnect within 30 seconds; finally run `Scripts/vm-quit-test.sh 3`.
8. When you touch eject coordination: with connections present, `diskutil unmount /Volumes/RemoteDrive` should
   return the Chinese dissenter and automatically disconnect all connections; running it again after the sub-mounts
   are cleared should succeed (`diskutil eject` ejects the whole disk). Then use the menu 「全部连接」 (Connect All)
   to confirm it can re-attach and mount, and finally run `Scripts/vm-quit-test.sh 3` (the helper's detach must not
   be blocked by its own approval).
9. Before a release, run `Scripts/vm-upgrade-test.sh --new-app <bundle>` with the previous build already installed:
   connections, `secrets/` files and autoConnect mounts must survive the swap. After uninstalling, confirm the
   app, login item, mounts and runtime state are gone; `--purge` must also remove `~/Library/Application Support/RemoteDrive`.
10. When you touch update checking: `swift test` covers tag ordering and feed parsing; on the VM, use
   「检查更新…」 (Check for Updates…) and confirm it reports the newest GitHub release or "已是最新版本"
   (up to date), then turn off 「自动检查更新」 (automatically check for updates) and confirm no request is
   made on the next launch. The check must never download or install by itself.

## 3. Invariants (Do Not Break When Changing Things)

**Quit cleanup**

- Quitting from within the app does only two things: kill sshfs and stop the corresponding FUSE-T helper;
  **do not `umount` inside the app**. The actual unmount/volume detach is handed to `remotedrive-unmount`
  (same session, no `SETSID`, see phase-2 §5.6).
- When unmounting fails, **keep the run state**: it associates the mount point with the connection so the next
  launch can retry per connection instead of treating the mount as an orphan.
- Only delete the mount-point directory and clear the run state when "the mount point is no longer in the mount table".
- After force-cleaning the master, delete the `*.sock` files in the run directory: a quit can happen in the window
  where "the master has started but the state has not been written", leaving the socket until the next launch.
  This cleanup only runs when no newer instance is running.
- The old helper and the new instance must be serialized: on launch the app first calls
  `CleanupService.waitForUnmountHelper` (at most 15 seconds); before each unmount/cleanup/detach step the helper
  re-reads `app.pid` via `abortCheck` and aborts if another instance has registered (log `aborted=newer-instance`).
  Otherwise the old helper would unmount the mounts the new instance just attached and detach the volume.
- SIGTERM/SIGINT/SIGHUP must be handled while a modal alert is up: a main-queue `DispatchSourceSignal` and
  `NSApp.terminate` are both deferred by `NSAlert.runModal`/`NSOpenPanel`. The POSIX handler only writes to a
  self-pipe; a `CFFileDescriptor` run-loop source registered in the default, common and
  `NSModalPanelRunLoopMode` modes performs the shutdown (phase-2 §5.22). Do not go back to a main-queue
  dispatch source or a polling timer.

**Dead mounts**

- Any filesystem call on a dead mount can block forever. Only use `MountTable` (`getmntinfo`) to decide
  "is something mounted"; do not use `FileManager.fileExists`, `contentsOfDirectory`,
  `URL(fileURLWithPath:)`, `URL.standardizedFileURL` — they all `stat`.
- A FUSE-T mount can disappear from `getmntinfo` while the kernel still routes lookups for its mount-point
  directory to the dead filesystem; `getmntinfo` alone is therefore not enough before touching the path.
  Use `MountPointProbe.inspect` (phase-2 §5.18): it probes with a bounded `rmdir(2)` (`.ready` / `.nonEmpty` /
  `.blocked`), tolerates `.DS_Store`/`.fseventsd`, and allows one in-flight probe per path. It also removes an
  empty stale directory, so the caller recreates it with `mkdir(..., 0700)`. Do not replace it with readdir.
- Delete empty mount-point directories with `rmdir(2)` (`CleanupService.removeMountPointIfEmpty`): it does not read
  the directory and returns `ENOTEMPTY` when it is non-empty. Enumerating with `FileManager` would hang the helper
  on a dead mount.
  But `rmdir` itself can also block forever in the kernel (the dead mount's dentry has already disappeared while
  `mount` still has an entry), so it runs on a background queue and waits at most 3 seconds, with only one in-flight
  call allowed per path. Do not change it back to a synchronous call.
- When you need to pass a path to the system, use `CFURLCreateWithFileSystemPath` (that is how the DiskArbitration
  path does it).
- When `umount -f` is refused (EPERM), fall back to `DiskArbitrationUnmount` (`DADiskUnmount` + force). It must run
  on a dedicated thread with a timeout, and only one in-flight attempt is allowed per mount point. The callback can
  arrive long after the caller's 8-second timeout (a NetFS unmount took ~90 seconds on the VM), so its context is
  passed with `Unmanaged.passRetained` and released with `takeRetainedValue`; passing it unretained crashed the
  helper with EXC_BAD_ACCESS once the callback outlived the worker. Do not "simplify" that back.
- Native NetFS mounts get a 120-second unmount retry budget (`StaleStateReconciler.nativeUnmountRetrySeconds`)
  instead of the short SSH/FUSE-T budget: until the async `NetFSMountURLAsync` request completes (~90 seconds after
  the mount appears) the kernel refuses `umount -f` with EBUSY, so a quit right after a native mount must keep
  retrying or it leaves the sub-mount and volume behind. For an orphan mount, WebDAV is identified by the `webdav`
  fstype; NetFS FTP reports `nfs` (the same as FUSE-T sshfs sub-mounts), so FTP is identified by an `ftp://` mount
  source with no sshfs owner. Never match `nfs` alone (`docs/phase-4-spike.md` §4.2).
- `MountEngine.unmount()` may remove the run state and mount point only on a confirmed unmount. When there is no
  backend — which is exactly the state left by a failed unmount — keep them while the mount point is still in
  `MountTable`; "no backend" must not be treated as success.
- A native run state whose `supervisorPID` is the current process is a leftover from this process's failed
  unmount, not another instance. `MountEngine.liveOwner` treats it as stale so reconnect reaches the stale-mount
  recovery (`MountPointProbe` → `staleMount` → `clearLeftoverMount`); SSH liveness still comes from `sshfsPID`.
- Uninterruptible kernel calls cannot be time-limited from inside the process, so `remotedrive-unmount` has a
  watchdog: on timeout it logs and calls `_exit(1)`, leaving no zombie helper. The budget is not fixed —
  `StaleStateReconciler.helperWatchdogSeconds(nativeStateCount:)` gives 180 seconds plus one 120-second native
  budget per additional native state, because native states are unmounted one after another and a fixed 180
  seconds could kill the sweep mid-way (issue #27). Keep it derived from those two constants, not hard-coded.

**FUSE-T helper identification**

- A read-only mount's command line is `<helper> --volname <name> -r --dontbrowse=true <mountpoint>`, so
  `CleanupService.findHelperPID` token-matches `--volname <name>` and does not require `--dontbrowse` to follow
  immediately. Read `Tests/RemoteDriveCoreTests/CleanupServiceTests.swift` before changing this.
- Diagnostic command: `ps -axo pid,command | grep -- "--dontbrowse=true"`.

**SSH layer**

- In `~/.ssh/config` alias mode, the alias is passed through as-is as the destination for ssh/sshfs; do not also
  pass `-p` / `UserKnownHostsFile`, or HostName/Port/ProxyJump will be overridden.
- A remote path `~` is expanded by the authenticated ControlMaster running `printf '%s' "$HOME"` (neither
  sftp-server nor quoted pre-check commands expand `~`); `~user` is rejected outright.
- Runtime paths (ControlPath, known_hosts, socket) must not contain spaces; FUSE/OpenSSH option parsing breaks.
  `ConnectionName.sanitize` enforces this by replacing whitespace runs with `-` and by precomposing to NFC, so
  `isSafe` can stay a strict "sanitize is a no-op" check. Do not relax it to only trim the ends.
- askpass is wired to ssh through the `SSH_ASKPASS` / `SSH_ASKPASS_REQUIRE=force` / `DISPLAY` /
  `REMOTEDRIVE_ASKPASS_*` variables (all other environment variables are inherited as usual); ssh uses `getpwuid`
  to find the home directory and does not depend on `HOME`.
- A GUI app launched from launchd **has no `SSH_AUTH_SOCK`**, so `.agent` authentication is unavailable inside the
  app; passwords/passphrases must go through askpass.

**Protocol backends** (phase-2 §5.25, §5.26)

- `MountEngine` only routes; every protocol-specific step lives in a `MountBackend`
  (`SSHMountBackend`, `WebDAVBackend`, `FTPBackend`). Do not add protocol branches to the engine's
  mount prologue.
- `MountBackend.unmount()` returns `Bool` (true = the mount point is gone). `MountEngine.unmount()` removes
  the run state and mount point only on true; a false result keeps both so the next launch retries.
  The fake backend in tests carries the same contract.
- `MountEngine.isRunning` means "the backend is still there": the sshfs process for `.ssh`/`.sftp`,
  the mount-table entry for `.webdav`/`.ftp`. `masterIsRunning`/`transportIsAlive` is an SSH-only
  probe; the health check must not call it for native connections.
- Native mounts have no pid and no helper. On quit `prepareForQuit` is a no-op; the app does not
  `umount` them, and `remotedrive-unmount` owns teardown just like SSH sub-mounts. A native run
  state is alive when its supervisor process runs and its mount point is in `MountTable`.
- WebDAV credentials reach NetFS as in-memory `CFString` arguments; FTP needs them in the
  `urlWithCredential` userinfo passed straight to NetFS, and that URL must never be logged. The
  stored `url` stays clean. The credential is never in argv, `connections.json`, a log, or the
  diagnostics report.
- Both native mounts set `MNT_DONTBROWSE`, so Finder lists only `RemoteDrive`. FTP always adds
  `MNT_RDONLY`; validation also rejects a writable FTP connection.
- NetFS's completion block can lag ~90 seconds. `NetFSClient` waits `MountRequest.timeout` (from
  `MountEngine.mount(mountTimeout:)` / `--timeout`, default 15 s), polls `MountTable` between
  completion checks, and cancels at the deadline; never wait synchronously for the callback on the
  main thread. The queue passed to `NetFSMountURLAsync` must be process-lifetime
  (`NetFSClient.completionQueue`): NetFS keeps that pointer and dispatches the delayed completion
  onto it, so a per-call queue is freed when `mount` returns at `.appeared` and the app dies with
  `EXC_ARM_DA_ALIGN` in `__NAConnectToServerStart_block_invoke` (docs §5.30). NetFS copies the
  option dictionaries and the block; only the queue needs the longer lifetime.
- An untrusted HTTPS certificate is refused by `TLSTrust.verifySystemTrust` before NetFS is called
  (`WebDAVBackend` runs it only for `https`). Never hand NetFS a certificate the system does not
  trust: it ignores `kNAUIOptionNoUI`, spawns `webdav_cert_ui`, and a click there accepts the
  certificate for later mounts. The preflight must keep passing every non-certificate outcome
  (refused connection, timeout, 401/404) through to NetFS.
- `SetupStatus.canContinueWithoutSSHDependencies` is the first-launch escape hatch: with the volume
  ready and only FUSE-T/sshfs missing, the setup page offers 「继续（无需 SSH）」 and the main window
  opens for WebDAV/FTP. Never gate native connections on the SSH pair.
- `StaleStateReconciler.protectedMountPaths` re-reads the run-state directory immediately before the
  orphan sweep. Native states have no sshfs owner, so a live supervisor (or a live owner backed by a
  mount-table entry) must make the state known; otherwise a fresh native mount created during a
  relaunch is swept away.
- Diagnostics include `<name>-webdav.log` and `<name>-ftp.log` for the matching connection. The
  URL redaction excludes `/` from the userinfo groups so `host:port/path@something` survives.

**Disconnect/wake supervisor** (phase-2 §5.14)

- `desired: Set<UUID>` is the single source of truth for "what the user wants mounted": `connect` adds, while
  `disconnect`, host-key rejection, and `shutdown` remove. All automatic recovery (reconnect, network recovery,
  wake) only touches connections in `desired` — a manually disconnected connection must not be brought back by a
  wake or health check.
- Backoff is bounded: `ReconnectPolicy` uses fixed 2/4/8/16/32/60 seconds, at most 6 attempts; a manual connect and
  system recovery events reset the budget. Do not change it to infinite retries (it would keep spawning ssh/sshfs
  while the server is down).
- Neither exit monitoring nor health checks may touch the mount point: only use `engine.isRunning` (process),
  `MountTable.isMounted` (getmntinfo), and log files. `ssh -O check` spawns an ssh, so it must run on a background
  thread.
- A master must fail two consecutive ticks (about 60 seconds) before it is declared dead and rebuilt; sshfs exit is
  reported immediately. Rebuilding goes through `engine.unmount()` → backoff re-mount, and the unmount must run on a
  background thread.
- When a retry hits `.staleMount`, it must first run `recoverStaleMount` (a 20-second cleanup window) and then
  reconnect; it must not be skipped while `retrying` — otherwise all 6 retries hit the leftover mount and leave a
  dead mount behind.

**Eject coordination (DiskArbitration approval)** (phase-2 §5.15)

- The approval callback runs on the coordinator's own serial queue. **Do not** register another callback on the
  same session that would in turn query diskarbitrationd (for example description-changed + `DADiskCopyDescription`):
  while diskarbitrationd waits for the approval reply, the callback queue is waiting on it, and `diskutil unmount`
  hangs forever. Poll whether the volume is still mounted with `MountTable` in the health check.
- `shutdown()` must call `ejectCoordinator.stop()` before launching `remotedrive-unmount` (it only marks the
  coordinator inactive and does not unregister the callback), otherwise the helper's `hdiutil detach` is refused by
  this app's dissenter.
- Inside approval, only reading `MountTable` is allowed; you must not stat the volume or its sub-mounts.
- The dissenter does not need root (a normal process is enough); do not introduce a privileged helper for it.
- `SparsebundleManager`'s `attach`/`detach`/`ensureAttached` must hold an in-process `NSRecursiveLock`: multiple
  connections concurrently notice the volume is not mounted and `hdiutil attach` at the same time; the loser reports
  `no mountable file systems` and leaves behind a "disk attached, volume not mounted" state.

**Diagnostics and logs** (phase-2 §5.16)

- `Diagnostics.makeReport` may read log files and run `pkgutil`/`sshfs --version`, so it must stay off the main
  thread (the app wraps it in `Task.detached`). It must never stat a mount point: the mount section comes from
  `MountTable.entries()`.
- Every section of the report goes through `Diagnostics.redact`. The redaction patterns are narrow on purpose
  (`<key>=value`, `<key>: value`, `ssh://user:password@`); when you add a new credential-looking field,
  add it to `credentialKeys` **and** to `DiagnosticsTests`. A missing key fails open and leaks the value into a file
  the user may paste into a public issue.
- The saved report is 0600 inside a 0700 directory; keep it that way. The pasteboard copy and the file must contain
  the same redacted text.
- `HelperLog.write` calls `LogRotation.rotateIfNeeded` before appending. Do not grow `unmount.log` without rotation:
  it is the only log kept across launches and the one support requests always ask for. Archives are
  `unmount.log.1`/`.2`, at most two.
- Connection names are path components: `/`, `:`, `,`, `\` and whitespace runs become `-`, names are NFC, truncated
  to 64 characters, and collisions get a case-insensitive ` (2)` suffix. Renaming rules live in `ConnectionName`;
  do not build mount-point paths from the raw `Connection.name`.
- `SparsebundleManager.isAttached()` must prove the volume at `/Volumes/RemoteDrive` belongs to our
  sparsebundle (via `hdiutil info -plist`), not merely that the path is mounted. With a foreign disk at that
  path, a path-only check mounts connections into it and quit-time cleanup detaches the user's disk. A
  detected conflict is reported through `SetupStatus.volumeIssue` and shown on the setup page; the attach
  is detached again so nothing is left behind.

**Localization** (phase-2 §5.17)

- The `.strings` keys are the Chinese source strings. `Resources/en.lproj` translates them;
  `Resources/zh-Hans.lproj` maps each key to itself. `Scripts/build-app.sh` copies both into
  `Contents/Resources` — a new `.lproj` that is not copied will silently fall back to Chinese.
- SwiftUI localizes string **literals** automatically. Any `String` built in code (status labels, alerts,
  computed summaries) must go through `localized(_:_:)` (RemoteDriveCore) or it stays Chinese in the English UI.
  Do not wrap `Text` around a ternary of literals without `LocalizedStringKey(...)`.
- Format keys use `%@`/`%lld` and must match the arguments passed to `localized`; update the en table whenever
  a key changes, otherwise the lookup falls back to the Chinese key.

**Update checks** (phase-2 §5.21)

- Compare `RemoteDriveVersion` (the exact `v*` tag, or `VERSION` for untagged builds), never
  `CFBundleShortVersionString`: every 0.3.0 prerelease shares `0.3.0`, so the marketing version makes an
  installed alpha look newer than its own release.
- The check is read-only. It fetches the GitHub Releases list, keeps non-draft entries (prereleases
  included), and opens the release page in the browser. Never download, strip quarantine, replace the
  bundle, or relaunch from the app: the preview builds are ad-hoc signed, so an in-place updater has no
  stable signing identity to validate against.
- Automatic checks run at most once a day, use an ephemeral `URLSession` with a version-only
  `User-Agent`, and keep only `update.lastCheck` / `update.notifiedTag` in `UserDefaults`. A tag is
  auto-announced once; network errors are silent unless the user asked for the check.
- A malformed or empty feed is an error, not "up to date". `/releases/latest` cannot be used because
  GitHub excludes prereleases.

**Release metadata**

- Every PR carries exactly one `type/*` label (enforced by
  `.github/workflows/pr-labels.yml`). `Scripts/changelog.sh` turns merged PR
  titles into the dated CHANGELOG section and skips `type/docs`/`type/internal`.
  Keep `[Unreleased]` empty and write PR titles as user-facing sentences.
- `Scripts/release.sh` refuses to tag when a PR since the base tag lacks exactly
  one `type/*` label, when `[Unreleased]` is not empty, when the generated
  section would be empty (`--allow-empty` is only for artifact-only releases),
  or when the tree is not clean/main is not up to date. Do not hand-edit a
  generated section.
- `release.yml` and `release.sh` run `Scripts/release-notes.sh` after publishing;
  it prepends the ad-hoc signing, FUSE-T and supported-system notes and is
  idempotent. Manual releases must run it explicitly.

**Launch order**

- `checkSetup → reconcile → autoConnect`. Reversing it makes the window hang at 「正在检查环境…」 (checking the
  environment…) (reconcile can take a dozen seconds when it hits a dead mount).

## 4. Troubleshooting

| Symptom | Check first | Action |
|---|---|---|
| Status shows 「残留挂载无法自动清理：…」 (failed to clean up the leftover mount automatically: …) | The `umount`/`DiskArbitration` details in the status, `~/Library/Logs/RemoteDrive/unmount.log`, `mount \| grep RemoteDrive/` | The app retries cleanup for 20 seconds; if it still fails, run `sudo umount -f <mount point>` and then click 「连接」 (Connect). If it recurs, check for leftover helpers as described in §3 "FUSE-T helper identification" |
| Sub-mount hangs (`ls` never returns) | `mount` still lists `fuse-t:/<name>`, but `ps` shows no sshfs/helper | `umount -f` from another session (usually succeeds); if that fails, `~/bin/remotedrive-unmount --all --detach` |
| `remotedrive-unmount` never exits | `sample <pid> 1` to see whether it is stuck in `rmdir`/`readdir`/`hdiutil`/`getmntinfo`; `tail ~/Library/Logs/RemoteDrive/unmount.log` | The 180-second watchdog exits on its own and logs; in the meantime you can `kill -9` it and then `umount -f` from ssh |
| The mount record cannot be removed: `umount -f` reports `No such file or directory` and `diskutil unmount force` fails, yet `mount` still lists it | `hdiutil detach -force /Volumes/RemoteDrive` | It may first report `drive not detached` and the volume then disappears; launching the app again re-attaches and mounts (see phase-2 §5.13) |
| The app is stuck at 「正在检查环境…」 (checking the environment…) | `sample <pid> 1` to see whether the launch task stack is stuck in `lstat`/`stat` | A stat was done on a dead mount: clear the mount and relaunch the app; also fix the call site per §3 |
| Connection reports `SSH 连接失败:` (SSH connection failed:) followed by only the first few debug1 lines | The end of `~/Library/Logs/RemoteDrive/<name>-master.log` | Usually authentication did not go through (agent unavailable, key passphrase not entered, known_hosts not accepted); verify with `ssh <alias>` in a terminal |
| Connections do not reconnect automatically after a relaunch | `~/.remotedrive/run/app.pid`, `autoConnect` in `connections.json`, login item status | Click 「连接」 (Connect) manually; confirm the helper did not treat the new instance's mounts as leftovers (`app.pid` protection) |
| Status stays at 「已自动重连 6 次仍未成功」 (auto-reconnected 6 times without success) | `/usr/bin/log show --last 10m --predicate 'subsystem == "com.remotedrive"'` (in the VM's zsh, `log` is a builtin, so the full path is required) | The reconnect budget is exhausted: first check whether the host/network has recovered, then click 「连接」 (Connect) manually (this resets the budget). If the log keeps showing `staleMount`, check per §3 whether the leftover mount is not being cleaned up completely |
| The mount is unusable for a minute after the master is killed | Log entry `health: master gone for …, rebuilding` | By design: two-tick confirmation + unmount + backoff re-mount; wait for automatic recovery and do not access the mount in the meantime |
| Finder ejecting `RemoteDrive` reports "Finder is using it" | Whether the app is running, `mount \| grep RemoteDrive/` | With connections present you should see the Chinese dissenter and an automatic disconnect, and ejecting again after a few seconds succeeds; if the app is not running, launch it first or use 「全部断开」 (Disconnect All) manually. Ejecting a sub-mount on its own still fails (see phase-2 §5.15) |
| Saving a password triggers a system Keychain authorization prompt | Build type | Ad-hoc builds use `Application Support/RemoteDrive/secrets/*.secret` instead, see phase-2 §5.7 |
| The login item shows `notFound` | `SMAppService` status | First check 「系统设置 → 通用 → 登录项」 (System Settings → General → Login Items); `notFound` is common with development builds, see phase-2 §5.9 |
| After a rebuild the app/CLI is SIGKILLed as soon as it runs (exit 137) | Whether a running binary was overwritten | Use the "copy to a temporary name, then rename" approach of `Scripts/deploy-vm.sh` / `install-vm-app.sh` |

## 5. Dependency Upgrades (FUSE-T / sshfs / macOS)

1. Record the new version numbers (`fuse-t:` in the `mount` output, `sshfs --version`) and update the README and
   the phase-2 verification notes.
2. After installing the new version in the VM, first run `Scripts/vm-phase1-test.sh`, then `Scripts/vm-quit-test.sh 3`.
3. Use `ps -axo pid,command | grep -- "--dontbrowse=true"` to confirm the helper's command-line shape has not
   changed (`--volname`, `--dontbrowse`, and the position of `-r` for read-only). If it changed, update
   `CleanupService` accordingly.
4. After a macOS upgrade, focus regression testing on: Finder 「位置」 (Locations), `-o nobrowse`, the
   `SMAppService` login item, and DiskArbitration unmount.

## 6. Documentation Map

| File | Content |
|---|---|
| `README.md` | Project overview, current status, build entry points, known limitations |
| `docs/architecture.md` | Component breakdown, data flow, cleanup order, and other design constraints |
| `docs/phase-0-findings.md` | Feasibility conclusions and early pitfalls for FUSE-T/sparsebundle |
| `docs/phase-1-cli.md` | Core/CLI implementation and integration-test records |
| `docs/phase-2-app.md` | App shape, feature status, verification records, pitfalls (§5.x is the main reference) |
| `docs/roadmap.md` | Phased plan and remaining work |
| `docs/release.md` | Version bump, VM checklist, DMG, tag and GitHub release |
| `docs/README.md` | Documentation index (user-facing docs are bilingual; engineering docs are English) |
| `docs/maintenance.md` | This document: day-to-day maintenance and troubleshooting |

When changing behavior, update the corresponding docs at the same time: feature status goes in
`phase-2-app.md` §3/§4, new pitfalls in §5.x, and invariant or flow changes in §3 of this document.
