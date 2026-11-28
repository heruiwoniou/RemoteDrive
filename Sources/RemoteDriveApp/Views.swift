import AppKit
import RemoteDriveCore
import SwiftUI

// MARK: - First run

struct SetupView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("RemoteDrive 需要准备环境")
                .font(.title2).bold()

            item(
                ok: model.setup.fuseTInstalled,
                title: "FUSE-T",
                detail: "无内核扩展的 FUSE 实现，安装到 /Library/Application Support/fuse-t"
            )
            item(
                ok: model.setup.sshfsInstalled,
                title: "sshfs",
                detail: "FUSE-T 附带的 sshfs，应位于 /usr/local/bin/sshfs"
            )
            item(
                ok: model.setup.volumeReady,
                title: "RemoteDrive 磁盘映像",
                detail: "APFS sparsebundle，挂载后出现在 Finder 的「位置」中"
            )

            if !model.setup.isReady {
                Text("安装 FUSE-T 后回到这里点「重新检测」。安装过程需要管理员密码，RemoteDrive 不会代你执行。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Link("打开 FUSE-T 下载页", destination: URL(string: "https://www.fuse-t.org")!)
            }

            HStack {
                Button("重新检测") {
                    Task { await model.checkSetup() }
                }
                if model.setup.isReady {
                    Button("打开 RemoteDrive") { model.revealVolume() }
                }
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func item(ok: Bool, title: String, detail: String) -> some View {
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
    @State private var host = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var remotePath = "/"
    @State private var authKind: ConnectionAuthKind = .agent
    @State private var keyPath = ""
    @State private var readOnly = false
    @State private var autoConnect = false
    @State private var password = ""
    @State private var savePassword = true
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "新建连接" : "编辑连接")
                .font(.headline)
                .padding(20)

            Form {
                TextField("名称", text: $name, prompt: Text("例如 server-a"))
                TextField("主机", text: $host, prompt: Text("example.com"))
                TextField("端口", text: $port)
                TextField("用户名", text: $username)
                TextField("远端路径", text: $remotePath, prompt: Text("/home/me"))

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
                        authKind == .password ? "密码" : "私钥口令（可选）",
                        text: $password
                    )
                    Toggle("保存到钥匙串", isOn: $savePassword)
                }

                Toggle("只读挂载", isOn: $readOnly)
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
                Button(isNew ? "添加" : "保存") { save() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 520, height: 520)
        .onAppear(perform: load)
    }

    private func load() {
        name = connection.name
        host = connection.host
        port = String(connection.port)
        username = connection.username
        remotePath = connection.remotePath
        authKind = connection.auth.kind
        keyPath = connection.auth.keyPath ?? ""
        readOnly = connection.readOnly
        autoConnect = connection.autoConnect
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
        guard let portValue = Int(port) else {
            errorMessage = "端口必须是数字"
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
        case .agent:
            auth = .agent
        }

        var updated = connection
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.port = portValue
        updated.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.remotePath = remotePath
        updated.auth = auth
        updated.readOnly = readOnly
        updated.autoConnect = autoConnect
        updated.updatedAt = Date()

        do {
            try updated.validate()
        } catch {
            errorMessage = "\(error)"
            return
        }

        if isNew {
            model.addConnection(updated)
        } else {
            model.updateConnection(
                updated,
                password: password.isEmpty ? nil : password,
                savePassword: savePassword
            )
        }
        dismiss()
    }
}
