import Testing
@testable import RemoteDriveCore

@Test func sanitizeConnectionName() {
    #expect(ConnectionName.sanitize("server/web:1") == "server-web-1")
}
