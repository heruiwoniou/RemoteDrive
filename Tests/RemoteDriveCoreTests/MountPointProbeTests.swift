import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Mount point probe")
struct MountPointProbeTests {
    private func path(_ name: String = UUID().uuidString) -> String {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rd-probe-\(name)")
            .path
    }

    @Test func missingDirectoryIsReady() {
        let mountPoint = path()
        #expect(MountPointProbe.inspect(mountPoint, timeout: 30) == .ready)
        #expect(!FileManager.default.fileExists(atPath: mountPoint))
    }

    @Test func emptyDirectoryIsRemovedAndReady() throws {
        let mountPoint = path()
        try FileManager.default.createDirectory(
            atPath: mountPoint,
            withIntermediateDirectories: true
        )
        #expect(MountPointProbe.inspect(mountPoint, timeout: 30) == .ready)
        // The caller recreates the directory right before mounting; removing
        // the old one is what clears a dead FUSE-T dentry.
        #expect(!FileManager.default.fileExists(atPath: mountPoint))
    }

    @Test func nonEmptyDirectoryIsReported() throws {
        let mountPoint = path()
        defer { try? FileManager.default.removeItem(atPath: mountPoint) }
        try FileManager.default.createDirectory(
            atPath: mountPoint,
            withIntermediateDirectories: true
        )
        try Data("x".utf8).write(to: URL(fileURLWithPath: mountPoint + "/keep"))

        #expect(MountPointProbe.inspect(mountPoint, timeout: 30) == .nonEmpty)
        #expect(FileManager.default.fileExists(atPath: mountPoint + "/keep"))
    }

    @Test func finderDroppingsDoNotMakeItNonEmpty() throws {
        let mountPoint = path()
        try FileManager.default.createDirectory(
            atPath: mountPoint + "/.fseventsd",
            withIntermediateDirectories: true
        )
        try Data().write(to: URL(fileURLWithPath: mountPoint + "/.DS_Store"))

        #expect(MountPointProbe.inspect(mountPoint, timeout: 30) == .ready)
        #expect(!FileManager.default.fileExists(atPath: mountPoint))
    }

    @Test func regularFileIsBlocked() throws {
        let file = path()
        defer { try? FileManager.default.removeItem(atPath: file) }
        try Data().write(to: URL(fileURLWithPath: file))

        #expect(MountPointProbe.inspect(file) == .blocked)
    }

    @Test func mountedPathIsBlockedWithoutTouchingIt() {
        // "/" is always mounted; the probe must refuse before rmdir.
        #expect(MountPointProbe.inspect("/") == .blocked)
    }
}
