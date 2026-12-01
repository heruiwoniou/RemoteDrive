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
        timeout: TimeInterval = 15,
        mount: @escaping (MountRequest) throws -> Void
    ) -> WebDAVBackend {
        WebDAVBackend(
            connection: connection,
            mountPoint: mountPoint,
            secretLookup: { _ in secret },
            timeout: timeout,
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

    /// `--timeout` / `MountEngine.mount(mountTimeout:)` must reach NetFS
    /// instead of being replaced by the old hard-coded 15 seconds.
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
        #expect(WebDAVBackend(request: request).timeout == 7)
    }
}

@Suite("NetFS completion wait")
struct NetFSCompletionWaitTests {
    /// A mount that appears in `MountTable` before the completion callback
    /// must end the wait immediately, not after the full deadline.
    @Test func anEarlyMountEndsTheWaitWithoutWaitingForTheDeadline() {
        var now = Date(timeIntervalSince1970: 0)
        var polls = 0
        let outcome = NetFSClient.waitForCompletion(
            timeout: 15,
            now: { now },
            completionStatus: { nil },
            isMounted: {
                polls += 1
                return polls == 2
            },
            sleep: { now = now.addingTimeInterval($0) }
        )

        #expect(outcome == .appeared)
        #expect(polls == 2)
        #expect(now.timeIntervalSince1970 < 15)
    }

    @Test func aCompletionCallbackWinsOverTheMountTable() {
        let outcome = NetFSClient.waitForCompletion(
            timeout: 15,
            now: { Date(timeIntervalSince1970: 0) },
            completionStatus: { -6602 },
            isMounted: { true },
            sleep: { _ in }
        )
        #expect(outcome == .completed(-6602))
    }

    @Test func theDeadlineIsReportedWhenNothingAppears() {
        var now = Date(timeIntervalSince1970: 0)
        let outcome = NetFSClient.waitForCompletion(
            timeout: 1,
            now: { now },
            completionStatus: { nil },
            isMounted: { false },
            sleep: { now = now.addingTimeInterval($0) }
        )
        #expect(outcome == .deadline)
    }
}
