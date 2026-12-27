#!/usr/bin/env bash
#
# 脚本名称: yarn.sh
# 功能说明: 安装/检查/卸载 Yarn（corepack 优先，回退 npm 全局安装）
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash yarn.sh                安装（默认）
#   bash yarn.sh --check        仅检查状态
#   bash yarn.sh --uninstall    卸载（需 --yes）
#
# 环境变量:
#   YARN_VERSION  指定版本（默认 1.22.22，经典版）
#   NPM_REGISTRY  可选 npm 镜像地址（如 https://registry.npmmirror.com）

set -euo pipefail

SCRIPT_NAME="yarn.sh"
YARN_VERSION="${YARN_VERSION:-1.22.22}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

require_node() {
    command_exists node || error_exit "未找到 node，请先安装 Node.js（bash node/node.sh）"
    command_exists npm || error_exit "未找到 npm，请先安装 Node.js（含 npm）"
}

current_version() {
    command_exists yarn || return 1
    yarn --version 2>/dev/null | head -1
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "yarn 已安装: $(command -v yarn)"
        log_info "已安装版本: ${ver}"
        log_info "脚本锁定版本: ${YARN_VERSION}"
        [ "$ver" = "$YARN_VERSION" ] || log_warn "版本漂移：已安装 ${ver} 与脚本锁定 ${YARN_VERSION} 不一致"
        command_exists corepack && log_info "corepack: 可用" || true
    else
        log_info "yarn 未安装（脚本锁定版本 ${YARN_VERSION}）"
    fi
    return 0
}

do_install() {
    require_node
    if current_version >/dev/null 2>&1; then
        log_info "yarn 已安装（$(current_version)），跳过安装"
        return 0
    fi
    local opts
    opts=""
    [ -n "${NPM_REGISTRY:-}" ] && opts="--registry=${NPM_REGISTRY}"
    local node_major
    node_major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
    if command_exists corepack && [ "${node_major:-0}" -ge 16 ]; then
        log_info "通过 corepack 启用 yarn@${YARN_VERSION}"
        if corepack enable yarn >/dev/null 2>&1 \
            && corepack prepare "yarn@${YARN_VERSION}" --activate >/dev/null 2>&1; then
            :
        else
            log_warn "corepack 启用失败，回退 npm 全局安装"
        fi
    fi
    if ! current_version >/dev/null 2>&1; then
        log_info "使用 npm 全局安装 yarn@${YARN_VERSION}"
        if [ -n "$opts" ]; then
            npm install -g "yarn@${YARN_VERSION}" "$opts" >/dev/null 2>&1 \
                || error_exit "npm 安装 yarn 失败"
        else
            npm install -g "yarn@${YARN_VERSION}" >/dev/null 2>&1 \
                || error_exit "npm 安装 yarn 失败"
        fi
    fi
    current_version >/dev/null 2>&1 || error_exit "yarn 安装失败"
    log_info "yarn 可用: $(current_version)"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    if command_exists corepack; then
        corepack disable yarn >/dev/null 2>&1 || true
    fi
    if command_exists npm; then
        npm uninstall -g yarn >/dev/null 2>&1 || true
    fi
    command_exists yarn && error_exit "yarn 仍存在于 $(command -v yarn)" || log_info "已卸载 yarn"
    return 0
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 yarn@${YARN_VERSION}（corepack 优先，回退 npm）" \
        "  --check       只读检查版本与路径" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助"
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
