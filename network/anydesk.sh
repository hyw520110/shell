#!/bin/bash
# AnyDesk 安装脚本（macOS）
# 官方：https://download.anydesk.com/anydesk.dmg（x64；arm64 用官网下载页选择）
# 用法：./anydesk.sh [--install|--update|--uninstall|--status]

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# === 日志 ===
log_info()   { echo "[INFO]  $*" >&2; }
log_warn()   { echo "[WARN]  $*" >&2; }
log_error()  { echo "[ERROR]  $*" >&2; }
log_ok()     { echo "[OK]    $*" >&2; }

# === adl 检测 ===
find_adl() {
    if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
        echo "adl"; return 0
    fi
    for p in "$SCRIPT_DIR/../network/tools/adl" "$SCRIPT_DIR/../../network/tools/adl" "$SCRIPT_DIR/../../../network/tools/adl"; do
        if [[ -x "$p" ]]; then echo "$p"; return 0; fi
    done
    return 1
}

# === 下载（adl 优先，回退 curl）===
download_file() {
    local url="$1" target_dir="$2" filename="$3"
    mkdir -p "$target_dir"
    local adl_cmd
    if adl_cmd=$(find_adl); then
        log_info "使用 adl 下载: $filename"
        if "$adl_cmd" "$url" "$target_dir" "$filename"; then
            return 0
        fi
        log_warn "adl 下载失败，回退 curl"
    fi
    curl -fL --retry 3 --connect-timeout 15 --max-time 1200 -o "$target_dir/$filename" "$url"
}

# === 挂载 DMG ===
mount_dmg() {
    local dmg_path="$1"
    local mount_output
    mount_output=$(hdiutil attach "$dmg_path" -nobrowse -readonly -noverify 2>/dev/null)
    [[ -n "$mount_output" ]] || { log_error "hdiutil attach 失败: $dmg_path"; return 1; }
    printf '%s\n' "$mount_output" | grep -o "/Volumes/.*" | tail -1
}

# === 安全复制 .app 到 /Applications ===
install_app_from_path() {
    local src_app="$1" app_name="$2"
    [[ -n "$app_name" ]] || { log_error "应用名为空，拒绝安装"; return 1; }
    [[ "$app_name" == *.app ]] || app_name="$app_name.app"
    local target="/Applications/$app_name"
    [[ "$target" == "/Applications/"* ]] && [[ "$target" != "/Applications/" ]] || { log_error "非法目标路径: $target"; return 1; }
    if [[ -d "$target" ]]; then
        log_info "替换旧版本: $target"
        rm -rf "$target" 2>/dev/null || sudo rm -rf "$target" 2>/dev/null || true
    fi
    cp -R "$src_app" /Applications/ 2>/dev/null || sudo cp -R "$src_app" /Applications/
    [[ -d "$target" ]] || { log_error "复制失败: $target 不存在"; return 1; }
    return 0
}

# === 从 DMG 安装 ===
install_from_dmg() {
    local dmg_path="$1" app_glob="$2"
    [[ -f "$dmg_path" ]] || { log_error "DMG 不存在: $dmg_path"; return 1; }
    local vol
    vol=$(mount_dmg "$dmg_path")
    [[ -n "$vol" && -d "$vol" ]] || { log_error "挂载失败: $dmg_path"; return 1; }
    local app_path
    app_path=$(find "$vol" -maxdepth 1 -iname "$app_glob" -type d 2>/dev/null | head -1)
    if [[ -z "$app_path" || ! -d "$app_path" ]]; then
        app_path=$(find "$vol" -maxdepth 1 -iname "*.app" -type d 2>/dev/null | head -1)
    fi
    if [[ -z "$app_path" || ! -d "$app_path" ]]; then
        hdiutil detach "$vol" -force -quiet 2>/dev/null || true
        log_error "未在 DMG 内找到 .app ($app_glob)"; return 1
    fi
    local app_name
    app_name=$(basename "$app_path")
    install_app_from_path "$app_path" "$app_name"
    hdiutil detach "$vol" -force -quiet 2>/dev/null || true
}

# === 主安装入口 ===
install_app() {
    local name="$1" url="$2" pkg_type="$3" app_glob="${4:-*.app}"
    local download_dir="${DOWNLOAD_DIR:-$HOME/Downloads}"
    local filename
    filename=$(basename "$url")
    filename="${filename%%\?*}"
    local pkg_path="$download_dir/$filename"

    log_info "准备下载 $name: $url"
    if [[ ! -s "$pkg_path" ]]; then
        download_file "$url" "$download_dir" "$filename" || { log_error "下载失败: $name"; return 1; }
    else
        log_info "已存在安装包，跳过下载: $filename"
    fi

    [[ -s "$pkg_path" ]] || { log_error "下载后文件为空: $name"; return 1; }

    case "$pkg_type" in
        dmg) install_from_dmg "$pkg_path" "$app_glob" || return 1 ;;
        *) log_error "不支持的包类型: $pkg_type"; return 1 ;;
    esac

    # 安装成功后清理安装包
    if [[ "${KEEP_PACKAGE:-0}" != "1" ]]; then
        rm -f "$pkg_path" 2>/dev/null || true
        log_info "已清理安装包: $filename"
    fi
    log_ok "$name 安装完成"
    return 0
}

# === AnyDesk 配置 ===
APP_NAME="AnyDesk"
APP_GLOB="AnyDesk.app"
TARGET="/Applications/AnyDesk.app"
URL="https://download.anydesk.com/anydesk.dmg"

# === 安全卸载 ===
safe_rm_app() {
    local target="$1"
    [[ -n "$target" ]] || { log_error "目标路径为空，拒绝删除"; return 1; }
    [[ "$target" == "/Applications/"* ]] || { log_error "非法目标路径: $target"; return 1; }
    [[ "$(basename "$target")" == "AnyDesk.app" ]] || { log_error "非预期 app 名: $target"; return 1; }
    rm -rf "$target" 2>/dev/null || sudo rm -rf "$target" 2>/dev/null || { log_error "删除失败: $target"; return 1; }
}

# === 命令分发 ===
case "${1:-}" in
    --status)
        if [[ -d "$TARGET" ]]; then
            echo "安装状态: 已安装"
            defaults read "$TARGET/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null | sed 's/^/  版本: /'
        else
            echo "安装状态: 未安装"
        fi
        exit 0
        ;;
    --uninstall)
        if [[ -d "$TARGET" ]]; then
            safe_rm_app "$TARGET" && log_ok "已卸载 $APP_NAME"
        else
            echo "未安装 $APP_NAME"
        fi
        exit 0
        ;;
    --update)
        if [[ -d "$TARGET" ]]; then
            log_info "更新 $APP_NAME: 先卸载旧版"
            safe_rm_app "$TARGET" || { log_error "卸载旧版失败"; exit 1; }
        else
            log_info "$APP_NAME 未安装，执行全新安装"
        fi
        install_app "$APP_NAME" "$URL" "dmg" "$APP_GLOB"
        exit $?
        ;;
    --print-url)
        echo "$URL"
        exit 0
        ;;
esac

# 默认：安装（已安装则跳过）
if [[ -d "$TARGET" ]]; then
    echo "$APP_NAME 已安装，跳过（使用 --update 更新）"
    exit 0
fi

if [[ "$(uname -m)" == "arm64" ]]; then
    log_warn "当前为 arm64，AnyDesk 官方 x64 直链可用（Rosetta），或从 https://anydesk.com/en/downloads/mac-os 下载 arm64"
fi

install_app "$APP_NAME" "$URL" "dmg" "$APP_GLOB"
