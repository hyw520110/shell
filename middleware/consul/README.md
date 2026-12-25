# Consul 部署脚本

## 用途

使用 HashiCorp 官方二进制包安装并管理 Consul，支持本地开发模式快速启动与基本生命周期管理（启动/停止/状态检查/卸载）。

## 依赖

- Linux / macOS（`uname -s` 支持 `Linux` / `Darwin`）
- `curl` 或 `wget`（下载安装包）
- `unzip`（解压官方 zip）
- 可写的安装目录：优先 `/usr/local/bin`，无权限时回退 `${HOME}/.local/bin`

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `CONSUL_VERSION` | `1.20.1` | 要安装的 Consul 版本 |
| `CONSUL_HOME` | `${HOME}/.consul` | 数据、日志、PID 文件目录 |
| `CONSUL_CONFIG` | `${HOME}/.consul/consul.hcl` | 非 dev 模式启动时使用的配置文件 |

## 用法

```bash
# 安装（默认动作）
bash middleware/consul/consul.sh install

# 指定版本安装
CONSUL_VERSION=1.20.1 bash middleware/consul/consul.sh install

# 以 dev 模式启动（仅绑定 127.0.0.1）
bash middleware/consul/consul.sh start --dev

# 以配置文件模式启动（需先准备 CONSUL_CONFIG）
bash middleware/consul/consul.sh start

# 查看状态
bash middleware/consul/consul.sh status

# 仅检查（只读，不做任何变更）
bash middleware/consul/consul.sh --check

# 停止
bash middleware/consul/consul.sh stop

# 卸载（需明确确认）
bash middleware/consul/consul.sh --uninstall --yes
```

## 非 dev 模式配置示例

`start`（非 `--dev`）要求配置文件存在，默认路径 `${CONSUL_CONFIG}`（默认 `${HOME}/.consul/consul.hcl`）。示例：

```hcl
server = true
bootstrap_expect = 1
datacenter = "dc1"
data_dir = "/path/to/consul/data"
client_addr = "127.0.0.1"
bind_addr = "127.0.0.1"
ui_config {
  enabled = true
}
```

> 注意：请将 `data_dir` 改为你本机的实际路径（建议与 `CONSUL_HOME/data` 一致）。

## 验证方式

```bash
# 脚本语法检查
bash -n middleware/consul/consul.sh

# 查看帮助
bash middleware/consul/consul.sh --help

# 只读检查（不安装、不启动）
bash middleware/consul/consul.sh --check
```

安装并启动后可进一步验证：

```bash
consul version
consul members
curl -s http://127.0.0.1:8500/v1/status/leader
```

## 卸载方式

```bash
bash middleware/consul/consul.sh --uninstall --yes
```

卸载会停止运行中的 Consul 进程，并删除二进制（`/usr/local/bin/consul` 或 `${HOME}/.local/bin/consul`）与本地数据目录（`${CONSUL_HOME}`）。如系统中还有其他位置的 `consul` 二进制，需手动清理。

## 说明

- `--check` 会分别输出“已安装版本”和“脚本锁定版本”，不一致时会提示版本漂移。
- 脚本为运维环境搭建用途，不包含任何渗透/漏洞扫描能力。
