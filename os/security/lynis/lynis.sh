#!/usr/bin/env bash
#
# 脚本名称: lynis.sh
# 功能说明: 安装/审计/检查/卸载 lynis 系统安全审计工具
# 作者: shell
# 日期: 2026-04-27
# 版本: 1.0.0
#
# 用法:
#   bash lynis.sh              安装（默认）
#   bash lynis.sh install      安装
#   bash lynis.sh --audit      执行系统安全审计
#   bash lynis.sh --check      仅检查状态（不需要 root）
#   bash lynis.sh --uninstall  卸载（需要 --yes 确认）
#   bash lynis.sh --help       显示帮助
#
# 环境变量:
#   LYNIS_VERSION      源码安装时锁定的版本 tag（默认 3.1.4）
#   LYNIS_INSTALL_DIR  源码安装目录（默认 /usr/local/lynis）
#   LYNIS_REPO         Git 仓库地址（默认官方仓库）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="${LYNIS_VERSION:-3.1.4}"
INSTALL_DIR="${LYNIS_INSTALL_DIR:-/usr/local/lynis}"
BIN_LINK="/usr/local/bin/lynis"
REPO_URL="${LYNIS_REPO:-https://github.com/CISOfy/lynis.git}"
ROOT_REPORT="/var/log/lynis-report.dat"
ACTION="install"
ASSUME_YES=0
TMP_DIR=""

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [ "${DEBUG:-0}" = "1" ] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2 || true; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR
trap '[ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ] && rm -rf -- "$TMP_DIR"' EXIT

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
        PKG_MANAGER=""
    fi
}

show_help() {
    cat <<'EOF'
lynis 安装/审计/检查/卸载脚本

用法:
  bash lynis.sh [选项|命令]

命令:
  install           安装 lynis（默认）
  --audit           执行 lynis audit system 系统安全审计
  --check           只读检查版本、安装路径与上次报告时间
  --uninstall       卸载 lynis（需配合 --yes）
  --help, -h        显示帮助

选项:
  --yes             跳过卸载确认

环境变量:
  LYNIS_VERSION      源码安装锁定版本（默认 3.1.4，可用 v 前缀）
  LYNIS_INSTALL_DIR  源码安装目录（默认 /usr/local/lynis）
  LYNIS_REPO         Git 仓库地址（默认 CISOfy/lynis 官方仓库）

说明:
  - macOS: 使用 Homebrew 安装
  - Linux: 优先包管理器；无可用包或包缺失时从官方仓库 clone 到 /usr/local/lynis 并软链 /usr/local/bin/lynis
  - --audit 建议以 root 运行；非 root 时报告落盘到 ~/.lynis/lynis-report.dat
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            install)
                ACTION="install"
                ;;
            --audit)
                ACTION="audit"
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

lynis_bin() {
    if command_exists lynis; then
        command -v lynis
        return 0
    fi
    if [ -x "$INSTALL_DIR/lynis" ]; then
        printf '%s\n' "$INSTALL_DIR/lynis"
        return 0
    fi
    return 1
}

lynis_installed() {
    lynis_bin >/dev/null 2>&1
}

get_version() {
    local bin
    bin="$(lynis_bin)" || return 1
    "$bin" --version 2>/dev/null | head -n 1 | awk '{print $NF}'
}

file_mtime() {
    local file="$1"
    if [ ! -f "$file" ]; then
        printf '无\n'
        return 0
    fi
    if [ "$(uname -s)" = "Darwin" ]; then
        stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$file" 2>/dev/null || printf '未知\n'
    else
        stat -c '%y' "$file" 2>/dev/null | cut -d'.' -f1 || printf '未知\n'
    fi
}

report_path() {
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        printf '%s\n' "$ROOT_REPORT"
    else
        printf '%s\n' "${HOME}/.lynis/lynis-report.dat"
    fi
}

install_from_source() {
    check_root
    command_exists git || error_exit "源码安装需要 git，请先安装 git"

    local tag
    tag="${VERSION#v}"
    log_info "从官方仓库安装 lynis（版本 tag: v${tag}）到 $INSTALL_DIR"

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lynis-install.XXXXXX")"

    git clone --depth 1 "$REPO_URL" "$TMP_DIR/lynis"

    if ! git -C "$tmp_dir/lynis" checkout "v${tag}" >/dev/null 2>&1; then
        log_warn "未找到 tag v${tag}，将使用仓库默认分支（可通过 LYNIS_VERSION 指定有效版本）"
    fi

    if [ -d "$INSTALL_DIR" ]; then
        local backup
        backup="${INSTALL_DIR}.bak.$(date '+%Y%m%d%H%M%S')"
        log_info "备份已有安装目录: $INSTALL_DIR -> $backup"
        mv "$INSTALL_DIR" "$backup"
    fi

    if ! mv "$TMP_DIR/lynis" "$INSTALL_DIR"; then
        [ -n "${backup:-}" ] && [ -d "$backup" ] && mv "$backup" "$INSTALL_DIR"
        error_exit "移动源码目录失败，已尝试回滚"
    fi

    chmod +x "$INSTALL_DIR/lynis"
    ln -sfn "$INSTALL_DIR/lynis" "$BIN_LINK"
    log_info "已创建软链: $BIN_LINK -> $INSTALL_DIR/lynis"

    "$INSTALL_DIR/lynis" --version >/dev/null 2>&1 || error_exit "lynis 安装后校验失败"
    log_info "lynis 源码安装完成"
}

install_linux() {
    check_root
    detect_pkg_manager

    if lynis_installed; then
        log_info "lynis 已安装，跳过重复安装"
        return 0
    fi

    if [ -n "$PKG_MANAGER" ]; then
        log_info "优先使用包管理器安装 lynis: $PKG_MANAGER"
        case "$PKG_MANAGER" in
            apt)
                apt-get update && apt-get install -y lynis
                ;;
            dnf)
                dnf install -y lynis
                ;;
            yum)
                yum install -y lynis
                ;;
            zypper)
                zypper --non-interactive install lynis
                ;;
        esac
    fi

    if ! lynis_installed; then
        log_warn "包管理器未提供 lynis，改为从官方仓库源码安装"
        install_from_source
    fi

    local bin
    bin="$(lynis_bin)"
    "$bin" --version >/dev/null 2>&1 || error_exit "lynis 安装后校验失败"
    log_info "lynis 安装完成: $bin"
}

install_macos() {
    if command_exists brew && brew list lynis >/dev/null 2>&1; then
        log_info "lynis 已安装，跳过重复安装"
        return 0
    fi
    command_exists brew || error_exit "macOS 安装需要 Homebrew，请先安装 brew"
    log_info "使用 Homebrew 安装 lynis"
    brew install lynis
    lynis --version >/dev/null 2>&1 || error_exit "lynis 安装后校验失败"
    log_info "lynis 安装完成"
}

do_install() {
    check_root
    check_os
    case "$OS" in
        macos) install_macos ;;
        *) install_linux ;;
    esac
}

do_audit() {
    check_os
    local bin
    bin="$(lynis_bin)" || error_exit "lynis 未安装，请先执行安装"

    local report
    report="$(report_path)"
    local report_dir
    report_dir="$(dirname "$report")"

    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        log_warn "当前非 root 用户，部分检查项会受限；报告将写入用户目录: $report"
        mkdir -p "$report_dir"
    fi

    log_info "执行系统安全审计: $bin audit system"
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        "$bin" audit system --report-file "$report"
    else
        "$bin" audit system --report-file "$report"
    fi

    local hardening_index
    hardening_index="$(grep -E '^hardening_index=' "$report" 2>/dev/null | tail -n 1 | cut -d'=' -f2 || true)"
    if [ -z "$hardening_index" ]; then
        hardening_index="未找到"
    fi

    log_info "审计报告路径: $report"
    log_info "加固指数 (hardening index): $hardening_index"
}

do_check() {
    check_os
    local installed="否"
    local version="未知"
    local bin_path="无"
    local report
    report="$(report_path)"

    if lynis_installed; then
        installed="是"
        bin_path="$(lynis_bin)"
        version="$(get_version || echo "未知")"
    fi

    printf '安装状态: %s\n' "$installed"
    printf '版本信息: %s\n' "$version"
    printf '安装路径: %s\n' "$bin_path"
    printf '上次报告路径: %s\n' "$report"
    printf '上次报告时间: %s\n' "$(file_mtime "$report")"

    if [ "$installed" = "否" ]; then
        log_warn "lynis 未安装"
    fi
    return 0
}

safe_remove() {
    local target="$1"
    if [ -z "$target" ] || [ "$target" = "/" ]; then
        error_exit "拒绝删除未校验的路径: ${target:-空}"
    fi
    if [ -e "$target" ] || [ -L "$target" ]; then
        rm -rf -- "$target"
    fi
}

uninstall_linux() {
    check_root
    if [ "$ASSUME_YES" -ne 1 ]; then
        error_exit "卸载为破坏性操作，请使用 --yes 确认"
    fi

    detect_pkg_manager
    local pkg_removed=0
    if [ -n "$PKG_MANAGER" ]; then
        case "$PKG_MANAGER" in
            apt)
                if dpkg-query -W -f='${Status}' lynis 2>/dev/null | grep -q 'install ok installed'; then
                    apt-get remove -y lynis && pkg_removed=1
                fi
                ;;
            dnf|yum)
                if rpm -q lynis >/dev/null 2>&1; then
                    "$PKG_MANAGER" remove -y lynis && pkg_removed=1
                fi
                ;;
            zypper)
                if rpm -q lynis >/dev/null 2>&1; then
                    zypper --non-interactive remove lynis && pkg_removed=1
                fi
                ;;
        esac
    fi

    if [ -L "$BIN_LINK" ]; then
        log_info "删除软链: $BIN_LINK"
        rm -f -- "$BIN_LINK"
    fi
    if [ -d "$INSTALL_DIR" ]; then
        log_info "删除安装目录: $INSTALL_DIR"
        safe_remove "$INSTALL_DIR"
    fi

    if [ "$pkg_removed" -eq 1 ]; then
        log_info "lynis 已通过包管理器卸载"
    else
        log_info "lynis 安装目录与软链已清理"
    fi
}

uninstall_macos() {
    if [ "$ASSUME_YES" -ne 1 ]; then
        error_exit "卸载为破坏性操作，请使用 --yes 确认"
    fi
    if command_exists brew && brew list lynis >/dev/null 2>&1; then
        brew uninstall lynis
        log_info "lynis 已通过 Homebrew 卸载"
    else
        log_warn "未检测到通过 Homebrew 安装的 lynis"
    fi
}

do_uninstall() {
    check_os
    case "$OS" in
        macos) uninstall_macos ;;
        *) uninstall_linux ;;
    esac
}

main() {
    parse_args "$@"
    case "$ACTION" in
        install) do_install ;;
        audit) do_audit ;;
        check) do_check ;;
        uninstall) do_uninstall ;;
        *)
            log_error "不支持的操作: $ACTION"
            exit 2
            ;;
    esac
}

main "$@"
