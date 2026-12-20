#!/usr/bin/env bash
# TiDB backup/export 共用的逻辑备份引擎；不安装软件、不将数据写入运维仓库。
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

MODE=backup
case "${1:-}" in
    backup|export) MODE="$1"; shift ;;
esac
INSTALL_DIR="${TIDB_INSTALL_DIR:-/opt/tidb}"
BACKUP_DIR="${TIDB_BACKUP_DIR:-/data/tidb/backup}"
HOST="${TIDB_HOST:-127.0.0.1}"
PORT="${TIDB_PORT:-4000}"
DB_USER="${TIDB_USER:-root}"
PASSWORD="${MYSQL_PWD:-${TIDB_PASSWORD:-}}"
PASSWORD_PROVIDED="${MYSQL_PWD+x}${TIDB_PASSWORD+x}"
DATABASE="${TIDB_DATABASE:-all}"
TABLE="" COMPRESS=1 DRY_RUN=0 RETENTION_DAYS="${TIDB_RETENTION_DAYS:-7}" CLEANUP=1
help() {
    echo "用法: $0 [backup|export] [-d INSTALL_DIR] [-b OUTPUT_DIR] [-H HOST] [-P PORT] [-u USER] [-p PASSWORD] [-D DATABASE]"
    echo 'export 另支持 -t TABLE、--no-compress；两种模式支持 --dry-run、--retention-days N、--no-cleanup。'
    echo '建议用 MYSQL_PWD(兼容 TIDB_PASSWORD) 提供密码；不输出密码。默认保留本模式 7 天内的文件。'
    echo '环境变量默认值: TIDB_INSTALL_DIR/TIDB_BACKUP_DIR/TIDB_HOST/TIDB_PORT/TIDB_USER/TIDB_DATABASE/TIDB_RETENTION_DAYS/MYSQL_PWD。'
}
case "$MODE" in backup|export) ;; -h|--help) help; exit 0 ;; *) help >&2; exit 1 ;; esac
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --no-cleanup) CLEANUP=0; shift ;;
        --no-compress) [[ "$MODE" == export ]] || { echo 'backup 固定启用压缩' >&2; exit 1; }; COMPRESS=0; shift ;;
        -h|--help) help; exit 0 ;;
        -d|--dir|-b|--backup-dir|-H|--host|-P|--port|-u|--user|-p|--password|-D|--database|-t|--table|--retention-days)
            [[ $# -gt 1 && -n "$2" ]] || { echo "参数缺少值: $1" >&2; exit 1; }
            case "$1" in
                -d|--dir) INSTALL_DIR="$2" ;;
                -b|--backup-dir) BACKUP_DIR="$2" ;;
                -H|--host) HOST="$2" ;;
                -P|--port) PORT="$2" ;;
                -u|--user) DB_USER="$2" ;;
                -p|--password) PASSWORD="$2"; PASSWORD_PROVIDED=1 ;;
                -D|--database) DATABASE="$2" ;;
                -t|--table) [[ "$MODE" == export ]] || { echo 'backup 不接受 --table' >&2; exit 1; }; TABLE="$2" ;;
                --retention-days) RETENTION_DAYS="$2" ;;
            esac
            shift 2 ;;
        *) echo "未知参数: $1" >&2; exit 1 ;;
    esac
done
[[ "$PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$PORT>0 && 10#$PORT<=65535 )) || { echo '无效的端口' >&2; exit 1; }
[[ "$RETENTION_DAYS" =~ ^[0-9]{1,4}$ ]] || { echo '无效的保留天数' >&2; exit 1; }
RETENTION_DAYS=$((10#$RETENTION_DAYS))
[[ -z "$TABLE" || "$DATABASE" != all ]] || { echo '导出表时必须指定数据库' >&2; exit 1; }
safe_name() {
    case "$1" in ''|.|..|-*|*/*|*\\*|*$'\n'*|*$'\r'*) echo '数据库或表名称不能作为安全的输出名称' >&2; return 1 ;; esac
}
safe_name "$DATABASE"
[[ -z "$TABLE" ]] || safe_name "$TABLE"
INSTALL_DIR=$(ops_external_dir "$INSTALL_DIR")
BACKUP_DIR=$(ops_external_dir "$BACKUP_DIR")
prefix="tidb_${MODE}"
if [[ "$DRY_RUN" == 1 ]]; then
    printf '模式: %s\n目标: %s:%s\n数据库: %s\n输出目录: %s\n压缩: %s\n' "$MODE" "$HOST" "$PORT" "$DATABASE" "$BACKUP_DIR" "$COMPRESS"
    [[ -z "$TABLE" ]] || printf '表: %s\n' "$TABLE"
    echo "仅清理本模式文件 ${prefix}_*.sql/.sql.gz，保留 ${RETENTION_DAYS} 天；清理开关: $CLEANUP"
    exit 0
fi
for dep in mysql mysqldump; do command -v "$dep" >/dev/null || { echo "缺少命令: $dep" >&2; exit 1; }; done
if [[ "$COMPRESS" == 1 ]]; then command -v gzip >/dev/null || { echo '缺少 gzip' >&2; exit 1; }; fi
if [[ -z "$PASSWORD_PROVIDED" && -t 0 ]]; then
    read -r -s -p "请输入 TiDB/MySQL 密码(用户 ${DB_USER}，可留空): " PASSWORD || { printf '\n' >&2; exit 1; }
    printf '\n' >&2
fi
mysql_args=(-h "$HOST" -P "$PORT" -u "$DB_USER")
MYSQL_PWD="$PASSWORD" mysql "${mysql_args[@]}" -e 'SELECT 1' >/dev/null
if [[ "$DATABASE" == all ]]; then
    databases=$(MYSQL_PWD="$PASSWORD" mysql "${mysql_args[@]}" -N -B -e 'SHOW DATABASES')
else databases="$DATABASE"; fi
mkdir -p "$BACKUP_DIR"
temp="" staged=""
trap '[[ -z "$temp" ]] || rm -f -- "$temp"; [[ -z "$staged" ]] || rm -f -- "$staged"' EXIT
count=0
while IFS= read -r db; do
    case "$db" in ''|information_schema|performance_schema|mysql|sys) continue ;; esac
    safe_name "$db"
    temp=$(mktemp "$BACKUP_DIR/${prefix}_${db}_$(date +%Y%m%d_%H%M%S).XXXXXX")
    dump_args=(--single-transaction --quick --lock-tables=false --routines --triggers --events -- "$db")
    [[ -z "$TABLE" ]] || dump_args+=("$TABLE")
    MYSQL_PWD="$PASSWORD" mysqldump "${mysql_args[@]}" "${dump_args[@]}" > "$temp"
    if [[ "$COMPRESS" == 1 ]]; then
        staged="$temp.sql.gz"
        gzip -c "$temp" > "$staged"
        rm -- "$temp"
    else staged="$temp.sql"; mv -- "$temp" "$staged"; fi
    echo "已保存: $staged"
    temp=""; staged=""; count=$((count+1))
done <<< "$databases"
# 没有任何备份成功时不执行旧文件清理。
if [[ "$CLEANUP" == 1 && "$count" -gt 0 ]]; then
    if [[ "$MODE" == backup ]]; then
        find "$BACKUP_DIR" -maxdepth 1 -type f -name 'tidb_backup_*.sql.gz' -mtime "+$RETENTION_DAYS" -delete
    else
        find "$BACKUP_DIR" -maxdepth 1 -type f \( -name 'tidb_export_*.sql' -o -name 'tidb_export_*.sql.gz' \) -mtime "+$RETENTION_DAYS" -delete
    fi
fi
echo "完成: $count 个数据库"
