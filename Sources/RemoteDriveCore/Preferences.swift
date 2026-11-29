import Foundation

/// App-level preferences: what a new connection starts with, and how the app
/// behaves on launch. Stored in `UserDefaults`; the app wraps it in an
/// `ObservableObject` for SwiftUI, the CLI just reads the defaults.
///
/// Per-connection settings (remote path, read-only, reconnect, keep-alive) live
/// on `Connection`; the values here only seed newly created connections.
public struct AppPreferences: Equatable, Sendable {
    /// Show the main window at launch; otherwise only the menu bar item shows.
    public var openMainWindowOnLaunch: Bool
    /// Check GitHub Releases at most once a day and announce new versions.
    public var automaticallyCheckForUpdates: Bool
    public var defaultRemotePath: String
    public var defaultReadOnly: Bool
    public var defaultAutoConnect: Bool
    public var defaultReconnect: Bool
    public var defaultServerAliveInterval: Int

    public static let `default` = AppPreferences()

    public init(
        openMainWindowOnLaunch: Bool = true,
        automaticallyCheckForUpdates: Bool = true,
        defaultRemotePath: String = "~/",
        defaultReadOnly: Bool = false,
        defaultAutoConnect: Bool = false,
        defaultReconnect: Bool = true,
        defaultServerAliveInterval: Int = 15
    ) {
        self.openMainWindowOnLaunch = openMainWindowOnLaunch
        self.automaticallyCheckForUpdates = automaticallyCheckForUpdates
        self.defaultRemotePath = Self.sanitizeRemotePath(defaultRemotePath)
        self.defaultReadOnly = defaultReadOnly
        self.defaultAutoConnect = defaultAutoConnect
        self.defaultReconnect = defaultReconnect
        self.defaultServerAliveInterval =
            Self.clampServerAliveInterval(defaultServerAliveInterval)
    }

    // MARK: - Validation

    /// Keep only paths sshfs can use: absolute or `~`/`~/…`. Anything else
    /// (empty, relative, `~user`) falls back to the home directory so a typo in
    /// Settings cannot produce connections that fail to mount.
    public static func sanitizeRemotePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "~/" }
        if trimmed == "~" { return "~/" }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            return trimmed
        }
        return "~/"
    }

    /// `sshfs -o ServerAliveInterval` accepts small values but they only add
    /// traffic; clamp to a range that is useful in practice.
    public static func clampServerAliveInterval(_ value: Int) -> Int {
        min(max(value, 5), 120)
    }

    /// Draft used by the "add connection" editor.
    public func newConnection(username: String) -> Connection {
        Connection(
            name: "",
            host: "",
            username: username,
            remotePath: Self.sanitizeRemotePath(defaultRemotePath),
            auth: .agent,
            readOnly: defaultReadOnly,
            autoConnect: defaultAutoConnect,
            reconnect: defaultReconnect,
            serverAliveInterval: Self.clampServerAliveInterval(defaultServerAliveInterval)
        )
    }

    // MARK: - UserDefaults

    public enum Key {
        public static let openMainWindowOnLaunch = "pref.openMainWindowOnLaunch"
        public static let automaticallyCheckForUpdates = "pref.automaticallyCheckForUpdates"
        public static let defaultRemotePath = "pref.defaultRemotePath"
        public static let defaultReadOnly = "pref.defaultReadOnly"
        public static let defaultAutoConnect = "pref.defaultAutoConnect"
        public static let defaultReconnect = "pref.defaultReconnect"
        public static let defaultServerAliveInterval = "pref.defaultServerAliveInterval"
    }

    public static func load(from defaults: UserDefaults = .standard) -> AppPreferences {
        let fallback = AppPreferences.default

        func bool(_ key: String, _ value: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? value : defaults.bool(forKey: key)
        }
        func string(_ key: String, _ value: String) -> String {
            defaults.string(forKey: key) ?? value
        }
        func integer(_ key: String, _ value: Int) -> Int {
            defaults.object(forKey: key) == nil ? value : defaults.integer(forKey: key)
        }

        return AppPreferences(
            openMainWindowOnLaunch: bool(
                Key.openMainWindowOnLaunch,
                fallback.openMainWindowOnLaunch
            ),
            automaticallyCheckForUpdates: bool(
                Key.automaticallyCheckForUpdates,
                fallback.automaticallyCheckForUpdates
            ),
            defaultRemotePath: string(
                Key.defaultRemotePath,
                fallback.defaultRemotePath
            ),
            defaultReadOnly: bool(Key.defaultReadOnly, fallback.defaultReadOnly),
            defaultAutoConnect: bool(
                Key.defaultAutoConnect,
                fallback.defaultAutoConnect
            ),
            defaultReconnect: bool(Key.defaultReconnect, fallback.defaultReconnect),
            defaultServerAliveInterval: integer(
                Key.defaultServerAliveInterval,
                fallback.defaultServerAliveInterval
            )
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(openMainWindowOnLaunch, forKey: Key.openMainWindowOnLaunch)
        defaults.set(
            automaticallyCheckForUpdates,
            forKey: Key.automaticallyCheckForUpdates
        )
        defaults.set(defaultRemotePath, forKey: Key.defaultRemotePath)
        defaults.set(defaultReadOnly, forKey: Key.defaultReadOnly)
        defaults.set(defaultAutoConnect, forKey: Key.defaultAutoConnect)
        defaults.set(defaultReconnect, forKey: Key.defaultReconnect)
        defaults.set(
            defaultServerAliveInterval,
            forKey: Key.defaultServerAliveInterval
        )
    }
}
