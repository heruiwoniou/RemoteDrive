# RemoteDrive 分阶段实施计划

> 前提：Phase 0 已在 macOS 26.6.2 VM + FUSE-T 1.2.9 + sshfs 1.0.2 上验证通过。详见 `docs/phase-0-findings.md`。

## Phase 0 — 可行性验证（已完成）

**目标**：确认 sparsebundle + sshfs 子挂载的产品形态可行，并摸清 FUSE-T 的坑。

已完成：

- [x] sparsebundle 创建/attach/detach
- [x] Finder Locations 自动出现 `RemoteDrive`
- [x] sshfs 子挂载 + `-o nobrowse` 不出现在 Finder 侧边栏
- [x] Finder 浏览子挂载内容
- [x] SIGTERM 干净卸载、父卷 detach
- [x] 断线重连（kill SSH 传输）
- [x] askpass 主机密钥/密码提示
- [x] ControlMaster 预认证 + 远端路径预检
- [x] stale mount 的 `umount -f` 恢复
- [x] 失败模式记录（认证失败/坏路径卡死）

**产出**：`docs/phase-0-findings.md`、`docs/architecture.md`。

---

## Phase 1 — Core 库 + CLI 验证工具（已完成，密码认证待 Phase 2）

**目标**：把 Phase 0 的脚本变成可测试的 Swift 核心库，不涉及 UI。用 CLI 跑通完整生命周期。

**实际交付物**（与最初设想的文件名略有差异）：

```text
Package.swift
Sources/
  RemoteDriveCore/
    Paths.swift            路径常量；runtime 目录不含空格
    Connection.swift       连接模型 + 校验
    ConnectionName.swift   名称 sanitize / 去重
    ConnectionStore.swift  connections.json
    KnownHosts.swift       known_hosts / 指纹校验
    AskpassProtocol.swift  askpass helper 协议
    ProcessRunner.swift    子进程执行 + 超时
    MountTable.swift       getmntinfo 桥接
    SparsebundleManager.swift
    SSHMaster.swift        ControlMaster + 远端路径预检
    SSHFSSession.swift     sshfs 挂载/卸载
    CleanupService.swift   进程/helper/stale master 清理
    RunState.swift         运行态
  remotedrivectl/main.swift
Scripts/
  deploy-vm.sh
  vm-phase1-test.sh
```

**验收标准**（已在 VM 中逐项验证，26 项集成测试全绿）：

- [x] CLI 完成 sparsebundle 创建 → attach → key 认证挂载 → 读写 → 卸载 → detach
- [x] `/Volumes` 只出现 `RemoteDrive`，子挂载带 `nobrowse`（Finder 侧边栏在 Phase 0 已用 AX 验证）
- [x] 认证失败 / 未知主机密钥时不启动 sshfs，不产生卡死进程
- [x] 坏远端路径在预检阶段失败（约 1 秒），不启动 sshfs
- [x] 卸载后无残留 sshfs / `go-nfsv4` / stale mount / socket / state
- [x] 断线重连：kill SSH 传输后挂载仍可用并自动重连
- [x] 只读挂载在 FUSE-T 上生效
- [x] 重复挂载被拒绝且不影响已有连接
- [x] 逻辑自检 `remotedrivectl selftest`（替代 XCTest：主机无 Xcode）

**未完成 / 转入后续阶段**：

- 密码 / keyboard-interactive 的成功路径需要 askpass helper 进程 → Phase 2
- 正式单元测试目标（需要 Xcode / XCTest 或 swift-testing）→ Phase 2 搭建
- Finder Eject 协调（DiskArbitration）→ Phase 3

**产出**：[phase-1-cli.md](phase-1-cli.md)。

**风险回顾**：

- `getmntinfo` 桥接、`Process` 超时/信号处理均已落地；
- FUSE-T 卡死清理通过 ControlMaster 预检 + 预检远端路径从源头规避；
- 真实的新坑是路径里的空格、`-O check` 走 stderr、`ssh -f` 就绪竞争、
  覆盖运行中二进制导致路径"中毒"，均已记录在 phase-1-cli.md。

---

## Phase 2 — App MVP（进行中）

**目标**：可日常使用的菜单栏应用。

**交付物**：

- Xcode 工程（或 SwiftPM + 手工 .app bundle 脚本）：`RemoteDrive.app`，非沙盒，Hardened Runtime。
- 菜单栏图标 + 菜单：
  - 连接列表（状态点：已连接/连接中/错误/未连接）
  - Connect / Disconnect / Reveal in Finder / Copy Path
  - Open RemoteDrive in Finder
  - Disconnect All
  - Preferences…
  - Quit
- 主窗口：
  - 连接列表 + 添加/编辑/删除
  - 添加连接表单：名称、host、port、user、remote path、认证方式、只读、自动连接
  - 密码输入（Keychain 保存）
  - 主机密钥确认 sheet（fingerprint）
  - 首次启动向导：检测 FUSE-T/sshfs，缺失时给出安装指引/下载链接；创建 sparsebundle
- 生命周期：启动 attach sparsebundle；退出卸载全部 + detach；`SMAppService` 登录项。
- Keychain 读写；错误提示；基础日志。

**当前进度**（详见 [phase-2-app.md](phase-2-app.md)）：

- [x] `RemoteDrive.app` 组装脚本、ad-hoc 签名、VM 安装
- [x] 菜单栏 + 主窗口 + 连接编辑器 + 主机密钥/密码 sheet
- [x] 密码存储（签名构建用钥匙串，ad-hoc 构建用 0600 文件）、askpass helper、首次启动环境检测
- [x] 启动 attach + 自动连接；退出/SIGTERM 卸载全部并 detach（退出时交给 `remotedrive-unmount`）
- [x] 崩溃后 `StaleStateReconciler` 清理残留挂载与状态
- [x] 残留挂载自动清理：连接遇到 `staleMount` 时定点清理该挂载点后重连；
  `umount` 被拒时用 DiskArbitration 兜底（phase-2 §5.12）
- [x] XCTest / swift-testing（`swift test`，68 项）
- [x] 登录项（`SMAppService`，偏好设置「通用」页的开关）
- [x] `~/.ssh/config` 主机别名连接（GUI 编辑器 + `remotedrivectl --ssh-config` / `ssh-hosts`）
- [x] 偏好设置窗口（通用 / 新建连接 / 高级三页，含启动时打开主窗口）
- [ ] GUI 验收剩余项：菜单栏菜单、Finder「位置」侧边栏（需人工或屏幕录制权限）、注销后自动启动（需人工）

**验收标准**：

- 全新 macOS 用户：安装 FUSE-T/sshfs → 首次启动向导 → 添加连接 → 密码认证 → Finder Locations 出现 RemoteDrive → 连接目录可浏览/读写。
- 断开后 Finder 中子目录消失；退出应用后 RemoteDrive 卷消失。
- 密码不出现在任何日志/JSON 中。
- 主机密钥未知时弹出确认；密钥变化时默认拒绝。
- 登录自启动后自动 attach + 自动连接标记的连接。
- 崩溃/强退后重启，能清理 stale mount 并恢复。

**估算**：2–3 周。

**依赖**：Xcode（当前机器只有 CommandLineTools；需要安装 Xcode 或使用另一台机器构建）。

---

## Phase 3 — 健壮性

**目标**：把边界情况做成产品级。

**任务**：

- 断线/唤醒 supervisor：**已完成**（phase-2 §5.14）
  - `NWPathMonitor`
  - `NSWorkspace.didWakeNotification`
  - master `-O check` 周期检查
  - 指数退避重连
  - 监听 sshfs 进程退出并上报状态（原先 sshfs 退出后只是静默变成「未连接」，
    用户需要手动点「连接」）
- 多个连接并发挂载/卸载；串行化 sparsebundle detach：**已完成**（attach/detach 在
  `SparsebundleManager` 内用递归锁串行化，并发 attach 的 `no mountable file systems` 已修，
  见 phase-2 §5.15）。
- 卷名冲突检测与用户提示。
- 挂载点非空检测；重命名规则；Unicode/空格/长名称测试。
- Eject 协调：**已完成（MVP+）**（phase-2 §5.15）
  - MVP：菜单 Disconnect All + 错误提示；
  - 进阶：DiskArbitration approval + 中文 dissenter，有子挂载时自动断开全部连接，
    用户再次弹出即可成功（`DADiskUnmount` 仍用于清理失败的 `umount`，见 phase-2 §5.12）。
- 诊断：
  - `os.Logger` + 文件日志轮转
  - Copy Diagnostics（版本、FUSE-T 版本、mount table、最近日志，脱敏）
  - 错误恢复建议
- 只读连接；`-o ro` 验证（如果 FUSE-T 支持）。
- 多语言（中/英）。
- UI 打磨：菜单栏状态、进度、取消、错误恢复。

**验收标准**：

- 拔网线/睡眠唤醒后，连接在合理时间内恢复或给出明确错误。
- 连接过程中点 Cancel 能干净取消。
- 卷名冲突、挂载点非空、权限不足都有可理解的提示。
- Finder Eject 不再让用户困惑（至少提示先 Disconnect All；最好自动处理）。
- 诊断包不包含密码。

**估算**：1–2 周。

---

## Phase 4 — 打包与分发

**目标**：可对外发布的安装包。

**任务**：

- Developer ID 证书；app/helper/内置二进制逐个签名；Hardened Runtime。
- `notarytool` 公证 + staple。
- DMG 或 PKG：
  - 方案 A：RemoteDrive.pkg 内置 FUSE-T/sshfs pkg，postinstall 安装；
  - 方案 B：应用内引导下载安装。
- FUSE-T 许可合规：
  - 商业许可购买/确认；
  - 或改用 macFUSE / FSKit。
- 自动更新（Sparkle 2）或手动更新检查。
- 卸载器：退出 app、卸载连接、detach、删除 Login Item、可选删除 sparsebundle/Keychain。
- 隐私说明：不收集远端数据；诊断日志本地。
- 干净 VM 测试矩阵：macOS 14/15/26，arm64（可选 Intel）。
- 升级测试：旧版本 → 新版本保留连接/Keychain。

**验收标准**：

- 干净 macOS：双击安装 → 管理员授权 → 首次启动向导 → 挂载成功。
- Gatekeeper 通过；公证有效；无“无法验证开发者”。
- 卸载后无残留 LaunchAgent/Login Item/挂载。
- FUSE-T 许可合规。

**估算**：1 周 + 许可/证书等待时间。

---

## Phase 5 — 长期演进（可选）

**方向**：

1. **FSKit 原生文件系统**
   - 一个 `RemoteDrive` 卷，根目录动态聚合多个 SSH 连接；
   - 不依赖 FUSE-T/sparsebundle；
   - 需要文件系统扩展和 FSKit API；工作量大，但体验最好。
2. **连接共享**
   - 同一 host/user 的多个路径共享一个 ControlMaster；
   - 减少认证和连接数。
3. **传输管理**
   - 上传/下载进度、断点续传、冲突处理。
4. **Finder 集成**
   - 自定义图标、状态徽章、快速操作。
5. **企业功能**
   - SSH config 导入、跳板机/ProxyJump、2FA、证书认证。

---

## 建议的下一步

1. 在 Phase 1 开始前确认：
   - FUSE-T 许可/分发方式；
   - 最低 macOS 版本；
   - 是否接受「非沙盒 + 站外分发」。
2. 搭建 `RemoteDriveCore` Swift Package + `remotedrivectl`，把 Phase 0 脚本产品化。
3. 用 VM 做 CLI 集成测试；通过后再进入 SwiftUI App。
