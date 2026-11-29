import Foundation

/// Size-based rotation for append-only log files.
///
/// `unmount.log` is the only log that survives across launches: sshfs and
/// master logs are truncated when a session starts. Keeping a couple of
/// archives makes a bug report useful without letting the file grow forever.
public enum LogRotation {
    /// Rotates `url` to `<name>.1`, `<name>.2`, ... when it exceeds `maxBytes`,
    /// keeping `keep` archives (oldest first is dropped).
    public static func rotateIfNeeded(
        _ url: URL,
        maxBytes: Int = 256 * 1024,
        keep: Int = 2,
        fileManager: FileManager = .default
    ) {
        guard maxBytes > 0,
              let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int,
              size > maxBytes
        else { return }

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
}
