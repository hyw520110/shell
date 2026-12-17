#!/usr/bin/env bash
# 双节点 Java 蓝绿发布；拓扑由项目环境提供，在运维仓库维护和执行。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DEPLOY_SCRIPT="${DEPLOY_SCRIPT:-$SCRIPT_DIR/deploy.sh}"
DEPLOY_PROFILE="${DEPLOY_PROFILE:-dev}"
REMOTE_DEPLOY_DIR="${REMOTE_DEPLOY_DIR:-webapps}"
NACOS_GROUP_PREFIX="${NACOS_GROUP_PREFIX:-$DEPLOY_PROFILE}"
GATEWAY_PORT="${GATEWAY_PORT:-8080}"
BLUE_REMOTE="${BLUE_REMOTE:-}" GREEN_REMOTE="${GREEN_REMOTE:-}"
BLUE_IP="${BLUE_IP:-}" GREEN_IP="${GREEN_IP:-}"
LB_REMOTE="${LB_REMOTE:-}" NGINX_DIR="${NGINX_DIR:-}"
SKYWALKING_BACKEND="${SKYWALKING_BACKEND:-}"
DRY_RUN=false
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30)
[[ -z "${DEPLOY_SSH_KEY:-}" ]] || SSH+=(-i "$DEPLOY_SSH_KEY" -o IdentitiesOnly=yes)
[[ -z "${DEPLOY_KNOWN_HOSTS:-}" ]] || SSH+=(-o "UserKnownHostsFile=$DEPLOY_KNOWN_HOSTS")
fail() { printf '[ERROR]  %s\n' "$*" >&2; exit 1; }
help() {
    cat <<'EOF'
用法: blue-green.sh [--dry-run] <prepare|status|deploy blue|green|switch blue|green>
deploy 后可追加 deploy.sh 参数；构建使用项目 package.sh，部署和切流分开执行。

项目拓扑（必填）: BLUE_REMOTE、GREEN_REMOTE、BLUE_IP、GREEN_IP。
SSH 目标支持别名或 user@host，沿用已有 SSH 主机指纹配置。
切流另需: LB_REMOTE、NGINX_DIR，或 NGINX_BIN/NGINX_CONFIG/UPSTREAM_FILE/ACTIVE_COLOR_FILE。
可选: DEPLOY_PROFILE、REMOTE_DEPLOY_DIR、GATEWAY_PORT、NACOS_GROUP_PREFIX、
SKYWALKING_BACKEND、NGINX_USE_SUDO=true、DEPLOY_SSH_KEY、DEPLOY_KNOWN_HOSTS。
REMOTE_DEPLOY_DIR 默认是远程用户主目录下的 webapps，支持绝对路径。
DEPLOY_SCRIPT 可覆盖同目录的部署入口。

prepare 写入每个节点的 .env，保留其他配置并备份原文件。
deploy 发布一个颜色；switch 检查目标端口，校验 Nginx 后切流，失败恢复配置。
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
    [[ -z "$SKYWALKING_BACKEND" || "$SKYWALKING_BACKEND" =~ ^[A-Za-z0-9_.:,-]+$ ]] || fail 'SkyWalking 地址无效'
    [[ -n "$REMOTE_DEPLOY_DIR" && "$REMOTE_DEPLOY_DIR" != / && "$REMOTE_DEPLOY_DIR" != . && "$REMOTE_DEPLOY_DIR" != .. ]] || fail '远程部署目录无效'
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
    local color="$1" nginx_bin nginx_config target marker config_tmp remote_tmp transport
    node_values "$color"
    [[ "$LB_REMOTE" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || fail '切流需要显式配置 LB_REMOTE'
    nginx_bin="${NGINX_BIN:-${NGINX_DIR:+$NGINX_DIR/sbin/nginx}}"
    nginx_config="${NGINX_CONFIG:-${NGINX_DIR:+$NGINX_DIR/conf/nginx.conf}}"
    target="${UPSTREAM_FILE:-${NGINX_DIR:+$NGINX_DIR/conf/conf.d/gateway.app}}"
    marker="${ACTIVE_COLOR_FILE:-${NGINX_DIR:+$NGINX_DIR/conf/conf.d/.active-color}}"
    [[ -n "$nginx_bin" && -n "$nginx_config" && -n "$target" && -n "$marker" ]] || fail '请配置 NGINX_DIR 或全部 Nginx 路径变量'
    [[ "$DRY_RUN" != true ]] || { printf '切流计划: %s -> %s:%s，配置 %s:%s\n' "$color" "$IP" "$GATEWAY_PORT" "$LB_REMOTE" "$target"; return; }
    check_gateway || fail '目标 Gateway 端口未就绪，拒绝切流'
    config_tmp=$(mktemp)
    trap 'rm -f "$config_tmp"' EXIT
    remote_tmp=$("${SSH[@]}" "$LB_REMOTE" 'mktemp /tmp/gateway-next.XXXXXX')
    [[ "$remote_tmp" =~ ^/tmp/gateway-next\.[A-Za-z0-9]+$ ]] || fail '远程临时路径无效'
    local address="$IP"; [[ "$address" != *:* ]] || address="[$address]"
    printf '%s\n' 'upstream gateway {' '    zone gateway_blue_green 64k;' "    server $address:$GATEWAY_PORT max_fails=2 fail_timeout=10s;" '    keepalive 64;' '}' > "$config_tmp"
    printf -v transport '%q ' "${SSH[@]}"
    rsync -a -e "$transport" "$config_tmp" "$LB_REMOTE:$remote_tmp"
    remote_script "$LB_REMOTE" "$target" "$remote_tmp" "$nginx_bin" "$nginx_config" "$marker" "$color" "${NGINX_USE_SUDO:-false}" <<'BASH'
set -euo pipefail
target="$1" uploaded="$2" binary="$3" config="$4" marker="$5" color="$6"
[[ "$target" == /* && "$binary" == /* && "$config" == /* && "$marker" == /* ]] || { echo 'Nginx 路径需要远程绝对路径' >&2; exit 1; }
previous=$(mktemp "${target}.previous.XXXXXX")
next=$(mktemp "${target}.next.XXXXXX")
marker_next=$(mktemp "${marker}.next.XXXXXX")
trap 'rm -f "$uploaded" "$previous" "$next" "$marker_next"' EXIT
printf '%s\n' "$color" > "$marker_next"
cp -p "$target" "$previous"
cp -p "$target" "$next"
cat "$uploaded" > "$next"
mv "$next" "$target"
NGINX=("$binary" -c "$config")
[[ "$7" != true ]] || NGINX=(sudo -n "${NGINX[@]}")
if "${NGINX[@]}" -t && "${NGINX[@]}" -s reload && mv "$marker_next" "$marker"; then
    :
else
    cp -p "$previous" "$target"
    "${NGINX[@]}" -s reload || true
    exit 1
fi
BASH
    rm -f "$config_tmp"; trap - EXIT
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
                if [[ "$DRY_RUN" == true ]]; then printf '状态检查计划: %s %s:%s\n' "$REMOTE" "$IP" "$GATEWAY_PORT"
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
        deploy)
            [[ $# -ge 1 ]] || fail 'deploy 需要颜色'
            local color="$1" directory="$REMOTE_DEPLOY_DIR"; shift; node_values "$color"
            [[ "$directory" == /* ]] || directory="$HOME/$directory"
            local args=(--remotes "$REMOTE" --profile "$DEPLOY_PROFILE" --deploy-dir "$directory" --nacos-group "$GROUP" --nacos-ip "$IP" --deploy-color "$color" --fail-fast)
            [[ -z "$SKYWALKING_BACKEND" ]] || args+=(--skywalking --skywalking-backend "$SKYWALKING_BACKEND")
            [[ "$DRY_RUN" != true ]] || args+=(--dry-run)
            bash "$DEPLOY_SCRIPT" "${args[@]}" "$@" ;;
        switch) [[ $# -eq 1 ]] || fail 'switch 需要一个颜色'; switch_color "$1" ;;
        *) fail "未知命令: $command" ;;
    esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
