# Tailscale

安装/更新/卸载/检查 [Tailscale](https://tailscale.com/)（基于 WireGuard 的虚拟组网），用于**公司局域网与回家网络都能直连开发机**，无需公网 IP。

## 公司与家中连接检查

Mac 执行安装后运行 `bash network/tailscale/tailscale.sh --connect`，批准系统网络扩展并登录。即使 PATH 中没有 CLI，也可用脚本 --check 检查应用内置 CLI。Linux 默认仅使用已配置的软件源，显式设置 TAILSCALE_ALLOW_INSTALL_SCRIPT=1 才下载执行官方脚本。

公司 Win10 在本机检查 Tailscale 登录、设备地址和服务，确认公司允许远程访问。管理员 PowerShell：

    tailscale ip -4
    Get-Service Tailscale,sshd,TermService
    Get-NetTCPConnection -State Listen -LocalPort 22,3389

核对 win10-home 对应的地址。公司内先验证 sshm win10，再用手机热点断开公司 Wi-Fi 验证 sshm win10-home 和 Windows App 远程桌面。两种连接分别用局域网地址和组网地址保存。接电时避免睡眠，并在重启后复测。仅授权指定设备访问必要端口，保留网络级身份验证，不开放公网端口。

## 适用场景（对应本次需求）

- Win10 专业版开发配套机已开启 SSH(22) / RDP(3389)
- 公司内网可直连局域网 IP；回家后通过 Tailscale 虚拟 IP 直连同一台机器
- 比 frp 更省事：不需要 VPS，不暴露公网端口

## 安装模式

`package`（包管理器 / 官方仓库安装脚本）

| 系统 | 安装方式 |
| --- | --- |
| macOS 13+ | `brew install --cask tailscale` |
| macOS 12 | 官方 .pkg 下载（自动锁定 `1.102.4`，最后一个兼容 12 的版本） |
| Linux | 官方脚本 `https://tailscale.com/install.sh`（可关闭）或 apt/dnf/yum |

> macOS 12 (Monterey) 无法安装当前 Tailscale（要求 macOS 13+）。脚本检测到 macOS 12 时自动改用官方 .pkg 并锁定到 `MACOS12_PIN`（默认 `1.102.4`）。

## 用法

```bash
bash network/tailscale/tailscale.sh                # 安装（默认）
bash network/tailscale/tailscale.sh install         # 安装
bash network/tailscale/tailscale.sh update          # 更新（未安装则安装）
bash network/tailscale/tailscale.sh --check         # 只读检查（状态/版本/IP/锁定版本对比）
bash network/tailscale/tailscale.sh uninstall       # 卸载（交互确认）
bash network/tailscale/tailscale.sh uninstall --yes # 卸载（非交互需 --yes）
```

环境变量：

```bash
TAILSCALE_ALLOW_INSTALL_SCRIPT=0  # Linux 下禁用官方 install.sh，仅用系统包管理器
TAILSCALE_VERSION=1.106.6         # 可选版本锁定；默认跟随官方滚动更新，设置后 --check 提示版本漂移
```

## 安装后必须手动登录（脚本不会代执行）

```bash
# Linux
sudo tailscale up

# macOS（App）
# 打开 Tailscale.app 登录同一 tailnet 账号
```

## 验证

```bash
tailscale status
tailscale ip -4
# 从 Mac 通过 Tailscale IP 访问 Win10：
ssh <Windows用户名>@100.x.y.z
# RDP：Microsoft Remote Desktop 连接 100.x.y.z:3389
```

## 安全建议

- 两端登录同一 tailnet，启用 MFA；按需配置 ACL
- Win10 防火墙仅允许获批的 Mac 组网地址及必要的公司内网来源，不默认放行整个组网地址段。
- 不要把 RDP/SSH 裸露公网

## 卸载

```bash
bash network/tailscale/tailscale.sh uninstall --yes
```

Linux 卸载不会自动删除 `/var/lib/tailscale`（登录状态），需彻底清理请手动删除。macOS cask 卸载后钥匙串/登录数据可能保留。

指定版本时只允许已核实来源的官方 pkg 原渠道升级，不自动降级。Linux 显式锁定版本将拒绝执行，请使用发行版包管理器。预览：bash tailscale.sh update --dry-run。
