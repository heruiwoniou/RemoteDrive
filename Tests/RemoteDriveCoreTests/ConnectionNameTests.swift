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
