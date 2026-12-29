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
#   macOS 10.15+（App Store 版客户端要求）
#   mas CLI（App Store 命令行工具；缺失时自动经 brew install mas，需已有 Homebrew）
#   App Store 已登录 Apple ID（首次使用 mas 时可能需要交互登录）
#
# 安装模式: package（Mac App Store，应用 ID 1122081212）
#
# 环境变量:
#   MAS_APP_ID   App Store 应用 ID（默认 1122081212，一般无需修改）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ "${MAS_APP_ID:-1122081212}" == 1122081212 ]] || { echo "不允许覆盖应用 ID" >&2; exit 2; }
MAS_APP_ID=1122081212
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
  - 通过 mas CLI 安装 Mac App Store 版客户端（应用 ID: ${MAS_APP_ID}）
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
    for path in "/Applications/Microsoft Remote Desktop.app" "/Applications/Windows App.app"; do
        if [[ -d "$path" && ! -L "$path" ]]; then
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
    log_info "检查 Microsoft Remote Desktop（${APP_PATH}）..."
    if app_installed; then
        log_info "已安装 Microsoft Remote Desktop，版本: $(app_version)"
        registered && log_info "mas 登记: 已安装（ID ${MAS_APP_ID}）" || log_warn "mas 未登记该应用（可能经 App Store 手动安装），不影响使用"
    else
        log_warn "未安装 Microsoft Remote Desktop。安装: bash $(basename "$0") install"
    fi
    return 0
}

do_install() {
    check_os
    if app_installed; then
        log_info "Microsoft Remote Desktop 已安装（版本: $(app_version)），无需重复安装"
        do_check
        return 0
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
    log_info "使用: 打开 Microsoft Remote Desktop → 新建连接，地址填对端 Tailscale IP（如 100.101.119.69）或内网 IP，用户 Administrator"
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
    check|status) do_check ;;
esac
