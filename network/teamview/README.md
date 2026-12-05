# TeamViewer 远程控制

`tv-init.sh` 是适用于 macOS 和 Linux 的 TeamViewer 安装、更新、状态检查及卸载脚本。

## 功能

- 使用 TeamViewer 官方当前稳定版安装包。
- 支持 `adl`、`curl`、`wget` 下载，并复用下载目录中的有效缓存。
- 检测已安装版本，交互选择更新、卸载或跳过。
- 支持状态、版本、设备 ID 和 Linux daemon 状态输出。
- Linux 支持通过参数设置无人值守访问密码。
- 支持 macOS DMG/PKG，以及 Linux DEB/RPM。

TeamViewer 系统安装包使用固定路径：macOS 为 `/Applications`，Linux 为 `/opt/teamviewer`。脚本接受 `--install-dir` 参数用于显式校验，不支持把系统包重定向到其他目录。

## 使用

```bash
./tv-init.sh
./tv-init.sh --status
./tv-init.sh --download-dir ~/Downloads
./tv-init.sh --force-download
./tv-init.sh --uninstall
```

Linux 设置无人值守密码：

```bash
sudo ./tv-init.sh --password '<fixed-password>'
```

查看完整参数：

```bash
./tv-init.sh --help
```

## 差异说明

### 旧配置重置功能

旧 `teamview/tv-init.sh` 的配置重置功能已合并到本脚本，Linux 下显式选择目标：

```bash
./tv-init.sh --reset all --dry-run
./tv-init.sh --reset teamviewer
./tv-init.sh --reset anydesk
```

默认请求确认，`--yes` 可用于已确认的自动化任务。重置可能断开远程连接并改变设备配置，请先通过预览核对范围。TeamViewer 只处理 `/opt/teamviewer/config/global.conf`；AnyDesk 只处理 `/etc/anydesk` 及目标用户 `~/.anydesk` 中的 `system.conf`、`service.conf`。使用 sudo 启动时，目标用户取 `SUDO_USER`，没有硬编码用户名。原配置先备份为同目录 `.backup.<时间>.<进程号>`、权限为 600，然后移开；仅重启原本处于运行状态的 systemd 服务，不卸载程序。macOS 当前只支持安装维护，不支持此重置功能。`ide/anydesk.sh` 未改动。

TeamViewer 不提供类似 GitHub Releases 的公开历史版本 API，因此脚本只解析官方当前稳定版，不显示最近 5 个版本。macOS 公共版也没有稳定的无人值守密码 CLI，需要在 TeamViewer 应用中完成该项配置。
