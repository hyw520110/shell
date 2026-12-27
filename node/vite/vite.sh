#!/usr/bin/env bash
#
# 脚本名称: vite.sh
# 功能说明: 安装/检查/卸载 Vite（npm 全局安装，含 create-vite 脚手架）
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash vite.sh               安装
#   bash vite.sh --check       仅检查状态
#   bash vite.sh --uninstall   卸载（需 --yes）
#
# 环境变量:
#   VITE_VERSION   指定版本（默认 6.0.5）
#   NPM_REGISTRY   可选 npm 镜像地址（如 https://registry.npmmirror.com）

set -euo pipefail

SCRIPT_NAME="vite.sh"
VITE_VERSION="${VITE_VERSION:-6.0.5}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

current_version() {
    command_exists vite || return 1
    vite --version 2>/dev/null | sed -E 's/^vite\/v?//' | head -1
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "Vite 已安装: $(command -v vite)"
        log_info "已安装版本: ${ver}"
        log_info "脚本锁定版本: ${VITE_VERSION}"
        [ "$ver" = "$VITE_VERSION" ] || log_warn "版本漂移：已安装 ${ver} 与脚本锁定 ${VITE_VERSION} 不一致"
    else
        log_info "Vite 未安装（脚本锁定版本 ${VITE_VERSION}）"
    fi
    return 0
}

do_install() {
    command_exists node || error_exit "未找到 node，请先安装 Node.js（bash node/node.sh）"
    command_exists npm || error_exit "未找到 npm，请先安装 Node.js（含 npm）"
    if current_version >/dev/null 2>&1; then
        log_info "Vite 已安装（$(current_version)），跳过安装"
        return 0
    fi
    log_info "npm 全局安装 vite@${VITE_VERSION}"
    if [ -n "${NPM_REGISTRY:-}" ]; then
        npm install -g "vite@${VITE_VERSION}" --registry="${NPM_REGISTRY}" >/dev/null 2>&1 \
            || error_exit "npm 安装 vite 失败"
    else
        npm install -g "vite@${VITE_VERSION}" >/dev/null 2>&1 \
            || error_exit "npm 安装 vite 失败"
    fi
    current_version >/dev/null 2>&1 || error_exit "vite 安装后仍不可用，请检查 PATH"
    log_info "Vite 可用: $(current_version)"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    command_exists npm || error_exit "未找到 npm，无法卸载"
    npm uninstall -g vite >/dev/null 2>&1 || true
    command_exists vite && error_exit "vite 仍存在于 $(command -v vite)" || log_info "已卸载 Vite"
    return 0
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 vite@${VITE_VERSION}" \
        "  --check       只读检查版本与路径" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助" \
        "环境变量: VITE_VERSION=${VITE_VERSION} NPM_REGISTRY=${NPM_REGISTRY:-}"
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
