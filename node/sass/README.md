# Sass

Dart Sass 编译器全局安装脚本。

## 依赖

- Node.js（含 npm）

## 用法

```bash
bash sass.sh                # 安装（默认 1.83.0）
bash sass.sh --check        # 检查版本与路径
bash sass.sh --uninstall --yes
NPM_REGISTRY=https://registry.npmmirror.com bash sass.sh
```

## 验证

```bash
sass --version
```

## 卸载

```bash
bash sass.sh --uninstall --yes
```
