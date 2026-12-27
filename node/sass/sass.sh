#!/usr/bin/env bash
#
# 脚本名称: sass.sh
# 功能说明: 安装/检查/卸载 Dart Sass（npm 全局安装）
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: package
#
# 用法:
#   bash sass.sh               安装
#   bash sass.sh --check       仅检查状态
#   bash sass.sh --uninstall   卸载（需 --yes）
#
# 环境变量:
#   SASS_VERSION    指定版本（默认 1.83.0）
#   NPM_REGISTRY    可选 npm 镜像地址

set -euo pipefail

SCRIPT_NAME="sass.sh"
SASS_VERSION="${SASS_VERSION:-1.83.0}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

current_version() {
    command_exists sass || return 1
    sass --version 2>/dev/null | head -1
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "Sass 已安装: $(command -v sass)"
        log_info "已安装版本: ${ver}"
        log_info "脚本锁定版本: ${SASS_VERSION}"
        [ "$ver" = "$SASS_VERSION" ] || log_warn "版本漂移：已安装 ${ver} 与脚本锁定 ${SASS_VERSION} 不一致"
    else
        log_info "Sass 未安装（脚本锁定版本 ${SASS_VERSION}）"
    fi
    return 0
}

do_install() {
    command_exists node || error_exit "未找到 node，请先安装 Node.js（bash node/node.sh）"
    command_exists npm || error_exit "未找到 npm，请先安装 Node.js（含 npm）"
    if current_version >/dev/null 2>&1; then
        log_info "Sass 已安装（$(current_version)），跳过安装"
        return 0
    fi
    log_info "npm 全局安装 sass@${SASS_VERSION}"
    if [ -n "${NPM_REGISTRY:-}" ]; then
        npm install -g "sass@${SASS_VERSION}" --registry="${NPM_REGISTRY}" >/dev/null 2>&1 \
            || error_exit "npm 安装 sass 失败"
    else
        npm install -g "sass@${SASS_VERSION}" >/dev/null 2>&1 \
            || error_exit "npm 安装 sass 失败"
    fi
    current_version >/dev/null 2>&1 || error_exit "sass 安装后不可用，请检查 PATH"
    log_info "Sass 可用: $(current_version)"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    command_exists npm || error_exit "未找到 npm，无法卸载"
    npm uninstall -g sass >/dev/null 2>&1 || true
    command_exists sass && error_exit "sass 仍存在于 $(command -v sass)" || log_info "已卸载 Sass"
    return 0
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 sass@${SASS_VERSION}" \
        "  --check       只读检查版本与路径" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助" \
        "环境变量: SASS_VERSION=${SASS_VERSION} NPM_REGISTRY=${NPM_REGISTRY:-}"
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
