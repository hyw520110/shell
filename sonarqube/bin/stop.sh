#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/common.sh"
sonar_context "$@"
if [[ "$DRY_RUN" == 1 ]]; then echo "停止 SonarQube，安装目录: ${BASE_DIR}；移除容器: $FORCE"; exit 0; fi
if [[ -f "$BASE_DIR/docker-compose.yml" ]]; then
    if [[ "$FORCE" == 1 ]]; then compose_cmd down; else compose_cmd stop; fi
else
    setup_java_home
    host_script=$(sonar_host_script)
    "$host_script" stop
fi
