import Darwin
import Foundation

/// Serves `RemoteDriveAskpass` helper requests over a Unix domain socket.
///
/// OpenSSH runs the helper as a separate process whenever it needs a secret.
/// The helper forwards the prompt here, the app answers (Keychain or a sheet),
/// and the secret never appears on a command line or in a log.
public final class AskpassServer {
    public typealias Handler = (AskpassRequest) -> AskpassResponse

    public let socketPath: String
    private let token: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.remotedrive.askpass")
    private var listenFD: Int32 = -1
    private var running = false

    public init(socketPath: String, token: String, handler: @escaping Handler) {
        self.socketPath = socketPath
        self.token = token
        self.handler = handler
    }

    public var configuration: AskpassConfiguration {
        AskpassConfiguration(
            helperPath: RemoteDrivePaths.askpassHelper,
            socketPath: socketPath,
            token: token
        )
    }

    public func start() throws {
        guard !running else { return }
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: socketPath).deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AskpassServerError.socketFailed(errno)
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else {
            close(fd)
            throw AskpassServerError.pathTooLong(socketPath)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
        }

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            throw AskpassServerError.bindFailed(code)
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            unlink(socketPath)
            throw AskpassServerError.listenFailed(code)
        }
        chmod(socketPath, 0o600)

        listenFD = fd
        running = true
        let thread = Thread { [weak self] in
            self?.acceptLoop()
        }
        thread.name = "remotedrive-askpass"
        thread.start()
    }

    public func stop() {
        guard running else { return }
        running = false
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            listenFD = -1
        }
        unlink(socketPath)
    }

    // MARK: - Private

    private func acceptLoop() {
        while running {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else {
                if errno == EINTR { continue }
                break
            }
            queue.async { [weak self] in
                self?.handle(client: client)
            }
        }
    }

    private func handle(client: Int32) {
        defer { close(client) }
        guard let requestData = readMessage(from: client),
              let request = try? AskpassProtocol.decodeRequest(requestData)
        else {
            return
        }
        let response: AskpassResponse
        if request.token == token {
            response = handler(request)
        } else {
            response = AskpassResponse(status: .error)
        }
        guard let payload = try? AskpassProtocol.encodeResponse(response) else {
            return
        }
        writeAll(client: client, data: payload)
    }

    /// Reads one request. Every field is length-prefixed, so the message is
    /// complete once the declared lengths are satisfied; `decodeRequest`
    /// reports truncation until then.
    private func readMessage(from fd: Int32) -> Data? {
        let maxSize = 4 + 1 + 2 + AskpassProtocol.maxTokenLength
            + 4 + AskpassProtocol.maxPromptLength + 16
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while buffer.count < maxSize {
            if (try? AskpassProtocol.decodeRequest(buffer)) != nil {
                return buffer
            }
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
        return nil
    }

    private func writeAll(client: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = write(client, base, remaining)
                if written <= 0 {
                    if errno == EINTR { continue }
                    return
                }
                remaining -= written
                base = base.advanced(by: written)
            }
        }
    }
}

public enum AskpassServerError: Error, CustomStringConvertible {
    case socketFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case pathTooLong(String)

    public var description: String {
        switch self {
        case .socketFailed(let code):
            return "askpass socket() 失败: \(String(cString: strerror(code)))"
        case .bindFailed(let code):
            return "askpass bind() 失败: \(String(cString: strerror(code)))"
        case .listenFailed(let code):
            return "askpass listen() 失败: \(String(cString: strerror(code)))"
        case .pathTooLong(let path):
            return "askpass socket 路径过长: \(path)"
        }
    }
}
