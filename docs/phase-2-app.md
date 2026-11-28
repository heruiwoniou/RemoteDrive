# Phase 2：菜单栏应用（进行中）

> 环境：macOS 26.6.2 VM + FUSE-T 1.2.9 + sshfs 1.0.2；Swift 6.3.3（CommandLineTools 构建，SwiftUI 可直接使用）。
> 上游：[Phase 0](phase-0-findings.md)、[Phase 1](phase-1-cli.md)。

## 1. 形态

`RemoteDrive.app` 是 `LSUIElement`（无 Dock 图标）的菜单栏应用，用 SwiftPM 构建后由
`Scripts/build-app.sh` 组装成 bundle：

```text
RemoteDrive.app/
  Contents/
    Info.plist                 LSUIElement / com.remotedrive.app / 13.0+
    MacOS/RemoteDrive          主程序（SwiftUI + AppKit）
    MacOS/remotedrive-askpass  OpenSSH 调用的 askpass helper
    MacOS/remotedrive-unmount  退出后接管清理的独立进程
```

选 SwiftPM + 组装脚本而不是 Xcode 工程，是因为 Xcode.app 目前没有接受许可协议
（需要管理员执行 `sudo xcodebuild -license accept`），而 SwiftUI 用 CLT 工具链可以
正常编译。等许可接受后可以平滑迁移到 Xcode 工程（同一套源码）。

## 2. 结构

```text
Sources/RemoteDriveApp/
  RemoteDriveApp.swift   @main、MenuBarExtra、AppDelegate（窗口、信号、退出清理）
  AppModel.swift         连接列表、状态机、挂载/卸载、主机密钥与密码提示
  Views.swift            主窗口、连接行、设置向导、主机密钥/密码 sheet、连接编辑器
Sources/RemoteDriveCore/（新增）
  MountEngine.swift          CLI 与 App 共用的挂载流程（含取消）
  AskpassServer.swift        Unix socket 服务端
  KeychainStore.swift        密码/口令存储
  StaleStateReconciler.swift 崩溃后恢复 + 退出时的强制清理
  UnmountHelper.swift        以独立 session 启动 remotedrive-unmount；app.pid 记录
Sources/remotedrive-askpass/  helper 可执行文件
Sources/remotedrive-unmount/  退出/修复用的独立清理进程
Tests/RemoteDriveCoreTests/   swift-testing 单元测试
```

CLI 的 `mount` 已经改到同一个 `MountEngine` 上，两条路径不会再分叉。

## 3. 功能状态

| 功能 | 状态 |
|---|---|
| 菜单栏图标 + 菜单（连接列表、连接/断开、全部连接/断开、Finder、退出） | 已实现 |
| 主窗口：连接列表、状态点、连接/断开/Finder/复制路径 | 已实现 |
| 添加/编辑/删除连接（名称、host、端口、用户、路径、认证方式、只读、自启动连接） | 已实现 |
| 主机密钥确认 sheet（指纹列表，变化时拒绝） | 已实现 |
| 密码/口令提示 sheet + 保存（钥匙串或 0600 文件，见 §5.7） | 已实现 |
| 首次启动环境检测（FUSE-T / sshfs / sparsebundle）+ 重新检测 | 已实现 |
| 启动时 attach sparsebundle、自动连接 autoConnect 连接 | 已实现 |
| 退出（菜单、SIGTERM、强退）时卸载全部 + detach 卷 | 已实现：应用 100 ms 内退出，清理交给独立 helper（见 §5.6） |
| 崩溃后重启清理残留挂载/状态 | 已实现（`StaleStateReconciler`，CLI `cleanup` 与 `remotedrive-unmount` 同源） |
| 挂载进行中退出（例如密码 sheet 还没填） | 已实现：取消并清理，约 100 ms 退出 |
| 退出后立刻重启 | 已实现：旧连接被清理，新实例的挂载受保护并自动重试 |
| 单元测试（swift-testing） | 已实现，27 项（`swift test`） |
| 登录项（SMAppService） | 已实现：设置 sheet 里的「登录时启动」开关，`register`/`unregister`、状态文案与 `requiresApproval` 引导（见 §5.9） |
| 偏好设置窗口 | 部分实现：已有设置 sheet（目前只有登录项开关，入口是菜单「设置…」和主窗口齿轮按钮），没有全局偏好页 |
| Finder Eject 协调 | 未实现（Phase 3） |

## 4. 验证记录

VM（macOS 26.6.2，解锁会话）中的自动化结果：

| 场景 | 结果 |
|---|---|
| 启动 | attach 卷并自动挂载 autoConnect 连接（key 认证） |
| 退出（SIGTERM，共 8 轮） | 应用 138–161 ms 退出；helper 在 1–2 s 内卸载子挂载、清空 run 目录并 detach 卷 |
| 挂载中退出（密码提示未填，共 5 轮） | 应用 89–100 ms 退出；askpass helper 立即失败，master 被清扫，无残留 |
| 退出后立刻重启（共 3 轮） | 旧连接被 helper 清理，新实例重新挂载成功，卷不被 detach |
| 添加连接（编辑器） | 打开 sheet、填写字段、保存后列表与 `connections.json` 出现新连接 |
| 删除连接（右键菜单） | 菜单项「删除」生效，列表与 `connections.json` 同时移除 |
| Finder 浏览 | `/Volumes/RemoteDrive` 在 Finder 中打开，子目录 `loopback` 可浏览（1 项） |
| CLI 回归 | `Scripts/vm-phase1-test.sh` 35 项全过 |
| 单元测试 | `swift test` 27 项全过（Xcode 27.2 许可接受后可用） |
| 密码存储（ad-hoc 构建） | 连接 passkey 时不再出现系统授权弹框；密码写入 `Application Support/RemoteDrive/secrets/*.secret`（0600），再次连接静默复用 |
| 退出清理的 umount 路径 | 构造"sshfs 已死但挂载仍在"的场景，helper 用 `umount -f` 成功清理（见 §5.6） |
| 登录项开关 | 打开「设置」→ 勾选「登录时启动」：勾选后状态变为 `enabled` 并显示「已启用…」；取消后回到 `notRegistered`（「未启用：登录后需要手动打开 RemoteDrive。」）；退出应用再启动，开关仍为开启，说明 BTM 已持久化 |

尚未自动化的部分：菜单栏状态项菜单（AX 里仍无名字，见 §5.4）、Finder「位置」侧边栏的
视觉确认（macOS 26 的 Finder 窗口 AX 树不再暴露侧边栏，且 VM 的 ssh 会话没有屏幕录制权限，
见 §5.8），以及"登录后真的自动启动"这一条（需要注销/重启，见 §5.9）。

## 5. 这一阶段踩到的新坑

### 5.1 `URL.standardizedFileURL` 会 stat，挂死整个退出流程

挂载表查询原先用 `URL(fileURLWithPath:).standardizedFileURL.path` 归一化路径。
该方法会解析符号链接，也就是对每个路径分量 `lstat`。当 sshfs 已经被杀、FUSE-T
留下一个"死"挂载时，对挂载点的 `lstat` 会进入不可中断的 `U` 状态：

- 应用退出时卡在 `MountEngine.unmount → MountTable.isMounted → standardizedPath`；
- 进程连 `SIGKILL` 都杀不掉，只能先 `umount -f` 那个挂载点。

现在 `MountTable.standardizedPath` 是纯字符串归一化（处理 `/`、`.`、`..`），
**任何挂载表查询都不再触发文件系统访问**。同样地，`MountEngine.mount` 先查挂载表、
再判断目录是否为空；存在残留挂载时返回 `staleMount`，绝不去 stat 它。

### 5.2 挂载进行中不能被取消

最初的 `MountEngine` 只在挂载**成功**后才保存 master/session 引用，因此挂载途中的
`unmount()` 什么也停不掉，会留下等待密码的 askpass helper 和 ControlMaster。
现在每个组件一启动就登记到引擎里，`unmount()` 先关 askpass socket（让 helper 立刻失败、
`ssh -f` 提前返回），再停 master、sshfs；挂载线程在每个阶段之间检查取消标志。

### 5.3 `NSApp.terminate` 在有 sheet 时会被推迟

SIGTERM 处理器原本调用 `NSApp.terminate(nil)`，当密码提示 sheet 存在时 AppKit 会把
终止请求挂起，进程永远不退出。现在信号处理器直接执行清理并 `exit(0)`，不再经过
AppKit 的终止流程。

### 5.4 菜单栏项在 AX 里没有名字

`MenuBarExtra { } label: { Image(...) }` 构造出来的状态项在辅助功能树里 `name`
为空，无法按名字定位。改用 `MenuBarExtra("RemoteDrive", systemImage:)` 之后仍是空名字
（macOS 26 上状态项常不暴露标题），因此 GUI 自动化应通过窗口而不是菜单栏项来定位；
菜单栏项仍需要人工点击验证。

### 5.5 屏幕锁定时 GUI 完全不可用

VM 锁屏时：

- `CGSSessionScreenIsLocked=Yes`；
- SwiftUI 窗口能被创建，但 AX 报 `Window 'w-418' exists but is not exposed through accessibility`；
- 登录钥匙串同时被锁，`security add-generic-password` 返回 36。

所以 GUI 验收必须在解锁的会话里做；应用本身的挂载/退出逻辑不受影响。

### 5.6 退出清理必须由**同一 session** 的进程完成

在应用里卸载 FUSE-T 挂载偶发失败，最终定位到两个独立问题：

1. **应用内部 `umount -f` 不可靠**：同样的挂载，应用内调用会卡住几十秒，从别的进程调用
   0–2 秒就完成。于是退出时改成"应用只取消在途操作，清理由 `remotedrive-unmount` 接管"。
   应用现在 100–180 ms 退出。

2. **helper 不能新建 session**：最初用 `posix_spawn` + `POSIX_SPAWN_SETSID` 让 helper
   脱离应用 session。结果它对应用创建的 FUSE-T 挂载执行 `umount -f` 一律返回
   `Operation not permitted`（EPERM），而同一个 helper 从 ssh 会话里手动运行时却能成功。
   实验对比如下（同一个死挂载）：

   | 执行者 | 结果 |
   |---|---|
   | 应用内（应用存活） | 成功 |
   | SETSID 后的 helper | EPERM，重试 40 秒仍失败 |
   | 留在应用 session 的 helper | 成功 |
   | ssh 会话里的进程 | 成功 |

   结论：macOS 把"能否卸载该挂载"和挂载所属的会话/责任进程绑定，换 session 就失去资格。
   现在 helper 不再调用 `SETSID`，仍是独立进程（比应用活得久），但留在应用的 session 里。

顺带修掉的另一个细节：sshfs 死亡时挂载有时会自己消失、有时留下死挂载；
两种情况都能收尾（前者直接 detach，后者走 `umount -f`），并且 `umount` 的
stderr 会写进 `~/Library/Logs/RemoteDrive/unmount.log`，便于下次定位。

2026-11-28 又碰到一次失败方向相反的情况：helper 记录
`无法卸载孤儿挂载: /Volumes/RemoteDrive/loopback（umount 退出码 1 …）`，随后该挂载确实卡死
（`ls` 永久阻塞，应用启动时也因 `staleMount` 放弃自动连接）。几分钟后从 ssh 会话执行
`umount -f` 立刻成功（退出码 0），挂载随即消失。所以这类失败更像**时序**问题
（应用刚退出、内核还没把挂载交还给会话），而不是权限被永久拒绝：helper 失败时会把挂载
原样留下并记日志，后续（ssh、下次启动清理）仍可清掉；彻底消除还需要 Phase 3 的
DiskArbitration/特权 helper 方案。

### 5.7 ad-hoc 签名导致每次重建都弹钥匙串授权框

现象：连接需要保存密码的连接时，系统弹出 SecurityAgent 授权框（"RemoteDrive 想要使用
您存储在钥匙串中的机密信息"），需要输入登录密码。

原因：钥匙串 ACL 记录的是**创建条目时的代码签名**。`Scripts/build-app.sh` 用
`codesign --sign -`（ad-hoc），签名就是 cdhash，每次构建都变，于是新构建读取旧条目时
不再被信任，macOS 每次都要求授权。真实签名的应用（Developer ID，带 Team ID）在升级时
签名身份不变，不会有这个问题。

处理：`KeychainStore` 启动时通过 `SecCodeCopySigningInformation` 检查当前进程是否有
Team ID：

- 有（Developer ID / 开发证书）→ 照常用登录钥匙串；
- 没有（ad-hoc 开发构建）→ 改用 `Application Support/RemoteDrive/secrets/<uuid>.secret`
  （目录 0700、文件 0600），完全不碰钥匙串，因此不会再弹框。

钥匙串里旧的 `com.remotedrive.password` 条目不会被删除（删除本身也会触发授权框），
不再读取即可；如需清理可以在"钥匙串访问"里手动删除。

### 5.8 自动化验收的两个盲区

- **Finder「位置」侧边栏**：macOS 26 的 Finder 窗口 AX 树只包含内容区，侧边栏（outline）
  不再暴露；`screencapture` / agent-desktop 截图又需要屏幕录制权限（VM 的 ssh 会话没有）。
  卷本身在 `/Volumes/RemoteDrive`、Finder 能打开并浏览子目录，这一点已自动化验证；
  侧边栏的视觉确认留给人工。
- **菜单栏状态项**：`MenuBarExtra` 的状态项在菜单栏 extras 里仍然没有名字（见 §5.4），
  只能按位置点击，自动化不可靠。

### 5.9 登录项：`notFound` 与"注册成功但状态查不到"

用 `SMAppService.mainApp`（macOS 13+ 主 app 自注册，不需要单独的 helper bundle），
UI 里只暴露一个开关：

```swift
try SMAppService.mainApp.register()   // 打开
try SMAppService.mainApp.unregister() // 关闭
SMAppService.mainApp.status           // .enabled / .notRegistered / .requiresApproval / .notFound
```

两个实测细节：

1. **全新安装的 app 一开始是 `.notFound`**，即使它就在 `~/Applications/RemoteDrive.app`。
   这不代表注册会失败——`register()` 仍然成功，之后 `status` 变成 `.enabled`。
   所以 `.notFound` 的文案不能写成"找不到应用"（会误导用户去挪 app），
   现在的文案是"系统还没登记这个应用。打开开关即可注册"。
2. **`requiresApproval`** 只在系统设置 → 通用 → 登录项与扩展里被关掉时出现。
   sheet 这时多出一个「打开系统设置的「登录项」…」按钮（`openSystemSettingsLoginItems()`），
   而不是假装已经生效。

状态在 sheet 每次出现和应用重新激活（`didBecomeActiveNotification`）时刷新，
所以用户在系统设置里改了开关，回到 app 也能看到真实状态。

**未验证的一条**：登录后是否真的自动启动。VM 没有开启自动登录（`autoLoginUser` 为空），
注销/重启会停在登录窗口，需要人工输入密码——这一步留给人工：注销后重新登录，
检查菜单栏出现 RemoteDrive 图标、`/Volumes/RemoteDrive` 已挂载且 `autoConnect` 连接已连上。



## 6. 已知差距

- **登录项**：已接 `SMAppService`（见 §5.9）；"登录后自动启动"这一条还需要人工注销验证。
- **偏好设置**：设置 sheet 目前只有登录项开关，没有全局设置页。
- **菜单栏明细**：菜单项只显示连接名和状态符号，没有逐连接的子菜单（断开/在 Finder 中显示）。
- **首次启动窗口**：窗口总在启动时打开；尚未做"仅首次/环境不满足时打开"。
- **Finder 侧边栏与菜单栏项的视觉验收**：见 §5.8，需要人工或屏幕录制权限。
- **退出后立刻重启**：新实例会重试一次被旧实例占用的连接；如果 helper 清理还没完成，
  第一次重试可能仍失败，需要再点一次「连接」。helper 若清理失败（见 §5.6 末尾），
  挂载会成为死挂载，需要手动 `umount -f` 或重启。
- **Finder Eject**：仍会报 Resource busy，Phase 3 用 DiskArbitration 接管。

## 7. 复现

```bash
# 构建 .app（ad-hoc 签名）
Scripts/build-app.sh

# 单元测试
swift test

# 安装到 VM 并启动
Scripts/install-vm-app.sh macvm.host
ssh macvm.host 'open ~/Applications/RemoteDrive.app'

# 退出并检查清理
ssh macvm.host 'pkill -TERM -f "RemoteDrive.app/Contents/MacOS/RemoteDrive"; sleep 3; mount | grep RemoteDrive'

# 退出清理回归（启动 → 等待挂载 → SIGTERM → 检查挂载/卷/run 目录/残留进程）
scp -q Scripts/vm-quit-test.sh macvm.host:bin/ && ssh macvm.host '~/bin/vm-quit-test.sh 3'

# 手动修复（应用未运行时）
ssh macvm.host '~/Applications/RemoteDrive.app/Contents/MacOS/remotedrive-unmount --all --detach'
```

helper 的日志在 `~/Library/Logs/RemoteDrive/unmount.log`，失败时会带上 `umount` 的
错误输出。
