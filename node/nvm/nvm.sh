#!/usr/bin/env bash
#
# 脚本名称: nvm.sh
# 功能说明: 安装/检查/卸载 nvm（Node Version Manager），并在 shell 配置中写入加载块
# 作者: ops
# 日期: 2025-12-25
# 版本: 1.0.0
#
# 用法:
#   bash nvm.sh                安装（默认）
#   bash nvm.sh --check        仅检查状态
#   bash nvm.sh --uninstall    卸载（需 --yes）
#
# 环境变量:
#   NVM_DIR       安装目录（默认 ${HOME}/.nvm）
#   NVM_VERSION   指定版本 tag（默认自动取最新 tag）

set -euo pipefail

SCRIPT_NAME="nvm.sh"
NVM_DIR="${NVM_DIR:-${HOME}/.nvm}"
NVM_VERSION="${NVM_VERSION:-}"
NVM_REPO="https://github.com/nvm-sh/nvm.git"
RC_MARK_BEGIN="# >>> nvm (managed by shell) >>>"
RC_MARK_END="# <<< nvm (managed by shell) <<<"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

latest_tag() {
    git ls-remote --tags --refs "$NVM_REPO" 2>/dev/null \
        | awk -F/ '{print $NF}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
        | sort -t. -k1,1n -k2,2n -k3,3n | tail -1
}

installed_version() {
    [ -s "${NVM_DIR}/nvm.sh" ] || return 1
    ( set +u; . "${NVM_DIR}/nvm.sh" >/dev/null 2>&1; nvm --version 2>/dev/null )
}

rc_files() {
    printf '%s\n' "${HOME}/.zshrc" "${HOME}/.bashrc" "${HOME}/.bash_profile"
}

write_rc_block() {
    local rc="$1"
    [ -f "$rc" ] || return 0
    grep -qF "$RC_MARK_BEGIN" "$rc" && { log_info "${rc} 已存在 nvm 加载块，跳过"; return 0; }
    {
        printf '\n%s\n' "$RC_MARK_BEGIN"
        printf 'export NVM_DIR="%s"\n' "$NVM_DIR"
        printf '[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"\n'
        printf '%s\n' "$RC_MARK_END"
    } >> "$rc"
    log_info "已写入加载块: ${rc}"
}

remove_rc_block() {
    local rc="$1" tmp
    [ -f "$rc" ] || return 0
    grep -qF "$RC_MARK_BEGIN" "$rc" || return 0
    cp "$rc" "${rc}.bak.$(date '+%Y%m%d%H%M%S')"
    tmp="$(mktemp)"
    awk -v b="$RC_MARK_BEGIN" -v e="$RC_MARK_END" '
        index($0,b){skip=1;next} index($0,e){skip=0;next} !skip{print}
    ' "$rc" > "$tmp"
    cat "$tmp" > "$rc"
    rm -f "$tmp"
    log_info "已从 ${rc} 移除 nvm 加载块（原文件已备份）"
}

do_check() {
    local ver
    if ver="$(installed_version)"; then
        log_info "nvm 已安装"
        log_info "安装目录: ${NVM_DIR}"
        log_info "版本: ${ver}"
        log_info "nvm 管理的 node: $( ( set +u; . "${NVM_DIR}/nvm.sh" >/dev/null 2>&1; nvm current 2>/dev/null ) || echo '无' )"
        grep -qF "$RC_MARK_BEGIN" "${HOME}/.zshrc" 2>/dev/null \
            && log_info "shell 配置: 已写入加载块" || log_warn "shell 配置: 未写入加载块"
    else
        log_info "nvm 未安装（${NVM_DIR}）"
    fi
    return 0
}

do_install() {
    command_exists git || error_exit "未找到 git，请先安装 git"
    local tag="${NVM_VERSION}"
    if [ -s "${NVM_DIR}/nvm.sh" ]; then
        log_info "nvm 已安装（版本 $(installed_version || echo 未知)），跳过下载"
    else
        [ -n "$tag" ] || tag="$(latest_tag)"
        [ -n "$tag" ] || error_exit "无法获取 nvm 最新版本标签，请设置 NVM_VERSION"
        log_info "安装 nvm ${tag} 到 ${NVM_DIR}"
        mkdir -p "$(dirname "$NVM_DIR")"
        git clone --depth 1 --branch "$tag" "$NVM_REPO" "$NVM_DIR" >/dev/null 2>&1 \
            || error_exit "克隆 nvm 失败: ${NVM_REPO}"
        log_info "nvm ${tag} 安装完成"
    fi
    local rc
    for rc in $(rc_files); do write_rc_block "$rc"; done
    log_info "新开终端或执行 'source ~/.zshrc' 后可用 nvm"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    local rc
    for rc in $(rc_files); do remove_rc_block "$rc"; done
    if [ -d "$NVM_DIR" ]; then
        rm -rf "$NVM_DIR"
        log_info "已删除 ${NVM_DIR}"
    else
        log_info "${NVM_DIR} 不存在，无需删除"
    fi
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      安装 nvm 并写入 shell 加载块" \
        "  --check       只读检查安装状态" \
        "  --uninstall   卸载（需 --yes）" \
        "环境变量: NVM_DIR=${NVM_DIR} NVM_VERSION=${NVM_VERSION:-自动最新}"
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
