#!/usr/bin/env bash
# 兼容旧运维入口。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
exec bash "$SCRIPT_DIR/utils/clean_logs.sh" "$@"
