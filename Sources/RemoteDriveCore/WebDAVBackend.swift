import Darwin
import Foundation

/// The native WebDAV backend.
///
/// WebDAV mounts are owned by the system's NetFS stack, not by a helper we
/// spawn, so this backend has no process pid and nothing to kill on quit: the
/// app hands teardown to `remotedrive-unmount`. The mount closure is injected
/// so unit tests never call NetFS.
final class WebDAVBackend: MountBackend, BackendRunStateProviding {
    typealias MountClosure = (MountRequest) throws -> Void
    typealias LogClosure = (MountRequest) -> Void
    /// Runs before NetFS sees the URL. HTTPS requests are checked against the
    /// system trust store so an untrusted certificate never reaches the NetFS
    /// certificate helper (issue #24).
    typealias TrustCheck = (URL) throws -> Void

    private let connection: Connection
    private let mountPoint: String
    private let secretLookup: ((Connection) -> String?)?
    /// How long NetFS may take before the request is cancelled and polled.
    let timeout: TimeInterval
    private let log: LogClosure
    private let trustCheck: TrustCheck
    private let mountClosure: MountClosure

    private let stateLock = NSLock()
    private var cancelled = false

    init(
        connection: Connection,
        mountPoint: String,
        secretLookup: ((Connection) -> String?)?,
        timeout: TimeInterval = 15,
        log: @escaping LogClosure = NetFSClient.logStart,
        trustCheck: @escaping TrustCheck = { try TLSTrust.verifySystemTrust(for: $0) },
        mount: @escaping MountClosure = { try NetFSClient.mount($0) }
    ) {
        self.connection = connection
        self.mountPoint = mountPoint
        self.secretLookup = secretLookup
        self.timeout = timeout
        self.log = log
        self.trustCheck = trustCheck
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
        RemoteDrivePaths.webdavLog(for: connection.name)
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
            url: try webDAVURL(),
            user: connection.username,
            password: password,
            mountPoint: mountPoint,
            readOnly: connection.readOnly,
            logURL: logURL,
            timeout: timeout
        )

        // A certificate the system does not trust must never reach NetFS: it
        // would spawn `webdav_cert_ui`, which can accept the certificate on the
        // user's behalf (issue #24). `http` has no certificate, so the trust
        // path is not entered at all.
        if request.url.scheme?.lowercased() == "https" {
            do {
                try trustCheck(request.url)
            } catch TLSTrust.Failure.untrusted(let host) {
                NetFSClient.logRefused(reason: "证书不受信任", for: request)
                throw MountEngineError.untrustedCertificate(host: host)
            } catch {
                NetFSClient.logRefused(reason: String(describing: error), for: request)
                throw MountEngineError.webDAVMount(String(describing: error))
            }
        }

        log(request)
        progress(.mounting)
        do {
            try mountClosure(request)
        } catch let error as MountEngineError {
            throw error
        } catch {
            throw MountEngineError.webDAVMount(String(describing: error))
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
            throw MountEngineError.webDAVMount(
                "无法创建挂载点 \(mountPoint)（\(detail)）"
            )
        }
    }

    /// Builds the NetFS URL. User and credential are never set here: NetFS
    /// receives them as separate arguments, and a URL with userinfo would leak
    /// the secret to anything that prints it.
    private func webDAVURL() throws -> URL {
        var components = URLComponents()
        components.scheme = connection.webdavSecure ? "https" : "http"
        components.host = connection.host
        components.port = connection.port
        let path = connection.remotePath.isEmpty ? "/" : connection.remotePath
        components.path = path.hasPrefix("/") ? path : "/" + path
        guard let url = components.url else {
            throw MountEngineError.webDAVMount("WebDAV URL 无效")
        }
        return url
    }

    private var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }
}
