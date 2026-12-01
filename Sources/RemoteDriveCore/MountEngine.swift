import Foundation

public enum MountStage: String, Sendable {
    case volume
    case hostKey
    case connecting
    case remotePath
    case mounting
}

public struct MountOutcome: Sendable {
    public let mountPoint: String
    /// ControlMaster socket for the SSH family; nil for native backends.
    public let socketPath: String?
    public let sshfsPID: Int32?
    public let state: RunState
}

public enum MountEngineError: Error, CustomStringConvertible {
    case alreadyMounted(name: String, pid: Int32, mountPoint: String)
    case mountPointNotEmpty(String)
    case staleMount(String)
    case trustRequired([HostKey])
    case unexpectedHostKeyChange(HostKey, HostKey)
    case sshConfig(String)
    case remotePath(String)
    case hostKeyVerificationFailed(alias: String, changed: Bool)
    case askpassUnavailable
    case askpassHelperMissing(String)
    case cancelled
    case unsupportedProtocol(ConnectionProtocol)
    case missingCredentials
    case webDAVMount(String)
    case untrustedCertificate(host: String)
    case ftpMount(String)

    public var description: String {
        switch self {
        case .alreadyMounted(let name, let pid, let mountPoint):
            return "连接已在运行: \(name) (pid=\(pid), \(mountPoint))"
        case .mountPointNotEmpty(let path):
            return "挂载点非空，拒绝覆盖: \(path)"
        case .staleMount(let path):
            return "挂载点上还有残留挂载: \(path)（应用会自动清理并重试；命令行可用 remotedrive-unmount）"
        case .trustRequired(let keys):
            let list = keys.map { "\($0.keyType) \($0.fingerprint ?? "?")" }
                .joined(separator: "\n  ")
            return "主机密钥未信任:\n  \(list)"
        case .unexpectedHostKeyChange(let old, let new):
            return "主机密钥已变化（可能是中间人攻击）: 旧 \(old.fingerprint ?? "?")，新 \(new.fingerprint ?? "?")"
        case .sshConfig(let detail):
            return detail
        case .remotePath(let detail):
            return detail
        case .hostKeyVerificationFailed(let alias, let changed):
            if changed {
                return "\(alias) 的主机密钥已变化（可能是中间人攻击）。请先在终端运行 ssh \(alias) 检查。"
            }
            return "首次连接 \(alias)：请先在终端运行 ssh \(alias) 确认主机密钥，然后重试。"
        case .askpassUnavailable:
            return "密码认证需要 askpass"
        case .askpassHelperMissing(let path):
            return "找不到 askpass helper: \(path)"
        case .cancelled:
            return "连接已取消"
        case .unsupportedProtocol(let kind):
            return "暂不支持 \(kind.rawValue) 协议（将在后续版本提供）"
        case .missingCredentials:
            return "缺少凭据：请先为该连接保存密码"
        case .webDAVMount(let detail):
            return "WebDAV 挂载失败：\(detail)"
        case .untrustedCertificate(let host):
            return "WebDAV 服务器证书不受信任：\(host)。请先将签发该证书的 CA 加入系统钥匙串，或改用 http 连接。"
        case .ftpMount(let detail):
            return "FTP 挂载失败：\(detail)"
        }
    }
}

/// Mounts one connection: attach the shared volume, check the mount point,
/// pick the backend for the connection's protocol, then record the run state.
///
/// Everything protocol-specific (host-key verification, ControlMaster, sshfs
/// or NetFS) lives in a `MountBackend`. The engine owns the shared prologue and
/// `unmount`/`prepareForQuit` are the single cleanup paths for callers such as
/// the app and the CLI.
public final class MountEngine {
    public let connection: Connection
    /// Called when OpenSSH asks for a secret. Runs on a background queue; the
    /// UI layer may block it while showing a prompt.
    public var secretProvider: ((AskpassRequest) -> AskpassResponse)?
    /// Looks up a saved credential for native protocols (WebDAV and FTP). The
    /// default is the same Keychain/secret-file path the app uses; the CLI and
    /// tests replace it so a secret can come from the environment or a fake.
    public var secretLookup: ((Connection) -> String?)? = {
        KeychainStore.password(for: $0.id)
    }

    private let stateLock = NSLock()
    private var backend: MountBackend?
    private var cancelled = false
    private let backendFactory: (MountBackendRequest) throws -> MountBackend

    public convenience init(
        connection: Connection,
        secretProvider: ((AskpassRequest) -> AskpassResponse)? = nil
    ) {
        self.init(
            connection: connection,
            secretProvider: secretProvider,
            backendFactory: MountBackendRouter.makeBackend(for:)
        )
    }

    /// Test seam: substitutes the protocol router with a fake backend factory.
    init(
        connection: Connection,
        secretProvider: ((AskpassRequest) -> AskpassResponse)? = nil,
        backendFactory: @escaping (MountBackendRequest) throws -> MountBackend
    ) {
        self.connection = connection
        self.secretProvider = secretProvider
        self.backendFactory = backendFactory
    }

    public var isMounted: Bool {
        MountTable.isMounted(RemoteDrivePaths.mountPoint(for: connection.name).path)
    }

    public var sshfsPID: Int32? {
        currentBackend()?.processPID
    }

    /// The backend process is still running. Cheap (no process spawn); used by
    /// the app's health check to catch a session that ended without the exit
    /// monitor.
    public var isRunning: Bool {
        currentBackend()?.isRunning ?? false
    }

    /// Asks the transport whether it is still alive. For SSH this spawns
    /// `ssh -O check`, so call it off the main thread.
    public func masterIsRunning() -> Bool {
        currentBackend()?.transportIsAlive() ?? false
    }

    /// Tail of the backend log, for explaining why a session ended. Reads the
    /// log file only; never touches the mount point.
    public func sshfsLogTail(limit: Int = 600) -> String {
        guard let url = currentBackend()?.logURL,
              let data = try? Data(contentsOf: url),
              !data.isEmpty
        else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? String(trimmed.suffix(limit)) : trimmed
    }

    /// Runs the full mount flow. On error everything started so far is
    /// unwound, so a failed attempt leaves no processes or sockets behind.
    public func mount(
        trustNewHostKey: Bool,
        ensureVolume: Bool = true,
        mountTimeout: TimeInterval = 15,
        progress: ((MountStage) -> Void)? = nil
    ) throws -> MountOutcome {
        let name = connection.name
        try connection.validate()
        try RemoteDrivePaths.ensureDirectories()

        if let existing = try? RunStateStore.load(name: name),
           let pid = Self.liveOwner(of: existing) {
            throw MountEngineError.alreadyMounted(
                name: name,
                pid: pid,
                mountPoint: existing.mountPoint
            )
        }

        let mountPoint = RemoteDrivePaths.mountPoint(for: name).path

        if ensureVolume {
            progress?(.volume)
            try SparsebundleManager().ensureAttached()
        }

        // Inspect the mount point *after* the parent volume exists, and never
        // with readdir: a dead FUSE-T dentry that is no longer in getmntinfo
        // still blocks the first open() forever. `MountPointProbe` uses a
        // bounded rmdir probe and also clears an empty stale directory.
        switch MountPointProbe.inspect(mountPoint) {
        case .ready:
            break
        case .nonEmpty:
            throw MountEngineError.mountPointNotEmpty(mountPoint)
        case .blocked:
            throw MountEngineError.staleMount(mountPoint)
        }

        let request = MountBackendRequest(
            connection: connection,
            mountPoint: mountPoint,
            secretProvider: secretProvider,
            secretLookup: secretLookup,
            mountTimeout: mountTimeout,
            trustNewHostKey: trustNewHostKey
        )
        let backend = try backendFactory(request)
        stateLock.lock()
        self.backend = backend
        stateLock.unlock()

        do {
            try checkCancelled()
            try backend.mount { stage in progress?(stage) }
            try checkCancelled()

            let details = (backend as? BackendRunStateProviding)?.backendRunState
            let state = RunState(
                name: name,
                host: details?.host ?? connection.host,
                port: details?.port ?? connection.port,
                username: details?.username ?? connection.username,
                remotePath: details?.remotePath ?? connection.remotePath,
                mountPoint: mountPoint,
                socketPath: details?.socketPath,
                sshfsPID: backend.processPID,
                supervisorPID: getpid(),
                protocolKind: connection.protocolKind
            )
            try RunStateStore.save(state)

            return MountOutcome(
                mountPoint: mountPoint,
                socketPath: state.socketPath,
                sshfsPID: backend.processPID,
                state: state
            )
        } catch {
            stateLock.lock()
            if self.backend === backend {
                self.backend = nil
            }
            stateLock.unlock()
            _ = backend.unmount()
            throw error
        }
    }

    /// Stops the backend, then removes the run state and mount point only when
    /// the backend reports the mount is gone. Keeping both after a failed
    /// unmount lets the next launch retry instead of orphaning the mount.
    /// Safe to call when nothing is mounted.
    public func unmount() {
        stateLock.lock()
        cancelled = true
        let backend = self.backend
        self.backend = nil
        stateLock.unlock()

        let mountPoint = RemoteDrivePaths.mountPoint(for: connection.name).path
        guard Self.shouldClearAfterUnmount(
            backendResult: backend?.unmount(),
            mountPoint: mountPoint
        ) else { return }
        RunStateStore.remove(name: connection.name)
        CleanupService.removeMountPointIfEmpty(mountPoint)
    }

    /// Whether an unmount attempt may remove the run state and mount point.
    ///
    /// A backend that reports success has already confirmed the mount is gone.
    /// No backend is not the same thing: after a failed unmount the backend is
    /// nil and the state is the only record tying a still-present mount to its
    /// connection. Keep it so the next attempt (or launch) can retry; only a
    /// mount that is really absent lets the state go.
    static func shouldClearAfterUnmount(
        backendResult: Bool?,
        mountPoint: String
    ) -> Bool {
        if let backendResult { return backendResult }
        return !MountTable.isMounted(mountPoint)
    }

    /// Quit path. Stops askpass, then terminates the backend process while the
    /// app is still running: FUSE-T removes the mount itself in that case,
    /// which avoids the dead-mount state that the after-quit helper cannot
    /// always clean up. Everything else (volume detach, leftover state) is left
    /// to `remotedrive-unmount`.
    public func prepareForQuit(wait seconds: TimeInterval = 2) {
        stateLock.lock()
        cancelled = true
        let backend = self.backend
        stateLock.unlock()

        backend?.prepareForQuit(wait: seconds)
    }

    /// Blocks until the backend process exits (or none was ever started).
    public func waitUntilExit() -> Int32? {
        currentBackend()?.waitUntilExit()
    }

    // MARK: - Helpers

    /// The pid of the process still owning a recorded mount, if any.
    ///
    /// SSH-family state names sshfs; native state has no backend process, so
    /// its supervisor plus the mount table are the evidence. Returning the
    /// supervisor for a live native mount lets the app wait for the previous
    /// instance instead of treating the mount as stale and unmounting it.
    static func liveOwner(of state: RunState) -> Int32? {
        if let pid = state.sshfsPID {
            return CleanupService.isProcessRunning(pid) ? pid : nil
        }
        guard let supervisor = state.supervisorPID,
              CleanupService.isProcessRunning(supervisor),
              MountTable.isMounted(state.mountPoint)
        else { return nil }
        // A native mount's supervisor is this very process: the state was left
        // by our own failed unmount (NetFS can refuse `umount` for ~90 s), not
        // by another live instance. Treat it as stale so `mount()` reaches the
        // mount-point probe and the app's stale-mount recovery instead of
        // reporting `alreadyMounted` and dead-ending reconnect until relaunch.
        if state.protocolKind.isNative, supervisor == getpid() {
            return nil
        }
        return supervisor
    }

    private func currentBackend() -> MountBackend? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return backend
    }

    private func checkCancelled() throws {
        stateLock.lock()
        let value = cancelled
        stateLock.unlock()
        if value {
            throw MountEngineError.cancelled
        }
    }
}
