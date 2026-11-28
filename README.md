# RemoteDrive

RemoteDrive 是一个 macOS 菜单栏应用：把多个 SSH/SFTP 远端目录挂载到 Finder 中同一个 **RemoteDrive** 位置下。

```text
Finder → 位置
└── RemoteDrive
    ├── server-a
    ├── server-b
    └── ...
```

Finder 侧边栏只出现 `RemoteDrive` 一个卷；每个连接是它下面的子目录。

## 当前状态

**Phase 0 已完成**，并在 macOS 26.6.2 arm64 虚拟机 + FUSE-T 1.2.9 + sshfs 1.0.2 上端到端验证：

- APFS sparsebundle 命名为 `RemoteDrive`，attach 后自动出现在 Finder「位置」。
- sshfs 子挂载使用 `-o nobrowse`，不会作为独立卷出现在 Finder 侧边栏。
- Finder 可以直接浏览子挂载里的远端文件。
- SIGTERM 卸载、父卷 detach、断线重连均验证通过。
- 关键坑：FUSE-T sshfs 在认证失败/坏路径时会卡死；解决方案是先用 SSH ControlMaster 预认证 + 远端路径预检，再让 sshfs 复用连接。

**Phase 1 已完成**：SwiftPM `RemoteDriveCore` 库 + `remotedrivectl` CLI，覆盖挂载全生命周期、
主机密钥校验、只读挂载、断线重连、失败清理。VM 中 35 项集成测试全部通过。

**Phase 2 进行中**：菜单栏应用 `RemoteDrive.app`（SwiftUI + AppKit）已可构建、安装、运行：
连接列表与编辑器、主机密钥确认、密码/钥匙串、首次启动检测、登录时启动（`SMAppService`）、
偏好设置窗口（通用 / 新建连接 / 高级三页，可设置启动行为与新连接默认值）、
直接使用 `~/.ssh/config` 的主机别名（含 ProxyJump/Include）、退出与崩溃恢复清理都已实现，
并在 VM 中完成自动化验收（启动自动挂载、添加/删除连接、退出清理、退出后立刻重启、登录项开关、ssh 别名连接）。
新建连接的远端路径默认 `~/`（`~` 由应用通过 SSH 查询远端 `$HOME` 展开后再交给 sshfs）。
断线/唤醒 supervisor 会在 sshfs 退出、ControlMaster 死亡、网络恢复或睡眠唤醒后按
指数退避（2–60 秒，最多 6 次）自动重连；手动断开的连接不会自动恢复。
Finder 里弹出 `RemoteDrive` 时会先提示还有连接并自动全部断开，再次弹出即可成功。
退出时应用只做快速取消（约 0.5 秒，每条连接短暂等待 sshfs 退出后即返回），实际卸载/清理
交给 `remotedrive-unmount` 独立进程完成；
`umount` 被拒（死挂载 EPERM）时改用 DiskArbitration 兜底，残留挂载会在下次连接时自动定点清理。

```bash
swift build
swift test                                       # 68 项 swift-testing 单元测试
swift run remotedrivectl doctor
swift run remotedrivectl mount --name dev --host example.com --user me \
    --path /home/me/project --key ~/.ssh/id_ed25519 --trust-host-key
# 或者直接用 ~/.ssh/config 里的主机别名（ProxyJump/Include/IdentityFile 都会生效）
swift run remotedrivectl ssh-hosts
swift run remotedrivectl mount --name dev --ssh-config dev --path /home/me/project
swift run remotedrivectl list
swift run remotedrivectl unmount dev
```

详见：

- [维护与更新指南](docs/maintenance.md)（日常命令、不变量、故障排查、依赖升级）
- [Phase 0 验证报告](docs/phase-0-findings.md)
- [Phase 1 Core/CLI 报告](docs/phase-1-cli.md)
- [Phase 2 菜单栏应用](docs/phase-2-app.md)
- [架构设计](docs/architecture.md)
- [分阶段实施计划](docs/roadmap.md)

## 技术选型（MVP）

| 层 | 选择 |
|---|---|
| Finder 卷 | APFS sparsebundle，卷名 `RemoteDrive` |
| 子挂载 | sshfs + `-o nobrowse` |
| FUSE 后端 | FUSE-T 1.2.9 |
| 认证 | SSH ControlMaster + askpass helper |
| UI | SwiftUI + AppKit（菜单栏） |
| 分发 | Developer ID + 公证，非沙盒，站外分发 |
| 后续演进 | FSKit 原生文件系统 |

## 仓库结构

```text
CLAUDE.md                # 仓库约定：构建/验证命令、硬性约束
docs/
  maintenance.md         # 维护入口：命令、不变量、排查、升级
  phase-0-findings.md
  phase-1-cli.md
  phase-2-app.md
  architecture.md
  roadmap.md
Sources/
  RemoteDriveCore/       # 核心库：sparsebundle、SSH、sshfs、清理、状态
  remotedrivectl/        # Phase 1 CLI 验证工具
  RemoteDriveApp/        # Phase 2 SwiftUI 菜单栏应用
  remotedrive-askpass/   # OpenSSH 调用的 askpass helper
  remotedrive-unmount/   # 退出/修复用的独立清理进程
Tests/
  RemoteDriveCoreTests/  # swift-testing 单元测试
Scripts/
  deploy-vm.sh           # 构建并部署 CLI + helpers 到测试 VM
  vm-phase1-test.sh      # VM 内集成测试（35 项）
  vm-quit-test.sh        # 应用退出清理回归（挂载 → SIGTERM → 检查残留）
  build-app.sh           # 构建 build/RemoteDrive.app
  install-vm-app.sh      # 构建并安装到测试 VM
```

应用是 SwiftPM 可执行目标 + 组装脚本（`Scripts/build-app.sh`），不依赖 Xcode 工程。

## 开发环境

- macOS 13+（建议 macOS 15/26）
- CommandLineTools + SwiftPM 即可构建 Core/CLI/App；Xcode 仅在需要 XCTest 或 Xcode 工程时使用
- FUSE-T 1.2.9 + sshfs 1.0.2（运行时依赖，需要管理员安装）
- 推荐在 macOS 虚拟机中做挂载/Finder 集成测试

## 已知限制

- CLI 的密码认证需要外部提供密码（`--askpass-from-env` 仅用于测试）；应用内通过密码提示 sheet 提供。
- 密码存储：正式签名（Developer ID，带 Team ID）的构建写入登录钥匙串；**ad-hoc 开发构建**
  改写到 `Application Support/RemoteDrive/secrets/*.secret`（0600）。原因见
  [phase-2-app.md §5.7](docs/phase-2-app.md)：ad-hoc 签名每次构建都变，钥匙串会反复要求授权。
- Finder 的 Eject 在子挂载活动时会失败；MVP 提供「Disconnect All」，后续用 DiskArbitration 协调。
- 连接建立后如果 sshfs 因网络/服务端断开而退出，应用不会自动重连，状态回到「未连接」，
  需要手动点「连接」（Phase 3 的 supervisor 会接管，见 `docs/roadmap.md`）。
- 登录项已接 `SMAppService`（偏好设置「通用」页的开关）；偏好设置窗口已有三页（见
  [phase-2-app.md §5.13](docs/phase-2-app.md)）。"登录后真的自动启动"需要在真机注销/重启验证。
- `~/.ssh/config` 别名连接的主机密钥交给用户自己的 `~/.ssh/known_hosts`（首次连接需先在终端
  `ssh <alias>` 接受一次），不会出现应用内的指纹确认。
- 菜单栏状态项在辅助功能树里没有名字，Finder「位置」侧边栏在 macOS 26 的 AX 树里不暴露，
  这两处只能人工验收。
- FUSE-T 商业分发需要商业许可。
- 应用不能上 Mac App Store（非沙盒、启动外部二进制、挂载卷）。
- 需要管理员权限安装 FUSE-T/sshfs；应用运行时不需要 root。

## License

待定（取决于 FUSE-T 许可和分发模式）。
