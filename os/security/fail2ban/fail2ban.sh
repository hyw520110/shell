#!/usr/bin/env bash
#
# 脚本名称: fail2ban.sh
# 功能说明: 安装/检查/卸载 fail2ban，生成 ssh jail.local 配置并管理服务
# 作者: shell
# 日期: 2026-04-27
# 版本: 1.0.0
#
# 用法:
#   bash fail2ban.sh              安装（默认）
#   bash fail2ban.sh install      安装
#   bash fail2ban.sh --check      仅检查状态（不需要 root）
#   bash fail2ban.sh --uninstall  卸载（需要 --yes 确认）
#   bash fail2ban.sh --help       显示帮助
#
# 环境变量:
#   F2B_BANTIME     封禁时长（默认 10m）
#   F2B_FINDTIME    检测窗口（默认 10m）
#   F2B_MAXRETRY    最大失败次数（默认 5）
#   F2B_SSH_PORT    SSH 端口（默认 ssh）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAIL_LOCAL="/etc/fail2ban/jail.local"
F2B_BANTIME="${F2B_BANTIME:-10m}"
F2B_FINDTIME="${F2B_FINDTIME:-10m}"
F2B_MAXRETRY="${F2B_MAXRETRY:-5}"
F2B_SSH_PORT="${F2B_SSH_PORT:-ssh}"
ACTION="install"
ASSUME_YES=0

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [ "${DEBUG:-0}" = "1" ] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2 || true; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

check_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        error_exit "此操作需要 root 权限，请使用 sudo 运行"
    fi
}

check_os() {
    if [ "$(uname -s)" = "Darwin" ]; then
        OS="macos"
        return 0
    fi
    OS="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"' | tr '[:upper:]' '[:lower:]')"
    case "$OS" in
        centos|rhel|rocky|almalinux|ubuntu|debian|fedora|ol|amzn|opensuse*|sles) ;;
        *) error_exit "不支持的操作系统: ${OS:-未知}" ;;
    esac
}

detect_pkg_manager() {
    if command_exists apt-get; then
        PKG_MANAGER="apt"
    elif command_exists dnf; then
        PKG_MANAGER="dnf"
    elif command_exists yum; then
        PKG_MANAGER="yum"
    elif command_exists zypper; then
        PKG_MANAGER="zypper"
    else
        error_exit "未找到支持的包管理器（apt/dnf/yum/zypper）"
    fi
}

show_help() {
    cat <<'EOF'
fail2ban 安装/检查/卸载脚本

用法:
  bash fail2ban.sh [选项|命令]

命令:
  install           安装并配置 fail2ban（默认）
  --check           只读检查安装状态、服务状态和封禁 IP 数量
  --uninstall       卸载 fail2ban（需配合 --yes）
  --help, -h        显示帮助

选项:
  --yes             跳过卸载确认

环境变量:
  F2B_BANTIME       封禁时长（默认 10m）
  F2B_FINDTIME      检测窗口（默认 10m）
  F2B_MAXRETRY      最大失败次数（默认 5）
  F2B_SSH_PORT      SSH 端口（默认 ssh）

说明:
  - Linux: 通过包管理器安装，生成 /etc/fail2ban/jail.local，并启用服务
  - macOS: fail2ban 仅实验性支持（无 iptables，需 pf），脚本仅安装和生成配置，不自动启动服务
  - --check 不需要 root 权限；install/uninstall 需要 root 权限
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            install)
                ACTION="install"
                ;;
            --check)
                ACTION="check"
                ;;
            --uninstall)
                ACTION="uninstall"
                ;;
            --yes)
                ASSUME_YES=1
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                log_error "未知参数: $1"
                show_help >&2
                exit 2
                ;;
        esac
        shift
    done
}

fail2ban_installed() {
    command_exists fail2ban-client || command_exists fail2ban-server || [ -d /etc/fail2ban ]
}

service_active() {
    if command_exists systemctl; then
        systemctl is-active --quiet fail2ban 2>/dev/null
        return $?
    fi
    if command_exists service; then
        service fail2ban status >/dev/null 2>&1
        return $?
    fi
    if command_exists pgrep; then
        pgrep -x fail2ban-server >/dev/null 2>&1
        return $?
    fi
    return 1
}

get_banned_count() {
    if ! command_exists fail2ban-client; then
        printf '0\n'
        return 0
    fi
    local total
    total="$(fail2ban-client status 2>/dev/null | awk -F: '/Currently banned/{gsub(/ /,"",$2); s+=$2} END{print s+0}')" || total="0"
    if [ -z "$total" ]; then
        total="0"
    fi
    printf '%s\n' "$total"
}

render_jail_local() {
    cat <<EOF
# 由 fail2ban.sh 自动生成，请按需调整后重载服务
[DEFAULT]
bantime = ${F2B_BANTIME}
findtime = ${F2B_FINDTIME}
maxretry = ${F2B_MAXRETRY}
backend = auto

[sshd]
enabled = true
port = ${F2B_SSH_PORT}
filter = sshd
maxretry = ${F2B_MAXRETRY}
bantime = ${F2B_BANTIME}
findtime = ${F2B_FINDTIME}
EOF
}

write_jail_local() {
    local target_dir
    target_dir="$(dirname "$JAIL_LOCAL")"
    if [ ! -d "$target_dir" ]; then
        log_info "创建配置目录: $target_dir"
        mkdir -p "$target_dir"
    fi

    if [ -f "$JAIL_LOCAL" ]; then
        local backup
        backup="${JAIL_LOCAL}.bak.$(date '+%Y%m%d%H%M%S')"
        log_info "备份已有配置: $JAIL_LOCAL -> $backup"
        cp "$JAIL_LOCAL" "$backup"
    fi

    local tmp_file
    tmp_file="$(mktemp "${TMPDIR:-/tmp}/fail2ban.jail.XXXXXX")"
    render_jail_local > "$tmp_file"
    chmod 600 "$tmp_file"
    mv "$tmp_file" "$JAIL_LOCAL"
    log_info "已写入配置: $JAIL_LOCAL"
}

install_linux() {
    check_root
    detect_pkg_manager

    if fail2ban_installed; then
        if service_active; then
            log_info "fail2ban 已安装且服务运行中，跳过重复安装"
            return 0
        fi
        log_info "fail2ban 已安装但服务未运行，跳过包安装，继续配置并启动服务"
    else
        log_info "使用包管理器安装 fail2ban: $PKG_MANAGER"
        case "$PKG_MANAGER" in
            apt)
                apt-get update
                apt-get install -y fail2ban
                ;;
            dnf)
                dnf install -y fail2ban
                ;;
            yum)
                yum install -y fail2ban
                ;;
            zypper)
                zypper --non-interactive install fail2ban
                ;;
            *)
                error_exit "不支持的包管理器: $PKG_MANAGER"
                ;;
        esac
    fi

    write_jail_local

    if command_exists systemctl; then
        systemctl enable --now fail2ban
        log_info "已启用并启动 fail2ban 服务"
    else
        log_warn "未检测到 systemctl，请手动启动 fail2ban 服务"
    fi

    if command_exists fail2ban-client; then
        fail2ban-client --version >/dev/null 2>&1 || error_exit "fail2ban 安装后校验失败"
    fi
    log_info "fail2ban 安装完成"
}

install_macos() {
    log_warn "fail2ban 在 macOS 上仅为实验性支持：macOS 无 iptables，默认 jail 依赖 pf，行为与 Linux 不一致"
    log_warn "脚本将仅执行安装与配置生成，不会自动启动服务"

    if ! command_exists brew; then
        error_exit "macOS 安装需要 Homebrew，请先安装 brew"
    fi

    if command_exists fail2ban-client; then
        log_info "fail2ban 已安装，跳过重复安装"
    else
        log_info "使用 Homebrew 安装 fail2ban"
        brew install fail2ban
    fi

    local brew_prefix
    brew_prefix="$(brew --prefix fail2ban 2>/dev/null || true)"
    if [ -n "$brew_prefix" ]; then
        JAIL_LOCAL="$brew_prefix/etc/fail2ban/jail.local"
    else
        JAIL_LOCAL="${HOME}/.config/fail2ban/jail.local"
    fi

    write_jail_local
    log_info "macOS 配置已生成: $JAIL_LOCAL"
    log_info "如需手动启动，请先确认 pf 规则与 jail 配置，再执行: brew services start fail2ban（风险自负）"
}

do_install() {
    check_root
    check_os
    case "$OS" in
        macos)
            install_macos
            ;;
        *)
            install_linux
            ;;
    esac
}

do_check() {
    check_os
    local installed="否"
    local service_status="未运行"
    local banned="0"
    local version="未知"

    if fail2ban_installed; then
        installed="是"
    fi

    if command_exists fail2ban-client; then
        version="$(fail2ban-client --version 2>/dev/null | head -n 1 || echo "未知")"
    elif command_exists fail2ban-server; then
        version="$(fail2ban-server --version 2>/dev/null | head -n 1 || echo "未知")"
    fi

    if service_active; then
        service_status="运行中"
        banned="$(get_banned_count)"
    fi

    printf '安装状态: %s\n' "$installed"
    printf '版本信息: %s\n' "$version"
    printf '服务状态: %s\n' "$service_status"
    printf '当前封禁IP数量: %s\n' "$banned"
    printf '配置文件: %s\n' "$JAIL_LOCAL"

    if [ "$installed" = "否" ]; then
        log_warn "fail2ban 未安装"
    fi
    return 0
}

uninstall_linux() {
    check_root
    detect_pkg_manager

    if [ "$ASSUME_YES" -ne 1 ]; then
        error_exit "卸载为破坏性操作，请使用 --yes 确认"
    fi

    if command_exists systemctl; then
        systemctl stop fail2ban >/dev/null 2>&1 || true
        systemctl disable fail2ban >/dev/null 2>&1 || true
    elif command_exists service; then
        service fail2ban stop >/dev/null 2>&1 || true
    fi

    log_info "使用包管理器卸载 fail2ban: $PKG_MANAGER"
    case "$PKG_MANAGER" in
        apt)
            apt-get remove -y fail2ban || true
            ;;
        dnf)
            dnf remove -y fail2ban || true
            ;;
        yum)
            yum remove -y fail2ban || true
            ;;
        zypper)
            zypper --non-interactive remove fail2ban || true
            ;;
        *)
            error_exit "不支持的包管理器: $PKG_MANAGER"
            ;;
    esac

    log_info "fail2ban 卸载完成（配置文件如存在请按需手动清理）"
}

uninstall_macos() {
    if [ "$ASSUME_YES" -ne 1 ]; then
        error_exit "卸载为破坏性操作，请使用 --yes 确认"
    fi
    if command_exists brew && brew list fail2ban >/dev/null 2>&1; then
        brew uninstall fail2ban
        log_info "fail2ban 已通过 Homebrew 卸载"
    else
        log_warn "未检测到通过 Homebrew 安装的 fail2ban"
    fi
}

do_uninstall() {
    check_os
    case "$OS" in
        macos)
            uninstall_macos
            ;;
        *)
            uninstall_linux
            ;;
    esac
}

main() {
    parse_args "$@"
    case "$ACTION" in
        install) do_install ;;
        check) do_check ;;
        uninstall) do_uninstall ;;
        *)
            log_error "不支持的操作: $ACTION"
            exit 2
            ;;
    esac
}

main "$@"
