#!/usr/bin/env bash
#
# 脚本名称: tailscale.sh
# 功能说明: 安装/卸载/检查 Tailscale（跨网远程组网，适合公司与回家直连）
#   - macOS: 通过 Homebrew 安装 Tailscale.app（brew --cask）；已安装则跳过
#   - Linux: 优先使用官方包仓库安装脚本（https://tailscale.com/install.sh）或系统包管理器
#   - 幂等: 已安装时直接返回并输出版本；支持 --check 只读状态检查
#   - 不自动执行 `tailscale up`（需用户手动登录绑定账号，避免脚本代持身份）
#
# 作者: ops
# 日期: 2026-12-28
# 版本: 1.0.0
#
# 安装模式: package（包管理器 / 官方仓库安装脚本）
#
# 用法:
#   bash tailscale.sh                 # 安装（默认）
#   bash tailscale.sh install         # 安装
#   bash tailscale.sh uninstall       # 卸载（交互确认）
#   bash tailscale.sh uninstall --yes # 跳过确认
#   bash tailscale.sh status          # 只读检查（= --check）
#   bash tailscale.sh --help
#
# 环境变量:
#   TAILSCALE_ALLOW_INSTALL_SCRIPT=1  Linux 下允许使用官方 install.sh（默认 1；设为 0 则仅用系统包管理器）
#
# 退出码: 0 成功 / 1 执行失败 / 2 参数错误

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAILSCALE_ALLOW_INSTALL_SCRIPT="${TAILSCALE_ALLOW_INSTALL_SCRIPT:-1}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

usage() {
    cat <<'USAGE'
Tailscale 安装/卸载/状态检查（macOS / Linux）

用法:
  bash tailscale.sh                   安装（默认）
  bash tailscale.sh install           安装
  bash tailscale.sh uninstall         卸载（交互确认）
  bash tailscale.sh uninstall --yes   跳过确认
  bash tailscale.sh status            只读检查（与 --check 等价）
  bash tailscale.sh --check           只读检查
  bash tailscale.sh --help            帮助

环境变量:
  TAILSCALE_ALLOW_INSTALL_SCRIPT=1    Linux 允许使用官方 https://tailscale.com/install.sh（默认 1）
                                      设为 0 则仅使用系统包管理器（apt/dnf/yum）

说明:
  - 脚本只负责安装/卸载，不自动执行 `tailscale up`（登录绑定需人工确认）。
  - macOS 通过 Homebrew cask 安装 Tailscale.app；Linux 通过官方仓库/包管理器安装。
  - 回家/公司跨网远程推荐两端都装 Tailscale 并登录同一 tailnet。

退出码: 0 成功 / 1 执行失败 / 2 参数错误
USAGE
}

detect_os() {
    case "$(uname -s)" in
        Darwin) OS="macos" ;;
        Linux)
            OS="linux"
            DISTRO="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"' | tr 'A-Z' 'a-z')"
            ;;
        *) error_exit "不支持的操作系统: $(uname -s)" ;;
    esac
}

tailscale_version() {
    if command_exists tailscale; then
        tailscale version 2>/dev/null | head -1 | tr -d '[:space:]' || true
        return 0
    fi
    if [[ "${OS:-}" == "macos" ]] && [[ -d "/Applications/Tailscale.app" ]]; then
        /usr/bin/defaults read /Applications/Tailscale.app/Contents/Info CFBundleShortVersionString 2>/dev/null || true
        return 0
    fi
    return 1
}

tailscale_installed() {
    command_exists tailscale || { [[ "${OS:-}" == "macos" ]] && [[ -d "/Applications/Tailscale.app" ]]; }
}

do_check() {
    local ver ip status_out
    log_info "系统: $(uname -s) $(uname -m)"
    if tailscale_installed; then
        ver="$(tailscale_version || true)"
        log_info "已安装: Tailscale ${ver:-版本未知}"
        if command_exists tailscale; then
            status_out="$(tailscale status --peers=false 2>/dev/null | head -1 || true)"
            ip="$(tailscale ip -4 2>/dev/null | head -1 || true)"
            [[ -n "$ip" ]] && log_info "Tailscale IPv4: ${ip}"
            [[ -n "$status_out" ]] && log_info "状态: ${status_out}"
            if [[ -z "$ip" ]]; then
                log_warn "未检测到 Tailscale IPv4，可能尚未登录（请手动执行: sudo tailscale up）"
            fi
        fi
    else
        log_info "未安装 Tailscale"
    fi
    if [[ "${OS:-}" == "macos" ]]; then
        command_exists brew && log_info "Homebrew: $(command -v brew)" || log_warn "未找到 Homebrew（macOS 安装需要 brew）"
    fi
    return 0
}

install_macos() {
    local ver
    if tailscale_installed; then
        ver="$(tailscale_version || true)"
        log_info "Tailscale 已安装 (${ver:-未知版本})，跳过安装"
        return 0
    fi
    command_exists brew || error_exit "macOS 安装 Tailscale 需要 Homebrew，请先安装 brew 或从 App Store 安装 Tailscale"
    log_info "通过 Homebrew 安装 Tailscale..."
    brew list --cask tailscale >/dev/null 2>&1 && log_info "brew cask tailscale 已存在" || brew install --cask tailscale
    ver="$(tailscale_version || true)"
    log_info "安装完成: Tailscale ${ver:-已安装}"
    log_info "下一步（需人工确认登录）: 打开 Tailscale.app 登录，或执行: sudo tailscale up"
    return 0
}

install_linux() {
    local ver
    if tailscale_installed; then
        ver="$(tailscale_version || true)"
        log_info "Tailscale 已安装 (${ver:-未知版本})，跳过安装"
        return 0
    fi

    # 优先系统包管理器已配置仓库的场景；否则使用官方安装脚本（可关闭）
    if command_exists apt-get; then
        if dpkg -s tailscale >/dev/null 2>&1; then
            log_info "tailscale 包已安装，跳过"
            return 0
        fi
    elif command_exists dnf; then
        if rpm -q tailscale >/dev/null 2>&1; then
            log_info "tailscale 包已安装，跳过"
            return 0
        fi
    elif command_exists yum; then
        if rpm -q tailscale >/dev/null 2>&1; then
            log_info "tailscale 包已安装，跳过"
            return 0
        fi
    fi

    if [[ "$TAILSCALE_ALLOW_INSTALL_SCRIPT" == "1" ]]; then
        command_exists curl || error_exit "需要 curl 以使用官方安装脚本（或设置 TAILSCALE_ALLOW_INSTALL_SCRIPT=0 改用包管理器）"
        log_info "使用 Tailscale 官方安装脚本（会配置官方仓库并安装）..."
        log_warn "将从 https://tailscale.com/install.sh 下载并执行官方安装脚本；如不允许请设置 TAILSCALE_ALLOW_INSTALL_SCRIPT=0"
        curl -fsSL https://tailscale.com/install.sh | sh
    else
        log_info "TAILSCALE_ALLOW_INSTALL_SCRIPT=0，仅尝试系统包管理器..."
        if command_exists apt-get; then
            sudo apt-get update -y
            sudo apt-get install -y tailscale
        elif command_exists dnf; then
            sudo dnf install -y tailscale
        elif command_exists yum; then
            sudo yum install -y tailscale
        else
            error_exit "未找到支持的包管理器，且已禁用官方安装脚本"
        fi
    fi

    if command_exists systemctl; then
        sudo systemctl enable --now tailscaled >/dev/null 2>&1 || sudo systemctl start tailscaled || true
    fi

    ver="$(tailscale_version || true)"
    command_exists tailscale || error_exit "安装后未找到 tailscale 命令"
    log_info "安装完成: Tailscale ${ver:-已安装}"
    log_info "下一步（需人工确认登录）: sudo tailscale up"
    return 0
}

uninstall_macos() {
    local ans
    if ! tailscale_installed; then
        log_info "Tailscale 未安装，无需卸载"
        return 0
    fi
    if [[ "${ASSUME_YES:-0}" -ne 1 ]]; then
        if [[ ! -t 0 ]]; then
            error_exit "非交互卸载必须显式指定 --yes"
        fi
        printf '确认卸载 Tailscale？(y/N): '
        read -r ans || ans=""
        [[ "$ans" == "y" || "$ans" == "Y" ]] || { log_info "已取消"; exit 0; }
    fi
    if command_exists brew && brew list --cask tailscale >/dev/null 2>&1; then
        brew uninstall --cask tailscale
    else
        log_warn "未检测到 brew cask 安装记录；如为 App Store/手动安装请自行拖拽卸载 Tailscale.app"
    fi
    log_info "已卸载 Tailscale（用户登录状态/钥匙串数据可能保留）"
    return 0
}

uninstall_linux() {
    local ans
    if ! tailscale_installed; then
        log_info "Tailscale 未安装，无需卸载"
        return 0
    fi
    if [[ "${ASSUME_YES:-0}" -ne 1 ]]; then
        if [[ ! -t 0 ]]; then
            error_exit "非交互卸载必须显式指定 --yes"
        fi
        printf '确认卸载 Tailscale？(y/N): '
        read -r ans || ans=""
        [[ "$ans" == "y" || "$ans" == "Y" ]] || { log_info "已取消"; exit 0; }
    fi
    if command_exists systemctl; then
        sudo systemctl disable --now tailscaled >/dev/null 2>&1 || true
    fi
    if command_exists apt-get && dpkg -s tailscale >/dev/null 2>&1; then
        sudo apt-get remove -y tailscale
    elif command_exists dnf && rpm -q tailscale >/dev/null 2>&1; then
        sudo dnf remove -y tailscale
    elif command_exists yum && rpm -q tailscale >/dev/null 2>&1; then
        sudo yum remove -y tailscale
    else
        log_warn "未识别的安装方式，请手动卸载 tailscale 包"
    fi
    log_info "已卸载 Tailscale（/var/lib/tailscale 状态可能保留，需彻底清理请手动删除）"
    return 0
}

main() {
    local action="install"
    ASSUME_YES=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            install|status) action="$1"; shift ;;
            uninstall) action="uninstall"; shift ;;
            --check) action="status"; shift ;;
            --yes|-y) ASSUME_YES=1; shift ;;
            --help|-h|help) usage; exit 0 ;;
            *) log_error "未知参数: $1"; usage; exit 2 ;;
        esac
    done

    detect_os

    case "$action" in
        status) do_check ;;
        install)
            if [[ "$OS" == "macos" ]]; then install_macos; else install_linux; fi
            ;;
        uninstall)
            if [[ "$OS" == "macos" ]]; then uninstall_macos; else uninstall_linux; fi
            ;;
    esac
    exit 0
}

main "$@"
