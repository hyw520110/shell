#!/usr/bin/env bash
#
# 脚本名称: rdp.sh
# 功能说明: macOS 安装/卸载/检查 Microsoft Remote Desktop（App Store 版 RDP 客户端，经 mas CLI 安装）
# 作者: hyw520110
# 日期: 2026-12-29
# 版本: 1.0.0
#
# 用法:
#   bash rdp.sh install             安装（已安装则直接返回）
#   bash rdp.sh uninstall           卸载（交互确认）
#   bash rdp.sh uninstall --yes     跳过确认直接卸载
#   bash rdp.sh check               只读状态检查（= status）
#   bash rdp.sh --help / -h         帮助
#
# 依赖:
#   macOS 12 使用微软签名的 11.2.0；macOS 15+ 使用商店版
#   mas CLI（App Store 命令行工具；缺失时自动经 brew install mas，需已有 Homebrew）
#   App Store 已登录 Apple ID（首次使用 mas 时可能需要交互登录）
#
# 安装模式: package（Mac App Store，应用 ID 1295203466）
#
# 环境变量:
#   MAS_APP_ID   App Store 应用 ID（默认 1295203466，一般无需修改）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ "${MAS_APP_ID:-1295203466}" == 1295203466 ]] || { echo "不允许覆盖应用 ID" >&2; exit 2; }
MAS_APP_ID=1295203466
APP_NAME="Microsoft Remote Desktop"
APP_PATH="/Applications/${APP_NAME}.app"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [[ "${DEBUG:-0}" == "1" ]] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" || true; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

usage() {
    cat <<EOF
rdp.sh - macOS 安装/卸载/检查 Microsoft Remote Desktop（App Store 版，经 mas 安装）

用法:
  bash $(basename "$0") install             安装（已安装则直接返回）
  bash $(basename "$0") uninstall [--yes]   卸载（--yes 跳过确认）
  bash $(basename "$0") check              只读状态检查（status 同义）
  bash $(basename "$0") --help | -h         显示本帮助

说明:
  - macOS 12 优先 adl，失败使用 curl；macOS 15+ 通过 mas CLI 安装 Mac App Store 版客户端（应用 ID: ${MAS_APP_ID}）
  - 连接 Windows 远程桌面时，目标地址填对端 Tailscale IP 或内网 IP（如 100.101.119.69 / 192.168.1.40）
  - 非交互环境（CI/被其他脚本调用）不等待键盘输入；App Store 未登录 Apple ID 时会给出手动指引
EOF
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

check_os() {
    if [[ "$(uname -s)" != "Darwin" ]]; then
        error_exit "此脚本仅适用于 macOS（Microsoft Remote Desktop 为 Mac App Store 应用）"
    fi
}

app_installed() {
    local path
    for path in "/Applications/Microsoft Remote Desktop.app" "/Applications/Windows App.app" "$HOME/Applications/Windows App.app"; do
        if [[ -d "$path" && ! -L "$path" ]]; then
            [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$path/Contents/Info.plist" 2>/dev/null || true)" == com.microsoft.rdc.macos ]] || continue
            APP_NAME="$(basename "$path" .app)"
            APP_PATH="$path"
            return 0
        fi
    done
    return 1
}
registered() {
    command_exists mas && mas list | awk -v id="$MAS_APP_ID" '$1==id {seen=1} END {exit !seen}'
}

app_version() {
    defaults read "${APP_PATH}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || printf '未知'
}

mas_ensure() {
    if command_exists mas; then
        log_info "mas 已安装: $(mas --version 2>/dev/null | head -1 || echo '版本未知')"
        return 0
    fi
    if command_exists brew; then
        log_warn "未检测到 mas，将通过 Homebrew 安装（可能需要数分钟）..."
        if ! brew install mas; then
            log_error "brew install mas 失败，请查看上方错误或在 App Store 按 ID ${MAS_APP_ID} 手动安装。"
            exit 1
        fi
        export PATH="$(brew --prefix)/bin:${PATH}"
        command_exists mas || error_exit "mas 安装后不在 PATH 中，请重试"
        log_info "mas 安装成功"
        return 0
    fi
    error_exit "缺少 mas CLI 且未检测到 Homebrew。请先安装 Homebrew（https://brew.sh）后重试，或手动执行: brew install mas && mas install ${MAS_APP_ID}"
}

do_check() {
    log_info "检查 Windows App / Microsoft Remote Desktop..."
    if app_installed; then
        log_info "已安装 ${APP_NAME}，版本: $(app_version)"
        if [[ "$APP_PATH" == "$HOME/Applications/Windows App.app" ]]; then
            log_info "当前用户安装：$APP_PATH"
            codesign --verify --deep --strict "$APP_PATH" || return 1
            return 0
        fi
        registered && log_info "mas 登记: 已安装（ID ${MAS_APP_ID}）" || log_warn "mas 未登记该应用（可能经 App Store 手动安装），不影响使用"
    else
        log_warn "未检测到 Windows App 或 Microsoft Remote Desktop。当前 macOS $(sw_vers -productVersion)，商店版安装基线为 macOS 15。"
        return 1
    fi
    return 0
}

install_monterey() (
    set -euo pipefail
    local filename=Windows_App_11.2.0_installer.pkg
    local url="https://officecdn.microsoft.com/pr/C1297A47-86C4-4C1F-97FA-950631F94777/MacAutoupdate/$filename"
    local sha=e2a3eafaffc9d6bc5ddc3a79ddde71f819ba21e9e9b8b6269ec05af4ffd80bb9
    local tmp pkg sig app dst="$HOME/Applications/Windows App.app"
    log_warn "Monterey 使用历史版 Windows App 11.2.0，仅安装当前用户的客户端，不安装自动更新组件。"
    [[ ! -e "$dst" && ! -L "$dst" ]] || error_exit "目标已存在，拒绝覆盖"
    tmp="$(mktemp -d /private/tmp/rdp-ms.XXXXXXXX)" || error_exit "无法创建临时目录"
    trap 'rm -rf "${tmp:?}"' EXIT
    pkg="$tmp/$filename"
    if [[ -n "${RDP_LOCAL_PKG:-}" ]]; then
        cp "$RDP_LOCAL_PKG" "$pkg"
    elif command_exists adl && adl --help >/dev/null 2>&1 && adl "$url" "$tmp" "$filename" && [[ -s "$pkg" ]]; then
        log_info "adl 下载完成"
    else
        log_warn "adl 不可用或下载失败，改用 curl"
        curl --proto '=https' -fsSL --retry 2 --connect-timeout 20 --max-time 900 -o "$pkg" "$url"
    fi
    [[ "$(shasum -a 256 "$pkg" | awk '{print $1}')" == "$sha" ]] || error_exit "安装包 SHA-256 不匹配"
    sig="$(LC_ALL=C pkgutil --check-signature "$pkg")" || error_exit "安装包签名无效"
    [[ "$sig" == *"Developer ID Installer: Microsoft Corporation (UBF8T346G9)"* ]] || error_exit "非微软安装包"
    pkgutil --expand-full "$pkg" "$tmp/expanded"
    app="$tmp/expanded/com.microsoft.rdc.macos.pkg/Payload/Windows App.app"
    [[ -d "$app" && ! -L "$app" ]] || error_exit "安装包结构异常"
    codesign --verify --deep --strict -R='anchor apple generic and identifier "com.microsoft.rdc.macos" and certificate leaf[subject.OU] = "UBF8T346G9"' "$app"
    spctl --assess --type execute "$app"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" == 11.2.0 ]] || error_exit "版本不匹配"
    mkdir -p "$HOME/Applications"
    mv -n "$app" "$dst"
    [[ ! -d "$app" ]] || error_exit "目标已存在，未覆盖"
    codesign --verify --deep --strict "$dst"
    log_info "安装成功：$dst"
)

do_install() {
    check_os
    if app_installed; then
        log_info "${APP_NAME} 已安装（版本: $(app_version)），无需重复安装"
        do_check
        return 0
    fi

    local version major
    version="$(sw_vers -productVersion)"
    major="${version%%.*}"
    if [[ "$major" == 12 ]]; then
        install_monterey
        do_check
        return 0
    fi
    if [[ ! "$major" =~ ^[0-9]+$ || "$major" -lt 15 ]]; then
        error_exit "当前 macOS ${version}，Windows App 商店版要求 macOS 15+。请在 App Store 已购项目尝试下载兼容版本，跳过 mas 构建。"
    fi
    mas_ensure

    if [[ ! -t 0 ]]; then
        log_warn "非交互环境：若 App Store 未登录 Apple ID，mas 可能失败；届时请在终端手动执行: mas install ${MAS_APP_ID}"
    fi

    log_info "开始安装 Microsoft Remote Desktop（App Store ID ${MAS_APP_ID}）..."
    if ! mas install "${MAS_APP_ID}"; then
        log_error "mas install 失败。常见原因：App Store 未登录 Apple ID / 网络受限。"
        echo ""
        echo "手动步骤:"
        echo "  1) 打开 App Store，确认已登录 Apple ID"
        echo "  2) 执行: mas install ${MAS_APP_ID}"
        echo "  3) 或直接搜索安装: Microsoft Remote Desktop"
        exit 1
    fi

    log_info "健康检查: 验证应用安装结果..."
    if ! app_installed; then
        error_exit "安装命令成功但 ${APP_PATH} 不存在，请检查磁盘空间与 App Store 下载状态"
    fi
    log_info "安装成功: ${APP_NAME} $(app_version)"
    log_info "使用: 打开 ${APP_NAME} → 新建连接，地址填对端 Tailscale IP（如 100.101.119.69）或内网 IP，用户 Administrator"
}

do_uninstall() {
    local yes="$1"
    check_os
    if ! app_installed; then
        log_info "Microsoft Remote Desktop 未安装，无需卸载"
        return 0
    fi
    if [[ "$yes" != "true" ]]; then
        printf '确认卸载 Microsoft Remote Desktop？[y/N] '
        local answer
        if [[ -t 0 ]]; then
            read -r answer
            [[ "$answer" == "y" || "$answer" == "Y" ]] || { log_warn "已取消卸载"; return 0; }
        else
            log_warn "非交互且未指定 --yes，取消卸载"
            return 0
        fi
    fi
    if [[ "$APP_PATH" == "$HOME/Applications/Windows App.app" ]]; then
        error_exit "用户版请退出应用后在 Finder 将 $APP_PATH 移到废纸篓"
    fi
    registered || error_exit "无法确认 App Store 安装记录，请手动卸载"
    mas uninstall "$MAS_APP_ID" || error_exit "卸载失败，未直接删除应用"
    if app_installed; then error_exit "仍检测到应用，请手动检查"; fi
    log_info "卸载完成"
}

# ---- 参数解析 ----
action=""
USE_YES="false"
for arg in "$@"; do
    case "$arg" in
        --check|install|uninstall|check|status)
            [[ -z "$action" ]] || { log_error "只能指定一个操作"; exit 2; }
            action="${arg#--}" ;;
        --yes|-y) USE_YES="true" ;;
        --help|-h) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done

case "${action:-install}" in
    install)   do_install ;;
    uninstall) do_uninstall "$USE_YES" ;;
    check|status) do_check || exit 1 ;;
esac
