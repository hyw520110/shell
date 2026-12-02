#!/usr/bin/env bash

# Install, update, inspect, or uninstall the official QoderWork macOS app.
# Official download URLs are published by Qoder's download page.

set -euo pipefail

APP_NAME="QoderWork.app"
SYSTEM_APP_DIR="/Applications"
USER_APP_DIR="${HOME}/Applications"
APP_DIR="${QODERWORK_APP_DIR:-}"
DMG_URL=""
TMP_DIR=""
MOUNT_DIR=""
MOUNTED=0

log() { printf '[qoderwork] %s\n' "$*"; }
warn() { printf '[qoderwork] warning: %s\n' "$*" >&2; }
die() { printf '[qoderwork] error: %s\n' "$*" >&2; exit 1; }

command_exists() { command -v "$1" >/dev/null 2>&1; }

resolve_app_dir() {
    if [[ -n "$APP_DIR" ]]; then
        printf '%s\n' "$APP_DIR"
    elif [[ -w "$SYSTEM_APP_DIR" ]]; then
        printf '%s\n' "$SYSTEM_APP_DIR"
    else
        printf '%s\n' "$USER_APP_DIR"
    fi
}

app_path() {
    local dir
    dir=$(resolve_app_dir)
    if [[ -d "$dir/$APP_NAME" ]]; then
        printf '%s\n' "$dir/$APP_NAME"
    elif [[ -d "$dir/Qoder.app" ]]; then
        printf '%s\n' "$dir/Qoder.app"
    elif [[ -d "$SYSTEM_APP_DIR/$APP_NAME" ]]; then
        printf '%s\n' "$SYSTEM_APP_DIR/$APP_NAME"
    elif [[ -d "$SYSTEM_APP_DIR/Qoder.app" ]]; then
        printf '%s\n' "$SYSTEM_APP_DIR/Qoder.app"
    elif [[ -d "$USER_APP_DIR/$APP_NAME" ]]; then
        printf '%s\n' "$USER_APP_DIR/$APP_NAME"
    elif [[ -d "$USER_APP_DIR/Qoder.app" ]]; then
        printf '%s\n' "$USER_APP_DIR/Qoder.app"
    fi
}

cleanup() {
    if [[ "$MOUNTED" -eq 1 && -n "$MOUNT_DIR" ]]; then
        hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || true
    fi
    [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

select_download() {
    [[ "$(uname -s)" == "Darwin" ]] || die "QoderWork 当前安装脚本仅支持 macOS"
    case "$(uname -m)" in
        arm64) DMG_URL="https://download.qoder.com/qoder-work/releases/latest/QoderWork-arm64.dmg" ;;
        x86_64) DMG_URL="https://download.qoder.com/qoder-work/releases/latest/QoderWork-x64.dmg" ;;
        *) die "不支持的 macOS CPU 架构: $(uname -m)" ;;
    esac
}

status() {
    local app
    app=$(app_path || true)
    if [[ -z "$app" ]]; then
        printf 'QoderWork: 未安装\n'
        return 1
    fi
    printf 'QoderWork: %s\n' "$app"
    if command_exists defaults; then
        defaults read "$app/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null \
            | sed 's/^/version: /' || true
    fi
}

install() {
    local target_dir mounted_app current_app
    select_download
    command_exists curl || die "未找到 curl"
    command_exists hdiutil || die "未找到 hdiutil"
    command_exists ditto || die "未找到 ditto"

    current_app=$(app_path || true)
    if [[ -n "$current_app" && "${QODERWORK_FORCE_UPDATE:-0}" != "1" ]]; then
        log "已安装: $current_app（设置 QODERWORK_FORCE_UPDATE=1 可更新）"
        status || true
        return 0
    fi

    target_dir=$(resolve_app_dir)
    mkdir -p "$target_dir"
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/qoderwork.XXXXXX")
    MOUNT_DIR="$TMP_DIR/mnt"
    mkdir -p "$MOUNT_DIR"
    log "下载官方 QoderWork DMG（$(uname -m)）"
    local dmg_path="$TMP_DIR/QoderWork.dmg"
    if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
        # adl (Aria2) 多线程并行下载 + 断点续传 + 失败自动重试
        log "使用 adl 多线程并行下载 (断点续传)"
        adl "$DMG_URL" "$TMP_DIR" "QoderWork.dmg"
    else
        log_warn "未找到 adl，回退 curl 下载 (无超时)"
        curl -fL --retry 3 --connect-timeout 15 --max-time 0 \
            -o "$dmg_path" "$DMG_URL"
    fi

    log "挂载 DMG 并安装到 $target_dir"
    hdiutil attach "$TMP_DIR/QoderWork.dmg" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null
    MOUNTED=1
    mounted_app=$(find "$MOUNT_DIR" -maxdepth 2 -type d \( -name "$APP_NAME" -o -name 'Qoder.app' \) -print -quit)
    [[ -n "$mounted_app" && -d "$mounted_app" ]] || die "DMG 中未找到 QoderWork.app 或 Qoder.app"

    if [[ -d "$target_dir/$APP_NAME" ]]; then
        rm -rf -- "$target_dir/$APP_NAME"
    fi
    if [[ -d "$target_dir/Qoder.app" ]]; then
        rm -rf -- "$target_dir/Qoder.app"
    fi
    ditto "$mounted_app" "$target_dir/$(basename "$mounted_app")"
    log "安装完成: $target_dir/$(basename "$mounted_app")"
    status || true
}

uninstall() {
    local app
    app=$(app_path || true)
    if [[ -z "$app" ]]; then
        log "未找到 QoderWork 应用"
        return 0
    fi
    case "$app" in
        "$SYSTEM_APP_DIR/$APP_NAME"|"$SYSTEM_APP_DIR/Qoder.app"|"$USER_APP_DIR/$APP_NAME"|"$USER_APP_DIR/Qoder.app") ;;
        *) die "拒绝删除非预期路径: $app" ;;
    esac
    rm -rf -- "$app"
    log "已卸载: $app"
}

case "${1:-install}" in
    install|update) install ;;
    status) status ;;
    uninstall) uninstall ;;
    -h|--help)
        printf '%s\n' '用法: qoderwork.sh [install|update|status|uninstall]'
        printf '%s\n' '环境变量: QODERWORK_APP_DIR=/path QODERWORK_FORCE_UPDATE=1'
        ;;
    *) die "未知操作: $1" ;;
esac
