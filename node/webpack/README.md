# Webpack

Webpack 打包器与 CLI 全局安装脚本。

## 依赖

- Node.js（含 npm）

## 用法

```bash
bash webpack.sh                # 安装（默认 webpack 5.97.1 + webpack-cli 6.0.1）
bash webpack.sh --check        # 检查版本与路径
bash webpack.sh --uninstall --yes
NPM_REGISTRY=https://registry.npmmirror.com bash webpack.sh
```

## 验证

```bash
webpack --version
```

## 卸载

```bash
bash webpack.sh --uninstall --yes
```
