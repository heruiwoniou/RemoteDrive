import Darwin
import Foundation
import NetFS

/// One WebDAV mount handed to `NetFSClient`.
///
/// The credential is carried beside the URL, never inside it: NetFS takes the
/// user and password as in-memory `CFString` arguments, and a URL
/// carrying userinfo would put the secret into any process or log that prints
/// the URL.
struct MountRequest {
    let url: URL
    let user: String
    let password: String
    let mountPoint: String
    let readOnly: Bool
    /// Log file for the attempt. Optional so tests can mount without touching
    /// the log directory.
    let logURL: URL?

    /// Mount flags for `kNetFSMountFlagsKey`. `nobrowse` keeps the mount out of
    /// Finder's sidebar; read-only is enforced by the kernel, not by WebDAV.
    var mountFlags: Int32 {
        var flags = MNT_DONTBROWSE
        if readOnly { flags |= MNT_RDONLY }
        return flags
    }
}

/// The system NetFS route for WebDAV (`NetFSMountURLAsync`).
///
/// `NetFSMountURLSync` and `NetFSMountURLCancel` behave as documented in
/// `docs/phase-4-spike.md`: the completion callback can arrive roughly 90 s
/// after the mount is already usable. Waiting for that callback would stall
/// the mount for a minute and a half, so the mount is accepted as soon as it
/// appears in `MountTable`; the request is cancelled at a short deadline and
/// the mount table is polled for a few more seconds. A mount point is never
/// stat-ed or read: a half-built remote filesystem could block the first
/// lookup forever.
enum NetFSClient {
    enum MountError: Error, Equatable, CustomStringConvertible {
        /// A positive errno or a negative OSStatus from NetFS.
        case status(Int32)
        /// The request was cancelled at the deadline and the mount point did
        /// not appear in `MountTable`.
        case timedOut

        var description: String {
            switch self {
            case .status(let code):
                return Self.describe(status: code)
            case .timedOut:
                return "NetFS 挂载超时（挂载点未出现）"
            }
        }

        static func describe(status: Int32) -> String {
            if status > 0 {
                return "NetFS 状态 \(status)（\(String(cString: strerror(status)))）"
            }
            if let known = knownStatuses[status] {
                return "NetFS 状态 \(status)（\(known)）"
            }
            return "NetFS 状态 \(status)"
        }

        /// Negative NetFS/NetAuth OSStatus values worth naming. Everything
        /// else is reported as a bare status.
        private static let knownStatuses: [Int32: String] = [
            -128: "userCanceledErr：操作已取消",
            -5045: "ENETFSPWDNEEDSCHANGE：服务器要求修改 password",
            -5046: "ENETFSPWDPOLICY：凭据不符合服务器策略",
            -5999: "ENETFSACCOUNTRESTRICTED：账户受限",
            -5998: "ENETFSNOSHARESAVAIL：没有可用的共享",
            -5997: "ENETFSNOAUTHMECHSUPP：服务器不支持可用的认证方式",
            -5996: "ENETFSNOPROTOVERSSUPP：协议版本不受支持",
            -6600: "kNetAuthErrorInternal：认证内部错误",
            -6602: "kNetAuthErrorMountFailed：认证或挂载失败",
            -6003: "kNetAuthErrorNoSharesAvailable：没有可用的共享",
            -6004: "kNetAuthErrorGuestNotSupported：服务器不支持访客",
            -6005: "kNetAuthErrorAlreadyClosed：会话已关闭"
        ]
    }

    /// Mounts `request` and returns once the mount point is in `MountTable`
    /// (or NetFS reported success before the deadline).
    static func mount(
        _ request: MountRequest,
        timeout: TimeInterval = 15,
        pollTimeout: TimeInterval = 5
    ) throws {
        let started = Date()
        record("WebDAV mount start url=\(request.url.absoluteString) "
               + "user=\(request.user) mount=\(request.mountPoint)", for: request)

        let openOptions = NSMutableDictionary()
        openOptions[kNAUIOptionKey as String] = kNAUIOptionNoUI
        if isLoopback(request.url.host) {
            openOptions[kNetFSAllowLoopbackKey as String] = true
        }

        let mountOptions = NSMutableDictionary()
        mountOptions[kNetFSMountAtMountDirKey as String] = true
        mountOptions[kNetFSMountFlagsKey as String] = NSNumber(value: request.mountFlags)
        mountOptions[kNetFSSoftMountKey as String] = true

        let mountPath = CFURLCreateWithFileSystemPath(
            kCFAllocatorDefault,
            request.mountPoint as CFString,
            .cfurlposixPathStyle,
            true
        )

        let completion = CompletionBox()
        let finished = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "com.remotedrive.netfs.mount")
        var requestID: AsyncRequestID?

        let initialStatus = NetFSMountURLAsync(
            request.url as CFURL,
            mountPath,
            request.user as CFString,
            request.password as CFString,
            openOptions,
            mountOptions,
            &requestID,
            queue
        ) { status, _, _ in
            completion.set(Int32(status))
            finished.signal()
        }

        if initialStatus != 0 {
            let code = Int32(initialStatus)
            record(
                "WebDAV mount failed url=\(request.url.absoluteString) "
                    + "status=\(code) \(MountError.describe(status: code)) "
                    + "elapsed=\(elapsed(since: started))",
                for: request
            )
            throw MountError.status(code)
        }

        if finished.wait(timeout: .now() + timeout) == .success {
            let status = completion.status ?? 0
            if status == 0 {
                record(
                    "WebDAV mount ready url=\(request.url.absoluteString) status=0 "
                        + "elapsed=\(elapsed(since: started))",
                    for: request
                )
                return
            }
            record(
                "WebDAV mount failed url=\(request.url.absoluteString) "
                    + "status=\(status) \(MountError.describe(status: status)) "
                    + "elapsed=\(elapsed(since: started))",
                for: request
            )
            throw MountError.status(status)
        }

        // The completion block can lag the usable mount by ~90 s. Cancel the
        // request and accept the mount if it shows up in the mount table.
        if let requestID {
            _ = NetFSMountURLCancel(requestID)
        }

        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            if MountTable.isMounted(request.mountPoint) {
                record(
                    "WebDAV mount ready url=\(request.url.absoluteString) status=0 "
                        + "(cancelled at deadline) elapsed=\(elapsed(since: started))",
                    for: request
                )
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        // A completion that raced the cancel is still authoritative: status 0
        // means NetFS mounted it.
        if let status = completion.status {
            if status == 0 {
                record(
                    "WebDAV mount ready url=\(request.url.absoluteString) status=0 "
                        + "(late completion) elapsed=\(elapsed(since: started))",
                    for: request
                )
                return
            }
            record(
                "WebDAV mount failed url=\(request.url.absoluteString) "
                    + "status=\(status) \(MountError.describe(status: status)) "
                    + "elapsed=\(elapsed(since: started))",
                for: request
            )
            throw MountError.status(status)
        }

        record(
            "WebDAV mount timed out url=\(request.url.absoluteString) "
                + "elapsed=\(elapsed(since: started))",
            for: request
        )
        throw MountError.timedOut
    }

    // MARK: - Helpers

    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    private static func elapsed(since start: Date) -> String {
        String(format: "%.1fs", Date().timeIntervalSince(start))
    }

    /// Appends one line to the WebDAV log. The URL never carries userinfo and
    /// the credential is not part of any message.
    private static func record(_ message: String, for request: MountRequest) {
        guard let url = request.logURL else { return }
        LogRotation.rotateIfNeeded(url)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else { return }
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        try? handle.write(contentsOf: Data(line.utf8))
    }

    /// Thread-safe storage for the asynchronous completion status.
    private final class CompletionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int32?

        func set(_ status: Int32) {
            lock.lock()
            value = status
            lock.unlock()
        }

        var status: Int32? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }
}
