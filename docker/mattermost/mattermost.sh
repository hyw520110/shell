#!/usr/bin/env bash
#
# 脚本名称: mattermost.sh
# 功能说明: 使用 Docker Compose 部署 Mattermost（Postgres + Mattermost），支持启停/状态/卸载
# 作者: ops
# 日期: 2026-12-26
# 版本: 1.0.0
#
# 安装模式: docker-compose
#
# 用法:
#   bash mattermost.sh install        安装并启动（默认）
#   bash mattermost.sh start          启动
#   bash mattermost.sh stop           停止
#   bash mattermost.sh status         查看状态
#   bash mattermost.sh --check        只读检查
#   bash mattermost.sh --uninstall --yes
#   bash mattermost.sh --help
#
# 环境变量:
#   MM_VERSION       镜像版本（默认 10.2.0）
#   MM_PORT          宿主机端口（默认 8065）
#   MM_DATA_DIR      数据目录（默认 ${HOME}/.local/share/mattermost）
#   MM_DB_PASSWORD   Postgres 密码（不指定则首次随机生成并写入 .env）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MM_VERSION="${MM_VERSION:-10.2.0}"
MM_PORT="${MM_PORT:-8065}"
MM_DATA_DIR="${MM_DATA_DIR:-${HOME}/.local/share/mattermost}"
COMPOSE_FILE="${MM_DATA_DIR}/docker-compose.yml"
ENV_FILE="${MM_DATA_DIR}/.env"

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
    mkdir -p "$MM_DATA_DIR"
    if [ ! -f "$ENV_FILE" ]; then
        local pass
        pass="${MM_DB_PASSWORD:-}"
        if [ -z "$pass" ]; then
            if command_exists openssl; then
                pass="$(openssl rand -hex 16)"
            else
                pass="$(date +%s)-mattermost"
                log_warn "未找到 openssl，使用时间戳生成初始密码，请尽快修改"
            fi
        fi
        umask 077
        printf 'MM_DB_PASSWORD=%s\nMM_VERSION=%s\nMM_PORT=%s\n' "$pass" "$MM_VERSION" "$MM_PORT" > "$ENV_FILE"
        chmod 600 "$ENV_FILE"
    fi
    if [ ! -f "$COMPOSE_FILE" ]; then
        cat > "$COMPOSE_FILE" <<EOF
services:
  db:
    image: postgres:16-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: mattermost
      POSTGRES_PASSWORD: \${MM_DB_PASSWORD}
      POSTGRES_DB: mattermost
    volumes:
      - ./pgdata:/var/lib/postgresql/data
  app:
    image: mattermost/mattermost-team-edition:\${MM_VERSION}
    restart: unless-stopped
    depends_on:
      - db
    ports:
      - "\${MM_PORT}:8065"
    environment:
      MM_SQLSETTINGS_DRIVERNAME: postgres
      MM_SQLSETTINGS_DATASOURCE: postgres://mattermost:\${MM_DB_PASSWORD}@db:5432/mattermost?sslmode=disable&connect_timeout=10
    volumes:
      - ./mmdata:/mattermost/data
      - ./mmconfig:/mattermost/config
      - ./mmplugins:/mattermost/plugins
      - ./mmclientplugins:/mattermost/client/plugins
EOF
    fi
}

do_install() {
    command_exists docker || error_exit "未找到 docker，请先安装 Docker"
    docker info >/dev/null 2>&1 || error_exit "Docker daemon 未运行或当前用户无权限"
    write_files
    log_info "启动 Mattermost ${MM_VERSION}（端口 ${MM_PORT}）..."
    compose_cmd up -d || error_exit "Mattermost 启动失败"
    log_info "Mattermost 已启动: http://127.0.0.1:${MM_PORT}（数据目录 ${MM_DATA_DIR}）"
}

do_check() {
    local state
    if [ -f "$COMPOSE_FILE" ] && command_exists docker && docker info >/dev/null 2>&1; then
        state="$(compose_cmd ps --format '{{.Service}} {{.State}}' 2>/dev/null | tr '\n' '; ' || true)"
        log_info "编排文件: ${COMPOSE_FILE}"
        log_info "服务状态: ${state:-未知}"
    else
        log_info "Mattermost 未部署（未找到 ${COMPOSE_FILE} 或 Docker 不可用）"
    fi
    return 0
}

do_start() { need_docker; compose_cmd start || error_exit "启动失败"; log_info "Mattermost 已启动"; }
do_stop() { need_docker; compose_cmd stop || error_exit "停止失败"; log_info "Mattermost 已停止"; }

do_status() {
    need_docker
    compose_cmd ps || true
    log_info "访问地址: http://127.0.0.1:${MM_PORT}"
}

do_uninstall() {
    [ "${ASSUME_YES:-0}" = "1" ] || error_exit "卸载需要显式传 --yes"
    need_docker
    log_info "停止并删除容器（保留数据目录 ${MM_DATA_DIR}）..."
    compose_cmd down || true
    log_info "已卸载 Mattermost；数据保留在 ${MM_DATA_DIR}，如需清理请手动删除"
}

usage() {
    printf '%s\n' \
        "用法: mattermost.sh [install|start|stop|status|--check|--uninstall [--yes]|--help]" \
        "  install       生成编排文件并启动（默认）" \
        "  start/stop    启动/停止容器" \
        "  status        查看容器状态与访问地址" \
        "  --check       只读检查" \
        "  --uninstall   删除容器（需 --yes，保留数据目录）" \
        "环境变量: MM_VERSION=${MM_VERSION} MM_PORT=${MM_PORT} MM_DATA_DIR=${MM_DATA_DIR}"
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
