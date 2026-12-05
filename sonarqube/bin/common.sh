#!/usr/bin/env bash
# 此文件随运维启动入口一起复制到真实安装目录，不包含官方运行时。
CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
if [[ -f "$CURRENT_DIR/ops-paths.sh" ]]; then
    source "$CURRENT_DIR/ops-paths.sh"
else
    source "$CURRENT_DIR/../../lib/ops-paths.sh"
fi
sonar_context() {
    local candidate="${CURRENT_DIR%/*}"
    FORCE=0 DRY_RUN=0
    case "$candidate" in "$OPS_REPOSITORY_ROOT"|"$OPS_REPOSITORY_ROOT"/*) candidate="$HOME/sonarqube" ;; esac
    BASE_DIR="${SONARQUBE_HOME:-$candidate}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d|--dir) [[ $# -gt 1 ]] || { echo '--dir 需要目录' >&2; return 1; }; BASE_DIR="$2"; shift 2 ;;
            -f|--force) FORCE=1; shift ;;
            --dry-run) DRY_RUN=1; shift ;;
            -h|--help) echo '用法: startup.sh|stop.sh [--dir DIR] [-f] [--dry-run]；仓库入口默认操作 ~/sonarqube'; exit 0 ;;
            *) echo "未知参数: $1" >&2; return 1 ;;
        esac
    done
    BASE_DIR=$(ops_external_dir "$BASE_DIR") || return
    if [[ "$DRY_RUN" == 0 ]]; then
        [[ -d "$BASE_DIR" ]] || { echo "安装目录不存在，请先运行安装脚本: $BASE_DIR" >&2; return 1; }
        cd -- "$BASE_DIR"
    fi
}
setup_java_home() {
    if [[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/java" ]]; then
        export PATH="$JAVA_HOME/bin:$PATH"; return 0
    fi
    local candidate
    for candidate in "/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home" "/usr/local/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home" "/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home" "/usr/local/opt/openjdk/libexec/openjdk.jdk/Contents/Home"; do
        if [[ -x "$candidate/bin/java" ]]; then
            export JAVA_HOME="$candidate" PATH="$candidate/bin:$PATH"; return 0
        fi
    done
    command -v java >/dev/null || { echo '找不到 Java' >&2; return 1; }
}
compose_cmd() {
    if command -v docker-compose >/dev/null 2>&1; then docker-compose "$@"
    elif command -v docker >/dev/null 2>&1; then docker compose "$@"
    else echo '需要 Docker Compose' >&2; return 1; fi
}
sonar_host_script() {
    local candidate platform
    case "$(uname -s)" in Darwin) platform=macosx-universal-64 ;; Linux) platform=linux-x86-64 ;; *) echo '不支持的平台' >&2; return 1 ;; esac
    for candidate in "$BASE_DIR/bin/$platform/sonar.sh" "$BASE_DIR/bin/sonar.sh"; do
        [[ ! -x "$candidate" ]] || { printf '%s\n' "$candidate"; return 0; }
    done
    echo "安装目录中没有官方 sonar.sh: $BASE_DIR" >&2; return 1
}
