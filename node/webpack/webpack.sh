#!/usr/bin/env bash
#
# 脚本名称: webpack.sh
# 功能说明: 安装/检查/卸载 Webpack CLI（npm 全局安装）
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash webpack.sh               安装
#   bash webpack.sh --check       仅检查状态
#   bash webpack.sh --uninstall   卸载（需 --yes）
#
# 环境变量:
#   WEBPACK_VERSION     指定 webpack 版本（默认 5.97.1）
#   WEBPACK_CLI_VERSION 指定 webpack-cli 版本（默认 6.0.1）
#   NPM_REGISTRY        可选 npm 镜像地址

set -euo pipefail

SCRIPT_NAME="webpack.sh"
WEBPACK_VERSION="${WEBPACK_VERSION:-5.97.1}"
WEBPACK_CLI_VERSION="${WEBPACK_CLI_VERSION:-6.0.1}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

current_version() {
    command_exists webpack || return 1
    webpack --version 2>/dev/null | awk '/webpack:/{print $2; exit}'
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "webpack 已安装: $(command -v webpack)"
        log_info "已安装版本: ${ver}"
        log_info "脚本锁定版本: ${WEBPACK_VERSION}（webpack-cli ${WEBPACK_CLI_VERSION}）"
        [ "$ver" = "$WEBPACK_VERSION" ] || log_warn "版本漂移：已安装 ${ver} 与脚本锁定 ${WEBPACK_VERSION} 不一致"
    else
        log_info "webpack 未安装（脚本锁定版本 ${WEBPACK_VERSION}）"
    fi
    return 0
}

do_install() {
    command_exists node || error_exit "未找到 node，请先安装 Node.js（bash node/node.sh）"
    command_exists npm || error_exit "未找到 npm，请先安装 Node.js（含 npm）"
    if current_version >/dev/null 2>&1; then
        log_info "webpack 已安装（$(current_version)），跳过安装"
        return 0
    fi
    log_info "npm 全局安装 webpack@${WEBPACK_VERSION} webpack-cli@${WEBPACK_CLI_VERSION}"
    if [ -n "${NPM_REGISTRY:-}" ]; then
        npm install -g "webpack@${WEBPACK_VERSION}" "webpack-cli@${WEBPACK_CLI_VERSION}" \
            --registry="${NPM_REGISTRY}" >/dev/null 2>&1 || error_exit "npm 安装 webpack 失败"
    else
        npm install -g "webpack@${WEBPACK_VERSION}" "webpack-cli@${WEBPACK_CLI_VERSION}" >/dev/null 2>&1 \
            || error_exit "npm 安装 webpack 失败"
    fi
    current_version >/dev/null 2>&1 || error_exit "webpack 安装后不可用，请检查 PATH"
    log_info "webpack 可用: $(current_version)"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    command_exists npm || error_exit "未找到 npm，无法卸载"
    npm uninstall -g webpack webpack-cli >/dev/null 2>&1 || true
    command_exists webpack && error_exit "webpack 仍存在于 $(command -v webpack)" || log_info "已卸载 webpack"
    return 0
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 webpack@${WEBPACK_VERSION} + webpack-cli@${WEBPACK_CLI_VERSION}" \
        "  --check       只读检查版本与路径" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助" \
        "环境变量: WEBPACK_VERSION=${WEBPACK_VERSION} WEBPACK_CLI_VERSION=${WEBPACK_CLI_VERSION} NPM_REGISTRY=${NPM_REGISTRY:-}"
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
