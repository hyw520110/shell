# vault

HashiCorp Vault 安装与管理脚本（单脚本工具目录）。

## 用途

- 从 HashiCorp 官方发布地址下载对应平台的 Vault zip 包（支持 macOS/Linux，amd64/arm64）
- 解压安装到 `/usr/local/bin`（无写权限时自动回退 `${HOME}/.local/bin`）
- 支持 `start` / `stop` / `status` / `--check` / `--uninstall`
- 支持 `start --dev` 本地开发模式（仅本地开发使用）

## 依赖

- `bash` 3.2+
- `curl` 或 `wget`（二选一）
- `unzip`

## 用法

```bash
# 安装（默认）
bash os/security/vault/vault.sh
bash os/security/vault/vault.sh install

# 指定版本/安装目录
VAULT_VERSION=1.18.1 INSTALL_DIR="${HOME}/.local/bin" bash os/security/vault/vault.sh install
bash os/security/vault/vault.sh install --dir "${HOME}/.local/bin"

# 启动（dev 模式，仅本地开发）
bash os/security/vault/vault.sh start --dev

# 启动（非 dev 模式：需你自行准备存储后端/配置，并设置 VAULT_ADDR）
export VAULT_ADDR="https://127.0.0.1:8200"
export VAULT_CONFIG_FILE="/path/to/vault.hcl"   # 可选
bash os/security/vault/vault.sh start

# 查看状态 / 停止
bash os/security/vault/vault.sh status
bash os/security/vault/vault.sh stop

# 只读检查（不安装、不下载、不启动服务）
bash os/security/vault/vault.sh --check

# 卸载（需要 --yes）
bash os/security/vault/vault.sh --uninstall --yes

# 帮助
bash os/security/vault/vault.sh --help
```

## 环境变量

- `VAULT_VERSION`：版本号，默认 `1.18.1`
- `INSTALL_DIR`：安装目录，默认 `/usr/local/bin`（无权限时回退 `${HOME}/.local/bin`）
- `VAULT_ADDR`：Vault 地址（如 `https://127.0.0.1:8200`）
- `VAULT_HOME`：运行数据目录，默认 `${HOME}/.vault`
- `VAULT_CONFIG_FILE`：非 dev 模式启动时可选的配置文件路径
- `DOWNLOAD_RETRIES`：下载重试次数，默认 `3`

## 验证方式

```bash
bash -n os/security/vault/vault.sh
bash os/security/vault/vault.sh --help
bash os/security/vault/vault.sh --check
```

安装后可执行：

```bash
vault version
```

## 卸载方式

```bash
bash os/security/vault/vault.sh --uninstall --yes
```

卸载会停止运行中的 Vault（按 pid 文件）并删除二进制；不会删除 `${VAULT_HOME}` 数据目录，避免误删用户数据。

## 注意事项

- 下载地址使用 HashiCorp 官方发布源：`https://releases.hashicorp.com/vault/<版本>/...`
- 下载使用 `curl -fL`（失败可回退 `wget`），并校验文件大小，小于 1MB 视为失败。
- `start --dev` 使用 `vault server -dev -dev-root-token-id=root` 启动，仅限本地开发；root token 仅在终端打印，脚本不会写入任何配置文件。
- 非 dev 模式下脚本只负责 `nohup` 启动并记录 pid 到 `${HOME}/.vault/vault.pid`，不负责生成生产配置/存储后端。
