# fail2ban

## 用途

自动化安装与配置 fail2ban，用于防范 SSH 暴力破解：按失败次数封禁来源 IP。脚本同时提供只读状态检查与卸载能力。

- Linux：自动识别 `apt` / `dnf` / `yum` / `zypper` 安装包，生成 `/etc/fail2ban/jail.local`，执行 `systemctl enable --now fail2ban`。
- macOS：fail2ban 在 macOS 上仅实验性支持（无 iptables，依赖 pf），脚本只执行 `brew install fail2ban` 与配置文件生成，不自动启动服务。

## 依赖

- Linux：root 权限、`systemctl`（推荐）、对应包管理器。
- macOS：root 权限（安装类操作）、Homebrew。

## 用法

```bash
# 安装并配置（默认动作）
sudo bash fail2ban.sh install

# 自定义封禁参数
sudo F2B_BANTIME=1h F2B_FINDTIME=10m F2B_MAXRETRY=3 F2B_SSH_PORT=2222 bash fail2ban.sh install

# 只读检查（无需 root）
bash fail2ban.sh --check

# 卸载（需 --yes 确认）
sudo bash fail2ban.sh --uninstall --yes

# 帮助
bash fail2ban.sh --help
```

环境变量：

| 变量 | 说明 | 默认值 |
| --- | --- | --- |
| `F2B_BANTIME` | 封禁时长 | `10m` |
| `F2B_FINDTIME` | 检测窗口 | `10m` |
| `F2B_MAXRETRY` | 最大失败次数 | `5` |
| `F2B_SSH_PORT` | SSH 端口 | `ssh` |

生成的配置包含 `[DEFAULT]` 与 `[sshd]` 监狱；覆盖已有 `jail.local` 前会自动备份为 `jail.local.bak.<时间戳>`，文件权限为 `600`。

## 验证方式

```bash
bash -n fail2ban.sh
bash fail2ban.sh --help
bash fail2ban.sh --check
```

`--check` 输出安装状态、版本信息、服务状态、当前封禁 IP 数量与配置文件路径；未安装时输出"未安装"并返回 0。安装后可再执行 `fail2ban-client status sshd` 核对监狱状态。

## 卸载方式

```bash
sudo bash fail2ban.sh --uninstall --yes
```

卸载会先停止并禁用服务，再通过包管理器移除软件包。配置文件及备份文件不会自动删除，确认无需保留后请手动清理。
