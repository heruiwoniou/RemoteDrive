import AppKit
import Combine
import RemoteDriveCore

/// The part of `PackageInstaller` the coordinator uses. Injecting it lets the
/// coordinator tests drive every phase without network access.
protocol DependencyPreparing: Sendable {
    func prepare(progress: @Sendable (Double) -> Void) async throws -> PreparedPackage
    func removePartialDownloads()
}

extension PackageInstaller: DependencyPreparing {}

/// Drives one package from "not installed" to "installed", keeping the UI's
/// phase in one place.
///
/// The app never runs an installer itself: `openInstaller()` hands the verified
/// `.pkg` to `Installer`, which owns the admin prompt, and the model polls the
/// package receipts until the install shows up (or the user gives up).
@MainActor
final class DependencyInstallModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case downloading(Double)
        case verifying
        case ready
        case waiting
        /// The installer window closed without installing; the verified
        /// package is kept so "重新打开安装器" costs no second download.
        case timedOut
        case completed(String)
        case failed(String)
    }

    let package: DependencyPackage
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var signatureDescription: String?
    @Published private(set) var preparedVersion: String?
    @Published private(set) var preparedByteCount: Int64?

    /// How long the model waits for `Installer` to finish.
    ///
    /// The window has to cover a person: reading the licence, typing an admin
    /// password, choosing a destination. Both real VM installs outlived the
    /// previous 15 minutes for exactly that reason, and a timeout that fires
    /// while the install is still being authorized is indistinguishable from a
    /// cancelled one.
    nonisolated static let defaultPollDeadline: Duration = .seconds(60 * 60)

    private let installer: any DependencyPreparing
    private let onInstalled: @MainActor () -> Void
    private let detect: @Sendable () -> DependencyInstallation
    private let openPackage: @MainActor (URL) -> Bool
    private let pollInterval: Duration
    private let pollDeadline: Duration

    /// Fences one attempt. `cancel()` and `shutdown()` replace it, so a late
    /// continuation from the abandoned attempt (progress, adoption, failure,
    /// epilogue) is ignored instead of clobbering the current attempt.
    private var attemptID = UUID()
    private var prepareTask: Task<Void, Never>?
    private var workTask: Task<PreparedPackage, Error>?
    private var pollTask: Task<Void, Never>?
    private var prepared: PreparedPackage?

    init(
        package: DependencyPackage,
        installer: any DependencyPreparing,
        detect: @escaping @Sendable () -> DependencyInstallation = {
            DependencyInstallation.detect()
        },
        openPackage: @escaping @MainActor (URL) -> Bool = {
            NSWorkspace.shared.open($0)
        },
        pollInterval: Duration = .seconds(2),
        pollDeadline: Duration = DependencyInstallModel.defaultPollDeadline,
        onInstalled: @escaping @MainActor () -> Void
    ) {
        self.package = package
        self.installer = installer
        self.detect = detect
        self.openPackage = openPackage
        self.pollInterval = pollInterval
        self.pollDeadline = pollDeadline
        self.onInstalled = onInstalled
    }

    // MARK: - Download

    func start() {
        guard prepareTask == nil, pollTask == nil else { return }
        resetPrepared()
        phase = .checking

        let attempt = UUID()
        attemptID = attempt
        let installer = self.installer
        let (progress, continuation) = AsyncStream<Double>.makeStream()
        let work = Task.detached { () -> PreparedPackage in
            defer { continuation.finish() }
            return try await installer.prepare { value in
                continuation.yield(value)
            }
        }
        workTask = work
        prepareTask = Task { [weak self] in
            for await value in progress {
                self?.report(progress: value, attempt: attempt)
            }
            do {
                let value = try await work.value
                self?.handlePrepared(value, attempt: attempt)
            } catch is CancellationError {
                self?.setPhase(.idle, attempt: attempt)
            } catch {
                guard let self else { return }
                self.setPhase(
                    .failed(
                        localized(
                            "无法准备 %@：%@",
                            self.package.displayName,
                            String(describing: error)
                        )
                    ),
                    attempt: attempt
                )
            }
            self?.clearAttempt(attempt)
        }
    }

    private func report(progress value: Double, attempt: UUID) {
        guard attempt == attemptID else { return }
        if value >= 1 {
            phase = .verifying
            return
        }
        let rounded = (min(1, max(0, value)) * 100).rounded() / 100
        phase = .downloading(rounded)
    }

    private func handlePrepared(_ value: PreparedPackage, attempt: UUID) {
        // A stale attempt (cancelled while the download was finishing) must
        // not publish its package; delete the file nobody will install.
        guard attempt == attemptID else {
            try? FileManager.default.removeItem(at: value.fileURL)
            return
        }
        prepared = value
        signatureDescription = value.signature.description
        preparedVersion = value.release.version.raw
        preparedByteCount = value.release.byteCount
        phase = .ready
    }

    /// Only the current attempt may set a phase or clear the handles.
    private func setPhase(_ newPhase: Phase, attempt: UUID) {
        guard attempt == attemptID else { return }
        phase = newPhase
    }

    private func clearAttempt(_ attempt: UUID) {
        guard attempt == attemptID else { return }
        prepareTask = nil
        workTask = nil
    }

    // MARK: - Installer handoff

    /// Opens the verified package in `Installer`, also after a timeout — the
    /// package is still on disk for exactly this purpose.
    func openInstaller() {
        guard phase == .ready || phase == .timedOut, let prepared else { return }
        guard openPackage(prepared.fileURL) else {
            phase = .failed(localized("无法打开安装器，安装包可能已被移走"))
            return
        }
        phase = .waiting
        startPolling(version: prepared.release.version)
    }

    private func startPolling(version: AppVersion) {
        pollTask?.cancel()
        let package = self.package
        let detect = self.detect
        let interval = pollInterval
        let deadline = pollDeadline
        pollTask = Task { [weak self] in
            let end = ContinuousClock.now + deadline
            while ContinuousClock.now < end {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { return }
                // pkgutil is a child process; keep it off the main thread.
                let installed = await Task.detached { detect() }.value
                guard installed.satisfies(package, version: version) else { continue }
                guard let self, !Task.isCancelled else { return }
                self.pollTask = nil
                self.removeInstalledFile()
                self.phase = .completed(version.raw)
                self.onInstalled()
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.pollTask = nil
            self.phase = .timedOut
        }
    }

    // MARK: - Cancellation

    func cancel() {
        fence()
        pollTask?.cancel()
        pollTask = nil
        discardPreparedFile()
        prepared = nil
        resetPrepared()
        phase = .idle
    }

    func retry() {
        cancel()
        start()
    }

    /// Called on quit: stop work, but leave the published state alone.
    func shutdown() {
        fence()
        pollTask?.cancel()
        pollTask = nil
        // A partial file is never handed to `Installer`, so removing it cannot
        // abort an install; leaving one behind would only survive until the
        // next launch sweep.
        installer.removePartialDownloads()
        discardPreparedFile()
        prepared = nil
    }

    /// Stops the current attempt without publishing anything new.
    private func fence() {
        attemptID = UUID()
        prepareTask?.cancel()
        prepareTask = nil
        workTask?.cancel()
        workTask = nil
    }

    private func resetPrepared() {
        signatureDescription = nil
        preparedVersion = nil
        preparedByteCount = nil
    }

    /// While `.waiting`, `Installer` is reading the package; deleting it would
    /// abort the running install.
    private func discardPreparedFile() {
        guard let prepared, phase != .waiting else { return }
        try? FileManager.default.removeItem(at: prepared.fileURL)
        self.prepared = nil
    }

    /// The file was already opened by `Installer`; drop it once the install
    /// completed so the cache does not keep a copy of every installer.
    private func removeInstalledFile() {
        guard let prepared else { return }
        try? FileManager.default.removeItem(at: prepared.fileURL)
        self.prepared = nil
    }
}
