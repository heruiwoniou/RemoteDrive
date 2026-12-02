import AppKit
import Combine
import os
import RemoteDriveCore
import SwiftUI

enum ConnectionStatus: Equatable {
    case idle
    case connecting(MountStage)
    case mounted(String)
    case failed(String)

    var label: String {
        switch self {
        case .idle:
            return localized("未连接")
        case .connecting(let stage):
            switch stage {
            case .volume: return localized("准备磁盘映像…")
            case .hostKey: return localized("校验主机密钥…")
            case .connecting: return localized("正在连接…")
            case .remotePath: return localized("检查远端目录…")
            case .mounting: return localized("正在挂载…")
            }
        case .mounted:
            return localized("已连接")
        case .failed(let message):
            return localized("错误：%@", message)
        }
    }

    var isBusy: Bool {
        if case .connecting = self { return true }
        return false
    }

    var isMounted: Bool {
        if case .mounted = self { return true }
        return false
    }
}

struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let connection: Connection
    let keys: [HostKey]
}

struct SecretPrompt: Identifiable {
    let id = UUID()
    let connection: Connection
    let message: String
    let completion: (String?, Bool) -> Void
}

struct SetupStatus {
    var fuseTInstalled = false
    var fuseTVersion: String?
    var fuseTNeedsUpgrade = false
    var sshfsInstalled = false
    var sshfsVersion: String?
    var volumeReady = false
    var volumeIssue: String?
    var checked = false

    /// FUSE-T and sshfs are only needed by the SSH family. WebDAV/FTP mounts
    /// run on the system's NetFS stack. The empty list means first launch,
    /// which keeps the guided install wizard as before.
    func requiresSSHDependencies(for connections: [Connection]) -> Bool {
        connections.isEmpty || connections.contains { $0.protocolKind.isSSHFamily }
    }

    /// The volume is always required; the FUSE-T/sshfs pair only when an
    /// SSH/SFTP connection exists (or before the first connection is created).
    func isReady(for connections: [Connection]) -> Bool {
        guard volumeReady, volumeIssue == nil else { return false }
        guard requiresSSHDependencies(for: connections) else { return true }
        return fuseTInstalled && sshfsInstalled
    }

    /// Whether the setup page may be left aside: the volume is ready and the
    /// only thing missing is the SSH family's FUSE-T/sshfs pair. WebDAV/FTP
    /// users (and a first launch that wants them) must not be trapped on the
    /// setup page by dependencies they do not need.
    func canContinueWithoutSSHDependencies(for connections: [Connection]) -> Bool {
        guard volumeReady, volumeIssue == nil else { return false }
        guard requiresSSHDependencies(for: connections) else { return false }
        return !(fuseTInstalled && sshfsInstalled)
    }

    /// Whether the window shows the setup page instead of the connection list.
    ///
    /// `requested` is the menu's 「环境准备…」: it must reach the setup page even
    /// when readiness no longer depends on the SSH pair (a WebDAV/FTP-only list
    /// makes `isReady` true), otherwise there is no way to install FUSE-T for a
    /// later SSH connection. `deferred` is the session-only "Continue (No SSH
    /// Needed)" choice and only skips the dependency rows it was allowed to
    /// skip; a missing volume still keeps the setup page in front of the user.
    func showsSetupPage(
        for connections: [Connection],
        deferred: Bool,
        requested: Bool
    ) -> Bool {
        if requested { return true }
        guard !isReady(for: connections) else { return false }
        return !(deferred && canContinueWithoutSSHDependencies(for: connections))
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    private static let log = Logger(
        subsystem: "com.remotedrive",
        category: "supervisor"
    )

    @Published private(set) var connections: [Connection] = []
    @Published private(set) var statuses: [UUID: ConnectionStatus] = [:]
    @Published var setup = SetupStatus()
    /// Session-only: the user chose to continue past the setup page while the
    /// SSH dependencies are missing. Never persisted, so the setup page is back
    /// on the next launch unless the dependencies are installed.
    @Published var setupDeferred = false
    /// Session-only: the menu's 「环境准备…」 asked for the setup page. Readiness
    /// alone cannot decide it once only WebDAV/FTP connections exist — see
    /// `SetupStatus.showsSetupPage`.
    @Published var setupRequested = false
    @Published var pendingHostKey: HostKeyPrompt?
    @Published var pendingSecret: SecretPrompt?
    @Published var lastError: String?
    /// One-shot confirmation for actions that do not need an error alert.
    @Published var lastNotice: String?

    private var engines: [UUID: MountEngine] = [:]
    private var trustedOnce: Set<UUID> = []
    private var store = ConnectionStore()
    private var didShutdown = false

    /// Connections the user wants mounted. Reconnects, wake recovery and the
    /// health check only act on these; `disconnect` removes the id.
    private var desired: Set<UUID> = []

    private struct RetryState {
        var attempts = 0
        var task: Task<Void, Never>?
    }

    private var retries: [UUID: RetryState] = [:]
    /// Consecutive health ticks that found the ControlMaster gone, per
    /// connection. Two in a row are required before rebuilding the session, so
    /// a momentary `ssh -O check` failure does not kill a working mount.
    private var masterDeadTicks: [UUID: Int] = [:]
    private var healthTask: Task<Void, Never>?
    private let reachability = ReachabilityMonitor()
    private let ejectCoordinator = VolumeEjectCoordinator()
    private var lastRestore = Date.distantPast

    private init() {}

    /// Guided install coordinators. Built lazily so a machine that already has
    /// both packages never touches the network or the cache.
    lazy var fuseTInstall = DependencyInstallModel(
        package: .fuseT,
        installer: PackageInstaller(
            package: .fuseT,
            releases: DependencyReleaseService(),
            downloader: URLSessionPackageDownloader(),
            signatures: PkgutilSignatureChecker()
        ),
        onInstalled: { [weak self] in
            guard let self else { return }
            Task { await self.afterDependencyInstall() }
        }
    )

    lazy var sshfsInstall = DependencyInstallModel(
        package: .sshfs,
        installer: PackageInstaller(
            package: .sshfs,
            releases: DependencyReleaseService(),
            downloader: URLSessionPackageDownloader(),
            signatures: PkgutilSignatureChecker()
        ),
        onInstalled: { [weak self] in
            guard let self else { return }
            Task { await self.afterDependencyInstall() }
        }
    )

    // MARK: - Lifecycle

    func start() {
        do {
            try RemoteDrivePaths.ensureDirectories()
            connections = try store.load()
        } catch {
            lastError = localized("读取连接失败：%@", String(describing: error))
        }
        AppInstance.recordCurrentPID()

        // Network changes and wake-ups are the two moments a dropped
        // connection can come back without the user doing anything.
        reachability.onReachable = { [weak self] in
            self?.handleReachable()
        }
        reachability.start()
        // Ejecting the volume from the Finder cannot work while sshfs
        // sub-mounts are inside it. Deny the request with an explanation and
        // drop every connection, so the next attempt goes through.
        ejectCoordinator.onEjectRequested = { [weak self] in
            self?.handleEjectRequest()
        }
        ejectCoordinator.start()
        startHealthLoop()

        Task.detached { [weak self] in
            // A crash or a quit mid-download can leave a partial installer in
            // the cache; nothing reads one again, and Installer never holds
            // one, so the sweep is safe before anything else runs.
            PackageInstaller.sweepPartialDownloads()
            // A quit helper from the previous session may still be unmounting
            // (it can take tens of seconds when DiskArbitration is involved).
            // Attaching/mounting now would race with it, so give it a bounded
            // head start before touching the volume.
            _ = CleanupService.waitForUnmountHelper(timeout: 15)
            // Check the environment first: a wedged leftover mount can make
            // reconciliation slow, and the window should not sit on
            // "正在检查环境…" while that happens.
            await self?.checkSetup()
            // Clear leftovers from a crash before attaching the volume.
            _ = StaleStateReconciler.reconcile()
            await self?.autoConnect()
        }
    }

    func checkSetup() async {
        // `pkgutil` is a child process with a timeout per receipt; reading it
        // on the main actor would freeze the window on "正在检查环境…".
        let installation = await Task.detached {
            DependencyInstallation.detect()
        }.value
        var volume = SparsebundleManager().isAttached()
        var volumeIssue: String?

        // The volume is needed by every protocol, independent of FUSE-T/sshfs.
        if !volume {
            do {
                try SparsebundleManager().ensureAttached()
                volume = true
            } catch {
                // A volume-name conflict means another disk is already called
                // "RemoteDrive"; attaching then lands on "RemoteDrive 1", where
                // none of the connections would be visible. Surface the reason
                // instead of a bare "not ready" row.
                volumeIssue = String(describing: error)
            }
        }

        let status = SetupStatus(
            fuseTInstalled: installation.fuseTInstalled,
            fuseTVersion: installation.fuseTVersion,
            fuseTNeedsUpgrade: installation.fuseTNeedsUpgrade,
            sshfsInstalled: installation.sshfsInstalled,
            sshfsVersion: installation.sshfsVersion,
            volumeReady: volume,
            volumeIssue: volumeIssue,
            checked: true
        )
        await MainActor.run {
            self.setup = status
        }
    }

    private func autoConnect() async {
        let connections = self.connections
        guard setup.isReady(for: connections) else { return }
        let auto = connections.filter(\.autoConnect)
        for connection in auto {
            connect(connection)
        }
    }

    /// A dependency install just finished: re-read the machine and let the
    /// autoConnect connections mount without another click.
    private func afterDependencyInstall() async {
        await checkSetup()
        await autoConnect()
    }

    /// Called from the app delegate on quit. Stops in-flight work, kills sshfs
    /// while the app is still alive, then hands the rest (volume detach,
    /// leftover mounts and state) to a detached `remotedrive-unmount` process.
    ///
    /// Why the helper: unmounting from inside the app is not reliable; why kill
    /// sshfs here first: a mount whose sshfs died while the app was still
    /// running disappears by itself, whereas the same mount can be left wedged
    /// once the app is gone. See docs/phase-2-app.md §5.6.
    nonisolated func shutdown() {
        let launchedHelper = MainActor.assumeIsolated { () -> Bool in
            guard !didShutdown else { return true }
            didShutdown = true
            healthTask?.cancel()
            healthTask = nil
            fuseTInstall.shutdown()
            sshfsInstall.shutdown()
            reachability.stop()
            for state in retries.values {
                state.task?.cancel()
            }
            retries.removeAll()
            desired.removeAll()
            // Stop answering eject approvals first: the helper's own detach
            // must not be denied while the last sub-mounts are going away.
            ejectCoordinator.stop()
            for engine in engines.values {
                engine.prepareForQuit()
            }
            engines.removeAll()
            return UnmountHelper.launchDetached()
        }

        if !launchedHelper {
            // No helper binary: fall back to cleaning up in this process.
            _ = StaleStateReconciler.reconcile(force: true, detachVolume: true, retrySeconds: 6)
        }
    }

    // MARK: - Connections

    func reloadConnections() {
        do {
            connections = try store.load()
        } catch {
            lastError = localized("读取连接失败：%@", String(describing: error))
        }
    }

    func addConnection(
        _ connection: Connection,
        password: String? = nil,
        savePassword: Bool = true
    ) {
        do {
            // ConnectionStore assigns a unique name when one already exists.
            let stored = try store.add(connection)
            if savePassword, let password, !password.isEmpty {
                try KeychainStore.setPassword(password, for: stored.id)
            }
            reloadConnections()
            if stored.autoConnect {
                connect(stored)
            }
        } catch {
            lastError = localized("保存连接失败：%@", String(describing: error))
        }
    }

    func updateConnection(_ connection: Connection, password: String?, savePassword: Bool) {
        do {
            try store.update(connection)
            if let password, !password.isEmpty, savePassword {
                try KeychainStore.setPassword(password, for: connection.id)
            } else if !savePassword {
                KeychainStore.deletePassword(for: connection.id)
            }
            reloadConnections()
        } catch {
            lastError = localized("保存连接失败：%@", String(describing: error))
        }
    }

    func deleteConnection(_ connection: Connection) {
        disconnect(connection)
        do {
            try store.remove(id: connection.id)
            KeychainStore.deletePassword(for: connection.id)
            statuses[connection.id] = nil
            reloadConnections()
        } catch {
            lastError = localized("删除连接失败：%@", String(describing: error))
        }
    }

    func status(for connection: Connection) -> ConnectionStatus {
        statuses[connection.id] ?? .idle
    }

    // MARK: - Mounting

    func connect(_ connection: Connection, retrying: Bool = false) {
        guard engines[connection.id] == nil else { return }
        desired.insert(connection.id)
        if !retrying {
            // A manual connect starts with a fresh retry budget.
            retries[connection.id]?.task?.cancel()
            retries[connection.id] = nil
            masterDeadTicks[connection.id] = nil
        }
        statuses[connection.id] = .connecting(.volume)

        let engine = MountEngine(connection: connection)
        engine.secretProvider = { [weak self] request in
            guard let self else { return AskpassResponse(status: .cancelled) }
            return self.answerSecret(request, for: connection)
        }
        engines[connection.id] = engine

        let trustNew = trustedOnce.contains(connection.id)
        let connectionID = connection.id

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let outcome = try engine.mount(trustNewHostKey: trustNew) { stage in
                    Task { @MainActor [weak self] in
                        self?.statuses[connectionID] = .connecting(stage)
                    }
                }
                Task { @MainActor [weak self] in
                    guard let self, self.engines[connectionID] === engine else { return }
                    self.trustedOnce.remove(connectionID)
                    self.retries[connectionID] = nil
                    self.statuses[connectionID] = .mounted(outcome.mountPoint)
                    Self.log.notice("mounted \(connection.name, privacy: .public)")
                    self.monitorSession(engine: engine, connection: connection)
                }
            } catch let error as MountEngineError {
                Task { @MainActor [weak self] in
                    guard let self, self.engines[connectionID] === engine else { return }
                    self.engines[connectionID] = nil
                    if case .trustRequired(let keys) = error {
                        self.statuses[connectionID] = .failed(localized("等待确认主机密钥"))
                        self.pendingHostKey = HostKeyPrompt(connection: connection, keys: keys)
                        return
                    }
                    // The red status text is the only place a mount failure was
                    // recorded, and it disappears with the next attempt. The
                    // first-mount report of 2026-11-30 could not be diagnosed
                    // for exactly that reason (docs/phase-2-app.md §5.24).
                    Self.log.error(
                        "mount failed \(connection.name, privacy: .public): \(error.description, privacy: .public)"
                    )
                    self.statuses[connectionID] = .failed(error.description)
                    // A quit (or a dead FUSE-T mount) can leave the mount
                    // point busy. Try to clear it and reconnect once
                    // instead of asking the user to run a CLI command. A
                    // dropped session leaves the same debris behind, so this
                    // applies to reconnect attempts too.
                    if case .staleMount(let mountPoint) = error {
                        self.statuses[connectionID] = .failed(localized("正在清理残留挂载…"))
                        self.recoverStaleMount(
                            connection: connection,
                            mountPoint: mountPoint
                        )
                        return
                    }
                    // After a quit-and-relaunch, the old instance's mount
                    // may still be alive while its teardown helper runs.
                    if case .alreadyMounted(_, let pid, let mountPoint) = error, !retrying {
                        self.retryAfterStaleMountGone(
                            connection: connection,
                            pid: pid,
                            mountPoint: mountPoint
                        )
                        return
                    }
                    if retrying {
                        self.scheduleReconnect(connection, reason: error.description)
                    }
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.engines[connectionID] === engine else { return }
                    self.engines[connectionID] = nil
                    Self.log.error(
                        "mount failed \(connection.name, privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                    self.statuses[connectionID] = .failed("\(error)")
                    if retrying {
                        self.scheduleReconnect(connection, reason: "\(error)")
                    }
                }
            }
        }
    }

    /// Clears a leftover sub-mount left by a previous instance (or by a FUSE-T
    /// mount whose server died), then tries the connection once more.
    ///
    /// The cleanup targets only this mount point and keeps retrying for a while:
    /// a dead FUSE-T mount refuses `umount` with EPERM until its helper is gone,
    /// which can take a few seconds after a quit.
    private func recoverStaleMount(connection: Connection, mountPoint: String) {
        let connectionID = connection.id
        Task.detached { [weak self] in
            let cleared = StaleStateReconciler.clearLeftoverMount(
                mountPoint,
                retrySeconds: 20,
                protectSupervisorPID: getpid()
            )
            await MainActor.run {
                guard let self, self.engines[connectionID] == nil else { return }
                if cleared {
                    self.connect(connection, retrying: true)
                } else {
                    let detail = CleanupService.lastUnmountOutput
                    var message = localized("残留挂载无法自动清理：%@", mountPoint)
                    if !detail.isEmpty { message += " (\(detail))" }
                    message += localized(
                        "。请在终端运行 sudo umount -f %@ 后重试。",
                        mountPoint
                    )
                    self.statuses[connectionID] = .failed(message)
                }
            }
        }
    }

    /// Waits (briefly) for a mount left by a previous app instance to be torn
    /// down, then tries the connection once more.
    private func retryAfterStaleMountGone(
        connection: Connection,
        pid: Int32,
        mountPoint: String
    ) {
        Task.detached { [weak self] in
            for _ in 0..<24 {
                if !CleanupService.isProcessRunning(pid) || !MountTable.isMounted(mountPoint) {
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            await MainActor.run {
                guard let self,
                      self.engines[connection.id] == nil,
                      !CleanupService.isProcessRunning(pid)
                else { return }
                self.connect(connection, retrying: true)
            }
        }
    }

    // MARK: - Reconnection

    /// Watches a mounted engine's sshfs process. An exit the app did not ask
    /// for (not a disconnect, not a quit) is reported and, when the connection
    /// allows it, retried with backoff.
    private func monitorSession(engine: MountEngine, connection: Connection) {
        Task.detached { [weak self] in
            guard let status = engine.waitUntilExit() else { return }
            await MainActor.run {
                self?.handleSessionExit(
                    connection: connection,
                    engine: engine,
                    status: status
                )
            }
        }
    }

    private func handleSessionExit(
        connection: Connection,
        engine: MountEngine,
        status: Int32
    ) {
        let id = connection.id
        // The engine is gone from `engines` when the user disconnected or the
        // app is quitting; those exits are expected.
        guard engines[id] === engine else { return }
        engines[id] = nil
        masterDeadTicks[id] = nil
        let reason = MountHealth.sessionEndReason(
            connection: connection,
            status: status,
            // The sshfs log says nothing about a native mount; its own log is
            // the mount attempt, not the reason the mount disappeared.
            log: connection.protocolKind.isNative ? "" : engine.sshfsLogTail()
        )
        Self.log.notice(
            "session ended \(connection.name, privacy: .public) status=\(status, privacy: .public): \(reason, privacy: .public)"
        )
        statuses[id] = .failed(reason)
        scheduleReconnect(connection, reason: reason)
    }

    /// Reports and schedules the next attempt. Does nothing for connections
    /// the user no longer wants, or that opted out of reconnecting.
    private func scheduleReconnect(_ connection: Connection, reason: String) {
        let id = connection.id
        guard desired.contains(id), connection.reconnect, engines[id] == nil else { return }

        var state = retries[id] ?? RetryState()
        guard ReconnectPolicy.shouldRetry(afterAttempts: state.attempts) else {
            retries[id] = nil
            Self.log.error(
                "giving up \(connection.name, privacy: .public) after \(state.attempts, privacy: .public) attempts"
            )
            statuses[id] = .failed(
                localized(
                    "%@；已自动重连 %lld 次仍未成功，可手动点「连接」",
                    reason,
                    state.attempts
                )
            )
            return
        }

        let delay = ReconnectPolicy.delay(forAttempt: state.attempts)
        state.attempts += 1
        let attempt = state.attempts
        Self.log.notice(
            "retry \(connection.name, privacy: .public) #\(attempt, privacy: .public) in \(delay, privacy: .public)s"
        )
        state.task?.cancel()
        state.task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self,
                  self.desired.contains(id),
                  self.engines[id] == nil
            else { return }
            self.connect(connection, retrying: true)
        }
        retries[id] = state
        statuses[id] = .failed(
            localized("%@；%lld 秒后重连", reason, Int(delay))
                + localized(
                    "（第 %lld/%lld 次）",
                    attempt,
                    ReconnectPolicy.maxAttempts
                )
        )
    }

    private func handleReachable() {
        // Wake and path-change notifications usually arrive together.
        guard Date().timeIntervalSince(lastRestore) > 2 else { return }
        lastRestore = Date()
        Self.log.notice("system reachable again: restoring desired connections")
        restoreDesiredConnections()
    }

    /// Re-attempts every connection the user wants mounted whose engine is
    /// gone (dropped while asleep, or after the network came back). Mounted
    /// ones are left alone.
    func restoreDesiredConnections() {
        for connection in connections where desired.contains(connection.id) {
            guard connection.reconnect, engines[connection.id] == nil else { continue }
            let mountPoint = RemoteDrivePaths.mountPoint(for: connection.name).path
            guard !MountTable.isMounted(mountPoint) else { continue }
            // A system event is a fresh opportunity: reset the backoff.
            retries[connection.id] = nil
            connect(connection, retrying: true)
        }
    }

    private func startHealthLoop() {
        guard healthTask == nil else { return }
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self else { return }
                await self.runHealthCheck()
            }
        }
    }

    /// Safety net behind the exit monitor: sshfs can end without the monitor
    /// seeing it, and a ControlMaster can die while sshfs keeps a mount whose
    /// next access would hang. Both are rebuilt through the reconnect path.
    private func runHealthCheck() async {
        // The user can eject the volume from the Finder once nothing is
        // mounted inside it; keep the setup status honest without asking
        // DiskArbitration (its description callbacks share the queue with
        // eject approvals and can deadlock an unmount).
        let volumeAttached = MountTable.isMounted(RemoteDrivePaths.volumeRoot.path)
        if setup.volumeReady != volumeAttached {
            setup.volumeReady = volumeAttached
        }

        for (id, engine) in engines {
            guard let connection = connections.first(where: { $0.id == id }),
                  status(for: connection).isMounted
            else { continue }

            let backendAlive = await Task.detached { engine.isRunning }.value
            guard engines[id] === engine else { continue }
            if case .reconnect(let reason) = MountHealth.evaluate(
                connection: connection,
                backendRunning: backendAlive
            ) {
                engines[id] = nil
                masterDeadTicks[id] = nil
                Self.log.error("health: backend gone for \(connection.name, privacy: .public)")
                statuses[id] = .failed(reason)
                scheduleReconnect(connection, reason: reason)
                continue
            }

            // Native mounts have no ControlMaster: the mount table is the only
            // liveness signal, and `ssh -O check` must never run for them.
            guard connection.protocolKind.isSSHFamily else { continue }

            let masterAlive = await Task.detached { engine.masterIsRunning() }.value
            guard engines[id] === engine else { continue }
            if masterAlive {
                masterDeadTicks[id] = nil
                continue
            }
            let ticks = (masterDeadTicks[id] ?? 0) + 1
            masterDeadTicks[id] = ticks
            guard ticks >= 2 else { continue }
            masterDeadTicks[id] = nil
            Self.log.error(
                "health: master gone for \(connection.name, privacy: .public), rebuilding"
            )
            restart(connection, reason: localized("SSH 主连接已断开"))
        }
    }

    /// Tears down a session whose transport died but whose process did not,
    /// then lets the backoff path rebuild it.
    private func restart(_ connection: Connection, reason: String) {
        let id = connection.id
        guard desired.contains(id), connection.reconnect else { return }
        if let engine = engines[id] {
            engines[id] = nil
            statuses[id] = .failed(localized("%@，正在重建连接…", reason))
            DispatchQueue.global(qos: .userInitiated).async {
                engine.unmount()
            }
        }
        retries[id] = nil
        scheduleReconnect(connection, reason: reason)
    }

    func trustHostKey(prompt: HostKeyPrompt) {
        trustedOnce.insert(prompt.connection.id)
        pendingHostKey = nil
        connect(prompt.connection)
    }

    func cancelHostKey(prompt: HostKeyPrompt) {
        pendingHostKey = nil
        // The user declined: do not let a wake-up or a retry prompt again.
        desired.remove(prompt.connection.id)
        statuses[prompt.connection.id] = .failed(localized("主机密钥未确认"))
    }

    func disconnect(_ connection: Connection) {
        let id = connection.id
        desired.remove(id)
        retries[id]?.task?.cancel()
        retries[id] = nil
        masterDeadTicks[id] = nil
        guard let engine = engines[id] else {
            statuses[id] = .idle
            return
        }
        engines[id] = nil
        statuses[id] = .idle
        DispatchQueue.global(qos: .userInitiated).async {
            engine.unmount()
        }
    }

    func connectAll() {
        for connection in connections {
            connect(connection)
        }
    }

    func disconnectAll() {
        for connection in connections {
            disconnect(connection)
        }
    }

    /// DiskArbitration denied an eject request because sub-mounts are still
    /// present and told the user why. Drop every connection so the next eject
    /// attempt succeeds.
    private func handleEjectRequest() {
        Self.log.notice("eject requested: disconnecting all connections")
        lastError = localized("已按弹出请求断开全部连接，请几秒后再次弹出 RemoteDrive。")
        disconnectAll()
    }

    func revealVolume() {
        try? SparsebundleManager().ensureAttached()
        NSWorkspace.shared.activateFileViewerSelecting([RemoteDrivePaths.volumeRoot])
    }

    func reveal(_ connection: Connection) {
        let url = RemoteDrivePaths.mountPoint(for: connection.name)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyPath(_ connection: Connection) {
        let path = RemoteDrivePaths.mountPoint(for: connection.name).path
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    /// Builds the support report, copies it to the pasteboard, and leaves a
    /// copy under ~/Library/Logs/RemoteDrive so it survives a pasteboard reset.
    /// Version probes and log tails run off the main thread.
    func copyDiagnostics() {
        let connections = self.connections
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                Diagnostics.makeReport(connections: connections)
            }.value

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(report, forType: .string)

            do {
                let url = try Diagnostics.write(report)
                lastNotice = localized("诊断信息已复制，并保存到 %@", url.path)
            } catch {
                lastNotice = localized(
                    "诊断信息已复制，但保存报告失败：%@",
                    error.localizedDescription
                )
            }
        }
    }

    // MARK: - Secrets

    /// Runs on the askpass server queue; blocks until the UI answers.
    private func answerSecret(_ request: AskpassRequest, for connection: Connection) -> AskpassResponse {
        if let saved = KeychainStore.password(for: connection.id) {
            return AskpassResponse(status: .ok, secret: saved)
        }

        let semaphore = DispatchSemaphore(value: 0)
        let box = SecretBox()
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }
            self.pendingSecret = SecretPrompt(
                connection: connection,
                message: request.prompt
            ) { secret, save in
                box.value = secret
                if save, let secret, !secret.isEmpty {
                    try? KeychainStore.setPassword(secret, for: connection.id)
                }
                self.pendingSecret = nil
                semaphore.signal()
            }
        }

        if semaphore.wait(timeout: .now() + 300) == .timedOut {
            return AskpassResponse(status: .cancelled)
        }
        guard let secret = box.value else {
            return AskpassResponse(status: .cancelled)
        }
        return AskpassResponse(status: .ok, secret: secret)
    }
}

/// Small mutable box used to pass the answer between the UI thread and the
/// askpass queue without a data race.
final class SecretBox: @unchecked Sendable {
    var value: String?
}
