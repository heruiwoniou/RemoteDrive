import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("~/.ssh/config hosts")
struct SSHConfigTests {
    // MARK: - ssh -G parsing

    @Test func parsesResolvedHost() throws {
        let output = """
        host dev
        hostname dev.example.com
        user alice
        port 2222
        identityfile ~/.ssh/id_ed25519
        proxyjump none
        proxycommand none
        """
        let host = try #require(SSHConfig.parseGOutput(output, alias: "dev"))
        #expect(host.alias == "dev")
        #expect(host.hostname == "dev.example.com")
        #expect(host.user == "alice")
        #expect(host.port == 2222)
        #expect(host.identityFiles == ["~/.ssh/id_ed25519"])
        #expect(host.proxyJump == nil)
        #expect(host.proxyCommand == nil)
        #expect(!host.usesProxy)
        #expect(host.destination == "alice@dev.example.com:2222")
    }

    @Test func parsesProxyJumpAndMultipleKeys() throws {
        let output = """
        host jumpbox
        hostname 10.0.0.9
        user root
        port 22
        identityfile ~/.ssh/id_ed25519
        identityfile ~/.ssh/id_rsa
        proxyjump bastion
        """
        let host = try #require(SSHConfig.parseGOutput(output, alias: "jumpbox"))
        #expect(host.proxyJump == "bastion")
        #expect(host.usesProxy)
        #expect(host.identityFiles.count == 2)
        #expect(host.destination == "root@10.0.0.9")
        #expect(host.description.contains("ProxyJump bastion"))
    }

    @Test func parsesProxyCommand() throws {
        let output = """
        host internal
        hostname internal.example.com
        user bob
        port 22
        proxycommand ssh -W %h:%p bastion
        """
        let host = try #require(SSHConfig.parseGOutput(output, alias: "internal"))
        #expect(host.proxyCommand == "ssh -W %h:%p bastion")
        #expect(host.usesProxy)
    }

    @Test func rejectsNonGOutput() {
        #expect(SSHConfig.parseGOutput("hello\nworld\n", alias: "dev") == nil)
    }

    @Test func fallsBackToCurrentUserWhenUserMissing() throws {
        let host = try #require(
            SSHConfig.parseGOutput("hostname h\nport 22\n", alias: "h")
        )
        #expect(host.user == NSUserName())
    }

    // MARK: - Alias rules

    @Test func aliasRules() {
        #expect(SSHConfig.isValidAlias("dev"))
        #expect(SSHConfig.isValidAlias("dev-box.eu_1"))
        #expect(!SSHConfig.isValidAlias(""))
        #expect(!SSHConfig.isValidAlias(" dev"))
        #expect(!SSHConfig.isValidAlias("dev box"))
        #expect(!SSHConfig.isValidAlias("me@dev"))
        #expect(!SSHConfig.isValidAlias("dev:22"))
        #expect(!SSHConfig.isValidAlias("-oProxyCommand=x"))
        #expect(!SSHConfig.isValidAlias("dir/dev"))
    }

    // MARK: - Listing

    @Test func listsConcreteHostsAndSkipsPatterns() {
        let contents = """
        # comment
        Host dev
          HostName dev.example.com
        Host web db
        Host *.internal
        Host !secret dev
        Host ?
        Match host foo
        """
        #expect(SSHConfig.aliases(in: contents) == ["dev", "web", "db"])
    }

    @Test func deduplicatesAliases() {
        let contents = """
        Host dev
          User alice
        Host dev
          User bob
        """
        #expect(SSHConfig.aliases(in: contents) == ["dev"])
    }

    @Test func followsIncludeGlobs() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("rd-sshconfig-\(UUID().uuidString)", isDirectory: true)
        let dropIn = root.appendingPathComponent("config.d", isDirectory: true)
        try fm.createDirectory(at: dropIn, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let main = root.appendingPathComponent("config")
        try """
        Host main-host
          HostName main.example.com
        Include config.d/*
        """.write(to: main, atomically: true, encoding: .utf8)

        try """
        Host from-include
          HostName include.example.com
        """.write(
            to: dropIn.appendingPathComponent("10-extra"),
            atomically: true,
            encoding: .utf8
        )

        let aliases = SSHConfig.aliases(configURL: main)
        #expect(aliases.contains("main-host"))
        #expect(aliases.contains("from-include"))
    }

    // MARK: - Connection integration

    @Test func connectionUsesAliasAsDestination() {
        let connection = Connection(
            name: "dev",
            host: "dev.example.com",
            sshConfigAlias: "dev",
            username: "alice",
            remotePath: "/srv",
            auth: .sshConfig
        )
        #expect(connection.destination == "dev")
        #expect(connection.configAlias == "dev")
    }

    @Test func aliasConnectionSkipsHostAndUserValidation() throws {
        let connection = Connection(
            name: "dev",
            host: "",
            sshConfigAlias: "dev",
            port: 0,
            username: "",
            remotePath: "/srv",
            auth: .sshConfig
        )
        try connection.validate()
    }

    @Test func rejectsInvalidAlias() {
        let connection = Connection(
            name: "dev",
            host: "dev.example.com",
            sshConfigAlias: "me@dev",
            username: "alice",
            remotePath: "/srv",
            auth: .sshConfig
        )
        #expect(throws: ConnectionValidationError.invalidSSHConfigAlias("me@dev")) {
            try connection.validate()
        }
    }

    @Test func decodesConnectionsSavedBeforeAliasSupport() throws {
        let json = """
        {
          "id": "8B1E5D64-2F71-4C0A-B0F4-2B5A2E1F0C11",
          "name": "dev",
          "host": "dev.example.com",
          "port": 22,
          "username": "alice",
          "remotePath": "/srv",
          "auth": {"kind": "agent"},
          "readOnly": false,
          "autoConnect": false,
          "reconnect": true,
          "serverAliveInterval": 15,
          "createdAt": 774000000,
          "updatedAt": 774000000
        }
        """
        let connection = try JSONDecoder().decode(
            Connection.self,
            from: Data(json.utf8)
        )
        #expect(connection.sshConfigAlias == nil)
        #expect(connection.destination == "alice@dev.example.com")
    }

    @Test func roundTripsAliasConnections() throws {
        let connection = Connection(
            name: "dev",
            host: "dev.example.com",
            sshConfigAlias: "dev",
            username: "alice",
            remotePath: "/srv",
            auth: .sshConfig
        )
        let data = try JSONEncoder().encode(connection)
        let decoded = try JSONDecoder().decode(Connection.self, from: data)
        #expect(decoded == connection)
        #expect(decoded.auth.kind == .sshConfig)
    }
}
