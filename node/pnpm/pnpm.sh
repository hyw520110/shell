#!/usr/bin/env bash
#
# 脚本名称: pnpm.sh
# 功能说明: 安装/检查/卸载 pnpm，优先 corepack，回退 npm 全局安装
# 作者: ops
# 日期: 2025-12-25
# 版本: 1.0.0
#
# 用法:
#   bash pnpm.sh                安装（默认）
#   bash pnpm.sh --check        仅检查状态
#   bash pnpm.sh --uninstall    卸载（需 --yes）
#
# 环境变量:
#   PNPM_VERSION  指定版本（默认 9.15.4）
#   PNPM_HOME     pnpm 全局目录（默认 ${HOME}/.local/share/pnpm）

set -euo pipefail

SCRIPT_NAME="pnpm.sh"
PNPM_VERSION="${PNPM_VERSION:-9.15.4}"
PNPM_HOME="${PNPM_HOME:-${HOME}/.local/share/pnpm}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

require_node() {
    command_exists node || error_exit "未找到 node，请先执行 bash node/node.sh 安装 Node.js"
    command_exists npm || error_exit "未找到 npm，请先安装 Node.js（含 npm）"
}

current_version() {
    command_exists pnpm || return 1
    pnpm --version 2>/dev/null
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "pnpm 已安装"
        log_info "版本: ${ver}"
        log_info "路径: $(command -v pnpm)"
        log_info "期望版本(脚本默认): ${PNPM_VERSION}"
        [ "$ver" = "$PNPM_VERSION" ] || log_warn "版本漂移：已安装 ${ver} 与脚本默认 ${PNPM_VERSION} 不一致"
        log_info "PNPM_HOME: ${PNPM_HOME}"
        command_exists corepack && log_info "corepack: 可用（$(corepack --version 2>/dev/null)）" || log_info "corepack: 不可用"
    else
        log_info "pnpm 未安装（期望版本 ${PNPM_VERSION}）"
    fi
    return 0
}

do_install() {
    require_node
    local node_major
    node_major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
    if command_exists corepack && [ "${node_major:-0}" -ge 16 ]; then
        log_info "使用 corepack 启用 pnpm"
        corepack enable pnpm >/dev/null 2>&1 || log_warn "corepack enable 失败，回退 npm 安装"
        if command_exists pnpm; then
            corepack prepare "pnpm@${PNPM_VERSION}" --activate >/dev/null 2>&1 || true
        fi
    fi
    if ! command_exists pnpm; then
        log_info "使用 npm 全局安装 pnpm@${PNPM_VERSION}"
        mkdir -p "$PNPM_HOME"
        npm install -g "pnpm@${PNPM_VERSION}" --prefix "$PNPM_HOME" >/dev/null 2>&1 \
            || error_exit "npm 安装 pnpm 失败"
        log_info "已安装到 ${PNPM_HOME}/bin，请确认该目录在 PATH 中"
    fi
    command_exists pnpm && log_info "pnpm 可用: $(pnpm --version 2>/dev/null)"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    if command_exists corepack; then
        corepack disable pnpm >/dev/null 2>&1 && log_info "已通过 corepack 禁用 pnpm" || true
    fi
    if command_exists npm; then
        npm uninstall -g pnpm >/dev/null 2>&1 && log_info "已通过 npm 卸载 pnpm" || true
    fi
    if [ -d "${PNPM_HOME}/bin" ] && [ -e "${PNPM_HOME}/bin/pnpm" ]; then
        rm -f "${PNPM_HOME}/bin/pnpm"
        log_info "已删除 ${PNPM_HOME}/bin/pnpm"
    fi
    log_info "已保留 ${PNPM_HOME}（如需清理请手动删除）"
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 pnpm（corepack 优先，回退 npm）" \
        "  --check       只读检查版本与路径" \
        "  --uninstall   卸载（需 --yes）" \
        "环境变量: PNPM_VERSION=${PNPM_VERSION} PNPM_HOME=${PNPM_HOME}"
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
