import AppKit
import Combine
import RemoteDriveCore

/// Drives the "check for updates" feature: a manual menu command, an optional
/// daily check, and the alert that points the user at the release page.
///
/// It only ever reads the GitHub Releases API. Downloading and installing stay
/// in the browser on purpose: the preview builds are ad-hoc signed, and
/// Sparkle-style in-place updates need a stable signing identity first (see
/// `docs/release.md`).
@MainActor
final class UpdateController: ObservableObject {
    static let shared = UpdateController()

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateRelease)
    }

    @Published private(set) var state: State = .idle

    private static let lastCheckKey = "update.lastCheck"
    private static let notifiedTagKey = "update.notifiedTag"
    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let launchDelay: TimeInterval = 20

    private let checker: UpdateChecker
    private let preferences: PreferencesModel
    private let defaults: UserDefaults
    private var timer: Timer?
    private var pendingCheck: Task<Void, Never>?

    init(
        checker: UpdateChecker = UpdateChecker(),
        preferences: PreferencesModel? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.checker = checker
        self.preferences = preferences ?? PreferencesModel.shared
        self.defaults = defaults
    }

    /// Called once at launch. Automatic checks wait a little so they do not
    /// compete with attaching the volume and auto-connecting.
    func start() {
        guard preferences.values.automaticallyCheckForUpdates else { return }
        installTimer()
        if checkIsDue {
            scheduleAutomaticCheck(after: Self.launchDelay)
        }
    }

    /// Reflects a change to the "automatically check" preference immediately,
    /// without waiting for the next launch.
    func applyPreferenceChange() {
        if preferences.values.automaticallyCheckForUpdates {
            installTimer()
            if checkIsDue {
                scheduleAutomaticCheck(after: 0)
            }
        } else {
            timer?.invalidate()
            timer = nil
            pendingCheck?.cancel()
            pendingCheck = nil
        }
    }

    /// User-initiated check: ignores the daily throttle and always reports the
    /// result, including "up to date" and failures.
    func checkForUpdates() {
        pendingCheck?.cancel()
        pendingCheck = Task { [weak self] in
            await self?.performCheck(manual: true)
        }
    }

    // MARK: - Scheduling

    private var checkIsDue: Bool {
        guard let last = defaults.object(forKey: Self.lastCheckKey) as? Date else {
            return true
        }
        return Date().timeIntervalSince(last) >= Self.checkInterval
    }

    private func installTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.checkIsDue else { return }
                self.scheduleAutomaticCheck(after: 0)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func scheduleAutomaticCheck(after delay: TimeInterval) {
        pendingCheck?.cancel()
        pendingCheck = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await self?.performCheck(manual: false)
        }
    }

    // MARK: - Checking

    private func performCheck(manual: Bool) async {
        guard state != .checking else { return }
        state = .checking
        do {
            let result = try await checker.check(
                currentVersion: AppVersionInfo.releaseVersion()
            )
            defaults.set(Date(), forKey: Self.lastCheckKey)

            if result.isUpdateAvailable {
                state = .available(result.latest)
                let alreadyNotified = defaults.string(forKey: Self.notifiedTagKey)
                    == result.latest.tag
                if manual || !alreadyNotified {
                    defaults.set(result.latest.tag, forKey: Self.notifiedTagKey)
                    presentAvailable(result.latest, current: result.current)
                }
            } else {
                state = .upToDate
                if manual {
                    presentUpToDate(current: result.current)
                }
            }
        } catch {
            state = .idle
            if manual {
                presentFailure(error)
            }
        }
    }

    // MARK: - Alerts

    private func presentAvailable(_ release: UpdateRelease, current: AppVersion) {
        let alert = NSAlert()
        alert.messageText = localized("发现新版本 %@", release.tag)
        alert.informativeText = localized(
            "当前版本 %@。新版本已发布，可在浏览器中下载。",
            current.raw
        ) + "\n\n" + localized(
            "预览版为 ad-hoc 签名；下载后首次启动需在“系统设置 → 隐私与安全性”中允许运行。"
        )
        alert.addButton(withTitle: localized("前往下载"))
        alert.addButton(withTitle: localized("稍后"))
        present(alert) { response in
            guard response == .alertFirstButtonReturn else { return }
            guard release.pageURL.scheme == "https",
                  release.pageURL.host == "github.com"
            else { return }
            NSWorkspace.shared.open(release.pageURL)
        }
    }

    private func presentUpToDate(current: AppVersion) {
        let alert = NSAlert()
        alert.messageText = localized("已是最新版本")
        alert.informativeText = localized("当前版本 %@ 是最新的。", current.raw)
        alert.addButton(withTitle: localized("好"))
        present(alert)
    }

    private func presentFailure(_ error: Error) {
        let detail = (error as? UpdateCheckError)?.description
            ?? error.localizedDescription
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localized("检查更新失败")
        alert.informativeText = localized("暂时无法检查更新：%@", detail)
        alert.addButton(withTitle: localized("好"))
        present(alert)
    }

    /// The app is an accessory app with no key window, so a free-standing alert
    /// is the reliable presentation; `runModal` blocks the main actor until the
    /// user answers, which is fine for a one-off update prompt.
    private func present(_ alert: NSAlert, completion: ((NSApplication.ModalResponse) -> Void)? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        completion?(response)
    }
}
