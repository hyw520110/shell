#!/usr/bin/env bash
# 将 WSL 环境初始化与用户参数分离。
set -euo pipefail
export PATH="$HOME/.local/node/bin:$HOME/.local/bin:$PATH"
exec bash "$(dirname "${BASH_SOURCE[0]}")/ai-hub.sh" "$@"
