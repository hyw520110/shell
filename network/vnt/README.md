# VNT（vnt-dev/vnt）

用于 Mac、sky、dev1 独立接入同一虚拟网络。仅适配 VNT 2.x。客户端与服务端配置请对应所安装的版本，不要混用 1.x 配置。

- [客户端和配置示例](https://github.com/vnt-dev/vnt)
- [自建服务端](https://github.com/vnt-dev/vnts)

## 安装和更新

支持 macOS、Linux。下载需要 jq、adl / curl / wget 之一、sha256sum 或 shasum；客户端还需要 unzip。检查软链和进程使用 readlink、pgrep；在线检测需要 timeout。Mac 可安装 GNU coreutils 并将其 gnubin 加入 PATH。

```bash
bash network/vnt/vnt.sh --dry-run
bash network/vnt/vnt.sh install
bash network/vnt/vnt.sh update                 # 仍使用锁定版本
bash network/vnt/vnt.sh update --latest        # 显式选择最新稳定客户端
bash network/vnt/vnt.sh server                 # 可选：仅在自建协调服务器上安装
```

客户端默认 2.0.13，服务端默认 2.0.10。可用 VNT_VERSION、VNTS_VERSION 指定三段数字版本。下载使用 GitHub Releases API 获取官方 SHA-256，摘要缺失、校验失败或压缩包内程序不完整时停止，不切换原链接。已有安装目录没有托管标记的，先备份配置和数据并手动移走旧目录；不要手工伪造标记。使用自定义 VNT_HOME、VNTS_HOME、BIN_DIR 时，须为用户主目录内不同的真实目录，不支持空格或软链目录，后续操作沿用相同设置。

## sky 和 dev1：分别配置客户端

两台 Deepin 各自安装，在各自的私有配置中设置同一组网和服务端、不同的设备身份。按安装版本的官方配置示例填写，配置密码不要放在命令行或仓库里。普通安装不会自动接入网络。

```bash
mkdir -p "$HOME/.config/vnt"
chmod 700 "$HOME/.config/vnt"
# 用本机编辑器准备 config.toml，确认内容后再执行
chmod 600 "$HOME/.config/vnt/config.toml"
bash network/vnt/vnt.sh install --service --dry-run
bash network/vnt/vnt.sh install --service
systemctl --user is-enabled vnt.service
systemctl --user is-active vnt.service
loginctl show-user "$(id -u)" -p Linger
```

仅 Linux 用户级 systemd 支持 `--service`。要在无人登录时启动，需管理员认可后执行 `loginctl enable-linger "$(id -u)"` 并核实 Linger=yes。脚本不自动授权或修改系统登录策略。**用户服务不会自动获得 TUN 和网络管理权限**。需要虚拟网卡时先由管理员核实权限；无网卡模式不能代替虚拟 IP 直连。服务进程运行不等于已组网。

## 自建服务端

在常在线且两端可达的服务器部署，不必在两台开发机都启动服务端。以 `~/.config/vnts` 为工作目录，先准备本人所有、权限 600 的 config.toml，再执行：

```bash
bash network/vnt/vnt.sh server --service
systemctl --user is-active vnts.service
```

先核实管理端只监听回环地址，远程管理使用 SSH 隧道。升级已注册的服务时再次加 `--service`，否则原服务继续使用旧程序。旧单元会备份，启动验证失败时尝试恢复。脚本不会自动接管同名的其他服务。

## 检查及验收

```bash
bash network/vnt/vnt.sh --check
bash network/vnt/vnt.sh --status
bash network/vnt/vnt.sh --check --status
```

兼容 check、status。未安装返回 1；--status 还要求已运行，客户端需从控制接口确认在线。控制输出格式无法识别时按未确认处理，可在本机运行 vnt2_ctrl info 核实，不要公开原始输出。服务端单独安装时，运行检查以托管的 vnts.service 为准。

重启两台 Deepin 后先不要登录桌面。Mac 切换手机热点，通过已核实主机指纹的 VPN 别名分别测试 SSH 和远程桌面，再让 sky 切换系统，验证 dev1 仍可独立连接。不要公开映射 SSH、桌面或管理端口。

## 卸载

```bash
bash network/vnt/vnt.sh uninstall --all --dry-run
bash network/vnt/vnt.sh uninstall                # 当前托管客户端
bash network/vnt/vnt.sh uninstall --all --yes    # 包含托管服务端与历史托管版本
```

先停用相关托管单元，再移除托管程序及其对应软链。保留配置、数据、无标记的旧目录和其他文件。手工启动的进程请先自行停止。脚本不关闭用户的 linger，以免影响其他服务。
