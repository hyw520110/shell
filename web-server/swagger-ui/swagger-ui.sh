#!/usr/bin/env bash
#
# 脚本名称: swagger-ui.sh
# 功能说明: 使用 Docker 部署 Swagger UI，支持安装/启停/状态检查/卸载
# 作者: AI Assistant
# 日期: 2026-04-16
# 版本: 1.0.0
#
# 用法:
#   bash swagger-ui.sh install        安装并启动 Swagger UI（默认）
#   bash swagger-ui.sh start          启动已有容器
#   bash swagger-ui.sh stop           停止容器
#   bash swagger-ui.sh status         查看容器状态
#   bash swagger-ui.sh --check        仅检查状态（只读）
#   bash swagger-ui.sh --uninstall --yes  停止并删除容器
#   bash swagger-ui.sh --help         显示帮助
#
# 环境变量:
#   SWAGGER_UI_VERSION   镜像版本标签（默认 v5.17.14）
#   SWAGGER_UI_PORT      宿主机端口（默认 8080）
#   SWAGGER_UI_SPEC_URL  OpenAPI 文档地址（默认官方 petstore 示例）
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SWAGGER_UI_VERSION="${SWAGGER_UI_VERSION:-v5.17.14}"
SWAGGER_UI_PORT="${SWAGGER_UI_PORT:-8080}"
SWAGGER_UI_SPEC_URL="${SWAGGER_UI_SPEC_URL:-https://petstore.swagger.io/v2/swagger.json}"
CONTAINER_NAME="swagger-ui"
IMAGE_NAME="swaggerapi/swagger-ui:${SWAGGER_UI_VERSION}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

show_usage() {
    cat <<'EOF'
Swagger UI 一键部署脚本（Docker 模式）

用法:
  bash swagger-ui.sh [命令] [选项]

命令:
  install               安装并启动 Swagger UI（默认）
  start                 启动已存在的 Swagger UI 容器
  stop                  停止 Swagger UI 容器
  status                查看 Swagger UI 容器状态
  --check               仅检查 Docker 就绪状态、容器状态与访问地址（只读）
  --uninstall           停止并删除容器（需同时指定 --yes）
  -h, --help            显示帮助

选项:
  --yes                 确认执行破坏性操作（与 --uninstall 配合）

环境变量:
  SWAGGER_UI_VERSION    镜像版本标签（默认 v5.17.14）
  SWAGGER_UI_PORT       宿主机端口（默认 8080）
  SWAGGER_UI_SPEC_URL   OpenAPI 文档地址（默认 https://petstore.swagger.io/v2/swagger.json）

示例:
  bash swagger-ui.sh
  bash swagger-ui.sh install
  SWAGGER_UI_PORT=18080 SWAGGER_UI_SPEC_URL=https://example.com/openapi.json bash swagger-ui.sh install
  bash swagger-ui.sh start
  bash swagger-ui.sh stop
  bash swagger-ui.sh status
  bash swagger-ui.sh --check
  bash swagger-ui.sh --uninstall --yes
EOF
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
    elif command_exists lsof; then
        if lsof -nP -iTCP:"${port}" -sTCP:LISTEN >/dev/null 2>&1; then
            error_exit "端口 ${port} 已被占用，请检查后重试"
        fi
    fi
    return 0
}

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

container_exists() {
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq "$CONTAINER_NAME"
}

container_running() {
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "$CONTAINER_NAME"
}

get_container_image() {
    docker inspect -f '{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || true
}

get_mapped_port() {
    docker inspect -f '{{range $p, $conf := .NetworkSettings.Ports}}{{if $conf}}{{(index $conf 0).HostPort}}{{end}}{{end}}' "$CONTAINER_NAME" 2>/dev/null || true
}

wait_for_http() {
    local url="$1"
    local max_wait="$2"
    local elapsed=0
    while [[ $elapsed -lt $max_wait ]]; do
        if command_exists curl; then
            if curl -fsS --max-time 2 "$url" >/dev/null 2>&1; then
                return 0
            fi
        elif command_exists wget; then
            if wget -q -O /dev/null --timeout=2 "$url"; then
                return 0
            fi
        else
            log_warn "未找到 curl/wget，跳过 HTTP 健康检查。"
            return 2
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    return 1
}

do_check() {
    local docker_ready="no"
    local container_state="not_found"
    local container_image="-"
    local mapped_port="-"

    if command_exists docker && docker info >/dev/null 2>&1; then
        docker_ready="yes"
        if container_exists; then
            container_state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
            container_image="$(get_container_image)"
            mapped_port="$(get_mapped_port)"
        fi
    else
        if ! command_exists docker; then
            log_warn "docker 命令不存在，无法检查容器状态"
        else
            log_warn "Docker daemon 未就绪，无法检查容器状态"
        fi
    fi

    log_info "=== Swagger UI 状态检查（只读） ==="
    printf '  docker_ready=%s\n' "$docker_ready" >&2
    printf '  container=%s state=%s\n' "$CONTAINER_NAME" "$container_state" >&2
    printf '  container_image=%s\n' "$container_image" >&2
    printf '  configured_image=%s\n' "$IMAGE_NAME" >&2
    printf '  configured_port=%s\n' "$SWAGGER_UI_PORT" >&2
    printf '  mapped_port=%s\n' "${mapped_port:-unknown}" >&2
    printf '  spec_url=%s\n' "$SWAGGER_UI_SPEC_URL" >&2

    if [[ "$docker_ready" == "yes" && "$container_state" == "running" ]]; then
        local port_hint="${mapped_port:-$SWAGGER_UI_PORT}"
        log_info "访问地址: http://127.0.0.1:${port_hint}"
    fi

    if [[ "$docker_ready" != "yes" ]]; then
        log_warn "Docker 未就绪，无法完成容器级检查。"
        return 1
    fi
    return 0
}

do_install() {
    check_docker || exit 1

    if container_running; then
        local current_image
        current_image="$(get_container_image)"
        log_info "Swagger UI 已安装且正在运行（容器: ${CONTAINER_NAME}），无需重复安装。"
        log_info "当前镜像: ${current_image:-unknown}"
        log_info "访问地址: http://127.0.0.1:${SWAGGER_UI_PORT}"
        return 0
    fi

    if container_exists; then
        log_info "检测到已存在的 Swagger UI 容器（未运行），正在启动..."
        docker start "$CONTAINER_NAME" >/dev/null
        log_info "Swagger UI 已启动。"
        log_info "访问地址: http://127.0.0.1:${SWAGGER_UI_PORT}"
        return 0
    fi

    check_port "$SWAGGER_UI_PORT"

    log_info "开始部署 Swagger UI（镜像: ${IMAGE_NAME}）..."
    log_info "OpenAPI 文档地址: ${SWAGGER_UI_SPEC_URL}"
    docker run -d \
        --name "$CONTAINER_NAME" \
        --restart=always \
        -p "${SWAGGER_UI_PORT}:8080" \
        -e "SWAGGER_JSON_URL=${SWAGGER_UI_SPEC_URL}" \
        "$IMAGE_NAME" >/dev/null

    log_info "容器已创建，等待服务就绪（最多 30 秒）..."
    local health_url="http://127.0.0.1:${SWAGGER_UI_PORT}"
    if wait_for_http "$health_url" 30; then
        log_info "Swagger UI 部署完成，健康检查通过。"
        log_info "访问地址: ${health_url}"
    else
        local rc=$?
        if [[ $rc -eq 2 ]]; then
            log_warn "Swagger UI 容器已启动，但缺少 curl/wget，无法自动做 HTTP 健康检查。"
            log_warn "请手动访问: ${health_url}"
        else
            log_warn "Swagger UI 容器已启动，但 30 秒内健康检查未通过（可能仍在启动或镜像拉取较慢）。"
            log_warn "请稍后手动检查: ${health_url}"
            log_warn "可使用以下命令排查: docker logs --tail 50 ${CONTAINER_NAME}"
        fi
    fi
}

do_start() {
    check_docker || exit 1

    if ! container_exists; then
        error_exit "容器 ${CONTAINER_NAME} 不存在，请先执行: bash swagger-ui.sh install"
    fi

    if container_running; then
        log_info "Swagger UI 已在运行中，无需重复启动。"
        return 0
    fi

    log_info "正在启动 Swagger UI 容器..."
    docker start "$CONTAINER_NAME" >/dev/null
    log_info "Swagger UI 已启动。"
    log_info "访问地址: http://127.0.0.1:${SWAGGER_UI_PORT}"
}

do_stop() {
    check_docker || exit 1

    if ! container_exists; then
        log_info "容器 ${CONTAINER_NAME} 不存在，无需停止。"
        return 0
    fi

    if ! container_running; then
        log_info "Swagger UI 未在运行，无需停止。"
        return 0
    fi

    log_info "正在停止 Swagger UI 容器..."
    docker stop "$CONTAINER_NAME" >/dev/null
    log_info "Swagger UI 已停止。"
}

do_status() {
    check_docker || exit 1

    if ! container_exists; then
        log_info "状态: 未安装（容器 ${CONTAINER_NAME} 不存在）"
        return 0
    fi

    local state image
    state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
    image="$(get_container_image)"
    log_info "容器: ${CONTAINER_NAME}"
    log_info "状态: ${state}"
    log_info "镜像: ${image:-unknown}"
    log_info "访问地址: http://127.0.0.1:${SWAGGER_UI_PORT}"
}

do_uninstall() {
    local confirmed="$1"
    if [[ "$confirmed" != "yes" ]]; then
        log_error "卸载会停止并删除容器 ${CONTAINER_NAME}。"
        log_error "如确认执行，请重新运行: bash swagger-ui.sh --uninstall --yes"
        exit 2
    fi

    check_docker || exit 1

    if container_exists; then
        log_info "正在停止并删除容器 ${CONTAINER_NAME}..."
        docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
        log_info "容器已删除。"
    else
        log_info "容器 ${CONTAINER_NAME} 不存在，跳过。"
    fi

    log_info "Swagger UI 卸载完成。"
}

main() {
    local action="install"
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
        *)         log_error "未知动作: $action"; exit 2 ;;
    esac
}

main "$@"
