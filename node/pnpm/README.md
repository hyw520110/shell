# pnpm

pnpm 包管理器安装脚本。

## 用途

- Node ≥ 16 且存在 corepack 时优先 `corepack enable pnpm` 并激活指定版本
- 否则回退 `npm install -g pnpm@<版本> --prefix ${PNPM_HOME}`
- 支持只读检查（含版本漂移提示）与卸载

## 依赖

- Node.js 与 npm（先执行 `bash node/node.sh`）

## 用法

```bash
bash node/pnpm/pnpm.sh                # 安装
bash node/pnpm/pnpm.sh --check        # 只读检查
bash node/pnpm/pnpm.sh --uninstall --yes
PNPM_VERSION=9.15.4 bash node/pnpm/pnpm.sh
```

## 验证方式

```bash
bash -n node/pnpm/pnpm.sh
bash node/pnpm/pnpm.sh --check
pnpm --version
```

## 卸载方式

```bash
bash node/pnpm/pnpm.sh --uninstall --yes
```

会禁用 corepack 中的 pnpm、执行 `npm uninstall -g pnpm`，并删除 `${PNPM_HOME}/bin/pnpm`；`${PNPM_HOME}` 目录保留，避免误删已安装的全局包。

## 环境变量

- `PNPM_VERSION`：默认 `9.15.4`
- `PNPM_HOME`：默认 `${HOME}/.local/share/pnpm`
