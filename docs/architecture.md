# RemoteDrive 架构设计

> 目标：在 macOS 上提供一个菜单栏应用，把所有 SSH/SFTP 远端目录挂载到 Finder 中一个名为 **RemoteDrive** 的位置下。Finder 侧边栏只能看到 `RemoteDrive` 一个卷，所有连接以子目录形式出现。

## 1. 产品约束

- 安装后，Finder 侧边栏「位置」中必须出现 `RemoteDrive`。
- 所有连接必须位于 `/Volumes/RemoteDrive/<连接名>`。
- 连接子目录不能作为独立卷出现在 Finder 侧边栏。
- 支持密码、SSH key、keyboard-interactive 认证；密码存入 Keychain。
- 支持断线重连、睡眠唤醒、登录自启动。
- 应用不能上 Mac App Store（需要启动外部 `sshfs`、挂载卷、非沙盒）。
- 目标系统：macOS 13+（`SMAppService`）；优先 arm64，Intel 视 FUSE-T 支持情况。

## 2. 关键决策

| 决策 | 选择 | 理由 |
|---|---|---|
| Finder 中的卷 | APFS sparsebundle，卷名 `RemoteDrive` | 普通用户可创建/挂载；自动出现在 Finder Locations；无需 root；Phase 0 已验证 |
| 子挂载 | sshfs + `-o nobrowse` | 子挂载不进入 Finder Locations；Finder 可正常浏览 |
| FUSE 后端 | FUSE-T 1.2.9（MVP） | kext-free、安装相对简单；Phase 0 已验证 |
| 认证方式 | SSH ControlMaster 预认证 + sshfs 复用 | FUSE-T sshfs 在认证失败/坏路径时会卡死；ControlMaster 可干净失败 |
| 运行时权限 | 无 root | sparsebundle 和 FUSE-T NFS 挂载都是用户级；只有安装 FUSE-T 需要管理员 |
| 沙盒 | 关闭 | 沙盒无法启动 `/usr/local/bin/sshfs` 和挂载卷 |
| 分发 | Developer ID + 公证，站外分发 | 非沙盒；App Store 不允许 |
| File Provider | 不采用 | 复制模型、无 POSIX 挂载、无 shell，和 SFTP 语义不匹配 |
| FSKit | 后续演进 | macOS 15.4+ 的用户态文件系统；可替代 FUSE-T + sparsebundle，但工作量大 |

## 3. 总体架构

```text
Finder
└── Locations
    └── RemoteDrive                    ← /Volumes/RemoteDrive (APFS sparsebundle)
        ├── server-a                   ← sshfs/FUSE-T NFS submount, nobrowse
        ├── server-b
        └── ...

RemoteDrive.app (menu bar + main window)
├── App/UI
│   ├── MenuBarController (NSStatusItem)
│   ├── ConnectionListView / ConnectionEditor (SwiftUI)
│   ├── PreferencesView / PreferencesModel (设置窗口：通用 / 新建连接 / 高级)
│   ├── Supervisor (ReachabilityMonitor：NWPathMonitor + 唤醒通知)
│   ├── VolumeEjectCoordinator (DiskArbitration approval：Finder 弹出协调)
│   ├── SetupWizard (FUSE-T/sshfs 检测与安装引导)
│   └── HostKeySheet / DiagnosticsView
├── Core (RemoteDriveCore)
│   ├── ConnectionStore          // 连接元数据，JSON
│   ├── Preferences              // 全局偏好（UserDefaults pref.*），新连接的默认值
│   ├── CredentialStore          // Keychain
│   ├── SparsebundleManager      // hdiutil create/attach/detach
│   ├── VolumeMonitor            // getmntinfo / statfs
│   ├── HostKeyStore             // app-managed known_hosts + ssh-keyscan
│   ├── SSHMaster                // ssh -M -S -N -f
│   ├── SSHFSSession             // sshfs -f + ControlPath
│   ├── ConnectionSupervisor     // 状态机、超时、重连
│   ├── ReconnectPolicy          // 退避表：2/4/8/16/32/60 秒，最多 6 次
│   ├── VolumeEjectPolicy        // 弹出 approval 的判定与文案
│   ├── CleanupService           // SIGTERM / umount -f / helper 清理
│   ├── DiskArbitrationUnmount   // umount 被拒时的 DADiskUnmount 兜底（独立线程 + 超时）
│   └── Diagnostics              // os.Logger + 文件日志
└── Helpers
    └── RemoteDriveAskpass       // SSH_ASKPASS 辅助程序
        ↕ Unix socket (0600, peer UID check)
        AskpassServer (in app)
```

### 3.1 数据流：连接

```text
User clicks Connect
  → Supervisor.ensureSparsebundle()
  → HostKeyStore.preflight(host, port)        // ssh-keyscan + known_hosts
  → SSHMaster.start(connection)               // askpass/key, -M -S
  → master -O check
  → remote path preflight (test -d / test -w)
  → ensure mountpoint empty
  → SSHFSSession.start(ControlPath, BatchMode=yes, nobrowse, volname)
  → VolumeMonitor.waitForMount(mountpoint, timeout: 10s)
  → state = .mounted
```

### 3.2 数据流：断开

```text
User clicks Disconnect
  → SSHFSSession.stop()          // SIGTERM sshfs, wait 5s
  → if still alive: SIGKILL sshfs
  → if helper remains: SIGTERM go-nfsv4 --volname <name>
  → if mount still present: umount -f <mountpoint>
  → SSHMaster.stop()             // ssh -S <sock> -O exit
  → remove empty mountpoint
  → state = .disconnected
```

### 3.3 数据流：退出应用

```text
Disconnect all connections (parallel, bounded)
  → detach sparsebundle (hdiutil detach /Volumes/RemoteDrive)
  → stop askpass server
  → stop login item? (no; login item stays registered)
```

## 4. 核心组件

### 4.1 SparsebundleManager

职责：

- 首次启动创建 sparsebundle：`~/Library/Application Support/RemoteDrive/RemoteDrive.sparsebundle`，APFS，卷名 `RemoteDrive`，上限 1 GB。
- 启动时 attach：`hdiutil attach <path> -noautoopen`（**不加** `-nobrowse`）。
- 解析 attach 输出，确认挂载点正好是 `/Volumes/RemoteDrive`。
- 检测卷名冲突：如果已存在同名卷，`hdiutil` 会挂到 `/Volumes/RemoteDrive 1`；此时 detach 并报错 `volumeNameConflict`。
- 退出时 detach，必须等所有子挂载卸载完成。
- 根目录写 `.metadata_never_index`，减少 Spotlight 索引；可选 `tmutil addexclusion`。

不做的事：不在 sparsebundle 里存远端数据；它只承载挂载点目录和少量元数据。

### 4.2 ConnectionStore

连接模型：

```swift
struct Connection: Codable, Identifiable, Sendable {
    let id: UUID
    var name: String                 // 显示名，也是 Finder 子目录名
    var host: String
    var sshConfigAlias: String?      // 有值时用 ~/.ssh/config 的主机别名连接
    var port: Int                    // default 22
    var username: String
    var remotePath: String
    var auth: AuthMethod             // .password, .key(path), .keyboardInteractive, .agent, .sshConfig
    var readOnly: Bool
    var autoConnect: Bool
    var reconnect: Bool
    var serverAliveInterval: Int
    var createdAt: Date
    var updatedAt: Date
}
```

`sshConfigAlias` 存在时，`host/port/username` 只是 `ssh -G` 解析出来的展示值，
真正连的是别名本身（ProxyJump/Include 由 ssh 处理），见
[phase-2-app.md §5.10](phase-2-app.md)。字段是 optional，旧版 `connections.json`
无需迁移。

存储：`~/Library/Application Support/RemoteDrive/connections.json`，原子写入（写临时文件 + rename），文件权限 0600。

名称规则：

- Unicode NFC；
- 禁止 `/`、`:`、NUL；把 `/` 和 `:` 替换为 `-`；
- 去掉首尾空白和点；
- 禁止空、`.`、`..`；
- 最大 64 字符；
- 目录名去重：`name`、`name (2)`、`name (3)`；
- 重命名时只改显示名；如果已挂载，提示先断开。

### 4.3 CredentialStore

- Keychain service：`com.remotedrive.credentials`；
- account：`<connection-uuid>`；密码、key passphrase 分开存（`password` / `passphrase`）；
- 使用登录钥匙串（非 data protection keychain 的兼容路径），以便登录自启动时无需用户在场；
- 不把密码写进 JSON、日志、崩溃报告；
- askpass 只在内存中短暂持有密码，使用后清零缓冲区。

### 4.4 HostKeyStore

- 文件：`~/Library/Application Support/RemoteDrive/known_hosts`，0600；
- 首次连接：`ssh-keyscan -T 5 -p <port> <host>`，收集 RSA/ECDSA/ED25519；
- `ssh-keygen -lf` 计算 SHA256 指纹；
- UI 展示 host、port、key type、fingerprint；用户确认后追加到 known_hosts；
- 已知 host key 变化：红色警告，默认拒绝；提供「替换并继续」但明确提示 MITM 风险；
- 之后所有 `ssh`/`sshfs` 都使用 `StrictHostKeyChecking=yes` + 该 known_hosts；
- 注意默认端口 22 的条目是 `host`，非 22 端口是 `[host]:port`。

### 4.5 SSHMaster

启动命令（密码认证示例）：

```text
ssh -M -S <socket> -N -f
    -p <port>
    -o ConnectTimeout=10
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=3
    -o ControlPersist=yes
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile=<app_known_hosts>
    -o PubkeyAuthentication=no
    -o PreferredAuthentications=password
    -o NumberOfPasswordPrompts=1
    <user>@<host>
```

环境：

```text
DISPLAY=NONE
SSH_ASKPASS=<app>/Contents/Helpers/RemoteDriveAskpass
SSH_ASKPASS_REQUIRE=force
REMOTEDRIVE_ASKPASS_TOKEN=<random UUID>
```

key 认证：

```text
-i <key path>
-o IdentitiesOnly=yes
-o PreferredAuthentications=publickey
```

如果 key 有 passphrase，askpass 会收到 `Enter passphrase for key '...':`，应用按 token 找到对应 Keychain 条目返回。

master 生命周期：

- 每个连接一个 master（MVP）；后续可按 `(host, port, user, auth identity)` 共享；
- `ControlPersist=yes` 让 master 在最后一个 session 结束后保持；
- 断开连接时显式 `ssh -S <socket> -O exit <user>@<host>`；
- 应用退出时退出所有 master。

### 4.6 SSHFSSession

启动命令：

```text
/usr/local/bin/sshfs -f
    -o ControlPath=<socket>
    -o ControlMaster=no
    -o BatchMode=yes
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile=<app_known_hosts>
    -o nobrowse
    -o volname=<name>
    -o reconnect
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=3
    <user>@<host>:<remotePath>
    /Volumes/RemoteDrive/<name>
```

要点：

- **不传认证选项**给 sshfs；认证由 master 完成；
- `BatchMode=yes` 保证 sshfs 不会尝试交互；
- `-f` 让 sshfs 保持前台，应用通过 `Process` 持有生命周期；
- stderr 重定向到日志管道，保留错误信息；
- 不使用 shell，`Process.arguments` 直接传 argv；
- 如果 FUSE-T 缺失或 sshfs 不存在，启动前返回 `fuseMissing`/`sshfsMissing`。

### 4.7 VolumeMonitor / 就绪检测

- 使用 `getmntinfo`（或 `statfs`）获取挂载表；
- 比较标准化后的 `f_mntonname` 与 `/Volumes/RemoteDrive/<name>`；
- 不要解析 `mount` 命令文本（空格/转义不可靠）；
- 轮询间隔 100 ms，超时 10 s；
- 挂载出现后再做一次轻量 `opendir`/`readdir` 检查，放在后台队列并带超时，避免 stale mount 阻塞主线程；
- 如果超时：进入清理流程，报 `mountTimeout`。

### 4.8 CleanupService

固定顺序：

1. `SIGTERM` sshfs；
2. 最多等 5 秒；
3. 仍在则 `SIGKILL` sshfs；
4. 查找 `go-nfsv4 --volname <name>`（按 token 匹配，只读挂载的 `-r` 夹在中间也能命中），`SIGTERM`；
5. 如果 mount table 里仍有该挂载点，执行 `/sbin/umount -f <mountpoint>`；
6. `umount` 被拒（死挂载上返回 EPERM）时，改用 DiskArbitration 的 `DADiskUnmount(force)`，
   由 `diskarbitrationd` 以特权卸载；该调用放在独立线程并带超时，且不得在其中调用会 `stat`
   的 Foundation API（`URL(fileURLWithPath:)` 在死挂载上会永久阻塞）；
7. `ssh -S <socket> -O exit`；
8. 删除空的挂载点目录：`rmdir(2)` 放在后台队列执行、最多等 3 秒（同一路径去重）。死挂载上
   `rmdir` 本身也可能阻塞在内核里，不能同步调用。

注意：

- 不对 `go-nfsv4` 发 SIGKILL（会导致 stale NFS mount）；
- 退出 helper 与新实例串行：helper 在每步破坏性操作前重读 `app.pid`，发现别的活实例就中止
  （`aborted=newer-instance`）；应用启动时先等旧的 helper 退出（最多 15 秒）再 attach/挂载；- `diskutil unmount force` 只作为最后手段，并且必须在后台/带超时执行；Phase 0 中它曾在 stale mount 上卡在 `U` 状态；
- 清理流程本身要可重入、幂等。

### 4.9 ConnectionSupervisor

状态机：

```text
.disconnected
  → .preflighting     // sparsebundle, host key, master, path
  → .mounting         // sshfs launch
  → .mounted
  → .unmounting
  → .disconnected

任何阶段失败 → .failed(reason) → 清理 → .disconnected
```

错误类型：

```swift
enum ConnectionError: Error {
    case fuseMissing
    case sshfsMissing
    case sparsebundleUnavailable
    case volumeNameConflict
    case hostKeyUnknown(HostKeyInfo)
    case hostKeyChanged(HostKeyInfo)
    case authenticationFailed
    case remotePathMissing(String)
    case remotePathNotWritable(String)
    case mountTimeout
    case mountpointNotEmpty(String)
    case staleMount(String)
    case sshMasterFailed(Int32, String)
    case sshfsFailed(Int32, String)
}
```

重连策略（已实现，细节见 phase-2 §5.14）：

- `desired: Set<UUID>` 记录"用户想要挂载"的连接；手动断开、拒绝主机密钥、退出应用时移除，
  所有自动恢复只处理这个集合；
- `NWPathMonitor` 在网络回到 `.satisfied` 时回调；`NSWorkspace.didWakeNotification` 监听唤醒；
  两者共用 2 秒防抖；
- 定期（30 s）健康检查：`engine.isRunning` 看 sshfs；`ssh -S <socket> -O check` 看 master
  （后台线程，master 连续两拍失败才重建）；
- sshfs 退出（非用户主动）立即上报，附 sshfs 日志末行；
- 指数退避 2/4/8/16/32/60 秒，最多 6 次（`ReconnectPolicy`）；手动连接与系统恢复事件
  重置预算；
- 重试遇到 `.staleMount` 先定点清理（`clearLeftoverMount`，20 秒窗口）再重连；
- 用户手动断开后不自动重连。

### 4.10 AskpassServer / RemoteDriveAskpass

- app 启动时在 `~/Library/Application Support/RemoteDrive/askpass.sock` 监听，权限 0600；
- helper 通过 `SSH_ASKPASS` 被 OpenSSH 调用，参数是 prompt；
- helper 从环境读取 `REMOTEDRIVE_ASKPASS_TOKEN` 和 socket 路径；
- 协议（固定宽度，避免原 sshfs-gui 的 64 位长度 bug）：

```text
helper → app:  magic "RDAP" (4) | version (1) | tokenLen (2, BE) | token | promptLen (4, BE) | promptUTF8
app → helper:  status (1) | secretLen (4, BE) | secretUTF8
```

- app 用 `getpeereid` 校验对端 UID 与当前用户一致；
- 超时 60 s；用户取消返回 status=1；
- helper 把 secret 写到 stdout 后立即清零内存；
- 只支持密码/passphrase；host key 由 HostKeyStore 预检，不走 askpass。

## 5. Finder 与卷管理

### 5.1 为什么用 sparsebundle

- Finder 的「位置」只显示卷；普通目录不会出现。
- File Provider 的 `~/Library/CloudStorage` 域不适合 SFTP：复制模型、opaque IDs、无 POSIX、无 shell。
- sparsebundle 是用户级可挂载的 APFS 卷，卷名即 Finder 显示名。
- 子挂载用 `nobrowse` 隐藏，Finder 只看到父卷。

### 5.2 卷名冲突

如果系统已有 `RemoteDrive` 卷：

- `hdiutil attach` 可能挂到 `/Volumes/RemoteDrive 1`；
- 应用检测实际挂载点 ≠ `/Volumes/RemoteDrive`，立即 detach 并报错；
- 提示用户推出同名卷后重试；
- 不使用随机卷名，因为产品要求固定名称。

### 5.3 Eject 行为

- 子挂载活动时，Finder 的 Eject 会失败（Resource busy）；
- 已实现（phase-2 §5.15）：`VolumeEjectCoordinator` 注册 DiskArbitration 的
  unmount/eject approval。父卷还有子挂载时返回中文 dissenter，并让应用自动「全部断开」；
  用户第二次弹出时子挂载已清空，approval 通过，卷正常卸载/弹出；
- 应用退出时总是先卸载子挂载，再 detach 父卷（coordinator 在 helper 启动前停用）。

### 5.4 挂载点目录

- 连接时创建 `/Volumes/RemoteDrive/<name>`，权限 0700；
- 如果目录已存在且非空（忽略 `.DS_Store`），拒绝挂载并提示；
- 断开后如果目录为空则删除；如果用户在里面放了本地文件，保留并警告；
- 不要挂载到隐藏目录（会看不到连接名），也不要用 UUID 目录名。

## 6. 安全设计

- **非沙盒、Hardened Runtime、Developer ID 签名、公证**；app、askpass helper、任何内置二进制都要签名。
- **无 root 运行时**；只有安装 FUSE-T/sshfs 需要管理员。
- **Keychain** 存密码/passphrase；不落 JSON/日志。
- **known_hosts 应用自管**；默认 `StrictHostKeyChecking=yes`；host key 变更默认拒绝。
- **argv 不经过 shell**；远端路径用严格的 POSIX single-quote 转义后再传给 `ssh`，或使用 SFTP stat 预检。
- **askpass socket** 0600 + peer UID 校验 + 随机 token。
- **日志脱敏**：不记录密码、passphrase、key 内容；host/user 可选脱敏。
- **FUSE 挂载选项**：FUSE-T 已带 `nodev,nosuid`；不启用 `allow_other`。
- **只读模式**：连接可标记 read-only，sshfs 侧可考虑 `-o ro`（需验证 FUSE-T 支持）。

## 7. 打包与分发

### 7.1 运行时依赖

FUSE-T 是系统级依赖：

- `/Library/Application Support/fuse-t/`
- `/Library/Frameworks/fuse_t.framework`
- `/usr/local/bin/sshfs`

MVP 两种方案：

1. **引导安装**：应用检测缺失，展示安装向导，下载/打开官方 pkg，用户输入管理员密码。实现简单，但体验一般。
2. **统一安装包**：RemoteDrive.pkg 内置 FUSE-T + sshfs pkg，postinstall 调用 `installer`；一次管理员授权完成。体验最好，但需要处理 FUSE-T 许可和 pkg 嵌套。

建议 MVP 先做 1，Phase 4 做 2。

### 7.2 FUSE-T 许可

- FUSE-T 对非商业用途免费；商业分发需要商业许可。
- 如果 RemoteDrive 收费/闭源商业分发，必须购买 FUSE-T 商业许可，或在许可证允许的前提下 bundle。
- macFUSE 是备选（kext、免费、安装摩擦大）；FSKit 是长期方案。

### 7.3 公证

- `codesign --deep` 不可取；逐个签名 app、helper、framework；
- `notarytool submit --wait`；
- staple；
- DMG/PKG 也要签名；
- 在干净 macOS VM 上做安装/卸载/升级测试。

## 8. 测试策略

### 8.1 单元测试

- 连接名 sanitize / 去重；
- known_hosts 解析（默认端口 vs 非默认端口）；
- askpass 协议编解码；
- mount table 解析（用 `getmntinfo` 的封装，不依赖文本）；
- 状态机转换；
- Keychain 读写（用测试 service，不碰真实凭据）。

### 8.2 集成测试（macOS VM）

- sparsebundle 创建/attach/detach；
- Finder Locations 出现/消失（agent-desktop AX 验证）；
- sshfs 子挂载 + nobrowse；
- SIGTERM 卸载；
- 认证失败（master 预检）不产生 sshfs 卡死；
- 坏远端路径预检；
- 断线重连；
- stale mount 的 `umount -f` 恢复；
- 卷名冲突；
- 名称含空格/Unicode；
- 睡眠/唤醒（VM 可模拟）。

### 8.3 UI 测试

- agent-desktop 驱动 Finder 和 System Settings；
- 菜单栏状态、连接/断开、错误弹窗；
- 首次启动向导。

## 9. 风险与备选

| 风险 | 影响 | 缓解 |
|---|---|---|
| FUSE-T 在失败时卡死 | 连接挂起、UI 卡住 | ControlMaster 预检 + 就绪超时 + 强制清理 |
| FUSE-T 许可证 | 商业分发受阻 | 购买商业许可 / macFUSE / FSKit |
| macOS 更新破坏 FUSE-T | 兼容性 | 版本检测、CI VM 矩阵、快速升级依赖 |
| 卷名冲突 | 挂载到错误路径 | attach 后校验，冲突即报错 |
| Finder Eject 失败 | 用户困惑 | Disconnect All + 后续 DiskArbitration |
| stale NFS mount | 访问 hang | 避免 SIGKILL helper；`umount -f` 超时兜底 |
| 密码认证交互 | 登录自启动无法自动解锁 | 登录时只自动连接 key/已授权凭据；密码连接可延后 |
| 非沙盒分发 | 无法上架 MAS | 站外 Developer ID + 公证（已决定） |
| Intel 支持 | FUSE-T/依赖兼容 | 先 arm64，后续验证 |

### 备选：FSKit

macOS 15.4+ 的 FSKit 允许用户态文件系统扩展，可以创建真正的卷，不再需要 FUSE-T + sparsebundle 的组合。长期可以把「聚合多个 SSH 连接」实现成一个 FSKit 文件系统：

- 一个卷 `RemoteDrive`，根目录下动态列出连接；
- 每个连接是一个子树；
- Finder 只有一个卷，Eject 行为自然；
- 不依赖 FUSE-T，不需要 sparsebundle；
- 但需要文件系统扩展、FSKit API、可能的 App Store/公证限制，工作量大。

MVP 不采用；作为 Phase 5 演进方向。

## 10. 开放决策

1. **FUSE-T 许可与分发方式**：商业许可？统一安装包还是引导安装？
2. **最低系统版本**：macOS 13 / 14 / 15？
3. **是否支持 macFUSE 作为 fallback**：会增加测试矩阵和安装复杂度。
4. **登录自启动默认行为**：全部自动连接，还是只连 key 认证/标记为 autoConnect 的连接？
5. **卷名冲突策略**：固定报错，还是允许 `RemoteDrive 2` 并提示？（产品要求固定名称，建议报错。）
6. **Eject 拦截深度**：MVP 只做 Disconnect All，还是 Phase 2 就上 DiskArbitration？
7. **UI 语言**：中文优先、英文同步，还是先英文？
8. **是否内置 SSH key 管理**：只选择已有 key，还是生成/导入 key 并安装到远端？
