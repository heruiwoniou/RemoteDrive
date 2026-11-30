# Guided FUSE-T and sshfs Installation — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let the setup page download the official FUSE-T and sshfs packages from GitHub, verify them, hand them to Installer, and refresh the app once the user finishes installing.

**Architecture:** New `RemoteDriveCore` types handle detection, release metadata, download/hash verification, signature pinning, and package preparation; a small `@MainActor` coordinator per package drives the UI phases and polls for completion. `SetupView` and Preferences render the states; no privileged code runs in the app.

**Tech Stack:** Swift 6, SwiftUI, AppKit (`NSWorkspace`), URLSession, CryptoKit, swift-testing, `pkgutil`.

**Spec:** `docs/superpowers/specs/2026-11-30-fuset-guided-install-design.md`

## Global Constraints

- Deployment target macOS 13; swift-testing only; never use the two-parameter `onChange(of:initial:_:)`.
- The app never runs `installer`, `sudo`, or asks for an administrator password; it only opens the package in Installer.
- Runtime paths passed to processes must not contain spaces; the cache is `~/Library/Caches/com.remotedrive.app/fuse-t/`.
- Core code stays UI-free; network and filesystem work is injectable for tests; no real network in tests.
- All user-visible strings are localized in `Resources/en.lproj/Localizable.strings` (Chinese keys) with no zh-Hans entry needed.
- Repo content (code, docs, commits) is English; commit messages carry no signature.
- `[Unreleased]` stays empty; the PR gets exactly one `type/feature` label.
- Every task ends with `swift build && swift test` passing and a commit.

## Review Focus

- A valid release whose `digest` is `null` (sshfs today) must still install; integrity rests on the pinned signature.
- Several `org.fuse-t.core.*` receipts (old install left behind) must resolve to the highest version, or completion polling never succeeds.
- Cancelling, quitting, or failing verification must leave no partial `.pkg` behind.
- Closing Installer without installing must time out into a retry state, never "installed".
- A machine that already has the package must not be offered an install the upstream package would refuse.

---

### Task 1: Detect installed FUSE-T and sshfs versions

**Files:**
- Create: `Sources/RemoteDriveCore/DependencyInstallation.swift`
- Modify: `Sources/RemoteDriveCore/Diagnostics.swift:29-30,208-264`
- Modify: `Sources/RemoteDriveApp/AppModel.swift:56-66,152-180`
- Test: `Tests/RemoteDriveCoreTests/DependencyInstallationTests.swift`

**Interfaces:**
- Consumes: `AppVersion(String)`, `RemoteDrivePaths.sshfs`, `ProcessRunner.run(executable:arguments:timeout:)`, `MountTable`.
- Produces:
  ```swift
  public struct PackageReceipt: Equatable, Sendable {
      public let identifier: String
      public let version: String
      public init(identifier: String, version: String)
  }

  public struct DependencyInstallation: Equatable, Sendable {
      public static let minimumFuseTVersion = "1.2.9"
      public let fuseTInstalled: Bool
      public let fuseTVersion: String?
      public let sshfsInstalled: Bool
      public let sshfsVersion: String?
      public var fuseTNeedsUpgrade: Bool
      public static func make(
          receipts: [PackageReceipt],
          fuseTDirectoryExists: Bool,
          sshfsExecutable: Bool,
          sshfsCLIVersion: String? = nil
      ) -> DependencyInstallation
      public static func detect() -> DependencyInstallation
      public func satisfies(_ package: DependencyPackage, version: AppVersion) -> Bool
  }
  ```
  (`DependencyPackage` arrives in Task 2; for Task 1 leave `satisfies` out and add it in Task 6 when the type exists. Split the type: Task 1 ships `PackageReceipt` + `DependencyInstallation` without `satisfies`.)

- [ ] **Step 1: Write the failing tests**

  ```swift
  @Suite("Dependency installation")
  struct DependencyInstallationTests {
      @Test func highestCoreReceiptWins() {
          let install = DependencyInstallation.make(
              receipts: [
                  .init(identifier: "org.fuse-t.core.1.1.0", version: "1.1.0"),
                  .init(identifier: "org.fuse-t.core.1.2.9", version: "1.2.9")
              ],
              fuseTDirectoryExists: true, sshfsExecutable: true
          )
          #expect(install.fuseTVersion == "1.2.9")
          #expect(install.fuseTNeedsUpgrade == false)
      }

      @Test func fskitReceiptIsIgnored() { /* only org.fuse-t.fskit.1.2.9 → fuseTVersion nil */ }
      @Test func olderReceiptNeedsUpgrade() { /* core.1.2.0 → needsUpgrade true */ }
      @Test func newerMinorComparesAbove() { /* core.1.2.10 > 1.2.9 → needsUpgrade false */ }
      @Test func unparseableVersionDoesNotWarn() { /* core.1.2.x → version shown, needsUpgrade false */ }
      @Test func sshfsReceiptAndCLIFallback() { /* receipt wins; fallback used only when no receipt */ }
      @Test func missingEverything() { /* all false/nil */ }
  }
  ```

- [ ] **Step 2: Run `swift test --filter DependencyInstallation`** — fails: type not found.

- [ ] **Step 3: Implement `DependencyInstallation`**

  - `make` filters `org.fuse-t.core` receipts (prefix match), parses versions with `AppVersion`, keeps the maximum; ignores `org.fuse-t.fskit`. `fuseTInstalled` comes from the directory flag. `sshfsVersion` uses the highest `org.sshfs` receipt, else `sshfsCLIVersion` when executable. `fuseTNeedsUpgrade` is true only when the installed version parses and is below `AppVersion("1.2.9")!`.
  - `detect()` runs `/usr/sbin/pkgutil --pkgs` once, then `--pkg-info <id>` for matching receipts (5 s timeout each), checks the directory, `FileManager.isExecutableFile(atPath: RemoteDrivePaths.sshfs)`, and calls `sshfs --version` only when no receipt exists (parse the first line containing "version").
  - `Diagnostics.fuseTVersion()`/`sshfsVersion()` return `install.fuseTVersion ?? "not installed"` (keep the package id out of the text) using one `DependencyInstallation.detect()` call.

- [ ] **Step 4: Wire `SetupStatus` and `checkSetup()`**

  - Add `var fuseTVersion: String?`, `var sshfsVersion: String?`, `var fuseTNeedsUpgrade = false` to `SetupStatus`; keep `isReady` unchanged.
  - `checkSetup()` uses `DependencyInstallation.detect()` for `fuse`/`sshfs` and fills the new fields.

- [ ] **Step 5: Run `swift build && swift test`** — all pass (existing 106 + new).

- [ ] **Step 6: Commit**

  ```bash
  git add Sources/RemoteDriveCore/DependencyInstallation.swift Sources/RemoteDriveCore/Diagnostics.swift Sources/RemoteDriveApp/AppModel.swift Tests/RemoteDriveCoreTests/DependencyInstallationTests.swift
  git commit -m "Detect installed FUSE-T and sshfs versions from package receipts"
  ```

---

### Task 2: Read official dependency releases from GitHub

**Files:**
- Create: `Sources/RemoteDriveCore/DependencyRelease.swift`
- Test: `Tests/RemoteDriveCoreTests/DependencyReleaseTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum DependencyPackage: String, CaseIterable, Sendable {
      case fuseT
      case sshfs
      public var repository: String        // "macos-fuse-t/fuse-t" / "macos-fuse-t/sshfs"
      public var assetPrefix: String       // "fuse-t-macos-installer-" / "sshfs-macos-installer-"
      public var minimumVersion: String    // "1.2.9" / "1.0.2"
      public var displayName: String       // "FUSE-T" / "sshfs"
      public var cacheFilePrefix: String   // "fuse-t-installer-" / "sshfs-installer-"
  }

  public struct DependencyRelease: Equatable, Sendable {
      public let package: DependencyPackage
      public let version: AppVersion
      public let assetName: String
      public let downloadURL: URL
      public let byteCount: Int64
      public let sha256Digest: String?     // lowercase hex, nil when GitHub omits it
  }

  public enum DependencyReleaseError: Error, Equatable, CustomStringConvertible {
      case requestFailed(String), httpStatus(Int), malformedResponse, missingAsset
      case untrustedDownloadURL, invalidDigest, assetTooLarge(Int64), invalidTag(String)
  }

  public struct DependencyReleaseService {
      public typealias Fetcher = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
      public static let allowedDownloadHosts: Set<String>
      public static let maximumBytes: Int64 = 80 * 1024 * 1024
      public init(fetch: @escaping Fetcher = DependencyReleaseService.urlSessionFetch,
                  retryDelay: Duration = .milliseconds(400))
      public func latest(for package: DependencyPackage) async throws -> DependencyRelease
      public static func parse(_ data: Data, for package: DependencyPackage) throws -> DependencyRelease
  }
  ```

- [ ] **Step 1: Write failing tests**

  ```swift
  @Suite("Dependency release")
  struct DependencyReleaseTests {
      @Test func parsesFuseTRelease()            // tag 1.2.9, asset + digest + size
      @Test func parsesSSHFSReleaseWithoutDigest()  // digest null → sha256Digest == nil
      @Test func picksTheMatchingAssetOnly()     // other assets ignored
      @Test func rejectsHTTPDownloadURL()
      @Test func acceptsReleaseAssetsHost()      // release-assets.githubusercontent.com
      @Test func rejectsForeignHost()
      @Test func rejectsOversizedOrEmptyAsset()
      @Test func rejectsMalformedDigest()        // "sha256:xyz", wrong length
      @Test func rejectsBadTag()
      @Test func rejectsResponseWithoutPkg()
  }
  ```

- [ ] **Step 2: Run the tests** — fail: types missing.

- [ ] **Step 3: Implement parsing and the service**

  - `parse` decodes `tag_name`, `assets[]` (`name`, `size`, `browser_download_url`, `digest` optional). Select exactly one asset whose lowercased name has the package prefix and `.pkg` suffix. Require HTTPS and a host in `allowedDownloadHosts` (`github.com`, `release-assets.githubusercontent.com`, `objects.githubusercontent.com`). Size in `1...maximumBytes`. Digest, when present, is `sha256:` + 64 hex (case-insensitive), stored lowercase; absent is allowed.
  - `latest(for:)` requests `https://api.github.com/repos/<repo>/releases/latest` with `Accept: application/vnd.github+json` and `User-Agent: RemoteDrive/<CFBundleShortVersionString or VERSION>`; reuse the transient retry shape from `UpdateChecker` (3 attempts, `retryDelay * attempt`, no retry on HTTP errors). Map transport errors to `.requestFailed`.
  - Add a small in-session cache in the coordinator (Task 6), not here.

- [ ] **Step 4: Run `swift test --filter DependencyRelease`** — pass.

- [ ] **Step 5: Commit**

  ```bash
  git add Sources/RemoteDriveCore/DependencyRelease.swift Tests/RemoteDriveCoreTests/DependencyReleaseTests.swift
  git commit -m "Fetch FUSE-T and sshfs release metadata from GitHub"
  ```

---

### Task 3: Download packages and verify their SHA-256

**Files:**
- Create: `Sources/RemoteDriveCore/PackageDownload.swift`
- Test: `Tests/RemoteDriveCoreTests/PackageDownloadTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public protocol PackageDownloading: Sendable {
      func download(from url: URL, to destination: URL, expectedSize: Int64,
                    progress: @Sendable (Double) -> Void) async throws
  }
  public struct URLSessionPackageDownloader: PackageDownloading {
      public init(session: URLSession = .shared)
  }

  public enum PackageVerificationError: Error, Equatable, CustomStringConvertible {
      case sizeMismatch(expected: Int64, actual: Int64)
      case fileTooLarge(Int64)
      case digestMismatch(expected: String, actual: String)
      case unreadableFile(String)
  }
  public enum PackageVerification {
      public static let maximumBytes: Int64 = 80 * 1024 * 1024
      public static func sha256(ofFileAt url: URL) throws -> String
      public static func verify(fileAt url: URL, expectedSize: Int64, digest: String?) throws
  }
  ```

- [ ] **Step 1: Write failing tests**

  - `sha256MatchesKnownBytes`: write `"abc"` → `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad`.
  - `verifyAcceptsMatchingDigest` / `verifyRejectsMismatch` / `verifyRejectsWrongSize` / `verifyAllowsMissingDigest`.
  - `downloadWritesAndReportsProgress`: a fake `PackageDownloading` is used in Task 5; here assert only that `verify` reads a file on disk.

- [ ] **Step 2: Run the tests** — fail.

- [ ] **Step 3: Implement**

  - `sha256` streams 64 KB chunks through `CryptoKit.SHA256` and returns lowercase hex.
  - `verify` checks the on-disk size against `expectedSize` and the cap, then the digest when non-nil.
  - `URLSessionPackageDownloader` uses `session.bytes(for:)`, requires HTTP 200 and a `Content-Length` within the cap, writes chunks with a `FileHandle`, reports `written / expectedSize` (clamped to 0...1), checks `Task.isCancelled` per chunk, and on any error/cancel removes `destination` before rethrowing.

- [ ] **Step 4: Run `swift test --filter PackageDownload`** — pass.

- [ ] **Step 5: Commit**

  ```bash
  git add Sources/RemoteDriveCore/PackageDownload.swift Tests/RemoteDriveCoreTests/PackageDownloadTests.swift
  git commit -m "Download installer packages and verify their sha256 digest"
  ```

---

### Task 4: Pin the package signature

**Files:**
- Create: `Sources/RemoteDriveCore/PackageSignature.swift`
- Test: `Tests/RemoteDriveCoreTests/PackageSignatureTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct PackageSignature: Equatable, Sendable {
      public static let pinnedTeamIdentifier = "6DY7Z4SVDZ"
      public let description: String       // "Developer ID Installer: alex fishman (6DY7Z4SVDZ)"
      public let teamIdentifier: String
      public var isTrusted: Bool
      public static func parse(_ output: String) -> PackageSignature?
  }
  public protocol PackageSignatureChecking: Sendable {
      func check(_ packageURL: URL) throws -> PackageSignature
  }
  public struct PkgutilSignatureChecker: PackageSignatureChecking {
      public init()
      public func check(_ packageURL: URL) throws -> PackageSignature
  }
  public enum PackageSignatureError: Error, Equatable, CustomStringConvertible {
      case checkFailed(String), untrustedSigner(String), notANotarizedDeveloperID
  }
  ```

- [ ] **Step 1: Write failing tests** with fixtures copied from the real 1.2.9 output:
  - `parseFindsIdentityAndTeam`
  - `parseRejectsMissingDeveloperIDLine`
  - `parseRejectsAdHocOutput`
  - `parseExtractsTeamFromParentheses`
  - `teamMismatchIsUntrusted` (a `(ABCD123456)` fixture)

- [ ] **Step 2: Run the tests** — fail.

- [ ] **Step 3: Implement**

  - `parse` requires a line containing `signed by a developer certificate issued by Apple` and a line starting (after whitespace and an index prefix) with `Developer ID Installer:`; extracts the last `(`…`)` group as the team; `description` is that trimmed identity line.
  - `PkgutilSignatureChecker.check` runs `/usr/sbin/pkgutil --check-signature <path>` with a 15 s timeout; exit 0 and a parsed signature are required; a team mismatch throws `.untrustedSigner`; the error description includes the expected team for support.

- [ ] **Step 4: Run `swift test --filter PackageSignature`** — pass.

- [ ] **Step 5: Commit**

  ```bash
  git add Sources/RemoteDriveCore/PackageSignature.swift Tests/RemoteDriveCoreTests/PackageSignatureTests.swift
  git commit -m "Verify installer packages carry the pinned Developer ID signature"
  ```

---

### Task 5: Prepare a verified installer (`PackageInstaller`)

**Files:**
- Create: `Sources/RemoteDriveCore/PackageInstaller.swift`
- Modify: `Sources/RemoteDriveCore/Paths.swift` (add cache directory)
- Test: `Tests/RemoteDriveCoreTests/PackageInstallerTests.swift`

**Interfaces:**
- Consumes: `DependencyReleaseService`, `PackageDownloading`, `PackageSignatureChecking`, `PackageVerification`.
- Produces:
  ```swift
  public struct PreparedPackage: Equatable, Sendable {
      public let release: DependencyRelease
      public let fileURL: URL
      public let signature: PackageSignature
      public let sha256: String
  }
  public enum PackageInstallError: Error, Equatable, CustomStringConvertible {
      case downloadFailed(String), notPrepared
  }
  public struct PackageInstaller {
      public init(package: DependencyPackage,
                  releases: DependencyReleaseService,
                  downloader: any PackageDownloading,
                  signatures: any PackageSignatureChecking,
                  cacheDirectory: URL = RemoteDrivePaths.dependencyCacheDirectory,
                  fileManager: FileManager = .default)
      public func prepare(progress: @Sendable (Double) -> Void) async throws -> PreparedPackage
  }
  ```
  `RemoteDrivePaths.dependencyCacheDirectory` = `~/Library/Caches/com.remotedrive.app/fuse-t`.

- [ ] **Step 1: Write failing tests** with fakes for release fetch, download and signature:
  - `happyPathWritesFinalFile`: a fake downloader writes known bytes; digest matches; returns `PreparedPackage` at `<cache>/<cacheFilePrefix><version>.pkg`.
  - `digestMismatchRemovesFile`
  - `absentDigestIsAcceptedWithSignature`: sshfs-shaped release (`sha256Digest == nil`).
  - `untrustedSignatureRemovesFile`
  - `downloadFailureRemovesPartial`
  - `cancellationRemovesPartial` (fake throws `CancellationError`)
  - `replacingAnOlderFileSucceeds`

- [ ] **Step 2: Run the tests** — fail.

- [ ] **Step 3: Implement `prepare`**

  Order: `releases.latest(for: package)` → create cache dir (`0700`) → download to `<cache>/<cacheFilePrefix><version>.pkg.partial` (map transport errors to `.downloadFailed`) → `PackageVerification.verify` → `signatures.check` → move to `<cache>/<cacheFilePrefix><version>.pkg`. On any thrown error, remove both the partial and the final file, then rethrow. Compute `sha256` once during verification (reuse `PackageVerification.sha256` after the size check) and log it with `os.Logger` (subsystem `com.remotedrive`, category `supervisor`) for support.

- [ ] **Step 4: Run `swift test --filter PackageInstaller`** — pass.

- [ ] **Step 5: Commit**

  ```bash
  git add Sources/RemoteDriveCore/PackageInstaller.swift Sources/RemoteDriveCore/Paths.swift Tests/RemoteDriveCoreTests/PackageInstallerTests.swift
  git commit -m "Prepare a verified FUSE-T or sshfs installer package"
  ```

---

### Task 6: Add version satisfaction and the install coordinator

**Files:**
- Modify: `Sources/RemoteDriveCore/DependencyInstallation.swift` (add `satisfies`)
- Test: `Tests/RemoteDriveCoreTests/DependencyInstallationTests.swift`
- Create: `Sources/RemoteDriveApp/DependencyInstallModel.swift`
- Modify: `Sources/RemoteDriveApp/AppModel.swift` (own the coordinators, refresh after install)

**Interfaces:**
- Produces:
  ```swift
  extension DependencyInstallation {
      public func satisfies(_ package: DependencyPackage, version: AppVersion) -> Bool
  }

  @MainActor
  final class DependencyInstallModel: ObservableObject {
      enum Phase: Equatable {
          case idle, checking, downloading(Double), verifying
          case ready, waiting, completed(String), failed(String)
      }
      let package: DependencyPackage
      @Published private(set) var phase: Phase
      @Published private(set) var signatureDescription: String?
      init(package: DependencyPackage, installer: PackageInstaller,
           onInstalled: @escaping @MainActor () -> Void)
      func start()
      func cancel()
      func openInstaller()
      func retry()
      func shutdown()
  }
  ```
  `AppModel` gains `lazy var fuseTInstall` / `sshfsInstall` built from `PackageInstaller` with the real services and a callback running `checkSetup()` then `autoConnect()`.

- [ ] **Step 1: Write the failing satisfaction tests**

  ```swift
  @Test func fuseTSatisfiedOnlyAtOrAboveVersion()
  @Test func fuseTWithUnparsedVersionIsNotSatisfied()
  @Test func fuseTNotInstalledIsNotSatisfied()   // polling keeps waiting
  @Test func sshfsSatisfiedByExecutableWithOrWithoutReceipt()
  ```

- [ ] **Step 2: Implement `satisfies` and run the tests.**

- [ ] **Step 3: Implement `DependencyInstallModel`**

  - `start()` guards against a running task; sets `.checking`; runs `installer.prepare` in a `Task.detached` feeding progress back via `await MainActor.run` (throttle to 2 decimal places); on success stores the prepared package, sets `signatureDescription`, `.ready`; errors set `.failed(localizedDescription)` except `CancellationError` → `.idle`.
  - `openInstaller()` requires `.ready`; opens `prepared.fileURL` with `NSWorkspace.shared.open`, sets `.waiting`, then polls every 2 s for up to 15 minutes: `DependencyInstallation.detect().satisfies(package, version: release.version)` → `.completed(version)`, delete the prepared file, call `onInstalled()`; on timeout → `.failed("安装未完成…")`.
  - `cancel()` cancels the task, deletes a prepared/partial file, resets to `.idle`. `retry()` calls `cancel()` then `start()`. `shutdown()` = cancel without UI reset.
  - `AppModel`: add the lazy coordinators; make `autoConnect()` internal; create `afterDependencyInstall()` that awaits `checkSetup()` and `autoConnect()`; call `fuseTInstall.shutdown()` / `sshfsInstall.shutdown()` from `shutdown()`.

- [ ] **Step 4: Run `swift build && swift test`** — pass.

- [ ] **Step 5: Commit**

  ```bash
  git add Sources/RemoteDriveCore/DependencyInstallation.swift Tests/RemoteDriveCoreTests/DependencyInstallationTests.swift Sources/RemoteDriveApp/DependencyInstallModel.swift Sources/RemoteDriveApp/AppModel.swift
  git commit -m "Coordinate package download, Installer handoff, and completion polling"
  ```

---

### Task 7: Setup page download and install UI

**Files:**
- Modify: `Sources/RemoteDriveApp/Views.swift:9-75`
- Modify: `Resources/en.lproj/Localizable.strings`
- Modify: `Sources/RemoteDriveApp/AppModel.swift` (if a helper is needed for display strings)

**Interfaces:**
- Consumes: `DependencyInstallModel.Phase`, `model.fuseTInstall`, `model.sshfsInstall`, `SetupStatus.fuseTVersion/sshfsVersion/fuseTNeedsUpgrade`.

- [ ] **Step 1: Implement the row view**

  A private `DependencyRow` takes `title`, `detail`, `installedVersion`, `install: DependencyInstallModel`. Render per phase: missing + idle → "下载并安装…" button; checking/downloading/verifying → `ProgressView` (determinate when downloading) + "取消"; ready → version, formatted byte count, signature description, "打开安装器…" + "取消"; waiting → spinner + "等待安装完成…" + "取消"; completed → green check + version; failed → red message + "重试". Keep the manual link and "重新检测" below.
  The sshfs row is disabled with a caption ("请先安装 FUSE-T") while FUSE-T is missing; both rows show a version when installed.

- [ ] **Step 2: Add strings to `en.lproj/Localizable.strings`**

  Chinese keys → English values, at least: `下载并安装 %@…`, `正在获取 %@ 的最新版本…`, `正在下载 %@ %@…`, `正在校验安装包…`, `打开安装器…`, `等待安装完成…`, `取消`, `重试`, `已安装 %@`, `已安装 %@（需要 %@ 或更高版本）`, `FUSE-T %@ 低于要求的 %@，请按 FUSE-T 文档卸载旧版本后重新安装。`, `安装未完成，请重新打开安装器或点「重新检测」。`, `无法准备 %@：%@`, `请先安装 FUSE-T`.

- [ ] **Step 3: Build and inspect on the VM** with both packages already installed (setup page skipped): temporarily launch a build with `setup.isReady` forced false? Instead verify by unit tests and by reading the view code; the visual pass happens in Task 9's manual round. At minimum run `swift build`.

- [ ] **Step 4: Commit**

  ```bash
  git add Sources/RemoteDriveApp/Views.swift Resources/en.lproj/Localizable.strings
  git commit -m "Offer download and install actions on the setup page"
  ```

---

### Task 8: Environment section in Preferences

**Files:**
- Modify: `Sources/RemoteDriveApp/PreferencesView.swift:9-24,175-215`
- Modify: `Sources/RemoteDriveApp/RemoteDriveApp.swift:160-164`
- Modify: `Resources/en.lproj/Localizable.strings`

**Interfaces:**
- Consumes: `AppModel`, `SetupStatus`.

- [ ] **Step 1: Pass the model through**

  `PreferencesView(preferences:loginItem:model:)` and `AdvancedPreferences(preferences:model:)`; the window builder passes `AppModel.shared`.

- [ ] **Step 2: Render the environment section**

  A `Section("环境")` with FUSE-T and sshfs versions (`未安装` when nil), a red warning line when `fuseTNeedsUpgrade`, and a "重新检测" button calling `Task { await model.checkSetup() }`. Add English values for `环境`, `FUSE-T 版本`, `sshfs 版本`, `未安装`.

- [ ] **Step 3: `swift build && swift test`; commit**

  ```bash
  git add Sources/RemoteDriveApp/PreferencesView.swift Sources/RemoteDriveApp/RemoteDriveApp.swift Resources/en.lproj/Localizable.strings
  git commit -m "Show FUSE-T and sshfs versions in Preferences"
  ```

---

### Task 9: Documentation and counts

**Files:**
- Modify: `docs/phase-2-app.md` (§3/§4 rows, new `§5.23`), `docs/roadmap.md` (Option B), `README.md`, `README.zh-CN.md` (install step 2, test count), `CLAUDE.md`, `docs/maintenance.md` (test count), `PRIVACY.md`, `PRIVACY.zh-CN.md`.

- [ ] **Step 1: Write `§5.23`** covering: two packages, sshfs not inside FUSE-T, version-suffixed receipts and highest-version selection, digest present only for FUSE-T, pinned Team ID `6DY7Z4SVDZ`, the upstream "Previous Installation Detected" block, `release-assets.githubusercontent.com`, and the admin handoff.
- [ ] **Step 2: Update the status table, roadmap checkbox, and install instructions** (the app downloads and installs both; manual route remains for offline use).
- [ ] **Step 3: Run `swift test`, read the final count, update every test-count mention** (README ×2, CLAUDE.md, docs/maintenance.md, docs/roadmap.md, docs/phase-2-app.md).
- [ ] **Step 4: Add the new hosts to both privacy files** and commit.

  ```bash
  git add docs/phase-2-app.md docs/roadmap.md README.md README.zh-CN.md CLAUDE.md docs/maintenance.md PRIVACY.md PRIVACY.zh-CN.md
  git commit -m "Document guided FUSE-T and sshfs installation"
  ```

---

### Task 10: VM verification and pull request

**Files:** none.

- [ ] **Step 1: Automated checks on `macvm.host`** — build and install the app; confirm Preferences shows `FUSE-T 1.2.9` and `sshfs 1.0.2`; with both installed, the setup page is skipped. Exercise the download path with a temporary build that reports the packages as missing (environment override or a stub) only if it does not touch system state; otherwise rely on unit tests for that branch.
- [ ] **Step 2: Installer checks** — open a downloaded package and confirm the upstream "Previous Installation Detected" alert (Continue enables only after acknowledging, and Installer then removes the old version), validating that upgrades stay on the manual route; close Installer and confirm the coordinator times out/retries rather than reporting success.
- [ ] **Step 3: Manual acceptance (needs the user)** — uninstall FUSE-T/sshfs in the VM, run the guided flow, and confirm both installs complete and the volume attaches. Record the result in the PR.
- [ ] **Step 4: Quit/cleanup** — quit during a download once; verify no `.partial`/`.pkg` remains and no mounts/state are left.
- [ ] **Step 5: Commit, push, open the PR** with `type/feature`, English body, no signature; ensure CI (including the label check) is green.
