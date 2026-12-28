# Windows 10 远程开发配套主机（SSH / RDP / WSL2 / Tailscale）

面向公司局域网 **Windows 10 专业版** 开发配套机的一键配置脚本，开启：

- **命令行**：OpenSSH Server（`ssh` / `scp` / `sftp`，默认 22）
- **图形**：Windows 远程桌面 RDP（默认 3389，启用 NLA）
- **Linux 测试环境（可选）**：WSL2 + 指定发行版（默认 Ubuntu）
- **跨网远程（可选）**：Tailscale（公司/回家同一方式直连，推荐）

脚本：
- `bootstrap.ps1`：**单文件引导**（先打通 SSH/RDP 临时通道，Win10 上只需下载这一个）
- `setup-remote-access.ps1`：完整配置（status/install/uninstall，含 WSL2/Tailscale）
- `install-ssh-key.ps1`：Windows OpenSSH 公钥安装与 ACL 修复（由 Mac 侧管道调用）
- `config-ssh-shell.ps1`：切换/查询 Windows OpenSSH 默认登录 Shell（`cmd.exe` ↔ `PowerShell`）
- `install-wsl-tools.sh`：在 WSL(Ubuntu) 内安装 `libarchive-tools`（提供 `bsdtar`，对齐 Windows/macOS 的 ZIP 能力）

## 适用前提

- Windows 10 专业版/企业版/教育版，建议 2004 (19041) 及以上
- `install/uninstall` 必须**以管理员身份运行 PowerShell**
- 回家访问推荐 Tailscale；若使用 frp，需要一台公网 VPS（见下文）

## 最简方式（推荐：先连上，再配置）

### A. Win10 上只下载 1 个脚本并执行（临时通道）
管理员 PowerShell 执行（任选其一）：

```powershell
# 方式1：仓库已推送后，一行下载+执行（推荐）
irm https://raw.githubusercontent.com/hyw520110/shell/main/os/windows/remote-access/bootstrap.ps1 -OutFile $env:TEMP\b.ps1; powershell -ExecutionPolicy Bypass -File $env:TEMP\b.ps1

# 方式2：已拿到文件时本地执行
powershell -ExecutionPolicy Bypass -File .\bootstrap.ps1
```

`bootstrap.ps1` 只做最小动作：开启 SSH(22) + RDP(3389) + 防火墙放行，并打印可直接复制的 `ssh` 命令。

### B. Mac 侧连上后再传完整脚本继续配置
```bash
# 1) 先连通
ssh <Windows用户名>@<Win10局域网IP>

# 2) 传完整配置脚本
scp /Users/mac/workspace/shell/os/windows/remote-access/setup-remote-access.ps1 <Windows用户名>@<Win10局域网IP>:~/
```

```powershell
# 3) 在 Win10（管理员 PowerShell）继续
powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action status
powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -EnableWSL -InstallTailscale -Yes
# 需要重启（首次开 WSL2）则重启后再跑一次上面 install 命令
```

## `setup-remote-access.ps1` 用法

```powershell
powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action status
powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -Yes
powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -EnableWSL -InstallTailscale -Yes
powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -EnableWSL -InstallTailscale -AllowFrom "100.64.0.0/10,192.168.0.0/16" -Yes
powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action uninstall -Yes
```

参数：

| 参数 | 说明 | 默认值 |
| --- | --- | --- |
| `-Action` | `install` / `uninstall` / `status` | `status` |
| `-EnableWSL` | 启用 WSL2 并安装发行版（可能需要重启后再跑一次） | 关闭 |
| `-Distro` | WSL 发行版 | `Ubuntu` |
| `-InstallTailscale` | 安装 Tailscale（`winget` 优先，回退官方 MSI） | 关闭 |
| `-AllowFrom` | 限制 22/3389 防火墙来源 CIDR，逗号分隔 | 不限制 |
| `-Yes` | 跳过确认（非交互自动生效） | 关闭 |

## Windows SSH 免密登录（Mac 侧一键配置）

Windows OpenSSH 默认 Shell 是 `cmd.exe`，且管理员账号的公钥必须写入 `C:\ProgramData\ssh\administrators_authorized_keys` 并修正 ACL，因此**不能用 `ssh-copy-id` 直接推 Windows**。请用本目录的 `install-ssh-key.ps1`（Mac 侧一条管道即可）：

```bash
{
  printf "\$pub = '%s'\n" "$(LC_ALL=C tr -cd ' -~' < ~/.ssh/id_ed25519.pub | sed "s/'/''/g")"
  cat /Users/mac/workspace/shell/os/windows/remote-access/install-ssh-key.ps1
  printf '\n'   # Windows PowerShell 5.1 从 stdin 读取时，末尾空行用于触发最后一个 try 块执行
} | ssh Administrator@<Win10局域网IP> "powershell -NoProfile -ExecutionPolicy Bypass -Command -"

# 验证（不再要求密码）
ssh -o BatchMode=yes Administrator@<Win10局域网IP> echo OK
```

> `install-ssh-key.ps1` 刻意只用 ASCII：Windows PowerShell 5.1 通过 stdin 执行脚本时按控制台代码页解码，UTF-8 中文会乱码甚至破坏引号；中文说明统一放在本文档。

仓库的 `network/ssh-key-setup.sh` 已兼容 Windows OpenSSH（自动识别并走上述 PowerShell 流程，单次连接完成推送，非 Windows 目标仍用 `ssh-copy-id`）。同一台机器上的 Windows(22) 与 WSL2(2222) 建议用 `--alias` 区分 `~/.ssh/config` 条目：

```bash
bash network/ssh-key-setup.sh -h 192.168.1.40 -u Administrator -p 22 --alias win10 --no-connect
bash network/ssh-key-setup.sh -h 192.168.1.40 -u ubuntu -p 2222 --alias win10-wsl --no-connect
ssh win10 echo OK
ssh win10-wsl echo OK
```

WSL2 Ubuntu（Linux sshd，通常 2222 端口）也可按标准方式：

```bash
ssh-copy-id -p 2222 ubuntu@<Win10局域网IP>
ssh -o BatchMode=yes -p 2222 ubuntu@<Win10局域网IP> echo OK
```

> 免密验证成功前**不要**关闭密码登录；验证通过后在 Windows `C:\ProgramData\ssh\sshd_config` 与 WSL `/etc/ssh/sshd_config` 设置 `PasswordAuthentication no` 并重启 sshd。

## Windows 默认 SSH Shell 切换（cmd ↔ PowerShell）

Windows OpenSSH 登录后默认进入 `cmd.exe`，Linux 风格命令（`ls`/`pwd`/`cat`/`cp`/`mv`）不可用。`config-ssh-shell.ps1` 通过注册表
`HKLM:\SOFTWARE\OpenSSH` 的 `DefaultShell`/`DefaultShellArguments` 切换默认 Shell，并把原始值一次性备份到
`HKLM:\SOFTWARE\OpenSSH\shell-bak`；改动后调度一次延迟 `Restart-Service sshd`（约 1 秒），当前会话不会中途断开。

Mac 侧一条管道推送并执行（脚本刻意只用 ASCII，原因同 `install-ssh-key.ps1`）：

```bash
cat os/windows/remote-access/config-ssh-shell.ps1 | \
  ssh win10 "powershell -NoProfile -Command \"\$i=[Console]::In.ReadToEnd(); Set-Content C:\\Windows\\Temp\\config-ssh-shell.ps1 -Value \$i\""

# 查询当前默认 Shell（只读）
ssh win10 "powershell -NoProfile -File C:\Windows\Temp\config-ssh-shell.ps1 -Action status"

# 切到 PowerShell（幂等；非交互必须 -Yes）
ssh win10 "powershell -NoProfile -File C:\Windows\Temp\config-ssh-shell.ps1 -Action powershell -Yes"

# 切回 cmd（删除注册表覆盖项）
ssh win10 "powershell -NoProfile -File C:\Windows\Temp\config-ssh-shell.ps1 -Action cmd -Yes"
```

验证（新开一次连接）：

```bash
ssh win10 ls     # PowerShell 下可用
ssh win10 pwd     # 输出 C:\Users\Administrator
```

> 只影响 OpenSSH 的登录 Shell；`setup-remote-access.ps1`、`install-ssh-key.ps1` 等按 `-File` 显式调用，不受默认 Shell 影响。

## WSL 工具补齐（bsdtar / ZIP 能力）

WSL 的 Ubuntu 自带 GNU tar（无 ZIP 支持），而本仓库 `java/java-app/deploy.sh` 的 ZIP 部署依赖 `bsdtar`。
`install-wsl-tools.sh`（apt 模式）在 WSL 内安装 `libarchive-tools`，幂等且支持非交互：

```bash
# 在 Mac 上通过 WSL SSH 别名执行（SUDO_PASSWORD 仅在运行时注入，不写仓库）
export SUDO_PASSWORD=<ubuntu密码>
cat os/windows/remote-access/install-wsl-tools.sh | \
  ssh win10-wsl "bash -s install --yes"
unset SUDO_PASSWORD

# 只读检查
ssh win10-wsl "bash -s check" < os/windows/remote-access/install-wsl-tools.sh

# 验证
ssh win10-wsl "bsdtar --version && bsdtar -a -cf /tmp/t.zip /etc/hostname && bsdtar -tf /tmp/t.zip && rm -f /tmp/t.zip"
```

> `SUDO_PASSWORD` 只用于本次运行时注入，严禁写入脚本、仓库或文档。

## 验证

```powershell
# Windows 本机
Get-Service sshd,TermService | Format-Table Name,Status,StartType
Get-NetTCPConnection -State Listen -LocalPort 22,3389 | Format-Table LocalPort,OwningProcess
wsl -l -v
tailscale status
```

macOS（当前主机）侧：

```bash
# 公司内网直连用局域网 IP；回家用 Tailscale IP（100.x.y.z）
ssh <Windows用户名>@<目标IP>

# 图形：Microsoft Remote Desktop 连接 <目标IP>:3389
```

## 推荐落地顺序（Win10 专业版）

1. 在 Win10 管理员 PowerShell 执行：`setup-remote-access.ps1 -Action install -EnableWSL -InstallTailscale -Yes`
2. 若提示重启（首次启用 WSL2），重启后再执行一次同样命令完成发行版安装
3. 在 Win10 与 Mac 上分别登录同一 Tailscale 账号（`tailscale up` / 托盘登录）
4. Mac 侧用 Tailscale IP 验证：`ssh` + Microsoft Remote Desktop 各连一次
5. 公司内网与家里网络各验证一次；确认 sshd/TermService/Tailscale 开机自启

## 安全建议（必须做）

- 不要把 **22/3389 裸露到公网**；回家访问优先用 Tailscale/ZeroTier 虚拟组网
- 使用 `-AllowFrom` 将 22/3389 限制为 `100.64.0.0/10`（Tailscale）+ 公司内网段
- SSH 建议仅密钥登录（在 `C:\ProgramData\ssh\sshd_config` 配置 `PasswordAuthentication no`，并放置 `administrators_authorized_keys` / 用户 `authorized_keys`）
- RDP 已启用 NLA；使用强密码并开启账户锁定策略
- 如必须自建 frp：把 22/3389 映射到 VPS 高位端口，启用 `tls_enable`/`token`，VPS 侧配合防火墙白名单；仓库内 frp 服务端脚本见 `network/frp/install.sh`

## 卸载 / 回滚

- 本脚本 `uninstall` 仅禁用 SSH/RDP 并关闭防火墙规则，**不删除** WSL2 发行版与 Tailscale（避免误删数据）
- 彻底移除 OpenSSH Server：设置 → 应用 → 可选功能 → 卸载“OpenSSH 服务器”
- 彻底移除 WSL：`wsl --unregister <Distro>` 后在可选功能中关闭 WSL/虚拟机平台

## 与本仓库的关系

- 本脚本放在 `os/windows/remote-access/`，面向 Windows 配套机初始化；本仓库其余自动化脚本主要面向 Linux/macOS，在 Win10 上建议通过 WSL2 执行与验证。