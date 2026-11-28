import Testing
@testable import RemoteDriveCore

@Suite("Remote path expansion")
struct RemotePathTests {
    @Test func expandsTildeToHome() throws {
        #expect(try RemotePath.expand("~/", home: "/Users/me") == "/Users/me")
        #expect(try RemotePath.expand("~", home: "/Users/me") == "/Users/me")
        #expect(
            try RemotePath.expand("~/Downloads", home: "/Users/me")
                == "/Users/me/Downloads"
        )
        #expect(
            try RemotePath.expand("~/a/b/", home: "/Users/me")
                == "/Users/me/a/b"
        )
    }

    @Test func absolutePathsAreNormalizedButNotRewritten() throws {
        #expect(try RemotePath.expand("/srv/data", home: "/Users/me") == "/srv/data")
        #expect(try RemotePath.expand("/srv/data/", home: "/Users/me") == "/srv/data")
        #expect(try RemotePath.expand("/", home: "/Users/me") == "/")
    }

    @Test func trimsTrailingSlashFromHome() throws {
        #expect(
            try RemotePath.expand("~/x", home: "/Users/me/")
                == "/Users/me/x"
        )
    }

    @Test func rejectsTildeUser() {
        #expect(throws: RemotePathError.unsupportedTildeUser("~bob/data")) {
            try RemotePath.expand("~bob/data", home: "/Users/me")
        }
    }

    @Test func rejectsInvalidHome() {
        #expect(throws: RemotePathError.invalidHome("relative")) {
            try RemotePath.expand("~/x", home: "relative")
        }
    }

    @Test func detectsTildePaths() {
        #expect(RemotePath.requiresExpansion("~/"))
        #expect(RemotePath.requiresExpansion("~"))
        #expect(!RemotePath.requiresExpansion("/Users/me"))
    }
}
