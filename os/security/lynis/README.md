# lynis

## 用途

安装、运行与清理 lynis 系统安全审计工具，输出加固指数（hardening index）与审计报告，便于基线核查与安全加固。

- macOS：通过 `brew install lynis` 安装。
- Linux：优先包管理器（`apt` / `dnf` / `yum` / `zypper`）；缺失时从 CISOfy 官方仓库 clone 到 `/usr/local/lynis` 并软链 `/usr/local/bin/lynis`。

## 依赖

- 安装/卸载：root 权限；Linux 源码安装需 `git`，macOS 需 Homebrew。
- 审计：建议 root 权限以获得完整检查结果；非 root 也可运行，报告落到用户目录。

## 用法

```bash
# 安装（默认动作）
sudo bash lynis.sh install

# 指定源码安装版本
sudo LYNIS_VERSION=3.1.4 bash lynis.sh install

# 执行系统安全审计
sudo bash lynis.sh --audit

# 只读检查（无需 root）
bash lynis.sh --check

# 卸载（需 --yes 确认）
sudo bash lynis.sh --uninstall --yes

# 帮助
bash lynis.sh --help
```

环境变量：

| 变量 | 说明 | 默认值 |
| --- | --- | --- |
| `LYNIS_VERSION` | 源码安装锁定的版本 tag（可带 `v` 前缀） | `3.1.4` |
| `LYNIS_INSTALL_DIR` | 源码安装目录 | `/usr/local/lynis` |
| `LYNIS_REPO` | Git 仓库地址 | `https://github.com/CISOfy/lynis.git` |

审计报告路径：root 运行时为 `/var/log/lynis-report.dat`，非 root 运行时为 `${HOME}/.lynis/lynis-report.dat`。

## 验证方式

```bash
bash -n lynis.sh
bash lynis.sh --help
bash lynis.sh --check
bash lynis.sh --audit
```

`--check` 输出安装状态、版本信息、安装路径、上次报告路径与时间；未安装时输出"未安装"并返回 0。`--audit` 结束后打印报告路径与 `hardening index`。

## 卸载方式

```bash
sudo bash lynis.sh --uninstall --yes
```

Linux 下按安装来源移除软件包或清理 `/usr/local/lynis` 与 `/usr/local/bin/lynis`；macOS 下通过 Homebrew 卸载。审计报告文件不会自动删除，请按需手动清理。
