import Foundation

public enum SparsebundleError: Error, Equatable, CustomStringConvertible {
    case createFailed(String)
    case attachFailed(String)
    case volumeNameConflict(String)
    case detachFailed(String)

    public var description: String {
        switch self {
        case .createFailed(let detail): return "创建 sparsebundle 失败: \(detail)"
        case .attachFailed(let detail): return "挂载 sparsebundle 失败: \(detail)"
        case .volumeNameConflict(let actual):
            return "卷名冲突：RemoteDrive 已被占用，sparsebundle 被挂载到 \(actual)。请先推出同名卷。"
        case .detachFailed(let detail): return "卸载 sparsebundle 失败: \(detail)"
        }
    }
}

/// Owns the APFS sparsebundle that appears in Finder as /Volumes/RemoteDrive.
public final class SparsebundleManager {
    public let imageURL: URL
    public let volumeURL: URL

    /// Serializes attach/detach between connections. Every engine mounts on
    /// its own background queue, so without this two connections that both
    /// find the volume detached run `hdiutil attach` at the same time; the
    /// loser then fails with "no mountable file systems" and stays unmounted.
    /// Recursive because `ensureAttached` calls `attach`.
    private static let volumeLock = NSRecursiveLock()

    public init(
        imageURL: URL = RemoteDrivePaths.sparsebundle,
        volumeURL: URL = RemoteDrivePaths.volumeRoot
    ) {
        self.imageURL = imageURL
        self.volumeURL = volumeURL
    }

    /// True only when the volume at `/Volumes/RemoteDrive` is backed by *this*
    /// sparsebundle. A plain mount-point check is not enough: another disk that
    /// happens to be named `RemoteDrive` would look attached, so the app would
    /// mount connections into a foreign volume and quit-time cleanup could
    /// detach the user's disk. The owning image is resolved through
    /// `hdiutil info`, which does not touch the mount.
    public func isAttached() -> Bool {
        guard MountTable.isMounted(volumeURL.path) else { return false }
        return attachedImage()?.mountPoint == MountTable.standardizedPath(volumeURL.path)
    }

    /// What `hdiutil info` reports for this image: the mount point (absent when
    /// the image is attached but not mounted) and its device nodes.
    struct ImageAttachment: Equatable {
        var mountPoint: String?
        var devices: [String]
    }

    private func attachedImage() -> ImageAttachment? {
        guard
            let result = try? ProcessRunner.run(
                executable: RemoteDrivePaths.hdiutil,
                arguments: ["info", "-plist"],
                timeout: 15
            ),
            result.succeeded,
            let data = result.stdout.data(using: .utf8)
        else { return nil }
        return Self.imageAttachment(imagePath: imageURL.path, plistData: data)
    }

    /// Parses `hdiutil info -plist` output for the image at `imagePath`. Kept
    /// static and pure so it can be unit-tested without `hdiutil` or a real
    /// mount.
    static func imageAttachment(imagePath: String, plistData: Data) -> ImageAttachment? {
        guard
            let plist = try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil
            ) as? [String: Any],
            let images = plist["images"] as? [[String: Any]]
        else { return nil }
        let target = MountTable.standardizedPath(imagePath)
        for image in images {
            guard
                let path = image["image-path"] as? String,
                MountTable.standardizedPath(path) == target,
                let entities = image["system-entities"] as? [[String: Any]]
            else { continue }
            var mountPoint: String?
            var devices: [String] = []
            for entity in entities {
                if let mount = entity["mount-point"] as? String, !mount.isEmpty {
                    mountPoint = MountTable.standardizedPath(mount)
                }
                if let device = entity["dev-entry"] as? String {
                    devices.append(device)
                }
            }
            return ImageAttachment(mountPoint: mountPoint, devices: devices)
        }
        return nil
    }

    static func imageMountPoint(imagePath: String, plistData: Data) -> String? {
        imageAttachment(imagePath: imagePath, plistData: plistData)?.mountPoint
    }

    /// Detaches an image that is attached without a mounted volume, e.g. after
    /// a crash between `hdiutil attach` and the volume mount. A second attach
    /// otherwise fails with "Resource busy" forever.
    private func detachStaleAttachment(_ attachment: ImageAttachment) {
        for device in attachment.devices where Self.isWholeDiskDevice(device) {
            _ = try? ProcessRunner.run(
                executable: RemoteDrivePaths.hdiutil,
                arguments: ["detach", device, "-force"],
                timeout: 30
            )
        }
    }

    /// Whole-disk nodes (`/dev/disk5`), not partitions (`/dev/disk5s1`);
    /// detaching the disk also detaches its partitions and APFS containers.
    static func isWholeDiskDevice(_ device: String) -> Bool {
        device.range(of: "^/dev/disk[0-9]+$", options: .regularExpression) != nil
    }

    public func createIfNeeded() throws {
        guard !FileManager.default.fileExists(atPath: imageURL.path) else {
            return
        }
        try FileManager.default.createDirectory(
            at: imageURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let result = try ProcessRunner.run(
            executable: RemoteDrivePaths.hdiutil,
            arguments: [
                "create",
                "-size", "1g",
                "-fs", "APFS",
                "-volname", "RemoteDrive",
                "-type", "SPARSEBUNDLE",
                imageURL.path,
                "-quiet"
            ],
            timeout: 60
        )
        guard result.succeeded else {
            throw SparsebundleError.createFailed(result.combinedOutput)
        }
    }

    public func attach() throws {
        Self.volumeLock.lock()
        defer { Self.volumeLock.unlock() }
        if isAttached() {
            return
        }
        try createIfNeeded()

        if let attachment = attachedImage() {
            if let mountPoint = attachment.mountPoint {
                // Mounted, but not where we expect: another disk owns the name.
                if mountPoint != MountTable.standardizedPath(volumeURL.path) {
                    throw SparsebundleError.volumeNameConflict(mountPoint)
                }
                return
            }
            // Attached without a mounted volume; clear it before re-attaching.
            detachStaleAttachment(attachment)
        }

        let result = try ProcessRunner.run(
            executable: RemoteDrivePaths.hdiutil,
            arguments: ["attach", imageURL.path, "-noautoopen"],
            timeout: 60
        )
        guard result.succeeded else {
            throw SparsebundleError.attachFailed(result.combinedOutput)
        }

        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if isAttached() {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        if let conflict = conflictingMountPoint() {
            _ = try? ProcessRunner.run(
                executable: RemoteDrivePaths.hdiutil,
                arguments: ["detach", conflict],
                timeout: 30
            )
            throw SparsebundleError.volumeNameConflict(conflict)
        }

        // Fall back to the mount point printed by hdiutil if getmntinfo has not
        // caught up yet.
        if let printed = mountPointPrintedByHdiutil(result.stdout) {
            if MountTable.standardizedPath(printed) == MountTable.standardizedPath(volumeURL.path) {
                return
            }
            _ = try? ProcessRunner.run(
                executable: RemoteDrivePaths.hdiutil,
                arguments: ["detach", printed],
                timeout: 30
            )
            throw SparsebundleError.volumeNameConflict(printed)
        }

        throw SparsebundleError.attachFailed(result.combinedOutput)
    }

    public func ensureAttached() throws {
        Self.volumeLock.lock()
        defer { Self.volumeLock.unlock() }
        try createIfNeeded()
        if !isAttached() {
            try attach()
        }
    }

    public func detach(force: Bool = false) throws {
        Self.volumeLock.lock()
        defer { Self.volumeLock.unlock() }
        guard isAttached() else {
            // A half-attached image (no mount point) still holds the disks;
            // clear it so the next launch can attach normally.
            if let attachment = attachedImage(), attachment.mountPoint == nil {
                detachStaleAttachment(attachment)
            }
            return
        }
        var arguments = ["detach", volumeURL.path]
        if force {
            arguments.insert("-force", at: 1)
        }
        let result = try ProcessRunner.run(
            executable: RemoteDrivePaths.hdiutil,
            arguments: arguments,
            timeout: 60
        )
        guard result.succeeded else {
            throw SparsebundleError.detachFailed(result.combinedOutput)
        }
    }

    private func conflictingMountPoint() -> String? {
        let base = MountTable.standardizedPath(volumeURL.path)
        return MountTable.entries()
            .map(\.mountPoint)
            .first { path in
                let standardized = MountTable.standardizedPath(path)
                return standardized != base
                    && standardized.hasPrefix(base + " ")
                    && (path as NSString).lastPathComponent.hasPrefix("RemoteDrive")
            }
    }

    private func mountPointPrintedByHdiutil(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            guard let range = line.range(of: "/Volumes/") else { continue }
            return String(line[range.lowerBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}
