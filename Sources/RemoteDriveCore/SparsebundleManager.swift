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

    public func isAttached() -> Bool {
        MountTable.isMounted(volumeURL.path)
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
        guard isAttached() else { return }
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
