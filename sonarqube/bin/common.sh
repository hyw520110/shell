#!/usr/bin/env bash
# 此文件随运维启动入口一起复制到真实安装目录，不包含官方运行时。
CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# 路径保护：不创建目录，不安装依赖，兼容 macOS/Linux Bash。
OPS_REPOSITORY_ROOT="${OPS_REPOSITORY_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)}"
ops_real_path() {
    local path="$1" parent leaf
    path="${path/#\~/$HOME}"
    [[ "$path" == /* ]] || path="$PWD/$path"
    if [[ -d "$path" ]]; then (cd -- "$path" && pwd -P); return; fi
    [[ "$path" != / ]] || { printf '/\n'; return; }
    parent=$(ops_real_path "$(dirname -- "$path")") || return
    leaf=$(basename -- "$path")
    case "$leaf" in
        .) printf '%s\n'  "$parent";;
        ..) dirname -- "$parent" ;;
        *) printf '%s/%s\n'  "${parent%/}" "$leaf";;
    esac
}
ops_external_dir() {
    local target root home probe root_is_home=0
    [[ -n "${1:-}" ]] || { echo '目录不能为空' >&2; return 1; }
    target=$(ops_real_path "$1") || return
    root=$(ops_real_path "$OPS_REPOSITORY_ROOT") || return
    home=$(ops_real_path "$HOME") || return
    # 仓库根与家目录重合（脚本直接部署在 ~ 下）时，家目录下的应用目录不属于仓库内部
    [[ -n "$root" && "$root" == "$home" ]] && root_is_home=1
    if [[ "$root_is_home" == "1" ]]; then
        case "$target" in /|"$home")
            echo "拒绝使用根目录、用户主目录或运维仓库作为安装/数据目录: $target" >&2; return 1 ;;
        esac
    else
        case "$target" in /|"$home"|"$root"|"$root"/*)
            echo "拒绝使用根目录、用户主目录或运维仓库作为安装/数据目录: $target" >&2; return 1 ;;
        esac
        case "$root/" in "$target/"*) echo "目录包含运维仓库，拒绝操作: $target" >&2; return 1 ;; esac
        probe="$target"
        while [[ "$probe" != / ]]; do
            if [[ -f "$probe/ai/ai-hub.sh" && -f "$probe/AGENTS.md" ]]; then
                echo "目标位于运维仓库内: $target" >&2; return 1
            fi
            probe=$(dirname -- "$probe")
        done
    fi
    [[ ! -e "$target" || -d "$target" ]] || { echo "目标不是目录: $target" >&2; return 1; }
    [[ ! -L "$target" ]] || { echo "目标为无法解析的符号链接: $target" >&2; return 1; }
    printf '%s\n'  "$target"
}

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
