#!/usr/bin/env bash
#
# 脚本名称: fastgpt.sh
# 功能说明: FastGPT 知识库平台部署与管理（docker compose 最小组合）
# 作者: ops
# 日期: 2025-12-25
# 版本: 1.0.0
#
# 用法:
#   bash fastgpt.sh                 安装并启动（默认）
#   bash fastgpt.sh start|stop|status
#   bash fastgpt.sh --check         只读检查
#   bash fastgpt.sh --uninstall [--yes] [--purge-data]
#   bash fastgpt.sh --help
#
# 环境变量:
#   FASTGPT_VERSION  镜像版本（默认 v4.9.0）
#   FASTGPT_PORT     Web 端口（默认 3000）
#   FASTGPT_DATA_DIR 数据目录（默认 ${HOME}/.fastgpt）

set -euo pipefail

SCRIPT_NAME="fastgpt.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

FASTGPT_VERSION="${FASTGPT_VERSION:-v4.9.0}"
FASTGPT_PORT="${FASTGPT_PORT:-3000}"
FASTGPT_DATA_DIR="${FASTGPT_DATA_DIR:-${HOME}/.fastgpt}"
COMPOSE_FILE="${FASTGPT_DATA_DIR}/docker-compose.yml"
PROJECT_NAME="fastgpt"
PG_PASSWORD_DEFAULT="${FASTGPT_PG_PASSWORD:?请设置 FASTGPT_PG_PASSWORD}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }
docker_ready()   { command_exists docker && docker info >/dev/null 2>&1; }

compose_cmd() {
    if docker compose version >/dev/null 2>&1; then
        docker compose "$@"
    elif command_exists docker-compose; then
        docker-compose "$@"
    else
        error_exit "未找到 docker compose（请安装 Docker Compose v2）"
    fi
}

render_compose() {
    cat <<YAML
services:
  mongo:
    image: mongo:5.0.18
    restart: always
    volumes:
      - ./mongo/data:/data/db
    command: mongod --keyFile /data/keyfile --replSet rs0 --bind_ip_all
  pg:
    image: pgvector/pgvector:0.7.0-pg15
    restart: always
    environment:
      POSTGRES_USER: fastgpt
      POSTGRES_PASSWORD: ${PG_PASSWORD_DEFAULT}
      POSTGRES_DB: fastgpt
    volumes:
      - ./pg/data:/var/lib/postgresql/data
  minio:
    image: minio/minio:RELEASE.2024-01-16T16-07-38Z
    restart: always
    command: server /data --console-address ":9001"
    environment:
      MINIO_ROOT_USER: fastgpt
      MINIO_ROOT_PASSWORD: \${FASTGPT_MINIO_PASSWORD:?请提供 FASTGPT_MINIO_PASSWORD}
    volumes:
      - ./minio/data:/data
  fastgpt:
    image: ghcr.io/labring/fastgpt:${FASTGPT_VERSION}
    restart: always
    ports:
      - "127.0.0.1:${FASTGPT_PORT}:3000"
    environment:
      DEFAULT_ROOT_PSW: \${FASTGPT_ADMIN_PASSWORD:?请设置 FASTGPT_ADMIN_PASSWORD}
      MONGODB_URI: mongodb://mongo:27017/fastgpt
      PG_URL: postgresql://fastgpt:${PG_PASSWORD_DEFAULT}@pg:5432/fastgpt
      MINIO_ENDPOINT: minio
      MINIO_PORT: 9000
      MINIO_ACCESS_KEY: fastgpt
      MINIO_SECRET_KEY: \${FASTGPT_MINIO_PASSWORD:?请设置 FASTGPT_MINIO_PASSWORD}
    depends_on:
      - mongo
      - pg
      - minio
YAML
}

write_compose_if_changed() {
    local tmp expected
    mkdir -p "$FASTGPT_DATA_DIR"
    expected="$(render_compose)"
    if [ -f "$COMPOSE_FILE" ] && [ "$(cat "$COMPOSE_FILE")" = "$expected" ]; then
        log_info "compose 文件内容一致，跳过写入"
        return 0
    fi
    tmp="$(mktemp)"
    printf '%s\n' "$expected" > "$tmp"
    mv "$tmp" "$COMPOSE_FILE"
    log_info "已写入 ${COMPOSE_FILE}"
}

container_state() {
    docker ps -a --filter "label=com.docker.compose.project=${PROJECT_NAME}" --format '{{.Names}}\t{{.Status}}' 2>/dev/null
}

do_check() {
    if docker_ready; then
        log_info "docker: 就绪（$(docker version --format '{{.Server.Version}}' 2>/dev/null)）"
    else
        log_warn "docker: 未就绪（未安装或守护进程未运行）"
    fi
    log_info "compose 文件: $([ -f "$COMPOSE_FILE" ] && echo "$COMPOSE_FILE" || echo '不存在')"
    if docker_ready && [ -f "$COMPOSE_FILE" ]; then
        local state
        state="$(container_state)"
        if [ -n "$state" ]; then
            printf '%s\n' "$state" | sed 's/^/  /'
        else
            log_info "容器: 未创建"
        fi
    fi
    log_info "访问地址: http://127.0.0.1:${FASTGPT_PORT}（版本 ${FASTGPT_VERSION}）"
    return 0
}

health_wait() {
    local i=0
    while [ "$i" -lt 30 ]; do
        if command_exists curl && curl -fsS -o /dev/null --max-time 2 "http://127.0.0.1:${FASTGPT_PORT}" 2>/dev/null; then
            log_info "健康检查通过: http://127.0.0.1:${FASTGPT_PORT}"
            return 0
        fi
        i=$((i + 1))
        sleep 1
    done
    log_warn "30 秒内未通过健康检查，排查: cd ${FASTGPT_DATA_DIR} && docker compose logs --tail 100"
    return 0
}

do_install() {
    docker_ready || error_exit "docker 未就绪，请先安装并启动 Docker"
    write_compose_if_changed
    log_info "启动 FastGPT（版本 ${FASTGPT_VERSION}）"
    compose_cmd -f "$COMPOSE_FILE" -p "$PROJECT_NAME" up -d
    health_wait
    log_info "首次登录账号 root，密码由 FASTGPT_ADMIN_PASSWORD 提供"
}

do_start() {
    [ -f "$COMPOSE_FILE" ] || error_exit "未找到 ${COMPOSE_FILE}，先执行 install"
    docker_ready || error_exit "docker 未就绪"
    if docker ps --format '{{.Names}}' | grep -q '^fastgpt-fastgpt-1$\|^fastgpt_fastgpt_1$'; then
        log_info "FastGPT 已在运行，跳过启动"
        return 0
    fi
    compose_cmd -f "$COMPOSE_FILE" -p "$PROJECT_NAME" up -d
    log_info "已启动"
}

do_stop() {
    [ -f "$COMPOSE_FILE" ] || error_exit "未找到 ${COMPOSE_FILE}"
    compose_cmd -f "$COMPOSE_FILE" -p "$PROJECT_NAME" stop
    log_info "已停止（数据保留在 ${FASTGPT_DATA_DIR}）"
}

do_status() {
    [ -f "$COMPOSE_FILE" ] || { log_info "未部署"; return 0; }
    container_state || true
    log_info "访问地址: http://127.0.0.1:${FASTGPT_PORT}"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    [ -f "$COMPOSE_FILE" ] && compose_cmd -f "$COMPOSE_FILE" -p "$PROJECT_NAME" down || true
    if [ "${PURGE_DATA:-0}" = "1" ]; then
        rm -rf "$FASTGPT_DATA_DIR"
        log_info "已删除数据目录 ${FASTGPT_DATA_DIR}"
    else
        log_info "已停止并删除容器，数据保留在 ${FASTGPT_DATA_DIR}（加 --purge-data 可删除）"
    fi
}

usage() {
    printf '%s\n' \
        "用法: ${SCRIPT_NAME} [install|start|stop|status|--check|--uninstall [--yes] [--purge-data]|--help]" \
        "环境变量: FASTGPT_VERSION=${FASTGPT_VERSION} FASTGPT_PORT=${FASTGPT_PORT} FASTGPT_DATA_DIR=${FASTGPT_DATA_DIR}"
}

ASSUME_YES=0
PURGE_DATA=0
ACTION="install"
for arg in "$@"; do
    case "$arg" in
        install) ACTION="install" ;;
        start) ACTION="start" ;;
        stop) ACTION="stop" ;;
        status) ACTION="status" ;;
        --check) ACTION="check" ;;
        --uninstall) ACTION="uninstall" ;;
        --yes|-y) ASSUME_YES=1 ;;
        --purge-data) PURGE_DATA=1 ;;
        --help|-h) usage; exit 0 ;;
        *) error_exit "未知参数: ${arg}（--help 查看用法）" ;;
    esac
done

case "$ACTION" in
    install) do_install ;;
    start) do_start ;;
    stop) do_stop ;;
    status) do_status ;;
    check) do_check ;;
    uninstall) do_uninstall ;;
esac
