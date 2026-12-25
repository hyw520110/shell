#!/usr/bin/env bash
#
# 脚本名称: vault.sh
# 功能说明: 安装/启动/停止/检查 HashiCorp Vault（官方 zip 二进制安装）
# 作者: Shell-X
# 日期: 2026-03-26
# 版本: 1.0.0
#
# 用法:
#   bash vault.sh install           安装 Vault（默认）
#   bash vault.sh start [--dev]     启动 Vault（dev 模式仅本地开发）
#   bash vault.sh stop              停止 Vault
#   bash vault.sh status            查看 Vault 状态
#   bash vault.sh --check           仅检查状态（只读）
#   bash vault.sh --uninstall       卸载 Vault（需 --yes）
#
# 环境变量:
#   VAULT_VERSION   指定版本（默认 1.18.1）
#   INSTALL_DIR     安装目录（默认 /usr/local/bin，无权限时回退 ${HOME}/.local/bin）
#   VAULT_ADDR      Vault 地址（status/start 非 dev 模式使用）
#   VAULT_HOME      运行数据目录（默认 ${HOME}/.vault）
#
# 安装模式: binary

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VAULT_VERSION="${VAULT_VERSION:-1.18.1}"
VAULT_HOME="${VAULT_HOME:-${HOME}/.vault}"
VAULT_PID_FILE="${VAULT_HOME}/vault.pid"
VAULT_LOG_FILE="${VAULT_HOME}/vault.log"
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
HashiCorp Vault 安装/启停/检查脚本

用法:
  bash vault.sh [install] [--dir DIR]   安装 Vault（默认）
  bash vault.sh start [--dev]           启动 Vault
  bash vault.sh stop                    停止 Vault（按 pid 文件）
  bash vault.sh status                  查看 Vault 状态
  bash vault.sh --check                 仅检查状态（只读）
  bash vault.sh --uninstall [--yes]     停止并卸载 Vault 二进制
  bash vault.sh --help                  显示帮助

选项:
  --dir DIR     指定安装目录
  --dev         以开发模式启动（仅本地开发，使用内存存储）
  --yes         卸载时跳过确认
  --check       只读检查
  --uninstall   卸载
  --help, -h    显示帮助

环境变量:
  VAULT_VERSION   版本号，默认 1.18.1
  INSTALL_DIR     安装目录，默认 /usr/local/bin（无权限时回退 ${HOME}/.local/bin）
  VAULT_ADDR      Vault 地址（如 https://127.0.0.1:8200）
  VAULT_HOME      运行数据目录，默认 ${HOME}/.vault

说明:
  - 非 dev 模式启动前需自行配置存储后端与 VAULT_ADDR，本脚本仅负责 nohup 启动并记录 pid。
  - dev 模式会使用固定 root token "root"，仅限本地开发使用，切勿用于生产环境。
  - dev 模式 token 仅在终端打印，不会写入任何配置文件。

示例:
  bash vault.sh install
  VAULT_VERSION=1.18.1 bash vault.sh install --dir "${HOME}/.local/bin"
  bash vault.sh start --dev
  bash vault.sh status
  bash vault.sh --check
  bash vault.sh stop
  bash vault.sh --uninstall --yes
EOF
}

resolve_install_dir() {
    if [[ -n "${INSTALL_DIR:-}" ]]; then
        return 0
    fi
    local default_dir="/usr/local/bin"
    if [[ -d "$default_dir" && -w "$default_dir" ]]; then
        INSTALL_DIR="$default_dir"
    elif [[ -e "$default_dir" && ! -w "$default_dir" ]]; then
        INSTALL_DIR="${HOME}/.local/bin"
        log_warn "/usr/local/bin 无写权限，回退安装目录: ${INSTALL_DIR}"
    else
        # /usr/local/bin 不存在时，优先尝试创建不可行则回退用户目录
        if mkdir -p "$default_dir" 2>/dev/null; then
            INSTALL_DIR="$default_dir"
        else
            INSTALL_DIR="${HOME}/.local/bin"
            log_warn "无法使用 /usr/local/bin，回退安装目录: ${INSTALL_DIR}"
        fi
    fi
}

detect_platform() {
    local os arch
    os="$(uname -s 2>/dev/null || true)"
    arch="$(uname -m 2>/dev/null || true)"

    case "$os" in
        Darwin) OS_NAME="darwin" ;;
        Linux)  OS_NAME="linux" ;;
        *) error_exit "不支持的操作系统: ${os:-未知}" ;;
    esac

    case "$arch" in
        x86_64|amd64) ARCH_NAME="amd64" ;;
        arm64|aarch64) ARCH_NAME="arm64" ;;
        *) error_exit "不支持的 CPU 架构: ${arch:-未知}" ;;
    esac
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

get_installed_version() {
    local bin="$1"
    [[ -x "$bin" ]] || return 1
    local output
    output="$("$bin" version 2>&1 || true)"
    # 典型输出: Vault v1.18.1 (xxx), built ...
    printf '%s\n' "$output" | sed -n 's/.*Vault v\([0-9][0-9.]*\).*/\1/p' | head -n 1
}

find_vault_bin() {
    local bin=""
    if [[ -n "${INSTALL_DIR:-}" && -x "${INSTALL_DIR}/vault" ]]; then
        printf '%s\n' "${INSTALL_DIR}/vault"
        return 0
    fi
    if [[ -x "/usr/local/bin/vault" ]]; then
        printf '%s\n' "/usr/local/bin/vault"
        return 0
    fi
    if [[ -x "${HOME}/.local/bin/vault" ]]; then
        printf '%s\n' "${HOME}/.local/bin/vault"
        return 0
    fi
    if command_exists vault; then
        command -v vault
        return 0
    fi
    return 1
}

pid_is_running() {
    local pid="$1"
    [[ -n "$pid" ]] || return 1
    kill -0 "$pid" 2>/dev/null
}

read_pid() {
    if [[ -f "$VAULT_PID_FILE" ]]; then
        tr -d '[:space:]' < "$VAULT_PID_FILE"
    fi
}

is_vault_running() {
    local pid
    pid="$(read_pid || true)"
    if [[ -n "$pid" ]] && pid_is_running "$pid"; then
        return 0
    fi
    # 兜底：按进程名检测（避免 pid 文件丢失）
    if command_exists pgrep; then
        if pgrep -x vault >/dev/null 2>&1; then
            return 0
        fi
    fi
    return 1
}

do_check() {
    local bin=""
    bin="$(find_vault_bin || true)"

    if [[ -z "$bin" ]]; then
        log_info "vault 未安装"
        log_info "期望安装路径: ${INSTALL_DIR:-/usr/local/bin}/vault（或 ${HOME}/.local/bin/vault）"
        return 0
    fi

    local version
    version="$(get_installed_version "$bin" || true)"
    log_info "vault 已安装"
    printf '[INFO]  %s - 路径: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$bin"
    printf '[INFO]  %s - 版本: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${version:-未知}"
    printf '[INFO]  %s - 目标版本(脚本默认): %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$VAULT_VERSION"

    local pid
    pid="$(read_pid || true)"
    if [[ -n "$pid" ]] && pid_is_running "$pid"; then
        printf '[INFO]  %s - 进程状态: 运行中 (pid=%s)\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$pid"
    elif is_vault_running; then
        printf '[INFO]  %s - 进程状态: 运行中（未找到 pid 文件）\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    else
        printf '[INFO]  %s - 进程状态: 未运行\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    fi

    local addr="${VAULT_ADDR:-未设置}"
    printf '[INFO]  %s - VAULT_ADDR: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$addr"
    printf '[INFO]  %s - PID 文件: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$VAULT_PID_FILE"
    printf '[INFO]  %s - 日志文件: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$VAULT_LOG_FILE"
    return 0
}

do_install() {
    detect_platform
    resolve_install_dir

    local bin="${INSTALL_DIR}/vault"
    if [[ -x "$bin" ]]; then
        local current
        current="$(get_installed_version "$bin" || true)"
        if [[ "$current" == "$VAULT_VERSION" ]]; then
            log_info "vault 已是目标版本 v${VAULT_VERSION}，跳过安装: $bin"
            return 0
        fi
        log_info "检测到已安装版本 ${current:-未知}，将升级/切换到 v${VAULT_VERSION}"
    fi

    command_exists unzip || error_exit "未找到 unzip，请先安装 unzip"

    local asset="vault_${VAULT_VERSION}_${OS_NAME}_${ARCH_NAME}.zip"
    local url="https://releases.hashicorp.com/vault/${VAULT_VERSION}/${asset}"

    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "${TMP_DIR:-}"' EXIT

    local archive="${TMP_DIR}/${asset}"
    log_info "准备安装 vault v${VAULT_VERSION} (${OS_NAME}/${ARCH_NAME})"
    log_info "下载地址: $url"

    if ! download_file "$url" "$archive"; then
        error_exit "下载失败: $url"
    fi

    local size
    size="$(file_size_bytes "$archive")"
    log_info "下载完成，文件大小: ${size} 字节"

    log_info "解压安装包"
    unzip -oq "$archive" -d "${TMP_DIR}/extract"

    local extracted=""
    if [[ -f "${TMP_DIR}/extract/vault" ]]; then
        extracted="${TMP_DIR}/extract/vault"
    else
        extracted="$(find "${TMP_DIR}/extract" -type f -name 'vault' | head -n 1 || true)"
    fi
    [[ -n "$extracted" && -f "$extracted" ]] || error_exit "解压后未找到 vault 二进制"

    mkdir -p "$INSTALL_DIR"
    cp "$extracted" "${bin}.tmp"
    chmod +x "${bin}.tmp"
    mv "${bin}.tmp" "$bin"

    log_info "已安装到: $bin"

    local installed_version
    installed_version="$(get_installed_version "$bin" || true)"
    if [[ -z "$installed_version" ]]; then
        error_exit "安装后版本校验失败，无法执行: $bin version"
    fi
    log_info "安装验证通过，版本: ${installed_version}"

    if [[ ":${PATH}:" != *":${INSTALL_DIR}:"* ]]; then
        log_warn "INSTALL_DIR 不在 PATH 中，请手动添加: export PATH=\"${INSTALL_DIR}:\$PATH\""
    fi

    log_info "vault 安装完成"
}

do_start() {
    local dev_mode="$1"
    local bin=""
    bin="$(find_vault_bin || true)"
    [[ -n "$bin" ]] || error_exit "未找到 vault 二进制，请先执行 install"

    mkdir -p "$VAULT_HOME"

    local pid
    pid="$(read_pid || true)"
    if [[ -n "$pid" ]] && pid_is_running "$pid"; then
        log_info "vault 已在运行中 (pid=${pid})，跳过启动"
        return 0
    fi

    if [[ "$dev_mode" == "true" ]]; then
        log_warn "将以 dev 模式启动 Vault（仅限本地开发，内存存储，数据不持久化）"
        log_warn "dev 模式 root token 将仅在终端打印，不会写入任何配置文件"
        # 启动前确保端口默认 8200 未被占用（dev 默认）
        if command_exists ss && ss -tln 2>/dev/null | grep -q ':8200 '; then
            error_exit "端口 8200 已被占用，无法启动 dev 模式 Vault"
        fi
        nohup "$bin" server -dev -dev-root-token-id="root" >"$VAULT_LOG_FILE" 2>&1 &
        local new_pid=$!
        echo "$new_pid" > "$VAULT_PID_FILE"
        sleep 1
        if ! pid_is_running "$new_pid"; then
            log_error "vault dev 模式启动失败，请查看日志: $VAULT_LOG_FILE"
            tail -n 20 "$VAULT_LOG_FILE" >&2 || true
            exit 1
        fi
        log_info "vault dev 模式已启动 (pid=${new_pid})"
        log_info "VAULT_ADDR=${VAULT_ADDR:-http://127.0.0.1:8200}"
        printf '[INFO]  %s - Root Token (仅本地开发): root\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        log_info "日志文件: $VAULT_LOG_FILE"
        log_info "停止命令: bash $0 stop"
        return 0
    fi

    # 非 dev 模式：仅负责启动，要求用户已配置
    if [[ -z "${VAULT_ADDR:-}" ]]; then
        log_warn "未设置 VAULT_ADDR 环境变量。非 dev 模式通常需要显式设置（例如 export VAULT_ADDR=https://127.0.0.1:8200）"
    fi

    local config_file="${VAULT_CONFIG_FILE:-}"
    local cmd=("$bin" "server")
    if [[ -n "$config_file" ]]; then
        [[ -f "$config_file" ]] || error_exit "指定的配置文件不存在: $config_file"
        cmd+=("-config=$config_file")
    else
        log_info "未指定 VAULT_CONFIG_FILE，将按 vault 默认方式启动（需已在环境/默认路径配置存储后端）"
        log_info "如需指定配置文件: export VAULT_CONFIG_FILE=/path/to/vault.hcl"
    fi

    log_info "启动 vault（非 dev 模式）..."
    nohup "${cmd[@]}" >"$VAULT_LOG_FILE" 2>&1 &
    local new_pid=$!
    echo "$new_pid" > "$VAULT_PID_FILE"
    sleep 1
    if ! pid_is_running "$new_pid"; then
        log_error "vault 启动失败，请查看日志: $VAULT_LOG_FILE"
        tail -n 30 "$VAULT_LOG_FILE" >&2 || true
        exit 1
    fi
    log_info "vault 已启动 (pid=${new_pid})"
    log_info "日志文件: $VAULT_LOG_FILE"
    log_info "可使用以下命令检查状态: VAULT_ADDR=${VAULT_ADDR:-<your-addr>} $bin status"
}

do_stop() {
    local pid
    pid="$(read_pid || true)"

    if [[ -z "$pid" ]]; then
        if is_vault_running; then
            log_warn "未找到 pid 文件，但检测到 vault 进程正在运行；请手动停止以避免误杀"
            log_warn "可手动确认进程: pgrep -a vault"
            return 1
        fi
        log_info "vault 未运行（无 pid 文件）"
        return 0
    fi

    if ! pid_is_running "$pid"; then
        log_info "vault 未运行（pid 文件存在但进程不存在: ${pid}），清理 pid 文件"
        rm -f "$VAULT_PID_FILE"
        return 0
    fi

    log_info "停止 vault (pid=${pid})"
    kill "$pid" 2>/dev/null || true

    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if ! pid_is_running "$pid"; then
            rm -f "$VAULT_PID_FILE"
            log_info "vault 已停止"
            return 0
        fi
        sleep 1
    done

    log_warn "进程未在 10 秒内退出，发送 SIGKILL"
    kill -9 "$pid" 2>/dev/null || true
    rm -f "$VAULT_PID_FILE"
    log_info "vault 已强制停止"
}

do_status() {
    local bin=""
    bin="$(find_vault_bin || true)"
    if [[ -z "$bin" ]]; then
        log_info "vault 未安装"
        return 0
    fi

    local pid
    pid="$(read_pid || true)"
    if [[ -n "$pid" ]] && pid_is_running "$pid"; then
        log_info "vault 进程运行中 (pid=${pid})"
    elif is_vault_running; then
        log_info "vault 进程运行中（无 pid 文件）"
    else
        log_info "vault 未运行"
        return 0
    fi

    # 调用 vault status；未初始化/已封印时 vault status 会返回非 0，这是正常状态信息
    if [[ -z "${VAULT_ADDR:-}" ]]; then
        log_warn "未设置 VAULT_ADDR，尝试使用默认地址 http://127.0.0.1:8200 查询状态"
        VAULT_ADDR="http://127.0.0.1:8200" "$bin" status 2>&1 || true
    else
        "$bin" status 2>&1 || true
    fi
    return 0
}

confirm_uninstall() {
    local yes="$1"
    if [[ "$yes" == "true" ]]; then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        error_exit "非交互环境下卸载需要 --yes 确认"
    fi
    printf '确认卸载 vault（二进制）? [y/N]: ' >&2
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

    # 先尝试停止
    local pid
    pid="$(read_pid || true)"
    if [[ -n "$pid" ]] && pid_is_running "$pid"; then
        log_info "检测到 vault 正在运行，先停止"
        do_stop || true
    fi

    local removed=0
    local candidates=""
    if [[ -n "${INSTALL_DIR:-}" ]]; then
        candidates="${INSTALL_DIR}/vault"
    fi
    candidates="${candidates} /usr/local/bin/vault ${HOME}/.local/bin/vault"

    local p
    for p in $candidates; do
        if [[ -f "$p" ]]; then
            rm -f "$p"
            log_info "已删除二进制: $p"
            removed=1
        fi
    done

    # 清理 pid 文件（不删除 VAULT_HOME 数据目录，避免误删用户数据）
    if [[ -f "$VAULT_PID_FILE" ]]; then
        rm -f "$VAULT_PID_FILE"
        log_info "已删除 pid 文件: $VAULT_PID_FILE"
    fi

    if [[ "$removed" -eq 0 ]]; then
        log_info "未发现 vault 二进制文件"
    fi
    log_info "vault 卸载完成（未删除 ${VAULT_HOME}，如需清理请手动删除）"
}

main() {
    local action="install"
    local yes="false"
    local dev_mode="false"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            install)
                action="install"
                shift
                ;;
            start)
                action="start"
                shift
                ;;
            stop)
                action="stop"
                shift
                ;;
            status)
                action="status"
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
            --dev)
                dev_mode="true"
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
        start) do_start "$dev_mode" ;;
        stop) do_stop ;;
        status) do_status ;;
        uninstall) do_uninstall "$yes" ;;
        *) error_exit "不支持的操作: $action" ;;
    esac
}

main "$@"
