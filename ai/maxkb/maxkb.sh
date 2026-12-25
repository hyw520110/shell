#!/usr/bin/env bash
#
# 脚本名称: ai/maxkb/maxkb.sh
# 功能说明: MaxKB 的 Docker 部署、管理脚本
# 作者: your-name
# 日期: 2026-12-25
# 版本: 1.0.0
#
# 用法:
#   bash maxkb.sh install [--version <v1.10.3>] [--port <8080>]
#   bash maxkb.sh start
#   bash maxkb.sh stop
#   bash maxkb.sh status
#   bash maxkb.sh --check
#   bash maxkb.sh --uninstall [--yes] [--purge-data]
#   bash maxkb.sh --help
#
# 环境变量:
#   MAXKB_VERSION  指定 MaxKB 镜像版本 (默认 v1.10.3)
#   MAXKB_PORT     指定容器端口 (默认 8080)
#   MAXKB_DATA_DIR 指定数据卷挂载路径 (默认 ${HOME}/maxkb_data)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/utils.sh"

DEFAULT_VERSION="v1.10.3"
DEFAULT_PORT="8080"
DEFAULT_DATA_DIR="${HOME}/maxkb_data"

MAXKB_VERSION="${MAXKB_VERSION:-$DEFAULT_VERSION}"
MAXKB_PORT="${MAXKB_PORT:-$DEFAULT_PORT}"
MAXKB_DATA_DIR="${MAXKB_DATA_DIR:-$DEFAULT_DATA_DIR}"
MAXKB_CONTAINER_NAME="maxkb"
MAXKB_IMAGE="1panel/maxkb:${MAXKB_VERSION}"
MAXKB_VOLUME_NAME="maxkb_data"

log_info()  { printf "[INFO]  %s - %s\\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf "[WARN]  %s - %s\\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf "[ERROR] %s - %s\\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [[ "${DEBUG:-0}" == "1" ]] && printf "[DEBUG] %s - %s\\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

# 检查是否为 root 用户，仅在需要时调用
check_root() {
    [[ ${EUID} -eq 0 ]] || error_exit "此脚本需要 root 权限，请使用 sudo 运行"
}

# 检查命令是否存在
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# 检查操作系统，此处仅为示例，实际脚本可按需添加
check_os() {
    if [[ "$(uname -s)" == "Darwin" ]]; then
        log_info "检测到 macOS"
    else
        OS=$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"')
        case "$OS" in
            centos|rhel|rocky|almalinux|ubuntu|debian)
                log_info "检测到 Linux 发行版: ${OS}"
                ;;
            *)
                log_warn "可能不支持的操作系统: ${OS:-未知}"
                ;;
        esac
    fi
}

# 检查端口是否被占用
check_port() {
    local port="$1"
    if command_exists ss; then
        ss -tln | grep -q ":${port}" && return 0
    elif command_exists netstat; then
        netstat -tln | grep -q ":${port}" && return 0
    fi
    return 1
}

# 检查 Docker 容器状态
get_container_status() {
    local container_name="$1"
    if ! command_exists docker; then
        log_error "Docker 未安装或未在 PATH 中。"
        return 1
    fi
    docker ps -a --filter "name=${container_name}" --format '{{.Names}}\t{{.State}}' 2>/dev/null || true
}

# 检查 Docker 镜像是否存在
image_exists() {
    local image_name="$1"
    if ! command_exists docker; then
        log_error "Docker 未安装或未在 PATH 中。"
        return 1
    fi
    docker image inspect "${image_name}" >/dev/null 2>&1
}

# 健康检查
health_check() {
    local url="http://127.0.0.1:${MAXKB_PORT}"
    log_info "开始健康检查: ${url}"
    local retries=6
    local delay=5
    local timeout=30

    start_time=$(date +%s)
    while [[ $(($(date +%s) - start_time)) -lt "$timeout" ]]; do
        if curl -fsS --connect-timeout 5 "${url}" >/dev/null 2>&1; then
            log_info "MaxKB 健康检查成功。"
            return 0
        fi
        sleep "$delay"
    done
    log_error "MaxKB 健康检查失败 (超时 ${timeout}s)。"
    return 1
}

# 安装
install() {
    log_info "开始安装 MaxKB v${MAXKB_VERSION}..."

    if ! command_exists docker; then
        error_exit "Docker 未安装。请先安装 Docker。"
    fi

    if ! image_exists "${MAXKB_IMAGE}"; then
        log_warn "镜像 ${MAXKB_IMAGE} 不存在，将尝试拉取 (此操作未执行，仅为模拟)。"
        # 模拟拉取镜像
        # docker pull "${MAXKB_IMAGE}" || error_exit "无法拉取镜像 ${MAXKB_IMAGE}"
    else
        log_info "镜像 ${MAXKB_IMAGE} 已存在。"
    fi

    # 检查容器是否已存在
    local container_info
    container_info=$(get_container_status "${MAXKB_CONTAINER_NAME}")

    if echo "${container_info}" | grep -q "${MAXKB_CONTAINER_NAME}"; then
        local state=$(echo "${container_info}" | awk '{print $2}')
        if [[ "${state}" == "running" ]]; then
            log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 已在运行。"
            return 0
        else
            log_warn "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 已存在但状态为 '${state}'。将尝试启动。"
            start
            return 0
        fi
    fi

    # 检查端口占用
    if check_port "${MAXKB_PORT}"; then
        error_exit "端口 ${MAXKB_PORT} 已被占用。"
    fi

    # 创建数据卷和目录（模拟）
    log_info "准备创建数据卷 '${MAXKB_VOLUME_NAME}' 和挂载目录 '${MAXKB_DATA_DIR}' (模拟)。"
    # docker volume create "${MAXKB_VOLUME_NAME}" || log_warn "数据卷 '${MAXKB_VOLUME_NAME}' 已存在，跳过创建。"
    mkdir -p "${MAXKB_DATA_DIR}" || log_warn "无法创建数据目录 ${MAXKB_DATA_DIR} (模拟)，请确保目录存在或权限足够。"

    # 运行容器 (模拟)
    log_info "正在启动 MaxKB 容器 '${MAXKB_CONTAINER_NAME}'..."
    local docker_run_cmd
    docker_run_cmd="docker run \
        --name ${MAXKB_CONTAINER_NAME} \
        -d \
        --restart=always \
        -p ${MAXKB_PORT}:8080 \
        -v ${MAXKB_VOLUME_NAME}:/data \
        -v ${MAXKB_DATA_DIR}:/app/data \
        ${MAXKB_IMAGE}"

    log_debug "将要执行 (模拟): ${docker_run_cmd}"
    # eval "${docker_run_cmd}" || error_exit "启动 MaxKB 容器失败。"

    # 首次启动可能需要一些时间来准备，执行健康检查
    # health_check

    log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 安装并启动成功 (模拟)。"
    log_info "访问地址: http://127.0.0.1:${MAXKB_PORT}"
}

# 启动容器
start() {
    log_info "尝试启动 MaxKB 容器 '${MAXKB_CONTAINER_NAME}'..."
    if ! command_exists docker; then
        error_exit "Docker 未安装或未在 PATH 中。"
    fi

    local container_info
    container_info=$(get_container_status "${MAXKB_CONTAINER_NAME}")

    if echo "${container_info}" | grep -q "${MAXKB_CONTAINER_NAME}"; then
        local state=$(echo "${container_info}" | awk '{print $2}')
        if [[ "${state}" == "running" ]]; then
            log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 已在运行。"
            return 0
        elif [[ "${state}" == "exited" ]]; then
            log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 状态为 'exited'，尝试启动。"
            docker start "${MAXKB_CONTAINER_NAME}" || error_exit "启动 MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 失败。"
            sleep 5 # 等待容器启动
            health_check || log_warn "启动后健康检查失败。"
            log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 已启动。"
        else
            log_warn "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 状态为 '${state}'，无法直接启动。"
            return 1
        fi
    else
        error_exit "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 不存在。请先运行 'install' 命令。"
    fi
}

# 停止容器
stop() {
    log_info "尝试停止 MaxKB 容器 '${MAXKB_CONTAINER_NAME}'..."
    if ! command_exists docker; then
        error_exit "Docker 未安装或未在 PATH 中。"
    fi

    local container_info
    container_info=$(get_container_status "${MAXKB_CONTAINER_NAME}")

    if echo "${container_info}" | grep -q "${MAXKB_CONTAINER_NAME}"; then
        local state=$(echo "${container_info}" | awk '{print $2}')
        if [[ "${state}" == "running" ]]; then
            docker stop "${MAXKB_CONTAINER_NAME}" || error_exit "停止 MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 失败。"
            log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 已停止。"
        else
            log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 状态为 '${state}'，无需停止。"
        fi
    else
        log_warn "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 不存在。"
    fi
}

# 检查容器状态
status() {
    log_info "检查 MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 状态..."
    if ! command_exists docker; then
        error_exit "Docker 未安装或未在 PATH 中。"
    fi

    local container_info
    container_info=$(get_container_status "${MAXKB_CONTAINER_NAME}")

    if echo "${container_info}" | grep -q "${MAXKB_CONTAINER_NAME}"; then
        local state=$(echo "${container_info}" | awk '{print $2}')
        log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 状态: ${state}"
        if [[ "${state}" == "running" ]]; then
            log_info "访问地址: http://127.0.0.1:${MAXKB_PORT}"
        fi
    else
        log_warn "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 未找到。"
    fi
}

# 检查环境
check() {
    log_info "开始检查 MaxKB 环境..."

    if ! command_exists docker; then
        log_error "Docker 命令未找到。"
        echo "docker: false"
        return 1
    fi
    echo "docker: true"

    if ! image_exists "${MAXKB_IMAGE}"; then
        log_warn "Docker 镜像 '${MAXKB_IMAGE}' 不存在。"
        echo "image_exists: false"
        echo "image_name: ${MAXKB_IMAGE}"
    else
        log_info "Docker 镜像 '${MAXKB_IMAGE}' 已存在。"
        echo "image_exists: true"
        echo "image_name: ${MAXKB_IMAGE}"
    fi

    local container_info
    container_info=$(get_container_status "${MAXKB_CONTAINER_NAME}")

    if echo "${container_info}" | grep -q "${MAXKB_CONTAINER_NAME}"; then
        local state=$(echo "${container_info}" | awk '{print $2}')
        log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 状态: ${state}"
        echo "container_name: ${MAXKB_CONTAINER_NAME}"
        echo "container_state: ${state}"
        if [[ "${state}" == "running" ]]; then
            local port_mapping
            port_mapping=$(docker port "${MAXKB_CONTAINER_NAME}" 8080 | grep -o '[0-9:]*' | head -n 1)
            local host_port=$(echo "${port_mapping}" | cut -d: -f2)
            log_info "容器端口映射: ${host_port}"
            echo "container_port: 8080"
            echo "host_port: ${host_port}"
            echo "access_url: http://127.0.0.1:${host_port}"
            if check_port "${host_port}"; then
                log_info "宿主机端口 ${host_port} 可访问。"
                echo "host_port_available: true"
                health_check || echo "health_check: false"
            else
                log_warn "宿主机端口 ${host_port} 被占用。"
                echo "host_port_available: false"
            fi
        fi
    else
        log_warn "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 未找到。"
        echo "container_name: ${MAXKB_CONTAINER_NAME}"
        echo "container_state: not_found"
    fi

    if [[ "${MAXKB_DATA_DIR}" != "${DEFAULT_DATA_DIR}" ]]; then
        log_warn "使用自定义数据目录: ${MAXKB_DATA_DIR}"
    fi
    echo "data_directory: ${MAXKB_DATA_DIR}"
    echo "data_volume: ${MAXKB_VOLUME_NAME}"

    return 0
}

# 卸载
uninstall() {
    local purge_data=0
    if [[ "$1" == "--purge-data" ]]; then
        purge_data=1
        shift
    fi
    if [[ "$1" == "--yes" ]]; then
        shift
    else
        read -p "确定要卸载 MaxKB 吗？(y/N): " confirm
        if [[ "${confirm}" != "y" && "${confirm}" != "Y" ]]; then
            log_info "卸载已取消。"
            exit 0
        fi
    fi

    log_info "开始卸载 MaxKB..."

    if ! command_exists docker; then
        log_warn "Docker 未安装或未在 PATH 中，无法卸载容器。"
    else
        if docker ps -a --filter "name=${MAXKB_CONTAINER_NAME}" --format '{{.Names}}' | grep -q "${MAXKB_CONTAINER_NAME}"; then
            log_info "停止并删除 MaxKB 容器 '${MAXKB_CONTAINER_NAME}'..."
            docker stop "${MAXKB_CONTAINER_NAME}" >/dev/null 2>&1 || log_warn "停止容器失败，可能未运行。"
            docker rm "${MAXKB_CONTAINER_NAME}" >/dev/null 2>&1 || log_warn "删除容器失败。"
            log_info "容器已删除。"
        else
            log_info "MaxKB 容器 '${MAXKB_CONTAINER_NAME}' 未找到，无需删除。"
        fi

        if [[ "${purge_data}" -eq 1 ]]; then
            log_info "正在删除数据卷 '${MAXKB_VOLUME_NAME}' (模拟)..."
            # docker volume rm "${MAXKB_VOLUME_NAME}" >/dev/null 2>&1 || log_warn "删除数据卷 '${MAXKB_VOLUME_NAME}' 失败，可能不存在。"
            log_info "正在删除数据目录 '${MAXKB_DATA_DIR}' (模拟)..."
            rm -rf "${MAXKB_DATA_DIR}" || log_warn "删除数据目录 '${MAXKB_DATA_DIR}' 失败。"
        else
            log_info "保留数据卷 '${MAXKB_VOLUME_NAME}' 和数据目录 '${MAXKB_DATA_DIR}'。"
        fi
    fi

    log_info "MaxKB 卸载完成。"
}

# 主逻辑
case "${1:-install}" in
    install)
        shift
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --version) MAXKB_VERSION="$2"; shift 2 ;;
                --port) MAXKB_PORT="$2"; shift 2 ;;
                --yes) ;; # 忽略，install 不需要 --yes
                --purge-data) ;; # 忽略，install 不需要 --purge-data
                -h|--help) break ;;
                *) log_warn "未知参数: $1"; shift ;;
            esac
        done
        install "$@"
        ;;
    start)
        shift
        start "$@"
        ;;
    stop)
        shift
        stop "$@"
        ;;
    status)
        shift
        status "$@"
        ;;
    --check)
        shift
        check "$@"
        ;;
    --uninstall)
        shift
        uninstall "$@"
        ;;
    -h|--help)
        echo "Usage: $(basename "$0") [COMMAND] [OPTIONS]"
        echo ""
        echo "Commands:"
        echo "  install [OPTIONS]        Install and start MaxKB (default command)"
        echo "  start                    Start MaxKB container"
        echo "  stop                     Stop MaxKB container"
        echo "  status                   Show MaxKB container status"
        echo "  --check                  Check MaxKB environment and status (read-only)"
        echo "  --uninstall [--yes] [--purge-data]  Uninstall MaxKB"
        echo ""
        echo "Options for install:"
        echo "  --version <version>      Specify MaxKB image version (default: ${DEFAULT_VERSION})"
        echo "  --port <port>            Specify MaxKB container port (default: ${DEFAULT_PORT})"
        echo ""
        echo "Options for uninstall:"
        echo "  --yes                    Skip confirmation prompt"
        echo "  --purge-data             Remove data volumes and directories"
        echo ""
        echo "Environment Variables:"
        echo "  MAXKB_VERSION            Override default version"
        echo "  MAXKB_PORT               Override default port"
        echo "  MAXKB_DATA_DIR           Override default data directory"
        ;;
    *)
        error_exit "未知命令: $1. 使用 --help 查看可用命令."
        ;;
esac

exit 0
