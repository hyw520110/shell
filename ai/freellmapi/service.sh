#!/usr/bin/env bash
# start.sh/stop.sh 为指向本文件的兼容软链接。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# 路径保护：不创建目录，不安装依赖，兼容 macOS/Linux Bash。
OPS_REPOSITORY_ROOT="${OPS_REPOSITORY_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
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
    local target root home probe
    [[ -n "${1:-}" ]] || { echo '目录不能为空' >&2; return 1; }
    target=$(ops_real_path "$1") || return
    root=$(ops_real_path "$OPS_REPOSITORY_ROOT") || return
    home=$(ops_real_path "$HOME") || return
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
    [[ ! -e "$target" || -d "$target" ]] || { echo "目标不是目录: $target" >&2; return 1; }
    [[ ! -L "$target" ]] || { echo "目标为无法解析的符号链接: $target" >&2; return 1; }
    printf '%s\n'  "$target"
}

ACTION=start
[[ "$(basename "$0")" != stop.sh ]] || ACTION=stop
INSTALL_DIR="${INSTALL_DIR:-$HOME/freellmapi}"
DRY_RUN=0
if [[ $# -gt 0 ]]; then
    case "$1" in start|up|stop|down|restart|logs|status|update) ACTION="$1"; shift ;; esac
fi
while [[ $# -gt 0 ]]; do
    case "$1" in
        -d|--dir) [[ $# -gt 1 ]] || { echo '--dir 需要目录' >&2; exit 1; }; INSTALL_DIR="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) echo "用法: $0 [start|stop|restart|logs|status|update] [--dir DIR] [--dry-run]"; exit 0 ;;
        -*) echo "未知参数: $1" >&2; exit 1 ;;
        *) INSTALL_DIR="$1"; shift ;; # 兼容 start.sh/stop.sh DIR
    esac
done
INSTALL_DIR=$(ops_external_dir "$INSTALL_DIR")
case "$ACTION" in
    start|up) args=(up -d) ;;
    stop|down) args=(down) ;;
    restart) args=(restart) ;;
    logs) args=(logs -f --tail 100) ;;
    status) args=(ps) ;;
    update) args=(up -d --build) ;;
esac
if [[ "$DRY_RUN" == 1 ]]; then
    printf '目录: %s\n动作: %s\n' "$INSTALL_DIR" "$ACTION"
    [[ "$ACTION" != update ]] || echo 'git pull --rebase origin main'
    printf 'compose'; printf ' %q' "${args[@]}"; printf '\n'; exit 0
fi
[[ -d "$INSTALL_DIR" ]] || { echo "安装目录不存在，请先安装: $INSTALL_DIR" >&2; exit 1; }
[[ -f "$INSTALL_DIR/compose.yml" || -f "$INSTALL_DIR/compose.yaml" || -f "$INSTALL_DIR/docker-compose.yml" || -f "$INSTALL_DIR/docker-compose.yaml" ]] || { echo '安装目录中没有 Compose 配置' >&2; exit 1; }
if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    compose=(docker compose)
elif command -v docker-compose >/dev/null; then
    compose=(docker-compose)
else echo '需要 Docker Compose' >&2; exit 1; fi
cd -- "$INSTALL_DIR"
if [[ "$ACTION" == update ]]; then
    [[ -d .git ]] || { echo '安装目录不是 FreeLLMAPI Git checkout' >&2; exit 1; }
    git pull --rebase origin main
fi
"${compose[@]}" "${args[@]}"
