#!/usr/bin/env bash

# 只读检测：不执行安装逻辑，不启动服务。
if [ "${1:-}" = --check ]; then
    root="${2:-$HOME/jenkins}"
    marker=""
    for file in "$root"/jenkins.war "$root"/*/jenkins.war; do
        if { [ -f "$file" ] && [ -s "$file" ]; } || [ -d "$file/Contents/MacOS" ]; then marker="$file"; break; fi
    done
    if [ -z "$marker" ]; then echo "未检测到安装 | 不适用"; exit 1; fi
    state="无法确认"
    if output=$(ps -ww -A -o comm= -o args= 2>/dev/null); then
        if printf '%s\n' "$output" | awk '$1 ~ /(^|\/)java$/ && index($0,"jenkins.war") {ok=1} END {exit !ok}'; then
            state="已启动（主机进程）"
        else
            state="未启动"
        fi
    fi
    printf '已安装：%s | %s\n' "$marker" "$state"
    exit 0
fi
###############################################################################
# Jenkins 安装脚本
# 支持 Docker 模式和主机模式，支持 macOS 和 Linux
# 功能：安装、卸载、升级、状态检查、重启、用户管理
###############################################################################

set -euo pipefail
JENKINS_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# 安装器可独立复制；路径保护仅根据当前文件和目标路径识别源码目录。
jenkins_real_path() {
    local path="$1" parent leaf
    path="${path/#\~/$HOME}"
    [[ "$path" == /* ]] || path="$PWD/$path"
    if [[ -d "$path" ]]; then (cd "$path" && pwd -P); return; fi
    parent=$(jenkins_real_path "$(dirname "$path")") || return 1
    leaf=$(basename "$path")
    case "$leaf" in .) printf '%s\n' "$parent" ;; ..) dirname "$parent" ;; *) printf '%s/%s\n' "${parent%/}" "$leaf" ;; esac
}
ops_external_dir() {
    local target home probe
    [[ -n "${1:-}" ]] || { echo '目录不能为空' >&2; return 1; }
    target=$(jenkins_real_path "$1") || return 1
    home=$(jenkins_real_path "$HOME") || return 1
    [[ "$target" != / && "$target" != "$home" ]] || { echo '拒绝使用根目录或用户主目录' >&2; return 1; }
    case "$JENKINS_SCRIPT_DIR/" in "$target/"*) echo '目标包含安装脚本源码，拒绝覆盖或删除' >&2; return 1 ;; esac
    # 部分机器把 AGENTS.md 与 ai/ 放在 $HOME 下，此时 $HOME 只是用户主目录、
    # 不是运维仓库根；逐层探测时排除 $HOME（与 sonarqube/rocketmq 的目录保护一致）。
    for probe in "$JENKINS_SCRIPT_DIR" "$target"; do
        while [[ "$probe" != / ]]; do
            if [[ "$probe" != "$home" && -f "$probe/AGENTS.md" && -f "$probe/ai/ai-hub.sh" ]]; then
                case "$target/" in "$probe/"*) echo '拒绝将运行数据写入运维源码目录' >&2; return 1 ;; esac
                case "$probe/" in "$target/"*) echo '目标包含运维源码目录，拒绝操作' >&2; return 1 ;; esac
            fi
            probe=$(dirname "$probe")
        done
    done
    [[ ! -e "$target" || -d "$target" ]] || { echo '目标不是目录' >&2; return 1; }
    [[ ! -L "$target" ]] || { echo '目标包含无法解析的软链接' >&2; return 1; }
    printf '%s\n' "$target"
}

# 颜色定义
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly CYAN='\033[0;36m'
readonly NC='\033[0m'

info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
ok()    { echo -e "${GREEN}[INFO]${NC} $*"; }

confirm_action() {
    local msg="$1"
    read -r -p "  ${msg} [y/N]: " _ans
    [[ "${_ans}" =~ ^[Yy]$ ]]
}

# 常量
JENKINS_VERSION="${JENKINS_VERSION:-}"
DEFAULT_INSTALL_DIR="$HOME/jenkins"
DEFAULT_DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
DEFAULT_HTTP_PORT=8080
DEFAULT_AGENT_PORT=50000
DEFAULT_HTTP_LISTEN_ADDRESS="${JENKINS_LISTEN_ADDRESS:-0.0.0.0}"
DEFAULT_JENKINS_USER="${JENKINS_USER:-jenkins}"
MIN_JAVA_VERSION=17

# 全局变量
INSTALL_DIR="$DEFAULT_INSTALL_DIR"
DOWNLOAD_DIR="$DEFAULT_DOWNLOAD_DIR"
HTTP_PORT="$DEFAULT_HTTP_PORT"
AGENT_PORT="$DEFAULT_AGENT_PORT"
HTTP_LISTEN_ADDRESS="$DEFAULT_HTTP_LISTEN_ADDRESS"
INSTALL_MODE="auto"   # auto|docker|host
JENKINS_USER="$DEFAULT_JENKINS_USER"
UNINSTALL_MODE=false
PURGE_MODE=false
BACKUP_MODE=false
DRY_RUN=false
AUTO_START=false
AUTO_INSTALL=false
STATUS_MODE=false
RESTART_MODE=false
UPGRADE_MODE=false
FIX_PERMISSIONS=false
CREATE_USER=false
RESET_PASSWORD_MODE=false
RESET_PASSWORD_VALUE=""
START_MODE=false
STOP_MODE=false
LAST_BACKUP_DIR=""

# 帮助
show_usage() {
    cat <<EOF
Jenkins 安装脚本

用法: $0 [选项]

安装选项:
    -h, --help                  显示此帮助
    -d, --dir DIR               安装目录 (默认: ~/jenkins)
    -w, --download-dir DIR      下载目录 (默认: ~/Downloads)
    -p, --port PORT             HTTP 端口 (默认: 8080)
    -b, --bind ADDRESS          HTTP 监听地址 (默认: $HTTP_LISTEN_ADDRESS)
    -a, --agent-port PORT      Agent 端口 (默认: 50000)
    -m, --mode MODE             安装模式: auto|docker|host (默认: auto)
    -u, --user USER             Jenkins 运行用户 (默认: $JENKINS_USER)
    --create-user               创建 Jenkins 用户（如果不存在）
    --reset-password [PASSWORD] 重置管理员密码（可指定密码，回车随机生成）
    --fix-permissions           修复安装目录权限
    --auto-start                安装完成后自动启动
    --install-service           检查或注册 Linux 用户服务，保留已有配置
    --auto                      非交互模式（自动解决端口冲突）
    --dry-run                   试运行

管理命令:
    --status                    显示 Jenkins 状态
    --restart                   重启 Jenkins
    --start                     启动 Jenkins
    --stop                      停止 Jenkins
    --upgrade                   升级 Jenkins 到新版本
    --version VERSION   指定安装/升级版本 (默认: $JENKINS_VERSION)
    --uninstall                 卸载 Jenkins
    --purge                     卸载时同时删除当前实例的数据目录或 Compose 数据卷
    --backup                    卸载前备份

环境变量:
    JENKINS_VERSION            Jenkins 版本 (默认: $JENKINS_VERSION)
    DOWNLOAD_DIR               下载目录
    JENKINS_LISTEN_ADDRESS     HTTP 监听地址 (默认: $HTTP_LISTEN_ADDRESS)
    JENKINS_USER               Jenkins 运行用户 (默认: $JENKINS_USER)

示例:
    $0                          # 自动模式安装
    $0 --mode docker            # 强制 Docker 模式
    $0 --port 8090             # 指定 HTTP 端口
    $0 --user myjenkins        # 使用指定用户运行
    $0 --create-user           # 创建 jenkins 用户
    $0 --fix-permissions       # 修复权限
    $0 --status                # 查看状态
    $0 --restart               # 重启
    $0 --upgrade               # 升级
    $0 --upgrade --version 2.555.3 --port 8081
    $0 --uninstall --backup    # 卸载并备份
EOF
}

# 参数解析
# 检测最新 LTS 版本（从 get.jenkins.io latest 重定向提取版本号）
get_latest_version() {
    local location
    location=$(curl -sI --max-time 15 "https://get.jenkins.io/war-stable/latest/jenkins.war" 2>/dev/null \
        | grep -i '^Location:' | sed 's/[Ll]ocation: //' | tr -d '\r' || true)
    if [[ -n "$location" ]]; then
        # 从 URL 提取版本号：https://.../war-stable/2.580.3/jenkins.war
        local version
        version=$(echo "$location" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
        if [[ -n "$version" ]]; then
            echo "$version"
            return 0
        fi
    fi
    # 回退：已知最新稳定版
    echo "2.580.3"
    return 0
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) show_usage; exit 0 ;;
            -d|--dir)
                INSTALL_DIR="${2/#\~/$HOME}"
                shift 2 ;;
            -w|--download-dir)
                DOWNLOAD_DIR="${2/#\~/$HOME}"
                shift 2 ;;
            -p|--port)
                HTTP_PORT="$2"
                shift 2 ;;
            -b|--bind)
                HTTP_LISTEN_ADDRESS="$2"
                shift 2 ;;
            -a|--agent-port)
                AGENT_PORT="$2"
                shift 2 ;;
            -m|--mode)
                INSTALL_MODE="$2"
                shift 2 ;;
            -u|--user)
                JENKINS_USER="$2"
                shift 2 ;;
            --create-user) CREATE_USER=true; shift ;;
            --reset-password)
                RESET_PASSWORD_MODE=true
                if [[ -n "${2:-}" && "$2" != -* ]]; then
                    RESET_PASSWORD_VALUE="$2"
                    shift
                fi
                shift ;;
            --reset-password=*) RESET_PASSWORD_MODE=true; RESET_PASSWORD_VALUE="${1#*=}"; shift ;;
            --fix-permissions) FIX_PERMISSIONS=true; shift ;;
            --install-service) SERVICE_ONLY=true; shift ;;
            --auto-start) AUTO_START=true; shift ;;
            --auto) AUTO_INSTALL=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --status) STATUS_MODE=true; shift ;;
            --restart) RESTART_MODE=true; shift ;;
            --start) START_MODE=true; shift ;;
            --stop) STOP_MODE=true; shift ;;
            --upgrade) UPGRADE_MODE=true; shift ;;
            --version)
                [[ -n "${2:-}" ]] || { error "--version 需要版本号"; exit 1; }
                JENKINS_VERSION="$2"
                shift 2 ;;
            --version=*) JENKINS_VERSION="${1#*=}"; shift ;;
            --uninstall) UNINSTALL_MODE=true; shift ;;
            --purge) PURGE_MODE=true; shift ;;
            --backup) BACKUP_MODE=true; shift ;;
            *) error "未知选项: $1"; show_usage; exit 1 ;;
        esac
    done
}

# Docker 检测
docker_available() {
    command -v docker &>/dev/null && docker info &>/dev/null
}

# Java 检测
get_java_version() {
    local java_cmd="${1:-java}"
    if ! command -v "$java_cmd" &>/dev/null; then
        echo "0"
        return 1
    fi
    
    local version_output
    version_output=$("$java_cmd" -version 2>&1 | head -1)
    
    # 解析版本号 (支持 "1.8.0_xxx" 和 "11.0.x" 和 "17.0.x" 格式)
    if echo "$version_output" | grep -q '"1\.[0-9]\.'; then
        # 旧格式: 1.8.0_xxx
        echo "$version_output" | sed -E 's/.*"1\.([0-9]+)\..*/\1/'
    else
        # 新格式: 11.0.x, 17.0.x
        echo "$version_output" | sed -E 's/.*"([0-9]+)\..*/\1/'
    fi
}

check_java_version() {
    local java_cmd="${1:-java}"
    local version
    version=$(get_java_version "$java_cmd")
    
    if [[ "$version" -lt "$MIN_JAVA_VERSION" ]]; then
        error "Java 版本过低: $version (需要 $MIN_JAVA_VERSION+)"
        return 1
    fi
    
    ok "Java 版本: $version"
    return 0
}

find_java_cmd() {
    local candidates=(
        "/opt/homebrew/opt/openjdk@21/bin/java"
        "/usr/local/opt/openjdk@21/bin/java"
        "/opt/homebrew/opt/openjdk@17/bin/java"
        "/usr/local/opt/openjdk@17/bin/java"
        "/opt/homebrew/bin/java"
        "/usr/local/bin/java"
        "java"
    )
    
    for candidate in "${candidates[@]}"; do
        if [[ -x "$candidate" ]] || command -v "$candidate" &>/dev/null; then
            if check_java_version "$candidate" &>/dev/null; then
                echo "$candidate"
                return 0
            fi
        fi
    done
    
    return 1
}

# 用户管理
user_exists() {
    local user="$1"
    id "$user" &>/dev/null
}

group_exists() {
    local group="$1"
    getent group "$group" &>/dev/null
}

create_jenkins_user() {
    local user="$1"
    local group="$user"
    
    if user_exists "$user"; then
        info "用户 $user 已存在"
        return 0
    fi
    
    if [[ "$DRY_RUN" == true ]]; then
        info "[Dry-run] 将创建用户: $user"
        return 0
    fi
    
    info "创建 Jenkins 用户: $user"
    
    # 创建组（如果不存在）
    if ! group_exists "$group"; then
        if [[ "$(uname -s)" == "Darwin" ]]; then
            # macOS
            sudo dscl . -create "/Groups/$group"
            sudo dscl . -create "/Groups/$group" PrimaryGroupID 0
        else
            # Linux
            sudo groupadd "$group"
        fi
    fi
    
    # 创建用户
    if [[ "$(uname -s)" == "Darwin" ]]; then
        # macOS
        local max_uid
        max_uid=$(dscl . -list /Users UniqueID | awk '{print $2}' | sort -n | tail -1)
        local new_uid=$((max_uid + 1))
        
        sudo dscl . -create "/Users/$user"
        sudo dscl . -create "/Users/$user" UniqueID "$new_uid"
        sudo dscl . -create "/Users/$user" PrimaryGroupID "$(dscl . -read "/Groups/$group" PrimaryGroupID | awk '{print $2}')"
        sudo dscl . -create "/Users/$user" UserShell /bin/bash
        sudo dscl . -create "/Users/$user" RealName "Jenkins CI"
        sudo dscl . -create "/Users/$user" NFSHomeDirectory "/Users/$user"
        
        # 创建 home 目录
        sudo createhomedir -c -u "$user" 2>/dev/null || sudo mkdir -p "/Users/$user"
        sudo chown "$user:$group" "/Users/$user"
    else
        # Linux
        sudo useradd -r -m -s /bin/bash -g "$group" "$user"
    fi
    
    ok "用户 $user 创建完成"
}

fix_permissions() {
    local dir="$1"
    local user="$2"
    local group="$user"
    
    if [[ ! -d "$dir" ]]; then
        warn "目录不存在: $dir"
        return 1
    fi
    
    if [[ "$DRY_RUN" == true ]]; then
        info "[Dry-run] 将修复权限: $dir -> $user:$group"
        return 0
    fi
    
    info "修复权限: $dir -> $user:$group"
    
    if [[ "$(uname -s)" == "Darwin" ]]; then
        sudo chown -R "$user:$group" "$dir"
    else
        sudo chown -R "$user:$group" "$dir"
    fi
    
    # 确保目录可执行
    sudo chmod -R u+rwX,g+rwX,o+rX "$dir"
    
    ok "权限修复完成"
}

#                      端口占用检测

# 检测端口是否被占用（兼容 Linux + macOS）
port_in_use() {
    local port="$1"
    if [[ "$(uname -s)" == "Darwin" ]]; then
        # macOS: lsof 最可靠（当前用户的进程无需 sudo）
        lsof -iTCP:"$port" -sTCP:LISTEN -n -P &>/dev/null && return 0
        return 1
    else
        # Linux: 优先 ss（无需权限），fallback lsof → netstat
        if command -v ss &>/dev/null; then
            ss -tlnp 2>/dev/null | grep -q ":${port} " && return 0
        elif command -v lsof &>/dev/null; then
            lsof -iTCP:"$port" -sTCP:LISTEN -n -P &>/dev/null && return 0
        elif command -v netstat &>/dev/null; then
            netstat -tlnp 2>/dev/null | grep -q ":${port} " && return 0
        fi
        return 1
    fi
}

# 获取占用端口的进程信息  每行输出: PID|COMMAND_LINE
get_port_owners() {
    local port="$1" pids="" pid="" cmdline=""
    if [[ "$(uname -s)" == "Darwin" ]]; then
        pids=$(lsof -iTCP:"$port" -sTCP:LISTEN -n -P -t 2>/dev/null | sort -u)
    else
        if command -v ss &>/dev/null; then
            pids=$(ss -tlnp 2>/dev/null | awk -v p=":${port} " '$0 ~ p {while (match($0,/pid=([0-9]+)/)) {print substr($0,RSTART+4,RLENGTH-4); $0=substr($0,RSTART+RLENGTH)}}' | sort -u)
        fi
        if [[ -z "$pids" ]] && command -v lsof &>/dev/null; then
            pids=$(lsof -iTCP:"$port" -sTCP:LISTEN -n -P -t 2>/dev/null | sort -u)
        fi
    fi

    [[ -z "$pids" ]] && return 0
    while IFS= read -r pid; do
        [[ -z "$pid" ]] && continue
        if [[ "$(uname -s)" == "Darwin" ]]; then
            cmdline=$(ps -p "$pid" -o command= 2>/dev/null || echo "")
        elif [[ -r "/proc/$pid/cmdline" ]]; then
            cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || echo "")
        else
            cmdline=$(ps -p "$pid" -o command= 2>/dev/null || echo "")
        fi
        echo "${pid}|${cmdline}"
    done <<< "$pids"
}

# 获取占用端口的第一个进程信息（兼容旧调用）
get_port_owner() {
    get_port_owners "$1" | head -1
}

port_has_jenkins_docker_binding() {
    local port="$1" container
    docker_available || return 1
    container=$(jenkins_container_id) || return 1
    [ -n "$container" ] || return 1
    docker inspect "$container" --format='{{range .NetworkSettings.Ports}}{{range .}}{{println .HostPort}}{{end}}{{end}}' 2>/dev/null | grep -Fxq "$port"
}

owner_is_jenkins() {
    local port="$1" cmdline="$2"

    # 主机模式: 进程命令行包含 jenkins
    if echo "$cmdline" | grep -qi "jenkins"; then
        return 0
    fi

    # Docker 模式: Docker 代理进程占用，且 jenkins 容器绑定了该端口
    if echo "$cmdline" | grep -Eqi "docker|com\.docker" && port_has_jenkins_docker_binding "$port"; then
        return 0
    fi

    return 1
}

port_only_has_jenkins_owners() {
    local port="$1" owners="$2" line pid cmdline
    [[ -z "$owners" ]] && return 1

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        pid="${line%%|*}"
        cmdline="${line#*|}"
        if ! owner_is_jenkins "$port" "$cmdline"; then
            return 1
        fi
    done <<< "$owners"

    return 0
}

print_port_owners() {
    local owners="$1" line pid cmdline short_cmd
    if [[ -z "$owners" ]]; then
        warn "  无法获取进程详情"
        return
    fi

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        pid="${line%%|*}"
        cmdline="${line#*|}"
        short_cmd=$(echo "$cmdline" | cut -c1-100)
        warn "  PID: ${pid}  进程: ${short_cmd}"
    done <<< "$owners"
}

get_pid_port_endpoints() {
    local pid="$1" port="$2"
    if command -v lsof &>/dev/null; then
        lsof -nP -a -p "$pid" -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $9}' | sort -u
    elif command -v ss &>/dev/null; then
        ss -tlnp 2>/dev/null | awk -v pid="$pid" -v p=":${port}" '$0 ~ "pid=" pid && $4 ~ p "$" {print $4}' | sort -u
    fi
}

print_port_owners_with_endpoints() {
    local port="$1" owners="$2" line pid cmdline short_cmd endpoints endpoint label
    if [[ -z "$owners" ]]; then
        warn "  无法获取进程详情"
        return
    fi

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        pid="${line%%|*}"
        cmdline="${line#*|}"
        short_cmd=$(echo "$cmdline" | cut -c1-100)
        endpoints=$(get_pid_port_endpoints "$pid" "$port")

        if [[ -z "$endpoints" ]]; then
            warn "  PID: ${pid}  监听: :${port}  进程: ${short_cmd}"
            continue
        fi

        while IFS= read -r endpoint; do
            [[ -z "$endpoint" ]] && continue
            label=$(endpoint_scope "$endpoint")
            warn "  PID: ${pid}  监听: ${endpoint} (${label})  进程: ${short_cmd}"
        done <<< "$endpoints"
    done <<< "$owners"
}

endpoint_to_url() {
    local endpoint="$1" host port
    host="${endpoint%:*}"
    port="${endpoint##*:}"

    case "$host" in
        "*"|"0.0.0.0"|"::"|"[::]")
            host="127.0.0.1"
            ;;
    esac

    echo "http://${host}:${port}"
}

listen_url() {
    local bind="$1" port="$2" host
    host="$bind"
    case "$host" in
        "*"|"0.0.0.0"|"::"|"[::]")
            host="127.0.0.1"
            ;;
    esac
    echo "http://${host}:${port}"
}

endpoint_scope() {
    local endpoint="$1" host
    host="${endpoint%:*}"

    case "$host" in
        "127.0.0.1"|"::1"|"[::1]"|"localhost")
            echo "仅本机访问"
            ;;
        "*"|"0.0.0.0"|"::"|"[::]")
            echo "本机和局域网可访问"
            ;;
        *)
            echo "绑定到 ${host}"
            ;;
    esac
}

get_process_cmdline() {
    local pid="$1"
    if [[ "$(uname -s)" == "Darwin" ]]; then
        ps -p "$pid" -o command= 2>/dev/null || echo ""
    elif [[ -r "/proc/$pid/cmdline" ]]; then
        tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || echo ""
    else
        ps -p "$pid" -o command= 2>/dev/null || echo ""
    fi
}

find_existing_jenkins_war() {
    local pids pid cmdline token candidate
    pids=$(pgrep -f "jenkins.war" 2>/dev/null | sort -u || true)
    while IFS= read -r pid; do
        [[ -z "$pid" ]] && continue
        cmdline=$(get_process_cmdline "$pid")
        for token in $cmdline; do
            if [[ "$token" == *jenkins.war && -f "$token" ]]; then
                echo "$token"
                return 0
            fi
        done
    done <<< "$pids"

    for candidate in \
        "$INSTALL_DIR/jenkins.war" \
        "/opt/homebrew/opt/jenkins-lts/libexec/jenkins.war" \
        "/usr/local/opt/jenkins-lts/libexec/jenkins.war" \
        "/opt/homebrew/opt/jenkins/libexec/jenkins.war" \
        "/usr/local/opt/jenkins/libexec/jenkins.war"; do
        if [[ -f "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done
}

find_existing_java_cmd() {
    local pids pid cmdline java_cmd candidate
    pids=$(pgrep -f "jenkins.war" 2>/dev/null | sort -u || true)
    while IFS= read -r pid; do
        [[ -z "$pid" ]] && continue
        cmdline=$(get_process_cmdline "$pid")
        java_cmd="${cmdline%% *}"
        if [[ -x "$java_cmd" ]]; then
            echo "$java_cmd"
            return 0
        fi
    done <<< "$pids"

    # 查找符合版本要求的 Java
    if java_cmd=$(find_java_cmd); then
        echo "$java_cmd"
        return 0
    fi

    echo "java"
}

stop_homebrew_jenkins_launch_agent() {
    [[ "$(uname -s)" == "Darwin" ]] || return 0

    local uid launch_dir plist
    uid="$(id -u)"
    launch_dir="$HOME/Library/LaunchAgents"
    for plist in \
        "$launch_dir/homebrew.mxcl.jenkins-lts.plist" \
        "$launch_dir/homebrew.mxcl.jenkins.plist"; do
        if [[ -f "$plist" ]]; then
            launchctl bootout "gui/${uid}" "$plist" 2>/dev/null || true
        fi
    done

    launchctl remove homebrew.mxcl.jenkins-lts 2>/dev/null || true
    launchctl remove homebrew.mxcl.jenkins 2>/dev/null || true
}

# 输出正在运行的 Jenkins 监听地址。每行: PID|ENDPOINT|COMMAND_LINE
get_running_jenkins_listeners() {
    local pids pid cmdline endpoints endpoint
    pids=$(pgrep -f "jenkins.war" 2>/dev/null | sort -u || true)
    [[ -z "$pids" ]] && return 0

    while IFS= read -r pid; do
        [[ -z "$pid" ]] && continue
        cmdline=$(get_process_cmdline "$pid")
        echo "$cmdline" | grep -qi "jenkins\.war" || continue

        endpoints=""
        if command -v lsof &>/dev/null; then
            endpoints=$(lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $9}' | sort -u)
        elif command -v ss &>/dev/null; then
            endpoints=$(ss -tlnp 2>/dev/null | awk -v pid="$pid" '$0 ~ "pid=" pid {print $4}' | sort -u)
        fi

        while IFS= read -r endpoint; do
            [[ -z "$endpoint" ]] && continue
            echo "${pid}|${endpoint}|${cmdline}"
        done <<< "$endpoints"
    done <<< "$pids"
}

print_jenkins_status() {
    local listeners line pid endpoint cmdline short_cmd url scope found=false
    listeners=$(get_running_jenkins_listeners)

    if [[ -z "$listeners" ]]; then
        info "Jenkins 当前未运行"
        return 1
    fi

    info "检测到 Jenkins 已运行:"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        found=true
        IFS='|' read -r pid endpoint cmdline <<< "$line"
        short_cmd=$(echo "$cmdline" | cut -c1-100)
        url=$(endpoint_to_url "$endpoint")
        scope=$(endpoint_scope "$endpoint")
        info "  PID: ${pid}  监听: ${endpoint}  访问: ${url} (${scope})"
        info "  进程: ${short_cmd}"
    done <<< "$listeners"

    [[ "$found" == true ]]
}

jenkins_has_port_listener() {
    local port="$1" listeners line endpoint _pid _cmdline
    listeners=$(get_running_jenkins_listeners)
    [[ -z "$listeners" ]] && return 1

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        IFS='|' read -r _pid endpoint _cmdline <<< "$line"
        if [[ "${endpoint##*:}" == "$port" ]]; then
            return 0
        fi
    done <<< "$listeners"

    return 1
}

jenkins_is_running() {
    [[ -n "$(get_running_jenkins_listeners)" ]]
}

get_jenkins_pids_on_port() {
    local port="$1" listeners line pid endpoint _cmdline
    listeners=$(get_running_jenkins_listeners)
    [[ -z "$listeners" ]] && return 0

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        IFS='|' read -r pid endpoint _cmdline <<< "$line"
        if [[ "${endpoint##*:}" == "$port" ]]; then
            echo "$pid"
        fi
    done <<< "$listeners" | sort -u
}

stop_jenkins_pids() {
    local pids="$1" pid
    [[ -z "$pids" ]] && return 0

    if [[ "$DRY_RUN" == true ]]; then
        info "[Dry-run] 将停止 Jenkins PID: $(echo "$pids" | tr '\n' ' ')"
        return 0
    fi

    stop_homebrew_jenkins_launch_agent

    while IFS= read -r pid; do
        [[ -z "$pid" ]] && continue
        info "停止 Jenkins PID ${pid}"
        kill "$pid" 2>/dev/null || true
    done <<< "$pids"

    sleep 2

    while IFS= read -r pid; do
        [[ -z "$pid" ]] && continue
        if kill -0 "$pid" 2>/dev/null; then
            warn "Jenkins PID ${pid} 未响应 SIGTERM，发送 SIGKILL..."
            kill -9 "$pid" 2>/dev/null || true
        fi
    done <<< "$pids"
}

stop_jenkins_on_port() {
    local port="$1" pids
    pids=$(get_jenkins_pids_on_port "$port")
    if [[ -z "$pids" ]]; then
        warn "未找到监听 ${port} 的 Jenkins 进程"
        return 0
    fi

    stop_jenkins_pids "$pids"
}

# 判断占用端口的进程是否为 Jenkins
is_jenkins_process() {
    local port="$1"
    local owner_info
    owner_info=$(get_port_owner "$port")
    [[ -z "$owner_info" ]] && return 1

    local cmdline="${owner_info#*|}"

    owner_is_jenkins "$port" "$cmdline"
}

# 查找指定端口之后的第一个空闲端口
find_free_port() {
    local port="$1"
    local try="$port"
    for ((i=0; i<20; i++)); do
        try=$((port + i))
        if ! port_in_use "$try"; then
            echo "$try"
            return 0
        fi
    done
    return 1
}

assign_alternate_port() {
    local port="$1" alt
    alt=$(find_free_port "$((port + 1))")
    if [[ -z "$alt" ]]; then
        error "无法找到空闲端口"
        return 1
    fi

    info "将使用端口 ${alt}"
    if [[ "$port" == "$HTTP_PORT" ]]; then
        HTTP_PORT="$alt"
    elif [[ "$port" == "$AGENT_PORT" ]]; then
        AGENT_PORT="$alt"
    fi
    return 0
}

stop_jenkins_and_assign_alternate_port() {
    local port="$1"
    assign_alternate_port "$port" || return 1
    stop_jenkins_on_port "$port"
    AUTO_START=true
    return 0
}

# ----------------------------------------------------------
# 处理端口冲突  参数: 端口号  用途描述
# 返回值: 0=继续  1=应跳过安装
# 副作用: 可能修改全局 HTTP_PORT / AGENT_PORT
# ----------------------------------------------------------
handle_port_conflict() {
    local port="$1"
    local desc="${2:-端口}"

    if ! port_in_use "$port"; then
        return 0
    fi

    # --- 端口被占用 ---
    local owner_infos
    owner_infos=$(get_port_owners "$port")
    local first_owner="${owner_infos%%$'\n'*}"
    local pid="${first_owner%%|*}"
    local cmdline="${first_owner#*|}"

    if port_only_has_jenkins_owners "$port" "$owner_infos"; then
        # 策略 A: Jenkins 自身占用
        warn "${desc} ${port} 已被 Jenkins 占用"
        print_port_owners "$owner_infos"
        echo ""
        if [[ ! -t 0 ]] || [[ "$AUTO_INSTALL" == true ]]; then
            info "非交互或自动模式，跳过安装（Jenkins 已在运行）"
            return 1
        fi
        echo "  1) 停止旧 Jenkins，改用其他端口安装并启动"
        echo "  2) 跳过安装（保持现有 Jenkins 运行）"
        echo "  3) 取消安装"
        echo ""
        read -r -p "请选择 [1/2/3]: " opt
        case "$opt" in
            1)
                stop_jenkins_and_assign_alternate_port "$port"
                return $?
                ;;
            2)
                info "跳过安装（Jenkins 已在端口 ${port} 运行）"
                print_jenkins_status || true
                return 1
                ;;
            *)
                info "取消安装"
                return 1
                ;;
        esac
    else
        # 策略 B: 非 Jenkins 进程占用
        warn "${desc} ${port} 被其他服务占用，或同端口存在不同监听地址:"
        print_port_owners_with_endpoints "$port" "$owner_infos"
        if jenkins_has_port_listener "$port"; then
            warn "检测到 Jenkins 也在监听 ${port}，但不是对外监听；建议停止旧 Jenkins 后改用其他端口安装并启动。"
            if [[ ! -t 0 ]] || [[ "$AUTO_INSTALL" == true ]]; then
                info "非交互或自动模式：停止旧 Jenkins 并自动分配其他空闲端口"
                stop_jenkins_and_assign_alternate_port "$port"
                return $?
            fi
            echo ""
            echo "  1) 停止旧 Jenkins，改用其他端口安装并启动"
            echo "  2) 跳过安装（保持现有 Jenkins 运行）"
            echo "  3) 取消安装"
            echo ""
            read -r -p "请选择 [1/2/3]: " opt
            case "$opt" in
                1)
                    stop_jenkins_and_assign_alternate_port "$port"
                    return $?
                    ;;
                2)
                    info "跳过安装（Jenkins 已在目标端口运行）"
                    print_jenkins_status || true
                    return 1
                    ;;
                *)
                    info "取消安装"
                    return 1
                    ;;
            esac
        fi

        if jenkins_is_running; then
            warn "检测到 Jenkins 已在其他端口运行，保持现有实例。"
            print_jenkins_status || true
            if [[ ! -t 0 ]] || [[ "$AUTO_INSTALL" == true ]]; then
                info "非交互或自动模式，跳过安装（Jenkins 已运行）"
                return 1
            fi
            echo ""
            echo "  1) 跳过安装（保持现有 Jenkins 运行）"
            echo "  2) 使用其他端口安装新实例"
            echo "  3) 取消安装"
            echo ""
            read -r -p "请选择 [1/2/3]: " opt
            case "$opt" in
                2)
                    assign_alternate_port "$port"
                    return $?
                    ;;
                1|*)
                    info "跳过安装（Jenkins 已运行）"
                    return 1
                    ;;
            esac
        fi

        echo ""
        if [[ ! -t 0 ]] || [[ "$AUTO_INSTALL" == true ]]; then
            info "非交互或自动模式：自动分配其他空闲端口"
            assign_alternate_port "$port"
            return $?
        fi
        echo "  1) 使用其他端口"
        echo "  2) 尝试停止占用进程（需谨慎）"
        echo "  3) 取消安装"
        echo ""
        read -r -p "请选择 [1/2/3]: " opt
        case "$opt" in
            1)
                assign_alternate_port "$port"
                return $?
                ;;
            2)
                if ! confirm_action "确认停止以上非 Jenkins 进程？"; then
                    info "取消停止，退出安装"
                    return 1
                fi
                while IFS= read -r owner_line; do
                    [[ -z "$owner_line" ]] && continue
                    pid="${owner_line%%|*}"
                    cmdline="${owner_line#*|}"
                    if ! owner_is_jenkins "$port" "$cmdline"; then
                        kill "$pid" 2>/dev/null || true
                    fi
                done <<< "$owner_infos"
                sleep 2
                while IFS= read -r owner_line; do
                    [[ -z "$owner_line" ]] && continue
                    pid="${owner_line%%|*}"
                    cmdline="${owner_line#*|}"
                    if ! owner_is_jenkins "$port" "$cmdline" && kill -0 "$pid" 2>/dev/null; then
                        warn "进程 PID ${pid} 未响应 SIGTERM，发送 SIGKILL..."
                        kill -9 "$pid" 2>/dev/null || true
                    fi
                done <<< "$owner_infos"
                sleep 1
                if port_in_use "$port"; then
                    warn "非 Jenkins 进程已处理，端口 ${port} 仍被占用，重新检查..."
                    handle_port_conflict "$port" "$desc"
                    return $?
                fi
                ok "进程已停止，端口 ${port} 已释放"
                return 0
                ;;
            *)
                info "取消安装"
                return 1
                ;;
        esac
    fi
}

# 下载函数
download_file() {
    local url="$1" output="$2"
    local output_dir="$(dirname "$output")"
    local output_file="$(basename "$output")"

    if [ -d "$output_dir" ] && [ ! -w "$output_dir" ]; then
        warn "下载目录无写入权限，尝试修复"
        if command -v sudo &>/dev/null; then
            sudo chown "$(id -u):$(id -g)" "$output_dir" 2>/dev/null || true
        fi
    fi
    mkdir -p "$output_dir"

    if [ -f "$output" ] && [ ! -w "$output" ]; then
        if command -v sudo &>/dev/null; then
            sudo rm -f "$output" 2>/dev/null || true
        fi
    fi

    if command -v adl &>/dev/null; then
        info "使用 adl 下载"
        adl "$url" "$output_dir" "$output_file"
        return $?
    fi
    if command -v curl &>/dev/null; then
        info "使用 curl 下载"
        curl -fL --connect-timeout 10 --max-time 300 -C - -o "$output" "$url"
        return $?
    fi
    if command -v wget &>/dev/null; then
        info "使用 wget 下载"
        wget -c -O "$output" "$url"
        return $?
    fi
    error "未找到可用下载工具"
    return 1
}

# 健康检查
health_check() {
    local url="$1" max_wait="${2:-60}" deadline remaining request_timeout
    deadline=$((SECONDS + max_wait))
    while (( SECONDS < deadline )); do
        remaining=$((deadline - SECONDS))
        request_timeout=$remaining; (( request_timeout <= 3 )) || request_timeout=3
        if curl --noproxy '*' --connect-timeout "$request_timeout" --max-time "$request_timeout" -sf "$url/login" >/dev/null 2>&1; then
            ok 'Jenkins 已就绪'; return 0
        fi
        (( SECONDS >= deadline )) || sleep 1
    done
    error 'Jenkins 启动超时，请检查当前实例日志'
    return 1
}

# Docker 模式安装
install_docker() {
    info "使用 Docker 模式安装 Jenkins"

    if [[ "$DRY_RUN" == true ]]; then
        info "[Dry-run] 将创建 Docker Compose 配置到 $INSTALL_DIR"
        return 0
    fi

    mkdir -p "$INSTALL_DIR"
    local docker_bind="$HTTP_LISTEN_ADDRESS"
    [[ "$docker_bind" != *:* ]] || docker_bind="[$docker_bind]"

    local template="$JENKINS_SCRIPT_DIR/docker-compose.template.yml" line socket_line=""
    [[ -f "$template" ]] || { error '缺少 Compose 模板'; return 1; }
    if [[ "${JENKINS_MOUNT_DOCKER_SOCKET:-false}" == true ]]; then
        socket_line="      - /var/run/docker.sock:/var/run/docker.sock"
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//@JENKINS_VERSION@/$JENKINS_VERSION}"
        line="${line//@HTTP_BIND@/$docker_bind}"
        line="${line//@HTTP_PORT@/$HTTP_PORT}"
        line="${line//@AGENT_PORT@/$AGENT_PORT}"
        line="${line//@DOCKER_SOCKET@/$socket_line}"
        printf '%s\n' "$line"
    done < "$template" > "$INSTALL_DIR/docker-compose.yml"

    cat > "$INSTALL_DIR/start.sh" <<EOF
#!/bin/bash
set -euo pipefail
SCRIPT_DIR="\$(cd "\$(dirname "\$0")" && pwd)"
cd "\$SCRIPT_DIR"

# 端口检测
if command -v lsof &>/dev/null; then
    _pids=\$(lsof -iTCP:${HTTP_PORT} -sTCP:LISTEN -n -P -t 2>/dev/null | sort -u || true)
    if [ -n "\$_pids" ]; then
        echo "[WARN]  端口 ${HTTP_PORT} 已被占用:"
        while IFS= read -r _pid; do
            [ -z "\$_pid" ] && continue
            _cmd=\$(ps -p "\$_pid" -o command= 2>/dev/null || echo "unknown")
            echo "  PID: \$_pid  进程: \$_cmd"
        done <<< "\$_pids"
        echo "  停止: \$SCRIPT_DIR/stop.sh"
        exit 1
    fi
elif command -v ss &>/dev/null; then
    _pids=\$(ss -tlnp 2>/dev/null | awk -v p=":${HTTP_PORT} " '\$0 ~ p {while (match(\$0,/pid=([0-9]+)/)) {print substr(\$0,RSTART+4,RLENGTH-4); \$0=substr(\$0,RSTART+RLENGTH)}}' | sort -u || true)
    if [ -n "\$_pids" ]; then
        echo "[WARN]  端口 ${HTTP_PORT} 已被占用:"
        while IFS= read -r _pid; do
            [ -z "\$_pid" ] && continue
            _cmd=\$(ps -p "\$_pid" -o command= 2>/dev/null || cat /proc/\$_pid/cmdline 2>/dev/null | tr '\\0' ' ' || echo "unknown")
            echo "  PID: \$_pid  进程: \$_cmd"
        done <<< "\$_pids"
        echo "  停止: \$SCRIPT_DIR/stop.sh"
        exit 1
    fi
fi

if docker compose version &>/dev/null; then
    docker compose up -d
else
    docker-compose up -d
fi
echo "Jenkins 已启动"
echo '初始管理员密码位于容器 /var/jenkins_home/secrets/initialAdminPassword，请在本机按需读取'
EOF
    chmod +x "$INSTALL_DIR/start.sh"

    cat > "$INSTALL_DIR/stop.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"
if docker compose version &>/dev/null; then
    docker compose down
else
    docker-compose down
fi
echo "Jenkins 已停止"
EOF
    chmod +x "$INSTALL_DIR/stop.sh"

    cat > "$INSTALL_DIR/logs.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"
if docker compose version &>/dev/null; then docker compose logs -f jenkins
else docker-compose logs -f jenkins; fi
EOF
    chmod +x "$INSTALL_DIR/logs.sh"

    ok "Jenkins Docker 配置创建完成"
    info "启动: $INSTALL_DIR/start.sh"
    info "访问: http://localhost:${HTTP_PORT}"
}

# 主机模式安装
install_host() {
    info "使用主机模式安装 Jenkins"

    if [[ "$DRY_RUN" == true ]]; then
        info "[Dry-run] 将安装到 $INSTALL_DIR"
        return 0
    fi

    local war_name="jenkins.war"
    local war_path="$INSTALL_DIR/$war_name"
    local java_cmd="java"

    # WAR 即运行包，直接下载到安装目录（不经 Downloads，避免遗留需手动清理）
    if [[ -f "$war_path" ]] && [[ -s "$war_path" ]]; then
        info "已存在 Jenkins WAR: $war_path"
    else
        local url="https://get.jenkins.io/war-stable/${JENKINS_VERSION}/${war_name}"
        info "下载 Jenkins WAR: $url"
        mkdir -p "$INSTALL_DIR/home"
        local tmp digest
        tmp=$(mktemp "$INSTALL_DIR/.jenkins.war.XXXXXX") || return 1
        if ! digest=$(curl -q -fsSL --proto '=https' --max-time 30 "$url.sha256" | awk 'NR==1{print $1}') ||
           [[ ! "$digest" =~ ^[0-9a-fA-F]{64}$ ]] ||
           ! curl -q -fLsS --proto '=https' --connect-timeout 10 --max-time 300 -o "$tmp" "$url" ||
           ! printf '%s  %s\n' "$digest" "$tmp" | shasum -a 256 -c - >/dev/null; then
            rm -f -- "$tmp"
            error "Jenkins WAR 下载或 SHA-256 校验失败"
            return 1
        fi
        mv "$tmp" "$war_path" || return 1
    fi

    # 检测 Java
    java_cmd="$(find_existing_java_cmd)"
    if ! check_java_version "$java_cmd"; then
        error "Java 版本不满足要求 (需要 $MIN_JAVA_VERSION+)"
        exit 1
    fi

    # 创建用户（如果需要）
    if [[ "$CREATE_USER" == true ]]; then
        create_jenkins_user "$JENKINS_USER"
    fi

    # 修复权限
    if [[ "$FIX_PERMISSIONS" == true ]] && user_exists "$JENKINS_USER"; then
        fix_permissions "$INSTALL_DIR" "$JENKINS_USER"
    fi

    # 生成启动脚本
    local run_as=""
    if user_exists "$JENKINS_USER"; then
        run_as="sudo -u $JENKINS_USER"
    fi

    cat > "$INSTALL_DIR/start.sh" <<EOF
#!/bin/bash
set -euo pipefail
SCRIPT_DIR="\$(cd "\$(dirname "\$0")" && pwd -P)"
export JENKINS_HOME="\${JENKINS_HOME:-\$SCRIPT_DIR/home}"
mkdir -p "\$JENKINS_HOME"
cd "\$SCRIPT_DIR"
_java="\${JAVA_BIN:-\${JAVA_HOME:+\$JAVA_HOME/bin/java}}"
_java="\${_java:-java}"
command -v "\$_java" >/dev/null || { echo '[ERROR]  请设置 JAVA_HOME/JAVA_BIN 或配置 PATH'; exit 1; }

# 端口检测
_port=${HTTP_PORT}
_bind="${HTTP_LISTEN_ADDRESS}"
_pids=""
if command -v lsof &>/dev/null; then
    _pids=\$(lsof -iTCP:\$_port -sTCP:LISTEN -n -P -t 2>/dev/null | sort -u || true)
elif command -v ss &>/dev/null; then
    _pids=\$(ss -tlnp 2>/dev/null | awk -v p=":\${_port} " '\$0 ~ p {while (match(\$0,/pid=([0-9]+)/)) {print substr(\$0,RSTART+4,RLENGTH-4); \$0=substr(\$0,RSTART+RLENGTH)}}' | sort -u || true)
fi
if [ -n "\$_pids" ]; then
    _only_jenkins=true
    _owners=""
    while IFS= read -r _pid; do
        [ -z "\$_pid" ] && continue
        _cmd=\$(ps -p "\$_pid" -o command= 2>/dev/null || cat /proc/\$_pid/cmdline 2>/dev/null | tr '\\0' ' ' || echo "unknown")
        _owners="\${_owners}  PID: \$_pid
"
        _cwd=\$(readlink "/proc/\$_pid/cwd" 2>/dev/null || lsof -a -p "\$_pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' || true)
        if [[ "\$_cmd" != *jenkins.war* || "\$_cwd" != "\$SCRIPT_DIR" ]]; then
            _only_jenkins=false
        fi
    done <<< "\$_pids"

    if [ "\$_only_jenkins" = true ]; then
        echo "[INFO]  Jenkins 已在端口 \$_port 运行"
        printf "%s" "\$_owners"
        echo "  停止: \$SCRIPT_DIR/stop.sh"
        echo "  日志: \$SCRIPT_DIR/jenkins.log"
        exit 0
    else
        echo "[ERROR]  端口 \$_port 被其他实例或进程占用:"
        printf "%s" "\$_owners"
        echo "  请先释放端口或使用其他端口启动"
        exit 1
    fi
fi

# 日志轮转
_log_file="\$SCRIPT_DIR/jenkins.log"
if [ -f "\$_log_file" ]; then
    _log_size=\$(stat -f%z "\$_log_file" 2>/dev/null || stat -c%s "\$_log_file" 2>/dev/null || echo 0)
    if [ "\$_log_size" -gt 10485760 ]; then  # 10MB
        mv "\$_log_file" "\$_log_file.\$(date +%Y%m%d%H%M%S)"
        # 只保留最近 3 个日志文件
        ls -t "\$_log_file".* 2>/dev/null | tail -n +4 | xargs rm -f 2>/dev/null || true
    fi
fi

${run_as} nohup "\$_java" -jar jenkins.war --httpListenAddress="${HTTP_LISTEN_ADDRESS}" --httpPort=${HTTP_PORT} > "\$_log_file" 2>&1 &
echo "Jenkins 已启动，监听: ${HTTP_LISTEN_ADDRESS}:${HTTP_PORT}"
echo "日志: \$_log_file"
echo "初始管理员密码文件: \$JENKINS_HOME/secrets/initialAdminPassword，请在本机按需读取"
EOF
    chmod +x "$INSTALL_DIR/start.sh"

    {
        printf '%s\n' '#!/bin/bash' 'set -euo pipefail' 'INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"'
        declare -f jenkins_instance_pids stop_jenkins_instance
        printf 'stop_jenkins_instance\nprintf "Jenkins 已停止\\n"\n'
    } > "$INSTALL_DIR/stop.sh"
    chmod +x "$INSTALL_DIR/stop.sh"

    {
        printf '%s\n' '#!/bin/bash' 'set -euo pipefail' 'INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"'
        declare -f jenkins_instance_pids
        printf 'if [[ -n "$(jenkins_instance_pids)" ]]; then echo "Jenkins: 运行中"; else echo "Jenkins: 未运行"; fi\n'
    } > "$INSTALL_DIR/status.sh"
    chmod +x "$INSTALL_DIR/status.sh"

    ok "Jenkins 主机模式安装完成"
}

# 备份
backup_jenkins() {
    local backup_dir="$INSTALL_DIR.backup.$(date +%Y%m%d%H%M%S).XXXXXX"
    [[ -d "$INSTALL_DIR" ]] || { warn '安装目录不存在，无需备份'; return 0; }
    if [[ "$DRY_RUN" == true ]]; then info "[Dry-run] 将备份到: $backup_dir"; return 0; fi
    umask 077
    backup_dir=$(mktemp -d "$backup_dir") || return 1
    local host_running=false
    if [[ ! -f "$INSTALL_DIR/docker-compose.yml" && -n "$(jenkins_instance_pids)" ]]; then
        host_running=true
        stop_jenkins_instance || return 1
    fi
    if ! cp -R "$INSTALL_DIR/." "$backup_dir/"; then
        [[ "$host_running" != true ]] || bash "$INSTALL_DIR/start.sh" || true
        return 1
    fi
    if [[ -f "$INSTALL_DIR/docker-compose.yml" ]]; then
        local container running=false temporary=false volume image project
        container=$(jenkins_compose ps -a -q jenkins) || return 1
        if [[ -z "$container" ]]; then
            project=$(basename "$INSTALL_DIR")
            volume=$(docker volume ls --filter "label=com.docker.compose.project=$project" --filter 'label=com.docker.compose.volume=jenkins-data' -q)
            [[ -n "$volume" && "$volume" != *$'\n'* ]] || { error '无法唯一确定 Jenkins 数据卷，备份未完成'; return 1; }
            image=$(jenkins_compose config --images | head -n 1) || return 1
            docker image inspect "$image" >/dev/null || { error '备份需要已存在的 Jenkins 镜像，不自动下载'; return 1; }
            container="jenkins-backup-$$"
            docker create --name "$container" --mount "type=volume,source=$volume,target=/var/jenkins_home,readonly" "$image" >/dev/null || return 1
            temporary=true
        else
            running=$(docker inspect --format '{{.State.Running}}' "$container") || return 1
            [[ "$running" != true ]] || docker stop "$container" >/dev/null || return 1
        fi
        local copied=true
        docker cp "$container:/var/jenkins_home/." - > "$backup_dir/home.tar" || copied=false
        if [[ "$temporary" == true ]]; then docker rm "$container" >/dev/null || return 1
        elif [[ "$running" == true ]]; then docker start "$container" >/dev/null || return 1; fi
        [[ "$copied" == true ]] && tar -tf "$backup_dir/home.tar" >/dev/null || { error '数据卷备份失败，保留现有数据'; return 1; }
    fi
    LAST_BACKUP_DIR="$backup_dir"
    [[ "$host_running" != true ]] || bash "$INSTALL_DIR/start.sh" || return 1
    ok "备份完成: $backup_dir"
}

# 卸载
uninstall_jenkins() {
    info '卸载当前目录对应的 Jenkins 实例'
    if [[ "$DRY_RUN" == true ]]; then info "[Dry-run] 卸载 ${INSTALL_DIR}，清除数据: $PURGE_MODE"; return 0; fi
    if [[ "$BACKUP_MODE" == true ]]; then backup_jenkins || return 1; fi

    # 数据删除决策：
    # - 非交互（! -t 0 或 --auto）：尊重 --purge（删）或默认保留数据。
    # - 交互 TTY：若未显式指定 --purge，询问是否同时删除数据和配置（默认 N 保留）。
    local purge_effective="$PURGE_MODE"
    if [[ "$PURGE_MODE" != true && -t 0 && "$AUTO_INSTALL" != true ]]; then
        if confirm_action "是否同时删除数据和配置（${INSTALL_DIR}）？"; then
            purge_effective=true
        else
            info "保留数据和配置: $INSTALL_DIR"
        fi
    fi

    if [[ -f "$INSTALL_DIR/docker-compose.yml" ]]; then
        local args=(down)
        [[ "$purge_effective" != true ]] || args+=(--volumes)
        jenkins_compose "${args[@]}" || return 1
    else
        stop_jenkins_instance || return 1
    fi
    if [[ "$purge_effective" == true ]]; then
        ops_external_dir "$INSTALL_DIR" >/dev/null || return 1
        rm -rf -- "$INSTALL_DIR"
        info "数据和配置已删除: $INSTALL_DIR"
    else
        local file
        for file in jenkins.war start.sh stop.sh status.sh logs.sh; do
            rm -f -- "$INSTALL_DIR/$file"
        done
        info "数据和配置保留在: $INSTALL_DIR"
    fi
    ok 'Jenkins 卸载完成'
}

# 状态检查
show_status() {
    info "Jenkins 状态检查"
    echo ""
    if [[ -f "$INSTALL_DIR/docker-compose.yml" ]]; then
        local container running
        docker_available || { warn 'Docker 不可用，无法查询该实例'; return 1; }
        container=$(jenkins_container_id) || return 1
        if [[ -z "$container" ]]; then warn '该 Compose 项目尚未创建 Jenkins 容器'; return 0; fi
        ok "当前 Compose 服务容器: $container"
        running=$(docker inspect "$container" --format '{{.State.Running}}') || return 1
        if [[ "$running" == true ]]; then ok 'Docker 容器运行中'; else warn 'Docker 容器未运行'; fi
        return 0
    fi
    
    # 检查进程
    print_jenkins_status || true
    echo ""
    
    # 检查安装目录
    if [[ -d "$INSTALL_DIR" ]]; then
        ok "安装目录存在: $INSTALL_DIR"
        
        # 检查 war 文件
        if [[ -f "$INSTALL_DIR/jenkins.war" ]]; then
            ok "jenkins.war 存在"
        else
            warn "jenkins.war 不存在"
        fi
        
        # 检查 home 目录
        if [[ -d "$INSTALL_DIR/home" ]]; then
            ok "JENKINS_HOME 存在: $INSTALL_DIR/home"
        else
            warn "JENKINS_HOME 不存在"
        fi
    else
        warn "安装目录不存在: $INSTALL_DIR"
    fi
    echo ""
    
    # 检查用户
    if user_exists "$JENKINS_USER"; then
        ok "Jenkins 用户存在: $JENKINS_USER"
    else
        warn "Jenkins 用户不存在: $JENKINS_USER"
    fi
    echo ""
    
}

# 重启
restart_jenkins() {
    if [[ -f "$INSTALL_DIR/docker-compose.yml" ]]; then
        jenkins_compose restart || return 1
    elif [[ -f "$INSTALL_DIR/start.sh" ]]; then
        stop_jenkins_instance || return 1
        bash "$INSTALL_DIR/start.sh" || return 1
    else
        error '当前目录没有可管理的 Jenkins 安装'; return 1
    fi
    health_check "$(listen_url "$HTTP_LISTEN_ADDRESS" "$HTTP_PORT")" 60
}

# 主机升级的每个失败阶段都由调用方统一回滚。
apply_host_jenkins_upgrade() {
    local war_path="$1"
    cp "$war_path" "$INSTALL_DIR/jenkins.war" || return 1
    edit_jenkins_script "s/_port=[0-9]+/_port=${HTTP_PORT}/g; s/--httpPort=[0-9]+/--httpPort=${HTTP_PORT}/g; s/_bind=\"[^\"]*\"/_bind=\"${HTTP_LISTEN_ADDRESS}\"/g; s/--httpListenAddress=\"[^\"]*\"/--httpListenAddress=\"${HTTP_LISTEN_ADDRESS}\"/g" "$INSTALL_DIR/start.sh" || return 1
    bash "$INSTALL_DIR/start.sh" || return 1
    health_check "$(listen_url "$HTTP_LISTEN_ADDRESS" "$HTTP_PORT")" 120 || return 1
}

restore_host_jenkins_upgrade() {
    local file
    [[ -n "$LAST_BACKUP_DIR" && -f "$LAST_BACKUP_DIR/jenkins.war" && -f "$LAST_BACKUP_DIR/start.sh" ]] || { error '升级备份不完整，无法自动恢复'; return 1; }
    stop_jenkins_instance || return 1
    for file in jenkins.war start.sh stop.sh status.sh logs.sh; do
        if [[ -f "$LAST_BACKUP_DIR/$file" ]]; then cp -p "$LAST_BACKUP_DIR/$file" "$INSTALL_DIR/$file" || return 1; fi
    done
    bash "$INSTALL_DIR/start.sh" || { error '旧版本文件已恢复，启动命令失败，请检查实例日志'; return 1; }
    info '旧版本文件已恢复，启动命令已执行'
}

# 升级
upgrade_jenkins() {
    info "升级 Jenkins 到版本: $JENKINS_VERSION"
    
    if [[ "$DRY_RUN" == true ]]; then
        info "[Dry-run] 将升级 Jenkins"
        return 0
    fi

    if [[ -f "$INSTALL_DIR/docker-compose.yml" ]]; then
        docker_available || { error 'Docker 不可用（未安装或未启动），无法执行容器升级'; return 1; }
        backup_jenkins || return 1
        local compose_tmp
        compose_tmp=$(mktemp "$INSTALL_DIR/.compose.XXXXXX") || return 1
        if ! awk -v image="jenkins/jenkins:${JENKINS_VERSION}-lts" '/image:[[:space:]]*jenkins\/jenkins:/ {sub(/image:.*/, "image: " image); found=1} {print} END {if(!found) exit 1}' "$INSTALL_DIR/docker-compose.yml" > "$compose_tmp"; then
            rm -f "$compose_tmp"; error '无法识别 Jenkins 镜像配置'; return 1
        fi
        mv "$compose_tmp" "$INSTALL_DIR/docker-compose.yml"
        if jenkins_compose up -d && health_check "$(listen_url "$HTTP_LISTEN_ADDRESS" "$HTTP_PORT")" 120; then
            ok 'Jenkins 容器升级完成'; return 0
        fi
        cp "$LAST_BACKUP_DIR/docker-compose.yml" "$INSTALL_DIR/docker-compose.yml"
        jenkins_compose up -d || true
        error '容器升级失败，已恢复镜像配置；数据备份可用于人工恢复'
        return 1
    fi
    
    local current_version=""
    if [[ -f "$INSTALL_DIR/jenkins.war" ]]; then
        # 不在 awk 中提前 exit，避免 set -o pipefail 将 unzip 的 SIGPIPE(141)
        # 误判为 WAR 读取失败。
        current_version=$(unzip -p "$INSTALL_DIR/jenkins.war" META-INF/MANIFEST.MF 2>/dev/null \
            | awk -F': ' '/^Jenkins-Version:/{gsub(/\r/,"",$2); version=$2} END{print version}')
    fi
    if [[ -n "$current_version" ]] && [[ "$(printf '%s\n%s\n' "$current_version" "$JENKINS_VERSION" | sort -V | sed -n '1p')" != "$current_version" ]]; then
        error "拒绝降级 Jenkins: $current_version -> $JENKINS_VERSION"
        exit 1
    fi
    if [[ "$current_version" == "$JENKINS_VERSION" ]]; then
        ok "Jenkins 已是目标版本: $JENKINS_VERSION"
        return 0
    fi

    # 备份
    [[ -f "$INSTALL_DIR/start.sh" ]] || { error '缺少当前实例启动入口，拒绝升级'; return 1; }
    backup_jenkins || return 1
    
    # 下载新版本（临时文件放在安装目录内，避免在 Downloads 遗留）
    local war_path url="https://get.jenkins.io/war-stable/${JENKINS_VERSION}/jenkins.war"
    war_path=$(mktemp "$INSTALL_DIR/jenkins-upgrade.XXXXXX") || return 1
    
    info "下载新版本: $url"
    if ! download_file "$url" "$war_path"; then
        error "下载失败"
        rm -f "$war_path"
        return 1
    fi

    local downloaded_version
    if ! downloaded_version=$(unzip -p "$war_path" META-INF/MANIFEST.MF 2>/dev/null \
        | awk -F': ' '/^Jenkins-Version:/{gsub(/\r/,"",$2); version=$2} END{print version}'); then
        rm -f "$war_path"; error '无法读取下载的 WAR'; return 1
    fi
    if [[ "$downloaded_version" != "$JENKINS_VERSION" ]]; then
        error "Jenkins WAR 版本校验失败: 期望 ${JENKINS_VERSION}，实际 ${downloaded_version:-未知}"
        rm -f "$war_path"
        return 1
    fi
    
    # 替换 war 文件
    if ! stop_jenkins_instance; then rm -f "$war_path"; return 1; fi
    if ! apply_host_jenkins_upgrade "$war_path"; then
        warn '升级替换、启动或健康检查失败，恢复旧版本'
        restore_host_jenkins_upgrade || error '自动恢复未全部完成，请使用备份人工处理'
        rm -f "$war_path"
        return 1
    fi
    rm -f "$war_path"
    
    ok "升级完成"
}

# 主函数
jenkins_compose() {
    if docker compose version >/dev/null 2>&1; then
        docker compose -f "$INSTALL_DIR/docker-compose.yml" --project-directory "$INSTALL_DIR" "$@"
    else
        docker-compose -f "$INSTALL_DIR/docker-compose.yml" --project-directory "$INSTALL_DIR" "$@"
    fi
}

jenkins_container_id() {
    [[ -f "$INSTALL_DIR/docker-compose.yml" ]] || return 1
    local container
    container=$(jenkins_compose ps -a -q jenkins) || return 1
    [[ "$container" != *$'\n'* ]] || { error '当前 Compose 项目返回多个 Jenkins 容器，拒绝猜测'; return 1; }
    printf '%s\n' "$container"
}

jenkins_instance_pids() {
    local pid cwd command_line
    while IFS= read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        command_line=$(ps -p "$pid" -o command= 2>/dev/null || true)
        [[ "$command_line" == *jenkins.war* ]] || continue
        cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null || lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' || true)
        [[ "$cwd" != "$INSTALL_DIR" ]] || printf '%s\n' "$pid"
    done < <(pgrep -f jenkins.war 2>/dev/null || true)
}

stop_jenkins_instance() {
    local pid attempt
    for pid in $(jenkins_instance_pids); do kill -TERM "$pid" 2>/dev/null || true; done
    for ((attempt=0; attempt<15; attempt++)); do
        [[ -n "$(jenkins_instance_pids)" ]] || return 0
        sleep 1
    done
    for pid in $(jenkins_instance_pids); do kill -KILL "$pid" 2>/dev/null || true; done
    sleep 1
    [[ -z "$(jenkins_instance_pids)" ]]
}

edit_jenkins_script() {
    local expression="$1" target="$2" temp permissions
    permissions=$(stat -f '%Lp' "$target" 2>/dev/null || stat -c '%a' "$target")
    temp=$(mktemp "$INSTALL_DIR/.edit.XXXXXX") || return 1
    if ! sed -E "$expression" "$target" > "$temp" || ! chmod "$permissions" "$temp" || ! mv "$temp" "$target"; then
        rm -f "$temp"; return 1
    fi
}

# 密码重置
# 生成 bcrypt 哈希（尝试多种方式）
gen_bcrypt_hash() {
    local password="$1"
    # 方式1：Python bcrypt
    if python3 -c "import bcrypt" 2>/dev/null; then
        python3 -c "import bcrypt; print('#jbcrypt:' + bcrypt.hashpw(b'$password', bcrypt.gensalt(rounds=10, prefix=b'2a')).decode())" 2>/dev/null && return 0
    fi
    # 方式2：pip 安装 bcrypt 后重试
    if pip3 install --quiet --target /tmp/pylibs bcrypt 2>/dev/null; then
        PYTHONPATH=/tmp/pylibs python3 -c "import bcrypt; print('#jbcrypt:' + bcrypt.hashpw(b'$password', bcrypt.gensalt(rounds=10, prefix=b'2a')).decode())" 2>/dev/null && return 0
    fi
    # 方式3：htpasswd（macOS 自带）
    if command -v htpasswd &>/dev/null; then
        # htpasswd -B 生成 bcrypt，但格式是 $2y$ 前缀，Jenkins 兼容 $2a$
        local hash
        hash=$(htpasswd -nbBC 10 "" "$password" 2>/dev/null | cut -d: -f2)
        [[ -n "$hash" ]] && { echo "#jbcrypt:${hash/\$2y\$/\$2a\$}"; return 0; }
    fi
    return 1
}

reset_password() {
    # 确定 JENKINS_HOME
    local jenkins_home
    if [[ -d "$INSTALL_DIR/home" ]]; then
        jenkins_home="$INSTALL_DIR/home"
    elif [[ -d "$HOME/.jenkins" ]]; then
        jenkins_home="$HOME/.jenkins"
    else
        error "找不到 Jenkins home 目录（尝试: $INSTALL_DIR/home 和 ~/.jenkins）"
        return 1
    fi

    local users_dir="$jenkins_home/users"
    if [[ ! -d "$users_dir" ]]; then
        error "Jenkins 用户目录不存在: $users_dir"
        return 1
    fi

    # 列出已有用户
    local user_ids=()
    while IFS= read -r d; do
        local config="$d/config.xml"
        if [[ -f "$config" ]]; then
            local uid
            uid=$(sed -n 's/.*<id>\([^<]*\)<\/id>.*/\1/p' "$config" 2>/dev/null || true)
            [[ -n "$uid" ]] && user_ids+=("$uid")
        fi
    done < <(find "$users_dir" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)

    if [[ ${#user_ids[@]} -eq 0 ]]; then
        error "未找到任何 Jenkins 用户"
        return 1
    fi

    info "已发现的 Jenkins 用户: ${user_ids[*]}"

    # 提示输入用户名（单用户时 5 秒超时自动确认）
    local default_user="${user_ids[0]}"
    local input_user=""
    if [[ ${#user_ids[@]} -eq 1 ]]; then
        read -r -t 5 -p "  重置用户 [$default_user]，回车确认（5 秒自动确认）: " input_user || true
    else
        read -r -p "  重置哪个用户？[$default_user]: " input_user
    fi
    local target_user="${input_user:-$default_user}"
    if [[ ! " ${user_ids[*]} " =~ " $target_user " ]]; then
        error "用户 '$target_user' 不存在，可用用户: ${user_ids[*]}"
        return 1
    fi

    # 找到用户目录
    local user_dir=""
    while IFS= read -r d; do
        if grep -q "<id>$target_user</id>" "$d/config.xml" 2>/dev/null; then
            user_dir="$d"
            break
        fi
    done < <(find "$users_dir" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)

    if [[ -z "$user_dir" ]]; then
        error "找不到用户 $target_user 的目录"
        return 1
    fi

    # 密码来源：参数指定 > 交互输入 > 随机生成
    local new_password="$RESET_PASSWORD_VALUE"
    if [[ -z "$new_password" ]]; then
        if [[ -t 0 ]]; then
            read -r -s -p "  输入新密码（回车随机生成）: " new_password || true
        else
            read -r -p "  输入新密码（回车随机生成）: " new_password || true
        fi
        echo ""
    fi
    if [[ -z "$new_password" ]]; then
        # 随机生成 6-8 位强密码
        local plen=$(( RANDOM % 3 + 6 ))  # 6, 7, or 8
        new_password=$(LC_ALL=C tr -dc 'A-Za-z0-9!@#$%^&*' < /dev/urandom | head -c "$plen" || true)
        info "随机生成密码: $new_password"
    fi

    # 生成 bcrypt 哈希
    info "生成密码哈希..."
    local hash
    hash=$(gen_bcrypt_hash "$new_password")
    if [[ -z "$hash" ]]; then
        error "无法生成 bcrypt 哈希，请安装 Python bcrypt 或 htpasswd"
        return 1
    fi

    # 更新 config.xml
    info "更新用户 $target_user 的密码..."
    python3 -c "
import re
with open('$user_dir/config.xml', 'r') as f:
    content = f.read()
content = re.sub(r'<passwordHash>[^<]+</passwordHash>', '<passwordHash>$hash</passwordHash>', content)
with open('$user_dir/config.xml', 'w') as f:
    f.write(content)
" || { error "更新 config.xml 失败"; return 1; }

    ok "密码已更新"

    # Jenkins 缓存用户对象，需重启使密码生效；未运行则无需重启
    if pgrep -f 'jenkins.war' &>/dev/null || [[ -f "$INSTALL_DIR/docker-compose.yml" ]]; then
        info "重启 Jenkins 使密码生效..."
        restart_jenkins
    fi

    info "用户名: $target_user"
    info "新密码: $new_password"
    info "访问地址: $(listen_url "$HTTP_LISTEN_ADDRESS" "$HTTP_PORT")"
}

# 启动
start_jenkins() {
    if [[ -f "$INSTALL_DIR/docker-compose.yml" ]]; then
        jenkins_compose up -d || return 1
    elif [[ -f "$INSTALL_DIR/start.sh" ]]; then
        bash "$INSTALL_DIR/start.sh" || return 1
    else
        error '当前目录没有可管理的 Jenkins 安装'; return 1
    fi
    health_check "$(listen_url "$HTTP_LISTEN_ADDRESS" "$HTTP_PORT")" 60
}

# 停止
stop_jenkins() {
    if [[ -f "$INSTALL_DIR/docker-compose.yml" ]]; then
        jenkins_compose down || return 1
    elif [[ -f "$INSTALL_DIR/stop.sh" ]]; then
        bash "$INSTALL_DIR/stop.sh" || return 1
    else
        error '当前目录没有可管理的 Jenkins 安装'; return 1
    fi
    ok "Jenkins 已停止"
}

ensure_jenkins_service() {
    local state rc
    [[ "$(uname -s)" == Linux ]] || { echo 'Jenkins 用户自启需要 Linux systemd' >&2; return 1; }
    state=$(systemctl show -p LoadState --value jenkins.service) || {
        rc=$?
        [[ "$rc" == 4 && "$state" == not-found ]] || return "$rc"
    }
    case "$state" in
        loaded)
            systemctl is-enabled --quiet jenkins.service || sudo systemctl enable jenkins.service || return 1
            systemctl is-active --quiet jenkins.service || sudo systemctl start jenkins.service || return 1
            return 0 ;;
        not-found) ;;
        *) echo "Jenkins 服务状态异常：$state，保留原配置" >&2; return 1 ;;
    esac
    local dir="$HOME/.config/systemd/user" file="$HOME/.config/systemd/user/jenkins.service"
    [[ "$INSTALL_DIR" == "$HOME/jenkins" && -O "$INSTALL_DIR" && ! -L "$INSTALL_DIR" ]] || return 1
    [[ -s "$INSTALL_DIR/jenkins.war" && -x "$HOME/jdk/current/bin/java" && "$HTTP_LISTEN_ADDRESS" == 127.0.0.1 && "$HTTP_PORT" =~ ^[0-9]{1,5}$ ]] && ((10#$HTTP_PORT > 1023 && 10#$HTTP_PORT <= 65535)) || { echo "jenkins 实例不完整或配置异常，不注册服务" >&2; return 1; }
    systemctl --user is-active --quiet default.target || return 1
    mkdir -p "$dir" || return 1
    if [[ ! -e "$file" && ! -L "$file" ]]; then
        (umask 077; set -C; cat > "$file" <<EOF
[Unit]
Description=jenkins (user)
[Service]
WorkingDirectory=%h/jenkins
UMask=0077
Type=simple
Environment=JENKINS_HOME=%h/jenkins/home
ExecStart=%h/jdk/current/bin/java -Xms128m -Xmx768m -jar %h/jenkins/jenkins.war --httpListenAddress=$HTTP_LISTEN_ADDRESS --httpPort=$HTTP_PORT
TimeoutStopSec=90
[Install]
WantedBy=default.target
EOF
        ) || return 1
        systemctl --user daemon-reload || return 1
    fi
    systemctl --user is-enabled --quiet jenkins.service || systemctl --user enable jenkins.service || return 1
    systemctl --user is-active --quiet jenkins.service || systemctl --user start jenkins.service || return 1
}

main() {
    local SERVICE_ONLY=false
    parse_args "$@"
    if [[ "$SERVICE_ONLY" == true ]]; then
        [[ "$DRY_RUN" == false && "$UNINSTALL_MODE" == false && "$UPGRADE_MODE" == false && "$PURGE_MODE" == false ]] || return 2
        ensure_jenkins_service
        return $?
    fi
    # 未指定版本时自动检测最新 LTS（仅安装/升级需要；管理命令如卸载/停止/重置密码不需要）
    # 需要版本的模式：安装（默认）和升级（--upgrade 需要检测最新）。纯管理命令全部跳过检测，避免多余网络请求。
    if [[ -z "$JENKINS_VERSION" && \
          "$UNINSTALL_MODE" != true && "$PURGE_MODE" != true && \
          "$STATUS_MODE" != true && "$START_MODE" != true && \
          "$STOP_MODE" != true && "$RESTART_MODE" != true && \
          "$RESET_PASSWORD_MODE" != true ]]; then
        info "检测最新 Jenkins LTS 版本..."
        JENKINS_VERSION=$(get_latest_version)
        info "最新版本: $JENKINS_VERSION"
    fi
    INSTALL_DIR=$(ops_external_dir "$INSTALL_DIR") || return 1
    DOWNLOAD_DIR=$(ops_external_dir "$DOWNLOAD_DIR") || return 1
    case "$INSTALL_DIR$DOWNLOAD_DIR" in
        *'$'*|*'`'*|*'"'*|*'\'*|*[[:cntrl:]]*) error '安装和下载路径不能包含控制字符或 Shell 转义字符'; return 1 ;;
    esac
    ops_external_dir "$INSTALL_DIR/home" >/dev/null || return 1
    local port
    for port in "$HTTP_PORT" "$AGENT_PORT"; do
        [[ "$port" =~ ^[0-9]+$ && ${#port} -le 5 ]] && ((10#$port >= 1 && 10#$port <= 65535)) || { error '端口无效'; return 1; }
    done
    # 管理模式（卸载/清除/状态/启停/重启/重置密码）不需要版本号，跳过校验；安装/升级必须有有效版本
    [[ "$UPGRADE_MODE" == true || "$UNINSTALL_MODE" == true || "$PURGE_MODE" == true || \
       "$STATUS_MODE" == true || "$START_MODE" == true || "$STOP_MODE" == true || \
       "$RESTART_MODE" == true || "$RESET_PASSWORD_MODE" == true || \
       "$JENKINS_VERSION" =~ ^[0-9]+(\.[0-9]+)+$ ]] || { error 'Jenkins 版本号无效'; return 1; }
    [[ "$HTTP_LISTEN_ADDRESS" =~ ^[A-Za-z0-9_.:*-]+$ ]] || { error '监听地址无效'; return 1; }
    [[ "$JENKINS_USER" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]] || { error 'Jenkins 运行用户名无效'; return 1; }
    if [[ "$DRY_RUN" == true ]]; then
        printf '[Dry-run] Jenkins 模式: %s，目录: %s，卸载: %s，升级: %s，清除数据: %s，重置密码: %s，启动: %s，停止: %s\n' "$INSTALL_MODE" "$INSTALL_DIR" "$UNINSTALL_MODE" "$UPGRADE_MODE" "$PURGE_MODE" "$RESET_PASSWORD_MODE" "$START_MODE" "$STOP_MODE"
        return 0
    fi

    # 管理命令
    if [[ "$STATUS_MODE" == true ]]; then
        show_status
        exit 0
    fi

    if [[ "$START_MODE" == true ]]; then
        start_jenkins
        exit 0
    fi

    if [[ "$STOP_MODE" == true ]]; then
        stop_jenkins
        exit 0
    fi

    if [[ "$RESTART_MODE" == true ]]; then
        restart_jenkins
        exit 0
    fi

    if [[ "$RESET_PASSWORD_MODE" == true ]]; then
        reset_password
        exit 0
    fi

    if [[ "$UPGRADE_MODE" == true ]]; then
        upgrade_jenkins
        exit 0
    fi

    if [[ "$UNINSTALL_MODE" == true ]]; then
        uninstall_jenkins
        exit 0
    fi

    # 安装模式
    info "Jenkins 安装"
    info "版本: $JENKINS_VERSION"
    info "安装目录: $INSTALL_DIR"
    info "HTTP 端口: $HTTP_PORT"
    info "运行用户: $JENKINS_USER"

    # 自动选择模式
    if [[ "$INSTALL_MODE" == "auto" ]]; then
        if docker_available; then
            INSTALL_MODE="docker"
            info "检测到 Docker，使用 Docker 模式"
        else
            INSTALL_MODE="host"
            info "Docker 不可用，使用主机模式"
        fi
    fi

    print_jenkins_status || true

    # 已安装则更新（按安装形态自动分支：compose→容器升级，war→主机升级）
    # 必须在端口冲突检测之前：Jenkins 自身占用端口时冲突检测会直接跳过安装
    if [[ -f "$INSTALL_DIR/docker-compose.yml" ]] || [[ -f "$INSTALL_DIR/jenkins.war" ]]; then
        info "检测到已安装 Jenkins，执行更新"
        upgrade_jenkins
        exit $?
    fi

    # 端口占用检测（可能修改 HTTP_PORT / AGENT_PORT）
    handle_port_conflict "$HTTP_PORT" "HTTP 端口" || exit 0
    handle_port_conflict "$AGENT_PORT" "Agent 端口" || exit 0

    # 显示最终端口（可能已被冲突处理修改）
    info "最终端口: HTTP=${HTTP_PORT}  Agent=${AGENT_PORT}"

    case "$INSTALL_MODE" in
        docker)
            if ! docker_available; then
                error "Docker 不可用"
                exit 1
            fi
            install_docker ;;
        host)
            install_host ;;
        *)
            error "未知安装模式: $INSTALL_MODE"
            exit 1 ;;
    esac

    ok "Jenkins 安装完成"
    info "访问地址: $(listen_url "$HTTP_LISTEN_ADDRESS" "$HTTP_PORT")"
    if [[ "$HTTP_LISTEN_ADDRESS" == "0.0.0.0" || "$HTTP_LISTEN_ADDRESS" == "*" || "$HTTP_LISTEN_ADDRESS" == "::" || "$HTTP_LISTEN_ADDRESS" == "[::]" ]]; then
        info "局域网访问: http://<studio-ip>:${HTTP_PORT}"
    fi
    
    if [[ "$AUTO_START" == true ]]; then
        if [ -f "$INSTALL_DIR/start.sh" ]; then
            info "自动启动 Jenkins..."
            bash "$INSTALL_DIR/start.sh"
            
            # 健康检查
            local url
            url=$(listen_url "$HTTP_LISTEN_ADDRESS" "$HTTP_PORT")
            health_check "$url" 60
        fi
    else
        if [ -f "$INSTALL_DIR/start.sh" ]; then
            info "启动: $INSTALL_DIR/start.sh"
            info "停止: $INSTALL_DIR/stop.sh"
            info "状态: $INSTALL_DIR/status.sh"
        fi
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
