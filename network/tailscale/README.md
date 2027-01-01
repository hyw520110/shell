# Tailscale

安装/更新/卸载/检查 [Tailscale](https://tailscale.com/)（基于 WireGuard 的虚拟组网），用于**公司局域网与回家网络都能直连开发机**，无需公网 IP。

## 组网诊断与接入

```bash
bash network/tailscale/tailscale.sh --installed       # 客户端存在
bash network/tailscale/tailscale.sh --online          # 本机已登录且在线
bash network/tailscale/tailscale.sh --service-check   # 服务运行且开机启用
bash network/tailscale/tailscale.sh --peer-ip sky     # 仅向标准输出写入目标 IPv4
bash network/tailscale/tailscale.sh --setup-node --dry-run
```

在线和设备查询使用 jq。短名必须唯一，设备不可见、离线或没有唯一地址时返回非零。不会打印整份设备清单，也不会自动重写 SSH 的 HostName。在线不等于远程端口可达，图形链路检查使用 [sshm --gui-check](../rdp/README.md)。查询不会启停服务或执行安装。

## 两台主机独立接入

在本机执行 `sshm --vpn-setup sky` 或 `sshm --vpn-setup dev1` 时，sudo 验证的是目标机的 SSH 登录用户，不是本机账号。提示验证成功后若显示只读文件系统，重输密码无效。

部分系统的不可变模式会把整个 /usr 设为只读。脚本在该模式下使用固定的官方签名指纹验证 InRelease，逐级校验索引和包的 SHA-256，只提取客户端、守护程序和 systemd 单元。程序位于 /usr/local/bin 和 /usr/local/sbin，服务单元位于 /etc/systemd/system。不解除只读保护、不修改 APT 源、不执行包内安装脚本。可用 `bash network/tailscale/tailscale.sh install --signed-source --verify-package` 只下载验证，不安装。此模式不随 APT 更新；卸载会保留 /var/lib/tailscale 中的节点身份。可写系统仍沿用下方的软件源方式。

在已获公司许可的目标主机分别执行，使用普通账号，仅安装阶段和登录阶段按需 sudo。检测到 /etc/debian_version 为 bookworm 基线时，显式选用 Tailscale 官方 Debian 12 签名源。这是兼容路径，不适用于所有发行版。不会替换现有不同的软件源或登录账号。

```bash
bash network/tailscale/tailscale.sh install --signed-source --dry-run
bash network/tailscale/tailscale.sh --setup-node   # 显式安装、启用自启，按需本人授权
bash network/tailscale/tailscale.sh --check
systemctl is-enabled tailscaled
systemctl is-active tailscaled
```

用同一获批的网络分别授权两台机器，不复制另一台机器的状态目录。保持原生 OpenSSH，不启用子网路由或出口节点。只授权本机访问目标 SSH 端口；图形通过 SSH 分享，见 [共享现有桌面](../rdp/README.md)。双系统只会运行当前启动的系统，不把 sky 设为 dev1 的必经跳板。

## 公司与家中连接检查

客户端完成安装后运行 `bash network/tailscale/tailscale.sh --connect`，批准系统网络扩展并登录。即使 PATH 中没有 CLI，也可用脚本 --check 检查应用内置 CLI。Linux 默认仅使用已配置的软件源，显式设置 TAILSCALE_ALLOW_INSTALL_SCRIPT=1 才下载执行官方脚本。

公司 Win10 在本机检查 Tailscale 登录、设备地址和服务，确认公司允许远程访问。管理员 PowerShell：

    tailscale ip -4
    Get-Service Tailscale,sshd,TermService
    Get-NetTCPConnection -State Listen -LocalPort 22,3389

核对 win10-remote 对应的地址。公司内先验证 sshm win10，再用手机热点断开公司 Wi-Fi 验证 sshm win10-remote 和 Windows App 远程桌面。两种连接分别用局域网地址和组网地址保存。接电时避免睡眠，并在重启后复测。仅授权指定设备访问必要端口，保留网络级身份验证，不开放公网端口。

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
# 从本机通过 Tailscale IP 访问 Win10：
ssh <Windows用户名>@100.x.y.z
# RDP：Microsoft Remote Desktop 连接 100.x.y.z:3389
```

## 安全建议

- 两端登录同一 tailnet，启用 MFA；按需配置 ACL
- Win10 防火墙仅允许获批的客户端组网地址及必要的公司内网来源，不默认放行整个组网地址段。
- 不要把 RDP/SSH 裸露公网

## 卸载

```bash
bash network/tailscale/tailscale.sh uninstall --yes
```

Linux 卸载不会自动删除 `/var/lib/tailscale`（登录状态），需彻底清理请手动删除。macOS cask 卸载后钥匙串/登录数据可能保留。

指定版本时只允许已核实来源的官方 pkg 原渠道升级，不自动降级。Linux 显式锁定版本将拒绝执行，请使用发行版包管理器。预览：bash tailscale.sh update --dry-run。
