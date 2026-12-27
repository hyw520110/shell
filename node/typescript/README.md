# TypeScript

TypeScript 编译器（`tsc`）全局安装脚本。

## 依赖

- Node.js（含 npm）

## 用法

```bash
bash typescript.sh                # 安装（默认 5.7.2）
bash typescript.sh --check        # 检查版本与路径
bash typescript.sh --uninstall --yes
NPM_REGISTRY=https://registry.npmmirror.com bash typescript.sh
```

## 验证

```bash
tsc --version
```

## 卸载

```bash
bash typescript.sh --uninstall --yes
```
