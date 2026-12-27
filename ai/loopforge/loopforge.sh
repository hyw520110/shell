#!/usr/bin/env bash
# LoopForge 自动部署/管理脚本
# 腾讯开源自托管 AI 编码代理编排平台 (LOOP 工作流引擎)
# 库地址: https://github.com/Tencent/LoopForge
#
# 编排 CodeBuddy / Codex / Claude Code / OpenCode / Cursor CLI 等 10 种编码代理
# Docker + MySQL 部署，Web 控制台 :8090
#
# 安装方式: git clone → ./start.sh (拉取 GHCR 官方镜像，自动创建 MySQL + 平台服务)
# 更新:     cd ~/loopforge && git pull && ./start.sh
#
# 兼容 Bash 3.2+ (macOS)
#
# 用法:
#   bash loopforge.sh                 安装 / 更新 LoopForge
#   bash loopforge.sh --start         启动服务
#   bash loopforge.sh --stop          停止服务
#   bash loopforge.sh --restart       重启服务
#   bash loopforge.sh --logs          查看日志
#   bash loopforge.sh --check         仅检查状态
#   bash loopforge.sh --uninstall     停止并删除容器与代码
#   bash loopforge.sh --yes           非交互模式
#
# 环境变量:
#   LOOPFORGE_DIR   代码目录 (默认 ~/loopforge)
#   MIRROR          GHCR 镜像源: ghcr.io | ghcr.nju.edu.cn (默认自动探测)
#   LOOPFORGE_PORT  服务端口 (默认 8090)

set -euo pipefail

SCRIPT_NAME="loopforge.sh"
LOOPFORGE_DIR="${LOOPFORGE_DIR:-$HOME/loopforge}"
REPO_URL="https://github.com/Tencent/LoopForge.git"
PORT="${LOOPFORGE_PORT:-8090}"
ASSUME_YES=false
ACTION="install"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
log_success() { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step()    { echo -e "${CYAN}[INFO]${NC} $*" >&2; }
die()         { log_error "$*"; exit 1; }

# ---------- 参数解析 ----------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --start)     ACTION="start" ;;
        --stop)      ACTION="stop" ;;
        --restart)   ACTION="restart" ;;
        --logs)      ACTION="logs" ;;
        --check)     ACTION="check" ;;
        --uninstall) ACTION="uninstall" ;;
        --yes|-y)    ASSUME_YES=true ;;
        --help|-h)
            echo "用法: bash $SCRIPT_NAME [--start|--stop|--restart|--logs|--check|--uninstall|--yes]"
            exit 0 ;;
        *) die "未知参数: $1" ;;
    esac
    shift
done

# ---------- 前置检查 ----------
check_prerequisites() {
    local missing=()

    # Docker 由 Docker Desktop 或 Kiri (轻量替代, bash docker/kiri.sh install) 提供
    command -v docker >/dev/null 2>&1 || missing+=("docker (Docker Desktop 或 Kiri)")
    command -v git >/dev/null 2>&1 || missing+=("git")
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    # Docker Compose (plugin 或 legacy)
    if command -v docker >/dev/null 2>&1; then
        if ! docker compose version >/dev/null 2>&1 && ! command -v docker-compose >/dev/null 2>&1; then
            missing+=("docker compose")
        fi
    fi
    if ! python3 --version >/dev/null 2>&1; then
        missing+=("python3")
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "缺少依赖: ${missing[*]}"
        log_info "macOS 用 Homebrew: brew install git python3"
        log_info "Docker 推荐 Kiri (轻量，~100MB): bash docker/kiri.sh install"
        log_info "或 Docker Desktop (较重): brew install --cask docker"
        return 1
    fi
    return 0
}

# ---------- 服务状态 ----------
is_running() {
    # 优先检查端口
    if lsof -i ":$PORT" -t >/dev/null 2>&1; then
        return 0
    fi
    # 回退检查 docker 容器
    local containers
    containers=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -i 'loopforge\|platform' || true)
    [[ -n "$containers" ]]
}

# ---------- check ----------
cmd_check() {
    log_info "检查 LoopForge 部署状态..."

    if ! check_prerequisites; then
        log_warn "依赖不完整"
    fi

    if [[ ! -d "$LOOPFORGE_DIR" ]]; then
        log_warn "代码目录不存在: $LOOPFORGE_DIR"
        log_info "运行 bash $SCRIPT_NAME 安装"
        return 0
    fi

    if is_running; then
        local ver=""
        ver=$(cd "$LOOPFORGE_DIR" && git log --oneline -1 2>/dev/null | head -1 || true)
        log_success "LoopForge 正在运行 (端口 $PORT)"
        [[ -n "$ver" ]] && log_info "当前版本: $ver"
    else
        log_warn "LoopForge 未在端口 $PORT 监听"
    fi

    # 容器状态
    local containers
    containers=$(cd "$LOOPFORGE_DIR" && docker compose ps --format json 2>/dev/null || true)
    if [[ -n "$containers" ]]; then
        log_info "Docker 容器:"
        echo "$containers" | head -5
    fi
}

# ---------- install ----------
cmd_install() {
    check_prerequisites || die "请安装依赖后重试"

    log_step "克隆代码到 $LOOPFORGE_DIR..."
    if [[ ! -d "$LOOPFORGE_DIR/.git" ]]; then
        if [[ -d "$LOOPFORGE_DIR" ]]; then
            log_warn "$LOOPFORGE_DIR 已存在但非 git 仓库，将重新克隆"
            rm -rf "$LOOPFORGE_DIR"
        fi
        git clone "$REPO_URL" "$LOOPFORGE_DIR"
    else
        log_info "代码已存在，拉取更新..."
        cd "$LOOPFORGE_DIR"
        git pull --ff-only || log_warn "git pull 失败，使用现有代码"
    fi

    cd "$LOOPFORGE_DIR"

    # 非交互模式
    local yes_env=""
    if $ASSUME_YES; then
        yes_env="LOOPFORGE_YES=1"
    fi

    # MIRROR 透传
    local mirror_env=""
    if [[ -n "${MIRROR:-}" ]]; then
        mirror_env="MIRROR=$MIRROR"
    fi

    log_step "运行 LoopForge 安装器..."
    log_info "首次运行将拉取官方 GHCR 镜像 + 创建 MySQL 与平台服务"
    log_info "启动后访问 http://localhost:$PORT"

    env $yes_env $mirror_env bash ./start.sh

    # 验证
    if is_running; then
        log_success "LoopForge 已启动: http://localhost:$PORT"
    else
        log_warn "安装完成但服务未监听 $PORT，请运行 bash $SCRIPT_NAME --check 诊断"
    fi
}

# ---------- start / stop / restart / logs ----------
cmd_start() {
    [[ -d "$LOOPFORGE_DIR" ]] || die "请先安装: bash $SCRIPT_NAME"
    cd "$LOOPFORGE_DIR"
    bash ./start.sh
}

cmd_stop() {
    [[ -d "$LOOPFORGE_DIR" ]] || { log_info "未安装"; return 0; }
    cd "$LOOPFORGE_DIR"
    bash ./start.sh stop
}

cmd_restart() {
    [[ -d "$LOOPFORGE_DIR" ]] || die "请先安装: bash $SCRIPT_NAME"
    cd "$LOOPFORGE_DIR"
    bash ./start.sh restart
}

cmd_logs() {
    [[ -d "$LOOPFORGE_DIR" ]] || die "请先安装: bash $SCRIPT_NAME"
    cd "$LOOPFORGE_DIR"
    bash ./start.sh logs
}

# ---------- uninstall ----------
cmd_uninstall() {
    log_warn "将停止并删除 LoopForge 容器与 $LOOPFORGE_DIR"
    if ! $ASSUME_YES; then
        local confirm
        read -r -p "确认卸载? [y/N] " confirm
        [[ ! "$confirm" =~ ^[Yy]$ ]] && { log_info "已取消"; return 0; }
    fi

    if [[ -d "$LOOPFORGE_DIR" ]]; then
        cd "$LOOPFORGE_DIR"
        bash ./start.sh stop 2>/dev/null || true
        docker compose down -v 2>/dev/null || true
        log_success "容器已停止并清理"
        rm -rf "$LOOPFORGE_DIR"
        log_success "代码目录已删除: $LOOPFORGE_DIR"
    else
        log_info "代码目录不存在，跳过"
    fi
}

# ---------- 主流程 ----------
case "$ACTION" in
    check)     cmd_check ;;
    install)   cmd_install ;;
    start)     cmd_start ;;
    stop)      cmd_stop ;;
    restart)   cmd_restart ;;
    logs)      cmd_logs ;;
    uninstall) cmd_uninstall ;;
esac
