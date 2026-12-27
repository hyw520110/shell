#!/usr/bin/env bash
#
# 脚本名称: lynis.sh
# 功能说明: 安装/检查/卸载 Lynis 安全审计工具，可选执行本机审计
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash lynis.sh                 安装
#   bash lynis.sh --check         仅检查状态
#   bash lynis.sh --audit         安装后执行一次系统安全审计
#   bash lynis.sh --uninstall     卸载（需 --yes）

set -euo pipefail

SCRIPT_NAME="lynis.sh"
REPORT_DIR="/var/log/lynis"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

is_macos() { [ "$(uname -s)" = "Darwin" ]; }

current_version() {
    command_exists lynis || return 1
    lynis --version 2>/dev/null | awk 'NR==1{print $2}'
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "Lynis 已安装: $(command -v lynis)"
        log_info "已安装版本: ${ver}"
        [ -d "$REPORT_DIR" ] && log_info "报告目录: ${REPORT_DIR}"
    else
        log_info "Lynis 未安装"
    fi
    return 0
}

do_install() {
    if current_version >/dev/null 2>&1; then
        log_info "Lynis 已安装（$(current_version)），跳过安装"
        return 0
    fi
    if is_macos; then
        command_exists brew || error_exit "未找到 brew，请先安装 Homebrew（brew/brew.sh）"
        log_info "使用 brew 安装 lynis"
        brew install lynis || error_exit "brew 安装 lynis 失败"
    elif command_exists apt-get; then
        [ "$(id -u)" -eq 0 ] || error_exit "Linux 安装需要 root 权限，请使用 sudo 运行"
        log_info "使用 apt-get 安装 lynis"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq lynis || error_exit "apt-get 安装 lynis 失败"
    elif command_exists dnf; then
        [ "$(id -u)" -eq 0 ] || error_exit "Linux 安装需要 root 权限，请使用 sudo 运行"
        log_info "使用 dnf 安装 lynis"
        dnf install -y -q lynis || error_exit "dnf 安装 lynis 失败"
    elif command_exists yum; then
        [ "$(id -u)" -eq 0 ] || error_exit "Linux 安装需要 root 权限，请使用 sudo 运行"
        log_info "使用 yum 安装 lynis（需 EPEL 源）"
        yum install -y -q epel-release >/dev/null 2>&1 || true
        yum install -y -q lynis || error_exit "yum 安装 lynis 失败"
    else
        error_exit "未找到可用的包管理器"
    fi
    current_version >/dev/null 2>&1 || error_exit "lynis 安装后不可用"
    log_info "Lynis 已就绪: $(current_version)"
}

do_audit() {
    current_version >/dev/null 2>&1 || do_install
    [ "$(id -u)" -eq 0 ] || error_exit "执行审计需要 root 权限，请使用 sudo 运行"
    log_info "执行系统安全审计（输出实时显示，报告写入 ${REPORT_DIR}）..."
    lynis audit system || log_warn "lynis 审计返回非零状态，请查看日志"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    if is_macos; then
        command_exists brew || error_exit "未找到 brew，无法卸载"
        brew uninstall lynis >/dev/null 2>&1 || true
    elif command_exists apt-get; then
        [ "$(id -u)" -eq 0 ] || error_exit "卸载需要 root 权限，请使用 sudo 运行"
        DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq lynis >/dev/null 2>&1 || true
    elif command_exists dnf; then
        [ "$(id -u)" -eq 0 ] || error_exit "卸载需要 root 权限，请使用 sudo 运行"
        dnf remove -y -q lynis >/dev/null 2>&1 || true
    elif command_exists yum; then
        [ "$(id -u)" -eq 0 ] || error_exit "卸载需要 root 权限，请使用 sudo 运行"
        yum remove -y -q lynis >/dev/null 2>&1 || true
    fi
    log_info "已卸载 Lynis"
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--audit|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 Lynis" \
        "  --check       只读检查安装状态" \
        "  --audit       执行一次系统安全审计" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助"
}

ACTION="install"
ASSUME_YES=0
for arg in "$@"; do
    case "$arg" in
        --check) ACTION="check" ;;
        --audit) ACTION="audit" ;;
        --uninstall) ACTION="uninstall" ;;
        --yes|-y) ASSUME_YES=1 ;;
        --help|-h) usage; exit 0 ;;
        *) error_exit "未知参数: $arg（--help 查看用法）" ;;
    esac
done

case "$ACTION" in
    install) do_install ;;
    check) do_check ;;
    audit) do_audit ;;
    uninstall) do_uninstall ;;
esac
