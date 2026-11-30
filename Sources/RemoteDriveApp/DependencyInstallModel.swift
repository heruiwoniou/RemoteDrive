import AppKit
import Combine
import RemoteDriveCore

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
        case completed(String)
        case failed(String)
    }

    let package: DependencyPackage
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var signatureDescription: String?
    @Published private(set) var preparedVersion: String?
    @Published private(set) var preparedByteCount: Int64?

    private let installer: PackageInstaller
    private let onInstalled: @MainActor () -> Void
    private var prepareTask: Task<Void, Never>?
    private var workTask: Task<PreparedPackage, Error>?
    private var pollTask: Task<Void, Never>?
    private var prepared: PreparedPackage?

    init(
        package: DependencyPackage,
        installer: PackageInstaller,
        onInstalled: @escaping @MainActor () -> Void
    ) {
        self.package = package
        self.installer = installer
        self.onInstalled = onInstalled
    }

    // MARK: - Download

    func start() {
        guard prepareTask == nil, pollTask == nil else { return }
        prepared = nil
        signatureDescription = nil
        preparedVersion = nil
        preparedByteCount = nil
        phase = .checking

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
                self?.report(progress: value)
            }
            do {
                let value = try await work.value
                self?.handlePrepared(value)
            } catch is CancellationError {
                self?.phase = .idle
            } catch {
                if let self {
                    self.phase = .failed(
                        localized(
                            "无法准备 %@：%@",
                            self.package.displayName,
                            String(describing: error)
                        )
                    )
                }
            }
            self?.prepareTask = nil
            self?.workTask = nil
        }
    }

    private func report(progress value: Double) {
        guard prepareTask != nil else { return }
        if value >= 1 {
            phase = .verifying
            return
        }
        let rounded = (min(1, max(0, value)) * 100).rounded() / 100
        phase = .downloading(rounded)
    }

    private func handlePrepared(_ value: PreparedPackage) {
        // `prepareTask == nil` means `cancel()` ran while the download was
        // finishing: the package must not outlive the attempt.
        guard prepareTask != nil else {
            try? FileManager.default.removeItem(at: value.fileURL)
            return
        }
        prepared = value
        signatureDescription = value.signature.description
        preparedVersion = value.release.version.raw
        preparedByteCount = value.release.byteCount
        phase = .ready
    }

    // MARK: - Installer handoff

    func openInstaller() {
        guard case .ready = phase, let prepared else { return }
        guard NSWorkspace.shared.open(prepared.fileURL) else {
            phase = .failed(localized("无法打开安装器，安装包可能已被移走"))
            return
        }
        phase = .waiting
        startPolling(version: prepared.release.version)
    }

    private func startPolling(version: AppVersion) {
        pollTask?.cancel()
        let package = self.package
        pollTask = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(15 * 60)
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
                // pkgutil is a child process; keep it off the main thread.
                let installed = await Task.detached {
                    DependencyInstallation.detect()
                }.value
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
            self.phase = .failed(localized("安装未完成，请重新打开安装器或点「重新检测」。"))
        }
    }

    // MARK: - Cancellation

    func cancel() {
        prepareTask?.cancel()
        prepareTask = nil
        workTask?.cancel()
        workTask = nil
        pollTask?.cancel()
        pollTask = nil
        discardPreparedFile()
        prepared = nil
        signatureDescription = nil
        preparedVersion = nil
        preparedByteCount = nil
        phase = .idle
    }

    func retry() {
        cancel()
        start()
    }

    /// Called on quit: stop work, but leave the published state alone.
    func shutdown() {
        prepareTask?.cancel()
        prepareTask = nil
        workTask?.cancel()
        workTask = nil
        pollTask?.cancel()
        pollTask = nil
        discardPreparedFile()
        prepared = nil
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
