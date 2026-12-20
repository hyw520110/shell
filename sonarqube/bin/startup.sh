#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/common.sh"
sonar_context "$@"
if [[ "$DRY_RUN" == 1 ]]; then echo "启动 SonarQube，安装目录: ${BASE_DIR}；强制重启: $FORCE"; exit 0; fi
if [[ -f "$BASE_DIR/docker-compose.yml" ]]; then
    for dir in data extensions logs conf; do
        ops_external_dir "$BASE_DIR/$dir" >/dev/null
    done
    if [[ "$(uname -s)" == Linux ]]; then
        sysctl -w vm.max_map_count=524288 >/dev/null || true
        sysctl -w fs.file-max=131072 >/dev/null || true
        ulimit -n 131072 || true; ulimit -u 8192 || true
    fi
    mkdir -p "$BASE_DIR/data" "$BASE_DIR/extensions" "$BASE_DIR/logs" "$BASE_DIR/conf"
    [[ "$FORCE" == 0 ]] || compose_cmd down
    compose_cmd up -d
    compose_cmd ps -a
else
    setup_java_home
    host_script=$(sonar_host_script)
    "$host_script" start
fi
