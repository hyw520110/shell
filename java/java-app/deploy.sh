#!/bin/bash

set -Eeo pipefail

# 全局配置与计时初始化
get_now_ms() {
    local now=""

    if command -v perl >/dev/null 2>&1; then
        now=$(perl -MTime::HiRes=time -e 'printf "%.0f\n", time() * 1000' 2>/dev/null || true)
        case "$now" in
            ''|*[!0-9]*)
                now=""
                ;;
        esac
        [ -n "$now" ] && { echo "$now"; return 0; }
    fi

    now=$(date +%s 2>/dev/null || echo 0)
    case "$now" in
        ''|*[!0-9]*)
            now=0
            ;;
    esac
    echo "$((now * 1000))"
}

readonly SCRIPT_START_TIME_MS=$(get_now_ms)
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CURRENT_DIR="$SCRIPT_DIR"
while [ ! -f "$CURRENT_DIR/pom.xml" ] && [ ! -f "$CURRENT_DIR/package.sh" ] && [ "$CURRENT_DIR" != / ]; do
    CURRENT_DIR=$(dirname "$CURRENT_DIR")
done
[ "$CURRENT_DIR" != / ] || CURRENT_DIR="$SCRIPT_DIR"
PROJECT_NAME="${PROJECT_NAME:-}"
BUILD_FILE="$CURRENT_DIR/package.sh"
DEPENDENCY_FILE="${CURRENT_DIR}/.service-order.conf"
# SSH 参数始终以数组传递；主机指纹按 OpenSSH 配置校验。
SSH_ARGS=(ssh -o ConnectTimeout=10 -o ServerAliveInterval=30)
if [ -n "${DEPLOY_SSH_PORT:-}" ]; then SSH_ARGS+=(-p "$DEPLOY_SSH_PORT"); fi
if [ -n "${DEPLOY_SSH_KEY:-}" ]; then SSH_ARGS+=(-i "$DEPLOY_SSH_KEY" -o IdentitiesOnly=yes); fi
if [ -n "${DEPLOY_KNOWN_HOSTS:-}" ]; then SSH_ARGS+=(-o "UserKnownHostsFile=$DEPLOY_KNOWN_HOSTS"); fi
if [ -n "${DEPLOY_SSH_PASSWORD:-}" ]; then
    command -v sshpass >/dev/null 2>&1 || { echo '密码连接需要 sshpass' >&2; exit 1; }
    export SSHPASS="$DEPLOY_SSH_PASSWORD"
    SSH_ARGS=(sshpass -e "${SSH_ARGS[@]}")
else
    SSH_ARGS+=(-o BatchMode=yes)
fi
printf -v RSYNC_SSH '%q ' "${SSH_ARGS[@]}"
run_ssh() { "${SSH_ARGS[@]}" "$@"; }
readonly SCRIPTS_AND_CONFIGS=("start.sh" "stop.sh" "status.sh" "skywalking-agent.sh")
readonly BACKUPS_TO_KEEP_DEFAULT=5

# 默认配置
DEFAULT_DEPLOY_TMP_DIR="$HOME/tmp"
DEFAULT_DEPLOY_BASE_DIR="$HOME/webapps"

# 全局状态变量
GZ_FILE_DIR="${GZ_FILE_DIR:-}"
DEPLOY_DIR_EXPLICIT=false
[[ -z "${DEPLOY_BASE_DIR:-}" ]] || DEPLOY_DIR_EXPLICIT=true
DEPLOY_BASE_DIR="${DEPLOY_BASE_DIR:-$DEFAULT_DEPLOY_BASE_DIR}"
SERVICE_NAMES="${SERVICE_NAMES:-}"
REMOTES_STR="${REMOTES_STR:-}"
LOCAL_DEPLOY_REQUESTED=false
CUSTOM_JVM_OPTS="${CUSTOM_JVM_OPTS:-}"
CUSTOM_BACKUP_DIR="${CUSTOM_BACKUP_DIR:-}"
STARTUP_TIMEOUT="${STARTUP_TIMEOUT:-60}"
KEEP_BACKUPS="${KEEP_BACKUPS:-$BACKUPS_TO_KEEP_DEFAULT}"
LOG_LEVEL="${LOG_LEVEL:-INFO}"
SKYWALKING_ENABLED="${SKYWALKING_ENABLED:-auto}"
NACOS_DISCOVERY_GROUP="${NACOS_DISCOVERY_GROUP:-}"
NACOS_DISCOVERY_IP="${NACOS_DISCOVERY_IP:-}"
DEPLOY_COLOR="${DEPLOY_COLOR:-}"
SKYWALKING_BACKEND_SERVICES="${SKYWALKING_BACKEND_SERVICES:-${SW_AGENT_COLLECTOR_BACKEND_SERVICES:-}}"
SW_AGENT_COLLECTOR_BACKEND_SERVICES="${SW_AGENT_COLLECTOR_BACKEND_SERVICES:-$SKYWALKING_BACKEND_SERVICES}"
SKYWALKING_GRPC_LOG_LEVEL="${SKYWALKING_GRPC_LOG_LEVEL:-OFF}"
SKYWALKING_AGENT_VERSION="${SKYWALKING_AGENT_VERSION:-}"
SKYWALKING_AGENT_JAR="${SKYWALKING_AGENT_JAR:-}"
REMOTE_HEALTH_PORT="${REMOTE_HEALTH_PORT:-}"
REMOTE_HEALTH_PATH="${REMOTE_HEALTH_PATH:-}"
REMOTE_HEALTH_TIMEOUT="${REMOTE_HEALTH_TIMEOUT:-60}"
REMOTE_DEPLOY_BASE_DIR=""
REMOTE_CUSTOM_BACKUP_DIR=""
JAR_FILE="${JAR_FILE:-}"
HEALTH_URL="${HEALTH_URL:-}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-60}"

# 标志位
FAIL_FAST="${FAIL_FAST:-}"
PERFORM_ROLLBACK="${PERFORM_ROLLBACK:-false}"
ROLLBACK_ONLY=false
FORCE_DEPLOYMENT="${FORCE_DEPLOYMENT:-false}"
FORCE_BUILD="${FORCE_BUILD:-false}"
ARTIFACT_INPUT=false
DEPLOY_BUILDER=""
DRY_RUN=false
NO_STARTUP_LOG="${NO_STARTUP_LOG:-false}"
DRY_RUN_CLEANUP="${DRY_RUN_CLEANUP:-false}"
IS_DEV_MODE=false
IS_REMOTE_EXECUTION=false
HAS_DETECTED_CHANGES=false
MAVEN_PROFILE="${MAVEN_PROFILE:-dev}"

# 缓存变量
REMOTE_MANIFEST_PATH="${DEPLOY_BASE_DIR}/.deploy.manifest"
# 启停入口与 package.sh、start.sh 的约定，不作为增量校验目录清单。
readonly RUNTIME_BIN=bin RUNTIME_LIB=lib

show_help() {
    cat << EOF
部署脚本, 支持本地和远程增量部署。

用法: ./deploy.sh [选项]

选项:
  -n, --app-name <名称>   仅部署指定的单个应用；不能与 --services 混用
  -s, --services <列表>    需部署的服务名列表，支持多个(,分隔)，不指定默认所有。
  -r, --remotes <列表>     远程主机列表，格式: "user1@host1,user2@host2"。
  --src-dir <目录>         发布已有服务包（不执行项目构建）；与 --jar 二选一。
  --project-dir <目录>     指定项目根目录，读取该项目的构建脚本与服务顺序。
  --jar <文件>            发布单个 JAR，必须用 --services 指定一个服务名。
  -d, --deploy-dir <目录>  基础部署目录，远程路径由目标机解析。默认: ~/webapps。
  -P, --profile <环境>     Maven 部署环境/Profile (dev, test, prod)。默认: dev。
  -j, --jvm <参数>         指定JVM参数。
  --fail-fast             首个服务部署失败时立即终止；默认 dev 关闭，test/staging/prod 开启。
  --rollback              部署失败时自动回滚到上一个版本。
  --rollback-only         手动恢复一个服务的最新备份，必须指定 --services。
  --backup-dir <目录>      指定备份目录，远程部署时传递给目标机。
  --keep-backups <数量>    保留的备份数量 (默认: 5)。
  --dry-run-cleanup       仅显示备份清理信息而不实际删除。
  --dry-run               预览构建与部署决策，不构建、不传输、不修改目录。
  -v, --verbose           显示变更路径及部署诊断。
  开发环境 dev/local/development 默认不备份、不自动回滚；DEV_MODE_BACKUP=true 可启用备份。
  --wait <秒>              服务启动等待超时时间 (默认: 60秒)。
  -q, --no-startup-log     启动时不打印应用日志。
  -f, --force              强制部署，忽略版本哈希检查。
  --force-build           强制重新构建所有受影响模块。
  -b, --builder <工具>     将 gradle、mvnd 或 mvn 传给项目 package.sh（默认自动选择）。
  默认由 package.sh 按输入签名决定是否编译和归档。指定制品时不接受构建参数。
  --log-level <级别>       日志级别 (DEBUG, INFO, WARN, ERROR)。
  --skywalking            启用 SkyWalking Java Agent。
  --nacos-group <分组>     设置应用服务发现分组。
  --nacos-ip <地址>        设置服务注册 IP。
  --deploy-color <名称>   设置发布颜色标记。
  --skywalking-backend <地址> SkyWalking OAP gRPC 地址，例如 skywalking-server:11800。
  --skywalking-log-level <级别> 应用日志上报到 SkyWalking 的级别，默认 OFF。
  --skywalking-agent-version <版本> 指定 SkyWalking Java Agent 版本。
  --skywalking-agent-jar <路径> 指定本地 skywalking-agent.jar 路径。
  --remote-health-port <端口>   每台远端部署后检查该节点端口，成功后才继续下一台。
  --remote-health-path <路径>   可选 HTTP 健康路径；留空仅做 TCP 检查。
  --remote-health-timeout <秒>  单台远端健康检查超时，默认 60 秒。
  --health-url <URL>       每个服务启动后检查 HTTP/HTTPS 地址；失败时本次发布失败。
  --health-port <端口>      本机 TCP 就绪探测（与 --health-url 互斥），默认复核服务进程。
  --health-timeout <秒>    HTTP 健康检查总超时，默认 60 秒。
  -h, --help               显示此帮助信息。

EOF
}

# 哈希命令检测与包装
if command -v sha256sum >/dev/null 2>&1; then
    HASH_CMD="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
    HASH_CMD="shasum -a 256"
elif command -v md5sum >/dev/null 2>&1; then
    HASH_CMD="md5sum"
elif command -v md5 >/dev/null 2>&1; then
    HASH_CMD="md5 -q"
else
    echo "错误: 未找到支持的哈希命令 (sha256sum/md5sum/shasum/md5)" >&2; exit 1
fi

# 错误处理函数
error_handler() {
    local code=$1; local line=$2
    if [ $code -ne 0 ]; then
        printf "\n\033[31m%s\033[0m\n" "$(date '+%Y-%m-%d %H:%M:%S') [ERROR] 命令在第 ${line} 行执行失败，退出码 ${code}（隐藏命令参数）" >&2
    fi
}
trap 'error_handler $? $LINENO' ERR


# 通用辅助函数
log_message() {
    local level=$1; shift
    local levels="DEBUG INFO WARN ERROR"
    local actual_idx="${levels%%$level*}"; local min_idx="${levels%%$LOG_LEVEL*}"
    if [ ${#actual_idx} -ge ${#min_idx} ]; then
        case "$level" in
            "ERROR") printf "\n\033[31m%s\033[0m\n" "$(date '+%Y-%m-%d %H:%M:%S') [$level] $*" >&2 ;;
            "WARN")  printf "\n\033[33m%s\033[0m\n" "$(date '+%Y-%m-%d %H:%M:%S') [$level] $*" >&2 ;;
            *)       echo "$(date '+%Y-%m-%d %H:%M:%S') [$level] $*" >&2 ;;
        esac
    fi
}
log_debug() { log_message "DEBUG" "$@"; }
log_info()  { log_message "INFO" "$@"; }
log_warn()  { log_message "WARN" "$@"; }
log_error() { log_message "ERROR" "$@"; }
die()       { log_error "$*"; exit 1; }

list_local_host_aliases() {
    {
        echo "localhost"
        echo "127.0.0.1"
        echo "::1"
        hostname 2>/dev/null || true
        hostname -s 2>/dev/null || true
        hostname -f 2>/dev/null || true
        if command -v ip >/dev/null 2>&1; then
            ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1
        fi
        if command -v ifconfig >/dev/null 2>&1; then
            ifconfig 2>/dev/null | awk '/inet / {print $2}'
        fi
    } | awk 'NF' | sort -u
}

resolve_host_addresses() {
    local host="$1"
    {
        case "$host" in
            localhost)
                echo "127.0.0.1"
                echo "::1"
                ;;
        esac
        if command -v getent >/dev/null 2>&1; then
            getent hosts "$host" 2>/dev/null | awk '{print $1}' || true
        fi
        if command -v dscacheutil >/dev/null 2>&1; then
            dscacheutil -q host -a name "$host" 2>/dev/null | awk '/ip_address:/ {print $2}' || true
        fi
        if command -v dig >/dev/null 2>&1; then
            dig +short "$host" 2>/dev/null | awk '/^[0-9A-Fa-f:.]+$/ {print $1}' || true
        fi
        if command -v host >/dev/null 2>&1; then
            host "$host" 2>/dev/null | awk '/has address/ {print $4} /has IPv6 address/ {print $5}' || true
        fi
    } | awk 'NF' | sort -u
}

is_local_remote() {
    local remote="$1"
    # 回环地址上的独立 SSH 端口（如容器映射）仍是远程目标。
    if [ -n "${DEPLOY_SSH_PORT:-}" ] && [ "$DEPLOY_SSH_PORT" != 22 ]; then
        return 1
    fi
    local host="${remote#*@}"
    local alias address
    while IFS= read -r alias; do
        if [ "$host" = "$alias" ]; then
            return 0
        fi
    done < <(list_local_host_aliases)
    while IFS= read -r address; do
        while IFS= read -r alias; do
            if [ "$address" = "$alias" ]; then
                return 0
            fi
        done < <(list_local_host_aliases)
    done < <(resolve_host_addresses "$host")
    return 1
}

normalize_remotes() {
    local raw="$1"
    local normalized=()
    local remote
    local remotes=()
    IFS=',' read -r -a remotes <<< "$raw"
    for remote in "${remotes[@]}"; do
        remote="${remote//[[:space:]]/}"
        remote="${remote//&amp;#64;/@}"
        remote="${remote//&#64;/@}"
        remote="${remote//#/@}"
        # 兼容 Jenkins 节点名 user_host 格式（_ 替代 @）
        local was_node_name=false
        if [[ "$remote" != *@* ]] && [[ "$remote" == *"_"* ]]; then
            local user="${remote%%_*}"
            local host="${remote#*_}"
            if [[ "$user" =~ ^[A-Za-z0-9_.-]+$ ]] && [[ "$host" =~ ^[A-Za-z0-9_.-]+$ ]]; then
                remote="${user}@${host}"
                was_node_name=true
            fi
        fi
        remote="${remote%:selected}"
        [[ "$remote" == *":disabled" ]] && continue
        [ -z "$remote" ] && continue
        # Jenkins 节点名格式（user_host）的目标始终走远程 SSH，不做本机检查
        if [ "$was_node_name" = false ]; then
            if is_local_remote "$remote"; then
                log_info "远程目标 $remote 指向当前执行机，按本机部署处理。"
                LOCAL_DEPLOY_REQUESTED=true
                continue
            fi
        fi
        case "$remote" in
            app-*)
                if [ -n "${DEPLOY_APP_REMOTE_USER:-}" ]; then remote="$DEPLOY_APP_REMOTE_USER@${remote#app-}"; fi
                ;;
        esac
        if [ "$was_node_name" = false ] && is_local_remote "$remote"; then
            log_info "远程目标 $remote 指向当前执行机，按本机部署处理。"
            LOCAL_DEPLOY_REQUESTED=true
            continue
        fi
        if [[ ! "$remote" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
            die "远程主机格式错误，请使用 SSH 别名或 user@host；本机部署使用 localhost。"
        fi
        normalized+=("$remote")
    done
    REMOTES_STR="$(join_array_comma "${normalized[@]}")"
}

check_command() {
    for cmd in "$@"; do command -v "$cmd" >/dev/null 2>&1 || die "必需的命令 $cmd 未找到"; done
}

deploy_real_path() {
    local path="$1" parent leaf
    [[ "$path" == /* ]] || path="$PWD/$path"
    if [ -d "$path" ]; then (cd "$path" && pwd -P); return; fi
    parent=$(deploy_real_path "$(dirname "$path")") || return 1
    leaf=$(basename "$path")
    case "$leaf" in
        .) printf '%s\n' "$parent" ;;
        ..) dirname "$parent" ;;
        *) printf '%s/%s\n' "${parent%/}" "$leaf" ;;
    esac
}

validate_deploy_directory() {
    local target probe home
    [ -n "$1" ] || { log_error '部署目录不能为空'; return 1; }
    target=$(deploy_real_path "$1") || return 1
    home=$(deploy_real_path "$HOME") || return 1
    case "$target" in /|"$home") log_error '拒绝使用根目录或用户主目录'; return 1 ;; esac
    [[ ! -e "$target" || -d "$target" ]] || { log_error '部署目标不是目录'; return 1; }
    [[ ! -L "$target" ]] || { log_error '部署目标包含无法解析的软链接'; return 1; }
    # 入口既可在项目中运行，也可独立分发；不依赖运维仓库辅助文件。
    for probe in "$SCRIPT_DIR" "$target"; do
        while [[ "$probe" != / ]]; do
            if [[ -f "$probe/AGENTS.md" && -f "$probe/ai/ai-hub.sh" ]]; then
                case "$target/" in "$probe/"*) log_error '拒绝将部署数据写入运维仓库'; return 1 ;; esac
                case "$probe/" in "$target/"*) log_error '部署目录包含运维仓库，拒绝操作'; return 1 ;; esac
            fi
            probe="${probe%/*}"
            [ -n "$probe" ] || probe=/
        done
    done
    printf '%s\n' "$target"
}

validate_remote_directory_input() {
    local path="$1"
    [[ -n "$path" && "$path" != / && "$path" != "$HOME" ]] || { log_error '远程目录不能是根目录或用户主目录'; return 1; }
    case "/$path/" in */./*|*/../*) log_error '远程目录不能包含点路径段'; return 1 ;; esac
    printf '%s\n' "$path"
}

remote_directory_expression() {
    local path="$1" quoted
    if [[ "$path" == "$HOME/"* ]]; then
        printf -v quoted '%q' "${path#$HOME/}"
        printf '"$HOME"/%s' "$quoted"
    else
        printf '%q' "$path"
    fi
}

update_remote_branch_namespace() {
    [ "$IS_REMOTE_EXECUTION" = true ] && [ "$MAVEN_PROFILE" = dev ] && [ -n "${DEPLOY_BRANCH_NAMESPACE:-}" ] || return 0
    [[ "$DEPLOY_BRANCH_NAMESPACE" != HEAD && "$DEPLOY_BRANCH_NAMESPACE" =~ ^[A-Za-z0-9_./-]+$ ]] || return 1
    mkdir -p "$DEPLOY_BASE_DIR" || return 1
    local temporary
    temporary=$(mktemp "$DEPLOY_BASE_DIR/.env.XXXXXX") || return 1
    if [ -f "$DEPLOY_BASE_DIR/.env" ]; then
        awk '!/^NACOS_DISCOVERY_NAMESPACE=/' "$DEPLOY_BASE_DIR/.env" > "$temporary" || { rm -f "$temporary"; return 1; }
    fi
    if ! printf 'NACOS_DISCOVERY_NAMESPACE=%q\n' "$DEPLOY_BRANCH_NAMESPACE" >> "$temporary" || ! chmod 600 "$temporary" || ! mv "$temporary" "$DEPLOY_BASE_DIR/.env"; then
        rm -f "$temporary"; return 1
    fi
}

find_support_file() {
    local name=$1
    if [ -f "$CURRENT_DIR/scripts/java-app/$name" ]; then
        echo "$CURRENT_DIR/scripts/java-app/$name"
    elif [ -f "$CURRENT_DIR/$name" ]; then
        echo "$CURRENT_DIR/$name"
    elif [ -f "$CURRENT_DIR/scripts/$name" ]; then
        echo "$CURRENT_DIR/scripts/$name"
    elif [ -f "$SCRIPT_DIR/$name" ]; then
        echo "$SCRIPT_DIR/$name"
    fi
}

should_backup_service() {
    if [ "$IS_DEV_MODE" = true ] && [ "${DEV_MODE_BACKUP:-false}" != "true" ]; then
        return 1
    fi

    return 0
}

safe_remove_tree() {
    local target=$1

    if [ -z "$target" ] || [ "$target" = "/" ] || [ "$target" = "$HOME" ] || [ "$target" = "$DEPLOY_BASE_DIR" ]; then
        log_error "拒绝清理高风险目录: ${target:-<empty>}"
        return 1
    fi

    [ -d "$target" ] || return 0

    local empty_dir="${DEPLOY_BASE_DIR}/.deploy-empty"
    mkdir -p "$empty_dir"
    rsync -a --delete "$empty_dir"/ "$target"/
    rmdir "$target" 2>/dev/null || true
}

restore_backup_snapshot() {
    local service_name=$1
    local deploy_dir=$2
    local backup_dir=$3

    [ -n "$backup_dir" ] || return 1
    if [ ! -d "$backup_dir" ]; then
        log_warn "备份目录不存在，无法恢复: $backup_dir"
        return 1
    fi

    mkdir -p "$deploy_dir"
    if ! rsync -a --delete "$backup_dir"/ "$deploy_dir"/; then
        log_warn "恢复 $service_name 的备份目录失败: $backup_dir -> $deploy_dir"
        return 1
    fi

    log_warn "已从备份恢复 $service_name: $deploy_dir"
}

install_deploy_root_helpers() {
    mkdir -p "$DEPLOY_BASE_DIR"

    local status_file
    status_file=$(find_support_file "status.sh")
    if [ -n "$status_file" ]; then
        if ! cp "$status_file" "${DEPLOY_BASE_DIR}/status.sh"; then
            log_warn "同步部署根目录 status.sh 失败: $status_file -> ${DEPLOY_BASE_DIR}/status.sh"
        else
            chmod +x "${DEPLOY_BASE_DIR}/status.sh" || log_warn "设置部署根目录 status.sh 执行权限失败"
        fi
    fi

    if [ -f "$DEPENDENCY_FILE" ]; then
        cp "$DEPENDENCY_FILE" "${DEPLOY_BASE_DIR}/.service-order.conf" \
            || log_warn "同步部署根目录依赖顺序文件失败: $DEPENDENCY_FILE"
    fi
}

format_file_size() {
    local b=$1
    if [ $b -ge 1073741824 ]; then echo "$(($b/1073741824)) GB"
    elif [ $b -ge 1048576 ]; then echo "$(($b/1048576)) MB"
    elif [ $b -ge 1024 ]; then echo "$(($b/1024)) KB"
    else echo "$b bytes"; fi
}

format_transfer_speed() {
    local bps=$1
    if [ $bps -ge 1048576 ]; then echo "$(($bps/1048576)) MB/s"
    elif [ $bps -ge 1024 ]; then echo "$(($bps/1024)) KB/s"
    else echo "$bps B/s"; fi
}

format_duration_ms() {
    local elapsed_ms=$1
    local seconds=$((elapsed_ms / 1000))
    local millis=$((elapsed_ms % 1000))
    printf "%d.%03d 秒" "$seconds" "$millis"
}

join_array_comma() { local IFS=','; echo "$*"; }

calculate_file_hash() {
    local file_path=$1; [ -f "$file_path" ] && $HASH_CMD "$file_path" 2>/dev/null | awk '{print $1}' || echo ""
}
find_package_path() {
    local name=$1; local dir=$2
    if [ -n "$JAR_FILE" ]; then
        [ -f "$JAR_FILE" ] && printf '%s\n' "$JAR_FILE"
        return 0
    fi
    local p="" f count=0 version="" properties="$dir/maven-archiver/pom.properties"
    if [ -f "$properties" ]; then version=$(sed -n 's/^version=//p' "$properties" | tr -d '\r' | head -n 1); fi
    for f in "${dir}/${name}-"*.tar.gz "${dir}/${name}.tar.gz"; do
        [ -f "$f" ] || continue
        if [ -n "$version" ] && [[ "$(basename "$f")" != "$name-$version.tar.gz" && "$(basename "$f")" != "$name-$version-"*.tar.gz ]]; then continue; fi
        p="$f"; count=$((count + 1))
    done
    if [ "$count" -eq 0 ] && [ -z "$version" ] && [ -d "$dir" ]; then
        while IFS= read -r f; do
            p="$f"; count=$((count + 1))
        done < <(find "$dir" -type f \( -name "${name}-*.tar.gz" -o -name "${name}.tar.gz" \) -print | sort)
    fi
    if [ "$count" -gt 1 ]; then log_error "服务 $name 存在多个候选发布包，请使用只包含目标版本的制品目录"; return 1; fi
    echo "$p"
}

# 各脚本独立分发。锁位于服务目录之外，目录切换、强制重启和回滚期间由调用方持有。
OWNED_SERVICE_LOCKS=()
release_service_locks() {
    local path
    for path in ${OWNED_SERVICE_LOCKS[@]+"${OWNED_SERVICE_LOCKS[@]}"}; do
        [ "$(cat "$path/pid" 2>/dev/null || true)" = "$$" ] || continue
        rm -f -- "$path/pid" "$path/restored" && rmdir -- "$path" 2>/dev/null || true
    done
    OWNED_SERVICE_LOCKS=()
}

acquire_service_lock() {
    local root name path owner
    [ -n "$1" ] && [ "$1" != / ] || return 1
    root=$(cd "$(dirname "${1%/}")" && pwd -P) || return 1
    name=${1%/}; name=${name##*/}
    [[ -n "$name" && "$name" != . && "$name" != .. && "$name" != *$'\n'* ]] || return 1
    path="$root/.deploy-locks/$name"
    if [ -n "${SERVICE_LOCK_OWNER:-}" ] && [[ "$SERVICE_LOCK_OWNER" =~ ^[0-9]+$ ]] &&
        [ "$(cat "$path/pid" 2>/dev/null || true)" = "$SERVICE_LOCK_OWNER" ] && kill -0 "$SERVICE_LOCK_OWNER" 2>/dev/null; then
        return 0
    fi
    [ ! -L "$root/.deploy-locks" ] || { echo '拒绝使用软链接锁目录' >&2; return 1; }
    mkdir -p "$root/.deploy-locks" || return 1
    if ! mkdir "$path" 2>/dev/null; then
        owner=$(cat "$path/pid" 2>/dev/null || true)
        printf '服务 %s 正在启停或发布，或有遗留锁（PID=%s），请先核实：%s\n' "$name" "${owner:-未知}" "$path" >&2
        return 1
    fi
    if ! printf '%s\n' "$$" > "$path/pid"; then rmdir "$path" 2>/dev/null || true; return 1; fi
    OWNED_SERVICE_LOCKS+=("$path")
    export SERVICE_LOCK_OWNER=$$
}

# READY_MODE=process|tcp|http；HTTP 对 Actuator 检查顶层 status，普通端点接受 2xx。
probe_service() {
    local mode=$1 endpoint=$2 seconds=${3:-3} response code body
    case "$mode" in
        process) return 0 ;; # 调用方已验证 PID 归属和存活
        tcp)
            command -v nc >/dev/null 2>&1 || { echo 'TCP 探测需要 nc' >&2; return 2; }
            [[ "$endpoint" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$endpoint" -le 65535 ] || return 2
            nc -z -w "$seconds" 127.0.0.1 "$endpoint" >/dev/null 2>&1 ;;
        http)
            command -v curl >/dev/null 2>&1 || { echo 'HTTP 探测需要 curl' >&2; return 2; }
            [[ "$endpoint" =~ ^https?://[^[:space:]]+$ ]] || return 2
            response=$(curl -sS --connect-timeout "$seconds" --max-time "$seconds" -w '\n%{http_code}' "$endpoint" 2>/dev/null) || return 1
            code=${response##*$'\n'}
            [[ "$code" =~ ^2[0-9][0-9]$ ]] || return 1
            body=${response%$'\n'*}
            case "${endpoint%%\?*}" in
                */actuator/health|*/actuator/health/*) ;;
                *) [[ "$body" =~ ^[[:space:]]*\{ ]] || return 0 ;;
            esac
            if command -v jq >/dev/null 2>&1; then
                printf '%s' "$body" | jq -es 'length == 1 and (.[0] | type == "object" and .status == "UP")' >/dev/null 2>&1
            elif command -v python3 >/dev/null 2>&1; then
                printf '%s' "$body" | python3 -c 'import sys,json; v=json.load(sys.stdin); sys.exit(not isinstance(v,dict) or v.get("status")!="UP")' 2>/dev/null
            else
                echo 'JSON 健康检查需要 jq 或 python3' >&2; return 2
            fi ;;
        *) echo 'READY_MODE 仅支持 process、tcp、http' >&2; return 2 ;;
    esac
}
read_service_probe() {
    local file key value
    for file in "$1/.env" "$1/$2/.env"; do
        [ -f "$file" ] || continue
        while IFS='=' read -r key value || [ -n "$key" ]; do
            value=${value%$'\r'}
            case "$value" in \"*\"|\'*\') value=${value:1:${#value}-2} ;; esac
            case "$key" in READY_MODE) mode=$value ;; READY_PORT) port=$value ;; READY_URL) url=$value ;; esac
        done < "$file"
    done
}

resolve_probe() {
    local service=$1
    read_service_probe "$DEPLOY_BASE_DIR" "$service"
    if [ -n "$HEALTH_URL" ]; then mode=http; endpoint=${HEALTH_URL//\{service\}/$service}
    elif [ -n "${HEALTH_PORT:-}" ]; then mode=tcp; endpoint=$HEALTH_PORT
    else
        if [ -z "$mode" ]; then
            if [ -n "$url" ]; then mode=http; elif [ -n "$port" ]; then mode=tcp; else mode=process; fi
        fi
        if [ "$mode" = tcp ]; then endpoint=$port; else endpoint=${url:-http://127.0.0.1:$port/actuator/health}; fi
    fi
    case "$mode" in
        process) ;;
        http) [[ "$endpoint" =~ ^https?://[^[:space:]]+$ && "$endpoint" != *":/actuator/health" ]] && command -v curl >/dev/null || { log_error '请检查 HTTP 就绪配置与 curl'; return 1; } ;;
        tcp) [[ "$endpoint" =~ ^[1-9][0-9]{0,4}$ && "$endpoint" -le 65535 ]] && command -v nc >/dev/null || { log_error '请检查 TCP 就绪配置与 nc'; return 1; } ;;
        *) log_error 'READY_MODE 必须为 process、tcp 或 http'; return 1 ;;
    esac
}

check_service_health() {
    local service=$1 mode=${READY_MODE:-} url=${READY_URL:-} port=${READY_PORT:-} endpoint="" deadline=$((SECONDS + HEALTH_TIMEOUT)) remaining request_timeout rc
    resolve_probe "$service" || return 1
    while (( SECONDS < deadline )); do
        remaining=$((deadline - SECONDS))
        request_timeout=$remaining
        (( request_timeout <= 5 )) || request_timeout=5
        if service_is_running "$service" && probe_service "$mode" "$endpoint" "$request_timeout"; then
            return 0
        else
            rc=$?
            [ "$rc" != 2 ] || return 1
        fi
        (( SECONDS < deadline )) && sleep 1
    done
    log_error "服务 $service 就绪探测超时（${mode}）"
    return 1
}


service_is_running() {
    local dir="${DEPLOY_BASE_DIR}/$1"
    dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
    ps -ww -axo stat=,args= | awk -v path="$dir/" '
        $1 !~ /Z/ && $2 ~ /(^|\/)java$/ && index($0," -jar " path) { found=1 }
        END { exit !found }
    '
}

kill_process_tree() {
    local pid=$1
    local child=""

    for child in $(pgrep -P "$pid" 2>/dev/null || true); do
        kill_process_tree "$child"
    done

    kill -TERM "$pid" 2>/dev/null || true
}

run_start_script_with_timeout() {
    local service_name=$1
    local deploy_dir=$2
    local startup_timeout=$3
    local hard_timeout=$((startup_timeout + 30))
    local cmd_pid=""
    local status=0
    local elapsed=0
    local status_file=""
    local start_args=("./${RUNTIME_BIN}/start.sh" "-t" "$startup_timeout")
    if grep -Fq -- "-b|--background)" "$deploy_dir/${RUNTIME_BIN}/start.sh" 2>/dev/null; then start_args+=(--background); fi
    # 非交互执行兼容旧版启动器；--no-startup-log 不能继续用已改为应用名的 -n。
    [ "$SKYWALKING_ENABLED" != true ] || start_args+=(--skywalking)
    if [ "$SKYWALKING_ENABLED" != false ] && [ -n "$SKYWALKING_BACKEND_SERVICES" ]; then start_args+=(--skywalking-backend "$SKYWALKING_BACKEND_SERVICES"); fi

    [ "$NO_STARTUP_LOG" = "true" ] && start_args+=("--no-startup-log")

    status_file=$(mktemp "/tmp/${service_name}.start.XXXXXX") || return 1
    rm -f "$status_file"

    (
        if ! cd "$deploy_dir"; then
            echo 1 > "$status_file"
            exit 0
        fi
        set +e
        "${start_args[@]}" </dev/null
        status=$?
        set -e
        echo "$status" > "$status_file"
    ) &
    cmd_pid=$!

    while [ ! -f "$status_file" ]; do
        if [ "$elapsed" -ge "$hard_timeout" ]; then
            log_error "$service_name 启动命令超过外层超时 ${hard_timeout}s，终止卡住的启动进程"
            kill_process_tree "$cmd_pid"
            sleep 3
            kill -KILL "$cmd_pid" 2>/dev/null || true
            wait "$cmd_pid" 2>/dev/null || true
            rm -f "$status_file"
            return 124
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done

    status=$(cat "$status_file" 2>/dev/null || echo 1)
    wait "$cmd_pid" 2>/dev/null || true
    rm -f "$status_file"
    return "$status"
}

# 部署失败回退函数
rollback_to_backup() {
    local service_name=$1 deploy_base_dir=$2
    local backup_base_dir="${DEPLOY_BASE_DIR%/*}/backup"
    [ -n "$CUSTOM_BACKUP_DIR" ] && backup_base_dir="$CUSTOM_BACKUP_DIR"

    # 查找最新备份
    local latest_backup_dir=$(find "${backup_base_dir}/${service_name}" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort -r | head -n1)

    if [ -z "$latest_backup_dir" ] || [ ! -d "$latest_backup_dir" ]; then
        log_error "未找到服务 $service_name 的备份版本，无法执行回退操作"
        return 1
    fi

    local deploy_dir="${deploy_base_dir}/${service_name}"
    validate_deploy_directory "$deploy_dir" >/dev/null || return 1

    log_info "开始回退服务 $service_name 到备份版本: $latest_backup_dir"

    # 停止可能还在运行的当前服务
    if [ -f "${deploy_dir}/${RUNTIME_BIN}/stop.sh" ]; then
        (cd "$deploy_dir" && ./${RUNTIME_BIN}/stop.sh --app-name "$service_name" --base-dir "$deploy_dir" &>/dev/null) || log_info "尝试停止当前服务"
    fi

    # 恢复备份到部署目录，使用 --delete 镜像同步，避免直接删除部署目录。
    mkdir -p "$deploy_dir"
    if ! rsync -a --delete "$latest_backup_dir"/ "$deploy_dir"/; then
        log_error "恢复备份失败"
        return 1
    fi

    log_info "服务 $service_name 已回退到备份版本，尝试重新启动..."

    # 尝试启动回退后的服务
    export CUSTOM_JVM_OPTS
    local t=$((STARTUP_TIMEOUT + 30))
    if run_start_script_with_timeout "$service_name" "$deploy_dir" "$t" && check_service_health "$service_name"; then
        log_info "回退后的服务 $service_name 启动成功"
        return 0
    else
        log_error "回退后的服务 $service_name 启动失败"
        return 1
    fi
}

update_application_env() {
    local directory="$1" key value temp
    local entries=()
    # 保留发布时指定的运行参数，独立 start/status restart 才能使用相同配置。
    [ -z "$CUSTOM_JVM_OPTS" ] || entries+=("CUSTOM_JVM_OPTS=$CUSTOM_JVM_OPTS")
    entries+=("SKYWALKING_ENABLED=$SKYWALKING_ENABLED")
    [ -z "$SW_AGENT_COLLECTOR_BACKEND_SERVICES" ] || entries+=("SW_AGENT_COLLECTOR_BACKEND_SERVICES=$SW_AGENT_COLLECTOR_BACKEND_SERVICES")
    [ -z "$SKYWALKING_AGENT_VERSION" ] || entries+=("SKYWALKING_AGENT_VERSION=$SKYWALKING_AGENT_VERSION")
    [ -z "$SKYWALKING_AGENT_JAR" ] || entries+=("SKYWALKING_AGENT_JAR=$SKYWALKING_AGENT_JAR")
    entries+=("SKYWALKING_GRPC_LOG_LEVEL=$SKYWALKING_GRPC_LOG_LEVEL")
    if [ -n "$NACOS_DISCOVERY_GROUP" ]; then entries+=("NACOS_DISCOVERY_GROUP=$NACOS_DISCOVERY_GROUP" "NACOS_GROUP=$NACOS_DISCOVERY_GROUP" "SPRING_CLOUD_NACOS_DISCOVERY_GROUP=$NACOS_DISCOVERY_GROUP"); fi
    if [ -n "$NACOS_DISCOVERY_IP" ]; then entries+=("NACOS_DISCOVERY_IP=$NACOS_DISCOVERY_IP" "SPRING_CLOUD_NACOS_DISCOVERY_IP=$NACOS_DISCOVERY_IP"); fi
    [ -z "$DEPLOY_COLOR" ] || entries+=("DEPLOY_COLOR=$DEPLOY_COLOR")
    [ ${#entries[@]} -gt 0 ] || return 0
    temp=$(mktemp "$directory/.env.XXXXXX") || return 1
    if [ -f "$directory/.env" ]; then cat "$directory/.env" > "$temp" || return 1; fi
    local entry
    for entry in "${entries[@]}"; do
        key="${entry%%=*}"; value="${entry#*=}"
        awk -F= -v key="$key" '$1 != key' "$temp" > "$temp.next" || return 1
        printf '%s=%q\n' "$key" "$value" >> "$temp.next"
        mv "$temp.next" "$temp" || return 1
    done
    chmod 600 "$temp"
    mv "$temp" "$directory/.env"
}

deploy_service() (
    local name=$1; local dir="${DEPLOY_BASE_DIR}/${name}"
    validate_deploy_directory "$dir" >/dev/null || return 1
    local prod_backup_dir=""
    local staging_dir="${DEPLOY_BASE_DIR}/.deploy-staging/${name}.$$"
    local pkg=$(find_package_path "$name" "$GZ_FILE_DIR")
    [ -z "$pkg" ] && { log_error "未找到服务包: $name"; return 1; }
    if [ -z "$JAR_FILE" ] && ! tar -tzf "$pkg" >/dev/null; then
        log_error "服务压缩包无效，保持 $name 当前版本运行: $pkg"
        return 1
    fi
    log_info ">>> 正在部署: $name"
    local start=$(get_now_ms); local bk_root="${DEPLOY_BASE_DIR%/*}/backup/${name}"
    [ -n "$CUSTOM_BACKUP_DIR" ] && bk_root="$CUSTOM_BACKUP_DIR/${name}"

    if [ -f "${dir}/${RUNTIME_BIN}/stop.sh" ]; then
        log_debug "正在尝试优雅停止 $name..."
        if ! "${dir}/${RUNTIME_BIN}/stop.sh" --app-name "$name" --base-dir "$dir" >/dev/null 2>&1; then
            log_warn "停止超时，正在强制停止..."
            if ! "${dir}/${RUNTIME_BIN}/stop.sh" --app-name "$name" --base-dir "$dir" -f >/dev/null 2>&1; then
                log_error "无法停止 ${name}，拒绝替换正在使用的服务目录"
                return 1
            fi
        fi
    fi
    if [ -d "$dir" ]; then
        local bk_d="${bk_root}/$(date +%Y%m%d%H%M%S)"
        if should_backup_service; then
            if [ "$DRY_RUN_CLEANUP" = "true" ]; then log_info "[试运行] 备份目录: $dir -> $bk_d"
            else mkdir -p "$(dirname "$bk_d")" && mv "$dir" "$bk_d"
                prod_backup_dir="$bk_d"
                while IFS= read -r old_backup_dir; do
                    safe_remove_tree "$old_backup_dir" || true
                done < <(ls -1dt "${bk_root}"/*/ 2>/dev/null | tail -n +$((KEEP_BACKUPS + 1)) || true)
            fi
        else
            log_info "开发模式不保留历史备份，使用 staging + rsync 更新部署目录: $dir"
        fi
    fi

    if ! mkdir -p "$staging_dir"; then
        log_error "创建部署暂存目录失败: $staging_dir"
        restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
        return 1
    fi
    local package_ready=false
    if [ -n "$JAR_FILE" ]; then
        if mkdir -p "$staging_dir/${RUNTIME_LIB}" && cp "$pkg" "$staging_dir/${RUNTIME_LIB}/$name.jar"; then
            package_ready=true
        fi
    elif tar -xzf "$pkg" -C "$staging_dir" --strip-components=1; then
        package_ready=true
    fi
    if [ "$package_ready" != true ]; then
        log_error "准备服务包失败: $pkg"
        restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
        safe_remove_tree "$staging_dir" || true
        return 1
    fi
    if [ ! -d "${staging_dir}/${RUNTIME_BIN}" ] && ! mkdir -p "${staging_dir}/${RUNTIME_BIN}"; then
        log_error "创建脚本目录失败: ${staging_dir}/${RUNTIME_BIN}"
        restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
        safe_remove_tree "$staging_dir" || true
        return 1
    fi
    for file_item in "${SCRIPTS_AND_CONFIGS[@]}"; do
        local support_file
        support_file=$(find_support_file "$file_item")
        if [ -n "$support_file" ] && ! cp "$support_file" "${staging_dir}/${RUNTIME_BIN}/"; then
            log_error "复制部署脚本失败: $support_file"
            restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
            safe_remove_tree "$staging_dir" || true
            return 1
        fi
    done
    if ! chmod +x "${staging_dir}/${RUNTIME_BIN}/"*.sh; then
        log_error "设置部署脚本执行权限失败: ${staging_dir}/${RUNTIME_BIN}"
        restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
        safe_remove_tree "$staging_dir" || true
        return 1
    fi
    if [ ! -f "$staging_dir/.env" ]; then
        local previous_env="$dir/.env"
        [ -z "$prod_backup_dir" ] || previous_env="$prod_backup_dir/.env"
        if [ -f "$previous_env" ]; then cp -p "$previous_env" "$staging_dir/.env" || return 1; fi
    fi
    update_application_env "$staging_dir" || return 1
    if [ -f "$DEPENDENCY_FILE" ] && ! cp "$DEPENDENCY_FILE" "${staging_dir}/"; then
        log_error "复制依赖顺序文件失败: $DEPENDENCY_FILE"
        restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
        safe_remove_tree "$staging_dir" || true
        return 1
    fi
    if ! mkdir -p "$dir"; then
        log_error "创建部署目录失败: $dir"
        restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
        safe_remove_tree "$staging_dir" || true
        return 1
    fi
    log_debug "本地同步: rsync -a --delete ${staging_dir}/ -> ${dir}/"
    if ! rsync -a --delete --exclude=/logs/ --exclude=/data/ "$staging_dir"/ "$dir"/; then
        log_error "同步部署目录失败: $staging_dir -> $dir"
        restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
        safe_remove_tree "$staging_dir" || true
        return 1
    fi
    export CUSTOM_JVM_OPTS SKYWALKING_ENABLED SKYWALKING_BACKEND_SERVICES SW_AGENT_COLLECTOR_BACKEND_SERVICES SKYWALKING_GRPC_LOG_LEVEL SKYWALKING_AGENT_VERSION SKYWALKING_AGENT_JAR
    local t=$((STARTUP_TIMEOUT + 30))
    if ! run_start_script_with_timeout "$name" "$dir" "$t" || ! check_service_health "$name"; then
        log_error "$name 启动失败"
        if [ "$IS_DEV_MODE" = true ]; then
            safe_remove_tree "$staging_dir" || true
            log_warn "开发模式部署启动失败，不执行回退"
            return 1
        elif [ "$PERFORM_ROLLBACK" = "true" ]; then
            log_warn "正在尝试回退 $name..."
            if ! rollback_to_backup "$name" "$DEPLOY_BASE_DIR"; then
                log_error "$name 回滚失败"
                log_info "$name 部署失败且回滚失败，请手动处理"
                return 1
            fi
            : > "$DEPLOY_BASE_DIR/.deploy-locks/$name/restored"
            log_info "$name 回滚成功，本次发布仍按失败处理"
            return 1
        else
            log_warn "$name 部署完成但启动失败，请检查服务状态"
            safe_remove_tree "$staging_dir" || true
            return 1
        fi
    fi
    safe_remove_tree "$staging_dir" || true
    log_info "$name 部署成功，耗时 $(format_duration_ms $(($(get_now_ms) - start)))"
    return 0
)

# 仅忽略归档时间和压缩差异。路径、删除、权限与文件内容参与比较；
# 原始 SHA-256 独立用于传输校验。无法解析时不允许据此跳过。
release_digest() {
    command -v python3 >/dev/null || return 1
    python3 - "$1" "${2:-}" <<'PY'
import hashlib, os, stat, sys, tarfile
path=sys.argv[1]
rows={}
def add(name,mode,stream):
    if name in rows: raise ValueError("duplicate entry")
    h=hashlib.sha256()
    if stream:
        with stream:
            for chunk in iter(lambda:stream.read(1048576),b''): h.update(chunk)
    rows[name]=(mode & 0o7777,h.hexdigest() if stream else '-')
# 安装树只检查包声明的路径；运行期自行产生的文件不属于交付物。
dest=sys.argv[2]
root=None
with tarfile.open(path,'r|gz') as archive:
    for m in archive:
        if not (m.isfile() or m.isdir()): raise ValueError("unsupported entry")
        parts=m.name.rstrip('/').split('/')
        if any(x in ('','.','..') for x in parts): raise ValueError("invalid path")
        if root is None: root=parts[0]
        if root!=parts[0]: raise ValueError("multiple roots")
        if len(parts)==1:
            if not m.isdir(): raise ValueError("missing directory")
            continue
        name='/'.join(parts[1:])
        if not dest:
            add(name,m.mode,archive.extractfile(m) if m.isfile() else None)
            continue
        f=dest
        for part in parts[1:]:
            f=os.path.join(f,part)
            mode=os.lstat(f).st_mode
            if stat.S_ISLNK(mode): raise ValueError("symlink")
        if not (stat.S_ISREG(mode) if m.isfile() else stat.S_ISDIR(mode)): raise ValueError("type mismatch")
        add(name,mode,open(f,'rb') if m.isfile() else None)
if not rows: raise ValueError("empty")
print(hashlib.sha256(repr(sorted(rows.items())).encode()).hexdigest())
PY
}

restart_with_config() (
    local name=$1 dir="$DEPLOY_BASE_DIR/$1"
    [ ! -L "$dir/.env" ] || return 1
    if service_is_running "$name"; then
        "$dir/${RUNTIME_BIN}/stop.sh" --app-name "$name" --base-dir "$dir" || return 1
    fi
    update_application_env "$dir" || return 1
    run_start_script_with_timeout "$name" "$dir" "$STARTUP_TIMEOUT" && check_service_health "$name"
)

deployment_context_hash() {
    local service="$1" item support
    {
        if [ "${2:-}" != support ]; then
            printf '%s\0' "$MAVEN_PROFILE" "$CUSTOM_JVM_OPTS" "$NACOS_DISCOVERY_GROUP" "$NACOS_DISCOVERY_IP" "$DEPLOY_COLOR" \
                "$SKYWALKING_ENABLED" "$SKYWALKING_BACKEND_SERVICES" "$SW_AGENT_COLLECTOR_BACKEND_SERVICES" \
                "$SKYWALKING_GRPC_LOG_LEVEL" "$SKYWALKING_AGENT_VERSION" "$SKYWALKING_AGENT_JAR"
        fi
        for item in "${SCRIPTS_AND_CONFIGS[@]}"; do
            support=$(find_support_file "$item")
            printf '%s\0' "$item"
            if [ -n "$support" ]; then calculate_file_hash "$support"; fi
        done
        if [ -f "$DEPENDENCY_FILE" ]; then calculate_file_hash "$DEPENDENCY_FILE" || return 1; fi
        if [ "${2:-}" != support ]; then
            for item in "$DEPLOY_BASE_DIR/.env" "$DEPLOY_BASE_DIR/$service/.env"; do
                if [ -f "$item" ]; then calculate_file_hash "$item" || return 1; else printf 'missing\n'; fi
            done
        fi
    } | $HASH_CMD | awk '{print $1}'
}

# 在首个服务停机前，逐一核对整批制品、脚本、可用空间和目标权限。
preflight_deployment() {
    local name pkg dir helper archive info required=0 available size backup seen=" " package_sha checkfile
    [ "$#" -gt 0 ] || { log_error '发布列表为空'; return 1; }
    mkdir -p "$DEPLOY_BASE_DIR" || return 1
    [ -w "$DEPLOY_BASE_DIR" ] && [ -x "$DEPLOY_BASE_DIR" ] || { log_error '部署根目录不可写'; return 1; }
    local has_start=false has_stop=false mode url port endpoint
    for helper in start.sh stop.sh; do
        info=$(find_support_file "$helper") || return 1
        [ -n "$info" ] || continue
        [ -r "$info" ] && bash -n "$info" || { log_error "辅助脚本不可读或语法无效: $helper"; return 1; }
        if [ "$helper" = start.sh ]; then has_start=true; else has_stop=true; fi
    done
    if [ -n "$JAR_FILE" ] && { [ "$has_start" != true ] || [ "$has_stop" != true ]; }; then
        log_error '单 JAR 需要配套 start.sh、stop.sh'; return 1
    fi
    for name in "$@"; do
        [[ "$name" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ ]] || { log_error '发布服务名无效'; return 1; }
        [[ "$seen" != *" $name "* ]] || { log_error "重复服务: $name"; return 1; }
        seen="$seen$name "
        backup=${CUSTOM_BACKUP_DIR:-${DEPLOY_BASE_DIR%/*}/backup}
        while [ ! -d "$backup" ] && [ "$backup" != / ]; do backup=$(dirname "$backup"); done
        if should_backup_service && { [ ! -w "$backup" ] || [ ! -x "$backup" ]; }; then log_error "$name 备份目录不可写"; return 1; fi
        dir="$DEPLOY_BASE_DIR/$name"
        [ ! -L "$dir" ] && { [ ! -e "$dir" ] || { [ -d "$dir" ] && [ -w "$dir" ] && [ -x "$dir" ]; }; } || { log_error "$name 目标目录不可写或为软链接"; return 1; }
        validate_deploy_directory "$dir" >/dev/null || return 1
        mode=${READY_MODE:-}; url=${READY_URL:-}; port=${READY_PORT:-}; endpoint=""
        resolve_probe "$name" || return 1
        if [ -e "$dir/${RUNTIME_BIN}/stop.sh" ] || service_is_running "$name"; then
            [ -x "$dir/${RUNTIME_BIN}/stop.sh" ] && bash -n "$dir/${RUNTIME_BIN}/stop.sh" || { log_error "$name 缺少可用停止脚本"; return 1; }
        fi
        pkg=$(find_package_path "$name" "$GZ_FILE_DIR") || return 1
        [ -f "$pkg" ] && [ -s "$pkg" ] && [ -r "$pkg" ] || { log_error "$name 制品缺失或不可读"; return 1; }
        checkfile="$GZ_FILE_DIR/${DEPLOY_CHECKSUM_FILE:-SHA256SUMS}"
        if [ -f "$checkfile" ] && [ -z "$JAR_FILE" ]; then
            package_sha=$(awk -v pkg="${pkg##*/}" '{n=$2; sub(/^\*/,"",n); sub(/^\.\//,"",n); if(n==pkg){found++; hash=$1}} END{if(found!=1) exit 1;print tolower(hash)}' "$checkfile") ||
                { log_error "$name 未在校验清单中唯一登记"; return 1; }
            [ "$package_sha" = "$(calculate_file_hash "$pkg")" ] || { log_error "$name 制品 SHA-256 不一致"; return 1; }
        fi
        if [ -n "$JAR_FILE" ]; then
            unzip -tqq "$pkg" >/dev/null && unzip -p "$pkg" META-INF/MANIFEST.MF | grep -i '^Main-Class: .' >/dev/null || { log_error "$name JAR 损坏或没有主类"; return 1; }
            size=$(du -k "$pkg" | awk '{print $1}') || return 1
        else
            archive=$(tar -tzf "$pkg") || { log_error "$name 压缩包损坏"; return 1; }
            printf '%s\n' "$archive" | awk -F/ -v scripts="$RUNTIME_BIN" -v libs="$RUNTIME_LIB" -v start="$has_start" -v stop="$has_stop" '
                /^\// || /(^|\/)\.\.(\/|$)/ {bad=1}
                NF {split($0,a,"/"); if (!root) root=a[1]; if (root!=a[1]) bad=1}
                NF==3 && $2==libs && $3 ~ /[.]jar$/ {jar=1}
                NF==3 && $2==scripts && $3=="start.sh" {start="true"}
                NF==3 && $2==scripts && $3=="stop.sh" {stop="true"}
                END {exit (bad || !jar || start!="true" || stop!="true")}' || { log_error "$name 包路径、JAR 或启停脚本不完整"; return 1; }
            tar -tvzf "$pkg" | awk 'substr($1,1,1) !~ /^[-d]$/ {bad=1} END {exit bad}' || { log_error "$name 存在非普通文件或链接"; return 1; }
            size=$(gzip -dc "$pkg" | wc -c | awk '{print int($1/1024)+1}') || return 1
        fi
        required=$((required + size * 2))
    done
    available=$(df -Pk "$DEPLOY_BASE_DIR" | awk 'END {print $4}') || return 1
    [[ "$available" =~ ^[0-9]+$ && "$available" -ge "$required" ]] || { log_error "部署空间不足，预计至少需要 ${required} KiB"; return 1; }
    # 先锁定整批目标，再进入停机阶段，避免处理中途才遇到已占用服务。
    # 每批仅串行化清单写入所属的发布操作；普通启停仍只受各自服务锁限制。
    acquire_service_lock "$DEPLOY_BASE_DIR/.manifest" || return 1
    for name in "$@"; do acquire_service_lock "$DEPLOY_BASE_DIR/$name" || return 1; done
    log_info "整批预检通过: $# 个服务，预估空间 ${required} KiB"
}

# 预览和执行都只读成功清单；执行阶段在服务锁内重算，不信任预览结果。
plan_release() {
    local s="$1" p="$2" new_m="$3" pn ph dir
    pn=$(basename "$p")
    ph=$(calculate_file_hash "$p") || return 1
    [ -n "$ph" ] || return 1
    dir="$DEPLOY_BASE_DIR/$s"
    local prior_content current_tree="" old_support old_h old_context previous=""
    if [ -f "$new_m" ]; then
        previous=$(awk -v name="$pn" -v service="$s" '$2 == name && $3 == service {print $1,$4,$5,$6,$7; exit}' "$new_m") || return 1
    fi
    read -r old_h old_context prior_content installed old_support <<< "$previous"
    content="$prior_content"
    support_hash=$(deployment_context_hash "$s" support) || return 1
    if [ "$ph" != "$old_h" ] || [ -z "$content" ]; then
        content=""
        if [ -z "$JAR_FILE" ]; then content=$(release_digest "$p" 2>/dev/null) || content=""; fi
        content=${content:-$ph}
    fi
    context=$(deployment_context_hash "$s") || return 1
    unchanged=false

    if [ -n "$installed" ] && [ -d "$dir" ] && [ "$content" = "$prior_content" ]; then
        current_tree=$(release_digest "$p" "$dir" 2>/dev/null) || current_tree=""
    fi
    if [ "$FORCE_DEPLOYMENT" != true ] && [ "$content" = "$prior_content" ] && [ -n "$current_tree" ] && [ "$current_tree" = "$installed" ] && [ -x "$dir/${RUNTIME_BIN}/start.sh" ]; then
        if [ "$context" = "$old_context" ]; then
            unchanged=true
        elif [ "$IS_DEV_MODE" = true ] && ! should_backup_service && [ -n "$support_hash" ] && [ "$support_hash" = "$old_support" ]; then
            unchanged=restart
        fi
    fi
    if [ "$unchanged" = true ]; then decision='复用，启动或健康检查后跳过'
    elif [ "$unchanged" = restart ]; then decision='仅启动参数变化，复用制品并重启'
    elif [ "$FORCE_DEPLOYMENT" = true ]; then decision='强制更新'
    elif [ "$content" != "$prior_content" ]; then decision='首次部署或交付文件变化'
    elif [ "$installed" != "$current_tree" ] || [ -z "$current_tree" ]; then decision='安装文件不同或无法校验，重新安装'
    elif [ "$old_support" != "$support_hash" ]; then decision='配套文件变化，重新安装'
    else decision='配置变化，按备份策略重新部署'; fi
}

execute_deployment_plan() {
    local list=$1; local start=$(get_now_ms); local succ=0; local fail=0; local skip=0
    local deferred_services=()
    local updated_services=() restored_services=()
    local failed_services=()
    local skipped_services=()
    local input=() s p pn ph context unchanged ok content installed dir
    IFS=',' read -r -a input <<< "$list"
    trap 'release_service_locks' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    preflight_deployment "${input[@]}" || { log_error "整批预检失败，未停服，未执行: $list"; return 1; }
    install_deploy_root_helpers
    local new_m
    new_m=$(mktemp "${DEPLOY_BASE_DIR}/.deploy-manifest.XXXXXX") || return 1
    if [ -f "$REMOTE_MANIFEST_PATH" ]; then cp "$REMOTE_MANIFEST_PATH" "$new_m" || { rm -f "$new_m"; return 1; }; fi
    log_info "按依赖顺序处理服务: $list"
    for s in "${input[@]}"; do
        if [[ ! "$s" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ || "$s" = '.' || "$s" = '..' ]]; then
            log_error '服务名包含不支持的字符'
            ((fail+=1)); failed_services+=("$s")
            [ "$FAIL_FAST" != true ] || break
            continue
        fi
        p=$(find_package_path "$s" "$GZ_FILE_DIR")
        if [ -z "$p" ]; then
            log_error "未找到服务包: $s"
            ((fail+=1)); failed_services+=("$s")
            [ "$FAIL_FAST" != true ] || break
            continue
        fi
        local verify_begin=$SECONDS decision content installed support_hash
        dir="$DEPLOY_BASE_DIR/$s"
        pn=$(basename "$p")
        ph=$(calculate_file_hash "$p") || return 1
        ok=false
        plan_release "$s" "$p" "$new_m" || return 1
        log_info "$s: $decision（校验 $((SECONDS-verify_begin))s）"
        if [ "$unchanged" = restart ]; then
            if restart_with_config "$s"; then ok=true; fi
        fi
        if [ "$unchanged" = true ]; then
            # 运行状态仍以现场为准。
            if service_is_running "$s"; then
                if check_service_health "$s"; then ok=true; fi
            else
                log_info "$s 的包未变化，但进程未运行，尝试启动"
                if run_start_script_with_timeout "$s" "$DEPLOY_BASE_DIR/$s" "$STARTUP_TIMEOUT" && check_service_health "$s"; then ok=true; fi
            fi
        elif [ "$unchanged" = false ]; then
            # 预览与执行使用相同的发布原因。
            # 未成功的原地更新不能继续使用旧记录。
            if deploy_service "$s"; then ok=true; fi
        fi
        if [ "$ok" = true ]; then
            if [ "$unchanged" = true ]; then
                ((skip+=1)); skipped_services+=("$s")
            else
                ((succ+=1)); updated_services+=("$s")
                context=$(deployment_context_hash "$s") || return 1
                awk -v name="$pn" -v service="$s" '!($2 == name && ($3 == service || $3 == ""))' "$new_m" > "$new_m.next" || return 1
                support_hash=$(deployment_context_hash "$s" support) || return 1
                if [ "$unchanged" != restart ]; then installed=$(release_digest "$p" "$dir" 2>/dev/null) || installed=""; fi
                printf '%s %s %s %s %s %s %s\n' "$ph" "$pn" "$s" "$context" "$content" "$installed" "$support_hash" >> "$new_m.next" || return 1
                mv "$new_m.next" "$new_m" || return 1
            fi
        else
            if [ "$unchanged" != true ]; then
                awk -v service="$s" '$3 != service' "$new_m" > "$new_m.next" && mv "$new_m.next" "$new_m" || return 1
            fi
            if [ -f "$DEPLOY_BASE_DIR/.deploy-locks/$s/restored" ]; then restored_services+=("$s"); fi
            ((fail+=1)); failed_services+=("$s")
            [ "$FAIL_FAST" != true ] || break
        fi
    done
    mv "$new_m" "$REMOTE_MANIFEST_PATH" || return 1
    if [ "$((succ + fail + skip))" -lt "${#input[@]}" ]; then
        deferred_services=("${input[@]:$((succ + fail + skip))}")
        log_warn "未执行: ${deferred_services[*]}"
    fi
    [ "${#updated_services[@]}" -eq 0 ] || log_info "已更新: ${updated_services[*]}"
    [ "${#restored_services[@]}" -eq 0 ] || log_warn "已回滚（仍计失败）: ${restored_services[*]}"
    log_info "任务结束: 成功 $succ, 失败 $fail, 跳过 $skip (总耗时 $(format_duration_ms $(($(get_now_ms) - start))))"
    [ ${#failed_services[@]} -gt 0 ] && log_warn "失败服务: ${failed_services[*]}"
    [ ${#skipped_services[@]} -gt 0 ] && log_info "跳过服务: ${skipped_services[*]}"
    [ ${#failed_services[@]} -eq 0 ] || return 1
    return 0
}

# 编排逻辑
has_project_builder() {
    [ -f "$BUILD_FILE" ] && { [ -f "$CURRENT_DIR/pom.xml" ] || [ -f "$CURRENT_DIR/build.gradle" ] || [ -f "$CURRENT_DIR/build.gradle.kts" ]; }
}

discover_service_rows() {
    if [ "$ARTIFACT_INPUT" = true ] && { [ -n "$SERVICE_NAMES" ] || [ -f "$DEPENDENCY_FILE" ]; }; then
        return 0
    fi
    if has_project_builder; then
        local args=(--list-modules -P "$MAVEN_PROFILE")
        if [ "$ARTIFACT_INPUT" = true ]; then args+=(--format=tsv); else args+=(--format=deploy-tsv); fi
        [ -z "$DEPLOY_BUILDER" ] || args+=("--builder=$DEPLOY_BUILDER")
        (cd "$CURRENT_DIR" && bash "$BUILD_FILE" "${args[@]}")
    fi
}

select_deployment_services() {
    if [ -n "$JAR_FILE" ]; then ORDERED_SERVICE_LIST="$SERVICE_NAMES"; return 0; fi
    local rows="$1" order module service helm target
    local available=() selected=() requested=()
    while IFS=$'\t' read -r order module service helm; do
        [ -z "$service" ] || available+=("$service")
    done <<< "$rows"
    if [ ${#available[@]} -eq 0 ] && [ -f "$DEPENDENCY_FILE" ] && { [ -z "$SERVICE_NAMES" ] || [ "$ARTIFACT_INPUT" != true ]; }; then
        source "$DEPENDENCY_FILE"
        available=(${SERVICE_DEPENDENCY_ORDER[@]+"${SERVICE_DEPENDENCY_ORDER[@]}"})
    fi
    if [ -n "$SERVICE_NAMES" ]; then
        IFS=',' read -r -a requested <<< "$SERVICE_NAMES"
        if [ ${#available[@]} -eq 0 ]; then available=("${requested[@]}"); fi
        for service in "${available[@]}"; do
            for target in "${requested[@]}"; do
                if [[ "$service" == "$target" || "$service" == *"$target"* ]]; then selected+=("$service"); break; fi
            done
        done
        for target in "${requested[@]}"; do
            local matched=false
            for service in ${selected[@]+"${selected[@]}"}; do [[ "$service" != *"$target"* ]] || matched=true; done
            [ "$matched" = true ] || die "未找到请求的服务: $target"
        done
    else
        selected=(${available[@]+"${available[@]}"})
    fi
    [ ${#selected[@]} -gt 0 ] || die '未识别到服务；请用 --services 指定服务名'
    ORDERED_SERVICE_LIST=$(join_array_comma "${selected[@]}")
}

run_project_build() {
    has_project_builder || die '构建需要 package.sh 和 Maven/Gradle 项目；可用 --project-dir 指定项目，或 --src-dir 发布已有制品'
    local build_args=(-P "$MAVEN_PROFILE")
    [ -z "$DEPLOY_BUILDER" ] || build_args+=("--builder=$DEPLOY_BUILDER")
    [ "$FORCE_BUILD" != true ] || build_args+=(--force-build)
    # -n/-s 仅筛选发布服务。package.sh 的 -m 是显式构建，会绕过成功快照检测。
    [ "$LOG_LEVEL" != DEBUG ] || build_args+=(--verbose)
    [ "$DRY_RUN" != true ] || build_args+=(--dry-run)
    (cd "$CURRENT_DIR" && bash "$BUILD_FILE" "${build_args[@]}") || return $?
}

prepare_packages() {
    if [ -n "$JAR_FILE" ]; then export ORDERED_SERVICE_LIST="$SERVICE_NAMES"; return 0; fi
    local rows order module service helm package target
    if [ "$ARTIFACT_INPUT" != true ]; then
        run_project_build || return $?
    fi
    rows=$(discover_service_rows) || return 1
    select_deployment_services "$rows" || return 1
    local selected=()
    IFS=',' read -r -a selected <<< "$ORDERED_SERVICE_LIST"
    if [ "$ARTIFACT_INPUT" != true ]; then
        local artifact_dir
        while IFS=$'\t' read -r order module service artifact_dir; do
            for target in "${selected[@]}"; do
                [ "$service" = "$target" ] || continue
                [[ "$artifact_dir" == "$CURRENT_DIR/"* ]] || die "无效的制品目录: $service"
                package=$(find_package_path "$service" "$artifact_dir") || return 1
                [ -n "$package" ] || die "未找到构建产物: $service"
                rsync -a "$package" "$GZ_FILE_DIR/" || return 1
            done
        done <<< "$rows"
    fi
    export ORDERED_SERVICE_LIST
}

verify_package_checksums() {
    local manifest="${1:-$GZ_FILE_DIR/SHA256SUMS}"
    [ -f "$manifest" ] || return 0
    awk '{name=$2; sub(/^\*/, "", name); sub(/^\.\//, "", name); if(NF!=2 || length($1)!=64 || $1 ~ /[^a-fA-F0-9]/ || name ~ /[\/\\]/ || name=="..") exit 1}' "$manifest" || { log_error '制品校验清单格式无效'; return 1; }
    (
        cd "$GZ_FILE_DIR" || exit 1
        if command -v sha256sum >/dev/null; then sha256sum -c "$manifest" >/dev/null
        elif command -v shasum >/dev/null; then shasum -a 256 -c "$manifest" >/dev/null
        else log_error '校验制品需要 sha256sum 或 shasum'; return 1; fi
    )
}

distribute_to_remote() {
    local remote="$1"; local host="${remote#*@}"; local user="${remote%@*}"
    local project_slug="${PROJECT_NAME//[^A-Za-z0-9_.-]/_}"
    [[ -n "$project_slug" && "$project_slug" != . && "$project_slug" != .. ]] || return 1
    local r_tmp="tmp/$project_slug/deploy-$(date +%Y%m%d%H%M%S)-$$-$RANDOM"
    log_info ">>> 正在部署远程主机: $host"

    # 检查SSH连接是否可用
    if ! run_ssh "$remote" "mkdir -p \"\$HOME/$r_tmp\""; then
        log_error "无法连接到远程主机: $remote (如果使用密码，请确保安装了sshpass)"
        return 1
    fi

    local files=("$0")
    local checksums checksum_name package_hash
    checksums=$(mktemp /tmp/ops-deploy-checksums.XXXXXX) || return 1
    checksum_name=$(basename "$checksums")
    if [ -f "$DEPENDENCY_FILE" ]; then
        files+=("$DEPENDENCY_FILE")
    fi
    for item in "${SCRIPTS_AND_CONFIGS[@]}"; do
        local support_file
        support_file=$(find_support_file "$item")
        if [ -n "$support_file" ]; then files+=("$support_file"); fi
    done
    local svcs; IFS=',' read -r -a svcs <<< "$ORDERED_SERVICE_LIST"
    local total_b=0
    local reused=0 cache_updates="" leaf cache source
    for v in "${svcs[@]}"; do
        local p=$(find_package_path "$v" "$GZ_FILE_DIR")
        if [ -z "$p" ]; then rm -f "$checksums"; log_error "缺少待传输制品: $v"; return 1; fi
        if [ -n "$p" ]; then
            package_hash=$(calculate_file_hash "$p")
            [[ ${#package_hash} -eq 64 ]] || { rm -f "$checksums"; log_error '无法生成制品 SHA256'; return 1; }
            printf '%s  %s\n' "$package_hash" "$(basename "$p")" >> "$checksums"
            # 复用上次成功发布的暂存包；传输后仍须通过校验清单。
            leaf=$(basename "$p")
            if [[ "$v" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ && "$leaf" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*$ && "$package_hash" =~ ^[0-9a-f]{64}$ ]]; then
                cache="tmp/$project_slug/.verified-$v"
                source="$r_tmp/$leaf"
                cache_updates+="if ln \"\$HOME/$source\" \"\$HOME/$source.link\" && mv -f \"\$HOME/$source.link\" \"\$HOME/$cache\"; then :; else exit 1; fi; "
                if run_ssh "$remote" "cd \"\$HOME\" && test -f '$cache' && test ! -L '$cache' && (if command -v sha256sum >/dev/null; then sha256sum '$cache'; else shasum -a 256 '$cache'; fi) | grep -q '^$package_hash ' && ln '$cache' '$source'" >/dev/null 2>&1; then
                    reused=$((reused+1))
                    continue
                fi
            fi
            files+=("$p")
            local sz=$(stat -f%z "$p" 2>/dev/null || stat -c%s "$p" 2>/dev/null || echo 0)
            total_b=$(($total_b + $sz))
        fi
    done
    files+=("$checksums")
    log_info "制品计划: 远端复用 $reused，待传输 $((${#svcs[@]} - reused))，制品净大小 $(format_file_size "$total_b")"
    log_info "远程同步命令: rsync -rt --itemize-changes --progress -e '${RSYNC_SSH}' ${#files[@]}文件 -> ${remote}:${r_tmp}/"
    local s_start=$(get_now_ms); local r_args=(-rt --itemize-changes --progress -e "$RSYNC_SSH"); local r_log=$(mktemp)
    if ! rsync "${r_args[@]}" "${files[@]}" "${remote}:${r_tmp}/" 2>&1 | tee "$r_log"; then
        log_error "文件同步失败到远程主机: $remote"
        rm -f "$r_log"
        rm -f "$checksums"
        return 1
    fi
    rm -f "$checksums"
    local s_dur=$(($(get_now_ms) - s_start))
    local s_dur_sec=$((s_dur / 1000)); [ $s_dur_sec -eq 0 ] && s_dur_sec=1
    local speed=0; [ $s_dur_sec -gt 0 ] && speed=$(($total_b / $s_dur_sec))
    log_info "同步完成: 耗时 $(format_duration_ms $s_dur), 平均速度 $(format_transfer_speed $speed)"
    local sync_files=($(grep '^<f' "$r_log" 2>/dev/null | awk '{print $2}' || true))
    if [ ${#sync_files[@]} -gt 0 ]; then
        [ ${#sync_files[@]} -gt 5 ] && log_info "实际同步文件: ${sync_files[*]:0:5} ...等 ${#sync_files[@]} 个" || log_info "实际同步文件: ${sync_files[*]}"
    fi
    rm -f "$r_log"
    local root_expr='"$HOME/webapps"' backup_expr="''" quoted
    if [ "$DEPLOY_DIR_EXPLICIT" = true ]; then
        root_expr=$(remote_directory_expression "$REMOTE_DEPLOY_BASE_DIR") || return 1
    fi
    if [ -n "$REMOTE_CUSTOM_BACKUP_DIR" ]; then
        backup_expr=$(remote_directory_expression "$REMOTE_CUSTOM_BACKUP_DIR") || return 1
    fi
    local git_branch=""
    if [ "$MAVEN_PROFILE" = dev ]; then
        git_branch=$(git -C "$CURRENT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
        [[ "$git_branch" != HEAD && "$git_branch" =~ ^[A-Za-z0-9_./-]+$ ]] || git_branch=""
    fi
    # 路径的真实解析和目录写入由远端入口校验后执行。
    local cmd="export GZ_FILE_DIR=\"\$HOME/$r_tmp\" DEPLOY_BASE_DIR=$root_expr CUSTOM_BACKUP_DIR=$backup_expr "
    local assignments=(
        "MAVEN_PROFILE=$MAVEN_PROFILE" "ORDERED_SERVICE_LIST=$ORDERED_SERVICE_LIST" "SERVICE_NAMES=$ORDERED_SERVICE_LIST"
        "FORCE_DEPLOYMENT=$FORCE_DEPLOYMENT" "CUSTOM_JVM_OPTS=$CUSTOM_JVM_OPTS" "LOG_LEVEL=$LOG_LEVEL" "STARTUP_TIMEOUT=$STARTUP_TIMEOUT"
        "SKYWALKING_ENABLED=$SKYWALKING_ENABLED" "SKYWALKING_BACKEND_SERVICES=$SKYWALKING_BACKEND_SERVICES"
        "SW_AGENT_COLLECTOR_BACKEND_SERVICES=$SW_AGENT_COLLECTOR_BACKEND_SERVICES" "SKYWALKING_GRPC_LOG_LEVEL=$SKYWALKING_GRPC_LOG_LEVEL"
        "SKYWALKING_AGENT_VERSION=$SKYWALKING_AGENT_VERSION" "SKYWALKING_AGENT_JAR=$SKYWALKING_AGENT_JAR"
        "KEEP_BACKUPS=$KEEP_BACKUPS" "PERFORM_ROLLBACK=$PERFORM_ROLLBACK" "FAIL_FAST=$FAIL_FAST"
        "DEV_MODE_BACKUP=${DEV_MODE_BACKUP:-false}"
        "NO_STARTUP_LOG=$NO_STARTUP_LOG" "DRY_RUN_CLEANUP=$DRY_RUN_CLEANUP" "HEALTH_URL=$HEALTH_URL" "HEALTH_TIMEOUT=$HEALTH_TIMEOUT" "HEALTH_PORT=${HEALTH_PORT:-}"
        "NACOS_DISCOVERY_GROUP=$NACOS_DISCOVERY_GROUP" "NACOS_DISCOVERY_IP=$NACOS_DISCOVERY_IP" "DEPLOY_COLOR=$DEPLOY_COLOR"
        "DEPLOY_CHECKSUM_FILE=$checksum_name"
        "DEPLOY_BRANCH_NAMESPACE=$git_branch"
    )
    local assignment
    for assignment in "${assignments[@]}"; do
        printf -v quoted '%q' "$assignment"
        cmd+="$quoted "
    done
    if [ -n "$JAR_FILE" ]; then
        printf -v quoted '%q' "$r_tmp/$(basename "$JAR_FILE")"
        cmd+="JAR_FILE=\"\$HOME\"/$quoted "
    fi
    cmd+="&& chmod +x \"\$HOME/$r_tmp/deploy.sh\" && \"\$HOME/$r_tmp/deploy.sh\" --remote-execution"

    # 执行远程部署命令，增加调试信息
    log_debug "执行远程发布: ${remote}（参数已安全引用）"
    if ! run_ssh "$remote" "$cmd"; then
        log_error "远程执行部署脚本失败: $remote"
        return 1
    fi
    if [ -n "$cache_updates" ]; then
        run_ssh "$remote" "${cache_updates}:" || log_warn '远端复用索引更新失败，下次将重新校验或传输'
    fi
}

verify_remote_health() {
    local remote="$1"
    [ -n "$REMOTE_HEALTH_PORT" ] || return 0

    case "$REMOTE_HEALTH_PORT" in
        ''|*[!0-9]*) log_error "无效的远端健康检查端口: $REMOTE_HEALTH_PORT"; return 1 ;;
    esac
    case "$REMOTE_HEALTH_TIMEOUT" in
        ''|*[!0-9]*) log_error "无效的远端健康检查超时: $REMOTE_HEALTH_TIMEOUT"; return 1 ;;
    esac
    if (( REMOTE_HEALTH_PORT < 1 || REMOTE_HEALTH_PORT > 65535 || REMOTE_HEALTH_TIMEOUT < 1 )); then
        log_error "远端健康检查端口或超时超出有效范围"
        return 1
    fi
    if [ -n "$REMOTE_HEALTH_PATH" ] && [[ ! "$REMOTE_HEALTH_PATH" =~ ^/[A-Za-z0-9._~/-]*$ ]]; then
        log_error "远端健康检查路径包含不支持的字符: $REMOTE_HEALTH_PATH"
        return 1
    fi

    log_info "等待 $remote 节点健康（端口: $REMOTE_HEALTH_PORT${REMOTE_HEALTH_PATH:+, 路径: $REMOTE_HEALTH_PATH}）"
    local check_cmd=""
    if [ -n "$REMOTE_HEALTH_PATH" ]; then
        check_cmd="curl -fsS --max-time 5 http://127.0.0.1:${REMOTE_HEALTH_PORT}${REMOTE_HEALTH_PATH} >/dev/null"
    else
        check_cmd="timeout 3 bash -c '</dev/tcp/127.0.0.1/${REMOTE_HEALTH_PORT}'"
    fi

    if ! run_ssh "$remote" "deadline=\$((SECONDS + $REMOTE_HEALTH_TIMEOUT)); until $check_cmd; do if (( SECONDS >= deadline )); then exit 1; fi; sleep 2; done"; then
        log_error "$remote 节点健康检查超时，停止后续主机发布"
        return 1
    fi
    log_info "$remote 节点健康检查通过"
}


parse_args() {
    local single_app=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--app-name|-s|--services|-r|--remotes|--src-dir|--project-dir|--jar|-d|--deploy-dir|-P|--profile|-j|--jvm|--backup-dir|--keep-backups|--wait|--log-level|--skywalking-backend|--skywalking-log-level|--skywalking-agent-version|--skywalking-agent-jar|--remote-health-port|--remote-health-path|--remote-health-timeout|--health-port|--health-url|--health-timeout|--nacos-group|--nacos-ip|--deploy-color)
                [[ $# -ge 2 && -n "$2" ]] || die "参数 $1 缺少值"
                ;;
        esac
        case "$1" in
            -n|--app-name) [[ "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && -z "$SERVICE_NAMES" ]] || die '需要单个应用名，静默请用 -q，不可重复指定应用'; SERVICE_NAMES="$2"; single_app=true; shift 2 ;;
            -s|--services) [ "$single_app" = false ] || die "不能同时指定 --services 与 --app-name"; SERVICE_NAMES="$2"; shift 2 ;;
            -r|--remotes) REMOTES_STR="$2"; shift 2 ;;
            -b|--builder)
                case "${2:-}" in gradle|mvnd|mvn) DEPLOY_BUILDER="$2" ;; *) die '构建工具必须为 gradle、mvnd 或 mvn' ;; esac
                shift 2 ;;
            --src-dir) [ "$ARTIFACT_INPUT" = false ] && [ -d "$2" ] || die '请指定一个已有的制品目录，不可与 --jar 混用'; GZ_FILE_DIR="$2"; ARTIFACT_INPUT=true; shift 2 ;;
            --project-dir) CURRENT_DIR="$2"; shift 2 ;;
            --jar) [ "$ARTIFACT_INPUT" = false ] || die '--jar 与 --src-dir 不可重复或混用'; JAR_FILE="$2"; ARTIFACT_INPUT=true; shift 2 ;;
            -d|--deploy-dir) DEPLOY_BASE_DIR="$2"; DEPLOY_DIR_EXPLICIT=true; shift 2 ;;
            -P|--profile) MAVEN_PROFILE="$2"; shift 2 ;;
            -j|--jvm) CUSTOM_JVM_OPTS="$2"; shift 2 ;;
            --fail-fast) FAIL_FAST=true; shift ;;
            --rollback) PERFORM_ROLLBACK=true; shift ;;
            --rollback-only) ROLLBACK_ONLY=true; shift ;;
            --backup-dir) CUSTOM_BACKUP_DIR="$2"; shift 2 ;;
            --keep-backups) KEEP_BACKUPS="$2"; shift 2 ;;
            --dry-run-cleanup) DRY_RUN_CLEANUP=true; shift ;;
            -v|--verbose) LOG_LEVEL=DEBUG; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --wait) STARTUP_TIMEOUT="$2"; shift 2 ;;
            -q|--no-startup-log) NO_STARTUP_LOG=true; shift ;;
            -f|--force) FORCE_DEPLOYMENT=true; shift ;;
            --force-build) FORCE_BUILD=true; shift ;;
            --log-level) LOG_LEVEL=$(echo "$2" | tr '[:lower:]' '[:upper:]'); shift 2 ;;
            --skywalking) SKYWALKING_ENABLED=true; shift ;;
            --skywalking-backend) SKYWALKING_BACKEND_SERVICES="$2"; SW_AGENT_COLLECTOR_BACKEND_SERVICES="$2"; shift 2 ;;
            --skywalking-log-level) SKYWALKING_GRPC_LOG_LEVEL=$(echo "$2" | tr '[:lower:]' '[:upper:]'); shift 2 ;;
            --skywalking-agent-version) SKYWALKING_AGENT_VERSION="$2"; shift 2 ;;
            --skywalking-agent-jar) SKYWALKING_AGENT_JAR="$2"; shift 2 ;;
            --remote-health-port) REMOTE_HEALTH_PORT="$2"; shift 2 ;;
            --remote-health-path) REMOTE_HEALTH_PATH="$2"; shift 2 ;;
            --remote-health-timeout) REMOTE_HEALTH_TIMEOUT="$2"; shift 2 ;;
            --health-port) HEALTH_PORT="$2"; shift 2 ;;
            --health-url) HEALTH_URL="$2"; shift 2 ;;
            --health-timeout) HEALTH_TIMEOUT="$2"; shift 2 ;;
            --nacos-group) NACOS_DISCOVERY_GROUP="$2"; shift 2 ;;
            --nacos-ip) NACOS_DISCOVERY_IP="$2"; shift 2 ;;
            --deploy-color) DEPLOY_COLOR="$2"; shift 2 ;;
            --remote-execution) IS_REMOTE_EXECUTION=true; shift ;;
            -h|--help) show_help; exit 0 ;;
            *) echo "未知参数: $1"; exit 1 ;;
        esac
    done
}

apply_deploy_failure_policy() {
    local profile
    profile=$(echo "${MAVEN_PROFILE:-dev}" | tr '[:upper:]' '[:lower:]')

    if [ -z "$FAIL_FAST" ]; then
        case "$profile" in
            dev|local|development)
                FAIL_FAST=false
                ;;
            *)
                FAIL_FAST=true
                ;;
        esac
    fi

    case "$profile" in
        dev|local|development)
            IS_DEV_MODE=true
            if [ "$PERFORM_ROLLBACK" = true ]; then die '开发模式不支持自动回滚；如需恢复请显式执行 --rollback-only'; fi
            ;;
        *)
            IS_DEV_MODE=false
            ;;
    esac
}

main() {
    parse_args "$@"
    if [ "$ARTIFACT_INPUT" = true ] && { [ "$FORCE_BUILD" = true ] || [ -n "$DEPLOY_BUILDER" ]; }; then
        die '已有制品不接受 --builder 或 --force-build'
    fi
    CURRENT_DIR=$(cd "$CURRENT_DIR" && pwd -P) || die '项目目录不存在'
    PROJECT_NAME="${PROJECT_NAME:-$(basename "$CURRENT_DIR")}"
    GZ_FILE_DIR="${GZ_FILE_DIR:-$HOME/tmp/${PROJECT_NAME//[^A-Za-z0-9_.-]/_}/deploy-$(date +%Y%m%d%H%M%S)-$$}"
    BUILD_FILE="$CURRENT_DIR/package.sh"
    DEPENDENCY_FILE="$CURRENT_DIR/.service-order.conf"
    if [ "$IS_REMOTE_EXECUTION" != true ] && [ -n "$REMOTES_STR" ]; then
        normalize_remotes "$REMOTES_STR"
    fi
    if [ -n "$REMOTES_STR" ]; then
        REMOTE_DEPLOY_BASE_DIR=$(validate_remote_directory_input "$DEPLOY_BASE_DIR") || return 1
        if [ -n "$CUSTOM_BACKUP_DIR" ]; then REMOTE_CUSTOM_BACKUP_DIR=$(validate_remote_directory_input "$CUSTOM_BACKUP_DIR") || return 1; fi
    fi
    if [ "$IS_REMOTE_EXECUTION" = true ] || [ "$LOCAL_DEPLOY_REQUESTED" = true ] || [ -z "$REMOTES_STR" ]; then
        DEPLOY_BASE_DIR=$(validate_deploy_directory "$DEPLOY_BASE_DIR") || return 1
        if [ -n "$CUSTOM_BACKUP_DIR" ]; then CUSTOM_BACKUP_DIR=$(validate_deploy_directory "$CUSTOM_BACKUP_DIR") || return 1; fi
    fi
    GZ_FILE_DIR=$(validate_deploy_directory "$GZ_FILE_DIR") || return 1
    REMOTE_MANIFEST_PATH="${DEPLOY_BASE_DIR}/.deploy.manifest"
    [[ "$HEALTH_TIMEOUT" =~ ^[1-9][0-9]*$ && ${#HEALTH_TIMEOUT} -le 6 ]] || die '--health-timeout 必须为正整数（最多六位）'
    if [ -n "${HEALTH_PORT:-}" ] && [[ "$SERVICE_NAMES" == *,* ]]; then die "整批端口请通过各应用的 READY_PORT 分别配置"; fi
    if [ -n "$HEALTH_URL" ] && [[ "$HEALTH_URL" != *'{service}'* && "$SERVICE_NAMES" == *,* ]]; then
        die '多应用共用固定健康地址会误判，请使用 {service} 占位符或各服务 .env'
    fi
    if [ -n "${HEALTH_PORT:-}" ]; then
        [[ -z "$HEALTH_URL" && "$HEALTH_PORT" =~ ^[1-9][0-9]{0,4}$ && "$HEALTH_PORT" -le 65535 ]] || die "健康端口无效或与 --health-url 冲突"
        check_command nc
    fi
    if [ -n "$HEALTH_URL" ]; then
        [[ "$HEALTH_URL" =~ ^https?://[^[:space:]]+$ ]] || die '--health-url 必须为 HTTP/HTTPS URL'
        check_command curl
    fi
    if [ -n "$JAR_FILE" ]; then
        [[ "$SERVICE_NAMES" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && "$SERVICE_NAMES" != '.' && "$SERVICE_NAMES" != '..' ]] || die '--jar 需要 --services 指定一个合法服务名'
        [ -f "$JAR_FILE" ] || die 'JAR 文件不存在'
        [[ "$(basename "$JAR_FILE")" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*\.jar$ ]] || die 'JAR 文件名仅支持字母、数字、下划线、点和连字符'
        JAR_FILE="$(cd "$(dirname "$JAR_FILE")" && pwd -P)/$(basename "$JAR_FILE")"
        [ -n "$(find_support_file start.sh)" ] || die 'JAR 发布需要配套 start.sh'
    fi
    apply_deploy_failure_policy
    if [ "$DRY_RUN" = true ]; then
        local preview_rows
        preview_rows=$(discover_service_rows) || return 1
        select_deployment_services "$preview_rows" || return 1
        if [ "$IS_DEV_MODE" = true ] && ! should_backup_service; then printf '开发策略: 不备份，不自动回滚\n'; fi
        if [ "$ROLLBACK_ONLY" = true ] || [ "$ARTIFACT_INPUT" = true ] || [ "$IS_REMOTE_EXECUTION" = true ]; then
            printf '构建: 使用已有制品或备份\n'
            if [ "$ARTIFACT_INPUT" = true ] && [ "$ROLLBACK_ONLY" != true ] && [ -z "$REMOTES_STR" ]; then
                local app archive decision unchanged content installed support_hash
                local candidates=()
                IFS=',' read -r -a candidates <<< "$ORDERED_SERVICE_LIST"
                for app in "${candidates[@]}"; do
                    [[ "$app" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || return 1
                    archive=$(find_package_path "$app" "$GZ_FILE_DIR") || return 1
                    [ -f "$archive" ] || { log_error "未找到服务包: $app"; return 1; }
                    plan_release "$app" "$archive" "$REMOTE_MANIFEST_PATH" || return 1
                    printf '预览 %s: %s\n' "$app" "$decision"
                done
            fi
        else
            printf '构建: %s（%s）\n' "$BUILD_FILE" "${DEPLOY_BUILDER:-自动选择}"
            run_project_build || return $?
            printf '部署计划: 构建后按制品、配置、安装文件及健康状态决定各服务是否更新。\n'
        fi
        printf '项目: %s\nProfile: %s\n制品目录: %s\n部署目录: %s\n服务: %s\n目标: %s\n手动回滚: %s\n' "$CURRENT_DIR" "$MAVEN_PROFILE" "$GZ_FILE_DIR" "$DEPLOY_BASE_DIR" "${ORDERED_SERVICE_LIST:-自动发现}" "${REMOTES_STR:-本机}" "$ROLLBACK_ONLY"
        return 0
    fi
    if [ "$IS_REMOTE_EXECUTION" = true ] || [ "$LOCAL_DEPLOY_REQUESTED" = true ] || [ -z "$REMOTES_STR" ]; then
        check_command ps
        if ! ps -axo command= >/dev/null 2>&1 || ! ps -p "$$" -o command= -o stat= >/dev/null 2>&1; then
            die 'ps 不支持所需的进程查询参数；Linux 极简镜像请先安装 procps（Alpine: procps-ng）'
        fi
    fi
    if [ "$ROLLBACK_ONLY" = true ]; then
        check_command rsync awk
        [[ "$SERVICE_NAMES" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && "$SERVICE_NAMES" != '.' && "$SERVICE_NAMES" != '..' ]] || die '--rollback-only 需要 --services 指定一个合法服务名'
        [ -z "$REMOTES_STR" ] && [ -z "$JAR_FILE" ] || die '--rollback-only 在目标服务器执行，不接受 --remotes 或 --jar'
        trap release_service_locks EXIT
        acquire_service_lock "$DEPLOY_BASE_DIR/.manifest" || return 1
        acquire_service_lock "$DEPLOY_BASE_DIR/$SERVICE_NAMES" || return 1
        if ! rollback_to_backup "$SERVICE_NAMES" "$DEPLOY_BASE_DIR"; then return 1; fi
        # 恢复备份后清除该服务的成功快照，确保下一次发布重新校验。
        if [ -f "$REMOTE_MANIFEST_PATH" ]; then
            local manifest_tmp
            manifest_tmp=$(mktemp "$DEPLOY_BASE_DIR/.deploy-manifest.XXXXXX") || return 1
            if ! awk -v service="$SERVICE_NAMES" '$3 != service && $3 != ""' "$REMOTE_MANIFEST_PATH" > "$manifest_tmp"; then
                rm -f "$manifest_tmp"; return 1
            fi
            mv "$manifest_tmp" "$REMOTE_MANIFEST_PATH"
        fi
        return 0
    fi
    check_command tar ssh rsync grep awk sed "${HASH_CMD%% *}"
    update_remote_branch_namespace || return 1
    mkdir -p "$GZ_FILE_DIR"
    local overall_status=0
    if [ "$IS_REMOTE_EXECUTION" = true ]; then
        if [ -n "${DEPLOY_CHECKSUM_FILE:-}" ]; then
            [[ "$DEPLOY_CHECKSUM_FILE" =~ ^ops-deploy-checksums\.[A-Za-z0-9]+$ ]] || die '远端校验清单名称无效'
            [ -f "$GZ_FILE_DIR/$DEPLOY_CHECKSUM_FILE" ] || die '远端缺少校验清单'
            verify_package_checksums "$GZ_FILE_DIR/$DEPLOY_CHECKSUM_FILE" || return 1
        fi
        # 容错模式继续处理后续服务，任一服务失败仍向调用方返回失败。
        execute_deployment_plan "$ORDERED_SERVICE_LIST"
    else
        local build_begin=$SECONDS
        prepare_packages || return $?
        log_info "候选服务: $ORDERED_SERVICE_LIST（构建与制品准备 $((SECONDS-build_begin))s）"
        verify_package_checksums || return 1
        if [ "$LOCAL_DEPLOY_REQUESTED" = true ] || [ -z "$REMOTES_STR" ]; then
            log_info "本机(localhost)部署开始"
            if ! execute_deployment_plan "$ORDERED_SERVICE_LIST"; then
                overall_status=1
                [ "$FAIL_FAST" = true ] && exit 1
            fi
            log_info "本机(localhost)部署完成"
        fi
        if [ -n "$REMOTES_STR" ]; then
            log_info "远程分发目标: ${REMOTES_STR}"
            IFS=',' read -r -a rs <<< "$REMOTES_STR"
            for r in "${rs[@]}"; do
                if ! distribute_to_remote "$r"; then
                    overall_status=1
                    log_error "远程部署到 $r 失败"
                    if [ "$FAIL_FAST" = true ]; then
                        log_error "由于启用快速失败模式，停止部署"
                        exit 1
                    fi
                elif ! verify_remote_health "$r"; then
                    exit 1
                fi
            done
        fi
        local total_elapsed_ms=$(( $(get_now_ms) - SCRIPT_START_TIME_MS ))
        log_info "所有任务结束，总计耗时 $(format_duration_ms "$total_elapsed_ms")"
        return "$overall_status"
    fi
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
