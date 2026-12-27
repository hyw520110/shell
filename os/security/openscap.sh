#!/usr/bin/env bash
#
# 脚本名称: openscap.sh
# 功能说明: 安装/检查/卸载 OpenSCAP 合规扫描器与安全策略（SCAP Security Guide）
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash openscap.sh                 安装
#   bash openscap.sh --check         仅检查状态
#   bash openscap.sh --scan <策略ID>  按指定策略扫描本机（默认 xccdf_org.ssgproject.content_profile_standard）
#   bash openscap.sh --uninstall     卸载（需 --yes）

set -euo pipefail

SCRIPT_NAME="openscap.sh"
DEFAULT_PROFILE="xccdf_org.ssgproject.content_profile_standard"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

require_linux() {
    [ "$(uname -s)" != "Darwin" ] || error_exit "OpenSCAP 仅支持 Linux（当前为 macOS）"
}

current_version() {
    command_exists oscap || return 1
    oscap --version 2>/dev/null | awk '/Oscap version/{print $3; exit}'
}

find_datastream() {
    local f
    for f in /usr/share/xml/scap/ssg/content/ssg-*-ds.xml \
             /usr/share/openscap/scap/ssg/content/ssg-*-ds.xml; do
        [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
    done
    return 1
}

do_check() {
    local ver ds
    if ver="$(current_version)"; then
        log_info "OpenSCAP 已安装: $(command -v oscap)"
        log_info "已安装版本: ${ver}"
        if ds="$(find_datastream)"; then
            log_info "安全策略数据: ${ds}"
        else
            log_warn "未找到 SSG 策略数据（ssg-*-ds.xml）"
        fi
    else
        log_info "OpenSCAP 未安装"
    fi
    return 0
}

do_install() {
    require_linux
    [ "$(id -u)" -eq 0 ] || error_exit "安装 OpenSCAP 需要 root 权限，请使用 sudo 运行"
    if current_version >/dev/null 2>&1; then
        log_info "OpenSCAP 已安装（$(current_version)），跳过安装"
    elif command_exists apt-get; then
        log_info "使用 apt-get 安装 openscap-scanner 与 scap-security-guide"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openscap-scanner scap-security-guide \
            || error_exit "apt-get 安装 OpenSCAP 失败"
    elif command_exists dnf; then
        log_info "使用 dnf 安装 openscap-scanner 与 scap-security-guide"
        dnf install -y -q openscap-scanner scap-security-guide || error_exit "dnf 安装 OpenSCAP 失败"
    elif command_exists yum; then
        log_info "使用 yum 安装 openscap-scanner 与 scap-security-guide"
        yum install -y -q openscap-scanner scap-security-guide || error_exit "yum 安装 OpenSCAP 失败"
    else
        error_exit "未找到可用的包管理器"
    fi
    current_version >/dev/null 2>&1 || error_exit "oscap 安装后不可用"
    log_info "OpenSCAP 已就绪: $(current_version)"
}

do_scan() {
    local profile="${1:-$DEFAULT_PROFILE}" ds report
    require_linux
    current_version >/dev/null 2>&1 || error_exit "OpenSCAP 未安装，请先执行 bash $(basename "$0")"
    [ "$(id -u)" -eq 0 ] || error_exit "执行合规扫描需要 root 权限，请使用 sudo 运行"
    ds="$(find_datastream)" || error_exit "未找到 SSG 策略数据（ssg-*-ds.xml）"
    report="/var/log/openscap-report-$(date '+%Y%m%d-%H%M%S').html"
    log_info "使用策略 ${profile} 扫描，报告将输出到 ${report}"
    oscap xccdf eval --profile "$profile" --report "$report" "$ds" || true
    log_info "扫描完成，报告: ${report}"
}

do_uninstall() {
    require_linux
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    [ "$(id -u)" -eq 0 ] || error_exit "卸载需要 root 权限，请使用 sudo 运行"
    if command_exists apt-get; then
        DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq openscap-scanner scap-security-guide >/dev/null 2>&1 || true
    elif command_exists dnf; then
        dnf remove -y -q openscap-scanner scap-security-guide >/dev/null 2>&1 || true
    elif command_exists yum; then
        yum remove -y -q openscap-scanner scap-security-guide >/dev/null 2>&1 || true
    fi
    log_info "已卸载 OpenSCAP"
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--scan [策略ID]|--uninstall [--yes]|--help]" \
        "  (无参数)          安装 OpenSCAP 与安全策略" \
        "  --check           只读检查安装与策略数据" \
        "  --scan [策略ID]   执行合规扫描（默认 ${DEFAULT_PROFILE}）" \
        "  --uninstall       卸载（需 --yes）" \
        "  --help            显示帮助"
}

ACTION="install"
PROFILE=""
ASSUME_YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --check) ACTION="check"; shift ;;
        --scan) ACTION="scan"; PROFILE="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
        --uninstall) ACTION="uninstall"; shift ;;
        --yes|-y) ASSUME_YES=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) error_exit "未知参数: $1（--help 查看用法）" ;;
    esac
done

case "$ACTION" in
    install) do_install ;;
    check) do_check ;;
    scan) do_scan "$PROFILE" ;;
    uninstall) do_uninstall ;;
esac
