#!/data/data/com.termux/files/usr/bin/bash
# Termux 端：安装官方 RISH 导出文件并检查 Shizuku ADB Shell 权限。
set -euo pipefail

RISH_DIR="$HOME/.local/lib/shizuku"

die() { printf '[shizuku] ERROR: %s\n' "$*" >&2; exit 1; }

setup() {
    local source="${1:-}"
    [ -n "$source" ] && [ -d "$source" ] || die "用法: $0 setup <官方 RISH 文件目录>"
    local name
    for name in rish rish_shizuku.dex; do
        [ -f "$source/$name" ] || die "缺少官方文件: $source/$name"
        if [ -e "$RISH_DIR/$name" ] && ! cmp -s "$source/$name" "$RISH_DIR/$name"; then
            die "已有不同的文件: $RISH_DIR/$name，请核对后手动升级"
        fi
    done
    install -d -m 700 "$RISH_DIR"
    [ -e "$RISH_DIR/rish" ] || install -m 700 "$source/rish" "$RISH_DIR/rish"
    [ -e "$RISH_DIR/rish_shizuku.dex" ] || install -m 400 "$source/rish_shizuku.dex" "$RISH_DIR/rish_shizuku.dex"
    printf '[shizuku] RISH 已就绪: %s\n' "$RISH_DIR"
    printf '[shizuku] 请先在 Shizuku 中启动服务并授权 Termux，随后执行 %s status\n' "$0"
}

status() {
    [ -x "$RISH_DIR/rish" ] && [ -r "$RISH_DIR/rish_shizuku.dex" ] || die "请先执行 $0 setup"
    local uid
    uid=$(RISH_APPLICATION_ID=com.termux RISH_PRESERVE_ENV=0 timeout 30 "$RISH_DIR/rish" -c 'id -u' 2>&1) ||
        die "Shizuku 不在线或尚未授权 Termux"
    uid=$(printf '%s' "$uid" | tr -d '\r\n')
    [ "$uid" = 2000 ] || die "未获得预期 ADB Shell 权限（uid=2000）"
    printf '[shizuku] 已获得 ADB Shell 权限 (uid=2000)\n'
}

case "${1:-status}" in
    setup) shift; setup "$@" ;;
    status) status ;;
    -h|--help) printf '用法: %s {setup <RISH 文件目录>|status}\n' "$0" ;;
    *) die "用法: $0 {setup <RISH 文件目录>|status}" ;;
esac
