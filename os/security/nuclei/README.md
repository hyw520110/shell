# nuclei

ProjectDiscovery Nuclei 安装与管理脚本（单脚本工具目录）。

## 用途

- 从 GitHub Releases 下载对应平台的 `nuclei` 二进制（支持 macOS/Linux，amd64/arm64）
- 安装到用户目录（默认 `${HOME}/.local/bin`），支持 `--dir` 指定安装目录
- 安装后尝试更新模板（`nuclei -update-templates`），失败仅告警不中断
- 支持状态检查与卸载

## 依赖

- `bash` 3.2+
- `curl` 或 `wget`（二选一）
- `unzip`
- 可选：`find`（用于统计模板数量）

## 用法

```bash
# 安装（默认）
bash os/security/nuclei/nuclei.sh
bash os/security/nuclei/nuclei.sh install

# 指定版本/安装目录
NUCLEI_VERSION=3.3.7 INSTALL_DIR="${HOME}/.local/bin" bash os/security/nuclei/nuclei.sh install
bash os/security/nuclei/nuclei.sh install --dir "${HOME}/.local/bin"

# 只读检查（不安装、不下载）
bash os/security/nuclei/nuclei.sh --check

# 卸载（需要 --yes）
bash os/security/nuclei/nuclei.sh --uninstall --yes

# 帮助
bash os/security/nuclei/nuclei.sh --help
```

## 环境变量

- `NUCLEI_VERSION`：版本号，默认 `3.3.7`（不带 `v` 前缀）
- `INSTALL_DIR`：安装目录，默认 `${HOME}/.local/bin`
- `NUCLEI_TEMPLATES_DIR`：模板目录，默认 `${HOME}/nuclei-templates`
- `DOWNLOAD_RETRIES`：下载重试次数，默认 `3`

## 验证方式

```bash
bash -n os/security/nuclei/nuclei.sh
bash os/security/nuclei/nuclei.sh --help
bash os/security/nuclei/nuclei.sh --check
```

安装后可执行：

```bash
nuclei -version
```

## 卸载方式

```bash
bash os/security/nuclei/nuclei.sh --uninstall --yes
```

卸载会删除安装目录下的 `nuclei` 二进制以及默认模板目录 `${HOME}/nuclei-templates`（若存在）。

## 注意事项

- 下载使用 `curl -fL`（失败可回退 `wget`），并校验文件大小，小于 1MB 视为失败。
- 重复执行安装是幂等的：若已是目标版本则跳过。
- 脚本不会修改系统级配置；若 `INSTALL_DIR` 不在 `PATH` 中，会提示手动添加。
