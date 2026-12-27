#!/usr/bin/env bash
#
# 脚本名称: aide.sh
# 功能说明: 安装/检查/卸载 AIDE 文件完整性检查工具，并初始化基线数据库
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash aide.sh                 安装并初始化基线
#   bash aide.sh --check         仅检查状态
#   bash aide.sh --update        重新生成基线数据库
#   bash aide.sh --verify        按基线校验文件完整性
#   bash aide.sh --uninstall     卸载（需 --yes）

set -euo pipefail

SCRIPT_NAME="aide.sh"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

require_linux() {
    [ "$(uname -s)" != "Darwin" ] || error_exit "AIDE 仅支持 Linux（当前为 macOS）"
}

current_version() {
    command_exists aide || return 1
    aide --version 2>/dev/null | awk '/Aide/{print $2; exit}'
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "AIDE 已安装: $(command -v aide)"
        log_info "已安装版本: ${ver}"
        if [ -f /var/lib/aide/aide.db.gz ] || [ -f /var/lib/aide/aide.db ]; then
            log_info "基线数据库: 已存在"
        else
            log_warn "基线数据库未初始化（执行 --update 生成）"
        fi
    else
        log_info "AIDE 未安装"
    fi
    return 0
}

do_install() {
    require_linux
    [ "$(id -u)" -eq 0 ] || error_exit "安装 AIDE 需要 root 权限，请使用 sudo 运行"
    if current_version >/dev/null 2>&1; then
        log_info "AIDE 已安装（$(current_version)），跳过安装"
    elif command_exists apt-get; then
        log_info "使用 apt-get 安装 aide"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq aide || error_exit "apt-get 安装 aide 失败"
    elif command_exists dnf; then
        log_info "使用 dnf 安装 aide"
        dnf install -y -q aide || error_exit "dnf 安装 aide 失败"
    elif command_exists yum; then
        log_info "使用 yum 安装 aide（需 EPEL 源）"
        yum install -y -q epel-release >/dev/null 2>&1 || true
        yum install -y -q aide || error_exit "yum 安装 aide 失败"
    else
        error_exit "未找到可用的包管理器"
    fi
    current_version >/dev/null 2>&1 || error_exit "aide 安装后不可用"
    log_info "AIDE 已安装: $(current_version)"
    if [ ! -f /var/lib/aide/aide.db.gz ] && [ ! -f /var/lib/aide/aide.db ]; then
        log_info "初始化基线数据库（依文件数量可能耗时较长）..."
        aide --init || log_warn "aide --init 失败，请检查 /etc/aide 配置"
        if [ -f /var/lib/aide/aide.db.new.gz ]; then
            mv /var/lib/aide/aide.db.new.gz /var/lib/aide/aide.db.gz
            log_info "基线已生成: /var/lib/aide/aide.db.gz"
        elif [ -f /var/lib/aide/aide.db.new ]; then
            mv /var/lib/aide/aide.db.new /var/lib/aide/aide.db
            log_info "基线已生成: /var/lib/aide/aide.db"
        fi
    fi
}

do_update() {
    current_version >/dev/null 2>&1 || error_exit "AIDE 未安装"
    [ "$(id -u)" -eq 0 ] || error_exit "需要 root 权限，请使用 sudo 运行"
    log_info "重新生成基线数据库..."
    aide --init || error_exit "aide --init 失败"
    if [ -f /var/lib/aide/aide.db.new.gz ]; then
        mv -f /var/lib/aide/aide.db.new.gz /var/lib/aide/aide.db.gz
    elif [ -f /var/lib/aide/aide.db.new ]; then
        mv -f /var/lib/aide/aide.db.new /var/lib/aide/aide.db
    else
        error_exit "未找到新生成的数据库文件"
    fi
    log_info "基线数据库已更新"
}

do_verify() {
    current_version >/dev/null 2>&1 || error_exit "AIDE 未安装"
    [ "$(id -u)" -eq 0 ] || error_exit "需要 root 权限，请使用 sudo 运行"
    [ -f /var/lib/aide/aide.db.gz ] || [ -f /var/lib/aide/aide.db ] || error_exit "缺少基线数据库，请先执行 --update"
    log_info "校验文件完整性..."
    aide --check || log_warn "检测到变更或校验返回非零（退出码 $?）"
}

do_uninstall() {
    require_linux
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    [ "$(id -u)" -eq 0 ] || error_exit "卸载需要 root 权限，请使用 sudo 运行"
    if command_exists apt-get; then
        DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq aide >/dev/null 2>&1 || true
    elif command_exists dnf; then
        dnf remove -y -q aide >/dev/null 2>&1 || true
    elif command_exists yum; then
        yum remove -y -q aide >/dev/null 2>&1 || true
    fi
    log_info "已卸载 AIDE（/var/lib/aide 下数据保留，如需清理请手动删除）"
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--update|--verify|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 AIDE 并初始化基线" \
        "  --check       只读检查安装与基线状态" \
        "  --update      重新生成基线数据库" \
        "  --verify      按基线校验文件完整性" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助"
}

ACTION="install"
ASSUME_YES=0
for arg in "$@"; do
    case "$arg" in
        --check) ACTION="check" ;;
        --update) ACTION="update" ;;
        --verify) ACTION="verify" ;;
        --uninstall) ACTION="uninstall" ;;
        --yes|-y) ASSUME_YES=1 ;;
        --help|-h) usage; exit 0 ;;
        *) error_exit "未知参数: $arg（--help 查看用法）" ;;
    esac
done

case "$ACTION" in
    install) do_install ;;
    check) do_check ;;
    update) do_update ;;
    verify) do_verify ;;
    uninstall) do_uninstall ;;
esac
