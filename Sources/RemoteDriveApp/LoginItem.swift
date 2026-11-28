import AppKit
import ServiceManagement
import SwiftUI

/// Login item registration via `SMAppService.mainApp` (macOS 13+).
///
/// The app registers itself, so no helper bundle is needed. Registration can
/// end in `requiresApproval` when the user (or macOS) has disabled background
/// items; the UI then points at System Settings instead of pretending it worked.
@MainActor
final class LoginItem: ObservableObject {
    static let shared = LoginItem()

    @Published private(set) var status: SMAppService.Status
    @Published private(set) var errorMessage: String?

    private init() {
        status = SMAppService.mainApp.status
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    var isEnabled: Bool {
        status == .enabled
    }

    var needsApproval: Bool {
        status == .requiresApproval
    }

    var statusDescription: String {
        switch status {
        case .enabled:
            return "已启用：登录时自动启动，并按连接的「启动时自动连接」设置挂载。"
        case .notRegistered:
            return "未启用：登录后需要手动打开 RemoteDrive。"
        case .requiresApproval:
            return "已在系统中注册，但被「登录项」设置阻止。请在系统设置里允许它。"
        case .notFound:
            // Seen on a freshly installed bundle that the system has not
            // registered yet; opening the switch registers it.
            return "未启用：系统还没登记这个应用。打开开关即可注册；若注册失败，请把 RemoteDrive 放到「应用程序」文件夹。"
        @unknown default:
            return "状态未知（\(status.rawValue)）。"
        }
    }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = Self.describe(error)
        }
        refresh()
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        var text = "设置登录项失败：\(nsError.localizedDescription)"
        // The usual failure for a build that is not in a writable location or
        // is not signed well enough for background task management.
        if nsError.domain == "SMAppServiceErrorDomain" {
            text += "（\(nsError.code)）"
        }
        text += "\n提示：应用需要放在「应用程序」文件夹，并且需要有效签名。"
        return text
    }
}

struct SettingsSheet: View {
    @ObservedObject var loginItem: LoginItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置")
                .font(.headline)

            Toggle(
                "登录时启动 RemoteDrive",
                isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { loginItem.setEnabled($0) }
                )
            )
            .accessibilityLabel("登录时启动")

            Text(loginItem.statusDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if loginItem.needsApproval {
                Button("打开系统设置的「登录项」…") {
                    loginItem.openSystemSettings()
                }
            }

            if let error = loginItem.errorMessage {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
