#!/usr/bin/env bash
# AI Hub 入口：WorkBuddy（安装器仍位于仓库根目录 ide/，按方案不在本次迁移）
set -euo pipefail
AI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(dirname "$AI_DIR")"
exec bash "$REPO_DIR/ide/install-workbuddy.sh" "$@"
