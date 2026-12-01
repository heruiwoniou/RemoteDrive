import Darwin
import Foundation

/// The native FTP backend.
///
/// Like WebDAV, an FTP mount is owned by the system's NetFS stack, not by a
/// helper we spawn, so this backend has no process pid and nothing to kill on
/// quit: the app hands teardown to `remotedrive-unmount`. The mount closure and
/// the start-line logger are injected so unit tests never call NetFS and never
/// write to the real log directory.
///
/// FTP is read-only and unencrypted. NetFS mounts `ftp://` only when the
/// credential is embedded in the in-memory URL userinfo (the spike's separate
/// user/password form returns status 1); `NetFSClient` strips that userinfo
/// before spawning `ftpfs_agent`, so the secret never reaches an argv or a log.
final class FTPBackend: MountBackend, BackendRunStateProviding {
    typealias MountClosure = (MountRequest) throws -> Void
    typealias LogClosure = (MountRequest) -> Void

    private let connection: Connection
    private let mountPoint: String
    private let secretLookup: ((Connection) -> String?)?
    /// How long NetFS may take before the request is cancelled and polled.
    let timeout: TimeInterval
    private let log: LogClosure
    private let mountClosure: MountClosure

    private let stateLock = NSLock()
    private var cancelled = false

    init(
        connection: Connection,
        mountPoint: String,
        secretLookup: ((Connection) -> String?)?,
        timeout: TimeInterval = 15,
        log: @escaping LogClosure = NetFSClient.logStart,
        mount: @escaping MountClosure = { try NetFSClient.mount($0) }
    ) {
        self.connection = connection
        self.mountPoint = mountPoint
        self.secretLookup = secretLookup
        self.timeout = timeout
        self.log = log
        self.mountClosure = mount
    }

    convenience init(request: MountBackendRequest) {
        self.init(
            connection: request.connection,
            mountPoint: request.mountPoint,
            secretLookup: request.secretLookup,
            timeout: request.mountTimeout
        )
    }

    // MARK: - MountBackend

    /// NetFS owns the filesystem agent; the app does not own a pid for it.
    var processPID: Int32? { nil }

    var isRunning: Bool {
        MountTable.isMounted(mountPoint)
    }

    var logURL: URL? {
        RemoteDrivePaths.ftpLog(for: connection.name)
    }

    var backendRunState: BackendRunState? {
        BackendRunState(
            host: connection.host,
            port: connection.port,
            username: connection.username,
            remotePath: connection.remotePath,
            socketPath: nil
        )
    }

    func mount(progress: (MountStage) -> Void) throws {
        progress(.connecting)

        guard let password = secretLookup?(connection), !password.isEmpty else {
            throw MountEngineError.missingCredentials
        }

        try createMountPoint()

        let request = MountRequest(
            url: try ftpURL(),
            user: connection.username,
            password: password,
            mountPoint: mountPoint,
            // FTP is read-only by construction: validation also rejects a
            // writable FTP connection, and this makes the mount flag
            // independent of the saved object (defence in depth).
            readOnly: true,
            logURL: logURL,
            timeout: timeout,
            credentialPlacement: .urlUserinfo,
            label: "FTP"
        )

        log(request)
        progress(.mounting)
        do {
            try mountClosure(request)
        } catch let error as MountEngineError {
            throw error
        } catch {
            throw MountEngineError.ftpMount(String(describing: error))
        }
    }

    @discardableResult
    func unmount() -> Bool {
        stateLock.lock()
        cancelled = true
        stateLock.unlock()
        return CleanupService.forceUnmountAndWait(mountPoint, timeout: 5)
    }

    /// No helper process to stop. The detached `remotedrive-unmount` helper
    /// unmounts the volume after the app exits.
    func prepareForQuit(wait seconds: TimeInterval) {}

    /// Polls the mount table; a native mount has no child process whose exit
    /// could be awaited. Absence means the server (or NetFS) dropped it.
    func waitUntilExit() -> Int32? {
        while !isCancelled {
            if !MountTable.isMounted(mountPoint) {
                return 0
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return nil
    }

    func transportIsAlive() -> Bool {
        true
    }

    // MARK: - Private

    private func createMountPoint() throws {
        if mkdir(mountPoint, 0o700) != 0, errno != EEXIST {
            let detail = String(cString: strerror(errno))
            throw MountEngineError.ftpMount(
                "无法创建挂载点 \(mountPoint)（\(detail)）"
            )
        }
    }

    /// Builds the NetFS URL without credentials. `NetFSClient` adds the FTP
    /// userinfo in memory when it calls `NetFSMountURLAsync`.
    private func ftpURL() throws -> URL {
        var components = URLComponents()
        components.scheme = "ftp"
        components.host = connection.host
        components.port = connection.port
        let path = connection.remotePath.isEmpty ? "/" : connection.remotePath
        components.path = path.hasPrefix("/") ? path : "/" + path
        guard let url = components.url else {
            throw MountEngineError.ftpMount("FTP URL 无效")
        }
        return url
    }

    private var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }
}
