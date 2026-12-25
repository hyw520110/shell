# nvm

Node.js 版本管理器安装脚本。

## 用途

- 从 GitHub 克隆 nvm 到 `${NVM_DIR}`（默认 `${HOME}/.nvm`），默认取最新 tag
- 在 `~/.zshrc`、`~/.bashrc`、`~/.bash_profile` 幂等写入带标记的加载块
- 支持只读检查与卸载（卸载会先备份 rc 文件）

## 依赖

- `git`
- `bash` 3.2+

## 用法

```bash
bash node/nvm/nvm.sh                 # 安装
bash node/nvm/nvm.sh --check         # 只读检查
bash node/nvm/nvm.sh --uninstall --yes
NVM_VERSION=v0.40.1 bash node/nvm/nvm.sh
```

## 验证方式

```bash
bash -n node/nvm/nvm.sh
bash node/nvm/nvm.sh --check
```

安装后新开终端执行 `nvm --version`。

## 卸载方式

```bash
bash node/nvm/nvm.sh --uninstall --yes
```

会移除 rc 文件中的标记块（原文件已备份）并删除 `${NVM_DIR}`。

## 环境变量

- `NVM_DIR`：安装目录，默认 `${HOME}/.nvm`
- `NVM_VERSION`：指定版本 tag，默认自动取最新
