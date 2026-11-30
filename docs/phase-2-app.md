# Phase 2: Menu-Bar App (In Progress)

> Environment: macOS 26.6.2 VM + FUSE-T 1.2.9 + sshfs 1.0.2; Swift 6.3.3 (built with CommandLineTools; SwiftUI can be used directly).
> Upstream: [Phase 0](phase-0-findings.md), [Phase 1](phase-1-cli.md).

## 1. Shape

`RemoteDrive.app` is an `LSUIElement` (no Dock icon) menu-bar app, built with SwiftPM and assembled into a bundle by `Scripts/build-app.sh`:

```text
RemoteDrive.app/
  Contents/
    Info.plist                 LSUIElement / com.remotedrive.app / 13.0+
    MacOS/RemoteDrive          main executable (SwiftUI + AppKit)
    MacOS/remotedrive-askpass  askpass helper invoked by OpenSSH
    MacOS/remotedrive-unmount  standalone process that takes over cleanup after quit
```

We chose SwiftPM + an assembly script over an Xcode project because Xcode.app has not
accepted the license agreement yet (an administrator needs to run
`sudo xcodebuild -license accept`), while SwiftUI compiles normally with the CLT toolchain.
Once the license is accepted, migration to an Xcode project will be smooth (same source).

## 2. Structure

```text
Sources/RemoteDriveApp/
  RemoteDriveApp.swift   @main, MenuBarExtra, AppDelegate (windows, signals, quit cleanup)
  AppModel.swift         connection list, state machine, mount/unmount, host key and password prompts
  UpdateController.swift update check scheduling, alerts, and the release-page handoff
  Views.swift            main window, connection rows, setup wizard, host key/password sheet, connection editor
Sources/RemoteDriveCore/ (new)
  AppVersion.swift          SemVer parsing and ordering for release tags
  UpdateChecker.swift       GitHub Releases feed parsing and the network check
  MountEngine.swift         mount flow shared by CLI and App (including cancellation)
  AskpassServer.swift        Unix socket server
  KeychainStore.swift        password/passphrase storage
  StaleStateReconciler.swift post-crash recovery + forced cleanup on quit
  UnmountHelper.swift        launches remotedrive-unmount in a separate session; records app.pid
Sources/remotedrive-askpass/  helper executable
Sources/remotedrive-unmount/  standalone cleanup process for quit/recovery
Tests/RemoteDriveCoreTests/   swift-testing unit tests
```

The CLI's `mount` has already moved onto the same `MountEngine`, so the two paths no longer diverge.

## 3. Feature Status

| Feature | Status |
|---|---|
| Menu-bar icon + menu (connection list, connect/disconnect, connect all/disconnect all, Finder, quit) | Implemented |
| Main window: connection list, status dots, connect/disconnect/Finder/copy path | Implemented |
| Add/edit/delete connections (name, host, port, user, path, authentication method, read-only, auto-connect at launch) | Implemented |
| Connect directly using a host alias from `~/.ssh/config` (HostName/User/Port/IdentityFile/ProxyJump/Include) | Implemented (see §5.10) |
| Remote path defaults to `~/`, supports `~` and `~/…` (expanded to the remote `$HOME` before mounting) | Implemented (see §5.11) |
| Host key confirmation sheet (fingerprint list, reject on change) | Implemented |
| Password/passphrase prompt sheet + saving (keychain or 0600 file, see §5.7) | Implemented |
| First-launch environment check (FUSE-T / sshfs / sparsebundle) + re-check | Implemented; when attaching fails because another volume already uses the name "RemoteDrive", the setup page shows the reason (`SetupStatus.volumeIssue`) instead of a bare "not ready" row |
| Attach sparsebundle at launch, auto-connect autoConnect connections | Implemented |
| On quit (menu, SIGTERM, force quit) unmount all + detach volume | Implemented: app quits in about 0.5 s (two connections each waiting for sshfs/helper to finish); cleanup is handed to the standalone helper (see §5.6) |
| Clean up stale mounts/state after a crash and restart | Implemented (`StaleStateReconciler`, same code path as CLI `cleanup` and `remotedrive-unmount`); when a connection encounters a stale mount it automatically performs targeted cleanup and reconnects; if `umount` is refused it falls back to DiskArbitration (see §5.12) |
| Quitting while a mount is in progress (e.g. the password sheet has not been filled in) | Implemented: cancels and cleans up, quits in about 100 ms |
| Immediate restart after quit | Implemented: old connections are cleaned up, and the new instance's mounts are protected and retried automatically |
| Unit tests (swift-testing) | Implemented, 103 tests (`swift test`) |
| Login item (SMAppService) | Implemented: the "登录时启动" ("Launch at login") switch on the "通用" ("General") page of preferences, `register`/`unregister`, status copy, and `requiresApproval` guidance (see §5.9) |
| Preferences window | Implemented: standalone "RemoteDrive 设置" ("RemoteDrive Settings") window (menu "设置…" ("Settings…") / ⌘, plus the gear button in the main window), with three tabs: "通用" (General, login item and open main window at launch), "新建连接" (New Connection, default remote path, read-only, auto-connect, reconnect on disconnect, keep-alive interval), and "高级" (Advanced, open logs/run state directories, restore defaults). Values are written to `UserDefaults` immediately (`pref.*`), and the new-connection editor pre-fills from them (see §5.13) |
| Launch behavior | Implemented: when `pref.openMainWindowOnLaunch` is off, launch leaves only the menu-bar icon; launching the app again via `open`/Finder calls `applicationShouldHandleReopen` to open the main window |
| Disconnect/wake supervisor | Implemented: watches sshfs exit and reports the cause (with the last line of the sshfs log); `NWPathMonitor` + wake notification trigger recovery; 30-second health check (two consecutive checks of sshfs alive + `ssh -O check`); exponential backoff reconnect at 2/4/8/16/32/60 seconds, at most 6 attempts; manual disconnect does not reconnect (see §5.14) |
| Finder Eject coordination | Implemented (MVP+): the app registers DiskArbitration unmount/eject approvals; when there are still sub-mounts inside the volume it refuses with a Chinese dissenter (Finder shows the reason), and at the same time automatically runs "全部断开" ("Disconnect All"), so the user's next eject succeeds; the volume path comes from the DA description, and the sub-mount count reads only the mount table (see §5.15) |
| Copy Diagnostics | Implemented: "复制诊断信息" ("Copy Diagnostics") in the main-window footer and the menu-bar menu builds a plain-text report (app/macOS/FUSE-T/sshfs versions, mount table, connection metadata, last 120 lines of each log), redacts credential-looking values, copies it to the pasteboard, and saves it under `~/Library/Logs/RemoteDrive/diagnostics-<timestamp>.txt` (0600); `unmount.log` rotates at 256 KB keeping two archives (see §5.16) |
| Connection-name rules | Implemented: `/`, `:`, `,`, `\` and whitespace runs become `-`; NFC normalization, 64-character truncation, case-insensitive collision suffix `(2)`, `(3)`…; runtime paths never contain whitespace (see §5.16) |
| Update check | Implemented: "检查更新…" ("Check for Updates…") in the menu and Settings, an optional daily GitHub Releases check (default on), SemVer comparison against the exact embedded tag, and an alert that opens the release page; it never downloads or installs in place (see §5.21) |
| Localization | Implemented (MVP): English and Simplified Chinese UI selected by the system language; `Resources/{en,zh-Hans}.lproj/Localizable.strings` are copied into `Contents/Resources` by `Scripts/build-app.sh`; menu, main window, setup, sheets, connection editor, preferences, status labels, alerts, and the Finder eject dissenter are translated. Low-level mount-layer error descriptions remain Chinese (see §5.17 and §6) |
| Cancel an in-progress connection | Implemented: while a row is connecting, its play button becomes "取消连接" ("Cancel Connection") (the menu item also disconnects); the cancel reuses the disconnect path, drops the in-flight engine, and `MountEngine` stops at the next stage boundary (see §5.18) |
| Mount-point inspection | Implemented: `MountPointProbe` uses a bounded `rmdir(2)` probe instead of `readdir`, so a dead FUSE-T dentry that vanished from `getmntinfo` can no longer block a mount forever; an empty stale directory is removed and recreated (see §5.18) |
| Packaging and release | Implemented (developer preview): `VERSION` drives `CFBundleShortVersionString`, universal arm64/x86_64 release builds, `Scripts/build-dmg.sh` produces a DMG + SHA-256, and a `v*` tag triggers `.github/workflows/release.yml` (see `docs/release.md`); Developer ID signing and notarization remain Phase 4 work |

## 4. Verification Record

Automated results in the VM (macOS 26.6.2, unlocked session):

| Scenario | Result |
|---|---|
| Launch | attaches the volume and auto-mounts autoConnect connections (key auth) |
| Quit (SIGTERM, 8 rounds total) | app quits in 138–161 ms; helper unmounts sub-mounts, clears the run directory, and detaches the volume within 1–2 s (on a few rounds the kernel kept a dead FUSE-T mount busy and the helper needed ~60–120 s; `Scripts/vm-quit-test.sh` waits up to 160 s, below the helper's 180 s watchdog) |
| Quit while mounting (password prompt unfilled, 5 rounds total) | app quits in 89–100 ms; askpass helper fails immediately, master is swept, no leftovers |
| Immediate restart after quit (3 rounds total) | old connections are cleaned up by the helper, the new instance remounts successfully, and the volume is not detached |
| Restart 0.5 seconds after quit (mount race) | old helper log shows `newer instance <pid> appeared: aborting teardown` / `aborted=newer-instance`, does not detach; the new instance waits for the old helper to exit before mounting; the sshfs parent processes of both sub-mounts are the new instance, and `ls` works on both sides |
| Add connection (editor) | sheet opens, fields are filled in, and after saving the new connection appears in the list and in `connections.json` |
| Delete connection (context menu) | menu item "删除" ("Delete") takes effect; removed from both the list and `connections.json` |
| Finder browsing | `/Volumes/RemoteDrive` opens in Finder; the subdirectory `loopback` is browsable (1 item) |
| CLI regression | `Scripts/vm-phase1-test.sh` passes all 35 tests |
| Unit tests | `swift test` passes all 103 tests (available after accepting the Xcode 27.2 license) |
| Password storage (ad-hoc build) | connecting with passkey no longer shows the system authorization dialog; the password is written to `Application Support/RemoteDrive/secrets/*.secret` (0600) and silently reused on the next connection |
| umount path of quit cleanup | constructed a "sshfs is dead but the mount remains" scenario; the helper cleaned it successfully with `umount -f` (see §5.6) |
| Login item switch | Open "设置" ("Settings") → check "登录时启动" ("Launch at login"): after checking, the status becomes `enabled` and shows "已启用…" (enabled…); after unchecking it returns to `notRegistered` ("未启用：登录后需要手动打开 RemoteDrive。" — not enabled: you need to open RemoteDrive manually after logging in.); quit the app and launch it again, and the switch is still on, showing that BTM has persisted it |
| Preferences window (three pages) | the gear button in the main window opens "RemoteDrive 设置" ("RemoteDrive Settings"); in the AX tree the `tablist` has three `radiobutton`s, "通用"/"新建连接"/"高级" (General/New Connection/Advanced); "通用" shows two switches, the login item and "启动时打开主窗口" ("Open main window at launch"); "新建连接" shows the default remote path text box, three default switches, and the keep-alive interval `incrementor`; "高级" shows "打开日志文件夹" ("Open logs folder"), "打开运行状态文件夹" ("Open run state folder"), and "恢复默认设置" ("Restore defaults") |
| Preferences persistence | changed the default remote path to `/srv/data` (real keyboard input; `set-value` does not commit SwiftUI bindings) and enabled "默认只读挂载" ("Mount read-only by default") and "默认启动时自动连接" ("Auto-connect at launch by default"): `defaults read com.remotedrive.app` shows the corresponding `pref.*` keys; after restarting the app the UI still shows these values |
| Update check (manual) | with automatic checks off and no `update.lastCheck`, Settings → "Check for Updates…" performs the GitHub request and writes `update.lastCheck`; the modal alert panel appears on screen (CGWindowList shows a 202-point panel). The alert's text is not exposed by the AX tool in this VM, so its contents are covered by code review and the string tables |
| Update check (automatic) | with the switch on and the timestamp deleted, a check runs about 20 seconds after launch and writes `update.lastCheck` (no alert because the newest release equals the running build); with the switch off and the timestamp deleted, no request is made within 35 seconds |
| Update check (newer release) | installed a build tagged `v0.3.0-alpha.0`: the automatic check recorded `update.notifiedTag = v0.3.0-alpha.3` and presented the alert panel, proving the feed is read end to end and a tag is auto-announced once |
| New-connection prefill | create a new connection using the preferences above: the editor sheet's "远端路径" ("Remote path") is prefilled with `/srv/data`, and "只读挂载" ("Mount read-only") and "启动时自动连接" ("Auto-connect at launch") are both checked |
| Restore defaults | "高级" (Advanced) → "恢复默认设置" (Restore defaults) pops up a confirmation alert (Cancel/Restore); after clicking Restore, `pref.*` returns to `~/`, read-only and auto-connect are off, reconnect on disconnect is on, keep-alive is 15 seconds, and the "新建连接" page refreshes in sync |
| Launch without opening the window | turn off "启动时打开主窗口"; quit and restart: the app process is running but `list-windows` is empty; running `open RemoteDrive.app` again triggers `applicationShouldHandleReopen` and the main window appears (this is the only reliable way to get the window back after it has been closed; see §5.4) |
| ssh config alias (CLI) | after adding `Host rd-loopback` (HostName localhost, User macvm, IdentityFile ~/.ssh/loopback) to the VM's `~/.ssh/config`, `remotedrivectl mount --name cfgtest --ssh-config rd-loopback --path /Users/macvm` mounts successfully within 1 second and `ls` can browse it; `unmount` works normally; `ssh-hosts` lists 3 aliases and their resolved results |
| ssh config alias (unknown host key) | mounting `Host rd-unknown` (HostName 127.0.0.1, key not in known_hosts) fails with "首次连接 rd-unknown：请先在终端运行 ssh rd-unknown 确认主机密钥，然后重试。" (first connection to rd-unknown: run ssh rd-unknown in a terminal to confirm the host key, then retry.) |
| ssh config alias (GUI) | New Connection → choose "使用 ~/.ssh/config" ("Use ~/.ssh/config") → "选择…" ("Choose…") lists the hosts in `~/.ssh/config` → after choosing `rd-loopback` it shows the resolved result "→ macvm@localhost" → after adding, the list shows `rd-loopback:/Users/macvm/Downloads`, and clicking connect mounts within 1 second; after right-click delete the list and `connections.json` are updated in sync |
| Remote path `~/` | the default remote path for a new connection is `~/`; CLI `--path "~/"` resolves to `/Users/macvm` and mounts, and `ls` shows the home directory contents; `--path "~/Downloads"` → `/Users/macvm/Downloads`; `--path "~bob/x"` is rejected with a message to use an absolute path or `~/…` |
| Read-only mount quit/restart (3 rounds) | mount loopback (read-write) and home.host (read-only, `~/`) at the same time: `Scripts/vm-quit-test.sh 3` passes fully — after both sub-mounts appear, SIGTERM, the app quits in ~0.5 s, all sub-mounts disappear, the volume is detached, the run directory is empty, and no helper is left; after restart both autoConnect connections connect automatically with no `staleMount` error (see §5.12) |
| GUI creating a `~/` alias connection | "添加连接" ("Add Connection") → name `tilde-test` → connection method "使用 ~/.ssh/config" → SSH host `rd-loopback` (shows "→ macvm@localhost") → leave the remote path at the default `~/` → after adding, the list shows `rd-loopback:~/`; click connect and it mounts within 1 second, and `ls /Volumes/RemoteDrive/tilde-test` lists the remote home directory (Applications, Desktop, Documents…) |
| Reconnect after disconnect (kill sshfs) | after both connections mount, `kill -TERM` loopback's sshfs: log `session ended loopback status=0: 连接已断开（sshfs 退出码 0）`, `retry loopback #1 in 2s`; the FUSE-T mount record left by the exit makes the retry first report `staleMount`; after the app performs targeted cleanup and reconnects, about 20 seconds later the log shows `mounted loopback`, new master/sshfs are up, and `ls` works again |
| Manual disconnect does not reconnect | click loopback in the menu bar (same as "断开" ("Disconnect")): `unmount start loopback` → after sshfs is killed, `umount` is refused on the first attempt for 14 seconds and clears on the second in 1.7 seconds, 17 seconds total; no new sshfs and no retry logs for the next 30 seconds |
| ControlMaster death rebuild | `kill` home.host's `ssh -M` (sshfs still running): after two health checks (~35 seconds) log `health: master gone for home.host, rebuilding`; the app unmounts the old session and remounts with backoff, new master + sshfs come up, and `ls` works |
| Network recovery | when the network status returns to `.satisfied`, log `system reachable again: restoring desired connections`, and both connections are `mounted` again within 1 second (wake notifications and path changes share the same recovery path) |
| Eject volume (with connections) | `diskutil unmount /Volumes/RemoteDrive` returns `failed to unmount: 'RemoteDrive 还有 2 个连接，正在自动断开；请几秒后再次弹出。'` (RemoteDrive still has 2 connections and is disconnecting automatically; try ejecting again in a few seconds.); the app log shows `eject requested: disconnecting all connections`, both connections unmount in ~17 seconds, and the volume itself stays mounted |
| Eject volume (no connections) | after the sub-mounts are cleared, `diskutil unmount` succeeds again; `diskutil eject` can also eject the entire sparsebundle disk (`Disk /Volumes/RemoteDrive ejected`), and the app no longer reports errors |
| Reconnect after eject | after the volume is ejected/unmounted, choose "全部连接" ("Connect All") from the menu: the app re-attaches the sparsebundle and mounts both connections, and `ls` works; concurrent attach no longer produces `no mountable file systems` (the serialization fix in §5.15) |
| Eject coordination + quit | running `Scripts/vm-quit-test.sh 3` with the coordinator still passes fully: the helper's detach is not blocked by approval, the app quits in ~0.5–4.6 s, and sub-mounts/volume/run directory/processes are all cleaned up |
| Copy Diagnostics | click "复制诊断信息" in the main window: the alert reads "诊断信息已复制，并保存到 …/diagnostics-20261128-075622.txt"; the file is 35,832 bytes with mode 0600 and contains the version header, the 19-entry mount table, three connections (including a read-only ssh-config alias), and the master-log tails; `grep` finds no `secret`/`token`/`PRIVATE KEY`, and the surviving `publickey,password,keyboard-interactive` strings are ssh's authentication-method list, not credentials |
| Read-only enforcement | with home.host mounted read-only, `ls /Volumes/RemoteDrive/home.host` works, `touch` fails with `Read-only file system` and the file is absent; loopback (read-write) creates and deletes `rd-rw-probe`; the FUSE-T helper command line is `--volname home.host -r --dontbrowse=true …` |
| Localization (English) | `defaults write com.remotedrive.app AppleLanguages -array en` + relaunch: the AX tree shows "Add Connection", "Open in Finder", "Disconnect All", "Connect All", "Copy Diagnostics", "Settings", statuses "Not connected"/"Preparing disk image…"/"Connected"/"Read-only"; preferences tabs show "General"/"New Connection"/"Advanced"; the connection editor shows "Name"/"Connection Method"/"Host"/"Port"/"Username"/"Remote Path"/"Authentication"/"Mount Read-Only"/"Connect at Launch"/"Cancel"/"Add"; Copy Diagnostics alerts "Diagnostics copied and saved to …"; the setup summary line is English |
| Localization (Chinese) | `AppleLanguages -array zh-Hans` + relaunch: the same tree shows "添加连接"/"在 Finder 中打开"/"全部断开"/"全部连接"/"复制诊断信息"/"设置", so the Chinese table is selected for a Chinese system and the English one for an English system |
| Cancel an in-progress connection | start `slowtest` (an ssh-config alias pointing at an unreachable host): the row shows "Cancelling…"/"Connecting…" and its button becomes "Cancel Connection"; clicking it returns `AXPress succeeded`, the row returns to "Not connected", `pgrep` finds no ssh/sshfs for that host, and no `slowtest.*` run state or mount point is left; loopback and home.host stay mounted |
| Dead mount-point probe | after rapid quit/relaunch rounds, loopback stayed at "Preparing disk image…" forever: a thread sample showed `MountEngine.mount → FileManager.contentsOfDirectory → open` blocked in the kernel even though `mount` no longer listed the path. `rmdir` on the same directory returned 0 immediately and removed it. After switching the check to `MountPointProbe` (bounded `rmdir`, recreate), the next launch mounted both autoConnect connections again; `swift test` covers empty/missing/non-empty/file/.DS_Store cases |

Parts not yet automated: the menu-bar status item menu (still has no name in AX, see §5.4), visual
confirmation of the Finder "位置" ("Locations") sidebar (the macOS 26 Finder window AX tree no longer
exposes the sidebar, and the VM's ssh session has no screen-recording permission, see §5.8), and
"actually launches automatically after login" (requires logout/restart, see §5.9).

## 5. New Pitfalls Encountered in This Phase

### 5.1 `URL.standardizedFileURL` calls stat, hanging the entire quit flow

Mount-table lookups originally normalized paths with `URL(fileURLWithPath:).standardizedFileURL.path`.
That method resolves symlinks, which means `lstat` on every path component. Once sshfs has already
been killed and FUSE-T leaves a "dead" mount behind, `lstat` on the mount point enters an
uninterruptible `U` state:

- on quit the app hangs in `MountEngine.unmount → MountTable.isMounted → standardizedPath`;
- even `SIGKILL` cannot kill the process; the only way out is to `umount -f` that mount point first.

Now `MountTable.standardizedPath` is pure string normalization (handles `/`, `.`, `..`), and
**no mount-table lookup ever triggers filesystem access**. Likewise, `MountEngine.mount` checks the
mount table first and only then tests whether the directory is empty; when a stale mount exists it
returns `staleMount` and never stats it.

### 5.2 In-progress mounts cannot be cancelled

The original `MountEngine` saved master/session references only after mounting **succeeded**, so
`unmount()` during a mount could stop nothing and would leave behind an askpass helper waiting for a
password and a ControlMaster. Now every component is registered with the engine as soon as it starts;
`unmount()` first closes the askpass socket (so the helper fails immediately and `ssh -f` returns
early), then stops the master and sshfs; the mount thread checks the cancellation flag between each
stage.

### 5.3 `NSApp.terminate` is deferred when a sheet is showing

The SIGTERM handler originally called `NSApp.terminate(nil)`; when a password prompt sheet was
present, AppKit would suspend the termination request and the process never exited. Now the signal
handler performs cleanup directly and calls `exit(0)`, bypassing AppKit's termination flow.

### 5.4 The menu-bar item has no name in AX

The status item created by `MenuBarExtra { } label: { Image(...) }` has an empty `name` in the
accessibility tree and cannot be located by name. Switching to `MenuBarExtra("RemoteDrive", systemImage:)`
still left the name empty (status items often do not expose a title on macOS 26), so GUI automation
should locate things by window rather than by menu-bar item; the menu-bar item still needs manual
click verification.

### 5.5 The GUI is completely unusable when the screen is locked

When the VM screen is locked:

- `CGSSessionScreenIsLocked=Yes`;
- SwiftUI windows can be created, but AX reports `Window 'w-418' exists but is not exposed through accessibility`;
- the login keychain is locked as well, and `security add-generic-password` returns 36.

So GUI acceptance must be done in an unlocked session; the app's own mount/quit logic is unaffected.

### 5.6 Quit cleanup must be done by a process in the **same session**

Unmounting FUSE-T mounts inside the app failed intermittently; two independent issues were
ultimately identified:

1. **`umount -f` inside the app is unreliable**: for the same mount, an in-app call hangs for tens of
   seconds, while a call from another process completes in 0–2 seconds. So on quit we changed to
   "the app only cancels in-flight operations; cleanup is taken over by `remotedrive-unmount`".
   The app now quits in 100–180 ms.

2. **The helper cannot create a new session**: initially `posix_spawn` + `POSIX_SPAWN_SETSID` was used
   to detach the helper from the app session. As a result, `umount -f` on FUSE-T mounts created by the
   app always returned `Operation not permitted` (EPERM), while the same helper run manually from an
   ssh session succeeded. The experiment comparison is as follows (same dead mount):

   | Executor | Result |
   |---|---|
   | In the app (app alive) | succeeds |
   | Helper after SETSID | EPERM, still fails after 40 seconds of retries |
   | Helper left in the app session | succeeds |
   | Process in an ssh session | succeeds |

   Conclusion: macOS binds "can this mount be unmounted" to the session/responsible process that owns
   the mount; switching sessions loses eligibility. Now the helper does not call `SETSID`; it is still
   a standalone process (it outlives the app) but stays in the app's session.

3. **Immediate restart after quit races the new instance for mounts** (observed 2026-11-28): when the
   old helper is slow to unmount (DiskArbitration fallback, each `umount` waits 5 seconds), the new
   instance has already attached the volume and remounted at the same set of mount points; the old
   helper then unmounts the **new mounts** and detaches the volume, so all of the new instance's
   autoConnect connections fail, and the next round of `vm-quit-test.sh` sees 0 sub-mounts. Now there
   are two gates:
   - at startup the app first calls `CleanupService.waitForUnmountHelper(timeout: 15)`, waiting for the
     old `remotedrive-unmount` to exit before attaching/mounting (normally only 1–2 seconds extra);
   - before every unmount/sweep/detach, the helper re-reads `app.pid` via `abortCheck`: as soon as it
     finds that another live instance has registered, it aborts immediately (log
     `aborted=newer-instance`) and does not touch that instance's mounts or volume.

Another detail fixed along the way: when sshfs dies the mount sometimes disappears by itself and
sometimes leaves a dead mount; both cases can now be finished (the former detaches directly, the
latter goes through `umount -f`), and `umount` stderr is written to
`~/Library/Logs/RemoteDrive/unmount.log` for easier diagnosis next time.

On 2026-11-28 we encountered a failure in the opposite direction: the helper logged
`无法卸载孤儿挂载: /Volumes/RemoteDrive/loopback（umount 退出码 1 …）`, and the mount then really hung
(`ls` blocked forever, and app startup also gave up on auto-connect because of `staleMount`). A few
minutes later `umount -f` from an ssh session succeeded immediately (exit code 0), and the mount
disappeared. The real root cause that day was that the read-only mount's helper was never killed (see
§5.12); for dead mounts that have already formed, DiskArbitration now provides fallback unmounting.

The same day we also observed the helper **hanging itself**: the process never exited, and `sample`
showed the stack inside `CleanupService.forceUnmountAndWait` (most likely `MountTable.isMounted` →
`getmntinfo` was dragged down by the dead mount, so the timeout loop was never reached). In that case
`kill -9` the helper and then `umount -f` from ssh recovers it. Later we reproduced a more specific
spot: the stack was in `StaleStateReconciler.reconcile → CleanupService.removeMountPointIfEmpty`, with
`readdir` blocking on the dead mount. That function was changed to `rmdir(2)`, and the helper also got
a 180-second watchdog (§5.12 items 7 and 9). Later, on the same stack, `rmdir` itself was seen blocking:
it now runs on a background thread and waits at most 3 seconds (§5.13).

### 5.7 Ad-hoc signing causes a keychain authorization prompt on every rebuild
Symptom: when connecting to an entry that requires a saved password, the system shows the SecurityAgent
authorization dialog ("RemoteDrive 想要使用您存储在钥匙串中的机密信息" — RemoteDrive wants to use
confidential information stored in your keychain), requiring the login password.

Cause: the keychain ACL records the **code signature at the time the entry was created**.
`Scripts/build-app.sh` uses `codesign --sign -` (ad-hoc), so the signature is the cdhash, which changes
on every build; a new build is therefore no longer trusted when reading old entries, and macOS asks for
authorization every time. A properly signed app (Developer ID, with a Team ID) keeps the same signing
identity across upgrades and does not have this problem.

Handling: at startup `KeychainStore` checks via `SecCodeCopySigningInformation` whether the current
process has a Team ID:

- yes (Developer ID / development certificate) → use the login keychain as usual;
- no (ad-hoc development build) → use `Application Support/RemoteDrive/secrets/<uuid>.secret`
  (directory 0700, file 0600), never touching the keychain, so no prompt appears.

Old `com.remotedrive.password` entries in the keychain are not deleted (deleting them also triggers
the authorization prompt); just stop reading them. If cleanup is needed, delete them manually in
"钥匙串访问" (Keychain Access).

### 5.8 Two blind spots in automated acceptance

- **Finder "位置" (Locations) sidebar**: the macOS 26 Finder window AX tree contains only the content
  area; the sidebar (outline) is no longer exposed; `screencapture` / agent-desktop screenshots also
  require screen-recording permission (the VM's ssh session does not have it). The volume itself is at
  `/Volumes/RemoteDrive`, and Finder can open it and browse subdirectories; this has been verified by
  automation. Visual confirmation of the sidebar is left to manual checks.
- **Menu-bar status item**: the `MenuBarExtra` status item still has no name in the menu-bar extras
  (see §5.4); it can only be clicked by position, which is unreliable for automation.

### 5.9 Login item: `notFound` and "registration succeeds but status cannot be found"

Using `SMAppService.mainApp` (macOS 13+ main app self-registration, no separate helper bundle needed),
the UI exposes only one switch:

```swift
try SMAppService.mainApp.register()   // on
try SMAppService.mainApp.unregister() // off
SMAppService.mainApp.status           // .enabled / .notRegistered / .requiresApproval / .notFound
```

Two measured details:

1. **A freshly installed app starts as `.notFound`**, even when it is at `~/Applications/RemoteDrive.app`.
   This does not mean registration will fail—`register()` still succeeds, and `status` then becomes
   `.enabled`. So the `.notFound` copy must not say "app not found" (that would mislead users into
   moving the app); the current copy is "系统还没登记这个应用。打开开关即可注册" (the system has not
   registered this app yet; turn on the switch to register).
2. **`requiresApproval`** appears only when it is turned off in System Settings → General → Login Items
   & Extensions. The sheet then shows an extra "打开系统设置的「登录项」…" ("Open Login Items in System
   Settings…") button (`openSystemSettingsLoginItems()`), instead of pretending it has already taken
   effect.

Status is refreshed whenever the sheet appears and when the app becomes active
(`didBecomeActiveNotification`), so if the user changes the switch in System Settings, they see the
real status when they return to the app.

**One unverified item**: whether it really auto-launches after login. The VM does not have automatic
login enabled (`autoLoginUser` is empty); logging out/restarting stops at the login window and requires
manual password entry—this step is left manual: after logging out and back in, check that the RemoteDrive
icon appears in the menu bar, `/Volumes/RemoteDrive` is mounted, and `autoConnect` connections are
connected.

### 5.10 Connecting using a host name from `~/.ssh/config`

Goal: hosts already configured in `~/.ssh/config` (including `ProxyJump`, `Include`, and multiple
`IdentityFile`s) no longer require copying the HostName/port/user/key again.

**Approach: use the alias as-is as the ssh/sshfs destination, rather than parsing the config into fields and then using them.**

- When `Connection.sshConfigAlias` has a value, both `ssh` and `sshfs` receive `rd-loopback` (for sshfs
  it is `rd-loopback:/path`), so OpenSSH reads the config itself: `HostName`, `User`, `Port`,
  `IdentityFile`, `IdentitiesOnly`, `ProxyJump`, and `Include` all take effect. If instead we "parse
  then pass `-p/-l/-i user@host`", `ProxyJump`/`ProxyCommand` would stop working, and jump-host
  scenarios would fail to connect outright.
- `ssh -G <alias>` is used only to **display** the resolved values and fill `host/port/username`
  (needed by the list, logs, and RunState); it does not participate in connecting.
- New auth method `.sshConfig`: does not override `PreferredAuthentications`/`PubkeyAuthentication`;
  the config decides. The app still starts askpass, so passwords or passphrase-protected private keys
  in the config still prompt normally. Without askpass (CLI not given `--askpass-from-env`), add
  `BatchMode=yes` to avoid ssh waiting for terminal input.

**Host key**: alias connections do not use the app's own `~/.remotedrive/known_hosts` and do not run
`ssh-keyscan` (hosts behind a jump host cannot be scanned locally); instead they let ssh verify against
the user's own `~/.ssh/known_hosts` (`StrictHostKeyChecking=yes`). Therefore:

- before the first connection, run `ssh <alias>` in a terminal to confirm once;
- when the key changes ssh refuses, and the app translates the log's
  `Host key verification failed` / `REMOTE HOST IDENTIFICATION HAS CHANGED`
  into "首次连接请先在终端确认 / 密钥已变化（可能是中间人攻击）" (for the first connection, confirm in
  a terminal first / the key has changed (possible man-in-the-middle attack)).

**A bug fixed along the way**: when starting ssh, `SSHMaster` passed `-E <log>`; ssh error output then
went to the log file instead of stderr, so the original `startFailed(result.combinedOutput)` was an
empty string (the UI showed only "SSH 连接失败:" — SSH connection failed:). Now failures include the
log tail, so the error message has content—this also lets the two host-key messages above actually
match their strings.

**UI**: the connection editor added a "连接方式" ("Connection method") choice: manual entry / use
~/.ssh/config. When the latter is selected, only the alias is entered (next to it "选择…" ("Choose…")
lists the concrete hosts in the config, skipping `*`/`?`/`!` wildcards); below it shows the live
`ssh -G` resolved result (e.g. `→ macvm@localhost`, `· ProxyJump bastion`) and warns that the host key
must be confirmed in a terminal on first connection. On save, the resolved host/port/username are
written too, so later config changes do not affect the list display.

**CLI**: `remotedrivectl mount --name N --ssh-config ALIAS --path P` (mutually exclusive with
`--host/--user`), and `remotedrivectl ssh-hosts` lists the aliases in the config and their resolved
results.

**Two small pitfalls encountered**:

1. When the editor switches from "manual entry" to ssh config mode, the "选择…" ("Choose…") menu was
   initially greyed out: the alias list was loaded only in `onAppear` and only when the connection was
   already an alias connection. Now it also loads when the mode changes.
2. With a macOS 13 deployment target, the two-parameter `onChange(of:initial:_:)` (macOS 14+) cannot be
   used; use the single-parameter version.

### 5.11 The remote path defaults to `~/`, and why `~` must be expanded by us

The default remote path for new connections changed from `/` to `~/`: mounting the remote root exposes
things like `/etc` and `/System` wholesale in Finder, while the vast majority of connections only need
their own home directory.

`~` cannot be passed directly to ssh/sshfs:

- **Preflight** uses `ssh <dest> "if [ ! -d '~/Downloads' ] …"`; the path is wrapped in single quotes,
  so the remote shell does not expand `~`, and the result is always "directory does not exist";
- **sshfs** sends the path as-is to sftp-server over SFTP, and the SFTP protocol has no `~` expansion
  either.

So `RemotePath.expand`, after the ControlMaster is established, runs
`ssh -S <socket> <dest> 'printf %s "$HOME"'` once to get the remote home, then substitutes:

- `~`, `~/`, `~/Downloads` → `<home>`, `<home>`, `<home>/Downloads`;
- `~bob/...` is explicitly rejected (it would require another login and another home; no guessing);
- strip redundant trailing `/`; `/` itself stays unchanged;
- only the expanded absolute path is handed to preflight, sshfs, and RunState; `connections.json`
  still stores the `~/…` the user wrote, so it remains valid after changing machines or users.

If `~` expansion fails (e.g. invalid `$HOME`), it is shown as a normal connection error and no
half-mounted state is left behind.



### 5.12 The read-only mount's helper was never killed: the real cause of dead-mount EPERM

The user reported "a newly created `~/` connection errors, and after a restart loopback also errors."
The repeatedly appearing `umount: unmount(/Volumes/RemoteDrive/xxx): Operation not permitted` in the
logs was treated as a timing issue in §5.6, but it is actually a deterministic matching bug:

- after quit, `mount` still shows `fuse-t:/home.host`, but both sshfs and the FUSE-T helper are gone.
- The read-only mount's helper command line is
  `/usr/local/bin/<helper> --volname home.host -r --dontbrowse=true /Volumes/RemoteDrive/home.host`,
  while `CleanupService.findHelperPID` matched the fixed substring
  `--volname <name> --dontbrowse=true` — with `-r` in between, **read-only mounts never matched**.
  So on quit the helper was not stopped, the FUSE-T dead mount stayed in the kernel, and every
  subsequent `umount` returned EPERM. loopback is a read-write mount, which is why the problem
  previously reproduced only on home.host (read-only).

Fixes and related changes:

1. `findHelperPID` now matches by token: `--volname <name>` must be followed by whitespace or end of
   line (which also fixes `home` prefix matching `home.host`), and `isHelperCommand` was extracted with
   unit tests covering the `-r` form.
2. When `umount` is still refused, fall back to DiskArbitration (`DADiskUnmount` +
   `kDADiskUnmountOptionForce`): unmounting is performed with privileges by `diskarbitrationd`, which can
   clear dead mounts left by the helper (helper log from 12:28:49 that day:
   `unmounted=/Volumes/RemoteDrive/home.host,/Volumes/RemoteDrive/loopback detached`).
3. **The DiskArbitration path must not use any Foundation API that stats**: `URL(fileURLWithPath:)`
   calls `lstat` internally, blocks forever on a dead mount, and it once hung the app's launch task (all
   connections stuck at "未连接" (Not Connected)). Switch to `CFURLCreateWithFileSystemPath`, and move
   the entire DA call to a separate thread + timeout (only one in-flight attempt per mount point, to
   avoid piling up threads).
4. On unmount failure **keep the run state**: it is the only record of "mount point ↔ connection"; the
   next launch should keep retrying per connection instead of treating it as an orphan and then having
   the mount flow hit `staleMount`.
5. `AppModel.start()` order is now `checkSetup → reconcile → autoConnect`: reconcile with dead mounts
   can take a dozen seconds, and previously the window would stay at "正在检查环境…" (checking the
   environment…) the whole time.
6. When a connection fails with `staleMount`, clean only that mount point
   (`StaleStateReconciler.clearLeftoverMount`, 20-second retry window), and reconnect once after
   success; if it still fails, show the specific `umount`/DiskArbitration reason in the status and
   suggest `sudo umount -f <挂载点>`.

Verification also exposed three more places that could make the cleanup process "get stuck" or "leave
partial state", all fixed:

7. `removeMountPointIfEmpty` originally used `FileManager.contentsOfDirectory` to test whether the
   directory was empty: `readdir` on a dead mount blocks forever, so the helper hung (`sample` stack at
   `StaleStateReconciler.reconcile → CleanupService.removeMountPointIfEmpty`). Switch to `rmdir(2)`:
   it does not read the directory, returns `ENOTEMPTY` when non-empty, and a leftover `.DS_Store`
   directory is harmless.
8. The master sweep on quit killed processes but did not delete sockets: if quit happened exactly in
   the window where a connection had "master started, state not yet written", the run directory would
   leave `*.sock` behind, and the next launch's cleanup check would report leftovers. Now the force
   sweep also deletes `*.sock` in the run directory (only when no newer instance is running).
9. `remotedrive-unmount` now has a 180-second watchdog: uninterruptible kernel calls (dead-mount
   `readdir`, a stuck `hdiutil detach`) cannot be time-limited from inside the process, so on timeout
   it logs and calls `_exit(1)`, avoiding a zombie helper.

`Scripts/vm-quit-test.sh` was strengthened accordingly: first count the autoConnect connections from
`connections.json`, and wait for **all** sub-mounts to appear before quitting (previously it quit as
soon as one appeared, which could interrupt the second connection mid-mount), and use
`pgrep -f -- "--dontbrowse=true"` to check for leftover helpers (read-only mounts were exactly the case
this signature missed).

Reproduction verification (VM, same day): 3 consecutive rounds of "quit → restart"; after each quit
there were no sub-mounts, the volume was detached, the run directory was empty, no leftover processes,
and the app quit in ~0.5 s; after restart both loopback and home.host (read-only, `~/`) auto-connected;
GUI created a `~/` alias connection and mounted the home directory.

### 5.13 Preferences window and launch behavior

Settings changed from a sheet to a standalone window ("RemoteDrive 设置" ("RemoteDrive Settings"),
`PreferencesView` + `PreferencesModel`), because a sheet attaches to the previous main window and
cannot be used to change settings once that window is closed; and the "启动时打开主窗口" ("Open main
window at launch") preference is exactly what controls whether the window appears.

- Values live in `AppPreferences` (`RemoteDriveCore/Preferences.swift`), with keys `pref.*`, and every
  change is written immediately with `UserDefaults.set`. Reads use `object(forKey:) == nil` to
  distinguish "never set" from "set to false"; otherwise turning a switch off and restarting would be
  overridden by the default value.
- The remote path is written as-is (otherwise the cursor would fight with autocompletion);
  `sanitizeRemotePath` is applied uniformly in `newConnection(username:)`: empty, `~`, relative paths,
  and `~user` all fall back to `~/`.
- The new-connection editor's initial draft comes from
  `PreferencesModel.shared.values.newConnection(username:)`; preferences only pre-fill new connections
  and never go back to modify existing ones.
- After turning off "启动时打开主窗口", `applicationDidFinishLaunching` no longer calls
  `showMainWindow()`. `applicationShouldHandleReopen` must also be implemented: the app is `.accessory`,
  so once the window is closed, Finder/`open RemoteDrive.app` is the only reliable entry point (the
  menu-bar item still has no name in AX, §5.4, so automation cannot click it; on a real machine the
  user can just click the menu-bar icon).
- Automation note: when toggling the launch switch, `set-value` does not commit SwiftUI's TextField
  binding; real input via `type --headed` is required (same issue as §5.8). Tabs are `radiobutton`s in
  AX; `TabView` page content is replaced wholesale when the selection changes, so refs must be fetched
  again.

This debugging round also found that `rmdir(2)` is not always safe:

- Symptom: after "quit while Finder has the RemoteDrive volume open", `umount -f` returns
  `No such file or directory`, but the mount record stays in `mount`; then both the app launch task and
  `remotedrive-unmount`'s `sample` stop at
  `StaleStateReconciler.reconcile → CleanupService.removeMountPointIfEmpty → rmdir`
  (the kernel call is uninterruptible, and the helper finally exits only via the 180-second watchdog).
- Handling: `removeMountPointIfEmpty` still checks `MountTable` first, then dispatches `rmdir` to a
  background queue and waits at most 3 seconds; only one in-flight `rmdir` is allowed per path, to avoid
  queued blocked threads on retries. A delete failure/timeout leaves only an empty directory, which the
  next mount reuses, so launch is unaffected.
- Recovering a stuck VM: when `rmdir`/`umount`/`diskutil unmount force` all fail, use
  `hdiutil detach -force /Volumes/RemoteDrive` (it may first report `drive not detached`, but the volume
  disappears shortly after), then restart the app to re-attach and mount.
- Related but different issue: when Finder has a directory on the volume open, quit cleanup goes
  through the DiskArbitration fallback, and the whole thing may take over 40 seconds; restarting the
  app during this time may cause autoConnect to fail. Close Finder windows before running
  `Scripts/vm-quit-test.sh`.

### 5.14 Disconnect/wake supervisor

The first piece of Phase 3: an sshfs exit no longer silently becomes "disconnected"; the app reports
the cause and reconnects automatically when needed. Implemented in the Reconnection section of `AppModel`;
backoff rules are in `RemoteDriveCore/ReconnectPolicy.swift`; network/wake signals are in
`RemoteDriveApp/Supervisor.swift` (`ReachabilityMonitor`).

- **"User wants it mounted" set**: `desired: Set<UUID>`. `connect` adds, while `disconnect`, host-key
  rejection, and `shutdown` remove. Retry and wake recovery only process connections in `desired`, so a
  manual disconnect is not pulled back by any system event.
- **Exit watching**: after a successful mount, `Task.detached { engine.waitUntilExit() }`; back on the
  main thread it first compares `engines[id] === engine`; when the user disconnects or the app quits,
  the engine has already been removed, so those exits are ignored. Report text =
  `连接已断开（sshfs 退出码 N）` (connection disconnected (sshfs exit code N)) + the last line of the
  sshfs log (≤160 characters, to avoid stuffing a whole `-o debug` log into the status bar).
- **Backoff**: `ReconnectPolicy` is fixed at 2/4/8/16/32/60 seconds, at most 6 attempts; the status
  shows `…；N 秒后重连（第 k/6 次）` (…; reconnecting in N seconds (attempt k/6)); when exhausted, it
  shows "已自动重连 6 次仍未成功，可手动点「连接」" (auto-reconnect failed 6 times; click "连接"
  (Connect) manually) and stops—if the server is really gone, it should not spawn a pile of ssh every
  60 seconds. Manual connections and system recovery events both reset the budget.
- **Network/wake**: `NWPathMonitor` calls back only when the status becomes `.satisfied` (and was not
  before); `NSWorkspace.didWakeNotification` calls back directly; both share a 2-second debounce (on
  wake the two notifications usually arrive one right after the other). Recovery picks only connections
  where `reconnect == true`, the engine is gone, and `MountTable.isMounted` is false—a connection that
  is still mounted means sshfs is alive, so leave it alone.
- **Health check**: every 30 seconds, only for engines in `.mounted` state. First check
  `engine.isRunning` (pure process check, no mount point); then run `ssh -O check` on a background
  thread. The master is judged dead and rebuilt only after two consecutive ticks (~60 seconds), to
  avoid false kills right after wake when the network is not up yet. Rebuild = unmount the old session
  (sshfs + master + mount) → remount via backoff.
- **Retries must also clear stale mounts**: after sshfs is killed, the FUSE-T mount record stays in
  `mount`, so the next `mount()` necessarily throws `.staleMount`. Initially this handling ran only
  when "the user clicks connect", while the reconnect path just requeued; as a result all 6 retries hit
  the stale mount, exhausted the budget, and left a dead mount behind. Now `.staleMount` always goes
  through `recoverStaleMount` (`clearLeftoverMount`, 20-second cleanup window, status shows
  "正在清理残留挂载…" (cleaning up a leftover mount…)), and after cleanup it connects once more with
  `retrying: true`.
- Neither health checks nor exit watching may `stat`/`readdir` on a dead mount: only processes,
  `MountTable`, and log files (§3 invariants).
- `-O check` spawns an ssh each time, so it runs only on a background thread, once every 30 seconds; do
  not immediately assume the connection is broken when it fails—see the two-tick rule above.

### 5.15 Finder eject coordination

**Problem**: clicking "推出" ("Eject") for RemoteDrive in Finder only gets "The disk couldn't be ejected
because the Finder is using it." The real cause is not Finder; NFS sub-mounts from sshfs are still
mounted under the parent volume, so the parent cannot be unmounted.

**Solution**: the app registers a DiskArbitration approval callback (`VolumeEjectCoordinator`). The
system asks before unmounting/ejecting every volume; when asked about `/Volumes/RemoteDrive` and
`MountTable.mountedPaths(under:)` is non-empty:

- return `DADissenterCreate(..., kDAReturnBusy, "RemoteDrive 还有 N 个连接，正在自动断开；请几秒后再次弹出。")`;
  Finder/`diskutil` shows that sentence instead of a generic "in use" (the Chinese text means:
  RemoteDrive still has N connections and is disconnecting automatically; try ejecting again in a few
  seconds);
- at the same time, run "全部断开" ("Disconnect All") on the main thread; when the user ejects a second
  time, the sub-mounts are already cleared, approval returns nil, and the volume ejects normally.
- After the volume has fully disappeared, the 30-second health check sets `setup.volumeReady` back to
  false based on `MountTable`; no extra DA notification is needed.

Pitfalls encountered:

- **Do not register a description-changed callback on the same serial queue as the approval.** The
  first implementation used it to detect "the volume was ejected", and the second `diskutil unmount`
  hung forever (the volume had unmounted successfully, but the command never returned). The reason is
  that calling `DADiskCopyDescription` in the description callback waits for diskarbitrationd, while
  diskarbitrationd was waiting for the approval reply queued on the same serial queue—a mutual
  deadlock. Removing that callback and switching to health-check polling of the mount table restored
  normal behavior. `DADiskCopyDescription` inside the approval callback (used to get the volume path)
  is fine by itself, but do not put any other callback that queries DA back onto that queue.
- **Approval does not require root**: a dissenter returned by a normal user process takes effect
  (`diskutil unmount` reports `Dissented by PID <app>`), so no administrator password is needed,
  matching project constraints.
- **Quit cleanup must stop the coordinator first**: `shutdown()` calls `ejectCoordinator.stop()` before
  launching `remotedrive-unmount` (this only flips the gate; it does not unregister the callback).
  Otherwise the helper's `hdiutil detach` would be rejected by its own app's approval, and quit cleanup
  would hang.
- **Concurrent attach race**: after eject, click "全部连接" ("Connect All") and both connections find
  the volume absent → both `hdiutil attach` the same sparsebundle; the loser reports
  `attach failed - no mountable file systems` and leaves a "disk attached, volume not mounted" state.
  Now `SparsebundleManager` serializes `attach`/`detach`/`ensureAttached` with an in-process
  `NSRecursiveLock`, and re-checks `isAttached` inside the lock.
- The second eject can still occasionally fail (`failed to unmount`, no dissenter text): the FUSE-T
  helper takes a few seconds to truly release after the sub-mount disappears from the mount table, and
  the volume is still marked busy by the kernel during that time. Click once more; this is also why the
  dissenter tells the user to "try again in a few seconds".

### 5.16 Diagnostics bundle, log rotation, and connection-name rules

**Problem**: a useful bug report needs versions, the mount table, and recent logs, but logs can contain
credentials (askpass tokens, `ssh://user:password@host` URLs), `unmount.log` grows forever, and names
with internal whitespace break `OpenSSH -o Option=value` and FUSE-T option parsing.

**Solution**:

- `Diagnostics.makeReport` (RemoteDriveCore) produces plain text: app/macOS/arch, FUSE-T package
  version, `sshfs --version`, the mount table from `MountTable.entries()` (never a stat), connection
  metadata (destination, remote path, flags, auth kind — never secrets), and the tail of each
  per-connection sshfs/master log plus `unmount.log` (last 64 KB / 120 lines, read with `FileHandle`).
- Every report is passed through `Diagnostics.redact`: `<key>=value` / `<key>: value` is replaced with
  `<redacted>` for `passphrase`, `passwd`/`passphrase`, `secret`, and `token`, and
  `ssh://user:password@` loses the password. The patterns are deliberately narrow so ordinary prose
  survives. `publickey,password,keyboard-interactive` in ssh debug output is **not** a
  `key=value` pair and stays; that is an auth-method list, not a credential.
- "复制诊断信息" ("Copy Diagnostics") lives in the main-window footer and the menu-bar menu. It builds the
  report with `Task.detached` (it runs `pkgutil`/`sshfs --version`), copies it to `NSPasteboard`, and
  writes `~/Library/Logs/RemoteDrive/diagnostics-<yyyyMMdd-HHmmss>.txt` (0600 inside a 0700 directory).
  The result is shown through the normal alert, so the user sees the saved path.
- `LogRotation.rotateIfNeeded` is called by `HelperLog.write`: above 256 KB, `unmount.log` becomes
  `unmount.log.1`, older archives shift, and at most two are kept. Without this the append-only file
  grows for the lifetime of the installation.
- `ConnectionName.sanitize` now replaces runs of whitespace with `-` after trimming (previously only
  leading/trailing whitespace was removed), precomposes to NFC, and `isSafe` rejects any remaining
  whitespace. This keeps ControlPath/run-state/log names safe for `-o` option parsing. Tests cover
  spaces, Chinese/emoji names, decomposed accents (`cafe\u{301}` → `café`), and the 64-character limit.
- Volume-name conflicts are surfaced instead of hidden: `SparsebundleManager.isAttached()` only reports
  attached when `hdiutil info` shows the volume at `/Volumes/RemoteDrive` is backed by *our* sparsebundle.
  A bare mount-point check is not enough: with another disk already named `RemoteDrive`, the old check
  said "attached", `autoConnect` mounted connections into the foreign volume, and quitting would detach
  the user's disk. Now the attach lands on "RemoteDrive 1", is detected by `conflictingMountPoint()`,
  detached again, and the reason is stored in `SetupStatus.volumeIssue` (shown in red by `SetupView`).
  Tests in `SparsebundleManagerTests` cover the ownership parse, the not-mounted case, and the ` 1` suffix.

**Pitfall**: the redaction keys are built from Unicode escapes in the source. A plain CJK literal in a
Swift regex is easy to mangle with an editor that normalizes text, and a missing alternative fails
open (the secret is printed). Keep the tests (`DiagnosticsTests.redactsCredentialLookingValues`) next to
the pattern.

### 5.17 Localization: only SwiftUI literals are automatic

**Problem**: the UI was hard-coded Chinese. English support should follow the system language without
maintaining a parallel string catalog in code, and it must not break the Chinese UI.

**Solution**:

- The `.strings` keys are the Chinese source strings. `Resources/en.lproj/Localizable.strings` maps
  them to English; `Resources/zh-Hans.lproj/Localizable.strings` maps each key to itself. SwiftUI
  resolves `Text("…")`, `Button("…")`, `TextField` labels/prompts, toggle titles, and window titles
  against `Bundle.main` with no call-site changes.
- `Scripts/build-app.sh` copies `Resources/*.lproj` into `Contents/Resources`; `Info.plist` declares
  `CFBundleDevelopmentRegion=en` and `CFBundleLocalizations=[en, zh-Hans]`. SwiftPM itself is not used
  for these resources, because SwiftUI would then need an explicit bundle on every call.
- Anything that reaches the UI as a `String` (connection status labels, alerts, the summary line,
  login-item and eject messages) is **not** localized automatically. Those call `localized(key, args…)`
  (RemoteDriveCore), which uses `NSLocalizedString` in `Bundle.main` and `String(format:)`.
- `localized(key)` with no arguments returns the lookup unchanged, so a literal `%` in a translation is
  not treated as a format specifier. Interpolated keys must use `%@`/`%lld` and match the argument types
  (`Int` → `%lld`).

**Pitfalls**:

- `Text(isNew ? "新建连接" : "编辑连接")` and `Button(isNew ? "添加" : "保存")` infer `String`, so they
  bypass localization; wrap them in `LocalizedStringKey(...)`. The same applies to a computed summary
  string — use `localized`, not `Text(summary)`.
- A missing key fails open to Chinese, which is readable but means an English user sees a stray Chinese
  label. After adding UI text, add the key to `Resources/en.lproj/Localizable.strings` (and regenerate
  the zh table).
- Forcing a language for testing uses the per-app preference:
  `defaults write com.remotedrive.app AppleLanguages -array en` (or `zh-Hans`) and relaunch. The VM's
  system preference is `en-CN`, so deleting the override yields English.
- Mount-layer errors (`SparsebundleError`, `SSHFSSessionError`, sshfs output) still carry Chinese
  `description` strings; they are shown verbatim in the fail row/alert. See §6.

### 5.18 A dead FUSE-T mount can vanish from `getmntinfo` and still block `readdir`

**Problem**: after rapid quit/relaunch rounds, loopback stayed at "准备磁盘映像…" ("Preparing disk
image…") for minutes while home.host mounted normally. A `sample` of the app showed the mount thread
blocked in:

```
MountEngine.mount → FileManager.contentsOfDirectory(atPath:)
  → _URLEnumeratorGetNextURL → open   (stuck in the kernel)
```

`mount` no longer listed `/Volumes/RemoteDrive/loopback`, so `MountTable.isMounted` was false; the
FUSE-T kernel state still routed lookups for that directory to a dead filesystem, and the first
`open` blocked forever. This is exactly the project's "never stat/readdir a mount point" rule, but the
check had slipped through because it ran **after** the `getmntinfo` check and assumed that was enough.

**Solution**: `MountPointProbe.inspect(path)` (RemoteDriveCore):

- returns `.blocked` immediately when `MountTable.isMounted(path)` is true;
- otherwise runs `rmdir(2)` on a background queue with a 3-second bound. `rmdir` does not take the
  dead lookup path; on the stuck directory it returned `0` at once, which both proved it was empty and
  removed the dead dentry;
- `ENOENT` → `.ready`; `ENOTEMPTY` → try removing `.DS_Store`/`.fseventsd` and retry once, then
  `.nonEmpty`; any other error or a timeout → `.blocked`;
- only one probe per path may be in flight (a timed-out kernel call cannot be cancelled, so a retry
  must not pile up worker threads).

`MountEngine` now probes **after** `ensureAttached()` (the parent volume must exist) and maps
`.blocked` to `.staleMount`, which triggers the existing automatic recovery, and `.nonEmpty` to
`mountPointNotEmpty`. `SSHFSSession.prepareMountPoint` uses the same probe, then creates the directory
with `mkdir(..., 0700)`; a blocked probe there is `mountPointBlocked`.

**Pitfalls**:

- Do not reintroduce `FileManager.fileExists` / `contentsOfDirectory` for this check. `rmdir` is the
  only operation that both tests emptiness and clears the dead dentry without blocking.
- The probe must run after the volume is attached. Before that, `/Volumes/RemoteDrive` does not exist;
  `rmdir` would return `ENOENT` (`.ready`) and an early `mkdir` would fail on the missing parent.
- A `.blocked` result does not always mean "mounted": it also covers `EBUSY`, `ENOTDIR`, permission
  errors, and a timed-out probe. The app treats it as a stale mount and retries with backoff.
- The probe and `CleanupService.removeMountPointIfEmpty` must run `rmdir` on a **dedicated `Thread`**, not
  on `DispatchQueue.global(qos: .utility)`. Under load (88 parallel tests on a CI runner) a global worker
  can be scheduled after the 3 s timeout, so a healthy directory is reported as `.blocked` or left behind.
  Tests pass `inspect(_:timeout: 30)`; production keeps the 3 s bound.
- This bug also explains the previously flaky quit-test rounds: one connection was silently stuck at
  the first stage while the test counted submounts.

### 5.19 Cancelling an in-progress connection

`MountEngine` already had a `cancelled` flag checked at every stage boundary, and `AppModel.disconnect`
already dropped the engine and called `unmount()` (which sets the flag and stops askpass/master/sshfs).
The missing piece was the UI: the row button was disabled while `.connecting`. It now shows
"取消连接" ("Cancel Connection") for a busy row and calls the same `disconnect` path; the menu item
disconnects a busy connection too. The in-flight `mount` then throws `.cancelled`, but its completion
handler ignores the error because the engine was already removed (`engines[id] === engine` fails), so
the row stays at "未连接" ("Not connected") with no error alert.

### 5.20 A sparsebundle attached without a mount point blocks every relaunch

**Problem**: quitting while an attach/detach is in flight, or a crash during `hdiutil attach`, can leave
the sparsebundle attached with its partitions visible (`/dev/disk5`, `disk5s1`) but no mount point and no
`/Volumes/RemoteDrive`. The next launch then fails at `hdiutil attach` with `Resource busy` forever; the
setup page shows "挂载 sparsebundle 失败: hdiutil: attach failed - Resource busy" and no connection can
mount. This was reproduced on the VM by installing a new build while the old app was still tearing down.

**Solution**: `SparsebundleManager` now parses the full `hdiutil info -plist` attachment (mount point plus
`dev-entry` list), not just the mount point:

- `isAttached()` is true only when this image is attached *and* mounted at `/Volumes/RemoteDrive` (the
  ownership check from §5.16).
- `attach()` and `detach(force:)` detect an attachment with no mount point and run
  `hdiutil detach /dev/diskN -force` on the whole-disk node (`^/dev/disk[0-9]+$`; partitions and APFS
  containers go with it), then attach normally.
- An attachment mounted somewhere else (for example `RemoteDrive 1`) is reported as
  `volumeNameConflict` instead of being re-attached.

**Pitfall**: detach the whole disk, not a partition. `hdiutil detach /dev/disk5s1` can report success
while the image stays attached; only detaching `/dev/disk5` releases it.

### 5.21 Update checks must compare the release tag, not `CFBundleShortVersionString`

**Problem**: every 0.3.0 prerelease shares `CFBundleShortVersionString = 0.3.0`, so comparing it with
the GitHub tag `v0.3.0-alpha.3` reports the installed app as *newer* than the release (SemVer sorts a
release after its prereleases). The app would never see an alpha update, and a manual check would claim
it is up to date.

**Solution**: `Scripts/build-app.sh` embeds `RemoteDriveVersion`:

- when `HEAD` has an exact `v*` tag (the release workflow checks out the tag), it is that tag without
  the `v` (`0.3.0-alpha.3`);
- otherwise it falls back to `VERSION`, which is correct for local builds that are not released.

`UpdateChecker` compares `RemoteDriveVersion`; Diagnostics prints the same value. CI derives the
expected value the same way (a main build of the release commit is already tagged, so asserting
`VERSION` alone races the tag push), and the release workflow asserts it equals the tag.

**Feed selection**: the checker reads `GET /repos/heruiwoniou/RemoteDrive/releases` and keeps
non-draft entries. `/releases/latest` cannot be used because GitHub excludes prereleases and every
RemoteDrive release is one. Entries with an unparsable tag or a non-`github.com` page are skipped; if no
usable entry remains, the check reports an error rather than "up to date".

**Privacy and failure behavior**: requests use an ephemeral `URLSession` (no cookies or cache), a
`User-Agent` containing only the app version, and no other headers with identity. A successful check
stores a timestamp and the last announced tag in `UserDefaults`; automatic checks run at most once a
day, and a version is announced automatically only once. Network and HTTP errors are reported only for
manual checks and are otherwise silent. The update alert also says that preview builds are ad-hoc
signed and must be allowed again under Privacy & Security after downloading (remove that sentence when
Developer ID signing lands).

**Transient failures are retried**: a manual check once failed with a TLS handshake error right after an
app install and succeeded when repeated seconds later; 100 successive TLS connections from the same VM
then completed without a failure, so it is a one-off transport problem rather than a feed or app issue.
`UpdateChecker` now tries the request up to `maxAttempts` (3) times when a `URLError` is transient
(`secureConnectionFailed`, `networkConnectionLost`, `timedOut`, `cannotConnectToHost`, `dnsLookupFailed`,
`notConnectedToInternet`), with a 400 ms then 800 ms backoff; the request is idempotent. HTTP errors
such as a rate limit are reported immediately, and every transport error is wrapped in
`UpdateCheckError.requestFailed` so the alert shows one consistent message.

**Why no in-place install**: Sparkle 2 validates that an update has a valid code signature and that its
designated requirement matches the installed app. Ad-hoc signatures have no Team ID and their
designated requirement is pinned to the cdhash, which changes on every build, so a preview build cannot
update itself reliably. The alert therefore opens the GitHub release page; Sparkle stays a Phase 4 item
for after Developer ID signing (`docs/release.md` §6).

### 5.22 A SIGTERM while a modal alert is up must still quit

**Problem**: `NSAlert.runModal` (the update alerts) and `NSOpenPanel` (choosing a key file) run the main
run loop in `NSModalPanelRunLoopMode`, which does not drain the main dispatch queue. The quit signal
handler was a `DispatchSourceSignal` on the main queue, so a SIGTERM from logout, Activity Monitor or
`kill` while an alert was open was never processed; `NSApp.terminate` is deferred in that state too. On
the VM the app ignored SIGTERM for over 60 seconds and only `SIGKILL` stopped it, after which the
sub-mounts stayed up until a manual cleanup. Adding the modal mode to the common modes does not help,
because the main queue is not a run-loop source that would then fire.

**Solution**: the POSIX handler only writes one byte to a self-pipe
(async-signal-safe); a `CFFileDescriptor` run-loop source registered in `defaultMode`, `commonModes` and
`NSModalPanelRunLoopMode` calls `AppModel.shutdown()` on the main thread and then `exit(0)`. Unlike the
main dispatch queue, a run-loop source is serviced by the modal loop too, so it fires during an alert and
costs nothing while idle. Verified on the VM: with the "up to date" alert on screen, `kill -TERM` exits
the app right away and `remotedrive-unmount` detaches the volume and empties the run directory (84 s in
that run because the kernel kept a dead mount busy; the normal quit path is unchanged). Do not replace
this with a main-queue `DispatchSource` or a polling timer.

## 6. Known Gaps

- **Login item**: `SMAppService` is integrated (see §5.9); "auto-launch after login" still needs manual
  logout verification.
- **Preferences**: there is a three-page settings window (see §5.13), but no conditional logic such as
  "open the main window only on first launch"; only a global switch.
- **ssh config alias**: the host key is entirely delegated to the user's `~/.ssh/known_hosts`; alias
  connections never show the in-app fingerprint confirmation sheet; the first connection must be
  accepted in a terminal first.
- **Menu-bar detail**: menu items show only the connection name and status symbol, with no per-connection
  submenu (disconnect / show in Finder).
- **Visual acceptance of the Finder sidebar and menu-bar item**: see §5.8; requires manual checks or
  screen-recording permission.
- **Immediate restart after quit**: the new instance retries connections occupied by the old instance,
  and when a connection encounters a stale mount it automatically performs targeted cleanup
  (`clearLeftoverMount` + DiskArbitration, see §5.12); currently it reconnects only once, the cleanup
  window is 20 seconds, and in extreme cases the user still needs to click "连接" ("Connect") once more.
- **Auto-reconnect boundaries**: only applies to connections with "断线重连" ("Reconnect on disconnect")
  checked; at most 6 attempts (~2 minutes), after which the user must click "连接" manually. Health
  checks run every 30 seconds, and the master needs two consecutive ticks to rebuild, so in the worst
  case the mount stays stuck for about a minute first; during that time accessing the dead mount may
  still block (FUSE-T behavior; the app cannot avoid it).
- **Localization coverage**: UI chrome, statuses, alerts, preferences, and the editor follow the system
  language; low-level mount/session error details are still Chinese, and the menu-bar *menu* itself was
  not re-verified in AX (the status item still has no name, see §5.4).
- **Finder Eject**: ejecting the parent volume is now handled by the DiskArbitration approval (§5.15):
  when there are connections it prompts and disconnects automatically, and the second eject succeeds.
  Ejecting a sub-mount by itself still fails (sub-mounts are not intercepted); use the app to
  disconnect the corresponding connection. Cleanup can still be slow while Finder is browsing the
  volume (DiskArbitration fallback).

## 7. Reproduction

```bash
# Build the .app (ad-hoc signed)
Scripts/build-app.sh

# Unit tests
swift test

# Install to the VM and launch
Scripts/install-vm-app.sh macvm.host
ssh macvm.host 'open ~/Applications/RemoteDrive.app'

# Quit and check cleanup
ssh macvm.host 'pkill -TERM -f "RemoteDrive.app/Contents/MacOS/RemoteDrive"; sleep 3; mount | grep RemoteDrive'

# Quit cleanup regression (launch → wait for mounts → SIGTERM → check mounts/volume/run directory/leftover processes)
scp -q Scripts/vm-quit-test.sh macvm.host:bin/ && ssh macvm.host '~/bin/vm-quit-test.sh 3'

# Manual recovery (while the app is not running)
ssh macvm.host '~/Applications/RemoteDrive.app/Contents/MacOS/remotedrive-unmount --all --detach'
```

The helper's log is at `~/Library/Logs/RemoteDrive/unmount.log`; on failure it includes the `umount`
error output.
