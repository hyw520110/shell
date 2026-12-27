# Yarn

Yarn 是 JavaScript 包管理器。

## 依赖

- Node.js（含 npm、corepack）

## 用法

```bash
bash yarn.sh                # 安装（默认 1.22.22，corepack 优先，回退 npm）
bash yarn.sh --check        # 检查版本与路径
bash yarn.sh --uninstall --yes
YARN_VERSION=4.5.3 bash yarn.sh
NPM_REGISTRY=https://registry.npmmirror.com bash yarn.sh
```

## 验证

```bash
yarn --version
```

## 卸载

```bash
bash yarn.sh --uninstall --yes
```
