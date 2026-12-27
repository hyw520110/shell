# Vault

HashiCorp Vault 二进制安装脚本（密钥/凭证管理）。

## 依赖

- curl 或 wget
- unzip

## 用法

```bash
bash vault.sh                 # 安装到 ${HOME}/.local/bin
bash vault.sh --check         # 检查版本与路径
bash vault.sh --uninstall --yes
VAULT_VERSION=1.18.2 bash vault.sh
```

## 验证

```bash
vault version
```

## 卸载

```bash
bash vault.sh --uninstall --yes
```
