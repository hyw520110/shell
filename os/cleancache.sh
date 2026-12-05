#!/usr/bin/env bash
# 兼容旧的手动清理入口。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
exec bash "$SCRIPT_DIR/utils/cachemanager.sh" clean "$@"
