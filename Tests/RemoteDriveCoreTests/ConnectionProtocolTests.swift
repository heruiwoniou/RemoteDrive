import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Connection protocol")
struct ConnectionProtocolTests {
    @Test func oldConnectionJSONWithoutProtocolDecodesAsSSH() throws {
        let json = """
        [{"id":"11111111-1111-1111-1111-111111111111","name":"dev",
          "host":"example.com","port":22,"username":"me",
          "remotePath":"/home/me","auth":{"kind":"agent"},
          "readOnly":false,"autoConnect":false,"reconnect":true,
          "serverAliveInterval":15,
          "createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"}]
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("conn-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(json.utf8).write(to: url)
        let store = ConnectionStore(fileURL: url)
        #expect(try store.load().first?.protocolKind == .ssh)
    }

    @Test func protocolSurvivesARoundTrip() throws {
        for kind in ConnectionProtocol.allCases {
            let original = Connection(name: "dev", host: "example.com",
                                      username: "me", remotePath: "/",
                                      auth: .agent, protocolKind: kind)
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(Connection.self, from: data)
            #expect(decoded.protocolKind == kind)
        }
    }
}
