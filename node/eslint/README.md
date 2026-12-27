# ESLint

ESLint 代码检查工具全局安装脚本，供编辑器与 CI 调用。

## 依赖

- Node.js（含 npm）

## 用法

```bash
bash eslint.sh                # 安装（默认 9.15.0）
bash eslint.sh --check        # 检查版本与路径
bash eslint.sh --uninstall --yes
NPM_REGISTRY=https://registry.npmmirror.com bash eslint.sh
```

## 验证

```bash
eslint --version
```

## 卸载

```bash
bash eslint.sh --uninstall --yes
```
