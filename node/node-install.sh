#!/usr/bin/env bash
# 兼容旧入口；所有 Node 安装/卸载逻辑集中到 node.sh。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
exec bash "$SCRIPT_DIR/node.sh" "$@"
