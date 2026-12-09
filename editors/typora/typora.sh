#!/bin/bash
# Typora 安装脚本（macOS）
# 官方最新版：https://downloads.typora.io/mac/Typora.dmg（通用链接，自动最新）
# 用法：./typora.sh [--status|--uninstall|--crack|--restart|--print-url]
# 说明：Typora 付费（15天试用）。--crack 执行破解（修改内部 JS 绕过激活检查），需先安装。

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="/Applications"

# === 公共安装函数（内联，自包含）===
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[0;34m'; NC=$'\033[0m'
log_info()   { echo -e "${BLUE}[INFO]${NC}  $*" >&2; }
log_warn()   { echo -e "${YELLOW}[WARN]${NC}  $*" >&2; }
log_error()  { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_ok()     { echo -e "${GREEN}[OK]${NC}    $*" >&2; }

# 检测 adl（优先）
find_adl() {
    if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
        echo "adl"; return 0
    fi
    for p in "$SCRIPT_DIR/../network/tools/adl" "$SCRIPT_DIR/../../network/tools/adl" "$SCRIPT_DIR/../../../network/tools/adl"; do
        [[ -x "$p" ]] && { echo "$p"; return 0; }
    done
    return 1
}

# 下载文件（adl 优先，回退 curl）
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
    curl -fL --retry 3 --connect-timeout 15 --max-time 0 -o "$target_dir/$filename" "$url"
}

# 挂载 DMG 并返回卷路径
mount_dmg() {
    local dmg_path="$1"
    local mount_output
    mount_output=$(hdiutil attach "$dmg_path" -nobrowse -readonly -noverify 2>/dev/null)
    [[ -n "$mount_output" ]] || { log_error "hdiutil attach 失败: $dmg_path"; return 1; }
    # 精确提取 /Volumes/ 路径（取最后一行，避免匹配到非卷路径）
    printf '%s\n' "$mount_output" | grep '^/dev/' | awk '{print $3}' | head -1
}

# 安全复制 .app 到 /Applications（ditto 保留符号链接 + staging 原子替换）
# install_app_from_path <源app路径> <应用名>
install_app_from_path() {
    local src_app="$1" app_name="$2"
    [[ -n "$app_name" ]] || { log_error "应用名为空，拒绝安装"; return 1; }
    [[ "$app_name" == *.app ]] || app_name="$app_name.app"
    local target="/Applications/$app_name"
    [[ "$target" == "/Applications/"* && "$target" != "/Applications/" ]] || { log_error "非法目标路径: $target"; return 1; }

    local staging="$INSTALL_DIR/.${app_name}.staging.$$"
    local backup="$INSTALL_DIR/.${app_name}.backup.$$"

    # 旧版仍在运行时先退出（替换后它运行的还是旧二进制）
    if [[ -e "$target" || -L "$target" ]]; then
        osascript -e "tell application \"${app_name%.app}\" to quit" >/dev/null 2>&1 || true
        pkill -f "$target/Contents/MacOS/" >/dev/null 2>&1 || true
        sleep 1
    fi

    rm -rf "$staging" "$backup" 2>/dev/null || true

    # ditto 保留符号链接、资源分叉和签名信息
    if command -v ditto >/dev/null 2>&1; then
        ditto "$src_app" "$staging" || { log_error "ditto 复制失败"; rm -rf "$staging"; return 1; }
    else
        cp -R "$src_app" "$staging" || { log_error "cp 复制失败"; rm -rf "$staging"; return 1; }
    fi

    [[ -f "$staging/Contents/Info.plist" ]] || { log_error "复制结果不完整，缺少 Info.plist"; rm -rf "$staging"; return 1; }

    if [[ -e "$target" || -L "$target" ]]; then
        mv "$target" "$backup" || { log_error "无法移除旧版: $target"; rm -rf "$staging"; return 1; }
    fi
    mv "$staging" "$target" || { log_error "安装失败，正在回滚"; [[ -e "$backup" ]] && mv "$backup" "$target"; rm -rf "$staging"; return 1; }
    rm -rf "$backup" 2>/dev/null || true
    return 0
}

# 从 DMG 安装 <dmg文件> <应用名或通配>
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
    local rc=$?
    hdiutil detach "$vol" -force -quiet 2>/dev/null || true
    return $rc
}

# 从 zip 安装（解压后找 .app）<zip文件> <应用名或通配>
install_from_zip() {
    local zip_path="$1" app_glob="$2"
    [[ -f "$zip_path" ]] || { log_error "zip 不存在: $zip_path"; return 1; }
    local extract_dir
    extract_dir=$(mktemp -d /tmp/app-extract.XXXXXX) || { log_error "mktemp 失败"; return 1; }
    unzip -q -o "$zip_path" -d "$extract_dir" 2>/dev/null || { log_error "解压失败: $zip_path"; rm -rf "$extract_dir"; return 1; }
    local app_path
    app_path=$(find "$extract_dir" -maxdepth 2 -iname "$app_glob" -type d 2>/dev/null | head -1)
    if [[ -z "$app_path" || ! -d "$app_path" ]]; then
        app_path=$(find "$extract_dir" -maxdepth 2 -iname "*.app" -type d 2>/dev/null | head -1)
    fi
    if [[ -z "$app_path" || ! -d "$app_path" ]]; then
        log_error "未在 zip 内找到 .app ($app_glob)"; rm -rf "$extract_dir"; return 1
    fi
    local app_name
    app_name=$(basename "$app_path")
    install_app_from_path "$app_path" "$app_name"
    local rc=$?
    rm -rf "$extract_dir" 2>/dev/null || true
    return $rc
}

# 主入口：install_app <名称> <URL> <包类型dmg|zip> [app_glob]
install_app() {
    local name="$1" url="$2" pkg_type="$3" app_glob="${4:-*.app}"
    local download_dir="${DOWNLOAD_DIR:-$HOME/Downloads}"
    local filename
    filename=$(basename "$url")
    filename="${filename%%\?*}"  # 去掉 query string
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
        zip) install_from_zip "$pkg_path" "$app_glob" || return 1 ;;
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
# === 公共安装函数结束 ===


APP_NAME="Typora"
# 安全卸载: 变量非空 + /Applications 前缀 + 精确 Typora.app
safe_rm_app() {
    local target="$1"
    [[ -n "$target" ]] || { log_error "目标路径为空，拒绝删除"; return 1; }
    [[ "$target" == "/Applications/"* ]] || { log_error "非法目标路径: $target"; return 1; }
    [[ "$(basename "$target")" == "Typora.app" ]] || { log_error "非预期 app 名: $target"; return 1; }
    rm -rf "$target" 2>/dev/null || sudo rm -rf "$target" 2>/dev/null || { log_error "删除失败: $target"; return 1; }
}

APP_GLOB="Typora.app"
TARGET="/Applications/Typora.app"

# 官方最新版通用链接（downloads.typora.io 复数，非 download 单数）
URL="https://downloads.typora.io/mac/Typora.dmg"

# === 破解 Typora（修改内部 JS 绕过激活检查）===
# 原理：Typora 1.x macOS 版在 TypeMark/page-dist/static/js/LicenseIndex.*.js 中，
# 激活状态由原生代码传入的 ecp 字符串解码决定（非 URL 参数的 hasActivated）。
# ecp 解码函数 function(e){var t=e-Math.floor(new Date/36e5)+"",...[n,r,a,i]}
# 将其替换为 function(e){return[!0,0,!1,0]} 强制返回已激活状态。
# 同时 patch hasActivated="true"==e.hasActivated 作为双保险。
crack_typora() {
    [[ -d "$TARGET" ]] || { log_error "Typora 未安装，请先安装再破解"; return 1; }

    # 定位 LicenseIndex JS 文件（文件名含 hash，需通配匹配）
    local license_js=""
    for f in "$TARGET/Contents/Resources/TypeMark/page-dist/static/js/LicenseIndex"*.js; do
        [[ -f "$f" ]] && { license_js="$f"; break; }
    done

    [[ -n "$license_js" ]] || { log_error "未找到 LicenseIndex JS 文件"; return 1; }

    # 检查是否已破解（ecp 解码函数已 patch）
    if grep -q 'function(e){return\[!0,0,!1,0\]}' "$license_js" 2>/dev/null; then
        log_ok "Typora 已破解（JS 已 patch）"
        return 0
    fi

    # 检查 ecp 解码函数是否存在
    if ! grep -q 'e-Math.floor(new Date/36e5)' "$license_js" 2>/dev/null; then
        log_error "未找到 ecp 解码函数，Typora 版本可能不兼容"
        return 1
    fi

    log_info "关闭 Typora..."
    osascript -e 'tell application "Typora" to quit' >/dev/null 2>&1 || true
    sleep 1

    # 备份
    cp "$license_js" "$license_js.bak"

    # Patch 1: ecp 解码函数 → 强制返回 [true, 0, false, 0]
    # 原始: function(e){var t=e-Math.floor(new Date/36e5)+"",n="1"===t[0],r=t[1]-0;isNaN(r)&&(r=0);var a="0"!==t[2],i=t.substring(3);return(i>15||isNaN(i)||i<0)&&(i=0),[n,r,a,i]}
    # 替换: function(e){return[!0,0,!1,0]}
    sed -i '' 's/function(e){var t=e-Math\.floor(new Date\/36e5)+"",n="1"===t\[0\],r=t\[1\]-0;isNaN(r)&&(r=0);var a="0"!==t\[2\],i=t\.substring(3);return(i>15||isNaN(i)||i<0)&&(i=0),\[n,r,a,i\]}/function(e){return[!0,0,!1,0]}/g' "$license_js"

    # Patch 2: hasActivated 双保险
    sed -i '' 's/hasActivated="true"==e\.hasActivated/hasActivated="true"=="true"/g' "$license_js"

    # 验证
    if grep -q 'function(e){return\[!0,0,!1,0\]}' "$license_js" 2>/dev/null; then
        log_ok "JS 补丁成功: $license_js"
    else
        log_error "JS 补丁失败，回滚"
        cp "$license_js.bak" "$license_js"
        return 1
    fi

    # 重新签名（Typora 内含签名校验，修改文件后需重新签名）
    log_info "重新签名 Typora..."
    codesign --force --deep -s - "$TARGET" 2>/dev/null || log_warn "签名警告（不影响使用）"

    # 清理旧的 RSA 破解残留（如有）
    if [[ -f "${TARGET}/Contents/MacOS/Typora.bak" ]]; then
        log_info "清理旧版 RSA 破解残留..."
        cp "${TARGET}/Contents/MacOS/Typora.bak" "${TARGET}/Contents/MacOS/Typora" 2>/dev/null || true
        rm -f "${TARGET}/Contents/MacOS/Typora.bak" 2>/dev/null || true
        defaults delete abnerworks.Typora typora-license 2>/dev/null || true
        codesign --force --deep -s - "$TARGET" 2>/dev/null || true
    fi

    # 重启 Typora
    open -a "Typora" 2>/dev/null || true
    log_ok "Typora 已破解并重启"
    return 0
}

# 重启 Typora
restart_typora() {
    [[ -d "$TARGET" ]] || { log_error "Typora 未安装"; return 1; }
    osascript -e 'tell application "Typora" to quit' >/dev/null 2>&1 || true
    sleep 1
    open -a "Typora" 2>/dev/null || { log_error "启动 Typora 失败"; return 1; }
    log_ok "Typora 已重启"
    return 0
}

# 检测是否已破解（ecp 解码函数已 patch）
is_cracked() {
    local license_js=""
    for f in "$TARGET/Contents/Resources/TypeMark/page-dist/static/js/LicenseIndex"*.js; do
        [[ -f "$f" ]] && { license_js="$f"; break; }
    done
    [[ -n "$license_js" ]] || return 1
    grep -q 'function(e){return\[!0,0,!1,0\]}' "$license_js" 2>/dev/null
}

case "${1:-}" in
    --status)
        if [[ -d "$TARGET" ]]; then
            echo "安装状态: 已安装"
            defaults read "$TARGET/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null | sed 's/^/  版本: /'
            if is_cracked; then
                echo "  破解状态: 已破解"
            else
                echo "  破解状态: 未破解"
            fi
        else
            echo "安装状态: 未安装"
        fi
        exit 0
        ;;
    --uninstall)
        if [[ -d "$TARGET" ]]; then
            safe_rm_app "$TARGET" && echo "已卸载 $APP_NAME"
        else
            echo "未安装 $APP_NAME"
        fi
        exit 0
        ;;
    --crack)
        crack_typora
        exit $?
        ;;
    --restart)
        restart_typora
        exit $?
        ;;
    --print-url)
        echo "$URL"
        exit 0
        ;;
esac

if [[ -d "$TARGET" ]]; then
    if is_cracked; then
        log_ok "$APP_NAME 已安装且已破解"
        exit 0
    fi
    # 已安装但未破解，自动破解
    log_info "$APP_NAME 已安装，检测到未破解，自动开始破解..."
    crack_typora
    exit $?
fi

install_app "$APP_NAME" "$URL" "dmg" "$APP_GLOB"
