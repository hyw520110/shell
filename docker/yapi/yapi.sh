#!/usr/bin/env bash
#
# 脚本名称: yapi.sh
# 功能说明: 使用 Docker Compose 部署 YApi（MongoDB + YApi）
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: docker-compose
#
# 用法:
#   bash yapi.sh install        安装并启动（默认）
#   bash yapi.sh start          启动
#   bash yapi.sh stop           停止
#   bash yapi.sh status         查看状态
#   bash yapi.sh --check        只读检查
#   bash yapi.sh --uninstall --yes
#   bash yapi.sh --help
#
# 环境变量:
#   YAPI_PORT        宿主机端口（默认 3000）
#   YAPI_DATA_DIR    数据目录（默认 ${HOME}/.local/share/yapi）
#   YAPI_ADMIN_EMAIL 管理员邮箱（默认 admin@admin.com）
#   YAPI_ADMIN_PASSWORD 管理员密码（不指定则首次随机生成并写入 .env）
#   YAPI_VERSION     镜像版本（默认 3.0.6；mongo 固定 6-alpine）

set -euo pipefail

YAPI_PORT="${YAPI_PORT:-3000}"
YAPI_VERSION="${YAPI_VERSION:-3.0.6}"
YAPI_DATA_DIR="${YAPI_DATA_DIR:-${HOME}/.local/share/yapi}"
COMPOSE_FILE="${YAPI_DATA_DIR}/docker-compose.yml"
ENV_FILE="${YAPI_DATA_DIR}/.env"
YAPI_ADMIN_EMAIL="${YAPI_ADMIN_EMAIL:-admin@admin.com}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

compose_cmd() {
    if docker compose version >/dev/null 2>&1; then
        docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" "$@"
    elif command_exists docker-compose; then
        docker-compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" "$@"
    else
        error_exit "未找到 docker compose / docker-compose"
    fi
}

need_docker() {
    command_exists docker || error_exit "未找到 docker，请先安装 Docker"
    docker info >/dev/null 2>&1 || error_exit "Docker daemon 未运行或当前用户无权限"
    [ -f "$COMPOSE_FILE" ] || error_exit "未找到编排文件 ${COMPOSE_FILE}，请先执行安装"
}

write_files() {
    mkdir -p "$YAPI_DATA_DIR"
    if [ ! -f "$ENV_FILE" ]; then
        local pass
        pass="${YAPI_ADMIN_PASSWORD:-}"
        if [ -z "$pass" ]; then
            if command_exists openssl; then
                pass="$(openssl rand -hex 12)"
            else
                pass="yapi-$(date +%s)"
                log_warn "未找到 openssl，使用时间戳生成初始密码，请尽快修改"
            fi
        fi
        umask 077
        printf 'YAPI_ADMIN_EMAIL=%s\nYAPI_ADMIN_PASSWORD=%s\nYAPI_PORT=%s\nYAPI_VERSION=%s\n' \
            "$YAPI_ADMIN_EMAIL" "$pass" "$YAPI_PORT" "$YAPI_VERSION" > "$ENV_FILE"
        chmod 600 "$ENV_FILE"
        log_info "管理员账号: ${YAPI_ADMIN_EMAIL}（密码见 ${ENV_FILE}）"
    fi
    if [ ! -f "$COMPOSE_FILE" ]; then
        cat > "$COMPOSE_FILE" <<'EOF'
services:
  mongo:
    image: mongo:6-alpine
    restart: unless-stopped
    volumes:
      - ./mongo:/data/db
  yapi:
    image: jayfong/yapi:${YAPI_VERSION:-3.0.6}
    restart: unless-stopped
    depends_on:
      - mongo
    ports:
      - "${YAPI_PORT}:3000"
    environment:
      YAPI_ADMIN_ACCOUNT: ${YAPI_ADMIN_EMAIL}
      YAPI_ADMIN_PASSWORD: ${YAPI_ADMIN_PASSWORD}
      YAPI_DB_SERVERNAME: mongo
      YAPI_DB_PORT: 27017
      YAPI_DB_DATABASE: yapi
    volumes:
      - ./config.json:/yapi/config.json
EOF
        printf '{}\n' > "${YAPI_DATA_DIR}/config.json"
    fi
}

do_install() {
    command_exists docker || error_exit "未找到 docker，请先安装 Docker"
    docker info >/dev/null 2>&1 || error_exit "Docker daemon 未运行或当前用户无权限"
    write_files
    log_info "启动 YApi ${YAPI_VERSION}（端口 ${YAPI_PORT}）..."
    compose_cmd up -d || error_exit "YApi 启动失败"
    log_info "YApi 已启动: http://127.0.0.1:${YAPI_PORT}"
}

do_check() {
    local state
    if [ -f "$COMPOSE_FILE" ] && command_exists docker && docker info >/dev/null 2>&1; then
        state="$(compose_cmd ps --format '{{.Service}} {{.State}}' 2>/dev/null | tr '\n' '; ' || true)"
        log_info "编排文件: ${COMPOSE_FILE}"
        log_info "服务状态: ${state:-未知}"
    else
        log_info "YApi 未部署（未找到 ${COMPOSE_FILE} 或 Docker 不可用）"
    fi
    return 0
}

do_start() { need_docker; compose_cmd start || error_exit "启动失败"; log_info "YApi 已启动"; }
do_stop() { need_docker; compose_cmd stop || error_exit "停止失败"; log_info "YApi 已停止"; }
do_status() { need_docker; compose_cmd ps || true; log_info "访问地址: http://127.0.0.1:${YAPI_PORT}"; }

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    need_docker
    log_info "停止并删除容器（保留数据目录 ${YAPI_DATA_DIR}）..."
    compose_cmd down || true
    log_info "已卸载 YApi；数据保留在 ${YAPI_DATA_DIR}"
}

usage() {
    printf '%s\n' \
        "用法: yapi.sh [install|start|stop|status|--check|--uninstall [--yes]|--help]" \
        "  install       生成编排文件并启动（默认）" \
        "  start/stop    启动/停止容器" \
        "  status        查看容器状态与访问地址" \
        "  --check       只读检查" \
        "  --uninstall   删除容器（需 --yes，保留数据目录）" \
        "环境变量: YAPI_PORT=${YAPI_PORT} YAPI_DATA_DIR=${YAPI_DATA_DIR}"
}

ACTION="install"
ASSUME_YES=0
for arg in "$@"; do
    case "$arg" in
        install) ACTION="install" ;;
        start) ACTION="start" ;;
        stop) ACTION="stop" ;;
        status) ACTION="status" ;;
        --check) ACTION="check" ;;
        --uninstall) ACTION="uninstall" ;;
        --yes|-y) ASSUME_YES=1 ;;
        --help|-h) usage; exit 0 ;;
        *) error_exit "未知参数: $arg（--help 查看用法）" ;;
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
