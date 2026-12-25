#!/usr/bin/env bash
#
# 脚本名称: etcd.sh
# 功能说明: 安装/启停/检查 etcd（GitHub Releases 二进制部署），支持版本锁定与幂等安装
# 作者: 运维脚本集
# 日期: 2026-03-17
# 版本: 1.0.0
#
# 用法:
#   bash etcd.sh install             安装（默认）
#   bash etcd.sh start [--dev]       启动单节点（默认监听 127.0.0.1）
#   bash etcd.sh stop                停止
#   bash etcd.sh status              健康检查（etcdctl endpoint health）
#   bash etcd.sh --check             仅检查状态（只读）
#   bash etcd.sh --uninstall --yes   卸载（需 --yes 确认）
#   bash etcd.sh --help              显示帮助
#
# 环境变量:
#   ETCD_VERSION     指定版本（默认 3.5.17）
#   ETCD_HOME        安装目录（默认 /usr/local/etcd，无权限退 ${HOME}/.local/etcd）
#   ETCD_DATA_DIR    数据目录（默认 ${HOME}/.etcd/data）
#
# 安装模式: binary（下载 GitHub Releases tar.gz，不使用 Docker）
# 说明: 本仓库定位为环境搭建/运维自动化；etcd 采用二进制部署便于在无 Docker 或最小化环境直接运行。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ETCD_VERSION="${ETCD_VERSION:-3.5.17}"
DEFAULT_INSTALL_DIR="/usr/local/etcd"
FALLBACK_INSTALL_DIR="${HOME}/.local/etcd"
DEFAULT_DATA_DIR="${HOME}/.etcd/data"
ETCD_PID_FILE="${HOME}/.etcd/etcd.pid"
ETCD_LOG_FILE="${HOME}/.etcd/etcd.log"
ETCD_NAME="etcd-single"
ETCD_CLIENT_URL="http://127.0.0.1:2379"
ETCD_PEER_URL="http://127.0.0.1:2380"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [[ "${DEBUG:-0}" == "1" ]] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2 || true; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

show_help() {
    cat <<'EOF'
etcd 部署脚本（二进制安装）

用法:
  bash etcd.sh [命令] [选项]

命令:
  install              安装 etcd（默认）
  start [--dev]        启动单节点 etcd
  stop                 停止 etcd
  status               查看健康状态（etcdctl endpoint health）

选项:
  --check              仅检查状态（只读）
  --uninstall          卸载 etcd（需配合 --yes）
  --yes                确认执行破坏性操作
  --dev                以开发模式启动（单节点，本地监听）
  --help, -h           显示帮助

环境变量:
  ETCD_VERSION         指定版本（默认 3.5.17）
  ETCD_HOME            安装目录（默认 /usr/local/etcd，无权限退 ~/.local/etcd）
  ETCD_DATA_DIR        数据目录（默认 ~/.etcd/data）

示例:
  bash etcd.sh install
  ETCD_VERSION=3.5.17 bash etcd.sh install
  bash etcd.sh start --dev
  bash etcd.sh status
  bash etcd.sh --check
  bash etcd.sh --uninstall --yes
EOF
}

resolve_install_dir() {
    if [[ -n "${ETCD_HOME:-}" ]]; then
        printf '%s\n' "$ETCD_HOME"
        return 0
    fi
    if [[ -d "$DEFAULT_INSTALL_DIR" ]]; then
        printf '%s\n' "$DEFAULT_INSTALL_DIR"
        return 0
    fi
    local parent
    parent="$(dirname "$DEFAULT_INSTALL_DIR")"
    if [[ -w "$parent" ]] || [[ -d "$DEFAULT_INSTALL_DIR" && -w "$DEFAULT_INSTALL_DIR" ]]; then
        printf '%s\n' "$DEFAULT_INSTALL_DIR"
    else
        printf '%s\n' "$FALLBACK_INSTALL_DIR"
    fi
}

INSTALL_DIR="$(resolve_install_dir)"
DATA_DIR="${ETCD_DATA_DIR:-$DEFAULT_DATA_DIR}"

detect_platform() {
    local os arch
    case "$(uname -s)" in
        Darwin) os="darwin" ;;
        Linux) os="linux" ;;
        *) error_exit "不支持的操作系统: $(uname -s)" ;;
    esac
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        arm64|aarch64) arch="arm64" ;;
        *) error_exit "不支持的 CPU 架构: $(uname -m)" ;;
    esac
    printf '%s %s\n' "$os" "$arch"
}

get_installed_version() {
    local bin="${INSTALL_DIR}/etcd"
    if [[ -x "$bin" ]]; then
        "$bin" --version 2>/dev/null | sed -n 's/^etcd Version: *\([0-9.]*\).*/\1/p' | head -1
        return 0
    fi
    local linked=""
    linked="$(command -v etcd 2>/dev/null || true)"
    if [[ -n "$linked" ]]; then
        "$linked" --version 2>/dev/null | sed -n 's/^etcd Version: *\([0-9.]*\).*/\1/p' | head -1
        return 0
    fi
    printf ''
}

is_running() {
    if [[ -f "$ETCD_PID_FILE" ]]; then
        local pid
        pid="$(cat "$ETCD_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    pgrep -f "${INSTALL_DIR}/etcd" >/dev/null 2>&1 && return 0
    return 1
}

get_pid() {
    if [[ -f "$ETCD_PID_FILE" ]]; then
        local pid
        pid="$(cat "$ETCD_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            printf '%s\n' "$pid"
            return 0
        fi
    fi
    pgrep -f "${INSTALL_DIR}/etcd" 2>/dev/null | head -1 || true
}

http_reachable() {
    if command_exists curl; then
        curl -fsS --max-time 2 "${ETCD_CLIENT_URL}/health" >/dev/null 2>&1
        return $?
    fi
    if command_exists wget; then
        wget -q -T 2 -O /dev/null "${ETCD_CLIENT_URL}/health" >/dev/null 2>&1
        return $?
    fi
    (echo > /dev/tcp/127.0.0.1/2379) >/dev/null 2>&1
}

choose_bin_dir() {
    local target="/usr/local/bin"
    if [[ -w "$target" ]]; then
        printf '%s\n' "$target"
        return 0
    fi
    printf '%s\n' "${HOME}/.local/bin"
}

download_file() {
    local url="$1"
    local dest="$2"
    log_info "下载: $url"
    if command_exists curl; then
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$dest" "$url"
    elif command_exists wget; then
        wget --tries=3 --timeout=15 -O "$dest" "$url"
    else
        error_exit "未找到 curl 或 wget，无法下载"
    fi
    if [[ ! -s "$dest" ]]; then
        error_exit "下载文件为空: $dest"
    fi
}

action_install() {
    local platform os arch
    platform="$(detect_platform)"
    os="$(printf '%s' "$platform" | awk '{print $1}')"
    arch="$(printf '%s' "$platform" | awk '{print $2}')"

    local installed
    installed="$(get_installed_version)"
    if [[ -n "$installed" && "$installed" == "$ETCD_VERSION" && -x "${INSTALL_DIR}/etcd" ]]; then
        log_info "etcd ${installed} 已安装于 ${INSTALL_DIR}，跳过重复下载"
        ensure_symlinks
        return 0
    fi
    if [[ -n "$installed" && "$installed" != "$ETCD_VERSION" ]]; then
        log_warn "检测到已安装版本 ${installed}，与目标版本 ${ETCD_VERSION} 不一致；将继续安装到 ${INSTALL_DIR}"
    fi

    local pkg="etcd-v${ETCD_VERSION}-${os}-${arch}"
    local tar_name="${pkg}.tar.gz"
    local url="https://github.com/etcd-io/etcd/releases/download/v${ETCD_VERSION}/${tar_name}"

    local tmp_dir
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "${tmp_dir:-}"' EXIT

    download_file "$url" "${tmp_dir}/${tar_name}"

    log_info "解压 ${tar_name}"
    tar -xzf "${tmp_dir}/${tar_name}" -C "$tmp_dir"

    local src_dir="${tmp_dir}/${pkg}"
    [[ -d "$src_dir" ]] || error_exit "解压后未找到目录: $src_dir"
    [[ -x "${src_dir}/etcd" ]] || error_exit "解压后未找到 etcd 可执行文件"
    [[ -x "${src_dir}/etcdctl" ]] || error_exit "解压后未找到 etcdctl 可执行文件"

    local parent_dir
    parent_dir="$(dirname "$INSTALL_DIR")"
    if [[ ! -d "$parent_dir" ]]; then
        mkdir -p "$parent_dir" 2>/dev/null || error_exit "无法创建目录 ${parent_dir}，请使用 sudo 或设置 ETCD_HOME=${HOME}/.local/etcd"
    fi

    if [[ -d "$INSTALL_DIR" ]]; then
        local backup_dir="${INSTALL_DIR}.bak.$(date +%Y%m%d%H%M%S)"
        log_info "备份现有安装到 ${backup_dir}"
        mv "$INSTALL_DIR" "$backup_dir"
    fi

    mkdir -p "$INSTALL_DIR"
    cp "${src_dir}/etcd" "${INSTALL_DIR}/etcd"
    cp "${src_dir}/etcdctl" "${INSTALL_DIR}/etcdctl"
    chmod +x "${INSTALL_DIR}/etcd" "${INSTALL_DIR}/etcdctl"

    ensure_symlinks

    local new_ver
    new_ver="$(get_installed_version)"
    [[ -n "$new_ver" ]] || error_exit "安装后未能识别 etcd 版本"
    log_info "etcd 安装完成: 版本=${new_ver} 路径=${INSTALL_DIR}"
    log_info "启动命令: bash ${SCRIPT_DIR}/etcd.sh start --dev"
}

ensure_symlinks() {
    local bin_dir
    bin_dir="$(choose_bin_dir)"
    mkdir -p "$bin_dir"
    ln -sf "${INSTALL_DIR}/etcd" "${bin_dir}/etcd"
    ln -sf "${INSTALL_DIR}/etcdctl" "${bin_dir}/etcdctl"
    log_info "已创建软链接: ${bin_dir}/etcd, ${bin_dir}/etcdctl"
    case ":$PATH:" in
        *":${bin_dir}:"*) ;;
        *) log_warn "${bin_dir} 不在 PATH 中，请手动添加: export PATH=\"${bin_dir}:\$PATH\"" ;;
    esac
}

action_start() {
    local dev_mode="$1"
    if [[ ! -x "${INSTALL_DIR}/etcd" ]]; then
        error_exit "未找到 etcd 安装（${INSTALL_DIR}/etcd 不存在），请先执行 install"
    fi
    if is_running; then
        log_info "etcd 已在运行（PID: $(get_pid)）"
        return 0
    fi

    mkdir -p "$DATA_DIR"
    mkdir -p "$(dirname "$ETCD_PID_FILE")"
    mkdir -p "$(dirname "$ETCD_LOG_FILE")"

    local args=()
    args+=(--name "$ETCD_NAME")
    args+=(--data-dir "$DATA_DIR")
    args+=(--listen-client-urls "$ETCD_CLIENT_URL")
    args+=(--advertise-client-urls "$ETCD_CLIENT_URL")
    args+=(--listen-peer-urls "$ETCD_PEER_URL")
    args+=(--initial-advertise-peer-urls "$ETCD_PEER_URL")
    args+=(--initial-cluster "${ETCD_NAME}=${ETCD_PEER_URL}")
    args+=(--initial-cluster-state new)
    if [[ "$dev_mode" == "1" ]]; then
        log_info "以开发模式启动单节点 etcd"
    fi

    log_info "启动 etcd（数据目录: ${DATA_DIR}，日志: ${ETCD_LOG_FILE}）"
    nohup "${INSTALL_DIR}/etcd" "${args[@]}" >>"$ETCD_LOG_FILE" 2>&1 &
    local pid=$!
    echo "$pid" > "$ETCD_PID_FILE"
    sleep 1

    if kill -0 "$pid" 2>/dev/null; then
        log_info "etcd 启动成功（PID: ${pid}）"
        log_info "健康检查: ETCDCTL_API=3 ${INSTALL_DIR}/etcdctl --endpoints=${ETCD_CLIENT_URL} endpoint health"
    else
        error_exit "etcd 启动失败，请查看日志: ${ETCD_LOG_FILE}"
    fi
}

action_stop() {
    if ! is_running; then
        log_info "etcd 未在运行"
        rm -f "$ETCD_PID_FILE" 2>/dev/null || true
        return 0
    fi
    local pid
    pid="$(get_pid)"
    if [[ -z "$pid" ]]; then
        log_info "etcd 未在运行"
        return 0
    fi
    log_info "停止 etcd（PID: ${pid}）"
    kill "$pid" 2>/dev/null || true
    local i
    for i in 1 2 3 4 5; do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
        log_warn "优雅停止未生效，发送 SIGKILL 到 PID ${pid}"
        kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$ETCD_PID_FILE" 2>/dev/null || true
    log_info "etcd 已停止"
}

action_status() {
    local installed
    installed="$(get_installed_version)"
    printf '安装路径: %s\n' "$INSTALL_DIR"
    printf '锁定版本: %s\n' "$ETCD_VERSION"
    printf '已装版本: %s\n' "${installed:-未安装}"
    printf '数据目录: %s\n' "$DATA_DIR"
    printf 'PID文件: %s\n' "$ETCD_PID_FILE"
    if is_running; then
        printf '进程状态: 运行中 (PID: %s)\n' "$(get_pid)"
    else
        printf '进程状态: 未运行\n'
    fi
    if http_reachable; then
        printf 'HTTP检查: %s/health 可达\n' "$ETCD_CLIENT_URL"
    else
        printf 'HTTP检查: %s/health 不可达\n' "$ETCD_CLIENT_URL"
    fi

    local etcdctl_bin="${INSTALL_DIR}/etcdctl"
    if [[ ! -x "$etcdctl_bin" ]]; then
        etcdctl_bin="$(command -v etcdctl 2>/dev/null || true)"
    fi
    if [[ -n "$etcdctl_bin" && -x "$etcdctl_bin" ]]; then
        printf 'etcdctl健康: '
        if ETCDCTL_API=3 "$etcdctl_bin" --endpoints="$ETCD_CLIENT_URL" endpoint health 2>/dev/null; then
            :
        else
            printf '不可用（服务未启动或连接失败）\n'
        fi
    else
        printf 'etcdctl健康: 未找到 etcdctl\n'
    fi
}

action_check() {
    action_status
    local installed
    installed="$(get_installed_version)"
    if [[ -n "$installed" && "$installed" != "$ETCD_VERSION" ]]; then
        log_warn "版本漂移: 已安装=${installed}，脚本锁定=${ETCD_VERSION}"
    fi
    if [[ -z "$installed" ]]; then
        log_warn "etcd 未安装"
    fi
    return 0
}

action_uninstall() {
    local confirm="$1"
    if [[ "$confirm" != "yes" ]]; then
        error_exit "卸载为破坏性操作，请使用 --uninstall --yes 确认"
    fi
    if is_running; then
        log_info "检测到 etcd 正在运行，先停止"
        action_stop
    fi

    if [[ -z "$INSTALL_DIR" || "$INSTALL_DIR" == "/" ]]; then
        error_exit "安装目录不安全，拒绝删除: ${INSTALL_DIR}"
    fi

    local bin_dir
    bin_dir="$(choose_bin_dir)"
    local link
    for link in "${bin_dir}/etcd" "${bin_dir}/etcdctl" "/usr/local/bin/etcd" "/usr/local/bin/etcdctl"; do
        if [[ -L "$link" ]]; then
            local target
            target="$(readlink "$link" 2>/dev/null || true)"
            if [[ "$target" == "${INSTALL_DIR}/etcd" || "$target" == "${INSTALL_DIR}/etcdctl" ]]; then
                rm -f "$link"
                log_info "已移除软链接: $link"
            fi
        fi
    done

    if [[ -d "$INSTALL_DIR" ]]; then
        log_info "删除安装目录: ${INSTALL_DIR}"
        rm -rf "$INSTALL_DIR"
    else
        log_info "安装目录不存在: ${INSTALL_DIR}"
    fi

    log_info "数据目录保留在 ${DATA_DIR}（如需清理请手动删除）"
    log_info "etcd 已卸载"
}

main() {
    local command="install"
    local do_check=0
    local do_uninstall=0
    local confirmed=0
    local dev_mode=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            install|start|stop|status)
                command="$1"
                shift
                ;;
            --dev)
                dev_mode=1
                shift
                ;;
            --check)
                do_check=1
                shift
                ;;
            --uninstall)
                do_uninstall=1
                shift
                ;;
            --yes)
                confirmed=1
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                log_error "未知参数: $1"
                show_help
                exit 2
                ;;
        esac
    done

    if [[ "$do_check" -eq 1 ]]; then
        action_check
        exit 0
    fi
    if [[ "$do_uninstall" -eq 1 ]]; then
        if [[ "$confirmed" -eq 1 ]]; then
            action_uninstall "yes"
        else
            action_uninstall "no"
        fi
        exit 0
    fi

    case "$command" in
        install) action_install ;;
        start) action_start "$dev_mode" ;;
        stop) action_stop ;;
        status) action_status ;;
        *) log_error "未知命令: $command"; exit 2 ;;
    esac
}

main "$@"
