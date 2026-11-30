# 隐私政策

[English](PRIVACY.md) | 简体中文

RemoteDrive 是一个本地 macOS 应用。它没有账号体系，不做分析统计，也没有遥测，
不会向项目维护者发送任何数据。

## RemoteDrive 在本机保存的内容

- **连接设置**：`~/Library/Application Support/RemoteDrive/connections.json`
  （名称、主机、端口、用户、远程路径、选项），不含密码。
- **密码**：正式签名版本保存在登录钥匙串（`com.remotedrive.password`）。ad-hoc
  开发构建因每次签名都会变化，改用
  `~/Library/Application Support/RemoteDrive/secrets/` 下权限 `0600` 的文件。
- **主机密钥**：`~/.remotedrive/known_hosts`，用于发现主机密钥变化。
- **运行状态**：连接活动期间位于 `~/.remotedrive/run/`（socket、每连接 JSON、
  应用 PID）。
- **日志**：`~/Library/Logs/RemoteDrive/`（ssh/sshfs 输出、`unmount.log`、诊断
  报告），会轮转；诊断文件权限为 `0600`。
- **偏好设置**：`com.remotedrive.app` 的 `UserDefaults`（启动行为、默认连接选项）。
- **更新检查状态**：`UserDefaults` 中的 `update.lastCheck`（上次成功检查的时间）
  和 `update.notifiedTag`（上次提示的版本）。两者都不包含主机或连接信息。

除非你主动复制（例如分享诊断报告或日志），以上内容不会离开本机。

## 网络访问

RemoteDrive 只连接：

- 你配置的 SSH 主机（通过系统 `ssh` 与 FUSE-T 的 `sshfs`）；
- 你选择的 `~/.ssh/config` 别名；
- 检查更新时的 GitHub Releases API（`api.github.com`），以及设置页查询
  FUSE-T/sshfs 最新安装器时；
- GitHub 下载重定向到的主机（`github.com`、
  `release-assets.githubusercontent.com`、`objects.githubusercontent.com`），
  仅在你点击设置页的**下载并安装**时。

启用自动检查更新（默认开启）时每天最多请求一次；手动点“检查更新…”时也会请求。
请求只带一个包含版本号的 `User-Agent` 和你的 IP 地址（任何 HTTPS 请求 GitHub 都能
看到 IP）。请求不包含账号、设备标识、连接信息或使用数据。响应只包含发布标签和
页面链接；RemoteDrive 会在浏览器中打开发布页，从不自行下载或安装更新。可在
“设置 → 通用”中关闭自动检查。

引导安装只在你主动点击时下载官方安装器。请求同样只带 `User-Agent` 和 IP 地址，
不包含其他内容；RemoteDrive 不会把安装包上传到任何地方，只会交给 Apple 的
“安装器”运行，由它询问管理员密码。

当前版本没有其他对外流量。

## 诊断信息

“复制诊断信息”生成纯文本支持报告（版本、挂载表、连接元数据、近期日志尾部），
并脱敏疑似凭据的值。它**不会**移除主机名、用户名、路径或 `ssh -v` 输出。公开
分享前请自行检查。

## 你的控制权

- 在应用中删除连接即可移除其设置；删除钥匙串条目（ad-hoc 构建则删除
  `secrets/` 文件）即可移除密码。
- 退出应用会停止所有挂载；sparsebundle 仍保留在磁盘上。
- 在“设置 → 通用”中关闭“自动检查更新”，即可停止每天的 GitHub 请求。
- 卸载器（DMG 内的 `Uninstall RemoteDrive.command`，源码检出中的
  `Scripts/uninstall.sh`）移除应用、登录项、日志与运行 socket；`--purge` 还会
  删除连接、密钥文件、主机密钥与 sparsebundle。

## 联系方式

隐私问题请到 <https://github.com/heruiwoniou/RemoteDrive/issues> 提 issue
（不要包含机密信息），或按 [SECURITY.md](SECURITY.md) 的方式私下联系。
