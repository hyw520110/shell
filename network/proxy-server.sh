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
#   ./proxy-server.sh sysproxy       # 检查系统代理是否指向未运行的代理（macOS）
#   ./proxy-server.sh sysproxy fix   # 代理未运行时关闭系统代理，恢复直连
#   ./proxy-server.sh sysproxy off   # 无条件关闭系统代理，恢复直连（macOS）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FRONT_PROXY="${SCRIPT_DIR}/proxy-failover.py"
MIHOMO_INSTALL="${SCRIPT_DIR}/mihomo/mihomo.sh"
MIHOMO_BIN="${HOME}/.local/bin/mihomo"
MIHOMO_CONFIG="${HOME}/.config/mihomo/config.yaml"
MIHOMO_DIR="${HOME}/.config/mihomo"
FRONT_PORT=7890
BACKEND_PORT=7894
PROXY_URL="http://127.0.0.1:7890"

OS_NAME="$(uname -s)"
IS_MACOS=false
IS_LINUX=false
case "$OS_NAME" in
    Darwin) IS_MACOS=true ;;
    Linux)  IS_LINUX=true ;;
esac

# ClashX Meta（仅 macOS）
CLASHX_BUNDLE_ID="com.metacubex.ClashX.meta"
CLASHX_META_APP="/Applications/ClashX Meta.app"

# Clash Verge Rev
if $IS_MACOS; then
    VERGE_APP="/Applications/Clash Verge.app"
    VERGE_CONFIG_DIR="${HOME}/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
else
    VERGE_APP=""
    for _p in /usr/bin/clash-verge /usr/local/bin/clash-verge /opt/*/clash-verge; do
        [ -x "$_p" ] && VERGE_APP="$_p" && break
    done
    VERGE_CONFIG_DIR="${HOME}/.local/share/io.github.clash-verge-rev.clash-verge-rev"
    # 兼容部分发行版/旧版本配置路径
    if [ ! -d "$VERGE_CONFIG_DIR" ] && [ -d "${HOME}/.config/clash-verge-rev.clash-verge-rev" ]; then
        VERGE_CONFIG_DIR="${HOME}/.config/clash-verge-rev.clash-verge-rev"
    fi
fi

# 统一日志输出（与 mihomo.sh 保持一致：全部输出到 stderr，格式 [LEVEL]  消息）
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
CYAN=$'\033[0;36m'
NC=$'\033[0m'
# 交互性在 stdin 尚未被 while/read 重定向前判定并缓存：
# stop_preauth / stop_clashx_meta 等用 <<< 喂 while 循环，循环体内 -t 0 恒为 false，
# 若在那里实时判断会把真正的终端误判成"定时任务/CI"，导致跳过提权、root 进程杀不掉。
INTERACTIVE_TTY=0
[[ -t 0 || -t 1 ]] && INTERACTIVE_TTY=1
info()    { printf '%b\n' "${BLUE}[INFO]${NC}  $*" >&2; }
ok()      { printf '%b\n' "${GREEN}[INFO]${NC}  $*" >&2; }
success() { ok "$@"; }
warn()    { printf '%b\n' "${YELLOW}[WARN]${NC}  $*" >&2; }
error()   { printf '%b\n' "${RED}[ERROR]${NC}  $*" >&2; }

# 通用工具
get_current_version() {
    if [ -x "$MIHOMO_BIN" ]; then
        "$MIHOMO_BIN" -v 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1 | sed 's/^v//'
        return 0
    fi
    echo ""
}

# 端口是否有任意进程监听（不依赖 pid 可见性，root 级监听也能发现）
# 优先 ss（Linux），再 lsof，最后按系统差异用 netstat 兜底。
port_listening() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -H -ltn "sport = :$port" 2>/dev/null | grep -q . && return 0
    fi
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1 && return 0
    fi
    if $IS_MACOS && command -v netstat >/dev/null 2>&1; then
        netstat -anv -p tcp 2>/dev/null | awk -v port="$port" \
            '$1 ~ /^tcp/ && $6 == "LISTEN" && $4 ~ ("[.]" port "$") {found=1} END {exit found ? 0 : 1}' && return 0
    elif command -v netstat >/dev/null 2>&1; then
        netstat -ltn 2>/dev/null | awk -v port=":$port" '$4 ~ port"$" && /LISTEN/ {found=1} END {exit found ? 0 : 1}' && return 0
    fi
    return 1
}

# 按 PID 与 TCP LISTEN 取交集，不能把其他进程的端口当作代理端口。
find_listen_port_by_pid() {
    local pid="$1"
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n.*:\([0-9][0-9]*\)$/\1/p' | sort -nu
        return 0
    fi
    if command -v ss >/dev/null 2>&1; then
        ss -H -ltnp 2>/dev/null | awk -v pid="$pid" '
            $0 ~ "pid=" pid "," {
                n=split($4,a,":"); if (n>0 && a[n] ~ /^[0-9]+$/) print a[n]
            }' | sort -nu
        return 0
    fi
    if command -v netstat >/dev/null 2>&1; then
        netstat -ltnp 2>/dev/null | awk -v pid="$pid" '$7 ~ "^"pid"/" {n=split($4,a,":"); if (n>0 && a[n] ~ /^[0-9]+$/) print a[n]}' | sort -nu
    fi
}

listener_pids() {
    local pids port="$1"
    if command -v lsof >/dev/null 2>&1; then
        pids=$(lsof -nP -a -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u || true)
    fi
    if [ -z "$pids" ]; then
        # macOS lsof 已知问题：某些 LISTEN socket 抓不到，用 netstat -anv 兜底找 PID
        if $IS_MACOS && command -v netstat >/dev/null 2>&1; then
            pids=$(netstat -anv -p tcp 2>/dev/null | awk -v port="$port" \
                '$1 ~ /^tcp/ && $6 == "LISTEN" && $4 ~ ("[.]" port "$") && $9 ~ /^[0-9]+$/ && $9 > 0 {print $9}' | sort -u || true)
        elif command -v ss >/dev/null 2>&1; then
            pids=$(ss -H -ltnp "sport = :$port" 2>/dev/null | sed -n 's/.*pid=\([0-9][0-9]*\).*/\1/p' | sort -u || true)
        elif command -v netstat >/dev/null 2>&1; then
            pids=$(netstat -ltnp 2>/dev/null | awk -v port=":$port" '$4 ~ port"$" {sub(/\/.*/,"",$7); if ($7 ~ /^[0-9]+$/) print $7}' | sort -u || true)
        fi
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
        kill -TERM "$pid" 2>/dev/null || true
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

# 从 detect_* 的 "running:<port>" / "stopped:" 输出解析端口，未运行时输出空
status_port() {
    case "$1" in
        running:*) printf '%s\n' "${1#running:}" ;;
    esac
    return 0
}

# 测试代理延迟（秒），不可达返回空
proxy_latency() {
    local port="$1" result code
    result=$(curl -x http://127.0.0.1:"$port" -s --max-time 5 -o /dev/null -w '%{http_code} %{time_total}' https://www.google.com/generate_204 2>/dev/null || true)
    code="${result%% *}"
    # 必须 HTTP 2xx 才算健康：超时/拒绝等失败请求 time_total 仍是数字，不能误判
    if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
        echo "${result#* }"
    else
        echo ""
    fi
}

# 停止 ClashX Meta（GUI + root 内核）
stop_clashx_meta() {
    if ! $IS_MACOS; then return 0; fi
    osascript -e 'tell application "ClashX Meta" to quit' 2>/dev/null || true
    # 等待 GUI 退出
    local attempt
    for ((attempt=0; attempt<10; attempt++)); do
        pgrep -f "ClashX Meta" >/dev/null 2>&1 || break
        sleep 1
    done
    # 杀 root 内核进程
    local kernel_pids pid
    for ((attempt=0; attempt<3; attempt++)); do
        # macOS pgrep 使用扩展正则，交替必须写 "|" 而不是 "\|"
        kernel_pids=$(pgrep -f 'com.metacubex.ClashX|ProxyConfigHelper.meta' 2>/dev/null || true)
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
    local attempt
    if $IS_MACOS; then
        osascript -e 'tell application "Clash Verge" to quit' 2>/dev/null || true
    else
        # Linux: 尝试优雅终止 GUI/服务进程
        pkill -TERM -f 'clash-verge' 2>/dev/null || true
    fi
    # 等待 GUI 退出
    for ((attempt=0; attempt<10; attempt++)); do
        pgrep -f "clash-verge|verge-mihomo" >/dev/null 2>&1 || break
        sleep 1
    done
    # 杀 root 内核进程（verge-mihomo + clash-verge-service）
    local kernel_pids pid
    for ((attempt=0; attempt<3; attempt++)); do
        kernel_pids=$(pgrep -f 'verge-mihomo|clash-verge-service' 2>/dev/null || true)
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
    return 1
}

# ClashX Meta 检测
detect_clashx_meta() {
    local pid port
    if ! $IS_MACOS; then
        echo "stopped:"
        return 0
    fi
    pid=$(pgrep -f "ClashX Meta" 2>/dev/null | head -1 || true)
    if [ -n "$pid" ]; then
        port=$(defaults read "${CLASHX_BUNDLE_ID}" proxyPort 2>/dev/null || echo "7890")
        # 端口 0 或空 = 未配置，用默认 7892
        [[ "$port" =~ ^[0-9]+$ ]] && ((port > 0)) || port=7892
        # GUI 的控制端口不是代理端口；配置端口须由对应内核实际监听。
        local verified_port
        verified_port=$(app_proxy_port clashx "$port" || app_proxy_port clashx "$FRONT_PORT" || true)
        if [ -n "$verified_port" ]; then
            echo "running:${verified_port}"
        else
            echo "running:?"
        fi
    else
        echo "stopped:"
    fi
}

# Clash Verge Rev 检测
detect_verge_rev() {
    local pid port
    pid=$(ps -eo pid=,args= 2>/dev/null | awk '
        /verge-mihomo|clash-verge-service|[\/]clash-verge([[:space:]]|$)|Clash Verge\.app|Clash Verge$/ {
            if ($0 ~ /clash-verge\.sh|install-clash-verge|proxy-server\.sh|awk/) next
            print $1; exit
        }' || true)
    if [ -n "$pid" ]; then
        # 优先读取运行态配置（config.yaml 可能是 profile 内容）
        port=""
        local f
        for f in "${VERGE_CONFIG_DIR}/clash-verge.yaml" "${VERGE_CONFIG_DIR}/config.yaml"; do
            [ -f "$f" ] || continue
            port=$(configured_proxy_port "$f")
            [ -n "$port" ] && break
        done
        # 验证内核进程是否实际监听（root 进程 lsof 可能抓不到）
        local verified_port
        verified_port=$(app_proxy_port verge "$port" || app_proxy_port verge "$FRONT_PORT" || true)
        if [ -n "$verified_port" ]; then
            echo "running:${verified_port}"
        else
            # Linux 下无 lsof/权限受限时，端口已监听则按配置端口兜底展示
            if [ -n "$port" ] && port_listening "$port"; then
                echo "running:${port}"
            else
                echo "running:?"
            fi
        fi
    else
        echo "stopped:"
    fi
}

# mihomo 检测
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

# 启动 ClashX Meta
start_clashx_meta() {
    local status
    if ! $IS_MACOS; then
        return 1
    fi
    status=$(detect_clashx_meta)
    if [[ "$status" == running:* ]]; then
        local port
        port=$(status_port "$status")
        if [ -z "$port" ] || [ "$port" == '?' ]; then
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
        success "ClashX Meta 已启动 (端口 $(status_port "$status"))"
    else
        warn "ClashX Meta 启动失败"
        return 1
    fi
}

# 启动 Clash Verge Rev
start_verge_rev() {
    local status
    status=$(detect_verge_rev)
    if [[ "$status" == running:* ]]; then
        local port
        port=$(status_port "$status")
        if [ -z "$port" ] || [ "$port" == '?' ]; then
            info 'Clash Verge Rev 应用已在运行，未确认其代理端口'
        else
            info "Clash Verge Rev 已在运行 (端口 ${port})"
        fi
        return 0
    fi

    if $IS_MACOS; then
        if [ ! -d "$VERGE_APP" ]; then
            warn "Clash Verge Rev 未安装 (${VERGE_APP})"
            return 1
        fi
        info "启动 Clash Verge Rev..."
        open -a "Clash Verge" 2>/dev/null || { warn 'Clash Verge Rev 启动失败'; return 1; }
    else
        if [ -z "$VERGE_APP" ] || [ ! -x "$VERGE_APP" ]; then
            # 再次探测（安装后可能刚出现）
            for _p in /usr/bin/clash-verge /usr/local/bin/clash-verge /opt/*/clash-verge; do
                [ -x "$_p" ] && VERGE_APP="$_p" && break
            done
        fi
        if [ -z "$VERGE_APP" ] || [ ! -x "$VERGE_APP" ]; then
            warn "Clash Verge Rev 未安装（未找到 clash-verge 可执行文件）"
            return 1
        fi
        if ! command -v nohup >/dev/null 2>&1; then
            warn '缺少 nohup，无法后台启动 Clash Verge Rev'
            return 1
        fi
        info "启动 Clash Verge Rev..."
        nohup "$VERGE_APP" >/tmp/clash-verge.log 2>&1 &
    fi

    sleep 4
    status=$(detect_verge_rev)
    if [[ "$status" != running:* ]]; then
        # GUI 冷启动可能超过 4s（如后台更新流程），再探测一次
        info "Verge Rev 尚未就绪，等待启动..."
        sleep 6
        status=$(detect_verge_rev)
    fi
    if [[ "$status" == running:* ]]; then
        success "Clash Verge Rev 已启动 (端口 $(status_port "$status"))"
    else
        warn "Clash Verge Rev 启动失败"
        return 1
    fi
}

# 安装 mihomo
install_mihomo() {
    if [ -x "$MIHOMO_BIN" ]; then
        info "mihomo 已安装: $MIHOMO_BIN ($(get_current_version))"
        return 0
    fi
    if [ ! -x "$MIHOMO_INSTALL" ]; then
        error "未找到 mihomo 安装脚本: $MIHOMO_INSTALL"
        return 1
    fi
    info "调用 mihomo.sh 安装 mihomo（通过代理 ${PROXY_URL}）..."
    bash "$MIHOMO_INSTALL" --user --proxy "$PROXY_URL" --install 2>&1
    if [ -x "$MIHOMO_BIN" ]; then
        success "mihomo 安装完成: $MIHOMO_BIN ($(get_current_version))"
    else
        error "mihomo 安装失败"
        return 1
    fi
}

# 升级 mihomo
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
    info "调用 mihomo.sh 升级 mihomo..."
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

# 配置 mihomo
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
        sed_i "s/mixed-port: [0-9]*/mixed-port: ${BACKEND_PORT}/" "$MIHOMO_CONFIG"
        sed_i 's/9090/9092/g' "$MIHOMO_CONFIG"
        if ! grep -q "^external-controller:" "$MIHOMO_CONFIG" 2>/dev/null; then
            sed_i "/^log-level:/a external-controller: 127.0.0.1:9092" "$MIHOMO_CONFIG"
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

# 启动 mihomo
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
    # mihomo.sh 默认配置使用 7890；本脚本后端端口是 7894，需先改配置避免端口冲突
    if grep -qE "^mixed-port:[[:space:]]*${FRONT_PORT}\b" "$MIHOMO_CONFIG"; then
        info "将 mihomo 代理端口从 ${FRONT_PORT} 调整为 ${BACKEND_PORT}..."
        sed_i "s/^mixed-port:[[:space:]]*[0-9][0-9]*/mixed-port: ${BACKEND_PORT}/" "$MIHOMO_CONFIG"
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

# 兼容 GNU/BSD sed -i
sed_i() {
    if sed --version >/dev/null 2>&1; then
        sed -i "$@"
    else
        sed -i '' "$@"
    fi
}

# 管理员凭据：一次命令内只询问一次密码。
# 旧实现每杀一个 root 进程就调一次 osascript "with administrator privileges"，
# stop -f 有 3~4 个 root 内核进程就会连弹 3~4 次图形密码框；另 sysproxy_heal 改系统代理
# 也要提权。现统一走 sudo 凭据缓存：先 sudo -v 一次，之后全部用 sudo -n 复用，
# 全程不再有任何二次弹窗/密码提示。非交互环境（定时任务/CI）不等待输入，直接跳过并告警。
ADMIN_READY=0
admin_ensure() {
    [[ "$ADMIN_READY" == "1" ]] && return 0
    command -v sudo >/dev/null 2>&1 || { warn "未找到 sudo，无法执行需要管理员权限的操作"; return 1; }
    if sudo -n true >/dev/null 2>&1; then
        ADMIN_READY=1
        return 0
    fi
    if [[ "$INTERACTIVE_TTY" != "1" ]]; then
        warn "需要管理员权限，但当前不是交互终端（定时任务/CI），跳过 root 级操作"
        return 1
    fi
    info "本次操作需要管理员权限"
    # 显式从 /dev/tty 读密码：调用方可能正处在 <<< 重定向的 while 循环里，
    # 那时 stdin 是 here-string，sudo 会读到错误内容而认证失败。
    if ! sudo -v < /dev/tty; then
        warn "未获得管理员权限，root 级进程与系统代理可能不会被处理"
        return 1
    fi
    if ! sudo -n true >/dev/null 2>&1; then
        warn "sudo 凭据未缓存（可能配置了 timestamp_timeout=0），后续提权操作会失败"
        return 1
    fi
    ADMIN_READY=1
    return 0
}

admin_run() {
    admin_ensure || return 1
    sudo -n "$@"
}

ADMIN_FAILED_PIDS=""
kill_with_admin() {
    local pid="$1"
    # 同用户进程直接杀，不涉及提权
    if kill -9 "$pid" >/dev/null 2>&1; then
        return 0
    fi
    if ! admin_run kill -9 "$pid" >/dev/null 2>&1; then
        # 同一个 PID 在多轮重试里只提示一次，避免刷屏
        case " ${ADMIN_FAILED_PIDS} " in
            *" ${pid} "*) ;;
            *) ADMIN_FAILED_PIDS="${ADMIN_FAILED_PIDS} ${pid}"
               warn "无法停止进程 ${pid}，请手动执行: sudo kill -9 ${pid}" ;;
        esac
    fi
    return 0
}

# stop -f 开头预取凭据：判断确实有 root 级活要干（root 内核进程 / 系统代理开启），
# 有才提示一次密码，让密码输入发生在最前面，而不是清理中途。
stop_preauth() {
    local pids pid uid
    pids=$(pgrep -f 'com.metacubex.ClashX|ProxyConfigHelper.meta|verge-mihomo|clash-verge-service' 2>/dev/null || true)
    while IFS= read -r pid; do
        [[ -n "$pid" ]] || continue
        uid=$(ps -o uid= -p "$pid" 2>/dev/null | tr -d ' ' || true)
        [[ "$uid" == "0" ]] && { admin_ensure || true; return 0; }
    done <<< "$pids"
    # 系统代理仍指向本机时，收尾的 sysproxy 关闭/自愈也要管理员权限，一并预取；
    # 不判断 7890 是否已停，否则非 root 进程占用 7890 时仍会在收尾阶段二次弹密码
    if $IS_MACOS && sysproxy_local_on_any; then
        admin_ensure || true
    fi
    return 0
}

# 启动前端代理
start_front_proxy() {
    local port_pids pid child attempt
    command -v python3 >/dev/null 2>&1 && [ -f "$FRONT_PROXY" ] || { error '需要 Python 3 和 proxy-failover.py'; return 1; }
    port_pids=$(listener_pids "$FRONT_PORT")
    if [ -n "$port_pids" ]; then
        local foreign_pids=""
        while IFS= read -r pid; do
            [[ -n "$pid" ]] || continue
            if ! pid_is_owned front "$pid"; then
                foreign_pids+="${foreign_pids:+ }${pid}"
            fi
        done <<< "$port_pids"
        if [ -n "$foreign_pids" ]; then
            # 端口被外部进程占用：探测其是否提供可用代理，可用则复用，否则给出可执行的处理指引
            local latency
            latency=$(proxy_latency "$FRONT_PORT")
            if [ -n "$latency" ]; then
                info "端口 ${FRONT_PORT} 由外部代理占用（延迟 ${latency}s），直接复用该代理"
                return 0
            fi
            while IFS= read -r pid; do
                [[ -n "$pid" ]] || continue
                error "端口 ${FRONT_PORT} 被进程 ${pid}（$(ps -p "$pid" -o comm= 2>/dev/null || echo '未知')）占用且代理不可用，请先处理该进程（如 sudo systemctl disable --now mihomo 或 kill ${pid}）后重试"
            done <<< "$foreign_pids"
            return 1
        fi
        info "前端代理已在运行（端口 ${FRONT_PORT}），复用现有实例"
        return 0
    fi
    if port_listening "$FRONT_PORT"; then
        # 有监听但 pid 不可见（常见于 root 级 systemd 服务，用户态无法看到其 pid）
        local latency unit
        latency=$(proxy_latency "$FRONT_PORT")
        if [ -n "$latency" ]; then
            info "端口 ${FRONT_PORT} 由外部代理占用（延迟 ${latency}s），直接复用该代理"
            return 0
        fi
        unit=$(systemd_port_owner "$FRONT_PORT")
        if [ -n "$unit" ] && stop_systemd_unit "$unit" "$FRONT_PORT"; then
            : # 端口已释放，继续走下面的正常启动流程
        else
            error "端口 ${FRONT_PORT} 被外部进程占用且代理不可用（pid 不可见，常见于 root 级 systemd 服务），请先执行 sudo systemctl disable --now ${unit:-mihomo} 或排查占用进程后重试"
            return 1
        fi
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
            if probe_proxy "$FRONT_PORT"; then
                success '前端代理已就绪'
                return 0
            fi
            warn '前端已监听，但尚无通过代理请求检查的后端（后端启动后会自动接入）'
            return 1
        fi
        kill -0 "$child" 2>/dev/null || break
        sleep 0.2
    done
    error '前端代理启动失败，请检查 /tmp/proxy-failover.log'
    return 1
}

# 确保所有软件运行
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

    # 3. ClashX Meta（可选后端，仅 macOS）
    if $IS_MACOS; then
        start_clashx_meta || warn 'ClashX Meta 未启动'
    fi

    # 前端失败必须向调用方返回，避免输出启动成功。
    start_front_proxy
}

# 检测端口是否被 root 级 systemd 服务占用（用户态看不到其 pid）。
# 仅在端口确实被监听且 pid 不可见时调用；命中则输出单元名，否则输出空。
systemd_port_owner() {
    local port="$1" unit exec_start config_dir
    command -v systemctl >/dev/null 2>&1 || return 0
    for unit in mihomo clash; do
        systemctl is-active --quiet "$unit" 2>/dev/null || continue
        exec_start=$(systemctl show "$unit" -p ExecStart --value 2>/dev/null)
        config_dir=$(sed -n 's/.*-d[[:space:]]*\([^[:space:]]*\).*/\1/p' <<< "$exec_start")
        if [ -n "$config_dir" ] && [ -f "${config_dir}/config.yaml" ] \
            && grep -qE "^mixed-port:[[:space:]]*${port}\b" "${config_dir}/config.yaml"; then
            echo "${unit}.service"
            return 0
        fi
        # 无法核对配置时：单元活跃且端口被监听，标记为疑似占用
        port_listening "$port" && { echo "${unit}.service"; return 0; }
    done
    return 0
}

# 停止占用端口的 systemd 单元：复用同一次命令已取得的 sudo 凭据，不再二次提权
stop_systemd_unit() {
    local unit="$1" port="$2" attempt
    info "检测到 ${unit} 占用端口 ${port}，尝试停止..."
    if ! admin_run systemctl disable --now "$unit" >/dev/null 2>&1; then
        error "无法停止 ${unit}（未获得管理员权限或权限不足），请手动执行: sudo systemctl disable --now ${unit}"
        return 1
    fi
    for ((attempt=0; attempt<15; attempt++)); do
        port_listening "$port" || { success "已停止 ${unit}，端口 ${port} 已释放"; return 0; }
        sleep 1
    done
    error "${unit} 已停止但端口 ${port} 仍被监听，请检查"
    return 1
}

# 只停止确认属于本脚本的前端，外部端口占用保留并报错。
release_front_port() {
    port_listening "$FRONT_PORT" || return 0
    local pids pid
    pids=$(listener_pids "$FRONT_PORT")
    if [ -n "$pids" ]; then
        while IFS= read -r pid; do
            [[ -n "$pid" ]] || continue
            if ! pid_is_owned front "$pid"; then
                error "端口 ${FRONT_PORT} 被外部进程 ${pid} 占用，保留该进程，请确认归属后手动处理。"
                return 1
            fi
        done <<< "$pids"
        stop_owned front || return 1
        port_listening "$FRONT_PORT" || return 0
    fi

    # pid 不可见但端口仍被监听：尝试识别并停止 root 级 systemd 服务
    local unit
    unit=$(systemd_port_owner "$FRONT_PORT")
    if [ -n "$unit" ] && stop_systemd_unit "$unit" "$FRONT_PORT"; then
        return 0
    fi

    error "端口 ${FRONT_PORT} 仍被占用或无法确认 PID，不自动停止系统服务，请检查监听进程。"
    return 1
}

# 停止
# 用法: stop_all [-f]
#   无参数: 停止前端代理 + mihomo，选延迟最低的 ClashX Meta/Verge Rev 接管 7890，停掉另一个（释放冗余）
#   -f:    全部退出，包括 ClashX Meta 和 Verge Rev（释放所有资源）
stop_all() {
    local force_all=0
    [[ "${1:-}" == "-f" || "${1:-}" == "--force" ]] && force_all=1

    info "停止前端代理..."
    stop_owned front || return 1
    info "停止 mihomo..."
    stop_owned mihomo || return 1

    if [[ $force_all -eq 1 ]]; then
        # 全部退出：先一次性取得管理员凭据，后面杀 root 内核、关系统代理都复用
        stop_preauth
        info "强制停止所有代理软件..."
        stop_clashx_meta
        stop_verge_rev
        # 7890 可能仍被 root 级 systemd 服务占用（如系统 mihomo），尝试自动释放
        release_front_port || return 1
        success "已全部退出（释放所有资源）"
        return 0
    fi

    # 检测 ClashX Meta 和 Verge Rev，选择最优的一个接管 7890
    local cx_status vr_status cx_port vr_port best="" best_latency=""
    cx_status=$(detect_clashx_meta)
    vr_status=$(detect_verge_rev)

    # 测试 ClashX Meta
    if [[ "$cx_status" == running:* ]]; then
        cx_port=$(status_port "$cx_status")
        [[ "$cx_port" =~ ^[0-9]+$ ]] || cx_port=""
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
        vr_port=$(status_port "$vr_status")
        [[ "$vr_port" =~ ^[0-9]+$ ]] || vr_port=""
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
        # 无可用后端接管时，也尝试释放被 root 级服务占用的 7890
        release_front_port || return 1
        success "已停止"
        return 0
    fi

    # 停掉未选中的
    if [ "$best" = "clashx" ]; then
        [[ "$vr_status" == running:* ]] && { info "停止 Clash Verge Rev..."; stop_verge_rev; }
    else
        [[ "$cx_status" == running:* ]] && { info "停止 ClashX Meta..."; stop_clashx_meta; }
    fi

    # 接管 7890 前先释放被 root 级服务占用的端口
    # 最优后端已在目标端口时无需改配置或重启。
    if [[ "$best" == clashx && "$cx_port" == "$FRONT_PORT" ]] || [[ "$best" == verge && "$vr_port" == "$FRONT_PORT" ]]; then
        success "已停止冗余代理，${best} 保持监听 ${FRONT_PORT}"
        return 0
    fi
    release_front_port || return 1

    # 把选中的端口改为 7890 并重启
    if [ "$best" = "clashx" ]; then
        if ! $IS_MACOS; then
            warn "ClashX Meta 仅支持 macOS，无法在当前系统接管 7890"
            return 1
        fi
        info "将 ClashX Meta 端口改为 7890 并重启..."
        defaults write "${CLASHX_BUNDLE_ID}" proxyPort "$FRONT_PORT" 2>/dev/null || true
        stop_clashx_meta
        open -a "ClashX Meta" 2>/dev/null || true
    else
        info "将 Verge Rev 端口改为 7890 并重启..."
        local config="${VERGE_CONFIG_DIR}/config.yaml"
        if [ -f "$config" ]; then
            sed_i "s/mixed-port: [0-9]*/mixed-port: ${FRONT_PORT}/" "$config"
        fi
        local verge_cfg="${VERGE_CONFIG_DIR}/verge.yaml"
        if [ -f "$verge_cfg" ]; then
            sed_i "s/^verge_mixed_port:[[:space:]]*[0-9][0-9]*/verge_mixed_port: ${FRONT_PORT}/" "$verge_cfg"
        fi
        stop_verge_rev
        if $IS_MACOS; then
            open -a "Clash Verge" 2>/dev/null || true
        else
            if [ -n "${VERGE_APP:-}" ] && [ -x "$VERGE_APP" ]; then
                nohup "$VERGE_APP" >/tmp/clash-verge.log 2>&1 &
            else
                warn "未找到 clash-verge 可执行文件，请手动启动 Clash Verge Rev"
            fi
        fi
    fi
    # 等待代理就绪（最多 30 秒）
    local attempt
    for ((attempt=0; attempt<30; attempt++)); do
        if [[ -n "$(proxy_latency "$FRONT_PORT")" ]]; then
            success "已停止前端代理，${best} 直连 ${FRONT_PORT}"
            return 0
        fi
        sleep 1
    done
    warn "代理尚未就绪，请稍后检查 ${FRONT_PORT}"
    return 1
}

# 状态
show_status() {
    local cx_status cx_port vr_status vr_port mh_status mh_port fp_status
    cx_status=$(detect_clashx_meta)
    cx_port=$(status_port "$cx_status")
    [[ -n "$cx_port" ]] || cx_port="-"

    vr_status=$(detect_verge_rev)
    vr_port=$(status_port "$vr_status")
    [[ -n "$vr_port" ]] || vr_port="-"

    mh_status=$(detect_mihomo)
    mh_port=$(status_port "$mh_status")
    [[ -n "$mh_port" ]] || mh_port="-"

    fp_status="未运行"
    if [ -n "$(owned_pids front)" ]; then
        fp_status="运行中"
    fi

    echo "代理状态"
    echo ""
    _st() { case "$1" in running:*|运行中) printf "${GREEN}%s${NC}" "运行中" ;; stopped:*|未运行) printf "${RED}%s${NC}" "未运行" ;; *) printf "%s" "$2" ;; esac; }
    printf "  %-22s %-8s " "前端代理" "(${FRONT_PORT})"; _st "$fp_status" "$fp_status"; echo ""
    echo ""
    if $IS_MACOS; then
        printf "  %-22s %-8s " "ClashX Meta" "(${cx_port})"; _st "$cx_status" "$cx_status"; echo ""
    else
        printf "  %-22s %-8s " "ClashX Meta" "(-)"; printf "${BLUE}%s${NC}" "macOS only"; echo ""
    fi
    printf "  %-22s %-8s " "Clash Verge Rev" "(${vr_port})"; _st "$vr_status" "$vr_status"; echo ""
    if [ -x "$MIHOMO_BIN" ]; then
        printf "  %-22s %-8s " "mihomo" "(${mh_port})"; _st "$mh_status" "$mh_status"; echo ""
    else
        printf "  %-22s %-8s " "mihomo" "(未安装)"; printf "${YELLOW}%s${NC}" "未安装"; echo ""
    fi
    echo ""
    info "应用请使用端口: ${FRONT_PORT}"
    echo ""

    # 可用性检测：前端不可用视为异常，后端不可用仅告警
    info "可用性检测:"
    _probe_line "$FRONT_PORT" "" error
    [[ "$vr_port" =~ ^[0-9]+$ ]] && _probe_line "$vr_port" " (Verge)" warn
    [[ "$mh_port" =~ ^[0-9]+$ ]] && _probe_line "$mh_port" " (mihomo)" warn
    return 0
}

# 输出单条可用性检测结果，bad_level 取 error / warn
_probe_line() {
    local port="$1" label="$2" bad_level="$3"
    if probe_proxy "$port"; then
        echo -e "  ${GREEN}[INFO]${NC}  ${port}${label} → 可用"
    elif [ "$bad_level" = "error" ]; then
        echo -e "  ${RED}[ERROR]${NC}  ${port}${label} → 不可用"
    else
        echo -e "  ${YELLOW}[WARN]${NC}  ${port}${label} → 不可用"
    fi
}

# 仅检测
detect_only() {
    echo "代理软件检测"
    echo ""
    local status port
    _detect_row() {
        local name="$1" st="$2" p
        p=$(status_port "$st")
        [[ -n "$p" ]] || p="-"
        printf "  %-22s %-8s %s\n" "$name" "(${p})" "$st"
    }
    if $IS_MACOS; then
        _detect_row "ClashX Meta" "$(detect_clashx_meta)"
    else
        printf "  %-22s %-8s %s\n" "ClashX Meta" "(-)" "macOS only"
    fi
    _detect_row "Clash Verge Rev" "$(detect_verge_rev)"
    _detect_row "mihomo" "$(detect_mihomo)"
    echo ""
    status="未运行"
    if [ -n "$(owned_pids front)" ]; then
        status="运行中"
    fi
    printf "  %-22s %-8s %s\n" "前端代理" "(${FRONT_PORT})" "$status"
    echo '  ? 表示尚未确认对应内核的代理监听端口，GUI 控制端口不作为代理端口。'
}

# 开机自启管理
AUTOSTART_LABEL="com.hyw.proxy-failover"
AUTOSTART_PLIST="$HOME/Library/LaunchAgents/${AUTOSTART_LABEL}.plist"
AUTOSTART_SYSTEMD_DIR="$HOME/.config/systemd/user"
AUTOSTART_SYSTEMD_UNIT="$AUTOSTART_SYSTEMD_DIR/proxy-failover.service"

autostart_enable() {
    if $IS_MACOS; then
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
        return 0
    fi

    if command -v systemctl >/dev/null 2>&1; then
        mkdir -p "$AUTOSTART_SYSTEMD_DIR"
        cat > "$AUTOSTART_SYSTEMD_UNIT" << EOF
[Unit]
Description=Proxy Failover (7890 frontend)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash ${SCRIPT_DIR}/proxy-server.sh start
RemainAfterExit=yes

[Install]
WantedBy=default.target
EOF
        if systemctl --user daemon-reload >/dev/null 2>&1 && systemctl --user enable --now proxy-failover.service >/dev/null 2>&1; then
            success "开机自启已开启（systemd --user: proxy-failover.service）"
        else
            warn "已写入 ${AUTOSTART_SYSTEMD_UNIT}，但启用失败；请检查 systemd --user 环境"
            return 1
        fi
        return 0
    fi

    warn "当前系统不支持自动配置开机自启（无 launchctl/systemctl --user）"
    return 1
}

autostart_disable() {
    if $IS_MACOS; then
        # 新版 macOS 用 bootstrap 加载的任务 unload 卸不掉，优先 bootout；
        # 旧版（load 加载的）再回退 unload，避免留下仍被 launchd 持有的僵尸任务。
        if launchctl print "gui/$(id -u)/${AUTOSTART_LABEL}" >/dev/null 2>&1; then
            launchctl bootout "gui/$(id -u)/${AUTOSTART_LABEL}" 2>/dev/null \
                || launchctl unload "$AUTOSTART_PLIST" 2>/dev/null || true
        elif [ -f "$AUTOSTART_PLIST" ]; then
            launchctl unload "$AUTOSTART_PLIST" 2>/dev/null || true
        fi
        if [ -f "$AUTOSTART_PLIST" ]; then
            rm -f "$AUTOSTART_PLIST"
            success "开机自启已取消"
        else
            warn "开机自启未开启，无需取消"
        fi
        return 0
    fi

    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user disable --now proxy-failover.service >/dev/null 2>&1 || true
        if [ -f "$AUTOSTART_SYSTEMD_UNIT" ]; then
            rm -f "$AUTOSTART_SYSTEMD_UNIT"
            systemctl --user daemon-reload >/dev/null 2>&1 || true
        fi
        success "开机自启已取消（systemd --user）"
        return 0
    fi
    warn "当前系统不支持自动取消开机自启"
}

autostart_status() {
    if $IS_MACOS; then
        if [ -f "$AUTOSTART_PLIST" ]; then
            local target
            target=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:1' "$AUTOSTART_PLIST" 2>/dev/null || true)
            if [[ -n "$target" && ! -f "$target" ]]; then
                warn "开机自启: 配置已失效（指向不存在的脚本: ${target}）"
                warn "执行 $0 autostart off 清理，或 $0 autostart on 重建"
                return 0
            fi
            success "开机自启: 已开启"
        else
            warn "开机自启: 未开启"
        fi
        return 0
    fi
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl --user is-enabled --quiet proxy-failover.service 2>/dev/null; then
            success "开机自启: 已开启（systemd --user）"
        else
            warn "开机自启: 未开启（systemd --user）"
        fi
        return 0
    fi
    warn "开机自启: 未检测到 launchctl/systemctl --user"
}

# 主流程
# 系统代理检查/自愈（仅 macOS）
# 直接关机时代理软件来不及还原系统代理，开机后 127.0.0.1:7890 无进程监听，
# 系统代理却仍指向它，表现为"WiFi 已连接但任何网页都打不开"。
sysproxy_service() {
    local dev svc
    dev="$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')"
    [[ -n "$dev" ]] || { printf 'Wi-Fi\n'; return 0; }
    svc="$(networksetup -listallhardwareports 2>/dev/null \
        | awk -v d="$dev" '/Hardware Port:/{p=$0; sub(/Hardware Port: /,"",p)} /Device:/{if ($2==d) print p}' \
        | head -1)"
    printf '%s\n' "${svc:-Wi-Fi}"
}

# 判断某类系统代理是否开启并指向本机前端端口。
# ClashX Meta 可能写入 Web、HTTPS 或 SOCKS 中任意一项，不能只检查 Web。
sysproxy_local_config() {
    local getter="$1" svc="$2" cfg
    cfg=$(networksetup "$getter" "$svc" 2>/dev/null || true)
    printf '%s\n' "$cfg" | grep -q '^Enabled: Yes' \
        && printf '%s\n' "$cfg" | grep -qE '^Server: (127\.0\.0\.1|localhost)$' \
        && printf '%s\n' "$cfg" | grep -qE "^Port: ${FRONT_PORT}$"
}

sysproxy_getter() {
    case "$1" in
        web)    printf '%s\n' '-getwebproxy' ;;
        secure) printf '%s\n' '-getsecurewebproxy' ;;
        socks)  printf '%s\n' '-getsocksfirewallproxy' ;;
        *) return 2 ;;
    esac
}

# 任意网络服务的系统代理是否开启并指向本机前端端口
sysproxy_local_on_any() {
    $IS_MACOS || return 1
    local svc
    while IFS= read -r svc; do
        [[ -n "$svc" ]] || continue
        sysproxy_local_config -getwebproxy "$svc" \
            || sysproxy_local_config -getsecurewebproxy "$svc" \
            || sysproxy_local_config -getsocksfirewallproxy "$svc" \
            || continue
        return 0
    done < <(networksetup -listallnetworkservices 2>/dev/null | sed '1d; s/^\*//')
    return 1
}

sysproxy_check() {
    [[ "$IS_MACOS" == "true" ]] || { info "系统代理检查仅支持 macOS"; return 0; }
    local svc cfg kind getter found=0 proxy_up=0
    if probe_proxy "$FRONT_PORT"; then
        proxy_up=1
        info "代理端口 ${FRONT_PORT}: 监听且代理可用"
    elif port_listening "$FRONT_PORT"; then
        info "代理端口 ${FRONT_PORT}: 有进程监听，但代理请求不可用"
    else
        info "代理端口 ${FRONT_PORT}: 无进程监听"
    fi
    while IFS= read -r svc; do
        [[ -n "$svc" ]] || continue
        for kind in web secure socks; do
            getter=$(sysproxy_getter "$kind")
            cfg=$(networksetup "$getter" "$svc" 2>/dev/null || true)
            if sysproxy_local_config "$getter" "$svc"; then
                info "系统代理(${svc}/${kind}): 指向 127.0.0.1:${FRONT_PORT}"
                found=1
            elif printf '%s\n' "$cfg" | grep -q '^Enabled: Yes'; then
                info "系统代理(${svc}/${kind}): 已开启（非本脚本代理）"
            fi
        done
    done < <(networksetup -listallnetworkservices 2>/dev/null | sed '1d; s/^\*//')
    if [[ $found -eq 1 && $proxy_up -eq 0 ]]; then
        warn "系统代理仍指向未运行的 ${FRONT_PORT}，会导致浏览器无法上网；执行: $0 sysproxy fix"
    elif [[ $found -eq 0 ]]; then
        info "未发现指向本机 ${FRONT_PORT} 的系统代理"
    fi
}

sysproxy_heal() {
    [[ "$IS_MACOS" == "true" ]] || return 0
    local svc
    if probe_proxy "$FRONT_PORT"; then
        info "代理端口 ${FRONT_PORT} 可用，系统代理保持不变"
        return 0
    fi
    if port_listening "$FRONT_PORT"; then
        warn "代理端口 ${FRONT_PORT} 虽有监听，但代理请求不可用，按失效代理处理"
    fi
    if ! sysproxy_local_on_any; then
        info "未发现指向本机 ${FRONT_PORT} 的系统代理，无需处理"
        return 0
    fi
    sysproxy_disable_local
}

# 明确关闭脚本管理的系统代理。stop -f 必须调用此函数，即使 7890 仍有
# 外部进程监听，也不能让用户继续被锁在一个代理配置上。
sysproxy_disable_local() {
    [[ "$IS_MACOS" == "true" ]] || return 0
    local svc changed=0
    sysproxy_local_on_any || {
        info "未发现指向本机 ${FRONT_PORT} 的系统代理，无需处理"
        return 0
    }
    if ! admin_ensure; then
        warn "未获得管理员权限，无法关闭系统代理，请手动执行: $0 sysproxy off"
        return 1
    fi
    while IFS= read -r svc; do
        [[ -n "$svc" ]] || continue
        if sysproxy_local_config -getwebproxy "$svc"; then
            admin_run networksetup -setwebproxystate "$svc" off \
                && { info "已关闭 ${svc} 的 Web 代理"; changed=1; } \
                || warn "关闭 ${svc} 的 Web 代理失败"
        fi
        if sysproxy_local_config -getsecurewebproxy "$svc"; then
            admin_run networksetup -setsecurewebproxystate "$svc" off \
                && { info "已关闭 ${svc} 的 HTTPS 代理"; changed=1; } \
                || warn "关闭 ${svc} 的 HTTPS 代理失败"
        fi
        if sysproxy_local_config -getsocksfirewallproxy "$svc"; then
            admin_run networksetup -setsocksfirewallproxystate "$svc" off \
                && { info "已关闭 ${svc} 的 SOCKS 代理"; changed=1; } \
                || warn "关闭 ${svc} 的 SOCKS 代理失败"
        fi
    done < <(networksetup -listallnetworkservices 2>/dev/null | sed '1d; s/^\*//')
    [[ $changed -eq 1 ]] && ok "已清理失效的本机代理，恢复直连"
}

main() {
case "${1:-}" in
    setup)
        install_mihomo
        configure_mihomo
        ensure_all_running || return 1
        echo ""
        success "代理部署完成"
        info "应用端口: ${FRONT_PORT}"
        info "优先后端: Verge Rev (7891)"
        info "备用后端: ${BACKEND_PORT} (mihomo)"
        ;;
    update)
        update_mihomo
        ;;
    start)
        ensure_all_running
        ;;
    stop)
        rc=0
        stop_all "${@:2}" || { rc=$?; warn "部分代理进程未能停止（通常是未输入管理员密码）"; }
        # 全部退出后若系统代理仍指向本机端口，会直接导致无法上网
        if [[ "${2:-}" == "-f" || "${2:-}" == "--force" ]]; then
            # -f 的语义是全部退出并恢复直连，不能因为 7890 仍有外部监听就保留系统代理
            sysproxy_disable_local || true
        fi
        return "$rc"
        ;;
    sysproxy)
        case "${2:-check}" in
            check) sysproxy_check ;;
            fix)   sysproxy_heal ;;
            off|disable) sysproxy_disable_local ;;
            *) echo "用法: $0 sysproxy {check|fix|off}"; return 2 ;;
        esac
        ;;
    restart)
        stop_all "${@:2}" || return 1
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
        ensure_all_running || return 1
        echo ""
        success "代理已后台启动 (应用端口 ${FRONT_PORT})"
        echo ""
        info "提示: 如需开机自启, 执行 $0 autostart on"
        info "查看自启状态: $0 autostart status"
        ;;
    -h|--help|help)
        echo "用法: $0 [start|stop|restart|status|detect|setup|update|autostart {on|off|status}|sysproxy {check|fix|off}]"
        echo 'start 复用已运行实例；restart 会断开现有代理连接。'
        echo 'stop 停止冗余保留一个代理；stop -f 全部退出释放资源并关闭系统代理。'
        echo 'sysproxy check 检查系统代理状态；sysproxy fix 仅关闭失效代理；sysproxy off 强制恢复直连。'
        ;;
    *) error "未知命令: $1"; return 2 ;;
esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
