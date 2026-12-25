# etcd 部署脚本

etcd 分布式键值存储的单节点部署脚本（GitHub Releases 二进制安装）。

## 用途

- 从 GitHub Releases 下载指定版本 etcd 二进制（默认 `3.5.17`）
- 安装到 `/usr/local/etcd`（无权限自动回退到 `${HOME}/.local/etcd`）
- 软链接 `etcd`、`etcdctl` 到 `/usr/local/bin` 或 `${HOME}/.local/bin`
- 提供单节点 `start` / `stop` / `status` / `--check` / `--uninstall` 管理入口

## 为什么使用二进制而不是 Docker

- 本仓库定位是环境搭建与运维自动化脚本，二进制方式可在无 Docker/容器运行时的最小化环境直接使用。
- 便于与本机已有进程管理、端口检查、离线/内网分发等运维流程一致。
- 仍可按需自行使用容器方式部署；本脚本不负责容器编排。

## 依赖

- `bash` 3.2+
- `curl` 或 `wget`
- `tar`
- Linux/macOS（支持 `amd64` / `arm64`）

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `ETCD_VERSION` | `3.5.17` | 安装的 etcd 版本（锁定版本） |
| `ETCD_HOME` | `/usr/local/etcd` 或 `~/.local/etcd` | 安装目录 |
| `ETCD_DATA_DIR` | `~/.etcd/data` | 数据目录 |
| `DEBUG` | `0` | 设为 `1` 输出调试日志 |

## 用法

```bash
# 安装（默认）
bash middleware/etcd/etcd.sh install

# 指定版本安装
ETCD_VERSION=3.5.17 bash middleware/etcd/etcd.sh install

# 启动单节点（本地监听 127.0.0.1:2379/2380）
bash middleware/etcd/etcd.sh start --dev

# 停止 / 状态
bash middleware/etcd/etcd.sh stop
bash middleware/etcd/etcd.sh status

# 只读检查（不修改系统）
bash middleware/etcd/etcd.sh --check

# 卸载（需确认，保留数据目录）
bash middleware/etcd/etcd.sh --uninstall --yes
```

## 验证方式

```bash
# 语法检查
bash -n middleware/etcd/etcd.sh

# 查看帮助
bash middleware/etcd/etcd.sh --help

# 只读状态检查（输出安装路径、版本、进程、端口/健康状态）
bash middleware/etcd/etcd.sh --check
```

安装并启动后可进一步验证：

```bash
# 版本
etcd --version
etcdctl version

# 健康检查
ETCDCTL_API=3 etcdctl --endpoints=http://127.0.0.1:2379 endpoint health
```

## 卸载方式

```bash
# 停止并删除安装目录与软链接（必须 --yes）
bash middleware/etcd/etcd.sh --uninstall --yes
```

说明：

- 卸载会删除安装目录和指向该安装目录的软链接。
- 数据目录默认保留在 `~/.etcd/data`，需手动清理时请自行删除。

## 说明

- 脚本为**幂等**设计：已安装且版本一致时重复执行会跳过下载；已在运行时 `start` 只提示。
- `--check` 会分别输出“已装版本”和“脚本锁定版本”，不一致时提示版本漂移。
- 默认仅监听 `127.0.0.1`，适合本地开发/单机运维场景。
