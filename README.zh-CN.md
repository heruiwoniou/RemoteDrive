# RemoteDrive

[English](README.md) | 简体中文

[![CI](https://github.com/heruiwoniou/RemoteDrive/actions/workflows/ci.yml/badge.svg)](https://github.com/heruiwoniou/RemoteDrive/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/heruiwoniou/RemoteDrive?include_prereleases)](https://github.com/heruiwoniou/RemoteDrive/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform](https://img.shields.io/badge/macOS-13%2B%20arm64%20%7C%20x86__64-lightgrey)

RemoteDrive 是一个 macOS 菜单栏应用：把多个 SSH、SFTP、WebDAV、FTP 远程目录挂载到
Finder 里同一个 **RemoteDrive** 位置下，用任意 App 浏览、编辑远程文件，不必再反复敲终端
`sshfs` 命令。

```text
Finder → 位置
└── RemoteDrive
    ├── server-a
    ├── server-b
    └── ...
```

Finder 中只会出现一个卷，每个连接是它的一个子目录；子挂载使用 `nobrowse`，
不会作为独立卷出现在侧栏。

![RemoteDrive 主窗口](docs/images/main-window.zh-CN.png)

> **状态：开发者预览版（0.3.0-alpha）。** 日常使用已经可用，但构建是 ad-hoc 签名、
> 尚未公证。参见[已知限制](#已知限制)。

## 功能

- 一个 Finder 卷下管理多个连接，可独立连接/断开。
- 支持 SSH、SFTP、WebDAV（HTTP/HTTPS）和只读 FTP。WebDAV 与 FTP 使用 macOS 自带的
  NetFS，不需要 FUSE-T 或 sshfs。
- 支持密钥、password 和 `~/.ssh/config` 别名认证（别名保留
  `ProxyJump`/`Include`/`IdentityFile` 语义）。
- 只读连接。
- SSH 传输断开、网络变化或睡眠唤醒后自动重连（指数退避，最多 6 次）。
- Finder 推出协调：在 Finder 中推出 `RemoteDrive` 时会先断开连接并说明原因，
  不会留下卡死的卷。
- 复制诊断信息：脱敏的支持报告（版本、挂载表、近期日志），写入粘贴板并保存到
  `~/Library/Logs/RemoteDrive/`。
- 英文 / 简体中文界面。
- 登录时启动（`SMAppService`）。
- 检查更新：每天查询一次 GitHub Releases（可关闭），菜单里有“检查更新…”，
  发现新版本时打开下载页。
- 通用二进制，同时支持 Apple 芯片和 Intel。

菜单栏菜单与主窗口功能一致：可分别连接或断开、在 Finder 中打开卷，
以及进入设置和检查更新。

<img src="docs/images/menu-bar.zh-CN.png" width="306" alt="RemoteDrive 菜单栏菜单">

## 系统要求

- macOS 13 Ventura 或更高版本（arm64 或 x86_64）。
- SSH、SFTP 连接需要 [FUSE-T](https://www.fuse-t.org/) 1.2.9 或更高版本（用户态 FUSE，
  无需内核扩展），以及 `sshfs` 1.0.2 或更高版本（由单独的上游安装器提供，FUSE-T
  安装器不含 sshfs，默认位于 `/usr/local/bin/sshfs`）。WebDAV、FTP 使用系统自带的
  NetFS，两者都不需要。
- 能访问目标主机；运行时不需要 root 权限。

安装 FUSE-T/sshfs 需要管理员授权。RemoteDrive 会下载并打开官方安装器，
密码由 Apple 的“安装器”自己询问，App 不会向你要密码。

## 安装

1. 从 [Releases](https://github.com/heruiwoniou/RemoteDrive/releases) 下载
   `RemoteDrive-<版本>-universal.dmg`。
2. 打开 DMG，把 **RemoteDrive** 拖入 `/Applications`。DMG 内还有中英双语的
   `First Launch.txt`，列出同样的步骤。
3. 预览版是 ad-hoc 签名，macOS Gatekeeper 会拦截首次启动。可以右键点击
   App 选择**打开**，或一次性移除隔离属性：

   ```bash
   xattr -dr com.apple.quarantine /Applications/RemoteDrive.app
   ```

4. 启动 RemoteDrive。设置页会依次为 FUSE-T 和 sshfs 提供**下载并安装**按钮，
   点开后由 Apple 的“安装器”完成安装。离线时可从 <https://www.fuse-t.org/>
   与 [sshfs releases](https://github.com/macos-fuse-t/sshfs/releases) 手动安装。
5. 菜单栏图标打开连接列表，点击**添加连接**新建连接并连接。
   Finder → 位置中会出现 `RemoteDrive`。

## 卸载

DMG 内附带 `Uninstall RemoteDrive.command`；源码检出可直接使用
`Scripts/uninstall.sh`。先退出 RemoteDrive，然后：

```bash
Scripts/uninstall.sh --dry-run   # 只列出将要删除的内容
Scripts/uninstall.sh             # 移除 App、登录项、日志与运行 socket
Scripts/uninstall.sh --purge     # 同时删除连接、密钥、主机密钥和 sparsebundle
```

默认保留连接设置、密钥、主机密钥与 sparsebundle，重装后可继续使用。`--purge`
还会删除 `~/Library/Application Support/RemoteDrive`、`~/.remotedrive`、钥匙串
条目和 `com.remotedrive.app` 偏好设置。

## 安全与隐私

- 正式签名版本的密码保存在登录钥匙串。ad-hoc 开发构建因每次构建签名都会变化，
  改用 `~/Library/Application Support/RemoteDrive/secrets/` 下权限为 `0600`
  的文件，避免钥匙串反复弹窗。
- RemoteDrive 不收集遥测，不向任何地方上传数据；它只对你配置的主机运行 `ssh`
  和 `sshfs`。检查更新只向 GitHub Releases API 获取版本标签（不含设备标识，
  也不含使用数据），详见 [PRIVACY.zh-CN.md](PRIVACY.zh-CN.md)。
- 诊断报告会脱敏疑似凭据的值，但其中仍包含主机名、路径和近期 `ssh -v` 输出，
  分享前请自行检查。
- 运行时不索取管理员密码；除非你主动选择，否则不要授予额外权限。
- [PRIVACY.zh-CN.md](PRIVACY.zh-CN.md) 列出了 RemoteDrive 在本机保存的每个文件
  和发起的每个网络连接。

## 工作原理

一个 APFS sparsebundle 挂载为 `/Volumes/RemoteDrive`，每个连接是其中的一个子挂载：
SSH、SFTP 使用 `sshfs`，复用同一条 `ssh` ControlMaster 连接；WebDAV、FTP 走系统自带的
NetFS（FTP 固定只读）。退出应用时先结束自己的进程，再由独立的 `remotedrive-unmount`
进程完成卸载子挂载和分离卷。

设计与全部已知坑见 [docs/architecture.md](docs/architecture.md) 和
[docs/maintenance.md](docs/maintenance.md)（工程文档仅英文）。

## 开发

需要 CommandLineTools 或带 Swift 6 的 Xcode；挂载测试还需要 FUSE-T/sshfs。

```bash
swift build && swift test        # 203 个 swift-testing 单元测试
swift run remotedrivectl doctor
swift run remotedrivectl mount --name dev --host example.com --user me \
    --path /home/me/project --key ~/.ssh/id_ed25519 --trust-host-key
swift run remotedrivectl list
swift run remotedrivectl unmount dev
```

App 与打包：

```bash
Scripts/build-app.sh             # 调试构建 build/RemoteDrive.app
Scripts/build-app.sh release     # 通用（arm64 + x86_64）发布构建
Scripts/build-dmg.sh             # 生成通用 DMG 与 SHA-256
swift Scripts/make-icon.swift    # 重新生成 Resources/AppIcon.icns
Scripts/install-vm-app.sh        # 安装到测试 VM（macvm.host）
Scripts/vm-quit-test.sh 3        # 在 VM 内跑退出清理回归
Scripts/vm-upgrade-test.sh --new-app <bundle>   # 在 VM 内跑升级保留测试
Scripts/sign-and-notarize.sh     # Developer ID 签名与公证（需要证书）
Scripts/changelog.sh             # 根据带 label 的 PR 生成 CHANGELOG
Scripts/release.sh               # 准备/发布版本（见 docs/release.md）
Scripts/uninstall.sh             # 从本机卸载（--purge 彻底删除）
```

涉及挂载/退出清理的改动必须在 macOS 虚拟机上完成一轮“启动 → 退出 → 重启”，
并单独验证只读连接；见 [CLAUDE.md](CLAUDE.md) 与
[docs/phase-2-app.md](docs/phase-2-app.md) §5.12。

## 已知限制

- 预览版为 **ad-hoc 签名、未公证**，首次启动会出现 Gatekeeper 警告。
- Intel 架构会构建并在 CI 中检查，但尚未在 Intel 真机上运行；目前验证过的平台是
  Apple 芯片。
- 安装 FUSE-T/sshfs 需要管理员授权；RemoteDrive 会打开官方安装器，由系统“安装器”
  询问授权。
- 菜单栏状态项在辅助功能树中没有名称，Finder“位置”侧栏也无法通过辅助功能树检查，
  这两项只能人工验收。
- 自动重连最多 6 次（约 2 分钟），健康检查每 30 秒一次，因此失效的 ControlMaster
  最长约一分钟才能恢复。
- 挂载层错误描述目前仍是中文（即使界面为英文）；UI 层字符串已本地化。
- 单独推出某个子挂载不会被拦截；请在 App 中断开该连接。
- 不会就地安装更新：“检查更新…”会打开 GitHub 发布页。静默安装需要稳定的签名身份
  （Sparkle 2），ad-hoc 预览构建没有这样的身份。
- 商业分发 FUSE-T 需要向其作者购买商业许可。

## 贡献

欢迎提交 issue 和 PR。请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)（另有
[中文版](CONTRIBUTING.zh-CN.md)）和[行为准则](CODE_OF_CONDUCT.md)。
安全漏洞请按 [SECURITY.md](SECURITY.md) 私下报告。

## 许可证

MIT，见 [LICENSE](LICENSE)。第三方运行时依赖（FUSE-T、sshfs、OpenSSH）不随
仓库或安装包分发，见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
