#!/bin/bash
# Typora 安装脚本（macOS / Linux）
# macOS 官方最新版：https://downloads.typora.io/mac/Typora.dmg（通用链接，自动最新）
# Linux 官方最新版：https://downloads.typora.io/linux/typora_<ver>_{amd64,arm64}.deb
# 用法：./typora.sh [--status|--uninstall|--crack|--restart|--print-url]
# 说明：Typora 付费（15天试用）。--crack 仅支持 macOS（JS + 二进制 patch）。

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="/Applications"

# ---------------- 平台信息 ----------------
OS_TYPE="$(uname -s 2>/dev/null || echo unknown)"
ARCH_RAW="$(uname -m 2>/dev/null || echo unknown)"
is_linux() { [[ "$OS_TYPE" == "Linux" ]]; }
is_macos() { [[ "$OS_TYPE" == "Darwin" ]]; }

# 公共安装函数（内联，自包含）
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[0;34m'; NC=$'\033[0m'
log_info()   { echo -e "${BLUE}[INFO]${NC}  $*" >&2; }
log_warn()   { echo -e "${YELLOW}[WARN]${NC}  $*" >&2; }
log_error()  { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_ok()     { echo -e "${GREEN}[INFO]${NC}    $*" >&2; }

# 检测 adl（优先）

find_adl() {
    command -v adl 2>/dev/null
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
    printf '%s\n' "$mount_output" | grep '^/dev/' | awk '{print $3}' | head -1
}

# 安全复制 .app 到 /Applications（ditto 保留符号链接 + staging 原子替换）
install_app_from_path() {
    local src_app="$1" app_name="$2"
    [[ -n "$app_name" ]] || { log_error "应用名为空，拒绝安装"; return 1; }
    [[ "$app_name" == *.app ]] || app_name="$app_name.app"
    local target="/Applications/$app_name"
    [[ "$target" == "/Applications/"* && "$target" != "/Applications/" ]] || { log_error "非法目标路径: $target"; return 1; }

    local staging="$INSTALL_DIR/.${app_name}.staging.$$"
    local backup="$INSTALL_DIR/.${app_name}.backup.$$"

    if [[ -e "$target" || -L "$target" ]]; then
        osascript -e "tell application \"${app_name%.app}\" to quit" >/dev/null 2>&1 || true
        pkill -f "$target/Contents/MacOS/" >/dev/null 2>&1 || true
        sleep 1
    fi

    rm -rf "$staging" "$backup" 2>/dev/null || true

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
        zip) install_from_zip "$pkg_path" "$app_glob" || return 1 ;;
        *) log_error "不支持的包类型: $pkg_type"; return 1 ;;
    esac

    if [[ "${KEEP_PACKAGE:-0}" != "1" ]]; then
        rm -f "$pkg_path" 2>/dev/null || true
        log_info "已清理安装包: $filename"
    fi
    log_ok "$name 安装完成"
    return 0
}
# 公共安装函数结束

# ================= Linux 支持（deb 官方包） =================
TYPORA_SITE="https://typora.io/"
TYPORA_DEB_DIR="https://downloads.typora.io/linux"
TYPORA_FALLBACK_VERSION="1.14.9"

linux_deb_arch() {
    case "$ARCH_RAW" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)             echo "" ;;
    esac
}

# 探测官方最新 deb 版本号（页面解析失败时回退内置版本）
linux_latest_version() {
    local arch="$1" html ver=""
    if html=$(curl -fsSL --max-time 20 "$TYPORA_SITE" 2>/dev/null); then
        ver=$(printf '%s' "$html" \
            | grep -oE "typora_[0-9]+(\.[0-9]+)*_${arch}\.deb" \
            | sed -E "s/^typora_//; s/_${arch}\.deb$//" \
            | sort -V | tail -1)
    fi
    [[ -n "$ver" ]] || ver="$TYPORA_FALLBACK_VERSION"
    printf '%s\n' "$ver"
}

linux_deb_url() {
    local arch ver
    arch=$(linux_deb_arch)
    [[ -n "$arch" ]] || return 1
    ver=$(linux_latest_version "$arch")
    printf '%s/typora_%s_%s.deb\n' "$TYPORA_DEB_DIR" "$ver" "$arch"
}

linux_installed_version() {
    local v=""
    if command -v dpkg-query >/dev/null 2>&1; then
        v=$(dpkg-query -W -f='${Version}' typora 2>/dev/null | head -1)
    fi
    if [[ -z "$v" ]] && command -v typora >/dev/null 2>&1; then
        v="$(command -v typora)"
    fi
    printf '%s\n' "$v"
}

# 提权执行（桌面会话下 pkexec 会弹出图形授权框，禁止裸 sudo / 内嵌密码）
linux_privileged() {
    if command -v pkexec >/dev/null 2>&1; then
        pkexec "$@"
    else
        log_error "未找到 pkexec，请在图形桌面会话中运行，或手动执行: $*"
        return 127
    fi
}

install_deb_linux() {
    local deb="$1" dpkg_bin apt_bin env_bin
    dpkg_bin=$(command -v dpkg || echo /usr/bin/dpkg)
    apt_bin=$(command -v apt-get || echo /usr/bin/apt-get)
    env_bin=$(command -v env || echo /usr/bin/env)
    log_info "安装 deb 包: $(basename "$deb")（需要系统授权）"
    if linux_privileged "$env_bin" DEBIAN_FRONTEND=noninteractive "$dpkg_bin" -i "$deb"; then
        return 0
    fi
    log_warn "dpkg 安装未完成，尝试补齐依赖..."
    linux_privileged "$env_bin" DEBIAN_FRONTEND=noninteractive "$apt_bin" -f install -y || true
    linux_privileged "$env_bin" DEBIAN_FRONTEND=noninteractive "$dpkg_bin" -i "$deb" || {
        log_error "deb 安装失败: $deb"
        return 1
    }
    return 0
}

install_typora_linux() {
    local arch url filename download_dir pkg_path
    arch=$(linux_deb_arch)
    if [[ -z "$arch" ]]; then
        log_error "当前架构暂不支持自动安装: $ARCH_RAW（官方仅发布 x86_64 / arm64）"
        return 1
    fi
    if ! url=$(linux_deb_url); then
        log_error "无法确定 Typora Linux 安装包地址"
        return 1
    fi
    download_dir="${DOWNLOAD_DIR:-$HOME/Downloads}"
    mkdir -p "$download_dir"
    filename=$(basename "$url")
    pkg_path="$download_dir/$filename"

    log_info "准备下载 Typora (Linux-$arch): $url"
    if [[ ! -s "$pkg_path" ]]; then
        download_file "$url" "$download_dir" "$filename" || { log_error "下载失败: $url"; return 1; }
    else
        log_info "已存在安装包，跳过下载: $filename"
    fi
    [[ -s "$pkg_path" ]] || { log_error "下载后文件为空: $pkg_path"; return 1; }

    install_deb_linux "$pkg_path" || return 1

    if [[ "${KEEP_PACKAGE:-0}" != "1" ]]; then
        rm -f "$pkg_path" 2>/dev/null || true
        log_info "已清理安装包: $filename"
    fi
    log_ok "Typora 安装完成（Linux-$arch）"
    return 0
}

uninstall_typora_linux() {
    local apt_bin env_bin
    apt_bin=$(command -v apt-get || echo /usr/bin/apt-get)
    env_bin=$(command -v env || echo /usr/bin/env)
    if [[ -n "$(linux_installed_version)" ]]; then
        linux_privileged "$env_bin" DEBIAN_FRONTEND=noninteractive "$apt_bin" remove --purge -y typora || {
            log_error "卸载失败"
            return 1
        }
        log_ok "已卸载 $APP_NAME"
    else
        echo "未安装 $APP_NAME"
    fi
    return 0
}

restart_typora_linux() {
    command -v typora >/dev/null 2>&1 || { log_error "Typora 未安装"; return 1; }
    pkill -x typora 2>/dev/null || true
    sleep 1
    setsid typora >/dev/null 2>&1 &
    log_ok "Typora 已重启"
    return 0
}
# ================= Linux 支持结束 =================


APP_NAME="Typora"
safe_rm_app() {
    local target="$1"
    [[ -n "$target" ]] || { log_error "目标路径为空，拒绝删除"; return 1; }
    [[ "$target" == "/Applications/"* ]] || { log_error "非法目标路径: $target"; return 1; }
    [[ "$(basename "$target")" == "Typora.app" ]] || { log_error "非预期 app 名: $target"; return 1; }
    rm -rf "$target" 2>/dev/null || sudo rm -rf "$target" 2>/dev/null || { log_error "删除失败: $target"; return 1; }
}

APP_GLOB="Typora.app"
TARGET="/Applications/Typora.app"
URL="https://downloads.typora.io/mac/Typora.dmg"

# 破解 Typora（JS patch + 二进制 patch）
# 1. JS patch: LicenseIndex.*.js 中 ecp 解码函数 → 强制返回 [true, 0, false, 0]
#    + hasActivated 双保险
# 2. 二进制 patch: shouldPreventLicensePanelShow → 直接返回 YES（阻止弹窗）
#    x86_64: mov eax, 1; ret  (b8 01 00 00 00 c3)
#    arm64:  mov w0, #1; ret  (20 00 80 52 c0 03 5f d6)
crack_typora() {
    [[ -d "$TARGET" ]] || { log_error "Typora 未安装，请先安装再破解"; return 1; }

    local binary="${TARGET}/Contents/MacOS/Typora"
    local js_ok=false bin_ok=false

    # 1. JS patch
    local license_js=""
    for f in "$TARGET/Contents/Resources/TypeMark/page-dist/static/js/LicenseIndex"*.js; do
        [[ -f "$f" ]] && { license_js="$f"; break; }
    done

    if [[ -n "$license_js" ]] && ! grep -q 'function(e){return\[!0,0,!1,0\]}' "$license_js" 2>/dev/null; then
        if grep -q 'e-Math.floor(new Date/36e5)' "$license_js" 2>/dev/null; then
            log_info "关闭 Typora..."
            osascript -e 'tell application "Typora" to quit' >/dev/null 2>&1 || true
            sleep 1
            cp "$license_js" "$license_js.bak"
            sed -i '' 's/function(e){var t=e-Math\.floor(new Date\/36e5)+"",n="1"===t\[0\],r=t\[1\]-0;isNaN(r)&&(r=0);var a="0"!==t\[2\],i=t\.substring(3);return(i>15||isNaN(i)||i<0)&&(i=0),\[n,r,a,i\]}/function(e){return[!0,0,!1,0]}/g' "$license_js"
            sed -i '' 's/hasActivated="true"==e\.hasActivated/hasActivated="true"=="true"/g' "$license_js"
            if grep -q 'function(e){return\[!0,0,!1,0\]}' "$license_js" 2>/dev/null; then
                log_ok "JS 补丁成功"
                js_ok=true
            else
                log_error "JS 补丁失败，回滚"
                cp "$license_js.bak" "$license_js"
            fi
        else
            log_warn "未找到 ecp 解码函数，跳过 JS patch"
        fi
    elif [[ -n "$license_js" ]]; then
        js_ok=true
    fi

    # 2. 二进制 patch
    if [[ -f "$binary" ]]; then
        local need_patch=false
        local nfat_arch
        nfat_arch=$(od -An -tu4 -j4 -N4 "$binary" | tr -d ' ')
        local i=0
        while [[ $i -lt $nfat_arch ]]; do
            local arch_off=$((8 + i * 20))
            local cputype
            cputype=$(od -An -tu4 -j$((arch_off + 4)) -N4 "$binary" | tr -d ' ')
            local slice_offset
            slice_offset=$(od -An -tu4 -j$((arch_off + 8)) -N4 "$binary" | tr -d ' ')
            if [[ $cputype -eq 16777223 ]]; then  # x86_64
                local cur
                cur=$(od -An -tx1 -j$((slice_offset + 0x87484)) -N4 "$binary" | tr -d ' ')
                [[ "$cur" != "b8010000" ]] && need_patch=true
            elif [[ $cputype -eq 16777228 ]]; then  # arm64
                local cur
                cur=$(od -An -tx1 -j$((slice_offset + 0x70a30)) -N4 "$binary" | tr -d ' ')
                [[ "$cur" != "20008052" ]] && need_patch=true
            fi
            i=$((i + 1))
        done

        if $need_patch; then
            log_info "关闭 Typora..."
            osascript -e 'tell application "Typora" to quit' >/dev/null 2>&1 || true
            sleep 1
            [[ -f "${binary}.orig.bak" ]] || cp "$binary" "${binary}.orig.bak"
            python3 -c "
import struct
with open('$binary', 'rb') as f:
    data = bytearray(f.read())
magic, nfat = struct.unpack('>II', data[0:8])
for i in range(nfat):
    off = 8 + i * 20
    cputype, _, slice_off, _, _ = struct.unpack('>IIIII', data[off:off+20])
    if cputype == 0x01000007:
        p = slice_off + 0x87484
        data[p:p+6] = bytes([0xb8, 0x01, 0x00, 0x00, 0x00, 0xc3])
    elif cputype == 0x0100000C:
        p = slice_off + 0x70a30
        data[p:p+8] = bytes([0x20, 0x00, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6])
with open('$binary', 'wb') as f:
    f.write(data)
"
            log_ok "二进制补丁成功（shouldPreventLicensePanelShow → return YES）"
            bin_ok=true
        fi
    fi

    # 3. 清理旧 RSA 残留
    rm -f ~/Library/Application\ Support/Typora/license.plist 2>/dev/null || true
    defaults delete abnerworks.Typora typora-license 2>/dev/null || true
    rm -f "${TARGET}/Contents/MacOS/Typora.bak" 2>/dev/null || true

    # 4. 重新签名
    log_info "重新签名 Typora..."
    codesign --force --deep -s - "$TARGET" 2>/dev/null || log_warn "签名警告（不影响使用）"

    # 5. 重启
    open -a "Typora" 2>/dev/null || true
    log_ok "Typora 已破解并重启"
    return 0
}

restart_typora() {
    [[ -d "$TARGET" ]] || { log_error "Typora 未安装"; return 1; }
    osascript -e 'tell application "Typora" to quit' >/dev/null 2>&1 || true
    sleep 1
    open -a "Typora" 2>/dev/null || { log_error "启动 Typora 失败"; return 1; }
    log_ok "Typora 已重启"
    return 0
}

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
        if is_linux; then
            status_ver="$(linux_installed_version)"
            if [[ -n "$status_ver" ]]; then
                echo "安装状态: 已安装"
                echo "  版本/路径: $status_ver"
                echo "  平台: Linux-$ARCH_RAW"
            else
                echo "安装状态: 未安装"
                echo "  平台: Linux-$ARCH_RAW"
            fi
            exit 0
        fi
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
        if is_linux; then
            uninstall_typora_linux
            exit $?
        fi
        if [[ -d "$TARGET" ]]; then
            safe_rm_app "$TARGET" && echo "已卸载 $APP_NAME"
        else
            echo "未安装 $APP_NAME"
        fi
        exit 0
        ;;
    --crack)
        if is_linux; then
            log_error "--crack 仅支持 macOS（补丁针对 macOS 版 Typora 的 JS 与 Mach-O 二进制）"
            exit 1
        fi
        crack_typora
        exit $?
        ;;
    --restart)
        if is_linux; then
            restart_typora_linux
            exit $?
        fi
        restart_typora
        exit $?
        ;;
    --print-url)
        if is_linux; then
            linux_deb_url || exit 1
            exit 0
        fi
        echo "$URL"
        exit 0
        ;;
esac

# ---------------- Linux 主流程 ----------------
if is_linux; then
    if [[ -n "$(linux_installed_version)" ]]; then
        log_ok "$APP_NAME 已安装（$(linux_installed_version)）"
        exit 0
    fi
    install_typora_linux
    exit $?
fi

if ! is_macos; then
    log_error "当前系统 $OS_TYPE-$ARCH_RAW 暂不支持 Typora 自动安装（仅支持 macOS / Linux）"
    exit 1
fi

if [[ -d "$TARGET" ]]; then
    if is_cracked; then
        log_ok "$APP_NAME 已安装且已破解"
        exit 0
    fi
    log_info "$APP_NAME 已安装，检测到未破解，自动开始破解..."
    crack_typora
    exit $?
fi

install_app "$APP_NAME" "$URL" "dmg" "$APP_GLOB"
