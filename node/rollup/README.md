# Rollup

Rollup 模块打包器全局安装脚本。

## 依赖

- Node.js（含 npm）

## 用法

```bash
bash rollup.sh                # 安装（默认 4.28.1）
bash rollup.sh --check        # 检查版本与路径
bash rollup.sh --uninstall --yes
NPM_REGISTRY=https://registry.npmmirror.com bash rollup.sh
```

## 验证

```bash
rollup --version
```

## 卸载

```bash
bash rollup.sh --uninstall --yes
```
