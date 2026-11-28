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
        remotePath: String = "/home/me",
        auth: ConnectionAuth = .agent
    ) -> Connection {
        Connection(
            name: name,
            host: host,
            port: port,
            username: username,
            remotePath: remotePath,
            auth: auth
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
}
