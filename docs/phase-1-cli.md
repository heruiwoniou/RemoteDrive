# Phase 1：Core 库 + CLI（已实现并验证）

> 验证环境：macOS 26.6.2 arm64 VM + FUSE-T 1.2.9 + sshfs 1.0.2（SSHFS 2.9 / FUSE 2.9.9），Swift 6.3.3（CommandLineTools，无 Xcode）。
> 上游 Phase 0 结论见 [phase-0-findings.md](phase-0-findings.md)。

## 1. 交付内容

```text
Package.swift                         SwiftPM，products: RemoteDriveCore + remotedrivectl
Sources/RemoteDriveCore/
  Paths.swift            各种路径；runtime 目录刻意不含空格（见 §4.1）
  Connection.swift       连接模型 + 校验
  ConnectionName.swift   名称 sanitize / 去重
  ConnectionStore.swift  connections.json（0600，原子写）
  KnownHosts.swift       应用私有 known_hosts、ssh-keyscan 解析、指纹校验
  AskpassProtocol.swift  askpass 的定长协议（magic "RDAP" v1）
  ProcessRunner.swift    无 shell 的子进程执行、超时、stdout/stderr 捕获
  MountTable.swift       getmntinfo 桥接
  SparsebundleManager.swift  sparsebundle 创建/attach/detach
  SSHMaster.swift        ControlMaster 起停、远端路径预检
  SSHFSSession.swift     sshfs 挂载/卸载、就绪轮询
  CleanupService.swift   进程终止、helper 清理、umount -f、stale master 清理
  RunState.swift         运行态（0600 JSON）
Sources/remotedrivectl/main.swift   CLI + 前台 supervisor
Scripts/deploy-vm.sh                构建并部署到测试 VM
Scripts/vm-phase1-test.sh           VM 内 26 项集成测试
```

`swift build` 在只有 CommandLineTools 的主机上可直接编译；`remotedrivectl selftest`
覆盖名称规则、known_hosts 解析、askpass 编解码、连接存储、挂载表读取。

## 2. CLI

```bash
remotedrivectl doctor
remotedrivectl selftest
remotedrivectl name <raw>

remotedrivectl hostkey scan  --host H [--port P] [--type T] [--timeout S]
remotedrivectl hostkey trust --host H [--port P] [--type T]

remotedrivectl sparsebundle status|create|attach|detach

remotedrivectl mount --name N --host H --user U --path P \
    [--port P] [--key PATH] [--trust-host-key] [--read-only] [--no-reconnect] \
    [--timeout S] [--server-alive-interval S]
remotedrivectl mount --name N --ssh-config ALIAS --path P [其他选项]
remotedrivectl ssh-hosts
remotedrivectl list
remotedrivectl unmount <name>
```

`--ssh-config ALIAS` 用 `~/.ssh/config` 里的主机别名连接：HostName/User/Port/
IdentityFile/ProxyJump/Include 都由 ssh 自己应用，主机密钥用用户的
`~/.ssh/known_hosts` 校验（与 `--host/--user` 互斥）。`ssh-hosts` 列出 config
里的具体主机及 `ssh -G` 解析结果。详见 [phase-2-app.md §5.10](phase-2-app.md)。

`mount` 在前台运行 supervisor：Ctrl-C / SIGTERM / SIGHUP 都会走统一清理路径。

`mount` 的顺序是刻意设计的：

1. 同名连接已在运行时**先拒绝**（避免覆盖正在使用的 socket / 挂载点）；
2. 挂载点非空且未挂载时拒绝；
3. attach sparsebundle；
4. 校验主机密钥（未知则报错退出，`--trust-host-key` 才写入）；
5. 启动 ControlMaster（认证、主机密钥、keepalive 都在这一步完成）；
6. 通过 master 预检远端目录（存在性 / 可写性分开判断）；
7. 启动 sshfs（`ControlMaster=no`、`BatchMode=yes`，复用 socket）；
8. 轮询挂载表直到就绪，写 RunState，进入 supervisor。

任何一步失败都会回滚：卸载 sshfs、退出 master、删除 socket，不留残进程。

## 3. 验证结果

在 VM 中执行 `Scripts/vm-phase1-test.sh`，**26 项全部通过**：

| 分组 | 验证点 |
|---|---|
| 基本挂载 | MOUNTED 输出、子挂载出现在挂载表、带 `nobrowse`、`/Volumes` 只有 `RemoteDrive` |
| 读写 | 写文件、读回、删除 |
| list | 运行态列出连接 |
| 重复挂载 | 第二次 mount 退出码 1，原挂载不受影响 |
| 断线重连 | kill ssh 传输进程后挂载仍可用，自动拉起新传输，写入成功 |
| 只读挂载 | 挂载选项含 `read-only`，写入被拒绝，读取正常 |
| 未知主机密钥 | 退出码 1，打印指纹并提示 `--trust-host-key` |
| 坏远端路径 | 1 秒内失败并明确报「远端目录不存在」，不启动 sshfs、不卡死 |
| 卸载清理 | 子挂载消失、state/socket/挂载点全部删除、无残留 sshfs/master 进程 |

额外手工验证：

- `sparsebundle detach`（空闲时）成功；有子挂载时 `hdiutil` 返回 `Resource busy`，CLI 报错且不破坏卷。
- sparsebundle 被 detach 后再 `mount`，会先 attach 再挂载。
- `hostkey trust` 幂等：已存在时提示「已信任，无需更新」。
- 不可达端口扫描返回「无法连接主机：SSH 端口不可达」，不抛出原始 `Broken pipe` 噪声。

## 4. 新发现（Phase 0 未覆盖）

### 4.1 运行时文件必须放在无空格路径

OpenSSH 的 `-o Option=value` 与 FUSE-T 的选项解析器**都会在空格处截断**：
`-o UserKnownHostsFile=/Users/x/Library/Application Support/...` 会被当成
`/Users/x/Library/Application`，导致「No ED25519 host key is known」。

因此 socket、known_hosts、run state 统一放在 `~/.remotedrive`（可用
`REMOTEDRIVE_RUNTIME` 覆盖）；只有 sparsebundle / connections.json 留在
`~/Library/Application Support/RemoteDrive`。`SSHFSSession` 仍会拒绝含空格的
control / known_hosts 路径作为兜底。

### 4.2 `ssh -O check` 的结果在 stderr

"Master running (pid=...)" 写到 **stderr**。只看 stdout 会让每一次 `-O check`
都误判为失败——Phase 1 初版就踩了这个坑，表现为「ControlMaster 没有运行」。

### 4.3 `ssh -f` 返回早于 socket 就绪

`ssh -f` 退出时 control socket 可能还没建好。启动后需要短暂轮询 `-O check`
（当前 5 秒、100ms 间隔），否则会随机失败。

### 4.4 FUSE-T 接受 `-o ro`

挂载表中出现 `read-only`，写入返回「Read-only file system」，读取正常。
只读模式可以在 Phase 2 直接作为连接选项暴露。

### 4.5 socket 文件被删的 master 会永久泄漏

`-O exit` 只能通过 socket 触达。如果 socket 文件先被删掉（崩溃、手动清理、
旧版本逻辑），master 进程就再也无法优雅退出。现在 `SSHMaster.start` / `stop`
都会按命令行扫描 `/usr/bin/ssh -M ... <socketPath>` 并终止这类孤儿进程。

### 4.6 覆盖正在执行的二进制会让该路径"中毒"

用 `scp`/`cp` 直接覆盖一个**正在被进程执行的**可执行文件后，macOS 会对该
inode 的后续 exec 直接 SIGKILL（exit 137），即使文件内容完全正确、`codesign`
正常。复制到新路径执行则正常。

部署方式改为：先拷到同目录临时名，再 `mv` 覆盖（新 inode）。见
`Scripts/deploy-vm.sh`。

### 4.7 重复 mount 会先破坏旧连接再失败

早期实现里，第二次 mount 同名连接会先删掉旧 socket、起新 master，最后才在
"挂载点非空"处失败，把正在工作的连接打断。现在在流程最前面用 RunState +
进程存活检查拒绝重复挂载。

## 5. 尚未覆盖

- **密码 / keyboard-interactive 认证的完整链路**：核心库已支持（`ConnectionAuth`、
  askpass 环境变量、`AskpassProtocol`），但 CLI 没有 askpass helper 进程，
  只能走 key / agent。密码路径的**失败分支**已在 Phase 0 用 ControlMaster 验证
  （认证失败时 master 返回非零，sshfs 根本不会启动）；成功分支要等 Phase 2
  的 askpass server。
- **单元测试**：主机只有 CommandLineTools，既没有 XCTest 也没有 swift-testing，
  所以用 `remotedrivectl selftest` 替代；安装 Xcode 后应迁移到正式测试目标。
- **Finder Eject 协调**：子挂载活动时 `hdiutil detach` 报 Resource busy，需要
  Phase 3 用 DiskArbitration 拦截并先断开子挂载。
- **自动重连 / 休眠唤醒**：`-o reconnect` 已验证能扛住传输进程被杀；休眠唤醒、
  长时间断网后 sshfs 请求的超时表现还没测。
- **开机自启、菜单栏 UI**：属于 Phase 2。

## 6. 在 VM 中复现

```bash
# 主机：构建并部署（使用 rename 方式，避免 §4.6 的坑）
Scripts/deploy-vm.sh macvm.host

# VM：运行集成测试
scp Scripts/vm-phase1-test.sh macvm.host:/tmp/
ssh macvm.host 'bash /tmp/vm-phase1-test.sh'
```

前置条件：FUSE-T + sshfs 已安装，`~/.ssh/loopback` 已授权，
sparsebundle 已由 `remotedrivectl sparsebundle create` 创建。
