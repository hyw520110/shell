#!/bin/bash
# 代理冗余部署 — 安装/升级 Clash Meta + 启动前端代理
#
# 架构:
#   应用 → 7890 (前端代理) → 7891 (Verge Rev) 或 7892 (Clash Meta)
#   前端代理健康检查，自动切换后端
#
# 用法:
#   ./proxy-redundancy.sh setup     # 安装 mihomo + 启动前端代理
#   ./proxy-redundancy.sh update    # 升级 mihomo 到最新版
#   ./proxy-redundancy.sh start     # 仅启动（mihomo 已就绪）
#   ./proxy-redundancy.sh stop      # 停止
#   ./proxy-redundancy.sh status    # 查看状态

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FRONT_PROXY="${SCRIPT_DIR}/proxy-failover.py"
MIHOMO_INSTALL="${SCRIPT_DIR}/mihomo/install.sh"
MIHOMO_BIN="${HOME}/.local/bin/mihomo"
MIHOMO_CONFIG="${HOME}/.config/mihomo/config.yaml"
MIHOMO_DIR="${HOME}/.config/mihomo"
MIHOMO_VERSION_FILE="${MIHOMO_DIR}/.version"
FRONT_PORT=7890
BACKEND_PORT=7892
PROXY_URL="http://127.0.0.1:7890"

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
NC=$'\033[0m'
info()    { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
success() { echo -e "${GREEN}[SUCCESS]${NC} $*" >&2; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# === 版本检测 ===
get_current_version() {
    if [ -x "$MIHOMO_BIN" ]; then
        "$MIHOMO_BIN" -v 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1 | sed 's/^v//'
        return 0
    fi
    echo ""
}

# === 安装 mihomo（调用 install.sh）===
install_mihomo() {
    if [ -x "$MIHOMO_BIN" ]; then
        info "mihomo 已安装: $MIHOMO_BIN ($(get_current_version))"
        return 0
    fi

    if [ ! -x "$MIHOMO_INSTALL" ]; then
        error "未找到 mihomo 安装脚本: $MIHOMO_INSTALL"
        return 1
    fi

    info "调用 install.sh 安装 mihomo（用户级，通过代理 ${PROXY_URL}）..."
    bash "$MIHOMO_INSTALL" --user --proxy "$PROXY_URL" --install 2>&1
    if [ -x "$MIHOMO_BIN" ]; then
        success "mihomo 安装完成: $MIHOMO_BIN ($(get_current_version))"
    else
        error "mihomo 安装失败"
        return 1
    fi
}

# === 升级 mihomo（调用 install.sh）===
update_mihomo() {
    if ! [ -x "$MIHOMO_BIN" ]; then
        error "mihomo 未安装，请先执行 setup"
        return 1
    fi

    if [ ! -x "$MIHOMO_INSTALL" ]; then
        error "未找到 mihomo 安装脚本: $MIHOMO_INSTALL"
        return 1
    fi

    local current
    current=$(get_current_version)
    info "当前版本: ${current:-未知}"

    # 停止运行中的 mihomo
    if pgrep -f "$MIHOMO_BIN" >/dev/null 2>&1; then
        info "停止 mihomo..."
        pkill -f "$MIHOMO_BIN" 2>/dev/null || true
        sleep 2
    fi

    info "调用 install.sh 升级 mihomo..."
    bash "$MIHOMO_INSTALL" --user --proxy "$PROXY_URL" --update 2>&1
    if [ -x "$MIHOMO_BIN" ]; then
        success "mihomo 已升级到 $(get_current_version)"
        # 重新启动
        if pgrep -f "proxy-failover.py" >/dev/null 2>&1; then
            info "重新启动 mihomo..."
            start_mihomo
        fi
    else
        error "升级失败"
        return 1
    fi
}

# === 配置 mihomo ===
configure_mihomo() {
    # 如果已有配置则不覆盖
    if [ -f "$MIHOMO_CONFIG" ] && grep -q "mixed-port: ${BACKEND_PORT}" "$MIHOMO_CONFIG" 2>/dev/null; then
        info "mihomo 配置已存在且端口正确，跳过"
        return 0
    fi

    # 优先从 ClashX Meta 导入配置（有订阅）
    local clashx_config="/Users/mac/.config/clash.meta/config.yaml"
    if [ -f "$clashx_config" ]; then
        info "从 ClashX Meta 导入配置..."
        cp "$clashx_config" "$MIHOMO_CONFIG"
        sed -i '' "s/mixed-port: 7890/mixed-port: ${BACKEND_PORT}/" "$MIHOMO_CONFIG"
        # 改 external-controller 端口避免冲突
        sed -i '' 's/9090/9092/g' "$MIHOMO_CONFIG"
        success "配置导入完成（端口 ${BACKEND_PORT}）"
        return 0
    fi

    info "生成默认 mihomo 配置（端口 ${BACKEND_PORT}）..."
    cat > "$MIHOMO_CONFIG" << EOF
# Clash Meta 配置 — 冗余后端
mixed-port: ${BACKEND_PORT}
allow-lan: false
mode: rule
log-level: warning
external-controller: 127.0.0.1:9092

proxies: []
rules:
  - MATCH,DIRECT
EOF
    success "mihomo 配置完成（请手动导入订阅）"
}

# === 启动 mihomo ===
start_mihomo() {
    if ! [ -x "$MIHOMO_BIN" ]; then
        error "mihomo 未安装，请先执行 setup"
        return 1
    fi

    # 停止已有 mihomo
    pkill -f "$MIHOMO_BIN" 2>/dev/null || true
    sleep 2

    info "启动 mihomo（端口 ${BACKEND_PORT}）..."
    nohup "$MIHOMO_BIN" -d "$MIHOMO_DIR" -f "$MIHOMO_CONFIG" >/tmp/mihomo.log 2>&1 &

    # 等待就绪
    for i in $(seq 1 10); do
        if curl -s --connect-timeout 2 -x http://127.0.0.1:${BACKEND_PORT} https://www.google.com -o /dev/null 2>/dev/null; then
            success "mihomo 已就绪"
            return 0
        fi
        sleep 1
    done

    # 检查进程是否存活
    if pgrep -f "$MIHOMO_BIN" >/dev/null 2>&1; then
        warn "mihomo 进程运行但代理不可用（检查 /tmp/mihomo.log）"
    else
        error "mihomo 启动失败"
    fi
    return 0
}

# === 启动前端代理 ===
start_front_proxy() {
    # 停止 ClashX Meta（占用 7890）
    if pgrep -f "ClashX Meta" >/dev/null 2>&1; then
        info "停止 ClashX Meta（释放 7890）..."
        osascript -e 'quit app "ClashX Meta"' 2>/dev/null || true
        sleep 2
        pkill -9 -f "ClashX.meta\|com.metacubex.ClashX" 2>/dev/null || true
        sleep 2
    fi

    if pgrep -f "proxy-failover.py" >/dev/null 2>&1; then
        info "前端代理已在运行"
        return 0
    fi

    info "启动前端代理（端口 ${FRONT_PORT}）..."
    nohup python3 "$FRONT_PROXY" >/tmp/proxy-failover.log 2>&1 &
    sleep 3

    if pgrep -f "proxy-failover.py" >/dev/null 2>&1; then
        success "前端代理已启动"
    else
        error "前端代理启动失败"
        cat /tmp/proxy-failover.log 2>/dev/null | tail -5
        return 1
    fi
}

# === 停止 ===
stop_all() {
    info "停止前端代理..."
    pkill -f "proxy-failover.py" 2>/dev/null || true
    info "停止 mihomo..."
    pkill -f "$MIHOMO_BIN" 2>/dev/null || true
    success "已停止"
}

# === 状态 ===
show_status() {
    echo "=== 代理冗余状态 ==="
    echo ""
    echo "前端代理 (端口 ${FRONT_PORT}):"
    if pgrep -f "proxy-failover.py" >/dev/null 2>&1; then
        success "  运行中"
    else
        warn "  未运行"
    fi
    echo ""
    echo "后端 1 — Clash Verge Rev (端口 7891):"
    if curl -s --connect-timeout 2 -x http://127.0.0.1:7891 https://www.google.com -o /dev/null 2>/dev/null; then
        success "  可用"
    else
        error "  不可用"
    fi
    echo ""
    echo "后端 2 — Clash Meta (端口 ${BACKEND_PORT}):"
    if [ -x "$MIHOMO_BIN" ]; then
        success "  已安装 ($(get_current_version))"
        if pgrep -f "$MIHOMO_BIN" >/dev/null 2>&1; then
            if curl -s --connect-timeout 2 -x http://127.0.0.1:${BACKEND_PORT} https://www.google.com -o /dev/null 2>/dev/null; then
                success "  运行中，可代理"
            else
                warn "  运行中但代理不可用（可能未配置订阅）"
            fi
        else
            warn "  未运行"
        fi
    else
        error "  未安装"
    fi
    echo ""
    echo "应用请使用端口: ${FRONT_PORT}"
}

# === 主流程 ===
case "${1:-}" in
    setup)
        install_mihomo
        configure_mihomo
        start_mihomo
        start_front_proxy
        echo ""
        success "代理冗余部署完成"
        echo "  应用端口: ${FRONT_PORT}"
        echo "  后端 1:  7891 (Clash Verge Rev)"
        echo "  后端 2:  ${BACKEND_PORT} (Clash Meta)"
        ;;
    update)
        update_mihomo
        ;;
    start)
        start_mihomo
        start_front_proxy
        ;;
    stop)
        stop_all
        ;;
    status)
        show_status
        ;;
    *)
        echo "用法: $0 {setup|update|start|stop|status}"
        exit 1
        ;;
esac
