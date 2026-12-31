#!/usr/bin/env bash
# Java 巡检附加项：只读预检、业务探测和显式选择的软件安装。
set -euo pipefail
base="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
trap 'echo "附加组件执行失败，行号 $LINENO" >&2' ERR
case "${1:-}" in
    --help|-h) echo "请通过 java-env-setup.sh --remote tailscale、--frontend、--containers、--maintenance 或 --verify 调用"; exit 0 ;;
    --check|--status|--verify|--install-extras) mode=$1; shift ;;
    *) exit 2 ;;
esac
apps="" host=127.0.0.1 parent=$HOME rc=0
remote=false frontend=false containers=false maintenance=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --remote) [[ ${2:-} == tailscale ]] || exit 2; remote=true; shift 2 ;;
        --frontend) frontend=true; shift ;;
        --containers) containers=true; shift ;;
        --maintenance) maintenance=true; shift ;;
        --apps) apps="$2"; shift 2 ;;
        --host) host="$2"; shift 2 ;;
        --parent) parent="$2"; shift 2 ;;
        *) exit 2 ;;
    esac
done
[[ "$host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ && "$host" != *..* ]] || exit 2
probe() {
    local label=$1
    shift
    if "$@" >/dev/null 2>&1; then printf '%-22s 通过\n' "$label"
    else printf '%-22s 未通过或无法确认\n' "$label"; rc=1; fi
}
service() {
    systemctl is-enabled --quiet "$1" && systemctl is-active --quiet "$1"
}
vpn() { bash "$base/network/tailscale/tailscale.sh" "$@"; }
if [[ "$mode" == --install-extras ]]; then
    if $frontend; then
        [[ ${NODE_VERSION:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "请按项目指定 NODE_VERSION 三段版本" >&2; exit 2; }
        if [[ "$(node -v 2>/dev/null || :)" != "v$NODE_VERSION" ]]; then bash "$base/node/node.sh" "$NODE_VERSION"; fi
        [[ "$(node -v)" == "v$NODE_VERSION" ]] || { echo "请刷新 PATH 后重试" >&2; exit 1; }
        case ${JS_PM:-npm} in
            pnpm) command -v pnpm >/dev/null || bash "$base/node/pnpm/pnpm.sh" ;;
            npm) command -v npm >/dev/null ;;
            *) exit 2 ;;
        esac
    fi
    if $containers; then
        if ! command -v docker >/dev/null; then
            bash "$base/docker/docker-compose.sh" --skip-mirrors
        elif ! docker compose version >/dev/null 2>&1; then
            echo "已有 Docker，缺少 Compose 插件；请单独安装，避免重装引擎" >&2
            exit 1
        fi
    fi
    if $remote && ! vpn --installed >/dev/null 2>&1; then
        vpn install
        echo "请单独授权 tailscale up；未自动登录"
    fi
    mode=--check
fi
if $remote; then
    probe Tailscale vpn --installed
    if [[ "$(uname -s)" == Linux ]]; then
        probe SSH服务 test -x /usr/sbin/sshd
        if [[ "$mode" != --check ]]; then
            probe SSH自启和运行 service ssh
            probe VPN自启和运行 vpn --service-check
            probe 已登录桌面 bash "$base/network/rdp/x11vnc.sh" --check
        fi
    fi
    if [[ "$mode" != --check ]]; then probe VPN在线 vpn --online; fi
fi
if $frontend; then
    probe Node.js node -v
    if [[ -n "${NODE_VERSION:-}" && "$(node -v 2>/dev/null || :)" != "v$NODE_VERSION" ]]; then
        echo "Node.js 版本漂移：要求 $NODE_VERSION"; rc=1
    fi
    case "${JS_PM:-npm}" in
        pnpm) probe pnpm bash "$base/node/pnpm/pnpm.sh" --check ;;
        npm) probe npm npm -v ;;
        *) echo "JS_PM 仅支持 npm 或 pnpm" >&2; exit 2 ;;
    esac
fi
if $containers; then
    probe Docker docker --version
    probe Compose docker compose version
    if [[ "$mode" != --check ]]; then probe Docker引擎 docker info; fi
fi
if $maintenance; then
    df -Ph "$parent" | tail -1
    probe 时间同步 test "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || :)" = yes
    probe 日志轮转 test -s /etc/logrotate.conf
    probe 防火墙 bash "$base/network/firewald.sh" --check
    if [[ "$(uname -s)" == Linux ]]; then
        for unit in ssh shell-dev-lan; do probe "$unit 自启" service "$unit"; done
    fi
    for f in "${BACKUP_FILE:-}" "${RESTORE_RECORD:-}"; do
        if [[ -n "$f" && -f "$f" && -s "$f" && ! -L "$f" ]]; then ls -lh "$f"
        else echo "备份或恢复验证记录缺失，请指定 BACKUP_FILE 和 RESTORE_RECORD"; rc=1; fi
    done
fi
if [[ "$mode" == --verify ]]; then
    if [[ "$host" != 127.0.0.1 && "$host" != localhost && ( -n ${REDISCLI_AUTH:-} || -n ${VERIFY_MYSQL_CNF:-} || -n ${MYSQL_PWD:-} ) && ${VERIFY_TRUSTED_HOST:-} != "$host" ]]; then
        echo "不向未确认的远程主机发送凭据，请确认受信主机或改用安全隧道" >&2; exit 2
    fi
    [[ -n "$apps" ]] || apps=MySQL,Redis,Nacos
    IFS=, read -r -a list <<< "$apps"
    for app in "${list[@]}"; do
        app=$(printf %s "$app" | tr '[:upper:]' '[:lower:]' | sed 's/^ *//;s/ *$//')
        case "$app" in
            mysql)
                mysql_bin=$(command -v mysql || echo "$parent/mysql/bin/mysql")
                if [[ -n ${VERIFY_MYSQL_CNF:-} ]]; then
                    [[ "$VERIFY_MYSQL_CNF" == /* && -f "$VERIFY_MYSQL_CNF" && -O "$VERIFY_MYSQL_CNF" && ! -L "$VERIFY_MYSQL_CNF" ]] || exit 2
                    perms=$(stat -c %a "$VERIFY_MYSQL_CNF" 2>/dev/null || stat -f %Lp "$VERIFY_MYSQL_CNF")
                    [[ "$perms" == 600 ]] || { echo "MySQL 客户端配置权限须为 600" >&2; exit 2; }
                    opts=("--defaults-file=$VERIFY_MYSQL_CNF")
                else
                    opts=(--no-defaults)
                fi
                probe MySQL登录 "$mysql_bin" "${opts[@]}" --protocol=TCP --connect-timeout=4 -h "$host" -P 3306 -NBe 'SELECT 1' ;;
            redis)
                redis_bin=$(command -v redis-cli || echo "$parent/redis/bin/redis-cli")
                if command -v timeout >/dev/null; then
                    reply=$(timeout 6 "$redis_bin" -h "$host" -p 6379 PING 2>/dev/null || :)
                elif command -v gtimeout >/dev/null; then
                    reply=$(gtimeout 6 "$redis_bin" -h "$host" -p 6379 PING 2>/dev/null || :)
                else reply=""; echo "Redis 检测需要 timeout 或 gtimeout" >&2; fi
                probe Redis响应 test "$reply" = PONG ;;
            nacos)
                if curl -q -fsS --noproxy '*' --max-time 5 "http://$host:8848/nacos/actuator/health" 2>/dev/null |
                    grep -Eq '"status"[[:space:]]*:[[:space:]]*"UP"'; then
                    echo "Nacos 健康接口通过"
                elif curl -q -fsS --noproxy '*' --max-time 5 "http://$host:8848/nacos/v1/console/health/readiness" 2>/dev/null |
                    grep -Eiq '^[[:space:]]*(OK|UP)[[:space:]]*$'; then
                    echo "Nacos 就绪接口通过"
                else echo "Nacos 健康接口无法确认"; rc=1; fi ;;
            jenkins)
                port=${JENKINS_HTTP_PORT:-8081}
                [[ "$port" =~ ^[0-9]{1,5}$ ]] && ((10#$port > 0 && 10#$port <= 65535)) || exit 2
                if curl -q -fsS --noproxy '*' --max-time 8 -D - -o /dev/null "http://$host:$port/login" 2>/dev/null |
                    grep -Ei '^X-Jenkins:[[:space:]]*[0-9]' >/dev/null; then
                    echo "Jenkins 登录页通过（端口 $port）"
                else echo "Jenkins 登录页无法确认（端口 $port）"; rc=1; fi ;;
            jdk|git|gradle|maven|arthas) ;;
            *) echo "尚无业务探针：$app" >&2; rc=1 ;;
        esac
    done
fi
exit "$rc"
