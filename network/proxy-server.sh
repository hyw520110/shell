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
#   ./proxy-server.sh stop         # 停止冗余，保留一个代理直连 7890
#   ./proxy-server.sh stop -f      # 全部退出，释放所有资源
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
    local pids
    pids=$(lsof -nP -a -t -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | sort -u || true)
    if [ -z "$pids" ]; then
        # macOS lsof 已知问题：某些 LISTEN socket 抓不到，用 netstat -anv 兜底找 PID
        pids=$(netstat -anv 2>/dev/null | grep -E "127\.0\.0\.1\.${1}\s" | grep LISTEN | awk '{print $NF}' | sort -u || true)
        # 过滤掉非数字（netstat 最后一列可能是 PID 也可能不是）
        pids=$(echo "$pids" | grep -E '^[0-9]+$' || true)
    fi
    echo "$pids"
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

# 测试代理延迟（秒），不可达返回空
proxy_latency() {
    local port="$1" result
    result=$(curl -x http://127.0.0.1:"$port" -s --max-time 5 -o /dev/null -w '%{time_total}' https://www.google.com/generate_204 2>/dev/null || true)
    [[ "$result" =~ ^[0-9.]+$ ]] && echo "$result" || echo ""
}

# 停止 ClashX Meta（GUI + root 内核）
stop_clashx_meta() {
    osascript -e 'tell application "ClashX Meta" to quit' 2>/dev/null || true
    # 等待 GUI 退出
    for ((attempt=0; attempt<10; attempt++)); do
        pgrep -f "ClashX Meta" >/dev/null 2>&1 || break
        sleep 1
    done
    # 杀 root 内核进程
    local kernel_pids pid
    for ((attempt=0; attempt<3; attempt++)); do
        kernel_pids=$(pgrep -f 'com.metacubex.ClashX\|ProxyConfigHelper.meta' 2>/dev/null || true)
        [ -z "$kernel_pids" ] && break
        while IFS= read -r pid; do
            [ -n "$pid" ] || continue
            kill_with_admin "$pid"
        done <<< "$kernel_pids"
        sleep 1
    done
    sleep 1
}

# 停止 Clash Verge Rev（GUI + root 内核）
stop_verge_rev() {
    osascript -e 'tell application "Clash Verge" to quit' 2>/dev/null || true
    # 等待 GUI 退出
    for ((attempt=0; attempt<10; attempt++)); do
        pgrep -f "Clash Verge" >/dev/null 2>&1 || break
        sleep 1
    done
    # 杀 root 内核进程（verge-mihomo + clash-verge-service）
    local kernel_pids pid
    for ((attempt=0; attempt<3; attempt++)); do
        kernel_pids=$(pgrep -f 'verge-mihomo\|clash-verge-service' 2>/dev/null || true)
        [ -z "$kernel_pids" ] && break
        while IFS= read -r pid; do
            [ -n "$pid" ] || continue
            kill_with_admin "$pid"
        done <<< "$kernel_pids"
        sleep 1
    done
    sleep 1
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
        # 只匹配内核进程（GUI 进程端口是控制端口不是代理端口）
        case "$kind" in
            clashx) [[ "$command" == *"com.metacubex.ClashX"* ]] || continue ;;
            verge) [[ "$command" == *"verge-mihomo"* ]] || continue ;;
        esac
        printf '%s\n' "$port"
        return 0
    done < <(listener_pids "$port")
    # lsof 找不到（root 进程），用 netstat -anv 兜底：端口+PID 对应
    local net_port net_pid command
    while IFS= read -r net_port; do
        [[ "$net_port" =~ ^[0-9]+$ ]] || continue
        # netstat -anv 第 9 列是 PID
        local port_pids
        port_pids=$(netstat -anv 2>/dev/null | grep "127.0.0.1.${net_port}\s" | grep LISTEN | awk '{print $9}' | grep -E '^[0-9]+$' | sort -u || true)
        [[ -n "$port_pids" ]] || continue
        while IFS= read -r net_pid; do
            [[ -n "$net_pid" ]] || continue
            command=$(ps -p "$net_pid" -o command= 2>/dev/null) || continue
            # 只匹配内核进程
            case "$kind" in
                clashx) [[ "$command" == *"com.metacubex.ClashX"* ]] || continue ;;
                verge) [[ "$command" == *"verge-mihomo"* ]] || continue ;;
            esac
            printf '%s\n' "$net_port"
            return 0
        done <<< "$port_pids"
    done < <(netstat -an 2>/dev/null | grep LISTEN | awk '{split($4,a,"."); print a[5]}' | grep -E '^[0-9]+$' | sort -u || true)
    return 1
}

# === ClashX Meta 检测 ===
detect_clashx_meta() {
    local pid port
    pid=$(pgrep -f "ClashX Meta" 2>/dev/null | head -1 || true)
    if [ -n "$pid" ]; then
        port=$(defaults read "${CLASHX_BUNDLE_ID}" proxyPort 2>/dev/null || echo "7890")
        # 端口 0 或空 = 未配置，用默认 7892
        [[ "$port" =~ ^[0-9]+$ ]] && ((port > 0)) || port=7892
        # GUI 的控制端口不是代理端口；配置端口须由对应内核实际监听。
        local verified_port
        verified_port=$(app_proxy_port clashx "$port" || true)
        if [ -n "$verified_port" ]; then
            echo "running:${verified_port}"
        else
            # 无法验证（root 内核），但 GUI 在运行，信任 defaults
            echo "running:${port}*"
        fi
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
        # 验证内核进程是否实际监听（root 进程 lsof 可能抓不到）
        local verified_port
        verified_port=$(app_proxy_port verge "$port" || true)
        if [ -n "$verified_port" ]; then
            echo "running:${verified_port}"
        elif [ -n "$port" ]; then
            # 无法验证但配置有端口，信任配置（内核可能是 root 进程）
            echo "running:${port}*"
        else
            echo "running:?"
        fi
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
        port="${port%\*}"  # 去掉 * 后缀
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
    # 启动前检查配置端口是否与前端代理冲突
    local configured_port
    configured_port=$(defaults read "${CLASHX_BUNDLE_ID}" proxyPort 2>/dev/null || echo "7890")
    # 端口 0 或空 = 未配置，设为默认 7892
    [[ "$configured_port" =~ ^[0-9]+$ ]] && ((configured_port > 0)) || configured_port=7892
    if [ "$configured_port" = "$FRONT_PORT" ]; then
        info "ClashX Meta 配置端口 ${configured_port} 与前端代理冲突，更改为 7892..."
        defaults write "${CLASHX_BUNDLE_ID}" proxyPort 7892 2>/dev/null || true
        configured_port=7892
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
        port="${port%\*}"  # 去掉 * 后缀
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

# 管理员权限 kill（用于 root 进程如 ClashX Meta 内核）
kill_with_admin() {
    local pid="$1"
    osascript -e "do shell script \"kill -9 ${pid}\" with administrator privileges" >/dev/null 2>&1
}

# 将占用 7890 的已知代理软件配置端口改走，避免重启后再次抢占前端端口。
rehome_proxy_port() {
    local software="$1"
    case "$software" in
        clashx)
            info "将 ClashX Meta 代理端口从 ${FRONT_PORT} 调整为 7892..."
            defaults write "${CLASHX_BUNDLE_ID}" proxyPort 7892 2>/dev/null || true
            ;;
        verge)
            local f changed=false
            info "将 Clash Verge Rev 代理端口从 ${FRONT_PORT} 调整为 7891..."
            # config.yaml / clash-verge.yaml 保存配置与运行态，verge.yaml 保存 GUI 的端口设置；
            # 只改其中一个会在 Verge 重启时被另一个覆盖回 7890。
            for f in "${VERGE_CONFIG_DIR}/config.yaml" "${VERGE_CONFIG_DIR}/clash-verge.yaml"; do
                [ -f "$f" ] || continue
                sed -i '' "s/^mixed-port:[[:space:]]*[0-9][0-9]*/mixed-port: 7891/" "$f" && changed=true
            done
            f="${VERGE_CONFIG_DIR}/verge.yaml"
            if [ -f "$f" ]; then
                sed -i '' "s/^verge_mixed_port:[[:space:]]*[0-9][0-9]*/verge_mixed_port: 7891/" "$f" && changed=true
            fi
            [ "$changed" = true ] || warn "未找到 Clash Verge Rev 端口配置，重启后可能仍占用 ${FRONT_PORT}"
            ;;
        mihomo)
            if [ -f "$MIHOMO_CONFIG" ]; then
                info "将 mihomo 代理端口从 ${FRONT_PORT} 调整为 ${BACKEND_PORT}..."
                sed -i '' "s/^mixed-port:[[:space:]]*[0-9][0-9]*/mixed-port: ${BACKEND_PORT}/" "$MIHOMO_CONFIG"
            fi
            ;;
    esac
}

# === 启动前端代理 ===
start_front_proxy() {
    local port_pids pid child attempt software=""
    command -v python3 >/dev/null 2>&1 && [ -f "$FRONT_PROXY" ] || { error '需要 Python 3 和 proxy-failover.py'; return 1; }
    port_pids=$(listener_pids "$FRONT_PORT")
    if [ -n "$port_pids" ]; then
        # 先检查是否已有前端代理在监听 7890
        while IFS= read -r pid; do
            [[ -n "$pid" ]] || continue
            if pid_is_owned front "$pid"; then
                info "前端代理已在运行（端口 ${FRONT_PORT}，PID: ${pid}），退出"
                return 0
            fi
        done <<< "$port_pids"
        # 7890 被非前端代理进程占用：修改对应软件端口、停止占用进程、启动前端代理，再重启对应软件
        while IFS= read -r pid; do
            [[ -n "$pid" ]] || continue
            local cmd comm
            cmd=$(ps -p "$pid" -o command= 2>/dev/null || true)
            comm=$(ps -p "$pid" -o comm= 2>/dev/null || true)
            case "$cmd" in
                *ClashX*|*clash.meta*|*com.metacubex.ClashX*) software="clashx" ;;
                *Clash*Verge*|*clash-verge*|*verge-mihomo*) software="verge" ;;
                *mihomo*) software="mihomo" ;;
            esac
            error "端口 ${FRONT_PORT} 被非前端代理进程占用 (PID: ${pid}, ${comm})，将改端口并接管 ${FRONT_PORT}"
            if [ -n "$software" ]; then
                rehome_proxy_port "$software"
            else
                warn "无法识别 PID ${pid} 对应的软件，仅停止进程后启动前端代理（不会自动重启该进程）"
            fi
            info "停止占用进程 (PID: ${pid})..."
            kill -TERM "$pid" 2>/dev/null || true
            sleep 1
            # 验证是否真的停了
            if kill -0 "$pid" 2>/dev/null; then
                warn "普通 kill 无效（可能为 root 进程），使用管理员权限..."
                kill_with_admin "$pid"
                sleep 1
            fi
        done <<< "$port_pids"
    else
        # lsof/netstat 检测不到但端口可能被 root 内核占用（ClashX Meta / Verge）
        local clashx_kernel_pids verge_kernel_pids
        clashx_kernel_pids=$(pgrep -f 'com.metacubex.ClashX\|ProxyConfigHelper.meta' 2>/dev/null || true)
        if [ -n "$clashx_kernel_pids" ]; then
            error "检测到 ClashX Meta 内核进程占用 ${FRONT_PORT}（root 进程，lsof 无法检测）..."
            software="clashx"
            rehome_proxy_port "$software"
            while IFS= read -r pid; do
                [ -n "$pid" ] || continue
                info "使用管理员权限停止 ClashX Meta 内核 (PID: ${pid})..."
                kill_with_admin "$pid"
            done <<< "$clashx_kernel_pids"
            sleep 2
        fi
        verge_kernel_pids=$(pgrep -f 'verge-mihomo|clash-verge-service' 2>/dev/null || true)
        if [ -z "$software" ] && [ -n "$verge_kernel_pids" ] && app_proxy_port verge "$FRONT_PORT" >/dev/null 2>&1; then
            error "检测到 Clash Verge 内核进程占用 ${FRONT_PORT}（root 进程，lsof 无法检测）..."
            software="verge"
            rehome_proxy_port "$software"
            while IFS= read -r pid; do
                [ -n "$pid" ] || continue
                info "使用管理员权限停止 Clash Verge 内核 (PID: ${pid})..."
                kill_with_admin "$pid"
            done <<< "$verge_kernel_pids"
            sleep 2
        fi
    fi
    info "启动前端代理（端口 ${FRONT_PORT}）..."
    nohup python3 "$FRONT_PROXY" >/tmp/proxy-failover.log 2>&1 &
    child=$!
    for ((attempt=0; attempt<35; attempt++)); do
        if listener_pids "$FRONT_PORT" | grep -qxF "$child"; then
            if probe_proxy "$FRONT_PORT"; then
                success '前端代理已就绪'
                # 端口已让出后再重启被占用的软件
                if [ -n "$software" ]; then
                    info "重启 ${software}（端口已调整，不再占用 ${FRONT_PORT}）..."
                    case "$software" in
                        clashx) open -a "ClashX Meta" 2>/dev/null || true ;;
                        verge)  open -a "Clash Verge" 2>/dev/null || true ;;
                        mihomo) start_mihomo ;;
                    esac
                fi
                return 0
            fi
            warn '前端已监听，但尚无通过代理请求检查的后端（后端启动后会自动接入）'
            if [ -n "$software" ]; then
                info "重启 ${software}（端口已调整，不再占用 ${FRONT_PORT}）..."
                case "$software" in
                    clashx) open -a "ClashX Meta" 2>/dev/null || true ;;
                    verge)  open -a "Clash Verge" 2>/dev/null || true ;;
                    mihomo) start_mihomo ;;
                esac
            fi
            return 0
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

    # 1. Clash Verge Rev（优先后端）
    start_verge_rev || warn 'Clash Verge Rev 未启动'

    # 2. mihomo（备用后端，失败不阻塞其他组件）
    if [ -x "$MIHOMO_BIN" ]; then
        start_mihomo || warn 'mihomo 未就绪，前端将使用其他健康后端'
    else
        warn "mihomo 未安装，跳过（执行 setup 安装）"
    fi

    # 3. 前端代理（必须，失败不退出）
    start_front_proxy || true

    # 4. ClashX Meta（最后启动，避免端口冲突）
    start_clashx_meta || warn 'ClashX Meta 未启动'
}

# === 停止 ===
# 用法: stop_all [-f]
#   无参数: 停止前端代理 + mihomo，选延迟最低的 ClashX Meta/Verge Rev 接管 7890，停掉另一个（释放冗余）
#   -f:    全部退出，包括 ClashX Meta 和 Verge Rev（释放所有资源）
stop_all() {
    local force_all=0
    [[ "${1:-}" == "-f" || "${1:-}" == "--force" ]] && force_all=1

    info "停止前端代理..."
    stop_owned front
    info "停止 mihomo..."
    stop_owned mihomo

    if [[ $force_all -eq 1 ]]; then
        # 全部退出
        info "强制停止所有代理软件..."
        stop_clashx_meta
        stop_verge_rev
        success "已全部退出（释放所有资源）"
        return 0
    fi

    # 检测 ClashX Meta 和 Verge Rev，选择最优的一个接管 7890
    local cx_status vr_status cx_port vr_port best="" best_latency=""
    cx_status=$(detect_clashx_meta)
    vr_status=$(detect_verge_rev)

    # 测试 ClashX Meta
    if [[ "$cx_status" == running:* ]]; then
        cx_port="${cx_status#running:}"
        cx_port="${cx_port%\*}"  # 去掉 * 后缀
        [[ "$cx_port" != "?" ]] || cx_port=""
        if [ -n "$cx_port" ]; then
            local latency
            latency=$(proxy_latency "$cx_port")
            if [ -n "$latency" ]; then
                info "ClashX Meta (端口 ${cx_port}) 延迟 ${latency}s"
                if [ -z "$best_latency" ] || awk -v a="$latency" -v b="$best_latency" 'BEGIN{exit (a<b)?0:1}'; then
                    best="clashx"
                    best_latency="$latency"
                fi
            fi
        fi
    fi

    # 测试 Verge Rev
    if [[ "$vr_status" == running:* ]]; then
        vr_port="${vr_status#running:}"
        vr_port="${vr_port%\*}"  # 去掉 * 后缀
        [[ "$vr_port" != "?" ]] || vr_port=""
        if [ -n "$vr_port" ]; then
            local latency
            latency=$(proxy_latency "$vr_port")
            if [ -n "$latency" ]; then
                info "Verge Rev (端口 ${vr_port}) 延迟 ${latency}s"
                if [ -z "$best_latency" ] || awk -v a="$latency" -v b="$best_latency" 'BEGIN{exit (a<b)?0:1}'; then
                    best="verge"
                    best_latency="$latency"
                fi
            fi
        fi
    fi

    if [ -z "$best" ]; then
        success "已停止"
        return 0
    fi

    # 停掉未选中的
    if [ "$best" = "clashx" ]; then
        [[ "$vr_status" == running:* ]] && { info "停止 Clash Verge Rev..."; stop_verge_rev; }
    else
        [[ "$cx_status" == running:* ]] && { info "停止 ClashX Meta..."; stop_clashx_meta; }
    fi

    # 把选中的端口改为 7890 并重启
    if [ "$best" = "clashx" ]; then
        info "将 ClashX Meta 端口改为 7890 并重启..."
        defaults write "${CLASHX_BUNDLE_ID}" proxyPort "$FRONT_PORT" 2>/dev/null || true
        stop_clashx_meta
        open -a "ClashX Meta" 2>/dev/null || true
    else
        info "将 Verge Rev 端口改为 7890 并重启..."
        local config="${VERGE_CONFIG_DIR}/config.yaml"
        if [ -f "$config" ]; then
            sed -i '' "s/mixed-port: [0-9]*/mixed-port: ${FRONT_PORT}/" "$config"
        fi
        stop_verge_rev
        open -a "Clash Verge" 2>/dev/null || true
    fi
    # 等待代理就绪（最多 30 秒）
    local attempt
    for ((attempt=0; attempt<30; attempt++)); do
        if proxy_latency "$FRONT_PORT" >/dev/null 2>&1; then
            success "已停止前端代理，${best} 直连 ${FRONT_PORT}"
            return 0
        fi
        sleep 1
    done
    warn "代理尚未就绪，请稍后检查 ${FRONT_PORT}"
}

# === 状态 ===
show_status() {
    local cx_status cx_port vr_status vr_port mh_status mh_port
    cx_status=$(detect_clashx_meta)
    cx_port="${cx_status#*:}"
    cx_port="${cx_port%\*}"  # 去掉 * 后缀
    [[ "$cx_status" == "stopped:" ]] && cx_port="-"

    vr_status=$(detect_verge_rev)
    vr_port="${vr_status#*:}"
    vr_port="${vr_port%\*}"  # 去掉 * 后缀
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
    port="${port%\*}"  # 去掉 * 后缀
    [[ "$status" == "stopped:" ]] && port="-"
    printf "  %-22s %-8s %s\n" "ClashX Meta" "(${port})" "$status"
    status=$(detect_verge_rev)
    port="${status#*:}"
    port="${port%\*}"  # 去掉 * 后缀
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
    echo '  * 表示配置端口（内核为 root 进程，无法验证实际监听）。'
    echo '  ? 表示未找到配置端口。'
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
        stop_all "${@:2}"
        ;;
    restart)
        stop_all "${@:2}"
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
        echo 'stop 停止冗余保留一个代理；stop -f 全部退出释放资源。'
        echo 'PROXY_HEALTH_URL 设置检查地址，默认 https://www.google.com/generate_204。'
        echo 'PROXY_HEALTH_STATUS 设置预期 HTTP 状态码，默认 204。'
        ;;
    *) error "未知命令: $1"; return 2 ;;
esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
