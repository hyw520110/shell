#!/usr/bin/env bash
#
# 脚本名称: fail2ban.sh
# 功能说明: 安装/检查/卸载 Fail2Ban，生成最小 jail.local（启用 sshd 防护）并启动服务
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash fail2ban.sh                   安装
#   bash fail2ban.sh --check           仅检查状态
#   bash fail2ban.sh --uninstall       卸载（需 --yes）
#
# 环境变量:
#   FAIL2BAN_BANTIME       封禁时长（默认 10m）
#   FAIL2BAN_FINDTIME      统计窗口（默认 10m）
#   FAIL2BAN_MAXRETRY      失败次数阈值（默认 5）

set -euo pipefail

SCRIPT_NAME="fail2ban.sh"
BANTIME="${FAIL2BAN_BANTIME:-10m}"
FINDTIME="${FAIL2BAN_FINDTIME:-10m}"
MAXRETRY="${FAIL2BAN_MAXRETRY:-5}"
JAIL_LOCAL="/etc/fail2ban/jail.local"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

need_root() {
    [ "${EUID:-$(id -u)}" -eq 0 ] || error_exit "此脚本需要 root 权限，请使用 sudo 运行"
}

check_os() {
    if [ "$(uname -s)" = "Darwin" ]; then
        error_exit "Fail2Ban 仅支持 Linux（当前为 macOS）"
    fi
    if ! command_exists apt-get && ! command_exists dnf && ! command_exists yum; then
        error_exit "未找到 apt-get/dnf/yum，无法安装 Fail2Ban"
    fi
}

current_version() {
    command_exists fail2ban-client || return 1
    fail2ban-client --version 2>/dev/null | awk '/version/{print $NF; exit}'
}

service_state() {
    if command_exists systemctl; then
        systemctl is-active fail2ban 2>/dev/null || true
    else
        pgrep -x fail2ban-server >/dev/null 2>&1 && echo "active" || echo "inactive"
    fi
}

do_check() {
    local ver state
    if ver="$(current_version)"; then
        log_info "Fail2Ban 已安装: $(command -v fail2ban-client)"
        log_info "已安装版本: ${ver}"
        state="$(service_state)"
        log_info "服务状态: ${state:-unknown}"
        [ -f "$JAIL_LOCAL" ] && log_info "已存在配置: ${JAIL_LOCAL}" || log_warn "未找到 ${JAIL_LOCAL}（仅使用发行版默认 jail）"
        if command_exists fail2ban-client; then
            if [ "$(id -u)" -eq 0 ]; then
                fail2ban-client -t >/dev/null 2>&1 \
                    && log_info "配置语法检查通过" \
                    || log_warn "配置语法检查失败，请检查 /etc/fail2ban"
            else
                log_warn "非 root，跳过配置语法检查"
            fi
        fi
    else
        log_info "Fail2Ban 未安装"
    fi
    return 0
}

write_jail() {
    if [ -f "$JAIL_LOCAL" ]; then
        log_info "已存在 ${JAIL_LOCAL}，保留现有配置"
        return 0
    fi
    log_info "写入最小配置 ${JAIL_LOCAL}"
    cat > "$JAIL_LOCAL" <<EOF
[DEFAULT]
bantime = ${BANTIME}
findtime = ${FINDTIME}
maxretry = ${MAXRETRY}
backend = auto

[sshd]
enabled = true
EOF
    chmod 644 "$JAIL_LOCAL"
}

do_install() {
    check_os
    need_root
    if current_version >/dev/null 2>&1; then
        log_info "Fail2Ban 已安装（$(current_version)），跳过安装"
    elif command_exists apt-get; then
        log_info "使用 apt-get 安装 fail2ban"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq fail2ban || error_exit "apt-get 安装 fail2ban 失败"
    elif command_exists dnf; then
        log_info "使用 dnf 安装 fail2ban"
        dnf install -y -q fail2ban || error_exit "dnf 安装 fail2ban 失败"
    else
        log_info "使用 yum 安装 fail2ban（需 EPEL 源）"
        yum install -y -q epel-release >/dev/null 2>&1 || true
        yum install -y -q fail2ban || error_exit "yum 安装 fail2ban 失败"
    fi
    current_version >/dev/null 2>&1 || error_exit "fail2ban-client 不可用，安装失败"
    write_jail
    if command_exists systemctl; then
        systemctl enable --now fail2ban >/dev/null 2>&1 || error_exit "启动 fail2ban 服务失败"
    elif command_exists service; then
        service fail2ban start >/dev/null 2>&1 || error_exit "启动 fail2ban 服务失败"
    fi
    if [ "$(service_state)" = "active" ]; then
        log_info "Fail2Ban 已就绪: $(current_version)"
    else
        error_exit "Fail2Ban 服务未处于 active 状态"
    fi
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    need_root
    if command_exists systemctl; then
        systemctl disable --now fail2ban >/dev/null 2>&1 || true
    fi
    if command_exists apt-get; then
        DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq fail2ban >/dev/null 2>&1 || true
    elif command_exists dnf; then
        dnf remove -y -q fail2ban >/dev/null 2>&1 || true
    elif command_exists yum; then
        yum remove -y -q fail2ban >/dev/null 2>&1 || true
    fi
    [ -f "$JAIL_LOCAL" ] && log_warn "配置保留：${JAIL_LOCAL}（如需清理请手动删除）"
    log_info "已卸载 Fail2Ban"
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      安装并启动 Fail2Ban（启用 sshd jail）" \
        "  --check       只读检查安装与运行状态" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助" \
        "环境变量: FAIL2BAN_BANTIME=${BANTIME} FAIL2BAN_FINDTIME=${FINDTIME} FAIL2BAN_MAXRETRY=${MAXRETRY}"
}

ACTION="install"
ASSUME_YES=0
for arg in "$@"; do
    case "$arg" in
        --check) ACTION="check" ;;
        --uninstall) ACTION="uninstall" ;;
        --yes|-y) ASSUME_YES=1 ;;
        --help|-h) usage; exit 0 ;;
        *) error_exit "未知参数: $arg（--help 查看用法）" ;;
    esac
done

case "$ACTION" in
    install) do_install ;;
    check) do_check ;;
    uninstall) do_uninstall ;;
esac
