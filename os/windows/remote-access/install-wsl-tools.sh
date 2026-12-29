#!/usr/bin/env bash
#
# 脚本名称: install-wsl-tools.sh
# 功能说明: 在 WSL (Ubuntu/Debian) 中安装常用命令行工具，当前内置 bsdtar (libarchive-tools)，
#           使 WSL 内具备 ZIP 打包能力，与 Windows/macOS 自带 bsdtar 对齐（java/java-app/deploy.sh 的 ZIP 部署依赖）
#   - 幂等: 已安装且版本满足时直接返回；支持 --check 只读状态检查
#   - 非交互: 设置 SUDO_PASSWORD 环境变量后可无人值守安装（密码不落盘、不写仓库）
#
# 作者: ops
# 日期: 2026-12-28
# 版本: 1.0.0
#
# 安装模式: package（apt）
#
# 用法:
#   bash install-wsl-tools.sh                 安装缺失工具
#   bash install-wsl-tools.sh install         安装缺失工具
#   bash install-wsl-tools.sh check           只读检查（= --check）
#   SUDO_PASSWORD=xxx bash install-wsl-tools.sh --yes   非交互安装（跳过确认）
#   bash install-wsl-tools.sh --help
#
# 环境变量:
#   SUDO_PASSWORD     非交互安装时的 sudo 密码（运行时注入，勿写入脚本或仓库）
#   BSDTAR_MIN_VERSION 可选最低 bsdtar 版本（默认 3.4.0）
#
# 退出码: 0 成功 / 1 执行失败 / 2 参数错误

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-./install-wsl-tools.sh}")" && pwd)"
BSDTAR_MIN_VERSION="${BSDTAR_MIN_VERSION:-3.4.0}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

# 版本比较: 大于等于返回 0
version_ge() {
    local a="$1" b="$2"
    [ "$(printf '%s\n%s\n' "$b" "$a" | sort -V | head -1)" = "$b" ]
}

# 以 root 执行命令（root 直跑 / SUDO_PASSWORD 注入 / 交互式 sudo）
run_as_root() {
    if [ "${EUID}" -eq 0 ]; then
        "$@"
    elif [ -n "${SUDO_PASSWORD:-}" ]; then
        # 密码运行时注入，不写脚本/仓库；-S 从 stdin 读取
        printf '%s\n' "${SUDO_PASSWORD}" | sudo -S -p '' "$@" 2>/dev/null
    else
        sudo "$@"
    fi
}

# 判断是否非交互环境（无 TTY）
is_non_interactive() { [ ! -t 0 ] || [ ! -t 1 ]; }

usage() {
    cat <<USAGE
install-wsl-tools.sh - WSL 常用命令行工具安装（apt 模式）

用法:
  bash install-wsl-tools.sh            安装缺失工具（默认）
  bash install-wsl-tools.sh install    安装缺失工具
  bash install-wsl-tools.sh check      只读检查（与 --check 等价）
  bash install-wsl-tools.sh --help     帮助

选项:
  --check    只读状态检查（bsdtar 是否安装、版本是否满足）
  --yes      跳过交互确认（非交互环境必须使用）

环境变量:
  SUDO_PASSWORD        非交互安装时注入的 sudo 密码（不落盘）
  BSDTAR_MIN_VERSION   最低 bsdtar 版本（默认 ${BSDTAR_MIN_VERSION}）

工具清单:
  bsdtar  <- apt 包 libarchive-tools
USAGE
}

bsdtar_version() {
    [ -x /usr/bin/bsdtar ] || return 1
    /usr/bin/bsdtar --version | awk 'NR==1 {print $2}'
}

check_status() {
    local ver
    log_info "系统: $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-未知}" || echo "未知")（用户: $(id -un)）"
    ver="$(bsdtar_version || true)"
    if [ -n "$ver" ]; then
        log_info "bsdtar 已安装: ${ver}"
        if version_ge "$ver" "$BSDTAR_MIN_VERSION"; then
            log_info "版本满足最低要求 ${BSDTAR_MIN_VERSION}"
            return 0
        else
            log_warn "版本漂移: 已安装 ${ver} 低于最低要求 ${BSDTAR_MIN_VERSION}，建议执行升级"
            return 1
        fi
    else
        log_info "bsdtar 未安装（apt 包: libarchive-tools）"
        if dpkg -s libarchive-tools >/dev/null 2>&1; then
            log_warn "dpkg 显示 libarchive-tools 已安装但 bsdtar 不在 PATH，请检查 /usr/bin 与 PATH"
        fi
        return 1
    fi
}

install_bsdtar() {
    local ver
    ver="$(bsdtar_version || true)"
    if [ -n "$ver" ] && version_ge "$ver" "$BSDTAR_MIN_VERSION"; then
        log_info "bsdtar ${ver} 已安装且满足要求，跳过安装"
        return 0
    fi
    log_info "安装 libarchive-tools（提供 bsdtar）..."
    local helper
    helper="$(cd "$(dirname "${BASH_SOURCE[0]:?请从仓库文件运行}")/../../utils" && pwd)/bsdtar.sh"
    [ -f "$helper" ] || error_exit "请保留仓库目录结构，缺少 bsdtar.sh"
    run_as_root bash "$helper" update --system
    ver="$(bsdtar_version || true)"
    if [ -n "$ver" ] && version_ge "$ver" "$BSDTAR_MIN_VERSION"; then
        log_info "安装完成: bsdtar ${ver}"
    else
        error_exit "安装后 bsdtar 不可用或版本不满足（期望 >= ${BSDTAR_MIN_VERSION}）"
    fi
    return 0
}

main() {
    local action="install"
    local assume_yes=0
    local do_check=0
    SUDO_PASSWORD_IS_SET=1
    [ -z "${SUDO_PASSWORD:-}" ] && SUDO_PASSWORD_IS_SET=0

    while [ $# -gt 0 ]; do
        case "$1" in
            install|check) action="$1"; shift ;;
            --check) do_check=1; action="check"; shift ;;
            --yes|-y) assume_yes=1; shift ;;
            -h|--help) usage; exit 0 ;;
            *) error_exit "未知参数: $1（见 --help）" ;;
        esac
    done

    # 非 apt 系统不支持
    command_exists apt-get || error_exit "仅支持 apt 系统（WSL Ubuntu/Debian），未找到 apt-get"

    case "$action" in
        check)
            check_status
            ;;
        install)
            # 先做只读检查
            if check_status; then
                log_info "无需安装，全部满足"
                exit 0
            fi
            # 需要 root；判断是否可获取
            if [ "${EUID}" -ne 0 ] && [ -z "${SUDO_PASSWORD:-}" ]; then
                if is_non_interactive; then
                    log_warn "非交互环境且未提供 SUDO_PASSWORD：将以交互式 sudo 尝试（可能阻塞）"
                fi
            fi
            if [ "${assume_yes}" -ne 1 ]; then
                if is_non_interactive; then
                    error_exit "非交互安装必须显式指定 --yes"
                fi
                printf '确认在 WSL 中安装 libarchive-tools？(y/N): '
                local ans
                read -r ans || ans=""
                [ "$ans" = "y" ] || [ "$ans" = "Y" ] || { log_info "已取消"; exit 0; }
            fi
            install_bsdtar
            ;;
    esac

    # 最终验证
    log_info "=== 安装后验证 ==="
    check_status
    log_info "验证命令: bsdtar --version"
    exit 0
}

main "$@"
