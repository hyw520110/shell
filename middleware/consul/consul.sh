#!/usr/bin/env bash
#
# 脚本名称: consul.sh
# 功能说明: 安装并管理 Consul（二进制方式），支持启动/停止/状态检查/卸载
# 作者: AI Assistant
# 日期: 2026-04-16
# 版本: 1.0.0
#
# 用法:
#   bash consul.sh install           安装 Consul（默认）
#   bash consul.sh start [--dev]     启动 Consul（dev 模式仅绑定 127.0.0.1）
#   bash consul.sh stop              停止 Consul
#   bash consul.sh status            查看 Consul 状态
#   bash consul.sh --check           仅检查状态（只读）
#   bash consul.sh --uninstall --yes 卸载 Consul 二进制与本地数据目录
#   bash consul.sh --help            显示帮助
#
# 环境变量:
#   CONSUL_VERSION   指定版本（默认 1.20.1）
#   CONSUL_HOME      数据与日志目录（默认 ${HOME}/.consul）
#   CONSUL_CONFIG    非 dev 模式配置文件路径（默认 ${HOME}/.consul/consul.hcl）
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONSUL_VERSION="${CONSUL_VERSION:-1.20.1}"
CONSUL_HOME="${CONSUL_HOME:-${HOME}/.consul}"
CONSUL_DATA_DIR="${CONSUL_HOME}/data"
CONSUL_PID_FILE="${CONSUL_HOME}/consul.pid"
CONSUL_LOG_FILE="${CONSUL_HOME}/consul.log"
CONSUL_CONFIG="${CONSUL_CONFIG:-${CONSUL_HOME}/consul.hcl}"
CONSUL_HTTP_ADDR="127.0.0.1:8500"
CONSUL_DNS_PORT="8600"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

show_usage() {
    cat <<'EOF'
Consul 安装与管理脚本（二进制模式）

用法:
  bash consul.sh [命令] [选项]

命令:
  install               安装 Consul（二进制，默认）
  start [--dev]         启动 Consul（--dev 仅绑定 127.0.0.1）
  stop                  停止 Consul
  status                查看 Consul 状态
  --check               仅检查安装与运行状态（只读）
  --uninstall           卸载 Consul（需同时指定 --yes）
  -h, --help            显示帮助

选项:
  --dev                 以开发模式启动（仅监听 127.0.0.1）
  --yes                 确认执行破坏性操作（与 --uninstall 配合）

环境变量:
  CONSUL_VERSION        指定版本（默认 1.20.1）
  CONSUL_HOME           数据与日志目录（默认 ${HOME}/.consul）
  CONSUL_CONFIG         非 dev 模式配置文件路径（默认 ${HOME}/.consul/consul.hcl）

示例:
  bash consul.sh install
  CONSUL_VERSION=1.20.1 bash consul.sh install
  bash consul.sh start --dev
  bash consul.sh status
  bash consul.sh --check
  bash consul.sh --uninstall --yes
EOF
}

detect_os() {
    local uname_s
    uname_s="$(uname -s)"
    case "$uname_s" in
        Darwin) OS="darwin" ;;
        Linux)  OS="linux" ;;
        *) error_exit "不支持的操作系统: ${uname_s}" ;;
    esac
}

detect_arch() {
    local uname_m
    uname_m="$(uname -m)"
    case "$uname_m" in
        x86_64|amd64) ARCH="amd64" ;;
        arm64|aarch64) ARCH="arm64" ;;
        armv7l|armv6l) ARCH="arm" ;;
        *) error_exit "不支持的 CPU 架构: ${uname_m}" ;;
    esac
}

resolve_install_dir() {
    if [[ -w "/usr/local/bin" ]] || { [[ ! -e "/usr/local/bin/consul" ]] && [[ -d "/usr/local/bin" ]] && [[ -w "/usr/local/bin" ]]; }; then
        INSTALL_DIR="/usr/local/bin"
        return 0
    fi
    if [[ -e "/usr/local/bin/consul" && ! -w "/usr/local/bin/consul" ]]; then
        INSTALL_DIR="${HOME}/.local/bin"
        return 0
    fi
    if [[ -d "/usr/local/bin" && -w "/usr/local/bin" ]]; then
        INSTALL_DIR="/usr/local/bin"
    else
        INSTALL_DIR="${HOME}/.local/bin"
    fi
}

get_installed_version() {
    local bin="$1"
    if [[ -x "$bin" ]]; then
        "$bin" version 2>/dev/null | head -n 1 | sed -n 's/^Consul v\{0,1\}\([0-9][0-9.]*\).*/\1/p'
    fi
}

find_consul_bin() {
    if command_exists consul; then
        command -v consul
        return 0
    fi
    if [[ -x "/usr/local/bin/consul" ]]; then
        echo "/usr/local/bin/consul"
        return 0
    fi
    if [[ -x "${HOME}/.local/bin/consul" ]]; then
        echo "${HOME}/.local/bin/consul"
        return 0
    fi
    return 1
}

check_port_in_use() {
    local port="$1"
    if command_exists ss; then
        ss -tln 2>/dev/null | grep -q ":${port} " && return 0
    elif command_exists netstat; then
        netstat -tln 2>/dev/null | grep -q ":${port} " && return 0
    elif command_exists lsof; then
        lsof -nP -iTCP:"${port}" -sTCP:LISTEN >/dev/null 2>&1 && return 0
    fi
    return 1
}

ensure_download_tool() {
    if command_exists curl; then
        DOWNLOAD_TOOL="curl"
        return 0
    fi
    if command_exists wget; then
        DOWNLOAD_TOOL="wget"
        return 0
    fi
    error_exit "未找到 curl 或 wget，请先安装其中之一"
}

download_file() {
    local url="$1"
    local output="$2"
    if [[ "$DOWNLOAD_TOOL" == "curl" ]]; then
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 10 -o "$output" "$url"
    else
        wget -O "$output" "$url"
    fi
}

ensure_unzip() {
    if ! command_exists unzip; then
        error_exit "未找到 unzip 命令，请先安装 unzip（例如: sudo apt-get install -y unzip 或 sudo yum install -y unzip）"
    fi
}

http_leader_check() {
    if command_exists curl; then
        curl -fsS --max-time 2 "http://${CONSUL_HTTP_ADDR}/v1/status/leader" >/dev/null 2>&1
        return $?
    fi
    if command_exists wget; then
        wget -q -O /dev/null --timeout=2 "http://${CONSUL_HTTP_ADDR}/v1/status/leader"
        return $?
    fi
    return 1
}

is_running() {
    if [[ -f "$CONSUL_PID_FILE" ]]; then
        local pid
        pid="$(cat "$CONSUL_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    if command_exists pgrep; then
        pgrep -f "consul agent" >/dev/null 2>&1 && return 0
    fi
    return 1
}

get_running_pid() {
    if [[ -f "$CONSUL_PID_FILE" ]]; then
        local pid
        pid="$(cat "$CONSUL_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            echo "$pid"
            return 0
        fi
    fi
    if command_exists pgrep; then
        pgrep -f "consul agent" | head -n 1
        return 0
    fi
    return 1
}

do_install() {
    detect_os
    detect_arch
    ensure_download_tool
    ensure_unzip
    resolve_install_dir

    local target_bin="${INSTALL_DIR}/consul"
    local installed_version=""
    installed_version="$(get_installed_version "$target_bin" || true)"

    if [[ -n "$installed_version" && "$installed_version" == "$CONSUL_VERSION" ]]; then
        log_info "Consul 已安装且版本一致（${installed_version}），跳过下载。"
        log_info "安装路径: ${target_bin}"
        return 0
    fi

    if [[ -n "$installed_version" && "$installed_version" != "$CONSUL_VERSION" ]]; then
        log_warn "检测到已安装版本 ${installed_version} 与目标版本 ${CONSUL_VERSION} 不一致，将按目标版本安装。"
    fi

    local tmp_dir
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "${tmp_dir:-}"' EXIT

    local zip_name="consul_${CONSUL_VERSION}_${OS}_${ARCH}.zip"
    local download_url="https://releases.hashicorp.com/consul/${CONSUL_VERSION}/${zip_name}"
    local zip_path="${tmp_dir}/${zip_name}"

    log_info "开始下载 Consul ${CONSUL_VERSION}（${OS}/${ARCH}）..."
    log_info "下载地址: ${download_url}"
    download_file "$download_url" "$zip_path"

    if [[ ! -s "$zip_path" ]]; then
        error_exit "下载文件为空: ${zip_path}"
    fi

    log_info "解压安装包..."
    unzip -o -q "$zip_path" -d "$tmp_dir"

    if [[ ! -f "${tmp_dir}/consul" ]]; then
        error_exit "解压后未找到 consul 二进制文件"
    fi

    mkdir -p "$INSTALL_DIR"
    if [[ -f "$target_bin" ]]; then
        local backup="${target_bin}.bak.$(date '+%Y%m%d%H%M%S')"
        log_info "备份现有二进制到 ${backup}"
        cp "$target_bin" "$backup"
    fi

    if [[ -w "$INSTALL_DIR" ]]; then
        install -m 0755 "${tmp_dir}/consul" "$target_bin"
    else
        error_exit "安装目录 ${INSTALL_DIR} 无写权限，请使用有权限的目录或调整 PATH 到 ${HOME}/.local/bin"
    fi

    log_info "Consul 安装完成。"
    log_info "安装路径: ${target_bin}"
    log_info "版本信息: $("$target_bin" version | head -n 1)"
    if [[ ":${PATH}:" != *":${INSTALL_DIR}:"* ]]; then
        log_warn "${INSTALL_DIR} 不在 PATH 中，请将其加入 PATH 后再使用 consul 命令。"
    fi
}

do_start() {
    local dev_mode="$1"
    local bin
    bin="$(find_consul_bin || true)"
    if [[ -z "$bin" ]]; then
        error_exit "未检测到 Consul，请先执行: bash consul.sh install"
    fi

    if is_running; then
        local pid
        pid="$(get_running_pid || true)"
        log_info "Consul 已在运行中（PID: ${pid:-unknown}），无需重复启动。"
        return 0
    fi

    mkdir -p "$CONSUL_HOME" "$CONSUL_DATA_DIR"

    if [[ "$dev_mode" == "yes" ]]; then
        if check_port_in_use 8500; then
            error_exit "端口 8500 已被占用，无法启动 Consul dev 模式"
        fi
        if check_port_in_use 8600; then
            log_warn "端口 8600 已被占用，Consul DNS 可能无法监听（将继续尝试启动）。"
        fi
        log_info "以 dev 模式启动 Consul（仅绑定 127.0.0.1）..."
        nohup "$bin" agent -dev \
            -client=127.0.0.1 \
            -bind=127.0.0.1 \
            -data-dir="$CONSUL_DATA_DIR" \
            -pid-file="$CONSUL_PID_FILE" \
            >"$CONSUL_LOG_FILE" 2>&1 &
        local new_pid=$!
        echo "$new_pid" > "$CONSUL_PID_FILE"
    else
        if [[ ! -f "$CONSUL_CONFIG" ]]; then
            log_error "非 dev 模式启动需要配置文件，但未找到: ${CONSUL_CONFIG}"
            log_error "请先创建配置文件后重试。示例（${CONSUL_CONFIG}）："
            cat >&2 <<'CFG'
server = true
bootstrap_expect = 1
datacenter = "dc1"
data_dir = "${HOME}/.consul/data"
client_addr = "127.0.0.1"
bind_addr = "127.0.0.1"
ui_config {
  enabled = true
}
CFG
            exit 2
        fi
        if check_port_in_use 8500; then
            error_exit "端口 8500 已被占用，无法启动 Consul"
        fi
        log_info "以配置文件模式启动 Consul..."
        log_info "配置文件: ${CONSUL_CONFIG}"
        nohup "$bin" agent -config-file="$CONSUL_CONFIG" -pid-file="$CONSUL_PID_FILE" >"$CONSUL_LOG_FILE" 2>&1 &
        local new_pid=$!
        echo "$new_pid" > "$CONSUL_PID_FILE"
    fi

    sleep 2
    if is_running; then
        local pid
        pid="$(get_running_pid || true)"
        log_info "Consul 启动成功（PID: ${pid:-unknown}）。"
        log_info "HTTP 地址: http://${CONSUL_HTTP_ADDR}"
        log_info "日志文件: ${CONSUL_LOG_FILE}"
    else
        log_error "Consul 启动后未检测到运行进程，请检查日志: ${CONSUL_LOG_FILE}"
        tail -n 20 "$CONSUL_LOG_FILE" >&2 2>/dev/null || true
        exit 1
    fi
}

do_stop() {
    local bin
    bin="$(find_consul_bin || true)"

    if ! is_running; then
        log_info "Consul 未在运行，无需停止。"
        rm -f "$CONSUL_PID_FILE"
        return 0
    fi

    local pid
    pid="$(get_running_pid || true)"
    log_info "正在停止 Consul（PID: ${pid:-unknown}）..."

    if [[ -n "$bin" ]]; then
        "$bin" leave >/dev/null 2>&1 || true
    fi

    if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
        local i
        for i in 1 2 3 4 5; do
            if ! kill -0 "$pid" 2>/dev/null; then
                break
            fi
            sleep 1
        done
        if kill -0 "$pid" 2>/dev/null; then
            log_warn "进程未在 5 秒内退出，发送 SIGKILL..."
            kill -9 "$pid" 2>/dev/null || true
        fi
    fi

    rm -f "$CONSUL_PID_FILE"
    log_info "Consul 已停止。"
}

do_status() {
    local bin
    bin="$(find_consul_bin || true)"

    if [[ -z "$bin" ]]; then
        log_info "状态: 未安装（未找到 consul 命令）"
        return 0
    fi

    log_info "Consul 二进制: ${bin}"
    log_info "版本: $("$bin" version | head -n 1)"

    if is_running; then
        local pid
        pid="$(get_running_pid || true)"
        log_info "进程状态: 运行中（PID: ${pid:-unknown}）"
    else
        log_info "进程状态: 未运行"
    fi

    if http_leader_check; then
        local leader
        leader="$(curl -fsS --max-time 2 "http://${CONSUL_HTTP_ADDR}/v1/status/leader" 2>/dev/null || wget -q -O - --timeout=2 "http://${CONSUL_HTTP_ADDR}/v1/status/leader" 2>/dev/null || echo "")"
        log_info "HTTP API: 可达（leader: ${leader:-unknown}）"
    else
        log_info "HTTP API: 不可达（http://${CONSUL_HTTP_ADDR}）"
    fi

    if is_running && "$bin" members >/dev/null 2>&1; then
        log_info "集群成员:"
        "$bin" members 2>/dev/null | sed 's/^/  /' >&2 || true
    fi
}

do_check() {
    local bin
    bin="$(find_consul_bin || true)"

    log_info "=== Consul 状态检查（只读） ==="
    log_info "脚本锁定版本: ${CONSUL_VERSION}"
    log_info "数据目录: ${CONSUL_DATA_DIR}"
    log_info "配置文件路径: ${CONSUL_CONFIG}"
    log_info "PID 文件: ${CONSUL_PID_FILE}"
    log_info "日志文件: ${CONSUL_LOG_FILE}"

    if [[ -z "$bin" ]]; then
        log_warn "已安装版本: 未安装"
        log_warn "未检测到 consul 命令。"
    else
        local installed_version
        installed_version="$(get_installed_version "$bin" || true)"
        if [[ -z "$installed_version" ]]; then
            installed_version="未知（无法解析）"
        fi
        log_info "已安装版本: ${installed_version}"
        log_info "二进制路径: ${bin}"
        if [[ "$installed_version" != "$CONSUL_VERSION" && "$installed_version" != "未知（无法解析）" ]]; then
            log_warn "版本漂移: 已安装版本(${installed_version}) 与 脚本锁定版本(${CONSUL_VERSION}) 不一致。"
            log_warn "如需对齐，请执行: CONSUL_VERSION=${CONSUL_VERSION} bash consul.sh install"
        else
            log_info "版本状态: 一致或无法判断"
        fi
    fi

    if is_running; then
        local pid
        pid="$(get_running_pid || true)"
        log_info "进程状态: 运行中（PID: ${pid:-unknown}）"
    else
        log_info "进程状态: 未运行"
    fi

    if check_port_in_use 8500; then
        log_info "端口 8500: 已监听"
    else
        log_info "端口 8500: 未监听"
    fi

    if check_port_in_use 8600; then
        log_info "端口 8600: 已监听"
    else
        log_info "端口 8600: 未监听"
    fi

    if http_leader_check; then
        log_info "HTTP API (127.0.0.1:8500/v1/status/leader): 可达"
    else
        log_info "HTTP API (127.0.0.1:8500/v1/status/leader): 不可达"
    fi

    if [[ -f "$CONSUL_CONFIG" ]]; then
        log_info "配置文件: 存在"
    else
        log_info "配置文件: 不存在（非 dev 模式启动时需要）"
    fi

    log_info "=== 检查完成 ==="
}

do_uninstall() {
    local confirmed="$1"
    if [[ "$confirmed" != "yes" ]]; then
        log_error "卸载会停止 Consul 并删除二进制与数据目录 ${CONSUL_HOME}。"
        log_error "如确认执行，请重新运行: bash consul.sh --uninstall --yes"
        exit 2
    fi

    if is_running; then
        do_stop
    fi

    local removed_any="no"
    local targets="/usr/local/bin/consul ${HOME}/.local/bin/consul"
    local t
    for t in $targets; do
        if [[ -f "$t" ]]; then
            if [[ -w "$t" || -w "$(dirname "$t")" ]]; then
                rm -f "$t"
                log_info "已删除二进制: ${t}"
                removed_any="yes"
            else
                log_warn "无权限删除 ${t}，请手动删除。"
            fi
        fi
    done

    if [[ -d "$CONSUL_HOME" ]]; then
        rm -rf "$CONSUL_HOME"
        log_info "已删除数据目录: ${CONSUL_HOME}"
        removed_any="yes"
    else
        log_info "数据目录不存在，跳过: ${CONSUL_HOME}"
    fi

    if [[ "$removed_any" == "no" ]]; then
        log_info "未发现需要清理的 Consul 文件。"
    fi
    log_info "Consul 卸载完成。"
}

main() {
    local action="install"
    local dev_mode="no"
    local confirm_yes="no"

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
            --dev)
                dev_mode="yes"
                shift
                ;;
            --yes)
                confirm_yes="yes"
                shift
                ;;
            -h|--help)
                show_usage
                exit 0
                ;;
            *)
                log_error "未知参数: $1"
                show_usage >&2
                exit 2
                ;;
        esac
    done

    case "$action" in
        install)   do_install ;;
        start)     do_start "$dev_mode" ;;
        stop)      do_stop ;;
        status)    do_status ;;
        check)     do_check ;;
        uninstall) do_uninstall "$confirm_yes" ;;
        *)         log_error "未知动作: $action"; exit 2 ;;
    esac
}

main "$@"
