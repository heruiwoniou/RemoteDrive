# 为 RemoteDrive 贡献

[English](CONTRIBUTING.md) | 简体中文

感谢参与。本文说明如何构建、测试和提交改动。英文版为准，中文翻译可能滞后。

参与本项目即表示你同意遵守[行为准则](CODE_OF_CONDUCT.md)。安全漏洞请按
[SECURITY.md](SECURITY.md) 私下报告。

## 从哪里开始

- 先读 [docs/maintenance.md](docs/maintenance.md)。它是维护入口，列出了容易被
  破坏的不变量。
- [docs/architecture.md](docs/architecture.md) 解释 sparsebundle + sshfs 的设计。
- [docs/roadmap.md](docs/roadmap.md) 是后续计划。

## 开发环境

要求：

- macOS 13 或更高版本。
- 带 Swift 6 的 CommandLineTools 或 Xcode（`swift --version`）。
- 涉及挂载的改动需要 FUSE-T 和 `sshfs`（`/usr/local/bin/sshfs`）。
- 可选：用于挂载与退出清理测试的 macOS 虚拟机。仓库脚本假设 SSH 别名为
  `macvm.host`。

```bash
git clone git@github.com:heruiwoniou/RemoteDrive.git
cd RemoteDrive
swift build && swift test        # 103 个测试
swift run remotedrivectl doctor
```

## 测试要求

- 单元测试使用 [swift-testing](https://github.com/swiftlang/swift-testing)
  （`import Testing`）。行为改动请尽量补测试。
- 涉及挂载或退出清理的改动还必须通过一轮 VM 验证：启动应用，确认所有
  `autoConnect` 连接挂载成功，退出，然后确认 `/Volumes/RemoteDrive/` 下没有残留
  子挂载、没有 `sshfs`/FUSE-T helper 进程，并且重新启动后能自动重连。执行：

  ```bash
  Scripts/install-vm-app.sh
  Scripts/vm-quit-test.sh 3
  ```

- 只读连接（helper 命令行带 `-r`）必须单独验证，见
  `docs/phase-2-app.md` §5.12。
- 不要在缺少命令输出证据的情况下声称问题已修复。

## 硬约束

违反这些约束会导致应用卡死或破坏用户数据。完整列表见 [CLAUDE.md](CLAUDE.md)，
要点如下：

- 禁止对可能已死的挂载做 `stat`/`readdir`：挂载路径上不得调用
  `FileManager.fileExists`、`contentsOfDirectory`、`URL(fileURLWithPath:)` 或
  `standardizedFileURL`。判断挂载只用 `MountTable`（`getmntinfo`），删除空挂载点
  目录用 `rmdir(2)`，把路径交给系统时用 `CFURLCreateWithFileSystemPath`。
- 退出时只结束 `sshfs` 和 FUSE-T helper，**绝不在应用内 `umount`**。卸载由
  `remotedrive-unmount` 负责，它是唯一允许分离卷的进程。
- 卸载失败时保留运行状态；强制清理后删除运行目录里的 `*.sock`。
- `CleanupService.findHelperPID` 必须按 token 匹配 `--volname <name>`
  （只读挂载的 `-r` 在中间）。
- `~/.ssh/config` 别名模式下原样透传别名，不要额外传 `-p` 或
  `UserKnownHostsFile`。
- 运行时路径不能包含空格。
- 不要索取管理员密码，也不要修改 TCC；需要特权的操作由用户手动完成。

## 风格与文档

- 代码注释、文档、README、提交信息和发布说明均用英文。面向用户的文档另提供
  中文翻译。
- 部署目标是 macOS 13。需要更新系统的 API 必须做可用性判断，否则不要使用。
- 双参数 `onChange(of:initial:_:)` 需要 macOS 14，禁止使用。
- 行为变化必须在同一个 PR 里更新文档：功能状态 → `docs/phase-2-app.md` §3/§4，
  新坑 → §5.x，不变量/流程 → `docs/maintenance.md` §3。
- 本地化 key 是中文源字符串，分别位于
  `Resources/en.lproj/Localizable.strings`（key）和
  `Resources/zh-Hans.lproj/Localizable.strings`（key = key）。每个新 UI 字符串
  都要同时加进两个文件，否则英文界面会回退成中文。

## 提交与 PR

- 提交信息用英文、祈使句，并说明“为什么”。
- 不要添加 `Co-Authored-By` 或任何生成器签名。
- 一个提交只做一件事；重构和行为改动分开。
- 从 `main` 开分支，推送后创建 pull request。
- 填写 PR 模板，并关联对应 issue。
- 为 PR 添加恰好一个 `type/*` label（`feature`、`fix`、`security`、`docs` 或
  `internal`）。CI 会检查；`Scripts/changelog.sh` 会用合并后的 PR 标题生成
  CHANGELOG，所以标题要写成面向用户的句子。
- CI 必须通过（`swift build && swift test`）。只能在 VM 上做的检查写在模板里，
  请把相关输出贴进 PR 描述。

## 发布

维护者按 [docs/release.md](docs/release.md) 操作：`Scripts/release.sh` 会跑测试、
根据带 label 的 PR 生成 CHANGELOG、提交并打 tag；加 `--push` 还会推送、等待
workflow 并校验发布出的 DMG。
