#!/bin/bash
# 停止 Gitea 服务
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
"$SCRIPT_DIR/gitea.sh" --stop
