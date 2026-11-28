import AppKit
import Combine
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
            return "未连接"
        case .connecting(let stage):
            switch stage {
            case .volume: return "准备磁盘映像…"
            case .hostKey: return "校验主机密钥…"
            case .connecting: return "正在连接…"
            case .remotePath: return "检查远端目录…"
            case .mounting: return "正在挂载…"
            }
        case .mounted:
            return "已连接"
        case .failed(let message):
            return "错误：\(message)"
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
    var sshfsInstalled = false
    var volumeReady = false
    var checked = false

    var isReady: Bool { fuseTInstalled && sshfsInstalled && volumeReady }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var connections: [Connection] = []
    @Published private(set) var statuses: [UUID: ConnectionStatus] = [:]
    @Published var setup = SetupStatus()
    @Published var pendingHostKey: HostKeyPrompt?
    @Published var pendingSecret: SecretPrompt?
    @Published var lastError: String?

    private var engines: [UUID: MountEngine] = [:]
    private var trustedOnce: Set<UUID> = []
    private var store = ConnectionStore()
    private var didShutdown = false

    private init() {}

    // MARK: - Lifecycle

    func start() {
        do {
            try RemoteDrivePaths.ensureDirectories()
            connections = try store.load()
        } catch {
            lastError = "读取连接失败：\(error)"
        }
        AppInstance.recordCurrentPID()

        Task.detached { [weak self] in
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
        let fm = FileManager.default
        let fuse = fm.fileExists(atPath: "/Library/Application Support/fuse-t")
        let sshfs = fm.isExecutableFile(atPath: RemoteDrivePaths.sshfs)
        var volume = SparsebundleManager().isAttached()

        if !volume, fuse, sshfs {
            volume = (try? SparsebundleManager().ensureAttached()) != nil
        }

        let status = SetupStatus(
            fuseTInstalled: fuse,
            sshfsInstalled: sshfs,
            volumeReady: volume,
            checked: true
        )
        await MainActor.run {
            self.setup = status
        }
    }

    private func autoConnect() async {
        let ready = await MainActor.run { self.setup.isReady }
        guard ready else { return }
        let auto = await MainActor.run { self.connections.filter(\.autoConnect) }
        for connection in auto {
            await MainActor.run { self.connect(connection) }
        }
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
            lastError = "读取连接失败：\(error)"
        }
    }

    func addConnection(_ connection: Connection) {
        do {
            // ConnectionStore assigns a unique name when one already exists.
            let stored = try store.add(connection)
            reloadConnections()
            if stored.autoConnect {
                connect(stored)
            }
        } catch {
            lastError = "保存连接失败：\(error)"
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
            lastError = "保存连接失败：\(error)"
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
            lastError = "删除连接失败：\(error)"
        }
    }

    func status(for connection: Connection) -> ConnectionStatus {
        statuses[connection.id] ?? .idle
    }

    // MARK: - Mounting

    func connect(_ connection: Connection, retrying: Bool = false) {
        guard engines[connection.id] == nil else { return }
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
                    self?.trustedOnce.remove(connectionID)
                    self?.statuses[connectionID] = .mounted(outcome.mountPoint)
                }
            } catch let error as MountEngineError {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.engines[connectionID] = nil
                    if case .trustRequired(let keys) = error {
                        self.statuses[connectionID] = .failed("等待确认主机密钥")
                        self.pendingHostKey = HostKeyPrompt(connection: connection, keys: keys)
                    } else {
                        self.statuses[connectionID] = .failed(error.description)
                        // A quit (or a dead FUSE-T mount) can leave the mount
                        // point busy. Try to clear it and reconnect once
                        // instead of asking the user to run a CLI command.
                        if case .staleMount(let mountPoint) = error, !retrying {
                            self.statuses[connectionID] = .failed("正在清理残留挂载…")
                            self.recoverStaleMount(
                                connection: connection,
                                mountPoint: mountPoint
                            )
                        }
                        // After a quit-and-relaunch, the old instance's mount
                        // may still be alive while its teardown helper runs.
                        if case .alreadyMounted(_, let pid, let mountPoint) = error, !retrying {
                            self.retryAfterStaleMountGone(
                                connection: connection,
                                pid: pid,
                                mountPoint: mountPoint
                            )
                        }
                    }
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.engines[connectionID] = nil
                    self?.statuses[connectionID] = .failed("\(error)")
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
                    self.statuses[connectionID] = .failed(
                        "残留挂载无法自动清理：\(mountPoint)"
                            + (detail.isEmpty ? "" : "（\(detail)）")
                            + "。请在终端运行 sudo umount -f \(mountPoint) 后重试。"
                    )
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

    func trustHostKey(prompt: HostKeyPrompt) {
        trustedOnce.insert(prompt.connection.id)
        pendingHostKey = nil
        connect(prompt.connection)
    }

    func cancelHostKey(prompt: HostKeyPrompt) {
        pendingHostKey = nil
        statuses[prompt.connection.id] = .failed("主机密钥未确认")
    }

    func disconnect(_ connection: Connection) {
        guard let engine = engines[connection.id] else {
            statuses[connection.id] = .idle
            return
        }
        engines[connection.id] = nil
        statuses[connection.id] = .idle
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
