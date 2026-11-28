import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Askpass protocol")
struct AskpassProtocolTests {
    @Test func requestRoundTrip() throws {
        let request = AskpassRequest(token: "abc123", prompt: "Enter passphrase for key '/Users/me/.ssh/id':")
        let decoded = try AskpassProtocol.decodeRequest(
            try AskpassProtocol.encodeRequest(request)
        )
        #expect(decoded == request)
    }

    @Test func responseRoundTrip() throws {
        let response = AskpassResponse(status: .ok, secret: "correct horse battery staple")
        let decoded = try AskpassProtocol.decodeResponse(
            try AskpassProtocol.encodeResponse(response)
        )
        #expect(decoded == response)
    }

    @Test func rejectsBadMagic() throws {
        var data = try AskpassProtocol.encodeRequest(
            AskpassRequest(token: "t", prompt: "p")
        )
        data[0] = 0x00
        #expect(throws: AskpassProtocolError.invalidMagic) {
            try AskpassProtocol.decodeRequest(data)
        }
    }

    @Test func rejectsTrailingBytes() throws {
        var data = try AskpassProtocol.encodeRequest(
            AskpassRequest(token: "t", prompt: "p")
        )
        data.append(0x00)
        #expect(throws: AskpassProtocolError.trailingBytes) {
            try AskpassProtocol.decodeRequest(data)
        }
    }

    @Test func rejectsTruncatedMessage() throws {
        let data = try AskpassProtocol.encodeRequest(
            AskpassRequest(token: "token", prompt: "prompt")
        )
        #expect(throws: AskpassProtocolError.truncated) {
            try AskpassProtocol.decodeRequest(data.prefix(data.count - 1))
        }
    }

    @Test func rejectsOversizedToken() {
        let token = String(repeating: "a", count: AskpassProtocol.maxTokenLength + 1)
        #expect(throws: AskpassProtocolError.stringTooLong(token.count)) {
            try AskpassProtocol.encodeRequest(AskpassRequest(token: token, prompt: "p"))
        }
    }
}
