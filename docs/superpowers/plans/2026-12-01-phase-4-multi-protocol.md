# Phase 4 — Multi-Protocol Support Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let a connection choose SSH, SFTP, WebDAV or FTP while keeping one `RemoteDrive` volume, one subdirectory per connection, and the existing quit/relaunch invariants.

**Architecture:** `Connection` gains a protocol; `MountEngine` stays the public entry point and routes to a protocol backend. SSH and SFTP use the existing sshfs + ControlMaster path unchanged. WebDAV and FTP use the system network-filesystem stack through `NetFSMountURLAsync`, which takes credentials in memory, suppresses the authentication UI, and accepts `MNT_DONTBROWSE` and `MNT_RDONLY` mount flags. `RunState` records the backend so `remotedrive-unmount` can tear down native mounts after the app exits.

**Tech Stack:** Swift 6 tools / Swift 5 language mode, swift-testing, macOS 13+, NetFS (`NetFSMountURLAsync` / `NetFSMountURLCancel`), Keychain / `SecretFileStore`, `getmntinfo` (`MountTable`).

**Spec:** [docs/roadmap.md](../../roadmap.md) § Phase 4 (merged in #22), [docs/architecture.md](../../architecture.md), [docs/phase-2-app.md](../../phase-2-app.md) §4/§5.

## Global Constraints

- Runtime paths must not contain spaces.
- Any call that stats/readdirs a dead mount is forbidden (`FileManager.fileExists`, `contentsOfDirectory`, `URL(fileURLWithPath:)`, `standardizedFileURL`). Determine mounts only with `MountTable` (`getmntinfo`), delete empty mount-point directories with `rmdir(2)`, and pass paths to the system with `CFURLCreateWithFileSystemPath`.
- On quit the app only stops its own processes; it never unmounts inside the app. `remotedrive-unmount` performs unmounts. Keep the run state when an unmount fails; after a force sweep delete `*.sock` files in the run directory.
- `CleanupService.findHelperPID` must token-match `--volname <name>`.
- SSH config aliases are passed through as-is; never add `-p`/`UserKnownHostsFile` for alias connections.
- Do not ask for admin passwords and do not modify TCC; privileged operations stay manual.
- Credentials never appear in argv, logs, `connections.json`, or the diagnostics report.
- Commit messages are English and carry no `Co-Authored-By` or generator signature; chat may be Chinese.
- Tests use swift-testing; the deployment target is macOS 13; the two-parameter `onChange(of:initial:_:)` must not be used.
- Update the docs with the behaviour: feature status → `docs/phase-2-app.md` §3/§4, pitfalls → §5.x, invariants → `docs/maintenance.md` §3.

## Review Focus

The spec does not name these; each is pinned to a test in the task that owns the code.

1. A WebDAV/FTP password reaching `ps`, argv, a log or the diagnostics report. Pinned in Task 5 (`webDAVURLNeverContainsThePassword`, `redactsHTTPAndFTPUserInfo`) and Task 6.
2. `MNT_DONTBROWSE` not taking effect, so sub-mounts become separate Finder Locations. Pinned in Task 5/6 VM checks and `nobrowseAndReadOnlyFlagsAreAlwaysRequested`.
3. An old `connections.json` or run-state file without the protocol field failing to decode after upgrade. Pinned in Task 2/3.
4. A native mount surviving quit, or the detached helper unmounting the fresh instance's mount during a relaunch race. Pinned in Task 3 (reconciler) and Task 7 (VM round).
5. A server that mounts but rejects writes (WebDAV Class 1, FTP), or a native mount that vanishes without a process exit, leaving the UI on 「已连接」. Pinned in Task 5/6 (read-only and failure tests) and Task 7 (health check).

---

### Task 1: Spike — native WebDAV/FTP mounts and the credential route

**Files:**
- Create: `docs/phase-4-spike.md`
- Scratch (not committed): `/tmp/p4-spike/`

**Interfaces:**
- Produces: the per-protocol route recorded in `docs/phase-4-spike.md`, consumed by Tasks 5 and 6.

- [ ] **Step 1: Start local servers on the VM**

WebDAV (run inside `ssh macvm.host`):

```bash
python3 -m pip install --user wsgidav cheroot
mkdir -p /tmp/p4-spike/webdav
python3 -m wsgidav --host=127.0.0.1 --port=8080 --root=/tmp/p4-spike/webdav --auth=anonymous
```

Expected: `curl -s -o /dev/null -w '%{http_code}\n' -X PROPFIND -H 'Depth: 0' http://127.0.0.1:8080/` prints `207`.

FTP (a small script in `/tmp/p4-spike/ftp.py`):

```python
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler
from pyftpdlib.servers import FTPServer
auth = DummyAuthorizer()
auth.add_user("test", "test", "/tmp/p4-spike/ftp", perm="elradfmw")
handler = FTPHandler
handler.authorizer = auth
FTPServer(("127.0.0.1", 2121), handler).serve_forever()
```

Expected: `curl -s ftp://test:test@127.0.0.1:2121/` lists an empty directory.

- [ ] **Step 2: Prove the mount tools work and honor `nobrowse`**

```bash
mkdir -p /Volumes/RemoteDrive/spike-webdav
mount_webdav -o nobrowse http://test:test@127.0.0.1:8080/ /Volumes/RemoteDrive/spike-webdav
mount | grep spike-webdav          # expect fstype webdav
echo hi > /Volumes/RemoteDrive/spike-webdav/a.txt
umount /Volumes/RemoteDrive/spike-webdav
pgrep -fl webdavfs_agent           # expect nothing for this mount
```

Expected: the mount succeeds, the write lands, and Finder's Locations does not gain `spike-webdav` (check with `agent-desktop snapshot --app Finder` or manually).

Repeat for FTP with `mkdir /Volumes/RemoteDrive/spike-ftp; mount_ftp ftp://test:test@127.0.0.1:2121/ …`; `touch` must fail (read-only), `umount` must succeed and leave no `ftpfs_agent`.

- [ ] **Step 3: Prove an in-memory credential route with NetFS**

Create `/tmp/p4-spike/netfs-mount.swift`:

```swift
import Darwin
import Foundation
import NetFS

let args = CommandLine.arguments
// args: url user password mountpoint
let url = URL(string: args[1])! as CFURL
let mountpath = URL(fileURLWithPath: args[4])! as CFURL
let open: CFMutableDictionaryRef = [
    kNAUIOptionKey as String: kNAUIOptionNoUI,
    kNetFSAllowLoopbackKey as String: true,
] as CFMutableDictionary
let flags = MNT_DONTBROWSE | MNT_RDONLY
let mount: CFMutableDictionaryRef = [
    kNetFSMountAtMountDirKey as String: true,
    kNetFSMountFlagsKey as String: NSNumber(value: flags),
    kNetFSSoftMountKey as String: true,
] as CFMutableDictionary
var mounts: Unmanaged<CFArray>?
let status = NetFSMountURLSync(url, mountpath, args[2] as CFString,
                               args[3] as CFString, open, mount, &mounts)
print("status=\(status)")
```

Compile and run:

```bash
swiftc -o /tmp/p4-spike/netfs-mount /tmp/p4-spike/netfs-mount.swift
/tmp/p4-spike/netfs-mount http://127.0.0.1:8080/ test test /Volumes/RemoteDrive/spike-webdav
ps -axo pid=,command= | grep -i spike-webdav   # must show no password
```

Expected: status 0, a `webdav` mount appears, writes work unless `MNT_RDONLY`, and no process command line contains the password. Then repeat with the FTP URL (plain HTTP only for WebDAV, since the local server has no TLS).

If the synchronous call hangs (as it does against a closed port), redo the probe with `NetFSMountURLAsync` + `NetFSMountURLCancel` after a deadline and record whether the cancellation arrives.

- [ ] **Step 4: Record the findings**

Write `docs/phase-4-spike.md` with one table row per protocol: working route (`NetFSMountURLSync`, `NetFSMountURLAsync`, `mount_webdav`/`mount_ftp`, or none), fstype in `mount`, `nobrowse` evidence, credential exposure (argv / ps / log), read-only enforcement, unmount and agent-exit behaviour, and the test server. Include the exact commands.

- [ ] **Step 5: Decision gate**

If NetFS mounts both schemes with in-memory credentials, Tasks 5 and 6 use it. If NetFS mounts WebDAV but not FTP, Task 6 stops and asks the user whether to accept rclone as a new guided-install dependency. If neither works without credentials in argv, stop and ask before Task 5; do not ship URL userinfo.

- [ ] **Step 6: Commit**

```bash
git add docs/phase-4-spike.md
git commit -m "Record the native WebDAV/FTP mount spike"
```

---

### Task 2: Protocol, validation and the `connections.json` migration

**Files:**
- Modify: `Sources/RemoteDriveCore/Connection.swift`
- Test: `Tests/RemoteDriveCoreTests/ConnectionProtocolTests.swift` (create)
- Test: `Tests/RemoteDriveCoreTests/ConnectionValidationTests.swift`

**Interfaces:**
- Produces: `ConnectionProtocol` (`.ssh`, `.sftp`, `.webdav`, `.ftp`), `Connection.protocolKind: ConnectionProtocol`, `Connection.webdavSecure: Bool`, `Connection.displayDestination: String`, `ConnectionValidationError.ftpRequiresReadOnly`, `ConnectionValidationError.invalidWebDAVPath`.
- Consumes: nothing.

- [ ] **Step 1: Write the failing migration and validation tests**

In `ConnectionProtocolTests.swift`:

```swift
import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Connection protocol")
struct ConnectionProtocolTests {
    @Test func oldConnectionJSONWithoutProtocolDecodesAsSSH() throws {
        let json = """
        [{"id":"11111111-1111-1111-1111-111111111111","name":"dev",
          "host":"example.com","port":22,"username":"me",
          "remotePath":"/home/me","auth":{"kind":"agent"},
          "readOnly":false,"autoConnect":false,"reconnect":true,
          "serverAliveInterval":15,
          "createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"}]
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("conn-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: url)
        let store = ConnectionStore(fileURL: url)
        #expect(try store.load().first?.protocolKind == .ssh)
    }

    @Test func protocolSurvivesARoundTrip() throws {
        for kind in ConnectionProtocol.allCases {
            let original = Connection(name: "dev", host: "example.com",
                                      username: "me", remotePath: "/",
                                      auth: .agent, protocolKind: kind)
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(Connection.self, from: data)
            #expect(decoded.protocolKind == kind)
        }
    }
}
```

In `ConnectionValidationTests.swift` add `protocolKind:` and `webdavSecure:` parameters to the helper, plus:

```swift
@Test func ftpMustBeReadOnly() {
    #expect(throws: ConnectionValidationError.ftpRequiresReadOnly) {
        try connection(protocolKind: .ftp, readOnly: false).validate()
    }
    try connection(protocolKind: .ftp, readOnly: true).validate()
}

@Test func webDAVPathMustStartWithASlash() {
    #expect(throws: ConnectionValidationError.invalidWebDAVPath) {
        try connection(protocolKind: .webdav, remotePath: "dav").validate()
    }
    try connection(protocolKind: .webdav, remotePath: "/dav").validate()
}

@Test func displayDestinationUsesTheProtocolScheme() {
    #expect(connection(protocolKind: .webdav, webdavSecure: true, remotePath: "/dav")
        .displayDestination == "https://example.com:443/dav")
    #expect(connection(protocolKind: .ftp).displayDestination
        == "ftp://example.com:21/")
}
```

- [ ] **Step 2: Run the tests and watch them fail**

Run: `swift test --filter ConnectionProtocol`
Expected: compile error / failing assertions because the enum and properties do not exist.

- [ ] **Step 3: Implement the model**

In `Connection.swift`:

```swift
public enum ConnectionProtocol: String, Codable, CaseIterable, Sendable {
    case ssh, sftp, webdav, ftp
}
```

Add to `Connection` (init parameters with defaults so existing call sites compile):

```swift
public var protocolKind: ConnectionProtocol   // default .ssh
public var webdavSecure: Bool                 // default true
```

Implement `init(from:)` manually, decoding every existing field and:

```swift
protocolKind = try container.decodeIfPresent(ConnectionProtocol.self, forKey: .protocolKind) ?? .ssh
webdavSecure = try container.decodeIfPresent(Bool.self, forKey: .webdavSecure) ?? true
```

Leave `encode(to:)` synthesized.

`displayDestination`:

- `.ssh`/`.sftp`: existing `username@host` form.
- `.webdav`: `"\(webdavSecure ? "https" : "http")://\(host):\(port)\(normalizedPath)"`.
- `.ftp`: `"ftp://\(host):\(port)\(normalizedPath)"`.

Validation branches:

- `.ssh`/`.sftp`: existing rules; `sshConfigAlias` allowed for both.
- `.webdav`: host/port/username rules; `remotePath` must start with `/` and contain no whitespace; `auth.kind == .key` requires a key path only for SSH-family protocols.
- `.ftp`: same host/port/username rules; `readOnly` must be `true`; `remotePath` empty or starting with `/`, no whitespace.
- `sshConfigAlias` is rejected (`invalidSSHConfigAlias`) when the protocol is `.webdav` or `.ftp`.

Add the two new `ConnectionValidationError` cases with Chinese descriptions:
`"FTP 目前只支持只读挂载"` and `"WebDAV 路径必须以 / 开头"`.

- [ ] **Step 4: Run the tests and the whole suite**

Run: `swift test`
Expected: all tests pass; the count grows by the new cases.

- [ ] **Step 5: Commit**

```bash
git add Sources/RemoteDriveCore/Connection.swift Tests/RemoteDriveCoreTests/ConnectionProtocolTests.swift Tests/RemoteDriveCoreTests/ConnectionValidationTests.swift
git commit -m "Add a protocol to the connection model"
```

---

### Task 3: MountEngine backend seam, RunState and cleanup

**Files:**
- Create: `Sources/RemoteDriveCore/MountBackend.swift`
- Create: `Sources/RemoteDriveCore/SSHMountBackend.swift`
- Modify: `Sources/RemoteDriveCore/MountEngine.swift`
- Modify: `Sources/RemoteDriveCore/RunState.swift`
- Modify: `Sources/RemoteDriveCore/StaleStateReconciler.swift`
- Modify: `Sources/RemoteDriveCore/Diagnostics.swift`
- Test: `Tests/RemoteDriveCoreTests/MountBackendRoutingTests.swift` (create)
- Test: `Tests/RemoteDriveCoreTests/RunStateStoreTests.swift`
- Test: `Tests/RemoteDriveCoreTests/DiagnosticsTests.swift`

**Interfaces:**
- Produces: `protocol MountBackend: AnyObject { var processPID: Int32? { get }; var isRunning: Bool { get }; var logURL: URL? { get }; func mount(progress: (MountStage) -> Void) throws; func unmount(); func prepareForQuit(wait: TimeInterval); func waitUntilExit() -> Int32?; func transportIsAlive() -> Bool }`
- Produces: `MountEngine.init(connection:secretProvider:backendFactory:)` (internal factory seam; the public convenience init is unchanged), `RunState.protocolKind`, `RunState.socketPath: String?`.
- Consumes: `ConnectionProtocol` from Task 2.

- [ ] **Step 1: Write the failing routing and state tests**

`MountBackendRoutingTests.swift` uses a fake backend and a factory that records the request:

```swift
final class FakeBackend: MountBackend {
    var didMount = false, didUnmount = false
    var mountError: Error?
    var processPID: Int32? { nil }
    var isRunning = true
    var logURL: URL? { nil }
    func mount(progress: (MountStage) -> Void) throws {
        didMount = true
        if let mountError { throw mountError }
    }
    func unmount() { didUnmount = true }
    func prepareForQuit(wait: TimeInterval) {}
    func waitUntilExit() -> Int32? { nil }
    func transportIsAlive() -> Bool { true }
}
```

Tests:

- `sshAndSFTPRouteToTheSSHBackend`: `MountEngine(connection: sftp, secretProvider: nil, backendFactory: { _ in fake })`; `try engine.mount(trustNewHostKey: false, ensureVolume: false)`; expect `fake.didMount`.
- `aFailedMountUnwindsTheBackend`: the fake throws; expect `fake.didUnmount`.
- `runStateWithoutProtocolDecodesAsSSH`: decode a JSON fixture missing `protocolKind`; expect `.ssh`.
- `runStateRoundTripKeepsTheProtocol`: encode/decode a `.webdav` state.

Mark this suite `.serialized` and point `REMOTEDRIVE_HOME`, `REMOTEDRIVE_RUNTIME` and `REMOTEDRIVE_VOLUME_ROOT` at a throwaway directory (the `RunStateStoreTests` pattern), because `RemoteDrivePaths` reads the environment on every access.

Diagnostics tests:

- `reportNamesTheConnectionProtocol`: `makeReport` contains `protocol=webdav`.
- `redactsHTTPAndFTPUserInfo`: `Diagnostics.redact("https://me:s3cret@example.com/dav\nftp://me:s3cret@example.com/")` contains no `s3cret`.

- [ ] **Step 2: Run the tests and watch them fail**

Run: `swift test --filter MountBackendRouting`
Expected: compile failure (`MountBackend` does not exist) and the diagnostics assertions fail.

- [ ] **Step 3: Extract the SSH backend**

Move the SSH-specific code out of `MountEngine` into `SSHMountBackend` without changing behaviour: askpass server, host-key verification (`trustRequired` / `unexpectedHostKeyChange`), `SSHMaster` start and preflight, `resolveRemotePath`, `SSHFSSession` mount/unmount, `terminateForQuit`, log tail. The backend receives the connection, mount point, secret provider and mount timeout.

`MountEngine` keeps the protocol-independent prologue: `validate`, `ensureDirectories`, the `alreadyMounted` run-state check, `SparsebundleManager().ensureAttached()`, `MountPointProbe.inspect`, `progress(.volume)`, backend selection, `RunStateStore.save`, `unmount`, `prepareForQuit`, `waitUntilExit`, `isRunning`, `masterIsRunning` (delegates to `transportIsAlive`), `sshfsLogTail` (delegates to `logURL` tail).

Routing for now:

```swift
switch connection.protocolKind {
case .ssh, .sftp: SSHMountBackend(...)
case .webdav, .ftp: throw MountEngineError.unsupportedProtocol(connection.protocolKind)
}
```

Add `MountEngineError.unsupportedProtocol(ConnectionProtocol)` with a Chinese description until Tasks 5/6 land.

- [ ] **Step 4: Extend RunState and the reconciler**

`RunState` gains `protocolKind` (custom decode default `.ssh`; encode always) and `socketPath` becomes `String?` (old files still decode). Keep `sshfsPID`; document it as the backend process pid.

`StaleStateReconciler`:

- SSH family: unchanged (terminate sshfs, helper, masters, remove sockets).
- Native protocols: skip `terminateStaleMasters` and socket removal; if `sshfsPID` is alive and `force`, call `CleanupService.terminateSSHFS(pid:)` (a generic SIGTERM→SIGKILL helper); then `unmountWithRetries` as today.
- The orphan sweep under `/Volumes/RemoteDrive` still calls `findSSHFSPID` (returns nil for native mounts) and unmounts; no change beyond not assuming a FUSE-T helper.

- [ ] **Step 5: Diagnostics**

Append `protocol=\(connection.protocolKind.rawValue)` to the connection line. Select log sections per protocol: SSH family keeps `sshfs`/`master`; WebDAV/FTP will use their own log files added in Tasks 5/6. Extend `redact` with `https?://user:pass@` and `ftp://user:pass@` patterns.

- [ ] **Step 6: Run the suite**

Run: `swift test`
Expected: all tests pass; the existing SSH behaviour tests still pass.

- [ ] **Step 7: Commit**

```bash
git add Sources/RemoteDriveCore Tests/RemoteDriveCoreTests
git commit -m "Route mounts through a per-protocol backend"
```

---

### Task 4: SFTP as a first-class protocol

**Files:**
- Modify: `Sources/RemoteDriveApp/Views.swift`
- Modify: `Resources/en.lproj/Localizable.strings`, `Resources/zh-Hans.lproj/Localizable.strings`
- Modify: `Sources/remotedrivectl/main.swift`

**Interfaces:**
- Consumes: `ConnectionProtocol` validation (Task 2) and the SSH backend routing (Task 3).
- Produces: `remotedrivectl mount --protocol ssh|sftp` for VM scripts.

The model and routing behaviour is already pinned by Task 2/3 tests (`protocolSurvivesARoundTrip`, `sshAndSFTPRouteToTheSSHBackend`); this task is UI/CLI wiring, so its verification is the VM run.

- [ ] **Step 1: Add the editor picker (SSH/SFTP only)**

In `ConnectionEditor`: add `@State private var protocolKind: ConnectionProtocol = .ssh` and a `Picker("协议", selection: $protocolKind)` listing 「SSH」 and 「SFTP」. Load it from the connection and write it back in `save()`. Keep the existing SSH fields and auth picker for both. Add the two localization keys (`"协议"`, `"SFTP"`) to both string tables.

- [ ] **Step 2: Add the CLI flag**

`remotedrivectl mount` accepts `--protocol ssh|sftp` (default `ssh`) and passes it into the `Connection` it builds. Update `usage()`.

- [ ] **Step 3: Verify on the VM**

On the VM, mount an SFTP connection against the existing loopback SSH fixture (`remotedrivectl mount --protocol sftp …` or the app), write and read a file, disconnect, and confirm no sub-mount remains. Also run one connection with a password, one with a key and one with the agent, because the backend is shared but the auth paths differ.

- [ ] **Step 4: Commit**

```bash
git add Sources/RemoteDriveApp/Views.swift Resources Sources/remotedrivectl/main.swift
git commit -m "Offer SFTP as a first-class protocol"
```

---

### Task 5: WebDAV backend

**Files:**
- Create: `Sources/RemoteDriveCore/NetFSClient.swift`
- Create: `Sources/RemoteDriveCore/WebDAVBackend.swift`
- Modify: `Sources/RemoteDriveCore/MountBackend.swift` (routing)
- Modify: `Sources/RemoteDriveCore/MountEngine.swift` (secret lookup)
- Modify: `Sources/RemoteDriveCore/Paths.swift` (`webdavLog(for:)`)
- Modify: `Sources/RemoteDriveCore/Diagnostics.swift` (WebDAV log)
- Modify: `Sources/RemoteDriveApp/AppModel.swift`, `Sources/RemoteDriveApp/Views.swift`, `Sources/RemoteDriveApp/RemoteDriveApp.swift`
- Modify: `Sources/remotedrivectl/main.swift`
- Test: `Tests/RemoteDriveCoreTests/WebDAVBackendTests.swift` (create)
- Test: `Tests/RemoteDriveAppTests/SetupStatusTests.swift` (create)
- Create: `Scripts/vm-phase4-webdav-test.sh`

**Interfaces:**
- Produces: `NetFSClient.mount(_ request: MountRequest, timeout: TimeInterval) throws`, `WebDAVBackend: MountBackend`, `MountEngine.secretLookup: ((Connection) -> String?)?` (defaults to `KeychainStore.password(for:)`).
- Consumes: Task 1's credential route, `Connection.webdavSecure`, `KeychainStore`.

- [ ] **Step 1: Write the failing backend tests**

Design `WebDAVBackend` with an injected mount closure so tests never mount:

```swift
struct MountRequest {
    let url: URL
    let user: String
    let password: String
    let mountPoint: String
    let readOnly: Bool
}
```

Tests:

- `webDAVURLNeverContainsThePassword`: the request URL's `user`/`password` are nil and its string contains no secret.
- `nobrowseAndReadOnlyFlagsAreAlwaysRequested`: the mount options include `MNT_DONTBROWSE`, and `MNT_RDONLY` when `readOnly`.
- `missingPasswordFailsBeforeMounting`: no secret → `MountEngineError.missingCredentials`, and the mount closure is not called.
- `nonZeroStatusBecomesAReadableError`: the closure returns -6602 → the description names WebDAV and the status.

- [ ] **Step 2: Run and watch them fail**

Run: `swift test --filter WebDAVBackend`
Expected: compile failure.

- [ ] **Step 3: Implement `NetFSClient`**

Wrap `NetFSMountURLAsync` / `NetFSMountURLCancel`:

```swift
enum NetFSClient {
    static func mount(_ request: MountRequest, timeout: TimeInterval = 15) throws
}
```

Options, per the header and Task 1:

```swift
openOptions[kNAUIOptionKey] = kNAUIOptionNoUI
if loopbackHost { openOptions[kNetFSAllowLoopbackKey] = true }
mountOptions[kNetFSMountAtMountDirKey] = true
mountOptions[kNetFSMountFlagsKey] = NSNumber(value: MNT_DONTBROWSE | (readOnly ? MNT_RDONLY : 0))
mountOptions[kNetFSSoftMountKey] = true
```

Build the URL with `URLComponents` (`http`/`https`, host, port, percent-encoded path); never set `user`/`password` on it. Call the async variant and wait on a semaphore with a deadline. The spike showed the completion callback can arrive ~90 s after the mount is already usable, so on deadline call `NetFSMountURLCancel` and then poll `MountTable.isMounted` for a few seconds: if the mount appeared, treat the mount as successful; otherwise throw. Map positive errno and negative OSStatus to Chinese descriptions. Write one line to the WebDAV log with the URL and status, never the password.

- [ ] **Step 4: Implement `WebDAVBackend`**

- Fetch the secret through the injected lookup, pass user + secret to `NetFSClient`.
- `mount` calls `progress(.connecting)` before the NetFS call and `progress(.mounting)` right before it returns.
- `isRunning` = `MountTable.isMounted(mountPoint)`; `transportIsAlive()` = `true`.
- `waitUntilExit` polls the mount table every 0.5 s and returns 0 when the mount disappears (absence means the server dropped it).
- `unmount()` = `CleanupService.forceUnmountAndWait(mountPoint, timeout: 5)`; `prepareForQuit` is a no-op because the detached helper unmounts.
- `logURL` = `RemoteDrivePaths.webdavLog(for: name)`.

- [ ] **Step 5: Wire the editor, credentials and CLI**

- Editor: add 「WebDAV」 to the picker; when selected show host, port (default 443), 「使用 HTTPS」, path (default `/`), username and password; hide the SSH-config toggle and auth picker. Persist `protocolKind`, `webdavSecure` and the password.
- `AppModel.addConnection(_:password:savePassword:)`: save the password for new connections (the existing update path already does). Update the editor's `isNew` call.
- `remotedrivectl mount`: accept `--protocol webdav`, `--webdav-secure true|false`, and `--password-env VAR` (read the secret from the environment, never argv); set `MountEngine.secretLookup`.

- [ ] **Step 6: Make setup readiness protocol-aware**

Native mounts do not need FUSE-T or sshfs, but `SetupStatus.isReady` requires both and `checkSetup()` only attaches the volume when they are installed. Write `SetupStatusTests.swift` first:

```swift
@Test func nativeOnlyConnectionsDoNotNeedFUSEOrSSHFS()
@Test func sshOrSFTPConnectionsStillRequireBothDependencies()
@Test func theVolumeIsAlwaysRequired()
```

Change `SetupStatus.isReady` to `func isReady(for connections: [Connection]) -> Bool`: the volume is always required; FUSE-T and sshfs are required only when a connection uses `.ssh` or `.sftp` (or when no connections exist, so the first-launch wizard still installs them). In `checkSetup()`, attach the volume whenever it is not attached, regardless of the dependency check. Update `autoConnect`, `Views.swift` and `RemoteDriveApp.swift` to call the new function. Expected: tests pass; a WebDAV-only profile auto-connects without FUSE-T/sshfs.

- [ ] **Step 7: Run the unit suite**

Run: `swift test`
Expected: all pass.

- [ ] **Step 8: VM integration**

`Scripts/vm-phase4-webdav-test.sh` starts `wsgidav` on the VM, creates and mounts a WebDAV connection with the CLI, then checks:

- `mount` shows the mount under `/Volumes/RemoteDrive/<name>` and Finder's Locations does not gain it (agent-desktop check).
- Writing and reading a file succeeds; a read-only connection rejects the write.
- Unmount succeeds and no `webdavfs_agent` remains.
- `ps -axo command` never contains the password.
- A self-signed HTTPS certificate is rejected (system trust only).

Expected: the script exits 0.

- [ ] **Step 9: Document and commit**

Add a `docs/phase-2-app.md` §5.x entry (native WebDAV mount, NetFS credentials, `nobrowse`, quit behaviour).

```bash
git add Sources Tests Scripts/vm-phase4-webdav-test.sh docs/phase-2-app.md
git commit -m "Mount WebDAV servers through NetFS"
```

---

### Task 6: FTP backend

**Files:**
- Create: `Sources/RemoteDriveCore/FTPBackend.swift`
- Modify: `Sources/RemoteDriveCore/MountBackend.swift` (routing), `Paths.swift` (`ftpLog(for:)`), `Diagnostics.swift`
- Modify: `Sources/RemoteDriveApp/Views.swift`
- Modify: `Sources/remotedrivectl/main.swift`
- Test: `Tests/RemoteDriveCoreTests/FTPBackendTests.swift` (create)
- Create: `Scripts/vm-phase4-ftp-test.sh`

**Interfaces:**
- Produces: `FTPBackend: MountBackend`.
- Consumes: Task 1's FTP route, `NetFSClient`, `MountEngine.secretLookup`.

- [ ] **Step 1: Write the failing tests**

- `ftpIsAlwaysReadOnly`: a `.ftp` connection produces `MNT_RDONLY` even if the connection object says otherwise (defence in depth).
- `ftpCredentialNeverReachesTheLog`: the FTP request carries the userinfo in memory (NetFS ignores the separate user/credential parameters for `ftp://`), and the log line written for the mount contains neither the credential nor the userinfo.
- `ftpMountFailureNamesFTP`.

The spike proved NetFS mounts `ftp://` only with the credential in the in-memory URL userinfo; that URL must never be written to a log, passed to a process, or put in the diagnostics report.

- [ ] **Step 2: Run and watch them fail**

Run: `swift test --filter FTPBackend`
Expected: compile failure.

- [ ] **Step 3: Implement `FTPBackend`**

Reuse `NetFSClient` with an `ftp://` URL whose userinfo is set in memory (the spike showed the separate user/credential parameters fail with status 1 for FTP), plus `MNT_RDONLY | MNT_DONTBROWSE`. Fetch the secret through the same injected lookup. `unmount`, `prepareForQuit`, `waitUntilExit`, `isRunning` mirror `WebDAVBackend`; `logURL` = `RemoteDrivePaths.ftpLog(for:)`. Call `progress(.connecting)` and `progress(.mounting)` like WebDAV. Use the same deadline/cancel/poll-MountTable handling as WebDAV.

- [ ] **Step 4: Editor and CLI**

- Add 「FTP」 to the picker; show host, port (default 21), path, username and password; force the read-only toggle on and disable it; show the warning 「FTP 使用明文传输，请仅用于可信网络」 (English: "FTP sends data in the clear; use it only on trusted networks").
- `remotedrivectl mount`: `--protocol ftp` uses the same `--password-env`.
- Add the localization keys to both tables.

- [ ] **Step 5: Run the unit suite**

Run: `swift test`
Expected: all pass.

- [ ] **Step 6: VM integration**

`Scripts/vm-phase4-ftp-test.sh` starts `pyftpdlib` on the VM, mounts a connection, and checks: listing and reading work, `touch` fails with read-only, unmount succeeds, no `ftpfs_agent` remains, and no password appears in `ps`.

- [ ] **Step 7: Document and commit**

Add the FTP `docs/phase-2-app.md` §5.x entry (read-only limit, plaintext warning).

```bash
git add Sources Tests Scripts/vm-phase4-ftp-test.sh docs/phase-2-app.md
git commit -m "Mount FTP servers read-only"
```

---

### Task 7: Cross-protocol lifecycle, diagnostics, docs and the VM round

**Files:**
- Modify: `Sources/RemoteDriveApp/AppModel.swift`
- Modify: `Sources/RemoteDriveCore/Diagnostics.swift`
- Modify: `Resources/en.lproj/Localizable.strings`, `Resources/zh-Hans.lproj/Localizable.strings`
- Modify: `docs/phase-2-app.md`, `docs/maintenance.md`, `docs/roadmap.md`, `docs/phase-1-cli.md`, `README.md`, `README.zh-CN.md`
- Test: `Tests/RemoteDriveCoreTests/MountBackendRoutingTests.swift`, `DiagnosticsTests.swift`

**Interfaces:**
- Consumes: all backends.
- Produces: protocol-aware health/reconnect text and a complete diagnostics report.

- [ ] **Step 1: Write the failing tests**

- `nativeMountDisappearanceIsReportedAsDisconnected`: a fake native backend with `isRunning == false` makes the health-check helper report a disconnect and schedule a reconnect (extract the decision into a testable function if needed).
- `sessionEndReasonNamesTheProtocol`: for `.webdav` the message contains "WebDAV" and not "sshfs".
- `diagnosticsIncludesWebDAVAndFTPLogs`: write fixture logs; expect the titles.

- [ ] **Step 2: Run and watch them fail**

Run: `swift test --filter "protocol|health|diagnostics"`
Expected: the new assertions fail.

- [ ] **Step 3: Make the health check and status text protocol-aware**

In `AppModel.runHealthCheck` and `handleSessionExit`, keep the SSH master check for `.ssh`/`.sftp`; for native protocols rely on `engine.isRunning` (mount table) and skip `masterIsRunning`. Replace the hard-coded sshfs wording with the protocol display name; add localization keys.

- [ ] **Step 4: Finish diagnostics**

Include `webdav.log` and `ftp.log` tails for the matching connections; keep the `http(s)://user:pass@` and `ftp://user:pass@` redaction from Task 3.

- [ ] **Step 5: Update the docs**

- `docs/phase-2-app.md`: §3/§4 rows for WebDAV/FTP/SFTP; §5.25+ for the native-mount pitfalls (NetFS credentials, `MNT_DONTBROWSE`, read-only FTP, quit ordering).
- `docs/maintenance.md` §3: the per-protocol mount invariants.
- `docs/roadmap.md`: tick the Phase 4 tasks; update the estimate if the spike changed it.
- `README.md` / `README.zh-CN.md`: the feature line becomes SSH/SFTP/WebDAV/FTP; update the test count in `README.md`, `README.zh-CN.md`, `AGENTS.md`, `docs/maintenance.md`.

- [ ] **Step 6: Run the VM round**

For each protocol: launch → the autoConnect connection mounts → quit → `remotedrive-unmount` leaves no sub-mounts or agent processes and detaches the volume → relaunch → the connection reconnects. Run `Scripts/vm-phase4-webdav-test.sh`, `Scripts/vm-phase4-ftp-test.sh` and the existing `Scripts/vm-quit-test.sh 3`. The spike verified `nobrowse` from the mount-table flag; `agent-desktop` is not installed in the guest, so also record whether Finder's Locations stays clean when the user performs that manual check.

- [ ] **Step 7: Run the full suite and commit**

Run: `swift test`
Expected: all pass; the count is updated everywhere.

```bash
git add -A
git commit -m "Finish the multi-protocol lifecycle and documentation"
```

---

## Plan self-review

- **Spec coverage:** protocol model (Task 2), backend routing and cleanup (Task 3), SFTP (Task 4), WebDAV (Task 5), FTP (Task 6), acceptance/lifecycle/docs (Task 7). The roadmap's "no new dependency" holds only while Task 1 confirms NetFS; rclone is the recorded fallback gate.
- **Step scan:** each step names a file, signature, test, or command with an expected result; no "handle edge cases" lines.
- **Type consistency:** `ConnectionProtocol` is defined in Task 2 and used unchanged in Tasks 3–7; `MountBackend` is defined in Task 3; `MountRequest`/`NetFSClient` are defined in Task 5 and reused by Task 6; `RunState.protocolKind` is defined in Task 3 and written by every backend task.
- **Review focus:** each of the five lines has a named test or VM check in an owning task.
- **Proportion:** the plan pins decisions and tests; bodies appear only where the API shape is not obvious (`NetFSClient` options, the decoder default).
