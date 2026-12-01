import Darwin
import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("WebDAV backend")
struct WebDAVBackendTests {
    private func makeConnection(
        secure: Bool = true,
        readOnly: Bool = false
    ) -> Connection {
        Connection(
            name: "dav",
            host: "example.com",
            port: secure ? 443 : 8080,
            username: "alice",
            remotePath: "/dav",
            auth: .password,
            protocolKind: .webdav,
            webdavSecure: secure,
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
        secret: String? = "dav-test-credential",
        mount: @escaping (MountRequest) throws -> Void
    ) -> WebDAVBackend {
        WebDAVBackend(
            connection: connection,
            mountPoint: mountPoint,
            secretLookup: { _ in secret },
            log: { _ in },
            mount: mount
        )
    }

    @Test func webDAVURLNeverContainsThePassword() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        var captured: MountRequest?
        let backend = makeBackend(
            connection: makeConnection(),
            mountPoint: mountPoint
        ) { captured = $0 }

        try backend.mount(progress: { _ in })

        let request = try #require(captured)
        #expect(request.url.user == nil)
        #expect(request.url.password == nil)
        #expect(!request.url.absoluteString.contains("dav-test-credential"))
        #expect(request.password == "dav-test-credential")
        #expect(request.url.scheme == "https")
        #expect(request.url.port == 443)
        #expect(request.url.path == "/dav")
        #expect(request.mountPoint == mountPoint)
    }

    @Test func nobrowseAndReadOnlyFlagsAreAlwaysRequested() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        var writable: MountRequest?
        try makeBackend(
            connection: makeConnection(readOnly: false),
            mountPoint: mountPoint
        ) { writable = $0 }.mount(progress: { _ in })

        let writableRequest = try #require(writable)
        #expect((writableRequest.mountFlags & MNT_DONTBROWSE) != 0)
        #expect((writableRequest.mountFlags & MNT_RDONLY) == 0)

        var readOnly: MountRequest?
        try makeBackend(
            connection: makeConnection(readOnly: true),
            mountPoint: mountPoint
        ) { readOnly = $0 }.mount(progress: { _ in })

        let readOnlyRequest = try #require(readOnly)
        #expect((readOnlyRequest.mountFlags & MNT_DONTBROWSE) != 0)
        #expect((readOnlyRequest.mountFlags & MNT_RDONLY) != 0)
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

    @Test func nonZeroStatusBecomesAReadableError() throws {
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
            #expect(description.contains("WebDAV"))
            #expect(description.contains("-6602"))
        }
    }

    @Test func theURLFollowsTheSecureFlagAndNeverCarriesUserInfo() throws {
        let mountPoint = makeMountPoint()
        defer { rmdir(mountPoint) }

        var captured: MountRequest?
        try makeBackend(
            connection: makeConnection(secure: false),
            mountPoint: mountPoint
        ) { captured = $0 }.mount(progress: { _ in })

        let request = try #require(captured)
        #expect(request.url.scheme == "http")
        #expect(request.url.port == 8080)
        #expect(request.url.user == nil)
        #expect(request.url.password == nil)
    }
}
