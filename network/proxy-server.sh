#!/bin/bash
# 代理服务 — 自动检测/启动 ClashX Meta / Clash Verge Rev / mihomo + 前端代理
#
# 架构:
#   应用 → 7890 (前端代理) → 7891 (Verge Rev 优先) / 7894 (mihomo 备用)
#   前端代理健康检查，自动切换后端
#
# 用法:
#   ./proxy-server.sh              # 无参: 检测+启动所有代理软件 + 前端代理
#   ./proxy-server.sh setup        # 安装 mihomo + 配置 + 启动
#   ./proxy-server.sh update       # 升级 mihomo
#   ./proxy-server.sh start        # 启动所有 (检测缺失则启动)
#   ./proxy-server.sh stop         # 停止
#   ./proxy-server.sh restart      # 重启本脚本管理的服务（会断开现有代理连接）
#   ./proxy-server.sh status       # 查看状态 (进程+端口+可用性)
#   ./proxy-server.sh detect       # 仅检测不启动
#   ./proxy-server.sh autostart on   # 设置开机自启
#   ./proxy-server.sh autostart off  # 取消开机自启
#   ./proxy-server.sh autostart status # 查看自启状态

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
    lsof -nP -a -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
}

# 按 PID 与 TCP LISTEN 取交集，不能把其他进程的端口当作代理端口。
find_listen_port_by_pid() {
    local pid="$1"
    lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n.*:\([0-9][0-9]*\)$/\1/p' | sort -nu
}

listener_pids() {
    lsof -nP -a -t -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | sort -u || true
}

pid_is_owned() {
    local kind="$1" pid="$2" command executable state
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    state=$(ps -p "$pid" -o stat= 2>/dev/null) || return 1
    [[ "$state" != *Z* ]] || return 1
    command=$(ps -p "$pid" -o command= 2>/dev/null) || return 1
    case "$kind" in
        front)
            executable=$(ps -p "$pid" -o comm= 2>/dev/null) || return 1
            [[ "${executable##*/}" == [Pp]ython* && "$command" == *" $FRONT_PROXY" ]]
            ;;
        mihomo)
            [[ "$command" == "$MIHOMO_BIN -d $MIHOMO_DIR -f $MIHOMO_CONFIG" ]]
            ;;
        *) return 1 ;;
    esac
}

owned_pids() {
    local kind="$1" pattern pid
    case "$kind" in
        front) pattern='proxy-failover.py' ;;
        mihomo) pattern='mihomo' ;;
        *) return 1 ;;
    esac
    while IFS= read -r pid; do
        if pid_is_owned "$kind" "$pid"; then printf '%s\n' "$pid"; fi
    done < <(pgrep -f "$pattern" 2>/dev/null || true)
}

stop_owned() {
    local kind="$1" pid attempt
    while IFS= read -r pid; do
        [[ -n "$pid" ]] || continue
        pid_is_owned "$kind" "$pid" || continue
        kill -TERM "$pid" 2>/dev/null || return 1
        for ((attempt=0; attempt<25; attempt++)); do
            pid_is_owned "$kind" "$pid" || break
            sleep 0.2
        done
        if pid_is_owned "$kind" "$pid"; then
            error "本脚本管理的 ${kind} 进程 ${pid} 未退出，请检查后处理"
            return 1
        fi
    done < <(owned_pids "$kind")
}

probe_proxy() {
    python3 "$FRONT_PROXY" --check 127.0.0.1 "$1"
}

configured_proxy_port() {
    local config="$1"
    [[ -f "$config" ]] || return 0
    awk '/^mixed-port:[[:space:]]*/ { sub(/#.*/, ""); gsub(/["\047]/, ""); if ($2 ~ /^[0-9]+$/) print $2; exit }' "$config"
}

app_proxy_port() {
    local kind="$1" port="$2" pid command
    [[ "$port" =~ ^[0-9]+$ ]] && ((port > 0 && port <= 65535)) || return 1
    while IFS= read -r pid; do
        [[ -n "$pid" ]] || continue
        command=$(ps -p "$pid" -o command= 2>/dev/null) || continue
        case "$kind" in
            clashx) [[ "$command" == *"$CLASHX_META_APP/"* || "$command" == *"$HOME/.config/clash.meta/"* ]] || continue ;;
            verge) [[ "$command" == *"$VERGE_APP/"* || "$command" == *"$VERGE_CONFIG_DIR/"* || "$command" == *'/clash-verge-service '* ]] || continue ;;
        esac
        printf '%s\n' "$port"
        return 0
    done < <(listener_pids "$port")
    return 1
}

# === ClashX Meta 检测 ===
detect_clashx_meta() {
    local pid port
    pid=$(pgrep -f "ClashX Meta" 2>/dev/null | head -1 || true)
    if [ -n "$pid" ]; then
        port=$(defaults read "${CLASHX_BUNDLE_ID}" proxyPort 2>/dev/null || echo "7890")
        # GUI 的控制端口不是代理端口；配置端口须由对应内核实际监听。
        port=$(app_proxy_port clashx "$port" || true)
        [ -n "$port" ] || port='?'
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
            port=$(configured_proxy_port "$config")
        fi
        port=$(app_proxy_port verge "$port" || true)
        [ -z "$port" ] && port="?"
        echo "running:${port}"
    else
        echo "stopped:"
    fi
}

# === mihomo 检测 ===
detect_mihomo() {
    local pid
    pid=$(owned_pids mihomo | head -1)
    if [ -n "$pid" ]; then
        if find_listen_port_by_pid "$pid" | grep -qxF "$BACKEND_PORT"; then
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
        if [ "$port" == '?' ]; then
            info 'ClashX Meta 应用已在运行，未确认其代理端口'
        else
            info "ClashX Meta 已在运行 (端口 ${port})"
        fi
        return 0
    fi
    if [ ! -d "$CLASHX_META_APP" ]; then
        warn "ClashX Meta 未安装 (${CLASHX_META_APP})"
        return 1
    fi
    info "启动 ClashX Meta..."
    open -a "ClashX Meta" 2>/dev/null || { warn 'ClashX Meta 启动失败'; return 1; }
    sleep 4
    status=$(detect_clashx_meta)
    if [[ "$status" == running:* ]]; then
        success "ClashX Meta 已启动 (端口 ${status#running:})"
    else
        warn "ClashX Meta 启动失败"
        return 1
    fi
}

# === 启动 Clash Verge Rev ===
start_verge_rev() {
    local status
    status=$(detect_verge_rev)
    if [[ "$status" == running:* ]]; then
        local port="${status#running:}"
        if [ "$port" == '?' ]; then
            info 'Clash Verge Rev 应用已在运行，未确认其代理端口'
        else
            info "Clash Verge Rev 已在运行 (端口 ${port})"
        fi
        return 0
    fi
    if [ ! -d "$VERGE_APP" ]; then
        warn "Clash Verge Rev 未安装 (${VERGE_APP})"
        return 1
    fi
    info "启动 Clash Verge Rev..."
    open -a "Clash Verge" 2>/dev/null || { warn 'Clash Verge Rev 启动失败'; return 1; }
    sleep 4
    status=$(detect_verge_rev)
    if [[ "$status" == running:* ]]; then
        success "Clash Verge Rev 已启动 (端口 ${status#running:})"
    else
        warn "Clash Verge Rev 启动失败"
        return 1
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
    if [ -n "$(owned_pids mihomo)" ]; then
        info "停止 mihomo..."
        stop_owned mihomo
    fi
    info "调用 install.sh 升级 mihomo..."
    bash "$MIHOMO_INSTALL" --user --proxy "$PROXY_URL" --update 2>&1
    if [ -x "$MIHOMO_BIN" ]; then
        success "mihomo 已升级到 $(get_current_version)"
        if [ -n "$(owned_pids front)" ]; then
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
    local port_pids pid child attempt
    port_pids=$(listener_pids "$BACKEND_PORT")
    if [ -n "$port_pids" ]; then
        while IFS= read -r pid; do
            if ! pid_is_owned mihomo "$pid"; then
                error "端口 ${BACKEND_PORT} 已被其他进程监听 (PID: ${pid})，请调整端口或手动处理"
                return 1
            fi
        done <<< "$port_pids"
        info "mihomo 已在运行（端口 ${BACKEND_PORT}），复用现有进程"
        return 0
    fi
    if [ -n "$(owned_pids mihomo)" ]; then
        error "mihomo 进程存在但未监听 ${BACKEND_PORT}，请检查日志或执行 restart"
        return 1
    fi
    if [ ! -f "$MIHOMO_CONFIG" ]; then
        error "缺少 mihomo 配置，请先执行 setup"
        return 1
    fi
    info "启动 mihomo（端口 ${BACKEND_PORT}）..."
    nohup "$MIHOMO_BIN" -d "$MIHOMO_DIR" -f "$MIHOMO_CONFIG" >/tmp/mihomo.log 2>&1 &
    child=$!
    for ((attempt=0; attempt<25; attempt++)); do
        if listener_pids "$BACKEND_PORT" | grep -qxF "$child"; then break; fi
        kill -0 "$child" 2>/dev/null || break
        sleep 0.2
    done
    if listener_pids "$BACKEND_PORT" | grep -qxF "$child"; then
        if probe_proxy "$BACKEND_PORT"; then
            success "mihomo 已就绪"
            return 0
        fi
        warn "mihomo 进程运行但代理不可用（检查 /tmp/mihomo.log）"
    else
        error "mihomo 启动失败"
    fi
    return 1
}

# === 启动前端代理 ===
start_front_proxy() {
    local port_pids pid child attempt
    command -v python3 >/dev/null 2>&1 && [ -f "$FRONT_PROXY" ] || { error '需要 Python 3 和 proxy-failover.py'; return 1; }
    port_pids=$(listener_pids "$FRONT_PORT")
    if [ -n "$port_pids" ]; then
        while IFS= read -r pid; do
            if ! pid_is_owned front "$pid"; then
                error "端口 ${FRONT_PORT} 已被其他进程监听 (PID: ${pid})，请调整端口或手动处理"
                return 1
            fi
        done <<< "$port_pids"
        info "前端代理已在运行（端口 ${FRONT_PORT}），复用现有进程"
        return 0
    fi
    if [ -n "$(owned_pids front)" ]; then
        error "前端进程存在但未监听 ${FRONT_PORT}，请检查日志或执行 restart"
        return 1
    fi
    info "启动前端代理（端口 ${FRONT_PORT}）..."
    nohup python3 "$FRONT_PROXY" >/tmp/proxy-failover.log 2>&1 &
    child=$!
    for ((attempt=0; attempt<35; attempt++)); do
        if listener_pids "$FRONT_PORT" | grep -qxF "$child"; then
            if probe_proxy "$FRONT_PORT"; then success '前端代理已就绪'; return 0; fi
            warn '前端已监听，但尚无通过代理请求检查的后端'
            return 1
        fi
        kill -0 "$child" 2>/dev/null || break
        sleep 0.2
    done
    error '前端代理启动失败，请检查 /tmp/proxy-failover.log'
    return 1
}

# === 确保所有软件运行 ===
ensure_all_running() {
    echo ""
    info "检测代理软件..."
    echo ""

    # 1. ClashX Meta
    start_clashx_meta || warn 'ClashX Meta 未启动，继续检查其他后端'

    # 2. Clash Verge Rev
    start_verge_rev || warn 'Clash Verge Rev 未启动，继续检查其他后端'

    # 3. mihomo
    if [ -x "$MIHOMO_BIN" ]; then
        start_mihomo || warn 'mihomo 未就绪，前端将使用其他健康后端'
    else
        warn "mihomo 未安装，跳过（执行 setup 安装）"
    fi

    # 4. 前端代理
    start_front_proxy
}

# === 停止 ===
stop_all() {
    info "停止前端代理..."
    stop_owned front
    info "停止 mihomo..."
    stop_owned mihomo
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
    if [ -n "$(owned_pids front)" ]; then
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
    if probe_proxy "$FRONT_PORT"; then
        success "  7890 → 可用"
    else
        error "  7890 → 不可用"
    fi
    if [[ "$vr_port" =~ ^[0-9]+$ ]]; then
        if probe_proxy "$vr_port"; then
            success "  ${vr_port} (Verge) → 可用"
        else
            warn "  ${vr_port} (Verge) → 不可用"
        fi
    fi
    if [[ "$mh_port" =~ ^[0-9]+$ ]]; then
        if probe_proxy "$mh_port"; then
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
    if [ -n "$(owned_pids front)" ]; then
        status="运行中"
    fi
    printf "  %-22s %-8s %s\n" "前端代理" "(7890)" "$status"
    echo '  ? 表示配置的代理端口尚未被对应内核监听；GUI 控制端口不作为代理端口。'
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
main() {
case "${1:-}" in
    setup)
        install_mihomo
        configure_mihomo
        ensure_all_running
        echo ""
        success "代理部署完成"
        echo "  应用端口: ${FRONT_PORT}"
        echo "  优先后端: Verge Rev (7891)"
        echo "  备用后端: ${BACKEND_PORT} (mihomo)"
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
    restart)
        stop_all
        ensure_all_running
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
    '')
        ensure_all_running
        echo ""
        success "代理已后台启动 (应用端口 ${FRONT_PORT})"
        echo ""
        echo "提示: 如需开机自启, 执行 $0 autostart on"
        echo "查看自启状态: $0 autostart status"
        ;;
    -h|--help|help)
        echo "用法: $0 [start|stop|restart|status|detect|setup|update|autostart {on|off|status}]"
        echo 'start 复用已运行实例；restart 会断开现有代理连接。'
        echo 'PROXY_HEALTH_URL 设置检查地址，默认 https://www.google.com/generate_204。'
        echo 'PROXY_HEALTH_STATUS 设置预期 HTTP 状态码，默认 204。'
        ;;
    *) error "未知命令: $1"; return 2 ;;
esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
