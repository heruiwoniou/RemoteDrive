# 维护与更新

面向后续维护者的操作手册：怎么构建、怎么验证、哪些不变量不能破坏、出问题先看哪里。
分阶段的设计与踩坑记录在 [phase-0](phase-0-findings.md) / [phase-1](phase-1-cli.md) /
[phase-2](phase-2-app.md) 里；本文只保留"今天要动手时"需要的信息。

## 1. 常用命令

```bash
swift build                     # 全部目标（Core、CLI、App、askpass、unmount helper）
swift test                      # swift-testing 单元测试（当前 68 项）

Scripts/build-app.sh            # 组装 build/RemoteDrive.app（ad-hoc 签名）
Scripts/install-vm-app.sh       # 构建并安装到测试 VM，~ /Applications/RemoteDrive.app
Scripts/deploy-vm.sh            # 构建并把 CLI + 两个 helper 装到 VM 的 ~/bin

swift run remotedrivectl doctor
swift run remotedrivectl mount --name dev --ssh-config dev --path ~/
swift run remotedrivectl unmount dev
swift run remotedrivectl ssh-hosts
```

VM（`macvm.host`，macOS 26 + FUSE-T 1.2.9 + sshfs 1.0.2）：

```bash
ssh macvm.host 'open ~/Applications/RemoteDrive.app'                 # 启动应用
ssh macvm.host 'pkill -TERM -f "RemoteDrive.app/Contents/MacOS/RemoteDrive"'  # 走正常退出清理
scp -q Scripts/vm-quit-test.sh macvm.host:bin/ && ssh macvm.host '~/bin/vm-quit-test.sh 3'
ssh macvm.host '~/bin/remotedrive-unmount --all --detach'            # 应用未运行时的修复
```

GUI 自动化用 VM 里的 `~/bin/agent-desktop/agent-desktop`（AX 树），需要真实键盘输入时加
`--headed`；`set-value` 对 SwiftUI 的 TextField 不一定提交绑定，改完要用真实输入验证。

## 2. 每次改动后的最低验证

1. `swift build` + `swift test`。
2. `Scripts/install-vm-app.sh`，启动应用，确认 autoConnect 连接都变成「已连接」。
3. 至少一轮「退出 → 重启」：退出后 `/Volumes/RemoteDrive/` 下无残留子挂载、卷已 detach，
   重启后全部自动连上（`Scripts/vm-quit-test.sh` 覆盖这一条，它会先数出 `connections.json`
   里 autoConnect 的连接数，等**全部**子挂载出现后才退出）。
4. 碰了挂载/清理/helper 相关代码时，**必须**再用一个只读连接跑一遍：只读挂载的 helper
   命令行带 `-r`，历史上就是因为匹配不到它而留下死挂载（见 phase-2 §5.12）。VM 里保留
   `home.host`（只读、autoConnect）就是为这条回归。
5. 碰了 CLI 参数或核心挂载流程时，跑 `Scripts/vm-phase1-test.sh`（35 项集成测试）。
6. 碰了偏好设置/启动行为时：改一遍默认值确认写进 `defaults read com.remotedrive.app`、
   新建连接按新默认值预填；关掉「启动时打开主窗口」重启确认没有窗口，再用
   `open RemoteDrive.app` 确认窗口能回来。跑退出测试前先关掉浏览 RemoteDrive 的 Finder
   窗口，否则清理会走 DiskArbitration 兜底，耗时可能超过脚本的等待窗口。
7. 碰了断线/唤醒 supervisor 时：`kill -TERM` 一个 sshfs，确认状态出现断开原因、残留挂载被
   清理并在 ~20 秒内重挂；`kill` 一个 ControlMaster，确认约两拍（60 秒）后整条会话重建；
   再从菜单栏手动断开一次，确认 30 秒内没有自动重连；最后跑 `Scripts/vm-quit-test.sh 3`。
8. 碰了弹出协调时：有连接时 `diskutil unmount /Volumes/RemoteDrive` 应返回中文 dissenter
   并自动断开全部连接；子挂载清空后再执行一次应成功（`diskutil eject` 则整盘弹出）。
   随后从菜单「全部连接」确认能重新 attach 并挂载，最后跑 `Scripts/vm-quit-test.sh 3`
   （helper 的 detach 不能被自己的 approval 拦住）。

## 3. 不变量（改动时不要破坏）

**退出清理**

- 应用内退出只做两件事：杀掉 sshfs、停掉对应 FUSE-T helper；**不要在应用里 `umount`**，
  真正的卸载/卷 detach 交给 `remotedrive-unmount`（同 session、不 `SETSID`，见 phase-2 §5.6）。
- 卸载失败时**保留 run state**：它把挂载点和连接关联起来，下次启动才能按连接重试，
  而不是把挂载当孤儿。
- 只有"挂载点已不在挂载表里"才删除挂载点目录、清 run state。
- force 清扫 master 之后要删掉 run 目录里的 `*.sock`：退出可能发生在"master 已起、
  state 未写"的窗口里，socket 会留到下次启动。该清扫只在没有更新实例运行时执行。
- 旧 helper 与新实例必须串行：应用启动时先 `CleanupService.waitForUnmountHelper`（最多 15 秒），
  helper 在每步卸载/清扫/detach 前用 `abortCheck` 重读 `app.pid`，发现别的实例登记过就中止
  （日志 `aborted=newer-instance`）。否则旧 helper 会把新实例刚挂上的挂载卸掉、把卷 detach。

**死挂载**

- 死挂载上的任何文件系统调用都可能永久阻塞。判断"有没有挂载"只用 `MountTable`
  （`getmntinfo`），不要用 `FileManager.fileExists`、`contentsOfDirectory`、
  `URL(fileURLWithPath:)`、`URL.standardizedFileURL`——它们会 `stat`。
- 删除空的挂载点目录用 `rmdir(2)`（`CleanupService.removeMountPointIfEmpty`）：
  它不读目录，非空时返回 `ENOTEMPTY`。用 `FileManager` 枚举会在死挂载上卡死 helper。
  但 `rmdir` 自己也可能在内核里永久阻塞（死挂载的 dentry 已经消失、`mount` 里却还有记录），
  所以它在后台队列执行、最多等 3 秒，同一路径只允许一个在途调用。不要改回同步调用。
- 需要给系统传路径时用 `CFURLCreateWithFileSystemPath`（DiskArbitration 路径就是这么做的）。
- `umount -f` 被拒（EPERM）时走 `DiskArbitrationUnmount`（`DADiskUnmount` + force）。
  它必须在独立线程执行、带超时，并且同一个挂载点只允许一个在途尝试。
- 内核里不可中断的调用无法从进程内部限时，所以 `remotedrive-unmount` 带 180 秒看门狗：
  超时记日志并 `_exit(1)`，不留僵尸 helper。

**FUSE-T helper 识别**

- 只读挂载的命令行是 `<helper> --volname <name> -r --dontbrowse=true <mountpoint>`，
  所以 `CleanupService.findHelperPID` 用 token 匹配 `--volname <name>`，
  不要求后面紧跟 `--dontbrowse`。改这里之前先看 `Tests/RemoteDriveCoreTests/CleanupServiceTests.swift`。
- 诊断命令：`ps -axo pid,command | grep -- "--dontbrowse=true"`。

**SSH 层**

- `~/.ssh/config` 别名模式下，别名原样作为 ssh/sshfs 的 destination，
  不要再传 `-p` / `UserKnownHostsFile`，否则会覆盖 HostName/Port/ProxyJump。
- 远端路径 `~` 由已认证的 ControlMaster 执行 `printf '%s' "$HOME"` 展开
  （sftp-server 和带引号的预检命令都不展开 `~`）；`~user` 直接拒绝。
- 运行时路径（ControlPath、known_hosts、socket）不能含空格，FUSE/OpenSSH 的选项解析会断。
- askpass 通过 `SSH_ASKPASS` / `SSH_ASKPASS_REQUIRE=force` / `DISPLAY` /
  `REMOTEDRIVE_ASKPASS_*` 几个变量接到 ssh（其余环境变量照常继承）；ssh 用 `getpwuid`
  找家目录，不依赖 `HOME`。
- GUI 应用从 launchd 启动时**没有 `SSH_AUTH_SOCK`**，`.agent` 认证在应用里不可用，
  需要密码/口令走 askpass。

**断线/唤醒 supervisor**（phase-2 §5.14）

- `desired: Set<UUID>` 是"用户想要挂载"的唯一来源：`connect` 加入，`disconnect`、拒绝主机密钥、
  `shutdown` 移除。所有自动恢复（重连、网络恢复、唤醒）只处理 `desired` 里的连接——
  手动断开后不能被唤醒或健康检查拉回来。
- 退避有界：`ReconnectPolicy` 固定 2/4/8/16/32/60 秒、最多 6 次；手动连接与系统恢复事件
  重置预算。不要改成无限重试（服务器下线时会不断 spawn ssh/sshfs）。
- 退出监听和健康检查都不得碰挂载点：只用 `engine.isRunning`（进程）、`MountTable.isMounted`
  （getmntinfo）、日志文件。`ssh -O check` 会 spawn 一个 ssh，必须在后台线程跑。
- master 需要连续两拍（约 60 秒）判定死亡才重建；sshfs 退出立即上报。重建走
  `engine.unmount()` → 退避重挂，卸载必须在后台线程。
- 重试遇到 `.staleMount` 必须先 `recoverStaleMount`（20 秒清理窗口）再重连，不能在
  `retrying` 时跳过——否则 6 次重试全部撞在残留挂载上，还会留下死挂载。

**弹出协调（DiskArbitration approval）**（phase-2 §5.15）

- approval 回调运行在 coordinator 自己的串行队列上。**不要**在同一个 session 上再注册会
  反过来查询 diskarbitrationd 的回调（例如 description-changed + `DADiskCopyDescription`）：
  diskarbitrationd 等 approval 回复时，回调队列却在等它，`diskutil unmount` 永久挂起。
  卷是否还挂着用 `MountTable` 在健康检查里轮询。
- `shutdown()` 必须在启动 `remotedrive-unmount` 之前调用 `ejectCoordinator.stop()`（只置
  inactive，不注销回调），否则 helper 的 `hdiutil detach` 会被本应用的 dissenter 拒绝。
- approval 里只允许读 `MountTable`；不得 stat 卷或子挂载。
- dissenter 不需要 root（普通进程即可），不要为了它引入特权 helper。
- `SparsebundleManager` 的 `attach`/`detach`/`ensureAttached` 必须持有进程内
  `NSRecursiveLock`：多个连接会并发发现卷未挂载并同时 `hdiutil attach`，失败方报
  `no mountable file systems`，还会留下"盘已 attach、卷未 mount"的状态。

**启动顺序**

- `checkSetup → reconcile → autoConnect`。反过来会让窗口卡在"正在检查环境…"（reconcile
  遇到死挂载可能要十几秒）。

## 4. 故障排查

| 症状 | 先看 | 处理 |
|---|---|---|
| 状态显示「残留挂载无法自动清理：…」 | 状态里的 `umount`/`DiskArbitration` 详情、`~/Library/Logs/RemoteDrive/unmount.log`、`mount \| grep RemoteDrive/` | 应用会自动清理 20 秒；仍失败则 `sudo umount -f <挂载点>`，再点「连接」。若反复出现，按 §3「FUSE-T helper 识别」检查 helper 是否残留 |
| 子挂载卡死（`ls` 不返回） | `mount` 里还有 `fuse-t:/<name>`，但 `ps` 里没有 sshfs/helper | 从另一个会话 `umount -f`（通常成功）；再不行 `~/bin/remotedrive-unmount --all --detach` |
| `remotedrive-unmount` 一直不退出 | `sample <pid> 1`，看是否停在 `rmdir`/`readdir`/`hdiutil`/`getmntinfo`；`tail ~/Library/Logs/RemoteDrive/unmount.log` | 180 秒看门狗会自己退出并记日志；期间可以先 `kill -9`，再从 ssh `umount -f` |
| 挂载记录卸不掉：`umount -f` 报 `No such file or directory`、`diskutil unmount force` 失败，但 `mount` 里还在 | `hdiutil detach -force /Volumes/RemoteDrive` | 可能先报 `drive not detached`，卷随后消失；再启动应用会重新 attach 并挂载（见 phase-2 §5.13） |
| 应用一直停在「正在检查环境…」 | `sample <pid> 1`，看启动任务栈是否停在 `lstat`/`stat` | 死挂载上做了 stat：清掉挂载后重启应用；并按 §3 修正调用点 |
| 连接报 `SSH 连接失败:` 后面只有 debug1 头几行 | `~/Library/Logs/RemoteDrive/<name>-master.log` 末尾 | 常见是认证没走通（agent 不可用、key 口令未输入、known_hosts 未接受）；`ssh <alias>` 在终端验证 |
| 重启后连接没自动连 | `~/.remotedrive/run/app.pid`、`connections.json` 的 `autoConnect`、登录项状态 | 手动点「连接」；确认 helper 没有把新实例的挂载当成残留（`app.pid` 保护） |
| 状态停在「已自动重连 6 次仍未成功」 | `/usr/bin/log show --last 10m --predicate 'subsystem == "com.remotedrive"'`（VM 的 zsh 里 `log` 是内建命令，必须写全路径） | 重连预算用尽：先查主机/网络是否恢复，再手动点「连接」（会重置预算）。若日志里一直 `staleMount`，按 §3 检查残留挂载是否清理不干净 |
| master 被杀后一分钟内挂载不可用 | 日志 `health: master gone for …, rebuilding` | 设计如此：两拍确认 + 卸载 + 退避重挂；等待自动恢复，不要在此期间访问该挂载 |
| Finder 弹出 `RemoteDrive` 报 "Finder is using it" | 应用是否在运行、`mount \| grep RemoteDrive/` | 有连接时应看到中文 dissenter 并自动断开，几秒后再次弹出即可；应用未运行则先启动应用或手动「全部断开」。子挂载单独弹出仍会失败（见 phase-2 §5.15） |
| 保存密码时弹系统钥匙串授权 | 构建方式 | ad-hoc 构建改用 `Application Support/RemoteDrive/secrets/*.secret`，见 phase-2 §5.7 |
| 登录项显示 `notFound` | `SMAppService` 状态 | 先在「系统设置 → 通用 → 登录项」确认；`notFound` 常见于开发构建，见 phase-2 §5.9 |
| 重建后应用/CLI 一执行就被 SIGKILL（exit 137） | 是否覆盖了正在运行的二进制 | 用 `Scripts/deploy-vm.sh` / `install-vm-app.sh` 的"拷贝成临时名再 rename"方式 |

## 5. 依赖升级（FUSE-T / sshfs / macOS）

1. 记录新版本号（`mount` 输出里的 `fuse-t:`、`sshfs --version`），更新 README 与
   phase-2 的验证记录。
2. 在 VM 里装新版本后，先跑 `Scripts/vm-phase1-test.sh`，再跑 `Scripts/vm-quit-test.sh 3`。
3. 用 `ps -axo pid,command | grep -- "--dontbrowse=true"` 确认 helper 的命令行形状没变
   （`--volname`、`--dontbrowse`、只读时的 `-r` 位置）。变了就同步 `CleanupService`。
4. 升级 macOS 后重点回归：Finder「位置」、`-o nobrowse`、`SMAppService` 登录项、
   DiskArbitration 卸载。

## 6. 文档地图

| 文件 | 内容 |
|---|---|
| `README.md` | 项目简介、当前状态、构建入口、已知限制 |
| `docs/architecture.md` | 组件划分、数据流、清理顺序等设计约束 |
| `docs/phase-0-findings.md` | FUSE-T/sparsebundle 的可行性结论与早期坑 |
| `docs/phase-1-cli.md` | Core/CLI 的实现与集成测试记录 |
| `docs/phase-2-app.md` | 应用形态、功能状态、验证记录、踩坑（§5.x 是主要参考） |
| `docs/roadmap.md` | 分阶段计划与剩余工作 |
| `docs/maintenance.md` | 本文：日常维护与排查 |

改行为时同步更新对应文档：功能状态改 `phase-2-app.md` §3/§4，新坑加 §5.x，
不变量或流程改动更新本文 §3。
