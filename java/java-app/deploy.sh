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
while [ ! -f "$CURRENT_DIR/package.sh" ] && [ "$CURRENT_DIR" != / ]; do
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
DEFAULT_DEPLOY_BASE_DIR="$HOME/webapps"

# 全局状态变量
GZ_FILE_DIR="${GZ_FILE_DIR:-}"
DEPLOY_TMP_DIR="${DEPLOY_TMP_DIR:-~/tmp}"
REMOTE_TMP_ROOT=""
declare -a MODULE_PACKAGES=()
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
LIST_BACKUPS=false
BACKUP_VERSION=""
FORCE_DEPLOYMENT="${FORCE_DEPLOYMENT:-false}"
FORCE_BUILD="${FORCE_BUILD:-false}"
ARTIFACT_INPUT=false
DEPLOY_BUILDER=""
DRY_RUN=false
CHECK_REMOTE=false
COMPARE_VERSIONS=false
NO_STARTUP_LOG="${NO_STARTUP_LOG:-false}"
DRY_RUN_CLEANUP="${DRY_RUN_CLEANUP:-false}"
IS_DEV_MODE=false
IS_REMOTE_EXECUTION=false
PROBE_SERVICE=""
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
      ./deploy.sh blue-green [--dry-run] prepare|status
      ./deploy.sh blue-green [--dry-run] deploy <blue|green> [部署选项]
      ./deploy.sh blue-green [--dry-run] switch <blue|green>

蓝绿发布：部署不会自动切流。策略默认放在脚本同目录，也可用 DEPLOY_STRATEGY_DIR 指定目录。
  ./deploy.sh blue-green --help  查看节点配置和切流检查。灰度发布尚未开放。

选项:
  -n, --app-name <名称>   仅部署指定的单个应用；不能与 --services 混用
  -s, --services <列表>    按完整服务名匹配，多个名称用逗号分隔；不指定默认所有。
  -r, --remotes <列表>     远程主机列表，格式: "user1@host1,user2@host2"。
  --package-dir <目录>    使用目录中已有的部署包，跳过构建。默认由 package.sh 查找各模块的部署包。
  默认远程部署：首次发送整包；之后只发送新增或变化的文件，未变时跳过本机解压。
  --deploy-tmp-dir <目录>  远端暂存根目录，默认 ~/tmp；每个项目的每个服务只缓存一个校验通过的部署包。
  --project-dir <目录>     指定项目根目录，读取该项目的构建脚本与服务顺序。
  --jar <文件>            发布单个 JAR，必须用 --services 指定一个服务名。
  -d, --deploy-dir <目录>  基础部署目录，远程路径由目标机解析。默认: ~/webapps。
  -P, --profile <环境>     Maven 部署环境/Profile (dev, test, prod)。默认: dev。
  -j, --jvm <参数>         指定JVM参数。
  --fail-fast             首个服务部署失败时立即终止；默认 dev 关闭，test/staging/prod 开启。
                          多主机时先只读预检全部远端，任一未通过不发布；节点健康检查失败始终终止。
  --rollback              更新前校验旧版，启动失败时只恢复本次备份；首次部署无旧版可恢复。
                          旧目录损坏时整批拒绝停服；确认要修复可去掉 --rollback 重发。
  --list-backups          在目标机列出一个服务的备份时间、应用 JAR 和清单状态，不校验文件内容。
  --rollback-only         在目标机恢复一个服务的最新备份，清单或文件异常时拒绝停服。
  --version <时间戳>      仅用于 --rollback-only，精确指定备份，不自动改选其他版本。
                          例如 ./deploy.sh --rollback-only -n apps --version 20261229194046
  --backup-dir <目录>      指定备份目录，远程部署时传递给目标机。
  --keep-backups <数量>    保留的备份数量，包含本次备份（正整数，默认 5）。
  --dry-run-cleanup       正常发布并按策略备份，只预览旧备份清理；仅预览发布请用 --dry-run。
  --check-remote          只读检查远端依赖、目录权限和运维仓库保护；请传入实际部署时的目录参数。
  --compare-versions      只读对账，例如 ./deploy.sh --compare-versions -r sky,dev1 -n web-service
                          核实部署包摘要、安装文件、进程和备份；默认只查进程，可用 --health-url 指定探针。
                          退出码 0 一致且正常，1 检查异常或服务未就绪，2 版本不一致。
                          与 --dry-run 同用时仅列出计划，不连接 SSH。
  --dry-run               预览构建与部署决策，不构建、不传输、不修改目录。
  -v, --verbose           显示变更路径及部署诊断。
  开发环境 dev/local/development 默认不备份、不自动回滚；DEV_MODE_BACKUP=true 可启用备份。
  --wait <秒>              服务启动等待超时时间 (默认: 60秒)。
  -q, --no-startup-log     启动时不打印应用日志。
  -f, --force              强制重新部署并重启；远程会重新发送完整部署包。
  --force-build           强制重新构建所有受影响模块。
  -b, --builder <工具>     将 gradle、mvnd 或 mvn 传给项目 package.sh（默认自动选择）。
  默认由 package.sh 根据文件变化决定是否编译、打包。使用已有部署包时不能指定构建参数。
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
                           普通接口要求 2xx；Actuator 健康路径还要求 status=UP。
                           缺少 jq 时在停服前提示手动安装，不自动提权或安装。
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
    echo "错误: 缺少文件校验工具 (sha256sum/md5sum/shasum/md5)" >&2; exit 1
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

# 新备份只含程序和配置。旧备份可能带运行目录，只在目标完全不存在时补回。
sync_backup_files() {
    local src=$1 dest=$2 runtime excludes=()
    for runtime in logs data; do
        if [ -e "$dest/$runtime" ] || [ -L "$dest/$runtime" ] ||
           [ ! -d "$src/$runtime" ] || [ -L "$src/$runtime" ]; then
            excludes+=("--exclude=/$runtime")
        fi
    done
    rsync -ac --delete "${excludes[@]}" "$src/" "$dest/"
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
    if ! sync_backup_files "$backup_dir" "$deploy_dir"; then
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

# macOS 的 shasum 每次都会启动 Perl；单文件直接读取字节，清单校验仍用原工具。
FILE_HASH_CMD=$HASH_CMD
if [ "$HASH_CMD" = "shasum -a 256" ] && command -v openssl >/dev/null 2>&1; then
    FILE_HASH_CMD="openssl dgst -sha256 -r"
fi
calculate_file_hash() {
    local file_path=$1
    [ -f "$file_path" ] || return 1
    $FILE_HASH_CMD < "$file_path" | awk '{print $1}'
}
find_package_path() {
    local name=$1; local dir=$2
    if [ "$IS_REMOTE_EXECUTION" = true ] && [ -f "$dir/.tree-$name" ]; then
        printf '%s/.tree-%s\n' "$dir" "$name"
        return 0
    fi
    local entry
    for entry in "${MODULE_PACKAGES[@]}"; do
        if [ "${entry%%=*}" = "$name" ]; then printf '%s\n' "${entry#*=}"; return 0; fi
    done
    if [ -n "$JAR_FILE" ]; then
        [ -f "$JAR_FILE" ] && printf '%s\n' "$JAR_FILE"
        return 0
    fi
    local p="" f count=0 version="" properties="$dir/maven-archiver/pom.properties"
    if [ -f "$properties" ]; then version=$(sed -n 's/^version=//p' "$properties" | tr -d '\r' | head -n 1); fi
    for f in "${dir}/${name}-"*.tar.gz "${dir}/${name}.tar.gz" "${dir}/${name}-"*.zip "${dir}/${name}.zip"; do
        [ -f "$f" ] || continue
        local stem=${f##*/}
        stem=${stem%.zip}; stem=${stem%.tar.gz}
        if [ -n "$version" ] && [[ "$stem" != "$name-$version" && "$stem" != "$name-$version-"* ]]; then continue; fi
        p="$f"; count=$((count + 1))
    done
    if [ "$count" -eq 0 ] && [ -z "$version" ] && [ -d "$dir" ]; then
        while IFS= read -r f; do
            p="$f"; count=$((count + 1))
        done < <(find "$dir" -type f \( -name "${name}-*.tar.gz" -o -name "${name}.tar.gz" -o -name "${name}-*.zip" -o -name "${name}.zip" \) -print | sort)
    fi
    if [ "$count" -gt 1 ]; then log_error "服务 $name 找到多个部署包，请用 --package-dir 指向只含目标版本的目录"; return 1; fi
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

is_actuator_health() {
    local path=${1%%[?#]*}
    [[ "$path" == */actuator/health || "$path" == */actuator/health/* ]]
}

prepare_http_probe() {
    local endpoint=$1 install_cmd='请使用系统包管理器安装 jq'
    command -v curl >/dev/null || { log_error 'HTTP 探测需要 curl'; return 1; }
    is_actuator_health "$endpoint" || return 0
    if ! command -v jq >/dev/null; then
        if command -v apt-get >/dev/null; then install_cmd='sudo apt-get install jq'
        elif command -v dnf >/dev/null; then install_cmd='sudo dnf install jq'
        elif command -v yum >/dev/null; then install_cmd='sudo yum install jq'
        elif command -v brew >/dev/null; then install_cmd='brew install jq'
        fi
        if (( EUID == 0 )); then install_cmd=${install_cmd#sudo }; fi
        log_error "Actuator 健康检查缺少 jq，请在目标机手动安装后重试：$install_cmd"
        return 1
    fi
    jq -ne 'true' >/dev/null || { log_error 'jq 不可用，请检查安装'; return 1; }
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
            is_actuator_health "$endpoint" || return 0
            if command -v jq >/dev/null 2>&1; then
                printf '%s' "$body" | jq -es 'length == 1 and (.[0] | type == "object" and .status == "UP")' >/dev/null 2>&1
            else
                echo 'JSON 健康检查需要 jq' >&2; return 2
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
    local dir="${DEPLOY_BASE_DIR}/$1" state
    if [ ! -d "$dir" ]; then
        [ ! -e "$dir" ] && [ ! -L "$dir" ] && [ -x "$DEPLOY_BASE_DIR" ] || return 2
        return 1
    fi
    dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 2
    state=$(ps -ww -axo stat=,args= | awk -v path="$dir/" '
        $1 !~ /Z/ && $2 ~ /(^|\/)java$/ && index($0," -jar " path) { found=1 }
        END { if (NR) print found ? "running" : "stopped" }
    ') || return 2
    case "$state" in running) return 0 ;; stopped) return 1 ;; *) return 2 ;; esac
}

# 只有明确确认进程不存在才允许替换；停服失败不追加强杀。
stop_before_replace() {
    local name=$1 dir="$DEPLOY_BASE_DIR/$1" rc
    if [ -e "$dir/$RUNTIME_BIN/stop.sh" ] || [ -L "$dir/$RUNTIME_BIN/stop.sh" ]; then
        if ! (cd "$dir" && "./$RUNTIME_BIN/stop.sh" --app-name "$name" --base-dir "$dir" >/dev/null 2>&1); then
            log_error "$name 停止脚本执行失败，拒绝替换服务目录"
            return 1
        fi
    fi
    if service_is_running "$name"; then
        log_error "$name 进程仍在运行，拒绝替换服务目录"
        return 1
    else
        rc=$?
        [ "$rc" = 1 ] || { log_error "$name 无法确认进程状态，拒绝替换服务目录"; return 1; }
    fi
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

# 列表和手动回退共用同一套时间戳目录规则；不跟随链接，不扫描应用内容。
backup_versions() {
    local root=$1 path id
    [ ! -L "$root" ] || { log_error "服务备份目录不能是软链接: $root"; return 1; }
    [ -e "$root" ] || return 0
    [ -d "$root" ] && [ -r "$root" ] && [ -x "$root" ] || { log_error "无法读取备份目录: $root"; return 1; }
    for path in "$root"/*; do
        id=${path##*/}
        [[ "$id" =~ ^[0-9]{14}$ ]] || continue
        printf '%s\n' "$id"
    done | LC_ALL=C sort -r
}

list_service_backups() {
    local name=$1 root versions id dir jar label receipt
    root="${CUSTOM_BACKUP_DIR:-${DEPLOY_BASE_DIR%/*}/backup}/$name"
    versions=$(backup_versions "$root") || return 1
    [ -n "$versions" ] || { log_info "$name 暂无备份"; return 0; }
    printf '%s\n' "$name 备份版本（从新到旧，恢复时完整校验）"
    while IFS= read -r id; do
        dir="$root/$id"
        label=未知
        receipt=缺失
        if [ -L "$dir" ] || [ ! -d "$dir" ] || [ ! -x "$dir" ]; then
            receipt=目录无效
        else
            if [ ! -L "$dir/.deploy.files" ] && [ -f "$dir/.deploy.files" ] && [ -s "$dir/.deploy.files" ]; then receipt=存在; fi
            if [ ! -L "$dir/$RUNTIME_LIB" ]; then
                for jar in "$dir/$RUNTIME_LIB/$name.jar" "$dir/$RUNTIME_LIB/$name-"*.jar; do
                    [ -f "$jar" ] && [ ! -L "$jar" ] || continue
                    if [ "$label" != 未知 ]; then label=多个匹配; break; fi
                    label=${jar##*/}
                    label=${label//[[:cntrl:]]/?}
                done
            fi
        fi
        printf '%s  %s-%s-%s %s:%s:%s  JAR: %s  清单: %s\n' "$id" "${id:0:4}" "${id:4:2}" "${id:6:2}" "${id:8:2}" "${id:10:2}" "${id:12:2}" "$label" "$receipt"
    done <<< "$versions"
}

# 部署失败回退函数
rollback_to_backup() {
    local service_name=$1 deploy_base_dir=$2
    local backup_base_dir="${DEPLOY_BASE_DIR%/*}/backup"
    [ -n "$CUSTOM_BACKUP_DIR" ] && backup_base_dir="$CUSTOM_BACKUP_DIR"

    # 自动回滚只允许使用本次快照；只有手动回滚才按时间选择最新版本。
    local latest_backup_dir=${3-}
    if [ "$#" -lt 3 ]; then
        local root="$backup_base_dir/$service_name" id=$BACKUP_VERSION versions
        [ ! -L "$root" ] || { log_error "服务备份目录不能是软链接: $root"; return 1; }
        if [ -z "$id" ]; then
            versions=$(backup_versions "$root") || return 1
            id=${versions%%$'\n'*}
        fi
        if [ -n "$id" ]; then latest_backup_dir="$root/$id"; fi
    fi

    if [ -z "$latest_backup_dir" ] || [ ! -d "$latest_backup_dir" ]; then
        log_error "未找到服务 $service_name 的备份版本 ${BACKUP_VERSION:-最新}，无法执行回退操作"
        return 1
    fi

    local deploy_dir="${deploy_base_dir}/${service_name}"
    validate_deploy_directory "$deploy_dir" >/dev/null || return 1

    # 备份可能来自已被手工改动的运行目录；验证前不得执行停止脚本或覆盖文件。
    if ! verify_install_tree "$latest_backup_dir" "$service_name"; then
        log_error "$service_name 备份缺少有效清单或文件不一致，拒绝回退: $latest_backup_dir"
        return 1
    fi

    log_info "开始回退服务 $service_name 到备份版本: $latest_backup_dir"

    stop_before_replace "$service_name" || return 1

    # 恢复备份到部署目录，使用 --delete 镜像同步，避免直接删除部署目录。
    mkdir -p "$deploy_dir" || return 1
    if ! sync_backup_files "$latest_backup_dir" "$deploy_dir"; then
        log_error "恢复备份失败"
        return 1
    fi
    if ! cmp -s "$latest_backup_dir/.deploy.files" "$deploy_dir/.deploy.files" || ! verify_install_tree "$deploy_dir"; then
        log_error "$service_name 恢复后文件校验失败，拒绝启动"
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
    local staging_dir="$BATCH_STAGE/$name"
    [ -d "$staging_dir" ] || { log_error "$name 部署前检查未完成，服务保持运行"; return 1; }
    log_info ">>> 正在部署: $name"
    local start=$(get_now_ms); local bk_root="${DEPLOY_BASE_DIR%/*}/backup/${name}"
    [ -n "$CUSTOM_BACKUP_DIR" ] && bk_root="$CUSTOM_BACKUP_DIR/${name}"

    local bk_d="${bk_root}/$(date +%Y%m%d%H%M%S)" snapshot="" real_root real_dir
    if [ -d "$dir" ] && should_backup_service; then
        real_root=$(deploy_real_path "$bk_root") || return 1
        real_dir=$(deploy_real_path "$dir") || return 1
        case "$real_root/" in "$real_dir/"*) log_error "$name 备份目录不能位于应用目录内"; return 1 ;; esac
        if [ -e "$bk_d" ] || [ -L "$bk_d" ] || ! mkdir -p "$bk_root"; then
            log_error "$name 无法创建独立备份目录，拒绝停服: $bk_d"
            return 1
        fi
        # 不移动整个运行目录。先写隐藏快照，复制失败时旧服务仍在运行。
        snapshot=$(mktemp -d "$bk_root/.snapshot.XXXXXXXX") || return 1
        if ! rsync -a --exclude=/logs --exclude=/data --exclude="/$name.pid" "$dir/" "$snapshot/" ||
           { [ "$PERFORM_ROLLBACK" = true ] && ! verify_install_tree "$snapshot" "$name"; } ||
           ! touch "$snapshot"; then
            log_error "$name 备份复制或校验失败，拒绝停服"
            safe_remove_tree "$snapshot" || true
            return 1
        fi
    fi
    if ! stop_before_replace "$name"; then
        if [ -n "$snapshot" ]; then safe_remove_tree "$snapshot" || true; fi
        return 1
    fi
    if [ -d "$dir" ]; then
        if should_backup_service; then
            if [ -z "$snapshot" ] || [ -e "$bk_d" ] || [ -L "$bk_d" ] || ! mv "$snapshot" "$bk_d"; then
                log_error "$name 备份失败，停止更新"
                return 1
            fi
            prod_backup_dir="$bk_d"
            # 本次快照始终占一个名额，不依赖目录修改时间，避免误删本次回滚点。
            local retained=1 version old_backup_dir
            while IFS= read -r version; do
                old_backup_dir="$bk_root/$version"
                [ "$old_backup_dir" != "$bk_d" ] && [ -d "$old_backup_dir" ] && [ ! -L "$old_backup_dir" ] || continue
                if [ "$retained" -lt "$KEEP_BACKUPS" ]; then
                    retained=$((retained + 1))
                elif [ "$DRY_RUN_CLEANUP" = true ]; then
                    log_info "[清理预览] 将删除旧备份: $old_backup_dir"
                else
                    safe_remove_tree "$old_backup_dir" || log_warn "清理旧备份失败: $old_backup_dir"
                fi
            done < <(backup_versions "$bk_root")
        else
            log_info "开发模式不保留历史备份，使用 staging + rsync 更新部署目录: $dir"
        fi
    fi

    if ! mkdir -p "$dir"; then
        log_error "创建部署目录失败: $dir"
        restore_backup_snapshot "$name" "$dir" "$prod_backup_dir" || true
        safe_remove_tree "$staging_dir" || true
        return 1
    fi
    # 远端增量、整包和本地安装都可能遇到大小和时间相同、内容不同的文件。
    log_debug "本地同步: rsync -ac --delete ${staging_dir}/ -> ${dir}/"
    if ! rsync -ac --delete --exclude=/logs --exclude=/data "$staging_dir"/ "$dir"/; then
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
        elif [ "$PERFORM_ROLLBACK" = "true" ] && [ -n "$prod_backup_dir" ]; then
            log_warn "正在尝试回退 $name..."
            if ! rollback_to_backup "$name" "$DEPLOY_BASE_DIR" "$prod_backup_dir"; then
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

# 清单只来自本次实际交付的文件，排除单独管理的 .env 和运行时生成文件。
# 先覆盖本次配套脚本、配置和依赖顺序，再记录将要安装的文件。
prepare_stage_files() (
    local name=$1 staging_dir="$BATCH_STAGE/$1" dir="$DEPLOY_BASE_DIR/$1" file_item
    if [ ! -d "${staging_dir}/${RUNTIME_BIN}" ] && ! mkdir -p "${staging_dir}/${RUNTIME_BIN}"; then
        log_error "创建脚本目录失败: ${staging_dir}/${RUNTIME_BIN}"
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
        return 1
    fi
    if [ ! -f "$staging_dir/.env" ]; then
        local previous_env="$dir/.env"
        if [ -f "$previous_env" ]; then cp -p "$previous_env" "$staging_dir/.env" || return 1; fi
    fi
    update_application_env "$staging_dir" || return 1
    if [ -f "$DEPENDENCY_FILE" ] && ! cp "$DEPENDENCY_FILE" "${staging_dir}/"; then
        log_error "复制依赖顺序文件失败: $DEPENDENCY_FILE"
        return 1
    fi
    for file_item in start.sh stop.sh; do
        [ -x "$staging_dir/$RUNTIME_BIN/$file_item" ] && bash -n "$staging_dir/$RUNTIME_BIN/$file_item" || return 1
    done
    write_install_receipt "$staging_dir" || { log_error "$name 无法生成安装文件清单"; return 1; }
)

# 写清单和复查使用同一套规则。运行时的日志、数据、PID 和环境配置不属于程序文件。
install_file_list() (
    export LC_ALL=C
    local bad
    bad=$(find . \( -path ./logs -o -path ./data \) -prune -o ! -type d ! -type f -print -quit) || return 1
    [ -z "$bad" ] || return 1
    find . \( -path ./logs -o -path ./data \) -prune -o \
        -type f ! -path './.env' ! -path './.deploy.files' ! -path "./${1:-${PWD##*/}}.pid" \
        -exec $HASH_CMD {} + | sort
)

write_install_receipt() (
    cd "$1" || return 1
    [ ! -e .deploy.files ] && [ ! -L .deploy.files ] || return 1
    install_file_list > .deploy.files || return 1
    [ -s .deploy.files ]
)

verify_install_receipt() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ -f "$1/.deploy.files" ] && [ ! -L "$1/.deploy.files" ] || return 1
    [ -n "$2" ] && [ "$(calculate_file_hash "$1/.deploy.files")" = "$2" ] || return 1
    verify_install_tree "$1"
}

verify_install_tree() (
    [ -d "$1" ] && [ ! -L "$1" ] || return 1
    cd "$1" || return 1
    [ -s .deploy.files ] && [ ! -L .deploy.files ] || return 1
    local script
    for script in "$RUNTIME_BIN"/*.sh; do
        [ -f "$script" ] && [ -x "$script" ] || return 1
    done
    # 仅用 -c 检查旧清单会漏掉多出来的文件。重新列出文件，不再额外逐个读第二遍。
    install_file_list "${2:-}" | cmp -s - .deploy.files
)

# 在整批预检期间准备待更新的部署包，执行阶段只使用已校验的暂存目录。
stage_release() {
    local name=$1 pkg=$2 staging_dir="$BATCH_STAGE/$1" file has_start=$3 has_stop=$4
    mkdir "$staging_dir" || return 1
    if [ -n "$JAR_FILE" ]; then
        mkdir -p "$staging_dir/$RUNTIME_LIB" && cp "$pkg" "$staging_dir/$RUNTIME_LIB/$name.jar" || return 1
    else
        # 仅解压一次，按实际落盘结果校验，不预读归档清单。
        local extractor=tar unpack
        if [[ "$pkg" == *.zip ]]; then
            if command -v bsdtar >/dev/null; then extractor=bsdtar
            elif ! tar --version 2>/dev/null | grep -qi bsdtar; then
                log_error 'ZIP 发布需要目标机安装 bsdtar（libarchive）'; return 1
            fi
        fi
        unpack=$(mktemp -d "$BATCH_STAGE/.extract.XXXXXX") || return 1
        "$extractor" -xf "$pkg" -C "$unpack" --no-same-owner --no-same-permissions || return 1
        (
            shopt -s dotglob nullglob
            roots=("$unpack"/*)
            [ "${#roots[@]}" -eq 1 ] && [ -d "${roots[0]}" ] || exit 1
            unsafe=$(find "$unpack" ! -type f ! -type d -print -quit) || exit 1
            [ -z "$unsafe" ] || exit 1
            rmdir "$staging_dir" && mv "${roots[0]}" "$staging_dir" && rmdir "$unpack"
        ) || { log_error "$name 压缩包只能有一个顶层目录，不能包含链接或特殊文件"; return 1; }
    fi
    validate_staged_service "$staging_dir" "$has_start" "$has_stop"
}

validate_staged_service() {
    local name=${1##*/} staging_dir=$1 has_start=$2 has_stop=$3 file
    if [ "$has_start" != true ]; then
        [ -f "$staging_dir/$RUNTIME_BIN/start.sh" ] && bash -n "$staging_dir/$RUNTIME_BIN/start.sh" || return 1
    fi
    if [ "$has_stop" != true ]; then
        [ -f "$staging_dir/$RUNTIME_BIN/stop.sh" ] && bash -n "$staging_dir/$RUNTIME_BIN/stop.sh" || return 1
    fi
    for file in "$staging_dir/$RUNTIME_LIB/"*.jar; do
        if [ -s "$file" ]; then return 0; fi
    done
    log_error "$name 缺少应用 JAR"
    return 1
}


restart_with_config() (
    local name=$1 dir="$DEPLOY_BASE_DIR/$1"
    [ ! -L "$dir/.env" ] || return 1
    stop_before_replace "$name" || return 1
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

# 在首个服务停机前，逐一核对整批部署包、脚本、可用空间和目标权限。
preflight_deployment() {
    local name pkg dir helper info required=0 available size backup seen=" " package_sha checkfile prior_receipt
    local context content unchanged decision installed support_hash verify_begin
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
    for name in "$@"; do [[ "$name" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ ]] || return 1; done
    acquire_service_lock "$DEPLOY_BASE_DIR/.manifest" || return 1
    for name in "$@"; do acquire_service_lock "$DEPLOY_BASE_DIR/$name" || return 1; done
    [ ! -L "$DEPLOY_BASE_DIR/.deploy-staging" ] || return 1
    mkdir -p "$DEPLOY_BASE_DIR/.deploy-staging" || return 1
    BATCH_STAGE=$(mktemp -d "$DEPLOY_BASE_DIR/.deploy-staging/plan.XXXXXX") || return 1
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
        if [ "$mode" = http ]; then prepare_http_probe "$endpoint" || return 1; fi
        if [ -n "$REMOTE_HEALTH_PORT" ] && [ -n "$REMOTE_HEALTH_PATH" ]; then
            prepare_http_probe "http://127.0.0.1:$REMOTE_HEALTH_PORT$REMOTE_HEALTH_PATH" || return 1
        fi
        if [ -e "$dir/${RUNTIME_BIN}/stop.sh" ] || service_is_running "$name"; then
            [ -x "$dir/${RUNTIME_BIN}/stop.sh" ] && bash -n "$dir/${RUNTIME_BIN}/stop.sh" || { log_error "$name 缺少可用停止脚本"; return 1; }
        fi
        pkg=$(find_package_path "$name" "$GZ_FILE_DIR") || return 1
        [ -f "$pkg" ] && [ -s "$pkg" ] && [ -r "$pkg" ] || { log_error "$name 找不到部署包、文件为空或无读取权限"; return 1; }
        verify_begin=$SECONDS
        package_sha=$(calculate_file_hash "$pkg") || return 1
        [ -n "$package_sha" ] || return 1
        checkfile="$GZ_FILE_DIR/${DEPLOY_CHECKSUM_FILE:-SHA256SUMS}"
        if [ -f "$checkfile" ] && [ -z "$JAR_FILE" ]; then
            local expected_sha
            expected_sha=$(awk -v pkg="${pkg##*/}" '{n=$2; sub(/^\*/,"",n); sub(/^\.\//,"",n); if(n==pkg){found++; hash=$1}} END{if(found!=1) exit 1;print tolower(hash)}' "$checkfile") ||
                { log_error "$name 未在校验清单中唯一登记"; return 1; }
            [ "$expected_sha" = "$package_sha" ] || { log_error "$name 部署包与校验清单不一致（SHA-256）"; return 1; }
        fi
        # 文件模式只收到校验过的描述文件。两种传输方式都用原包名、原包 SHA-256 判断版本。
        local expected_tree="" descriptor="$GZ_FILE_DIR/.tree-$name" archive_name=""
        if [ "$IS_REMOTE_EXECUTION" = true ] && [ "$pkg" = "$descriptor" ]; then
            read -r package_sha archive_name expected_tree < "$descriptor" || return 1
            [[ "$package_sha" =~ ^[0-9a-f]{64}$ && "$archive_name" =~ ^[A-Za-z0-9_][A-Za-z0-9_.+-]*$ ]] || return 1
            pkg="$GZ_FILE_DIR/$archive_name"
        fi
        plan_release "$name" "$pkg" "$REMOTE_MANIFEST_PATH" "$package_sha" || return 1
        if [ "$unchanged" = false ]; then
            if [ "$PERFORM_ROLLBACK" = true ]; then
                if [ ! -d "$dir" ]; then
                    log_warn "$name 首次部署没有旧版，启动失败时无法自动回滚"
                else
                    prior_receipt=$(service_receipt_hash "$REMOTE_MANIFEST_PATH" "$name") || return 1
                    if ! verify_install_receipt "$dir" "$prior_receipt"; then
                        log_error "$name 旧版发布记录缺失、重复或文件校验失败，无法保证回滚。请核对文件；确认修复时去掉 --rollback 重发"
                        return 1
                    fi
                fi
            fi
            if [ -n "$archive_name" ]; then
                # 先检查整棵目录，包含 .env 和新增文件，不让旧依赖混入新版本。
                local tree="$GZ_FILE_DIR/.trees/$name"
                [[ "$expected_tree" =~ ^[0-9a-f]{64}$ ]] && [ -d "$tree" ] && [ ! -L "$tree" ] && [ "$(tree_digest "$tree")" = "$expected_tree" ] ||
                    { log_error "$name 同步后的文件与本地不一致，已停止部署"; return 1; }
                mv "$tree" "$BATCH_STAGE/$name" || return 1
                validate_staged_service "$BATCH_STAGE/$name" "$has_start" "$has_stop" || return 1
            else
                stage_release "$name" "$pkg" "$has_start" "$has_stop" || return 1
            fi
            prepare_stage_files "$name" || return 1
            size=$(du -sk "$BATCH_STAGE/$name" | awk '{print $1}') || return 1
            required=$((required+size))
        fi
        log_debug "$name: ${decision}（校验与准备 $((SECONDS-verify_begin))s）"
        # 成功清单和服务锁覆盖整个批次。预检与执行使用同一份判定结果。
        plan_hash+=("$package_sha")
        plan_action+=("$unchanged")
        plan_installed+=("${installed:-}")
        plan_path+=("$pkg")
    done
    available=$(df -Pk "$DEPLOY_BASE_DIR" | awk 'END {print $4}') || return 1
    [[ "$available" =~ ^[0-9]+$ && "$available" -ge "$required" ]] || { log_error "部署空间不足，预计至少需要 ${required} KiB"; return 1; }
    log_debug "部署前检查通过: $# 个服务，预估空间 ${required} KiB"
}

service_receipt_hash() {
    [ -f "$1" ] || return 0
    awk -v svc="$2" '$3 == svc {n++; if ($5=="receipt-v1") hash=$6} END {if (n==1) print hash}' "$1"
}

# 预览和执行都只读成功清单；执行阶段在服务锁内重算，不信任预览结果。
plan_release() {
    local s="$1" p="$2" new_m="$3" pn ph="${4:-}" dir
    pn=$(basename "$p")
    [ -n "$ph" ] || ph=$(calculate_file_hash "$p") || return 1
    [ -n "$ph" ] || return 1
    dir="$DEPLOY_BASE_DIR/$s"
    local prior_content current_tree="" old_support old_h old_context previous=""
    if [ -f "$new_m" ]; then
        previous=$(awk -v name="$pn" -v service="$s" '$2 == name && $3 == service {print $1,$4,$5,$6,$7; exit}' "$new_m") || return 1
    fi
    read -r old_h old_context prior_content installed old_support <<< "$previous"
    content=$ph
    support_hash=$(deployment_context_hash "$s" support) || return 1
    context=$(deployment_context_hash "$s") || return 1
    unchanged=false

    if [ "$FORCE_DEPLOYMENT" != true ] && [ "$ph" = "$old_h" ] && [ -n "$installed" ] && [ -x "$dir/$RUNTIME_BIN/start.sh" ]; then
        if verify_install_receipt "$dir" "$installed"; then current_tree=$installed; fi
    fi
    if [ -n "$current_tree" ]; then
        if [ "$context" = "$old_context" ]; then
            unchanged=true
        elif [ "$IS_DEV_MODE" = true ] && ! should_backup_service && [ -n "$support_hash" ] && [ "$support_hash" = "$old_support" ]; then
            unchanged=restart
        fi
    fi
    if [ "$unchanged" = true ]; then decision='部署包和配置未变，检查服务是否在运行'
    elif [ "$unchanged" = restart ]; then decision='仅启动参数变化，不重新安装，直接重启'
    elif [ "$FORCE_DEPLOYMENT" = true ]; then decision='强制更新'
    elif [ "$ph" != "$old_h" ]; then decision='首次部署或部署包已变化'
    elif [ "$installed" != "$current_tree" ] || [ -z "$current_tree" ]; then decision='安装文件不同或无法校验，重新安装'
    elif [ "$old_support" != "$support_hash" ]; then decision='配套文件变化，重新安装'
    else decision='配置变化，按备份策略重新部署'; fi
}

execute_deployment_plan() {
    local list=$1; local start=$(get_now_ms); local succ=0; local fail=0; local skip=0
    local deferred_services=() keep_previous previous_receipt
    local updated_services=() restored_services=()
    local failed_services=()
    local skipped_services=()
    local resumed_services=() resumed
    local input=() s p pn ph context unchanged ok installed dir support_hash
    local index=0 plan_hash=() plan_action=() plan_installed=() plan_path=()
    BATCH_STAGE=""
    IFS=',' read -r -a input <<< "$list"
    trap 'if [ -n "${BATCH_STAGE:-}" ]; then safe_remove_tree "$BATCH_STAGE" || true; fi; release_service_locks' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    preflight_deployment "${input[@]}" || { log_error "部署前检查失败，未停止服务，以下服务未更新: $list"; return 1; }
    install_deploy_root_helpers
    local new_m
    new_m=$(mktemp "${DEPLOY_BASE_DIR}/.deploy-manifest.XXXXXX") || return 1
    if [ -f "$REMOTE_MANIFEST_PATH" ]; then cp "$REMOTE_MANIFEST_PATH" "$new_m" || { rm -f "$new_m"; return 1; }; fi
    log_debug "按依赖顺序处理服务: $list"
    for s in "${input[@]}"; do
        if [[ ! "$s" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ || "$s" = '.' || "$s" = '..' ]]; then
            log_error '服务名包含不支持的字符'
            ((fail+=1)); failed_services+=("$s")
            [ "$FAIL_FAST" != true ] || break
            continue
        fi
        p=${plan_path[index]}
        ph=${plan_hash[index]}
        unchanged=${plan_action[index]}
        installed=${plan_installed[index]}
        index=$((index+1))
        dir="$DEPLOY_BASE_DIR/$s"
        pn=$(basename "$p")
        ok=false; resumed=false
        if [ "$unchanged" = restart ]; then
            if restart_with_config "$s"; then ok=true; fi
        fi
        if [ "$unchanged" = true ]; then
            # 运行状态仍以现场为准。
            if service_is_running "$s"; then
                if check_service_health "$s"; then ok=true; fi
            else
                log_info "$s 的包未变化，但进程未运行，尝试启动"
                if run_start_script_with_timeout "$s" "$DEPLOY_BASE_DIR/$s" "$STARTUP_TIMEOUT" && check_service_health "$s"; then ok=true; resumed=true; fi
            fi
        elif [ "$unchanged" = false ]; then
            # 预览与执行使用相同的发布原因。
            # 未成功的原地更新不能继续使用旧记录。
            if deploy_service "$s"; then ok=true; fi
        fi
        if [ "$ok" = true ]; then
            if [ "$resumed" = true ]; then
                ((succ+=1)); resumed_services+=("$s")
            elif [ "$unchanged" = true ]; then
                ((skip+=1)); skipped_services+=("$s")
            else
                ((succ+=1)); updated_services+=("$s")
                context=$(deployment_context_hash "$s") || return 1
                awk -v name="$pn" -v service="$s" '!($3 == service || ($2 == name && $3 == ""))' "$new_m" > "$new_m.next" || return 1
                support_hash=$(deployment_context_hash "$s" support) || return 1
                if [ "$unchanged" != restart ]; then installed=$(calculate_file_hash "$dir/.deploy.files") || return 1; fi
                [ -n "$installed" ] || return 1
                printf '%s %s %s %s %s %s %s\n' "$ph" "$pn" "$s" "$context" "receipt-v1" "$installed" "$support_hash" >> "$new_m.next" || return 1
                mv "$new_m.next" "$new_m" || return 1
            fi
        else
            # 自动回滚启动并通过健康检查后，只保留与旧清单完全匹配的发布记录。
            # 不能写入失败包的摘要；下次发旧包时仍由 plan_release 复核文件和配置。
            keep_previous=false
            if [ -f "$DEPLOY_BASE_DIR/.deploy-locks/$s/restored" ]; then
                restored_services+=("$s")
                # 新旧包名可能因版本号或压缩格式不同，按服务查找唯一的旧记录。
                previous_receipt=$(service_receipt_hash "$new_m" "$s") || return 1
                if [ -n "$previous_receipt" ] && verify_install_receipt "$dir" "$previous_receipt"; then
                    keep_previous=true
                else
                    log_warn "$s 回滚后无法核实旧版文件，下次发布将重新安装"
                fi
            fi
            if [ "$unchanged" != true ] && [ "$keep_previous" != true ]; then
                awk -v service="$s" '$3 != service' "$new_m" > "$new_m.next" && mv "$new_m.next" "$new_m" || return 1
            fi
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
    [ "${#resumed_services[@]}" -eq 0 ] || log_info "已使用现有文件启动: ${resumed_services[*]}"
    [ "${#restored_services[@]}" -eq 0 ] || log_warn "已回滚（仍计失败）: ${restored_services[*]}"
    local elapsed=$(( $(get_now_ms) - start )) scope=本机
    if [ "$IS_REMOTE_EXECUTION" != true ] && [ -z "$REMOTES_STR" ]; then
        elapsed=$(( $(get_now_ms) - SCRIPT_START_TIME_MS ))
        scope=总
    fi
    if [ "$skip" -eq "${#input[@]}" ]; then
        log_info "部署完成: ${skip} 个服务均运行正常，无需更新（${scope}耗时 $(format_duration_ms "$elapsed")）"
    else
        log_info "部署结果: 成功 ${succ}，失败 ${fail}，跳过 ${skip}，未执行 ${#deferred_services[@]}（${scope}耗时 $(format_duration_ms "$elapsed")）"
    fi
    [ ${#failed_services[@]} -gt 0 ] && log_warn "失败服务: ${failed_services[*]}"
    [ ${#skipped_services[@]} -gt 0 ] && log_debug "跳过服务: ${skipped_services[*]}"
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
                if [ "$service" = "$target" ]; then selected+=("$service"); break; fi
            done
        done
        for target in "${requested[@]}"; do
            local matched=false
            for service in ${selected[@]+"${selected[@]}"}; do [ "$service" != "$target" ] || matched=true; done
            [ "$matched" = true ] || die "未找到完整服务名 $target，可选服务: ${available[*]}"
        done
    else
        selected=(${available[@]+"${available[@]}"})
    fi
    [ ${#selected[@]} -gt 0 ] || die '未识别到服务；请用 --services 指定服务名'
    ORDERED_SERVICE_LIST=$(join_array_comma "${selected[@]}")
}

run_project_build() {
    has_project_builder || die '构建需要 package.sh 和 Maven/Gradle 项目；可用 --project-dir 指定项目，或 --package-dir 发布已有部署包'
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
                [[ "$artifact_dir" == "$CURRENT_DIR/"* ]] || die "无效的部署包目录: $service"
                package=$(find_package_path "$service" "$artifact_dir") || return 1
                [ -n "$package" ] || die "未找到部署包: $service"
                # 发布端直接使用 package.sh 输出的模块路径；不另存一份压缩包。
                MODULE_PACKAGES+=("$service=$package")
                log_debug "模块部署包: $service -> ${package#"$CURRENT_DIR"/}"
            done
        done <<< "$rows"
    fi
    export ORDERED_SERVICE_LIST
}

verify_package_checksums() {
    local manifest="${1:-$GZ_FILE_DIR/SHA256SUMS}"
    [ -f "$manifest" ] || return 0
    awk '{name=$2; sub(/^\*/, "", name); sub(/^\.\//, "", name); if(NF!=2 || length($1)!=64 || $1 ~ /[^a-fA-F0-9]/ || name ~ /[\/\\]/ || name=="..") exit 1}' "$manifest" || { log_error '部署包校验清单格式错误'; return 1; }
    (
        cd "$GZ_FILE_DIR" || exit 1
        if command -v sha256sum >/dev/null; then sha256sum -c "$manifest" >/dev/null
        elif command -v shasum >/dev/null; then shasum -a 256 -c "$manifest" >/dev/null
        else log_error '校验部署包需要 sha256sum 或 shasum'; return 1; fi
    )
}

# 单独计算暂存树的内容签名，覆盖隐藏文件，避免漏文件或多出旧文件。
tree_digest() (
    cd "$1" || exit 1
    export LC_ALL=C
    local hash=sha256sum
    if ! command -v sha256sum >/dev/null; then hash='shasum -a 256'; fi
    local bad
    bad=$(find . ! -type d ! -type f -print -quit) || exit 1
    [ -z "$bad" ] || exit 1
    find . -type f -exec $hash {} + | sort | $hash | awk '{print $1}'
)

# 在新目录中按校验和复用旧文件，绝不直接同步到运行目录或硬链接运行文件。
transfer_tree() {
    local service=$1 tree=$2 base=$3 stats
    local args=(-rpc --whole-file --no-links --stats -e "$RSYNC_SSH")
    local baseline
    baseline=$(run_ssh "$remote" "if test -d '$base' && test ! -L '$base' && test -f '$base/.deploy.files'; then echo installed; fi") || return 1
    if [ "$baseline" != installed ]; then
        log_debug "$service 首次同步，远端没有可用的旧文件"
    else
        args+=("--copy-dest=$base")
    fi
    stats=$(LC_ALL=C rsync "${args[@]}" "$tree/" "$remote:$r_tmp/.trees/$service/") || return 1
    printf '%s\n' "$stats" | awk -v svc="$service" '
      /^Number of (regular )?files transferred:/ {n=$NF}
      /^Total bytes sent:/ {print svc " 本次发送的应用文件数: " n "，发送 " $4 " 字节"}'
}

# 只读探测，最终决定仍在远端持锁预检时重新计算。
probe_transfer() {
    local svc=$1 leaf=$2 digest=$3 dir="$DEPLOY_BASE_DIR/$1"
    local context content unchanged decision installed support_hash
    [[ "$svc" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ && "$leaf" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*$ && "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
    if [ ! -d "$dir" ] || [ -L "$dir" ] || [ ! -f "$dir/.deploy.files" ] || [ -L "$dir/.deploy.files" ] || [ ! -x "$dir/$RUNTIME_BIN/start.sh" ]; then
        echo whole
        return
    fi
    plan_release "$svc" "$GZ_FILE_DIR/$leaf" "$REMOTE_MANIFEST_PATH" "$digest" || return 1
    if [ "$unchanged" = false ]; then echo files; else echo reuse; fi
}

distribute_to_remote() (
    local remote="$1"; local host="${remote#*@}"; local user="${remote%@*}"
    local project_slug="${PROJECT_NAME//[^A-Za-z0-9_.-]/_}"
    [[ -n "$project_slug" && "$project_slug" != . && "$project_slug" != .. ]] || return 1
    local root="$REMOTE_TMP_ROOT" work
    local stage_base="${root%/}/$project_slug"
    local r_tmp="$stage_base/.upload"
    local tree_tmp=""
    work="\"\$HOME/$r_tmp\""
    [[ "$r_tmp" != /* ]] || work="\"$r_tmp\""
    log_info ">>> 正在部署远程主机: $host"

    # 检查SSH连接是否可用
    if ! run_ssh "$remote" "umask 077; path=$work; mkdir -p \"\${path%/*}\" && [ ! -L \"\${path%/*}\" ] && mkdir $work"; then
        log_error "远端连接失败、暂存目录不可写或正在发布: $r_tmp"
        return 1
    fi

    # .upload 同时充当互斥锁。仅清理本次独占创建的普通文件。
    trap 'if [ -n "${checksums:-}" ]; then rm -f "$checksums"; fi; if [ -n "$tree_tmp" ]; then rm -rf "$tree_tmp"; fi; run_ssh "$remote" "cd $work && if [ -d .trees ] && [ ! -L .trees ]; then rm -rf .trees; fi && find . -maxdepth 1 -type f -exec rm -f {} + && cd .. && rmdir .upload" >/dev/null 2>&1 || log_warn "远端临时目录未清理，请检查是否仍有部署任务: $r_tmp"' EXIT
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
    local cmd="export GZ_FILE_DIR=$work DEPLOY_BASE_DIR=$root_expr CUSTOM_BACKUP_DIR=$backup_expr "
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
        "REMOTE_HEALTH_PATH=$REMOTE_HEALTH_PATH" "REMOTE_HEALTH_PORT=$REMOTE_HEALTH_PORT"
        "DEPLOY_CHECKSUM_FILE=$checksum_name"
        "DEPLOY_BRANCH_NAMESPACE=$git_branch"
    )
    local assignment
    for assignment in "${assignments[@]}"; do
        printf -v quoted '%q' "$assignment"
        cmd+="$quoted "
    done
    if [ -n "$JAR_FILE" ]; then
        printf -v quoted '%q' "$(basename "$JAR_FILE")"
        cmd+="JAR_FILE=$work/$quoted "
    fi
    cmd+="&& bash $work/deploy.sh --remote-execution"
    # 先发送脚本，远端可用本次配置和安装记录判断是否需要解压。
    rsync -rt -e "$RSYNC_SSH" "${files[@]}" "$remote:$r_tmp/" || return 1
    files=()
    local BATCH_STAGE dest_root="" leaf mode tree_hash full=0
    for v in "${svcs[@]}"; do
        local p; p=$(find_package_path "$v" "$GZ_FILE_DIR") || return 1
        if [ -z "$p" ]; then rm -f "$checksums"; log_error "缺少待发送部署包: $v"; return 1; fi
        if [ -n "$p" ]; then
            leaf=$(basename "$p")
            [[ "$v" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ && "$leaf" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*$ ]] || return 1
            package_hash=$(calculate_file_hash "$p") || return 1
            [[ "$package_hash" =~ ^[0-9a-f]{64}$ ]] || return 1
            mode=whole
            if [ "$FORCE_DEPLOYMENT" != true ] && [ -z "$JAR_FILE" ]; then
                mode=$(run_ssh "$remote" "$cmd --probe-transfer '$v' '$leaf' '$package_hash'") || return 1
            fi
            case "$mode" in
                whole)
                    log_info "$v: 发送完整部署包"
                    full=$((full+1)) ;;
                files|reuse)
                    if [ -z "$tree_tmp" ]; then
                        tree_tmp=$(mktemp -d) || return 1
                        BATCH_STAGE=$tree_tmp
                    fi
                    tree_hash=""
                    if [ "$mode" = files ]; then
                        log_info "$v: 只发送新增或变化的文件"
                        stage_release "$v" "$p" true true || return 1
                        tree_hash=$(tree_digest "$tree_tmp/$v") || return 1
                        [[ "$tree_hash" =~ ^[0-9a-f]{64}$ ]] || return 1
                        if [ -z "$dest_root" ]; then
                            run_ssh "$remote" "mkdir $work/.trees" || return 1
                            dest_root=$(run_ssh "$remote" "printf '%s' $root_expr") || return 1
                            [[ "$dest_root" =~ ^/[a-zA-Z0-9_./-]+$ ]] || return 1
                        fi
                        transfer_tree "$v" "$tree_tmp/$v" "$dest_root/$v" || return 1
                    else
                        log_info "$v: 部署包未变，跳过本机解压和应用文件传输"
                    fi
                    p="$tree_tmp/.tree-$v"
                    printf '%s %s %s\n' "$package_hash" "$leaf" "$tree_hash" > "$p" || return 1
                    package_hash=$(calculate_file_hash "$p") || return 1 ;;
                *) log_error "$v 无法确认远端安装状态"; return 1 ;;
            esac
            printf '%s  %s\n' "$package_hash" "$(basename "$p")" >> "$checksums"
            files+=("$p")
        fi
    done
    files+=("$checksums")
    if [ "$full" -gt 0 ]; then log_info "完整部署包：$full 个"; fi
    log_debug "通过 rsync 同步 ${#files[@]} 个文件到 ${remote}:${r_tmp}/"
    local s_start=$(get_now_ms); local r_args=(-rt --whole-file --ignore-times --stats --itemize-changes -e "$RSYNC_SSH"); local r_log=$(mktemp)
    if ! rsync "${r_args[@]}" "${files[@]}" "${remote}:${r_tmp}/" 2>&1 | tee "$r_log"; then
        log_error "文件同步失败到远程主机: $remote"
        rm -f "$r_log"
        rm -f "$checksums"
        return 1
    fi
    # 运行远端部署之前验证；只有校验失败才放弃差量基准，不能因启动失败重发。
    local verify="cd $work && (if command -v sha256sum >/dev/null; then sha256sum -c '$checksum_name'; else shasum -a 256 -c '$checksum_name'; fi) >/dev/null"
    if ! run_ssh "$remote" "$verify"; then
        log_warn "远端文件校验失败，重新发送完整文件并再次校验"
        if ! rsync "${r_args[@]}" "${files[@]}" "${remote}:${r_tmp}/" || ! run_ssh "$remote" "$verify"; then
            rm -f "$checksums" "$r_log"; return 1
        fi
    fi
    rm -f "$checksums"
    local s_dur=$(($(get_now_ms) - s_start))

    local sent
    sent=$(awk '/^Total bytes sent:/ {gsub(/,/, "", $4);print $4}' "$r_log")
    log_info "部署清单和整包传输耗时：$(format_duration_ms "$s_dur")，发送字节数：${sent:-未知}（不含单独同步的应用文件）"
    local sync_files=() item
    while IFS= read -r item; do sync_files+=("$item"); done < <(awk '/^<f/ {print $2}' "$r_log")
    if [ ${#sync_files[@]} -gt 0 ]; then
        [ ${#sync_files[@]} -gt 5 ] && log_debug "已发送的文件: ${sync_files[*]:0:5} ...等 ${#sync_files[@]} 个" || log_debug "已发送的文件: ${sync_files[*]}"
    fi
    rm -f "$r_log"

    # 执行远程部署命令，增加调试信息
    log_debug "执行远程发布: ${remote}（参数已安全引用）"
    if ! run_ssh "$remote" "$cmd"; then
        log_error "远程执行部署脚本失败: $remote"
        return 1
    fi
    if [ -n "$cache_updates" ]; then
        run_ssh "$remote" "cd \"\$HOME\" && ${cache_updates}:" || log_warn '远端部署包缓存更新失败，下次将重新校验或发送'
    fi
)

validate_remote_health() {
    [ -n "$REMOTE_HEALTH_PORT" ] || { [ -z "$REMOTE_HEALTH_PATH" ] || { log_error '远端健康路径需要 --remote-health-port'; return 1; }; return 0; }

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

}

verify_remote_health() {
    local remote="$1"
    [ -n "$REMOTE_HEALTH_PORT" ] || return 0
    log_info "等待 $remote 节点健康（端口: $REMOTE_HEALTH_PORT${REMOTE_HEALTH_PATH:+, 路径: $REMOTE_HEALTH_PATH}）"
    local check_cmd=""
    if [ -n "$REMOTE_HEALTH_PATH" ]; then
        check_cmd="probe_service http http://127.0.0.1:${REMOTE_HEALTH_PORT}${REMOTE_HEALTH_PATH} 5"
    else
        check_cmd="timeout 3 bash -c '</dev/tcp/127.0.0.1/${REMOTE_HEALTH_PORT}'"
    fi

    local definitions=""
    if [ -n "$REMOTE_HEALTH_PATH" ]; then definitions=$(declare -f is_actuator_health probe_service) || return 1; fi
    if ! run_ssh "$remote" "$definitions
deadline=\$((SECONDS + $REMOTE_HEALTH_TIMEOUT)); until $check_cmd; do if (( SECONDS >= deadline )); then exit 1; fi; sleep 2; done"; then
        log_error "$remote 节点健康检查超时，停止后续主机发布"
        return 1
    fi
    log_info "$remote 节点健康检查通过"
}


parse_args() {
    local single_app=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--app-name|-s|--services|-r|--remotes|--deploy-tmp-dir|--package-dir|--project-dir|--jar|-d|--deploy-dir|-P|--profile|-j|--jvm|--backup-dir|--keep-backups|--wait|--log-level|--skywalking-backend|--skywalking-log-level|--skywalking-agent-version|--skywalking-agent-jar|--remote-health-port|--remote-health-path|--remote-health-timeout|--health-port|--health-url|--health-timeout|--nacos-group|--nacos-ip|--deploy-color)
                [[ $# -ge 2 && -n "$2" ]] || die "参数 $1 缺少值"
                ;;
        esac
        case "$1" in
            -n|--app-name) [[ "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && -z "$SERVICE_NAMES" ]] || die '需要单个应用名，静默请用 -q，不可重复指定应用'; SERVICE_NAMES="$2"; single_app=true; shift 2 ;;
            -s|--services) [ "$single_app" = false ] && [ -z "$SERVICE_NAMES" ] || die "不能重复指定服务列表或与 --app-name 混用"; SERVICE_NAMES="$2"; shift 2 ;;
            -r|--remotes) REMOTES_STR="$2"; shift 2 ;;
            -b|--builder)
                case "${2:-}" in gradle|mvnd|mvn) DEPLOY_BUILDER="$2" ;; *) die '构建工具必须为 gradle、mvnd 或 mvn' ;; esac
                shift 2 ;;
            --deploy-tmp-dir) DEPLOY_TMP_DIR="$2"; shift 2 ;;
            --package-dir) [ "$ARTIFACT_INPUT" = false ] && [ -d "$2" ] || die '请指定一个已有的部署包目录，不可与 --jar 混用'; GZ_FILE_DIR="$2"; ARTIFACT_INPUT=true; shift 2 ;;
            --project-dir) CURRENT_DIR="$2"; shift 2 ;;
            --jar) [ "$ARTIFACT_INPUT" = false ] || die '--jar 与 --package-dir 不可重复或混用'; JAR_FILE="$2"; ARTIFACT_INPUT=true; shift 2 ;;
            -d|--deploy-dir) DEPLOY_BASE_DIR="$2"; DEPLOY_DIR_EXPLICIT=true; shift 2 ;;
            -P|--profile) MAVEN_PROFILE="$2"; shift 2 ;;
            -j|--jvm) CUSTOM_JVM_OPTS="$2"; shift 2 ;;
            --fail-fast) FAIL_FAST=true; shift ;;
            --rollback) PERFORM_ROLLBACK=true; shift ;;
            --list-backups) LIST_BACKUPS=true; shift ;;
            --version)
                [[ -z "$BACKUP_VERSION" && "${2:-}" =~ ^[0-9]{14}$ ]] || die '--version 需要唯一的 14 位备份时间戳'
                BACKUP_VERSION=$2; shift 2 ;;
            --rollback-only) ROLLBACK_ONLY=true; shift ;;
            --backup-dir) CUSTOM_BACKUP_DIR="$2"; shift 2 ;;
            --keep-backups) KEEP_BACKUPS="$2"; shift 2 ;;
            --dry-run-cleanup) DRY_RUN_CLEANUP=true; shift ;;
            -v|--verbose) LOG_LEVEL=DEBUG; shift ;;
            --check-remote) CHECK_REMOTE=true; shift ;;
            --compare-versions) COMPARE_VERSIONS=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --probe-transfer) [ "$#" -ge 4 ] || return 1; PROBE_SERVICE=$2; PROBE_LEAF=$3; PROBE_HASH=$4; shift 4 ;;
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
            if [ "$PERFORM_ROLLBACK" = true ]; then die '开发模式不支持自动回滚；如需恢复请执行 --rollback-only'; fi
            ;;
        *)
            IS_DEV_MODE=false
            ;;
    esac
}

# Bash 3.2 在命令替换中会误解析 here-doc 中的 case 分支。
print_host_check() {
    # 在目标机解析路径，复用正式部署的保护规则，不依赖登录终端的函数定义。
    declare -f deploy_real_path validate_deploy_directory || return 1
    cat <<'CHECK_HOST'
set -eo pipefail
exec 3>&1 1>&2
export LC_ALL=C
failed=0
problem() { printf '  [缺少条件] %s\n' "$*" >&2; failed=1; }
log_error() { problem "$@"; }
SCRIPT_DIR=$2
[[ "$SCRIPT_DIR" == /* ]] || SCRIPT_DIR="$HOME/$SCRIPT_DIR"
case "$OSTYPE" in
    linux*) system=Linux
        if [[ -r /proc/sys/kernel/osrelease ]] && grep -qi microsoft /proc/sys/kernel/osrelease; then system=WSL; fi ;;
    darwin*) system=macOS ;;
    *) echo '需要 Linux、WSL 或 macOS，不能直接使用 Windows 原生终端' >&2; exit 2 ;;
esac
printf '  系统：%s，Bash：%s\n' "$system" "$BASH_VERSION"
for tool in tar grep awk sed cmp find sort mktemp chmod cp mv df du "$3" "$4" "$5" "$7"; do
    [[ -z "$tool" ]] || command -v "$tool" >/dev/null || problem "找不到 $tool"
done
if ! command -v sha256sum >/dev/null && ! command -v shasum >/dev/null; then problem '需要 sha256sum 或 shasum'; fi
if ! ps -axo command= >/dev/null 2>&1 || ! ps -p "$$" -o command= -o stat= >/dev/null 2>&1; then
    problem 'ps 不支持查询服务进程，Linux 请安装 procps 或 procps-ng'
fi
java_bin=${JAVA_BIN:-${JAVA_HOME:+$JAVA_HOME/bin/java}}
# 与 start.sh 一样，先尊重显式指定的 Java，再检查非交互 PATH 和用户安装目录。
if [[ -z "$java_bin" ]] && ! command -v java >/dev/null; then
    for candidate in "$HOME"/jdk/*/bin/java "$HOME"/.jdk/*/bin/java "$HOME"/.sdkman/candidates/java/current/bin/java /opt/jdk/*/bin/java; do
        if [[ -x "$candidate" && -f "$candidate" ]]; then java_bin=$candidate; break; fi
    done
fi
version=$("${java_bin:-java}" -version 2>&1 | awk -F'"' '/^(openjdk|java) version "/ {print $2}') || version=""
if [[ "$version" =~ ^[0-9][A-Za-z0-9._+-]*$ ]]; then printf '  Java：%s（请与项目版本核对）\n' "$version"
else problem '无法运行 Java，请检查非交互 SSH 会话的 JAVA_BIN、JAVA_HOME 或 PATH'; fi
for path in "$1" "$2" "$6"; do
    [[ -n "$path" ]] || continue
    [[ "$path" == /* ]] || path="$HOME/$path"
    if ! validate_deploy_directory "$path" >/dev/null; then
        problem "该路径不能用于部署，请重选目录：$path"
        continue
    fi
    while [[ ! -e "$path" && ! -L "$path" && "$path" != / ]]; do path=${path%/*}; path=${path:-/}; done
    [[ -d "$path" && -x "$path" && -w "$path" ]] || problem "目录或上级目录无法写入：$path"
done
if ! command -v bsdtar >/dev/null && ! tar --version 2>/dev/null | grep -qi bsdtar; then
    echo '  提示：远端解压 ZIP 需要 bsdtar；使用 tar.gz 不受影响。'
fi
if [ "$failed" = 0 ]; then echo DEPLOY_HOST_OK >&3; fi
exit "$failed"
CHECK_HOST
}

# 通过发布所用的非交互 SSH 会话检查。只读，不创建锁、安装目录或测试文件。
check_deploy_host() {
    local node=$1 base tmp backup="''" code=0 report health_tool=""
    if [ -n "$REMOTE_HEALTH_PORT" ]; then
        if [ -n "$REMOTE_HEALTH_PATH" ]; then health_tool=curl; else health_tool=timeout; fi
    fi
    base='"$HOME/webapps"'
    if [ "$DEPLOY_DIR_EXPLICIT" = true ]; then
        base=$(remote_directory_expression "$REMOTE_DEPLOY_BASE_DIR") || return 1
    fi
    tmp=$(remote_directory_expression "$REMOTE_TMP_ROOT") || return 1
    if [ -n "$REMOTE_CUSTOM_BACKUP_DIR" ]; then
        backup=$(remote_directory_expression "$REMOTE_CUSTOM_BACKUP_DIR") || return 1
    fi
    log_info "$node: 检查远程发布环境"
    # 将路径作为 Bash 位置参数通过标准输入传入，不让 Windows 登录终端解释路径。
    report=$(
        {
            local json_tool=""
            if is_actuator_health "$HEALTH_URL" || is_actuator_health "$REMOTE_HEALTH_PATH"; then json_tool=jq; fi
            printf 'set -- %s %s %q %q %q %s %q\n' "$base" "$tmp" "${HEALTH_PORT:+nc}" "${HEALTH_URL:+curl}" "$health_tool" "$backup" "$json_tool"
            print_host_check

        } | run_ssh "$node" 'command -v bash >/dev/null && exec bash -s'
    ) || code=$?
    # 有的非交互登录终端会吞掉命令并返回 0，必须收到检查脚本自己的结果。
    if [ "$code" = 0 ] && [ "$report" != DEPLOY_HOST_OK ]; then code=2; fi
    case "$code" in
        0)
            # rsync 由 SSH 默认终端直接运行，不能只看 bash -s 内的 PATH。
            if ! run_ssh "$node" 'rsync --version' </dev/null 2>/dev/null |
                    LC_ALL=C awk 'NR == 1 && /^(rsync |openrsync:).*protocol version/ {ok=1} END {exit !ok}'; then
                log_error "$node: SSH 直接运行 rsync 失败，请检查非交互 PATH 和登录时多余的输出"
                return 1
            fi
            log_info "$node: 远程基础环境检查通过" ;;
        255) log_error "$node: SSH 连接失败，请检查地址、端口、账号、密钥和主机指纹"; return 1 ;;
        *) log_error "$node: 检查未通过。若登录后是 PowerShell 或 CMD，请改用 WSL 内的 SSH 服务"; return 1 ;;
    esac
}

check_remote_hosts() {
    [ -n "$REMOTES_STR" ] && [ "$LOCAL_DEPLOY_REQUESTED" != true ] && [ "$IS_REMOTE_EXECUTION" != true ] ||
        die '--check-remote 需要 -r 指定远程主机，不能包含本机部署'
    local target_dir
    for target_dir in "$REMOTE_DEPLOY_BASE_DIR" "$REMOTE_TMP_ROOT" "$REMOTE_CUSTOM_BACKUP_DIR"; do
        [[ "$target_dir" != *\\* && ! "$target_dir" =~ ^[A-Za-z]: ]] || die '请使用 Linux 目录，例如 /home/deploy/webapps，不要使用 Windows 盘符'
    done
    local node nodes=() result=0
    IFS=',' read -r -a nodes <<< "$REMOTES_STR"
    if [ "$DRY_RUN" = true ]; then
        printf '仅预览，不连接：%s。将检查 Bash、rsync、Java、进程查询、文件校验和目录权限。\n' "$REMOTES_STR"
        return 0
    fi
    check_command ssh rsync
    for node in "${nodes[@]}"; do
        check_deploy_host "$node" || result=1
    done
    return "$result"
}

read_version_record() {
    awk -v svc="$2" '$3==svc {n++; if ($5=="receipt-v1") v=$1 " " $6} END {if(n==1) print v}' "$1"
}

# 只在目标机读取成功记录与实际文件。不要 source 目标机配置、写锁或调用启动脚本。
inspect_service_version() {
    local name=$1 dir="$DEPLOY_BASE_DIR/$1" root line package receipt state=未知
    local mode="" url="" port="" endpoint="" versions id hash history="" rc
    root="${CUSTOM_BACKUP_DIR:-${DEPLOY_BASE_DIR%/*}/backup}/$name"
    local manifest="$DEPLOY_BASE_DIR/.deploy.manifest" lock="$DEPLOY_BASE_DIR/.deploy-locks"
    [ ! -d "$lock/$name" ] && [ ! -d "$lock/.manifest" ] || { echo BUSY; return; }
    [ -d "$dir" ] && [ ! -L "$dir" ] || { echo NOT_INSTALLED; return; }
    [ -f "$manifest" ] && [ ! -L "$manifest" ] || { echo NO_RECORD; return; }
    line=$(read_version_record "$manifest" "$name") || return 1
    read -r package receipt <<< "$line"
    [[ "$package" =~ ^[0-9a-f]{64}$ && "$receipt" =~ ^[0-9a-f]{64}$ ]] || { echo NO_RECORD; return; }
    verify_install_receipt "$dir" "$receipt" || { echo DRIFT; return; }
    if service_is_running "$name"; then
        if ! resolve_probe "$name" 2>/dev/null; then state=探针不可用
        elif [ "$mode" = process ]; then state=进程运行中
        elif probe_service "$mode" "$endpoint" "$HEALTH_TIMEOUT" 2>/dev/null; then state=探测通过
        else
            rc=$?
            if [ "$rc" = 2 ]; then state=探针不可用; else state=探测失败; fi
        fi
    else
        rc=$?
        if [ "$rc" = 1 ]; then state=已停止; fi
    fi
    versions=$(backup_versions "$root") || return 1
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        if verify_install_tree "$root/$id" "$name" && hash=$(calculate_file_hash "$root/$id/.deploy.files"); then
            history+=" $id:${hash:0:12}"
        else
            history+=" $id:无效"
        fi
    done <<< "$versions"
    [ ! -d "$lock/$name" ] && [ ! -d "$lock/.manifest" ] &&
        [ "$line" = "$(read_version_record "$manifest" "$name")" ] ||
        { echo BUSY; return; }
    printf 'VERSION %s %s %s %s\n' "$package" "$receipt" "$state" "${history:-无}"
}

read_remote_version() {
    local node=$1 service=$2 base='"$HOME/webapps"' backup="''"
    if [ "$DEPLOY_DIR_EXPLICIT" = true ]; then base=$(remote_directory_expression "$REMOTE_DEPLOY_BASE_DIR") || return 1; fi
    if [ -n "$REMOTE_CUSTOM_BACKUP_DIR" ]; then backup=$(remote_directory_expression "$REMOTE_CUSTOM_BACKUP_DIR") || return 1; fi
    {
        printf 'set -eo pipefail\nDEPLOY_BASE_DIR=%s\nCUSTOM_BACKUP_DIR=%s\n' "$base" "$backup"
        printf 'RUNTIME_BIN=%q\nHEALTH_URL=%q\nHEALTH_PORT=%q\nHEALTH_TIMEOUT=%q\n' "$RUNTIME_BIN" "$HEALTH_URL" "${HEALTH_PORT:-}" "$HEALTH_TIMEOUT"
        declare -f calculate_file_hash install_file_list verify_install_tree verify_install_receipt read_version_record \
            backup_versions service_is_running read_service_probe resolve_probe is_actuator_health probe_service inspect_service_version || return 1
        printf '%s\n' 'log_error(){ echo "无法读取部署信息" >&2; }' \
            'if command -v sha256sum >/dev/null; then HASH_CMD=sha256sum; elif command -v shasum >/dev/null; then HASH_CMD="shasum -a 256"; else exit 1; fi' \
            'FILE_HASH_CMD=$HASH_CMD'
        printf 'inspect_service_version %q\n' "$service"
    } | run_ssh "$node" 'exec bash -s'
}

compare_versions() {
    local node service report tag package receipt state history reference different count result=0
    local nodes=() services=()
    IFS=',' read -r -a nodes <<< "$REMOTES_STR"
    IFS=',' read -r -a services <<< "$SERVICE_NAMES"
    [ "${#nodes[@]}" -gt 0 ] || die '请指定远程主机'
    if [ "$DRY_RUN" = true ]; then printf '只读对账，不连接：%s 服务：%s\n' "$REMOTES_STR" "$SERVICE_NAMES"; return 0; fi
    check_command ssh
    for service in "${services[@]}"; do
        reference=""; different=false; count=0
        for node in "${nodes[@]}"; do
            if ! report=$(read_remote_version "$node" "$service"); then report=OFFLINE; fi
            case "$report" in
                NOT_INSTALLED) state=未部署 ;;
                NO_RECORD) state=无唯一发布记录 ;;
                BUSY) state=发布中，请稍后重试 ;;
                DRIFT) state=安装文件与记录不符 ;;
                VERSION\ *)
                    read -r tag package receipt state history <<< "$report"
                    if [[ "$package" =~ ^[0-9a-f]{64}$ && "$receipt" =~ ^[0-9a-f]{64}$ && "$report" != *$'\n'* ]]; then
                        printf '%s %s  包=%s  安装清单=%s  %s  备份(时间:清单)=%s\n' "$node" "$service" "${package:0:12}" "${receipt:0:12}" "$state" "$history"
                        [ -n "$reference" ] || reference="$package:$receipt"
                        count=$((count + 1))
                        [ "$reference" = "$package:$receipt" ] || different=true
                        case "$state" in 进程运行中|探测通过) ;; *) result=1 ;; esac
                        [[ "$history" != *:无效* ]] || result=1
                        continue
                    fi
                    state=返回格式异常 ;;
                *) state=连接或查询失败 ;;
            esac
            printf '%s %s  %s\n' "$node" "$service" "$state"
            result=1
        done
        if [ "$different" = true ]; then
            echo "$service：版本不一致"
            if [ "$result" = 0 ]; then result=2; fi
        elif [ "$count" -ne "${#nodes[@]}" ]; then
            printf '%s：对账不完整，已核实 %s/%s 台\n' "$service" "$count" "${#nodes[@]}"
        elif [ "$count" -gt 1 ]; then
            printf '%s：%s 台版本一致\n' "$service" "$count"
        fi
    done
    return "$result"
}

main() {
    parse_args "$@"
    [[ "$STARTUP_TIMEOUT" =~ ^[1-9][0-9]*$ && ${#STARTUP_TIMEOUT} -le 6 ]] || die '--wait 必须为正整数（最多六位）'
    [[ "$KEEP_BACKUPS" =~ ^[1-9][0-9]*$ && ${#KEEP_BACKUPS} -le 6 ]] || die '--keep-backups 至少保留 1 份备份（最多六位正整数）'
    if [ -n "$SERVICE_NAMES" ]; then
        [[ "$SERVICE_NAMES" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*(,[A-Za-z0-9_][A-Za-z0-9_.-]*)*$ ]] || die '服务名无效，请用逗号分隔完整名称，不要留空'
    fi
    [ -z "$BACKUP_VERSION" ] || [ "$ROLLBACK_ONLY" = true ] || die '--version 只能与 --rollback-only 一起使用'
    if [ "$LIST_BACKUPS" = true ] || [ "$ROLLBACK_ONLY" = true ]; then
        [ "$LIST_BACKUPS" != "$ROLLBACK_ONLY" ] || die '--list-backups 与 --rollback-only 不能同时使用'
        [[ "$SERVICE_NAMES" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || die '备份操作需要 -n 或 -s 指定一个合法服务名'
        [ -z "$REMOTES_STR" ] && [ "$ARTIFACT_INPUT" != true ] && [ "$CHECK_REMOTE" != true ] && [ "$PERFORM_ROLLBACK" != true ] ||
            die '备份操作请在目标机执行，不接受远程、部署包、远程检查或自动回滚选项'
    fi
    case "$DEPLOY_TMP_DIR" in
        '~/'*) REMOTE_TMP_ROOT=${DEPLOY_TMP_DIR#'~/'} ;;
        "$HOME/"*) REMOTE_TMP_ROOT=${DEPLOY_TMP_DIR#"$HOME/"} ;;
        /*) REMOTE_TMP_ROOT="$DEPLOY_TMP_DIR" ;;
        *) die '暂存根目录必须为 ~/子目录 或绝对路径' ;;
    esac
    [[ "$REMOTE_TMP_ROOT" =~ ^[A-Za-z0-9_./-]+$ && "$REMOTE_TMP_ROOT" != / && "/$REMOTE_TMP_ROOT/" != */../* && "/$REMOTE_TMP_ROOT/" != */./* ]] || die '暂存根目录无效'
    if [ "$ARTIFACT_INPUT" = true ] && { [ "$FORCE_BUILD" = true ] || [ -n "$DEPLOY_BUILDER" ]; }; then
        die '使用已有部署包时不能指定 --builder 或 --force-build'
    fi
    validate_remote_health || return 1
    CURRENT_DIR=$(cd "$CURRENT_DIR" && pwd -P) || die '项目目录不存在'
    PROJECT_NAME="${PROJECT_NAME:-$(basename "$CURRENT_DIR")}"
    if [ "$IS_REMOTE_EXECUTION" != true ] && [ "$ARTIFACT_INPUT" != true ]; then
        GZ_FILE_DIR="$CURRENT_DIR"
    elif [ -n "$JAR_FILE" ]; then
        GZ_FILE_DIR=$(dirname "$JAR_FILE")
    fi
    BUILD_FILE="$CURRENT_DIR/package.sh"
    DEPENDENCY_FILE="$CURRENT_DIR/.service-order.conf"
    if [ "$IS_REMOTE_EXECUTION" != true ] && [ -n "$REMOTES_STR" ]; then
        normalize_remotes "$REMOTES_STR"
    fi
    if [ -n "$REMOTES_STR" ]; then
        REMOTE_DEPLOY_BASE_DIR=$(validate_remote_directory_input "$DEPLOY_BASE_DIR") || return 1
        if [ -n "$CUSTOM_BACKUP_DIR" ]; then REMOTE_CUSTOM_BACKUP_DIR=$(validate_remote_directory_input "$CUSTOM_BACKUP_DIR") || return 1; fi
    fi
    if [ "$COMPARE_VERSIONS" = true ]; then
        [ -n "$SERVICE_NAMES" ] && [ -n "$REMOTES_STR" ] && [ "$LOCAL_DEPLOY_REQUESTED" != true ] && [ "$IS_REMOTE_EXECUTION" != true ] ||
            die '--compare-versions 需要指定服务和远程主机，不接受本机发布'
        [ "$CHECK_REMOTE" = false ] && [ "$LIST_BACKUPS" = false ] && [ "$ROLLBACK_ONLY" = false ] && [ "$PERFORM_ROLLBACK" = false ] &&
        [ "$ARTIFACT_INPUT" = false ] && [ "$FORCE_BUILD" = false ] && [ "$FORCE_DEPLOYMENT" = false ] && [ -z "$PROBE_SERVICE" ] ||
            die '--compare-versions 不能与发布、回滚或其他检查操作混用'
        [ -z "$REMOTE_HEALTH_PORT" ] || die '请按服务指定 --health-url 或 --health-port，不使用节点发布探针'
        [[ "$HEALTH_TIMEOUT" =~ ^[1-9][0-9]{0,5}$ ]] || die '健康检查超时无效'
        if [[ "$SERVICE_NAMES" == *,* ]]; then
            [[ -z "$HEALTH_PORT" && ( -z "$HEALTH_URL" || "$HEALTH_URL" == *'{service}'* ) ]] || die '多服务请使用 {service} 或各自的就绪配置'
        fi
        [ -z "$HEALTH_PORT" ] || [ -z "$HEALTH_URL" ] || die '不能同时指定健康端口和 URL'
        # 非零是对账结论，不触发全局 ERR 陷阱输出脚本内部行号。
        compare_versions || exit $?
        return 0
    fi
    if [ "$CHECK_REMOTE" = true ]; then
        if [ "$ARTIFACT_INPUT" = true ] || [ "$FORCE_BUILD" = true ] || [ "$FORCE_DEPLOYMENT" = true ] || [ "$ROLLBACK_ONLY" = true ] || [ -n "$PROBE_SERVICE" ]; then
            die '--check-remote 只做检查，不可同时指定部署包、强制构建、强制发布或回滚操作'
        fi
        check_remote_hosts
        return $?
    fi
    if [ "$IS_REMOTE_EXECUTION" = true ] || [ "$LOCAL_DEPLOY_REQUESTED" = true ] || [ -z "$REMOTES_STR" ]; then
        DEPLOY_BASE_DIR=$(validate_deploy_directory "$DEPLOY_BASE_DIR") || return 1
        if [ -n "$CUSTOM_BACKUP_DIR" ]; then CUSTOM_BACKUP_DIR=$(validate_deploy_directory "$CUSTOM_BACKUP_DIR") || return 1; fi
    fi
    if [ "$LIST_BACKUPS" = true ]; then list_service_backups "$SERVICE_NAMES"; return $?; fi
    GZ_FILE_DIR=$(validate_deploy_directory "$GZ_FILE_DIR") || return 1
    REMOTE_MANIFEST_PATH="${DEPLOY_BASE_DIR}/.deploy.manifest"
    [[ "$HEALTH_TIMEOUT" =~ ^[1-9][0-9]*$ && ${#HEALTH_TIMEOUT} -le 6 ]] || die '--health-timeout 必须为正整数（最多六位）'
    if [ -n "${HEALTH_PORT:-}" ] && [[ "$SERVICE_NAMES" == *,* ]]; then die "同时部署多个应用时，请分别设置各自的 READY_PORT"; fi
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
    if [ "$ROLLBACK_ONLY" = true ] && [ "$DRY_RUN" = true ]; then
        printf '手动回滚: %s，备份版本: %s，部署目录: %s\n' "$SERVICE_NAMES" "${BACKUP_VERSION:-最新}" "$DEPLOY_BASE_DIR"
        return 0
    fi
    if [ "$DRY_RUN" = true ]; then
        local preview_rows
        preview_rows=$(discover_service_rows) || return 1
        select_deployment_services "$preview_rows" || return 1
        if [ "$IS_DEV_MODE" = true ] && ! should_backup_service; then printf '开发策略: 不备份，不自动回滚\n'; fi
        if [ "$ARTIFACT_INPUT" = true ] || [ "$IS_REMOTE_EXECUTION" = true ]; then
            printf '构建: 使用已有部署包或备份\n'
            if [ "$ARTIFACT_INPUT" = true ] && [ -z "$REMOTES_STR" ]; then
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
            printf '部署计划: 构建后按部署包、配置、安装文件及健康状态决定各服务是否更新。\n'
        fi
        local preview_path="$GZ_FILE_DIR"
        if [ "$ARTIFACT_INPUT" != true ]; then preview_path="各模块构建输出目录（自动发现）"; fi
        [ -z "$REMOTES_STR" ] || printf '远程暂存根目录: %s\n' "$DEPLOY_TMP_DIR"
        printf '项目: %s\n环境: %s\n部署包目录: %s\n部署目录: %s\n服务: %s\n目标: %s\n手动回滚: %s\n' "$CURRENT_DIR" "$MAVEN_PROFILE" "$preview_path" "$DEPLOY_BASE_DIR" "${ORDERED_SERVICE_LIST:-自动发现}" "${REMOTES_STR:-本机}" "$ROLLBACK_ONLY"
        return 0
    fi
    if [ "$IS_REMOTE_EXECUTION" = true ] || [ "$LOCAL_DEPLOY_REQUESTED" = true ] || [ -z "$REMOTES_STR" ]; then
        check_command ps
        if ! ps -axo command= >/dev/null 2>&1 || ! ps -p "$$" -o command= -o stat= >/dev/null 2>&1; then
            die 'ps 不支持所需的进程查询参数；Linux 极简镜像请先安装 procps（Alpine: procps-ng）'
        fi
    fi
    if [ "$ROLLBACK_ONLY" = true ]; then
        check_command rsync awk cmp find sort ps "${HASH_CMD%% *}"
        # 从留存备份重建整个部署目录时，锁目录的父路径可能已经不存在。
        mkdir -p "$DEPLOY_BASE_DIR" || return 1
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
    check_command tar rsync grep awk sed cmp "${HASH_CMD%% *}"
    if [ -n "$PROBE_SERVICE" ]; then
        [ "$IS_REMOTE_EXECUTION" = true ] || die '此参数仅供远端部署脚本使用'
        probe_transfer "$PROBE_SERVICE" "$PROBE_LEAF" "$PROBE_HASH"
        return $?
    fi
    # 避免第一台更新后才发现后续节点环境不满足条件。容错发布仍按原策略逐台处理。
    if [ "$IS_REMOTE_EXECUTION" != true ] && [ -n "$REMOTES_STR" ]; then
        check_command ssh
        if [ "$FAIL_FAST" = true ] && [[ "$REMOTES_STR" == *,* ]]; then
            check_remote_hosts || { log_error '远端预检未通过，本批未执行发布'; return 1; }
        fi
    fi
    update_remote_branch_namespace || return 1
    [ -d "$GZ_FILE_DIR" ] || die '未找到部署包目录'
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
        log_info "准备部署: ${ORDERED_SERVICE_LIST}（构建和部署准备 $((SECONDS-build_begin))s）"
        if [ "$ARTIFACT_INPUT" = true ] && [ -z "$JAR_FILE" ]; then verify_package_checksums || return 1; fi
        if [ "$LOCAL_DEPLOY_REQUESTED" = true ] || [ -z "$REMOTES_STR" ]; then
            log_debug "本机(localhost)部署开始"
            if ! execute_deployment_plan "$ORDERED_SERVICE_LIST"; then
                overall_status=1
                [ "$FAIL_FAST" = true ] && exit 1
            fi
            log_debug "本机(localhost)部署完成"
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
        if [ -n "$REMOTES_STR" ]; then
            log_info "所有任务结束，总计耗时 $(format_duration_ms "$total_elapsed_ms")"
        fi
        return "$overall_status"
    fi
}
# 只在选择蓝绿发布时读取策略。独立进程避免其变量、函数或退出处理覆盖本脚本。
dispatch_blue_green() {
    local strategy="${DEPLOY_STRATEGY_DIR:-$SCRIPT_DIR}/blue-green.sh" preview=false
    [ -f "$strategy" ] && [ -r "$strategy" ] || die '未找到 blue-green.sh，请用 DEPLOY_STRATEGY_DIR 指定策略目录；未执行普通部署'
    if [ "${1:-}" = --dry-run ]; then preview=true; shift; fi
    local action=${1:-help} color plan arg
    if [ "$#" -gt 0 ]; then shift; fi
    local flags=() node_args=()
    if [ "$preview" = true ]; then flags+=(--dry-run); fi
    case "$action" in
        deploy)
            [ "$#" -ge 1 ] || die '请指定发布到 blue 或 green'
            color=$1; shift
            # 一行一个参数，禁止 eval；策略失败时不可退回普通部署。
            plan=$(bash -- "$strategy" "${flags[@]}" resolve "$color" "$@") || return $?
            [ -n "$plan" ] || die '蓝绿策略没有返回目标节点'
            while IFS= read -r arg; do node_args+=("$arg"); done <<< "$plan"
            [[ "${node_args[0]}" == --remotes && ${#node_args[@]} -ge 13 ]] || die '蓝绿脚本没有返回完整的部署参数'
            main "${node_args[@]}" "$@" ;;
        prepare|status|switch|help|-h|--help)
            bash -- "$strategy" "${flags[@]}" "$action" "$@" ;;
        *) die "未知蓝绿操作：$action，请使用 ./deploy.sh blue-green --help" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        blue-green) shift; dispatch_blue_green "$@" ;;
        canary) die '暂不支持灰度发布，未执行部署' ;;
        --dry-run)
            case "${2:-}" in
                blue-green) shift 2; dispatch_blue_green --dry-run "$@" ;;
                canary) die '暂不支持灰度发布，未执行部署' ;;
                *) main "$@" ;;
            esac ;;
        *) main "$@" ;;
    esac
fi
