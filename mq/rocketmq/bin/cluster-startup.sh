#!/usr/bin/env bash
# 旧集群入口转发；二进制和配置始终从 --dir 指定的安装目录读取。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
exec bash "$SCRIPT_DIR/start.sh" "$@"
