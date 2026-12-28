#!/usr/bin/env bash
# 双节点 Java 蓝绿发布；拓扑由项目环境提供，在运维仓库维护和执行。
set -euo pipefail
DEPLOY_PROFILE="${DEPLOY_PROFILE:-dev}"
REMOTE_DEPLOY_DIR="${REMOTE_DEPLOY_DIR:-webapps}"
NACOS_GROUP_PREFIX="${NACOS_GROUP_PREFIX:-$DEPLOY_PROFILE}"
GATEWAY_PORT="${GATEWAY_PORT:-8080}"
GATEWAY_HEALTH_PATH="${GATEWAY_HEALTH_PATH:-/actuator/health/readiness}"
GATEWAY_HEALTH_MODE="${GATEWAY_HEALTH_MODE:-actuator}"
GATEWAY_HEALTH_TIMEOUT="${GATEWAY_HEALTH_TIMEOUT:-5}"
BLUE_REMOTE="${BLUE_REMOTE:-}" GREEN_REMOTE="${GREEN_REMOTE:-}"
BLUE_IP="${BLUE_IP:-}" GREEN_IP="${GREEN_IP:-}"
LB_REMOTE="${LB_REMOTE:-}" NGINX_DIR="${NGINX_DIR:-}"
SKYWALKING_BACKEND="${SKYWALKING_BACKEND:-}"
DRY_RUN=false
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30)
[[ -z "${DEPLOY_SSH_PORT:-}" ]] || SSH+=(-p "$DEPLOY_SSH_PORT")
[[ -z "${DEPLOY_SSH_KEY:-}" ]] || SSH+=(-i "$DEPLOY_SSH_KEY" -o IdentitiesOnly=yes)
[[ -z "${DEPLOY_KNOWN_HOSTS:-}" ]] || SSH+=(-o "UserKnownHostsFile=$DEPLOY_KNOWN_HOSTS")
fail() { printf '[ERROR]  %s\n' "$*" >&2; exit 1; }
help() {
    cat <<'EOF'
用法: ./deploy.sh blue-green [--dry-run] <prepare|status|deploy blue|green|switch blue|green>
部署时在颜色后追加 deploy.sh 参数；发布和切流分开执行，-f 只强制发布，不切流。

项目拓扑（必填）: BLUE_REMOTE、GREEN_REMOTE、BLUE_IP、GREEN_IP。
SSH 目标支持别名或 user@host，沿用已有 SSH 主机指纹配置。
切流另需: LB_REMOTE、NGINX_DIR，或 NGINX_BIN/NGINX_CONFIG/UPSTREAM_FILE/ACTIVE_COLOR_FILE。
可选: DEPLOY_PROFILE、REMOTE_DEPLOY_DIR、GATEWAY_PORT、NACOS_GROUP_PREFIX、
SKYWALKING_BACKEND、NGINX_USE_SUDO=true、DEPLOY_SSH_KEY、DEPLOY_KNOWN_HOSTS。
REMOTE_DEPLOY_DIR 默认是节点主目录下的 webapps。相对路径和 ~/ 都以目标节点的主目录为准。
切流前后从负载均衡机检查目标应用：GATEWAY_HEALTH_PATH 默认 /actuator/health/readiness。
GATEWAY_HEALTH_MODE 默认 actuator（HTTP 200 且顶层 status=UP，需要 curl 和 jq）；
自定义只看 HTTP 200 的接口可选 http。GATEWAY_HEALTH_TIMEOUT 默认每次 5 秒。

prepare 写入每个节点的 .env，保留其他配置并备份原文件。
deploy 只部署指定颜色；switch 检查目标端口、应用状态和 Nginx 配置，失败时恢复。
--dry-run 只显示计划，不连接远程或修改配置。
EOF
}
remote_script() {
    local remote="$1" command; shift
    printf -v command '%q ' bash -s -- "$@"
    "${SSH[@]}" "$remote" "$command"
}
validate() {
    local remote ip
    for remote in "$BLUE_REMOTE" "$GREEN_REMOTE"; do
        [[ "$remote" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || fail '请显式配置有效的 BLUE_REMOTE 和 GREEN_REMOTE'
    done
    for ip in "$BLUE_IP" "$GREEN_IP"; do
        [[ "$ip" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]*$ ]] || fail '请显式配置有效的 BLUE_IP 和 GREEN_IP'
    done
    [[ "$GATEWAY_PORT" =~ ^[0-9]+$ && ${#GATEWAY_PORT} -le 5 ]] && (( 10#$GATEWAY_PORT >= 1 && 10#$GATEWAY_PORT <= 65535 )) || fail 'Gateway 端口无效'
    [[ "$NACOS_GROUP_PREFIX" =~ ^[A-Za-z0-9_.-]+$ ]] || fail 'Nacos 分组前缀无效'
    [[ "$REMOTE_DEPLOY_DIR" != *//* ]] || fail '远端目录不能包含连续斜杠'
    case "$REMOTE_DEPLOY_DIR" in '~/'*) REMOTE_DEPLOY_DIR=${REMOTE_DEPLOY_DIR#'~/'} ;; esac
    [[ "$GATEWAY_HEALTH_PATH" =~ ^/[A-Za-z0-9_./~-]*$ && "$GATEWAY_HEALTH_PATH" != //* ]] || fail '健康检查路径必须以单个 / 开头'
    [[ "$GATEWAY_HEALTH_MODE" == actuator || "$GATEWAY_HEALTH_MODE" == http ]] || fail '健康检查模式只支持 actuator 或 http'
    [[ "$GATEWAY_HEALTH_TIMEOUT" =~ ^[1-9][0-9]?$ ]] || fail '单次健康检查超时应为 1 至 99 秒'
    [[ -n "$REMOTE_DEPLOY_DIR" && "$REMOTE_DEPLOY_DIR" != '~' && "$REMOTE_DEPLOY_DIR" != / && "$REMOTE_DEPLOY_DIR" != *$'\n'* && "$REMOTE_DEPLOY_DIR" != *$'\r'* ]] || fail '请指定远端主目录下的子目录或绝对路径'
    case "/$REMOTE_DEPLOY_DIR/" in */../*|*/./*) fail '远程部署目录不能包含点路径段' ;; esac
}
node_values() {
    case "$1" in
        blue) REMOTE="$BLUE_REMOTE"; IP="$BLUE_IP" ;;
        green) REMOTE="$GREEN_REMOTE"; IP="$GREEN_IP" ;;
        *) fail '颜色仅支持 blue 或 green' ;;
    esac
    GROUP="${NACOS_GROUP_PREFIX}_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
}
check_gateway() {
    remote_script "$REMOTE" "$GATEWAY_PORT" <<'BASH'
set -euo pipefail
bash -c 'exec 3<>/dev/tcp/127.0.0.1/$1' fixture "$1" &
worker=$!
(sleep 3; kill -TERM "$worker" 2>/dev/null || true) &
timer=$!
result=0; wait "$worker" || result=$?
kill "$timer" 2>/dev/null || true
wait "$timer" 2>/dev/null || true
exit "$result"
BASH
}
prepare_node() {
    local color="$1"
    node_values "$color"
    remote_script "$REMOTE" "$REMOTE_DEPLOY_DIR" "$color" "$GROUP" "$IP" "$SKYWALKING_BACKEND" <<'BASH'
set -euo pipefail
directory="$1"
[[ "$directory" == /* ]] || directory="$HOME/$directory"
mkdir -p "$directory"
directory=$(cd "$directory" && pwd -P)
[[ "$directory" != / && "$directory" != "$HOME" ]] || exit 1
probe="$directory"
while [[ "$probe" != / ]]; do
    [[ ! -f "$probe/AGENTS.md" || ! -f "$probe/ai/ai-hub.sh" ]] || { echo '拒绝修改运维源码目录' >&2; exit 1; }
    probe=$(dirname "$probe")
done
file="$directory/.env"
umask 077
temporary=$(mktemp "$directory/.env.XXXXXX")
trap 'rm -f "$temporary"' EXIT
if [[ -f "$file" ]]; then
    cp -p "$file" "$file.previous"
    managed='DEPLOY_COLOR|NACOS_DISCOVERY_GROUP|NACOS_GROUP|SPRING_CLOUD_NACOS_DISCOVERY_GROUP|NACOS_DISCOVERY_IP|SPRING_CLOUD_NACOS_DISCOVERY_IP'
    [[ -z "$5" ]] || managed="$managed|SKYWALKING_ENABLED|SKYWALKING_BACKEND_SERVICES|SW_AGENT_COLLECTOR_BACKEND_SERVICES"
    grep -v -E "^($managed)=" "$file" > "$temporary" || [[ $? == 1 ]]
fi
printf '%s\n' "DEPLOY_COLOR=$2" "NACOS_DISCOVERY_GROUP=$3" "NACOS_GROUP=$3" "SPRING_CLOUD_NACOS_DISCOVERY_GROUP=$3" "NACOS_DISCOVERY_IP=$4" "SPRING_CLOUD_NACOS_DISCOVERY_IP=$4" >> "$temporary"
if [[ -n "$5" ]]; then
    printf '%s\n' 'SKYWALKING_ENABLED=true' "SKYWALKING_BACKEND_SERVICES=$5" "SW_AGENT_COLLECTOR_BACKEND_SERVICES=$5" >> "$temporary"
fi
mv "$temporary" "$file"
BASH
}
switch_color() {
    local color="$1" nginx_bin nginx_config target marker
    node_values "$color"
    [[ "$LB_REMOTE" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || fail '切流需要显式配置 LB_REMOTE'
    nginx_bin="${NGINX_BIN:-${NGINX_DIR:+$NGINX_DIR/sbin/nginx}}"
    nginx_config="${NGINX_CONFIG:-${NGINX_DIR:+$NGINX_DIR/conf/nginx.conf}}"
    target="${UPSTREAM_FILE:-${NGINX_DIR:+$NGINX_DIR/conf/conf.d/gateway.app}}"
    marker="${ACTIVE_COLOR_FILE:-${NGINX_DIR:+$NGINX_DIR/conf/conf.d/.active-color}}"
    [[ -n "$nginx_bin" && -n "$nginx_config" && -n "$target" && -n "$marker" ]] || fail '请配置 NGINX_DIR 或全部 Nginx 路径变量'
    local address="$IP"
    [[ "$address" != *:* ]] || address="[$address]"
    local url="http://$address:$GATEWAY_PORT$GATEWAY_HEALTH_PATH"
    if [[ "$DRY_RUN" == true ]]; then
        printf '切流计划：先从 %s 检查 %s（%s），可用后切到 %s，再复查。失败恢复配置：%s\n' "$LB_REMOTE" "$url" "$GATEWAY_HEALTH_MODE" "$color" "$target"
        return
    fi
    check_gateway || fail '目标网关端口未就绪，未切流'
    remote_script "$LB_REMOTE" "$target" "$nginx_bin" "$nginx_config" "$marker" "$color" "${NGINX_USE_SUDO:-false}" \
        "$address" "$GATEWAY_PORT" "$url" "$GATEWAY_HEALTH_MODE" "$GATEWAY_HEALTH_TIMEOUT" <<'BASH'
set -euo pipefail
target=$1 binary=$2 config=$3 marker=$4 color=$5 address=$7 port=$8 url=$9 mode=${10} timeout=${11}
[[ "$target" == /* && "$binary" == /* && "$config" == /* && "$marker" == /* ]] || { echo 'Nginx 路径需要远程绝对路径' >&2; exit 1; }
[[ -f "$target" && ! -L "$target" && "$marker" != "$target" && ! -d "$marker" && ! -L "$marker" ]] || { echo '请检查上游配置和当前颜色文件，不能使用软链接或同一路径' >&2; exit 1; }
command -v curl >/dev/null || { echo '负载均衡机需要安装 curl' >&2; exit 1; }
if [[ "$mode" == actuator ]]; then
    command -v jq >/dev/null || { echo '检查应用状态需要负载均衡机安装 jq' >&2; exit 1; }
fi
NGINX=("$binary" -c "$config")
[[ "$6" != true ]] || NGINX=(sudo -n "${NGINX[@]}")
healthy() {
    local code
    code=$(curl -q -sS --noproxy '*' --max-time "$timeout" --max-filesize 1048576 -o "$body" -w '%{http_code}' "$url") || return 1
    [[ "$code" == 200 ]] || return 1
    [[ "$mode" == http ]] || jq -es 'length == 1 and .[0].status == "UP"' "$body" >/dev/null 2>&1
}

# 跨进程串行切流。只有通过复查后才更新颜色标记。
lock="${target}.switch.lock"
mkdir -m 700 "$lock" || { echo '已有切流任务，请检查切流锁' >&2; exit 1; }
previous="" next="" marker_next="" changed=false reload_attempted=false
finish() {
    local rc=$?
    trap - EXIT
    if [[ "$changed" == true ]]; then
        rc=1
        if ! mv -f "$previous" "$target"; then
            echo "恢复旧配置失败，请手动恢复：$previous" >&2
            previous=""
        elif [[ "$reload_attempted" == true ]] && ! { "${NGINX[@]}" -t && "${NGINX[@]}" -s reload; }; then
            echo '已恢复旧文件，但 Nginx 重新加载失败，请立即核对实际流量' >&2
        else
            echo '切流失败，已恢复原配置，当前颜色标记未变' >&2
        fi
    fi
    rm -f "$lock/body"
    for f in "$previous" "$next" "$marker_next"; do
        if [[ -n "$f" ]]; then rm -f "$f"; fi
    done
    rmdir "$lock"
    exit "$rc"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
body="$lock/body"
healthy || { echo '目标应用尚未就绪，未切流' >&2; exit 1; }
previous=$(mktemp "${target}.previous.XXXXXX")
next=$(mktemp "${target}.next.XXXXXX")
marker_next=$(mktemp "${marker}.next.XXXXXX")
printf '%s\n' "$color" > "$marker_next"
cp -p "$target" "$previous"
cp -p "$target" "$next"
printf '%s\n' 'upstream gateway {' '    zone gateway_blue_green 64k;' "    server $address:$port max_fails=2 fail_timeout=10s;" '    keepalive 64;' '}' > "$next"
changed=true
mv -f "$next" "$target"
"${NGINX[@]}" -t
reload_attempted=true
"${NGINX[@]}" -s reload
healthy || { echo '重载后目标应用健康检查失败，正在恢复原配置' >&2; exit 1; }
mv -f "$marker_next" "$marker"
changed=false
BASH
    printf '切流完成: %s\n' "$color"
}
main() {
    if [[ "${1:-}" == --dry-run ]]; then DRY_RUN=true; shift; fi
    local command="${1:-help}"; [[ $# -eq 0 ]] || shift
    case "$command" in help|-h|--help) help; return ;; esac
    validate
    case "$command" in
        prepare)
            [[ $# -eq 0 ]] || fail 'prepare 不接受额外参数'
            if [[ "$DRY_RUN" == true ]]; then printf '配置计划: %s、%s，远程目录 %s\n' "$BLUE_REMOTE" "$GREEN_REMOTE" "$REMOTE_DEPLOY_DIR"
            else prepare_node blue; prepare_node green; fi ;;
        status)
            [[ $# -eq 0 ]] || fail 'status 不接受额外参数'
            for color in blue green; do
                node_values "$color"
                if [[ "$DRY_RUN" == true ]]; then printf '端口检查计划: %s %s:%s\n' "$REMOTE" "$IP" "$GATEWAY_PORT"
                elif check_gateway; then printf '%s UP\n' "$color"; else printf '%s DOWN\n' "$color"; fi
            done
            local marker="${ACTIVE_COLOR_FILE:-${NGINX_DIR:+$NGINX_DIR/conf/conf.d/.active-color}}"
            if [[ -n "$LB_REMOTE" && -n "$marker" ]]; then
                [[ "$LB_REMOTE" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || fail 'LB_REMOTE 无效'
                if [[ "$DRY_RUN" == true ]]; then printf '当前颜色检查计划: %s:%s\n' "$LB_REMOTE" "$marker"
                else
                    remote_script "$LB_REMOTE" "$marker" <<'BASH'
color=$(cat "$1" 2>/dev/null || true)
case "$color" in blue|green) printf 'active=%s\n' "$color" ;; *) printf 'active=unknown\n' ;; esac
BASH
                fi
            fi ;;
        deploy) fail '请从项目目录执行 ./deploy.sh blue-green deploy blue 或 green' ;;
        resolve)
            # 供 deploy.sh 调用：只计算目标参数，不构建、不发布、不切流。
            [[ $# -ge 1 ]] || fail 'deploy 需要颜色'
            local color="$1" directory="$REMOTE_DEPLOY_DIR" option; shift; node_values "$color"
            for option in "$@"; do
                case "$option" in
                    --dry-run|-h|--help) DRY_RUN=true ;;
                    -r|--remotes|-d|--deploy-dir|--deploy-color|--nacos-group|--nacos-ip|--remote-execution|--probe-transfer|-P|--profile|--rollback-only|--skywalking-backend)
                        fail "节点和目录由蓝绿配置决定，请勿重复指定 $option" ;;
                esac
            done
            # 预览不连接远端。部署时使用与 prepare 相同的远端主目录。
            if [[ "$directory" != /* && "$DRY_RUN" != true ]]; then
                directory=$(remote_script "$REMOTE" "$directory" <<'BASH'
set -eu
[[ "$HOME" == /* && "$HOME" != / ]] || exit 1
printf '%s/%s\n' "${HOME%/}" "$1"
BASH
                ) || fail '无法确定远端用户主目录'
                [[ "$directory" == /* && "$directory" != *$'\n'* ]] || fail '远端用户主目录无效'
            fi
            local args=(--remotes "$REMOTE" --profile "$DEPLOY_PROFILE" --deploy-dir "$directory" --nacos-group "$GROUP" --nacos-ip "$IP" --deploy-color "$color" --fail-fast)
            [[ -z "$SKYWALKING_BACKEND" ]] || args+=(--skywalking --skywalking-backend "$SKYWALKING_BACKEND")
            if [[ "$DRY_RUN" == true ]]; then args+=(--dry-run); fi
            for option in "${args[@]}"; do
                [[ -n "$option" && "$option" != *$'\n'* && "$option" != *$'\r'* ]] || fail '蓝绿配置不能包含空参数或换行'
            done
            printf '%s\n' "${args[@]}" ;;
        switch) [[ $# -eq 1 ]] || fail 'switch 需要一个颜色'; switch_color "$1" ;;
        *) fail "未知命令: $command" ;;
    esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
