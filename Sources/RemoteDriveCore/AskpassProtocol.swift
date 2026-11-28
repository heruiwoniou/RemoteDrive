import Foundation

public enum AskpassStatus: UInt8, Sendable {
    case ok = 0
    case cancelled = 1
    case error = 2
}

public struct AskpassRequest: Equatable, Sendable {
    public let token: String
    public let prompt: String

    public init(token: String, prompt: String) {
        self.token = token
        self.prompt = prompt
    }
}

public struct AskpassResponse: Equatable, Sendable {
    public let status: UInt8
    public let secret: String

    public init(status: AskpassStatus, secret: String = "") {
        self.status = status.rawValue
        self.secret = secret
    }

    public init(statusRaw: UInt8, secret: String = "") {
        self.status = statusRaw
        self.secret = secret
    }
}

public enum AskpassProtocolError: Error, Equatable, CustomStringConvertible {
    case invalidMagic
    case unsupportedVersion(UInt8)
    case truncated
    case trailingBytes
    case stringTooLong(Int)
    case invalidUTF8

    public var description: String {
        switch self {
        case .invalidMagic: return "askpass 协议 magic 不正确"
        case .unsupportedVersion(let version): return "askpass 协议版本不支持: \(version)"
        case .truncated: return "askpass 消息被截断"
        case .trailingBytes: return "askpass 消息包含多余字节"
        case .stringTooLong(let length): return "askpass 字符串过长: \(length)"
        case .invalidUTF8: return "askpass 字符串不是合法 UTF-8"
        }
    }
}

/// Fixed-width, length-prefixed protocol between the app and the
/// RemoteDriveAskpass helper. Big-endian lengths avoid the 32/64-bit length
/// bug that affected the original sshfs-gui asker.
public enum AskpassProtocol {
    public static let magic: [UInt8] = [0x52, 0x44, 0x41, 0x50] // "RDAP"
    public static let version: UInt8 = 1
    public static let maxTokenLength = 128
    public static let maxPromptLength = 8192
    public static let maxSecretLength = 8192

    public static func encodeRequest(_ request: AskpassRequest) throws -> Data {
        let token = Data(request.token.utf8)
        let prompt = Data(request.prompt.utf8)
        guard token.count <= maxTokenLength, token.count <= Int(UInt16.max) else {
            throw AskpassProtocolError.stringTooLong(token.count)
        }
        guard prompt.count <= maxPromptLength, prompt.count <= Int(UInt32.max) else {
            throw AskpassProtocolError.stringTooLong(prompt.count)
        }

        var writer = ByteWriter()
        writer.append(contentsOf: magic)
        writer.append(version)
        writer.append(UInt16(token.count))
        writer.append(contentsOf: token)
        writer.append(UInt32(prompt.count))
        writer.append(contentsOf: prompt)
        return writer.data
    }

    public static func decodeRequest(_ data: Data) throws -> AskpassRequest {
        var reader = ByteReader(data: data)
        let magicBytes = try reader.readBytes(count: 4)
        guard Array(magicBytes) == magic else {
            throw AskpassProtocolError.invalidMagic
        }
        let version = try reader.readUInt8()
        guard version == Self.version else {
            throw AskpassProtocolError.unsupportedVersion(version)
        }
        let tokenLength = Int(try reader.readUInt16())
        guard tokenLength <= maxTokenLength else {
            throw AskpassProtocolError.stringTooLong(tokenLength)
        }
        let tokenData = try reader.readBytes(count: tokenLength)
        let promptLength = Int(try reader.readUInt32())
        guard promptLength <= maxPromptLength else {
            throw AskpassProtocolError.stringTooLong(promptLength)
        }
        let promptData = try reader.readBytes(count: promptLength)
        guard reader.isAtEnd else {
            throw AskpassProtocolError.trailingBytes
        }
        guard let token = String(data: tokenData, encoding: .utf8),
              let prompt = String(data: promptData, encoding: .utf8)
        else {
            throw AskpassProtocolError.invalidUTF8
        }
        return AskpassRequest(token: token, prompt: prompt)
    }

    public static func encodeResponse(_ response: AskpassResponse) throws -> Data {
        let secret = Data(response.secret.utf8)
        guard secret.count <= maxSecretLength, secret.count <= Int(UInt32.max) else {
            throw AskpassProtocolError.stringTooLong(secret.count)
        }
        var writer = ByteWriter()
        writer.append(response.status)
        writer.append(UInt32(secret.count))
        writer.append(contentsOf: secret)
        return writer.data
    }

    public static func decodeResponse(_ data: Data) throws -> AskpassResponse {
        var reader = ByteReader(data: data)
        let status = try reader.readUInt8()
        let secretLength = Int(try reader.readUInt32())
        guard secretLength <= maxSecretLength else {
            throw AskpassProtocolError.stringTooLong(secretLength)
        }
        let secretData = try reader.readBytes(count: secretLength)
        guard reader.isAtEnd else {
            throw AskpassProtocolError.trailingBytes
        }
        guard let secret = String(data: secretData, encoding: .utf8) else {
            throw AskpassProtocolError.invalidUTF8
        }
        return AskpassResponse(statusRaw: status, secret: secret)
    }
}

private struct ByteWriter {
    var data = Data()

    mutating func append(_ value: UInt8) {
        data.append(value)
    }

    mutating func append(_ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    mutating func append(_ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    mutating func append(contentsOf bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    mutating func append(contentsOf bytes: Data) {
        data.append(bytes)
    }
}

private struct ByteReader {
    let data: Data
    private(set) var index: Int = 0

    init(data: Data) {
        self.data = data
    }

    var isAtEnd: Bool {
        index == data.count
    }

    mutating func readUInt8() throws -> UInt8 {
        let bytes = try readBytes(count: 1)
        return bytes[bytes.startIndex]
    }

    mutating func readUInt16() throws -> UInt16 {
        let bytes = try readBytes(count: 2)
        return (UInt16(bytes[bytes.startIndex]) << 8)
            | UInt16(bytes[bytes.startIndex + 1])
    }

    mutating func readUInt32() throws -> UInt32 {
        let bytes = try readBytes(count: 4)
        var value: UInt32 = 0
        for offset in 0..<4 {
            value = (value << 8) | UInt32(bytes[bytes.startIndex + offset])
        }
        return value
    }

    mutating func readBytes(count: Int) throws -> Data {
        guard count >= 0, index + count <= data.count else {
            throw AskpassProtocolError.truncated
        }
        let start = data.startIndex + index
        let end = start + count
        index += count
        return Data(data[start..<end])
    }
}
