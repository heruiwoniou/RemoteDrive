import Foundation

/// One mount implementation behind `MountEngine`: sshfs for the SSH family,
/// native NetFS for WebDAV/FTP.
///
/// The engine owns everything protocol-independent (volume attach, mount-point
/// probe, run state, cleanup) and drives a backend through this seam.
protocol MountBackend: AnyObject {
    /// The backend process pid recorded in the run state.
    var processPID: Int32? { get }
    var isRunning: Bool { get }
    /// Log file the engine tails when a session ends. Nil when the backend has
    /// no log yet.
    var logURL: URL? { get }
    func mount(progress: (MountStage) -> Void) throws
    /// Stops the backend and reports whether its mount point is gone. A `false`
    /// result means the run state and mount point must survive for a retry.
    func unmount() -> Bool
    func prepareForQuit(wait: TimeInterval)
    func waitUntilExit() -> Int32?
    /// Whether the transport behind the mount is still alive.
    func transportIsAlive() -> Bool
}

/// Everything a backend needs to start, captured at mount time so the factory
/// stays a single-argument closure and tests can substitute a fake.
struct MountBackendRequest {
    let connection: Connection
    let mountPoint: String
    let secretProvider: ((AskpassRequest) -> AskpassResponse)?
    /// Looks up a saved credential for native protocols. The engine defaults it
    /// to the Keychain (or the ad-hoc secret file); tests inject a closure so
    /// they never touch the real store.
    let secretLookup: ((Connection) -> String?)?
    let mountTimeout: TimeInterval
    /// Whether the user accepted the host key shown by the trust sheet.
    let trustNewHostKey: Bool
}

/// Protocol-specific values a backend contributes to the run-state file.
/// Backends that do not provide them fall back to the connection's own values.
struct BackendRunState {
    var host: String
    var port: Int
    var username: String
    var remotePath: String
    var socketPath: String?
}

protocol BackendRunStateProviding: AnyObject {
    var backendRunState: BackendRunState? { get }
}

/// Chooses the backend for a connection. Kept next to the protocol so the
/// protocol routing stays in one place as more backends land.
enum MountBackendRouter {
    static func makeBackend(for request: MountBackendRequest) throws -> MountBackend {
        switch request.connection.protocolKind {
        case .ssh, .sftp:
            return SSHMountBackend(request: request)
        case .webdav:
            return WebDAVBackend(request: request)
        case .ftp:
            return FTPBackend(request: request)
        }
    }
}
