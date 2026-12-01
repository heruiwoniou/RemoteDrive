import Foundation

/// Certificate preflight for native HTTPS mounts.
///
/// NetFS ignores `kNAUIOptionNoUI` when a WebDAV server presents a certificate
/// the system does not trust: it spawns `webdav_cert_ui`, the mount never
/// appears, and a user who clicks through the helper silently accepts the
/// certificate for every later mount (docs/phase-4-spike.md, issue #24).
///
/// So the URL is checked against the system trust store first, and a failed
/// chain becomes a readable error instead of a helper process. The check is a
/// plain `HEAD` request: any HTTP answer, including 401 or 404, proves the TLS
/// handshake succeeded and is not this code's business. Amazon S3-style
/// servers answer a HEAD without body.
public enum TLSTrust {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// The server's certificate chain failed the system trust store.
        case untrusted(host: String)

        public var description: String {
            switch self {
            case .untrusted(let host):
                return "WebDAV 服务器证书不受信任：\(host)。请先将签发该证书的 CA 加入系统钥匙串，或改用 http 连接。"
            }
        }
    }

    /// The `URLError` codes macOS reports when the *server's* certificate
    /// chain fails. Client-certificate failures are deliberately absent: they
    /// are a server configuration problem NetFS reports in its own words.
    static let certificateErrorCodes: Set<URLError.Code> = [
        .serverCertificateUntrusted,
        .serverCertificateHasBadDate,
        .serverCertificateNotYetValid,
        .serverCertificateHasUnknownRoot
    ]

    public static func isCertificateError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return certificateErrorCodes.contains(urlError.code)
    }

    /// Fails with `Failure.untrusted` when `url` is `https` and the system
    /// rejects its certificate. Every other outcome (plain `http`, a refused
    /// connection, a timeout, a non-2xx answer) is left to NetFS.
    public static func verifySystemTrust(for url: URL, timeout: TimeInterval = 5) throws {
        guard url.scheme?.lowercased() == "https" else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeout

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false

        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let box = ErrorBox()
        let semaphore = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { _, _, error in
            box.set(error)
            semaphore.signal()
        }.resume()

        // A timeout here is not a certificate failure: NetFS gets its own,
        // longer chance to reach the server.
        guard semaphore.wait(timeout: .now() + timeout + 1) == .success else { return }
        guard let error = box.error, isCertificateError(error) else { return }
        throw Failure.untrusted(host: url.host ?? url.absoluteString)
    }

    /// Thread-safe storage for the completion error.
    private final class ErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Error?

        func set(_ error: Error?) {
            lock.lock()
            value = error
            lock.unlock()
        }

        var error: Error? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }
}
