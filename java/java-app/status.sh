#!/bin/bash

# 应用状态检查和管理脚本
# 显示所有应用状态列表，并支持通过编号或应用名进行批量启动/停止

set -euo pipefail

# --- 全局变量定义 ---
readonly CURRENT_DIR="$(cd "$(dirname "$0")" && pwd)"
SERVICES_BASE_DIR="${SERVICES_BASE_DIR:-$HOME/webapps}"
DEFAULT_SERVICE_SCOPE=""

# --- 颜色定义 ---
readonly COLOR_RESET=$'\033[0m'
readonly COLOR_RED=$'\033[31m'
readonly COLOR_GREEN=$'\033[32m'
readonly COLOR_YELLOW=$'\033[33m'
readonly COLOR_BLUE=$'\033[34m'
readonly COLOR_MAGENTA=$'\033[35m'
readonly COLOR_CYAN=$'\033[36m'
readonly COLOR_WHITE=$'\033[37m'
readonly COLOR_BOLD=$'\033[1m'
readonly COLOR_DIM=$'\033[2m'

# --- 全局选项变量 ---
SHOW_COLOR=true
SORT_BY="index"  # index, status, start_time, duration
FILTER_STATUS=""  # running, stopped, or empty for all
SHOW_DETAILS=false
WATCH_INTERVAL=""  # --watch 模式刷新间隔（秒）

init_default_scope() {
    # status.sh 同时存在于部署根目录和各服务 bin 目录：
    # - ~/webapps/status.sh：默认查看全部服务
    # - ~/webapps/<service>/bin/status.sh：无参数时默认只查看当前服务
    if [ "${CURRENT_DIR##*/}" != bin ]; then
        return
    fi

    local current_base
    current_base=$(basename "$CURRENT_DIR")
    if [ "$current_base" != "bin" ]; then
        return
    fi

    local service_dir
    service_dir="$(cd "$CURRENT_DIR/.." && pwd)"
    if [ ! -d "$service_dir/lib" ] && [ ! -f "$service_dir/$(basename "$service_dir").pid" ]; then
        return
    fi

    SERVICES_BASE_DIR="$(cd "$service_dir/.." && pwd)"
    DEFAULT_SERVICE_SCOPE="$(basename "$service_dir")"
}

show_help() {
    cat << EOF
应用状态检查和管理脚本，用于查看和批量管理应用

用法: $0 [选项] [命令]

选项:
  -n, --app-name <应用名>   选择应用；项目根目录支持模块路径（list/health）
  --format=json             list/health 返回 JSON 数组，--watch 每轮一行，不支持排序与详情
  READY_MODE=process|tcp|http  支持 READY_PORT、READY_URL 或服务 .env 中的同名配置
  -d, --base-dir <目录>      服务基础目录，默认: $HOME/webapps
  --color                    启用彩色输出 (默认)
  --no-color                 禁用彩色输出
  --sort-by <字段>           按字段排序: index(编号), status(状态), start_time(启动时间), duration(运行时长)
  --filter <状态>            过滤服务: running(运行), stopped(停止)
  --details                  显示详细信息
  --watch, -w [秒]           实时刷新模式，默认 2 秒刷新
  -h, --help                 显示此帮助信息

命令:
  list                       列出所有应用状态 (默认)
  start <应用名或编号>...    批量启动指定的应用
  stop <应用名或编号>...     批量停止指定的应用
  restart <应用名或编号>...  批量重启指定的应用（先停止再启动）
  health                     健康检查所有服务（/actuator/health）

示例:
  $0                         # 列出所有应用状态
  $0 list                    # 列出所有应用状态
  $0 --sort-by status list   # 按状态排序列出应用
  $0 --filter running list   # 只显示运行中的应用
  $0 --details list          # 显示详细信息
  $0 --watch 3               # 每 3 秒刷新状态列表
  $0 start <应用名>          # 启动指定应用
  $0 start 1 3 5            # 启动编号为1、3、5的应用
  $0 stop <应用名>          # 停止指定应用
  $0 stop 2 4               # 停止编号为2、4的应用
  $0 restart <应用名>       # 重启指定应用
  $0 restart 1 3            # 重启编号为1、3的应用
  $0 health                  # 健康检查所有服务

EOF
}

get_dependency_file() {
    if [ "${EXPLICIT_SCOPE:-false}" = true ]; then
        if [ -f "$SERVICES_BASE_DIR/.service-order.conf" ]; then printf '%s\n' "$SERVICES_BASE_DIR/.service-order.conf"; fi
        return 0
    fi
    if [ -f "$CURRENT_DIR/.service-order.conf" ]; then
        echo "$CURRENT_DIR/.service-order.conf"
    elif [ -f "${CURRENT_DIR%/*}/.service-order.conf" ]; then
        echo "${CURRENT_DIR%/*}/.service-order.conf"
    elif [ -n "$DEFAULT_SERVICE_SCOPE" ] && [ -f "$SERVICES_BASE_DIR/.service-order.conf" ]; then
        echo "$SERVICES_BASE_DIR/.service-order.conf"
    fi
}

# 通用日期格式化函数
format_current_time() {
    date '+%Y-%m-%d %H:%M:%S'
}

# 通用日志函数
log_message() {
    local level=$1
    shift
    case "$level" in
        "ERROR")
            printf "\033[31m%s\033[0m\n" "$(format_current_time) [$level] $*" >&2
            ;;
        "WARN")
            printf "\033[33m%s\033[0m\n" "$(format_current_time) [$level] $*" >&2
            ;;
        *)
            # INFO和其他级别正常显示
            echo "$(format_current_time) [$level] $*"
            ;;
    esac
}

# 通用服务列表获取函数
pom_main_class() {
    awk -v RS='<' -F'>' '
        $1 ~ /^[A-Za-z_][A-Za-z0-9_.-]*$/ {
            value=$2; gsub(/[[:space:]]/, "", value)
            if (value == "") next
            values[$1]=value
            if ($1 == "mainClass") main[++count]=value
        }
        END {
            for (i=1; i<=count; i++) {
                value=main[i]
                if (value ~ /^\$\{[A-Za-z_][A-Za-z0-9_.-]*\}$/) {
                    key=substr(value,3,length(value)-3)
                    if (key in values) value=values[key]
                }
                if (!seen[value]++) print value
            }
        }
    ' "$1"
}

development_pom_dirs() {
    local module=$1 child directory
    printf '%s\n' "$module"
    while IFS= read -r child; do
        [ -n "$child" ] || continue
        directory=$(cd "$module/$child" 2>/dev/null && pwd -P) || continue
        [[ "$directory" == "$module/"* && -f "$directory/pom.xml" ]] || continue
        development_pom_dirs "$directory"
    done < <(awk -v RS='<' -F'>' '$1=="module" {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2}' "$module/pom.xml")
}

is_development_application() {
    [ -f "$1/pom.xml" ] && [ -n "$(pom_main_class "$1/pom.xml")" ] &&
        [ "$(awk -v RS='<' -F'>' '$1 == "packaging" {gsub(/[[:space:]]/, "", $2); print $2; exit}' "$1/pom.xml")" != pom ]
}

development_output_dirs() {
    local module=$1 file configured=""
    printf '%s/target\n' "$module"
    for file in "$module/build.gradle" "$module/build.gradle.kts"; do
        [ -f "$file" ] || continue
        configured=$(sed -nE "s/^[[:space:]]*buildDir[[:space:]]*=[[:space:]]*['\"]([A-Za-z0-9_.-]+)['\"].*/\1/p; s/^[[:space:]]*layout\\.buildDirectory[[:space:]]*=[[:space:]]*file\\(['\"]([A-Za-z0-9_.-]+)['\"]\\).*/\1/p" "$file" | tail -1)
        configured=${configured:-build}
        case "$configured" in .|..|target) ;; *) printf '%s/%s\n' "$module" "$configured" ;; esac
        break
    done
}

get_service_list() {
    if [ "$DEV_STATUS" = true ]; then
        printf '%s\n' "$DEV_MODULES"; return 0
    fi
    local service_source=$1
    local service_array=()

    local dependency_file
    dependency_file=$(get_dependency_file)
    if [ "$service_source" = "config" ] && [ -n "$dependency_file" ]; then
        source "$dependency_file"
        service_array=("${SERVICE_DEPENDENCY_ORDER[@]}")
        echo "${service_array[*]}"
        return
    fi

    if [ ! -d "$SERVICES_BASE_DIR" ]; then
        # 服务基础目录不存在，尝试从进程获取服务列表
        # 获取所有运行的Java应用的进程信息，按启动时间排序
        while IFS= read -r line; do
            local pid=$(echo "$line" | awk '{print $2}')
            # 提取命令部分，使用awk从第6个字段开始提取
            local command=$(echo "$line" | awk '{for(i=6; i<=NF; i++) printf "%s", $i; if(i<NF) printf " "}')
            # 提取服务名，使用SERVICES_BASE_DIR变量
            if [[ "$command" =~ .*$SERVICES_BASE_DIR/([^/]+)/.* ]]; then
                local service_name="${BASH_REMATCH[1]}"
                # 检查是否已添加此服务
                local exists=false
                for existing_service in "${service_array[@]}"; do
                    if [[ "$existing_service" == "$service_name" ]]; then
                        exists=true
                        break
                    fi
                done
                if [[ "$exists" == false ]]; then
                    service_array+=("$service_name")
                fi
            fi
        done < <(ps -eo pid,lstart,command | grep java | grep "$SERVICES_BASE_DIR" | grep -v grep | sort -k2,3 -k4,5n -k6,6n -k7,7n -k8,8n)

        # 如果没有从进程获取到服务，尝试更通用的Java进程识别
        if [ ${#service_array[@]} -eq 0 ]; then
            while IFS= read -r line; do
                local pid=$(echo "$line" | awk '{print $2}')
                # 提取命令部分，使用awk从第6个字段开始提取
                local command=$(echo "$line" | awk '{for(i=6; i<=NF; i++) printf "%s", $i; if(i<NF) printf " "}')
                # 尝试从启动命令中提取应用名
                if [[ "$command" =~ .*target/([^/]+)[.]jar ]]; then
                    local service_name="${BASH_REMATCH[1]}"
                    local exists=false
                    for existing_service in "${service_array[@]}"; do
                        if [[ "$existing_service" == "$service_name" ]]; then
                            exists=true
                            break
                        fi
                    done
                    if [[ "$exists" == false ]]; then
                        service_array+=("$service_name")
                    fi
                elif [[ "$command" =~ .*Application ]]; then
                    # 如果没有jar文件名，尝试从其他方式提取服务名
                    local service_name="java_app_$(echo "$command" | { md5sum 2>/dev/null || md5 -r; } | cut -c1-8)"
                    local exists=false
                    for existing_service in "${service_array[@]}"; do
                        if [[ "$existing_service" == "$service_name" ]]; then
                            exists=true
                            break
                        fi
                    done
                    if [[ "$exists" == false ]]; then
                        service_array+=("$service_name")
                    fi
                fi
            done < <(ps -eo pid,lstart,command | grep java | grep -v grep | sort -k2,3 -k4,5n -k6,6n -k7,7n -k8,8n)
        fi
    else
        # 服务基础目录存在，列出目录中的所有服务
        for item in "$SERVICES_BASE_DIR"/*/; do
            if [ -d "$item" ]; then
                local service_name=$(basename "$item")
                service_array+=("$service_name")
            fi
        done
    fi

    echo "${service_array[*]}"
}

# 通用字符串去重，保留原始顺序。
# 兼容 macOS /bin/bash 3.2，不能使用 bash 4+ 的 declare -A。
unique_array() {
    local input_array=("$@")
    local unique_items=()

    for item in "${input_array[@]+"${input_array[@]}"}"; do
        local exists=false
        local unique_item
        for unique_item in "${unique_items[@]+"${unique_items[@]}"}"; do
            if [ "$unique_item" = "$item" ]; then
                exists=true
                break
            fi
        done
        [ "$exists" = false ] || continue
        unique_items+=("$item")
    done

    echo "${unique_items[@]+"${unique_items[@]}"}"
}

load_ordered_services() {
    local services=()
    if [ -n "$(get_dependency_file)" ]; then
        read -ra services <<< "$(get_service_list "config")"
    else
        read -ra services <<< "$(get_service_list "auto")"
    fi
    echo "${services[@]+"${services[@]}"}"
}

# 带颜色的输出函数
color_output() {
    local color=$1
    local text=$2
    if [ "$SHOW_COLOR" = true ]; then
        printf "%s%s%s\n" "${color}" "${text}" "${COLOR_RESET}"
    else
        echo "$text"
    fi
}

# 根据状态返回对应的颜色
get_status_color() {
    local status=$1
    case "$status" in
        "运行")
            echo "$COLOR_GREEN"
            ;;
        "停止")
            echo "$COLOR_RED"
            ;;
        *)
            echo "$COLOR_YELLOW"
            ;;
    esac
}

# 服务排序函数
sort_services() {
    local services=("$@")
    local sorted_services=()

    case "$SORT_BY" in
        "status")
            # 按状态排序
            local running_services=()
            local stopped_services=()

            for service in "${services[@]}"; do
                local service_pid=$(get_pid "$service")
                local status=$(get_status "$service" "$service_pid")
                if [ "$status" = "运行" ]; then
                    running_services+=("$service")
                else
                    stopped_services+=("$service")
                fi
            done

            # 合并数组
            sorted_services=("${running_services[@]}" "${stopped_services[@]}")
            ;;
        "start_time")
            # 按启动时间排序
            # 创建临时文件存储服务和启动时间戳
            local temp_file=$(mktemp)
            for service in "${services[@]}"; do
                local service_pid=$(get_pid "$service")
                local time_info=$(get_start_time_and_duration "$service_pid")
                local start_timestamp=$(echo "$time_info" | cut -d'|' -f2)
                echo "$start_timestamp $service" >> "$temp_file"
            done

            # 按时间戳排序
            while IFS= read -r line; do
                if [ -n "$line" ]; then
                    local service_name=$(echo "$line" | cut -d' ' -f2-)
                    sorted_services+=("$service_name")
                fi
            done < <(sort -n "$temp_file")

            rm -f "$temp_file"
            ;;
        "duration")
            # 按运行时长排序
            local temp_file=$(mktemp)
            for service in "${services[@]}"; do
                local service_pid=$(get_pid "$service")
                local time_info=$(get_start_time_and_duration "$service_pid")
                local duration_seconds=$(echo "$time_info" | cut -d'|' -f2)
                echo "$duration_seconds $service" >> "$temp_file"
            done

            # 按时长排序（降序）
            while IFS= read -r line; do
                if [ -n "$line" ]; then
                    local service_name=$(echo "$line" | cut -d' ' -f2-)
                    sorted_services+=("$service_name")
                fi
            done < <(sort -nr "$temp_file")

            rm -f "$temp_file"
            ;;
        *)
            # 默认按索引排序（原始顺序）
            sorted_services=("${services[@]}")
            ;;
    esac

    echo "${sorted_services[@]}"
}

# 过滤服务函数
filter_services() {
    local services=("$@")
    local filtered_services=()

    for service in "${services[@]}"; do
        local service_pid=$(get_pid "$service")
        local status=$(get_status "$service" "$service_pid")

        case "$FILTER_STATUS" in
            "running")
                if [ "$status" = "运行" ]; then
                    filtered_services+=("$service")
                fi
                ;;
            "stopped")
                if [ "$status" = "停止" ]; then
                    filtered_services+=("$service")
                fi
                ;;
            *)
                # 不过滤，添加所有服务
                filtered_services+=("$service")
                ;;
        esac
    done

    echo "${filtered_services[@]}"
}

log_info() { log_message "INFO" "$@"; }
log_warn() { log_message "WARN" "$@"; }
log_error() { log_message "ERROR" "$@"; }

# 获取服务的CPU使用率
get_cpu_usage() {
    local service_pid=$1
    if [ -z "$service_pid" ]; then
        echo "0.0"
        return
    fi

    if command -v ps >/dev/null 2>&1; then
        local cpu_usage=$(snapshot_field "$service_pid" 2 | tr -d ' ')
        if [ -n "$cpu_usage" ]; then
            echo "$cpu_usage"
        else
            echo "0.0"
        fi
    else
        echo "0.0"
    fi
}

# 获取服务的内存使用
get_memory_usage() {
    local service_pid=$1
    if [ -z "$service_pid" ]; then
        echo "0MB"
        return
    fi

    if command -v ps >/dev/null 2>&1; then
        # 获取RSS (Resident Set Size) 内存使用量（KB）
        local memory_kb=$(snapshot_field "$service_pid" 3 | tr -d ' ')
        if [ -n "$memory_kb" ]; then
            # 转换为MB
            local memory_mb=$((memory_kb / 1024))
            echo "${memory_mb}MB"
        else
            echo "0MB"
        fi
    else
        echo "0MB"
    fi
}

parse_memory_to_mb() {
    local value="$1"
    case "$value" in
        *GB)
            local number="${value%GB}"
            echo "$((number * 1024))"
            ;;
        *MB)
            echo "${value%MB}"
            ;;
        *KB)
            local number="${value%KB}"
            echo "$((number / 1024))"
            ;;
        *B)
            echo 0
            ;;
        *)
            echo "${value:-0}"
            ;;
    esac
}

# 错误退出函数
die() {
    log_error "$*"
    exit 1
}

# 获取应用PID（PID 文件优先，进程名匹配备选）
# 每轮仅保留 Java 的 PID 与 JAR，避免缓存或输出含凭据的 JVM 参数。
STATUS_MODULE=""
STATUS_FORMAT=table
DEV_STATUS=false
snapshot_field() {
    awk -F'|' -v pid="$1" -v col="$2" '$1==pid {print $col; exit}' <<< "$PROCESS_METRICS"
}

refresh_status_snapshot() {
    local raw
    raw=$(LC_ALL=C ps -ww -axo pid=,stat=,%cpu=,rss=,lstart=,etime=,args=) || { echo '读取进程快照失败，不能判定服务已停止' >&2; return 1; }
    PROCESS_METRICS=$(awk '$1>1 && $2 !~ /Z/ && $11 ~ /(^|\/)java$/ {
        print $1 "|" $3 "|" $4 "|" $5 " " $6 " " $7 " " $8 " " $9 "|" $10
    }' <<< "$raw")
    JAVA_ROWS=$(awk '$1>1 && $2 !~ /Z/ && $11 ~ /(^|\/)java$/ && index($0," -jar ") {
        pid=$1; sub(/^.* -jar /,""); if (match($0,/\.jar([[:space:]]|$)/)) $0=substr($0,1,RSTART+3)
        if ($0 ~ /\.jar$/) print pid "|" $0
    }' <<< "$raw")
    LISTEN_ROWS=""
    if command -v ss >/dev/null 2>&1; then
        LISTEN_ROWS=$(ss -Htlpn 2>/dev/null | awk '{port=$4; sub(/^.*:/,"",port); while(match($0,/pid=[0-9]+,/)){print substr($0,RSTART+4,RLENGTH-5),port;$0=substr($0,RSTART+RLENGTH)}}' || true)
    elif command -v lsof >/dev/null 2>&1; then
        LISTEN_ROWS=$(lsof -nP -iTCP -sTCP:LISTEN -Fpn 2>/dev/null | awk '/^p/{pid=substr($0,2)} /^n/{sub(/^.*:/,"");if($0~/^[0-9]+$/)print pid,$0}' || true)
    elif command -v netstat >/dev/null 2>&1; then
        LISTEN_ROWS=$(netstat -tlnp 2>/dev/null | awk '$7~/^[0-9]+\// {sub(/\/.*/,"",$7);sub(/^.*:/,"",$4);print $7,$4}' || true)
    fi
}

get_pid() {
    local service_name=$1 directory="$SERVICES_BASE_DIR/$1" pid jar preferred="" first=""
    [ ! -d "$directory" ] || directory=$(cd "$directory" && pwd -P)
    if [ -f "$directory/${directory##*/}.pid" ]; then preferred=$(cat "$directory/${directory##*/}.pid" 2>/dev/null || true); fi
    while IFS='|' read -r pid jar; do
        [ -n "$pid" ] || continue
        if [ "$DEV_STATUS" = true ]; then
            [[ "$jar" == "$directory/"* ]] || continue
            local output matched=false
            while IFS= read -r output; do
                case "$jar" in "$output/"*)
                    local relative=${jar#"$output/"}
                    if [[ "$relative" =~ ^(libs/)?[^/]+\.jar$ ]]; then matched=true; break; fi ;;
                esac
            done < <(development_output_dirs "$directory")
            [ "$matched" = true ] || continue
        else
            [[ "$jar" == "$directory/"* ]] || continue
        fi
        if [ "$pid" = "$preferred" ]; then printf '%s\n' "$pid"; return 0; fi
        [ -n "$first" ] || first=$pid
    done <<< "$JAVA_ROWS"
    printf '%s\n' "$first"
}

get_ports() {
    [ -n "$2" ] || return 0
    awk -v pid="$2" '$1==pid && $2~/^[0-9]+$/ {print $2}' <<< "$LISTEN_ROWS" | sort -nu | paste -sd, -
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

# 只读取三个探针配置字面值，不执行其他服务 .env 中的命令。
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

service_readiness() {
    local service=$1 pid=$2 ports=$3 mode=${READY_MODE:-} port=${READY_PORT:-} url=${READY_URL:-}
    local endpoint
    [ -n "$pid" ] || { echo STOPPED; return 1; }
    read_service_probe "$SERVICES_BASE_DIR" "$service"
    if [ -z "$mode" ]; then
        if [ -n "$url" ]; then mode=http
        elif [ -n "$port" ]; then mode=tcp
        elif [ -z "$ports" ]; then echo PROCESS_ONLY; return 0
        elif [[ "$ports" == *,* ]]; then echo PORT_REQUIRED; return 1
        else mode=http; port=$ports; fi
    fi
    case "$mode" in
        process) echo PROCESS_ONLY; return 0 ;;
        tcp) endpoint=$port ;;
        http) endpoint=${url:-http://127.0.0.1:$port/actuator/health} ;;
        *) echo INVALID_CONFIG; return 1 ;;
    esac
    if [ -n "$port" ] && [ -n "$ports" ] && [[ ",$ports," != *",$port,"* ]]; then echo PORT_MISMATCH; return 1; fi
    if probe_service "$mode" "$endpoint" 3; then
        if [ "$mode" = tcp ]; then echo TCP_UP; else echo UP; fi
    else echo NOT_READY; return 1; fi
}

report_services() {
    local action=$1 services=() service pid ports state check comma="" failed=0
    refresh_status_snapshot || return 1
    read -ra services <<< "$(load_ordered_services)"
    if [ -n "$DEFAULT_SERVICE_SCOPE" ]; then services=("$DEFAULT_SERVICE_SCOPE"); fi
    local reported=0
    if [ "$STATUS_FORMAT" = json ]; then printf '['; fi
    for service in ${services[@]+"${services[@]}"}; do
        [[ "$service" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ && "/$service/" != *"/../"* ]] || { echo '非法服务路径' >&2; return 2; }
        pid=$(get_pid "$service")
        if [ -n "$pid" ]; then state=running; else state=stopped; fi
        [ -z "$FILTER_STATUS" ] || [ "$FILTER_STATUS" = "$state" ] || continue
        ports=$(get_ports "$service" "$pid")
        reported=$((reported+1))
        check=NOT_CHECKED
        if [ "$action" = health ]; then
            check=$(service_readiness "$service" "$pid" "$ports") || failed=1
        fi
        if [ "$STATUS_FORMAT" = json ]; then
            printf '%s{"service":"%s","pid":%s,"ports":[%s],"state":"%s","health":"%s"}' "$comma" "$service" "${pid:-null}" "$ports" "$state" "$check"
            comma=,
        else
            printf '  %-20s PID=%s  %s\n' "$service" "${pid:--}" "$check"
        fi
    done
    if [ "$STATUS_FORMAT" = json ]; then printf ']\n'; fi
    if [ "$action" = health ] && [ "$reported" -eq 0 ]; then return 1; fi
    return "$failed"
}

render_services() {
    if [ "$STATUS_FORMAT" = json ] || [ "$1" = health ]; then report_services "$1"; return $?; fi
    refresh_status_snapshot || return 1
    list_services
}

format_duration() {
    local total_seconds=$1
    local days=0
    local hours=0
    local minutes=0
    local seconds=0

    if [ $total_seconds -ge 86400 ]; then
        days=$((total_seconds / 86400))
        total_seconds=$((total_seconds % 86400))
    fi

    if [ $total_seconds -ge 3600 ]; then
        hours=$((total_seconds / 3600))
        total_seconds=$((total_seconds % 3600))
    fi

    if [ $total_seconds -ge 60 ]; then
        minutes=$((total_seconds / 60))
        total_seconds=$((total_seconds % 60))
    fi

    seconds=$total_seconds

    # 构建运行时长字符串
    local duration_str=""
    if [ $days -gt 0 ]; then
        duration_str="${days}d "
    fi
    if [ $hours -gt 0 ]; then
        duration_str="${duration_str}${hours}h "
    fi
    if [ $minutes -gt 0 ]; then
        duration_str="${duration_str}${minutes}m "
    fi
    if [ $seconds -gt 0 ]; then
        duration_str="${duration_str}${seconds}s"
    fi

    # 如果所有时间单位都为0，至少显示0s
    if [ -z "$duration_str" ]; then
        duration_str="0s"
    fi

    echo "$duration_str"
}

# 将月份名称转换为数字，处理中英文月份
convert_month_to_number() {
    local month=$1
    local month_num=""

    case "$month" in
        "一月"|"Jan") month_num="01" ;;
        "二月"|"Feb") month_num="02" ;;
        "三月"|"Mar") month_num="03" ;;
        "四月"|"Apr") month_num="04" ;;
        "五月"|"May") month_num="05" ;;
        "六月"|"Jun") month_num="06" ;;
        "七月"|"Jul") month_num="07" ;;
        "八月"|"Aug") month_num="08" ;;
        "九月"|"Sep") month_num="09" ;;
        "十月"|"Oct") month_num="10" ;;
        "十一月"|"Nov") month_num="11" ;;
        "十二月"|"Dec") month_num="12" ;;
        *)
            # 如果是中文数字月份（如"12月"），提取数字并格式化
            if [[ "$month" =~ ^([0-9]+)月$ ]]; then
                month_num=$(printf "%02d" ${BASH_REMATCH[1]})
            else
                month_num="$month"
            fi
            ;;
    esac

    echo "$month_num"
}

# 获取应用启动时间和运行时长
get_start_time_and_duration() {
    local service_pid=$1

    if [ -z "$service_pid" ]; then
        echo "-|0|0s"
        return
    fi

    if command -v ps >/dev/null 2>&1; then
        # 获取进程启动时间
        local start_time_raw
        start_time_raw=$(snapshot_field "$service_pid" 4 | sed 's/^[[:space:]]*//')
        if [ -n "$start_time_raw" ]; then
            local formatted_start_time
            local start_timestamp=""

            # GNU date 与 BSD/macOS date 参数不同，这里分别兼容。
            if start_timestamp=$(date -d "$start_time_raw" +%s 2>/dev/null); then
                formatted_start_time=$(date -d "@$start_timestamp" "+%Y-%m-%d %H:%M:%S" 2>/dev/null)
            elif start_timestamp=$(date -j -f "%a %b %e %T %Y" "$start_time_raw" +%s 2>/dev/null); then
                formatted_start_time=$(date -r "$start_timestamp" "+%Y-%m-%d %H:%M:%S" 2>/dev/null)
            else
                # 兜底解析 lstart 的标准字段：Day Month Date HH:MM:SS YYYY。
                local month=$(echo "$start_time_raw" | awk '{print $2}')
                local date=$(echo "$start_time_raw" | awk '{print $3}')
                local time=$(echo "$start_time_raw" | awk '{print $4}')
                local year=$(echo "$start_time_raw" | awk '{print $5}')
                local month_num=$(convert_month_to_number "$month")

                if [ ${#date} -eq 1 ]; then
                    date="0$date"
                fi

                formatted_start_time="$year-$month_num-$date $time"
                start_timestamp=$(date -d "$formatted_start_time" +%s 2>/dev/null || date -j -f "%Y-%m-%d %H:%M:%S" "$formatted_start_time" +%s 2>/dev/null || echo "")
            fi

            if [ -n "$start_timestamp" ] && [ "$start_timestamp" -gt 0 ]; then
                local current_timestamp=$(date +%s)
                local total_seconds=$((current_timestamp - start_timestamp))

                # 使用通用函数格式化运行时长
                local duration_str=$(format_duration $total_seconds)

                # 返回启动时间和运行时长，用 | 分隔
                echo "$formatted_start_time|$total_seconds|$duration_str"
            else
                # 如果时间戳转换失败，使用ps的etime作为备选方案
                local elapsed_time=$(snapshot_field "$service_pid" 5)
                if [ -n "$elapsed_time" ]; then
                    # 解析 elapsed_time 格式 (可能为 dd-hh:mm:ss, hh:mm:ss, mm:ss, 或 dd 天)
                    local days=0
                    local hours=0
                    local minutes=0
                    local seconds=0

                    if [[ "$elapsed_time" =~ ^([0-9]+)-([0-9]+):([0-9]+):([0-9]+)$ ]]; then
                        # 格式: dd-hh:mm:ss
                        days=${BASH_REMATCH[1]}
                        hours=${BASH_REMATCH[2]}
                        minutes=${BASH_REMATCH[3]}
                        seconds=${BASH_REMATCH[4]}
                    elif [[ "$elapsed_time" =~ ^([0-9]+):([0-9]+):([0-9]+)$ ]]; then
                        # 格式: hh:mm:ss
                        hours=${BASH_REMATCH[1]}
                        minutes=${BASH_REMATCH[2]}
                        seconds=${BASH_REMATCH[3]}
                    elif [[ "$elapsed_time" =~ ^([0-9]+):([0-9]+)$ ]]; then
                        # 格式: mm:ss
                        minutes=${BASH_REMATCH[1]}
                        seconds=${BASH_REMATCH[2]}
                    elif [[ "$elapsed_time" =~ ^([0-9]+)-([0-9]+):([0-9]+)$ ]]; then
                        # 格式: dd-hh:mm
                        days=${BASH_REMATCH[1]}
                        hours=${BASH_REMATCH[2]}
                        minutes=${BASH_REMATCH[3]}
                    elif [[ "$elapsed_time" =~ ^([0-9]+)-00:00$ ]]; then
                        # 格式: dd-00:00 (表示天数)
                        days=${BASH_REMATCH[1]}
                    fi

                    # 计算总秒数
                    local total_seconds=$((days * 86400 + hours * 3600 + minutes * 60 + seconds))

                    # 使用通用函数格式化运行时长
                    local duration_str=$(format_duration $total_seconds)

                    # 返回启动时间和运行时长，用 | 分隔
                    echo "$formatted_start_time|$total_seconds|$duration_str"
                else
                    # 如果无法获取运行时间，只返回启动时间
                    echo "$formatted_start_time|0|0s"
                fi
            fi
        else
            echo "-|0|0s"
        fi
    else
        echo "-|0|0s"
    fi
}

# 检查应用状态
get_status() {
    local service_name=$1
    local service_pid=$2

    if [ -n "$service_pid" ]; then
        echo "运行"
    else
        echo "停止"
    fi
}

# 计算字符串的实际显示宽度
calculate_display_width() {
    local input="$1"
    if [ -z "$input" ]; then
        echo 0
        return
    fi

    # 使用 wc -m 获取字符数，wc -c 获取字节数
    local char_count=$(printf "%s" "$input" | wc -m)
    local byte_count=$(printf "%s" "$input" | wc -c)

    # 计算中文字符数量 (UTF-8编码下中文字符占3字节)
    # 这种计算方法对多字节字符有效
    local multi_byte_diff=$((byte_count - char_count))
    local chinese_chars=$((multi_byte_diff / 2))  # 每个中文字符比英文字符多2字节

    # 显示宽度：英文字符数量 + 中文字符数量 * 2
    local english_chars=$((char_count - chinese_chars))
    local display_width=$((english_chars + chinese_chars * 2))

    echo $display_width
}

# 列出所有应用状态
list_services() {
    log_info "正在获取应用状态列表..."

    # 从配置文件加载服务依赖顺序；缺省时从部署目录或进程发现。
    local service_source="配置文件"
    local service_array=()
    local dependency_file
    dependency_file=$(get_dependency_file)
    if [ -n "$dependency_file" ]; then
        # 使用配置文件中的服务列表
        read -ra service_array <<< "$(get_service_list "config")"
    else
        log_warn "未找到依赖顺序文件，按部署目录或进程发现服务"
        service_source="自动发现"
        read -ra service_array <<< "$(get_service_list "auto")"
    fi

    # 检查部署目录中实际存在的服务。若已有依赖顺序文件，则以配置为准，
    # 避免历史部署目录（如 admin/gateway/task）污染状态列表。
    local actual_services=()
    if [ "$DEV_STATUS" = false ] && [ -z "$dependency_file" ] && [ -d "$SERVICES_BASE_DIR" ]; then
        for item in "$SERVICES_BASE_DIR"/*/; do
            if [ -d "$item" ]; then
                local service_name=$(basename "$item")
                actual_services+=("$service_name")
            fi
        done
    fi

    # 合并所有服务（优先使用配置文件中的顺序或进程顺序，然后是实际存在的服务）
    local all_services=("${service_array[@]+"${service_array[@]}"}")
    for actual_service in "${actual_services[@]+"${actual_services[@]}"}"; do
        local found=false
        for configured_service in "${all_services[@]}"; do
            if [ "$configured_service" = "$actual_service" ]; then
                found=true
                break
            fi
        done
        if [ "$found" = false ]; then
            all_services+=("$actual_service")
        fi
    done

    # 去重并保留顺序
    read -ra unique_services <<< "$(unique_array "${all_services[@]+"${all_services[@]}"}")"

    if [ -n "$DEFAULT_SERVICE_SCOPE" ]; then
        unique_services=("$DEFAULT_SERVICE_SCOPE")
    fi

    # 应用过滤
    if [ -n "$FILTER_STATUS" ]; then
        read -ra unique_services <<< "$(filter_services "${unique_services[@]+"${unique_services[@]}"}")"
    fi

    # 应用排序
    if [ "$SORT_BY" != "index" ]; then
        read -ra unique_services <<< "$(sort_services "${unique_services[@]+"${unique_services[@]}"}")"
    fi

    # 预先计算每列的最大宽度，确保至少能容纳表头
    local header_index_width=$(calculate_display_width "编号")
    local header_service_name_width=$(calculate_display_width "应用名")
    local header_pid_width=$(calculate_display_width "PID")
    local header_ports_width=$(calculate_display_width "端口")
    local header_status_width=$(calculate_display_width "状态")
    local header_start_time_width=$(calculate_display_width "启动时间")
    local header_duration_width=$(calculate_display_width "运行时长")

    # 初始化每列的最大宽度为表头宽度
    local max_index_width=$header_index_width
    local max_service_name_width=$header_service_name_width
    local max_pid_width=$header_pid_width
    local max_ports_width=$header_ports_width
    local max_status_width=$header_status_width
    local max_start_time_width=$header_start_time_width
    local max_duration_width=$header_duration_width

    # 计算实际数据中的最大显示宽度
    local index=1
    for service_name in "${unique_services[@]+"${unique_services[@]}"}"; do
        # 计算编号显示宽度
        local current_index_width=$(calculate_display_width "$index")
        if [ $current_index_width -gt $max_index_width ]; then
            max_index_width=$current_index_width
        fi

        # 计算应用名显示宽度
        local current_service_name_width=$(calculate_display_width "$service_name")
        if [ $current_service_name_width -gt $max_service_name_width ]; then
            max_service_name_width=$current_service_name_width
        fi

        # 计算PID显示宽度
        local service_pid=$(get_pid "$service_name")
        local current_pid_width=1
        if [ -n "$service_pid" ]; then
            current_pid_width=$(calculate_display_width "$service_pid")
        fi
        if [ $current_pid_width -gt $max_pid_width ]; then
            max_pid_width=$current_pid_width
        fi

        # 计算端口显示宽度
        local ports=$(get_ports "$service_name" "$service_pid")
        local current_ports_width=$(calculate_display_width "$ports")
        if [ $current_ports_width -gt $max_ports_width ]; then
            max_ports_width=$current_ports_width
        fi

        # 计算状态显示宽度
        local status=$(get_status "$service_name" "$service_pid")
        local current_status_width=$(calculate_display_width "$status")
        if [ $current_status_width -gt $max_status_width ]; then
            max_status_width=$current_status_width
        fi

        # 计算时间信息
        local time_info=$(get_start_time_and_duration "$service_pid")
        local start_time=$(echo "$time_info" | cut -d'|' -f1)
        local duration_str=$(echo "$time_info" | cut -d'|' -f3)

        # 计算启动时间显示宽度
        local current_start_time_width=$(calculate_display_width "$start_time")
        if [ $current_start_time_width -gt $max_start_time_width ]; then
            max_start_time_width=$current_start_time_width
        fi

        # 计算运行时长显示宽度
        local current_duration_width=$(calculate_display_width "$duration_str")
        if [ $current_duration_width -gt $max_duration_width ]; then
            max_duration_width=$current_duration_width
        fi

        index=$((index + 1))
    done

    # 根据详细模式决定是否显示额外列
    if [ "$SHOW_DETAILS" = true ]; then
        # 计算额外列的宽度
        local header_cpu_width=$(calculate_display_width "CPU%")
        local header_memory_width=$(calculate_display_width "内存")
        local max_cpu_width=$header_cpu_width
        local max_memory_width=$header_memory_width

        # 重新计算宽度，包括额外列
        for service_name in "${unique_services[@]+"${unique_services[@]}"}"; do
            local service_pid=$(get_pid "$service_name")
            local cpu_usage=$(get_cpu_usage "$service_pid")
            local memory_usage=$(get_memory_usage "$service_pid")

            local current_cpu_width=$(calculate_display_width "$cpu_usage")
            if [ $current_cpu_width -gt $max_cpu_width ]; then
                max_cpu_width=$current_cpu_width
            fi

            local current_memory_width=$(calculate_display_width "$memory_usage")
            if [ $current_memory_width -gt $max_memory_width ]; then
                max_memory_width=$current_memory_width
            fi
        done

        # 为额外列增加一些填充
        max_cpu_width=$((max_cpu_width + 1))
        max_memory_width=$((max_memory_width + 1))

        # 使用动态宽度格式化输出（包含详细信息列）
        printf "%-${max_index_width}s %-$((max_service_name_width+3))s %-${max_pid_width}s %-$((max_ports_width+2))s %-${max_status_width}s %-${max_cpu_width}s %-${max_memory_width}s %-$((max_start_time_width+4))s %-${max_duration_width}s\n" "编号" "应用名" "PID" "端口" "状态" "CPU%" "内存" "启动时间" "运行时长"
        index=1
        for service_name in "${unique_services[@]+"${unique_services[@]}"}"; do
            local service_pid=$(get_pid "$service_name")
            local ports=$(get_ports "$service_name" "$service_pid")
            local status=$(get_status "$service_name" "$service_pid")
            local time_info=$(get_start_time_and_duration "$service_pid")
            local start_time=$(echo "$time_info" | cut -d'|' -f1)
            local duration_str=$(echo "$time_info" | cut -d'|' -f3)
            local cpu_usage=$(get_cpu_usage "$service_pid")
            local memory_usage=$(get_memory_usage "$service_pid")

            # 如果端口为空，显示"-"
            if [ -z "$ports" ]; then
                ports="-"
            fi

            # 根据颜色选项输出状态
            if [ "$SHOW_COLOR" = true ]; then
                local status_color=$(get_status_color "$status")
                printf "%-${max_index_width}s %-${max_service_name_width}s %-${max_pid_width}s %-${max_ports_width}s %-${max_status_width}s %-${max_cpu_width}s %-${max_memory_width}s %-${max_start_time_width}s %-${max_duration_width}s\n" "$index" "$service_name" "$service_pid" "$ports" "$(color_output "$status_color" "$status")" "$cpu_usage" "$memory_usage" "$start_time" "$duration_str"
            else
                printf "%-${max_index_width}s %-${max_service_name_width}s %-${max_pid_width}s %-${max_ports_width}s %-${max_status_width}s %-${max_cpu_width}s %-${max_memory_width}s %-${max_start_time_width}s %-${max_duration_width}s\n" "$index" "$service_name" "$service_pid" "$ports" "$status" "$cpu_usage" "$memory_usage" "$start_time" "$duration_str"
            fi
            index=$((index + 1))
        done
    else
        # 使用动态宽度格式化输出（基本模式）
        printf "%-${max_index_width}s %-$((max_service_name_width+3))s %-${max_pid_width}s %-$((max_ports_width+2))s %-${max_status_width}s %-$((max_start_time_width+4))s %-${max_duration_width}s\n" "编号" "应用名" "PID" "端口" "状态" "启动时间" "运行时长"
        index=1
        for service_name in "${unique_services[@]+"${unique_services[@]}"}"; do
            local service_pid=$(get_pid "$service_name")
            local ports=$(get_ports "$service_name" "$service_pid")
            local status=$(get_status "$service_name" "$service_pid")
            local time_info=$(get_start_time_and_duration "$service_pid")
            local start_time=$(echo "$time_info" | cut -d'|' -f1)
            local duration_str=$(echo "$time_info" | cut -d'|' -f3)
            # 如果端口为空，显示"-"
            if [ -z "$ports" ]; then
                ports="-"
            fi

            # 根据颜色选项输出状态
            if [ "$SHOW_COLOR" = true ]; then
                local status_color=$(get_status_color "$status")
                printf "%-${max_index_width}s %-${max_service_name_width}s %-${max_pid_width}s %-${max_ports_width}s %-${max_status_width}s %-${max_start_time_width}s %-${max_duration_width}s\n" "$index" "$service_name" "$service_pid" "$ports" "$(color_output "$status_color" "$status")" "$start_time" "$duration_str"
            else
                printf "%-${max_index_width}s %-${max_service_name_width}s %-${max_pid_width}s %-${max_ports_width}s %-${max_status_width}s %-${max_start_time_width}s %-${max_duration_width}s\n" "$index" "$service_name" "$service_pid" "$ports" "$status" "$start_time" "$duration_str"
            fi
            index=$((index + 1))
        done
    fi

    echo ""
    local service_source_desc
    if [ -n "$(get_dependency_file)" ]; then
        service_source_desc="配置文件"
    else
        service_source_desc="$service_source"
    fi

    # 显示过滤和排序信息
    local additional_info=""
    if [ -n "$FILTER_STATUS" ]; then
        case "$FILTER_STATUS" in
            "running") additional_info="(仅显示运行中服务)";;
            "stopped") additional_info="(仅显示已停止服务)";;
        esac
    fi
    if [ "$SORT_BY" != "index" ]; then
        local sort_desc=""
        case "$SORT_BY" in
            "status") sort_desc="按状态";;
            "start_time") sort_desc="按启动时间";;
            "duration") sort_desc="按运行时长";;
        esac
        if [ -n "$additional_info" ]; then
            additional_info="$additional_info, $sort_desc 排序"
        else
            additional_info="($sort_desc 排序)"
        fi
    fi

    if [ -n "$additional_info" ]; then
        log_info "总共 ${#unique_services[@]} 个应用 $additional_info"
    else
        log_info "总共 ${#unique_services[@]} 个应用"
    fi

    # 汇总行：运行数/停止数/总内存/总CPU
    local running_count=0 stopped_count=0 total_mem=0 total_cpu=0
    for service_name in "${unique_services[@]+"${unique_services[@]}"}"; do
        local service_pid=$(get_pid "$service_name")
        local status=$(get_status "$service_name" "$service_pid")
        if [ "$status" = "运行" ]; then
            running_count=$((running_count + 1))
            local cpu=$(get_cpu_usage "$service_pid")
            local mem=$(get_memory_usage "$service_pid")
            # 提取数值（去掉单位）
            local cpu_val=$(echo "$cpu" | sed 's/%$//')
            local mem_val=$(parse_memory_to_mb "$mem")
            [ -n "$cpu_val" ] && total_cpu=$(echo "$total_cpu + $cpu_val" | bc -l 2>/dev/null || echo "$total_cpu")
            [ -n "$mem_val" ] && total_mem=$((total_mem + mem_val))
        else
            stopped_count=$((stopped_count + 1))
        fi
    done
    printf "────────────────────────────────────────────────────────────────────────────────\n"
    printf "汇总: %d 服务 | 运行: %d | 停止: %d | 总内存: %.1fMB | 总CPU: %.1f%%\n" \
        "${#unique_services[@]}" "$running_count" "$stopped_count" "$total_mem" "$total_cpu"
}

# 通过编号解析服务名
resolve_service_by_index() {
    local index=$1
    local service_array=()

    # 获取服务列表
    read -ra service_array <<< "$(load_ordered_services)"

    if ((index >= 1 && index <= ${#service_array[@]})); then
        echo "${service_array[$((index-1))]}"
    else
        echo ""
    fi
}

# 解析服务名列表（支持编号和名称混合）
parse_service_list() {
    local input_list=("$@")
    local resolved_services=()
    
    for item in "${input_list[@]}"; do
        # 检查是否为数字（编号）
        if [[ "$item" =~ ^[0-9]+$ ]]; then
            local service_name
            service_name=$(resolve_service_by_index "$item")
            if [ -n "$service_name" ]; then
                resolved_services+=("$service_name")
            else
                log_error "无效的编号: $item"
                exit 1
            fi
        else
            # 假设是服务名称
            resolved_services+=("$item")
        fi
    done
    
    echo "${resolved_services[@]}"
}

service_command_descendants() {
    local parent="$1" child
    while IFS= read -r child; do
        [[ "$child" =~ ^[0-9]+$ ]] || continue
        service_command_descendants "$child"
        printf '%s\n' "$child"
    done < <(pgrep -P "$parent" 2>/dev/null || true)
}

# 限制本次启停命令；超时只清理该命令创建的进程树。
run_service_with_timeout() {
    local seconds="$1"; shift
    "$@" &
    local worker=$! deadline=$((SECONDS + seconds)) child index worker_started
    worker_started=$(ps -p "$worker" -o lstart= 2>/dev/null || true)
    local children=() child_started=()
    while kill -0 "$worker" 2>/dev/null; do
        if (( SECONDS >= deadline )); then
            while IFS= read -r child; do
                children+=("$child")
                child_started+=("$(ps -p "$child" -o lstart= 2>/dev/null || true)")
            done < <(service_command_descendants "$worker")
            kill -TERM "$worker" ${children[@]+"${children[@]}"} 2>/dev/null || true
            sleep 1
            for ((index=0; index<${#children[@]}; index++)); do
                child="${children[$index]}"
                # 同时核对启动时间，避免给已经复用的 PID 发信号。
                if [[ -n "${child_started[$index]}" && "$(ps -p "$child" -o lstart= 2>/dev/null || true)" == "${child_started[$index]}" ]]; then kill -KILL "$child" 2>/dev/null || true; fi
            done
            if [[ -n "$worker_started" && "$(ps -p "$worker" -o lstart= 2>/dev/null || true)" == "$worker_started" ]]; then kill -KILL "$worker" 2>/dev/null || true; fi
            wait "$worker" 2>/dev/null || true
            return 124
        fi
        sleep 0.2
    done
    if wait "$worker"; then return 0; else return $?; fi
}

start_services() {
    local services_to_start=("$@")
    local failed=0
    
    log_info "开始批量启动服务: ${services_to_start[*]}"
    
    for service in "${services_to_start[@]}"; do
        local service_dir="${SERVICES_BASE_DIR}/${service}"
        
        if [ ! -d "$service_dir" ]; then
            log_error "服务目录不存在: $service_dir"
            failed=1
            continue
        fi
        
        local start_script="${service_dir}/bin/start.sh"
        if [ ! -f "$start_script" ]; then
            log_error "启动脚本不存在: $start_script"
            failed=1
            continue
        fi
        
        log_info "启动服务: $service"
        if run_service_with_timeout 120 "$start_script" </dev/null; then
            log_info "服务 $service 启动命令已发送"
        else
            log_error "服务 $service 启动失败或超时（120s）"
            failed=1
        fi
    done
    return "$failed"
}

# 批量停止服务
stop_services() {
    local services_to_stop=("$@")
    local failed=0
    
    log_info "开始批量停止服务: ${services_to_stop[*]}"
    
    # 反向停止，优先按照部署顺序的逆序；没有顺序配置时使用自动发现顺序。
    local service_array=()
    read -ra service_array <<< "$(load_ordered_services)"

    local selected_services=()
    for service in "${services_to_stop[@]}"; do
        selected_services+=("$service")
    done

    local reversed_services=()
    for ((i=${#service_array[@]}-1; i>=0; i--)); do
        local ordered_service="${service_array[$i]}"
        for service in "${selected_services[@]}"; do
            if [ "$service" = "$ordered_service" ]; then
                reversed_services+=("$service")
                break
            fi
        done
    done
    for service in "${selected_services[@]}"; do
        local found=false
        for ordered_service in "${reversed_services[@]}"; do
            if [ "$service" = "$ordered_service" ]; then
                found=true
                break
            fi
        done
        if [ "$found" = false ]; then
            reversed_services+=("$service")
        fi
    done
    
    for service in "${reversed_services[@]}"; do
        local service_dir="${SERVICES_BASE_DIR}/${service}"
        
        if [ ! -d "$service_dir" ]; then
            log_error "服务目录不存在: $service_dir"
            continue
        fi
        
        local stop_script="${service_dir}/bin/stop.sh"
        if [ ! -f "$stop_script" ]; then
            log_error "停止脚本不存在: $stop_script"
            failed=1
            continue
        fi
        
        log_info "停止服务: $service"
        if run_service_with_timeout 120 "$stop_script"; then
            log_info "服务 $service 停止命令已发送"
        else
            log_error "服务 $service 停止失败或超时（120s）"
            failed=1
        fi
    done
    return "$failed"
}

# 主函数
# 各脚本独立分发。锁位于服务目录之外，目录切换、强制重启和回滚期间由调用方持有。
OWNED_SERVICE_LOCKS=()
release_service_locks() {
    local path
    for path in ${OWNED_SERVICE_LOCKS[@]+"${OWNED_SERVICE_LOCKS[@]}"}; do
        [ "$(cat "$path/pid" 2>/dev/null || true)" = "$$" ] || continue
        rm -f -- "$path/pid" && rmdir -- "$path" 2>/dev/null || true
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

trap release_service_locks EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

main() {
    local EXPLICIT_SCOPE=false INITIAL_STATUS_BASE=$SERVICES_BASE_DIR
    init_default_scope "$@"

    # 参数解析
    local services_base_dir="$SERVICES_BASE_DIR"
    local command="list"
    if [ -n "$DEFAULT_SERVICE_SCOPE" ]; then services_base_dir="$SERVICES_BASE_DIR"; fi
    local command_args=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--app-name)
                [[ "$#" -ge 2 && -n "$2" && "$2" != -* ]] || die '缺少应用名'
                [ -z "$STATUS_MODULE" ] || die "不能重复指定应用名"
                STATUS_MODULE=$2; shift 2 ;;
            --format=*) STATUS_FORMAT=${1#*=}; shift ;;
            --format) [ "$#" -ge 2 ] || die '缺少输出格式'; STATUS_FORMAT=$2; shift 2 ;;
            -d|--base-dir)
                DEFAULT_SERVICE_SCOPE=""
                EXPLICIT_SCOPE=true
                services_base_dir="$2"
                SERVICES_BASE_DIR="$services_base_dir"
                shift 2
                ;;
            --color)
                SHOW_COLOR=true
                shift
                ;;
            --no-color)
                SHOW_COLOR=false
                shift
                ;;
            --sort-by)
                SORT_BY="$2"
                shift 2
                ;;
            --filter)
                FILTER_STATUS="$2"
                shift 2
                ;;
            --details)
                SHOW_DETAILS=true
                shift
                ;;
            --watch|-w)
                WATCH_INTERVAL=2
                shift
                if [[ $# -gt 0 && "$1" =~ ^[0-9]+$ ]]; then WATCH_INTERVAL="$1"; shift; fi
                [[ "$WATCH_INTERVAL" =~ ^[1-9][0-9]*$ ]] || die '刷新间隔必须为正整数'
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            list|start|stop|restart|health)
                command="$1"
                shift
                # 收集命令参数
                while [[ $# -gt 0 && "$1" != -* ]]; do
                    command_args+=("$1")
                    shift
                done
                ;;
            *)
                die "未知参数或命令: $1。使用 -h 查看帮助。"
                ;;
        esac
    done
    
    # --watch 模式：循环刷新列表
    case "$STATUS_FORMAT" in table|json) ;; *) die '输出格式仅支持 table 或 json' ;; esac
    if [ "$STATUS_FORMAT" = json ] && [ "$SHOW_DETAILS" = true ]; then die "JSON 不支持 --details"; fi
    if [ "$STATUS_FORMAT" = json ]; then SHOW_COLOR=false; fi
    if [ "$STATUS_FORMAT" = json ] && [ "$SORT_BY" != index ]; then die "JSON 使用服务依赖顺序，不支持 --sort-by"; fi
    if [ "$command" != list ] && [ "$command" != health ]; then
        if [ -n "$STATUS_MODULE" ]; then
            [[ "$STATUS_MODULE" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ && ! "$STATUS_MODULE" =~ ^[0-9]+$ ]] || die '启停需要明确的部署服务名'
            [ "${#command_args[@]}" -eq 0 ] || die '应用名和位置参数不能混用'
            if [ -f "$CURRENT_DIR/pom.xml" ] && [ "$EXPLICIT_SCOPE" = false ]; then die '开发模式启停请使用 start.sh 或 stop.sh'; fi
            command_args=("$STATUS_MODULE")
            STATUS_MODULE=""
        fi
        [ -z "$STATUS_MODULE" ] && [ "$STATUS_FORMAT" = table ] && [ -z "$WATCH_INTERVAL" ] || die '模块、JSON 和刷新参数仅适用于 list 或 health'
    elif [ -f "$CURRENT_DIR/pom.xml" ] && [ "$SERVICES_BASE_DIR" = "$INITIAL_STATUS_BASE" ] && [ "$EXPLICIT_SCOPE" = false ]; then
        DEV_STATUS=true
        SERVICES_BASE_DIR=$(cd "$CURRENT_DIR" && pwd -P)
        local module rel found=()
        while IFS= read -r module; do
            is_development_application "$module" || continue
            rel=${module#"$SERVICES_BASE_DIR"/}
            [ "$module" != "$SERVICES_BASE_DIR" ] || rel=.
            [ -z "$STATUS_MODULE" ] || [ "$rel" = "$STATUS_MODULE" ] || [ "${module##*/}" = "$STATUS_MODULE" ] || continue
            [[ "$rel" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]] || die '模块路径包含不支持的字符'
            found+=("$rel")
        done < <(development_pom_dirs "$SERVICES_BASE_DIR" | awk '!seen[$0]++')
        [ "${#found[@]}" -gt 0 ] || die '未找到可启动模块'
        if [ -n "$STATUS_MODULE" ] && [ "${#found[@]}" -ne 1 ]; then die '模块名称不唯一，请指定相对路径'; fi
        DEV_MODULES="${found[*]}"
    elif [ -n "$STATUS_MODULE" ]; then
        [[ "$STATUS_MODULE" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ ]] || die '无效应用名'
        [ -d "$SERVICES_BASE_DIR/$STATUS_MODULE" ] || die '服务目录不存在'
        DEFAULT_SERVICE_SCOPE="$STATUS_MODULE"
    fi
    if [ -n "$WATCH_INTERVAL" ]; then
        while true; do
            if [ "$STATUS_FORMAT" != json ]; then clear 2>/dev/null || printf "\n"; fi
            render_services "$command" || { [ "$command" = health ] || return 1; }
            sleep "$WATCH_INTERVAL"
        done
    fi

    case "$command" in
        list)
            render_services list
            ;;
        start)
            if [ ! -d "$services_base_dir" ]; then
                die "服务基础目录不存在: $services_base_dir"
            fi
            if [ ${#command_args[@]} -eq 0 ]; then
                die "启动命令需要至少一个服务名或编号"
            fi
            local start_list
            start_list=$(parse_service_list "${command_args[@]}")
            start_services $start_list
            ;;
        stop)
            if [ ! -d "$services_base_dir" ]; then
                die "服务基础目录不存在: $services_base_dir"
            fi
            if [ ${#command_args[@]} -eq 0 ]; then
                die "停止命令需要至少一个服务名或编号"
            fi
            local stop_list
            stop_list=$(parse_service_list "${command_args[@]}")
            stop_services $stop_list
            ;;
        restart)
            if [ ! -d "$services_base_dir" ]; then
                die "服务基础目录不存在: $services_base_dir"
            fi
            if [ ${#command_args[@]} -eq 0 ]; then
                die "重启命令需要至少一个服务名或编号"
            fi
            local restart_list
            restart_list=$(parse_service_list "${command_args[@]}")
            log_info "重启服务: $restart_list"
            local lock_target
            for lock_target in $restart_list; do
                [[ "$lock_target" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ ]] || die '无效服务名'
                acquire_service_lock "$SERVICES_BASE_DIR/$lock_target" || return 1
            done
            stop_services $restart_list
            sleep 2
            start_services $restart_list
            ;;
        health) render_services health ;;
        *)
            die "未知命令: ${command}。使用 -h 查看帮助。"
            ;;
    esac
}

# 执行主函数
main "$@"
