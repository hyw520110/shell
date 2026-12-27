#!/usr/bin/env bash
#
# 脚本名称: safety.sh
# 功能说明: 安装/检查/卸载 Safety（Python 依赖漏洞检查，pipx 优先）
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash safety.sh               安装
#   bash safety.sh --check       仅检查状态
#   bash safety.sh --uninstall   卸载（需 --yes）
#
# 环境变量:
#   SAFETY_VERSION  指定版本（默认 3.2.11）
#   PIP_INDEX_URL   可选 pip 镜像地址（如 https://pypi.tuna.tsinghua.edu.cn/simple）

set -euo pipefail

SCRIPT_NAME="safety.sh"
SAFETY_VERSION="${SAFETY_VERSION:-3.2.11}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

current_version() {
    command_exists safety || return 1
    safety --version 2>/dev/null | head -1 | sed -E 's/^[^0-9]*//'
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "Safety 已安装: $(command -v safety)"
        log_info "已安装版本: ${ver}"
        log_info "脚本锁定版本: ${SAFETY_VERSION}"
        [ "$ver" = "$SAFETY_VERSION" ] || log_warn "版本漂移：已安装 ${ver} 与脚本锁定 ${SAFETY_VERSION} 不一致"
    else
        log_info "Safety 未安装（脚本锁定版本 ${SAFETY_VERSION}）"
    fi
    return 0
}

do_install() {
    command_exists python3 || error_exit "未找到 python3，请先安装 Python 3"
    if current_version >/dev/null 2>&1; then
        log_info "Safety 已安装（$(current_version)），跳过安装"
        return 0
    fi
    if command_exists pipx; then
        log_info "通过 pipx 安装 safety==${SAFETY_VERSION}"
        pipx install "safety==${SAFETY_VERSION}" >/dev/null 2>&1 \
            || error_exit "pipx 安装 safety 失败"
    else
        log_info "通过 pip 安装 safety==${SAFETY_VERSION} 到用户目录"
        python3 -m pip install --user "safety==${SAFETY_VERSION}" >/dev/null 2>&1 \
            || error_exit "pip 安装 safety 失败"
    fi
    current_version >/dev/null 2>&1 || error_exit "safety 安装后不可用（请确认 ~/.local/bin 在 PATH 中）"
    log_info "Safety 可用: $(current_version)"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    if command_exists pipx && pipx list --short 2>/dev/null | grep -q '^safety '; then
        pipx uninstall safety >/dev/null 2>&1 || true
    fi
    if command_exists python3; then
        python3 -m pip uninstall -y safety >/dev/null 2>&1 || true
    fi
    command_exists safety && error_exit "safety 仍存在于 $(command -v safety)" || log_info "已卸载 Safety"
    return 0
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 safety==${SAFETY_VERSION}（pipx 优先）" \
        "  --check       只读检查版本与路径" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助" \
        "环境变量: SAFETY_VERSION=${SAFETY_VERSION} PIP_INDEX_URL=${PIP_INDEX_URL:-}"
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
