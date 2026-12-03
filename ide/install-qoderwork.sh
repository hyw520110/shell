#!/usr/bin/env bash

# 兼容入口：QoderWork 安装脚本已合并到 ai/qoder/qoder.sh。
# 本脚本只做参数转发，保留旧的调用方式；实际安装 / 更新 / 卸载 / 状态逻辑
# 全部由 ai/qoder/qoder.sh 统一处理（QoderWork / Qoder 桌面版 / Qoder CLI）。
#
# 用法:
#   install-qoderwork.sh [install|update|status|uninstall|start] [选项]
#
# 旧参数 -v / --version 会映射为统一脚本的 status。

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TARGET="$SCRIPT_DIR/../ai/qoder/qoder.sh"

if [[ ! -f "$TARGET" ]]; then
    printf '[qoderwork] error: 未找到统一脚本: %s\n' "$TARGET" >&2
    exit 1
fi

# 旧版 -v / --version 只关心版本，status 未安装时会返回非 0，这里不视为失败。
if [[ "${1:-}" == "-v" || "${1:-}" == "--version" ]]; then
    bash "$TARGET" status work --region global || true
    exit 0
fi

exec bash "$TARGET" "$@"
