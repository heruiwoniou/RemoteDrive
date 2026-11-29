import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("FUSE-T helper identification")
struct CleanupServiceTests {
    private let helper = "/usr/local/bin/go-nfsv4"

    @Test func matchesReadWriteHelper() {
        let command = "\(helper) --volname loopback --dontbrowse=true /Volumes/RemoteDrive/loopback"
        #expect(CleanupService.isHelperCommand(command, volname: "loopback"))
    }

    /// Read-only mounts insert `-r` between `--volname` and `--dontbrowse`;
    /// an earlier fixed-substring match missed them, so their helper outlived
    /// sshfs and left an un-unmountable mount (EPERM) behind.
    @Test func matchesReadOnlyHelper() {
        let command = "\(helper) --volname home.host -r --dontbrowse=true /Volumes/RemoteDrive/home.host"
        #expect(CleanupService.isHelperCommand(command, volname: "home.host"))
    }

    @Test func doesNotMatchOtherVolume() {
        let command = "\(helper) --volname home.host --dontbrowse=true /Volumes/RemoteDrive/home.host"
        #expect(!CleanupService.isHelperCommand(command, volname: "home"))
        #expect(!CleanupService.isHelperCommand(command, volname: "other"))
    }

    @Test func doesNotMatchOtherProcesses() {
        let sshfs = "/usr/local/bin/sshfs -o volname=home.host --dontbrowse=true"
        #expect(!CleanupService.isHelperCommand(sshfs, volname: "home.host"))
    }
}

@Suite("Mount point directory cleanup")
struct MountPointCleanupTests {
    private func makeDirectory() throws -> String {
        let path = NSTemporaryDirectory()
            + "remotedrive-mountpoint-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: true
        )
        return path
    }

    @Test func removesEmptyMountPoint() throws {
        let path = try makeDirectory()
        CleanupService.removeMountPointIfEmpty(path, timeout: 30)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// A leftover `.DS_Store` must not cost the helper a blocked `readdir`;
    /// `rmdir` reports ENOTEMPTY and the directory stays for the next mount.
    @Test func keepsNonEmptyMountPoint() throws {
        let path = try makeDirectory()
        defer { try? FileManager.default.removeItem(atPath: path) }
        FileManager.default.createFile(
            atPath: (path as NSString).appendingPathComponent(".DS_Store"),
            contents: Data()
        )

        CleanupService.removeMountPointIfEmpty(path, timeout: 30)
        #expect(
            FileManager.default.fileExists(
                atPath: (path as NSString).appendingPathComponent(".DS_Store")
            )
        )
    }
}
