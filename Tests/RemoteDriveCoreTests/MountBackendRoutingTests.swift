import Foundation
import Testing
@testable import RemoteDriveCore

/// Serializes tests that change the process-wide `REMOTEDRIVE_*` overrides.
///
/// `RemoteDrivePaths` reads the environment on every access, so two tests (even
/// in different suites) that point it at different throwaway directories must
/// not overlap.
enum RemoteDriveTestEnvironment {
    static let lock = NSLock()

    static func withTemporaryHome<T>(_ body: (URL) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotedrive-tests-\(UUID().uuidString)", isDirectory: true)
        let previousHome = ProcessInfo.processInfo.environment["REMOTEDRIVE_HOME"]
        let previousRuntime = ProcessInfo.processInfo.environment["REMOTEDRIVE_RUNTIME"]
        let previousVolume = ProcessInfo.processInfo.environment["REMOTEDRIVE_VOLUME_ROOT"]
        setenv("REMOTEDRIVE_HOME", root.path, 1)
        setenv("REMOTEDRIVE_RUNTIME", root.appendingPathComponent("runtime").path, 1)
        setenv(
            "REMOTEDRIVE_VOLUME_ROOT",
            root.appendingPathComponent("volume").path,
            1
        )
        defer {
            restore("REMOTEDRIVE_HOME", previousHome)
            restore("REMOTEDRIVE_RUNTIME", previousRuntime)
            restore("REMOTEDRIVE_VOLUME_ROOT", previousVolume)
            try? FileManager.default.removeItem(at: root)
        }
        return try body(root)
    }

    private static func restore(_ key: String, _ value: String?) {
        if let value {
            setenv(key, value, 1)
        } else {
            unsetenv(key)
        }
    }
}

final class FakeBackend: MountBackend {
    var didMount = false
    var didUnmount = false
    var unmountResult = true
    var mountError: Error?
    var processPID: Int32? { nil }
    var isRunning = true
    var logURL: URL? { nil }
    func mount(progress: (MountStage) -> Void) throws {
        didMount = true
        if let mountError { throw mountError }
    }
    func unmount() -> Bool {
        didUnmount = true
        return unmountResult
    }
    func prepareForQuit(wait: TimeInterval) {}
    func waitUntilExit() -> Int32? { nil }
    func transportIsAlive() -> Bool { true }
}

struct RoutingFailure: Error {}

@Suite("Mount backend routing", .serialized)
struct MountBackendRoutingTests {
    private func sftpConnection() -> Connection {
        Connection(
            name: "route-sftp",
            host: "example.com",
            port: 22,
            username: "me",
            remotePath: "/home/me",
            auth: .agent,
            protocolKind: .sftp
        )
    }

    private func makeEngine(
        connection: Connection,
        fake: FakeBackend,
        requests: @escaping (MountBackendRequest) -> Void = { _ in }
    ) -> MountEngine {
        MountEngine(
            connection: connection,
            secretProvider: nil,
            backendFactory: { request in
                requests(request)
                return fake
            }
        )
    }

    @Test func sshAndSFTPRouteToTheSSHBackend() throws {
        try RemoteDriveTestEnvironment.withTemporaryHome { _ in
            let fake = FakeBackend()
            var requested: MountBackendRequest?
            let engine = makeEngine(connection: sftpConnection(), fake: fake) {
                requested = $0
            }

            let outcome = try engine.mount(
                trustNewHostKey: false,
                ensureVolume: false
            )

            #expect(fake.didMount)
            #expect(requested?.connection.protocolKind == .sftp)
            #expect(requested?.mountPoint.hasSuffix("/route-sftp") == true)
            #expect(outcome.state.protocolKind == .sftp)
        }
    }

    @Test func aFailedMountUnwindsTheBackend() throws {
        try RemoteDriveTestEnvironment.withTemporaryHome { _ in
            let fake = FakeBackend()
            fake.mountError = RoutingFailure()
            let engine = makeEngine(connection: sftpConnection(), fake: fake)

            #expect(throws: RoutingFailure.self) {
                try engine.mount(trustNewHostKey: false, ensureVolume: false)
            }
            #expect(fake.didMount)
            #expect(fake.didUnmount)
        }
    }

    /// `unmount` must not delete the only record of a mount that is still
    /// there: the next launch needs the run state (and the mount point) to
    /// retry the teardown instead of treating the mount as an orphan.
    @Test func aFailedUnmountKeepsTheRunStateAndMountPoint() throws {
        try RemoteDriveTestEnvironment.withTemporaryHome { _ in
            let fake = FakeBackend()
            let engine = makeEngine(connection: sftpConnection(), fake: fake)
            _ = try engine.mount(trustNewHostKey: false, ensureVolume: false)

            let name = "route-sftp"
            let state = try #require(try RunStateStore.load(name: name))
            try FileManager.default.createDirectory(
                atPath: state.mountPoint,
                withIntermediateDirectories: true
            )

            fake.unmountResult = false
            engine.unmount()
            #expect(try RunStateStore.load(name: name) != nil)
            #expect(FileManager.default.fileExists(atPath: state.mountPoint))

            fake.unmountResult = true
            engine.unmount()
            #expect(try RunStateStore.load(name: name) == nil)
            #expect(!FileManager.default.fileExists(atPath: state.mountPoint))
        }
    }

    @Test func ftpRoutesToTheFTPBackend() throws {
        try RemoteDriveTestEnvironment.withTemporaryHome { _ in
            let connection = Connection(
                name: "route-ftp",
                host: "example.com",
                port: 21,
                username: "me",
                remotePath: "/data",
                auth: .password,
                protocolKind: .ftp,
                readOnly: true
            )
            let request = MountBackendRequest(
                connection: connection,
                mountPoint: "/tmp/route-ftp",
                secretProvider: nil,
                secretLookup: { _ in "secret" },
                mountTimeout: 5,
                trustNewHostKey: false
            )
            let backend = try MountBackendRouter.makeBackend(for: request)
            #expect(backend is FTPBackend)
        }
    }

    @Test func webDAVRoutesToTheWebDAVBackend() throws {
        let connection = Connection(
            name: "route-webdav",
            host: "example.com",
            port: 443,
            username: "me",
            remotePath: "/dav",
            auth: .password,
            protocolKind: .webdav
        )
        let request = MountBackendRequest(
            connection: connection,
            mountPoint: "/tmp/route-webdav",
            secretProvider: nil,
            secretLookup: nil,
            mountTimeout: 5,
            trustNewHostKey: false
        )
        let backend = try MountBackendRouter.makeBackend(for: request)
        #expect(backend is WebDAVBackend)
    }

    @Test func nativeMountDisappearanceIsReportedAsDisconnected() throws {
        try RemoteDriveTestEnvironment.withTemporaryHome { _ in
            let connection = Connection(
                name: "health-webdav",
                host: "example.com",
                port: 443,
                username: "me",
                remotePath: "/dav",
                auth: .password,
                protocolKind: .webdav
            )
            let fake = FakeBackend()
            let engine = makeEngine(connection: connection, fake: fake)
            _ = try engine.mount(trustNewHostKey: false, ensureVolume: false)

            // A native backend is the mount table entry: once it is gone the
            // health check has to report a disconnect and reconnect.
            fake.isRunning = false
            let decision = MountHealth.evaluate(
                connection: connection,
                backendRunning: engine.isRunning
            )
            guard case .reconnect(let reason) = decision else {
                Issue.record("a native mount that disappeared must be reported as disconnected")
                return
            }
            #expect(reason.contains("已断开"))
            #expect(reason.contains("WebDAV"))
            #expect(!reason.lowercased().contains("sshfs"))
        }
    }

    @Test func sessionEndReasonNamesTheProtocol() {
        let connection = Connection(
            name: "status-webdav",
            host: "example.com",
            port: 443,
            username: "me",
            remotePath: "/dav",
            auth: .password,
            protocolKind: .webdav
        )
        let reason = MountHealth.sessionEndReason(
            connection: connection,
            status: 0,
            log: ""
        )
        #expect(reason.contains("WebDAV"))
        #expect(!reason.lowercased().contains("sshfs"))
    }

    @Test func runStateWithoutProtocolDecodesAsSSH() throws {
        let json = """
        {
          "name": "legacy",
          "host": "example.com",
          "port": 22,
          "username": "me",
          "remotePath": "/home/me",
          "mountPoint": "/Volumes/RemoteDrive/legacy",
          "socketPath": "/tmp/legacy.sock",
          "sshfsPID": 42,
          "supervisorPID": 43,
          "startedAt": "2026-01-02T03:04:05Z"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let state = try decoder.decode(RunState.self, from: Data(json.utf8))
        #expect(state.protocolKind == .ssh)
        #expect(state.socketPath == "/tmp/legacy.sock")
    }

    @Test func runStateRoundTripKeepsTheProtocol() throws {
        try RemoteDriveTestEnvironment.withTemporaryHome { _ in
            let state = RunState(
                name: "dav",
                host: "example.com",
                port: 443,
                username: "me",
                remotePath: "/dav",
                mountPoint: "/Volumes/RemoteDrive/dav",
                socketPath: nil,
                sshfsPID: 7,
                supervisorPID: 8,
                protocolKind: .webdav
            )
            try RunStateStore.save(state)

            let loaded = try #require(try RunStateStore.load(name: "dav"))
            #expect(loaded.protocolKind == .webdav)
            #expect(loaded.socketPath == nil)
        }
    }
}
