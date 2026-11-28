# RemoteDrive Phase 0 验证报告

> 状态：已完成  
> 验证环境：macOS 26.6.2 arm64 虚拟机（VirtualBuddy），用户 `macvm`  
> 组件版本：FUSE-T 1.2.9 + sshfs 1.0.2（FUSE library 2.9.9 / SSHFS 2.9）  
> 验证日期：2026-11-27

## 1. 结论摘要

Phase 0 的目标是验证「sparsebundle 作为 Finder 中的 RemoteDrive 卷，sshfs 子挂载放在它下面」是否可行。结论是**可行**，并且已经在虚拟机中端到端跑通：

1. APFS sparsebundle 命名为 `RemoteDrive`，用 `hdiutil attach` 挂载后，**自动出现在 Finder 侧边栏的「位置」中**。
2. sshfs 子挂载放在 `/Volumes/RemoteDrive/<name>`，使用 `-o nobrowse` 后**不会**作为独立卷出现在 Finder 侧边栏；Finder 里只看到唯一的 `RemoteDrive` 卷。
3. Finder 可以直接浏览子挂载里的远端文件；展开 `RemoteDrive` 后能看到连接目录及内容。
4. `sshfs -f` 前台进程、SIGTERM 卸载、`hdiutil detach` 的顺序可以做到干净退出。
5. 杀掉 SSH 传输进程后，`sshfs -o reconnect` 能自动重建连接，挂载保持可用。
6. 认证失败或远端路径不存在时，FUSE-T 的 sshfs 会**卡住而不是退出**。因此必须用 SSH ControlMaster 做预认证和路径预检，再让 sshfs 复用已建立的连接。
7. 强制卸载的可靠 fallback 是 `umount -f <mountpoint>`；`diskutil unmount force` 在 stale NFS 挂载上可能进入不可中断等待（`U` 状态）并卡死。

这些结论已经直接影响了架构：**sshfs 不再自己处理密码/主机密钥，而是先建立一条已认证的 SSH ControlMaster，sshfs 只负责文件系统层**。

## 2. 安装与签名校验

在 guest 中下载并校验了两个官方 pkg：

```text
fuse-t-macos-installer-1.2.9.pkg
  SHA-256 a1b893740ded8ea034f1acc522ded1144f4a567a1f416daef8c1441cf2662f7f
  signed by Developer ID Installer: alex fishman (6DY7Z4SVDZ)
  notarized by Apple

sshfs-macos-installer-1.0.2.pkg
  SHA-256 8875fe7a932893cef6333288ccf6f6e3844d3fd6825ea39e878b020466d259ca
  signed by the same Developer ID Installer
  notarized by Apple
```

安装内容：

- `/Library/Application Support/fuse-t/`：`bin/go-nfsv4`、`lib/libfuse-t-1.2.9.dylib`、头文件、pkgconfig。
- `/Library/Frameworks/fuse_t.framework`。
- `/usr/local/bin/sshfs`（FUSE-T 专用构建）。

安装需要管理员权限。通过 SSH 后台会话调用 `osascript ... with administrator privileges` 时，如果屏幕已锁定，会返回 `-60007 interaction not allowed`；在 VM 的 Terminal 窗口里执行 `sudo installer` 则可以正常输入密码。安装完成后：

```text
$ /usr/local/bin/sshfs -V
FUSE library version: 2.9.9
fuse: no mount point
SSHFS version 2.9
```

FUSE-T 的 sshfs 运行时进程结构：

```text
sshfs -f ... /Volumes/RemoteDrive/<name>
└── go-nfsv4 --volname <name> --dontbrowse=true /Volumes/RemoteDrive/<name>
```

`sshfs` 内部再启动一个 `ssh -x -a ...` 传输进程。`go-nfsv4` 是 FUSE-T 的本地 NFS server，挂载在系统里表现为一个 NFS volume。

## 3. Finder「位置」验证

### 3.1 sparsebundle 创建与挂载

```bash
IMG="$HOME/RemoteDrive.sparsebundle"
hdiutil create -size 1g -fs APFS -volname RemoteDrive \
  -type SPARSEBUNDLE "$IMG" -quiet
hdiutil attach "$IMG" -noautoopen
```

结果：

```text
/dev/disk6s1 on /Volumes/RemoteDrive (apfs, local, nodev, nosuid,
  journaled, noowners, mounted by macvm)
```

`/Volumes` 本身不可写，普通用户不能预先创建 `/Volumes/RemoteDrive`。因此不要使用显式 `-mountpoint`，而是依赖 `hdiutil` 按卷名自动挂载到 `/Volumes/RemoteDrive`。

### 3.2 侧边栏结果

挂载前，Finder 侧边栏 `Locations` 下的条目：

```text
Recents, Shared, Favorites, Applications, Desktop, Documents, Downloads,
Locations, iCloud Drive, macvm, Macintosh HD, Guest, AirDrop, ...
```

挂载后：

```text
..., Locations, iCloud Drive, macvm, Macintosh HD, Guest, RemoteDrive, AirDrop, ...
```

**RemoteDrive 出现在 Locations 中**。使用 `hdiutil attach ... -nobrowse` 时则不会出现。因此产品的 sparsebundle 必须**不加** `-nobrowse`；只有 sshfs 子挂载才加 `-o nobrowse`。

卸载后 RemoteDrive 从侧边栏消失；重新 attach 后再次出现，行为可重复。

### 3.3 Finder 浏览子挂载

在 `/Volumes/RemoteDrive/loopback` 上挂载 sshfs 后，用 Finder 打开该目录：

- Finder 窗口标题为 `loopback`；
- 侧边栏 Locations 仍然只有 `RemoteDrive`，没有独立的 `loopback` 卷；
- 内容列表显示远端目录里的文件（`rd-write-test.txt`、`remotedrive-phase0` 等）；
- `RemoteDrive` 行有 Eject 按钮。

这证明「Finder 里一个 RemoteDrive 卷 + 下面多个连接目录」的产品形态成立。

## 4. sshfs 子挂载与生命周期

### 4.1 挂载命令

```bash
mkdir -p /Volumes/RemoteDrive/loopback
/usr/local/bin/sshfs -f \
  -o IdentityFile=/Users/macvm/.ssh/loopback \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o nobrowse \
  -o volname=loopback \
  -o reconnect \
  macvm@localhost:/Users/macvm/Downloads \
  /Volumes/RemoteDrive/loopback
```

挂载表：

```text
fuse-t:/loopback on /Volumes/RemoteDrive/loopback
  (nfs, nodev, nosuid, nobrowse, mounted by macvm)
```

要点：

- `-o nobrowse` 被 FUSE-T 接受，并出现在 mount options 中；
- `-o volname=<name>` 决定 `fuse-t:/<name>` 的卷标；
- 读写测试成功；
- 挂载点必须是已存在且为空的目录。

### 4.2 SIGTERM 卸载

```bash
kill -TERM <sshfs-pid>
```

结果：sshfs 在约 1 秒内退出，NFS 子挂载消失，挂载点恢复为空目录。`hdiutil detach /Volumes/RemoteDrive` 随后成功。

### 4.3 子挂载存在时 detach 父卷

在 sshfs 子挂载仍活动时：

```text
$ hdiutil detach /Volumes/RemoteDrive
hdiutil: couldn't unmount "disk6" - Resource busy
```

因此应用必须先卸载所有子挂载，再 detach sparsebundle。Finder 的 Eject 按钮也受同一限制；产品需要提供「Disconnect All」，并考虑后续用 DiskArbitration 拦截 Eject。

### 4.4 SIGKILL 与 stale mount

如果直接 `SIGKILL` 掉 `go-nfsv4`（而不是 SIGTERM sshfs）：

- sshfs 退出；
- NFS 挂载仍然留在系统里；
- 访问挂载点会 hang；
- `diskutil unmount force` 进程进入 `U`（uninterruptible wait）状态并卡住；
- `umount -f /Volumes/RemoteDrive/loopback` 以普通用户身份执行成功，挂载消失。

**设计结论**：

- 正常卸载只对 sshfs 发 SIGTERM；
- 不要主动 SIGKILL `go-nfsv4`；
- 如果出现 stale mount，清理顺序是：SIGTERM sshfs → 等待 → SIGTERM `go-nfsv4 --volname <name>` → `umount -f`；
- `diskutil unmount force` 必须带超时，不能阻塞主线程；不要把 `diskutil` 作为唯一 fallback。

### 4.5 重连

在 `-o reconnect` 下，找到 sshfs 启动的 `ssh -x -a ...` 传输进程并 `kill -KILL`：

- sshfs 保持存活；
- 出现新的 `ssh` 进程和新的本地端口；
- NFS 挂载保持；
- 新的写入/读取成功。

这说明网络抖动或 SSH 传输中断可以通过 `-o reconnect` 恢复。但应用仍需要 supervisor 监控；ControlMaster 模式下如果 master 死了，sshfs 的 ssh 子进程可能无法自行恢复，需要重启 master 并重新挂载。

## 5. 认证与预检（关键发现）

### 5.1 FUSE-T sshfs 在失败时会卡住

两种场景：

1. 密码认证失败（错误密码）；
2. 远端路径不存在。

表现一致：

- 没有形成挂载；
- `sshfs` 进程仍在；
- `go-nfsv4` 子进程在；
- `sample` 显示主线程在 `fuse_unmount` → `wait4`，另一个线程在 `fuse_mount_core_wait` → `recvfrom`；
- 不会自动退出，也不会打印明确错误。

这对 GUI 应用是致命的：不能把「启动 sshfs」当作「连接成功」。必须有超时和清理。

### 5.2 解决方案：SSH ControlMaster 预认证

先用普通 `ssh` 建立一条 master 连接，完成认证和远端路径检查；sshfs 只复用这条连接。

```bash
SOCK=/tmp/rd-loop.sock
ssh -M -S "$SOCK" -N -f \
  -o IdentityFile=/Users/macvm/.ssh/loopback \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile=/path/to/app_known_hosts \
  -o ControlPersist=600 \
  -o ServerAliveInterval=15 \
  macvm@localhost

ssh -S "$SOCK" -O check macvm@localhost
# Master running (pid=...)

ssh -S "$SOCK" -o BatchMode=yes macvm@localhost \
  "test -d /Users/macvm/Downloads && echo DIR_OK"
```

然后：

```bash
/usr/local/bin/sshfs -f \
  -o ControlPath="$SOCK" \
  -o ControlMaster=no \
  -o BatchMode=yes \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile=/path/to/app_known_hosts \
  -o nobrowse -o volname=loopback -o reconnect \
  macvm@localhost:/Users/macvm/Downloads \
  /Volumes/RemoteDrive/loopback
```

验证结果：master 建立后，sshfs 通过 `ControlPath` 复用连接，挂载成功，读写成功；进程树中可以看到 sshfs 的 `ssh` 子进程带有 `-oControlPath=...`。

密码认证的预检：

```bash
DISPLAY=NONE SSH_ASKPASS=/path/to/askpass \
SSH_ASKPASS_REQUIRE=force \
ssh -M -S "$SOCK" -N -f \
  -o PubkeyAuthentication=no \
  -o PreferredAuthentications=password \
  -o NumberOfPasswordPrompts=1 \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile=/path/to/app_known_hosts \
  macvm@localhost
```

错误密码时：`ssh` 直接返回 255，askpass 被调用一次，socket 不会生成，**不会卡住**。应用可以据此显示「认证失败」，而不启动 sshfs。

### 5.3 askpass 行为

直接用 `ssh` 验证：

```bash
DISPLAY=NONE SSH_ASKPASS=/tmp/rd-askpass.sh \
SSH_ASKPASS_REQUIRE=force \
ssh -o PubkeyAuthentication=no \
  -o PreferredAuthentications=password \
  -o NumberOfPasswordPrompts=1 \
  -o StrictHostKeyChecking=ask \
  -o UserKnownHostsFile=/tmp/known_hosts \
  macvm@localhost true
```

askpass 脚本收到的 prompt：

```text
The authenticity of host 'localhost (::1)' can't be established.
ED25519 key fingerprint is: SHA256:76cyVjpanGAl7fzNH7LxG8m+4/7kqvVkpRvAGesNkg4
Are you sure you want to continue connecting (yes/no/[fingerprint])?

macvm@localhost's password:
```

返回 `yes` 后，host key 被写入 known_hosts（默认端口 22 时条目是 `localhost ssh-ed25519 ...`，不是 `[localhost]:22`）。`ssh-keygen -F localhost -f <file>` 可以查到。

但在 FUSE-T sshfs 上直接使用 askpass，密码错误时会触发 5.1 的卡死。因此 askpass 只用于 **ControlMaster 的预认证**，不直接用于 sshfs。

### 5.4 FUSE-T 选项解析的逗号问题

以下写法：

```text
-o PreferredAuthentications=password,keyboard-interactive
```

会被 FUSE-T 的选项解析器拆开，报：

```text
fuse: unknown option `keyboard-interactive'
```

并且进程清理会卡住。规避方式：

- 对 sshfs 只传单值认证方式（通常不需要，因为 sshfs 走 ControlMaster）；
- 对普通 `ssh` master 可以正常使用逗号列表（它不经过 FUSE 解析）。

### 5.5 主机密钥预检

```bash
ssh-keyscan -T 5 -p 22 localhost > keys.txt
ssh-keygen -lf keys.txt
```

输出示例：

```text
3072 SHA256:kc/lym13mCAqm8rXReebTzzWHG5pu8hkFCYtH4Vlr/I localhost (RSA)
256 SHA256:76cyVjpanGAl7fzNH7LxG8m+4/7kqvVkpRvAGesNkg4 localhost (ED25519)
256 SHA256:8tXrOfYEtcd9xS7pfYxjX6vVPNHdwHcz0zXv3P0yOto localhost (ECDSA)
```

使用应用自己的 known_hosts + `StrictHostKeyChecking=yes` 验证成功。产品应自己管理 known_hosts（例如 `~/Library/Application Support/RemoteDrive/known_hosts`），不要依赖用户的 `~/.ssh/known_hosts`。

## 6. 虚拟机测试环境注意事项

- VM 屏幕锁定时，Authorization Services 的管理员授权会失败（`-60007`），agent-desktop 的 AX 也会变得不可读。解锁后再执行安装/UI 测试。
- `caffeinate -d -u -t 7200` 可以在解锁后保持屏幕常亮，避免 5 分钟自动锁屏打断测试。
- 通过 SSH 启动 GUI 程序要用 `open -a Terminal ...`；直接在 SSH 会话里运行 `osascript` 的 `do shell script with administrator privileges` 在锁屏/后台会话下不可靠。
- `agent-desktop` 的 AX snapshot/click 在 VM 里可用；Finder 的 sidebar treeitem 可以直接读取，用来做自动化验收。截图需要 Screen Recording 权限，但本阶段用 AX 已经足够。

## 7. 对架构的直接影响

1. **认证层与文件系统层分离**：SSH ControlMaster 负责认证、主机密钥、远端路径检查；sshfs 只负责挂载。
2. **连接状态机必须有超时**：`preflight → mounting → mounted`，mounting 超过 10 秒未出现在 mount table 就清理并报错。
3. **清理顺序固定**：SIGTERM sshfs → 等待 → 清理 `go-nfsv4` → `umount -f` → `ssh -O exit`。
4. **不要解析 `mount` 文本**：用 `getmntinfo`/`statfs` 判断挂载点，避免空格/转义问题。
5. **Finder 卷名冲突要检测**：如果系统里已有名为 `RemoteDrive` 的卷，sparsebundle 会挂到 `/Volumes/RemoteDrive 1`；应用必须检测并报错，而不是继续在错误路径上挂载。
6. **Eject 需要产品级处理**：Finder 的 Eject 在子挂载活动时会失败；MVP 提供「Disconnect All」，后续可用 DiskArbitration 拦截。
7. **FUSE-T 是运行时依赖**：安装需要管理员权限；商业分发需要 FUSE-T 商业许可。应用应做安装向导/检测，而不是假设已安装。

## 8. 可复现的最小验收脚本（概念）

以下命令用于回归验证，不包含任何真实密码：

```bash
# 1. sparsebundle
hdiutil create -size 1g -fs APFS -volname RemoteDrive \
  -type SPARSEBUNDLE "$HOME/RemoteDrive.sparsebundle" -quiet
hdiutil attach "$HOME/RemoteDrive.sparsebundle" -noautoopen

# 2. loopback SSH key（仅测试环境）
ssh-keygen -q -t ed25519 -f "$HOME/.ssh/loopback" -N ""
cat "$HOME/.ssh/loopback.pub" >> "$HOME/.ssh/authorized_keys"
chmod 600 "$HOME/.ssh/authorized_keys"

# 3. ControlMaster
SOCK=/tmp/rd-loop.sock
ssh -M -S "$SOCK" -N -f \
  -o IdentityFile="$HOME/.ssh/loopback" \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile="$HOME/.ssh/known_hosts" \
  -o ControlPersist=600 \
  macvm@localhost
ssh -S "$SOCK" -O check macvm@localhost

# 4. sshfs
mkdir -p /Volumes/RemoteDrive/loopback
sshfs -f -o ControlPath="$SOCK" -o ControlMaster=no -o BatchMode=yes \
  -o nobrowse -o volname=loopback -o reconnect \
  macvm@localhost:"$HOME/Downloads" /Volumes/RemoteDrive/loopback

# 5. 验证
mount | grep loopback
ls /Volumes/RemoteDrive/loopback
# Finder 侧边栏应只有 RemoteDrive，没有 loopback

# 6. 卸载
kill -TERM "$(pgrep -f 'sshfs -f .*loopback' | head -1)"
ssh -S "$SOCK" -O exit macvm@localhost
hdiutil detach /Volumes/RemoteDrive
```
