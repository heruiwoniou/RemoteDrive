import Foundation
import Security

/// Stores connection secrets. Passwords never touch connections.json, logs, or
/// process arguments.
///
/// Backend choice:
///
/// - **Signed builds** (Developer ID or a development certificate, i.e. a code
///   signature with a team identifier) use the login keychain. The keychain
///   remembers which application may read an item, and a signed app keeps the
///   same identity across updates, so the user is asked nothing.
/// - **Ad-hoc builds** (`swift build`, `Scripts/build-app.sh`) have no stable
///   identity: the signature is a cdhash that changes with every build. The
///   keychain item created by one build is not trusted by the next, so macOS
///   shows a "RemoteDrive 想要使用您存储在钥匙串中的机密信息" authorization
///   dialog on every rebuild. For those builds secrets go to a 0600 file in
///   Application Support instead, and the keychain is left alone.
public enum KeychainStore {
    private static let service = "com.remotedrive.password"

    public enum KeychainError: Error, CustomStringConvertible {
        case status(OSStatus)
        case unexpectedData
        case fileStoreFailed(String)

        public var description: String {
            switch self {
            case .status(let code):
                let message = SecCopyErrorMessageString(code, nil) as String? ?? "OSStatus \(code)"
                return "钥匙串操作失败: \(message)"
            case .unexpectedData:
                return "钥匙串中的密码格式不正确"
            case .fileStoreFailed(let detail):
                return "保存密码失败: \(detail)"
            }
        }
    }

    /// True when the running binary is signed with a stable identity. Ad-hoc
    /// signatures have no team identifier.
    public static let usesKeychain: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode
        else {
            return false
        }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess,
              let info = information as? [String: Any]
        else {
            return false
        }
        return info[kSecCodeInfoTeamIdentifier as String] != nil
    }()

    public static func setPassword(_ password: String, for connectionID: UUID) throws {
        guard usesKeychain else {
            try SecretFileStore.setPassword(password, for: connectionID)
            return
        }

        let account = connectionID.uuidString
        let data = Data(password.utf8)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.status(updateStatus)
        }

        var insert = query
        insert.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.status(addStatus)
        }
    }

    public static func password(for connectionID: UUID) -> String? {
        guard usesKeychain else {
            return SecretFileStore.password(for: connectionID)
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: connectionID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let password = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return password
    }

    public static func hasPassword(for connectionID: UUID) -> Bool {
        password(for: connectionID) != nil
    }

    public static func deletePassword(for connectionID: UUID) {
        guard usesKeychain else {
            SecretFileStore.deletePassword(for: connectionID)
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: connectionID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Fallback store for ad-hoc builds: one 0600 file per connection inside a
/// 0700 directory. Same threat model as the keychain for a single-user Mac
/// (readable only by the logged-in user), without the per-build authorization
/// dialog that an unstable signature causes.
enum SecretFileStore {
    static var directory: URL {
        RemoteDrivePaths.appSupport.appendingPathComponent("secrets", isDirectory: true)
    }

    static func fileURL(for connectionID: UUID) -> URL {
        directory.appendingPathComponent(
            "\(connectionID.uuidString).secret",
            isDirectory: false
        )
    }

    static func setPassword(_ password: String, for connectionID: UUID) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let url = fileURL(for: connectionID)
            try Data(password.utf8).write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw KeychainStore.KeychainError.fileStoreFailed(error.localizedDescription)
        }
    }

    static func password(for connectionID: UUID) -> String? {
        let url = fileURL(for: connectionID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deletePassword(for connectionID: UUID) {
        try? FileManager.default.removeItem(at: fileURL(for: connectionID))
    }
}
