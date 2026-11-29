import Testing
@testable import RemoteDriveCore

@Suite("Connection names")
struct ConnectionNameTests {
    @Test func sanitizeReplacesPathAndOptionSeparators() {
        #expect(ConnectionName.sanitize("server/web:1") == "server-web-1")
        #expect(ConnectionName.sanitize("a,b\\c") == "a-b-c")
    }

    @Test func sanitizeDropsControlCharactersAndTrimsDots() {
        #expect(ConnectionName.sanitize(" dev\n\t ") == "dev")
        #expect(ConnectionName.sanitize("..name..") == "name")
    }

    @Test func emptyNameFallsBack() {
        #expect(ConnectionName.sanitize("") == "Connection")
        #expect(ConnectionName.sanitize("...") == "Connection")
    }

    /// Runtime paths (ControlPath, sockets, run state, logs) must not contain
    /// whitespace, so spaces inside a name become dashes.
    @Test func whitespaceBecomesDashes() {
        #expect(ConnectionName.sanitize("my server") == "my-server")
        #expect(ConnectionName.sanitize("  a   b  ") == "a-b")
        #expect(!ConnectionName.isSafe("my server"))
    }

    @Test func unicodeNamesAreKeptAndNormalized() {
        #expect(ConnectionName.sanitize("服务器") == "服务器")
        #expect(ConnectionName.sanitize("生产 环境-1") == "生产-环境-1")
        #expect(ConnectionName.sanitize("🚀 launch") == "🚀-launch")
        // NFD input is precomposed (NFC) so the same name always maps to one
        // mount point.
        #expect(ConnectionName.sanitize("cafe\u{301}") == "café")
    }

    @Test func longNamesAreTruncated() {
        let name = String(repeating: "a", count: ConnectionName.maxLength + 20)
        #expect(ConnectionName.sanitize(name).count == ConnectionName.maxLength)
    }

    @Test func uniqueAppendsIndexOnCollision() {
        #expect(ConnectionName.unique("dev", existing: []) == "dev")
        #expect(ConnectionName.unique("dev", existing: ["dev"]) == "dev (2)")
        // APFS is case-insensitive by default, so collisions compare lowercased.
        #expect(ConnectionName.unique("Dev", existing: ["dev"]) == "Dev (2)")
        #expect(ConnectionName.unique("dev", existing: ["dev", "dev (2)"]) == "dev (3)")
    }

    @Test func safeNamesRoundTrip() {
        #expect(ConnectionName.isSafe("server-a"))
        #expect(!ConnectionName.isSafe("server/a"))
        #expect(!ConnectionName.isSafe(""))
    }
}
