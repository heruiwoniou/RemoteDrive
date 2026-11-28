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
| 直接使用 `~/.ssh/config` 的主机别名连接（HostName/User/Port/IdentityFile/ProxyJump/Include） | 已实现（见 §5.10） |
| 远端路径默认 `~/`，支持 `~`、`~/…`（挂载前展开成远端 `$HOME`） | 已实现（见 §5.11） |
| 主机密钥确认 sheet（指纹列表，变化时拒绝） | 已实现 |
| 密码/口令提示 sheet + 保存（钥匙串或 0600 文件，见 §5.7） | 已实现 |
| 首次启动环境检测（FUSE-T / sshfs / sparsebundle）+ 重新检测 | 已实现 |
| 启动时 attach sparsebundle、自动连接 autoConnect 连接 | 已实现 |
| 退出（菜单、SIGTERM、强退）时卸载全部 + detach 卷 | 已实现：应用约 0.5 秒退出（两条连接各等 sshfs/helper 收尾），清理交给独立 helper（见 §5.6） |
| 崩溃后重启清理残留挂载/状态 | 已实现（`StaleStateReconciler`，CLI `cleanup` 与 `remotedrive-unmount` 同源）；连接遇到残留挂载时自动定点清理并重连，`umount` 被拒时改用 DiskArbitration（见 §5.12） |
| 挂载进行中退出（例如密码 sheet 还没填） | 已实现：取消并清理，约 100 ms 退出 |
| 退出后立刻重启 | 已实现：旧连接被清理，新实例的挂载受保护并自动重试 |
| 单元测试（swift-testing） | 已实现，68 项（`swift test`） |
| 登录项（SMAppService） | 已实现：偏好设置「通用」页的「登录时启动」开关，`register`/`unregister`、状态文案与 `requiresApproval` 引导（见 §5.9） |
| 偏好设置窗口 | 已实现：独立「RemoteDrive 设置」窗口（菜单「设置…」/⌘, 与主窗口齿轮按钮），三个标签页——通用（登录项、启动时打开主窗口）、新建连接（默认远端路径、只读、自动连接、断线重连、保活间隔）、高级（打开日志/运行状态目录、恢复默认设置）。值即时写入 `UserDefaults`（`pref.*`），新建连接编辑器据此预填（见 §5.13） |
| 启动行为 | 已实现：`pref.openMainWindowOnLaunch` 为关时启动只留菜单栏图标；`open`/Finder 再次启动应用会调 `applicationShouldHandleReopen` 打开主窗口 |
| 断线/唤醒 supervisor | 已实现：监听 sshfs 退出并上报原因（附 sshfs 日志末行）；`NWPathMonitor` + 唤醒通知触发恢复；30 秒健康检查（sshfs 存活 + `ssh -O check` 两拍判定）；指数退避重连 2/4/8/16/32/60 秒、最多 6 次；手动断开不重连（见 §5.14） |
| Finder Eject 协调 | 已实现（MVP+）：应用注册 DiskArbitration 的 unmount/eject approval；卷内还有子挂载时用中文 dissenter 拒绝（Finder 显示原因），同时自动「全部断开」，用户再次弹出即可成功；卷路径取自 DA 描述，子挂载计数只读 mount table（见 §5.15） |

## 4. 验证记录

VM（macOS 26.6.2，解锁会话）中的自动化结果：

| 场景 | 结果 |
|---|---|
| 启动 | attach 卷并自动挂载 autoConnect 连接（key 认证） |
| 退出（SIGTERM，共 8 轮） | 应用 138–161 ms 退出；helper 在 1–2 s 内卸载子挂载、清空 run 目录并 detach 卷 |
| 挂载中退出（密码提示未填，共 5 轮） | 应用 89–100 ms 退出；askpass helper 立即失败，master 被清扫，无残留 |
| 退出后立刻重启（共 3 轮） | 旧连接被 helper 清理，新实例重新挂载成功，卷不被 detach |
| 退出后 0.5 秒重启（抢挂载） | 旧 helper 日志出现 `newer instance <pid> appeared: aborting teardown` / `aborted=newer-instance`，不 detach；新实例等旧 helper 退出后挂载，两条子挂载的 sshfs 父进程都是新实例，`ls` 两边正常 |
| 添加连接（编辑器） | 打开 sheet、填写字段、保存后列表与 `connections.json` 出现新连接 |
| 删除连接（右键菜单） | 菜单项「删除」生效，列表与 `connections.json` 同时移除 |
| Finder 浏览 | `/Volumes/RemoteDrive` 在 Finder 中打开，子目录 `loopback` 可浏览（1 项） |
| CLI 回归 | `Scripts/vm-phase1-test.sh` 35 项全过 |
| 单元测试 | `swift test` 68 项全过（Xcode 27.2 许可接受后可用） |
| 密码存储（ad-hoc 构建） | 连接 passkey 时不再出现系统授权弹框；密码写入 `Application Support/RemoteDrive/secrets/*.secret`（0600），再次连接静默复用 |
| 退出清理的 umount 路径 | 构造"sshfs 已死但挂载仍在"的场景，helper 用 `umount -f` 成功清理（见 §5.6） |
| 登录项开关 | 打开「设置」→ 勾选「登录时启动」：勾选后状态变为 `enabled` 并显示「已启用…」；取消后回到 `notRegistered`（「未启用：登录后需要手动打开 RemoteDrive。」）；退出应用再启动，开关仍为开启，说明 BTM 已持久化 |
| 偏好设置窗口（三页） | 主窗口齿轮按钮打开「RemoteDrive 设置」，AX 树里 `tablist` 有 通用/新建连接/高级 三个 `radiobutton`；「通用」显示登录项与「启动时打开主窗口」两个开关；「新建连接」显示默认远端路径文本框、三个默认开关和保活间隔 `incrementor`；「高级」显示「打开日志文件夹」「打开运行状态文件夹」「恢复默认设置」 |
| 偏好设置持久化 | 改默认远端路径为 `/srv/data`（真实键盘输入，`set-value` 不提交 SwiftUI 绑定）、打开「默认只读挂载」「默认启动时自动连接」：`defaults read com.remotedrive.app` 出现对应 `pref.*` 键；重启应用后 UI 仍显示这些值 |
| 新建连接预填 | 按上面的偏好新建连接：编辑器 sheet 的「远端路径」预填 `/srv/data`，「只读挂载」「启动时自动连接」均已勾选 |
| 恢复默认设置 | 「高级」→「恢复默认设置」弹出确认 alert（取消/恢复）；点「恢复」后 `pref.*` 回到 `~/`、只读与自动连接关闭、断线重连开启、保活 15 秒，「新建连接」页同步刷新 |
| 启动不打开窗口 | 关闭「启动时打开主窗口」→ 退出重启：应用进程在跑但 `list-windows` 为空；再次 `open RemoteDrive.app` 触发 `applicationShouldHandleReopen`，主窗口出现（这是窗口关掉后唯一可靠的找回方式，见 §5.4） |
| ssh config 别名（CLI） | VM 的 `~/.ssh/config` 加入 `Host rd-loopback`（HostName localhost、User macvm、IdentityFile ~/.ssh/loopback）后，`remotedrivectl mount --name cfgtest --ssh-config rd-loopback --path /Users/macvm` 1 秒内挂载成功，`ls` 可浏览；`unmount` 正常；`ssh-hosts` 列出 3 个别名及解析结果 |
| ssh config 别名（未知主机密钥） | `Host rd-unknown`（HostName 127.0.0.1，key 未在 known_hosts 中）挂载失败并提示「首次连接 rd-unknown：请先在终端运行 ssh rd-unknown 确认主机密钥，然后重试。」 |
| ssh config 别名（GUI） | 新建连接 → 连接方式选「使用 ~/.ssh/config」→「选择…」列出 `~/.ssh/config` 中的主机 → 选 `rd-loopback` 后显示解析结果「→ macvm@localhost」→ 添加后列表显示 `rd-loopback:/Users/macvm/Downloads`，点连接 1 秒内挂载；右键删除后列表与 `connections.json` 同步移除 |
| 远端路径 `~/` | 新建连接的远端路径默认 `~/`；CLI `--path "~/"` 解析为 `/Users/macvm` 后挂载，`ls` 看到家目录内容；`--path "~/Downloads"` → `/Users/macvm/Downloads`；`--path "~bob/x"` 被拒绝并提示改用绝对路径或 `~/…` |
| 只读挂载退出/重启（3 轮） | 同时挂载 loopback（读写）与 home.host（只读，`~/`）：`Scripts/vm-quit-test.sh 3` 全过 —— 等两条子挂载都出现后 SIGTERM，应用 ~0.5 秒退出，子挂载全部消失、卷 detach、run 目录清空、无 helper 残留；重启后两条 autoConnect 连接都自动连上，无 `staleMount` 报错（见 §5.12） |
| GUI 新建 `~/` 别名连接 | 「添加连接」→ 名称 `tilde-test` → 连接方式「使用 ~/.ssh/config」→ SSH 主机 `rd-loopback`（显示「→ macvm@localhost」）→ 远端路径保持默认 `~/` → 添加后列表显示 `rd-loopback:~/`；点连接后 1 秒内挂载，`ls /Volumes/RemoteDrive/tilde-test` 列出远端家目录（Applications、Desktop、Documents…） |
| 断线重连（kill sshfs） | 两条连接挂载后 `kill -TERM` loopback 的 sshfs：日志 `session ended loopback status=0: 连接已断开（sshfs 退出码 0）`、`retry loopback #1 in 2s`；退出留下的 FUSE-T 挂载记录让重试先报 `staleMount`，应用定点清理后重连，约 20 秒后日志 `mounted loopback`，新 master/sshfs 起来，`ls` 恢复正常 |
| 手动断开不重连 | 菜单栏点 loopback（等同「断开」）：`unmount start loopback` → sshfs 被杀后 `umount` 第一次 14 秒被拒、第二次 1.7 秒清掉，共 17 秒；之后 30 秒内没有新 sshfs，也没有重试日志 |
| ControlMaster 死亡重建 | `kill` home.host 的 `ssh -M`（sshfs 仍在）：两次健康检查（约 35 秒）后日志 `health: master gone for home.host, rebuilding`，应用卸载旧会话并按退避重挂，新 master + sshfs 起来，`ls` 正常 |
| 网络恢复 | 网络状态回到 `.satisfied` 时日志 `system reachable again: restoring desired connections`，两条连接在 1 秒内重新 `mounted`（唤醒通知与路径变化共用同一条恢复路径） |
| 弹出卷（有连接） | `diskutil unmount /Volumes/RemoteDrive` 返回 `failed to unmount: 'RemoteDrive 还有 2 个连接，正在自动断开；请几秒后再次弹出。'`；应用日志 `eject requested: disconnecting all connections`，两条连接在 ~17 秒内卸载，卷本身保持挂载 |
| 弹出卷（无连接） | 子挂载清空后再次 `diskutil unmount` 成功；`diskutil eject` 也能把 sparsebundle 整盘弹出（`Disk /Volumes/RemoteDrive ejected`），应用不再报错 |
| 弹出后重新连接 | 卷被弹出/卸载后从菜单「全部连接」：应用重新 attach sparsebundle 并挂上两条连接，`ls` 正常；并发 attach 不再出现 `no mountable file systems`（§5.15 的串行化修复） |
| 弹出协调 + 退出 | 带 coordinator 跑 `Scripts/vm-quit-test.sh 3` 仍全过：helper 的 detach 不被 approval 拦截，应用 ~0.5–4.6 秒退出，子挂载/卷/run 目录/进程全部清空 |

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

3. **退出后立刻重启会和新实例抢挂载**（2026-11-28 观察到）：旧 helper 卸载慢的时候
   （DiskArbitration 兜底、每次 `umount` 等 5 秒），新实例已经 attach 卷、在同一批挂载点上
   重新挂载；旧 helper 接着把**新挂载**卸掉、把卷 detach，于是新实例的 autoConnect 全部失效，
   `vm-quit-test.sh` 的下一轮看到 0 个子挂载。现在两道闸：
   - 应用启动时先 `CleanupService.waitForUnmountHelper(timeout: 15)`，等旧的
     `remotedrive-unmount` 退出再 attach/挂载（正常情况下只多等 1–2 秒）；
   - helper 在每次卸载/清扫/detach 之前用 `abortCheck` 重新读 `app.pid`：一旦发现有别的
     活实例登记过，立即中止（日志 `aborted=newer-instance`），不碰它的挂载和卷。

顺带修掉的另一个细节：sshfs 死亡时挂载有时会自己消失、有时留下死挂载；
两种情况都能收尾（前者直接 detach，后者走 `umount -f`），并且 `umount` 的
stderr 会写进 `~/Library/Logs/RemoteDrive/unmount.log`，便于下次定位。

2026-11-28 又碰到一次失败方向相反的情况：helper 记录
`无法卸载孤儿挂载: /Volumes/RemoteDrive/loopback（umount 退出码 1 …）`，随后该挂载确实卡死
（`ls` 永久阻塞，应用启动时也因 `staleMount` 放弃自动连接）。几分钟后从 ssh 会话执行
`umount -f` 立刻成功（退出码 0），挂载随即消失。当天的真正根因是只读挂载的 helper
从未被杀掉（见 §5.12）；对已经形成的死挂载，现在由 DiskArbitration 兜底卸载。

同一天还观察到 helper **自己卡住**：进程一直不退出，`sample` 显示栈停在
`CleanupService.forceUnmountAndWait` 内部（最可能是其中的 `MountTable.isMounted` →
`getmntinfo` 被死挂载拖住，超时循环因此永远走不到）。这时 `kill -9` 掉 helper、再从 ssh
`umount -f` 即可恢复。后来复现到更具体的一处：栈停在
`StaleStateReconciler.reconcile → CleanupService.removeMountPointIfEmpty`，是里面的
`readdir` 在死挂载上阻塞。该函数已改为 `rmdir(2)`，helper 也加了 180 秒看门狗（§5.12 第 7、9 条）。
后来在同一栈上又见到 `rmdir` 本身阻塞：现在它被放到后台线程、最多等 3 秒（§5.13）。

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

### 5.10 用 `~/.ssh/config` 的主机名连接

目标：已经在 `~/.ssh/config` 里配好（含 `ProxyJump`、`Include`、多份 `IdentityFile`）
的主机，不再需要把 HostName/端口/用户/密钥抄一遍。

**做法：别名原样作为 ssh/sshfs 的 destination，而不是把配置解析成字段再用。**

- `Connection.sshConfigAlias` 有值时，`ssh`、`sshfs` 收到的都是 `rd-loopback`
  （sshfs 里是 `rd-loopback:/path`），于是 OpenSSH 自己读取 config：`HostName`、
  `User`、`Port`、`IdentityFile`、`IdentitiesOnly`、`ProxyJump`、`Include` 全部生效。
  如果改成"解析后传 `-p/-l/-i user@host`"，`ProxyJump`/`ProxyCommand` 会失效，
  跳板机场景直接连不上。
- `ssh -G <alias>` 只用来**展示**解析结果和填充 `host/port/username`（列表、日志、
  RunState 需要），不参与连接。
- 认证方式新增 `.sshConfig`：不覆盖 `PreferredAuthentications`/`PubkeyAuthentication`，
  由 config 决定；app 里仍会启动 askpass，所以 config 里用密码或带口令的私钥时，
  口令框照常弹出。没有 askpass（CLI 未给 `--askpass-from-env`）时补
  `BatchMode=yes`，避免 ssh 等待终端输入。

**主机密钥**：别名连接不走应用自己的 `~/.remotedrive/known_hosts`，也不做
`ssh-keyscan`（跳板机后面的主机本地扫不到），而是让 ssh 用用户自己的
`~/.ssh/known_hosts` 校验（`StrictHostKeyChecking=yes`）。所以：

- 首次连接前要先在终端 `ssh <alias>` 确认一次；
- 密钥变化时 ssh 会拒绝，应用把日志里的
  `Host key verification failed` / `REMOTE HOST IDENTIFICATION HAS CHANGED`
  翻译成"首次连接请先在终端确认 / 密钥已变化（可能是中间人攻击）"。

**顺带修掉的一个 bug**：`SSHMaster` 启动 ssh 时带了 `-E <log>`，此时 ssh 的错误输出
写进日志文件而不是 stderr，原来的 `startFailed(result.combinedOutput)` 因此是空字符串
（界面上只显示"SSH 连接失败:"）。现在失败时把日志尾部一起带上，错误信息才有内容——
这也让上面两条主机密钥提示能真正匹配到字符串。

**UI**：连接编辑器加了「连接方式」选择：手动填写 / 使用 ~/.ssh/config。选后者时
只填别名（旁边「选择…」列出 config 里的具体主机，跳过 `*`/`?`/`!` 通配），下方实时显示
`ssh -G` 的解析结果（例如 `→ macvm@localhost`、`· ProxyJump bastion`），并提示首次连接
要在终端确认主机密钥。保存时把解析到的 host/port/username 一并写入，config 之后变化也不影响
列表显示。

**CLI**：`remotedrivectl mount --name N --ssh-config ALIAS --path P`（与 `--host/--user`
互斥），`remotedrivectl ssh-hosts` 列出 config 里的别名和解析结果。

**踩到的两个小坑**：

1. 编辑器从"手动填写"切到 ssh config 模式时，「选择…」菜单一开始是灰的：
   别名列表只在 `onAppear` 且已是别名连接时加载。现在切换模式时补加载。
2. macOS 13 的 deployment target 下不能用两参数版 `onChange(of:initial:_:)`
   （macOS 14+），用单参数版本。

### 5.11 远端路径默认 `~/`，以及为什么必须自己展开 `~`

新建连接的远端路径默认从 `/` 改成 `~/`：挂到远端根目录会把 `/etc`、`/System` 之类
整个暴露在 Finder 里，而绝大多数连接只想访问自己的家目录。

`~` 不能直接交给 ssh/sshfs：

- **预检**用 `ssh <dest> "if [ ! -d '~/Downloads' ] …"`，路径被单引号包住，
  远端 shell 不会展开 `~`，结果永远是"目录不存在"；
- **sshfs** 通过 SFTP 把路径原样发给 sftp-server，SFTP 协议里也没有 `~` 展开。

所以 `RemotePath.expand` 在 ControlMaster 建好之后用一次
`ssh -S <socket> <dest> 'printf %s "$HOME"'` 取远端 home，再做替换：

- `~`、`~/`、`~/Downloads` → `<home>`、`<home>`、`<home>/Downloads`；
- `~bob/...` 明确拒绝（要另一次登录、另一个 home，不做猜测）；
- 去掉多余的结尾 `/`，`/` 本身保持不变；
- 展开后的绝对路径才交给预检、sshfs 和 RunState；`connections.json` 里仍保存用户写的
  `~/…`，换机器/换用户后依然有效。

`~` 展开失败（比如 `$HOME` 不合法）会作为普通连接错误显示，不会留下半挂载状态。



### 5.12 只读挂载的 helper 从未被杀掉：死挂载 EPERM 的真正原因

用户报告"新建 `~/` 连接报错，重启后 loopback 也报错"。日志里循环出现的
`umount: unmount(/Volumes/RemoteDrive/xxx): Operation not permitted` 在 §5.6 里被当成
时序问题，实际是一个确定性的匹配 bug：

- 退出后 `mount` 仍显示 `fuse-t:/home.host`，但 sshfs 和 FUSE-T helper 都已不在。
- 只读挂载的 helper 命令行是
  `/usr/local/bin/<helper> --volname home.host -r --dontbrowse=true /Volumes/RemoteDrive/home.host`，
  而 `CleanupService.findHelperPID` 匹配的是固定子串
  `--volname <name> --dontbrowse=true` —— `-r` 夹在中间，**只读挂载永远匹配不到**。
  于是退出时 helper 不会被停掉，FUSE-T 的死挂载留在内核里，之后任何 `umount` 都返回
  EPERM。loopback 是读写挂载，所以之前只在 home.host（只读）上复现。

修复与配套改动：

1. `findHelperPID` 改为按 token 匹配：`--volname <name>` 后面必须是空白或行尾（顺带修掉
   `home` 前缀匹配到 `home.host` 的问题），并抽出 `isHelperCommand` 单测覆盖 `-r` 形式。
2. `umount` 仍被拒时兜底走 DiskArbitration（`DADiskUnmount` + `kDADiskUnmountOptionForce`）：
   卸载由 `diskarbitrationd` 以特权执行，能清掉 helper 遗留的死挂载（当日 12:28:49 的
   helper 日志：`unmounted=/Volumes/RemoteDrive/home.host,/Volumes/RemoteDrive/loopback detached`）。
3. **DiskArbitration 路径里不能用任何会 stat 的 Foundation API**：`URL(fileURLWithPath:)`
   内部 `lstat`，在死挂载上永久阻塞，曾经把应用启动任务卡死（所有连接停在"未连接"）。
   改用 `CFURLCreateWithFileSystemPath`，并把整个 DA 调用放到独立线程 + 超时（同一个挂载点
   只允许一个在途尝试，避免线程堆积）。
4. 卸载失败时**保留 run state**：它是"挂载点 ↔ 连接"的唯一记录，下次启动应该继续按连接
   重试，而不是当孤儿处理后再让挂载流程撞上 `staleMount`。
5. `AppModel.start()` 顺序改为 `checkSetup → reconcile → autoConnect`：带死挂载的 reconcile
   可能要十几秒，之前窗口会一直停在"正在检查环境…"。
6. 连接失败于 `staleMount` 时只清理该挂载点（`StaleStateReconciler.clearLeftoverMount`，
   20 秒重试窗口），成功后重连一次；仍失败就在状态里显示 `umount`/DiskArbitration 的具体
   原因，并提示可用 `sudo umount -f <挂载点>`。

验证过程中又暴露了三处会让清理进程"卡住"或"留下半截状态"的地方，一并修掉：

7. `removeMountPointIfEmpty` 原来用 `FileManager.contentsOfDirectory` 判断目录是否为空：
   在死挂载上 `readdir` 会永久阻塞，helper 因此挂死（`sample` 栈停在
   `StaleStateReconciler.reconcile → CleanupService.removeMountPointIfEmpty`）。改用
   `rmdir(2)`：不读目录，非空时返回 `ENOTEMPTY`，残留的 `.DS_Store` 目录留着无害。
8. 退出时的 master 清扫只杀进程、不删 socket：如果退出恰好发生在某条连接"master 已起、
   state 还没写"的窗口里，run 目录会留下 `*.sock`，下次启动的清理检查会报残留。现在
   force 清扫后一并删除 run 目录里的 `*.sock`（只在没有更新实例运行时做）。
9. `remotedrive-unmount` 加了 180 秒看门狗：内核里不可中断的调用（死挂载上的
   `readdir`、卡住的 `hdiutil detach`）无法从进程内部限时，超时就记日志并 `_exit(1)`，
   避免留下僵尸 helper。

`Scripts/vm-quit-test.sh` 也相应加强：先从 `connections.json` 数出 autoConnect 连接数，
等**全部**子挂载出现再退出（以前只要出现一个就退，可能在第二条连接挂载中途打断它），
并用 `pgrep -f -- "--dontbrowse=true"` 检查是否有 helper 残留（只读挂载正是靠这个特征漏掉的）。

复现验证（VM，同日）：连续 3 轮"退出 → 重启"，每轮退出后无子挂载、卷已 detach、
run 目录为空、无残留进程，应用 ~0.5 秒退出；重启后 loopback 与 home.host（只读、`~/`）
都自动连上；GUI 新建 `~/` 别名连接并挂载到家目录。

### 5.13 偏好设置窗口与启动行为

设置从 sheet 改成了独立窗口（「RemoteDrive 设置」，`PreferencesView` + `PreferencesModel`），
原因：sheet 挂在上一次的主窗口上，窗口关掉就没法设置；而偏好里的「启动时打开主窗口」正是
用来控制窗口是否出现的。

- 值放在 `AppPreferences`（`RemoteDriveCore/Preferences.swift`），键名 `pref.*`，每次改动
  即时 `UserDefaults.set`。读取时用 `object(forKey:) == nil` 区分"没设过"和"设为 false"，
  否则关掉开关重启会被默认值覆盖。
- 远端路径的写入是原样的（否则光标会和补全打架），在 `newConnection(username:)` 里统一
  `sanitizeRemotePath`：空、`~`、相对路径、`~user` 都回落到 `~/`。
- 新建连接编辑器的初稿来自 `PreferencesModel.shared.values.newConnection(username:)`；
  偏好只预填新连接，不回头改已有连接。
- 关掉「启动时打开主窗口」后，`applicationDidFinishLaunching` 不再 `showMainWindow()`。
  必须同时实现 `applicationShouldHandleReopen`：应用是 `.accessory`，窗口关掉后
  Finder/`open RemoteDrive.app` 是唯一可靠的入口（菜单栏项在 AX 里仍然没有名字，§5.4，
  自动化点不到；真机上用户点菜单栏图标即可）。
- 自动化注意：打启动开关时 `set-value` 不会提交 SwiftUI 的 TextField 绑定，必须
  `type --headed` 真实输入（§5.8 同款问题）。标签页在 AX 里是 `radiobutton`，
  `TabView` 的页内容会随选中项整体替换，ref 需要重新取。

这轮调试还发现 `rmdir(2)` 并非永远安全：

- 现象：一次"Finder 正开着 RemoteDrive 卷时退出"之后，`umount -f` 返回
  `No such file or directory`，挂载记录却一直在 `mount` 里；随后应用启动任务和
  `remotedrive-unmount` 的 `sample` 都停在
  `StaleStateReconciler.reconcile → CleanupService.removeMountPointIfEmpty → rmdir`
  （内核不可中断，helper 最后靠 180 秒看门狗才退出）。
- 处理：`removeMountPointIfEmpty` 仍先看 `MountTable`，然后把 `rmdir` 丢到后台队列执行，
  最多等 3 秒；同一路径只允许一个在途 `rmdir`，避免重试时堆积阻塞线程。删除失败/超时
  只留下一个空目录，下次挂载会复用，不影响启动。
- 恢复被卡住的 VM：`rmdir`/`umount`/`diskutil unmount force` 都无效时，
  `hdiutil detach -force /Volumes/RemoteDrive`（可能先报 `drive not detached`，但卷随后消失），
  再重启应用即可重新 attach 并挂载。
- 相关但不同的问题：Finder 打开着卷上的目录时，退出清理会走 DiskArbitration 兜底，
  整体可能超过 40 秒；在这段时间里重启应用，autoConnect 可能连不上。跑
  `Scripts/vm-quit-test.sh` 前先关掉 Finder 窗口。

### 5.14 断线/唤醒 supervisor

Phase 3 的第一块：sshfs 退出不再是"静默变成未连接"，而是上报原因、必要时自动重连。
实现在 `AppModel` 的 Reconnection 一节，退避规则在 `RemoteDriveCore/ReconnectPolicy.swift`，
网络/唤醒信号在 `RemoteDriveApp/Supervisor.swift`（`ReachabilityMonitor`）。

- **"用户想要挂载"集合**：`desired: Set<UUID>`。`connect` 加入，`disconnect`、拒绝主机密钥、
  `shutdown` 移除。重试、唤醒恢复都只处理 `desired` 里的连接，所以手动断开后不会被任何
  系统事件拉回来。
- **退出监听**：挂载成功后 `Task.detached { engine.waitUntilExit() }`；回到主线程时先比对
  `engines[id] === engine`，用户主动断开/退出应用时 engine 已被移除，这些退出直接忽略。
  上报文案 = `连接已断开（sshfs 退出码 N）` + sshfs 日志最后一行（≤160 字符，避免把整段
  `-o debug` 日志塞进状态栏）。
- **退避**：`ReconnectPolicy` 固定 2/4/8/16/32/60 秒，最多 6 次；状态里显示
  `…；N 秒后重连（第 k/6 次）`，用尽后显示"已自动重连 6 次仍未成功，可手动点「连接」"
  并停下——服务器真的没了就不该每 60 秒 spawn 一堆 ssh。手动连接和系统恢复事件都会
  重置预算。
- **网络/唤醒**：`NWPathMonitor` 只在状态变成 `.satisfied`（且上次不是）时回调，
  `NSWorkspace.didWakeNotification` 直接回调；两者共用 2 秒防抖（唤醒时通常两条通知前后脚到）。
  恢复只挑 `reconnect == true`、engine 已不在、且 `MountTable.isMounted` 为假的连接——
  仍然挂着的连接说明 sshfs 没死，不要动它。
- **健康检查**：每 30 秒，只检查状态 `.mounted` 的引擎。先看 `engine.isRunning`（纯进程检查，
  不碰挂载点）；再在后台线程跑 `ssh -O check`。master 连续两拍（约 60 秒）判定死亡才重建，
  避免刚唤醒、网络还没起来时误杀。重建 = 卸载旧会话（sshfs + master + 挂载）→ 走退避重挂。
- **重试时也要清残留挂载**：sshfs 被杀后 FUSE-T 的挂载记录会留在 `mount` 里，下一次
  `mount()` 必然抛 `.staleMount`。最初这段处理只在"用户点连接"时执行，重连路径直接
  重新排队，结果 6 次重试全部撞在残留挂载上、耗尽预算，还留下一个死挂载。现在
  `.staleMount` 一律走 `recoverStaleMount`（`clearLeftoverMount`，20 秒清理窗口，
  状态显示「正在清理残留挂载…」），清理成功后以 `retrying: true` 再连一次。
- 健康检查与退出监听都不允许在死挂载上做 `stat`/`readdir`：只看进程、`MountTable`、
  日志文件（§3 不变量）。
- `-O check` 每次要 spawn 一个 ssh，所以只在后台线程、30 秒一次；它失败时不要立刻
  认为连接坏了，见上面的两拍规则。

### 5.15 Finder 弹出协调

**问题**：Finder 里点 RemoteDrive 的「推出」只会得到 "The disk couldn't be ejected because
the Finder is using it."。真正原因不是 Finder，而是父卷下面还挂着 sshfs 的 NFS 子挂载，
父卷无法 unmount。

**方案**：应用用 DiskArbitration 注册 approval 回调（`VolumeEjectCoordinator`）。系统在
unmount/eject 每个卷之前都会问一遍；问到 `/Volumes/RemoteDrive` 且
`MountTable.mountedPaths(under:)` 非空时：

- 返回 `DADissenterCreate(..., kDAReturnBusy, "RemoteDrive 还有 N 个连接，正在自动断开；请几秒后再次弹出。")`，
  Finder/`diskutil` 会显示这句话，而不是笼统的 "in use"；
- 同时在主线程执行「全部断开」；用户第二次弹出时子挂载已清空，approval 返回 nil，卷正常弹出。
- 卷已经完全弹出（disappear）后，30 秒健康检查从 `MountTable` 把 `setup.volumeReady` 改回
  false；不需要额外的 DA 通知。

踩到的坑：

- **不能在 approval 的同一个串行队列上注册 description-changed 回调**。第一次实现用它来
  发现"卷被弹出了"，结果第二次 `diskutil unmount` 永久挂起（卷已经 unmount 成功，命令却不
  返回）。原因是 description 回调里调用 `DADiskCopyDescription` 会等 diskarbitrationd，
  而 diskarbitrationd 正在等排在同一个串行队列里的 approval 回复——互相等死。去掉该回调、
  改用健康检查轮询 mount table 后恢复正常。approval 回调内部的 `DADiskCopyDescription`
  （用来取卷路径）本身没有问题，但不要再往这个队列塞任何会反向查询 DA 的回调。
- **approval 不需要 root**：普通用户进程返回的 dissenter 会生效（`diskutil unmount` 报
  `Dissented by PID <app>`），所以不用要管理员密码，符合项目约束。
- **退出清理必须先停掉 coordinator**：`shutdown()` 在启动 `remotedrive-unmount` 前调用
  `ejectCoordinator.stop()`（只关开关，不注销回调）。否则 helper 的 `hdiutil detach` 会被
  自己应用的 approval 拒绝，退出清理就卡住。
- **并发 attach 的竞态**：弹出后点「全部连接」，两条连接同时发现卷不在 → 同时
  `hdiutil attach` 同一个 sparsebundle，失败方报 `attach failed - no mountable file systems`
  并留下"磁盘已 attach、卷未 mount"的状态。现在 `SparsebundleManager` 用进程内
  `NSRecursiveLock` 串行化 `attach`/`detach`/`ensureAttached`，并在锁内重新检查 `isAttached`。
- 第二次弹出偶尔仍会失败（`failed to unmount`，没有 dissenter 文案）：FUSE-T 的 helper 在
  子挂载从 mount table 消失后还要几秒才真正释放，此时卷仍被内核标记 busy。再点一次即可；
  这也是 dissenter 让用户"几秒后再试"的原因。

## 6. 已知差距

- **登录项**：已接 `SMAppService`（见 §5.9）；"登录后自动启动"这一条还需要人工注销验证。
- **偏好设置**：已有三页设置窗口（见 §5.13），但没有"仅首次启动时打开主窗口"这类条件逻辑，
  只有全局开关。
- **ssh config 别名**：主机密钥完全交给用户的 `~/.ssh/known_hosts`，别名连接不会出现应用内的
  指纹确认 sheet；首次连接需要先在终端里接受一次。
- **菜单栏明细**：菜单项只显示连接名和状态符号，没有逐连接的子菜单（断开/在 Finder 中显示）。
- **Finder 侧边栏与菜单栏项的视觉验收**：见 §5.8，需要人工或屏幕录制权限。
- **退出后立刻重启**：新实例会重试被旧实例占用的连接，连接遇到残留挂载会自动定点清理
  （`clearLeftoverMount` + DiskArbitration，见 §5.12）；目前只重连一次，清理窗口 20 秒，
  极端情况下仍需再点一次「连接」。
- **自动重连的边界**：只对勾选「断线重连」的连接生效；最多 6 次（约 2 分钟），用尽后需要手动
  点「连接」。健康检查 30 秒一轮，master 要连续两拍才重建，最坏情况下挂载会先卡住一分钟左右；
  这期间访问死挂载仍可能阻塞（FUSE-T 的行为，应用内无法规避）。
- **Finder Eject**：弹出父卷已由 DiskArbitration approval 接管（§5.15）：有连接时会提示并自动
  断开，第二次弹出即可成功。子挂载单独弹出仍会失败（不拦截子挂载），请用应用断开对应连接。
  Finder 正浏览卷时清理仍可能变慢（走 DiskArbitration 兜底）。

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
