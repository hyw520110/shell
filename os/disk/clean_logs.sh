#!/usr/bin/env bash
set -euo pipefail
umask 077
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

LOG_DIR="$HOME/logs"
RETENTION_DAYS=10
DRY_RUN=0
SCHEDULE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -d|--dir) [[ $# -gt 1 ]] || { echo '--dir 需要目录' >&2; exit 1; }; LOG_DIR="$2"; shift 2 ;;
        -r|--retention) [[ $# -gt 1 ]] || { echo '--retention 需要天数' >&2; exit 1; }; RETENTION_DAYS="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --schedule) SCHEDULE=1; shift ;;
        -v|--version) echo 'clean_logs 2.0'; exit 0 ;;
        -h|--help)
            echo "用法: $0 [-d DIR] [-r DAYS] [--dry-run] [--schedule]"
            echo '默认 ~/logs，保留 10 天；只清理 .log/.log.gz，跳过打开的文件。'
            echo '--schedule 仅登记每天 01:00 的任务，不立即清理；--dry-run 不写文件或 cron。'
            exit 0 ;;
        -*) echo "未知参数: $1" >&2; exit 1 ;;
        *) LOG_DIR="$1"; shift ;; # 兼容旧 cron 中的位置参数
    esac
done
[[ "$RETENTION_DAYS" =~ ^[0-9]{1,4}$ ]] || { echo '保留天数必须为 0-9999 的整数' >&2; exit 1; }
RETENTION_DAYS=$((10#$RETENTION_DAYS))
LOG_DIR=$(ops_external_dir "$LOG_DIR")
[[ -d "$LOG_DIR" ]] || { echo "日志目录不存在，未执行任何清理: $LOG_DIR" >&2; exit 1; }
TMPDIR=$(ops_external_dir "${TMPDIR:-/tmp}")
export TMPDIR
shell_quote() {
    local value="$1"
    value=${value//\'/\'\\\'\'}
    printf "'%s'" "$value"
}
if [[ "$SCHEDULE" == 1 ]]; then
    case "$LOG_DIR$SCRIPT_DIR" in *$'\n'*|*$'\r'*|*%*) echo '定时任务路径不能包含换行或 %' >&2; exit 1 ;; esac
    marker="# ops-clean-logs:$LOG_DIR"
    command_line="0 1 * * * /bin/bash $(shell_quote "$SCRIPT_DIR/clean_logs.sh") -d $(shell_quote "$LOG_DIR") -r $RETENTION_DAYS $marker"
    if [[ "$DRY_RUN" == 1 ]]; then printf '%s\n' "$command_line"; exit 0; fi
    command -v crontab >/dev/null || { echo '需要 crontab' >&2; exit 1; }
    temp=$(mktemp)
    trap 'rm -f -- "$temp" "$temp.new" "$temp.err"' EXIT
    if ! crontab -l > "$temp" 2> "$temp.err"; then
        if ! grep -qi 'no crontab' "$temp.err"; then
            echo '读取现有 crontab 失败，未更新任何任务' >&2; exit 1
        fi
    fi
    if grep -Fqx -- "$command_line" "$temp"; then echo '定时任务未变化'; exit 0; fi
    backup_dir=$(ops_external_dir "$HOME/.local/state/ops/cron")
    mkdir -p "$backup_dir"
    backup=$(mktemp "$backup_dir/crontab.backup.XXXXXX")
    cp "$temp" "$backup"; chmod 600 "$backup"
    # 同一路径只更新本工具自己的任务，保留其他 cron。
    awk -v marker="$marker" 'length($0)<length(marker) || substr($0,length($0)-length(marker)+1)!=marker' "$temp" > "$temp.new"
    printf '%s\n' "$command_line" >> "$temp.new"
    crontab "$temp.new"; rm -f "$temp.new"
    echo "定时任务已更新，原配置备份: $backup"
    exit 0
fi
if ! command -v lsof >/dev/null && ! command -v fuser >/dev/null && [[ "$DRY_RUN" != 1 ]]; then
    echo '清理前需要 lsof 或 fuser 检测文件是否使用中；可先 --dry-run' >&2; exit 1
fi
list=$(mktemp)
trap 'rm -f -- "$list"' EXIT
find "$LOG_DIR" -type f \( -name '*.log' -o -name '*.log.gz' \) -mtime "+$RETENTION_DAYS" -print0 > "$list"
while IFS= read -r -d '' file; do
    if command -v lsof >/dev/null; then
        if lsof -t -- "$file" >/dev/null 2>&1; then echo "使用中，跳过: $file"; continue; fi
    elif command -v fuser >/dev/null; then
        if fuser "$file" >/dev/null 2>&1; then echo "使用中，跳过: $file"; continue; fi
    fi
    if [[ "$DRY_RUN" == 1 ]]; then
        echo "将清理: $file"
    else
        rm -- "$file"
        echo "已清理: $file"
    fi
done < "$list"
