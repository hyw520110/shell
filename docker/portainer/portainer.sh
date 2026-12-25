#!/usr/bin/env bash
#
# 脚本名称: portainer.sh
# 功能说明: 使用 Docker 部署 Portainer CE 容器管理面板，提供安装/状态检查/卸载能力
# 作者: AI Assistant
# 日期: 2026-04-16
# 版本: 1.0.0
#
# 用法:
#   bash portainer.sh                 安装（默认）
#   bash portainer.sh install         安装
#   bash portainer.sh --check         仅检查状态（只读）
#   bash portainer.sh --uninstall --yes  停止并删除容器与数据卷（数据会丢失）
#
# 环境变量:
#   PORTAINER_VERSION    镜像版本标签（默认 lts）
#   PORTAINER_PORT       HTTPS 端口（默认 9443）
#   PORTAINER_HTTP_PORT  HTTP 端口（默认 9000，设为空可不映射）
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORTAINER_VERSION="${PORTAINER_VERSION:-lts}"
PORTAINER_PORT="${PORTAINER_PORT:-9443}"
PORTAINER_HTTP_PORT="${PORTAINER_HTTP_PORT:-9000}"
CONTAINER_NAME="portainer"
VOLUME_NAME="portainer_data"
IMAGE_NAME="portainer/portainer-ce:${PORTAINER_VERSION}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

show_usage() {
    cat <<'EOF'
Portainer CE 一键部署脚本（Docker 模式）

用法:
  bash portainer.sh [命令] [选项]

命令:
  install               安装并启动 Portainer（默认）
  --check               仅检查 Docker 就绪状态、容器状态与访问地址（只读）
  --uninstall           停止并删除容器与数据卷（需同时指定 --yes）
  -h, --help            显示帮助

选项:
  --yes                 确认执行破坏性操作（与 --uninstall 配合）

环境变量:
  PORTAINER_VERSION     镜像版本标签（默认 lts）
  PORTAINER_PORT        HTTPS 端口（默认 9443）
  PORTAINER_HTTP_PORT   HTTP 端口（默认 9000，设为空字符串可不映射）

示例:
  bash portainer.sh
  PORTAINER_PORT=19443 bash portainer.sh install
  bash portainer.sh --check
  bash portainer.sh --uninstall --yes
EOF
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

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

volume_exists() {
    docker volume ls --format '{{.Name}}' 2>/dev/null | grep -Fxq "$VOLUME_NAME"
}

do_check() {
    local docker_ready="no"
    local container_state="not_found"
    local volume_state="not_found"

    if command_exists docker && docker info >/dev/null 2>&1; then
        docker_ready="yes"
        if container_exists; then
            container_state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
        fi
        if volume_exists; then
            volume_state="exists"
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
    printf '  image=%s\n' "$IMAGE_NAME" >&2
    printf '  https_port=%s\n' "$PORTAINER_PORT" >&2
    printf '  http_port=%s\n' "${PORTAINER_HTTP_PORT:-<disabled>}" >&2

    if [[ "$docker_ready" == "yes" && "$container_state" == "running" ]]; then
        log_info "访问地址: https://127.0.0.1:${PORTAINER_PORT}"
        if [[ -n "$PORTAINER_HTTP_PORT" ]]; then
            log_info "HTTP 地址: http://127.0.0.1:${PORTAINER_HTTP_PORT}"
        fi
        return 0
    fi

    if [[ "$docker_ready" != "yes" ]]; then
        return 1
    fi
    return 0
}

do_install() {
    check_docker || exit 1

    if container_running; then
        log_info "Portainer 已安装且正在运行（容器: ${CONTAINER_NAME}），无需重复安装。"
        log_info "访问地址: https://127.0.0.1:${PORTAINER_PORT}"
        return 0
    fi

    if container_exists; then
        log_info "检测到已存在的 Portainer 容器（未运行），正在启动..."
        docker start "$CONTAINER_NAME" >/dev/null
        log_info "Portainer 已启动。"
        log_info "访问地址: https://127.0.0.1:${PORTAINER_PORT}"
        return 0
    fi

    check_port "$PORTAINER_PORT"
    if [[ -n "$PORTAINER_HTTP_PORT" ]]; then
        check_port "$PORTAINER_HTTP_PORT"
    fi

    log_info "开始部署 Portainer CE（镜像: ${IMAGE_NAME}）..."
    local -a run_cmd
    run_cmd=(docker run -d
        --name "$CONTAINER_NAME"
        --restart=always
        -p "${PORTAINER_PORT}:9443"
        -v /var/run/docker.sock:/var/run/docker.sock
        -v "${VOLUME_NAME}:/data"
    )
    if [[ -n "$PORTAINER_HTTP_PORT" ]]; then
        run_cmd+=(-p "${PORTAINER_HTTP_PORT}:9000")
    fi
    run_cmd+=("$IMAGE_NAME")

    "${run_cmd[@]}" >/dev/null

    log_info "Portainer 部署完成。"
    log_info "访问地址: https://127.0.0.1:${PORTAINER_PORT}"
    if [[ -n "$PORTAINER_HTTP_PORT" ]]; then
        log_info "HTTP 地址: http://127.0.0.1:${PORTAINER_HTTP_PORT}"
    fi
    log_info "首次访问请在浏览器中完成管理员初始化。"
}

do_uninstall() {
    local confirmed="$1"
    if [[ "$confirmed" != "yes" ]]; then
        log_error "卸载会停止并删除容器 ${CONTAINER_NAME} 及数据卷 ${VOLUME_NAME}，数据将丢失。"
        log_error "如确认执行，请重新运行: bash portainer.sh --uninstall --yes"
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

    log_info "Portainer 卸载完成。"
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
        check)     do_check ;;
        uninstall) do_uninstall "$confirm_yes" ;;
        *)         log_error "未知动作: $action"; exit 2 ;;
    esac
}

main "$@"
