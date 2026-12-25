#!/usr/bin/env bash
#
# 脚本名称: rabbitmq.sh
# 功能说明: 使用 Docker 部署 RabbitMQ（含 management 管理台），提供安装/启停/状态检查/卸载能力
# 作者: AI Assistant
# 日期: 2026-04-16
# 版本: 1.0.0
#
# 用法:
#   bash rabbitmq.sh                 安装并启动（默认）
#   bash rabbitmq.sh install         安装并启动
#   bash rabbitmq.sh start           启动已有容器
#   bash rabbitmq.sh stop            停止容器
#   bash rabbitmq.sh status          查看容器状态
#   bash rabbitmq.sh --check         只读检查（不做修改）
#   bash rabbitmq.sh --uninstall --yes  删除容器与数据卷（数据会丢失）
#
# 环境变量:
#   RABBITMQ_VERSION       镜像版本（默认 3.13），实际镜像为 rabbitmq:<version>-management
#   RABBITMQ_PORT          AMQP 端口（默认 5672）
#   RABBITMQ_MANAGE_PORT   管理台端口（默认 15672）
#   RABBITMQ_DEFAULT_USER  管理员用户名（默认 admin）
#   RABBITMQ_DEFAULT_PASS  管理员密码（未设置时首次安装随机生成并打印一次，不写入文件）
#
# 选择 docker 部署的原因:
#   本仓库 mq/ 下多为二进制/包管理器安装示例；RabbitMQ 依赖 Erlang 且版本耦合严格，
#   使用官方 rabbitmq:<version>-management 镜像可锁定版本、简化依赖、便于幂等与回滚。
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RABBITMQ_VERSION="${RABBITMQ_VERSION:-3.13}"
RABBITMQ_PORT="${RABBITMQ_PORT:-5672}"
RABBITMQ_MANAGE_PORT="${RABBITMQ_MANAGE_PORT:-15672}"
RABBITMQ_DEFAULT_USER="${RABBITMQ_DEFAULT_USER:-admin}"
RABBITMQ_DEFAULT_PASS="${RABBITMQ_DEFAULT_PASS:-}"
CONTAINER_NAME="rabbitmq"
VOLUME_NAME="rabbitmq_data"
IMAGE_NAME="rabbitmq:${RABBITMQ_VERSION}-management"
HEALTH_TIMEOUT_SECONDS=30

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

show_usage() {
    cat <<'EOF'
RabbitMQ 一键部署脚本（Docker 模式，含 management 管理台）

用法:
  bash rabbitmq.sh [命令] [选项]

命令:
  install               安装并启动 RabbitMQ（默认）
  start                 启动已存在的容器
  stop                  停止容器
  status                查看容器状态
  --check               只读检查 Docker 就绪状态、容器状态与访问地址（不做修改）
  --uninstall           停止并删除容器与数据卷（需同时指定 --yes）
  -h, --help            显示帮助

选项:
  --yes                 确认执行破坏性操作（与 --uninstall 配合）

环境变量:
  RABBITMQ_VERSION      镜像版本（默认 3.13），实际使用 rabbitmq:<version>-management
  RABBITMQ_PORT         AMQP 端口（默认 5672）
  RABBITMQ_MANAGE_PORT  管理台端口（默认 15672）
  RABBITMQ_DEFAULT_USER 管理员用户名（默认 admin）
  RABBITMQ_DEFAULT_PASS 管理员密码（未设置时首次安装随机生成并打印一次，不写入文件）

示例:
  bash rabbitmq.sh
  RABBITMQ_VERSION=3.13 RABBITMQ_DEFAULT_PASS='S3cret!' bash rabbitmq.sh install
  bash rabbitmq.sh status
  bash rabbitmq.sh --check
  bash rabbitmq.sh --uninstall --yes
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

generate_password() {
    if command_exists openssl; then
        openssl rand -base64 18 | tr -d '=+/\n' | cut -c1-20
        return 0
    fi
    if command_exists python3; then
        python3 -c 'import secrets; print(secrets.token_urlsafe(15))'
        return 0
    fi
    # 回退方案：/dev/urandom + tr，兼容无 openssl/python3 的精简环境
    LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 20
    printf '\n'
}

wait_for_management() {
    local elapsed=0
    local status=""

    log_info "等待 RabbitMQ 就绪（最长 ${HEALTH_TIMEOUT_SECONDS} 秒）..."
    while [[ "$elapsed" -lt "$HEALTH_TIMEOUT_SECONDS" ]]; do
        if container_exists; then
            status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$CONTAINER_NAME" 2>/dev/null || true)"
            if [[ "$status" == "healthy" ]]; then
                break
            fi
            # 无 healthcheck 定义时退化为 running 检查
            if [[ "$status" == "running" ]]; then
                if command_exists curl; then
                    if curl -fsS "http://127.0.0.1:${RABBITMQ_MANAGE_PORT}/" >/dev/null 2>&1; then
                        break
                    fi
                else
                    # 无 curl 时仅依赖容器 running 状态
                    break
                fi
            fi
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done

    if command_exists curl; then
        if curl -fsS "http://127.0.0.1:${RABBITMQ_MANAGE_PORT}/" >/dev/null 2>&1; then
            log_info "RabbitMQ 管理台已可用: http://127.0.0.1:${RABBITMQ_MANAGE_PORT}"
            return 0
        fi
        log_warn "等待 ${HEALTH_TIMEOUT_SECONDS} 秒后管理台仍未就绪，请稍后手动检查。"
        return 1
    fi

    log_warn "未检测到 curl，已跳过管理台 HTTP 探测；请手动确认 http://127.0.0.1:${RABBITMQ_MANAGE_PORT}"
    return 0
}

do_check() {
    local docker_ready="no"
    local container_state="not_found"
    local volume_state="not_found"
    local mgmt_status="unknown"

    if command_exists docker && docker info >/dev/null 2>&1; then
        docker_ready="yes"
        if container_exists; then
            container_state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
        fi
        if volume_exists; then
            volume_state="exists"
        fi
        if [[ "$container_state" == "running" ]] && command_exists curl; then
            if curl -fsS "http://127.0.0.1:${RABBITMQ_MANAGE_PORT}/" >/dev/null 2>&1; then
                mgmt_status="reachable"
            else
                mgmt_status="unreachable"
            fi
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
    printf '  amqp_port=%s\n' "$RABBITMQ_PORT" >&2
    printf '  management_port=%s\n' "$RABBITMQ_MANAGE_PORT" >&2
    printf '  management_http=%s\n' "$mgmt_status" >&2

    if [[ "$docker_ready" == "yes" && "$container_state" == "running" ]]; then
        log_info "AMQP 地址: amqp://127.0.0.1:${RABBITMQ_PORT}"
        log_info "管理台地址: http://127.0.0.1:${RABBITMQ_MANAGE_PORT}"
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
        log_info "RabbitMQ 已安装且正在运行（容器: ${CONTAINER_NAME}），无需重复安装。"
        log_info "AMQP 地址: amqp://127.0.0.1:${RABBITMQ_PORT}"
        log_info "管理台地址: http://127.0.0.1:${RABBITMQ_MANAGE_PORT}"
        return 0
    fi

    if container_exists; then
        log_info "检测到已存在的 RabbitMQ 容器（未运行），正在启动..."
        docker start "$CONTAINER_NAME" >/dev/null
        wait_for_management || true
        log_info "RabbitMQ 已启动。"
        log_info "AMQP 地址: amqp://127.0.0.1:${RABBITMQ_PORT}"
        log_info "管理台地址: http://127.0.0.1:${RABBITMQ_MANAGE_PORT}"
        return 0
    fi

    check_port "$RABBITMQ_PORT"
    check_port "$RABBITMQ_MANAGE_PORT"

    local password="$RABBITMQ_DEFAULT_PASS"
    local password_generated="no"
    if [[ -z "$password" ]]; then
        password="$(generate_password)"
        password_generated="yes"
    fi
    if [[ -z "$password" ]]; then
        error_exit "无法生成随机密码，请设置 RABBITMQ_DEFAULT_PASS 环境变量后重试"
    fi

    log_info "开始部署 RabbitMQ（镜像: ${IMAGE_NAME}）..."
    docker run -d \
        --name "$CONTAINER_NAME" \
        --hostname "$CONTAINER_NAME" \
        --restart=always \
        -p "${RABBITMQ_PORT}:5672" \
        -p "${RABBITMQ_MANAGE_PORT}:15672" \
        -e "RABBITMQ_DEFAULT_USER=${RABBITMQ_DEFAULT_USER}" \
        -e "RABBITMQ_DEFAULT_PASS=${password}" \
        -v "${VOLUME_NAME}:/var/lib/rabbitmq" \
        "$IMAGE_NAME" >/dev/null

    log_info "RabbitMQ 容器已创建。"
    wait_for_management || true

    log_info "部署完成。"
    log_info "AMQP 地址: amqp://127.0.0.1:${RABBITMQ_PORT}"
    log_info "管理台地址: http://127.0.0.1:${RABBITMQ_MANAGE_PORT}"
    log_info "管理员用户名: ${RABBITMQ_DEFAULT_USER}"
    if [[ "$password_generated" == "yes" ]]; then
        log_info "管理员密码（仅显示一次，请妥善保存）: ${password}"
    else
        log_info "管理员密码: 使用 RABBITMQ_DEFAULT_PASS 环境变量指定的值（脚本不记录）"
    fi
}

do_start() {
    check_docker || exit 1
    if ! container_exists; then
        error_exit "容器 ${CONTAINER_NAME} 不存在，请先执行 install"
    fi
    if container_running; then
        log_info "RabbitMQ 已在运行中。"
        return 0
    fi
    log_info "正在启动 RabbitMQ..."
    docker start "$CONTAINER_NAME" >/dev/null
    wait_for_management || true
    log_info "RabbitMQ 已启动。"
}

do_stop() {
    check_docker || exit 1
    if ! container_exists; then
        log_info "容器 ${CONTAINER_NAME} 不存在，无需停止。"
        return 0
    fi
    if ! container_running; then
        log_info "RabbitMQ 已处于停止状态。"
        return 0
    fi
    log_info "正在停止 RabbitMQ..."
    docker stop "$CONTAINER_NAME" >/dev/null
    log_info "RabbitMQ 已停止。"
}

do_status() {
    check_docker || exit 1
    if ! container_exists; then
        log_info "容器 ${CONTAINER_NAME} 不存在。"
        return 0
    fi
    docker ps -a --filter "name=^/${CONTAINER_NAME}$" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' >&2
}

do_uninstall() {
    local confirmed="$1"
    if [[ "$confirmed" != "yes" ]]; then
        log_error "卸载会停止并删除容器 ${CONTAINER_NAME} 及数据卷 ${VOLUME_NAME}，数据将丢失。"
        log_error "如确认执行，请重新运行: bash rabbitmq.sh --uninstall --yes"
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

    log_info "RabbitMQ 卸载完成。"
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
        *)         log_error "未知动作: $action"; exit 2 ;;
    esac
}

main "$@"
