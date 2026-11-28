# RemoteDrive — 仓库约定

macOS 菜单栏应用：把多个 SSH/SFTP 远端目录挂载到同一个 `RemoteDrive` 卷下
（sshfs + FUSE-T + sparsebundle）。先读 `docs/maintenance.md`，它是维护入口。

## 构建与验证

```bash
swift build && swift test        # 单元测试必须全绿（当前 62 项）
Scripts/install-vm-app.sh        # 装到测试 VM（macvm.host）
Scripts/deploy-vm.sh             # 装 CLI + helpers 到 VM 的 ~/bin
```

涉及挂载/退出清理的改动，必须在 VM 上跑一轮「启动 → 退出 → 重启」：
退出后 `/Volumes/RemoteDrive/` 下不能有残留子挂载，重启后 autoConnect 连接要能自动连上。
只读连接（helper 命令行带 `-r`）必须单独验证，见 `docs/phase-2-app.md` §5.12。

## 硬性约束

- **死挂载上禁止任何会 stat/readdir 的调用**（`FileManager.fileExists`、`contentsOfDirectory`、
  `URL(fileURLWithPath:)`、`standardizedFileURL`）。判断挂载只用 `MountTable`（`getmntinfo`），
  删除空挂载点目录用 `rmdir(2)`，给系统传路径用 `CFURLCreateWithFileSystemPath`。
- 应用退出时只杀 sshfs 和 FUSE-T helper，**不要在应用内 `umount`**；卸载交给
  `remotedrive-unmount`。卸载失败要保留 run state；force 清扫后要删掉 run 目录里的 `*.sock`。
- `CleanupService.findHelperPID` 必须按 token 匹配 `--volname <name>`（只读挂载中间有 `-r`）。
- ssh config 别名模式下别名原样作为 destination，不要额外传 `-p` / `UserKnownHostsFile`。
- 运行时路径不能含空格。
- 不要索取管理员密码，也不要修改 TCC；需要特权的操作交给用户手动完成。
- 提交信息用中文，且**不要加 `Co-Authored-By` 或任何生成器署名**。

## 约定

- 代码注释用英文，文档与提交信息用中文。
- 改行为时同步文档：功能状态 → `docs/phase-2-app.md` §3/§4，新坑 → §5.x，
  不变量/流程 → `docs/maintenance.md` §3。
- 测试用 swift-testing（`import Testing`），deployment target macOS 13，
  不能用两参数版 `onChange(of:initial:_:)`。
