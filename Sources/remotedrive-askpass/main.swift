import Darwin
import Foundation
import RemoteDriveCore

// SSH_ASKPASS helper. OpenSSH execs this with the prompt as the first
// argument; it forwards the prompt to the RemoteDrive app over a Unix socket
// and prints the secret to stdout.
//
// Environment (set by the app):
//   REMOTEDRIVE_ASKPASS_SOCKET  Unix socket path
//   REMOTEDRIVE_ASKPASS_TOKEN   shared token, checked by the app

let environment = ProcessInfo.processInfo.environment
guard let socketPath = environment["REMOTEDRIVE_ASKPASS_SOCKET"],
      let token = environment["REMOTEDRIVE_ASKPASS_TOKEN"],
      !socketPath.isEmpty
else {
    FileHandle.standardError.write(Data("remotedrive-askpass: missing environment\n".utf8))
    exit(2)
}

let prompt = CommandLine.arguments.dropFirst().first ?? "Password:"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("remotedrive-askpass: \(message)\n".utf8))
    exit(1)
}

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { fail("socket() failed") }

var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketPath.utf8)
guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
    fail("socket path too long")
}
withUnsafeMutableBytes(of: &address.sun_path) { buffer in
    buffer.copyBytes(from: pathBytes)
}
let connectResult = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
        connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connectResult == 0 else { fail("cannot reach RemoteDrive app") }

guard let request = try? AskpassProtocol.encodeRequest(
    AskpassRequest(token: token, prompt: prompt)
) else {
    fail("cannot encode request")
}

request.withUnsafeBytes { raw in
    guard var base = raw.baseAddress else { return }
    var remaining = raw.count
    while remaining > 0 {
        let written = write(fd, base, remaining)
        if written <= 0 {
            if errno == EINTR { continue }
            fail("write failed")
        }
        remaining -= written
        base = base.advanced(by: written)
    }
}

var responseData = Data()
var chunk = [UInt8](repeating: 0, count: 4096)
var decoded: AskpassResponse?
while decoded == nil {
    if let response = try? AskpassProtocol.decodeResponse(responseData) {
        decoded = response
        break
    }
    let count = read(fd, &chunk, chunk.count)
    if count <= 0 { break }
    responseData.append(contentsOf: chunk[0..<count])
    if responseData.count > AskpassProtocol.maxSecretLength + 16 { break }
}
close(fd)

guard let response = decoded else { fail("no response") }
guard response.status == AskpassStatus.ok.rawValue else { exit(1) }

FileHandle.standardOutput.write(Data(response.secret.utf8))
exit(0)
