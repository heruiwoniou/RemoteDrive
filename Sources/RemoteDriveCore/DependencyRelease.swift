import Foundation

/// One of the two runtime prerequisites RemoteDrive installs for the user.
///
/// The names here are the upstream ones: the package managers install to
/// `/Library/Application Support/fuse-t` and `/usr/local/bin/sshfs`, and a
/// change to either repository layout is a change to this file.
public enum DependencyPackage: String, CaseIterable, Sendable {
    case fuseT
    case sshfs

    /// GitHub `owner/name`.
    public var repository: String {
        switch self {
        case .fuseT: return "macos-fuse-t/fuse-t"
        case .sshfs: return "macos-fuse-t/sshfs"
        }
    }

    /// Prefix every downloadable installer asset starts with.
    public var assetPrefix: String {
        switch self {
        case .fuseT: return "fuse-t-macos-installer-"
        case .sshfs: return "sshfs-macos-installer-"
        }
    }

    /// The oldest version RemoteDrive is willing to run against.
    public var minimumVersion: String {
        switch self {
        case .fuseT: return DependencyInstallation.minimumFuseTVersion
        case .sshfs: return "1.0.2"
        }
    }

    public var displayName: String {
        switch self {
        case .fuseT: return "FUSE-T"
        case .sshfs: return "sshfs"
        }
    }

    /// Prefix of the downloaded file kept in the dependency cache.
    public var cacheFilePrefix: String {
        switch self {
        case .fuseT: return "fuse-t-installer-"
        case .sshfs: return "sshfs-installer-"
        }
    }
}

/// The latest official installer published for a package.
public struct DependencyRelease: Equatable, Sendable {
    public let package: DependencyPackage
    public let version: AppVersion
    public let assetName: String
    public let downloadURL: URL
    public let byteCount: Int64
    /// Lowercase hex SHA-256 when GitHub publishes one; sshfs has no digest.
    public let sha256Digest: String?

    public init(
        package: DependencyPackage,
        version: AppVersion,
        assetName: String,
        downloadURL: URL,
        byteCount: Int64,
        sha256Digest: String?
    ) {
        self.package = package
        self.version = version
        self.assetName = assetName
        self.downloadURL = downloadURL
        self.byteCount = byteCount
        self.sha256Digest = sha256Digest
    }
}

public enum DependencyReleaseError: Error, Equatable, CustomStringConvertible {
    case requestFailed(String)
    case httpStatus(Int)
    case malformedResponse
    case missingAsset
    case untrustedDownloadURL
    case invalidDigest
    case assetTooLarge(Int64)
    case invalidTag(String)

    public var description: String {
        switch self {
        case let .requestFailed(detail):
            return localized("网络请求失败：%@", detail)
        case let .httpStatus(code):
            return localized("GitHub 返回 HTTP %lld", code)
        case .malformedResponse:
            return localized("发布信息格式无法识别")
        case .missingAsset:
            return localized("发布中没有找到安装包")
        case .untrustedDownloadURL:
            return localized("安装包下载地址不在可信域名内")
        case .invalidDigest:
            return localized("安装包校验值格式无法识别")
        case let .assetTooLarge(bytes):
            return localized("安装包大小异常（%lld 字节）", bytes)
        case let .invalidTag(tag):
            return localized("无法识别的发布版本：%@", tag)
        }
    }
}

/// Reads the latest official installer from the upstream GitHub releases.
///
/// Only metadata is fetched here; the download happens in `PackageDownload`.
/// The fetcher is injectable so tests run without network access.
public struct DependencyReleaseService {
    public typealias Fetcher = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    /// Where a release asset may legitimately be served from. GitHub redirects
    /// `browser_download_url` to one of these hosts.
    public static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "release-assets.githubusercontent.com",
        "objects.githubusercontent.com"
    ]

    /// Nothing upstream publishes is anywhere near this; the cap only keeps a
    /// bad response from filling the disk.
    public static let maximumBytes: Int64 = 80 * 1024 * 1024

    public static let maxAttempts = 3

    private let fetch: Fetcher
    private let retryDelay: Duration

    public init(
        fetch: @escaping Fetcher = DependencyReleaseService.urlSessionFetch,
        retryDelay: Duration = .milliseconds(400)
    ) {
        self.fetch = fetch
        self.retryDelay = retryDelay
    }

    public func latest(for package: DependencyPackage) async throws -> DependencyRelease {
        let url = URL(
            string: "https://api.github.com/repos/\(package.repository)/releases/latest"
        )!
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(
            "RemoteDrive/\(AppVersionInfo.releaseVersion())",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response) = try await fetchWithRetry(request)
        guard response.statusCode == 200 else {
            throw DependencyReleaseError.httpStatus(response.statusCode)
        }
        return try Self.parse(data, for: package)
    }

    // MARK: - Parsing

    public static func parse(
        _ data: Data,
        for package: DependencyPackage
    ) throws -> DependencyRelease {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any]
        else {
            throw DependencyReleaseError.malformedResponse
        }
        guard let tag = root["tag_name"] as? String else {
            throw DependencyReleaseError.malformedResponse
        }
        guard let version = AppVersion(tag) else {
            throw DependencyReleaseError.invalidTag(tag)
        }
        guard let assets = root["assets"] as? [[String: Any]] else {
            throw DependencyReleaseError.malformedResponse
        }

        let matches = assets.filter { asset in
            guard let name = asset["name"] as? String else { return false }
            let lowercased = name.lowercased()
            return lowercased.hasPrefix(package.assetPrefix)
                && lowercased.hasSuffix(".pkg")
        }
        guard !matches.isEmpty else {
            throw DependencyReleaseError.missingAsset
        }
        guard matches.count == 1 else {
            throw DependencyReleaseError.malformedResponse
        }
        let asset = matches[0]

        guard let name = asset["name"] as? String,
              let address = asset["browser_download_url"] as? String,
              let downloadURL = URL(string: address)
        else {
            throw DependencyReleaseError.malformedResponse
        }
        guard downloadURL.scheme == "https",
              let host = downloadURL.host?.lowercased(),
              allowedDownloadHosts.contains(host)
        else {
            throw DependencyReleaseError.untrustedDownloadURL
        }

        guard let size = asset["size"] as? NSNumber else {
            throw DependencyReleaseError.malformedResponse
        }
        let byteCount = size.int64Value
        guard byteCount > 0, byteCount <= maximumBytes else {
            throw DependencyReleaseError.assetTooLarge(byteCount)
        }

        return DependencyRelease(
            package: package,
            version: version,
            assetName: name,
            downloadURL: downloadURL,
            byteCount: byteCount,
            sha256Digest: try digest(in: asset)
        )
    }

    /// GitHub's asset `digest` is `sha256:<64 hex>`; null means it was not
    /// computed, which upstream allows. Anything else is a response we cannot
    /// verify and therefore refuse.
    private static func digest(in asset: [String: Any]) throws -> String? {
        guard let value = asset["digest"], !(value is NSNull) else { return nil }
        guard let text = value as? String else {
            throw DependencyReleaseError.invalidDigest
        }
        let lowercased = text.lowercased()
        let prefix = "sha256:"
        guard lowercased.hasPrefix(prefix) else {
            throw DependencyReleaseError.invalidDigest
        }
        let hex = String(lowercased.dropFirst(prefix.count))
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else {
            throw DependencyReleaseError.invalidDigest
        }
        return hex
    }

    // MARK: - Transport

    /// Same shape as `UpdateChecker`: an idempotent metadata request is retried
    /// on transient transport failures, never on an HTTP status. Cancellation
    /// is not a failure: it leaves `latest` as a `CancellationError` so the
    /// caller can return to idle instead of showing an error.
    private func fetchWithRetry(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            do {
                return try await fetch(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError where Self.isTransient(error) {
                guard attempt < Self.maxAttempts else {
                    throw DependencyReleaseError.requestFailed(error.localizedDescription)
                }
                try await Task.sleep(for: retryDelay * attempt)
            } catch {
                throw DependencyReleaseError.requestFailed(
                    (error as? URLError)?.localizedDescription ?? error.localizedDescription
                )
            }
        }
    }

    private static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .secureConnectionFailed, .networkConnectionLost, .timedOut,
             .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    /// Ephemeral session: no cookies, no cache, nothing persisted.
    public static let urlSessionFetch: Fetcher = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DependencyReleaseError.requestFailed("no HTTP response")
        }
        return (data, http)
    }
}
