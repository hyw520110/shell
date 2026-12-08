#!/bin/bash
# 代理服务 — 自动检测/启动 ClashX Meta / Clash Verge Rev / mihomo + 前端代理
#
# 架构:
#   应用 → 7890 (前端代理) → 7894 (mihomo 主后端) / 7891 (Verge Rev 备后端)
#   前端代理健康检查，自动切换后端
#
# 用法:
#   ./proxy-server.sh              # 无参: 检测+启动所有代理软件 + 前端代理
#   ./proxy-server.sh setup        # 安装 mihomo + 配置 + 启动
#   ./proxy-server.sh update       # 升级 mihomo
#   ./proxy-server.sh start        # 启动所有 (检测缺失则启动)
#   ./proxy-server.sh stop         # 停止
#   ./proxy-server.sh status       # 查看状态 (进程+端口+可用性)
#   ./proxy-server.sh detect       # 仅检测不启动
#   ./proxy-server.sh autostart on   # 设置开机自启
#   ./proxy-server.sh autostart off  # 取消开机自启
#   ./proxy-server.sh autostart status # 查看自启状态

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FRONT_PROXY="${SCRIPT_DIR}/proxy-failover.py"
MIHOMO_INSTALL="${SCRIPT_DIR}/mihomo/install.sh"
MIHOMO_BIN="${HOME}/.local/bin/mihomo"
MIHOMO_CONFIG="${HOME}/.config/mihomo/config.yaml"
MIHOMO_DIR="${HOME}/.config/mihomo"
FRONT_PORT=7890
BACKEND_PORT=7894
PROXY_URL="http://127.0.0.1:7890"

# ClashX Meta
CLASHX_BUNDLE_ID="com.metacubex.ClashX.meta"
CLASHX_META_APP="/Applications/ClashX Meta.app"

# Clash Verge Rev
VERGE_APP="/Applications/Clash Verge.app"
VERGE_CONFIG_DIR="${HOME}/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
NC=$'\033[0m'
info()    { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
success() { echo -e "${GREEN}[SUCCESS]${NC} $*" >&2; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# === 通用工具 ===
get_current_version() {
    if [ -x "$MIHOMO_BIN" ]; then
        "$MIHOMO_BIN" -v 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1 | sed 's/^v//'
        return 0
    fi
    echo ""
}

# 检测端口是否在监听
port_listening() {
    local port="$1"
    lsof -i :${port} -sTCP:LISTEN >/dev/null 2>&1
}

# 通过进程名检测监听端口
find_listen_port_by_pid() {
    local pid="$1"
    lsof -p "$pid" -iTCP -sTCP:LISTEN 2>/dev/null | awk '/LISTEN/{print $9}' | sed 's/.*://' | head -1
}

# === ClashX Meta 检测 ===
detect_clashx_meta() {
    local pid port
    pid=$(pgrep -f "ClashX Meta" 2>/dev/null | head -1 || true)
    if [ -n "$pid" ]; then
        port=$(defaults read "${CLASHX_BUNDLE_ID}" proxyPort 2>/dev/null || echo "7890")
        # 优先用实际监听端口
        local actual_port
        actual_port=$(find_listen_port_by_pid "$pid" 2>/dev/null || true)
        [ -n "$actual_port" ] && port="$actual_port"
        echo "running:${port}"
    else
        echo "stopped:"
    fi
}

# === Clash Verge Rev 检测 ===
detect_verge_rev() {
    local pid port
    pid=$(pgrep -f "Clash Verge" 2>/dev/null | head -1 || true)
    if [ -n "$pid" ]; then
        # 尝试从配置文件读取端口
        port=""
        local config="${VERGE_CONFIG_DIR}/config.yaml"
        if [ -f "$config" ]; then
            port=$(grep "^mixed-port:" "$config" 2>/dev/null | awk '{print $2}' || true)
        fi
        # 回退到实际监听端口
        if [ -z "$port" ]; then
            port=$(find_listen_port_by_pid "$pid" 2>/dev/null || true)
        fi
        [ -z "$port" ] && port="?"
        echo "running:${port}"
    else
        echo "stopped:"
    fi
}

# === mihomo 检测 ===
detect_mihomo() {
    local pid
    pid=$(pgrep -f "$MIHOMO_BIN" 2>/dev/null | head -1 || true)
    if [ -n "$pid" ]; then
        if port_listening "${BACKEND_PORT}" 2>/dev/null; then
            echo "running:${BACKEND_PORT}"
        else
            echo "running:${BACKEND_PORT}(未监听)"
        fi
    else
        echo "stopped:"
    fi
}

# === 启动 ClashX Meta ===
start_clashx_meta() {
    local status
    status=$(detect_clashx_meta)
    if [[ "$status" == running:* ]]; then
        local port="${status#running:}"
        info "ClashX Meta 已在运行 (端口 ${port})"
        return 0
    fi
    if [ ! -d "$CLASHX_META_APP" ]; then
        warn "ClashX Meta 未安装 (${CLASHX_META_APP})"
        return 1
    fi
    info "启动 ClashX Meta..."
    open -a "ClashX Meta" 2>/dev/null || true
    sleep 4
    status=$(detect_clashx_meta)
    if [[ "$status" == running:* ]]; then
        success "ClashX Meta 已启动 (端口 ${status#running:})"
    else
        warn "ClashX Meta 启动失败"
    fi
}

# === 启动 Clash Verge Rev ===
start_verge_rev() {
    local status
    status=$(detect_verge_rev)
    if [[ "$status" == running:* ]]; then
        local port="${status#running:}"
        info "Clash Verge Rev 已在运行 (端口 ${port})"
        return 0
    fi
    if [ ! -d "$VERGE_APP" ]; then
        warn "Clash Verge Rev 未安装 (${VERGE_APP})"
        return 1
    fi
    info "启动 Clash Verge Rev..."
    open -a "Clash Verge" 2>/dev/null || true
    sleep 4
    status=$(detect_verge_rev)
    if [[ "$status" == running:* ]]; then
        success "Clash Verge Rev 已启动 (端口 ${status#running:})"
    else
        warn "Clash Verge Rev 启动失败"
    fi
}

# === 安装 mihomo ===
install_mihomo() {
    if [ -x "$MIHOMO_BIN" ]; then
        info "mihomo 已安装: $MIHOMO_BIN ($(get_current_version))"
        return 0
    fi
    if [ ! -x "$MIHOMO_INSTALL" ]; then
        error "未找到 mihomo 安装脚本: $MIHOMO_INSTALL"
        return 1
    fi
    info "调用 install.sh 安装 mihomo（通过代理 ${PROXY_URL}）..."
    bash "$MIHOMO_INSTALL" --user --proxy "$PROXY_URL" --install 2>&1
    if [ -x "$MIHOMO_BIN" ]; then
        success "mihomo 安装完成: $MIHOMO_BIN ($(get_current_version))"
    else
        error "mihomo 安装失败"
        return 1
    fi
}

# === 升级 mihomo ===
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
    if pgrep -f "$MIHOMO_BIN" >/dev/null 2>&1; then
        info "停止 mihomo..."
        pkill -f "$MIHOMO_BIN" 2>/dev/null || true
        sleep 2
    fi
    info "调用 install.sh 升级 mihomo..."
    bash "$MIHOMO_INSTALL" --user --proxy "$PROXY_URL" --update 2>&1
    if [ -x "$MIHOMO_BIN" ]; then
        success "mihomo 已升级到 $(get_current_version)"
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
    if [ -f "$MIHOMO_CONFIG" ] && grep -q "mixed-port: ${BACKEND_PORT}" "$MIHOMO_CONFIG" 2>/dev/null; then
        info "mihomo 配置已存在且端口正确，跳过"
        return 0
    fi
    local yuanhang_config="${HOME}/.config/clash.meta/yuanhang.yaml"
    local clashx_config="${HOME}/.config/clash.meta/config.yaml"
    local import_config=""
    if [ -f "$yuanhang_config" ]; then
        info "从 yuanhang.yaml 导入配置（付费节点）..."
        import_config="$yuanhang_config"
    elif [ -f "$clashx_config" ]; then
        info "从 ClashX Meta 导入配置..."
        import_config="$clashx_config"
    fi
    if [ -n "$import_config" ]; then
        cp "$import_config" "$MIHOMO_CONFIG"
        sed -i '' "s/mixed-port: [0-9]*/mixed-port: ${BACKEND_PORT}/" "$MIHOMO_CONFIG"
        sed -i '' 's/9090/9092/g' "$MIHOMO_CONFIG"
        if ! grep -q "^external-controller:" "$MIHOMO_CONFIG" 2>/dev/null; then
            sed -i '' "/^log-level:/a external-controller: 127.0.0.1:9092" "$MIHOMO_CONFIG"
        fi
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
    # 清理端口占用
    local port_pids
    port_pids=$(lsof -ti :${BACKEND_PORT} 2>/dev/null || true)
    if [ -n "$port_pids" ]; then
        info "端口 ${BACKEND_PORT} 被占用 (PID: $port_pids)，正在释放..."
        kill -9 $port_pids 2>/dev/null || true
        sleep 2
    fi
    info "启动 mihomo（端口 ${BACKEND_PORT}）..."
    nohup "$MIHOMO_BIN" -d "$MIHOMO_DIR" -f "$MIHOMO_CONFIG" >/tmp/mihomo.log 2>&1 &
    for i in $(seq 1 10); do
        if curl -s --connect-timeout 2 -x http://127.0.0.1:${BACKEND_PORT} https://www.google.com -o /dev/null 2>/dev/null; then
            success "mihomo 已就绪"
            return 0
        fi
        sleep 1
    done
    if pgrep -f "$MIHOMO_BIN" >/dev/null 2>&1; then
        warn "mihomo 进程运行但代理不可用（检查 /tmp/mihomo.log）"
        tail -3 /tmp/mihomo.log 2>/dev/null | sed 's/^/  /' >&2
    else
        error "mihomo 启动失败"
        tail -3 /tmp/mihomo.log 2>/dev/null | sed 's/^/  /' >&2
    fi
    return 0
}

# === 启动前端代理 ===
start_front_proxy() {
    # 停止占用 7890 的进程（可能是 ClashX Meta 默认端口或残留）
    local port_pids
    port_pids=$(lsof -ti :${FRONT_PORT} 2>/dev/null || true)
    if [ -n "$port_pids" ]; then
        info "端口 ${FRONT_PORT} 被占用 (PID: $port_pids)，正在释放..."
        kill -9 $port_pids 2>/dev/null || true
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

# === 确保所有软件运行 ===
ensure_all_running() {
    echo ""
    info "检测代理软件..."
    echo ""

    # 1. ClashX Meta
    start_clashx_meta

    # 2. Clash Verge Rev
    start_verge_rev

    # 3. mihomo
    if [ -x "$MIHOMO_BIN" ]; then
        start_mihomo
    else
        warn "mihomo 未安装，跳过（执行 setup 安装）"
    fi

    # 4. 前端代理
    start_front_proxy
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
    local cx_status cx_port vr_status vr_port mh_status mh_port
    cx_status=$(detect_clashx_meta)
    cx_port="${cx_status#*:}"
    [[ "$cx_status" == "stopped:" ]] && cx_port="-"

    vr_status=$(detect_verge_rev)
    vr_port="${vr_status#*:}"
    [[ "$vr_status" == "stopped:" ]] && vr_port="-"

    mh_status=$(detect_mihomo)
    mh_port="${mh_status#*:}"
    [[ "$mh_status" == "stopped:" ]] && mh_port="-"

    fp_status="未运行"
    if pgrep -f "proxy-failover.py" >/dev/null 2>&1; then
        fp_status="运行中"
    fi

    echo "=== 代理状态 ==="
    echo ""
    printf "  %-22s %-8s %s\n" "前端代理" "(7890)" "$fp_status"
    echo ""
    printf "  %-22s %-8s %s\n" "ClashX Meta" "(${cx_port})" "$cx_status"
    printf "  %-22s %-8s %s\n" "Clash Verge Rev" "(${vr_port})" "$vr_status"
    if [ -x "$MIHOMO_BIN" ]; then
        printf "  %-22s %-8s %s\n" "mihomo" "(${mh_port})" "$mh_status"
    else
        printf "  %-22s %-8s %s\n" "mihomo" "(未安装)" "未安装"
    fi
    echo ""
    echo "  应用请使用端口: ${FRONT_PORT}"
    echo ""

    # 可用性检测
    info "可用性检测:"
    if curl -s --connect-timeout 3 -x http://127.0.0.1:${FRONT_PORT} https://www.google.com -o /dev/null 2>/dev/null; then
        success "  7890 → 可用"
    else
        error "  7890 → 不可用"
    fi
    if [ -n "$vr_port" ] && [ "$vr_port" != "-" ] && [ "$vr_port" != "?" ]; then
        if curl -s --connect-timeout 3 -x http://127.0.0.1:${vr_port} https://www.google.com -o /dev/null 2>/dev/null; then
            success "  ${vr_port} (Verge) → 可用"
        else
            warn "  ${vr_port} (Verge) → 不可用"
        fi
    fi
    if [ -n "$mh_port" ] && [ "$mh_port" != "-" ] && [ "$mh_port" != "?" ]; then
        if curl -s --connect-timeout 3 -x http://127.0.0.1:${mh_port} https://www.google.com -o /dev/null 2>/dev/null; then
            success "  ${mh_port} (mihomo) → 可用"
        else
            warn "  ${mh_port} (mihomo) → 不可用"
        fi
    fi
}

# === 仅检测 ===
detect_only() {
    echo "=== 代理软件检测 ==="
    echo ""
    local status port
    status=$(detect_clashx_meta)
    port="${status#*:}"
    [[ "$status" == "stopped:" ]] && port="-"
    printf "  %-22s %-8s %s\n" "ClashX Meta" "(${port})" "$status"
    status=$(detect_verge_rev)
    port="${status#*:}"
    [[ "$status" == "stopped:" ]] && port="-"
    printf "  %-22s %-8s %s\n" "Clash Verge Rev" "(${port})" "$status"
    status=$(detect_mihomo)
    port="${status#*:}"
    [[ "$status" == "stopped:" ]] && port="-"
    printf "  %-22s %-8s %s\n" "mihomo" "(${port})" "$status"
    echo ""
    status="未运行"
    if pgrep -f "proxy-failover.py" >/dev/null 2>&1; then
        status="运行中"
    fi
    printf "  %-22s %-8s %s\n" "前端代理" "(7890)" "$status"
}

# === 开机自启管理 ===
AUTOSTART_LABEL="com.hyw.proxy-failover"
AUTOSTART_PLIST="$HOME/Library/LaunchAgents/${AUTOSTART_LABEL}.plist"

autostart_enable() {
    mkdir -p "$HOME/Library/LaunchAgents"
    if [ -f "$AUTOSTART_PLIST" ]; then
        launchctl unload "$AUTOSTART_PLIST" 2>/dev/null || true
    fi
    cat > "$AUTOSTART_PLIST" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${AUTOSTART_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${SCRIPT_DIR}/proxy-server.sh</string>
        <string>start</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>StandardErrorPath</key>
    <string>/tmp/proxy-autostart.err</string>
    <key>StandardOutPath</key>
    <string>/tmp/proxy-autostart.log</string>
</dict>
</plist>
EOF
    launchctl load "$AUTOSTART_PLIST" 2>/dev/null || true
    success "开机自启已开启（重启后自动启动 7890 代理）"
}

autostart_disable() {
    if [ -f "$AUTOSTART_PLIST" ]; then
        launchctl unload "$AUTOSTART_PLIST" 2>/dev/null || true
        rm -f "$AUTOSTART_PLIST"
        success "开机自启已取消"
    else
        warn "开机自启未开启，无需取消"
    fi
}

autostart_status() {
    if [ -f "$AUTOSTART_PLIST" ]; then
        success "开机自启: 已开启"
    else
        warn "开机自启: 未开启"
    fi
}

# === 主流程 ===
case "${1:-}" in
    setup)
        install_mihomo
        configure_mihomo
        ensure_all_running
        echo ""
        success "代理部署完成"
        echo "  应用端口: ${FRONT_PORT}"
        echo "  后端 1:  ${BACKEND_PORT} (mihomo)"
        echo "  后端 2:  Verge Rev (自动检测)"
        ;;
    update)
        update_mihomo
        ;;
    start)
        ensure_all_running
        ;;
    stop)
        stop_all
        ;;
    status)
        show_status
        ;;
    detect)
        detect_only
        ;;
    autostart)
        case "${2:-}" in
            on)  autostart_enable ;;
            off) autostart_disable ;;
            status) autostart_status ;;
            *)
                echo "用法: $0 autostart {on|off|status}"
                exit 1
                ;;
        esac
        ;;
    *)
        ensure_all_running
        echo ""
        success "代理已后台启动 (应用端口 ${FRONT_PORT})"
        echo ""
        echo "提示: 如需开机自启, 执行 $0 autostart on"
        echo "查看自启状态: $0 autostart status"
        ;;
esac