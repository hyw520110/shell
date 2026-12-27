# Prettier

Prettier 代码格式化工具全局安装脚本。

## 依赖

- Node.js（含 npm）

## 用法

```bash
bash prettier.sh                # 安装（默认 3.4.2）
bash prettier.sh --check        # 检查版本与路径
bash prettier.sh --uninstall --yes
NPM_REGISTRY=https://registry.npmmirror.com bash prettier.sh
```

## 验证

```bash
prettier --version
```

## 卸载

```bash
bash prettier.sh --uninstall --yes
```
