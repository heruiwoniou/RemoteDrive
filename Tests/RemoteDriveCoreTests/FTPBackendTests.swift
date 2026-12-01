import Darwin
import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("FTP backend")
struct FTPBackendTests {
    private func makeConnection(readOnly: Bool = false) -> Connection {
        Connection(
            name: "ftp",
            host: "example.com",
            port: 21,
            username: "alice",
            remotePath: "/pub",
            auth: .password,
            protocolKind: .ftp,
            readOnly: readOnly
        )
    }

    /// A unique path the backend may create and the test removes again.
    private func makeMountPoint() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("rd-webdav-\(UUID().uuidString)", isDirectory: true)
            .path
    }

    private func makeBackend(
        connection: Connection,
        mountPoint: String,
        secret: String? = "ftp-test-credential",
        timeout: TimeInterval = 15,
        log: @escaping (MountRequest) -> Void = { _ in },
        mount: @escaping (MountRequest) throws -> Void
    ) -> FTPBackend {
        FTPBackend(
            connection: connection,
            mountPoint: mountPoint,
            secretLookup: { _ in secret },
            timeout: timeout,
            log: log,
            mount: mount
        )
    }

    @Test func ftpIsAlwaysReadOnly() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        var captured: MountRequest?
        try makeBackend(
            connection: makeConnection(readOnly: false),
            mountPoint: mountPoint
        ) { captured = $0 }.mount(progress: { _ in })

        let request = try #require(captured)
        #expect(request.readOnly)
        #expect((request.mountFlags & MNT_RDONLY) != 0)
        #expect((request.mountFlags & MNT_DONTBROWSE) != 0)
        #expect(request.url.scheme == "ftp")
        #expect(request.url.port == 21)
        #expect(request.url.path == "/pub")
        #expect(request.mountPoint == mountPoint)
    }

    /// NetFS accepts FTP credentials only when they are in the in-memory URL
    /// userinfo (the spike's separate-argument form returns status 1). The
    /// stored URL stays clean so nothing that prints it can leak the secret.
    @Test func ftpCredentialLivesOnlyInTheInMemoryURL() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        var captured: MountRequest?
        try makeBackend(
            connection: makeConnection(),
            mountPoint: mountPoint
        ) { captured = $0 }.mount(progress: { _ in })

        let request = try #require(captured)
        #expect(request.credentialPlacement == .urlUserinfo)
        #expect(request.url.user == nil)
        #expect(request.url.password == nil)
        #expect(!request.url.absoluteString.contains("ftp-test-credential"))

        let inMemory = request.urlWithCredential
        #expect(inMemory.user == "alice")
        #expect(inMemory.password == "ftp-test-credential")
        #expect(inMemory.scheme == "ftp")
        #expect(inMemory.host == "example.com")
        #expect(inMemory.port == 21)
        #expect(inMemory.path == "/pub")
    }

    @Test func ftpCredentialNeverReachesTheLog() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        let secret = "ftp-test-credential"
        var loggedLine = ""
        var captured: MountRequest?
        let backend = makeBackend(
            connection: makeConnection(),
            mountPoint: mountPoint,
            log: { request in
                loggedLine = NetFSClient.startMessage(for: request)
            }
        ) { captured = $0 }

        try backend.mount(progress: { _ in })

        try #require(captured != nil)
        #expect(!loggedLine.isEmpty)
        #expect(loggedLine.contains("FTP mount start"))
        #expect(!loggedLine.contains(secret))
        #expect(!loggedLine.contains("alice:\(secret)"))
        #expect(!loggedLine.contains("ftp://alice"))
    }

    @Test func ftpMountFailureNamesFTP() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        let backend = makeBackend(
            connection: makeConnection(),
            mountPoint: mountPoint
        ) { _ in
            throw NetFSClient.MountError.status(-6602)
        }

        do {
            try backend.mount(progress: { _ in })
            Issue.record("a non-zero NetFS status must throw")
        } catch {
            let description = String(describing: error)
            #expect(error is MountEngineError)
            #expect(description.contains("FTP"))
            #expect(description.contains("-6602"))
        }
    }

    @Test func missingPasswordFailsBeforeMounting() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        var mountCalled = false
        let backend = makeBackend(
            connection: makeConnection(),
            mountPoint: mountPoint,
            secret: nil
        ) { _ in mountCalled = true }

        #expect(throws: MountEngineError.self) {
            try backend.mount(progress: { _ in })
        }
        #expect(!mountCalled)
        #expect(!MountTable.isMounted(mountPoint))
    }

    /// `--timeout` must reach NetFS rather than the old hard-coded 15 s.
    @Test func mountTimeoutReachesTheMountRequest() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        var captured: MountRequest?
        try makeBackend(
            connection: makeConnection(),
            mountPoint: mountPoint,
            timeout: 3
        ) { captured = $0 }.mount(progress: { _ in })

        #expect(try #require(captured).timeout == 3)
    }

    @Test func requestTimeoutIsUsedForTheDefaultMount() throws {
        let request = MountBackendRequest(
            connection: makeConnection(),
            mountPoint: makeMountPoint(),
            secretProvider: nil,
            secretLookup: { _ in "secret" },
            mountTimeout: 7,
            trustNewHostKey: false
        )
        #expect(FTPBackend(request: request).timeout == 7)
    }
}
