import Darwin
import Foundation
import NetFS

/// One NetFS mount handed to `NetFSClient` (WebDAV or FTP).
///
/// WebDAV carries the credential beside the URL: NetFS takes the user and
/// password as separate in-memory `CFString` arguments, and a URL
/// with userinfo would leak the secret to anything that prints it.
///
/// FTP is different: the spike showed NetFS mounts `ftp://` only when the
/// credential is in the URL userinfo, and that the separate-argument form
/// returns status 1. `credentialPlacement` makes that difference explicit.
/// `url` itself always stays clean; `urlWithCredential` is the only place the
/// secret enters a URL, and the caller must pass it straight to NetFS and
/// never log it.
enum CredentialPlacement: Equatable {
    case separateArguments
    case urlUserinfo
}

struct MountRequest {
    let url: URL
    let user: String
    let password: String
    let mountPoint: String
    let readOnly: Bool
    /// Log file for the attempt. Optional so tests can mount without touching
    /// the log directory.
    let logURL: URL?
    /// How long to wait for NetFS's completion callback before cancelling and
    /// polling the mount table. Comes from `MountEngine.mount(mountTimeout:)`
    /// (`--timeout` in the CLI).
    var timeout: TimeInterval = 15
    /// How the credential reaches NetFS. WebDAV uses the default; FTP passes
    /// `.urlUserinfo`.
    var credentialPlacement: CredentialPlacement = .separateArguments
    /// Protocol name used in log lines and error text ("WebDAV", "FTP").
    var label: String = "WebDAV"

    /// Mount flags for `kNetFSMountFlagsKey`. `nobrowse` keeps the mount out of
    /// Finder's sidebar. FTP mounts are read-only by construction; forcing the
    /// flag here on top of the backend's own decision is defence in depth.
    var mountFlags: Int32 {
        var flags = MNT_DONTBROWSE
        if readOnly || credentialPlacement == .urlUserinfo { flags |= MNT_RDONLY }
        return flags
    }

    /// The URL handed to `NetFSMountURLAsync`. Only an FTP request embeds the
    /// userinfo; the result must never be logged, saved, or passed to a
    /// process. URLComponents percent-encodes reserved characters in the
    /// userinfo, which covers credentials containing `@` or `:`.
    var urlWithCredential: URL {
        guard credentialPlacement == .urlUserinfo else { return url }
        guard var components = URLComponents(
            url: url,
            resolvingAgainstBaseURL: false
        ) else { return url }
        components.user = user
        components.password = password
        return components.url ?? url
    }
}

/// The system NetFS route for native mounts (WebDAV and FTP).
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
    /// The queue NetFS submits its completion block on. It must outlive the
    /// request: NetFS keeps the queue pointer and dispatches the block onto it
    /// around 90 s later, after `mount` has already returned at `.appeared`.
    /// A per-call queue is released at that return, and the delayed dispatch
    /// then lands on freed memory — the app died with
    /// `EXC_ARM_DA_ALIGN` in `__NAConnectToServerStart_block_invoke`
    /// (`RemoteDrive-2026-12-01-234105.ips`). A standalone probe showed a
    /// process-lifetime queue is the only object that needs to be retained:
    /// NetFS copies the options and the block. See docs §5.30.
    private static let completionQueue = DispatchQueue(
        label: "com.remotedrive.netfs.mount"
    )

    /// How the wait for NetFS ended.
    enum WaitOutcome: Equatable {
        /// The completion callback arrived with this status.
        case completed(Int32)
        /// The mount point appeared in `MountTable` before the callback.
        case appeared
        /// Neither happened before the deadline.
        case deadline
    }

    /// Waits for the mount to become usable without blocking for the full
    /// deadline when it appears early. The completion callback can lag a
    /// usable mount by ~90 s (docs/phase-4-spike.md), so the mount table is
    /// polled between completion checks. Exposed for unit tests.
    static func waitForCompletion(
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.1,
        now: () -> Date = Date.init,
        completionStatus: () -> Int32?,
        isMounted: () -> Bool,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) -> WaitOutcome {
        let deadline = now().addingTimeInterval(timeout)
        while now() < deadline {
            if let status = completionStatus() { return .completed(status) }
            if isMounted() { return .appeared }
            sleep(pollInterval)
        }
        // One last look: the mount or callback may have landed exactly at the
        // deadline.
        if let status = completionStatus() { return .completed(status) }
        if isMounted() { return .appeared }
        return .deadline
    }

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

    /// The one-line summary logged when a native mount starts. Exposed so
    /// backends can write it before handing control to `mount`; the URL is
    /// the clean one and the credential never appears here.
    static func startMessage(for request: MountRequest) -> String {
        "\(request.label) mount start url=\(request.url.absoluteString) "
            + "user=\(request.user) mount=\(request.mountPoint)"
    }

    /// Appends the start line to the request's log. Backends call this before
    /// `mount`; tests inject a capturing logger so they never touch the log
    /// directory.
    static func logStart(for request: MountRequest) {
        record(startMessage(for: request), for: request)
    }

    /// Records that the mount was refused before NetFS ran (an untrusted
    /// certificate, a malformed URL). The reason never contains the
    /// credential.
    static func logRefused(reason: String, for request: MountRequest) {
        record(
            "\(request.label) mount refused url=\(request.url.absoluteString) "
                + "mount=\(request.mountPoint) reason=\(reason)",
            for: request
        )
    }

    /// Mounts `request` and returns once the mount point is in `MountTable`
    /// (or NetFS reported success before the deadline). The deadline comes from
    /// `request.timeout`, so `--timeout` is honoured; an early mount ends the
    /// wait immediately instead of blocking for the full deadline.
    static func mount(
        _ request: MountRequest,
        pollTimeout: TimeInterval = 5
    ) throws {
        let started = Date()
        let timeout = request.timeout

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

        // FTP needs the credential in the URL userinfo; WebDAV needs it as
        // separate arguments. Only the FTP URL carries the secret and it is
        // never logged.
        let userArgument: CFString? = request.credentialPlacement == .separateArguments
            ? (request.user as CFString)
            : nil
        let credentialArgument: CFString? = request.credentialPlacement == .separateArguments
            ? (request.password as CFString)
            : nil

        let completion = CompletionBox()
        var requestID: AsyncRequestID?

        let initialStatus = NetFSMountURLAsync(
            request.urlWithCredential as CFURL,
            mountPath,
            userArgument,
            credentialArgument,
            openOptions,
            mountOptions,
            &requestID,
            Self.completionQueue
        ) { status, _, _ in
            completion.set(Int32(status))
        }

        if initialStatus != 0 {
            let code = Int32(initialStatus)
            record(
                "\(request.label) mount failed url=\(request.url.absoluteString) "
                    + "status=\(code) \(MountError.describe(status: code)) "
                    + "elapsed=\(elapsed(since: started))",
                for: request
            )
            throw MountError.status(code)
        }

        switch waitForCompletion(
            timeout: timeout,
            completionStatus: { completion.status },
            isMounted: { MountTable.isMounted(request.mountPoint) }
        ) {
        case .completed(let status):
            if status == 0 {
                record(
                    "\(request.label) mount ready url=\(request.url.absoluteString) status=0 "
                        + "elapsed=\(elapsed(since: started))",
                    for: request
                )
                return
            }
            record(
                "\(request.label) mount failed url=\(request.url.absoluteString) "
                    + "status=\(status) \(MountError.describe(status: status)) "
                    + "elapsed=\(elapsed(since: started))",
                for: request
            )
            throw MountError.status(status)
        case .appeared:
            // The mount is usable. Leave the request alone: its completion
            // callback may still arrive ~90 s later, exactly as it did when the
            // old code waited for the deadline before cancelling. Cancelling a
            // healthy mount early was observed to leave the NetFS agent in a
            // state that later refused `umount` (docs/phase-2-app.md §5.28).
            record(
                "\(request.label) mount ready url=\(request.url.absoluteString) status=0 "
                    + "(appeared in mount table) elapsed=\(elapsed(since: started))",
                for: request
            )
            return
        case .deadline:
            break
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
                    "\(request.label) mount ready url=\(request.url.absoluteString) status=0 "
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
                    "\(request.label) mount ready url=\(request.url.absoluteString) status=0 "
                        + "(late completion) elapsed=\(elapsed(since: started))",
                    for: request
                )
                return
            }
            record(
                "\(request.label) mount failed url=\(request.url.absoluteString) "
                    + "status=\(status) \(MountError.describe(status: status)) "
                    + "elapsed=\(elapsed(since: started))",
                for: request
            )
            throw MountError.status(status)
        }

        record(
            "\(request.label) mount timed out url=\(request.url.absoluteString) "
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

    /// Appends one line to the native-mount log. The URL never carries
    /// userinfo and the credential is not part of any message.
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
