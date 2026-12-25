#!/usr/bin/env bash
#
# 脚本名称: qdrant.sh
# 功能说明: 使用 Docker 部署 Qdrant 向量数据库，提供安装/启停/状态检查/卸载能力
# 作者: AI Assistant
# 日期: 2026-04-16
# 版本: 1.0.0
#
# 用法:
#   bash qdrant.sh install              安装并启动（默认）
#   bash qdrant.sh start                启动已存在的容器
#   bash qdrant.sh stop                 停止容器
#   bash qdrant.sh status               查看状态与 collections 数量
#   bash qdrant.sh --check              仅检查状态（只读）
#   bash qdrant.sh --uninstall --yes    停止并删除容器与数据卷（数据会丢失）
#
# 环境变量:
#   QDRANT_VERSION      镜像版本标签（默认 v1.12.4）
#   QDRANT_HTTP_PORT    HTTP 端口（默认 6333）
#   QDRANT_GRPC_PORT    gRPC 端口（默认 6334）
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QDRANT_VERSION="${QDRANT_VERSION:-v1.12.4}"
QDRANT_HTTP_PORT="${QDRANT_HTTP_PORT:-6333}"
QDRANT_GRPC_PORT="${QDRANT_GRPC_PORT:-6334}"
CONTAINER_NAME="qdrant"
VOLUME_NAME="qdrant_storage"
IMAGE_NAME="qdrant/qdrant:${QDRANT_VERSION}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [[ "${DEBUG:-0}" == "1" ]] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

show_usage() {
    cat <<'EOF'
Qdrant 一键部署脚本（Docker 模式）

用法:
  bash qdrant.sh [命令] [选项]

命令:
  install               安装并启动 Qdrant（默认）
  start                 启动已存在的容器
  stop                  停止容器
  status                查看容器状态与 collections 数量
  --check               仅检查状态（只读，等同于 status 但不启动）
  --uninstall           停止并删除容器与数据卷（需同时指定 --yes）
  -h, --help            显示帮助

选项:
  --yes                 确认执行破坏性操作（与 --uninstall 配合）

环境变量:
  QDRANT_VERSION        镜像版本标签（默认 v1.12.4）
  QDRANT_HTTP_PORT      HTTP 端口（默认 6333）
  QDRANT_GRPC_PORT      gRPC 端口（默认 6334）

示例:
  bash qdrant.sh
  QDRANT_VERSION=v1.12.4 QDRANT_HTTP_PORT=16333 bash qdrant.sh install
  bash qdrant.sh status
  bash qdrant.sh --check
  bash qdrant.sh --uninstall --yes
EOF
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

check_docker() {
    if ! command_exists docker; then
        log_error "未检测到 docker 命令。请先安装 Docker（https://docs.docker.com/get-docker/）后重试。"
        return 1
    fi
    if ! docker info >/dev/null 2>&1; then
        log_error "Docker daemon 未运行或当前用户无权限访问 Docker。请启动 Docker 服务并确认当前用户在 docker 组中。"
        return 1
    fi
    return 0
}

check_port() {
    local port="$1"
    if [[ -z "$port" ]]; then
        return 0
    fi
    if command_exists ss; then
        if ss -tln 2>/dev/null | grep -q ":${port} "; then
            error_exit "端口 ${port} 已被占用，请检查后重试"
        fi
    elif command_exists netstat; then
        if netstat -tln 2>/dev/null | grep -q ":${port} "; then
            error_exit "端口 ${port} 已被占用，请检查后重试"
        fi
    fi
    return 0
}

container_exists() {
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq "$CONTAINER_NAME"
}

container_running() {
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "$CONTAINER_NAME"
}

volume_exists() {
    docker volume ls --format '{{.Name}}' 2>/dev/null | grep -Fxq "$VOLUME_NAME"
}

get_collections_count() {
    local url="http://127.0.0.1:${QDRANT_HTTP_PORT}/collections"
    local response
    response="$(curl -sS --max-time 5 "$url" 2>/dev/null || true)"
    if [[ -z "$response" ]]; then
        printf 'unknown'
        return 0
    fi
    # 优先用 jq 解析，缺失时粗略统计响应中的集合名称项
    if command_exists jq; then
        local count
        count="$(printf '%s' "$response" | jq -r '.result.collections | length' 2>/dev/null || true)"
        if [[ -n "$count" && "$count" != "null" ]]; then
            printf '%s' "$count"
            return 0
        fi
    fi
    local count
    count="$(printf '%s' "$response" | grep -o '"name"' 2>/dev/null | wc -l | tr -d ' ')"
    if [[ -n "$count" ]]; then
        printf '%s' "$count"
        return 0
    fi
    printf 'unknown'
}

wait_for_health() {
    local timeout_seconds=30
    local elapsed=0
    local url="http://127.0.0.1:${QDRANT_HTTP_PORT}/healthz"
    log_info "等待 Qdrant 健康检查通过（${url}，超时 ${timeout_seconds}s）..."
    while [[ "$elapsed" -lt "$timeout_seconds" ]]; do
        if curl -fsS --max-time 2 "$url" >/dev/null 2>&1; then
            log_info "Qdrant 健康检查通过。"
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    log_error "Qdrant 在 ${timeout_seconds}s 内未通过健康检查，请执行: docker logs ${CONTAINER_NAME}"
    return 1
}

do_check() {
    local docker_ready="no"
    local container_state="not_found"
    local volume_state="not_found"
    local image_state="unknown"
    local health_state="unknown"
    local collections_count="unknown"

    if command_exists docker && docker info >/dev/null 2>&1; then
        docker_ready="yes"
        if container_exists; then
            container_state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
            image_state="$(docker inspect -f '{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
        fi
        if volume_exists; then
            volume_state="exists"
        fi
        if [[ "$container_state" == "running" ]]; then
            if curl -fsS --max-time 2 "http://127.0.0.1:${QDRANT_HTTP_PORT}/healthz" >/dev/null 2>&1; then
                health_state="healthy"
            else
                health_state="unhealthy"
            fi
            collections_count="$(get_collections_count)"
        fi
    else
        if ! command_exists docker; then
            log_warn "docker 命令不存在，无法检查容器状态"
        else
            log_warn "Docker daemon 未就绪，无法检查容器状态"
        fi
    fi

    log_info "检查结果："
    printf '  docker_ready=%s\n' "$docker_ready" >&2
    printf '  container=%s state=%s\n' "$CONTAINER_NAME" "$container_state" >&2
    printf '  volume=%s state=%s\n' "$VOLUME_NAME" "$volume_state" >&2
    printf '  image=%s (actual=%s)\n' "$IMAGE_NAME" "$image_state" >&2
    printf '  http_port=%s grpc_port=%s\n' "$QDRANT_HTTP_PORT" "$QDRANT_GRPC_PORT" >&2
    printf '  health=%s\n' "$health_state" >&2
    printf '  collections_count=%s\n' "$collections_count" >&2

    if [[ "$image_state" != "unknown" && "$image_state" != "$IMAGE_NAME" ]]; then
        log_warn "版本漂移：当前容器镜像 ${image_state}，脚本锁定版本 ${IMAGE_NAME}"
    fi

    if [[ "$docker_ready" == "yes" && "$container_state" == "running" ]]; then
        log_info "HTTP 地址: http://127.0.0.1:${QDRANT_HTTP_PORT}"
        log_info "gRPC 地址: 127.0.0.1:${QDRANT_GRPC_PORT}"
    fi

    return 0
}

do_install() {
    check_docker || exit 1

    if container_running; then
        log_info "Qdrant 已安装且正在运行（容器: ${CONTAINER_NAME}），无需重复安装。"
        log_info "HTTP 地址: http://127.0.0.1:${QDRANT_HTTP_PORT}"
        log_info "gRPC 地址: 127.0.0.1:${QDRANT_GRPC_PORT}"
        return 0
    fi

    if container_exists; then
        log_info "检测到已存在的 Qdrant 容器（未运行），按现有状态启动，不重建..."
        docker start "$CONTAINER_NAME" >/dev/null
        wait_for_health
        log_info "Qdrant 已启动。"
        log_info "HTTP 地址: http://127.0.0.1:${QDRANT_HTTP_PORT}"
        return 0
    fi

    check_port "$QDRANT_HTTP_PORT"
    check_port "$QDRANT_GRPC_PORT"

    log_info "开始部署 Qdrant（镜像: ${IMAGE_NAME}）..."
    docker run -d \
        --name "$CONTAINER_NAME" \
        --restart=always \
        -p "${QDRANT_HTTP_PORT}:6333" \
        -p "${QDRANT_GRPC_PORT}:6334" \
        -v "${VOLUME_NAME}:/qdrant/storage" \
        "$IMAGE_NAME" >/dev/null

    wait_for_health

    log_info "Qdrant 部署完成。"
    log_info "HTTP 地址: http://127.0.0.1:${QDRANT_HTTP_PORT}"
    log_info "gRPC 地址: 127.0.0.1:${QDRANT_GRPC_PORT}"
    log_info "数据卷: ${VOLUME_NAME}"
}

do_start() {
    check_docker || exit 1
    if ! container_exists; then
        error_exit "容器 ${CONTAINER_NAME} 不存在，请先执行 install"
    fi
    if container_running; then
        log_info "Qdrant 已在运行中。"
        return 0
    fi
    log_info "正在启动 Qdrant 容器..."
    docker start "$CONTAINER_NAME" >/dev/null
    wait_for_health
    log_info "Qdrant 已启动。"
}

do_stop() {
    check_docker || exit 1
    if ! container_exists; then
        log_info "容器 ${CONTAINER_NAME} 不存在，无需停止。"
        return 0
    fi
    if ! container_running; then
        log_info "Qdrant 已停止。"
        return 0
    fi
    log_info "正在停止 Qdrant 容器..."
    docker stop "$CONTAINER_NAME" >/dev/null
    log_info "Qdrant 已停止。"
}

do_status() {
    do_check
}

do_uninstall() {
    local confirmed="$1"
    if [[ "$confirmed" != "yes" ]]; then
        log_error "卸载会停止并删除容器 ${CONTAINER_NAME} 及数据卷 ${VOLUME_NAME}，数据将丢失。"
        log_error "如确认执行，请重新运行: bash qdrant.sh --uninstall --yes"
        exit 2
    fi

    check_docker || exit 1

    if container_exists; then
        log_info "正在停止并删除容器 ${CONTAINER_NAME}..."
        docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    else
        log_info "容器 ${CONTAINER_NAME} 不存在，跳过容器删除。"
    fi

    if volume_exists; then
        log_info "正在删除数据卷 ${VOLUME_NAME}..."
        docker volume rm "$VOLUME_NAME" >/dev/null
        log_info "数据卷已删除。"
    else
        log_info "数据卷 ${VOLUME_NAME} 不存在，跳过。"
    fi

    log_info "Qdrant 卸载完成。"
}

main() {
    local action="install"
    local confirm_yes="no"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            install|start|stop|status)
                action="$1"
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
        start)     do_start ;;
        stop)      do_stop ;;
        status)    do_status ;;
        check)     do_check ;;
        uninstall) do_uninstall "$confirm_yes" ;;
        *)         error_exit "不支持的操作: ${action}" ;;
    esac
}

main "$@"
