# Guided FUSE-T and sshfs installation — design

Status: revised after builder review, for approval
Date: 2026-11-30
Scope: Phase 4, packaging Option B (in-app guided download and install)

## What the review changed

The first draft assumed one package and an upgrade path. Checking the real
1.2.9 release, the VM and the installers corrected three things:

- The FUSE-T package does **not** contain `sshfs`. `sshfs` is a separate
  release (`macos-fuse-t/sshfs` 1.0.2, 844 KB); a fresh machine needs both.
- Both installers ship an `installCheck()` that shows "Previous Installation
  Detected" when the software is already installed. Acknowledging the alert
  enables Continue, and the installer then removes the previous installation
  before installing. The guided flow still installs only what is missing, so
  the app never silently replaces a working installation; upgrades stay a
  manual decision.
- GitHub redirects release downloads to
  `release-assets.githubusercontent.com`, not `objects.githubusercontent.com`.

## Intent

A new user installs FUSE-T and sshfs by hand today: the setup page links to
fuse-t.org, the user finds both downloads, installs each package (entering an
administrator password in Installer), then comes back and clicks "重新检测".
The app can remove most of that friction without taking over a privileged
operation: fetch the official releases from GitHub, download and verify the
signed packages, and hand them to Installer one at a time. The user still
authorizes each install in the system dialog, which is the boundary this
project already keeps (no admin passwords, no TCC changes).

## Goals

- The setup page offers one download-and-install action per missing
  prerequisite (FUSE-T, then sshfs), with progress and cancel.
- Every downloaded package is verified before Installer sees it: HTTPS, an
  allowlisted host, a size cap, an Apple-issued Developer ID Installer
  signature from FUSE-T's pinned team, and the SHA-256 digest whenever the
  GitHub API publishes one.
- After opening a package, the app watches for the installation, refreshes
  the row, and (once both are present) attaches the volume and connects.
- Installed versions are visible. A FUSE-T older than 1.2.9 is reported as
  below the documented minimum with instructions, because the official
  installer cannot upgrade in place.
- Everything is localized (English, Simplified Chinese), documented, and
  covered by network-free unit tests.

## Non-goals

- Bundling or redistributing FUSE-T or sshfs (packaging Option A; needs a
  commercial license).
- Silent or privileged installation. The app never runs `installer` or
  `sudo`; Installer.app performs the privileged part.
- Uninstalling, downgrading, or upgrading an installed FUSE-T/sshfs. The
  upstream installers refuse when present; recovery stays a documented
  manual procedure.
- Downloading in the background or without an explicit user action.
- Updating RemoteDrive itself in place (still blocked on Developer ID).

## Anti-goals

- A failed download or verification must never produce a package the app
  opens; it fails closed with a readable reason and a retry.
- The setup page must stay usable offline: the manual instructions and the
  fuse-t.org link remain.
- No new third-party dependency, and no change to how mounts are performed.

## Constraints

- macOS 13 deployment target, Swift 6, swift-testing, no two-parameter
  `onChange(of:initial:_:)`.
- Runtime paths used with `Process`/`open` must not contain spaces. The cache
  lives in `~/Library/Caches/com.remotedrive.app/fuse-t/`.
- Downloads and hashing run off the main actor; UI state is `@MainActor`.
- Unknown/unexpected release shapes are errors, not guesses.
- Both installers block when the software exists, so the app only offers an
  install action for something it just detected as missing.

## Approaches considered

- **A. Fetch the latest releases at runtime (chosen).** Query
  `repos/macos-fuse-t/{fuse-t,sshfs}/releases/latest`, pick each `.pkg`
  asset, verify the signature (and digest when present), open in Installer.
  Always current; one anonymous API request per user action.
- **B. Pin the current URLs and checksums in the app.** Deterministic, but
  every upstream release would need a RemoteDrive release, and sshfs
  publishes no digest. Rejected for maintenance cost.
- **C. Install only FUSE-T and tell the user to get sshfs elsewhere.**
  Rejected: a fresh machine still would not be ready, which is the point of
  the feature.

## Design

### Detection (`RemoteDriveCore`, new)

`FuseTEnvironment` describes the machine:

- `fuseTInstalled`: `/Library/Application Support/fuse-t` exists.
- `fuseTVersions`: every `pkgutil --pkgs` receipt starting with
  `org.fuse-t.core`; the reported version is the **highest** parsed
  `AppVersion`. Receipts are version-suffixed (`org.fuse-t.core.1.2.9`), and
  an old receipt can survive an install, so "first match" is wrong.
  `org.fuse-t.fskit.*` receipts are ignored for the core version.
- `sshfsInstalled`: `RemoteDrivePaths.sshfs` is executable; its version comes
  from the highest `org.sshfs.*` receipt (falling back to `sshfs --version`
  only when receipts are absent).
- `minimumFuseTVersion = 1.2.9`; `fuseTNeedsUpgrade` when the highest version
  parses and is lower. An unparseable version is shown as-is, without a
  warning.
- `isReadyForSetup`: FUSE-T directory + sshfs executable, unchanged from
  today's readiness; an older FUSE-T still runs.

`Diagnostics.fuseTVersion()`/`sshfsVersion()` are reimplemented on top of this
type so there is one parser. `AppModel.checkSetup()` uses it; `SetupStatus`
gains `fuseTVersion: String?`, `sshfsVersion: String?`,
`fuseTNeedsUpgrade: Bool`.

### Release metadata (`DependencyRelease`)

Fetch `https://api.github.com/repos/<repo>/releases/latest` with
`Accept: application/vnd.github+json` and `User-Agent: RemoteDrive/<version>`,
with the same transient-retry policy as `UpdateChecker` (3 attempts, short
backoff; no retry on HTTP errors). Two specs share one parser:

| spec | repo | asset | minimum |
| --- | --- | --- | --- |
| FUSE-T | `macos-fuse-t/fuse-t` | `fuse-t-macos-installer-*.pkg` | 1.2.9 |
| sshfs | `macos-fuse-t/sshfs` | `sshfs-macos-installer-*.pkg` | 1.0.2 |

Validation:

- `tag_name` parses as `AppVersion`.
- Exactly one matching `.pkg` asset; HTTPS URL on `github.com`,
  `release-assets.githubusercontent.com` or `objects.githubusercontent.com`;
  size between 1 byte and 80 MB.
- `digest`, when present, must be `sha256:<64 hex>`; when absent (sshfs today)
  the download is still accepted if the signature check passes. The computed
  hash is always logged and included in diagnostics.

The parsed value is cached per spec for the session so retries do not
re-query.

### Download and verification (`PackageInstaller`)

Injectable pieces keep tests offline:

- `ReleaseFetching`: `(URLRequest) async throws -> (Data, HTTPURLResponse)`.
- `Downloading`: `(URL, destination, expectedSize, progress) async throws`.
  The default streams `URLSession.bytes` to disk in chunks, reports
  bytes/total, honors `Task` cancellation, enforces the size cap, and deletes
  partial files on cancel or error.
- `SignatureChecking`: runs `/usr/sbin/pkgutil --check-signature <pkg>` with a
  15 s timeout; requires exit 0, a line containing
  `signed by a developer certificate issued by Apple`, and the pinned team
  `6DY7Z4SVDZ` (Developer ID Installer: alex fishman) inside the certificate
  description. The identity string is captured for display; the team pin is
  what protects against a release uploaded under another Developer ID.

Verification order: expected size, SHA-256 against the digest when present,
then the signature. Any failure deletes the file and surfaces a localized
error; the UI never opens an unverified package.

Destination: `~/Library/Caches/com.remotedrive.app/fuse-t/`
`<spec>-installer-<version>.pkg` (deterministic, no spaces). A new download
replaces an older file; cancel deletes the partial one.

### Install handoff

When verified, the row offers "打开安装器…": `NSWorkspace.shared.open(pkg)`.
No privileged execution. After opening, the coordinator polls the relevant
detection every 2 s for up to 15 minutes:

- Installed and at least the downloaded version → `completed`; the row
  refreshes. When both prerequisites are present, `AppModel.checkSetup()`
  runs (attach the volume, refresh rows, connect autoConnect connections).
- The window closes without installing → polling times out; the row shows
  "安装未完成" with "重新打开安装器" and the existing "重新检测".

Only one package is installed at a time. When both are missing the FUSE-T
row is offered first, and the sshfs row becomes actionable after FUSE-T is
installed (two installs, two system authorizations).

### Controller and UI

`PackageInstallCoordinator` (MainActor `ObservableObject`, one per spec,
owned by `AppModel`) holds the phase and exposes `start()`, `cancel()`,
`openInstaller()`, `retry()`. Phases: `idle`, `checking`,
`downloading(progress)`, `verifying`, `ready(version)`, `waiting(version)`,
`completed(version)`, `failed(message)`. `AppModel.shutdown()` cancels an
in-flight download and removes the partial file.

`SetupView` changes:

- FUSE-T row and sshfs row: when missing, a "下载并安装…" button; while
  working, a progress bar and "取消"; when ready, version, size, signature
  description and "打开安装器…"; while waiting, a spinner and
  "等待安装完成…"; when installed, the version.
- Failures render in red under the row with "重试", keeping the manual link.
- The existing "重新检测" button stays.
- The manual-install paragraph is rewritten; the fuse-t.org link remains.

Preferences → 高级 gains an "环境" section showing the FUSE-T and sshfs
versions (and the below-minimum warning), so the information is reachable
when the app is otherwise ready and the setup page is not shown.

All new strings are added to both `.lproj/Localizable.strings` (Chinese keys,
English values).

### Security and privacy notes

- The signature (pinned team) is mandatory for both packages. The digest,
  when published, additionally binds the bytes to the exact GitHub asset;
  sshfs has none, so its integrity rests on the notarized signature.
- Only `api.github.com`, `github.com`, `release-assets.githubusercontent.com`
  and `objects.githubusercontent.com` are contacted. No identifiers are sent
  beyond the standard User-Agent. `PRIVACY.md` / `PRIVACY.zh-CN.md` gain the
  new connections.
- Packages are stored under Caches and never executed by the app.

## Tests

Network-free swift-testing coverage:

- Release parsing: picks the matching pkg asset, ignores others, rejects
  missing/short digest fields in the wrong shape, non-HTTPS URL, foreign
  host, oversized asset, bad tag.
- Digest: known bytes match; corrupt file fails and is removed; size mismatch
  fails before hashing; absent digest is allowed only with a valid signature.
- Signature parsing: accepted/rejected fixtures, team-ID mismatch, missing
  identity line.
- Downloader: fake downloader reports progress and writes bytes; cancellation
  and failures remove the partial file.
- `FuseTEnvironment`: highest-version selection among suffix receipts,
  ignoring `org.fuse-t.fskit.*`, missing receipt, unparseable version,
  outdated comparisons (1.2.0 < 1.2.9, 1.2.10 > 1.2.9), sshfs receipt
  fallback.
- Coordinator happy path and failure paths with injected fakes (no UI).

## Documentation and verification

- `docs/phase-2-app.md`: §3/§4 setup-page row; a new §5.x covering the two
  packages, signature pinning, the installer's "previous installation" block,
  and the admin handoff.
- `docs/roadmap.md`: tick Phase 4 Option B.
- `README.md` / `README.zh-CN.md`: install steps say the app downloads and
  installs FUSE-T and sshfs; the manual route stays.
- `PRIVACY.md` / `PRIVACY.zh-CN.md`: the new hostnames.
- VM checks: with FUSE-T 1.2.9 and sshfs 1.0.2 installed, the setup page is
  skipped and Preferences shows both versions; the download flow reaches
  "ready" and opens Installer (then cancel); opening a package while the
  software is installed shows the upstream "Previous Installation Detected"
  alert (Continue enables after acknowledging and Installer removes the old
  version first), which is why upgrades stay on the manual route; quitting
  during a download leaves no partial file. A full missing→installed round
  needs a human to uninstall the old packages first and authorize Installer;
  it is called out as a manual acceptance step.

## Left to the builder

- Exact wording/layout in `SetupView` and the Preferences environment row.
- `pkgutil` fixture strings and streaming chunk size.
- Whether to keep downloaded packages after a successful install (proposal:
  keep until the next download or app quit).
