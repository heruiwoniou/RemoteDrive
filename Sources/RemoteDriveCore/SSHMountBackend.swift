import Foundation
import Security

/// The SSH/SFTP backend: verify the host key, authenticate a ControlMaster,
/// preflight the remote path, then start sshfs against that master.
///
/// This is the historical `MountEngine` SSH flow moved behind `MountBackend`
/// without behaviour changes; it owns the askpass socket and both helper
/// processes, so `unmount` is the single cleanup path.
final class SSHMountBackend: MountBackend, BackendRunStateProviding {
    private let connection: Connection
    private let mountPoint: String
    private let secretProvider: ((AskpassRequest) -> AskpassResponse)?
    private let mountTimeout: TimeInterval
    private let trustNewHostKey: Bool

    private let stateLock = NSLock()
    private var master: SSHMaster?
    private var session: SSHFSSession?
    private var askpassServer: AskpassServer?
    private var cancelled = false
    private var runState: BackendRunState?

    init(request: MountBackendRequest) {
        self.connection = request.connection
        self.mountPoint = request.mountPoint
        self.secretProvider = request.secretProvider
        self.mountTimeout = request.mountTimeout
        self.trustNewHostKey = request.trustNewHostKey
    }

    // MARK: - MountBackend

    var processPID: Int32? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return session?.pid
    }

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return session?.isRunning ?? false
    }

    var logURL: URL? {
        RemoteDrivePaths.sshfsLog(for: connection.name)
    }

    var backendRunState: BackendRunState? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return runState
    }

    func mount(progress: (MountStage) -> Void) throws {
        let name = connection.name

        progress(.hostKey)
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
            progress(.connecting)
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

            progress(.remotePath)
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
            progress(.mounting)
            try newSession.mount(timeout: mountTimeout)
            try checkCancelled()

            let details = BackendRunState(
                host: configHost?.hostname ?? connection.host,
                port: configHost?.port ?? connection.port,
                username: configHost?.user ?? connection.username,
                remotePath: remotePath,
                socketPath: socketPath
            )
            stateLock.lock()
            runState = details
            stateLock.unlock()
        } catch {
            stopComponents()
            throw error
        }
    }

    /// Stops sshfs, the ControlMaster, and askpass. Safe to call when nothing
    /// is mounted. Returns whether the mount point is gone afterwards; a
    /// still-mounted leftover must keep its run state for the next retry.
    @discardableResult
    func unmount() -> Bool {
        stateLock.lock()
        cancelled = true
        stateLock.unlock()
        stopComponents()
        return !MountTable.isMounted(mountPoint)
    }

    /// Quit path. Stops askpass, then terminates sshfs while the app is still
    /// running: FUSE-T removes the mount itself in that case, which avoids the
    /// dead-mount state that the after-quit helper cannot always clean up.
    func prepareForQuit(wait seconds: TimeInterval) {
        stateLock.lock()
        cancelled = true
        let askpass = askpassServer
        let session = self.session
        askpassServer = nil
        stateLock.unlock()

        askpass?.stop()
        session?.terminateForQuit(wait: seconds)
    }

    func waitUntilExit() -> Int32? {
        stateLock.lock()
        let session = self.session
        stateLock.unlock()
        return session?.waitUntilExit()
    }

    func transportIsAlive() -> Bool {
        stateLock.lock()
        let master = self.master
        stateLock.unlock()
        return master?.check() ?? false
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
