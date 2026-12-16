#!/usr/bin/env bash
# TiDB 表/数据库导出，统一使用备份引擎与连接凭据处理。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
exec bash "$SCRIPT_DIR/backup.sh" export "$@"
