import Foundation
import Security

public enum MountStage: String, Sendable {
    case volume
    case hostKey
    case connecting
    case remotePath
    case mounting
}

public struct MountOutcome: Sendable {
    public let mountPoint: String
    public let socketPath: String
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
        }
    }
}

/// Mounts one connection: attach the shared volume, verify the host key,
/// authenticate a ControlMaster, preflight the remote path, then start sshfs
/// against that master.
///
/// The engine owns the askpass socket and both helper processes, so `unmount`
/// is the single cleanup path for callers such as the app and the CLI.
public final class MountEngine {
    public let connection: Connection
    /// Called when OpenSSH asks for a secret. Runs on a background queue; the
    /// UI layer may block it while showing a prompt.
    public var secretProvider: ((AskpassRequest) -> AskpassResponse)?
    /// Called after the askpass server starts, e.g. to surface a prompt.
    public var secretPromptHandler: ((String) -> Void)?

    private let stateLock = NSLock()
    private var master: SSHMaster?
    private var session: SSHFSSession?
    private var askpassServer: AskpassServer?
    private var cancelled = false

    public init(
        connection: Connection,
        secretProvider: ((AskpassRequest) -> AskpassResponse)? = nil
    ) {
        self.connection = connection
        self.secretProvider = secretProvider
    }

    public var isMounted: Bool {
        MountTable.isMounted(RemoteDrivePaths.mountPoint(for: connection.name).path)
    }

    public var sshfsPID: Int32? {
        session?.pid
    }

    /// sshfs is still running. Cheap (no process spawn); used by the app's
    /// health check to catch a session that ended without the exit monitor.
    public var isRunning: Bool {
        session?.isRunning ?? false
    }

    /// Asks the ControlMaster whether it is still alive. Spawns `ssh -O check`,
    /// so call it off the main thread.
    public func masterIsRunning() -> Bool {
        stateLock.lock()
        let master = self.master
        stateLock.unlock()
        return master?.check() ?? false
    }

    /// Tail of the sshfs log, for explaining why a session ended. Reads the log
    /// file only; never touches the mount point.
    public func sshfsLogTail(limit: Int = 600) -> String {
        guard let data = try? Data(
            contentsOf: RemoteDrivePaths.sshfsLog(for: connection.name)
        ), !data.isEmpty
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
           let pid = existing.sshfsPID,
           CleanupService.isProcessRunning(pid) {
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

        progress?(.hostKey)
        let configHost: SSHConfigHost?
        if let alias = connection.configAlias {
            // An ssh_config host may only be reachable through ProxyJump, and
            // its trusted key already lives in the user's own known_hosts, so
            // ssh-keyscan is skipped here and ssh verifies the key itself.
            do {
                configHost = try SSHConfig.resolve(alias: alias)
            } catch let error as SSHConfigError {
                throw MountEngineError.sshConfig(error.description)
            } catch {
                throw MountEngineError.sshConfig("\(error)")
            }
        } else {
            configHost = nil
            let hostKeyStore = HostKeyStore()
            do {
                _ = try hostKeyStore.verify(
                    host: connection.host,
                    port: connection.port,
                    trustNew: trustNewHostKey
                )
            } catch HostKeyError.unknown(let keys) {
                throw MountEngineError.trustRequired(keys)
            } catch HostKeyError.changed(let old, let new) {
                throw MountEngineError.unexpectedHostKeyChange(old, new)
            }
        }

        do {
            let askpass = try startAskpassIfNeeded()
            setComponents(askpass: askpass, master: nil, session: nil)
            try checkCancelled()

            let socketPath = RemoteDrivePaths.masterSocket(for: name).path
            let masterConfiguration = SSHMasterConfiguration(
                host: configHost?.hostname ?? connection.host,
                port: configHost?.port ?? connection.port,
                username: configHost?.user ?? connection.username,
                sshConfigAlias: connection.configAlias,
                socketPath: socketPath,
                knownHostsPath: RemoteDrivePaths.knownHosts.path,
                auth: connection.auth,
                serverAliveInterval: connection.serverAliveInterval,
                askpass: askpass?.configuration,
                masterLogPath: RemoteDrivePaths.masterLog(for: name).path
            )
            let newMaster = SSHMaster(configuration: masterConfiguration)
            progress?(.connecting)
            do {
                try newMaster.start()
            } catch SSHMasterError.startFailed(let detail) {
                if let alias = connection.configAlias,
                   let mapped = Self.mapHostKeyFailure(alias: alias, output: detail) {
                    throw mapped
                }
                throw SSHMasterError.startFailed(detail)
            }
            setComponents(askpass: askpass, master: newMaster, session: nil)
            try checkCancelled()

            progress?(.remotePath)
            // `~/…` is the default in the editor, but neither the quoted
            // preflight command nor sftp-server expands it; do it here over
            // the authenticated connection.
            let remotePath = try resolveRemotePath(master: newMaster)
            try newMaster.preflightDirectory(
                remotePath,
                requireWritable: !connection.readOnly
            )

            let sessionConfiguration = SSHFSSessionConfiguration(
                connectionName: name,
                host: configHost?.hostname ?? connection.host,
                port: configHost?.port ?? connection.port,
                username: configHost?.user ?? connection.username,
                sshConfigAlias: connection.configAlias,
                remotePath: remotePath,
                mountPoint: mountPoint,
                controlPath: socketPath,
                knownHostsPath: RemoteDrivePaths.knownHosts.path,
                readOnly: connection.readOnly,
                reconnect: connection.reconnect,
                serverAliveInterval: connection.serverAliveInterval,
                logPath: RemoteDrivePaths.sshfsLog(for: name).path
            )
            let newSession = SSHFSSession(configuration: sessionConfiguration)
            setComponents(askpass: askpass, master: newMaster, session: newSession)
            progress?(.mounting)
            try newSession.mount(timeout: mountTimeout)
            try checkCancelled()

            let state = RunState(
                name: name,
                host: configHost?.hostname ?? connection.host,
                port: configHost?.port ?? connection.port,
                username: configHost?.user ?? connection.username,
                remotePath: remotePath,
                mountPoint: mountPoint,
                socketPath: socketPath,
                sshfsPID: newSession.pid,
                supervisorPID: getpid()
            )
            try RunStateStore.save(state)

            return MountOutcome(
                mountPoint: mountPoint,
                socketPath: socketPath,
                sshfsPID: newSession.pid,
                state: state
            )
        } catch {
            stopComponents()
            throw error
        }
    }

    /// Stops sshfs, the ControlMaster, and askpass, then removes the run state.
    /// Safe to call when nothing is mounted.
    public func unmount() {
        stateLock.lock()
        cancelled = true
        stateLock.unlock()
        stopComponents()
        RunStateStore.remove(name: connection.name)
        CleanupService.removeMountPointIfEmpty(
            RemoteDrivePaths.mountPoint(for: connection.name).path
        )
    }

    /// Quit path. Stops askpass, then terminates sshfs while the app is still
    /// running: FUSE-T removes the mount itself in that case, which avoids the
    /// dead-mount state that the after-quit helper cannot always clean up.
    /// Everything else (volume detach, leftover state) is left to
    /// `remotedrive-unmount`.
    public func prepareForQuit(wait seconds: TimeInterval = 2) {
        stateLock.lock()
        cancelled = true
        let askpass = askpassServer
        let session = self.session
        askpassServer = nil
        stateLock.unlock()

        askpass?.stop()
        session?.terminateForQuit(wait: seconds)
    }

    /// Blocks until sshfs exits (or the session was never started).
    public func waitUntilExit() -> Int32? {
        session?.waitUntilExit()
    }

    // MARK: - Private

    private func setComponents(
        askpass: AskpassServer?,
        master: SSHMaster?,
        session: SSHFSSession?
    ) {
        stateLock.lock()
        askpassServer = askpass
        self.master = master
        self.session = session
        stateLock.unlock()
    }

    private func checkCancelled() throws {
        stateLock.lock()
        let value = cancelled
        stateLock.unlock()
        if value {
            throw MountEngineError.cancelled
        }
    }

    private func stopComponents() {
        stateLock.lock()
        let session = self.session
        let master = self.master
        let askpass = askpassServer
        self.session = nil
        self.master = nil
        askpassServer = nil
        stateLock.unlock()

        // Stop askpass first: closing its socket makes a pending helper fail
        // immediately, so an in-flight `ssh -f` gives up instead of waiting
        // for its full timeout.
        askpass?.stop()
        master?.stop()
        session?.unmount()
    }

    private func startAskpassIfNeeded() throws -> AskpassServer? {
        let kind = connection.auth.kind
        let wantsAskpass = kind == .password
            || kind == .keyboardInteractive
            || kind == .sshConfig
        guard let provider = secretProvider else {
            // ssh_config connections can work without a prompt (agent, key
            // without passphrase); SSHMaster then sets BatchMode=yes.
            if kind == .password || kind == .keyboardInteractive {
                throw MountEngineError.askpassUnavailable
            }
            return nil
        }
        guard wantsAskpass else { return nil }

        let helper = RemoteDrivePaths.askpassHelper
        guard FileManager.default.isExecutableFile(atPath: helper) else {
            throw MountEngineError.askpassHelperMissing(helper)
        }

        let token = Self.randomToken()
        let server = AskpassServer(
            socketPath: RemoteDrivePaths.askpassSocket(for: connection.name).path,
            token: token,
            handler: provider
        )
        try server.start()
        return server
    }

    private func resolveRemotePath(master: SSHMaster) throws -> String {
        let path = connection.remotePath
        guard RemotePath.requiresExpansion(path) else { return path }
        do {
            let home = try master.remoteHomeDirectory()
            return try RemotePath.expand(path, home: home)
        } catch let error as RemotePathError {
            throw MountEngineError.remotePath(error.description)
        } catch let error as SSHMasterError {
            throw MountEngineError.remotePath(error.description)
        }
    }

    /// Turns ssh's own host-key failure into a message that says what to do,
    /// because alias connections are verified against ~/.ssh/known_hosts and
    /// never reach the in-app trust sheet.
    private static func mapHostKeyFailure(
        alias: String,
        output: String
    ) -> MountEngineError? {
        let text = output.lowercased()
        guard text.contains("host key verification failed")
            || text.contains("remote host identification has changed")
        else { return nil }
        let changed = text.contains("remote host identification has changed")
        return .hostKeyVerificationFailed(alias: alias, changed: changed)
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if result != errSecSuccess {
            return UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
