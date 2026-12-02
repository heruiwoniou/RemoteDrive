import AppKit
import RemoteDriveCore
import SwiftUI

// MARK: - First run

struct SetupView: View {
    @ObservedObject var model: AppModel

    private var isReady: Bool {
        model.setup.isReady(for: model.connections)
    }

    private var needsSSH: Bool {
        model.setup.requiresSSHDependencies(for: model.connections)
    }

    private var bothSSHDependenciesInstalled: Bool {
        model.setup.fuseTInstalled && model.setup.sshfsInstalled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("RemoteDrive 需要准备环境")
                .font(.title2).bold()

            if needsSSH {
                DependencyRow(
                    title: "FUSE-T",
                    detail: "无内核扩展的 FUSE 实现，安装到 /Library/Application Support/fuse-t",
                    isPresent: model.setup.fuseTInstalled,
                    installedVersion: model.setup.fuseTVersion,
                    minimumVersion: DependencyInstallation.minimumFuseTVersion,
                    needsUpgrade: model.setup.fuseTNeedsUpgrade,
                    install: model.fuseTInstall
                )
                DependencyRow(
                    title: "sshfs",
                    detail: "sshfs 由单独的上游安装器提供，应位于 /usr/local/bin/sshfs",
                    isPresent: model.setup.sshfsInstalled,
                    installedVersion: model.setup.sshfsVersion,
                    install: model.sshfsInstall,
                    isEnabled: model.setup.fuseTInstalled
                )
            }
            item(
                ok: model.setup.volumeReady,
                title: "RemoteDrive 磁盘映像",
                detail: "APFS sparsebundle，挂载后出现在 Finder 的「位置」中"
            )

            if let issue = model.setup.volumeIssue {
                Text(issue)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !isReady, needsSSH, !bothSSHDependenciesInstalled {
                Text("安装过程需要管理员密码，RemoteDrive 不会代你执行。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Link("打开 FUSE-T 下载页", destination: URL(string: "https://www.fuse-t.org")!)
            }

            HStack {
                Button("重新检测") {
                    Task { await model.checkSetup() }
                }
                if isReady {
                    Button("打开 RemoteDrive") { model.revealVolume() }
                    // The menu's 「环境准备…」 can show this page while the
                    // connections no longer need the SSH pair; "完成" is the way
                    // back to the connection list.
                    if model.setupRequested {
                        Button("完成") { model.setupRequested = false }
                    }
                } else if model.setup.canContinueWithoutSSHDependencies(
                    for: model.connections
                ) {
                    // WebDAV/FTP do not need FUSE-T or sshfs. A user who only
                    // wants those protocols must be able to add a connection
                    // instead of being trapped on the setup page.
                    Button("继续（无需 SSH）") {
                        model.setupDeferred = true
                        model.setupRequested = false
                    }
                }
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// `title` must stay a `LocalizedStringKey`: passing a `String` renders the
    /// Chinese key verbatim in the English UI (docs §5.29).
    private func item(
        ok: Bool,
        title: LocalizedStringKey,
        detail: LocalizedStringKey
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One prerequisite on the setup page: its state, plus the guided install
/// controls while it is missing.
private struct DependencyRow: View {
    let title: String
    let detail: String
    /// Presence comes from the detector's own flag (directory / executable),
    /// never from a version string: a missing receipt with a working install
    /// must not offer a reinstall, and a stale receipt without the files must
    /// not hide the button.
    let isPresent: Bool
    let installedVersion: String?
    var minimumVersion: String?
    var needsUpgrade = false
    @ObservedObject var install: DependencyInstallModel
    var isEnabled = true

    private var state: DependencyRowState {
        DependencyRowState(
            isPresent: isPresent,
            version: installedVersion,
            needsUpgrade: needsUpgrade,
            minimumVersion: minimumVersion
        )
    }

    private var isInstalled: Bool { state.isInstalled }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).fontWeight(.medium)
                Text(LocalizedStringKey(detail))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                status
            }
            Spacer()
        }
        .opacity(isEnabled ? 1 : 0.55)
    }

    private var iconName: String {
        if isInstalled && !needsUpgrade { return "checkmark.circle.fill" }
        if isInstalled { return "exclamationmark.triangle.fill" }
        return "exclamationmark.circle.fill"
    }

    private var iconColor: Color {
        if isInstalled && !needsUpgrade { return .green }
        return .orange
    }

    @ViewBuilder private var status: some View {
        switch state.status(phase: install.phase) {
        case .installed(let line):
            Text(line)
                .font(.caption)
                .foregroundStyle(.secondary)
        case let .upgradeNeeded(installed, minimum):
            VStack(alignment: .leading, spacing: 4) {
                Text(localized("已安装 %@（需要 %@ 或更高版本）", installed, minimum))
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(
                    localized(
                        "FUSE-T %@ 低于要求的 %@，请按 FUSE-T 文档卸载旧版本后重新安装。",
                        installed,
                        minimum
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        case .phase(let phase):
            phaseStatus(phase)
        }
    }

    /// The coordinator's own controls, shown only while the package is still
    /// missing: presence is handled above, so a stale phase cannot contradict
    /// the green checkmark.
    @ViewBuilder private func phaseStatus(_ phase: DependencyInstallModel.Phase) -> some View {
        switch phase {
        case .idle:
            if isEnabled {
                Button(localized("下载并安装 %@…", title)) { install.start() }
                    .controlSize(.small)
            } else {
                Text(localized("请先安装 FUSE-T"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .checking:
            spinner(localized("正在获取 %@ 的最新版本…", title))
        case .downloading(let value):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: value)
                    .frame(maxWidth: 260)
                HStack(spacing: 8) {
                    Text(localized("正在下载 %@…", title))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(localized("取消")) { install.cancel() }
                        .controlSize(.small)
                }
            }
        case .verifying:
            HStack(spacing: 8) {
                spinner(localized("正在校验安装包…"))
                Button(localized("取消")) { install.cancel() }
                    .controlSize(.small)
            }
        case .ready:
            VStack(alignment: .leading, spacing: 4) {
                Text(
                    localized(
                        "已下载 %@ %@（%@）",
                        title,
                        install.preparedVersion ?? "",
                        formattedSize
                    )
                )
                .font(.caption)
                if let signature = install.signatureDescription {
                    Text(signature)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button(localized("打开安装器…")) { install.openInstaller() }
                        .controlSize(.small)
                    Button(localized("取消")) { install.cancel() }
                        .controlSize(.small)
                }
            }
        case .waiting:
            VStack(alignment: .leading, spacing: 4) {
                spinner(localized("等待安装完成…"))
                Button(localized("取消")) { install.cancel() }
                    .controlSize(.small)
            }
        case .timedOut:
            VStack(alignment: .leading, spacing: 4) {
                Text(localized("安装未完成，请重新打开安装器或点「重新检测」。"))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(localized("重新打开安装器…")) { install.openInstaller() }
                        .controlSize(.small)
                    Button(localized("取消")) { install.cancel() }
                        .controlSize(.small)
                }
            }
        case .completed(let version):
            Text(localized("已安装 %@", version))
                .font(.caption)
                .foregroundStyle(.green)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button(localized("重试")) { install.retry() }
                    .controlSize(.small)
            }
        }
    }

    private func spinner(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var formattedSize: String {
        guard let bytes = install.preparedByteCount else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Host key confirmation

struct HostKeySheet: View {
    @ObservedObject var model: AppModel
    let prompt: HostKeyPrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("确认 \(prompt.connection.host) 的主机密钥")
                .font(.headline)
            Text("请与服务器管理员核对指纹。指纹不符可能意味着中间人攻击。")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(prompt.keys.enumerated()), id: \.offset) { _, key in
                    HStack(spacing: 8) {
                        Text(key.keyType)
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 150, alignment: .leading)
                        Text(key.fingerprint ?? "<invalid>")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))

            HStack {
                Spacer()
                Button("取消") { model.cancelHostKey(prompt: prompt) }
                    .keyboardShortcut(.cancelAction)
                Button("信任并连接") { model.trustHostKey(prompt: prompt) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

// MARK: - Password / passphrase prompt

struct SecretSheet: View {
    let prompt: SecretPrompt
    @State private var secret = ""
    @State private var save = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(prompt.connection.destination) 需要凭据")
                .font(.headline)
            Text(prompt.message)
                .font(.callout)
                .foregroundStyle(.secondary)
            SecureField("密码", text: $secret)
                .textFieldStyle(.roundedBorder)
                .onSubmit { finish() }
            Toggle("保存到钥匙串", isOn: $save)
            HStack {
                Spacer()
                Button("取消") { prompt.completion(nil, false) }
                    .keyboardShortcut(.cancelAction)
                Button("确定") { finish() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(secret.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func finish() {
        guard !secret.isEmpty else { return }
        prompt.completion(secret, save)
    }
}

// MARK: - Connection editor

struct ConnectionEditor: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let connection: Connection
    let isNew: Bool

    @State private var name = ""
    @State private var protocolKind: ConnectionProtocol = .ssh
    @State private var useSSHConfig = false
    @State private var sshAlias = ""
    @State private var sshConfigHosts: [String] = []
    @State private var resolvedConfig: SSHConfigHost?
    @State private var configErrorMessage: String?
    @State private var host = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var remotePath = "~/"
    @State private var authKind: ConnectionAuthKind = .agent
    @State private var keyPath = ""
    @State private var webdavSecure = true
    @State private var readOnly = false
    @State private var autoConnect = false
    @State private var password = ""
    @State private var savePassword = true
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(LocalizedStringKey(isNew ? "新建连接" : "编辑连接"))
                .font(.headline)
                .padding(20)

            Form {
                TextField("名称", text: $name, prompt: Text("例如 server-a"))

                Picker("协议", selection: $protocolKind) {
                    Text("SSH").tag(ConnectionProtocol.ssh)
                    Text("SFTP").tag(ConnectionProtocol.sftp)
                    Text("WebDAV").tag(ConnectionProtocol.webdav)
                    Text("FTP").tag(ConnectionProtocol.ftp)
                }

                if protocolKind.isNative {
                    TextField("主机", text: $host, prompt: Text("example.com"))
                    TextField("端口", text: $port)
                    if protocolKind == .webdav {
                        Toggle("使用 HTTPS", isOn: $webdavSecure)
                    }
                    TextField(
                        "路径",
                        text: $remotePath,
                        prompt: Text(protocolKind == .webdav ? "/dav" : "/pub")
                    )
                    TextField("用户名", text: $username)
                    SecureField("密码", text: $password)
                    // NetFS has no connect-time prompt for native protocols, so
                    // there is no way to use an unsaved credential. Hide the
                    // choice and always store it in the Keychain.
                    if protocolKind == .ftp {
                        Text("FTP 使用明文传输，请仅用于可信网络")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Picker("连接方式", selection: $useSSHConfig) {
                        Text("手动填写").tag(false)
                        Text("使用 ~/.ssh/config").tag(true)
                    }

                    if useSSHConfig {
                        HStack {
                            TextField(
                                "SSH 主机",
                                text: $sshAlias,
                                prompt: Text("~/.ssh/config 里的 Host 名，例如 dev")
                            )
                            Menu("选择…") {
                                if sshConfigHosts.isEmpty {
                                    Text("~/.ssh/config 里没有具体主机")
                                } else {
                                    ForEach(sshConfigHosts, id: \.self) { alias in
                                        Button(alias) { sshAlias = alias }
                                    }
                                }
                            }
                            .fixedSize()
                            .disabled(sshConfigHosts.isEmpty)
                        }

                        if let resolvedConfig {
                            Text("→ \(resolvedConfig.description)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if let configErrorMessage {
                            Text(configErrorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        Text("主机、端口、用户名、密钥和跳板机都取自 ~/.ssh/config。主机密钥由 ssh 用 ~/.ssh/known_hosts 校验：首次连接请先在终端运行 ssh \(sshAlias.isEmpty ? localized("<主机名>") : sshAlias) 确认。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        TextField("主机", text: $host, prompt: Text("example.com"))
                        TextField("端口", text: $port)
                        TextField("用户名", text: $username)
                    }

                    TextField("远端路径", text: $remotePath, prompt: Text("~/ 或 /home/me"))

                    if !useSSHConfig {
                        Picker("认证方式", selection: $authKind) {
                            Text("SSH agent").tag(ConnectionAuthKind.agent)
                            Text("私钥文件").tag(ConnectionAuthKind.key)
                            Text("密码").tag(ConnectionAuthKind.password)
                        }

                        if authKind == .key {
                            HStack {
                                TextField("私钥路径", text: $keyPath, prompt: Text("~/.ssh/id_ed25519"))
                                Button("选择…") { chooseKey() }
                            }
                        }

                        if authKind == .password || authKind == .key {
                            SecureField(
                                LocalizedStringKey(
                                    authKind == .password ? "密码" : "私钥口令（可选）"
                                ),
                                text: $password
                            )
                            Toggle("保存到钥匙串", isOn: $savePassword)
                        }
                    }
                }

                Toggle("只读挂载", isOn: $readOnly)
                    .disabled(protocolKind == .ftp)
                Toggle("启动时自动连接", isOn: $autoConnect)
            }
            .formStyle(.grouped)

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(LocalizedStringKey(isNew ? "添加" : "保存")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 520, height: 560)
        .onAppear(perform: load)
        .onChange(of: useSSHConfig) { enabled in
            // The editor can start in manual mode; load the alias list when
            // the user switches, otherwise the "选择…" menu stays empty.
            if enabled, sshConfigHosts.isEmpty {
                sshConfigHosts = SSHConfig.aliases()
            }
        }
        .onChange(of: protocolKind) { kind in
            // Keep the defaults plausible when the protocol changes: native
            // protocols use absolute paths and fixed ports (443 WebDAV,
            // 21 FTP), and FTP is always read-only.
            if kind.isNative {
                useSSHConfig = false
                // Native protocols have no connect-time prompt, so their
                // credential is always saved.
                savePassword = true
                switch kind {
                case .webdav:
                    if port == "22" || port == "21" { port = "443" }
                case .ftp:
                    readOnly = true
                    if port == "22" || port == "443" { port = "21" }
                default:
                    break
                }
                if remotePath == "~/" || remotePath.isEmpty { remotePath = "/" }
            } else {
                if port == "443" || port == "21" { port = "22" }
                if remotePath == "/" { remotePath = "~/" }
                // FTP forces read-only; leaving it must not leak the toggle
                // into an SSH connection that should default to writable.
                readOnly = false
            }
        }
        .task(id: sshAlias) {
            await resolveAliasIfNeeded()
        }
    }

    private func load() {
        name = connection.name
        protocolKind = connection.protocolKind
        useSSHConfig = connection.configAlias != nil
        sshAlias = connection.sshConfigAlias ?? ""
        host = connection.host
        port = String(connection.port)
        username = connection.username
        remotePath = connection.remotePath
        authKind = connection.auth.kind == .sshConfig ? .agent : connection.auth.kind
        keyPath = connection.auth.keyPath ?? ""
        webdavSecure = connection.webdavSecure
        readOnly = connection.protocolKind == .ftp ? true : connection.readOnly
        autoConnect = connection.autoConnect
        if useSSHConfig {
            sshConfigHosts = SSHConfig.aliases()
        }
    }

    /// Shows what ssh would actually use for the typed alias. Runs ssh -G off
    /// the main thread; the delay keeps typing from spawning a process per key.
    private func resolveAliasIfNeeded() async {
        guard useSSHConfig else {
            resolvedConfig = nil
            configErrorMessage = nil
            return
        }
        let alias = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty else {
            resolvedConfig = nil
            configErrorMessage = nil
            return
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard !Task.isCancelled else { return }

        let outcome: (SSHConfigHost?, String?) = await Task.detached {
            do {
                return (try SSHConfig.resolve(alias: alias), nil)
            } catch {
                return (nil, "\(error)")
            }
        }.value
        guard !Task.isCancelled, alias == sshAlias else { return }
        resolvedConfig = outcome.0
        configErrorMessage = outcome.1
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".ssh")
        if panel.runModal() == .OK, let url = panel.url {
            keyPath = url.path
        }
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        var updated = connection
        updated.name = trimmedName
        updated.protocolKind = protocolKind
        updated.remotePath = remotePath
        updated.readOnly = protocolKind == .ftp ? true : readOnly
        updated.autoConnect = autoConnect
        updated.updatedAt = Date()

        if protocolKind.isNative {
            guard let portValue = Int(port) else {
                errorMessage = localized("端口必须是数字")
                return
            }
            var path = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.isEmpty { path = "/" }

            updated.sshConfigAlias = nil
            updated.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.port = portValue
            updated.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.remotePath = path
            if protocolKind == .webdav {
                updated.webdavSecure = webdavSecure
            }
            updated.auth = .password
        } else if useSSHConfig {
            let alias = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard SSHConfig.isValidAlias(alias) else {
                errorMessage = SSHConfigError.invalidAlias(sshAlias).description
                return
            }
            // Fill in what ssh resolves so lists, logs and the saved JSON stay
            // meaningful even when ~/.ssh/config changes later.
            let resolved = try? SSHConfig.resolve(alias: alias)
            updated.sshConfigAlias = alias
            updated.host = resolved?.hostname ?? alias
            updated.port = resolved?.port ?? connection.port
            updated.username = resolved?.user ?? connection.username
            updated.auth = .sshConfig
            if updated.name.isEmpty {
                updated.name = alias
            }
        } else {
            guard let portValue = Int(port) else {
                errorMessage = localized("端口必须是数字")
                return
            }

            let auth: ConnectionAuth
            switch authKind {
            case .key:
                auth = .key(path: (keyPath as NSString).expandingTildeInPath)
            case .password:
                auth = .password
            case .keyboardInteractive:
                auth = .keyboardInteractive
            case .sshConfig, .agent:
                auth = .agent
            }

            updated.sshConfigAlias = nil
            updated.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.port = portValue
            updated.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.auth = auth
        }

        do {
            try updated.validate()
        } catch {
            errorMessage = "\(error)"
            return
        }

        // Native protocols cannot prompt at connect time, so their credential
        // is always saved (the editor hides the toggle for them).
        let shouldSavePassword = protocolKind.isNative ? true : savePassword

        if isNew {
            model.addConnection(
                updated,
                password: password.isEmpty ? nil : password,
                savePassword: shouldSavePassword
            )
        } else {
            model.updateConnection(
                updated,
                password: password.isEmpty ? nil : password,
                savePassword: shouldSavePassword
            )
        }
        dismiss()
    }
}
