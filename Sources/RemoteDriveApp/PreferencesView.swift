import AppKit
import RemoteDriveCore
import SwiftUI

/// Preferences window: 通用 / 新建连接 / 高级.
///
/// Kept as its own tabbed window instead of a sheet so it can stay open while
/// the user edits a connection, and to match the macOS "Settings" convention.
struct PreferencesView: View {
    @ObservedObject var preferences: PreferencesModel
    @ObservedObject var loginItem: LoginItem
    @ObservedObject var model: AppModel

    var body: some View {
        TabView {
            GeneralPreferences(preferences: preferences, loginItem: loginItem)
                .tabItem { Label("通用", systemImage: "gearshape") }
            NewConnectionPreferences(preferences: preferences)
                .tabItem { Label("新建连接", systemImage: "plus.circle") }
            AdvancedPreferences(preferences: preferences, model: model)
                .tabItem { Label("高级", systemImage: "wrench.and.screwdriver") }
        }
        .padding(16)
        .frame(width: 600, height: 430)
    }
}

// MARK: - 通用

private struct GeneralPreferences: View {
    @ObservedObject var preferences: PreferencesModel
    @ObservedObject var loginItem: LoginItem

    var body: some View {
        Form {
            Section {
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
            }

            Section {
                Toggle(
                    "启动时打开主窗口",
                    isOn: Binding(
                        get: { preferences.values.openMainWindowOnLaunch },
                        set: { preferences.values.openMainWindowOnLaunch = $0 }
                    )
                )
                .accessibilityLabel("启动时打开主窗口")

                Text("关闭后启动时只显示菜单栏图标；需要窗口时从菜单里打开。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(
                    "自动检查更新",
                    isOn: Binding(
                        get: { preferences.values.automaticallyCheckForUpdates },
                        set: { newValue in
                            preferences.values.automaticallyCheckForUpdates = newValue
                            UpdateController.shared.applyPreferenceChange()
                        }
                    )
                )
                .accessibilityLabel("自动检查更新")

                Text("每天最多检查一次 GitHub Releases；只获取版本号，不发送设备标识。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("检查更新…") {
                    UpdateController.shared.checkForUpdates()
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 新建连接

private struct NewConnectionPreferences: View {
    @ObservedObject var preferences: PreferencesModel

    var body: some View {
        Form {
            Section {
                TextField(
                    "默认远端路径",
                    text: Binding(
                        get: { preferences.values.defaultRemotePath },
                        set: { preferences.values.defaultRemotePath = $0 }
                    ),
                    prompt: Text("~/")
                )
                Text("新建连接时预填的路径，支持 `~/`、`~/子目录` 或绝对路径；非法值在新建连接时回落到 `~/`。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle(
                    "默认只读挂载",
                    isOn: Binding(
                        get: { preferences.values.defaultReadOnly },
                        set: { preferences.values.defaultReadOnly = $0 }
                    )
                )
                Toggle(
                    "默认启动时自动连接",
                    isOn: Binding(
                        get: { preferences.values.defaultAutoConnect },
                        set: { preferences.values.defaultAutoConnect = $0 }
                    )
                )
                Toggle(
                    "默认断线自动重连",
                    isOn: Binding(
                        get: { preferences.values.defaultReconnect },
                        set: { preferences.values.defaultReconnect = $0 }
                    )
                )
            }

            Section {
                Stepper(
                    value: Binding(
                        get: { preferences.values.defaultServerAliveInterval },
                        set: {
                            preferences.values.defaultServerAliveInterval =
                                AppPreferences.clampServerAliveInterval($0)
                        }
                    ),
                    in: 5...120
                ) {
                    Text("保活间隔：\(preferences.values.defaultServerAliveInterval) 秒")
                }
                Text("ssh 每隔这个时间确认连接还活着；越小越容易发现断线，也越费流量。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 高级

private struct AdvancedPreferences: View {
    @ObservedObject var preferences: PreferencesModel
    @ObservedObject var model: AppModel
    @State private var confirmingReset = false

    var body: some View {
        Form {
            Section("环境") {
                LabeledContent("FUSE-T 版本") {
                    Text(dependencyVersionText(present: model.setup.fuseTInstalled, version: model.setup.fuseTVersion))
                        .foregroundStyle(
                            model.setup.fuseTInstalled && model.setup.fuseTVersion != nil
                                ? Color.primary
                                : Color.secondary
                        )
                }
                LabeledContent("sshfs 版本") {
                    Text(dependencyVersionText(present: model.setup.sshfsInstalled, version: model.setup.sshfsVersion))
                        .foregroundStyle(
                            model.setup.sshfsInstalled && model.setup.sshfsVersion != nil
                                ? Color.primary
                                : Color.secondary
                        )
                }
                if model.setup.fuseTNeedsUpgrade, let version = model.setup.fuseTVersion {
                    Text(
                        localized(
                            "FUSE-T %@ 低于要求的 %@，请按 FUSE-T 文档卸载旧版本后重新安装。",
                            version,
                            DependencyInstallation.minimumFuseTVersion
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Button("重新检测") {
                    Task { await model.checkSetup() }
                }
            }

            Section {
                Button("打开日志文件夹") {
                    open(RemoteDrivePaths.logsDirectory)
                }
                Button("打开运行状态文件夹") {
                    open(RemoteDrivePaths.runDirectory)
                }
                Text(RemoteDrivePaths.logsDirectory.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Section {
                Button("恢复默认设置") {
                    confirmingReset = true
                }
                Text("只重置这里的偏好设置，不会改动已有连接。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .alert("恢复默认设置？", isPresented: $confirmingReset) {
            Button("取消", role: .cancel) {}
            Button("恢复", role: .destructive) { preferences.reset() }
        } message: {
            Text("新建连接的默认值和启动行为会回到初始状态。")
        }
    }

    private func open(_ url: URL) {
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        NSWorkspace.shared.open(url)
    }
}
