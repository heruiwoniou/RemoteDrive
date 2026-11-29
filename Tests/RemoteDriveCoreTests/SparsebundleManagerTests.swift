import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Sparsebundle ownership")
struct SparsebundleManagerTests {
    private func plistData(_ images: [[String: Any]]) -> Data {
        let plist: [String: Any] = ["images": images]
        return try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    private func image(path: String, mountPoint: String?) -> [String: Any] {
        var entity: [String: Any] = ["dev-entry": "/dev/disk9s1"]
        if let mountPoint {
            entity["mount-point"] = mountPoint
        }
        return ["image-path": path, "system-entities": [entity]]
    }

    @Test("The image's own mount point is reported")
    func ownMountPoint() {
        let data = plistData([image(path: "/Users/me/RemoteDrive.sparsebundle", mountPoint: "/Volumes/RemoteDrive")])
        #expect(
            SparsebundleManager.imageMountPoint(
                imagePath: "/Users/me/RemoteDrive.sparsebundle",
                plistData: data
            ) == "/Volumes/RemoteDrive"
        )
    }

    @Test("A foreign disk at the volume path does not count as attached")
    func foreignVolumeOnly() {
        let data = plistData([
            image(path: "/tmp/other.dmg", mountPoint: "/Volumes/RemoteDrive"),
            image(path: "/Users/me/RemoteDrive.sparsebundle", mountPoint: nil)
        ])
        // The image is attached but not mounted, so there is no mount point.
        #expect(
            SparsebundleManager.imageMountPoint(
                imagePath: "/Users/me/RemoteDrive.sparsebundle",
                plistData: data
            ) == nil
        )
    }

    @Test("A name conflict reports the suffixed mount point")
    func nameConflictMountPoint() {
        let data = plistData([
            image(path: "/tmp/other.dmg", mountPoint: "/Volumes/RemoteDrive"),
            image(path: "/Users/me/RemoteDrive.sparsebundle", mountPoint: "/Volumes/RemoteDrive 1")
        ])
        #expect(
            SparsebundleManager.imageMountPoint(
                imagePath: "/Users/me/RemoteDrive.sparsebundle",
                plistData: data
            ) == "/Volumes/RemoteDrive 1"
        )
    }

    @Test("An attached image without a mount point is reported as stale")
    func staleAttachment() {
        let data = plistData([image(path: "/Users/me/RemoteDrive.sparsebundle", mountPoint: nil)])
        let attachment = SparsebundleManager.imageAttachment(
            imagePath: "/Users/me/RemoteDrive.sparsebundle",
            plistData: data
        )
        #expect(attachment?.mountPoint == nil)
        #expect(attachment?.devices == ["/dev/disk9s1"])
    }

    @Test("Only whole-disk nodes are detached")
    func wholeDiskDevices() {
        #expect(SparsebundleManager.isWholeDiskDevice("/dev/disk5"))
        #expect(SparsebundleManager.isWholeDiskDevice("/dev/disk12"))
        #expect(!SparsebundleManager.isWholeDiskDevice("/dev/disk5s1"))
        #expect(!SparsebundleManager.isWholeDiskDevice("/dev/disk5s1s1"))
        #expect(!SparsebundleManager.isWholeDiskDevice("disk5"))
    }

    @Test("Unknown or unreadable images have no mount point")
    func missingImage() {
        let data = plistData([image(path: "/tmp/other.dmg", mountPoint: "/Volumes/Other")])
        #expect(
            SparsebundleManager.imageMountPoint(
                imagePath: "/Users/me/RemoteDrive.sparsebundle",
                plistData: data
            ) == nil
        )
        #expect(SparsebundleManager.imageMountPoint(imagePath: "/x", plistData: Data("not a plist".utf8)) == nil)
    }
}
