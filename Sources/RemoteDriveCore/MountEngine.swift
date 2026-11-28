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
            return "挂载点上还有残留挂载: \(path)（先运行 unmount 清理）"
        case .trustRequired(let keys):
            let list = keys.map { "\($0.keyType) \($0.fingerprint ?? "?")" }
                .joined(separator: "\n  ")
            return "主机密钥未信任:\n  \(list)"
        case .unexpectedHostKeyChange(let old, let new):
            return "主机密钥已变化（可能是中间人攻击）: 旧 \(old.fingerprint ?? "?")，新 \(new.fingerprint ?? "?")"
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
        // Check the mount table first: touching a stale FUSE mount with the
        // filesystem APIs blocks forever.
        if MountTable.isMounted(mountPoint) {
            throw MountEngineError.staleMount(mountPoint)
        }
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: mountPoint),
           !contents.isEmpty {
            throw MountEngineError.mountPointNotEmpty(mountPoint)
        }

        if ensureVolume {
            progress?(.volume)
            try SparsebundleManager().ensureAttached()
        }

        progress?(.hostKey)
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

        do {
            let askpass = try startAskpassIfNeeded()
            setComponents(askpass: askpass, master: nil, session: nil)
            try checkCancelled()

            let socketPath = RemoteDrivePaths.masterSocket(for: name).path
            let masterConfiguration = SSHMasterConfiguration(
                host: connection.host,
                port: connection.port,
                username: connection.username,
                socketPath: socketPath,
                knownHostsPath: RemoteDrivePaths.knownHosts.path,
                auth: connection.auth,
                serverAliveInterval: connection.serverAliveInterval,
                askpass: askpass?.configuration,
                masterLogPath: RemoteDrivePaths.masterLog(for: name).path
            )
            let newMaster = SSHMaster(configuration: masterConfiguration)
            progress?(.connecting)
            try newMaster.start()
            setComponents(askpass: askpass, master: newMaster, session: nil)
            try checkCancelled()

            progress?(.remotePath)
            try newMaster.preflightDirectory(
                connection.remotePath,
                requireWritable: !connection.readOnly
            )

            let sessionConfiguration = SSHFSSessionConfiguration(
                connectionName: name,
                host: connection.host,
                port: connection.port,
                username: connection.username,
                remotePath: connection.remotePath,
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
                host: connection.host,
                port: connection.port,
                username: connection.username,
                remotePath: connection.remotePath,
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
        let requiresAskpass = connection.auth.kind == .password
            || connection.auth.kind == .keyboardInteractive
        guard let provider = secretProvider else {
            if requiresAskpass {
                throw MountEngineError.askpassUnavailable
            }
            return nil
        }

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

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if result != errSecSuccess {
            return UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
