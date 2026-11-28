import Darwin
import Foundation

public struct MountEntry: Equatable, Sendable {
    public let mountedFrom: String
    public let mountPoint: String
    public let fileSystemType: String

    public init(mountedFrom: String, mountPoint: String, fileSystemType: String) {
        self.mountedFrom = mountedFrom
        self.mountPoint = mountPoint
        self.fileSystemType = fileSystemType
    }
}

/// Reads the kernel mount table via getmntinfo. We intentionally do not parse
/// the textual output of /sbin/mount: paths with spaces and escapes are easy to
/// get wrong.
public enum MountTable {
    public static func entries() -> [MountEntry] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let base = buffer else { return [] }

        var result: [MountEntry] = []
        result.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            var entry = base[index]
            let mountedFrom = string(from: &entry.f_mntfromname)
            let mountPoint = string(from: &entry.f_mntonname)
            let fsType = string(from: &entry.f_fstypename)
            result.append(
                MountEntry(
                    mountedFrom: mountedFrom,
                    mountPoint: mountPoint,
                    fileSystemType: fsType
                )
            )
        }
        return result
    }

    public static func entry(forMountPoint path: String) -> MountEntry? {
        let target = standardizedPath(path)
        return entries().first { standardizedPath($0.mountPoint) == target }
    }

    public static func isMounted(_ path: String) -> Bool {
        entry(forMountPoint: path) != nil
    }

    public static func mountedPaths(under prefix: String) -> [String] {
        let target = standardizedPath(prefix)
        let prefixWithSlash = target.hasSuffix("/") ? target : target + "/"
        return entries()
            .map(\.mountPoint)
            .filter { standardizedPath($0).hasPrefix(prefixWithSlash) }
    }

    /// Normalizes a path lexically. This deliberately does **not** use
    /// `URL.standardizedFileURL`: that resolves symlinks and therefore stats
    /// every component, which blocks forever on a dead FUSE mount. Mount-table
    /// queries must never touch the filesystem they are inspecting.
    public static func standardizedPath(_ path: String) -> String {
        guard !path.isEmpty else { return "/" }
        let isAbsolute = path.hasPrefix("/")
        var components: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".":
                continue
            case "..":
                if !components.isEmpty {
                    components.removeLast()
                }
            default:
                components.append(String(part))
            }
        }
        let joined = components.joined(separator: "/")
        return isAbsolute ? "/" + joined : joined
    }

    private static func string<T>(from field: inout T) -> String {
        let size = MemoryLayout<T>.size
        return withUnsafePointer(to: &field) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: size) { charPointer in
                let length = Int(strnlen(charPointer, size))
                let unsigned = UnsafeRawPointer(charPointer)
                    .assumingMemoryBound(to: UInt8.self)
                return String(
                    decoding: UnsafeBufferPointer(start: unsigned, count: length),
                    as: UTF8.self
                )
            }
        }
    }
}
