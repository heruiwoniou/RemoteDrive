import Foundation

/// Rotation for logs that are rewritten or appended to across launches.
///
/// `unmount.log` grows across launches, and an sshfs log is truncated every
/// time an attempt starts — which used to destroy the output of the attempt
/// that had just failed. Archiving before the truncation keeps a bug report
/// useful without letting a file grow forever.
public enum LogRotation {
    /// Rotates `url` to `<name>.1`, `<name>.2`, ..., keeping `keep` archives
    /// (the oldest is dropped) once the file exceeds `maxBytes`. Use `rotate`
    /// for an unconditional rotation.
    public static func rotateIfNeeded(
        _ url: URL,
        maxBytes: Int = 256 * 1024,
        keep: Int = 2,
        fileManager: FileManager = .default
    ) {
        guard maxBytes > 0,
              let size = size(of: url, fileManager: fileManager),
              size > maxBytes
        else { return }
        rotate(url, keep: keep, fileManager: fileManager)
    }

    /// Archives `url` whatever its size, because the caller is about to
    /// truncate it and the current contents are the only copy. A missing or
    /// empty file is left alone: an empty archive would look like evidence.
    public static func rotate(
        _ url: URL,
        keep: Int = 1,
        fileManager: FileManager = .default
    ) {
        guard let size = size(of: url, fileManager: fileManager), size > 0 else {
            return
        }

        guard keep > 0 else {
            try? fileManager.removeItem(at: url)
            return
        }

        let directory = url.deletingLastPathComponent()
        let base = url.lastPathComponent

        func archive(_ index: Int) -> URL {
            directory.appendingPathComponent("\(base).\(index)", isDirectory: false)
        }

        // Drop the oldest, then shift .1 -> .2, ..., base -> .1. Renaming a
        // missing archive is a no-op, so this also works on the first rotation.
        try? fileManager.removeItem(at: archive(keep))
        if keep > 1 {
            for index in stride(from: keep - 1, through: 1, by: -1) {
                try? fileManager.moveItem(
                    at: archive(index),
                    to: archive(index + 1)
                )
            }
        }
        try? fileManager.moveItem(at: url, to: archive(1))
    }

    private static func size(of url: URL, fileManager: FileManager) -> Int? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int
        else { return nil }
        return size
    }
}
