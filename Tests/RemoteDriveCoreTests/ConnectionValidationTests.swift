import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Connection validation")
struct ConnectionValidationTests {
    private func connection(
        name: String = "dev",
        host: String = "example.com",
        port: Int = 22,
        username: String = "me",
        protocolKind: ConnectionProtocol = .ssh,
        webdavSecure: Bool = true,
        remotePath: String = "/home/me",
        auth: ConnectionAuth = .agent,
        readOnly: Bool = false
    ) -> Connection {
        Connection(
            name: name,
            host: host,
            port: port,
            username: username,
            remotePath: remotePath,
            auth: auth,
            protocolKind: protocolKind,
            webdavSecure: webdavSecure,
            readOnly: readOnly
        )
    }

    @Test func acceptsOrdinaryConnection() throws {
        try connection().validate()
    }

    @Test func acceptsLocalhost() throws {
        try connection(host: "localhost").validate()
        try connection(host: "127.0.0.1").validate()
    }

    @Test func rejectsHostWithWhitespaceOrSlash() {
        #expect(throws: ConnectionValidationError.invalidHost) {
            try connection(host: "exa mple.com").validate()
        }
        #expect(throws: ConnectionValidationError.invalidHost) {
            try connection(host: "example.com/path").validate()
        }
        #expect(throws: ConnectionValidationError.invalidHost) {
            try connection(host: "  ").validate()
        }
    }

    @Test func rejectsOutOfRangePort() {
        #expect(throws: ConnectionValidationError.invalidPort) {
            try connection(port: 0).validate()
        }
        #expect(throws: ConnectionValidationError.invalidPort) {
            try connection(port: 65536).validate()
        }
    }

    @Test func rejectsUsernameWithAtOrWhitespace() {
        #expect(throws: ConnectionValidationError.invalidUsername) {
            try connection(username: "me@host").validate()
        }
        #expect(throws: ConnectionValidationError.invalidUsername) {
            try connection(username: "me me").validate()
        }
        #expect(throws: ConnectionValidationError.invalidUsername) {
            try connection(username: "").validate()
        }
    }

    @Test func keyAuthRequiresKeyPath() throws {
        #expect(throws: ConnectionValidationError.missingKeyPath) {
            try connection(auth: .key(path: "")).validate()
        }
        try connection(auth: .key(path: "/Users/me/.ssh/id_ed25519")).validate()
        try connection(auth: .agent).validate()
    }

    @Test func remotePathMustNotBeEmpty() {
        #expect(throws: ConnectionValidationError.invalidRemotePath) {
            try connection(remotePath: "").validate()
        }
    }

    @Test func ftpMustBeReadOnly() throws {
        #expect(throws: ConnectionValidationError.ftpRequiresReadOnly) {
            try connection(protocolKind: .ftp, readOnly: false).validate()
        }
        try connection(protocolKind: .ftp, readOnly: true).validate()
    }

    @Test func webDAVPathMustStartWithASlash() throws {
        #expect(throws: ConnectionValidationError.invalidWebDAVPath) {
            try connection(protocolKind: .webdav, remotePath: "dav").validate()
        }
        try connection(protocolKind: .webdav, remotePath: "/dav").validate()
    }

    @Test func displayDestinationUsesTheProtocolScheme() {
        #expect(connection(port: 443, protocolKind: .webdav, webdavSecure: true, remotePath: "/dav")
            .displayDestination == "https://example.com:443/dav")
        #expect(connection(port: 21, protocolKind: .ftp, remotePath: "/").displayDestination
            == "ftp://example.com:21/")
    }
}
