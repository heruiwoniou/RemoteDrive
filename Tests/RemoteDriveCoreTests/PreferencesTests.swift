import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Preferences")
struct PreferencesTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let name = "remotedrive-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, name)
    }

    @Test func fallsBackToBuiltInDefaults() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }

        let prefs = AppPreferences.load(from: defaults)
        #expect(prefs.openMainWindowOnLaunch)
        #expect(prefs.automaticallyCheckForUpdates)
        #expect(prefs.defaultRemotePath == "~/")
        #expect(!prefs.defaultReadOnly)
        #expect(!prefs.defaultAutoConnect)
        #expect(prefs.defaultReconnect)
        #expect(prefs.defaultServerAliveInterval == 15)
    }

    @Test func roundTripsThroughUserDefaults() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }

        var prefs = AppPreferences.default
        prefs.openMainWindowOnLaunch = false
        prefs.automaticallyCheckForUpdates = false
        prefs.defaultRemotePath = "/srv/data"
        prefs.defaultReadOnly = true
        prefs.defaultAutoConnect = true
        prefs.defaultReconnect = false
        prefs.defaultServerAliveInterval = 30
        prefs.save(to: defaults)

        #expect(AppPreferences.load(from: defaults) == prefs)
    }

    /// `false` must survive a round trip; `object(forKey:) == nil` is what
    /// distinguishes "not set" from "set to false".
    @Test func storesFalseInsteadOfFallingBack() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }

        var prefs = AppPreferences.default
        prefs.openMainWindowOnLaunch = false
        prefs.save(to: defaults)

        #expect(!AppPreferences.load(from: defaults).openMainWindowOnLaunch)
    }

    @Test func sanitizesRemotePath() {
        #expect(AppPreferences.sanitizeRemotePath("") == "~/")
        #expect(AppPreferences.sanitizeRemotePath("   ") == "~/")
        #expect(AppPreferences.sanitizeRemotePath("~") == "~/")
        #expect(AppPreferences.sanitizeRemotePath("~/") == "~/")
        #expect(AppPreferences.sanitizeRemotePath("~/Downloads") == "~/Downloads")
        #expect(AppPreferences.sanitizeRemotePath("/srv/data") == "/srv/data")
        #expect(AppPreferences.sanitizeRemotePath("relative/path") == "~/")
        #expect(AppPreferences.sanitizeRemotePath("~bob/data") == "~/")
    }

    @Test func clampsKeepAlive() {
        #expect(AppPreferences.clampServerAliveInterval(0) == 5)
        #expect(AppPreferences.clampServerAliveInterval(5) == 5)
        #expect(AppPreferences.clampServerAliveInterval(30) == 30)
        #expect(AppPreferences.clampServerAliveInterval(500) == 120)
    }

    @Test func newConnectionUsesDefaults() {
        var prefs = AppPreferences.default
        prefs.defaultRemotePath = "/srv/data"
        prefs.defaultReadOnly = true
        prefs.defaultAutoConnect = true
        prefs.defaultReconnect = false
        prefs.defaultServerAliveInterval = 45

        let connection = prefs.newConnection(username: "me")
        #expect(connection.remotePath == "/srv/data")
        #expect(connection.readOnly)
        #expect(connection.autoConnect)
        #expect(!connection.reconnect)
        #expect(connection.serverAliveInterval == 45)
        #expect(connection.username == "me")
        #expect(connection.name.isEmpty)
    }
}
