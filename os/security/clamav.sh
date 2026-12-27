#!/usr/bin/env bash
#
# 脚本名称: clamav.sh
# 功能说明: 安装/检查/卸载 ClamAV 杀毒引擎（Linux 用包管理器，macOS 用 brew）
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash clamav.sh                     安装
#   bash clamav.sh --check             仅检查状态
#   bash clamav.sh --uninstall         卸载（需 --yes）
#   bash clamav.sh --scan <路径>       使用已安装的 clamscan 扫描目录
#
# 环境变量:
#   CLAMAV_SCAN_DEFAULT  默认扫描目录（默认 /tmp）

set -euo pipefail

SCRIPT_NAME="clamav.sh"
SCAN_TARGET="${CLAMAV_SCAN_DEFAULT:-/tmp}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

is_macos() { [ "$(uname -s)" = "Darwin" ]; }

current_version() {
    command_exists clamscan || return 1
    clamscan --version 2>/dev/null | awk '{print $2}' | head -1
}

service_state() {
    if command_exists systemctl; then
        systemctl is-active clamav-daemon 2>/dev/null \
            || systemctl is-active clamd 2>/dev/null || true
    else
        echo "n/a"
    fi
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "ClamAV 已安装: $(command -v clamscan)"
        log_info "已安装版本: ${ver}"
        command_exists freshclam && log_info "freshclam: $(command -v freshclam)" || log_warn "未找到 freshclam"
        log_info "病毒库文件: $(find /var/lib/clamav "${HOME}/.cache/clamav" /usr/local/var/lib/clamav 2>/dev/null | head -3 | tr '\n' ' ' || true)"
        log_info "clamd 服务状态: $(service_state)"
    else
        log_info "ClamAV 未安装"
    fi
    return 0
}

do_install() {
    if current_version >/dev/null 2>&1; then
        log_info "ClamAV 已安装（$(current_version)），跳过安装"
    elif is_macos; then
        command_exists brew || error_exit "未找到 brew，请先安装 Homebrew（brew/brew.sh）"
        log_info "使用 brew 安装 clamav"
        brew install clamav || error_exit "brew 安装 clamav 失败"
    elif command_exists apt-get; then
        [ "$(id -u)" -eq 0 ] || error_exit "Linux 安装需要 root 权限，请使用 sudo 运行"
        log_info "使用 apt-get 安装 clamav"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq clamav clamav-daemon \
            || error_exit "apt-get 安装 clamav 失败"
    elif command_exists dnf; then
        [ "$(id -u)" -eq 0 ] || error_exit "Linux 安装需要 root 权限，请使用 sudo 运行"
        log_info "使用 dnf 安装 clamav"
        dnf install -y -q clamav clamav-freshclam clamd || error_exit "dnf 安装 clamav 失败"
    elif command_exists yum; then
        [ "$(id -u)" -eq 0 ] || error_exit "Linux 安装需要 root 权限，请使用 sudo 运行"
        log_info "使用 yum 安装 clamav（需 EPEL 源）"
        yum install -y -q epel-release >/dev/null 2>&1 || true
        yum install -y -q clamav clamav-update || error_exit "yum 安装 clamav 失败"
    else
        error_exit "未找到可用的包管理器"
    fi
    if command_exists freshclam; then
        log_info "更新病毒库（freshclam）..."
        freshclam >/dev/null 2>&1 || log_warn "freshclam 更新失败（可能受网络或权限限制，可稍后手动执行）"
    fi
    if command_exists systemctl && systemctl list-unit-files 2>/dev/null | grep -q '^clamav-daemon'; then
        systemctl enable --now clamav-daemon >/dev/null 2>&1 || log_warn "clamav-daemon 启动失败"
    fi
    current_version >/dev/null 2>&1 || error_exit "clamscan 不可用，安装失败"
    log_info "ClamAV 已就绪: $(current_version)"
}

do_scan() {
    local target="${1:-$SCAN_TARGET}"
    [ -e "$target" ] || error_exit "扫描路径不存在: ${target}"
    current_version >/dev/null 2>&1 || error_exit "ClamAV 未安装，请先执行 bash $(basename "$0")"
    log_info "扫描 ${target} ..."
    clamscan -ri "$target" || log_warn "扫描发现威胁或执行异常（退出码 $?）"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    if is_macos; then
        command_exists brew || error_exit "未找到 brew，无法卸载"
        brew uninstall clamav >/dev/null 2>&1 || true
    elif command_exists apt-get; then
        [ "$(id -u)" -eq 0 ] || error_exit "卸载需要 root 权限，请使用 sudo 运行"
        DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq clamav clamav-daemon >/dev/null 2>&1 || true
    elif command_exists dnf; then
        [ "$(id -u)" -eq 0 ] || error_exit "卸载需要 root 权限，请使用 sudo 运行"
        dnf remove -y -q clamav clamav-freshclam clamd >/dev/null 2>&1 || true
    elif command_exists yum; then
        [ "$(id -u)" -eq 0 ] || error_exit "卸载需要 root 权限，请使用 sudo 运行"
        yum remove -y -q clamav clamav-update >/dev/null 2>&1 || true
    fi
    log_info "已卸载 ClamAV"
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--scan <路径>|--uninstall [--yes]|--help]" \
        "  (无参数)        安装 ClamAV 并更新病毒库" \
        "  --check         只读检查安装与病毒库状态" \
        "  --scan <路径>   扫描指定目录（默认 ${SCAN_TARGET}）" \
        "  --uninstall     卸载（需 --yes）" \
        "  --help          显示帮助"
}

ACTION="install"
SCAN_PATH=""
ASSUME_YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --check) ACTION="check"; shift ;;
        --uninstall) ACTION="uninstall"; shift ;;
        --scan) ACTION="scan"; SCAN_PATH="${2:-}"; shift 2 ;;
        --yes|-y) ASSUME_YES=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) error_exit "未知参数: $1（--help 查看用法）" ;;
    esac
done

case "$ACTION" in
    install) do_install ;;
    check) do_check ;;
    scan) do_scan "$SCAN_PATH" ;;
    uninstall) do_uninstall ;;
esac
