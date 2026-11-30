import CryptoKit
import Foundation

/// Streams an installer to disk. Injecting this protocol lets the installer
/// tests run without network access.
public protocol PackageDownloading: Sendable {
    func download(
        from url: URL,
        to destination: URL,
        expectedSize: Int64,
        progress: @Sendable (Double) -> Void
    ) async throws
}

public enum PackageDownloadError: Error, Equatable, CustomStringConvertible {
    case httpStatus(Int)
    case tooLarge(Int64)
    case writeFailed(String)

    public var description: String {
        switch self {
        case let .httpStatus(code):
            return localized("下载安装包时服务器返回 HTTP %lld", code)
        case let .tooLarge(bytes):
            return localized("安装包大小超出上限（%lld 字节）", bytes)
        case let .writeFailed(path):
            return localized("无法写入安装包：%@", path)
        }
    }
}

/// Writes the response body to `destination`, reporting progress per 64 KB.
///
/// The session is injectable so a caller can pass an ephemeral one, and a
/// failed or cancelled download never leaves a partial file behind.
public struct URLSessionPackageDownloader: PackageDownloading {
    private static let chunkSize = 64 * 1024

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func download(
        from url: URL,
        to destination: URL,
        expectedSize: Int64,
        progress: @Sendable (Double) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60

        let fileManager = FileManager.default
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw PackageDownloadError.httpStatus(0)
            }
            guard http.statusCode == 200 else {
                throw PackageDownloadError.httpStatus(http.statusCode)
            }
            if let header = http.value(forHTTPHeaderField: "Content-Length"),
               let length = Int64(header),
               length > PackageVerification.maximumBytes {
                throw PackageDownloadError.tooLarge(length)
            }

            guard fileManager.createFile(atPath: destination.path, contents: nil) else {
                throw PackageDownloadError.writeFailed(destination.path)
            }
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }

            var buffer = Data()
            buffer.reserveCapacity(Self.chunkSize)
            var written: Int64 = 0

            func flush() throws {
                guard !buffer.isEmpty else { return }
                try handle.write(contentsOf: buffer)
                written += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                guard written <= PackageVerification.maximumBytes else {
                    throw PackageDownloadError.tooLarge(written)
                }
                let ratio = expectedSize > 0
                    ? Double(written) / Double(expectedSize)
                    : 0
                progress(min(1, max(0, ratio)))
            }

            for try await byte in bytes {
                if Task.isCancelled { throw CancellationError() }
                buffer.append(byte)
                if buffer.count >= Self.chunkSize {
                    try flush()
                }
            }
            try flush()
            progress(1)
        } catch {
            try? fileManager.removeItem(at: destination)
            throw error
        }
    }
}

public enum PackageVerificationError: Error, Equatable, CustomStringConvertible {
    case sizeMismatch(expected: Int64, actual: Int64)
    case fileTooLarge(Int64)
    case digestMismatch(expected: String, actual: String)
    case unreadableFile(String)

    public var description: String {
        switch self {
        case let .sizeMismatch(expected, actual):
            return localized("安装包大小不符（应为 %lld 字节，实际 %lld 字节）", expected, actual)
        case let .fileTooLarge(bytes):
            return localized("安装包大小超出上限（%lld 字节）", bytes)
        case .digestMismatch:
            return localized("安装包校验值不符，下载可能已损坏")
        case let .unreadableFile(path):
            return localized("无法读取安装包：%@", path)
        }
    }
}

/// Size and digest checks on a downloaded installer.
public enum PackageVerification {
    public static let maximumBytes: Int64 = 80 * 1024 * 1024

    private static let chunkSize = 64 * 1024

    /// Lowercase hex SHA-256 of the file's contents, streamed in 64 KB chunks.
    public static func sha256(ofFileAt url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw PackageVerificationError.unreadableFile(url.path)
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        do {
            while true {
                let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
        } catch {
            throw PackageVerificationError.unreadableFile(url.path)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Checks the on-disk size against the release metadata and the cap, then
    /// the digest when the release publishes one.
    public static func verify(fileAt url: URL, expectedSize: Int64, digest: String?) throws {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value
        else {
            throw PackageVerificationError.unreadableFile(url.path)
        }
        guard size <= maximumBytes else {
            throw PackageVerificationError.fileTooLarge(size)
        }
        guard size == expectedSize else {
            throw PackageVerificationError.sizeMismatch(expected: expectedSize, actual: size)
        }
        guard let digest else { return }
        let expected = digest.lowercased()
        let actual = try sha256(ofFileAt: url)
        guard actual == expected else {
            throw PackageVerificationError.digestMismatch(expected: expected, actual: actual)
        }
    }
}
