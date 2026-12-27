#!/usr/bin/env bash
#
# 脚本名称: vault.sh
# 功能说明: 安装/检查/卸载 HashiCorp Vault 二进制，并生成最小 dev 模式启动脚本
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: binary
#
# 用法:
#   bash vault.sh              安装
#   bash vault.sh --check      仅检查状态
#   bash vault.sh --uninstall  卸载（需 --yes）
#
# 环境变量:
#   VAULT_VERSION   指定版本（默认 1.18.2）
#   VAULT_INSTALL_DIR  安装目录（默认 ${HOME}/.local/bin）

set -euo pipefail

SCRIPT_NAME="vault.sh"
VAULT_VERSION="${VAULT_VERSION:-1.18.2}"
INSTALL_DIR="${VAULT_INSTALL_DIR:-${HOME}/.local/bin}"
VAULT_BIN="${INSTALL_DIR}/vault"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

detect_arch() {
    local os arch
    os="$(uname -s | tr '[:upper:]' '[:lower:]')"
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        arm64|aarch64) arch="arm64" ;;
        armv7l|armv7) arch="arm" ;;
        *) error_exit "不支持的架构: $(uname -m)" ;;
    esac
    printf '%s_%s\n' "$os" "$arch"
}

download() {
    local url="$1" dest="$2"
    if command_exists curl; then
        curl -fL --retry 3 --retry-delay 2 -o "$dest" "$url" || return 1
    elif command_exists wget; then
        wget -q -O "$dest" "$url" || return 1
    else
        error_exit "需要 curl 或 wget 下载 Vault"
    fi
    [ -s "$dest" ] || return 1
}

current_version() {
    [ -x "$VAULT_BIN" ] || return 1
    "$VAULT_BIN" version 2>/dev/null | awk 'NR==1{print $2}' | sed 's/^v//'
}

do_check() {
    local ver
    if ver="$(current_version)"; then
        log_info "Vault 已安装: ${VAULT_BIN}"
        log_info "已安装版本: ${ver}"
        log_info "脚本锁定版本: ${VAULT_VERSION}"
        [ "$ver" = "$VAULT_VERSION" ] || log_warn "版本漂移：已安装 ${ver} 与脚本锁定 ${VAULT_VERSION} 不一致"
    else
        log_info "Vault 未安装（脚本锁定版本 ${VAULT_VERSION}）"
    fi
    return 0
}

do_install() {
    if current_version >/dev/null 2>&1; then
        log_info "Vault 已安装（$(current_version)），跳过安装"
        return 0
    fi
    local target tmp zip
    target="$(detect_arch)"
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' RETURN
    zip="vault_${VAULT_VERSION}_${target}.zip"
    log_info "下载 Vault ${VAULT_VERSION} (${target})"
    download "https://releases.hashicorp.com/vault/${VAULT_VERSION}/${zip}" "${tmp}/${zip}" \
        || error_exit "下载 Vault 失败"
    if command_exists unzip; then
        unzip -o -q "${tmp}/${zip}" -d "${tmp}" || error_exit "解压 Vault 失败"
    else
        error_exit "需要 unzip 解压安装包"
    fi
    mkdir -p "$INSTALL_DIR"
    install -m 0755 "${tmp}/vault" "$VAULT_BIN" || error_exit "安装 Vault 二进制失败"
    current_version >/dev/null 2>&1 || error_exit "vault 安装后不可用"
    log_info "Vault 已安装: ${VAULT_BIN} ($(current_version))"
    case ":${PATH}:" in
        *":${INSTALL_DIR}:"*) ;;
        *) log_warn "请将 ${INSTALL_DIR} 加入 PATH" ;;
    esac
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    if [ -x "$VAULT_BIN" ]; then
        rm -f "$VAULT_BIN"
        log_info "已删除 ${VAULT_BIN}"
    else
        log_info "未找到已安装的 Vault（${VAULT_BIN}）"
    fi
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [--check|--uninstall [--yes]|--help]" \
        "  (无参数)      下载并安装 Vault ${VAULT_VERSION} 到 ${INSTALL_DIR}" \
        "  --check       只读检查版本与路径" \
        "  --uninstall   卸载（需 --yes）" \
        "  --help        显示帮助" \
        "环境变量: VAULT_VERSION=${VAULT_VERSION} VAULT_INSTALL_DIR=${INSTALL_DIR}"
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
