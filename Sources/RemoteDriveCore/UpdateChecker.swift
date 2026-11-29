import Foundation

/// One published GitHub release that can be offered as an update.
public struct UpdateRelease: Equatable, Sendable {
    public let tag: String
    public let version: AppVersion
    public let name: String?
    public let pageURL: URL
    public let isPrerelease: Bool

    public init(
        tag: String,
        version: AppVersion,
        name: String?,
        pageURL: URL,
        isPrerelease: Bool
    ) {
        self.tag = tag
        self.version = version
        self.name = name
        self.pageURL = pageURL
        self.isPrerelease = isPrerelease
    }
}

public struct UpdateCheckResult: Equatable, Sendable {
    public let current: AppVersion
    public let latest: UpdateRelease

    public init(current: AppVersion, latest: UpdateRelease) {
        self.current = current
        self.latest = latest
    }

    public var isUpdateAvailable: Bool { latest.version > current }
}

public enum UpdateCheckError: Error, Equatable, CustomStringConvertible {
    case invalidCurrentVersion(String)
    case requestFailed(String)
    case httpStatus(Int)
    case malformedResponse

    public var description: String {
        switch self {
        case let .invalidCurrentVersion(value):
            return localized("无法识别的当前版本：%@", value)
        case let .requestFailed(detail):
            return localized("网络请求失败：%@", detail)
        case let .httpStatus(code):
            return localized("GitHub 返回 HTTP %lld", code)
        case .malformedResponse:
            return localized("更新信息格式无法识别")
        }
    }
}

/// Checks the project's GitHub releases for a version newer than the running
/// app. The checker never downloads or installs anything: the user is sent to
/// the release page in a browser.
///
/// The fetcher is injectable so tests run without network access.
public struct UpdateChecker {
    public typealias Fetcher = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public static let repository = "heruiwoniou/RemoteDrive"
    public static let endpoint = URL(
        string: "https://api.github.com/repos/\(repository)/releases?per_page=30"
    )!

    private let endpoint: URL
    private let retryDelay: Duration
    private let fetch: Fetcher

    /// A one-off transport failure (for example a TLS handshake error while the
    /// machine is busy or the network path is reconfiguring) is worth retrying;
    /// the GitHub request is idempotent. HTTP errors such as a rate limit are
    /// not retried.
    public static let maxAttempts = 3

    public init(
        endpoint: URL = UpdateChecker.endpoint,
        retryDelay: Duration = .milliseconds(400),
        fetch: @escaping Fetcher = UpdateChecker.urlSessionFetch
    ) {
        self.endpoint = endpoint
        self.retryDelay = retryDelay
        self.fetch = fetch
    }

    public func check(currentVersion: String) async throws -> UpdateCheckResult {
        guard let current = AppVersion(currentVersion) else {
            throw UpdateCheckError.invalidCurrentVersion(currentVersion)
        }
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 15
        request.setValue("RemoteDrive/\(current.raw)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        let (data, response) = try await fetchWithRetry(request)
        guard response.statusCode == 200 else {
            throw UpdateCheckError.httpStatus(response.statusCode)
        }
        return try Self.result(from: data, current: current)
    }

    private func fetchWithRetry(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await fetch(request)
            } catch let error as URLError where Self.isTransient(error) {
                guard attempt < Self.maxAttempts else {
                    throw UpdateCheckError.requestFailed(error.localizedDescription)
                }
                try? await Task.sleep(for: retryDelay * attempt)
            } catch {
                throw UpdateCheckError.requestFailed(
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

    /// Picks the newest published release, prereleases included: every release
    /// in this project is a prerelease, and GitHub's `/releases/latest`
    /// endpoint would return nothing for them.
    public static func result(from data: Data, current: AppVersion) throws -> UpdateCheckResult {
        let releases = try releases(from: data)
        guard let latest = releases.max(by: { $0.version < $1.version }) else {
            throw UpdateCheckError.malformedResponse
        }
        return UpdateCheckResult(current: current, latest: latest)
    }

    public static func releases(from data: Data) throws -> [UpdateRelease] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw UpdateCheckError.malformedResponse
        }
        guard let objects = object as? [[String: Any]] else {
            throw UpdateCheckError.malformedResponse
        }
        var releases: [UpdateRelease] = []
        for object in objects {
            // Drafts are not public; a malformed entry must not hide the rest.
            guard object["draft"] as? Bool != true,
                  let tag = object["tag_name"] as? String,
                  let version = AppVersion(tag),
                  let page = object["html_url"] as? String,
                  let pageURL = URL(string: page),
                  pageURL.scheme == "https",
                  pageURL.host == "github.com"
            else { continue }
            releases.append(
                UpdateRelease(
                    tag: tag,
                    version: version,
                    name: object["name"] as? String,
                    pageURL: pageURL,
                    isPrerelease: object["prerelease"] as? Bool ?? false
                )
            )
        }
        return releases
    }

    /// Ephemeral session: no cookies, no cache, and nothing persisted between
    /// checks beyond the timestamp kept by the app.
    public static let urlSessionFetch: Fetcher = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckError.requestFailed("no HTTP response")
        }
        return (data, http)
    }
}

/// The version the update checker compares against.
///
/// `RemoteDriveVersion` is written by `Scripts/build-app.sh` from the exact git
/// tag when one is checked out; local builds fall back to the marketing
/// version, which is fine because they are not released.
public enum AppVersionInfo {
    public static let infoKey = "RemoteDriveVersion"

    public static func releaseVersion(in bundle: Bundle = .main) -> String {
        if let value = bundle.object(forInfoDictionaryKey: infoKey) as? String,
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "0"
    }
}
