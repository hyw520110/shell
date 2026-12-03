#!/usr/bin/env bash
# AI Hub 入口：Sub2API
# 保留 gateway/sub2api/ 下的 docker-compose.yml 与源码结构，入口统一收敛到 ai/sub2api/sub2api.sh。
set -euo pipefail
AI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec bash "$AI_DIR/gateway/sub2api/startup.sh" "$@"
