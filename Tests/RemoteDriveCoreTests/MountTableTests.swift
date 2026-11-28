import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Mount table path normalization")
struct MountTableTests {
    @Test func normalizesLexically() {
        #expect(MountTable.standardizedPath("/Volumes/RemoteDrive/") == "/Volumes/RemoteDrive")
        #expect(MountTable.standardizedPath("/Volumes//RemoteDrive/./dev") == "/Volumes/RemoteDrive/dev")
        #expect(MountTable.standardizedPath("/Volumes/RemoteDrive/dev/../other") == "/Volumes/RemoteDrive/other")
        #expect(MountTable.standardizedPath("") == "/")
    }

    @Test func keepsRelativePathsRelative() {
        #expect(MountTable.standardizedPath("a/./b") == "a/b")
    }

    /// The important property: normalization must never touch the filesystem.
    /// A dead FUSE mount blocks `stat` forever, so this function must stay
    /// purely lexical.
    @Test func doesNotResolveSymlinks() {
        let linkPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotedrive-test-\(UUID().uuidString)")
            .path
        #expect(MountTable.standardizedPath(linkPath) == linkPath)
    }
}
