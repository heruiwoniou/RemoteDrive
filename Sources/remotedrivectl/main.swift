import Darwin
import Dispatch
import Foundation
import RemoteDriveCore

// MARK: - Output helpers

func emit(_ text: String = "") {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

func emitError(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

// MARK: - Argument parsing

struct ParsedArguments {
    var values: [String: String] = [:]
    var flags: Set<String> = []
    var positional: [String] = []

    func value(_ name: String) -> String? {
        values[name]
    }

    func required(_ name: String) throws -> String {
        guard let value = values[name], !value.isEmpty else {
            throw ArgumentError.missingRequired(name)
        }
        return value
    }
}

enum ArgumentError: Error, CustomStringConvertible {
    case missingRequired(String)
    case missingValue(String)
    case unknownOption(String)

    var description: String {
        switch self {
        case .missingRequired(let name): return "缺少参数 --\(name)"
        case .missingValue(let name): return "参数 --\(name) 缺少值"
        case .unknownOption(let name): return "未知参数 --\(name)"
        }
    }
}

func parseArguments(
    _ input: [String],
    valueOptions: Set<String>,
    flagOptions: Set<String>
) throws -> ParsedArguments {
    var result = ParsedArguments()
    var index = 0
    while index < input.count {
        let argument = input[index]
        if argument.hasPrefix("--") {
            let body = String(argument.dropFirst(2))
            if let equals = body.firstIndex(of: "=") {
                let name = String(body[..<equals])
                let value = String(body[body.index(after: equals)...])
                guard valueOptions.contains(name) else {
                    throw ArgumentError.unknownOption(name)
                }
                result.values[name] = value
            } else if valueOptions.contains(body) {
                guard index + 1 < input.count else {
                    throw ArgumentError.missingValue(body)
                }
                result.values[body] = input[index + 1]
                index += 1
            } else if flagOptions.contains(body) {
                result.flags.insert(body)
            } else {
                throw ArgumentError.unknownOption(body)
            }
        } else {
            result.positional.append(argument)
        }
        index += 1
    }
    return result
}

func parseBool(_ value: String) -> Bool? {
    switch value.lowercased() {
    case "true", "yes", "1": return true
    case "false", "no", "0": return false
    default: return nil
    }
}

// MARK: - CLI

struct CLI {
    let arguments: [String]

    func run() -> Int32 {
        guard let command = arguments.first else {
            printUsage()
            return 2
        }
        do {
            switch command {
            case "help", "--help", "-h":
                printUsage()
                return 0
            case "doctor":
                return try runDoctor()
            case "selftest":
                return runSelfTest()
            case "name":
                return runName(Array(arguments.dropFirst()))
            case "hostkey":
                return try runHostKey(Array(arguments.dropFirst()))
            case "sparsebundle":
                return try runSparsebundle(Array(arguments.dropFirst()))
            case "mount":
                return try runMount(Array(arguments.dropFirst()))
            case "ssh-hosts":
                return try runSSHHosts(Array(arguments.dropFirst()))
            case "cleanup":
                runCleanup()
                return 0
            case "list":
                return try runList()
            case "unmount":
                return try runUnmount(Array(arguments.dropFirst()))
            default:
                emitError("未知命令: \(command)")
                printUsage()
                return 2
            }
        } catch {
            emitError("错误: \(error)")
            return 1
        }
    }

    private func printUsage() {
        emit(
            """
            remotedrivectl — RemoteDrive Phase 1 CLI

            用法:
              remotedrivectl <command> [options]

            命令:
              doctor
                  检查 FUSE-T、sshfs、sparsebundle 和挂载状态。

              selftest
                  运行纯逻辑自检（名称规则、known_hosts、askpass、存储、挂载表）。

              name <raw>
                  打印 sanitize 后的连接名。

              hostkey scan --host H [--port P] [--timeout S]
                  扫描并打印主机密钥指纹。

              hostkey trust --host H [--port P] [--type T]
                  扫描并将主机密钥写入应用自己的 known_hosts。

              sparsebundle status|create|attach|detach
                  管理 RemoteDrive sparsebundle。

              mount --name N --host H --user U --path P
                    [--port P] [--key PATH] [--protocol ssh|sftp|webdav|ftp] [--trust-host-key]
                    [--read-only] [--no-reconnect] [--askpass-from-env VAR]
                    [--webdav-secure true|false] [--password-env VAR]
                  建立 ControlMaster、预检远端路径并挂载 sshfs。
                  默认使用 SSH agent；--key 指定私钥。
                  --protocol 选择协议：ssh（默认）、sftp、webdav 或 ftp。
                  WebDAV 用 --webdav-secure（默认 true）选择 https；FTP 固定只读
                  （明文传输，仅用于可信网络）。两种原生协议的凭据都从
                  --password-env 指定的环境变量读取，不经过命令行参数。

              mount --name N --ssh-config ALIAS --path P [options]
                  用 ~/.ssh/config 里的主机别名连接：主机、端口、用户、密钥、
                  ProxyJump 都取自配置文件，主机密钥用 ~/.ssh/known_hosts 校验。
                  前后台行为同上。

              ssh-hosts
                  列出 ~/.ssh/config（含 Include）里的主机别名及其解析结果。
                  前台运行，Ctrl-C 或 SIGTERM 时清理。

              cleanup
                  清理崩溃/强退后残留的挂载、socket 与状态文件。

              list
                  列出正在运行的连接。

              unmount <name>
                  卸载指定连接并清理 ControlMaster。
            """
        )
    }

    // MARK: doctor

    private func runDoctor() throws -> Int32 {
        let fm = FileManager.default
        emit("RemoteDrive doctor")
        emit("  macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        emit("  appSupport: \(RemoteDrivePaths.appSupport.path)")
        emit("  sparsebundle: \(RemoteDrivePaths.sparsebundle.path) [\(fm.fileExists(atPath: RemoteDrivePaths.sparsebundle.path) ? "exists" : "missing")]")
        emit("  volume: \(RemoteDrivePaths.volumeRoot.path) [\(SparsebundleManager().isAttached() ? "mounted" : "not mounted")]")
        emit("  sshfs: \(RemoteDrivePaths.sshfs) [\(fm.isExecutableFile(atPath: RemoteDrivePaths.sshfs) ? "executable" : "missing")]")
        if fm.isExecutableFile(atPath: RemoteDrivePaths.sshfs),
           let version = try? ProcessRunner.run(
               executable: RemoteDrivePaths.sshfs,
               arguments: ["-V"],
               timeout: 10
           ) {
            let text = version.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                emit("    \(text.replacingOccurrences(of: "\n", with: "\n    "))")
            }
        }
        emit("  FUSE-T: /Library/Application Support/fuse-t [\(fm.fileExists(atPath: "/Library/Application Support/fuse-t") ? "exists" : "missing")]")
        emit("  ssh: \(RemoteDrivePaths.ssh) [\(fm.isExecutableFile(atPath: RemoteDrivePaths.ssh) ? "executable" : "missing")]")
        emit("  known_hosts: \(RemoteDrivePaths.knownHosts.path) [\(fm.fileExists(atPath: RemoteDrivePaths.knownHosts.path) ? "exists" : "missing")]")

        let mounts = MountTable.entries().filter {
            MountTable.standardizedPath($0.mountPoint)
                .hasPrefix(MountTable.standardizedPath(RemoteDrivePaths.volumeRoot.path) + "/")
        }
        emit("  RemoteDrive sub-mounts: \(mounts.count)")
        for mount in mounts {
            emit("    \(mount.mountPoint) ← \(mount.mountedFrom) [\(mount.fileSystemType)]")
        }
        return 0
    }

    // MARK: name

    private func runName(_ args: [String]) -> Int32 {
        let raw = args.joined(separator: " ")
        emit(ConnectionName.sanitize(raw))
        return 0
    }

    // MARK: selftest

    private func runSelfTest() -> Int32 {
        var failures: [String] = []

        func check(_ condition: Bool, _ message: String) {
            if !condition {
                failures.append(message)
            }
        }

        check(
            ConnectionName.sanitize("server/web:1") == "server-web-1",
            "sanitize slash/colon"
        )
        check(
            ConnectionName.sanitize("  ..foo..  ") == "foo",
            "sanitize dots/whitespace"
        )
        check(
            ConnectionName.sanitize("") == "Connection",
            "sanitize empty"
        )
        check(
            ConnectionName.sanitize(".") == "Connection",
            "sanitize dot"
        )
        check(
            ConnectionName.sanitize(String(repeating: "a", count: 200)).count <= ConnectionName.maxLength,
            "sanitize max length"
        )
        check(
            ConnectionName.unique("server", existing: ["Server"]) == "server (2)",
            "unique case-insensitive"
        )

        let sampleKeyscan = """
        # localhost:22 SSH-2.0-OpenSSH
        localhost ssh-ed25519 AAAA
        [example.com]:2222 ssh-rsa BBBB
        """
        let parsed = KnownHosts.parseKeyscan(sampleKeyscan, host: "localhost", port: 22)
        check(parsed.count == 1, "parse keyscan count")
        check(parsed.first?.keyType == "ssh-ed25519", "parse keyscan type")
        check(parsed.first?.knownHostsHost == "localhost", "known_hosts host default port")
        check(parsed.first?.fingerprint != nil, "fingerprint")
        check(
            KnownHosts.lookup(
                keyType: "ssh-ed25519",
                host: "localhost",
                port: 22,
                in: parsed
            ) != nil,
            "known_hosts lookup"
        )
        let parsedFile = KnownHosts.parseFile(
            "localhost ssh-ed25519 AAAA\n[example.com]:2222 ssh-rsa BBBB\n"
        )
        check(parsedFile.count == 2, "parse known_hosts file")
        check(
            parsedFile.contains {
                $0.host == "example.com" && $0.port == 2222
            },
            "parse non-default port"
        )

        do {
            let request = AskpassRequest(token: "token-1", prompt: "Password: 你好")
            let encoded = try AskpassProtocol.encodeRequest(request)
            let decoded = try AskpassProtocol.decodeRequest(encoded)
            check(decoded == request, "askpass request round-trip")

            let response = AskpassResponse(status: .ok, secret: "s3cret")
            let encodedResponse = try AskpassProtocol.encodeResponse(response)
            let decodedResponse = try AskpassProtocol.decodeResponse(encodedResponse)
            check(decodedResponse == response, "askpass response round-trip")

            let socketPath = FileManager.default.temporaryDirectory
                .appendingPathComponent("rd-selftest-askpass.sock").path
            let server = AskpassServer(socketPath: socketPath, token: "t") { _ in
                AskpassResponse(status: .ok, secret: "x")
            }
            do {
                try server.start()
                check(
                    FileManager.default.fileExists(atPath: socketPath),
                    "askpass server socket created"
                )
                server.stop()
                check(
                    !FileManager.default.fileExists(atPath: socketPath),
                    "askpass server socket removed"
                )
            } catch {
                failures.append("askpass server lifecycle: \(error)")
            }

            do {
                _ = try AskpassProtocol.decodeRequest(encoded.prefix(5))
                failures.append("askpass truncated should throw")
            } catch {
                // expected
            }
        } catch {
            failures.append("askpass round-trip threw: \(error)")
        }

        do {
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("remotedrive-selftest-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: temp,
                withIntermediateDirectories: true
            )
            defer { try? FileManager.default.removeItem(at: temp) }

            let store = ConnectionStore(fileURL: temp.appendingPathComponent("connections.json"))
            let connection = Connection(
                name: "server/web",
                host: "example.com",
                username: "alice",
                remotePath: "/srv/data",
                auth: .agent
            )
            let added = try store.add(connection)
            check(added.name == "server-web", "store sanitizes name")
            let loaded = try store.load()
            check(loaded.count == 1, "store load")
            check(loaded.first?.id == added.id, "store id")
            let attributes = try FileManager.default.attributesOfItem(
                atPath: store.fileURL.path
            )
            let permissions = attributes[.posixPermissions] as? NSNumber
            check(permissions?.intValue == 0o600, "store file permissions")

            var updated = added
            updated.name = "renamed"
            _ = try store.update(updated)
            check(try store.load().first?.name == "renamed", "store update")

            try store.remove(id: updated.id)
            check(try store.load().isEmpty, "store remove")
        } catch {
            failures.append("connection store threw: \(error)")
        }

        check(!MountTable.entries().isEmpty, "mount table not empty")
        check(MountTable.isMounted("/"), "root is mounted")

        if failures.isEmpty {
            emit("SELFTEST OK")
            return 0
        }
        emitError("SELFTEST FAILED (\(failures.count))")
        for failure in failures {
            emitError("  - \(failure)")
        }
        return 1
    }

    // MARK: hostkey

    private func runHostKey(_ args: [String]) throws -> Int32 {
        guard let subcommand = args.first else {
            emitError("用法: remotedrivectl hostkey scan|trust --host H [--port P]")
            return 2
        }
        let parsed = try parseArguments(
            Array(args.dropFirst()),
            valueOptions: ["host", "port", "timeout", "type"],
            flagOptions: []
        )
        let host = try parsed.required("host")
        let port = Int(parsed.value("port") ?? "22") ?? 22
        let timeout = Int(parsed.value("timeout") ?? "5") ?? 5
        let store = HostKeyStore()

        switch subcommand {
        case "scan":
            var keys = try store.scan(host: host, port: port, timeout: timeout)
            if let type = parsed.value("type") {
                keys = keys.filter { $0.keyType == type }
                guard !keys.isEmpty else {
                    emitError("没有找到类型为 \(type) 的主机密钥")
                    return 1
                }
            }
            emit("主机密钥 \(host):\(port)")
            for key in keys {
                emit("  \(key.keyType)  \(key.fingerprint ?? "<invalid>")")
            }
            return 0
        case "trust":
            var keys = try store.scan(host: host, port: port, timeout: timeout)
            if let type = parsed.value("type") {
                keys = keys.filter { $0.keyType == type }
                guard !keys.isEmpty else {
                    emitError("没有找到类型为 \(type) 的主机密钥")
                    return 1
                }
            }
            let known = try store.load()
            var newKeys: [HostKey] = []
            for key in keys {
                if let existing = KnownHosts.lookup(
                    keyType: key.keyType,
                    host: host,
                    port: port,
                    in: known
                ) {
                    if existing.base64Key != key.base64Key {
                        throw HostKeyError.changed(old: existing, new: key)
                    }
                } else {
                    newKeys.append(key)
                }
            }
            try store.append(newKeys)
            let existingCount = keys.count - newKeys.count
            if newKeys.isEmpty {
                emit("\(host):\(port) 的 \(existingCount) 个主机密钥已信任，无需更新")
            } else {
                emit("已信任 \(host):\(port)：新增 \(newKeys.count) 个，已存在 \(existingCount) 个")
                for key in newKeys {
                    emit("  \(key.keyType)  \(key.fingerprint ?? "<invalid>")")
                }
            }
            return 0
        default:
            emitError("未知 hostkey 子命令: \(subcommand)")
            return 2
        }
    }

    // MARK: sparsebundle

    private func runSparsebundle(_ args: [String]) throws -> Int32 {
        guard let subcommand = args.first else {
            emitError("用法: remotedrivectl sparsebundle status|create|attach|detach")
            return 2
        }
        let manager = SparsebundleManager()
        let fm = FileManager.default

        switch subcommand {
        case "status":
            emit("image: \(manager.imageURL.path)")
            emit("exists: \(fm.fileExists(atPath: manager.imageURL.path))")
            emit("volume: \(manager.volumeURL.path)")
            emit("attached: \(manager.isAttached())")
            return 0
        case "create":
            try manager.createIfNeeded()
            emit("created: \(manager.imageURL.path)")
            return 0
        case "attach":
            try manager.attach()
            emit("attached: \(manager.volumeURL.path)")
            return 0
        case "detach":
            try manager.detach()
            emit("detached: \(manager.volumeURL.path)")
            return 0
        default:
            emitError("未知 sparsebundle 子命令: \(subcommand)")
            return 2
        }
    }

    // MARK: ssh-hosts

    private func runSSHHosts(_ args: [String]) throws -> Int32 {
        guard args.isEmpty else {
            emitError("用法: remotedrivectl ssh-hosts")
            return 2
        }
        let aliases = SSHConfig.aliases()
        guard !aliases.isEmpty else {
            emit("\(SSHConfig.userConfigURL.path) 中没有具体主机别名")
            return 0
        }
        for alias in aliases {
            if let host = try? SSHConfig.resolve(alias: alias) {
                emit("\(alias)\t\(host.description)")
            } else {
                emit("\(alias)\t<无法解析>")
            }
        }
        return 0
    }

    // MARK: mount

    private func runMount(_ args: [String]) throws -> Int32 {
        let parsed = try parseArguments(
            args,
            valueOptions: [
                "name", "host", "port", "user", "path", "key", "ssh-config",
                "protocol", "timeout", "server-alive-interval", "askpass-from-env",
                "webdav-secure", "password-env"
            ],
            flagOptions: ["trust-host-key", "read-only", "no-reconnect"]
        )
        let rawName = try parsed.required("name")
        let remotePath = try parsed.required("path")
        let name = ConnectionName.sanitize(rawName)
        let readOnly = parsed.flags.contains("read-only")
        let reconnect = !parsed.flags.contains("no-reconnect")
        let timeout = Double(parsed.value("timeout") ?? "10") ?? 10
        let serverAliveInterval = Int(parsed.value("server-alive-interval") ?? "15") ?? 15
        let protocolName = parsed.value("protocol") ?? "ssh"
        guard let protocolKind = ConnectionProtocol(rawValue: protocolName) else {
            emitError("--protocol 只支持 ssh、sftp、webdav 或 ftp")
            return 2
        }

        var webdavSecure = true
        if let rawSecure = parsed.value("webdav-secure") {
            guard protocolKind == .webdav else {
                emitError("--webdav-secure 只适用于 webdav")
                return 2
            }
            guard let value = parseBool(rawSecure) else {
                emitError("--webdav-secure 只接受 true 或 false")
                return 2
            }
            webdavSecure = value
        }

        let connection: Connection
        if protocolKind.isNative {
            guard parsed.value("ssh-config") == nil, parsed.value("key") == nil else {
                emitError("\(protocolKind.rawValue) 不支持 --ssh-config 或 --key")
                return 2
            }
            if protocolKind == .ftp {
                // Host-key trust and the askpass helper are SSH-only; an FTP
                // secret comes from --password-env.
                guard !parsed.flags.contains("trust-host-key"),
                      parsed.value("askpass-from-env") == nil else {
                    emitError("ftp 不支持 --trust-host-key 或 --askpass-from-env")
                    return 2
                }
            }
            let host = try parsed.required("host")
            let username = try parsed.required("user")
            let defaultPort: Int
            switch protocolKind {
            case .ftp: defaultPort = 21
            case .webdav: defaultPort = webdavSecure ? 443 : 80
            default: defaultPort = 22
            }
            let port = Int(parsed.value("port") ?? "\(defaultPort)") ?? defaultPort
            connection = Connection(
                name: name,
                host: host,
                port: port,
                username: username,
                remotePath: remotePath,
                auth: .password,
                protocolKind: protocolKind,
                webdavSecure: webdavSecure,
                // FTP is read-only by construction; validation rejects a
                // writable FTP connection.
                readOnly: protocolKind == .ftp ? true : readOnly,
                reconnect: reconnect,
                serverAliveInterval: serverAliveInterval
            )
        } else if let alias = parsed.value("ssh-config"), !alias.isEmpty {
            if parsed.value("host") != nil || parsed.value("user") != nil {
                emitError("--ssh-config 与 --host/--user 不能同时使用")
                return 2
            }
            let resolved = try? SSHConfig.resolve(alias: alias)
            connection = Connection(
                name: name,
                host: resolved?.hostname ?? alias,
                sshConfigAlias: alias,
                port: resolved?.port ?? 22,
                username: resolved?.user ?? NSUserName(),
                remotePath: remotePath,
                auth: .sshConfig,
                protocolKind: protocolKind,
                readOnly: readOnly,
                reconnect: reconnect,
                serverAliveInterval: serverAliveInterval
            )
        } else {
            let host = try parsed.required("host")
            let username = try parsed.required("user")
            let port = Int(parsed.value("port") ?? "22") ?? 22
            let auth: ConnectionAuth
            if let keyPath = parsed.value("key"), !keyPath.isEmpty {
                auth = .key(path: (keyPath as NSString).expandingTildeInPath)
            } else {
                auth = .agent
            }
            connection = Connection(
                name: name,
                host: host,
                port: port,
                username: username,
                remotePath: remotePath,
                auth: auth,
                protocolKind: protocolKind,
                readOnly: readOnly,
                reconnect: reconnect,
                serverAliveInterval: serverAliveInterval
            )
        }
        let engine = MountEngine(connection: connection)
        if let envName = parsed.value("password-env") {
            // Native credentials come from the environment, never argv: the
            // secret must not show up in `ps` or a shell history.
            engine.secretLookup = { _ in
                guard let secret = ProcessInfo.processInfo.environment[envName],
                      !secret.isEmpty
                else { return nil }
                return secret
            }
        }
        if let envName = parsed.value("askpass-from-env") {
            // Test hook: answer ssh prompts (password or key passphrase) from
            // an environment variable. The app instead asks Keychain/UI.
            engine.secretProvider = { _ in
                if let secret = ProcessInfo.processInfo.environment[envName] {
                    return AskpassResponse(status: .ok, secret: secret)
                }
                return AskpassResponse(status: .cancelled)
            }
        }
        do {
            let outcome = try engine.mount(
                trustNewHostKey: parsed.flags.contains("trust-host-key"),
                mountTimeout: timeout,
                progress: { stage in
                    switch stage {
                    case .volume:
                        emit("==> sparsebundle")
                        emit("    \(RemoteDrivePaths.volumeRoot.path) ready")
                    case .hostKey:
                        emit("==> host key")
                    case .connecting:
                        if connection.protocolKind.isNative {
                            emit(connection.protocolKind == .ftp ? "==> FTP" : "==> WebDAV")
                            emit("    \(connection.displayDestination)")
                        } else {
                            emit("==> SSH ControlMaster")
                            emit("    \(RemoteDrivePaths.masterSocket(for: name).path)")
                        }
                    case .remotePath:
                        emit("==> remote path")
                        emit("    \(remotePath) OK")
                    case .mounting:
                        if connection.protocolKind == .ftp {
                            emit("==> FTP mount")
                        } else if connection.protocolKind == .webdav {
                            emit("==> WebDAV mount")
                        } else {
                            emit("==> sshfs")
                        }
                    }
                }
            )
            emit("MOUNTED \(outcome.mountPoint)")
            emit("  name: \(name)")
            if let pid = outcome.sshfsPID {
                emit("  sshfs pid: \(pid)")
            }
            if let socketPath = outcome.socketPath {
                emit("  control socket: \(socketPath)")
            }
            let logURL: URL
            switch connection.protocolKind {
            case .ssh, .sftp:
                logURL = RemoteDrivePaths.sshfsLog(for: name)
            case .webdav:
                logURL = RemoteDrivePaths.webdavLog(for: name)
            case .ftp:
                logURL = RemoteDrivePaths.ftpLog(for: name)
            }
            emit("  log: \(logURL.path)")
            emit("按 Ctrl-C 断开。")
            runSupervisor(engine: engine, state: outcome.state)
        } catch let error as MountEngineError {
            if case .trustRequired(let keys) = error {
                emitError("主机密钥未信任：")
                for key in keys {
                    emitError("  \(key.keyType)  \(key.fingerprint ?? "<invalid>")")
                }
                emitError("确认指纹后，用 --trust-host-key 重试，或先运行 hostkey trust。")
            } else {
                emitError("错误: \(error.description)")
            }
            return 1
        }
    }

    private func runSupervisor(
        engine: MountEngine,
        state: RunState
    ) -> Never {
        let supervisor = Supervisor(engine: engine, state: state)
        let queue = DispatchQueue(label: "com.remotedrive.cli.signals")
        for signalNumber in [SIGINT, SIGTERM, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(
                signal: signalNumber,
                queue: queue
            )
            source.setEventHandler {
                supervisor.cleanup()
                exit(0)
            }
            source.resume()
            SignalTrap.shared.sources.append(source)
        }

        DispatchQueue.global().async {
            let status = engine.waitUntilExit() ?? 0
            supervisor.cleanup()
            exit(status == 0 ? 0 : 1)
        }
        dispatchMain()
    }

    // MARK: cleanup

    private func runCleanup() {
        let report = StaleStateReconciler.reconcile()
        if report.removedStates.isEmpty && report.unmounted.isEmpty && report.failures.isEmpty {
            emit("没有需要清理的残留状态。")
            return
        }
        for name in report.removedStates {
            emit("removed state: \(name)")
        }
        for path in report.unmounted {
            emit("unmounted: \(path)")
        }
        for name in report.kept {
            emit("kept running: \(name)")
        }
        for failure in report.failures {
            emitError(failure)
        }
    }

    // MARK: list

    private func runList() throws -> Int32 {
        let states = try RunStateStore.loadAll()
        if states.isEmpty {
            emit("没有正在运行的连接。")
        } else {
            for state in states.sorted(by: { $0.name < $1.name }) {
                let mounted = MountTable.isMounted(state.mountPoint)
                let running: Bool
                if let pid = state.sshfsPID {
                    running = CleanupService.isProcessRunning(pid)
                } else {
                    // Native mounts have no app-owned process; the mount table
                    // is the liveness signal.
                    running = mounted
                }
                emit(
                    "\(state.name)\t\(mounted ? "mounted" : "not-mounted")\t"
                        + "pid=\(state.sshfsPID.map(String.init) ?? "-")\t"
                        + "\(running ? "alive" : "exited")\t\(state.mountPoint)"
                )
            }
        }

        let knownPaths = Set(states.map { MountTable.standardizedPath($0.mountPoint) })
        let orphans = MountTable.entries().filter { entry in
            let path = MountTable.standardizedPath(entry.mountPoint)
            return path.hasPrefix(MountTable.standardizedPath(RemoteDrivePaths.volumeRoot.path) + "/")
                && !knownPaths.contains(path)
        }
        for orphan in orphans {
            emit("(orphan)\t\(orphan.mountPoint)\t← \(orphan.mountedFrom)")
        }
        return 0
    }

    // MARK: unmount

    private func runUnmount(_ args: [String]) throws -> Int32 {
        guard let rawName = args.first else {
            emitError("用法: remotedrivectl unmount <name>")
            return 2
        }
        let name = ConnectionName.sanitize(rawName)
        let mountPoint = RemoteDrivePaths.mountPoint(for: name).path

        if let state = try RunStateStore.load(name: name) {
            emit("==> disconnecting \(state.name)")
            if let pid = state.sshfsPID {
                emit("    SIGTERM sshfs \(pid)")
                _ = CleanupService.terminateSSHFS(pid: pid)
            }
            CleanupService.terminateHelper(volname: state.name)
            if MountTable.isMounted(state.mountPoint) {
                emit("    umount -f \(state.mountPoint)")
                _ = CleanupService.forceUnmount(state.mountPoint)
                _ = CleanupService.waitForUnmount(state.mountPoint, timeout: 5)
            }
            if let socketPath = state.socketPath {
                _ = try? ProcessRunner.run(
                    executable: RemoteDrivePaths.ssh,
                    arguments: [
                        "-S", socketPath,
                        "-O", "exit",
                        state.destination
                    ],
                    timeout: 10
                )
                try? FileManager.default.removeItem(atPath: socketPath)
            }
            if let supervisorPID = state.supervisorPID,
               CleanupService.isProcessRunning(supervisorPID) {
                _ = CleanupService.terminate(
                    pid: supervisorPID,
                    signal: SIGTERM,
                    wait: 2
                )
            }
            RunStateStore.remove(name: name)
            CleanupService.removeMountPointIfEmpty(mountPoint)
            emit("DISCONNECTED \(state.name)")
            return 0
        }

        if MountTable.isMounted(mountPoint) {
            emit("==> no state file; force unmounting \(mountPoint)")
            _ = CleanupService.forceUnmount(mountPoint)
            _ = CleanupService.waitForUnmount(mountPoint, timeout: 5)
            CleanupService.removeMountPointIfEmpty(mountPoint)
            emit("DISCONNECTED \(name)")
            return 0
        }

        emit("\(name) 没有在运行。")
        return 0
    }
}

// MARK: - Supervisor

final class SignalTrap {
    static let shared = SignalTrap()
    var sources: [DispatchSourceSignal] = []
    private init() {}
}

final class Supervisor {
    private let engine: MountEngine
    private let state: RunState
    private let lock = NSLock()
    private var cleaned = false

    init(engine: MountEngine, state: RunState) {
        self.engine = engine
        self.state = state
    }

    func cleanup() {
        // Hold the lock for the whole cleanup: a second caller (signal handler
        // vs. sshfs exit) must wait rather than exit the process mid-unmount.
        lock.lock()
        defer { lock.unlock() }
        guard !cleaned else { return }
        cleaned = true

        emit("==> disconnecting \(state.name)")
        engine.unmount()
        emit("DISCONNECTED \(state.name)")
    }
}

exit(CLI(arguments: Array(CommandLine.arguments.dropFirst())).run())
