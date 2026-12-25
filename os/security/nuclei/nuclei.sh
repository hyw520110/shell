#!/usr/bin/env bash
#
# 脚本名称: nuclei.sh
# 功能说明: 安装/检查/卸载 ProjectDiscovery Nuclei（二进制安装），并可更新模板
# 作者: Shell-X
# 日期: 2026-03-26
# 版本: 1.0.0
#
# 用法:
#   bash nuclei.sh install        安装 Nuclei（默认）
#   bash nuclei.sh --check        仅检查状态
#   bash nuclei.sh --uninstall    卸载 Nuclei（需 --yes）
#   bash nuclei.sh --help         显示帮助
#
# 环境变量:
#   NUCLEI_VERSION   指定版本（默认 3.3.7，不带 v 前缀）
#   INSTALL_DIR      安装目录（默认 ${HOME}/.local/bin）
#   NUCLEI_TEMPLATES_DIR  模板目录（默认 ${HOME}/nuclei-templates）
#
# 安装模式: binary

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NUCLEI_VERSION="${NUCLEI_VERSION:-3.3.7}"
INSTALL_DIR="${INSTALL_DIR:-${HOME}/.local/bin}"
NUCLEI_TEMPLATES_DIR="${NUCLEI_TEMPLATES_DIR:-${HOME}/nuclei-templates}"
DOWNLOAD_RETRIES="${DOWNLOAD_RETRIES:-3}"
MIN_FILE_SIZE_BYTES=1048576

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [[ "${DEBUG:-0}" == "1" ]] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

show_help() {
    cat <<'EOF'
Nuclei 安装/检查/卸载脚本

用法:
  bash nuclei.sh [install] [--dir DIR]   安装 Nuclei（默认）
  bash nuclei.sh --check                  仅检查状态（只读）
  bash nuclei.sh --uninstall [--yes]      卸载 Nuclei 与模板目录
  bash nuclei.sh --help                   显示帮助

选项:
  --dir DIR     指定安装目录（默认 ${HOME}/.local/bin）
  --yes         卸载时跳过确认（非交互场景可用）
  --check       只读检查
  --uninstall   卸载
  --help, -h    显示帮助

环境变量:
  NUCLEI_VERSION        版本号，默认 3.3.7（不带 v 前缀）
  INSTALL_DIR           安装目录，默认 ${HOME}/.local/bin
  NUCLEI_TEMPLATES_DIR  模板目录，默认 ${HOME}/nuclei-templates
  DOWNLOAD_RETRIES      下载重试次数，默认 3

示例:
  bash nuclei.sh
  NUCLEI_VERSION=3.3.7 bash nuclei.sh install --dir "${HOME}/.local/bin"
  bash nuclei.sh --check
  bash nuclei.sh --uninstall --yes
EOF
}

detect_platform() {
    local os arch
    os="$(uname -s 2>/dev/null || true)"
    arch="$(uname -m 2>/dev/null || true)"

    case "$os" in
        Darwin) OS_NAME="macOS" ;;
        Linux)  OS_NAME="linux" ;;
        *) error_exit "不支持的操作系统: ${os:-未知}" ;;
    esac

    case "$arch" in
        x86_64|amd64) ARCH_NAME="amd64" ;;
        arm64|aarch64) ARCH_NAME="arm64" ;;
        *) error_exit "不支持的 CPU 架构: ${arch:-未知}" ;;
    esac
}

get_installed_version() {
    local bin="$1"
    [[ -x "$bin" ]] || return 1
    local output
    output="$("$bin" -version 2>&1 || true)"
    # 典型输出: [INF] Nuclei Engine Version: v3.3.7 或 Current Version: 3.3.7
    printf '%s\n' "$output" | sed -n 's/.*Version:[[:space:]]*v\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -n 1
}

file_size_bytes() {
    local file="$1"
    if stat -f%z "$file" >/dev/null 2>&1; then
        stat -f%z "$file"
    else
        stat -c%s "$file"
    fi
}

download_file() {
    local url="$1" dest="$2"
    local tmp="${dest}.tmp"
    rm -f "$tmp"

    if command_exists curl; then
        log_info "使用 curl 下载: $url"
        curl -fL --retry "$DOWNLOAD_RETRIES" --connect-timeout 15 --max-time 300 -o "$tmp" "$url" || {
            rm -f "$tmp"
            return 1
        }
    elif command_exists wget; then
        log_info "使用 wget 下载: $url"
        wget -O "$tmp" --tries="$DOWNLOAD_RETRIES" --timeout=30 "$url" || {
            rm -f "$tmp"
            return 1
        }
    else
        error_exit "未找到 curl 或 wget，无法下载"
    fi

    if [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"
        return 1
    fi

    local size
    size="$(file_size_bytes "$tmp")"
    if [[ "$size" -lt "$MIN_FILE_SIZE_BYTES" ]]; then
        rm -f "$tmp"
        log_error "下载文件过小(${size} 字节)，疑似下载失败: $url"
        return 1
    fi

    mv "$tmp" "$dest"
}

do_check() {
    local bin="${INSTALL_DIR}/nuclei"
    local found=""
    local version=""

    if [[ -x "$bin" ]]; then
        found="$bin"
    elif command_exists nuclei; then
        found="$(command -v nuclei)"
    fi

    if [[ -z "$found" ]]; then
        log_info "nuclei 未安装"
        log_info "期望安装路径: ${INSTALL_DIR}/nuclei"
        return 0
    fi

    version="$(get_installed_version "$found" || true)"
    log_info "nuclei 已安装"
    printf '[INFO]  %s - 路径: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$found"
    printf '[INFO]  %s - 版本: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${version:-未知}"
    printf '[INFO]  %s - 目标版本(脚本默认): %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$NUCLEI_VERSION"

    if [[ -d "$NUCLEI_TEMPLATES_DIR" ]]; then
        local count="未知"
        if command_exists find; then
            count="$(find "$NUCLEI_TEMPLATES_DIR" -type f -name '*.yaml' 2>/dev/null | wc -l | tr -d ' ' || echo "未知")"
        fi
        printf '[INFO]  %s - 模板目录: %s (存在, yaml文件数: %s)\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$NUCLEI_TEMPLATES_DIR" "$count"
    else
        printf '[INFO]  %s - 模板目录: %s (不存在)\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$NUCLEI_TEMPLATES_DIR"
    fi
    return 0
}

do_install() {
    detect_platform

    local bin="${INSTALL_DIR}/nuclei"
    if [[ -x "$bin" ]]; then
        local current
        current="$(get_installed_version "$bin" || true)"
        if [[ "$current" == "$NUCLEI_VERSION" ]]; then
            log_info "nuclei 已是目标版本 v${NUCLEI_VERSION}，跳过安装: $bin"
            return 0
        fi
        log_info "检测到已安装版本 ${current:-未知}，将升级/切换到 v${NUCLEI_VERSION}"
    fi

    command_exists unzip || error_exit "未找到 unzip，请先安装 unzip"

    local asset="nuclei_${NUCLEI_VERSION}_${OS_NAME}_${ARCH_NAME}.zip"
    local url="https://github.com/projectdiscovery/nuclei/releases/download/v${NUCLEI_VERSION}/${asset}"

    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "${TMP_DIR:-}"' EXIT

    local archive="${TMP_DIR}/${asset}"
    log_info "准备安装 nuclei v${NUCLEI_VERSION} (${OS_NAME}/${ARCH_NAME})"
    log_info "下载地址: $url"

    if ! download_file "$url" "$archive"; then
        # 回退尝试 wget 已在 download_file 内处理；这里再给出明确错误
        error_exit "下载失败: $url"
    fi

    local size
    size="$(file_size_bytes "$archive")"
    log_info "下载完成，文件大小: ${size} 字节"

    log_info "解压安装包"
    unzip -oq "$archive" -d "${TMP_DIR}/extract"

    local extracted=""
    if [[ -f "${TMP_DIR}/extract/nuclei" ]]; then
        extracted="${TMP_DIR}/extract/nuclei"
    else
        extracted="$(find "${TMP_DIR}/extract" -type f -name 'nuclei' | head -n 1 || true)"
    fi
    [[ -n "$extracted" && -f "$extracted" ]] || error_exit "解压后未找到 nuclei 二进制"

    mkdir -p "$INSTALL_DIR"
    cp "$extracted" "${bin}.tmp"
    chmod +x "${bin}.tmp"
    mv "${bin}.tmp" "$bin"

    log_info "已安装到: $bin"

    local installed_version
    installed_version="$(get_installed_version "$bin" || true)"
    if [[ -z "$installed_version" ]]; then
        error_exit "安装后版本校验失败，无法执行: $bin -version"
    fi
    log_info "安装验证通过，版本: ${installed_version}"

    # 更新模板：失败只告警不中断
    log_info "尝试更新 nuclei 模板（失败仅告警）"
    if "$bin" -update-templates -duc >/dev/null 2>&1; then
        log_info "模板更新完成"
    else
        log_warn "模板更新失败，可稍后手动执行: $bin -update-templates"
    fi

    if [[ ":${PATH}:" != *":${INSTALL_DIR}:"* ]]; then
        log_warn "INSTALL_DIR 不在 PATH 中，请手动添加: export PATH=\"${INSTALL_DIR}:\$PATH\""
    fi

    log_info "nuclei 安装完成"
}

confirm_uninstall() {
    local yes="$1"
    if [[ "$yes" == "true" ]]; then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        error_exit "非交互环境下卸载需要 --yes 确认"
    fi
    printf '确认卸载 nuclei（二进制与模板目录）? [y/N]: ' >&2
    local answer
    read -r answer || true
    case "$answer" in
        y|Y|yes|YES) return 0 ;;
        *) log_info "已取消卸载"; exit 0 ;;
    esac
}

do_uninstall() {
    local yes="$1"
    confirm_uninstall "$yes"

    local bin="${INSTALL_DIR}/nuclei"
    local removed=0

    if [[ -f "$bin" ]]; then
        rm -f "$bin"
        log_info "已删除二进制: $bin"
        removed=1
    else
        log_warn "未找到二进制: $bin"
    fi

    if [[ -d "$NUCLEI_TEMPLATES_DIR" ]]; then
        rm -rf "$NUCLEI_TEMPLATES_DIR"
        log_info "已删除模板目录: $NUCLEI_TEMPLATES_DIR"
        removed=1
    else
        log_warn "未找到模板目录: $NUCLEI_TEMPLATES_DIR"
    fi

    if [[ "$removed" -eq 0 ]]; then
        log_info "未发现需要清理的 nuclei 文件"
    else
        log_info "nuclei 卸载完成"
    fi
}

main() {
    local action="install"
    local yes="false"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            install)
                action="install"
                shift
                ;;
            --check)
                action="check"
                shift
                ;;
            --uninstall)
                action="uninstall"
                shift
                ;;
            --yes)
                yes="true"
                shift
                ;;
            --dir)
                [[ $# -ge 2 ]] || error_exit "--dir 需要参数"
                INSTALL_DIR="$2"
                shift 2
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                error_exit "未知参数: $1（使用 --help 查看用法）"
                ;;
        esac
    done

    case "$action" in
        check) do_check ;;
        install) do_install ;;
        uninstall) do_uninstall "$yes" ;;
        *) error_exit "不支持的操作: $action" ;;
    esac
}

main "$@"
