#!/bin/bash

# 跨平台磁盘清理脚本
# 安全清理用户缓存、临时文件和下载内容
# 支持Linux和macOS系统
# 不会删除系统文件或重要数据
#
# 用法:
#   交互模式:    ./disk-clean.sh
#   安全清理:    ./disk-clean.sh --safe          (执行所有默认选中的安全清理项, 纯缓存无风险; --auto 为别名)
#   全部清理:    ./disk-clean.sh --all           (执行所有项, 含高风险)
#   自定义编号:  ./disk-clean.sh --run 1,2,6     (按编号执行)
#   预演不删:    ./disk-clean.sh --dry-run --safe
#   Jenkins:     ./disk-clean.sh --jenkins --jenkins-jobs my-job --dry-run
#   安装定时:    ./disk-clean.sh --install-cron [--schedule "0 3 * * 0"] [--mode safe|auto]
#   移除定时:    ./disk-clean.sh --remove-cron
#   查看定时:    ./disk-clean.sh --list-cron
#   查看帮助:    ./disk-clean.sh --help
#   启动器清理:  ./disk-clean.sh --run 17    (清理重复/失效 .desktop 入口，自动提权)
#   Maven 标记:   ./disk-clean.sh --run 18    (只清理过期失败下载标记，保留制品)

set -o pipefail  # 只对管道的返回值进行严格检查，不因单个命令失败退出

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# 系统检测函数
detect_os() {
    case "$(uname -s)" in
        Darwin*)
            echo "macOS"
            ;;
        Linux*)
            echo "Linux"
            ;;
        *)
            echo "Unknown"
            ;;
    esac
}

# 系统详细检测函数（用于检测不同Linux发行版）
detect_distro() {
    if [[ "$OS_TYPE" != "Linux" ]]; then
        return 1
    fi
    
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        echo "$ID"
    else
        echo "unknown"
    fi
}

OS_TYPE=$(detect_os)
DISTRO=$(detect_distro || echo "unknown")  # 确保即使函数返回非零值也不会导致脚本退出
SCRIPT_NAME="磁盘清理工具"

# 早期 CLI 分流: 纯信息/管理类参数 (help/list/list-cron/install/remove) 跳过 banner/df
EARLY_ACTION=""
EARLY_MODE=""
EARLY_QUIET=0
EARLY_JSON=0
EARLY_SCHEDULE="0 3 * * 0"
EARLY_CRON_MODE="safe"
{
    _early_args=("$@")
    _i=0
    while (( _i < ${#_early_args[@]} )); do
        _a="${_early_args[_i]}"
        case "$_a" in
            -h|--help)                EARLY_ACTION="help" ;;
            --list|--list-menu)       EARLY_ACTION="list-menu" ;;
            --list-cron)              EARLY_ACTION="list-cron" ;;
            --install-cron)           EARLY_ACTION="install-cron" ;;
            --remove-cron|--uninstall-cron) EARLY_ACTION="remove-cron" ;;
            --auto|--default|--safe)    EARLY_MODE="safe" ;;
            --all)                    EARLY_MODE="all" ;;
            --run)                    EARLY_MODE="${_early_args[_i+1]}"; ((_i++)) ;;
            --jenkins)                EARLY_MODE="jenkins" ;;
            --jenkins-url|--jenkins-jobs|--jenkins-keep|--jenkins-days) ((_i++)) ;;
            --jenkins-generated)      : ;;
            --dry-run)                : ;;
            --json)                   EARLY_JSON=1 ;;
            --quiet|-q)               EARLY_QUIET=1 ;;
            --schedule)               EARLY_SCHEDULE="${_early_args[_i+1]}"; ((_i++)) ;;
            --mode)                   EARLY_CRON_MODE="${_early_args[_i+1]}"; ((_i++)) ;;
        esac
        ((_i++))
    done
}

# 对于纯管理/信息 ACTION, 不打 banner，直接跳到完整解析
case "$EARLY_ACTION" in
    help|list-menu|list-cron|remove-cron|install-cron) ;;
    *)
        if [[ "$EARLY_QUIET" -eq 1 || "$EARLY_JSON" -eq 1 ]]; then
            # quiet/json 模式仍需提供函数，避免后续 run_non_interactive 调用未定义
            show_disk_usage() { :; }
        else
            # 启动时只打标题；快速命令见 --help，磁盘情况移到扫描完成后再显示
            echo -e "${BLUE}${SCRIPT_NAME}${NC}"

            # 一次 df 输出一行摘要，供扫描完成/清理结束时显示
            show_disk_usage() {
                df -h "$HOME" 2>/dev/null | awk 'NR==2 {printf "  当前可用: %s (已用 %s)\n", $4, $5}'
            }
        fi
        ;;
esac

# 检查是否有足够权限执行某些操作
check_permissions() {
    # 检查是否可以访问用户目录
    if [[ ! -r "$HOME" ]]; then
        echo -e "${RED}错误: 没有权限访问 $HOME 目录${NC}"
        exit 1
    fi
}

check_permissions

# 单次提权机制 - 避免多次输入 sudo 密码

# 是否已完成一次管理员授权
SUDO_READY=0

# 确保已获得一次管理员授权（仅首次请求密码，之后复用 sudo 时间戳缓存）
# 并在后台定时刷新时间戳，保证长时间清理过程中不再提示密码
# 用法: ensure_sudo [hint_command]  — 非交互模式下如传入 hint 命令则只输出不执行
ensure_sudo() {
    if [[ $SUDO_READY -eq 1 ]]; then
        return 0
    fi
    # 已以 root 运行则无需提权
    if [[ $EUID -eq 0 ]]; then
        SUDO_READY=1
        return 0
    fi
    # 已有缓存授权或配置了无密码 sudo，直接标记就绪
    if sudo -n true 2>/dev/null; then
        SUDO_READY=1
        return 0
    fi
    # 非交互模式不能安全读取密码，避免 sudo -v 阻塞或输出误导性提示
    # 策略: 不执行提权命令, 仅输出需要手动运行的命令
    if [[ ! -t 0 || ! -t 1 ]]; then
        if [[ -n "${1:-}" ]]; then
            echo -e "  ${YELLOW}⏭ 需要提权 (非交互模式已跳过)，请手动执行:${NC}"
            echo -e "    ${GREEN}sudo ${1}${NC}"
        else
            echo -e "  ${YELLOW}-${NC} 非交互模式未检测到可用 sudo 授权，跳过需要提权的操作"
        fi
        return 1
    fi
    echo -e "\n${YELLOW}以下操作需要管理员权限，请输入密码 (仅需一次):${NC}"
    if ! sudo -v; then
        echo -e "  ${RED}✗${NC} 管理员授权失败，跳过需要提权的操作"
        return 1
    fi
    SUDO_READY=1
    # 后台每 60 秒刷新一次 sudo 时间戳，避免长时间清理时再次提示密码
    ( while kill -0 $$ 2>/dev/null; do sudo -n true 2>/dev/null; sleep 60; done ) &
}

# 大小缓存机制 - 提升扫描性能

# 缓存有效时间（秒）
CACHE_TTL=30

# 简单缓存机制（兼容 bash 3.x）
# 不能放在 /tmp：清理临时文件时会把缓存目录自身删掉，导致后续 get_dir_size
# 写入缓存时报“没有那个文件或目录”。放到用户缓存区并加隐藏前缀，避免被
# “清理用户应用缓存”的 -not -name '.*' 规则扫到。
CACHE_DIR="${HOME}/.cache/.disk_cleanup_cache"
mkdir -p "$CACHE_DIR" 2>/dev/null || CACHE_DIR="${TMPDIR:-/tmp}/.disk_cleanup_cache_$$"
mkdir -p "$CACHE_DIR" 2>/dev/null || true

# 获取当前时间戳（兼容 macOS/BSD）
get_timestamp() {
    date +%s
}

format_size_kb() {
    local size_kb="${1:-0}"
    [[ "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
    awk -v k="$size_kb" 'BEGIN {
        if (k >= 1048576) printf "%.1fGB", k/1048576;
        else if (k >= 1024) printf "%.1fMB", k/1024;
        else printf "%dKB", k;
    }'
}

is_estimated_size() {
    [[ "${1:-}" =~ ^[0-9]+(\.[0-9]+)?(KB|MB|GB)$ ]]
}

normalize_scan_size() {
    local size="${1:-}"
    case "$size" in
        ""|"N/A"|"unknown"|"Unknown"|"未知") echo "未估算" ;;
        *) echo "$size" ;;
    esac
}

is_selectable_scan_size() {
    local size
    size=$(normalize_scan_size "${1:-}")
    case "$size" in
        ""|"0KB"|"未估算"|"工具"|"批量"|"扫描失败"|"权限不足/未估算"|超时*) return 1 ;;
        *) return 0 ;;
    esac
}

# 扫描阶段不申请交互式管理员授权；仅使用现有授权。
scan_protected_dir_size() {
    local dir="$1" output
    if output=$(du -sk "$dir" 2>/dev/null) || output=$(sudo -n du -sk "$dir" 2>/dev/null); then
        local kb
        kb=$(printf '%s\n' "$output" | awk 'NR==1 {print $1}')
        if [[ "$kb" =~ ^[0-9]+$ ]]; then
            format_size_kb "$kb"
            return
        fi
    fi
    printf '%s\n' '权限不足/未估算'
}

app_cleanup_label() {
    local sub_path="$1"
    case "$sub_path" in
        logs|Logs|*/logs|*/Logs) echo "日志目录 ($sub_path)" ;;
        vm/images|*/vm/images|*/ai-agent/vm/images|ModularData/ai-agent/vm/images) echo "虚拟机镜像目录 ($sub_path)" ;;
        Caches|*/Caches|cache|Cache|*/cache|*/Cache) echo "缓存目录 ($sub_path)" ;;
        *) echo "规则匹配目录 ($sub_path)" ;;
    esac
}

# 获取文件修改时间（秒）。注意 GNU stat 的 -f 是 --file-system，
# 在 Linux 上会输出整段文件系统信息而非时间戳；BSD/macOS 的 -f 才是取时间戳。
stat_mtime() {
    local file="$1"
    if [[ "$OS_TYPE" == "Linux" ]]; then
        stat -c %Y "$file" 2>/dev/null
    else
        stat -f %m "$file" 2>/dev/null
    fi
}

# 清理过期缓存
clean_expired_cache() {
    local current_time=$(get_timestamp)
    find "$CACHE_DIR" -type f -name "*.cache" 2>/dev/null | while read -r cache_file; do
        local cache_time=$(stat_mtime "$cache_file")
        [[ "$cache_time" =~ ^[0-9]+$ ]] || continue
        if (( current_time - cache_time > CACHE_TTL )); then
            rm -f "$cache_file" 2>/dev/null
        fi
    done
}

# 获取目录大小的函数，兼容不同系统的 du 命令行为
# 支持缓存以提升性能
get_dir_size() {
    local dir="$1"
    local use_cache="${2:-true}"

    [[ -e "$dir" ]] || { echo "0KB"; return; }
    
    # 生成缓存键（目录路径的哈希）
    local cache_key
    if command -v md5sum >/dev/null 2>&1; then
        cache_key=$(echo "$dir" | md5sum 2>/dev/null | cut -d' ' -f1)
    elif command -v md5 >/dev/null 2>&1; then
        cache_key=$(echo "$dir" | md5 -q 2>/dev/null)
    else
        cache_key=$(echo "$dir" | tr '/' '_')
    fi
    local cache_file="$CACHE_DIR/${cache_key}.cache"
    
    # 检查缓存
    if [[ "$use_cache" == "true" && -f "$cache_file" ]]; then
        local cache_time=$(stat_mtime "$cache_file")
        local current_time=$(get_timestamp)
        if [[ "$cache_time" =~ ^[0-9]+$ ]] && (( current_time - cache_time <= CACHE_TTL )); then
            normalize_scan_size "$(cat "$cache_file" 2>/dev/null)"
            return
        fi
    fi
    
    # 获取 KB 大小（比字节更精确，避免大数溢出）
    local size_kb
    size_kb=$(du -sk "$dir" 2>/dev/null | cut -f1)
    [[ "$size_kb" =~ ^[0-9]+$ ]] || { echo "0KB"; return; }
    
    # 使用 awk 进行单位转换（比 bc 更快且无需外部依赖）
    local result
    result=$(format_size_kb "$size_kb")
    
    # 存入缓存
    echo "$result" > "$cache_file"
    
    echo "$result"
}

# 获取目录大小（KB 数值，用于排序比较）
get_dir_size_kb() {
    local dir="$1"
    [[ -d "$dir" ]] || { echo "0"; return; }
    du -sk "$dir" 2>/dev/null | cut -f1 || echo "0"
}

# 合并 du 调用，减少大量小目录/文件的进程启动开销。
scan_paths_kb() {
    local path paths=()
    for path in "$@"; do
        [[ -e "$path" || -L "$path" ]] && paths+=("$path")
    done
    if [[ ${#paths[@]} -eq 0 ]]; then
        echo 0
        return
    fi
    printf '%s\0' "${paths[@]}" | xargs -0 du -sk 2>/dev/null |
        awk '$1 ~ /^[0-9]+$/ {sum+=$1} END {printf "%.0f\n", sum+0}'
}

scan_find_kb() {
    local root="$1"
    shift
    [[ -d "$root" ]] || { echo 0; return; }
    # find -exec ... + 自行按系统参数长度限制分批，避免逐文件启动 du。
    find "$root" "$@" -exec du -sk {} + 2>/dev/null |
        awk '$1 ~ /^[0-9]+$/ {sum+=$1} END {printf "%.0f\n", sum+0}'
}

# 辅助函数 - 减少代码重复

# 统一的确认函数
confirm_action() {
    local message="$1"
    local size="${2:-}"

    # 扫描结果已整体确认 (用户按回车执行) 后, 执行阶段不再逐项重复确认
    [[ "${CLEANUP_CONFIRMED:-0}" == "1" ]] && { echo -e "  - ${YELLOW}✓${NC} ${message}${size:+ (大小: ${YELLOW}${size}${NC})}"; return 0; }

    # 先显示带颜色的消息
    if [[ -n "$size" ]]; then
        echo -ne "  - 确认${message} (大小: ${YELLOW}${size}${NC})"
    else
        echo -ne "  - 确认${message}"
    fi

    # 再读取输入
    read -r -p "? [y/N] " response
    [[ "$response" =~ ^[Yy]$ ]]
}

# 必须显式确认的操作：忽略 CLEANUP_CONFIRMED（即使扫描结果已整体确认也不自动放行）。
# 用于不可逆/会中断工具的操作（如删除会话历史、删除 Hermes 安装目录）：
# 即使主流程已按回车整体确认，仍逐项询问，避免误删。
confirm_action_always() {
    local message="$1"
    local size="${2:-}"
    # 非交互终端无法读取确认，保守跳过需显式确认的操作
    if [[ ! -t 0 ]]; then
        echo -e "  ${YELLOW}⏭${NC} ${message} (非交互模式跳过需显式确认的操作)"
        return 1
    fi
    if [[ -n "$size" ]]; then
        echo -ne "  - 确认${message} (大小: ${YELLOW}${size}${NC})"
    else
        echo -ne "  - 确认${message}"
    fi
    read -r -p "? [y/N] " response
    [[ "$response" =~ ^[Yy]$ ]]
}

# 组合项内部的“附加项”确认（仅限可恢复/可重建的缓存类操作）：
# 扫描清单已整体确认 (CLEANUP_CONFIRMED=1) 时自动通过，不再逐项重复询问；
# 单独运行该菜单项时才询问。不可逆操作请用 confirm_action_always。
confirm_subitem() {
    local message="$1"
    local size="${2:-}"
    if [[ "${CLEANUP_CONFIRMED:-0}" == "1" ]]; then
        echo -e "  - ${YELLOW}✓${NC} ${message}${size:+ (大小: ${YELLOW}${size}${NC})}"
        return 0
    fi
    if [[ -n "$size" ]]; then
        echo -ne "  - 确认${message} (大小: ${YELLOW}${size}${NC})"
    else
        echo -ne "  - 确认${message}"
    fi
    read -r -p "? [y/N] " response
    [[ "$response" =~ ^[Yy]$ ]]
}

# 清理项内部的细粒度确认：批量执行（主循环已整体验证过一次）时自动通过，
# 避免每个子项再问一遍 y/N；单独运行某菜单项时仍保留询问。
confirm_internal() {
    local message="$1"
    if [[ $BATCH_MODE -eq 1 || "${CLEANUP_CONFIRMED:-0}" == "1" ]]; then
        return 0
    fi
    local response
    read -r -p "  - 确认${message}? [y/N] " response
    [[ "$response" =~ ^[Yy]$ ]]
}

# 进度条函数

# 显示进度条
# 参数: current(当前进度) total(总数) width(宽度,默认50)
show_progress() {
    local current="$1"
    local total="$2"
    local width="${3:-50}"
    
    # 边界检查
    [[ $total -eq 0 ]] && return
    [[ $current -gt $total ]] && current=$total
    
    local percent=$((current * 100 / total))
    local filled=$((current * width / total))
    local empty=$((width - filled))
    
    # 构建进度条
    local bar=""
    for ((i=0; i<filled; i++)); do bar+="█"; done
    for ((i=0; i<empty; i++)); do bar+="░"; done
    
    printf "\r  ${BLUE}进度:${NC} [%s] %3d%% (%d/%d)" "$bar" "$percent" "$current" "$total"
}

# 带进度显示的目录清理
cleanup_with_progress() {
    local dir="$1"
    local name="$2"
    
    # 统计文件数量
    local total_files
    total_files=$(find "$dir" -mindepth 1 -maxdepth 1 -type f 2>/dev/null | wc -l)
    local total_dirs
    total_dirs=$(find "$dir" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
    local total=$((total_files + total_dirs))
    
    if [[ $total -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} $name 为空，已跳过"
        return 0
    fi
    
    local current=0
    local deleted=0
    local failed=0
    
    # 清理文件
    while IFS= read -r -d '' item; do
        ((current++))
        show_progress "$current" "$total"
        
        if rm -rf "$item" 2>/dev/null; then
            ((deleted++))
        else
            ((failed++))
        fi
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -not -name ".*" -print0 2>/dev/null)
    
    echo ""  # 换行
    echo -e "  ${GREEN}✓${NC} $name: 已删除 $deleted 项" $([[ $failed -gt 0 ]] && echo -e "${RED}(失败 $failed 项)${NC}")
    
    return $failed
}

# 跨平台超时执行函数

# @description 带超时执行命令（macOS 无 timeout 命令，用后台进程+kill 替代）
# @param timeout_sec 超时秒数；<=0 表示不设超时，前台直接执行（无 Terminated 噪音）
# @param ... 要执行的命令及参数
# @return 0=成功, 124=超时, 其他=命令自身退出码
run_with_timeout() {
    local timeout_sec="$1"
    shift
    local cmd="$*"

    # 无超时模式：前台直接执行，不做后台/kill（避免 eval "$cmd" 被信号波及报 Terminated: 15）
    if [[ "$timeout_sec" -le 0 ]]; then
        eval "$cmd"
        return $?
    fi

    # 优先使用系统 timeout（Linux）或 gtimeout（macOS + coreutils）
    if command -v timeout &> /dev/null; then
        timeout "$timeout_sec" "$@"
        return $?
    elif command -v gtimeout &> /dev/null; then
        gtimeout "$timeout_sec" "$@"
        return $?
    fi
    
    # 回退方案：后台执行 + sleep + kill 整个进程组
    local pid_file="/tmp/.disk_clean_timeout_$$.pid"
    eval "$cmd" &
    local pid=$!
    echo "$pid" > "$pid_file"
    
    local i=0
    while [ $i -lt "$timeout_sec" ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" 2>/dev/null
            local rc=$?
            rm -f "$pid_file"
            return $rc
        fi
        sleep 1
        ((i++))
    done
    
    # 超时：先 SIGTERM 再 SIGKILL，杀整个进程组
    kill -TERM "$pid" 2>/dev/null
    sleep 1
    kill -9 "$pid" 2>/dev/null
    # 清理可能残留的子进程
    pkill -9 -P "$pid" 2>/dev/null || true
    rm -f "$pid_file"
    return 124
}

# 通用清理模板函数 - 减少重复代码

# @description 通用的目录清理函数模板
# @param dir 目标目录
# @param name 显示名称
# @param find_pattern find 命令的额外参数（可选）
# @param need_sudo 是否需要 sudo 权限（可选，默认 false）
cleanup_generic() {
    local dir="$1"
    local name="$2"
    local find_pattern="${3:- -mindepth 1 -maxdepth 1 -not -name '.*'}"
    local need_sudo="${4:-false}"
    
    # 验证目录
    if [[ ! -d "$dir" ]]; then
        echo -e "  ${YELLOW}-${NC} $name 目录不存在，跳过 ($dir)"
        return 1
    fi
    
    # 获取大小
    local size
    size=$(get_dir_size "$dir")
    local count
    count=$(eval "find \"$dir\" $find_pattern 2>/dev/null" | wc -l)
    
    echo -e "  - 检测到 ${GREEN}$name${NC}，大小: ${YELLOW}$size${NC}，项目数: $count"
    
    # 跳过空目录
    if [[ "$size" == "N/A" || "$size" == "0KB" || $count -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} $name 为空，已跳过"
        return 0
    fi
    
    # 批量模式跳过确认
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "清理 $name" "$size"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 $name"
            log_action "SKIP" "跳过清理: $name ($dir)"
            return 0
        fi
    fi
    
    # 执行清理（带进度显示）
    local size_before="$size"
    
    if [[ "$need_sudo" == "true" ]]; then
        ensure_sudo "find \"$dir\" -mindepth 1 -maxdepth 1 -not -name '.*' -exec rm -rf {} +" || return 1
        if sudo find "$dir" -mindepth 1 -maxdepth 1 -not -name ".*" -exec rm -rf {} + 2>/dev/null; then
            local size_after
            size_after=$(get_dir_size "$dir")
            echo -e "  ${GREEN}✓${NC} 已清理 $name: $size_before → $size_after"
            log_action "SUCCESS" "清理 $name: $size_before → $size_after"
            return 0
        else
            echo -e "  ${RED}✗${NC} 清理 $name 失败"
            log_action "ERROR" "清理 $name 失败"
            return 1
        fi
    else
        # 使用进度条清理
        cleanup_with_progress "$dir" "$name"
        local ret=$?
        local size_after
        size_after=$(get_dir_size "$dir")
        log_action "SUCCESS" "清理 $name: $size_before → $size_after"
        return $ret
    fi
}

# @description 通用文件清理函数（按文件名模式）
# @param dir 目标目录
# @param name 显示名称
# @param pattern 文件匹配模式（如 "*.log"）
cleanup_by_pattern() {
    local dir="$1"
    local name="$2"
    local pattern="$3"
    
    if [[ ! -d "$dir" ]]; then
        echo -e "  ${YELLOW}-${NC} $name 目录不存在，跳过"
        return 1
    fi
    
    local count
    count=$(find "$dir" -name "$pattern" 2>/dev/null | wc -l)
    
    if [[ $count -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} $name 无匹配文件，已跳过"
        return 0
    fi
    
    local size
    size=$(get_dir_size "$dir")
    echo -e "  - 检测到 $name: 匹配文件 $count 个"
    
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "清理 $name 匹配的文件"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 $name"
            return 0
        fi
    fi
    
    local deleted=0
    while IFS= read -r -d '' file; do
        if rm -f "$file" 2>/dev/null; then
            ((deleted++))
        fi
        show_progress "$deleted" "$count"
    done < <(find "$dir" -name "$pattern" -print0 2>/dev/null)
    
    echo ""
    echo -e "  ${GREEN}✓${NC} 已清理 $name: 删除 $deleted 个文件"
    log_action "SUCCESS" "清理 $name: 删除 $deleted 个文件"
}

# 目录安全验证
validate_dir() {
    local dir="$1"
    local name="$2"
    
    # 基本检查
    [[ -z "$dir" ]] && { echo -e "${RED}错误: 目录路径为空${NC}"; return 1; }
    [[ "$dir" == "/" ]] && { echo -e "${RED}错误: 不能删除根目录${NC}"; return 1; }
    [[ "$dir" == "$HOME" ]] && { echo -e "${RED}错误: 不能删除用户主目录${NC}"; return 1; }
    [[ "$dir" =~ \.\./ || "$dir" =~ \.\.\\ ]] && { echo -e "${RED}错误: 路径包含 '..' 可能导致路径穿越${NC}"; return 1; }
    
    # 存在性检查
    if [[ ! -d "$dir" ]]; then
        echo -e "  ${YELLOW}-${NC} ${name:-目录} 不存在 ($dir)"
        return 1
    fi
    
    return 0
}

# 日志记录函数 (日志不可写时自动降级，避免污染输出)
LOG_FILE="${DISK_CLEAN_LOG_FILE:-${HOME}/.disk_cleanup.log}"
LOG_ENABLED=1
log_action() {
    local level="$1"
    local message="$2"
    [[ "$LOG_ENABLED" -eq 1 ]] || return 0
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $message" >> "$LOG_FILE" 2>/dev/null || {
        LOG_ENABLED=0
        echo "  - 日志文件不可写，已关闭日志记录: $LOG_FILE" >&2
    }
}

# 初始化日志
init_log() {
    [[ "$LOG_ENABLED" -eq 1 ]] || return 0
    {
        echo "磁盘清理工具启动 - $(date)"
        echo "系统: $OS_TYPE"
    } >> "$LOG_FILE" 2>/dev/null || {
        LOG_ENABLED=0
        echo "  - 日志文件不可写，已关闭日志记录: $LOG_FILE" >&2
    }
}

# 安全清理函数

# 核心清理函数 - 使用辅助函数减少重复
# @param dir 目标目录
# @param name 显示名称
# @param need_sudo 是否需要 sudo 权限（可选，默认 false）
cleanup() {
    local dir="$1"
    local name="$2"
    local need_sudo="${3:-false}"
    
    # 使用辅助函数验证目录
    validate_dir "$dir" "$name" || return
    
    # 需要提权时先完成单次授权
    if [[ "$need_sudo" == "true" ]]; then
        ensure_sudo "find \"$dir\" -mindepth 1 -maxdepth 1 -not -name '.*' -exec rm -rf {} +" || return 1
    fi
    
    local size_before size_after count
    if [[ "$need_sudo" == "true" ]]; then
        size_before=$(sudo du -sh "$dir" 2>/dev/null | awk '{print $1}')
        count=$(sudo find "$dir" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
    else
        size_before=$(get_dir_size "$dir")
        count=$(find "$dir" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
    fi
    
    echo -e "  - ${GREEN}$name${NC} ($dir)"
    echo -e "  - 大小: ${YELLOW}$size_before${NC}, 项目数: $count"
    
    # 自动跳过空目录、0KB 或 N/A
    if [[ "$size_before" == "N/A" || "$size_before" == "0KB" || "$size_before" == "0B" || $count -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} $name 为空或无需清理，已跳过"
        return
    fi
    
    # 批量模式下跳过确认
    if [[ $BATCH_MODE -eq 0 ]]; then
        confirm_action "清理 $name" "$size_before" || {
            echo -e "  ${YELLOW}-${NC} 已跳过 $name"
            log_action "SKIP" "跳过清理: $name ($dir)"
            return
        }
    fi
    
    if [[ "$need_sudo" == "true" ]]; then
        if sudo find "$dir" -mindepth 1 -maxdepth 1 -not -name ".*" -exec rm -rf {} + 2>/dev/null; then
            size_after=$(sudo du -sh "$dir" 2>/dev/null | awk '{print $1}')
            echo -e "  ${GREEN}✓${NC} 已清理 $name: $size_before → $size_after (删除了 $count 个项目)"
            log_action "SUCCESS" "清理 $name: $size_before → $size_after"
        else
            echo -e "  ${RED}✗${NC} 清理 $name 时出现错误"
            log_action "ERROR" "清理 $name 失败"
            return 1
        fi
    else
        if find "$dir" -mindepth 1 -maxdepth 1 -not -name ".*" -exec rm -rf {} + 2>/dev/null; then
            size_after=$(get_dir_size "$dir")
            echo -e "  ${GREEN}✓${NC} 已清理 $name: $size_before → $size_after (删除了 $count 个项目)"
            log_action "SUCCESS" "清理 $name: $size_before → $size_after"
        else
            echo -e "  ${RED}✗${NC} 清理 $name 时出现错误"
            log_action "ERROR" "清理 $name 失败"
            return 1
        fi
    fi
}

# 清理用户缓存（安全版本）
cleanup_user_cache() {
    local cache_dir="$1"
    local name="$2"
    
    if [[ -d "$cache_dir" ]]; then
        echo -e "  - 扫描 ${GREEN}$name${NC} ($cache_dir)..."
        local size_before
        size_before=$(get_dir_size "$cache_dir")
        echo -e "  - 当前大小: ${YELLOW}$size_before${NC}"
        
        # 批量模式或清单已整体确认时跳过逐项确认
        if [[ $BATCH_MODE -eq 0 && "${CLEANUP_CONFIRMED:-0}" != "1" ]]; then
            read -r -p "  - 确认清理 $name? [y/N] " response
            if [[ ! "$response" =~ ^[Yy]$ ]]; then
                echo -e "  ${YELLOW}-${NC} 已跳过 $name"
                return
            fi
        fi
        
        # 只删除非隐藏目录/文件以避免删除重要的缓存结构
        local rm_err
        rm_err=$(find "$cache_dir" -mindepth 1 -maxdepth 1 \( -type f -o -type d \) -not -name ".*" -exec rm -rf {} + 2>&1 >/dev/null | head -n 3)
        if [[ -z "$rm_err" ]]; then
            local size_after
            size_after=$(get_dir_size "$cache_dir")
            echo -e "  ${GREEN}✓${NC} 已清理 $name: $size_before -> $size_after"
        else
            echo -e "  ${RED}✗${NC} 清理 $name 未完全成功:"
            printf '%s\n' "$rm_err" | sed 's/^/    /'
            if [[ "$rm_err" == *"Operation not permitted"* ]]; then
                echo -e "    ${YELLOW}提示: 若为 Operation not permitted, 可在 系统设置 → 隐私与安全性 → 完全磁盘访问 中授权所用终端后重试${NC}"
            fi
        fi
    else
        echo -e "  ${YELLOW}-${NC} 警告: $name 目录不存在，跳过 ($cache_dir)"
    fi
}

# 清理 macOS 专用文件
cleanup_macos_specific() {
    if [[ "$OS_TYPE" == "macOS" ]]; then
        echo -e "\\n正在清理 macOS 专用缓存..."
        
        # 清理 Safari 下载历史
        local safari_file="$HOME/Library/Safari/Downloads.plist"
        if [[ -f "$safari_file" ]]; then
            echo -e "  - 找到 Safari 下载历史: $safari_file"
            read -r -p "  - 确认清理 Safari 下载历史? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if rm -f "$safari_file" 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Safari 下载历史"
                else
                    echo -e "  ${RED}✗${NC} 清理 Safari 下载历史时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Safari 下载历史清理"
            fi
        else
            echo -e "  - Safari 下载历史文件不存在，跳过"
        fi
        
        # 清理系统诊断报告
        echo -e "\\n正在清理系统诊断报告 (/Library/Logs/DiagnosticReports)..."
        cleanup "/Library/Logs/DiagnosticReports" "系统诊断报告" "true"
        
        # 清理软件更新缓存
        echo -e "\\n正在清理软件更新缓存 (/Library/Caches/com.apple.SoftwareUpdate)..."
        if [[ -d "/Library/Caches/com.apple.SoftwareUpdate" ]]; then
            echo -e "  - 检测到软件更新缓存，需要管理员权限"
            ensure_sudo "rm -rf /Library/Caches/com.apple.SoftwareUpdate/*" || return 1
            read -r -p "  - 确认清理软件更新缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if sudo rm -rf /Library/Caches/com.apple.SoftwareUpdate/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理软件更新缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理软件更新缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过软件更新缓存清理"
            fi
        else
            echo -e "  - 软件更新缓存目录不存在，跳过"
        fi
        
        # 清理 Trash（macOS 回收站）
        local trash_dir="$HOME/.Trash"
        if [[ -d "$trash_dir" ]]; then
            echo -e "\\n正在清理用户回收站..."
            local trash_size
            trash_size=$(get_dir_size "$trash_dir")
            echo -e "  - 当前回收站大小: ${YELLOW}$trash_size${NC}"
            read -r -p "  - 确认清空回收站? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if rm -rf "$trash_dir"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清空回收站"
                    # 重建目录
                    mkdir -p "$trash_dir" 2>/dev/null
                else
                    echo -e "  ${RED}✗${NC} 清空回收站时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过回收站清理"
            fi
        fi
        
        # 清理系统临时文件
        echo -e "\\n正在清理系统临时文件..."
        if [[ -d "/private/tmp" ]]; then
            read -r -p "  - 确认清理 /private/tmp? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                cleanup "/private/tmp" "系统临时文件"
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 /private/tmp 清理"
            fi
        fi
        
        # 清理系统缓存 (/System/Volumes/Data/Volumes/Data/com.apple.MachineLearning 等)
        echo -e "\\n正在清理系统缓存..."
        if [[ -d "/System/Volumes/Data/com.apple.MachineLearning" ]]; then
            local ml_cache="/System/Volumes/Data/com.apple.MachineLearning"
            local ml_cache_size
            ml_cache_size=$(get_dir_size "$ml_cache")
            echo -e "  - 检测到机器学习模型缓存，大小: ${YELLOW}$ml_cache_size${NC}"
            read -r -p "  - 确认清理机器学习模型缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if sudo rm -rf "$ml_cache"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理机器学习模型缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理机器学习模型缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过机器学习模型缓存清理"
            fi
        fi
        
        # 清理用户日志文件
        echo -e "\\n正在清理用户日志文件..."
        if [[ -d "$HOME/Library/Logs" ]]; then
            local logs_dir="$HOME/Library/Logs"
            local logs_size
            logs_size=$(get_dir_size "$logs_dir")
            echo -e "  - 检测到用户日志目录，大小: ${YELLOW}$logs_size${NC}"
            read -r -p "  - 确认清理用户日志文件? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if find "$logs_dir" -mindepth 1 -maxdepth 2 -name "*.log" -not -path "*/Containers/*" -exec rm -f {} + 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理用户日志文件"
                else
                    echo -e "  ${RED}✗${NC} 清理用户日志文件时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过用户日志文件清理"
            fi
        fi
        
        # 清理自动保存信息
        echo -e "\\n正在清理自动保存文件..."
        if [[ -d "$HOME/Library/Autosave Information" ]]; then
            local autosave_dir="$HOME/Library/Autosave Information"
            local autosave_size
            autosave_size=$(get_dir_size "$autosave_dir")
            echo -e "  - 检测到自动保存目录，大小: ${YELLOW}$autosave_size${NC}"
            read -r -p "  - 确认清理自动保存文件? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if rm -rf "$autosave_dir"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理自动保存文件"
                else
                    echo -e "  ${RED}✗${NC} 清理自动保存文件时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过自动保存文件清理"
            fi
        fi
        
        # 清理保存的应用状态
        echo -e "\\n正在清理保存的应用状态..."
        if [[ -d "$HOME/Library/Saved Application State" ]]; then
            local saved_state_dir="$HOME/Library/Saved Application State"
            local saved_state_size
            saved_state_size=$(get_dir_size "$saved_state_dir")
            echo -e "  - 检测到保存应用状态目录，大小: ${YELLOW}$saved_state_size${NC}"
            read -r -p "  - 确认清理保存的应用状态? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if rm -rf "$saved_state_dir"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理保存的应用状态"
                else
                    echo -e "  ${RED}✗${NC} 清理保存的应用状态时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过保存应用状态清理"
            fi
        fi
        
        # 清理容器缓存（应用程序沙盒缓存）
        echo -e "\\n正在清理应用容器缓存..."
        if [[ -d "$HOME/Library/Containers" ]]; then
            local containers_dir="$HOME/Library/Containers"
            local containers_size
            containers_size=$(get_dir_size "$containers_dir")
            echo -e "  - 检测到应用容器目录，大小: ${YELLOW}$containers_size${NC}"
            read -r -p "  - 确认清理部分应用容器缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                # 只清理缓存文件，而不是整个应用数据
                if find "$containers_dir" -name "Cache.db" -exec rm -f {} + 2>/dev/null && 
                   find "$containers_dir" -name "Caches" -type d -exec rm -rf {} + 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理应用容器缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理应用容器缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过应用容器缓存清理"
            fi
        fi
        
        # 清理邮件缓存
        echo -e "\\n正在清理邮件缓存..."
        local mail_cache_dirs=("$HOME/Library/Mail" "$HOME/Library/Containers/com.apple.mail/Data/Library/Caches")
        for mail_cache_dir in "${mail_cache_dirs[@]}"; do
            if [[ -d "$mail_cache_dir" ]]; then
                local mail_cache_size
                mail_cache_size=$(get_dir_size "$mail_cache_dir")
                echo -e "  - 检测到邮件缓存目录: $mail_cache_dir, 大小: ${YELLOW}$mail_cache_size${NC}"
                read -r -p "  - 确认清理邮件缓存? [y/N] " response
                if [[ "$response" =~ ^[Yy]$ ]]; then
                    if find "$mail_cache_dir" -name "Cache" -type d -exec rm -rf {} + 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已清理邮件缓存"
                    else
                        echo -e "  ${RED}✗${NC} 清理邮件缓存时出现错误"
                    fi
                else
                    echo -e "  ${YELLOW}-${NC} 已跳过邮件缓存清理"
                fi
                break  # 只处理找到的第一个邮件缓存目录
            fi
        done
        
        # 清理 QuickLook 缓存
        echo -e "\\n正在清理 QuickLook 缓存..."
        if [[ -d "$HOME/Library/Caches/com.apple.quicklook" ]]; then
            local quicklook_cache="$HOME/Library/Caches/com.apple.quicklook"
            local quicklook_size
            quicklook_size=$(get_dir_size "$quicklook_cache")
            echo -e "  - 检测到 QuickLook 缓存，大小: ${YELLOW}$quicklook_size${NC}"
            read -r -p "  - 确认清理 QuickLook 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if sudo rm -rf "$quicklook_cache"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 QuickLook 缓存"
                    # 重启 QuickLook 服务
                    sudo qlmanage -r 2>/dev/null
                    echo -e "  - 已重启 QuickLook 服务"
                else
                    echo -e "  ${RED}✗${NC} 清理 QuickLook 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 QuickLook 缓存清理"
            fi
        fi
        
        # 清理 Xcode 缓存（如果安装了开发工具）
        if [[ -d "$HOME/Library/Developer/Xcode/DerivedData" ]]; then
            echo -e "\\n正在清理 Xcode 编译缓存..."
            local xcode_cache="$HOME/Library/Developer/Xcode/DerivedData"
            local xcode_cache_size
            xcode_cache_size=$(get_dir_size "$xcode_cache")
            echo -e "  - 检测到 Xcode 编译缓存，大小: ${YELLOW}$xcode_cache_size${NC}"
            read -r -p "  - 确认清理 Xcode 编译缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if rm -rf "$xcode_cache"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Xcode 编译缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Xcode 编译缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Xcode 缓存清理"
            fi
        fi
        
        # 清理 iOS 模拟器缓存（如果存在 Xcode）
        if [[ -d "$HOME/Library/Developer/CoreSimulator" ]]; then
            echo -e "\\n正在清理 iOS 模拟器缓存..."
            local simulator_cache="$HOME/Library/Developer/CoreSimulator"
            local simulator_size
            simulator_size=$(get_dir_size "$simulator_cache")
            echo -e "  - 检测到 iOS 模拟器缓存，大小: ${YELLOW}$simulator_size${NC}"
            read -r -p "  - 确认清理 iOS 模拟器缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                # 只删除缓存和临时文件，保留设备配置
                if find "$simulator_cache" -name "data" -type d -path "*/Caches/*" -exec rm -rf {} + 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 iOS 模拟器缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 iOS 模拟器缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 iOS 模拟器缓存清理"
            fi
        fi
        
        # 清理系统范围内的垃圾邮件缓存
        if [[ -d "/Library/Caches" ]]; then
            echo -e "\\n正在清理系统缓存..."
            local system_caches="/Library/Caches"
            local cache_dirs=($(find "$system_caches" -mindepth 1 -maxdepth 1 -type d | head -10))  # 限制显示前10个目录
            for dir in "${cache_dirs[@]}"; do
                local dir_name=$(basename "$dir")
                local dir_size
                dir_size=$(get_dir_size "$dir")
                echo -e "  - 检测到系统缓存: $dir_name, 大小: ${YELLOW}$dir_size${NC}"
                read -r -p "  - 确认清理 $dir_name 缓存? [y/N] " response
                if [[ "$response" =~ ^[Yy]$ ]]; then
                    if sudo rm -rf "$dir"/* 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已清理 $dir_name 缓存"
                    else
                        echo -e "  ${RED}✗${NC} 清理 $dir_name 缓存时出现错误"
                    fi
                else
                    echo -e "  ${YELLOW}-${NC} 已跳过 $dir_name 缓存清理"
                fi
            done
        fi

        # 清理浏览器缓存
        echo -e "\\n正在清理浏览器缓存..."
        
        # Safari 缓存
        if [[ -d "$HOME/Library/Caches/com.apple.Safari" ]]; then
            local safari_cache="$HOME/Library/Caches/com.apple.Safari"
            local safari_cache_size
            safari_cache_size=$(get_dir_size "$safari_cache")
            echo -e "  - 检测到 Safari 缓存，大小: ${YELLOW}$safari_cache_size${NC}"
            read -r -p "  - 确认清理 Safari 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if rm -rf "$safari_cache"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Safari 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Safari 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Safari 缓存清理"
            fi
        fi

        # Chrome 缓存
        if [[ -d "$HOME/Library/Caches/Google/Chrome" ]]; then
            local chrome_cache="$HOME/Library/Caches/Google/Chrome"
            local chrome_cache_size
            chrome_cache_size=$(get_dir_size "$chrome_cache")
            echo -e "  - 检测到 Chrome 缓存，大小: ${YELLOW}$chrome_cache_size${NC}"
            read -r -p "  - 确认清理 Chrome 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if rm -rf "$chrome_cache"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Chrome 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Chrome 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Chrome 缓存清理"
            fi
        fi

        # Firefox 缓存
        if [[ -d "$HOME/Library/Caches/Firefox" ]]; then
            local firefox_cache="$HOME/Library/Caches/Firefox"
            local firefox_cache_size
            firefox_cache_size=$(get_dir_size "$firefox_cache")
            echo -e "  - 检测到 Firefox 缓存，大小: ${YELLOW}$firefox_cache_size${NC}"
            read -r -p "  - 确认清理 Firefox 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if rm -rf "$firefox_cache"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Firefox 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Firefox 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Firefox 缓存清理"
            fi
        fi

        # 清理 Homebrew 缓存
        if command -v brew &> /dev/null; then
            echo -e "\\n正在清理 Homebrew 缓存..."
            read -r -p "  - 确认清理 Homebrew 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if brew cleanup --prune=all 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Homebrew 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Homebrew 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Homebrew 缓存清理"
            fi
        fi

        # 清理 Docker 容器和镜像缓存
        if command -v docker &> /dev/null; then
            echo -e "\\n正在清理 Docker 缓存..."
            read -r -p "  - 确认清理 Docker 容器和镜像缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if docker system prune -f 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Docker 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Docker 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Docker 缓存清理"
            fi
        fi

        # 清理 pip 缓存
        if command -v pip3 &> /dev/null; then
            echo -e "\\n正在清理 pip 缓存..."
            local pip_cache_dir="$HOME/Library/Caches/pip"
            if [[ -d "$pip_cache_dir" ]]; then
                local pip_cache_size
                pip_cache_size=$(get_dir_size "$pip_cache_dir")
                echo -e "  - 检测到 pip 缓存，大小: ${YELLOW}$pip_cache_size${NC}"
                read -r -p "  - 确认清理 pip 缓存? [y/N] " response
                if [[ "$response" =~ ^[Yy]$ ]]; then
                    if rm -rf "$pip_cache_dir"/* 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已清理 pip 缓存"
                    else
                        echo -e "  ${RED}✗${NC} 清理 pip 缓存时出现错误"
                    fi
                else
                    echo -e "  ${YELLOW}-${NC} 已跳过 pip 缓存清理"
                fi
            fi
        fi

        # 清理 npm 缓存
        if command -v npm &> /dev/null; then
            echo -e "\\n正在清理 npm 缓存..."
            read -r -p "  - 确认清理 npm 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if npm cache clean --force 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 npm 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 npm 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 npm 缓存清理"
            fi
        fi

        # 清理 yarn 缓存
        if command -v yarn &> /dev/null; then
            echo -e "\\n正在清理 yarn 缓存..."
            read -r -p "  - 确认清理 yarn 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if yarn cache clean 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 yarn 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 yarn 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 yarn 缓存清理"
            fi
        fi

        # 清理系统字体缓存
        echo -e "\\n正在清理系统字体缓存..."
        if [[ -d "/Library/Caches/com.apple.ats" ]]; then
            local font_cache="/Library/Caches/com.apple.ats"
            local font_cache_size
            font_cache_size=$(get_dir_size "$font_cache")
            echo -e "  - 检测到字体缓存，大小: ${YELLOW}$font_cache_size${NC}"
            read -r -p "  - 确认清理字体缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if sudo rm -rf "$font_cache"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理字体缓存"
                    sudo atsutil databases -remove 2>/dev/null
                    echo -e "  - 已重建字体数据库"
                else
                    echo -e "  ${RED}✗${NC} 清理字体缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过字体缓存清理"
            fi
        fi

        # 清理 iCloud Drive 缓存
        if [[ -d "$HOME/Library/Mobile Documents" ]]; then
            local icloud_dir="$HOME/Library/Mobile Documents"
            local icloud_size
            icloud_size=$(get_dir_size "$icloud_dir")
            echo -e "  - 检测到 iCloud Drive 目录，大小: ${YELLOW}$icloud_size${NC}"
            read -r -p "  - 确认清理 iCloud Drive 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if find "$icloud_dir" -name ".cache" -type d -exec rm -rf {} + 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 iCloud Drive 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 iCloud Drive 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 iCloud Drive 缓存清理"
            fi
        fi

        # 清理 Photos 缓存
        if [[ -d "$HOME/Pictures/Photos Library.photoslibrary" ]]; then
            local photos_dir="$HOME/Pictures/Photos Library.photoslibrary"
            local photos_size
            photos_size=$(get_dir_size "$photos_dir")
            echo -e "  - 检测到 Photos 库，大小: ${YELLOW}$photos_size${NC}"
            read -r -p "  - 确认清理 Photos 缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if find "$photos_dir" -name "iCloud Photo Cache" -type d -exec rm -rf {} + 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Photos 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Photos 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Photos 缓存清理"
            fi
        fi

        # 清理 Time Machine 本地快照
        echo -e "\\n正在检查 Time Machine 本地快照..."
        if command -v tmutil &> /dev/null; then
            local snapshots
            snapshots=$(tmutil listlocalsnapshots / 2>/dev/null | grep -v "No local snapshots" || echo "")
            if [[ -n "$snapshots" ]]; then
                echo -e "  - 检测到 Time Machine 本地快照:"
                echo "$snapshots"
                read -r -p "  - 确认删除所有本地快照? [y/N] " response
                if [[ "$response" =~ ^[Yy]$ ]]; then
                    if tmutil deletelocalsnapshots / 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已删除 Time Machine 本地快照"
                    else
                        echo -e "  ${RED}✗${NC} 删除 Time Machine 本地快照时出现错误"
                    fi
                else
                    echo -e "  ${YELLOW}-${NC} 已跳过 Time Machine 本地快照清理"
                fi
            else
                echo -e "  - 未检测到 Time Machine 本地快照"
            fi
        fi

        # 清理 Spotlight 索引缓存
        echo -e "\\n正在清理 Spotlight 索引缓存..."
        if [[ -d "/.Spotlight-V100" ]]; then
            read -r -p "  - 确认清理 Spotlight 索引缓存? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if sudo rm -rf /.Spotlight-V100 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Spotlight 索引缓存"
                    sudo mdutil -E / 2>/dev/null
                    echo -e "  - 已重建 Spotlight 索引"
                else
                    echo -e "  ${RED}✗${NC} 清理 Spotlight 索引缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Spotlight 索引缓存清理"
            fi
        fi

        # 通用应用数据清理已迁移至 cleanup_app_data_cache
    fi
}

# 清理应用数据 (日志/缓存/VM镜像)
cleanup_app_data_cache() {
    echo -e "\n正在基于通用规则扫描应用缓存、日志和虚拟机镜像..."
    local rule_based_dirs=()
    
    # 启用扩展的 glob 匹配
    shopt -s nullglob
    
    # 定义要扫描的规则模式 (相对于 Application Support/<AppName>/ 的子路径)
    local sub_patterns=(
        "logs"
        "Logs"
        "*/logs"
        "*/Logs"
        "vm/images"
        "*/vm/images"
        "*/ai-agent/vm/images"
        "ModularData/ai-agent/vm/images"
    )
    
    for app_dir in "$HOME/Library/Application Support/"*; do
        if [[ -d "$app_dir" ]]; then
            for pattern in "${sub_patterns[@]}"; do
                for target_dir in "$app_dir"/$pattern; do
                    if [[ -d "$target_dir" ]]; then
                        # 去重
                        local is_duplicate=0
                        for existing in "${rule_based_dirs[@]}"; do
                            if [[ "$existing" == "$target_dir" ]]; then
                                is_duplicate=1
                                break
                            fi
                        done
                        if [[ $is_duplicate -eq 0 ]]; then
                            rule_based_dirs+=("$target_dir")
                        fi
                    fi
                done
            done
        fi
    done
    shopt -u nullglob
    
    local found_items=0
    for target_dir in "${rule_based_dirs[@]}"; do
        local target_size
        target_size=$(get_dir_size "$target_dir")
        
        # 只处理有大小的目录
        if [[ "$target_size" != "0KB" ]]; then
            found_items=1
            local app_name
            app_name=$(echo "$target_dir" | awk -F'/Application Support/' '{print $2}' | awk -F'/' '{print $1}')
            local sub_path
            sub_path=$(echo "$target_dir" | awk -F"/Application Support/$app_name/" '{print $2}')
            local target_label
            target_label=$(app_cleanup_label "$sub_path")
            
            local do_clean=0
            if [[ $BATCH_MODE -eq 0 ]]; then
                if confirm_action "清理 [$app_name] 的 $target_label" "$target_size"; then
                    do_clean=1
                fi
            else
                echo -e "  - 检测到应用 [$app_name] 的 $target_label: 大小 ${YELLOW}$target_size${NC}"
                do_clean=1
            fi
            
            if [[ $do_clean -eq 1 ]]; then
                if rm -rf "$target_dir"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 [$app_name] $target_label"
                else
                    echo -e "  ${RED}✗${NC} 清理 [$app_name] $target_label 时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过清理"
            fi
        fi
    done
    
    if [[ $found_items -eq 0 ]]; then
        echo -e "  - 未检测到需要清理的规则匹配目录"
    fi
}


# 清理 Linux 专用文件
cleanup_linux_specific() {
    if [[ "$OS_TYPE" == "Linux" ]]; then
        echo -e "\\n正在清理系统缓存 (Linux)..."
        ensure_sudo || return 1
        
        # 清理系统缓存目录
        if [[ -d "/var/cache" ]]; then
            echo -e "  - 检测到系统缓存目录 /var/cache"
            if confirm_internal "确认清理系统缓存(/var/cache)"; then
                if sudo find /var/cache -mindepth 1 -maxdepth 1 -not -name ".*" -exec rm -rf {} + 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理系统缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理系统缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过系统缓存清理"
            fi
        fi
        
        # 清理用户应用缓存
        if [[ -d "$HOME/.cache" ]]; then
            echo -e "\\n正在清理用户应用缓存 ($HOME/.cache)..."
            local cache_dir="$HOME/.cache"
            local size_before
            size_before=$(get_dir_size "$cache_dir")
            echo -e "  - 当前大小: ${YELLOW}$size_before${NC}"
            if confirm_internal "确认清理用户应用缓存"; then
                if find "$cache_dir" -mindepth 1 -maxdepth 1 \( -type f -o -type d \) -not -name ".*" -exec rm -rf {} + 2>/dev/null; then
                    local size_after
                    size_after=$(get_dir_size "$cache_dir")
                    echo -e "  ${GREEN}✓${NC} 已清理用户应用缓存: $size_before -> $size_after"
                else
                    echo -e "  ${RED}✗${NC} 清理用户应用缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过用户应用缓存清理"
            fi
        else
            echo -e "  - 用户应用缓存目录不存在，跳过 ($HOME/.cache)"
        fi
        
        # 检测并清理不同 Linux 发行版的包管理器缓存
        case "$DISTRO" in
            ubuntu|debian)
                # 清理 APT 缓存 (Ubuntu/Debian)
                if command -v apt &> /dev/null || command -v apt-get &> /dev/null; then
                    echo -e "\\n检测到 APT 包管理器"
                    if confirm_internal "确认清理 APT 缓存"; then
                        if sudo apt-get clean 2>/dev/null; then
                            echo -e "  ${GREEN}✓${NC} 已清理 APT 缓存"
                        else
                            echo -e "  ${RED}✗${NC} 清理 APT 缓存时出现错误"
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 APT 缓存清理"
                    fi
                fi
                ;;
            centos|rhel|fedora)
                # 清理 YUM/DNF 缓存 (CentOS/RHEL/Fedora)
                if command -v yum &> /dev/null || command -v dnf &> /dev/null; then
                    echo -e "\\n检测到 YUM/DNF 包管理器"
                    if confirm_internal "确认清理 YUM/DNF 缓存"; then
                        if command -v dnf &> /dev/null; then
                            if sudo dnf clean all 2>/dev/null; then
                                echo -e "  ${GREEN}✓${NC} 已清理 DNF 缓存"
                            else
                                echo -e "  ${RED}✗${NC} 清理 DNF 缓存时出现错误"
                            fi
                        elif command -v yum &> /dev/null; then
                            if sudo yum clean all 2>/dev/null; then
                                echo -e "  ${GREEN}✓${NC} 已清理 YUM 缓存"
                            else
                                echo -e "  ${RED}✗${NC} 清理 YUM 缓存时出现错误"
                            fi
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 YUM/DNF 缓存清理"
                    fi
                fi
                ;;
            arch|manjaro)
                # 清理 Pacman 缓存 (Arch Linux/Manjaro)
                if command -v pacman &> /dev/null; then
                    echo -e "\\n检测到 Pacman 包管理器"
                    if confirm_internal "确认清理 Pacman 缓存"; then
                        if sudo pacman -Sc 2>/dev/null; then
                            echo -e "  ${GREEN}✓${NC} 已清理 Pacman 缓存"
                        else
                            echo -e "  ${RED}✗${NC} 清理 Pacman 缓存时出现错误"
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 Pacman 缓存清理"
                    fi
                fi
                ;;
            opensuse)
                # 清理 Zypper 缓存 (openSUSE)
                if command -v zypper &> /dev/null; then
                    echo -e "\\n检测到 Zypper 包管理器"
                    if confirm_internal "确认清理 Zypper 缓存"; then
                        if sudo zypper clean 2>/dev/null; then
                            echo -e "  ${GREEN}✓${NC} 已清理 Zypper 缓存"
                        else
                            echo -e "  ${RED}✗${NC} 清理 Zypper 缓存时出现错误"
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 Zypper 缓存清理"
                    fi
                fi
                ;;
            *)
                # 检查是否有其他包管理器
                if command -v apt &> /dev/null || command -v apt-get &> /dev/null; then
                    echo -e "\\n检测到 APT 包管理器"
                    if confirm_internal "确认清理 APT 缓存"; then
                        if sudo apt-get clean 2>/dev/null; then
                            echo -e "  ${GREEN}✓${NC} 已清理 APT 缓存"
                        else
                            echo -e "  ${RED}✗${NC} 清理 APT 缓存时出现错误"
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 APT 缓存清理"
                    fi
                elif command -v yum &> /dev/null || command -v dnf &> /dev/null; then
                    echo -e "\\n检测到 YUM/DNF 包管理器"
                    if confirm_internal "确认清理 YUM/DNF 缓存"; then
                        if command -v dnf &> /dev/null; then
                            if sudo dnf clean all 2>/dev/null; then
                                echo -e "  ${GREEN}✓${NC} 已清理 DNF 缓存"
                            else
                                echo -e "  ${RED}✗${NC} 清理 DNF 缓存时出现错误"
                            fi
                        elif command -v yum &> /dev/null; then
                            if sudo yum clean all 2>/dev/null; then
                                echo -e "  ${GREEN}✓${NC} 已清理 YUM 缓存"
                            else
                                echo -e "  ${RED}✗${NC} 清理 YUM 缓存时出现错误"
                            fi
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 YUM/DNF 缓存清理"
                    fi
                elif command -v pacman &> /dev/null; then
                    echo -e "\\n检测到 Pacman 包管理器"
                    if confirm_internal "确认清理 Pacman 缓存"; then
                        if sudo pacman -Sc 2>/dev/null; then
                            echo -e "  ${GREEN}✓${NC} 已清理 Pacman 缓存"
                        else
                            echo -e "  ${RED}✗${NC} 清理 Pacman 缓存时出现错误"
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 Pacman 缓存清理"
                    fi
                elif command -v zypper &> /dev/null; then
                    echo -e "\\n检测到 Zypper 包管理器"
                    if confirm_internal "确认清理 Zypper 缓存"; then
                        if sudo zypper clean 2>/dev/null; then
                            echo -e "  ${GREEN}✓${NC} 已清理 Zypper 缓存"
                        else
                            echo -e "  ${RED}✗${NC} 清理 Zypper 缓存时出现错误"
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 Zypper 缓存清理"
                    fi
                fi
                ;;
        esac

        # 清理 Docker 容器和镜像缓存
        if command -v docker &> /dev/null; then
            echo -e "\\n正在清理 Docker 缓存..."
            if confirm_internal "确认清理 Docker 容器和镜像缓存"; then
                if docker system prune -f 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Docker 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Docker 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Docker 缓存清理"
            fi
        fi

        # 清理系统日志文件
        echo -e "\\n正在清理系统日志文件..."
        if [[ -d "/var/log" ]]; then
            local log_size
            log_size=$(get_dir_size "/var/log")
            echo -e "  - 检测到系统日志目录，大小: ${YELLOW}$log_size${NC}"
            if confirm_internal "确认清理旧日志文件 (保留最近)"; then
                if sudo find /var/log -type f -name "*.log" -mtime +30 -delete 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理旧日志文件"
                else
                    echo -e "  ${RED}✗${NC} 清理日志文件时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过日志文件清理"
            fi
        fi

        # 清理旧的内核文件 (仅适用于 Debian/Ubuntu)
        if [[ "$DISTRO" == "ubuntu" || "$DISTRO" == "debian" ]]; then
            echo -e "\\n正在检查旧内核..."
            if command -v dpkg &> /dev/null; then
                local old_kernels
                old_kernels=$(dpkg -l 'linux-*' | sed '/^ii/!d;/'"$(uname -r | sed "s/\(.*\)-\([^0-9]\+\)/\1/")"'/d;s/^[^ ]* [^ ]* \([^ ]*\).*/\1/;/[0-9]/!d' | head -n -1)
                if [[ -n "$old_kernels" ]]; then
                    echo -e "  - 检测到旧内核:"
                    echo "$old_kernels"
                    if confirm_internal "确认删除旧内核"; then
                        if echo "$old_kernels" | xargs sudo apt-get purge -y 2>/dev/null; then
                            echo -e "  ${GREEN}✓${NC} 已删除旧内核"
                        else
                            echo -e "  ${RED}✗${NC} 删除旧内核时出现错误"
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过旧内核删除"
                    fi
                else
                    echo -e "  - 未检测到旧内核"
                fi
            fi
        fi

        # 清理 Snap 缓存
        if command -v snap &> /dev/null; then
            echo -e "\\n正在清理 Snap 缓存..."
            if confirm_internal "确认清理 Snap 缓存"; then
                if snap set system refresh.retain=2 2>/dev/null && snap run --shell snap-store -c 'rm -rf /var/lib/snapd/cache/*' 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Snap 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Snap 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Snap 缓存清理"
            fi
        fi

        # 清理 Flatpak 缓存
        if command -v flatpak &> /dev/null; then
            echo -e "\\n正在清理 Flatpak 缓存..."
            if confirm_internal "确认清理 Flatpak 缓存"; then
                if flatpak uninstall --unused 2>/dev/null && flatpak cache cleanup 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Flatpak 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 Flatpak 缓存时出现错误"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Flatpak 缓存清理"
            fi
        fi
    fi
}

# 清理 Homebrew 缓存（在 Linux 和 macOS 上都可用）
cleanup_homebrew() {
    if command -v brew &> /dev/null; then
        # 显示将要清理的内容但不执行，除非确认
        local brew_cache_dir
        brew_cache_dir=$(brew --cache 2>/dev/null)
        if [[ -z "$brew_cache_dir" || ! -e "$brew_cache_dir" ]]; then
            echo -e "  ${YELLOW}-${NC} Homebrew 缓存目录不可用，已跳过"
            return
        fi
        local cache_size
        cache_size=$(get_dir_size "$brew_cache_dir")
        echo -e "  - 当前 Homebrew 缓存大小: ${YELLOW}$cache_size${NC}"
        
        # 自动跳过空缓存
        if [[ "$cache_size" == "0KB" ]]; then
            echo -e "  ${YELLOW}-${NC} Homebrew 缓存为空，已跳过"
            return
        fi
        
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理 Homebrew 缓存" "$cache_size"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 Homebrew 缓存清理"
                return
            fi
        fi
        
        if run_with_timeout 0 brew cleanup --prune=all -s 2>&1; then
            local cache_size_after
            cache_size_after=$(get_dir_size "$brew_cache_dir")
            echo -e "  ${GREEN}✓${NC} 已清理 Homebrew 缓存: $cache_size -> $cache_size_after"
            log_action "SUCCESS" "清理 Homebrew 缓存: $cache_size -> $cache_size_after"
        else
            local rc=$?
            echo -e "  ${RED}✗${NC} 清理 Homebrew 缓存时出现错误 (exit=$rc)"
            log_action "ERROR" "清理 Homebrew 缓存失败 (exit=$rc)"
        fi
    else
        echo -e "  ${YELLOW}-${NC} 未检测到 Homebrew，跳过"
    fi
}

# 扫描大文件
scan_large_files() {
    echo -e "\n${YELLOW}正在扫描大文件 (>100MB)...${NC}"
    local min_size_mb=100
    local max_files=20
    local count=0
    
    echo -e "\n${YELLOW}找到的大文件:${NC}"
    find "$HOME" -type f -size +"${min_size_mb}M" -not -path "*/\.*" -not -path "*/Library/*" -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null | while read -r file; do
        if [[ $count -lt $max_files ]]; then
            local file_size
            file_size=$(du -h "$file" 2>/dev/null | cut -f1)
            echo -e "  ${YELLOW}$file_size${NC} - $file"
            ((count++))
        fi
    done
    
    echo -e "\n${YELLOW}提示: 手动删除不需要的大文件可以释放大量空间${NC}"
}

# 检测重复文件
detect_duplicate_files() {
    echo -e "\n${YELLOW}正在检测重复文件...${NC}"
    
    if command -v fdupes &> /dev/null; then
        echo -e "  - 使用 fdupes 扫描重复文件..."
        fdupes -r "$HOME" 2>/dev/null | head -n 50
    else
        echo -e "  ${YELLOW}未安装 fdupes，跳过重复文件检测${NC}"
        echo -e "  安装: brew install fdupes (macOS) 或 apt install fdupes (Linux)"
    fi
}

# 清理空目录
cleanup_empty_dirs() {
    echo -e "\n${YELLOW}正在清理空目录...${NC}"
    
    local empty_count=0
    find "$HOME" -type d -empty -not -path "*/\.*" 2>/dev/null | while read -r dir; do
        if [[ $BATCH_MODE -eq 0 ]]; then
            read -r -p "  - 删除空目录: $dir? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                rmdir "$dir" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已删除: $dir" && ((empty_count++))
            fi
        else
            rmdir "$dir" 2>/dev/null && ((empty_count++))
        fi
    done
    
    echo -e "  ${GREEN}✓${NC} 已清理 $empty_count 个空目录"
}

# 清理 Git 仓库
cleanup_git_repos() {
    echo -e "\n${YELLOW}正在清理 Git 仓库...${NC}"
    
    local git_count=0
    find "$HOME" -name ".git" -type d 2>/dev/null | while read -r git_dir; do
        local repo_dir=$(dirname "$git_dir")
        echo -e "  - 扫描: $repo_dir"
        
        if [[ $BATCH_MODE -eq 0 ]]; then
            read -r -p "  - 清理 Git 垃圾: $repo_dir? [y/N] " response
            if [[ "$response" =~ ^[Yy]$ ]]; then
                if (cd "$repo_dir" && git gc --prune=now 2>/dev/null); then
                    echo -e "  ${GREEN}✓${NC} 已清理: $repo_dir"
                    ((git_count++))
                fi
            fi
        else
            if (cd "$repo_dir" && git gc --prune=now 2>/dev/null); then
                echo -e "  ${GREEN}✓${NC} 已清理: $repo_dir"
                ((git_count++))
            fi
        fi
    done
    
    echo -e "  ${GREEN}✓${NC} 已清理 $git_count 个 Git 仓库"
}

# Python 版本管理 (检测多版本 → 升级项目引用 → 删除旧版本)
#   目标版本: 环境变量 PYTHON_TARGET_VERSION (默认 3.12)
#   工作区:   环境变量 PYTHON_WORKSPACE_ROOT (默认 $HOME/workspace)
#   仅删除"无项目引用"的旧版本; 删除前逐项确认 (不受 BATCH_MODE 影响)
#   CommandLineTools 系统级 Python (3.8/3.9) 不属于管理范围

# 辅助: 检测所有非目标 Python 版本, 结果写入全局数组 PY_OLD_VERSIONS (格式: 类型|版本|路径)
python_detect_old_versions() {
    local target="${PYTHON_TARGET_VERSION:-3.12}"
    PY_OLD_VERSIONS=()
    local v=""
    # pyenv 已装版本
    if command -v pyenv >/dev/null 2>&1; then
        while read -r v; do
            [[ -n "$v" && "$v" != "system" && "$v" != "$target" ]] && \
                PY_OLD_VERSIONS+=("pyenv|$v|$HOME/.pyenv/versions/$v")
        done < <(pyenv versions --bare 2>/dev/null)
    fi
    # brew 已装版本 (macOS)
    if [[ "$OS_TYPE" == "macOS" ]] && command -v brew >/dev/null 2>&1; then
        while read -r v; do
            [[ -n "$v" && "$v" != "$target" ]] && PY_OLD_VERSIONS+=("brew|$v|/usr/local/opt/python@$v")
        done < <(brew list --formula 2>/dev/null | grep -E '^python@[0-9]+\.[0-9]+$' | sed 's/^python@//' || true)
    fi
    # 用户包目录 ~/Library/Python/<版本>
    local d=""
    shopt -s nullglob
    for d in "$HOME"/Library/Python/[0-9]*; do
        local dv="${d##*/}"
        [[ "$dv" != "$target" ]] && PY_OLD_VERSIONS+=("site|$dv|$d")
    done
    shopt -u nullglob
}

# 辅助: 汇总旧版本总大小 (供扫描阶段报告)
python_versions_total_size() {
    python_detect_old_versions
    local total_kb=0 size_kb="" p="" path=""
    for p in "${PY_OLD_VERSIONS[@]}"; do
        path="${p##*|}"
        if [[ -e "$path" ]]; then
            size_kb=$(du -sk "$path" 2>/dev/null | cut -f1)
            [[ "$size_kb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + size_kb))
        fi
    done
    if [[ $total_kb -ge 1048576 ]]; then
        awk -v k="$total_kb" 'BEGIN { printf "%.1fGB", k/1048576 }'
    elif [[ $total_kb -ge 1024 ]]; then
        awk -v k="$total_kb" 'BEGIN { printf "%.0fMB", k/1024 }'
    else
        echo "${total_kb}KB"
    fi
}

cleanup_python_versions() {
    local target="${PYTHON_TARGET_VERSION:-3.12}"
    local ws_root="${PYTHON_WORKSPACE_ROOT:-$HOME/workspace}"
    echo -e "\n${YELLOW}Python 版本管理${NC}"
    echo -e "  - 目标版本: ${YELLOW}${target}${NC}  工作区: ${ws_root}"

    # ---------- 阶段1: 检测已安装的旧版本 ----------
    python_detect_old_versions
    if [[ ${#PY_OLD_VERSIONS[@]} -eq 0 ]]; then
        echo -e "  ${GREEN}✓${NC} 未检测到需要移除的 Python 旧版本 (已统一为 ${target})"
        return 0
    fi
    echo -e "  - 检测到旧版本:"
    local p="" ptype="" pver="" ppath="" rest=""
    for p in "${PY_OLD_VERSIONS[@]}"; do
        ptype="${p%%|*}"; rest="${p#*|}"; pver="${rest%%|*}"; ppath="${rest#*|}"
        printf "    %-6s %s  (%s)\n" "$ptype" "$pver" "$ppath"
    done

    # ---------- 阶段2: 扫描项目 .python-version 引用 ----------
    local -a upgrade_files=()   # 格式: 文件|旧版本
    local -a ref_versions=()    # 被项目引用的旧版本 (删除时保留判断用)
    if [[ -d "$ws_root" ]]; then
        local f="" line="" old_ver="" dup="" rv=""
        while IFS= read -r -d '' f; do
            old_ver=""
            while IFS= read -r line; do
                line="${line%%#*}"                # 去注释
                line="${line//[[:space:]]/}"       # 去空白
                [[ "$line" =~ ^3\.[0-9]+(\.[0-9]+)?$ ]] && { old_ver="$line"; break; }
            done < "$f"
            if [[ -n "$old_ver" && "$old_ver" != "$target" ]]; then
                upgrade_files+=("$f|$old_ver")
                dup=1
                for rv in "${ref_versions[@]}"; do
                    [[ "$rv" == "$old_ver" ]] && { dup=0; break; }
                done
                [[ "$dup" -eq 1 ]] && ref_versions+=("$old_ver")
            fi
        done < <(find "$ws_root" -maxdepth 4 -name '.python-version' \
            -not -path '*/node_modules/*' -not -path '*/.git/*' -print0 2>/dev/null)
    fi

    echo -e "  - 项目引用: ${#upgrade_files[@]} 个待升级"
    local u="" uf=""
    for u in "${upgrade_files[@]}"; do
        echo -e "    ${YELLOW}升级${NC}: ${u%%|*} (${u##*|} → ${target})"
    done

    # ---------- 阶段3: 升级项目引用 (整组确认) ----------
    if [[ ${#upgrade_files[@]} -gt 0 ]]; then
        if confirm_action_always "将 ${#upgrade_files[@]} 个项目 .python-version 升级到 ${target}?"; then
            local upgraded=0
            for u in "${upgrade_files[@]}"; do
                uf="${u%%|*}"
                if echo "${target}" > "$uf" 2>/dev/null; then
                    upgraded=$((upgraded + 1))
                else
                    echo -e "    ${RED}✗${NC} 写入失败: $uf"
                fi
            done
            echo -e "  ${GREEN}✓${NC} 已升级 ${upgraded} 个项目到 ${target}"
        else
            echo -e "  ${YELLOW}-${NC} 已跳过项目升级 (对应旧版本将保留)"
        fi
    fi

    # ---------- 阶段3.5: 同步 pyenv 全局版本 ----------
    local pyenv_global="$HOME/.pyenv/version"
    if [[ -f "$pyenv_global" ]]; then
        local gv=""
        gv=$(cat "$pyenv_global" 2>/dev/null | tr -d '[:space:]')
        if [[ -n "$gv" && "$gv" != "$target" && "$gv" != "system" ]]; then
            if confirm_action_always "将 pyenv 全局版本 ${gv} 改为 ${target}?"; then
                echo "${target}" > "$pyenv_global" && \
                    echo -e "  ${GREEN}✓${NC} pyenv 全局版本已改为 ${target}"
            fi
        fi
    fi

    # ---------- 阶段4: 删除无引用旧版本 (逐项确认, 安全优先) ----------
    local del_count=0
    for p in "${PY_OLD_VERSIONS[@]}"; do
        ptype="${p%%|*}"; rest="${p#*|}"; pver="${rest%%|*}"; ppath="${rest#*|}"
        # 仍为项目引用 (用户跳过升级) 的版本保留
        local still_ref=0 rv2=""
        for rv2 in "${ref_versions[@]}"; do
            [[ "$rv2" == "$pver" ]] && { still_ref=1; break; }
        done
        if [[ $still_ref -eq 1 ]]; then
            echo -e "    ${YELLOW}保留${NC}: ${pver} (仍有项目引用)"
            continue
        fi
        local size_str=""
        size_str=$(du -sh "$ppath" 2>/dev/null | cut -f1)
        [[ -z "$size_str" || "$size_str" == "N/A" ]] && size_str="大小未知"
        if confirm_action_always "删除 ${ptype} Python ${pver} (${size_str})?"; then
            case "$ptype" in
                pyenv|site)
                    if rm -rf "$ppath" 2>/dev/null; then
                        echo -e "    ${GREEN}✓${NC} 已删除: ${pver}"
                        del_count=$((del_count + 1))
                    else
                        echo -e "    ${RED}✗${NC} 删除失败: ${pver}"
                    fi
                    ;;
                brew)
                    # --ignore-dependencies: 版本间依赖不阻塞卸载
                    if brew uninstall --ignore-dependencies "python@${pver}" >/dev/null 2>&1; then
                        echo -e "    ${GREEN}✓${NC} 已删除: ${pver}"
                        del_count=$((del_count + 1))
                    else
                        echo -e "    ${RED}✗${NC} 删除失败: ${pver} (可手动 brew uninstall --ignore-dependencies python@${pver})"
                    fi
                    ;;
            esac
        else
            echo -e "    ${YELLOW}-${NC} 已跳过: ${pver}"
        fi
    done
    echo -e "  ${GREEN}✓${NC} Python 版本管理完成 (删除 ${del_count} 个旧版本)"
}

# 清理 NPM 缓存
cleanup_npm() {
    if command -v npm &> /dev/null; then
        local cache_dir
        cache_dir=$(npm config get cache 2>/dev/null)
        if [[ -n "$cache_dir" && -d "$cache_dir" ]]; then
            local cache_size
            cache_size=$(get_dir_size "$cache_dir")
            echo -e "  - 当前 NPM 缓存大小: ${YELLOW}$cache_size${NC}"
            
            # 自动跳过空缓存
            if [[ "$cache_size" == "N/A" || "$cache_size" == "0KB" ]]; then
                echo -e "  ${YELLOW}-${NC} NPM 缓存为空，已跳过"
                return
            fi
            
            # 批量模式下跳过确认
            if [[ $BATCH_MODE -eq 0 ]]; then
                read -r -p "  - 确认清理 NPM 缓存? [y/N] " response
                if [[ ! "$response" =~ ^[Yy]$ ]]; then
                    echo -e "  ${YELLOW}-${NC} 已跳过 NPM 缓存清理"
                    return
                fi
            fi
            
            if npm cache clean --force 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} 已清理 NPM 缓存"
            else
                echo -e "  ${RED}✗${NC} 清理 NPM 缓存时出现错误"
            fi
        else
            echo -e "  - NPM 缓存目录不存在或未配置"
        fi
    else
        echo -e "  - 未检测到 NPM，跳过"
    fi
}

# 在线清理 Jenkins 历史记录和生成目录；安全校验由 Jenkins 端完成。
run_jenkins_cleanup() {
    local helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/jenkins-clean.py"
    command -v python3 >/dev/null 2>&1 || { echo 'Jenkins 清理需要 Python 3' >&2; return 1; }
    [[ -f "$helper" ]] || { echo '缺少 Jenkins 清理配套脚本' >&2; return 1; }
    [[ -n "${JENKINS_CLEAN_JOBS:-}" ]] || { echo '请用 --jenkins-jobs 明确指定任务全名' >&2; return 1; }
    local args=(--url "${JENKINS_CLEAN_URL:-${JENKINS_URL:-http://localhost:8080}}"
        --jobs "$JENKINS_CLEAN_JOBS" --keep "${JENKINS_CLEAN_KEEP:-2}" --days "${JENKINS_CLEAN_DAYS:-7}")
    [[ "${JENKINS_CLEAN_GENERATED:-0}" == 1 ]] && args+=(--generated)
    python3 "$helper" "${args[@]}" "$@"
}

cleanup_jenkins() {
    # 未指定任务全名时给出可操作提示 (交互菜单/--jenkins 入口共用)
    if [[ -z "${JENKINS_CLEAN_JOBS:-}" ]]; then
        echo -e "  ${RED}✗${NC} 未指定 Jenkins 任务全名, 无法清理"
        echo -e "  ${BLUE}用法${NC}: ./disk-clean.sh --jenkins --jenkins-jobs 任务全名 [--dry-run]"
        echo -e "  ${BLUE}示例${NC}: ./disk-clean.sh --jenkins --jenkins-jobs my-folder/my-job --dry-run"
        return 1
    fi
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        run_jenkins_cleanup --dry-run
    else
        if [[ "${BATCH_MODE:-0}" == 0 ]]; then
            confirm_action '清理指定 Jenkins 任务的历史记录和制品（保留最近成功及永久保留记录）' '' || return 0
        fi
        run_jenkins_cleanup --apply
    fi
}

# 24. 清废纸篓与大型开发缓存
# macOS: ~/.Trash; Linux: ~/.local/share/Trash
# Playwright/Ollama/HuggingFace/Rustup: 大型可重建缓存/模型
cleanup_trash_dev_caches() {
    echo -e "\n${YELLOW}正在清理废纸篓与大型开发缓存...${NC}"
    local cleaned=0 kb total=0

    # 废纸篓
    local trash_dir=""
    if [[ "$OS_TYPE" == "macOS" ]]; then
        trash_dir="$HOME/.Trash"
    else
        trash_dir="$HOME/.local/share/Trash"
    fi
    if [[ -d "$trash_dir" ]]; then
        kb=$(du -sk "$trash_dir" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if [[ "$kb" -gt 0 ]]; then
            # 废纸篓内容不可恢复: 整体确认后也不自动清空, 必须单独确认
            if confirm_action_always "清空废纸篓 ($trash_dir, 不可恢复)" "$(format_size_kb "$kb")"; then
                rm -rf "${trash_dir:?}/"* 2>/dev/null && { echo -e "  ${GREEN}✓${NC} 已清空废纸篓 ($(format_size_kb "$kb"))"; total=$((total + kb)); ((cleaned++)); }
            else
                echo -e "  ${YELLOW}-${NC} 已跳过废纸篓"
            fi
        fi
    fi

    # Playwright 浏览器 (~/.cache/ms-playwright)
    local pw_dir="$HOME/.cache/ms-playwright"
    if [[ -d "$pw_dir" ]]; then
        kb=$(du -sk "$pw_dir" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if [[ "$kb" -gt 0 ]]; then
            if [[ $BATCH_MODE -eq 0 ]]; then
                if ! confirm_action "清理 Playwright 浏览器 ($pw_dir)" "$(format_size_kb "$kb")"; then
                    echo -e "  ${YELLOW}-${NC} 已跳过 Playwright"
                else
                    rm -rf "${pw_dir:?}" 2>/dev/null && { echo -e "  ${GREEN}✓${NC} 已清理 Playwright ($(format_size_kb "$kb"))"; total=$((total + kb)); ((cleaned++)); }
                fi
            else
                rm -rf "${pw_dir:?}" 2>/dev/null && { echo -e "  ${GREEN}✓${NC} 已清理 Playwright ($(format_size_kb "$kb"))"; total=$((total + kb)); ((cleaned++)); }
            fi
        fi
    fi

    # Ollama 模型 (~/.ollama) - 体积大, 强制确认
    local ollama_dir="$HOME/.ollama"
    if [[ -d "$ollama_dir" ]]; then
        kb=$(du -sk "$ollama_dir" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if [[ "$kb" -gt 0 ]]; then
            if ! confirm_action "清理 Ollama 模型 ($ollama_dir, 需重新下载)" "$(format_size_kb "$kb")"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 Ollama"
            else
                rm -rf "${ollama_dir:?}/models" 2>/dev/null && { echo -e "  ${GREEN}✓${NC} 已清理 Ollama 模型 ($(format_size_kb "$kb"))"; total=$((total + kb)); ((cleaned++)); }
            fi
        fi
    fi

    # HuggingFace 缓存 (~/.cache/huggingface)
    local hf_dir="$HOME/.cache/huggingface"
    if [[ -d "$hf_dir" ]]; then
        kb=$(du -sk "$hf_dir" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if [[ "$kb" -gt 0 ]]; then
            if ! confirm_action "清理 HuggingFace 缓存 ($hf_dir)" "$(format_size_kb "$kb")"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 HuggingFace"
            else
                rm -rf "${hf_dir:?}/hub" 2>/dev/null && { echo -e "  ${GREEN}✓${NC} 已清理 HuggingFace hub ($(format_size_kb "$kb"))"; total=$((total + kb)); ((cleaned++)); }
            fi
        fi
    fi

    # Rustup 工具链下载缓存 (~/.rustup/downloads)
    local rustup_dir="$HOME/.rustup/downloads"
    if [[ -d "$rustup_dir" ]]; then
        kb=$(du -sk "$rustup_dir" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if [[ "$kb" -gt 0 ]]; then
            rm -rf "${rustup_dir:?}/"* 2>/dev/null && { echo -e "  ${GREEN}✓${NC} 已清理 Rustup 下载缓存 ($(format_size_kb "$kb"))"; total=$((total + kb)); ((cleaned++)); }
        fi
    fi

    # Spotify 缓存
    local spotify_cache="$HOME/Library/Application Support/Spotify/Cache"
    if [[ -d "$spotify_cache" ]]; then
        kb=$(du -sk "$spotify_cache" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if [[ "$kb" -gt 0 ]]; then
            rm -rf "${spotify_cache:?}/"* 2>/dev/null && { echo -e "  ${GREEN}✓${NC} 已清理 Spotify 缓存 ($(format_size_kb "$kb"))"; total=$((total + kb)); ((cleaned++)); }
        fi
    fi

    (( cleaned == 0 )) && echo -e "  ${YELLOW}-${NC} 无可清理的废纸篓或大型开发缓存"
    return 0
}

# Linux: 应用残留与旧配置（保守：只提示+确认已知安全缓存目录）
cleanup_linux_app_residue() {
    echo -e "\n${YELLOW}正在扫描 Linux 应用残留/缓存...${NC}"
    local found=0

    # JetBrains 旧版本缓存/日志（保留当前配置，清理 system/log/caches）
    if [[ -d "$HOME/.cache/JetBrains" ]]; then
        local sz; sz=$(get_dir_size "$HOME/.cache/JetBrains")
        if [[ "$sz" != "0KB" && "$sz" != "N/A" ]]; then
            echo -e "  - JetBrains 缓存: ${YELLOW}$sz${NC} ($HOME/.cache/JetBrains)"
            if confirm_internal "清理 JetBrains 缓存"; then
                rm -rf "${HOME}/.cache/JetBrains/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 JetBrains 缓存"
                found=1
            fi
        fi
    fi
    # JetBrains 系统索引/缓存（~/.local/share/JetBrains/*/system）
    local jb_sys_kb=0
    while IFS= read -r -d '' d; do
        local k; k=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$k" =~ ^[0-9]+$ ]] && jb_sys_kb=$((jb_sys_kb + k))
    done < <(find "$HOME/.local/share/JetBrains" -maxdepth 2 -type d -name "system" -print0 2>/dev/null)
    if [[ $jb_sys_kb -gt 102400 ]]; then
        echo -e "  - JetBrains IDE system 缓存/索引: ${YELLOW}$(format_size_kb "$jb_sys_kb")${NC} (可重建，但下次打开项目会重建索引)"
        if [[ $BATCH_MODE -eq 0 ]]; then
            if confirm_action "清理 JetBrains system 缓存 (会触发重建索引)" "$(format_size_kb "$jb_sys_kb")"; then
                find "$HOME/.local/share/JetBrains" -maxdepth 2 -type d -name "system" -exec rm -rf {} + 2>/dev/null
                echo -e "  ${GREEN}✓${NC} 已清理 JetBrains system 缓存"
                found=1
            fi
        else
            echo -e "  ${YELLOW}-${NC} 非交互模式跳过 JetBrains system 缓存（影响索引）"
        fi
    fi

    # Wine/Deepin-Wine 缓存
    for wdir in "$HOME/.deepinwine" "$HOME/.cache/wine" "$HOME/.wine/drive_c/users/$USER/Temp"; do
        [[ -d "$wdir" ]] || continue
        local wsz; wsz=$(get_dir_size "$wdir")
        [[ "$wsz" == "0KB" || "$wsz" == "N/A" ]] && continue
        echo -e "  - Wine 目录: ${YELLOW}$wsz${NC} $wdir (可能含应用数据，请谨慎)"
        if [[ $BATCH_MODE -eq 0 ]]; then
            if confirm_action "清理 $wdir (仅清理缓存/临时内容)" "$wsz"; then
                # 只清理明显的缓存/临时子目录
                find "$wdir" -type d \( -name "Cache" -o -name "cache" -o -name "Temp" -o -name "tmp" \) -exec rm -rf {} + 2>/dev/null
                echo -e "  ${GREEN}✓${NC} 已清理 $wdir 中的缓存/临时目录"
                found=1
            fi
        fi
    done

    # 旧的下载残留安装包（保守：只列出，不自动删）
    local -a pkg_files=()
    while IFS= read -r -d '' f; do pkg_files+=("$f"); done < <(find "$HOME/Downloads" -maxdepth 1 -type f \( -name "*.deb" -o -name "*.rpm" -o -name "*.AppImage" -o -name "*.tar.gz" -o -name "*.zip" \) -mtime +30 -print0 2>/dev/null)
    if [[ ${#pkg_files[@]} -gt 0 ]]; then
        local pkg_kb=0
        for f in "${pkg_files[@]}"; do
            local k; k=$(du -k "$f" 2>/dev/null | cut -f1); [[ "$k" =~ ^[0-9]+$ ]] && pkg_kb=$((pkg_kb + k))
        done
        echo -e "  - 下载目录中 ${YELLOW}${#pkg_files[@]}${NC} 个超过 30 天的安装包/压缩包: ${YELLOW}$(format_size_kb "$pkg_kb")${NC}"
        echo -e "    ${YELLOW}提示:${NC} 可通过菜单 3(清理下载文件夹) 或手动清理"
        found=1
    fi

    [[ $found -eq 0 ]] && echo -e "  ${YELLOW}-${NC} 未发现明显的可安全清理的应用残留"
    return 0
}

# Linux: Snap/Flatpak 残留
cleanup_snap_flatpak_residue() {
    echo -e "\n${YELLOW}正在清理 Snap/Flatpak 残留...${NC}"
    local did=0

    if command -v snap &> /dev/null; then
        echo -e "  - 检测到 Snap"
        # 禁用旧版本保留
        local snap_cache="/var/lib/snapd/cache"
        [[ -d /opt/var/lib/snapd/cache ]] && snap_cache="/opt/var/lib/snapd/cache"
        if [[ -d "$snap_cache" ]]; then
            local ssize; ssize=$(du -sh "$snap_cache" 2>/dev/null | awk '{print $1}')
            echo -e "  - Snap cache: ${YELLOW}${ssize:-0}${NC}"
        fi
        if confirm_internal "清理 Snap 旧修订版本并精简缓存"; then
            ensure_sudo "snap cleanup" && {
                # 保留 2 个修订
                sudo snap set system refresh.retain=2 >/dev/null 2>&1 || true
                # 删除 disabled revisions
                local disabled
                disabled=$(snap list --all 2>/dev/null | awk '/disabled/{print $1, $3}')
                if [[ -n "$disabled" ]]; then
                    while read -r name rev; do
                        [[ -z "$name" || -z "$rev" ]] && continue
                        sudo snap remove "$name" --revision="$rev" >/dev/null 2>&1 && echo -e "    已移除 $name rev $rev"
                    done <<< "$disabled"
                fi
                # 清理 snapd cache
                for sc in /var/lib/snapd/cache /opt/var/lib/snapd/cache; do
                    [[ -d "$sc" ]] && sudo rm -rf "${sc:?}/"* 2>/dev/null
                done
                echo -e "  ${GREEN}✓${NC} 已清理 Snap 残留"
                did=1
            }
        fi
    fi

    if command -v flatpak &> /dev/null; then
        echo -e "  - 检测到 Flatpak"
        local fsize; fsize=$(du -sh "$HOME/.local/share/flatpak" 2>/dev/null | awk '{print $1}')
        [[ -n "$fsize" ]] && echo -e "  - Flatpak 用户数据: ${YELLOW}$fsize${NC}"
        if confirm_internal "清理 Flatpak 未使用的运行时/应用"; then
            flatpak uninstall --unused -y >/dev/null 2>&1 && echo -e "  ${GREEN}✓${NC} 已清理 Flatpak 未使用运行时"
            # 清理 flatpak 缓存
            rm -rf "$HOME/.cache/flatpak"/* 2>/dev/null || true
            did=1
        fi
    fi

    [[ $did -eq 0 ]] && echo -e "  ${YELLOW}-${NC} 未检测到 Snap/Flatpak 或已跳过"
    return 0
}

# 清理 PNPM 缓存
cleanup_pnpm() {
    if ! command -v pnpm &> /dev/null; then
        echo -e "  - 未检测到 PNPM，跳过"
        return 0
    fi
    echo -e "  - ${GREEN}检测到 PNPM${NC}，准备清理 Store..."

    # 批量模式下跳过确认
    if [[ $BATCH_MODE -eq 0 ]]; then
        read -r -p "  - 确认清理 PNPM 无效包 (store prune)? [y/N] " response
        if [[ ! "$response" =~ ^[Yy]$ ]]; then
            echo -e "  ${YELLOW}-${NC} 已跳过 PNPM 缓存清理"
            return
        fi
    fi

    # pnpm 常由 corepack 代理；离线/网络受限时 corepack 会直接抛 Node 堆栈。
    # 这里把输出重定向到临时文件，失败时只给简洁提示，避免刷屏。
    local out rc
    out=$(mktemp 2>/dev/null || echo "/tmp/pnpm_prune.$$")
    run_with_timeout 30 env COREPACK_ENABLE_NETWORK=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 pnpm store prune >"$out" 2>&1
    rc=$?
    if [[ $rc -eq 0 ]]; then
        echo -e "  ${GREEN}✓${NC} 已清理 PNPM 孤儿包"
    elif [[ $rc -eq 124 ]]; then
        echo -e "  ${YELLOW}⚠${NC} PNPM store prune 超时（30s），已跳过"
        echo -e "     可手动执行: pnpm store prune"
    elif grep -qiE 'corepack|registry\.npmjs|fetch failed|ECONN|ENOTFOUND|ETIMEDOUT|ConnectTimeout' "$out" 2>/dev/null; then
        echo -e "  ${YELLOW}⚠${NC} pnpm 由 corepack 代理且无法访问网络，已跳过"
        echo -e "     可安装独立 pnpm 或联网后手动执行: pnpm store prune"
    else
        echo -e "  ${RED}✗${NC} 清理 PNPM 时出现错误 (exit=$rc)"
        tail -n 1 "$out" 2>/dev/null | sed 's/^/     /'
    fi
    rm -f "$out"
}

# 清理 Docker 缓存
# 安全边界: 清单整体确认/批量模式只做保守 prune (不动卷和所有未使用镜像);
# 带 -a --volumes 或清空虚拟机数据属于高风险, 必须单独确认。
cleanup_docker() {
    if ! command -v docker &> /dev/null; then
        echo -e "  - 未检测到 Docker，跳过"
        return 0
    fi

    if docker info > /dev/null 2>&1; then
        echo -e "  - Docker 系统信息:"
        docker system df 2>/dev/null || true
        if [[ "${CLEANUP_CONFIRMED:-0}" == "1" || $BATCH_MODE -eq 1 ]]; then
            echo -e "  ${BLUE}批量模式使用保守清理: 保留卷与未使用镜像${NC}"
            if run_with_timeout 120 docker system prune --force 2>&1; then
                echo -e "  ${GREEN}✓${NC} 已清理 Docker 悬空镜像/停止容器/网络/构建缓存"
            else
                local rc=$?
                if [[ $rc -eq 124 ]]; then
                    echo -e "  ${YELLOW}⚠${NC} Docker prune 超时（120s），已跳过"
                else
                    echo -e "  ${RED}✗${NC} Docker 保守清理失败 (exit=$rc)"
                fi
            fi
        elif confirm_action_always "彻底清理 Docker 镜像/容器/卷 (prune -a --volumes, 会删除未使用卷数据)"; then
            if run_with_timeout 120 docker system prune -a --volumes --force 2>&1; then
                echo -e "  ${GREEN}✓${NC} 已彻底清理 Docker 缓存"
            else
                local rc=$?
                if [[ $rc -eq 124 ]]; then
                    echo -e "  ${YELLOW}⚠${NC} Docker prune 超时（120s），已跳过"
                    echo -e "     可手动执行: docker system prune -a --volumes --force"
                else
                    echo -e "  ${RED}✗${NC} 清理 Docker 缓存时出现错误 (exit=$rc)"
                fi
            fi
        else
            echo -e "  ${YELLOW}-${NC} 已跳过 Docker 高风险清理"
        fi
    else
        echo -e "  ${YELLOW}!${NC} Docker 服务未运行，无法执行常规瘦身清理(prune)。"
        if [[ $BATCH_MODE -eq 0 && "${CLEANUP_CONFIRMED:-0}" != "1" ]]; then
            if confirm_action_always "彻底删除所有 Docker 虚拟机数据 (将清空所有镜像和容器!)"; then
                echo -e "  - 正在清空 Docker 虚拟机数据..."
                rm -rf "$HOME/Library/Containers/com.docker.docker/Data/vms"/* 2>/dev/null
                rm -rf "$HOME/.docker/machine"/* 2>/dev/null
                echo -e "  ${GREEN}✓${NC} 已彻底清空 Docker 数据"
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Docker 清理"
            fi
        else
            echo -e "  ${YELLOW}-${NC} Docker 未运行且处于非交互/整体确认模式，已跳过高风险清理"
        fi
    fi
}

# 可配置清理目标 (新增目录/文件只需在 CLEAN_RULES 追加一行)
# 字段(用 | 分隔): 名称|路径|类型|递归|确认|保留天数|说明
#   类型: dir  = 清理目录内容(保留目录本身)
#         path = 删除整个目录/路径
#         file = 删除单个文件
#         glob = 按通配符删除匹配文件
#   递归: 1 = 包含子目录, 0 = 仅当前层 (file/glob 忽略此字段)
#   确认: 1 = 交互执行时删除前询问, 0 = 直接删除 (非交互/cron 始终不询问)
#   保留天数: 0 = 不按时间过滤; N = 只清理 N 天前未修改的内容
#   说明: 展示给用户的补充信息, 可留空
# 说明: 路径中的 $HOME 在加载时展开; 路径不要加引号; 用 43 号菜单统一执行本配置
declare -a CLEAN_RULES=(
    "npx 缓存|$HOME/.npm/_npx|dir|1|0|0|npx 临时安装的包，下次执行会自动重新下载"
    "/opt/tmp 过期部署包|/opt/tmp|dir|0|0|90|仅清理 90 天前的部署包"
    "pnpm store|$HOME/Library/pnpm/store|dir|1|1|0|清空后首次安装依赖会重新下载"
    # ---- 开发工具缓存 (纯缓存, 可安全重建) ----
    "pip 缓存|$HOME/.cache/pip|dir|1|0|0|pip 下载的包缓存, 下次安装自动重新下载"
    "Selenium WebDriver|$HOME/.cache/selenium|dir|1|0|0|Selenium 浏览器驱动缓存"
    "Gradle daemon 日志|$HOME/.gradle/daemon|dir|1|0|7|Gradle daemon 日志, 保留 7 天"
    "gcloud SDK 缓存|$HOME/.cache/gcloud|dir|1|0|0|Google Cloud SDK 下载缓存"
    "Yarn 缓存|$HOME/.cache/yarn|dir|1|0|0|Yarn 包缓存"
    "Bun 缓存|$HOME/.bun/install/cache|dir|1|0|0|Bun 运行时包缓存"
    # ---- 追加示例 (取消注释即可生效) ----
    # "旧下载安装包|$HOME/Downloads/*.dmg|glob|0|1|30|只清理 30 天前的 dmg"
    # "单个缓存文件|$HOME/.cache/foo.bin|file|0|0|7|7 天前的单文件缓存"
    # "整个缓存目录|$HOME/.foo/cache|path|1|1|30|目录内 30 天无更新时整体删除"
)

# 卸载残留清理规则 (按标准 macOS 位置通用匹配, 无需硬编码具体路径)
# 格式: 名称::路径名匹配(ERE)::BundleID 匹配(ERE)::说明
#   - 使用 :: 分隔，正则中可安全使用 |
#   - 路径名匹配作用于各标准残留位置下的条目名 (自动去掉 .plist/.savedState 后缀)
#   - BundleID 匹配用于识别属于已安装应用的条目; 命中已安装应用时自动跳过
#   - 只有在系统中找不到对应应用时才会清理
# 新增规则只需追加一行; 示例:
#   "旧版某某::^OldApp( Data)?$::^com\.example\.oldapp$::应用已卸载时清理"
declare -a APP_RESIDUE_RULES=(
    "TRAE Work/SOLO::^(TRAE SOLO CN|\.trae-aicc)$::^(cn\.trae\.solo\.app|com\.trae\.app$)::TRAE Work/SOLO 已合并到 TRAE，清理旧客户端残留"
    "旧版 TRAE::^(Trae|\.trae)$::^com\.trae\.app$::旧版 Trae 已迁移到 TRAE CN 时清理残留数据"
    "iTools Pro 残留::^hk\.thinksky\.iTools-Pro$::^hk\.thinksky\.iTools-Pro$::iTools Pro 已卸载时清理偏好设置与 HTTPStorages 残留"
)

# 标准残留位置 (用户级, 不涉及 sudo)
APP_RESIDUE_ROOTS=(
    "$HOME/Library/Application Support"
    "$HOME/Library/Caches"
    "$HOME/Library/Logs"
    "$HOME/Library/Containers"
    "$HOME/Library/Group Containers"
    "$HOME/Library/HTTPStorages"
    "$HOME/Library/WebKit"
    "$HOME/Library/Saved Application State"
    "$HOME/Library/Preferences"
    "$HOME/Library/Preferences/ByHost"
    "$HOME/Library/LaunchAgents"
    "$HOME"
)

# 办公 / 协作软件缓存规则
# Electron 类办公/协作软件根目录 (存在才处理), 只清运行时缓存
OFFICE_ELECTRON_ROOTS=(
    "$HOME/Library/Application Support/Xmind/Electron v3"
    "$HOME/Library/Application Support/Notion"
    "$HOME/Library/Application Support/obsidian"
)

OFFICE_ELECTRON_SUBS=("Cache" "CachedData" "Code Cache" "GPUCache" "DawnGraphiteCache" "DawnWebGPUCache" "GrShaderCache" "GraphiteDawnCache" "ShaderCache" "Crashpad" "logs" "Logs")

# 即时通讯 / 协作软件缓存规则
# 沙盒容器缓存: bundle-id::名称 (只清 Data/Library/Caches 与 ~/Library/Caches/<id>)
IM_CONTAINER_APPS=(
    "com.tencent.xinWeChat::微信"
    "com.tencent.qq::QQ"
    "com.alibaba.DingTalkMac::钉钉"
    "com.bytedance.feishu::飞书"
    "com.tencent.WeWorkMac::企业微信"
    "ru.keepcoder.Telegram::Telegram"
    "net.whatsapp.WhatsApp::WhatsApp"
    "com.hnc.Discord::Discord"
    "com.tinyspeck.slackmacgap::Slack"
    "com.microsoft.teams2::Microsoft Teams"
    "jp.naver.line.mac::LINE"
)

# Electron 类 IM 的应用名 (~/Library/Application Support/<name> 下的运行时缓存)
IM_ELECTRON_APPS=("DingTalkMac" "Feishu" "Lark" "com.tencent.WeWorkMac" "Discord" "discord" "Slack" "Microsoft Teams" "com.tencent.meeting")

# 应用专属缓存规则: 名称::路径::确认(0/1)::说明
# 只允许放可重建缓存; 严禁放 Documents/备份/聊天记录
OFFICE_CACHE_RULES=(
    "WPS 运行缓存::$HOME/Library/Containers/com.kingsoft.wpsoffice.mac/Data/.kingsoft/office6/cache::0::可自动重建"
    "WPS 云字体缓存::$HOME/Library/Containers/com.kingsoft.wpsoffice.mac/Data/.kingsoft/office6/data/fonts::1::使用云字体的文档会重新下载字体"
    "WPS 插件包缓存::$HOME/Library/Containers/com.kingsoft.wpsoffice.mac/Data/.kingsoft/wps/addons/pool::1::插件会按需重新下载"
    "Office 文件缓存::$HOME/Library/Group Containers/UBF8T346G9.Office/OfficeFileCache::0::可重新下载"
    "Office 协作临时文件::$HOME/Library/Group Containers/UBF8T346G9.Office/Meeting Temp::0::可重新生成"
)

# 用户数据保护: 命中这些路径一律不删 (聊天记录/文档/图片视频等)
PROTECTED_DATA_PATTERNS=("/Data/Documents" "/Documents/" "/Desktop/" "/Downloads/" "/Pictures/" "/Movies/" "/data/backup" "/kccsdkbak")

# 菜单系统 - 支持多选和默认选中
# 一级分类 (二级菜单默认收起, TUI 中按 →/← 展开或收起)
# 参考电脑管家类工具的用词: 缓存垃圾 / 系统垃圾 / 深度清理 / 隐私痕迹
CATEGORIES=("缓存垃圾" "开发缓存" "系统垃圾" "存储整理" "深度清理" "隐私与数据")
# 每个分类的风险提示 (显示在分类名后, 便于判断是否可直接勾选)
CATEGORY_HINTS=("可随时重建" "可随时重建" "可随时重建" "删除前请确认" "需重装或重建" "删除后不可恢复")

# ============================================================================
# 配置驱动清理引擎
# ----------------------------------------------------------------------------
# 新增一条清理规则或一个菜单项，只需在下方 CLEAN_CONFIG_JSON 追加配置，
# 不必编写新的 shell 函数；整个脚本仍是一个文件，拷贝即可在其他主机运行。
#
# 规则级字段：
#   id                规则唯一标识，菜单通过 id 引用
#   name              规则显示名
#   path              目标路径，支持 ~ 与 $HOME 展开；必须是绝对路径
#   action            purge_children | delete_self | match_files | purge_named_children
#   confirm           删除前是否询问（批量模式下由整体确认代替）
#   older_than_days   仅处理 N 天前的文件（按 mtime）
#   age_env           可用环境变量覆盖 older_than_days（保留旧版可配置能力）
#   max_depth         match_files / purge_named_children 的搜索深度
#   children          purge_named_children 要删除的子目录名白名单
#   privilege         required | auto | never
#                       required 固定需要管理员权限
#                       auto     扫描时探测可写性，不可写才提权（默认）
#                       never    不提权，失败仅提示
#   files[]           match_files 的文件筛选，prefix/suffix 为正则，逐条可配 confirm 与天数
# ============================================================================
read -r -d '' CLEAN_CONFIG_JSON <<'CLEAN_CONFIG_JSON_EOF' || true
{
  "version": 1,
  "defaults": { "confirm": true, "older_than_days": 0, "privilege": "auto", "max_depth": 1 },
  "menus": [
    {
      "id": "old-installers-mac",
      "num": 16,
      "title": "清理旧安装包",
      "category": "存储整理",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": ["old-installers-downloads", "old-installers-desktop"]
    },
    {
      "id": "old-installers-linux",
      "num": 19,
      "title": "清理旧安装包",
      "category": "存储整理",
      "platforms": ["linux"],
      "default_checked": true,
      "rules": ["old-installers-downloads", "old-installers-desktop"]
    },
    {
      "id": "misc-app-cache",
      "num": 12,
      "title": "清理其他常用软件缓存",
      "category": "缓存垃圾",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": ["misc-electron-runtime"]
    },
    {
      "id": "build-tool-cache",
      "num": 6,
      "title": "清理构建工具缓存",
      "category": "开发缓存",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": [
        "build-gradle-caches", "build-gradle-dists",
        "build-cargo-cache", "build-cargo-src",
        "build-go-build", "build-go-modcache",
        "build-nuget", "build-composer-mac", "build-composer",
        "build-bazel-mac", "build-bazel",
        "build-yarn-cache", "build-bun"
      ],
      "hooks": ["cleanup_maven_repo", "cleanup_pnpm_store_full"]
    },
    {
      "id": "office-im-cache",
      "num": 11,
      "title": "清理办公与通讯缓存",
      "category": "缓存垃圾",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": [
        "office-wps-cache", "office-wps-fonts", "office-wps-addons",
        "office-ms-filecache", "office-ms-temp",
        "office-electron-xmind", "office-electron-notion", "office-electron-obsidian",
        "office-autoupdater-xmind", "office-autoupdater-notion", "office-autoupdater-obsidian",
        "cache-tenant-xinWeChat", "cache-tenant-qq", "cache-tenant-DingTalkMac",
        "cache-tenant-feishu", "cache-tenant-WeWorkMac", "cache-tenant-Telegram",
        "cache-tenant-WhatsApp", "cache-tenant-Discord", "cache-tenant-slackmacgap",
        "cache-tenant-teams2", "cache-tenant-line",
        "im-lib-cache", "im-electron-runtime"
      ],
      "hooks": ["cleanup_wechat_cache"]
    },
    {
      "id": "dev-cache",
      "num": 5,
      "title": "清理开发环境缓存",
      "category": "开发缓存",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": [
        "dev-brew", "dev-npm", "dev-pnpm", "dev-yarn", "dev-pip", "dev-uv",
        "dev-dot-cache"
      ],
      "hooks": ["cleanup_npx_cache"]
    },
    {
      "id": "ide-cache",
      "num": 1,
      "title": "清理 IDE 缓存",
      "category": "开发缓存",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": [
        "ide-electron-runtime",
        "ide-jetbrains-caches", "ide-jetbrains-support", "ide-jetbrains-logs",
        "ide-androidstudio-cache", "ide-androidstudio-support",
        "ide-sublime-cache", "ide-eclipse-p2"
      ]
    },
    {
      "id": "browser-cache",
      "num": 9,
      "title": "清理浏览器缓存",
      "category": "缓存垃圾",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": [
        "browser-chromium-root", "browser-chromium-profile",
        "browser-chromium-sw-storage", "browser-chromium-sw-script",
        "browser-firefox-cache", "browser-firefox-startup",
        "browser-safari-caches"
      ],
      "hooks": ["cleanup_chrome_code_sign_clones"],
      "size_hooks": ["chrome_clone_size_kb"]
    },
    {
      "id": "app-container-cache",
      "num": 2,
      "title": "清理应用缓存与容器",
      "category": "缓存垃圾",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": ["container-caches", "container-cachedb", "wallpaper-cache"],
      "hooks": ["cleanup_user_cache_menu", "cleanup_mail_quicklook"],
      "size_hooks": ["user_cache_size_kb"]
    },
    {
      "id": "logs-diagnostics",
      "num": 3,
      "title": "清理日志与诊断",
      "category": "系统垃圾",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": ["diag-db", "audit-logs", "diagnostic-reports"],
      "hooks": ["cleanup_all_logs_states_macos", "cleanup_system_var_logs"]
    },
    {
      "id": "temp-residue",
      "num": 4,
      "title": "清理系统临时与部署残留",
      "category": "系统垃圾",
      "platforms": ["macos"],
      "default_checked": true,
      "rules": ["software-update-cache", "var-folders-old"],
      "hooks": ["cleanup_temp_menu", "cleanup_opt_tmp", "cleanup_zsh_compdump_dups"]
    },
    {
      "id": "go-installed-tools",
      "num": 28,
      "title": "删除 Go 已安装工具（不是缓存）",
      "category": "存储整理",
      "platforms": ["macos"],
      "default_checked": false,
      "rules": ["build-go-bin"]
    },
    {
      "id": "vm-image-storage",
      "num": 29,
      "title": "删除虚拟机镜像（可能包含用户数据）",
      "category": "存储整理",
      "platforms": ["macos"],
      "default_checked": false,
      "rules": ["dev-vm-images", "dev-vm-images-agent"]
    }
  ],
  "rules": [
    {
      "id": "old-installers-downloads",
      "name": "下载目录旧安装包",
      "path": "~/Downloads",
      "action": "match_files",
      "privilege": "never",
      "max_depth": 2,
      "files": [
        { "prefix": "^", "suffix": "\\.(dmg|pkg|mpkg)$", "confirm": false, "older_than_days": 30, "age_env": "OLD_INSTALLER_DAYS" }
      ]
    },
    {
      "id": "old-installers-desktop",
      "name": "桌面旧安装包",
      "path": "~/Desktop",
      "action": "match_files",
      "privilege": "never",
      "max_depth": 2,
      "files": [
        { "prefix": "^", "suffix": "\\.(dmg|pkg|mpkg)$", "confirm": false, "older_than_days": 30, "age_env": "OLD_INSTALLER_DAYS" }
      ]
    },
    {
      "id": "misc-electron-runtime",
      "name": "其他软件运行时缓存",
      "path": "~/Library/Application Support",
      "action": "purge_named_children",
      "privilege": "never",
      "confirm": false,
      "max_depth": 2,
      "children": ["Cache", "CachedData", "CachedExtensions", "CachedExtensionVSIXs", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "logs", "Crashpad"],
      "parent_allow": ["Xmind", "Notion", "Obsidian", "Devin", "Sogou", "com.baidu.BaiduNetdisk-mac", "io.github.clash-verge-rev.clash-verge-rev", "com.metacubex.ClashX.meta", "Surge", "Tailscale", "Steam", "Epic Games", "com.epicgames.EpicGamesLauncher"]
    },
    { "id": "build-gradle-caches", "name": "Gradle 缓存", "path": "~/.gradle/caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-gradle-dists", "name": "Gradle 发行包缓存", "path": "~/.gradle/wrapper/dists", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-cargo-cache", "name": "Cargo 下载缓存", "path": "~/.cargo/registry/cache", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-cargo-src", "name": "Cargo 解包源码", "path": "~/.cargo/registry/src", "action": "purge_children", "privilege": "never", "confirm": false },
    {
      "id": "build-go-build",
      "name": "Go 编译缓存",
      "action": "run_command",
      "privilege": "never",
      "confirm": false,
      "command": "go clean -cache",
      "size_command": "du -sk ~/.cache/go-build"
    },
    {
      "id": "build-go-modcache",
      "name": "Go 模块缓存",
      "action": "run_command",
      "privilege": "never",
      "confirm": false,
      "command": "go clean -modcache",
      "size_command": "du -sk ~/go/pkg"
    },
    { "id": "build-go-bin", "name": "Go 已安装二进制", "path": "~/go/bin", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-nuget", "name": "NuGet 包缓存", "path": "~/.nuget/packages", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-composer-mac", "name": "Composer 缓存", "path": "~/Library/Caches/composer", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-composer", "name": "Composer 缓存", "path": "~/.composer/cache", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-bazel-mac", "name": "Bazel 缓存", "path": "~/Library/Caches/bazel", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-bazel", "name": "Bazel 缓存", "path": "~/.cache/bazel", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-yarn-cache", "name": "Yarn 缓存", "path": "~/.cache/yarn", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "build-bun", "name": "Bun 安装缓存", "path": "~/.bun/install/cache", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "office-wps-cache", "name": "WPS 运行缓存", "path": "~/Library/Containers/com.kingsoft.wpsoffice.mac/Data/.kingsoft/office6/cache", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "office-wps-fonts", "name": "WPS 云字体缓存", "path": "~/Library/Containers/com.kingsoft.wpsoffice.mac/Data/.kingsoft/office6/data/fonts", "action": "purge_children", "privilege": "never", "confirm": true },
    { "id": "office-wps-addons", "name": "WPS 插件包缓存", "path": "~/Library/Containers/com.kingsoft.wpsoffice.mac/Data/.kingsoft/wps/addons/pool", "action": "purge_children", "privilege": "never", "confirm": true },
    { "id": "office-ms-filecache", "name": "Office 文件缓存", "path": "~/Library/Group Containers/UBF8T346G9.Office/OfficeFileCache", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "office-ms-temp", "name": "Office 协作临时文件", "path": "~/Library/Group Containers/UBF8T346G9.Office/Meeting Temp", "action": "purge_children", "privilege": "never", "confirm": false },
    {
      "id": "office-electron-xmind", "name": "Xmind Electron 缓存",
      "path": "~/Library/Application Support/Xmind/Electron v3",
      "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 1,
      "children": ["Cache", "CachedData", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "Crashpad", "logs", "Logs"]
    },
    {
      "id": "office-electron-notion", "name": "Notion Electron 缓存",
      "path": "~/Library/Application Support/Notion",
      "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 1,
      "children": ["Cache", "CachedData", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "Crashpad", "logs", "Logs"]
    },
    {
      "id": "office-electron-obsidian", "name": "Obsidian Electron 缓存",
      "path": "~/Library/Application Support/obsidian",
      "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 1,
      "children": ["Cache", "CachedData", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "Crashpad", "logs", "Logs"]
    },
    { "id": "office-autoupdater-xmind", "name": "Xmind 自动更新包", "path": "~/Library/Application Support/Xmind/Electron v3", "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 2, "children": ["auto-updater"] },
    { "id": "office-autoupdater-notion", "name": "Notion 自动更新包", "path": "~/Library/Application Support/Notion", "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 2, "children": ["auto-updater"] },
    { "id": "office-autoupdater-obsidian", "name": "Obsidian 自动更新包", "path": "~/Library/Application Support/obsidian", "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 2, "children": ["auto-updater"] },
    { "id": "cache-tenant-xinWeChat", "name": "微信容器缓存", "path": "~/Library/Containers/com.tencent.xinWeChat/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-qq", "name": "QQ 容器缓存", "path": "~/Library/Containers/com.tencent.qq/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-DingTalkMac", "name": "钉钉容器缓存", "path": "~/Library/Containers/com.alibaba.DingTalkMac/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-feishu", "name": "飞书容器缓存", "path": "~/Library/Containers/com.bytedance.feishu/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-WeWorkMac", "name": "企业微信容器缓存", "path": "~/Library/Containers/com.tencent.WeWorkMac/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-Telegram", "name": "Telegram 容器缓存", "path": "~/Library/Containers/ru.keepcoder.Telegram/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-WhatsApp", "name": "WhatsApp 容器缓存", "path": "~/Library/Containers/net.whatsapp.WhatsApp/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-Discord", "name": "Discord 容器缓存", "path": "~/Library/Containers/com.hnc.Discord/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-slackmacgap", "name": "Slack 容器缓存", "path": "~/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-teams2", "name": "Microsoft Teams 容器缓存", "path": "~/Library/Containers/com.microsoft.teams2/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "cache-tenant-line", "name": "LINE 容器缓存", "path": "~/Library/Containers/jp.naver.line.mac/Data/Library/Caches", "action": "purge_children", "privilege": "never", "confirm": false },
    {
      "id": "im-lib-cache", "name": "通讯软件 Library 缓存",
      "path": "~/Library/Caches",
      "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 1,
      "children": ["com.tencent.xinWeChat", "com.tencent.qq", "com.alibaba.DingTalkMac", "com.bytedance.feishu", "com.tencent.WeWorkMac", "ru.keepcoder.Telegram", "net.whatsapp.WhatsApp", "com.hnc.Discord", "com.tinyspeck.slackmacgap", "com.microsoft.teams2", "jp.naver.line.mac"]
    },
    {
      "id": "im-electron-runtime", "name": "通讯软件运行时缓存",
      "path": "~/Library/Application Support",
      "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 2,
      "children": ["Cache", "CachedData", "CachedExtensions", "CachedExtensionVSIXs", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "logs", "Crashpad"],
      "parent_allow": ["DingTalkMac", "Feishu", "Lark", "com.tencent.WeWorkMac", "Discord", "discord", "Slack", "Microsoft Teams", "com.tencent.meeting"]
    },
    { "id": "dev-brew", "name": "Homebrew 清理", "action": "run_command", "privilege": "never", "confirm": false, "command": "brew cleanup --prune=all -s", "size_command": "du -sk ~/Library/Caches/Homebrew" },
    { "id": "dev-npm", "name": "NPM 缓存", "action": "run_command", "privilege": "never", "confirm": false, "command": "npm cache clean --force", "size_command": "du -sk ~/.npm" },
    { "id": "dev-pnpm", "name": "PNPM 孤儿包", "action": "run_command", "privilege": "never", "confirm": false, "command": "pnpm store prune", "size_command": "du -sk ~/Library/pnpm/store" },
    { "id": "dev-yarn", "name": "Yarn 缓存", "action": "run_command", "privilege": "never", "confirm": false, "command": "yarn cache clean", "size_command": "du -sk ~/Library/Caches/Yarn" },
    { "id": "dev-pip", "name": "pip 缓存", "action": "run_command", "privilege": "never", "confirm": false, "command": "pip3 cache purge", "size_command": "du -sk ~/Library/Caches/pip" },
    { "id": "dev-uv", "name": "uv 缓存", "action": "run_command", "privilege": "never", "confirm": false, "command": "uv cache clean", "size_command": "du -sk ~/.cache/uv" },
    {
      "id": "dev-dot-cache", "name": "开发工具缓存 ~/.cache",
      "path": "~/.cache",
      "action": "purge_named_children", "privilege": "auto", "confirm": false, "max_depth": 1,
      "children": ["codex-runtimes", "puppeteer", "chrome-devtools-mcp", "node", "opencode", "vscode-ripgrep", "netscan"]
    },
    { "id": "dev-vm-images", "name": "虚拟机镜像", "path": "~/Library/Application Support", "action": "find_pattern", "privilege": "never", "confirm": false, "pattern": "*/vm/images", "match_type": "dir" },
    { "id": "dev-vm-images-agent", "name": "AI Agent 虚拟机镜像", "path": "~/Library/Application Support", "action": "find_pattern", "privilege": "never", "confirm": false, "pattern": "*/ModularData/ai-agent/vm/images", "match_type": "dir" },
    {
      "id": "ide-electron-runtime", "name": "IDE 运行时缓存",
      "path": "~/Library/Application Support",
      "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 2,
      "children": ["Cache", "CachedData", "CachedExtensions", "CachedExtensionVSIXs", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "logs", "Crashpad"],
      "parent_allow": ["TRAE SOLO CN", "Trae CN", "Code", "Code - Insiders", "Windsurf", "Cursor", "VSCodium"]
    },
    { "id": "ide-jetbrains-caches", "name": "JetBrains 缓存", "path": "~/Library/Caches/JetBrains", "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 2, "children": ["caches", "index", "log", "logs", "tmp", "compile-server", "system"] },
    { "id": "ide-jetbrains-support", "name": "JetBrains 支持目录缓存", "path": "~/Library/Application Support/JetBrains", "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 2, "children": ["caches", "index", "log", "logs", "tmp", "compile-server", "system"] },
    { "id": "ide-jetbrains-logs", "name": "JetBrains 日志", "path": "~/Library/Logs/JetBrains", "action": "purge_children", "privilege": "never", "confirm": false },
    { "id": "ide-androidstudio-cache", "name": "Android Studio 缓存", "path": "~/Library/Caches/Google", "action": "find_pattern", "privilege": "never", "confirm": false, "pattern": "AndroidStudio*", "match_type": "dir" },
    { "id": "ide-androidstudio-support", "name": "Android Studio 支持目录缓存", "path": "~/Library/Application Support/Google", "action": "find_pattern", "privilege": "never", "confirm": false, "pattern": "AndroidStudio*/caches", "match_type": "dir" },
    { "id": "ide-sublime-cache", "name": "Sublime Text 缓存", "path": "~/Library/Caches", "action": "find_pattern", "privilege": "never", "confirm": false, "pattern": "com.sublimetext.*", "match_type": "dir" },
    { "id": "ide-eclipse-p2", "name": "Eclipse P2 插件池", "path": "~/.p2", "action": "purge_children", "privilege": "never", "confirm": true },
    {
      "id": "browser-chromium-root", "name": "Chromium 系浏览器根缓存",
      "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 1,
      "children": ["component_crx_cache", "extensions_crx_cache", "optimization_guide_model_store", "screen_ai", "WasmTtsEngine", "ShaderCache", "GrShaderCache", "GraphiteDawnCache", "DawnGraphiteCache", "DawnWebGPUCache"],
      "roots": [
        "~/Library/Application Support/Google/Chrome",
        "~/Library/Application Support/Microsoft Edge",
        "~/Library/Application Support/BraveSoftware/Brave-Browser",
        "~/Library/Application Support/Arc/User Data",
        "~/Library/Application Support/Vivaldi",
        "~/Library/Application Support/Chromium",
        "~/Library/Application Support/com.operasoftware.Opera",
        "~/.bb-browser/browser/user-data",
        "~/.bb-browser/clean-profile",
        "~/.bb-browser/chrome-data",
        "~/.bb-browser/dingtalk-profile"
      ]
    },
    {
      "id": "browser-chromium-profile", "name": "Chromium 系浏览器 Profile 缓存",
      "action": "purge_named_children", "privilege": "never", "confirm": false, "max_depth": 2,
      "children": ["Cache", "Code Cache", "GPUCache", "Media Cache", "DawnGraphiteCache", "DawnWebGPUCache", "GrShaderCache", "ShaderCache"],
      "roots": [
        "~/Library/Application Support/Google/Chrome",
        "~/Library/Application Support/Microsoft Edge",
        "~/Library/Application Support/BraveSoftware/Brave-Browser",
        "~/Library/Application Support/Arc/User Data",
        "~/Library/Application Support/Vivaldi",
        "~/Library/Application Support/Chromium",
        "~/Library/Application Support/com.operasoftware.Opera",
        "~/.bb-browser/browser/user-data",
        "~/.bb-browser/clean-profile",
        "~/.bb-browser/chrome-data",
        "~/.bb-browser/dingtalk-profile"
      ]
    },
    {
      "id": "browser-chromium-sw-storage", "name": "Chromium 系 Service Worker 缓存",
      "action": "find_pattern", "privilege": "never", "confirm": false,
      "pattern": "*/Service Worker/CacheStorage", "match_type": "dir",
      "roots": [
        "~/Library/Application Support/Google/Chrome",
        "~/Library/Application Support/Microsoft Edge",
        "~/Library/Application Support/BraveSoftware/Brave-Browser",
        "~/Library/Application Support/Arc/User Data",
        "~/Library/Application Support/Vivaldi",
        "~/Library/Application Support/Chromium",
        "~/Library/Application Support/com.operasoftware.Opera",
        "~/.bb-browser/browser/user-data",
        "~/.bb-browser/clean-profile",
        "~/.bb-browser/chrome-data",
        "~/.bb-browser/dingtalk-profile"
      ]
    },
    {
      "id": "browser-chromium-sw-script", "name": "Chromium 系 Service Worker 脚本缓存",
      "action": "find_pattern", "privilege": "never", "confirm": false,
      "pattern": "*/Service Worker/ScriptCache", "match_type": "dir",
      "roots": [
        "~/Library/Application Support/Google/Chrome",
        "~/Library/Application Support/Microsoft Edge",
        "~/Library/Application Support/BraveSoftware/Brave-Browser",
        "~/Library/Application Support/Arc/User Data",
        "~/Library/Application Support/Vivaldi",
        "~/Library/Application Support/Chromium",
        "~/Library/Application Support/com.operasoftware.Opera",
        "~/.bb-browser/browser/user-data",
        "~/.bb-browser/clean-profile",
        "~/.bb-browser/chrome-data",
        "~/.bb-browser/dingtalk-profile"
      ]
    },
    { "id": "browser-firefox-cache", "name": "Firefox 缓存", "path": "~/Library/Caches/Firefox/Profiles", "action": "find_pattern", "privilege": "never", "confirm": false, "pattern": "*/cache2", "match_type": "dir" },
    {
      "id": "browser-firefox-startup", "name": "Firefox 启动缓存",
      "action": "find_pattern", "privilege": "never", "confirm": false,
      "pattern": "*/startupCache", "match_type": "dir",
      "roots": [
        "~/Library/Caches/Firefox/Profiles",
        "~/Library/Application Support/Firefox/Profiles"
      ]
    },
    {
      "id": "browser-safari-caches", "name": "Safari / WebKit 缓存",
      "action": "purge_children", "privilege": "never", "confirm": false,
      "roots": [
        "~/Library/Caches/com.apple.Safari",
        "~/Library/Containers/com.apple.Safari/Data/Library/Caches",
        "~/Library/Containers/com.apple.Safari/Data/Library/Caches/com.apple.Safari",
        "~/Library/Caches/com.apple.Safari.SafeBrowsing",
        "~/Library/Caches/com.apple.WebKit.Networking",
        "~/Library/Caches/com.apple.WebKit.WebContent"
      ]
    },
    { "id": "container-caches", "name": "应用容器缓存目录", "path": "~/Library/Containers", "action": "find_pattern", "privilege": "never", "confirm": false, "pattern": "*/Caches", "match_type": "dir" },
    { "id": "container-cachedb", "name": "应用容器 Cache.db", "path": "~/Library/Containers", "action": "find_pattern", "privilege": "never", "confirm": false, "pattern": "*/Cache.db", "match_type": "file" },
    { "id": "wallpaper-cache", "name": "壁纸缓存", "path": "~/Library/Application Support/com.apple.wallpaper", "action": "purge_children", "privilege": "never", "confirm": true },
    { "id": "diag-db", "name": "系统诊断数据库", "path": "/private/var/db/diagnostics", "action": "purge_children", "privilege": "required", "confirm": true },
    { "id": "audit-logs", "name": "系统审计日志", "path": "/private/var/audit", "action": "match_files", "privilege": "required", "confirm": true, "max_depth": 1, "files": [{ "prefix": "^[0-9]", "suffix": "[0-9]$", "confirm": true, "older_than_days": 0 }] },
    { "id": "diagnostic-reports", "name": "系统诊断报告", "path": "/Library/Logs/DiagnosticReports", "action": "purge_children", "privilege": "auto", "confirm": true },
    { "id": "software-update-cache", "name": "系统软件更新缓存", "path": "/Library/Caches/com.apple.SoftwareUpdate", "action": "purge_children", "privilege": "required", "confirm": true },
    { "id": "var-folders-old", "name": "系统临时目录过期文件", "path": "/private/var/folders", "action": "match_files", "privilege": "required", "confirm": true, "max_depth": 20, "files": [{ "prefix": ".*", "suffix": ".*", "confirm": true, "older_than_days": 7 }] }
  ]
}
CLEAN_CONFIG_JSON_EOF

# 解析后的配置行（保留原始 TSV，查询时按字段解析，Bash 3.2 无关联数组）
CFG_MENU_ROWS=()
CFG_MENU_HOOK_ROWS=()
CFG_MENU_SIZEHOOK_ROWS=()
CFG_RULE_ROWS=()
CFG_FILE_ROWS=()
CFG_LOADED=0

# 允许的动作白名单：任何不在其中的 action 都会被拒绝，避免配置写错导致误删
cfg_action_allowed() {
    case "$1" in
        purge_children|delete_self|match_files|purge_named_children|run_command|find_pattern) return 0 ;;
        *) return 1 ;;
    esac
}

# 解析内嵌 JSON 为 TSV：优先 jq，其次 python3；两者都缺时显式失败
config_parse_to_tsv() {
    local tmp rc=1
    tmp=$(mktemp "${TMPDIR:-/tmp}/disk_clean_cfg.XXXXXX") || return 1
    printf '%s\n' "$CLEAN_CONFIG_JSON" > "$tmp"
    if command -v jq >/dev/null 2>&1; then
        # 注意：不用 @tsv，它会转义反斜杠，把正则里的 \. 变成 \\.
        jq -r '
          ((.menus // [])[] | ["M", (.num|tostring), .id, (.title // ""), (.category // ""),
              ((if .default_checked == null then true else .default_checked end)|tostring),
              (((.platforms // ["both"])|join(","))),
              (((.rules // [])|join(","))), (((.hooks // [])|join(","))),
              (((.size_hooks // [])|join(",")))] | join("\t")),
          ((.rules // [])[] | ["R", .id, (.name // ""), (.path // ""), (.action // ""),
              ((if .confirm == null then true else .confirm end)|tostring),
              (((.older_than_days // 0))|tostring),
              (.privilege // "auto"), (((.max_depth // 1))|tostring), (.age_env // ""),
              (((.children // [])|join(","))), (((.parent_allow // [])|join(","))),
              (((.skip_if_running // [])|join(","))), (.command // ""),
              (.check_command // ""), (.size_command // ""),
              (.pattern // ""), (.match_type // "dir"),
              (((.roots // [])|join(",")))] | join("\t")),
          (((.rules // [])[] | .id as $rid | (.files // [])[] |
              ["F", $rid, (.prefix // "^"), (.suffix // ""),
               ((if .confirm == null then true else .confirm end)|tostring),
               (((.older_than_days // 0))|tostring), (.age_env // "")] | join("\t")))
        ' "$tmp" 2>/dev/null && rc=0
    fi
    if [[ $rc -ne 0 ]] && command -v python3 >/dev/null 2>&1; then
        python3 - "$tmp" <<'CLEAN_CFG_PY' && rc=0
import json, sys
try:
    with open(sys.argv[1], encoding='utf-8') as fh:
        data = json.load(fh)
except Exception:
    sys.exit(1)

def join(value):
    return ",".join(str(x) for x in value) if isinstance(value, list) else ""

def low(value, default):
    return "true" if value is None and default else ("false" if value is False else "true")

for m in data.get("menus", []):
    print("\t".join(["M", str(m.get("num", "")), str(m.get("id", "")),
                     str(m.get("title", "")), str(m.get("category", "")),
                     low(m.get("default_checked"), True),
                     join(m.get("platforms", ["both"])), join(m.get("rules", [])),
                     join(m.get("hooks", [])), join(m.get("size_hooks", []))]))
for r in data.get("rules", []):
    print("\t".join(["R", str(r.get("id", "")), str(r.get("name", "")),
                     str(r.get("path", "")), str(r.get("action", "")),
                     low(r.get("confirm"), True), str(r.get("older_than_days", 0)),
                     str(r.get("privilege", "auto")), str(r.get("max_depth", 1)),
                     str(r.get("age_env", "")), join(r.get("children", [])),
                     join(r.get("parent_allow", [])), join(r.get("skip_if_running", [])),
                     str(r.get("command", "")), str(r.get("check_command", "")),
                     str(r.get("size_command", "")), str(r.get("pattern", "")),
                     str(r.get("match_type", "dir")), join(r.get("roots", []))]))
    for f in r.get("files", []):
        print("\t".join(["F", str(r.get("id", "")), str(f.get("prefix", "^")),
                         str(f.get("suffix", "")), low(f.get("confirm"), True),
                         str(f.get("older_than_days", 0)), str(f.get("age_env", ""))]))
CLEAN_CFG_PY
    fi
    rm -f -- "$tmp"
    return $rc
}

# 按制表符切分一行到全局数组 CFG_FIELDS（保留空字段）
# 不能用 IFS=$'\t' read：read 会把连续制表符折叠成一个分隔符，
# 使得空字段（如 run_command 没有 path）之后的所有字段整体前移
cfg_split_tsv() {
    CFG_FIELDS=()
    local rest="$1"
    while :; do
        CFG_FIELDS+=("${rest%%$'\t'*}")
        case "$rest" in
            *$'\t'*) rest="${rest#*$'\t'}" ;;
            *) break ;;
        esac
    done
}

# 展开 ~ 与 $HOME；不做通配展开，避免配置被 shell 二次解析
cfg_expand_path() {
    local p="$1"
    case "$p" in
        "~") p="$HOME" ;;
        "~/"*)
            # TMPDIR 等路径可能以斜线结尾；仅规范化 HOME，不放宽规则校验。
            local base="$HOME"
            while [[ "$base" == */ ]]; do base=${base%/}; done
            [[ -n "$base" && "$base" == /* ]] || return 1
            p="$base/${p#\~/}" ;;
    esac
    printf '%s\n' "$p"
}

# 路径安全校验：拒绝空值、相对路径与顶层系统目录，防止变量为空时误删整盘
cfg_path_safe() {
    local p="$1"
    [[ -n "$p" ]] || return 1
    [[ "$p" == /* ]] || return 1
    case "$p" in
        /|/Users|/Volumes|/System|/Library|/Applications|/bin|/sbin|/usr|/etc|/var|/private|/opt|"$HOME") return 1 ;;
    esac
    case "$p" in
        *..*|*/|*//*|*/./*|*/.|/home|/root|/tmp|/dev|/proc|/sys|/run) return 1 ;;
    esac
    return 0
}

# 在扫描和执行时复核目录，防止通过缓存目录的软链接越界。
cfg_target_safe() {
    local p="$1"
    cfg_path_safe "$p" || return 1
    while [[ "$p" != / && "$p" != "$HOME" && -n "$p" ]]; do
        [[ ! -L "$p" ]] || return 1
        p=${p%/*}
    done
}

# 加载并校验配置：解析、去重、引用完整性、动作白名单、路径安全
config_load() {
    [[ $CFG_LOADED -eq 1 ]] && return 0
    local tsv line tag num action path rule_id
    # Bash 3.2 没有关联数组，用换行分隔完整键，避免每条规则启动 grep 子进程。
    local menu_nums=$'\n' rule_ids=$'\n'
    tsv=$(config_parse_to_tsv) || {
        echo -e "${RED}错误: 配置解析失败${NC}：需要 jq 或 python3 其一，请安装后重试 (macOS: brew install jq / Linux: yum install -y jq)" >&2
        return 1
    }
    if [[ -z "$tsv" ]]; then
        echo -e "${RED}错误: 内嵌配置为空或格式不正确${NC}" >&2
        return 1
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        tag="${line%%$'\t'*}"
        case "$tag" in
            M) CFG_MENU_ROWS+=("$line") ;;
            R) CFG_RULE_ROWS+=("$line") ;;
            F) CFG_FILE_ROWS+=("$line") ;;
            *) echo -e "${RED}错误: 未知配置行类型: ${tag}${NC}" >&2; return 1 ;;
        esac
    done <<< "$tsv"

    # 规则校验：id 唯一、动作白名单、路径安全
    for line in "${CFG_RULE_ROWS[@]}"; do
        cfg_split_tsv "$line"
        rule_id="${CFG_FIELDS[1]}"
        path="${CFG_FIELDS[3]}"
        action="${CFG_FIELDS[4]}"
        [[ -n "$rule_id" ]] || { echo -e "${RED}错误: 规则缺少 id${NC}" >&2; return 1; }
        if [[ "$rule_ids" == *$'\n'"$rule_id"$'\n'* ]]; then
            echo -e "${RED}错误: 规则 id 重复: ${rule_id}${NC}" >&2
            return 1
        fi
        rule_ids+="$rule_id"$'\n'
        cfg_action_allowed "$action" || {
            echo -e "${RED}错误: 规则 ${rule_id} 的 action 非法: ${action}${NC}" >&2
            return 1
        }
        # roots 中的每个根目录都要做路径安全校验，任一不安全即拒绝整条规则
        local roots_field="${CFG_FIELDS[18]}" _r
        # 命令型规则没有目标路径；配置了 roots 的规则由 roots 逐个校验
        if [[ "$action" != "run_command" && -z "$roots_field" ]]; then
            cfg_path_safe "$(cfg_expand_path "$path")" || {
                echo -e "${RED}错误: 规则 ${rule_id} 的路径不安全: ${path}${NC}" >&2
                return 1
            }
        fi
        # find_pattern 的模式不允许为空、以 / 开头或含 ..，避免逃出根目录
        if [[ "$action" == "find_pattern" ]]; then
            local pat="${CFG_FIELDS[16]}"
            case "$pat" in
                ""|/*|*..*)
                    echo -e "${RED}错误: 规则 ${rule_id} 的 pattern 不安全: ${pat}${NC}" >&2
                    return 1
                    ;;
            esac
        fi
        # roots 校验：逐个根目录检查路径安全性
        if [[ -n "$roots_field" ]]; then
            while IFS= read -r _r; do
                [[ -n "$_r" ]] || continue
                cfg_path_safe "$(cfg_expand_path "$_r")" || {
                    echo -e "${RED}错误: 规则 ${rule_id} 的 roots 路径不安全: ${_r}${NC}" >&2
                    return 1
                }
            done <<< "$(printf '%s' "$roots_field" | tr ',' '\n')"
        fi
    done

    # 文件规则校验：前缀/后缀必须显式给出，空字段会让 TSV 解析错位（用 .* 表示不限）
    for line in "${CFG_FILE_ROWS[@]}"; do
        cfg_split_tsv "$line"
        if [[ -z "${CFG_FIELDS[2]}" || -z "${CFG_FIELDS[3]}" ]]; then
            echo -e "${RED}错误: 规则 ${CFG_FIELDS[1]} 的文件前缀/后缀不能为空（用 .* 表示不限）${NC}" >&2
            return 1
        fi
    done

    # 菜单校验：编号唯一且为数字、引用规则必须存在
    for line in "${CFG_MENU_ROWS[@]}"; do
        cfg_split_tsv "$line"
        num="${CFG_FIELDS[1]}"
        refs="${CFG_FIELDS[7]}"
        [[ "$num" =~ ^[0-9]+$ ]] || { echo -e "${RED}错误: 菜单编号非法: ${num}${NC}" >&2; return 1; }
        [[ "$num" == "0" ]] && { echo -e "${RED}错误: 菜单编号 0 保留给退出${NC}" >&2; return 1; }
        if [[ "$menu_nums" == *$'\n'"$num"$'\n'* ]]; then
            echo -e "${RED}错误: 菜单编号重复: ${num}${NC}" >&2
            return 1
        fi
        menu_nums+="$num"$'\n'
        local -a ref_arr=()
        local saved_ifs="$IFS"
        IFS=','
        read -r -a ref_arr <<< "$refs"
        IFS="$saved_ifs"
        local r
        for r in "${ref_arr[@]}"; do
            [[ -n "$r" ]] || continue
            [[ "$rule_ids" == *$'\n'"$r"$'\n'* ]] || {
                echo -e "${RED}错误: 菜单 ${num} 引用了不存在的规则: ${r}${NC}" >&2
                return 1
            }
        done
    done
    CFG_LOADED=1
    return 0
}

# 按编号取菜单行
cfg_menu_row() {
    local want="$1" line n
    for line in "${CFG_MENU_ROWS[@]}"; do
        IFS=$'\t' read -r _ n _ <<< "$line"
        [[ "$n" == "$want" ]] && { printf '%s\n' "$line"; return 0; }
    done
    return 1
}

# 按 id 加载规则字段到全局变量 R_*
cfg_rule_load() {
    local want="$1" line
    for line in "${CFG_RULE_ROWS[@]}"; do
        cfg_split_tsv "$line"
        R_ID="${CFG_FIELDS[1]}"
        R_NAME="${CFG_FIELDS[2]}"
        R_PATH="${CFG_FIELDS[3]}"
        R_ACTION="${CFG_FIELDS[4]}"
        R_CONFIRM="${CFG_FIELDS[5]}"
        R_AGE="${CFG_FIELDS[6]}"
        R_PRIV="${CFG_FIELDS[7]}"
        R_DEPTH="${CFG_FIELDS[8]}"
        R_AGE_ENV="${CFG_FIELDS[9]}"
        R_CHILDREN="${CFG_FIELDS[10]}"
        R_PARENT_ALLOW="${CFG_FIELDS[11]}"
        R_SKIP_RUNNING="${CFG_FIELDS[12]}"
        R_COMMAND="${CFG_FIELDS[13]}"
        R_CHECK_COMMAND="${CFG_FIELDS[14]}"
        R_SIZE_COMMAND="${CFG_FIELDS[15]}"
        R_PATTERN="${CFG_FIELDS[16]}"
        R_MATCH_TYPE="${CFG_FIELDS[17]:-dir}"
        R_ROOTS="${CFG_FIELDS[18]}"
        [[ "$R_ID" == "$want" ]] && return 0
    done
    return 1
}

# 命令型清理的安全校验：只允许常见包管理器/构建工具，且禁止 shell 元字符
cfg_command_allowed() {
    local first="$1"
    first="${first%% *}"
    first="${first##*/}"
    case "$first" in
        brew|npm|pnpm|yarn|pip|pip3|go|cargo|gem|composer|uv|poetry|conda|\
        apt|apt-get|dnf|yum|pacman|zypper|snap|flatpak|apk|\
        git|xcodebuild|docker|podman|journalctl|sqlite3|du) return 0 ;;
        *) return 1 ;;
    esac
}

cfg_command_has_meta() {
    case "$1" in
        *';'*|*'|'*|*'&'*|*'>'*|*'<'*|*'$('*|*'`'*|*$'\n'*) return 0 ;;
    esac
    return 1
}

# 应用是否正在运行（用于 skip_if_running，避免清理运行中软件的缓存）
cfg_app_running() {
    local name="$1"
    [[ -n "$name" ]] || return 1
    pgrep -f "/${name}.app/" >/dev/null 2>&1 && return 0
    pgrep -x "$name" >/dev/null 2>&1 && return 0
    return 1
}

# 取菜单引用的规则 id 列表
cfg_menu_rule_ids() {
    local num="$1" line refs
    line=$(cfg_menu_row "$num") || return 1
    cfg_split_tsv "$line"
    refs="${CFG_FIELDS[7]}"
    printf '%s\n' "$refs" | tr ',' '\n'
}

# 取规则的文件筛选行
cfg_rule_files() {
    local want="$1" line rid
    for line in "${CFG_FILE_ROWS[@]}"; do
        IFS=$'\t' read -r _ rid _ <<< "$line"
        [[ "$rid" == "$want" ]] && printf '%s\n' "$line"
    done
    return 0
}

# 规则的实际天数：age_env 指定的环境变量优先，保留旧版覆盖能力
cfg_rule_age() {
    local age="$1" env_name="$2" override=""
    if [[ -n "$env_name" ]]; then
        # 间接展开，不用 eval，避免配置内容被二次解析
        override="${!env_name:-}"
        [[ "$override" =~ ^[0-9]+$ ]] && age="$override"
    fi
    printf '%s\n' "$age"
}

# 文件筛选：prefix/suffix 为正则，分别匹配文件名开头与结尾
cfg_file_match() {
    local base="$1" prefix="$2" suffix="$3"
    if [[ -n "$prefix" && "$prefix" != "^" ]]; then
        [[ "$base" =~ $prefix ]] || return 1
    fi
    if [[ -n "$suffix" ]]; then
        [[ "$base" =~ $suffix ]] || return 1
    fi
    return 0
}

# 收集规则命中的文件（NUL 分隔输出）
cfg_rule_match_files() {
    local id="$1" f base prefix suffix age file_row depth
    # 外层已经选定当前根目录，不能在此重新加载规则覆盖它。
    local path
    path=$(cfg_expand_path "$R_PATH")
    [[ -d "$path" ]] || return 0
    depth="${R_DEPTH:-1}"
    [[ "$depth" =~ ^[0-9]+$ ]] || depth=1
    while IFS= read -r -d '' f; do
        base=$(basename "$f")
        local matched=0
        while IFS= read -r file_row; do
            [[ -n "$file_row" ]] || continue
            cfg_split_tsv "$file_row"
            prefix=${CFG_FIELDS[2]}
            suffix=${CFG_FIELDS[3]}
            age=$(cfg_rule_age "${CFG_FIELDS[5]}" "${CFG_FIELDS[6]}")
            [[ "$age" =~ ^[0-9]+$ ]] || continue
            if cfg_file_match "$base" "$prefix" "$suffix"; then
                if [[ "$age" -gt 0 ]]; then
                    find "$f" -maxdepth 0 -mtime +"$age" -print -quit 2>/dev/null | grep -q . || continue
                fi
                matched=1
                break
            fi
        done <<< "$(cfg_rule_files "$id")"
        [[ $matched -eq 1 ]] && printf '%s\0' "$f"
    done < <(find "$path" -maxdepth "$depth" -type f -print0 2>/dev/null)
}

# 规则体积估算（KB）
# find_pattern 的匹配结果：在规则根目录下按 -path 通配匹配
# -mindepth 1 保证不会命中根目录自身，pattern 已在配置校验阶段拒绝 / 开头与 ..
cfg_rule_find_targets() {
    local root pattern mtype
    root=$(cfg_expand_path "$R_PATH")
    pattern="$R_PATTERN"
    case "${R_MATCH_TYPE:-dir}" in
        file) mtype="f" ;;
        *) mtype="d" ;;
    esac
    [[ -d "$root" && -n "$pattern" ]] || return 0
    find "$root" -mindepth 1 -path "$root/$pattern" -type "$mtype" -print0 2>/dev/null
}

# 规则入口：rules 只需填写一个路径时走单根分支；
# 配置了 roots 数组时依次把 R_PATH 指向每个根目录再复用同一套 action 实现
cfg_rule_size_kb() {
    local id="$1" kb total=0 saved
    cfg_rule_load "$id" || { printf '0\n'; return 0; }
    if [[ -z "$R_ROOTS" ]]; then
        cfg_rule_size_kb_one "$id"
        return 0
    fi
    saved="$R_PATH"
    local root
    local -a roots=()
    IFS=',' read -r -a roots <<< "$R_ROOTS"
    for root in "${roots[@]}"; do
        [[ -n "$root" ]] || continue
        R_PATH="$root"
        kb=$(cfg_rule_size_kb_one "$id")
        [[ "$kb" =~ ^[0-9]+$ ]] && total=$((total + kb))
    done
    R_PATH="$saved"
    printf '%s\n' "$total"
}

# 单根目录估算：依赖调用方已 cfg_rule_load（roots 规则由 cfg_rule_size_kb 逐个根目录调用）
cfg_rule_size_kb_one() {
    local id="$1" kb=0 d f sz
    local path
    path=$(cfg_expand_path "$R_PATH")
    if [[ "$R_ACTION" != run_command ]] && ! cfg_target_safe "$path"; then
        printf '0\n'
        return 0
    fi
    case "$R_ACTION" in
        match_files)
            while IFS= read -r -d '' f; do
                sz=$(du -sk "$f" 2>/dev/null | cut -f1)
                [[ "$sz" =~ ^[0-9]+$ ]] && kb=$((kb + sz))
            done < <(cfg_rule_match_files "$id")
            ;;
        delete_self)
            [[ -e "$path" ]] && { sz=$(du -sk "$path" 2>/dev/null | cut -f1); [[ "$sz" =~ ^[0-9]+$ ]] && kb=$sz; }
            ;;
        purge_children)
            if [[ -d "$path" ]]; then
                while IFS= read -r -d '' d; do
                    sz=$(du -sk "$d" 2>/dev/null | cut -f1)
                    [[ "$sz" =~ ^[0-9]+$ ]] && kb=$((kb + sz))
                done < <(find "$path" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
            fi
            ;;
        purge_named_children)
            local depth="${R_DEPTH:-1}" name parent
            [[ "$depth" =~ ^[0-9]+$ ]] || depth=1
            [[ -d "$path" ]] && while IFS= read -r -d '' d; do
                name=$(basename "$d")
                case ",${R_CHILDREN}," in
                    *",$name,"*) ;;
                    *) continue ;;
                esac
                if [[ -n "$R_PARENT_ALLOW" ]]; then
                    parent=$(basename "$(dirname "$d")")
                    case ",${R_PARENT_ALLOW}," in
                        *",$parent,"*) ;;
                        *) continue ;;
                    esac
                fi
                sz=$(du -sk "$d" 2>/dev/null | cut -f1)
                [[ "$sz" =~ ^[0-9]+$ ]] && kb=$((kb + sz))
            done < <(find "$path" -mindepth "$depth" -maxdepth "$depth" -type d -print0 2>/dev/null)
            ;;
        run_command)
            if [[ -n "$R_SIZE_COMMAND" ]]; then
                local out
                # 只读取 du 的第一列；路径中的数字不是容量，扫描时不执行 shell 命令。
                [[ "$R_SIZE_COMMAND" == 'du -sk ~/'* ]] || { printf '0\n'; return 0; }
                local size_path
                size_path=$(cfg_expand_path "${R_SIZE_COMMAND#du -sk }")
                cfg_target_safe "$size_path" || { printf '0\n'; return 0; }
                out=$(du -sk "$size_path" 2>/dev/null | cut -f1)
                [[ "$out" =~ ^[0-9]+$ ]] && kb=$out
            fi
            ;;
        find_pattern)
            [[ -n "$R_PATTERN" && -d "$path" ]] && while IFS= read -r -d '' d; do
                sz=$(du -sk "$d" 2>/dev/null | cut -f1)
                [[ "$sz" =~ ^[0-9]+$ ]] && kb=$((kb + sz))
            done < <(cfg_rule_find_targets)
            ;;
    esac
    printf '%s\n' "$kb"
}

# 菜单体积估算（KB）
cfg_menu_size_kb() {
    local num="$1" id kb=0 r hooks h
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        r=$(cfg_rule_size_kb "$id")
        [[ "$r" =~ ^[0-9]+$ ]] && kb=$((kb + r))
    done <<< "$(cfg_menu_rule_ids "$num")"
    # 补充体积钩子：钩子实现的可清项（如 Chrome 临时签名副本）也要计入预估
    hooks=$(cfg_menu_size_hooks "$num")
    if [[ -n "$hooks" ]]; then
        local -a hlist=()
        IFS=',' read -r -a hlist <<< "$hooks"
        for h in "${hlist[@]}"; do
            [[ -n "$h" ]] || continue
            r=$(cfg_size_hook_run "$h")
            [[ "$r" =~ ^[0-9]+$ ]] && kb=$((kb + r))
        done
    fi
    printf '%s\n' "$kb"
}

# 规则是否需要管理员权限：required 恒真；auto 探测可写性；never 恒假
cfg_rule_needs_sudo() {
    local id="$1" root
    cfg_rule_load "$id" || return 1
    if [[ -z "$R_ROOTS" ]]; then
        cfg_root_needs_sudo "$R_PATH"
        return $?
    fi
    local -a roots=()
    IFS=',' read -r -a roots <<< "$R_ROOTS"
    for root in "${roots[@]}"; do
        [[ -n "$root" ]] || continue
        cfg_root_needs_sudo "$root" && return 0
    done
    return 1
}

# 只探测当前目录，不重新读取规则覆盖多根目录循环中的 R_PATH。
cfg_root_needs_sudo() {
    local path parent
    case "$R_PRIV" in
        required) return 0 ;;
        never) return 1 ;;
    esac
    path=$(cfg_expand_path "$1")
    # 目标存在：可写则无需提权，不可写（含无权限访问）则需要
    if [[ -e "$path" ]]; then
        [[ -w "$path" ]] && return 1
        return 0
    fi
    # 目标不存在：以父目录可写性判断；父目录也不可写则保守按需提权处理
    parent=$(dirname "$path")
    if [[ -d "$parent" && ! -w "$parent" ]]; then
        return 0
    fi
    return 1
}

# 菜单是否需要管理员权限
cfg_menu_needs_sudo() {
    local num="$1" id
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        cfg_rule_needs_sudo "$id" && return 0
    done <<< "$(cfg_menu_rule_ids "$num")"
    return 1
}

# 菜单扫描：输出可读大小描述
cfg_menu_scan() {
    local num="$1" kb
    kb=$(cfg_menu_size_kb "$num")
    [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
    printf '%s\n' "$(format_size_kb "$kb")"
}

# 批量删除：NUL 分隔路径，按批传递给 rm，避免 ARG_MAX 且不做 glob 展开
cfg_bulk_remove() {
    local use_sudo="$1" count=0 f
    local -a batch=()
    while IFS= read -r -d '' f; do
        batch+=("$f")
        count=$((count + 1))
    done
    [[ $count -eq 0 ]] && return 0
    if [[ "$use_sudo" == "1" ]]; then
        printf '%s\0' "${batch[@]}" | xargs -0 -n 100 sudo -n rm -rf -- 2>/dev/null
    else
        printf '%s\0' "${batch[@]}" | xargs -0 -n 100 rm -rf -- 2>/dev/null
    fi
}

# 执行单条规则
# 规则入口（apply）：roots 规则逐个根目录执行
cfg_rule_apply() {
    local id="$1"
    cfg_rule_load "$id" || return 1
    [[ -n "$R_ROOTS" ]] || { cfg_rule_apply_one "$id"; return $?; }
    local rc=0 saved="$R_PATH" root
    local -a roots=()
    IFS=',' read -r -a roots <<< "$R_ROOTS"
    for root in "${roots[@]}"; do
        [[ -n "$root" ]] || continue
        R_PATH="$root"
        cfg_rule_apply_one "$id" || rc=1
    done
    R_PATH="$saved"
    return $rc
}

# 单根目录执行：依赖调用方已 cfg_rule_load
cfg_rule_apply_one() {
    local id="$1" path use_sudo=0 kb before after removed=0 rc=0
    path=$(cfg_expand_path "$R_PATH")
    if [[ "$R_ACTION" != run_command ]] && ! cfg_target_safe "$path"; then
        printf '拒绝清理不安全路径或符号链接：%s\n' "$path" >&2
        return 1
    fi
    kb=$(cfg_rule_size_kb_one "$id")
    [[ "$kb" =~ ^[0-9]+$ ]] || kb=0

    # 目标应用正在运行时不清理，避免破坏活跃缓存
    if [[ -n "$R_SKIP_RUNNING" ]]; then
        local _ifs="$IFS" _app
        local -a _apps=()
        IFS=','
        read -r -a _apps <<< "$R_SKIP_RUNNING"
        IFS="$_ifs"
        for _app in "${_apps[@]}"; do
            if cfg_app_running "$_app"; then
                printf '\n  %s-%s 跳过 %s：应用 %s 正在运行\n' "${YELLOW}" "${NC}" "$R_NAME" "$_app"
                return 0
            fi
        done
    fi

    printf '\n%s正在清理: %s%s\n' "${YELLOW}" "$R_NAME" "${NC}"
    [[ -n "$path" ]] && printf '  - 路径: %s\n' "$path"
    if [[ $kb -eq 0 && "$R_ACTION" != "run_command" ]]; then
        printf '  %s-%s 无可清理内容，已跳过\n' "${YELLOW}" "${NC}"
        return 0
    fi
    printf '  - 可清理大小: %s%s%s\n' "${YELLOW}" "$(format_size_kb "$kb")" "${NC}"

    # 规则级确认：批量模式或整体确认后不再逐条询问
    if [[ "$R_CONFIRM" == "true" && $BATCH_MODE -eq 0 && "${CLEANUP_CONFIRMED:-0}" != "1" ]]; then
        if ! confirm_action "清理 ${R_NAME}" "$(format_size_kb "$kb")"; then
            printf '  %s-%s 已跳过 %s\n' "${YELLOW}" "${NC}" "$R_NAME"
            return 0
        fi
    fi

    cfg_root_needs_sudo "$R_PATH" && use_sudo=1

    # 预演：只打印将被删除的目标，不执行删除
    if [[ "${DRY_RUN:-0}" == "true" || "${DRY_RUN:-0}" == "1" || "${DISK_CLEAN_SCAN_ONLY:-0}" == "1" ]]; then
        local shown=0
        case "$R_ACTION" in
            match_files)
                while IFS= read -r -d '' _f; do
                    printf '  %s[DRY-RUN]%s 删除 %s\n' "${YELLOW}" "${NC}" "${_f/#$HOME/~}"
                    shown=$((shown + 1))
                done < <(cfg_rule_match_files "$id")
                ;;
            delete_self)
                printf '  %s[DRY-RUN]%s 删除 %s\n' "${YELLOW}" "${NC}" "${path/#$HOME/~}"
                shown=1
                ;;
            purge_children)
                printf '  %s[DRY-RUN]%s 清空 %s 下全部内容\n' "${YELLOW}" "${NC}" "${path/#$HOME/~}"
                shown=1
                ;;
            purge_named_children)
                printf '  %s[DRY-RUN]%s 清空 %s 下匹配子目录的内容\n' "${YELLOW}" "${NC}" "${path/#$HOME/~}"
                shown=1
                ;;
            run_command)
                printf '  %s[DRY-RUN]%s 执行命令: %s\n' "${YELLOW}" "${NC}" "$R_COMMAND"
                shown=1
                ;;
            find_pattern)
                while IFS= read -r -d '' _f; do
                    printf '  %s[DRY-RUN]%s 删除 %s\n' "${YELLOW}" "${NC}" "${_f/#$HOME/~}"
                    shown=$((shown + 1))
                done < <(cfg_rule_find_targets)
                ;;
        esac
        [[ $shown -eq 0 ]] && printf '  %s-%s 无命中目标\n' "${YELLOW}" "${NC}"
        return 0
    fi

    case "$R_ACTION" in
        match_files)
            cfg_rule_match_files "$id" | cfg_bulk_remove "$use_sudo" || rc=1
            ;;
        delete_self)
            if [[ -e "$path" ]]; then
                if [[ "$use_sudo" == "1" ]]; then
                    sudo -n rm -rf -- "$path" 2>/dev/null || rc=1
                else
                    rm -rf -- "$path" 2>/dev/null || rc=1
                fi
            fi
            ;;
        purge_children)
            if [[ -d "$path" ]]; then
                if [[ "$use_sudo" == "1" ]]; then
                    sudo -n find "$path" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || rc=1
                else
                    find "$path" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || rc=1
                fi
            fi
            ;;
        purge_named_children)
            local depth="${R_DEPTH:-1}" d name parent
            [[ "$depth" =~ ^[0-9]+$ ]] || depth=1
            local -a targets=()
            if [[ -d "$path" ]]; then
                while IFS= read -r -d '' d; do
                    name=$(basename "$d")
                    case ",${R_CHILDREN}," in
                        *",$name,"*) ;;
                        *) continue ;;
                    esac
                    if [[ -n "$R_PARENT_ALLOW" ]]; then
                        parent=$(basename "$(dirname "$d")")
                        case ",${R_PARENT_ALLOW}," in
                            *",$parent,"*) ;;
                            *) continue ;;
                        esac
                    fi
                    targets+=("$d")
                done < <(find "$path" -mindepth "$depth" -maxdepth "$depth" -type d -print0 2>/dev/null)
            fi
            # 清空匹配子目录的内容但保留子目录本身（部分应用要求目录存在）
            local t
            for t in "${targets[@]}"; do
                if [[ "$use_sudo" == "1" ]]; then
                    sudo -n find "$t" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || rc=1
                else
                    find "$t" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || rc=1
                fi
            done
            ;;
        find_pattern)
            local ft
            while IFS= read -r -d '' ft; do
                # 双保险：跳过空值、根目录与家目录本身
                [[ -n "$ft" && "$ft" != "/" && "$ft" != "$HOME" ]] || continue
                if [[ "$use_sudo" == "1" ]]; then
                    sudo -n rm -rf -- "$ft" 2>/dev/null || rc=1
                else
                    rm -rf -- "$ft" 2>/dev/null || rc=1
                fi
            done < <(cfg_rule_find_targets)
            ;;
        run_command)
            if [[ -z "$R_COMMAND" ]]; then
                printf '  %s-%s 未配置 command，已跳过\n' "${YELLOW}" "${NC}"
                return 0
            fi
            if cfg_command_has_meta "$R_COMMAND"; then
                printf '  %s✗%s 命令含不允许的 shell 元字符，已拒绝执行\n' "${RED}" "${NC}"
                return 1
            fi
            if ! cfg_command_allowed "$R_COMMAND"; then
                printf '  %s✗%s 命令不在白名单内，已拒绝: %s\n' "${RED}" "${NC}" "${R_COMMAND%% *}"
                return 1
            fi
            if ! command -v "${R_COMMAND%% *}" >/dev/null 2>&1; then
                printf '  %s-%s 未安装 %s，已跳过\n' "${YELLOW}" "${NC}" "${R_COMMAND%% *}"
                return 0
            fi
            # 内嵌命令均为用户缓存清理，不提升权限、不经 shell 二次解析。
            [[ "$use_sudo" == 0 ]] || return 1
            local -a argv=()
            IFS=' ' read -r -a argv <<< "$R_COMMAND"
            "${argv[@]}" 2>&1 | tail -5 || rc=1
            ;;
    esac

    after=$(cfg_rule_size_kb_one "$id")
    [[ "$after" =~ ^[0-9]+$ ]] || after=0
    before=$kb
    if [[ $after -lt $before ]]; then
        removed=$((before - after))
    fi
    if [[ $rc -eq 0 ]]; then
        printf '  %s✓%s 已将 %s 从 %s 降为 %s\n' "${GREEN}" "${NC}" "$R_NAME" \
            "$(format_size_kb "$before")" "$(format_size_kb "$after")"
        [[ $removed -gt 0 ]] && log_action "SUCCESS" "配置规则 ${id}: 释放 $(format_size_kb "$removed")"
    else
        printf '  %s✗%s 清理 %s 未完全成功\n' "${RED}" "${NC}" "$R_NAME"
        log_action "ERROR" "配置规则 ${id} 清理失败"
    fi
    [[ $rc -eq 0 ]]
}

# 执行整个配置菜单
cfg_menu_apply() {
    local num="$1" id failed=0 total=0 hooks hook
    local -a hook_list=()
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        total=$((total + 1))
        cfg_rule_apply "$id" || failed=$((failed + 1))
    done <<< "$(cfg_menu_rule_ids "$num")"
    # 需要多步编排/智能判断的部分以钩子形式保留在代码中，执行完配置规则后调用
    hooks=$(cfg_menu_hooks "$num")
    if [[ -n "$hooks" ]]; then
        IFS=',' read -r -a hook_list <<< "$hooks"
        for hook in "${hook_list[@]}"; do
            if [[ "${DRY_RUN:-0}" == "1" || "${DRY_RUN:-0}" == true || "${DISK_CLEAN_SCAN_ONLY:-0}" == 1 ]]; then
                printf '  %s[DRY-RUN]%s 跳过补充钩子: %s\n' "${YELLOW}" "${NC}" "$hook"
            else
                cfg_hook_run "$hook" || failed=$((failed+1))
            fi
        done
    fi
    if [[ $failed -eq 0 ]]; then
        printf '\n  %s✓%s 配置规则全部执行完成 (%s 条)\n' "${GREEN}" "${NC}" "$total"
        return 0
    fi
    printf '\n  %s✗%s 配置规则执行完成，失败 %s/%s 条\n' "${RED}" "${NC}" "$failed" "$total"
    return 1
}

# 将配置菜单追加到 MENU_ITEMS（保持"退出"始终在最后）
# 读取某配置菜单绑定的补充钩子（逗号分隔）
cfg_menu_hooks() {
    local num="$1" line n h
    [[ ${#CFG_MENU_HOOK_ROWS[@]} -eq 0 ]] && return 0
    for line in "${CFG_MENU_HOOK_ROWS[@]}"; do
        IFS=$'\t' read -r n h <<< "$line"
        [[ "$n" == "$num" ]] && { printf '%s' "$h"; return 0; }
    done
    return 0
}

# 读取某配置菜单绑定的体积估算钩子（逗号分隔）
cfg_menu_size_hooks() {
    local num="$1" line n h
    [[ ${#CFG_MENU_SIZEHOOK_ROWS[@]} -eq 0 ]] && return 0
    for line in "${CFG_MENU_SIZEHOOK_ROWS[@]}"; do
        IFS=$'\t' read -r n h <<< "$line"
        [[ "$n" == "$num" ]] && { printf '%s' "$h"; return 0; }
    done
    return 0
}

# Chrome 临时签名副本的体积（KB）：只统计超过 1 天的旧副本，与清理口径保持一致
chrome_clone_size_kb() {
    local root kb=0 d k
    root=$(chrome_code_sign_clone_dir 2>/dev/null || true)
    [[ -n "$root" && -d "$root" ]] || { printf '0\n'; return 0; }
    shopt -s nullglob
    for d in "$root"/code_sign_clone.*; do
        [[ -d "$d" ]] || continue
        [[ -n "$(find "$d" -prune -type d -mtime +1 -print 2>/dev/null)" ]] || continue
        k=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$k" =~ ^[0-9]+$ ]] && kb=$((kb + k))
    done
    shopt -u nullglob
    printf '%s\n' "$kb"
}

# 用户缓存体积（KB）：只统计非隐藏项，与 cleanup_user_cache 的清理口径一致
user_cache_size_kb() {
    local d
    d="$HOME/Library/Caches"
    [[ -d "$d" ]] || { printf '0\n'; return 0; }
    scan_find_kb "$d" -mindepth 1 -maxdepth 1 ! -name ".*"
}

# 体积估算钩子：仅允许白名单，输出 KB 数字
cfg_size_hook_run() {
    case "$1" in
        chrome_clone_size_kb|user_cache_size_kb) ;;
        *) printf '0\n'; return 0 ;;
    esac
    command -v "$1" >/dev/null 2>&1 || { printf '0\n'; return 0; }
    "$1"
}

# 执行配置菜单的补充钩子：仅允许白名单函数，避免配置被篡改成调用任意函数
cfg_hook_run() {
    local hook="$1"
    [[ -n "$hook" ]] || return 0
    case "$hook" in
        cleanup_maven_repo|cleanup_pnpm_store_full|cleanup_wechat_cache|cleanup_npx_cache|cleanup_chrome_code_sign_clones|cleanup_user_cache_menu|cleanup_mail_quicklook|cleanup_all_logs_states_macos|cleanup_system_var_logs|cleanup_temp_menu|cleanup_opt_tmp|cleanup_zsh_compdump_dups) ;;
        *)
            printf '  %s-%s 未授权的配置钩子已忽略: %s\n' "${YELLOW}" "${NC}" "$hook"
            return 0
            ;;
    esac
    command -v "$hook" >/dev/null 2>&1 || return 0
    "$hook"
}

config_append_menus() {
    config_load || return 1
    local os_lc line num title cat default platforms refs hooks func sys_field
    local -a keep_items=() new_items=() tail_items=() item
    os_lc=$(printf '%s' "$OS_TYPE" | tr '[:upper:]' '[:lower:]')
    for line in "${CFG_MENU_ROWS[@]}"; do
        cfg_split_tsv "$line"
        num="${CFG_FIELDS[1]}"
        _menu_id="${CFG_FIELDS[2]}"
        title="${CFG_FIELDS[3]}"
        cat="${CFG_FIELDS[4]}"
        default="${CFG_FIELDS[5]}"
        platforms="${CFG_FIELDS[6]}"
        refs="${CFG_FIELDS[7]}"
        hooks="${CFG_FIELDS[8]}"
        local shooks="${CFG_FIELDS[9]}"
        if [[ ",$platforms," == *",both,"* ]]; then
            sys_field="both"
        elif [[ ",$platforms," == *",$os_lc,"* ]]; then
            sys_field="$os_lc"
        else
            continue
        fi
        # 与内置菜单编号冲突时拒绝加载，避免两个菜单抢同一编号
        local n
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r n _ <<< "$item"
            if [[ "$n" == "$num" ]]; then
                echo -e "${RED}错误: 配置菜单编号 ${num} 与内置菜单冲突${NC}" >&2
                return 1
            fi
        done
        func="cfgmenu:${num}"
        new_items+=("${num}|${title}|${default}|${sys_field}|${func}|${cat}")
        [[ -n "$hooks" ]] && CFG_MENU_HOOK_ROWS+=("${num}"$'\t'"${hooks}")
        [[ -n "$shooks" ]] && CFG_MENU_SIZEHOOK_ROWS+=("${num}"$'\t'"${shooks}")
    done
    [[ ${#new_items[@]} -eq 0 ]] && return 0
    # 暂存"退出"项，配置菜单插在其前
    for item in "${MENU_ITEMS[@]}"; do
        case "$item" in
            "0|"*) tail_items+=("$item") ;;
            *) keep_items+=("$item") ;;
        esac
    done
    MENU_ITEMS=("${keep_items[@]}" "${new_items[@]}" "${tail_items[@]}")
    return 0
}

# 打印并校验内嵌配置（只读，不做任何删除，也不扫描磁盘）
show_config() {
    if ! config_load; then
        printf '配置校验失败\n' >&2
        return 2
    fi
    printf '配置来源: 内嵌于 %s\n\n' "${BASH_SOURCE[0]}"
    local line num menu_id title cat default platforms refs hooks
    printf '== 菜单 ==\n'
    for line in "${CFG_MENU_ROWS[@]}"; do
        cfg_split_tsv "$line"
        num="${CFG_FIELDS[1]}"; menu_id="${CFG_FIELDS[2]}"; title="${CFG_FIELDS[3]}"
        cat="${CFG_FIELDS[4]}"; default="${CFG_FIELDS[5]}"; platforms="${CFG_FIELDS[6]}"
        refs="${CFG_FIELDS[7]}"; hooks="${CFG_FIELDS[8]}"
        printf '[%s] %s | 分类: %s | 平台: %s | 默认勾选: %s | 规则: %s\n' \
            "$num" "$title" "$cat" "$platforms" "$default" "$refs"
        [[ -n "$hooks" ]] && printf '     补充钩子: %s (多步编排逻辑保留在代码中)\n' "$hooks"
        local shooks="${CFG_FIELDS[9]}"
        [[ -n "$shooks" ]] && printf '     体积钩子: %s (仅参与预估)\n' "$shooks"
    done
    local rid name path action confirm age priv depth age_env children command
    printf '\n== 规则 ==\n'
    for line in "${CFG_RULE_ROWS[@]}"; do
        cfg_split_tsv "$line"
        rid="${CFG_FIELDS[1]}"; name="${CFG_FIELDS[2]}"; path="${CFG_FIELDS[3]}"
        action="${CFG_FIELDS[4]}"; confirm="${CFG_FIELDS[5]}"; age="${CFG_FIELDS[6]}"
        priv="${CFG_FIELDS[7]}"; depth="${CFG_FIELDS[8]}"; age_env="${CFG_FIELDS[9]}"
        children="${CFG_FIELDS[10]}"; command="${CFG_FIELDS[13]}"
        local extra="" fline fp fs fc fa fe
        if [[ "$action" == "match_files" ]]; then
            fline=$(cfg_rule_files "$rid" | head -1)
            if [[ -n "$fline" ]]; then
                IFS=$'\t' read -r _ _ fp fs fc fa fe <<< "$fline"
                extra=" | 文件匹配: 前缀 ${fp} 后缀 ${fs} 天数 ${fa}"
            fi
        elif [[ "$action" == "purge_named_children" ]]; then
            extra=" | 子目录: ${children}"
        elif [[ "$action" == "run_command" ]]; then
            extra=" | 命令: ${command}"
            path="(无路径)"
        fi
        printf '%s | %s | 路径: %s | 动作: %s | 天数: %s | 提权: %s | 确认: %s%s\n' \
            "$rid" "$name" "$path" "$action" "$age" "$priv" "$confirm" "$extra"
    done
    printf '\n校验通过: 菜单 %s 个，规则 %s 条\n' "${#CFG_MENU_ROWS[@]}" "${#CFG_RULE_ROWS[@]}"
    return 0
}

# 定义菜单项数组（编号 名称 默认选中 适用系统 执行函数 分类）
# 适用系统: both/macos/linux
declare -a MENU_ITEMS=(
    "1|清理用户缓存|true|both|cleanup_user_cache_menu|缓存垃圾"
    "2|清理临时文件|true|both|cleanup_temp_menu|系统垃圾"
    "3|清理下载文件夹|false|both|cleanup_downloads|深度清理"
)

# macOS 专用菜单项
if [[ "$OS_TYPE" == "macOS" ]]; then
    MENU_ITEMS=(
        # 一、应用缓存 (可重建, 默认勾选)
        "7|清理 AI 客户端缓存|true|macos|cleanup_ai_clients|缓存垃圾"
        # 二、开发缓存 (可重建, 默认勾选)
        # 三、系统清理 (默认勾选)
        "10|按配置清理扩展目录|true|macos|cleanup_custom_rules|系统垃圾"
        "15|清理更新器残留与旧版本备份|true|macos|cleanup_updater_and_backup_residue|系统垃圾"
        # 四、存储整理 (默认勾选)
        "8|清理过期备份与残留数据|true|macos|cleanup_residue_all_macos|存储整理"
        "13|清理 Git 仓库垃圾|true|both|cleanup_git_repos|存储整理"
        "14|清理空目录|true|both|cleanup_empty_dirs|存储整理"
        "25|扫描大文件与重复文件|false|both|scan_large_and_duplicates|存储整理"
        # 五、深度清理 (默认不勾选, 需重装/重建)
        "20|清理大型开发缓存|false|both|cleanup_trash_dev_caches|深度清理"
        "17|清理 Xcode 缓存与组件|false|macos|cleanup_xcode_all|深度清理"
        "21|清理项目依赖与编译产物|false|macos|cleanup_rebuildable_artifacts|深度清理"
        "24|清理开发工具安装残留|false|macos|cleanup_hermes_all|深度清理"
        "22|清理旧版 Python 运行时|false|macos|cleanup_python_versions|深度清理"
        "27|清理孤儿 IDE 配置残留|false|macos|cleanup_orphan_ide_configs|深度清理"
        # 六、数据与历史 (默认不勾选)
        "18|清理下载目录与浏览历史|false|both|cleanup_downloads_history|隐私与数据"
        "19|清理音乐创作资源库|false|macos|cleanup_garageband_logic|隐私与数据"
        "23|清理 Jenkins 任务历史|false|both|cleanup_jenkins|隐私与数据"
        # 组合操作
        "26|执行全部清理|false|both|cleanup_all_macos|控制"
        "0|退出|false|both|exit_script|控制"
    )
else
    # Linux 专用菜单项（通用名称，按系统/依赖自动隐藏不适用项）
    MENU_ITEMS+=(
        "4|清理系统缓存|true|linux|cleanup_linux_system_cache|系统垃圾"
        "5|清理包管理器缓存|true|linux|cleanup_package_manager_cache|系统垃圾"
        "6|清理系统日志与崩溃转储|true|linux|cleanup_linux_logs_crash|系统垃圾"
        "9|清理临时目录|true|linux|cleanup_system_tmp_linux|系统垃圾"
        "7|清理用户缩略图缓存|true|linux|cleanup_linux_user_caches|缓存垃圾"
        "8|清理开发工具缓存|true|both|cleanup_npm_docker|缓存垃圾"
        "10|清理应用残留缓存|false|linux|cleanup_linux_app_residue|缓存垃圾"
        "18|清理 Maven 过期下载标记|false|linux|cleanup_maven_old_versions|缓存垃圾"
        "11|清理 Snap/Flatpak 残留|false|linux|cleanup_snap_flatpak_residue|存储整理"
        "12|扫描大文件与重复文件|false|both|scan_large_and_duplicates|存储整理"
        "13|清理空目录|false|both|cleanup_empty_dirs|存储整理"
        "14|清理 Git 仓库垃圾|false|both|cleanup_git_repos|存储整理"
        "17|清理失效启动器入口|false|linux|cleanup_desktop_entries|存储整理"
        "15|清理回收站与大型开发缓存|false|both|cleanup_trash_dev_caches|深度清理"
        "16|清理 Jenkins 任务历史|false|both|cleanup_jenkins|深度清理"
        "20|执行全部清理|false|both|cleanup_all_linux|控制"
        "0|退出|false|both|exit_script|控制"
    )
fi

# 追加配置驱动菜单（配置解析失败时降级为只用内置菜单，并给出明确告警）
if ! config_append_menus; then
    echo -e "${RED}警告: 配置菜单加载失败，本次仅使用内置菜单${NC}" >&2
fi

# 菜单项在当前系统是否可用（系统匹配 + 依赖存在）
menu_item_available() {
    local system="$1"
    local func="$2"
    local os_lc
    os_lc=$(echo "$OS_TYPE" | tr '[:upper:]' '[:lower:]')
    [[ "$system" != "both" && "$system" != "$os_lc" ]] && return 1
    case "$func" in
        # 配置菜单：可用性由配置中的 platforms 字段决定，已在加载时过滤
        cfgmenu:*) return 0 ;;
        cleanup_homebrew|cleanup_homebrew_menu)
            command -v brew >/dev/null 2>&1 || return 1
            ;;
        cleanup_snap_flatpak_residue)
            command -v snap >/dev/null 2>&1 || command -v flatpak >/dev/null 2>&1 || return 1
            ;;
        cleanup_jenkins)
            command -v python3 >/dev/null 2>&1 || return 1
            [[ -f "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/jenkins-clean.py" ]] || return 1
            ;;
        cleanup_desktop_entries)
            command -v python3 >/dev/null 2>&1 || return 1
            ;;
        cleanup_launchpad_entries)
            command -v sqlite3 >/dev/null 2>&1 || return 1
            ;;
        cleanup_maven_old_versions)
            [[ -d "${MAVEN_REPO:-$HOME/.m2/repository}" ]] || return 1
            ;;
        cleanup_npm_docker)
            command -v npm >/dev/null 2>&1 || command -v pnpm >/dev/null 2>&1 || \
            command -v yarn >/dev/null 2>&1 || command -v pip3 >/dev/null 2>&1 || \
            command -v pip >/dev/null 2>&1 || command -v uv >/dev/null 2>&1 || \
            command -v go >/dev/null 2>&1 || command -v docker >/dev/null 2>&1 || \
            [[ -d "$HOME/.cargo/registry" || -d "$HOME/.npm" || -d "$HOME/.cache/pip" ]] || return 1
            ;;
    esac
    return 0
}

# 显示菜单
show_menu() {
    echo -e "\\n${YELLOW}请选择要清理的项目 (多选用逗号或空格分隔, 如: 1,2,3 或 1 2 3):${NC}"
    echo -e "${YELLOW}带 * 的为默认选中项目，直接回车将执行所有带 * 的项目${NC}\\n"
    
    local idx=0
    for item in "${MENU_ITEMS[@]}"; do
        IFS='|' read -r num name default system func cat <<< "$item"
        
        # 只显示适用于当前系统且依赖存在的选项
        menu_item_available "$system" "$func" || continue
        
        # 显示默认选中标记
        local marker=" "
        [[ "$default" == "true" ]] && marker="*"
        
        printf " [%s] %-2s %s\\n" "$marker" "$num" "$name"
        ((idx++))
    done
    
    echo ""
    echo -e "${BLUE}提示: 输入 'a' 或 'all' 执行所有项目，输入 'q' 或 '0' 退出${NC}"
}

# 全局数组用于存储解析后的选择
SELECTED_ITEMS=()

# 解析用户输入的选择
parse_selection() {
    local input="$1"
    
    # 清空全局数组
    SELECTED_ITEMS=()
    
    # 处理特殊输入
    if [[ -z "$input" ]]; then
        # 空输入，返回所有默认选中的项目
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            menu_item_available "$system" "$func" || continue
            [[ "$default" == "true" ]] && SELECTED_ITEMS+=("$num")
        done
        return
    fi
    
    # 处理 all
    if [[ "$input" == "a" || "$input" == "all" ]]; then
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            menu_item_available "$system" "$func" || continue
            [[ "$num" != "0" ]] && SELECTED_ITEMS+=("$num")
        done
        return
    fi
    
    # 处理逗号或空格分隔的输入
    local IFS=', '
    for choice in $input; do
        # 验证是否为有效数字
        if [[ "$choice" =~ ^[0-9]+$ ]]; then
            SELECTED_ITEMS+=("$choice")
        fi
    done
}

# 菜单项执行函数

# 1. 清理用户缓存
cleanup_user_cache_menu() {
    echo -e "\n${YELLOW}正在清理用户缓存...${NC}"
    if [[ "$OS_TYPE" == "macOS" ]]; then
        cleanup_user_cache "$HOME/Library/Caches" "用户缓存"
    else
        cleanup_user_cache "$HOME/.cache" "用户应用缓存"
    fi
}

# 2. 清理临时文件
cleanup_temp_menu() {
    echo -e "\n${YELLOW}正在清理临时文件...${NC}"
    cleanup "/tmp" "系统临时文件"
}

# Linux: 清理 /var/tmp 与 /opt/var/tmp 等临时目录（保留目录结构，按天清理旧文件）
cleanup_system_tmp_linux() {
    echo -e "\n${YELLOW}正在清理系统临时目录...${NC}"
    local -a tmp_dirs=()
    for d in /var/tmp /opt/var/tmp /tmp; do
        [[ -d "$d" ]] && tmp_dirs+=("$d")
    done
    # 去重（/tmp 已在 menu 2 处理，但这里允许单独调用时安全清理）
    local cleaned=0
    for d in "${tmp_dirs[@]}"; do
        local sz
        sz=$(du -sh "$d" 2>/dev/null | awk '{print $1}')
        echo -e "  - ${GREEN}$d${NC} 大小: ${YELLOW}${sz:-unknown}${NC}"
        local count
        count=$(find "$d" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
        [[ $count -eq 0 ]] && { echo -e "  ${YELLOW}-${NC} $d 为空"; continue; }
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理 $d 中 7 天前的临时文件"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 $d"
                continue
            fi
        fi
        if [[ "$d" == "/tmp" || "$d" == "/var/tmp" || "$d" == "/opt/var/tmp" ]]; then
            # 系统 tmp：清理 7 天前文件，避免影响正在使用的 socket/lock
            if [[ -w "$d" ]]; then
                find "$d" -mindepth 1 -mtime +7 -not -type s -exec rm -rf {} + 2>/dev/null && cleaned=1
            else
                ensure_sudo "find $d -mindepth 1 -mtime +7 -exec rm -rf {} +" &&                     sudo find "$d" -mindepth 1 -mtime +7 -not -type s -exec rm -rf {} + 2>/dev/null && cleaned=1
            fi
            echo -e "  ${GREEN}✓${NC} 已清理 $d 中 7 天前文件（保留近期/套接字）"
        fi
    done
    [[ $cleaned -eq 0 ]] && echo -e "  ${YELLOW}-${NC} 无可清理的旧临时文件"
    return 0
}

# 3. 清理下载文件夹
cleanup_downloads() {
    echo -e "\n${YELLOW}正在清理下载文件夹...${NC}"
    local downloads_dir="$HOME/Downloads"
    
    if [[ -d "$downloads_dir" ]]; then
        local size_before size_after
        size_before=$(get_dir_size "$downloads_dir")
        echo -e "  - 当前大小: ${YELLOW}$size_before${NC}"
        
        # 批量模式下跳过确认
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清空下载文件夹（保留安装包）"; then
                echo -e "  ${YELLOW}-${NC} 已跳过下载文件夹清理"
                return
            fi
        fi
        
        # 构建 find 命令，排除安装包
        local find_cmd="find \"$downloads_dir\" -maxdepth 1 -type f -not -name \".*\""
        if [[ "$OS_TYPE" == "macOS" ]]; then
            find_cmd="$find_cmd -not -name \"*.dmg\" -not -name \"*.pkg\" -not -name \"*.iso\" -not -name \"*.mpkg\""
        else
            find_cmd="$find_cmd -not -name \"*.deb\" -not -name \"*.rpm\" -not -name \"*.AppImage\" -not -name \"*.flatpak\" -not -name \"*.snap\""
        fi
        find_cmd="$find_cmd -delete 2>/dev/null"
        
        if eval $find_cmd; then
            find "$downloads_dir" -mindepth 1 -maxdepth 1 -type d -empty -delete 2>/dev/null || true
            size_after=$(get_dir_size "$downloads_dir")
            echo -e "  ${GREEN}✓${NC} 已清理下载文件夹: $size_before → $size_after (保留安装包)"
            log_action "SUCCESS" "清理下载文件夹: $size_before → $size_after"
        else
            echo -e "  ${RED}✗${NC} 清理下载文件夹失败"
            log_action "ERROR" "清理下载文件夹失败"
        fi
    else
        echo -e "  ${YELLOW}-${NC} 下载文件夹不存在"
    fi
}

# 4. macOS: Safari 历史 / Linux: 系统缓存
cleanup_safari_history() {
    echo -e "\n${YELLOW}正在清理 Safari 下载历史...${NC}"
    local safari_file="$HOME/Library/Safari/Downloads.plist"
    if [[ -f "$safari_file" ]]; then
        echo -e "  - 找到 Safari 下载历史: $safari_file"
        # 批量模式下跳过确认
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理 Safari 下载历史"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 Safari 下载历史清理"
                return
            fi
        fi
        if rm -f "$safari_file" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 Safari 下载历史"
            log_action "SUCCESS" "清理 Safari 下载历史"
        else
            echo -e "  ${RED}✗${NC} 清理 Safari 下载历史失败"
            log_action "ERROR" "清理 Safari 下载历史失败"
        fi
    else
        echo -e "  - Safari 下载历史文件不存在，跳过"
    fi
}

cleanup_linux_system_cache() {
    echo -e "\n${YELLOW}正在清理系统缓存 (/var/cache, /opt/var/cache)...${NC}"
    local -a cache_dirs=()
    [[ -d "/var/cache" ]] && cache_dirs+=("/var/cache")
    [[ -d "/opt/var/cache" && "/opt/var/cache" != "/var/cache" ]] && cache_dirs+=("/opt/var/cache")
    if [[ ${#cache_dirs[@]} -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 未发现系统缓存目录"
        return 0
    fi
    for cdir in "${cache_dirs[@]}"; do
        local csize
        csize=$(du -sh "$cdir" 2>/dev/null | awk '{print $1}')
        echo -e "  - ${GREEN}$cdir${NC} 大小: ${YELLOW}${csize:-unknown}${NC}"
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理系统缓存 ($cdir)"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 $cdir"
                continue
            fi
        fi
        ensure_sudo "find \"$cdir\" -mindepth 1 -maxdepth 1 -not -name '.*' -exec rm -rf {} +" || continue
        if sudo find "$cdir" -mindepth 1 -maxdepth 1 -not -name ".*" -exec rm -rf {} + 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 $cdir"
            log_action "SUCCESS" "清理系统缓存 $cdir"
        else
            echo -e "  ${RED}✗${NC} 清理 $cdir 失败"
            log_action "ERROR" "清理系统缓存失败 $cdir"
        fi
    done
}

# 只清理包管理器缓存；菜单项 4 已覆盖系统缓存目录
cleanup_package_manager_cache() {
    echo -e "\n${YELLOW}正在清理包管理器缓存...${NC}"
    local cleaned=0

    # APT (Ubuntu/Debian/Deepin/UOS)
    if command -v apt-get >/dev/null 2>&1; then
        local apt_size
        apt_size=$(du -sh /var/cache/apt/archives 2>/dev/null | awk '{print $1}')
        echo -e "  - 检测到 APT 包管理器 (缓存: ${YELLOW}${apt_size:-0}${NC})"
        if [[ $BATCH_MODE -eq 0 ]]; then
            if confirm_action "清理 APT 缓存 (apt-get clean/autoclean)"; then
                ensure_sudo "apt-get clean && apt-get autoclean" && {
                    sudo apt-get clean -y >/dev/null 2>&1
                    sudo apt-get autoclean -y >/dev/null 2>&1
                    echo -e "  ${GREEN}✓${NC} 已清理 APT 缓存"
                    cleaned=1
                }
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 APT 缓存"
            fi
        else
            ensure_sudo "apt-get clean" && sudo apt-get clean -y >/dev/null 2>&1 && { echo -e "  ${GREEN}✓${NC} 已清理 APT 缓存"; cleaned=1; }
        fi

        # apt lists 索引（可重建：sudo apt-get update）
        if [[ -d /var/lib/apt/lists ]]; then
            local alists_size
            alists_size=$(du -sh /var/lib/apt/lists 2>/dev/null | awk '{print $1}')
            if [[ -n "$alists_size" && "$alists_size" != "0" ]]; then
                echo -e "  - APT 软件源索引: ${YELLOW}${alists_size}${NC} (/var/lib/apt/lists，可重建)"
                if [[ $BATCH_MODE -eq 0 ]]; then
                    if confirm_action "清理 APT 软件源索引 (清理后需 apt-get update)" "$alists_size"; then
                        ensure_sudo "rm -rf /var/lib/apt/lists/*" && {
                            sudo rm -rf /var/lib/apt/lists/* 2>/dev/null
                            echo -e "  ${GREEN}✓${NC} 已清理 APT 软件源索引（下次安装软件前请执行 sudo apt-get update）"
                            cleaned=1
                        }
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 APT 软件源索引"
                    fi
                else
                    echo -e "  ${YELLOW}-${NC} 非交互模式跳过 APT 软件源索引（需手动确认）"
                fi
            fi
        fi
    fi

    # DNF/YUM
    if command -v dnf >/dev/null 2>&1; then
        echo -e "  - 检测到 DNF 包管理器"
        if confirm_internal "确认清理 DNF 缓存"; then
            ensure_sudo "dnf clean all" && sudo dnf clean all -y >/dev/null 2>&1 && { echo -e "  ${GREEN}✓${NC} 已清理 DNF 缓存"; cleaned=1; }
        fi
    elif command -v yum >/dev/null 2>&1; then
        echo -e "  - 检测到 YUM 包管理器"
        if confirm_internal "确认清理 YUM 缓存"; then
            ensure_sudo "yum clean all" && sudo yum clean all -y >/dev/null 2>&1 && { echo -e "  ${GREEN}✓${NC} 已清理 YUM 缓存"; cleaned=1; }
        fi
    fi

    # Pacman
    if command -v pacman >/dev/null 2>&1; then
        echo -e "  - 检测到 Pacman 包管理器"
        if confirm_internal "确认清理 Pacman 缓存 (保留已安装版本)"; then
            ensure_sudo "pacman -Sc --noconfirm" && sudo pacman -Sc --noconfirm >/dev/null 2>&1 && { echo -e "  ${GREEN}✓${NC} 已清理 Pacman 缓存"; cleaned=1; }
        fi
    fi

    # Zypper
    if command -v zypper >/dev/null 2>&1; then
        echo -e "  - 检测到 Zypper 包管理器"
        if confirm_internal "确认清理 Zypper 缓存"; then
            ensure_sudo "zypper clean --all" && sudo zypper clean --all >/dev/null 2>&1 && { echo -e "  ${GREEN}✓${NC} 已清理 Zypper 缓存"; cleaned=1; }
        fi
    fi

    [[ $cleaned -eq 0 ]] && echo -e "  ${YELLOW}-${NC} 未执行包管理器清理（无匹配或已跳过）"
    return 0
}

# 5. macOS: 诊断报告 / Linux: 包管理器缓存
cleanup_diagnostic_reports() {
    echo -e "\n${YELLOW}正在清理系统诊断报告...${NC}"
    cleanup "/Library/Logs/DiagnosticReports" "系统诊断报告" "true"
}

# 6. macOS: 软件更新缓存 / Linux: 系统日志与崩溃转储
cleanup_software_update_cache() {
    echo -e "\n${YELLOW}正在清理软件更新缓存...${NC}"
    if [[ -d "/Library/Caches/com.apple.SoftwareUpdate" ]]; then
        echo -e "  - 检测到软件更新缓存，需要管理员权限"
        # 批量模式下跳过确认
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理软件更新缓存"; then
                echo -e "  ${YELLOW}-${NC} 已跳过软件更新缓存清理"
                return
            fi
        fi
        ensure_sudo || return 1
        if sudo rm -rf /Library/Caches/com.apple.SoftwareUpdate/* 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理软件更新缓存"
            log_action "SUCCESS" "清理软件更新缓存"
        else
            echo -e "  ${RED}✗${NC} 清理软件更新缓存失败"
            log_action "ERROR" "清理软件更新缓存失败"
        fi
    else
        echo -e "  - 软件更新缓存目录不存在，跳过"
    fi
}

# Linux: 系统日志与崩溃转储（安全：只清理旧日志/轮转日志/崩溃转储）
cleanup_linux_logs_crash() {
    echo -e "\n${YELLOW}正在清理系统日志与崩溃转储...${NC}"

    # journald vacuum
    if command -v journalctl &> /dev/null; then
        local j_before j_after
        j_before=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMG]?B?' | head -1)
        echo -e "  - journald 当前占用: ${YELLOW}${j_before:-未知}${NC}"
        if [[ $BATCH_MODE -eq 0 ]]; then
            if confirm_action "清理 journald 日志 (保留 7 天 / 最大 200M)"; then
                ensure_sudo "journalctl --vacuum-time=7d --vacuum-size=200M" && {
                    sudo journalctl --vacuum-time=7d >/dev/null 2>&1
                    sudo journalctl --vacuum-size=200M >/dev/null 2>&1
                    j_after=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMG]?B?' | head -1)
                    echo -e "  ${GREEN}✓${NC} journald 已清理: ${j_before:-?} -> ${j_after:-?}"
                    log_action "SUCCESS" "journalctl vacuum: ${j_before:-?} -> ${j_after:-?}"
                }
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 journald 清理"
            fi
        else
            ensure_sudo "journalctl --vacuum-time=7d --vacuum-size=200M" && {
                sudo journalctl --vacuum-time=7d >/dev/null 2>&1
                sudo journalctl --vacuum-size=200M >/dev/null 2>&1
                echo -e "  ${GREEN}✓${NC} 已清理 journald 旧日志"
            }
        fi
    fi

    # 轮转日志 / 旧日志文件（/var/log 与 /opt/var/log）
    local -a log_dirs=()
    [[ -d "/var/log" ]] && log_dirs+=("/var/log")
    [[ -d "/opt/var/log" && "/opt/var/log" != "/var/log" ]] && log_dirs+=("/opt/var/log")
    for ldir in "${log_dirs[@]}"; do
        local rot_count
        rot_count=$(find "$ldir" -type f \( -name "*.gz" -o -name "*.xz" -o -name "*.old" -o -name "*.[0-9]" -o -name "*.[0-9].*" \) 2>/dev/null | wc -l)
        if [[ $rot_count -gt 0 ]]; then
            echo -e "  - ${GREEN}$ldir${NC} 发现 ${YELLOW}$rot_count${NC} 个轮转/压缩日志"
            if [[ $BATCH_MODE -eq 0 ]]; then
                if confirm_action "删除 $ldir 下的轮转/压缩旧日志 ($rot_count 个)"; then
                    ensure_sudo "find $ldir -type f ..." && \
                        sudo find "$ldir" -type f \( -name "*.gz" -o -name "*.xz" -o -name "*.old" -o -name "*.[0-9]" -o -name "*.[0-9].*" \) -delete 2>/dev/null && \
                        echo -e "  ${GREEN}✓${NC} 已删除 $ldir 轮转日志"
                else
                    echo -e "  ${YELLOW}-${NC} 已跳过 $ldir 轮转日志"
                fi
            else
                ensure_sudo "find $ldir -type f ..." && \
                    sudo find "$ldir" -type f \( -name "*.gz" -o -name "*.xz" -o -name "*.old" -o -name "*.[0-9]" -o -name "*.[0-9].*" \) -delete 2>/dev/null && \
                    echo -e "  ${GREEN}✓${NC} 已删除 $ldir 轮转日志"
            fi
        fi
        # 超过 30 天的大日志
        local old_big
        old_big=$(find "$ldir" -type f -name "*.log*" -mtime +30 -size +1M 2>/dev/null | wc -l)
        if [[ $old_big -gt 0 ]]; then
            echo -e "  - $ldir 中有 ${YELLOW}$old_big${NC} 个 >1M 且超过 30 天的日志"
            if confirm_internal "删除 $ldir 中超过 30 天的旧日志"; then
                ensure_sudo "find $ldir -name '*.log*' -mtime +30" && \
                    sudo find "$ldir" -type f -name "*.log*" -mtime +30 -size +1M -delete 2>/dev/null && \
                    echo -e "  ${GREEN}✓${NC} 已删除 $ldir 旧日志"
            fi
        fi
    done

    # 崩溃转储
    for cdir in /var/crash /opt/var/crash "$HOME/.local/share/apport/coredump"; do
        [[ -d "$cdir" ]] || continue
        local csize
        csize=$(du -sh "$cdir" 2>/dev/null | awk '{print $1}')
        [[ "$csize" == "0" || -z "$csize" ]] && continue
        echo -e "  - 崩溃转储 ${GREEN}$cdir${NC}: ${YELLOW}$csize${NC}"
        if [[ $BATCH_MODE -eq 0 ]]; then
            if confirm_action "清理崩溃转储 ($cdir)" "$csize"; then
                if [[ "$cdir" == "$HOME"* ]]; then
                    rm -rf "${cdir:?}/"* 2>/dev/null
                else
                    ensure_sudo "rm -rf $cdir/*" && sudo rm -rf "${cdir:?}/"* 2>/dev/null
                fi
                echo -e "  ${GREEN}✓${NC} 已清理 $cdir"
            fi
        else
            if [[ "$cdir" == "$HOME"* ]]; then rm -rf "${cdir:?}/"* 2>/dev/null; else ensure_sudo "rm -rf $cdir/*" && sudo rm -rf "${cdir:?}/"* 2>/dev/null; fi
            echo -e "  ${GREEN}✓${NC} 已清理 $cdir"
        fi
    done
}

# 7. 清理 Homebrew 缓存
cleanup_homebrew_menu() {
    if ! command -v brew &> /dev/null; then
        echo -e "  ${YELLOW}-${NC} 当前系统未安装 Homebrew，已跳过"
        return 0
    fi
    cleanup_homebrew
}

# 8. 清理 NPM 和 Docker 缓存
cleanup_npm_docker() {
    echo -e "\n${YELLOW}正在清理开发工具缓存 (NPM/PNPM/Yarn/pip/uv/Go/Cargo/Docker)...${NC}"
    cleanup_npm
    cleanup_pnpm
    cleanup_docker

    # Yarn cache
    if command -v yarn &> /dev/null; then
        local _yarn_do=0
        if [[ $BATCH_MODE -eq 0 ]]; then
            if confirm_action "清理 Yarn 缓存"; then
                _yarn_do=1
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 Yarn 缓存"
            fi
        else
            _yarn_do=1
        fi
        if [[ $_yarn_do -eq 1 ]]; then
            env COREPACK_ENABLE_DOWNLOAD_PROMPT=0 yarn cache clean >/dev/null 2>&1
            local _yrc=$?
            if [[ $_yrc -eq 0 ]]; then
                echo -e "  ${GREEN}✓${NC} 已清理 Yarn 缓存"
            else
                echo -e "  ${YELLOW}⚠${NC} yarn cache clean 失败 (exit=$_yrc)，已跳过"
            fi
        fi
    fi
    # pip cache
    if command -v pip3 &> /dev/null || command -v pip &> /dev/null; then
        local pip_cmd="pip3"
        command -v pip3 &> /dev/null || pip_cmd="pip"
        local pip_cache_dir
        pip_cache_dir=$($pip_cmd cache dir 2>/dev/null || echo "$HOME/.cache/pip")
        if [[ -d "$pip_cache_dir" ]]; then
            local pip_size
            pip_size=$(get_dir_size "$pip_cache_dir")
            if [[ "$pip_size" != "0KB" && "$pip_size" != "N/A" ]]; then
                echo -e "  - 检测到 pip 缓存: ${YELLOW}$pip_size${NC}"
                if [[ $BATCH_MODE -eq 0 ]]; then
                    if confirm_action "清理 pip 缓存" "$pip_size"; then
                        $pip_cmd cache purge 2>/dev/null || rm -rf "${pip_cache_dir:?}/"* 2>/dev/null
                        echo -e "  ${GREEN}✓${NC} 已清理 pip 缓存"
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 pip 缓存"
                    fi
                else
                    $pip_cmd cache purge 2>/dev/null || rm -rf "${pip_cache_dir:?}/"* 2>/dev/null
                    echo -e "  ${GREEN}✓${NC} 已清理 pip 缓存"
                fi
            fi
        fi
    fi

    # uv cache
    if command -v uv &> /dev/null; then
        local uv_cache_dir
        uv_cache_dir=$(uv cache dir 2>/dev/null || echo "$HOME/.cache/uv")
        if [[ -d "$uv_cache_dir" ]]; then
            local uv_size
            uv_size=$(get_dir_size "$uv_cache_dir")
            if [[ "$uv_size" != "0KB" && "$uv_size" != "N/A" ]]; then
                echo -e "  - 检测到 uv 缓存: ${YELLOW}$uv_size${NC}"
                if [[ $BATCH_MODE -eq 0 ]]; then
                    if confirm_action "清理 uv 缓存" "$uv_size"; then
                        uv cache clean 2>/dev/null || rm -rf "${uv_cache_dir:?}/"* 2>/dev/null
                        echo -e "  ${GREEN}✓${NC} 已清理 uv 缓存"
                    else
                        echo -e "  ${YELLOW}-${NC} 已跳过 uv 缓存"
                    fi
                else
                    uv cache clean 2>/dev/null || rm -rf "${uv_cache_dir:?}/"* 2>/dev/null
                    echo -e "  ${GREEN}✓${NC} 已清理 uv 缓存"
                fi
            fi
        fi
    fi

    # Go module/build cache
    if command -v go &> /dev/null; then
        local go_mod_cache go_build_cache go_total_kb=0
        go_mod_cache=$(go env GOMODCACHE 2>/dev/null || echo "$HOME/go/pkg/mod")
        go_build_cache=$(go env GOCACHE 2>/dev/null || echo "$HOME/.cache/go-build")
        for gd in "$go_mod_cache" "$go_build_cache"; do
            if [[ -d "$gd" ]]; then
                local gk
                gk=$(du -sk "$gd" 2>/dev/null | cut -f1)
                [[ "$gk" =~ ^[0-9]+$ ]] && go_total_kb=$((go_total_kb + gk))
            fi
        done
        if [[ $go_total_kb -gt 0 ]]; then
            local go_size
            go_size=$(format_size_kb "$go_total_kb")
            echo -e "  - 检测到 Go 缓存(mod+build): ${YELLOW}$go_size${NC}"
            if [[ $BATCH_MODE -eq 0 ]]; then
                if confirm_action "清理 Go 模块/构建缓存" "$go_size"; then
                    go clean -modcache -cache 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 Go 缓存" || echo -e "  ${RED}✗${NC} 清理 Go 缓存失败"
                else
                    echo -e "  ${YELLOW}-${NC} 已跳过 Go 缓存"
                fi
            else
                go clean -modcache -cache 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 Go 缓存" || true
            fi
        fi
    fi

    # Cargo registry cache
    local cargo_cache_dir="$HOME/.cargo/registry"
    if [[ -d "$cargo_cache_dir" ]]; then
        local cargo_size
        cargo_size=$(get_dir_size "$cargo_cache_dir")
        if [[ "$cargo_size" != "0KB" && "$cargo_size" != "N/A" ]]; then
            echo -e "  - 检测到 Cargo registry 缓存: ${YELLOW}$cargo_size${NC}"
            echo -e "    ${YELLOW}注意:${NC} 会删除已下载的 crate 源码/缓存，下次构建会重新下载"
            if [[ $BATCH_MODE -eq 0 ]]; then
                if confirm_action "清理 Cargo registry 缓存" "$cargo_size"; then
                    rm -rf "${cargo_cache_dir:?}/cache"/* "${cargo_cache_dir:?}/src"/* 2>/dev/null
                    echo -e "  ${GREEN}✓${NC} 已清理 Cargo registry 缓存 (保留 index)"
                else
                    echo -e "  ${YELLOW}-${NC} 已跳过 Cargo 缓存"
                fi
            else
                echo -e "  ${YELLOW}-${NC} 非交互模式跳过 Cargo registry (避免影响构建)，可手动选择"
            fi
        fi
    fi
}

# 9. macOS: 日志和自动保存 / Linux: 启动 ncdu 主目录
cleanup_logs_autosave() {
    echo -e "\n${YELLOW}正在清理日志和自动保存文件...${NC}"
    
    # 清理用户日志文件（使用通用函数）
    cleanup_by_pattern "$HOME/Library/Logs" "用户日志文件" "*.log"
    
    # 清理自动保存信息（使用通用函数）
    cleanup_generic "$HOME/Library/Autosave Information" "自动保存文件"
    
    # 清理保存的应用状态（使用通用函数）
    cleanup_generic "$HOME/Library/Saved Application State" "保存的应用状态"
    
    # 清理 XDG 状态日志（通用，不硬编码具体应用名）
    local xdg_state="${XDG_STATE_HOME:-$HOME/.local/state}"
    if [[ -d "$xdg_state" ]]; then
        echo -e "  - ${GREEN}XDG 状态日志${NC} ($xdg_state)"
        # 清理 7 天前的通用日志文件（保留近期运行中的日志）
        find "$xdg_state" -type f \( -name "*.log" -o -name "*.out" -o -name "*.err" -o -name "*.trace" \) -mtime +7 -delete 2>/dev/null
        # 兜底：清理超大未轮转日志（>= 200MB 且 1 天前未更新）
        find "$xdg_state" -type f \( -name "*.log" -o -name "*.out" -o -name "*.err" \) -size +200M -mtime +1 -delete 2>/dev/null
    fi
    
    # 清理 XDG 本地日志（通用）
    local xdg_log="${XDG_LOG_HOME:-$HOME/.local/log}"
    if [[ -d "$xdg_log" ]]; then
        cleanup_by_pattern "$xdg_log" "XDG 本地日志" "*.log"
        # 同时清理其他常用日志后缀
        find "$xdg_log" -type f \( -name "*.out" -o -name "*.err" -o -name "*.trace" \) -mtime +7 -delete 2>/dev/null
    fi
}

# Linux: 用户缓存清理（缩略图、字体缓存、浏览器/Electron Cache、最近文件、回收站）
cleanup_linux_user_caches() {
    echo -e "\n${YELLOW}正在清理用户缓存 (缩略图/字体/浏览器/Electron/回收站提示)...${NC}"

    # ~/.cache 常规清理（保留隐藏结构）
    local cache_dir="$HOME/.cache"
    if [[ -d "$cache_dir" ]]; then
        local size_before
        size_before=$(get_dir_size "$cache_dir")
        echo -e "  - ${GREEN}用户缓存${NC} ($cache_dir) 大小: ${YELLOW}$size_before${NC}"
        if [[ $BATCH_MODE -eq 0 ]]; then
            if confirm_action "清理 ~/.cache 下的非隐藏缓存内容" "$size_before"; then
                find "$cache_dir" -mindepth 1 -maxdepth 1 -not -name ".*" -exec rm -rf {} + 2>/dev/null
                echo -e "  ${GREEN}✓${NC} 已清理 ~/.cache: $size_before -> $(get_dir_size "$cache_dir")"
            else
                echo -e "  ${YELLOW}-${NC} 已跳过 ~/.cache"
            fi
        else
            find "$cache_dir" -mindepth 1 -maxdepth 1 -not -name ".*" -exec rm -rf {} + 2>/dev/null
            echo -e "  ${GREEN}✓${NC} 已清理 ~/.cache"
        fi
    fi

    # 缩略图
    for tdir in "$HOME/.cache/thumbnails" "$HOME/.thumbnails"; do
        [[ -d "$tdir" ]] || continue
        local tsize
        tsize=$(get_dir_size "$tdir")
        [[ "$tsize" == "0KB" ]] && continue
        echo -e "  - 缩略图缓存 ${GREEN}$tdir${NC}: ${YELLOW}$tsize${NC}"
        if confirm_internal "清理缩略图缓存 ($tdir)"; then
            rm -rf "${tdir:?}/"* 2>/dev/null
            echo -e "  ${GREEN}✓${NC} 已清理缩略图缓存"
        fi
    done

    # 字体缓存（可重建）
    local font_cache="$HOME/.cache/fontconfig"
    if [[ -d "$font_cache" ]]; then
        local fsize
        fsize=$(get_dir_size "$font_cache")
        if [[ "$fsize" != "0KB" && "$fsize" != "N/A" ]]; then
            echo -e "  - 字体缓存: ${YELLOW}$fsize${NC} (可自动重建)"
            if confirm_internal "清理字体缓存"; then
                rm -rf "${font_cache:?}/"* 2>/dev/null
                command -v fc-cache &>/dev/null && fc-cache -f >/dev/null 2>&1 || true
                echo -e "  ${GREEN}✓${NC} 已清理字体缓存"
            fi
        fi
    fi

    # 浏览器缓存 (Linux 常见路径)
    local -a browser_caches=(
        "$HOME/.cache/mozilla/firefox|Firefox"
        "$HOME/.cache/google-chrome|Chrome"
        "$HOME/.cache/chromium|Chromium"
        "$HOME/.cache/microsoft-edge|Edge"
        "$HOME/.cache/BraveSoftware|Brave"
        "$HOME/.config/google-chrome/Default/Cache|Chrome Profile Cache"
        "$HOME/.config/google-chrome/Default/Code Cache|Chrome Code Cache"
        "$HOME/.config/chromium/Default/Cache|Chromium Profile Cache"
    )
    for entry in "${browser_caches[@]}"; do
        local bdir="${entry%%|*}" bname="${entry##*|}"
        [[ -d "$bdir" ]] || continue
        local bsize
        bsize=$(get_dir_size "$bdir")
        [[ "$bsize" == "0KB" || "$bsize" == "N/A" ]] && continue
        echo -e "  - ${GREEN}$bname${NC} 缓存: ${YELLOW}$bsize${NC}"
        if confirm_internal "清理 $bname 缓存"; then
            rm -rf "${bdir:?}/"* 2>/dev/null
            echo -e "  ${GREEN}✓${NC} 已清理 $bname 缓存"
        fi
    done

    # Electron 应用缓存 (~/.config/<app>/Cache, GPUCache, Code Cache, CachedData)
    local electron_total_kb=0
    local -a electron_dirs=()
    while IFS= read -r -d '' d; do
        electron_dirs+=("$d")
        local k
        k=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$k" =~ ^[0-9]+$ ]] && electron_total_kb=$((electron_total_kb + k))
    done < <(find "$HOME/.config" -maxdepth 2 -type d \( -name "Cache" -o -name "Code Cache" -o -name "GPUCache" -o -name "CachedData" -o -name "CacheStorage" -o -name "DawnCache" -o -name "DawnWebGPUCache" \) -print0 2>/dev/null)
    if [[ $electron_total_kb -gt 0 ]]; then
        echo -e "  - ${GREEN}Electron 应用缓存${NC} (~/.config/*/{Cache,GPUCache,...}): ${YELLOW}$(format_size_kb "$electron_total_kb")${NC} (${#electron_dirs[@]} 个目录)"
        if confirm_internal "清理 Electron 应用缓存"; then
            for d in "${electron_dirs[@]}"; do
                rm -rf "${d:?}/"* 2>/dev/null
            done
            echo -e "  ${GREEN}✓${NC} 已清理 Electron 应用缓存"
        fi
    fi

    # 最近文件列表（隐私/小体积）
    local recent="$HOME/.local/share/recently-used.xbel"
    if [[ -f "$recent" ]]; then
        local rsize
        rsize=$(du -h "$recent" 2>/dev/null | cut -f1)
        echo -e "  - 最近文件列表: ${YELLOW}$rsize${NC}"
        if confirm_internal "清空最近文件列表"; then
            : > "$recent" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清空最近文件列表"
        fi
    fi

    # 回收站
    local trash_dir="$HOME/.local/share/Trash"
    if [[ -d "$trash_dir" ]]; then
        local tsize
        tsize=$(get_dir_size "$trash_dir")
        if [[ "$tsize" != "0KB" && "$tsize" != "N/A" ]]; then
            echo -e "  - 回收站: ${YELLOW}$tsize${NC}"
            if [[ $BATCH_MODE -eq 0 ]]; then
                if confirm_action "清空回收站" "$tsize"; then
                    rm -rf "${trash_dir:?}/files/"* "${trash_dir:?}/info/"* 2>/dev/null
                    echo -e "  ${GREEN}✓${NC} 已清空回收站"
                fi
            else
                # 批量模式下不自动清空回收站（偏用户数据）
                echo -e "  ${YELLOW}-${NC} 回收站需单独确认，已跳过（可用菜单 24）"
            fi
        fi
    fi
}

# 清理可再生的 XDG 数据目录（通用：snapshot/snapshots/tmp/.tmp 等）
cleanup_regenerable_xdg() {
    echo -e "\n${YELLOW}正在清理可再生的 XDG 数据文件...${NC}"
    
    local xdg_data="${XDG_DATA_HOME:-$HOME/.local/share}"
    local xdg_state="${XDG_STATE_HOME:-$HOME/.local/state}"
    local xdg_cache="${XDG_CACHE_HOME:-$HOME/.cache}"
    local found=0
    
    # 1) ~/.local/share 下的 snapshot/snapshots
    if [[ -d "$xdg_data" ]]; then
        echo -e "  - ${GREEN}XDG 数据缓存${NC} ($xdg_data)"
        local snap_dir
        while IFS= read -r -d '' snap_dir; do
            [[ -z "$snap_dir" || ! -d "$snap_dir" ]] && continue
            # 跳过 node_modules 等明显非本地快照目录
            [[ "$snap_dir" == */node_modules/* ]] && continue
            # 仅清理 >=1 天前的文件，尽量避免清理运行中刚生成的快照
            local cnt
            cnt=$(find "$snap_dir" -type f -mtime +1 -print -delete 2>/dev/null | wc -l | tr -d ' ')
            if [[ "$cnt" -gt 0 ]]; then
                ((found += cnt))
                echo -e "    已清理 $(basename "$snap_dir") 中 $cnt 个过期文件"
            fi
            # 若目录已为空则移除空目录
            if [[ -d "$snap_dir" ]] && [[ -z "$(ls -A "$snap_dir" 2>/dev/null)" ]]; then
                rmdir "$snap_dir" 2>/dev/null && echo -e "    已移除空目录: $snap_dir"
            fi
        done < <(find "$xdg_data" -type d \( -name "snapshot" -o -name "snapshots" \) -print0 2>/dev/null)
        
        # 2) 通用临时目录（tmp/.tmp），仅清理 >=2 天前的文件
        while IFS= read -r -d '' tmp_dir; do
            [[ -z "$tmp_dir" || ! -d "$tmp_dir" ]] && continue
            [[ "$tmp_dir" == */node_modules/* ]] && continue
            local tcnt
            tcnt=$(find "$tmp_dir" -type f -mtime +2 -print -delete 2>/dev/null | wc -l | tr -d ' ')
            if [[ "$tcnt" -gt 0 ]]; then
                ((found += tcnt))
                echo -e "    已清理临时目录 $(basename "$(dirname "$tmp_dir")")/$(basename "$tmp_dir") 中 $tcnt 个过期文件"
            fi
            if [[ -d "$tmp_dir" ]] && [[ -z "$(ls -A "$tmp_dir" 2>/dev/null)" ]]; then
                rmdir "$tmp_dir" 2>/dev/null
            fi
        done < <(find "$xdg_data" -type d \( -name "tmp" -o -name ".tmp" \) -print0 2>/dev/null)
    fi
    
    # 3) ~/.local/state 下的可再生临时目录（通用）
    if [[ -d "$xdg_state" ]]; then
        while IFS= read -r -d '' s_tmp; do
            [[ -z "$s_tmp" || ! -d "$s_tmp" ]] && continue
            [[ "$s_tmp" == */node_modules/* ]] && continue
            local scnt
            scnt=$(find "$s_tmp" -type f -mtime +2 -print -delete 2>/dev/null | wc -l | tr -d ' ')
            if [[ "$scnt" -gt 0 ]]; then
                ((found += scnt))
                echo -e "    已清理状态临时目录中 $scnt 个过期文件"
            fi
            if [[ -d "$s_tmp" ]] && [[ -z "$(ls -A "$s_tmp" 2>/dev/null)" ]]; then
                rmdir "$s_tmp" 2>/dev/null
            fi
        done < <(find "$xdg_state" -type d \( -name "tmp" -o -name ".tmp" -o -name "temp" \) -print0 2>/dev/null)
    fi
    
    # 4) ~/.cache 下的可再生子目录（通用兜底，保守：>=3 天前）
    if [[ -d "$xdg_cache" ]]; then
        while IFS= read -r -d '' c_tmp; do
            [[ -z "$c_tmp" || ! -d "$c_tmp" ]] && continue
            [[ "$c_tmp" == */node_modules/* ]] && continue
            # 只处理名为 tmp/temp 的子目录，避免误删整个缓存
            local base
            base="$(basename "$c_tmp")"
            [[ "$base" != "tmp" && "$base" != "temp" && "$base" != ".tmp" ]] && continue
            local ccnt
            ccnt=$(find "$c_tmp" -type f -mtime +3 -print -delete 2>/dev/null | wc -l | tr -d ' ')
            if [[ "$ccnt" -gt 0 ]]; then
                ((found += ccnt))
                echo -e "    已清理缓存临时目录中 $ccnt 个过期文件"
            fi
            if [[ -d "$c_tmp" ]] && [[ -z "$(ls -A "$c_tmp" 2>/dev/null)" ]]; then
                rmdir "$c_tmp" 2>/dev/null
            fi
        done < <(find "$xdg_cache" -type d \( -name "tmp" -o -name "temp" -o -name ".tmp" \) -print0 2>/dev/null)
    fi
    
    if [[ $found -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 未发现可清理的可再生文件或空目录"
    else
        echo -e "  ${GREEN}✓${NC} 共清理 $found 个可再生文件"
    fi
}

# 10. macOS: 应用容器缓存 / Linux: 清理所有
cleanup_containers_cache() {
    echo -e "\n${YELLOW}正在清理应用容器缓存...${NC}"
    
    local containers_dir="$HOME/Library/Containers"
    if [[ ! -d "$containers_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} 应用容器目录不存在，跳过"
        return 1
    fi
    
    local containers_size
    containers_size=$(get_dir_size "$containers_dir")
    echo -e "  - 检测到应用容器目录，大小: ${YELLOW}$containers_size${NC}"
    
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "清理部分应用容器缓存"; then
            echo -e "  ${YELLOW}-${NC} 已跳过应用容器缓存清理"
            return 0
        fi
    fi
    
    # 清理 Cache.db 和 Caches 目录（带进度显示）
    local cache_db_count cache_dir_count total
    cache_db_count=$(find "$containers_dir" -name "Cache.db" 2>/dev/null | wc -l)
    cache_dir_count=$(find "$containers_dir" -name "Caches" -type d 2>/dev/null | wc -l)
    total=$((cache_db_count + cache_dir_count))
    
    if [[ $total -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 无缓存文件，已跳过"
        return 0
    fi
    
    local current=0 deleted=0
    echo -e "  - 找到 $cache_db_count 个 Cache.db 和 $cache_dir_count 个 Caches 目录"
    
    # 清理 Cache.db
    while IFS= read -r -d '' file; do
        ((current++))
        show_progress "$current" "$total"
        rm -f "$file" 2>/dev/null && ((deleted++))
    done < <(find "$containers_dir" -name "Cache.db" -print0 2>/dev/null)
    
    # 清理 Caches 目录
    while IFS= read -r -d '' dir; do
        ((current++))
        show_progress "$current" "$total"
        rm -rf "$dir" 2>/dev/null && ((deleted++))
    done < <(find "$containers_dir" -name "Caches" -type d -print0 2>/dev/null)
    
    echo ""
    echo -e "  ${GREEN}✓${NC} 已清理应用容器缓存: 删除 $deleted 项"
    log_action "SUCCESS" "清理应用容器缓存: 删除 $deleted 项"
}

# 17. 清理重复/失效的启动器入口 (.desktop)
# - 用户级: ~/.local/share/applications 中与系统同名同内容(重复)或 Exec/TryExec 失效的副本
# - 系统级: /usr/share/applications 中失效的软链(目标不存在或 Exec 失效)，需提权
# - 排除: NoDisplay/Hidden/daemon-keybinding-*(系统快捷键守护生成)

# 输出候选: 每行 "scope<TAB>path<TAB>reason" (scope=user|system)
desktop_entry_candidates() {
    local user_dir="${HOME}/.local/share/applications"
    local sys_dir="/usr/share/applications"
    command -v python3 >/dev/null 2>&1 || return 0
    USER_DIR="$user_dir" SYS_DIR="$sys_dir" python3 - <<'PYEOF'
import os, glob, shlex, shutil, configparser
user_dir = os.environ['USER_DIR']; sys_dir = os.environ['SYS_DIR']

def parse(path):
    cp = configparser.ConfigParser(interpolation=None, strict=False)
    try:
        with open(path, encoding='utf-8', errors='replace') as stream:
            cp.read_file(stream)
    except (OSError, configparser.Error, ValueError) as exc:
        print('跳过无法解析的 desktop 文件: %s (%s)' % (path, type(exc).__name__), file=__import__('sys').stderr)
        return None
    if not cp.has_section('Desktop Entry'):
        return None
    g = lambda k, d='': cp.get('Desktop Entry', k, fallback=d).strip()
    return {'path': path, 'name': g('Name') or os.path.basename(path),
            'exec': g('Exec'), 'tryexec': g('TryExec'),
            'nodisplay': g('NoDisplay').lower() == 'true',
            'hidden': g('Hidden').lower() == 'true'}

def system_managed(e):
    return os.path.basename(e['path']).startswith('daemon-keybinding-')

def cmd_ok(cmd):
    if not cmd: return True
    if os.path.isabs(cmd): return os.path.isfile(cmd) and os.access(cmd, os.X_OK)
    return shutil.which(cmd) is not None

def broken(e):
    out = []
    for field in ('tryexec', 'exec'):
        raw = e.get(field)
        if not raw: continue
        if field == 'tryexec':
            cmd = raw
        else:
            try: cmd = shlex.split(raw)[0]
            except (ValueError, IndexError): continue
        if cmd and not cmd_ok(cmd): out.append(f'{field}: {cmd}')
    return '; '.join(out)

if os.path.isdir(user_dir):
    for p in sorted(glob.glob(os.path.join(user_dir, '*.desktop'))):
        if any(c in p for c in '\t\r\n'): continue
        e = parse(p)
        if not e or system_managed(e) or e['nodisplay'] or e['hidden']: continue
        base = os.path.basename(p); sys_p = os.path.join(sys_dir, base); why = []
        if os.path.isfile(sys_p):
            try:
                if open(p, 'rb').read() == open(sys_p, 'rb').read(): why.append('重复(与系统副本一致)')
            except OSError: pass
        b = broken(e)
        if b: why.append('失效(' + b + ')')
        if why: print('user\t%s\t%s' % (p, '; '.join(why)))

for p in sorted(glob.glob(os.path.join(sys_dir, '*.desktop'))):
    if not os.path.islink(p): continue
    if any(c in p for c in '\t\r\n'): continue
    target = os.path.realpath(p)
    if not os.path.exists(target):
        if not os.path.basename(p).startswith('daemon-keybinding-'):
            print('system\t%s\t%s' % (p, '失效软链(目标不存在): ' + target))
        continue
    e = parse(p)
    if not e or system_managed(e) or e['nodisplay'] or e['hidden']: continue
    if broken(e): print('system\t%s\t%s' % (p, '失效软链(' + broken(e) + ')'))
PYEOF
}

cleanup_desktop_entries() {
    echo -e "\n${YELLOW}正在清理重复/失效的启动器入口 (.desktop)...${NC}"
    local candidates
    candidates=$(desktop_entry_candidates) || return 1
    local user_list=() system_list=()
    local scope path reason
    while IFS=$'\t' read -r scope path reason; do
        [[ -z "$scope" ]] && continue
        echo -e "  ${BLUE}-${NC} ${path}"
        echo -e "      ${YELLOW}原因:${NC} ${reason}"
        if [[ "$scope" == "user" ]]; then user_list+=("$path"); else system_list+=("$path"); fi
    done <<< "$candidates"

    if [[ ${#user_list[@]} -eq 0 && ${#system_list[@]} -eq 0 ]]; then
        echo -e "  ${GREEN}✓${NC} 未发现重复或失效的启动器入口"
        return 0
    fi

    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        echo -e "  ${GREEN}✓${NC} 预演模式, 未删除任何入口"
        return 0
    fi

    if ! confirm_internal "删除以上重复/失效启动器入口 (用户级 ${#user_list[@]} 项, 系统级 ${#system_list[@]} 项)"; then
        echo -e "  ${YELLOW}已取消${NC}"
        return 0
    fi

    local removed=0 p
    for p in "${user_list[@]}"; do
        if [[ -e "$p" || -L "$p" ]] && rm -f -- "$p" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已删除: $p"
            removed=$((removed + 1))
        fi
    done

    if [[ ${#system_list[@]} -gt 0 ]]; then
        # 自动提权: ensure_sudo 只请求一次密码，非交互模式仅提示不执行
        if ensure_sudo "rm -f ${system_list[*]}"; then
            for p in "${system_list[@]}"; do
                if sudo rm -f -- "$p" 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已删除(系统级): $p"
                    removed=$((removed + 1))
                fi
            done
            update-desktop-database /usr/share/applications 2>/dev/null || true
        fi
    fi

    update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} 共删除 $removed 项启动器入口"
    log_action "SUCCESS" "清理重复/失效启动器入口: 删除 $removed 项"
}

# 18. 清理过期 Maven 失败下载标记，保留全部制品和仓库来源元数据。
# 可调: MAVEN_REPO、MAVEN_CLEAN_MIN_DAYS(默认 60)
# 输出: kind<TAB>path<TAB>size_kb<TAB>reason
maven_old_candidates() {
    local repo="${MAVEN_REPO:-$HOME/.m2/repository}" days="${MAVEN_CLEAN_MIN_DAYS:-60}"
    [[ -d "$repo" ]] || return 0
    [[ "$days" =~ ^[0-9]{1,4}$ ]] || { echo "MAVEN_CLEAN_MIN_DAYS 必须为 0 到 9999 的整数" >&2; return 1; }
    days=$((10#$days))
    # find 的扫描错误和批处理失败均返回调用方，不把部分扫描当成成功。
    find "$repo" -type f -name '*.lastUpdated' -mtime "+$days" -exec /bin/bash -c '
    days="$1"; shift
    for p; do
        [[ "$p" != *$'"'"'\t'"'"'* && "$p" != *$'"'"'\n'"'"'* && "$p" != *$'"'"'\r'"'"'* ]] || { echo "标记路径包含控制字符，拒绝清理" >&2; exit 1; }
        size=$(du -k -- "$p" 2>/dev/null) || exit 1
        size="${size%%[[:space:]]*}"
        printf "junk\t%s\t%s\t超过 %s 天的失败下载标记\n" "$p" "$size" "$days"
    done
    ' maven-candidates "$days" {} +
}

cleanup_maven_old_versions() {
    echo -e "\n${YELLOW}正在清理 Maven 过期失败下载标记 (保留全部制品)...${NC}"
    local candidates
    candidates=$(maven_old_candidates) || return 1
    local paths=() total_kb=0 shown=0
    local kind path size_kb reason
    while IFS=$'\t' read -r kind path size_kb reason; do
        [[ -z "$kind" ]] && continue
        paths+=("$path")
        [[ "$size_kb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + size_kb))
        if [[ $shown -lt 20 ]]; then
            echo -e "  ${BLUE}-${NC} ${path} (${size_kb}KB)"
            echo -e "      ${YELLOW}原因:${NC} ${reason}"
            shown=$((shown + 1))
        fi
    done <<< "$candidates"

    if [[ ${#paths[@]} -eq 0 ]]; then
        echo -e "  ${GREEN}✓${NC} 未发现过期失败下载标记"
        return 0
    fi
    if (( ${#paths[@]} > shown )); then
        echo -e "  ${BLUE}...${NC} 其余 $(( ${#paths[@]} - shown )) 项已省略"
    fi
    echo -e "  ${YELLOW}共 ${#paths[@]} 个过期标记，预计 $(format_size_kb "$total_kb")${NC}"

    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        echo -e "  ${GREEN}✓${NC} 预演模式, 未删除任何文件"
        return 0
    fi
    if ! confirm_internal "删除以上 Maven 失败下载标记 (保留全部制品)"; then
        echo -e "  ${YELLOW}已取消${NC}"
        return 0
    fi

    local removed=0 p
    for p in "${paths[@]}"; do
        if [[ -f "$p" && ! -L "$p" && "$p" == *.lastUpdated ]] && rm -f -- "$p" 2>/dev/null; then
            removed=$((removed + 1))
        fi
    done
    echo -e "  ${GREEN}✓${NC} 共删除 $removed 项, 释放约 $(format_size_kb "$total_kb")"
    log_action "SUCCESS" "清理 Maven 失败下载标记: 删除 $removed 项, 约 $(format_size_kb "$total_kb")"
}

cleanup_all_linux() {
    echo -e "\n${YELLOW}正在执行全部安全清理...${NC}"
    echo -e "将依次执行:"
    echo "  1. 系统缓存 (/var/cache 等)"
    echo "  2. 包管理器缓存 (apt/dnf/pacman/zypper)"
    echo "  3. 系统日志与崩溃转储 (journald/旧日志/crash)"
    echo "  4. 用户缓存 (缩略图/字体/浏览器/Electron)"
    echo "  5. 开发工具缓存 (npm/pnpm/yarn/pip/uv/go/cargo/docker)"
    echo "  6. 临时目录 (/var/tmp 等)"
    echo "  7. 回收站与大型开发缓存(Playwright/Ollama/rustup)"
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "执行全部安全清理"; then
            echo -e "${YELLOW}已取消全部清理${NC}"
            return 0
        fi
    fi
    cleanup_linux_system_cache
    cleanup_package_manager_cache
    cleanup_linux_logs_crash
    cleanup_linux_user_caches
    cleanup_npm_docker
    cleanup_system_tmp_linux
    cleanup_trash_dev_caches
    echo -e "${GREEN}✓ 全部清理完成${NC}"
}

# 11. macOS: 邮件和 QuickLook 缓存 / Linux: 退出
cleanup_mail_quicklook() {
    echo -e "\n${YELLOW}正在清理邮件和 QuickLook 缓存...${NC}"
    
    # 清理邮件缓存
    local mail_cache_dirs=("$HOME/Library/Mail" "$HOME/Library/Containers/com.apple.mail/Data/Library/Caches")
    for mail_cache_dir in "${mail_cache_dirs[@]}"; do
        if [[ -d "$mail_cache_dir" ]]; then
            cleanup_by_pattern "$mail_cache_dir" "邮件缓存" "Cache"
            break
        fi
    done
    
    # 清理 QuickLook 缓存（需要 sudo）
    local quicklook_cache="$HOME/Library/Caches/com.apple.quicklook"
    if [[ -d "$quicklook_cache" ]]; then
        ensure_sudo || return 1
        local quicklook_size
        quicklook_size=$(get_dir_size "$quicklook_cache")
        echo -e "  - 检测到 QuickLook 缓存，大小: ${YELLOW}$quicklook_size${NC}"
        
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理 QuickLook 缓存"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 QuickLook 缓存清理"
            else
                if sudo rm -rf "$quicklook_cache"/* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 QuickLook 缓存"
                    sudo qlmanage -r 2>/dev/null
                    echo -e "  - 已重启 QuickLook 服务"
                    log_action "SUCCESS" "清理 QuickLook 缓存"
                else
                    echo -e "  ${RED}✗${NC} 清理 QuickLook 缓存失败"
                fi
            fi
        else
            if sudo rm -rf "$quicklook_cache"/* 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} 已清理 QuickLook 缓存"
                sudo qlmanage -r 2>/dev/null
                echo -e "  - 已重启 QuickLook 服务"
            else
                echo -e "  ${RED}✗${NC} 清理 QuickLook 缓存失败"
            fi
        fi
    fi
}

# 新增组合清理逻辑

cleanup_all_app_caches_macos() {
    cleanup_user_cache_menu
    cleanup_containers_cache
    cleanup_mail_quicklook
}

cleanup_all_logs_states_macos() {
    cleanup_diagnostic_reports
    cleanup_logs_autosave
    cleanup_regenerable_xdg
    cleanup_app_data_cache
}

cleanup_sys_tmp_update() {
    cleanup_temp_menu
    cleanup_software_update_cache
}

cleanup_dev_caches() {
    cleanup_homebrew
    cleanup_npm_docker
    cleanup_by_pattern "$HOME/Library/Application Support" "VM 镜像" "vm/images"
    cleanup_by_pattern "$HOME/Library/Application Support" "AI Agent VM 镜像" "ModularData/ai-agent/vm/images"
}

# 清理开发工具缓存 (~/.cache: uv/codex-runtimes/puppeteer 等，均可自动重新下载)
cleanup_dot_cache_dev() {
    echo -e "\n${YELLOW}正在清理开发工具缓存 (~/.cache)...${NC}"
    local cache_root="$HOME/.cache"
    if [[ ! -d "$cache_root" ]]; then
        echo -e "  ${YELLOW}-${NC} ~/.cache 目录不存在，跳过"
        return 0
    fi
    local subdirs=(uv codex-runtimes puppeteer chrome-devtools-mcp node opencode vscode-ripgrep netscan)
    local cleaned=0
    for sub in "${subdirs[@]}"; do
        local d="$cache_root/$sub"
        [[ -d "$d" ]] || continue
        local size
        size=$(get_dir_size "$d")
        if [[ "$size" == "0KB" || "$size" == "N/A" ]]; then
            continue
        fi
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理 ~/.cache/$sub" "$size"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 ~/.cache/$sub"
                continue
            fi
        fi
        if [[ "$sub" == "uv" ]] && command -v uv > /dev/null 2>&1; then
            if uv cache clean > /dev/null 2>&1; then
                echo -e "  ${GREEN}✓${NC} 已清理 uv 缓存 ($size)"
            else
                find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 uv 缓存 ($size)" || echo -e "  ${RED}✗${NC} 清理 uv 缓存失败"
            fi
        else
            if find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} 已清理 ~/.cache/$sub ($size)"
            else
                # root 所有的条目（如 netscan 以 root 写入的 OUI 数据库）普通用户删不掉：
                # 先探测归属再决定 免密 sudo / 交互授权 / 明确跳过，避免误报「文件被占用」
                if [[ -n "$(find "$d" -mindepth 1 ! -user "$USER" -print -quit 2>/dev/null || true)" ]]; then
                    if sudo -n find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已清理 ~/.cache/$sub ($size, sudo 权限)"
                    elif [[ -t 0 && -t 1 ]] && confirm_action "用 sudo 清理 ~/.cache/${sub}（将提示输入密码）"; then
                        if sudo find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; then
                            echo -e "  ${GREEN}✓${NC} 已清理 ~/.cache/$sub ($size, sudo 授权)"
                        else
                            echo -e "  ${RED}✗${NC} sudo 清理 ~/.cache/$sub 失败（密码错误或文件仍被占用）"
                        fi
                    else
                        echo -e "  ${YELLOW}-${NC} ~/.cache/$sub 含 root 所有的文件，已跳过（可手动: sudo rm -rf ~/.cache/${sub}）"
                    fi
                    ((cleaned++))
                    continue
                fi
                # 非 root 占用：常规回退清理
                if rm -rf "$d"/* "$d"/.[!.]* 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 ~/.cache/$sub ($size)"
                else
                    # 真正被占用/无法删除：报告剩余量而非笼统失败
                    local size_after
                    size_after=$(normalize_scan_size "$(get_dir_size "$d")")
                    echo -e "  ${RED}✗${NC} 清理 ~/.cache/$sub 失败 (剩余 ${size_after:-未知}，可能有文件被占用)"
                fi
            fi
        fi
        ((cleaned++))
    done
    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的 ~/.cache 子目录"
    fi
}

# 清理 Chrome 的 macOS code-sign 临时副本。
# Chrome 会在系统临时目录的 X/com.google.Chrome.code_sign_clone 下创建副本；
# 这里只处理超过 1 天的副本，且 Chrome 运行时直接跳过，避免影响更新或启动。
chrome_code_sign_clone_dir() {
    [[ "$OS_TYPE" == "macOS" ]] || return 1
    local tmp_dir
    # macOS 上 Chrome 使用每用户临时目录 (DARWIN_USER_TEMP_DIR)，TMPDIR 可能被 IDE 改写
    tmp_dir=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)
    [[ -n "$tmp_dir" && -d "$tmp_dir" ]] || tmp_dir="${TMPDIR:-}"
    [[ -n "$tmp_dir" && -d "$tmp_dir" ]] || return 1
    tmp_dir="${tmp_dir%/}"
    printf '%s/X/com.google.Chrome.code_sign_clone\n' "$(dirname "$tmp_dir")"
}

cleanup_chrome_code_sign_clones() {
    [[ "$OS_TYPE" == "macOS" ]] || return 0
    echo -e "\n${YELLOW}正在清理 Chrome 临时签名副本...${NC}"

    if pgrep -x "Google Chrome" >/dev/null 2>&1 || pgrep -f "Google Chrome Helper" >/dev/null 2>&1; then
        echo -e "  ${YELLOW}-${NC} 检测到 Chrome 正在运行，请完全退出 Chrome 后重试"
        return 0
    fi

    local clone_root
    clone_root="$(chrome_code_sign_clone_dir || true)"
    if [[ -z "$clone_root" || "$clone_root" != */X/com.google.Chrome.code_sign_clone ]]; then
        echo -e "  ${YELLOW}-${NC} 未找到 Chrome 临时签名目录，跳过"
        return 0
    fi
    if [[ ! -d "$clone_root" ]]; then
        echo -e "  ${YELLOW}-${NC} Chrome 临时签名目录不存在，跳过"
        return 0
    fi

    local candidates=()
    local candidate
    local total_kb=0
    shopt -s nullglob
    for candidate in "$clone_root"/code_sign_clone.*; do
        [[ -d "$candidate" ]] || continue
        # 保留最近一天内创建/修改的目录，避免碰到正在进行的 Chrome 更新。
        if find "$candidate" -prune -type d -mtime +1 -print >/dev/null 2>&1; then
            candidates+=("$candidate")
            local size_kb
            size_kb=$(du -sk "$candidate" 2>/dev/null | cut -f1)
            [[ "$size_kb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + size_kb))
        fi
    done
    shopt -u nullglob

    if [[ ${#candidates[@]} -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 未发现超过 1 天的 Chrome 临时签名副本"
        return 0
    fi

    local total_size
    total_size=$(awk -v k="$total_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
    echo -e "  - 检测到旧副本: ${YELLOW}${total_size}${NC}，目录数: ${#candidates[@]}"
    if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 Chrome 临时签名副本" "$total_size"; then
        echo -e "  ${YELLOW}-${NC} 已跳过 Chrome 临时签名副本清理"
        return 0
    fi

    local deleted=0
    for candidate in "${candidates[@]}"; do
        if rm -rf -- "$candidate" 2>/dev/null; then
            ((deleted++))
        fi
    done
    echo -e "  ${GREEN}✓${NC} 已清理 Chrome 临时签名副本: 删除 ${deleted} 个目录，释放约 ${total_size}"
    log_action "SUCCESS" "清理 Chrome 临时签名副本: ${total_size}"
}

# 清理 Gradle 缓存 (~/.gradle/caches 与 wrapper/dists，均可自动重新下载)
cleanup_gradle_cache() {
    echo -e "\n${YELLOW}正在清理 Gradle 缓存...${NC}"
    local gradle_dir="$HOME/.gradle"
    local cleaned=0
    if [[ ! -d "$gradle_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} ~/.gradle 目录不存在，跳过"
        return 0
    fi
    for sub in caches wrapper/dists; do
        local d="$gradle_dir/$sub"
        [[ -d "$d" ]] || continue
        local size
        size=$(get_dir_size "$d")
        if [[ "$size" == "0KB" || "$size" == "N/A" ]]; then
            continue
        fi
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理 Gradle $sub" "$size"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 Gradle $sub"
                continue
            fi
        fi
        if find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 Gradle $sub ($size)"
        else
            echo -e "  ${RED}✗${NC} 清理 Gradle $sub 失败"
        fi
        ((cleaned++))
    done
    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的 Gradle 缓存"
    fi
}

# 清理 Cargo (Rust) 缓存 (~/.cargo/registry/cache 与 src)
cleanup_cargo_cache() {
    echo -e "\n${YELLOW}正在清理 Cargo (Rust) 缓存...${NC}"
    local registry="$HOME/.cargo/registry"
    local cleaned=0
    if [[ ! -d "$registry" ]]; then
        echo -e "  ${YELLOW}-${NC} ~/.cargo/registry 目录不存在，跳过"
        return 0
    fi
    for sub in cache src; do
        local d="$registry/$sub"
        [[ -d "$d" ]] || continue
        local size
        size=$(get_dir_size "$d")
        if [[ "$size" == "0KB" || "$size" == "N/A" ]]; then
            continue
        fi
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理 Cargo registry/$sub" "$size"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 Cargo registry/$sub"
                continue
            fi
        fi
        if find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 Cargo registry/$sub ($size)"
        else
            echo -e "  ${RED}✗${NC} 清理 Cargo registry/$sub 失败"
        fi
        ((cleaned++))
    done
    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的 Cargo 缓存"
    fi
}

# 清理 Go 缓存 (~/.cache/go-build, ~/go/pkg/mod, ~/go/bin)
# 优先使用 go clean 命令（更安全），回退到直接删除
cleanup_go_cache() {
    echo -e "\n${YELLOW}正在清理 Go 缓存...${NC}"
    local go_dir="${GOPATH:-$HOME/go}"
    if [[ ! -d "$go_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} $go_dir 目录不存在，跳过"
        return 0
    fi
    local cleaned=0

    # 优先使用 go clean 命令（处理 ~/.cache/go-build + ~/go/pkg/mod）
    if command -v go &>/dev/null; then
        local build_size
        build_size=$(get_dir_size "$HOME/.cache/go-build")
        if [[ "$build_size" != "0KB" && "$build_size" != "N/A" ]]; then
            if [[ $BATCH_MODE -eq 0 ]]; then
                if ! confirm_action "清理 Go build 缓存 (~/.cache/go-build)" "$build_size"; then
                    echo -e "  ${YELLOW}-${NC} 已跳过 Go build 缓存"
                else
                    if go clean -cache 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已清理 Go build 缓存 ($build_size)"
                        ((cleaned++))
                    else
                        echo -e "  ${RED}✗${NC} 清理 Go build 缓存失败"
                    fi
                fi
            else
                if go clean -cache 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Go build 缓存 ($build_size)"
                    ((cleaned++))
                fi
            fi
        fi
        local mod_size
        mod_size=$(get_dir_size "$go_dir/pkg")
        if [[ "$mod_size" != "0KB" && "$mod_size" != "N/A" ]]; then
            if [[ $BATCH_MODE -eq 0 ]]; then
                if ! confirm_action "清理 Go 模块缓存 (${go_dir/#$HOME/~}/pkg)" "$mod_size"; then
                    echo -e "  ${YELLOW}-${NC} 已跳过 Go 模块缓存"
                else
                    if go clean -modcache 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已清理 Go 模块缓存 ($mod_size)"
                        ((cleaned++))
                    else
                        echo -e "  ${RED}✗${NC} 清理 Go 模块缓存失败"
                    fi
                fi
            else
                if go clean -modcache 2>/dev/null; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Go 模块缓存 ($mod_size)"
                    ((cleaned++))
                fi
            fi
        fi
    else
        # Go 未安装，直接删除 pkg 和 go-build 缓存目录
        for sub in pkg; do
            local d="$go_dir/$sub"
            [[ -d "$d" ]] || continue
            local size
            size=$(get_dir_size "$d")
            if [[ "$size" == "0KB" || "$size" == "N/A" ]]; then
                continue
            fi
            if [[ $BATCH_MODE -eq 0 ]]; then
                if ! confirm_action "清理 Go $sub" "$size"; then
                    echo -e "  ${YELLOW}-${NC} 已跳过 Go $sub"
                    continue
                fi
            fi
            if find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} 已清理 Go $sub ($size)"
            else
                echo -e "  ${RED}✗${NC} 清理 Go $sub 失败"
            fi
            ((cleaned++))
        done
        local gocache="$HOME/.cache/go-build"
        if [[ -d "$gocache" ]]; then
            local size
            size=$(get_dir_size "$gocache")
            if [[ "$size" != "0KB" && "$size" != "N/A" ]]; then
                if [[ $BATCH_MODE -eq 0 ]]; then
                    if confirm_action "清理 Go build 缓存" "$size"; then
                        rm -rf "$gocache"/* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 Go build 缓存 ($size)" || echo -e "  ${RED}✗${NC} 清理 Go build 缓存失败"
                        ((cleaned++))
                    fi
                else
                    rm -rf "$gocache"/* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 Go build 缓存 ($size)"
                    ((cleaned++))
                fi
            fi
        fi
    fi

    # 清理 ~/go/bin（已安装的二进制，可重新 go install）
    local bin_dir="$go_dir/bin"
    if [[ -d "$bin_dir" ]]; then
        local bin_size
        bin_size=$(get_dir_size "$bin_dir")
        if [[ "$bin_size" != "0KB" && "$bin_size" != "N/A" ]]; then
            if [[ $BATCH_MODE -eq 0 ]]; then
                if ! confirm_action "清理 Go 已安装的二进制 (~/go/bin)" "$bin_size"; then
                    echo -e "  ${YELLOW}-${NC} 已跳过 Go bin"
                else
                    rm -rf "$bin_dir"/* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 Go bin ($bin_size)" || echo -e "  ${RED}✗${NC} 清理 Go bin 失败"
                    ((cleaned++))
                fi
            else
                rm -rf "$bin_dir"/* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 Go bin ($bin_size)"
                ((cleaned++))
            fi
        fi
    fi

    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的 Go 缓存"
    fi
}

# 清理 VS Code 扩展安装包缓存
cleanup_vscode_extension_cache() {
    echo -e "\n${YELLOW}正在清理 VS Code 扩展安装包缓存...${NC}"
    cleanup_generic "$HOME/Library/Application Support/Code/CachedExtensionVSIXs" "VS Code 扩展安装包缓存"
}

# Electron 类应用的运行时缓存子目录白名单 (均为引擎缓存, 删除后自动重建)
# 注意: macOS 默认大小写不敏感, 只保留 logs 一个条目, 避免重复统计/重复删除
ELECTRON_SAFE_SUBS=("Cache" "CachedData" "CachedExtensions" "CachedExtensionVSIXs" "Code Cache" "GPUCache" "DawnGraphiteCache" "DawnWebGPUCache" "GrShaderCache" "GraphiteDawnCache" "ShaderCache" "logs" "Crashpad")
# IDE 类 (VS Code 系 / Cursor / TRAE 等)
IDE_ELECTRON_APPS=("TRAE SOLO CN" "Trae CN" "Code" "Code - Insiders" "Windsurf" "Cursor" "VSCodium")
# AI 客户端类 (Codex/Comate/ChatGPT/豆包等)
AI_ELECTRON_APPS=("Codex" "cloud-code" "Comate" "CodeBuddy" "chatglm" "ChatGPT" "Doubao")
# 其他常用软件 (办公/输入法/网盘/代理/游戏启动器): 只清运行时缓存子目录, 未安装则自动跳过
MISC_ELECTRON_APPS=("Xmind" "Notion" "Obsidian" "Devin" "Sogou" "com.baidu.BaiduNetdisk-mac" \
    "io.github.clash-verge-rev.clash-verge-rev" "com.metacubex.ClashX.meta" "Surge" "Tailscale" \
    "Steam" "Epic Games" "com.epicgames.EpicGamesLauncher")

# 清理指定 Electron 应用的运行时缓存子目录
# 参数: 标签 IDE/AI 以及应用名列表
cleanup_electron_app_cache_subs() {
    local label="$1"; shift
    local apps=("$@")
    local cleaned=0 app sub d size
    for app in "${apps[@]}"; do
        local app_dir="$HOME/Library/Application Support/$app"
        [[ -d "$app_dir" ]] || continue
        for sub in "${ELECTRON_SAFE_SUBS[@]}"; do
            d="$app_dir/$sub"
            [[ -d "$d" ]] || continue
            size=$(get_dir_size "$d")
            if [[ "$size" == "0KB" || "$size" == "N/A" || "$size" == "0B" ]]; then
                continue
            fi
            if [[ $BATCH_MODE -eq 0 ]]; then
                if ! confirm_action "清理 [$app] 运行时缓存: $sub" "$size"; then
                    echo -e "  ${YELLOW}-${NC} 已跳过 [$app] $sub"
                    continue
                fi
            fi
            # 删除目录内容但保留目录本身 (部分应用要求目录存在)
            if rm -rf "${d:?}/"* 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} 已清理 [$app] $sub ($size)"
                ((cleaned++))
            else
                echo -e "  ${RED}✗${NC} 清理 [$app] $sub 失败"
            fi
        done
    done
    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的 ${label} 运行时缓存"
    fi
}

# 清理 Electron 类 IDE 应用的运行时缓存 (TRAE/Code/Cursor 等)
# 仅清理浏览器引擎运行时缓存子目录 (删除后自动重建, 不含用户数据)
# 绝不触碰: User/ModularData/Local Storage/Session Storage/IndexedDB/Cookies/Preferences/Partitions
cleanup_electron_app_caches() {
    echo -e "\n${YELLOW}正在清理 Electron 类 IDE 应用运行时缓存...${NC}"
    echo -e "  ${BLUE}仅清理运行时缓存 (Cache/CachedData/GPUCache/logs 等), 不触碰会话/配置/登录态${NC}"
    cleanup_electron_app_cache_subs "IDE" "${IDE_ELECTRON_APPS[@]}"
}

# 清理 AI 客户端 (Codex/Comate/ChatGPT/豆包等) 的运行时缓存
cleanup_ai_app_caches() {
    echo -e "\n${YELLOW}正在清理 AI 客户端运行时缓存...${NC}"
    echo -e "  ${BLUE}仅清理引擎缓存/日志, 不触碰会话、模型与登录态${NC}"
    cleanup_electron_app_cache_subs "AI" "${AI_ELECTRON_APPS[@]}"
}

# 清理其他常用软件 (办公/输入法/网盘/代理/游戏启动器) 的运行时缓存
# 仅命中 ELECTRON_SAFE_SUBS 白名单子目录, 配置、字典、节点与存档不受影响
cleanup_misc_app_caches() {
    echo -e "\n${YELLOW}正在清理其他常用软件运行时缓存...${NC}"
    echo -e "  ${BLUE}仅清理 Cache/CachedData/GPUCache/logs 等, 不触碰配置、字典、节点与存档${NC}"
    cleanup_electron_app_cache_subs "其他软件" "${MISC_ELECTRON_APPS[@]}"
}

# 清理豆包 (Doubao) 电脑版缓存与日志
# 安全范围: gecko 引擎缓存 / SDK 日志 / 旧热修复包 / 沙箱运行时 / 旧版本安装文件
# 绝不触碰: Default (用户数据/会话/登录态)
cleanup_doubao_cache() {
    echo -e "\n${YELLOW}正在清理豆包 (Doubao) 缓存与日志...${NC}"
    local app_dir="$HOME/Library/Application Support/Doubao"
    if [[ ! -d "$app_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} 豆包数据目录不存在，跳过"
        return 0
    fi
    local cleaned=0

    # 1. Gecko 浏览器引擎缓存 (删除后自动重建)
    local gecko="$app_dir/gecko_cache"
    if [[ -d "$gecko" ]]; then
        local sz
        sz=$(get_dir_size "$gecko")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理豆包 Gecko 引擎缓存" "$sz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 Gecko 引擎缓存"
        else
            rm -rf "${gecko:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 Gecko 引擎缓存 ($sz)" && ((cleaned++))
        fi
    fi

    # 2. SDK 日志 (sdk_storage/log, 日志可安全删除)
    local sdk_log="$app_dir/sdk_storage/log"
    if [[ -d "$sdk_log" ]]; then
        local lsz
        lsz=$(get_dir_size "$sdk_log")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理豆包 SDK 日志" "$lsz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 SDK 日志"
        else
            rm -rf "${sdk_log:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 SDK 日志 ($lsz)" && ((cleaned++))
        fi
    fi

    # 3. 旧热修复包 (hot_fix, 保留最新版本)
    local hotfix="$app_dir/hot_fix"
    if [[ -d "$hotfix" ]]; then
        local versions=() v
        while IFS= read -r v; do [[ -n "$v" ]] && versions+=("$v"); done < <(ls -1 "$hotfix" 2>/dev/null)
        if [[ ${#versions[@]} -gt 1 ]]; then
            local kept="${versions[${#versions[@]}-1]}"
            for v in "${versions[@]}"; do
                [[ "$v" == "$kept" ]] && continue
                local vsz
                vsz=$(get_dir_size "$hotfix/$v")
                if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "删除旧热修复包 $v" "$vsz"; then
                    continue
                fi
                rm -rf "$hotfix/$v" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理旧热修复包 $v ($vsz)" && ((cleaned++))
            done
            [[ $cleaned -gt 0 ]] && echo -e "  ${BLUE}  保留最新热修复包: $kept${NC}"
        else
            echo -e "  ${YELLOW}-${NC} 无旧热修复包，跳过"
        fi
    fi

    # 4. 沙箱运行时 (sandbox_runtime, 删除后自动重建)
    local sandbox="$app_dir/sandbox_runtime"
    if [[ -d "$sandbox" ]]; then
        local ssz
        ssz=$(get_dir_size "$sandbox")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理豆包沙箱运行时 (将自动重建)" "$ssz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过沙箱运行时"
        else
            rm -rf "${sandbox:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理沙箱运行时 ($ssz)" && ((cleaned++))
        fi
    fi

    # 5. 旧版本安装文件 (installed_versions, 保留当前版本)
    local iv="$app_dir/installed_versions"
    if [[ -d "$iv" ]]; then
        local ivs=() ivd
        while IFS= read -r ivd; do [[ -n "$ivd" ]] && ivs+=("$ivd"); done < <(ls -1 "$iv" 2>/dev/null)
        if [[ ${#ivs[@]} -gt 1 ]]; then
            local iv_kept="${ivs[${#ivs[@]}-1]}"
            for ivd in "${ivs[@]}"; do
                [[ "$ivd" == "$iv_kept" ]] && continue
                local vsz2
                vsz2=$(get_dir_size "$iv/$ivd")
                if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "删除豆包旧版本 $ivd" "$vsz2"; then
                    continue
                fi
                rm -rf "$iv/$ivd" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理旧版本 $ivd ($vsz2)" && ((cleaned++))
            done
            [[ $cleaned -gt 0 ]] && echo -e "  ${BLUE}  保留当前版本: $iv_kept${NC}"
        else
            echo -e "  ${YELLOW}-${NC} 无旧版本安装文件，跳过"
        fi
    fi

    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的豆包缓存"
    fi
}

# 清理 Chrome 应用数据目录内的缓存 (组件/AI 模型/Service Worker 缓存)
# 安全范围: component_crx_cache / screen_ai / optimization_guide_model_store /
#           Default 下 Service Worker 缓存 / WasmTtsEngine / GPUCache 等引擎缓存
# 绝不触碰: 书签/历史/密码/扩展配置/登录态 (Default 下除上述目录外均保留)
cleanup_chrome_appdata_cache() {
    echo -e "\n${YELLOW}正在清理 Chrome 应用数据缓存...${NC}"
    local chrome_dir="$HOME/Library/Application Support/Google/Chrome"
    if [[ ! -d "$chrome_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} Chrome 数据目录不存在，跳过"
        return 0
    fi

    # 检查 Chrome 是否在运行（运行时清理 Service Worker 可能引发异常）
    local chrome_running=false
    if pgrep -x "Google Chrome" >/dev/null 2>&1 || pgrep -f "Google Chrome Helper" >/dev/null 2>&1; then
        chrome_running=true
        echo -e "  ${YELLOW}提示: Chrome 正在运行，Service Worker 缓存将跳过（其余项仍可清理）${NC}"
    fi

    local cleaned=0
    # 1. 组件缓存 (component_crx_cache) — 自动重新下载
    local comp="$chrome_dir/component_crx_cache"
    if [[ -d "$comp" ]]; then
        local csz
        csz=$(get_dir_size "$comp")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 Chrome 组件缓存" "$csz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过组件缓存"
        else
            rm -rf "${comp:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理组件缓存 ($csz)" && ((cleaned++))
        fi
    fi

    # 2. screen_ai (AI 屏幕理解模型缓存) — 自动重新下载
    local sai="$chrome_dir/screen_ai"
    if [[ -d "$sai" ]]; then
        local ssz
        ssz=$(get_dir_size "$sai")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 Chrome screen_ai 模型缓存" "$ssz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 screen_ai"
        else
            rm -rf "${sai:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 screen_ai 模型缓存 ($ssz)" && ((cleaned++))
        fi
    fi

    # 3. optimization_guide_model_store (优化指南模型) — 自动重新下载
    for mstore in "$chrome_dir/optimization_guide_model_store" "$chrome_dir/Default/optimization_guide_model_store"; do
        if [[ -d "$mstore" ]]; then
            local msz
            msz=$(get_dir_size "$mstore")
            if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 Chrome 优化模型缓存" "$msz"; then
                continue
            fi
            rm -rf "${mstore:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理优化模型缓存 ($msz)" && ((cleaned++))
        fi
    done

    # 4. WasmTtsEngine (TTS 引擎缓存)
    local tts="$chrome_dir/WasmTtsEngine"
    if [[ -d "$tts" ]]; then
        local tsz
        tsz=$(get_dir_size "$tts")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 Chrome TTS 引擎缓存" "$tsz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 TTS 引擎缓存"
        else
            rm -rf "${tts:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 TTS 引擎缓存 ($tsz)" && ((cleaned++))
        fi
    fi

    # 5. 各 Profile 下的引擎缓存 (GPUCache/ShaderCache 等)
    local profiles=("Default" "Profile 2" "Profile 3" "Taobao")
    local engine_subs=("GPUCache" "GrShaderCache" "DawnGraphiteCache" "DawnWebGPUCache" "ShaderCache" "GraphiteDawnCache")
    for prof in "${profiles[@]}"; do
        local pdir="$chrome_dir/$prof"
        [[ -d "$pdir" ]] || continue
        for sub in "${engine_subs[@]}"; do
            local ed="$pdir/$sub"
            [[ -d "$ed" ]] || continue
            local esz
            esz=$(get_dir_size "$ed")
            if [[ "$esz" == "0KB" || "$esz" == "N/A" ]]; then
                continue
            fi
            if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 [$prof] $sub" "$esz"; then
                continue
            fi
            rm -rf "${ed:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 [$prof] $sub ($esz)" && ((cleaned++))
        done
    done

    # 6. Service Worker 缓存 (站点缓存, 重新访问自动重建; Chrome 运行时跳过)
    if [[ "$chrome_running" == false ]]; then
        local sw_root="$chrome_dir/Default/Service Worker/CacheStorage"
        if [[ -d "$sw_root" ]]; then
            local wsz
            wsz=$(get_dir_size "$sw_root")
            if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 Chrome Service Worker 缓存" "$wsz"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 Service Worker 缓存"
            else
                rm -rf "${sw_root:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理 Service Worker 缓存 ($wsz)" && ((cleaned++))
            fi
        fi
    fi

    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的 Chrome 应用数据缓存"
    fi
}

# 浏览器缓存 (Chrome/Edge/Brave/Arc/Vivaldi/Chromium/Opera/Safari/Firefox)
# 只清理缓存与临时副本, 不触碰历史记录/书签/Cookie/登录态
CHROMIUM_ROOT_CACHE_SUBS=("component_crx_cache" "extensions_crx_cache" "optimization_guide_model_store" "screen_ai" "WasmTtsEngine" "ShaderCache" "GrShaderCache" "GraphiteDawnCache" "DawnGraphiteCache" "DawnWebGPUCache")
CHROMIUM_PROFILE_CACHE_SUBS=("Cache" "Code Cache" "GPUCache" "Media Cache" "Service Worker/CacheStorage" "Service Worker/ScriptCache" "DawnGraphiteCache" "DawnWebGPUCache" "GrShaderCache" "ShaderCache")

# 列出 Chromium 系浏览器的 profile 目录
chromium_browser_profiles() {
    local root="$1"
    local profiles=("$root/Default" "$root/Guest Profile" "$root/System Profile")
    shopt -s nullglob
    profiles+=("$root"/Profile*)
    shopt -u nullglob
    printf '%s\n' "${profiles[@]}"
}

# 统计 Chromium 系浏览器缓存 (KB)
chromium_browser_cache_kb() {
    local root="$1" d sub p paths=()
    [[ -d "$root" ]] || { echo 0; return; }
    for sub in "${CHROMIUM_ROOT_CACHE_SUBS[@]}"; do
        d="$root/$sub"; [[ -d "$d" ]] || continue
        paths+=("$d")
    done
    while IFS= read -r p; do
        [[ -n "$p" && -d "$p" ]] || continue
        for sub in "${CHROMIUM_PROFILE_CACHE_SUBS[@]}"; do
            d="$p/$sub"; [[ -d "$d" ]] || continue
            paths+=("$d")
        done
    done < <(chromium_browser_profiles "$root")
    scan_paths_kb "${paths[@]}"
}

# 清理 Chromium 系浏览器缓存
cleanup_chromium_browser_caches() {
    local name="$1" root="$2" d sub p cleaned=0
    [[ -d "$root" ]] || return 0
    echo -e "\n${YELLOW}正在清理 ${name} 缓存...${NC}"
    for sub in "${CHROMIUM_ROOT_CACHE_SUBS[@]}"; do
        d="$root/$sub"; [[ -d "$d" ]] || continue
        clear_dir_contents "$d" "$name/$sub" && ((cleaned++))
    done
    while IFS= read -r p; do
        [[ -n "$p" && -d "$p" ]] || continue
        for sub in "${CHROMIUM_PROFILE_CACHE_SUBS[@]}"; do
            d="$p/$sub"; [[ -d "$d" ]] || continue
            clear_dir_contents "$d" "$name/${p##*/}/$sub" && ((cleaned++))
        done
    done < <(chromium_browser_profiles "$root")
    [[ $cleaned -eq 0 ]] && echo -e "  - 未检测到 ${name} 可清理缓存"
    return 0
}

# Safari / WebKit 缓存目录
safari_cache_dirs() {
    printf '%s\n' \
        "$HOME/Library/Caches/com.apple.Safari" \
        "$HOME/Library/Containers/com.apple.Safari/Data/Library/Caches" \
        "$HOME/Library/Containers/com.apple.Safari/Data/Library/Caches/com.apple.Safari" \
        "$HOME/Library/Caches/com.apple.Safari.SafeBrowsing" \
        "$HOME/Library/Caches/com.apple.WebKit.Networking" \
        "$HOME/Library/Caches/com.apple.WebKit.WebContent"
}

safari_cache_kb() {
    local kb=0 d k
    while IFS= read -r d; do
        [[ -d "$d" ]] || continue
        k=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$k" =~ ^[0-9]+$ ]] && kb=$((kb + k))
    done < <(safari_cache_dirs)
    echo "$kb"
}

cleanup_safari_caches() {
    echo -e "\n${YELLOW}正在清理 Safari / WebKit 缓存...${NC}"
    local d cleaned=0
    while IFS= read -r d; do
        [[ -d "$d" ]] || continue
        clear_dir_contents "$d" "${d/#$HOME/~}" && ((cleaned++))
    done < <(safari_cache_dirs)
    [[ $cleaned -eq 0 ]] && echo -e "  - 未检测到 Safari 可清理缓存"
    return 0
}

# Firefox 缓存目录 (cache2 / startupCache)
firefox_cache_dirs() {
    local p
    shopt -s nullglob
    for p in "$HOME/Library/Caches/Firefox/Profiles"/*; do
        [[ -d "$p" ]] || continue
        printf '%s\n' "$p/cache2" "$p/startupCache"
    done
    for p in "$HOME/Library/Application Support/Firefox/Profiles"/*; do
        [[ -d "$p" ]] || continue
        printf '%s\n' "$p/startupCache"
    done
    shopt -u nullglob
}

firefox_cache_kb() {
    local kb=0 d k
    while IFS= read -r d; do
        [[ -d "$d" ]] || continue
        k=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$k" =~ ^[0-9]+$ ]] && kb=$((kb + k))
    done < <(firefox_cache_dirs)
    echo "$kb"
}

cleanup_firefox_caches() {
    echo -e "\n${YELLOW}正在清理 Firefox 缓存...${NC}"
    local d cleaned=0
    while IFS= read -r d; do
        [[ -d "$d" ]] || continue
        clear_dir_contents "$d" "${d/#$HOME/~}" && ((cleaned++))
    done < <(firefox_cache_dirs)
    [[ $cleaned -eq 0 ]] && echo -e "  - 未检测到 Firefox 可清理缓存"
    return 0
}

# 浏览器统一入口
cleanup_browsers() {
    echo -e "\n${YELLOW}正在清理浏览器缓存...${NC}"
    echo -e "  ${BLUE}只清缓存/临时副本, 不触碰历史、书签、Cookie 与登录态${NC}"
    cleanup_chromium_browser_caches "Chrome" "$HOME/Library/Application Support/Google/Chrome"
    cleanup_chromium_browser_caches "Edge" "$HOME/Library/Application Support/Microsoft Edge"
    cleanup_chromium_browser_caches "Brave" "$HOME/Library/Application Support/BraveSoftware/Brave-Browser"
    cleanup_chromium_browser_caches "Arc" "$HOME/Library/Application Support/Arc/User Data"
    cleanup_chromium_browser_caches "Vivaldi" "$HOME/Library/Application Support/Vivaldi"
    cleanup_chromium_browser_caches "Chromium" "$HOME/Library/Application Support/Chromium"
    cleanup_chromium_browser_caches "Opera" "$HOME/Library/Application Support/com.operasoftware.Opera"
    # bb-browser 各配置目录本质是 Chromium profile，只清缓存副本
    cleanup_chromium_browser_caches "BB-Browser" "$HOME/.bb-browser/browser/user-data"
    cleanup_chromium_browser_caches "BB-Browser(clean)" "$HOME/.bb-browser/clean-profile"
    cleanup_chromium_browser_caches "BB-Browser(chrome)" "$HOME/.bb-browser/chrome-data"
    cleanup_chromium_browser_caches "BB-Browser(dingtalk)" "$HOME/.bb-browser/dingtalk-profile"
    cleanup_firefox_caches
    cleanup_safari_caches
    cleanup_chrome_code_sign_clones
}

# 办公 / 协作软件缓存 (规则见 OFFICE_* 配置)

# 路径是否属于受保护的用户数据 (聊天记录/文档/图片视频/备份)
is_protected_data_path() {
    local p="$1" pat
    for pat in "${PROTECTED_DATA_PATTERNS[@]}"; do
        [[ "$p" == *"$pat"* ]] && return 0
    done
    return 1
}

# 解析办公缓存规则: 名称::路径::确认::说明
parse_office_rule() {
    local rest
    OFF_LABEL="${1%%::*}"
    rest="${1#*::}"
    OFF_PATH="${rest%%::*}"
    rest="${rest#*::}"
    OFF_CONFIRM="${rest%%::*}"
    OFF_NOTE="${rest#*::}"
}

# 通用 Electron 办公软件缓存
cleanup_office_electron_roots() {
    local root sub d upd
    for root in "${OFFICE_ELECTRON_ROOTS[@]}"; do
        [[ -d "$root" ]] || continue
        for sub in "${OFFICE_ELECTRON_SUBS[@]}"; do
            d="$root/$sub"
            [[ -d "$d" ]] || continue
            is_protected_data_path "$d" && continue
            clear_dir_contents "$d" "${d/#$HOME/~}"
        done
        # 自动更新包通常位于二级目录 (如 Xmind/vana/auto-updater)
        while IFS= read -r upd; do
            [[ -n "$upd" && -d "$upd" ]] || continue
            is_protected_data_path "$upd" && continue
            clear_dir_contents "$upd" "${upd/#$HOME/~}"
        done < <(find "$root" -maxdepth 2 -type d -name "auto-updater" 2>/dev/null)
    done
}

# 办公/协作软件统一入口
cleanup_office_apps() {
    echo -e "\n${YELLOW}正在清理办公与协作软件缓存...${NC}"
    echo -e "  ${BLUE}只清可重建缓存, 不触碰文档、聊天记录、图片视频与备份${NC}"
    cleanup_office_electron_roots

    local rule label path confirm note any=0
    for rule in "${OFFICE_CACHE_RULES[@]}"; do
        parse_office_rule "$rule"
        label="$OFF_LABEL"; path="$OFF_PATH"; confirm="$OFF_CONFIRM"; note="$OFF_NOTE"
        [[ -d "$path" ]] || continue
        if is_protected_data_path "$path"; then
            echo -e "  ${YELLOW}-${NC} 跳过受保护路径: ${path/#$HOME/~}"
            continue
        fi
        any=1
        local kb size
        kb=$(du -sk "$path" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        size=$(format_size_kb "$kb")
        echo -e "\n  ${YELLOW}${label}${NC} (${size})"
        [[ -n "$note" ]] && echo -e "    ${BLUE}${note}${NC}"
        if [[ "$confirm" == "1" ]]; then
            if [[ ! -t 0 ]]; then
                echo -e "    ${YELLOW}-${NC} 非交互模式，跳过需确认项"
                continue
            fi
            if ! confirm_action "清理 ${label}" "$size"; then
                echo -e "    ${YELLOW}-${NC} 已跳过"
                continue
            fi
        fi
        clear_dir_contents "$path" "$label"
    done
    [[ $any -eq 0 ]] && echo -e "  - 未检测到可清理的办公软件缓存"
    return 0
}

# 通用沙盒容器缓存 (只清 Caches, 不含 Documents/消息库)
cleanup_im_container_caches() {
    local entry bid name cache
    for entry in "${IM_CONTAINER_APPS[@]}"; do
        bid="${entry%%::*}"
        name="${entry#*::}"
        for cache in \
            "$HOME/Library/Containers/$bid/Data/Library/Caches" \
            "$HOME/Library/Caches/$bid"; do
            [[ -d "$cache" ]] || continue
            if is_protected_data_path "$cache"; then
                echo -e "  ${YELLOW}-${NC} 跳过受保护路径: ${cache/#$HOME/~}"
                continue
            fi
            clear_dir_contents "$cache" "$name 缓存"
        done
    done
}

# 即时通讯软件统一入口
# 只清表情/资源缓存与引擎缓存, 绝不触碰聊天记录、图片、视频、文件
cleanup_im_apps() {
    echo -e "\n${YELLOW}正在清理即时通讯软件缓存...${NC}"
    echo -e "  ${BLUE}只清缓存, 绝不触碰聊天记录、图片、视频、文件与账号数据${NC}"
    cleanup_wechat_cache
    cleanup_im_container_caches
    cleanup_electron_app_cache_subs "IM" "${IM_ELECTRON_APPS[@]}"
    return 0
}

# 清理微信 (WeChat) 表情与资源缓存
# 安全范围: Stickers (表情包缓存, 重新发送会重新下载) / MMResourceMgr / 容器 Caches
# 绝不触碰: Data/Documents (聊天记录、图片、视频、文件) / 收藏 / 账号数据
# 注意: 即使文件时间很久, 也不代表用户不需要, 因此聊天数据一律不按时间清理
cleanup_wechat_cache() {
    echo -e "\n${YELLOW}正在清理微信表情与资源缓存...${NC}"
    local wx_root="$HOME/Library/Containers/com.tencent.xinWeChat/Data"
    if [[ ! -d "$wx_root" ]]; then
        echo -e "  ${YELLOW}-${NC} 微信数据目录不存在，跳过"
        return 0
    fi
    local cleaned=0

    # 1. 表情包缓存 (Stickers)
    local stickers=""
    stickers=$(find "$wx_root/Library/Application Support/com.tencent.xinWeChat" -type d -name "Stickers" 2>/dev/null | head -1)
    if [[ -n "$stickers" && -d "$stickers" ]] && ! is_protected_data_path "$stickers"; then
        local sz
        sz=$(get_dir_size "$stickers")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理微信表情缓存" "$sz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过表情缓存"
        else
            rm -rf "${stickers:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理表情缓存 ($sz)" && ((cleaned++))
        fi
    fi

    # 2. 资源管理器缓存 (MMResourceMgr)
    local resmgr=""
    resmgr=$(find "$wx_root/Library/Application Support/com.tencent.xinWeChat" -type d -name "MMResourceMgr" 2>/dev/null | head -1)
    if [[ -n "$resmgr" && -d "$resmgr" ]] && ! is_protected_data_path "$resmgr"; then
        local rsz
        rsz=$(get_dir_size "$resmgr")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理微信资源管理器缓存" "$rsz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过资源管理器缓存"
        else
            rm -rf "${resmgr:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理资源管理器缓存 ($rsz)" && ((cleaned++))
        fi
    fi

    # 3. 微信容器 Caches
    local wx_caches="$wx_root/Library/Caches"
    if [[ -d "$wx_caches" ]] && ! is_protected_data_path "$wx_caches"; then
        local csz
        csz=$(get_dir_size "$wx_caches")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理微信容器缓存" "$csz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过容器缓存"
        else
            rm -rf "${wx_caches:?}/"* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理容器缓存 ($csz)" && ((cleaned++))
        fi
    fi

    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的微信缓存"
    fi
}

# 清理 TRAE AI Agent 沙箱工具链 (谨慎项, 默认不选)
# 说明: ModularData/ai-agent/vm/tools 是 TRAE AI Agent 内置的沙箱工具链
#       (opt/share/npm-global, 约 3GB)。删除后 TRAE 会在下次使用时重新初始化下载,
#       期间 AI Agent 功能暂不可用。不影响编辑器的其他功能。
cleanup_trae_agent_sandbox() {
    echo -e "\n${YELLOW}正在清理 TRAE AI Agent 沙箱工具链...${NC}"
    local tools_dir="$HOME/Library/Application Support/TRAE SOLO CN/ModularData/ai-agent/vm/tools"
    if [[ ! -d "$tools_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} TRAE AI Agent 工具链目录不存在，跳过"
        return 0
    fi
    local sz
    sz=$(get_dir_size "$tools_dir")
    echo -e "  ${YELLOW}警告: 此操作将删除 TRAE AI Agent 的沙箱工具链 ($sz)，${NC}"
    echo -e "  ${YELLOW}      下次使用 AI Agent 时会重新初始化下载 (需联网)。${NC}"
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "删除 TRAE AI Agent 沙箱工具链 (将重新初始化)" "$sz"; then
            echo -e "  ${YELLOW}-${NC} 已跳过"
            return 0
        fi
    fi
    rm -rf "${tools_dir:?}/"* 2>/dev/null
    echo -e "  ${GREEN}✓${NC} 已清理 TRAE AI Agent 沙箱工具链 ($sz)"
    log_action "SUCCESS" "清理 TRAE AI Agent 沙箱工具链: $sz"
}

# 智能清理 Maven 本地仓库（复用 clean-maven.sh，保留活跃依赖，只删超期未用依赖）
cleanup_maven_repo() {
    echo -e "\n${YELLOW}正在智能清理 Maven 本地仓库 (clean-maven.sh)...${NC}"
    local script_path="${BASH_SOURCE[0]}"
    local script_dir
    script_dir=$(cd "$(dirname "$script_path")" && pwd)
    local clean_script="$script_dir/../../java/build-tools/maven/clean-maven.sh"
    if [[ ! -f "$clean_script" ]]; then
        echo -e "  ${RED}✗${NC} 未找到 clean-maven.sh ($clean_script)"
        return 1
    fi
    if [[ $BATCH_MODE -eq 0 ]] && [[ "${CLEANUP_CONFIRMED:-0}" != "1" ]]; then
        if ! confirm_action "执行 Maven 仓库智能清理（保留活跃依赖，删除超期未用依赖）"; then
            echo -e "  ${YELLOW}-${NC} 已跳过"
            return 0
        fi
    fi
    # 完整扫描模式: 逐 pom 跑 mvn dependency:tree 以保护完整依赖树(含传递依赖)，
    # 避免误删仍在用的传递依赖导致构建失败。该子步骤在主流程已整体确认
    # (CLEANUP_CONFIRMED=1) 或批量模式 (--run) 下自动放行。
    if bash "$clean_script" --skip-upgrade --safe --workspace="$HOME/workspace"; then
        echo -e "  ${GREEN}✓${NC} Maven 仓库智能清理完成"
        log_action "SUCCESS" "Maven 仓库智能清理"
    else
        echo -e "  ${RED}✗${NC} Maven 仓库智能清理失败"
        log_action "ERROR" "Maven 仓库智能清理失败"
    fi
}

cleanup_downloads_history() {
    cleanup_downloads
    cleanup_safari_history
}

cleanup_xcode_derived_data() {
    echo -e "\n${YELLOW}正在清理 Xcode 衍生数据及归档...${NC}"
    cleanup_generic "$HOME/Library/Developer/Xcode/DerivedData" "Xcode DerivedData"
    cleanup_generic "$HOME/Library/Developer/Xcode/Archives" "Xcode Archives"
}

# 清理系统诊断数据库 (macOS)
cleanup_system_diagnostics() {
    echo -e "\n${YELLOW}正在清理系统诊断数据库...${NC}"
    local diag_dir="/private/var/db/diagnostics"
    if [[ ! -d "$diag_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} 诊断数据库目录不存在，跳过"
        return
    fi
    ensure_sudo "find \"$diag_dir\" -mindepth 1 -maxdepth 1 -exec rm -rf {} +" || return 1
    local size
    size=$(sudo du -sh "$diag_dir" 2>/dev/null | awk '{print $1}')
    echo -e "  - 系统诊断数据库大小: ${YELLOW}$size${NC}"
    if [[ "$size" == "0KB" || "$size" == "0B" || "$size" == "N/A" || -z "$size" ]]; then
        echo -e "  ${YELLOW}-${NC} 诊断数据库为空，已跳过"
        return
    fi
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "清理系统诊断数据库" "$size"; then
            echo -e "  ${YELLOW}-${NC} 已跳过系统诊断数据库清理"
            return
        fi
    fi
    if sudo find "$diag_dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} 已清理系统诊断数据库"
        log_action "SUCCESS" "清理系统诊断数据库: $size"
    else
        echo -e "  ${RED}✗${NC} 清理系统诊断数据库失败 (可能需要授权 Full Disk Access)"
        log_action "ERROR" "清理系统诊断数据库失败"
    fi
}

# 清理过期备份目录
cleanup_expired_backups() {
    echo -e "\n${YELLOW}正在扫描过期备份目录...${NC}"
    local found=0
    shopt -s nullglob
    for backup_dir in "$HOME"/open-webui.backup.*; do
        if [[ -d "$backup_dir" ]]; then
            local size
            size=$(get_dir_size "$backup_dir")
            echo -e "  - 发现过期备份: $(basename "$backup_dir")，大小: ${YELLOW}$size${NC}"
            found=1
            if [[ $BATCH_MODE -eq 0 ]]; then
                if confirm_action "删除过期备份 $(basename "$backup_dir")" "$size"; then
                    rm -rf "$backup_dir" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已删除" || echo -e "  ${RED}✗${NC} 删除失败"
                else
                    echo -e "  ${YELLOW}-${NC} 已跳过"
                fi
            else
                rm -rf "$backup_dir" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已删除" || echo -e "  ${RED}✗${NC} 删除失败"
            fi
        fi
    done
    shopt -u nullglob
    if [[ $found -eq 0 ]]; then
        echo -e "  - 未检测到过期备份目录"
    fi
}

# 清理 Qoder 缓存 (仅 cache/tmp 与 30 天前的会话历史；保留 .auth 凭证、settings、plugins 和近期会话)
cleanup_qoder_cache() {
    echo -e "\n${YELLOW}正在清理 Qoder 工具缓存...${NC}"
    local qoder_dir="$HOME/.qoder"
    if [[ ! -d "$qoder_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} Qoder 目录不存在，跳过"
        return
    fi
    local size total_kb=0
    for cd in "$qoder_dir/cache" "$qoder_dir/tmp"; do
        [[ -d "$cd" ]] || continue
        local kb
        kb=$(du -sk "$cd" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + kb))
    done
    local old_sessions
    old_sessions=$(find "$qoder_dir/projects" -type f -name '*.jsonl' -mtime +30 2>/dev/null)
    local skb
    skb=$(echo "$old_sessions" | grep -v '^$' | xargs -I{} du -k "{}" 2>/dev/null | awk '{sum+=$1} END {print sum+0}')
    [[ "$skb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + skb))
    size=$(awk -v k="$total_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
    echo -e "  - 可清理大小 (缓存 + 30天前会话历史): ${YELLOW}$size${NC}"
    if [[ "$total_kb" -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 无可清理内容，已跳过"
        return
    fi
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "清理 Qoder 缓存与过期会话历史" "$size"; then
            echo -e "  ${YELLOW}-${NC} 已跳过"
            return
        fi
    fi
    local done_ok=1
    for cd in "$qoder_dir/cache" "$qoder_dir/tmp"; do
        if [[ -d "$cd" ]]; then
            rm -rf "$cd" 2>/dev/null || done_ok=0
        fi
    done
    local s
    while IFS= read -r s; do
        [[ -n "$s" ]] || continue
        [[ -f "$s" ]] || continue
        rm -f "$s" 2>/dev/null || done_ok=0
    done <<< "$old_sessions"
    if [[ $done_ok -eq 1 ]]; then
        echo -e "  ${GREEN}✓${NC} 已清理 Qoder 缓存与过期会话历史"
        log_action "SUCCESS" "清理 Qoder 缓存: $qoder_dir/cache,$qoder_dir/tmp,过期会话历史"
    else
        echo -e "  ${RED}✗${NC} 清理 Qoder 缓存部分失败"
        log_action "ERROR" "清理 Qoder 缓存部分失败: $qoder_dir"
    fi
}

# 清理 GarageBand / Logic 资源库 (macOS 系统级)
cleanup_garageband_logic() {
    echo -e "\n${YELLOW}正在检查音乐创作软件资源库...${NC}"
    local garageband_dir="/Library/Application Support/GarageBand"
    local logic_dir="/Library/Application Support/Logic"
    local found=0
    
    if [[ -d "$garageband_dir" ]]; then
        ensure_sudo || return 1
        local size
        size=$(get_dir_size "$garageband_dir")
        echo -e "  - GarageBand 资源库大小: ${YELLOW}$size${NC}"
        found=1
        if confirm_action "删除 GarageBand 资源库 (如不使用)" "$size"; then
            sudo rm -rf "$garageband_dir" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已删除" || echo -e "  ${RED}✗${NC} 删除失败 (需要管理员权限)"
        else
            echo -e "  ${YELLOW}-${NC} 已跳过"
        fi
    fi
    
    if [[ -d "$logic_dir" ]]; then
        ensure_sudo "rm -rf \"$logic_dir\"" || return 1
        local size
        size=$(get_dir_size "$logic_dir")
        echo -e "  - Logic Pro 资源库大小: ${YELLOW}$size${NC}"
        found=1
        if confirm_action "删除 Logic Pro 资源库 (如不使用)" "$size"; then
            sudo rm -rf "$logic_dir" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已删除" || echo -e "  ${RED}✗${NC} 删除失败 (需要管理员权限)"
        else
            echo -e "  ${YELLOW}-${NC} 已跳过"
        fi
    fi
    
    if [[ $found -eq 0 ]]; then
        echo -e "  - 未检测到 GarageBand 或 Logic Pro 资源库"
    fi
}

# 清理 Xcode CommandLineTools
cleanup_xcode_clt() {
    echo -e "\n${YELLOW}正在检查 Xcode CommandLineTools...${NC}"
    local clt_dir="/Library/Developer/CommandLineTools"
    if [[ ! -d "$clt_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} CommandLineTools 未安装，跳过"
        return
    fi
    ensure_sudo "rm -rf \"$clt_dir\"" || return 1
    local size
    size=$(get_dir_size "$clt_dir")
    echo -e "  - CommandLineTools 大小: ${YELLOW}$size${NC}"
    echo -e "  ${YELLOW}注意: 删除后如需使用 git/make/clang 等工具需重新安装${NC}"
    # 危险操作：无论是否批量模式都强制逐项确认
    if ! confirm_action "删除 Xcode CommandLineTools (如不使用)" "$size"; then
        echo -e "  ${YELLOW}-${NC} 已跳过"
        return
    fi
    sudo rm -rf "$clt_dir" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已删除 CommandLineTools" || echo -e "  ${RED}✗${NC} 删除失败 (需要管理员权限)"
}

# 清理壁纸缓存
cleanup_wallpaper_cache() {
    echo -e "\n${YELLOW}正在清理壁纸缓存...${NC}"
    local wallpaper_dir="$HOME/Library/Application Support/com.apple.wallpaper"
    if [[ ! -d "$wallpaper_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} 壁纸缓存目录不存在，跳过"
        return
    fi
    local size
    size=$(get_dir_size "$wallpaper_dir")
    echo -e "  - 壁纸缓存大小: ${YELLOW}$size${NC}"
    if [[ "$size" == "0KB" || "$size" == "N/A" ]]; then
        echo -e "  ${YELLOW}-${NC} 壁纸缓存为空，已跳过"
        return
    fi
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "清理壁纸缓存" "$size"; then
            echo -e "  ${YELLOW}-${NC} 已跳过"
            return
        fi
    fi
    rm -rf "$wallpaper_dir"/* 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已清理壁纸缓存" || echo -e "  ${RED}✗${NC} 清理失败"
}

cleanup_orphan_appdata() {
    # 已卸载应用数据清理策略：
    #   - 交互执行（有 TTY 且非 CLI 模式）：弹出 TUI 勾选列表，用户选择，默认不清理（只删勾选的）
    #   - 非交互执行（--auto/--safe/--run/cron/管道）：默认不清理（跳过），绝不静默删除
    #   - 扫描阶段（scan_component_size 子 shell 设 DISK_CLEAN_SCAN_ONLY=1）：只计算大小，不弹 TUI、不删
    # 用户要求：默认不清理；已卸载可能只是临时卸载，之后会重装
    local min_kb=$(( ${UNINSTALLED_RESIDUE_MIN_MB:-100} * 1024 ))
    local found=0 total_freed=0
    local -a candidates=()
    local app_dir=""
    # 扫描候选（复用逻辑：扫描与执行阶段共用）
    if [[ ! -d "$HOME/Library/Application Support" ]]; then
        # 扫描阶段：无目录则大小为 0
        if [[ "${DISK_CLEAN_SCAN_ONLY:-}" == "1" ]]; then
            SCAN_RESULT_SIZES[0]="0KB"
        else
            echo -e "  ${YELLOW}-${NC} 未找到 Application Support 目录，跳过"
        fi
        return
    fi
    # 预收集已安装 App 的 BundleID（消除扫描时 K×A 次 defaults read）
    local -a _installed_bundle_ids=()
    local _ap _bid
    for _ap in /Applications/*.app /System/Applications/*.app "$HOME"/Applications/*.app; do
        [[ -e "$_ap" ]] || continue
        _bid=$(defaults read "$_ap/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
        [[ -n "$_bid" ]] && _installed_bundle_ids+=("$_bid")
    done

    for app_dir in "$HOME/Library/Application Support/"*; do
        [[ -d "$app_dir" ]] || continue
        local app_name=$(basename "$app_dir")
        # 系统/共享目录黑名单（绝不建议删除）
        case "$app_name" in
            Apple|CloudDocs|Knowledge|MobileSync|CrashReporter|SyncServices|AddressBook|CallHistoryDB|com.apple.*)
                continue ;;
        esac
        # 判断对应 App 是否仍安装：优先精确匹配，再通配（保守：通配需目录名以 app_name 开头）
        local exists=0
        if [[ -d "/Applications/${app_name}.app" || -d "/System/Applications/${app_name}.app" || -d "$HOME/Applications/${app_name}.app" ]]; then
            exists=1
        else
            # 精确匹配失败后，用通配但要求 app_name 是应用名前缀（避免 *Cursor* 误匹配 CursorPro 等）
            local glob_app
            for glob_app in /Applications/"${app_name}"*.app /System/Applications/"${app_name}"*.app "$HOME"/Applications/"${app_name}"*.app; do
                if [[ -d "$glob_app" ]]; then
                    exists=1
                    break
                fi
            done
        fi
        if [[ $exists -eq 0 ]]; then
            # 目录名可能是 bundle id（如 com.metacubex.ClashX.meta），比对预收集的 CFBundleIdentifier
            for bundle_id in "${_installed_bundle_ids[@]}"; do
                [[ -n "$bundle_id" && "$bundle_id" == "$app_name" ]] && { exists=1; break; }
            done
        fi
        [[ $exists -eq 0 ]] || continue
        # 大小阈值：仅处理超过阈值的残留
        local size_kb; size_kb=$(get_dir_size_kb "$app_dir" 2>/dev/null || echo 0)
        [[ $size_kb -ge $min_kb ]] || continue
        candidates+=("$app_dir|$size_kb")
        found=1
    done

    # 扫描阶段（仅测大小，不弹 TUI、不删）
    if [[ "${DISK_CLEAN_SCAN_ONLY:-}" == "1" ]]; then
        if [[ $found -eq 0 ]]; then
            SCAN_RESULT_SIZES[0]="0KB"
        else
            local total_kb=0
            local _e
            for _e in "${candidates[@]}"; do
                total_kb=$(( total_kb + ${_e##*|} ))
            done
            SCAN_RESULT_SIZES[0]=$(format_size_kb "$total_kb")
        fi
        return 0
    fi

    # 非交互执行：默认不清理（跳过）
    if ! custom_rule_is_interactive; then
        echo -e "  ${YELLOW}-${NC} 非交互模式：已卸载应用数据默认不清理（如需清理请交互运行 disk-clean.sh 后选择）"
        return 0
    fi

    echo -e "\n${YELLOW}正在扫描残留的卸载应用数据 (僵尸文件)...${NC}"
    if [[ $found -eq 0 ]]; then
        echo -e "  ${GREEN}未发现明显的大型残留应用数据 (阈值: ${UNINSTALLED_RESIDUE_MIN_MB:-100}MB)${NC}"
        return
    fi
    echo -e "  - 发现 ${YELLOW}${#candidates[@]}${NC} 个已卸载应用的残留数据 (>${UNINSTALLED_RESIDUE_MIN_MB:-100}MB):"
    local entry app_name size_kb human
    for entry in "${candidates[@]}"; do
        app_dir="${entry%%|*}"; size_kb="${entry##*|}"
        human=$(format_size_kb "$size_kb")
        echo -e "    • ${BLUE}$(basename "$app_dir")${NC} (${human})"
        echo -e "      路径: $app_dir"
    done

    # 已卸载应用数据清理：交互式勾选列表 (默认全选)
    # 已在函数开头按 custom_rule_is_interactive 把关，此处必为交互模式
    # 用户要求：默认不清理，且已卸载可能只是临时卸载会再安装
    # 用交互式 TUI 菜单展示候选，方向键↑↓移动、空格勾选/取消、回车执行
    # 复用脚本内置 interactive_tui_menu (scan_result 模式)，默认全选
    SCAN_RESULT_NAMES=()
    SCAN_RESULT_SIZES=()
    local -a cand_paths=() cand_sizes=()
    local idx=0
    for entry in "${candidates[@]}"; do
        app_dir="${entry%%|*}"; size_kb="${entry##*|}"
        SCAN_RESULT_NAMES[$idx]="$(basename "$app_dir")"
        SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$size_kb")
        cand_paths[$idx]="$app_dir"
        cand_sizes[$idx]="$size_kb"
        ((idx++))
    done
    local total_cands=$idx
    SELECTED_ITEMS=()
    for ((idx=0; idx<total_cands; idx++)); do
        SELECTED_ITEMS+=("$idx")
    done

    # 非 TTY（管道/重定向）下 menu 无法交互，直接跳过
    if [[ ! -t 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 非交互终端：已卸载应用数据默认不清理"
        return 0
    fi

    interactive_tui_menu "已卸载应用数据目录（方向键↑↓移动 · 空格勾选/取消 · 回车执行）:" "scan_result"
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 未选择任何已卸载应用数据，已跳过"
        return 0
    fi

    # 只删除用户勾选的项目
    local chosen=0
    for idx in "${SELECTED_ITEMS[@]}"; do
        [[ "$idx" =~ ^[0-9]+$ ]] || continue
        [[ $idx -lt $total_cands ]] || continue
        app_dir="${cand_paths[$idx]}"; size_kb="${cand_sizes[$idx]}"
        if rm -rf "$app_dir" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已删除已卸载应用数据: $(basename "$app_dir") (${size_kb}KB)"
            log_action "SUCCESS" "删除已卸载应用数据: $(basename "$app_dir")"
            total_freed=$(( total_freed + size_kb ))
            ((chosen++))
        else
            echo -e "  ${RED}✗${NC} 删除失败: $(basename "$app_dir")（可能被占用或权限不足）"
            log_action "ERROR" "删除已卸载应用数据失败: $(basename "$app_dir")"
        fi
    done
    echo -e "  ${GREEN}已卸载应用数据清理完成（勾选 ${chosen}/${total_cands} 项），预计释放: ${YELLOW}$(format_size_kb "$total_freed")${NC}"
}

# 按规则清理卸载残留 (APP_RESIDUE_RULES, 见文件顶部)

# 获取当前已安装应用的 BundleID 列表
installed_app_bundle_ids() {
    local app id
    for app in /Applications/*.app /System/Applications/*.app "$HOME"/Applications/*.app; do
        [[ -d "$app" ]] || continue
        id=$(defaults read "$app/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
        [[ -n "$id" ]] && printf '%s\n' "$id"
    done
}

# 判断某个残留条目是否命中规则且对应应用未安装
app_residue_match() {
    local base="$1" path_re="$2" id_re="$3" installed="$4"
    local stem="${base%.plist}"
    stem="${stem%.savedState}"
    if [[ "$base" =~ $path_re || "$stem" =~ $path_re ]]; then
        [[ -d "/Applications/${stem}.app" || -d "$HOME/Applications/${stem}.app" ]] && return 1
        return 0
    fi
    if [[ -n "$id_re" && "$stem" =~ $id_re ]]; then
        printf '%s\n' "$installed" | grep -qxF "$stem" && return 1
        return 0
    fi
    return 1
}

# 列出命中规则的残留条目
app_residue_matches() {
    local path_re="$1" id_re="$2" installed="$3"
    local root entry base
    for root in "${APP_RESIDUE_ROOTS[@]}"; do
        [[ -d "$root" ]] || continue
        while IFS= read -r entry; do
            [[ -n "$entry" ]] || continue
            base="${entry##*/}"
            app_residue_match "$base" "$path_re" "$id_re" "$installed" && printf '%s\n' "$entry"
        done < <(find "$root" -mindepth 1 -maxdepth 1 -print 2>/dev/null)
    done
}

# 某条规则的残留总大小 (KB)
app_residue_rule_kb() {
    local path_re="$1" id_re="$2" installed="$3"
    local entry k kb=0
    while IFS= read -r entry; do
        k=$(du -sk "$entry" 2>/dev/null | cut -f1)
        [[ "$k" =~ ^[0-9]+$ ]] && kb=$((kb + k))
    done < <(app_residue_matches "$path_re" "$id_re" "$installed")
    echo "$kb"
}

# 解析一条残留规则到 RES_* 变量
parse_residue_rule() {
    local rest
    RES_LABEL="${1%%::*}"
    rest="${1#*::}"
    RES_PATH_RE="${rest%%::*}"
    rest="${rest#*::}"
    RES_ID_RE="${rest%%::*}"
    RES_NOTE="${rest#*::}"
}

# Launchpad 数据库路径（当前用户，getconf 优先，TMPDIR 回退）
launchpad_db_path() {
    local db_root tmp
    db_root=$(getconf DARWIN_USER_DIR 2>/dev/null || true)
    if [[ -z "$db_root" ]]; then
        tmp="${TMPDIR%/}"
        if [[ "${tmp##*/}" != "T" || "$tmp" != /private/var/folders/* ]]; then
            echo "[ERROR]  无法安全定位当前用户的 Launchpad 数据目录" >&2
            return 1
        fi
        db_root="${tmp%/*}/0"
    fi
    printf '%s' "${db_root}/com.apple.dock.launchpad/db/db"
}

# 大小写转换（macOS 自带 bash 3.2 不支持 ${var,,}，统一走 tr）
to_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# 当前已安装应用的 BundleID 集合（小写，与 Launchpad 记录大小写无关地比对）
# 扫描范围对齐 Applications / System/Applications / CoreServices / Network / 用户目录，递归 .app
launchpad_installed_bundles() {
    local root app id
    local -a roots=("/Applications" "/System/Applications" "/System/Library/CoreServices" "/Network/Applications" "$HOME/Applications")
    for root in "${roots[@]}"; do
        [[ -d "$root" ]] || continue
        while IFS= read -r app; do
            [[ -d "$app" ]] || continue
            id=$(defaults read "$app/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
            [[ -n "$id" ]] && printf '%s\n' "$(to_lower "$id")"
        done < <(find "$root" -type d -name "*.app" 2>/dev/null)
    done
}

# Spotlight 复核：BundleID 对应的应用是否实际存在于磁盘
# 无法确认（格式非法/mdfind 失败）时保留条目，宁可漏删不可误删
spotlight_exists() {
    local bid="$1"
    # 严格 BundleID 格式校验，防注入；无法确认时保留条目
    [[ "$bid" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
    local results
    if ! results=$(mdfind "kMDItemCFBundleIdentifier == \"${bid}\"cd" 2>/dev/null); then
        return 0
    fi
    [[ -z "$results" ]] && return 1
    local p
    for p in $results; do
        [[ -e "$p" ]] && return 0
    done
    return 1
}

# 校验数据库结构：必需表/列 + 已知删除触发器，防止在异常结构上误操作
launchpad_check_schema() {
    local db="$1" tbl cols need need_list sql
    for tbl in apps items image_cache; do
        cols=$(sqlite3 "$db" "PRAGMA table_info(${tbl})" 2>/dev/null | cut -d'|' -f2)
        case "$tbl" in
            apps) need_list="item_id title bundleid" ;;
            items) need_list="rowid uuid type parent_id ordering" ;;
            image_cache) need_list="item_id" ;;
            *) need_list="" ;;
        esac
        for need in $need_list; do
            if ! grep -qx "$need" <<< "$cols"; then
                echo "[ERROR]  Launchpad 数据库缺少 ${tbl}.${need} 列，停止操作" >&2
                return 1
            fi
        done
    done
    sql=$(sqlite3 "$db" "SELECT sql FROM sqlite_master WHERE type='trigger' AND tbl_name='items' AND name IN ('item_deleted','app_deleted')" 2>/dev/null)
    grep -qi "DELETE FROM apps" <<< "$sql" || { echo "[ERROR]  触发器 item_deleted 内容异常，停止操作" >&2; return 1; }
    grep -qi "DELETE FROM image_cache" <<< "$sql" || { echo "[ERROR]  触发器 app_deleted 内容异常，停止操作" >&2; return 1; }
    return 0
}

# Launchpad 清理（bash 实现，替代 launchpad-clean.py）
# 用法: run_launchpad_cleanup <count|preview|interactive> [--app FILTER] [--all] [--report-file FILE]
run_launchpad_cleanup() {
    local mode="${1:-preview}"
    local app_filter="" app_filter_lc="" select_all=false report_file=""
    shift 2>/dev/null || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --app) app_filter="$2"; app_filter_lc=$(to_lower "$2"); shift 2 ;;
            --all) select_all=true; shift ;;
            --report-file) report_file="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    case "$mode" in
        count|preview|interactive) ;;
        *) echo "[ERROR]  未知模式: ${mode}（count|preview|interactive）" >&2; return 1 ;;
    esac

    # 定位数据库并校验
    local db
    db=$(launchpad_db_path) || return 1
    if [[ -L "$db" || ! -f "$db" || ! -O "$db" ]]; then
        echo "[ERROR]  Launchpad 数据库不存在、权限不足或路径不安全: $db" >&2
        return 1
    fi
    launchpad_check_schema "$db" || return 1

    # 收集已安装应用 BundleID（小写）
    local installed
    installed=$(launchpad_installed_bundles)

    # 查询候选图标（sqlite3 需显式 tab 分隔）
    local raw
    raw=$(sqlite3 -separator $'\t' "$db" "
        SELECT i.rowid,i.uuid,i.type,a.title,a.bundleid
        FROM apps a JOIN items i ON i.rowid=a.item_id
        WHERE i.type=4 ORDER BY a.title,i.rowid;
    " 2>/dev/null) || raw=""

    # 过滤候选：排除 com.apple.* / 已安装 / Spotlight 确认存在；--app 为标题或 BundleID 的精确匹配
    local candidates="" line item_id uuid type title bid bid_lc title_lc
    while IFS=$'\t' read -r item_id uuid type title bid; do
        [[ -z "$title" || -z "$bid" ]] && continue
        bid_lc=$(to_lower "$bid")
        [[ "$bid_lc" == com.apple.* ]] && continue
        if [[ -n "$app_filter" ]]; then
            title_lc=$(to_lower "$title")
            if [[ "$title_lc" != "$app_filter_lc" && "$bid_lc" != "$app_filter_lc" ]]; then
                continue
            fi
        fi
        printf '%s\n' "$installed" | grep -qxF "$bid_lc" && continue
        spotlight_exists "$bid" && continue
        candidates+="${item_id}"$'\t'"${uuid}"$'\t'"${type}"$'\t'"${title}"$'\t'"${bid}"$'\n'
    done <<< "$raw"

    local count
    count=$(printf '%s' "$candidates" | grep -c . || true)

    # 写 report 文件（缺失应用 BundleID，供残留数据清理复用）
    if [[ -n "$report_file" ]]; then
        mkdir -p "$(dirname "$report_file")" 2>/dev/null || true
        printf '%s' "$candidates" | awk -F'\t' '{print $5}' > "$report_file"
    fi

    case "$mode" in
        count) echo "$count"; return 0 ;;
    esac

    if [[ "$count" -eq 0 ]]; then
        echo "发现 0 个疑似缺失应用的 Launchpad 图标"
        return 0
    fi

    echo "发现 $count 个疑似缺失应用的 Launchpad 图标："
    local i=0
    while IFS=$'\t' read -r item_id uuid type title bid; do
        [[ -z "$item_id" ]] && continue
        i=$((i + 1))
        echo "  ${i}) '${title}' (${bid})"
    done <<< "$candidates"

    if [[ "$mode" == "preview" ]]; then
        return 0
    fi

    # 非 TTY 环境只列出不删除
    if [[ ! -t 0 || ! -t 1 ]]; then
        echo "非交互环境：仅列出候选，不删除。"
        return 0
    fi

    # 选择要删除的条目
    local selected="" reply idx l
    if "$select_all"; then
        selected="$candidates"
    else
        echo "请核实应用已卸载；未索引或未挂载磁盘上的应用也可能出现在此列表。"
        printf "输入待删除编号（空格分隔，回车取消）: "
        read -r reply || true
        [[ -z "$reply" ]] && return 0
        local max=$count
        for idx in $reply; do
            if [[ ! "$idx" =~ ^[0-9]+$ || "$idx" -lt 1 || "$idx" -gt "$max" ]]; then
                echo "[ERROR]  无效编号: ${idx}（范围 1-${max}）" >&2
                return 1
            fi
            l=$(printf '%s' "$candidates" | sed -n "${idx}p")
            [[ -n "$l" ]] && selected+="${l}"$'\n'
        done
    fi

    # 显示将删除的图标
    local titles=""
    while IFS=$'\t' read -r item_id uuid type title bid; do
        [[ -z "$title" ]] && continue
        titles+="'${title}', "
    done <<< "$selected"
    titles="${titles%, }"
    echo "将删除图标: ${titles}"

    printf "确认删除这些图标并刷新 Dock? [y/N]: "
    read -r confirm || true
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        return 0
    fi

    # 删除前重新检查安装状态（防扫描期间重装）
    local recheck bidline
    recheck=$(launchpad_installed_bundles)
    while IFS=$'\t' read -r item_id uuid type title bid; do
        [[ -z "$bid" ]] && continue
        if printf '%s\n' "$recheck" | grep -qxF "$(to_lower "$bid")"; then
            echo "[ERROR]  选中应用已存在或无法确认状态，未删除" >&2
            return 1
        fi
    done <<< "$selected"

    # 删除前逐行复核条目未变化（防并发修改）
    local expect item_row
    while IFS=$'\t' read -r item_id uuid type title bid; do
        [[ -z "$item_id" ]] && continue
        expect="${item_id}"$'\t'"${uuid}"$'\t'"${type}"$'\t'"${title}"$'\t'"${bid}"
        item_row=$(sqlite3 -separator $'\t' "$db" "
            SELECT i.rowid,i.uuid,i.type,a.title,a.bundleid
            FROM items i JOIN apps a ON a.item_id=i.rowid WHERE i.rowid=${item_id};
        " 2>/dev/null)
        if [[ "$item_row" != "$expect" ]]; then
            echo "[ERROR]  Launchpad 条目已变化，未删除" >&2
            return 1
        fi
    done <<< "$selected"

    # 备份数据库（独立文件 + quick_check 校验）
    local backup_dir="${HOME}/Library/Application Support/disk-clean/launchpad-backups"
    if [[ -L "$backup_dir" || ! -d "$backup_dir" ]]; then
        mkdir -p "$backup_dir" 2>/dev/null || { echo "[ERROR]  备份目录创建失败" >&2; return 1; }
    fi
    if [[ -L "$backup_dir" || $(stat -f "%Lp" "$backup_dir" 2>/dev/null) != "700" ]]; then
        chmod 700 "$backup_dir" 2>/dev/null || { echo "[ERROR]  备份目录权限设置失败" >&2; return 1; }
    fi
    local backup_path="${backup_dir}/launchpad-$(date +%s).db"
    if ! sqlite3 "$db" ".backup '${backup_path}'" 2>/dev/null; then
        echo "[ERROR]  数据库备份失败" >&2
        return 1
    fi
    chmod 600 "$backup_path" 2>/dev/null || true
    if [[ "$(sqlite3 "$backup_path" "PRAGMA quick_check;" 2>/dev/null)" != "ok" ]]; then
        echo "[ERROR]  数据库备份校验失败" >&2
        rm -f "$backup_path" 2>/dev/null || true
        return 1
    fi
    echo "已备份 Launchpad 数据库: ${backup_path}"

    # 删除条目（单事务）
    local del_sql="BEGIN IMMEDIATE;"
    while IFS=$'\t' read -r item_id uuid type title bid; do
        [[ -z "$item_id" ]] && continue
        del_sql+="DELETE FROM items WHERE rowid=${item_id} AND uuid='${uuid}' AND type=4;"
    done <<< "$selected"
    del_sql+="COMMIT;"
    if ! sqlite3 "$db" "$del_sql" 2>/dev/null; then
        echo "[ERROR]  条目清理失败，事务回滚" >&2
        return 1
    fi

    # 刷新 Dock
    killall -u "$(id -un)" Dock 2>/dev/null || echo "图标已删除；Dock 刷新未完成，请重新登录或手动刷新 Dock。"

    # 复核应用表与缓存表已同步清理（触发器应保证）
    local leftovers item_list=""
    while IFS=$'\t' read -r item_id uuid type title bid; do
        [[ -n "$item_id" ]] && item_list+="${item_id},"
    done <<< "$selected"
    item_list="${item_list%,}"
    leftovers=$(sqlite3 "$db" "
        SELECT (SELECT COUNT(*) FROM apps WHERE item_id IN (${item_list})) +
               (SELECT COUNT(*) FROM image_cache WHERE item_id IN (${item_list}));
    " 2>/dev/null)
    if [[ "$leftovers" != "0" ]]; then
        echo "[WARN]  检测到 ${leftovers} 条关联残留（apps/image_cache），可从备份 ${backup_path} 恢复" >&2
    fi

    local deleted_count
    deleted_count=$(printf '%s' "$selected" | grep -c . || true)
    echo "已删除 ${deleted_count} 个启动器图标（未删除应用及用户数据）。"
    return 0
}

# 为一组「已确认缺失」的 BundleID 清理标准位置残留数据
# 复用 APP_RESIDUE_ROOTS（Application Support/Caches/Logs/Containers/Group Containers/
# HTTPStorages/WebKit），锚定匹配 BundleID 派生名（兼容 .plist/.savedState/group. 前缀）
# 安全边界：仅当应用未安装时才删除；扫描清单已整体确认 (CLEANUP_CONFIRMED=1) 时免二次确认
cleanup_residue_for_missing_apps() {
    local report_file="${CACHE_DIR:-${HOME}/.cache/.disk_cleanup_cache}/launchpad-missing-bids.txt"
    [[ -f "$report_file" ]] || return 0
    local installed bid bid_esc regex root entry stem k kb
    installed=$(installed_app_bundle_ids)
    local total=0 cleaned=0
    while IFS= read -r bid; do
        [[ -n "$bid" ]] || continue
        [[ "$bid" == com.apple.* ]] && continue
        # 防御：扫描期间被重新安装的应用直接跳过
        printf '%s\n' "$installed" | grep -qxF "$bid" && continue
        bid_esc="${bid//./\\.}"
        regex="^(${bid_esc}|group\\.${bid_esc})"
        local matches=()
        for root in "${APP_RESIDUE_ROOTS[@]}"; do
            [[ -d "$root" ]] || continue
            while IFS= read -r entry; do
                [[ -n "$entry" ]] || continue
                stem="${entry##*/}"
                stem="${stem%.plist}"
                stem="${stem%.savedState}"
                [[ "$stem" =~ $regex ]] && matches+=("$entry")
            done < <(find "$root" -mindepth 1 -maxdepth 1 -print 2>/dev/null)
        done
        [[ ${#matches[@]} -eq 0 ]] && continue
        kb=0
        for entry in "${matches[@]}"; do
            k=$(du -sk "$entry" 2>/dev/null | cut -f1)
            [[ "$k" =~ ^[0-9]+$ ]] && kb=$((kb + k))
        done
        echo -e "  - ${bid}: 发现 ${#matches[@]} 项残留 ($(format_size_kb "$kb"))"
        for entry in "${matches[@]}"; do
            echo -e "    • ${entry/#$HOME/~}"
        done
        if [[ "${CLEANUP_CONFIRMED:-0}" != "1" ]] && [[ -t 0 ]] && ! confirm_action "删除 ${bid} 残留" "$(format_size_kb "$kb")"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 ${bid}"
            continue
        fi
        local deleted=0 dock_removed=0
        for entry in "${matches[@]}"; do
            rm -rf -- "$entry" 2>/dev/null && deleted=$((deleted + 1))
        done
        # 同步从 Dock 移除残留图标
        remove_from_dock "^${bid_esc}$" && dock_removed=1
        echo -e "  ${GREEN}✓${NC} ${bid}: 已删除 ${deleted}/${#matches[@]} 项残留"
        [[ "$dock_removed" -eq 1 ]] && echo -e "  ${GREEN}✓${NC} 已从 Dock 移除 ${bid} 图标"
        total=$((total + deleted))
        cleaned=$((cleaned + 1))
    done < "$report_file"
    [[ $cleaned -gt 0 ]] && echo -e "  ${GREEN}残留数据清理完成: ${cleaned} 个应用, 共 ${total} 项${NC}"
    rm -f "$report_file" 2>/dev/null || true
    return 0
}

cleanup_launchpad_entries() {
    if [[ "${DRY_RUN:-0}" -eq 1 ]]; then
        run_launchpad_cleanup preview
        return 0
    fi
    # report 文件与 cleanup_residue_for_missing_apps 共用默认路径，图标清理后据此清残留
    local report_file="${CACHE_DIR:-${HOME}/.cache/.disk_cleanup_cache}/launchpad-missing-bids.txt"
    mkdir -p "$(dirname "$report_file")" 2>/dev/null || true
    run_launchpad_cleanup interactive --report-file "$report_file"
    # 图标清理后，同步清理这些缺失应用在标准位置的残留数据 + Dock 图标
    cleanup_residue_for_missing_apps
}

# 从 Dock 中移除指定 BundleID 的应用图标。
# Launchpad 数据库由独立菜单项处理，禁止自动重置其他图标布局。
remove_from_dock() {
    local id_re="$1"
    local dock_removed=0
    [[ -n "$id_re" ]] || return 1

    # 1. Dock persistent-apps
    local dock_plist="$HOME/Library/Preferences/com.apple.dock.plist"
    if [[ -f "$dock_plist" ]]; then
        local buddy="/usr/libexec/PlistBuddy"
        if [[ -x "$buddy" ]]; then
            local count idx bid
            count=$("$buddy" -c "Print :persistent-apps:" "$dock_plist" 2>/dev/null | grep -c Dict || echo 0)
            for ((idx = count - 1; idx >= 0; idx--)); do
                bid=$("$buddy" -c "Print :persistent-apps:$idx:tile-data:bundle-identifier:" "$dock_plist" 2>/dev/null)
                if [[ -n "$bid" && "$bid" =~ $id_re ]]; then
                    "$buddy" -c "Delete :persistent-apps:$idx" "$dock_plist" 2>/dev/null && dock_removed=1
                fi
            done
        fi
    fi

    [[ "$dock_removed" -eq 1 ]] || return 1
    killall -u "$(id -un)" Dock 2>/dev/null || true
    return 0
}

# 按规则清理已卸载应用的残留
# 只匹配标准 macOS 位置, 且仅当对应应用未安装时才删除
cleanup_app_residue() {
    [[ "$OS_TYPE" == "macOS" ]] || return 0
    echo -e "\n${YELLOW}正在按规则清理已卸载应用的残留...${NC}"
    if [[ ${#APP_RESIDUE_RULES[@]} -eq 0 ]]; then
        echo -e "  - 未配置残留清理规则"
        return 0
    fi
    local installed
    installed=$(installed_app_bundle_ids)
    local rule label path_re id_re note entry
    for rule in "${APP_RESIDUE_RULES[@]}"; do
        parse_residue_rule "$rule"
        label="$RES_LABEL"; path_re="$RES_PATH_RE"; id_re="$RES_ID_RE"; note="$RES_NOTE"
        local matches=()
        while IFS= read -r entry; do
            [[ -n "$entry" ]] && matches+=("$entry")
        done < <(app_residue_matches "$path_re" "$id_re" "$installed")
        if [[ ${#matches[@]} -eq 0 ]]; then
            echo -e "  ${YELLOW}-${NC} ${label}: 未发现残留"
            continue
        fi
        local total_kb total_entry
        total_kb=$(app_residue_rule_kb "$path_re" "$id_re" "$installed")
        total_entry=$(format_size_kb "$total_kb")
        echo -e "  - ${label}: 发现 ${#matches[@]} 项残留 (${total_entry})"
        [[ -n "$note" ]] && echo -e "    ${BLUE}${note}${NC}"
        for entry in "${matches[@]}"; do
            echo -e "    • ${entry/#$HOME/~}"
        done
        if [[ -t 0 ]] && ! confirm_action "删除 ${label} 残留" "$total_entry"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 ${label}"
            continue
        fi
        local deleted=0
        for entry in "${matches[@]}"; do
            rm -rf -- "$entry" 2>/dev/null && deleted=$((deleted + 1))
        done
        # 同步从 Dock 移除图标
        local dock_removed=0
        remove_from_dock "$id_re" && dock_removed=1
        echo -e "  ${GREEN}✓${NC} ${label}: 已删除 ${deleted}/${#matches[@]} 项"
        [[ "$dock_removed" -eq 1 ]] && echo -e "  ${GREEN}✓${NC} 已从 Dock 移除 ${label} 图标"
        log_action "SUCCESS" "清理卸载残留 ${label}: ${deleted} 项 (${total_entry})"
    done
}

# 清理审计日志 (/private/var/audit)
cleanup_audit_logs() {
    echo -e "\n${YELLOW}正在清理审计日志 (${BLUE}/private/var/audit${NC})...${NC}"
    local audit_dir="/private/var/audit"
    if [[ ! -d "$audit_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} 审计日志目录不存在，跳过"
        return
    fi
    ensure_sudo "find \"$audit_dir\" -name '[0-9]*' -not -name '*.not_terminated' -delete" || return 1
    local size_before size_after count
    size_before=$(sudo du -sh "$audit_dir" 2>/dev/null | awk '{print $1}')
    count=$(sudo find "$audit_dir" -name "[0-9]*" -not -name "*.not_terminated" 2>/dev/null | wc -l)
    echo -e "  - 审计日志大小: ${YELLOW}${size_before}${NC}，文件数: $count"
    if [[ $count -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 无可清理的审计日志，已跳过"
        return
    fi
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "清理审计日志" "$size_before"; then
            echo -e "  ${YELLOW}-${NC} 已跳过审计日志清理"
            return
        fi
    fi
    if sudo find "$audit_dir" -name "[0-9]*" -not -name "*.not_terminated" -delete 2>/dev/null; then
        size_after=$(sudo du -sh "$audit_dir" 2>/dev/null | awk '{print $1}')
        echo -e "  ${GREEN}✓${NC} 已清理审计日志: ${size_before} → ${size_after}"
        log_action "SUCCESS" "清理审计日志: ${size_before} → ${size_after}"
    else
        echo -e "  ${RED}✗${NC} 清理审计日志失败 (可能需要管理员权限)"
        log_action "ERROR" "清理审计日志失败"
    fi
}


# 清理 Hermes 数据: 缓存/git 历史/pm 暂存残留/移走备份/过期配置备份/大日志截断
# 全部为可重建产物; 用户配置 (config.yaml/auth.json/skills/gateway) 不在清理范围
cleanup_hermes_cache() {
    echo -e "\n${YELLOW}正在清理 Hermes 缓存与 git 历史...${NC}"
    local cleaned=0 t size
    local -a targets=(
        "$HOME/.hermes/cache"
        # pm 工具暂存残留: 中断/失败安装留下的 staging/fetch/锁, 健康安装会自动清理
        "$HOME/.hermes/tools/.staging-"* "$HOME/.hermes/tools/fetch-"* "$HOME/.hermes/tools/.install.lock"
        # update 失败时移走的旧安装目录 (wrapper 成功路径已自动清理, 失败保留的可清)
        "$HOME/.hermes/hermes-agent.bak."* "$HOME/.hermes/hermes-agent.failed-"*
    )
    for t in "${targets[@]}"; do
        [[ -e "$t" ]] || continue
        size=$(get_dir_size "$t")
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "清理 Hermes 数据: ${t#$HOME/}" "$size"; then
                echo -e "  ${YELLOW}-${NC} 已跳过 ${t#$HOME/}"
                continue
            fi
        fi
        if rm -rf "$t" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 ${t#$HOME/} ($size)"
            log_action "SUCCESS" "清理 Hermes 数据: $t"
            ((cleaned++))
        else
            echo -e "  ${RED}✗${NC} 清理 ${t#$HOME/} 失败 (可能被占用)"
            log_action "ERROR" "清理 Hermes 数据失败: $t"
        fi
    done

    # 机器生成的配置备份 (30 天前); 人工命名的 .bak* 一律保留
    local b btime
    for b in "$HOME/.hermes/config.yaml.backup."*; do
        [[ -f "$b" ]] || continue
        btime=$(stat_mtime "$b")
        [[ "$btime" =~ ^[0-9]+$ ]] || continue
        if (( $(get_timestamp) - btime > 2592000 )); then
            size=$(du -sh "$b" 2>/dev/null | cut -f1)
            if [[ $BATCH_MODE -eq 0 ]]; then
                if ! confirm_action "清理 Hermes 过期配置备份: ${b#$HOME/}" "$size"; then
                    continue
                fi
            fi
            if rm -f "$b" 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} 已清理 ${b#$HOME/} ($size)"
                ((cleaned++))
            fi
        fi
    done

    # 大日志截断 (>10M, 保留文件与 inode, hermes 继续写入无感知)
    local f
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        size=$(du -sh "$f" 2>/dev/null | cut -f1)
        if [[ $BATCH_MODE -eq 0 ]]; then
            if ! confirm_action "截断 Hermes 大日志: ${f#$HOME/}" "$size"; then
                continue
            fi
        fi
        if : > "$f" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已截断 ${f#$HOME/} ($size → 0)"
            ((cleaned++))
        fi
    done < <(find "$HOME/.hermes/logs" -maxdepth 1 -type f -name '*.log' -size +10M 2>/dev/null)

    if [[ $cleaned -eq 0 ]]; then
        echo -e "  - 未检测到可清理的 Hermes 缓存/git 历史/暂存残留"
    fi
}

# 清理 Hermes 中断/失败安装残留 + 可重建依赖缓存。
# 明确排除 ~/.hermes/hermes-agent、sessions、config.yaml 和 auth.json。
cleanup_hermes_install_residue() {
    echo -e "\n${YELLOW}正在清理 Hermes 失败安装残留与依赖缓存...${NC}"
    local d size cleaned=0 uv_dir brew_dir
    shopt -s nullglob
    for d in "$HOME/.hermes"/hermes-agent.failed-*; do
        [[ -d "$d" && "$d" != "$HOME/.hermes/hermes-agent" ]] || continue
        size=$(get_dir_size "$d")
        if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理失败安装残留: ${d#$HOME/}" "$size"; then
            continue
        fi
        if rm -rf -- "$d" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 ${d#$HOME/} ($size)"
            ((cleaned++))
        else
            echo -e "  ${RED}✗${NC} 清理失败: ${d#$HOME/}"
        fi
    done
    shopt -u nullglob

    uv_dir="$HOME/.cache/uv"
    if [[ -d "$uv_dir" ]]; then
        size=$(get_dir_size "$uv_dir")
        if [[ "$size" != "0KB" && "$size" != "N/A" ]]; then
            if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 uv 缓存" "$size"; then
                :
            elif command -v uv >/dev/null 2>&1 && uv cache clean >/dev/null 2>&1; then
                echo -e "  ${GREEN}✓${NC} 已清理 uv 缓存 ($size)"
                ((cleaned++))
            elif find "$uv_dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} 已清理 uv 缓存 ($size)"
                ((cleaned++))
            else
                echo -e "  ${RED}✗${NC} 清理 uv 缓存失败"
            fi
        fi
    fi

    # Homebrew cleanup 只处理 Homebrew 自己的缓存/旧下载，不触碰已安装软件。
    if command -v brew >/dev/null 2>&1; then
        brew_dir=$(brew --cache 2>/dev/null || true)
        if [[ -n "$brew_dir" && -d "$brew_dir" ]]; then
            size=$(get_dir_size "$brew_dir")
            if [[ "$size" != "0KB" && "$size" != "N/A" ]]; then
                if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 Homebrew 缓存" "$size"; then
                    :
                elif brew cleanup --prune=all -s >/dev/null 2>&1; then
                    echo -e "  ${GREEN}✓${NC} 已清理 Homebrew 缓存 ($size)"
                    ((cleaned++))
                else
                    echo -e "  ${YELLOW}⚠${NC} Homebrew 清理失败，已跳过"
                fi
            fi
        fi
    fi
    (( cleaned == 0 )) && echo -e "  - 未发现可清理的 Hermes 安装残留或依赖缓存"
}

# ---- Hermes gateway (launchd 守护进程) 生命周期 ----
# gateway 由 ~/Library/LaunchAgents/ai.hermes.gateway.plist 管理，是后台服务而非交互会话;
# 交互式 agent 会话 (TUI) 在跑时必须整体跳过相关清理; 仅 gateway 守护在跑时
# 可执行 停止→清理→重启 周期, 让 pm 工具/依赖/安装目录等大型项真正清得掉。
# Hermes 安装前的定向空间回收：只清理可重建的开发缓存，不碰应用数据、
# Hermes 会话/配置/凭据，也不删除当前 Hermes 安装目录。
cleanup_hermes_install_prep() {
    echo -e "\n${YELLOW}正在为 Hermes 安装回收可重建缓存空间...${NC}"
    cleanup_hermes_install_residue
    cleanup_dot_cache_dev
    cleanup_build_tool_caches
    cleanup_trash_dev_caches
}

hermes_gateway_running() {
    launchctl list 2>/dev/null | awk -v l="ai.hermes.gateway" '$1 != "-" && $3 == l { found = 1 } END { exit found ? 0 : 1 }'
}

# 交互式 Hermes 会话是否在跑 (排除 gateway/监督器等已知后台角色)
hermes_interactive_running() {
    local pid cmd
    while read -r pid; do
        [[ -n "$pid" ]] || continue
        cmd=$(ps -o command= -p "$pid" 2>/dev/null) || continue
        case "$cmd" in
            *gateway*|*mcp_death_supervisor*|*stderr_timestamp*) continue ;;
        esac
        return 0
    done < <(pgrep -f "hermes" 2>/dev/null)
    return 1
}

# hermes 进程是否占用 (交互会话 或 gateway 守护): 占用则相关大型项应跳过
hermes_busy() {
    hermes_interactive_running && return 0
    hermes_gateway_running && return 0
    return 1
}

hermes_gateway_stop() {
    launchctl bootout "gui/$(id -u)/ai.hermes.gateway" 2>/dev/null || return 1
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        hermes_gateway_running || return 0
        sleep 1
    done
    return 1
}

hermes_gateway_start() {
    launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/ai.hermes.gateway.plist" 2>/dev/null || \
        launchctl load "$HOME/Library/LaunchAgents/ai.hermes.gateway.plist" 2>/dev/null
}

# 清理 Hermes pm 工具缓存 (版本化工具目录, hermes pm install 可重新下载)
# 仅交互确认路径调用; hermes 进程运行时整体跳过, 避免破坏活动会话
cleanup_hermes_tools() {
    if hermes_busy; then
        echo -e "  ${YELLOW}⏭${NC} Hermes 正在运行，跳过 pm 工具缓存清理"
        return 0
    fi
    echo -e "\n${YELLOW}正在清理 Hermes pm 工具缓存...${NC}"
    local cleaned=0 kb d
    while IFS= read -r -d '' d; do
        kb=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        [[ "$kb" -eq 0 ]] && continue
        if rm -rf "${d:?}" 2>/dev/null; then
            ((cleaned++))
            echo -e "  ${GREEN}✓${NC} 已清理 ${d/#$HOME/~} ($(format_size_kb "$kb"))"
        else
            echo -e "  ${RED}✗${NC} 清理失败: ${d/#$HOME/~}"
        fi
    done < <(find "$HOME/.hermes/tools" -maxdepth 1 -mindepth 1 -type d -not -name '.*' -print0 2>/dev/null)
    (( cleaned == 0 )) && echo -e "  - 无可清理的 pm 工具缓存"
    return 0
}

# 清理系统临时目录残留 (/private/var/folders 中 7 天前的临时文件, 需 sudo)
cleanup_var_folders_tmp() {
    echo -e "\n${YELLOW}正在清理系统临时目录残留 (/private/var/folders, 7天前)...${NC}"
    if [[ ! -d "/private/var/folders" ]]; then
        echo -e "  ${YELLOW}-${NC} 目录不存在，跳过"
        return 0
    fi
    local size_before size_after count
    size_before=$(sudo du -sh /private/var/folders 2>/dev/null | awk '{print $1}')
    count=$(sudo find /private/var/folders -type f -mtime +7 2>/dev/null | wc -l | tr -d ' ')
    echo -e "  - 临时目录当前大小: ${YELLOW}${size_before}${NC}，7天前的文件数: $count"
    if [[ "$count" -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 无可清理的过期临时文件，已跳过"
        return 0
    fi
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "删除 7 天前的系统临时文件 (需要管理员权限)" "$size_before"; then
            echo -e "  ${YELLOW}-${NC} 已跳过"
            return 0
        fi
    fi
    ensure_sudo "find /private/var/folders -type f -mtime +7 -delete" || return 1
    size_after=$(sudo du -sh /private/var/folders 2>/dev/null | awk '{print $1}')
    echo -e "  ${GREEN}✓${NC} 已清理系统临时文件: ${size_before} → ${size_after}"
    log_action "SUCCESS" "清理系统临时文件: ${size_before} → ${size_after}"
}

# 清理 Eclipse P2 残留 (~/.p2 插件池/仓库, 需确认不使用 Eclipse/Java IDE)
cleanup_eclipse_p2() {
    echo -e "\n${YELLOW}正在扫描 Eclipse P2 残留数据...${NC}"
    local p2="$HOME/.p2"
    [[ -d "$p2" ]] || { echo -e "  - 未发现 ~/.p2 (Eclipse 已卸载或无残留)"; return 0; }
    local size
    size=$(get_dir_size "$p2")
    echo -e "  - 检测到 Eclipse P2 数据: ${BLUE}~/.p2${NC} ($size)"
    echo -e "    说明: Eclipse IDE 插件池/仓库缓存，删除后 Eclipse 需要重新安装插件"
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "删除整个 ~/.p2" "$size"; then
            echo -e "  ${YELLOW}-${NC} 已跳过"
            return 0
        fi
    fi
    if rm -rf "$p2" 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} 已删除 ~/.p2 ($size)"
        log_action "SUCCESS" "删除 Eclipse P2 残留: $p2"
    else
        echo -e "  ${RED}✗${NC} 删除 ~/.p2 失败"
        log_action "ERROR" "删除 Eclipse P2 残留失败: $p2"
    fi
}

# 清理 Codex 历史会话 (删除 30 天前的 session 目录, 不可恢复)
cleanup_codex_sessions() {
    echo -e "\n${YELLOW}正在清理 Codex 历史会话 (30天前)...${NC}"
    local sess="$HOME/.codex/sessions"
    [[ -d "$sess" ]] || { echo -e "  - 未发现 Codex 会话目录"; return 0; }
    local count size
    count=$(find "$sess" -mindepth 2 -maxdepth 2 -type d -mtime +30 2>/dev/null | wc -l | tr -d ' ')
    size=$(get_dir_size "$sess")
    echo -e "  - 会话目录: ${size}，30天前的会话数: $count"
    if [[ "$count" -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 无 30 天前的会话，已跳过"
        return 0
    fi
    # 不可恢复: 即使扫描清单已整体确认, 也必须单独确认
    if ! confirm_action_always "删除 30 天前的 Codex 会话 (不可恢复)" "$size"; then
        echo -e "  ${YELLOW}-${NC} 已跳过"
        return 0
    fi
    if find "$sess" -mindepth 2 -maxdepth 2 -type d -mtime +30 -exec rm -rf {} + 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} 已删除 30 天前的 Codex 会话"
        log_action "SUCCESS" "清理 Codex 历史会话: $sess"
    else
        echo -e "  ${RED}✗${NC} 清理 Codex 会话失败"
        log_action "ERROR" "清理 Codex 会话失败: $sess"
    fi
}

# 清理 Agent/后台服务的会话库与运行日志膨胀项
# 日志只截断不删除 (保留文件与 inode)，快照目录可重建，会话库只做 VACUUM 回收碎片不删数据
cleanup_agent_session_caches() {
    echo -e "\n${YELLOW}正在清理 Agent 会话库与运行日志膨胀项...${NC}"
    local state_root="$HOME/.local/state"
    local snap_dir="$HOME/.local/share/opencode/snapshot"
    local dbs=(
        "$HOME/.codex/thread_history_1.sqlite"
        "$HOME/.local/share/opencode/opencode.db"
        "$HOME/.hermes/state.db"
    )

    local big_logs=() f kb
    while IFS= read -r f; do
        [[ -n "$f" ]] && big_logs+=("$f")
    done < <(find "$state_root" -type f -name '*.log' -size +100M 2>/dev/null)

    local log_kb=0 snap_kb=0 db_kb=0
    for f in "${big_logs[@]}"; do
        kb=$(du -k "$f" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] && log_kb=$((log_kb + kb))
    done
    if [[ -d "$snap_dir" ]]; then
        kb=$(du -sk "$snap_dir" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] && snap_kb=$kb
    fi
    local vacuum_dbs=()
    for f in "${dbs[@]}"; do
        [[ -f "$f" ]] || continue
        kb=$(du -k "$f" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || continue
        if lsof "$f" >/dev/null 2>&1; then
            echo -e "  ${YELLOW}-${NC} $(basename "$f") 正被进程占用，跳过 VACUUM"
            continue
        fi
        db_kb=$((db_kb + kb))
        vacuum_dbs+=("$f")
    done

    local total_kb=$((log_kb + snap_kb))
    echo -e "  - 可截断日志: ${#big_logs[@]} 个 ($((log_kb / 1024))MB)"
    echo -e "  - 可删快照目录: $snap_dir ($((snap_kb / 1024))MB)"
    echo -e "  - 可 VACUUM 会话库: ${#vacuum_dbs[@]} 个 ($((db_kb / 1024))MB, 回收量取决于碎片率)"
    if [[ $total_kb -eq 0 && ${#vacuum_dbs[@]} -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 无膨胀项，已跳过"
        return 0
    fi
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "截断大日志/删快照/VACUUM 会话库" "$((total_kb / 1024))MB"; then
            echo -e "  ${YELLOW}-${NC} 已跳过"
            return 0
        fi
    fi
    local ok=1
    for f in "${big_logs[@]}"; do
        if lsof "$f" >/dev/null 2>&1; then
            echo -e "  ${YELLOW}-${NC} 日志被占用，跳过: $f"
            continue
        fi
        : > "$f" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已截断 $f" || ok=0
    done
    if [[ -d "$snap_dir" ]]; then
        rm -rf "$snap_dir" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已删除 opencode 自动快照 (可重建)" || ok=0
    fi
    if command -v sqlite3 >/dev/null 2>&1; then
        for f in "${vacuum_dbs[@]}"; do
            sqlite3 "$f" "VACUUM;" 2>/dev/null && echo -e "  ${GREEN}✓${NC} 已 VACUUM $(basename "$f")" || ok=0
        done
    else
        echo -e "  ${YELLOW}-${NC} 未安装 sqlite3，跳过 VACUUM"
    fi
    if [[ $ok -eq 1 ]]; then
        log_action "SUCCESS" "清理 Agent 会话库与日志膨胀项: $state_root,$snap_dir"
    else
        log_action "ERROR" "清理 Agent 会话库与日志膨胀项部分失败"
    fi
}

# 清理 uv tool 安装的工具 (~/.local/share/uv/tools)
# 仅删除 CLI/MCP 工具，保留 uv 管理的 Python (~/.local/share/uv/python) 与项目 .venv
cleanup_uv_tool_data() {
    echo -e "\n${YELLOW}正在扫描 uv 工具数据...${NC}"
    local uv_dir="$HOME/.local/share/uv"
    local tools_dir="$uv_dir/tools"
    local python_dir="$uv_dir/python"
    # 只处理 uv tool 安装的工具，绝不删除 uv 管理的 Python 解释器与项目 .venv
    if [[ ! -d "$tools_dir" ]]; then
        echo -e "  ${YELLOW}-${NC} 未发现 uv tool 数据 (~/.local/share/uv/tools)，跳过"
        return 0
    fi
    local size
    size=$(get_dir_size "$tools_dir")
    echo -e "  - uv tool 工具: ${BLUE}~/.local/share/uv/tools${NC} ($size)"
    echo -e "    说明: 仅删除 uv tool 安装的 CLI/MCP 工具，之后需重新 uv tool install"
    echo -e "    保留: ~/.local/share/uv/python 与各项目 .venv"
    if [[ -d "$python_dir" ]]; then
        echo -e "    ${BLUE}检测到 uv 管理的 Python: $(get_dir_size "$python_dir") (不会删除)${NC}"
    fi
    if [[ $BATCH_MODE -eq 0 ]]; then
        if ! confirm_action "删除 uv tool 工具 (保留 Python 解释器)" "$size"; then
            echo -e "  ${YELLOW}-${NC} 已跳过"
            return 0
        fi
    fi
    # 修复: 不再盲删整个 tools 目录 (会连在用工具如 headroom-ai 一起删, 导致 Hermes 上下文压缩失效)
    # 改为: 用 uv tool list 识别"在用工具", 仅卸载标记为 malformed 的损坏工具 + 未在用且可安全移除的工具
    # 1) 收集在用工具名 (uv tool list 正常行首列的工具名)
    local in_use=""
    local tool_line tool_name
    if command -v uv >/dev/null 2>&1; then
        while IFS= read -r tool_line; do
            # 正常工具行: "toolname vX.Y.Z" (忽略 warning: 行与缩进行)
            if [[ "$tool_line" =~ ^[A-Za-z0-9._-]+[[:space:]]+v[0-9] ]]; then
                tool_name="${tool_line%%[[:space:]]*}"
                in_use="$in_use $tool_name"
            fi
        done < <(uv tool list 2>/dev/null)
    fi
    # 2) 遍历 tools 目录, 删除不在 in_use 中的工具目录 (损坏/残留)
    local removed=0 kept=0 d name
    for d in "$tools_dir"/*; do
        [[ -d "$d" ]] || continue
        name="$(basename "$d")"
        # .lock 或隐藏文件跳过
        [[ "$name" == .* ]] && continue
        if [[ " $in_use " == *" $name "* ]]; then
            kept=$((kept + 1))
            echo -e "  ${GREEN}保留(在用):${NC} $name ($(get_dir_size "$d"))"
        else
            # 不在在用列表 -> 损坏/残留工具, 优先用 uv 官方卸载, 失败则 rm
            if command -v uv >/dev/null 2>&1 && uv tool uninstall "$name" >/dev/null 2>&1; then
                removed=$((removed + 1))
                echo -e "  ${GREEN}✓${NC} 已卸载损坏工具: $name"
            else
                if rm -rf "$d" 2>/dev/null; then
                    removed=$((removed + 1))
                    echo -e "  ${GREEN}✓${NC} 已清理残留工具: $name"
                else
                    echo -e "  ${RED}✗${NC} 清理失败: $name"
                fi
            fi
        fi
    done
    if [[ $removed -gt 0 ]]; then
        local new_size
        new_size=$(get_dir_size "$tools_dir")
        echo -e "  ${GREEN}✓${NC} 已清理 uv tool 损坏/残留工具 ($removed 个)，保留在用 $kept 个 ($size → $new_size)"
        log_action "SUCCESS" "清理 uv tool 损坏工具: $removed 个 (原 $size)"
    else
        echo -e "  ${YELLOW}-${NC} 未发现可清理的 uv tool 工具 (在用 $kept 个)"
        log_action "INFO" "uv tool 无损坏工具可清理 (在用 $kept 个)"
    fi
}

# 配置化清理引擎 (CLEAN_RULES 在文件顶部定义)

# 当前是否交互执行 (CLI/cron/管道场景不弹确认)
custom_rule_is_interactive() {
    [[ -t 0 && -t 1 && -z "${CLI_MODE:-}" ]]
}

# 文件是否满足保留天数条件 (age=0 恒为真)
custom_rule_age_match() {
    local f="$1" age="$2"
    [[ "$age" -eq 0 ]] && return 0
    [[ -e "$f" ]] || return 1
    [[ -n "$(find "$f" -maxdepth 0 -mtime +"$age" 2>/dev/null)" ]]
}

# 目录内是否存在 N 天内修改过的文件 (用于 path 类型避免删除活跃目录)
custom_rule_has_recent_file() {
    local path="$1" age="$2"
    [[ -n "$(find "$path" -type f -mtime -"$age" -print -quit 2>/dev/null)" ]]
}

# 列出目录中满足保留天数的文件
custom_rule_find_files() {
    local path="$1" recursive="$2" age="$3"
    local depth=()
    [[ "$recursive" != "1" ]] && depth=(-maxdepth 1)
    if [[ "$age" -eq 0 ]]; then
        find "$path" "${depth[@]}" -type f 2>/dev/null
    else
        find "$path" "${depth[@]}" -type f -mtime +"$age" 2>/dev/null
    fi
}

# 计算单条规则可清理大小 (KB)
custom_rule_size_kb() {
    local path="$1" type="$2" recursive="$3" age="$4"
    local kb=0 f skb
    case "$type" in
        file)
            if [[ -f "$path" ]] && custom_rule_age_match "$path" "$age"; then
                kb=$(du -k "$path" 2>/dev/null | cut -f1)
            fi
            ;;
        glob)
            shopt -s nullglob
            for f in $path; do
                [[ -f "$f" ]] || continue
                custom_rule_age_match "$f" "$age" || continue
                skb=$(du -k "$f" 2>/dev/null | cut -f1)
                [[ "$skb" =~ ^[0-9]+$ ]] && kb=$((kb + skb))
            done
            shopt -u nullglob
            ;;
        path)
            if [[ -e "$path" ]]; then
                if [[ "$age" -eq 0 ]] || ! custom_rule_has_recent_file "$path" "$age"; then
                    kb=$(du -sk "$path" 2>/dev/null | cut -f1)
                fi
            fi
            ;;
        dir|*)
            if [[ -d "$path" ]]; then
                if [[ "$age" -eq 0 ]]; then
                    kb=$(du -sk "$path" 2>/dev/null | cut -f1)
                else
                    while IFS= read -r f; do
                        [[ -n "$f" ]] || continue
                        skb=$(du -k "$f" 2>/dev/null | cut -f1)
                        [[ "$skb" =~ ^[0-9]+$ ]] && kb=$((kb + skb))
                    done < <(custom_rule_find_files "$path" "$recursive" "$age")
                fi
            fi
            ;;
    esac
    [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
    echo "$kb"
}

# 执行单条配置规则
# 参数: name path type recursive confirm age note
custom_rule_cleanup() {
    local name="$1" path="$2" type="$3" recursive="$4" confirm="$5" age="$6" note="$7"
    local kb size
    kb=$(custom_rule_size_kb "$path" "$type" "$recursive" "$age")
    size=$(format_size_kb "$kb")

    echo -e "\n${YELLOW}正在清理: ${name}${NC}"
    [[ -n "$note" ]] && echo -e "  ${BLUE}${note}${NC}"
    echo -e "  - 路径: ${path}"

    if [[ "$kb" -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 无可清理内容，已跳过"
        return 0
    fi
    echo -e "  - 可清理大小: ${YELLOW}${size}${NC}"
    if [[ "$confirm" == "1" ]] && custom_rule_is_interactive; then
        if ! confirm_action "清理 ${name}" "$size"; then
            echo -e "  ${YELLOW}-${NC} 已跳过 ${name}"
            return 0
        fi
    fi

    local ok=1 entry f
    case "$type" in
        file)
            rm -f -- "$path" 2>/dev/null || ok=0
            ;;
        glob)
            shopt -s nullglob
            for f in $path; do
                [[ -f "$f" ]] || continue
                custom_rule_age_match "$f" "$age" || continue
                rm -f -- "$f" 2>/dev/null || ok=0
            done
            shopt -u nullglob
            ;;
        path)
            rm -rf -- "$path" 2>/dev/null || ok=0
            ;;
        dir|*)
            if [[ "$age" -eq 0 ]]; then
                while IFS= read -r -d '' entry; do
                    rm -rf -- "$entry" 2>/dev/null || ok=0
                done < <(find "$path" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
            else
                while IFS= read -r f; do
                    [[ -n "$f" ]] || continue
                    rm -f -- "$f" 2>/dev/null || ok=0
                done < <(custom_rule_find_files "$path" "$recursive" "$age")
                # 递归模式下顺带移除清理后产生的空目录
                [[ "$recursive" == "1" ]] && find "$path" -mindepth 1 -type d -empty -delete 2>/dev/null
            fi
            ;;
    esac

    # 以清理前后的实际大小校验结果，避免"删除 0 个仍报成功"
    local after_kb after_size
    after_kb=$(custom_rule_size_kb "$path" "$type" "$recursive" "$age")
    after_size=$(format_size_kb "$after_kb")
    if [[ "$ok" -eq 1 && "$after_kb" -lt "$kb" ]]; then
        echo -e "  ${GREEN}✓${NC} 已清理 ${name}: ${size} → ${after_size}"
        log_action "SUCCESS" "配置清理 ${name}: ${size} → ${after_size}"
        return 0
    fi
    echo -e "  ${RED}✗${NC} 清理 ${name} 失败 (剩余 ${after_size}，可能需要权限)"
    log_action "ERROR" "配置清理失败: ${name} (${path})"
    return 1
}

# 按名称执行单条规则
custom_rule_by_name() {
    local target="$1" item name path type recursive confirm age note
    for item in "${CLEAN_RULES[@]}"; do
        IFS='|' read -r name path type recursive confirm age note <<< "$item"
        [[ "$name" == "$target" ]] || continue
        custom_rule_cleanup "$name" "$path" "$type" "$recursive" "$confirm" "$age" "$note"
        return $?
    done
    echo -e "  ${YELLOW}-${NC} 未找到配置规则: ${target}"
    return 1
}

# 按名称获取单条规则大小 (用于扫描预估)
custom_rule_size_by_name() {
    local target="$1" item name path type recursive confirm age note
    for item in "${CLEAN_RULES[@]}"; do
        IFS='|' read -r name path type recursive confirm age note <<< "$item"
        [[ "$name" == "$target" ]] || continue
        format_size_kb "$(custom_rule_size_kb "$path" "$type" "$recursive" "$age")"
        return 0
    done
    echo "0KB"
}

# 所有配置规则合计大小 (KB)
custom_rules_total_kb() {
    local item name path type recursive confirm age note kb total=0
    for item in "${CLEAN_RULES[@]}"; do
        IFS='|' read -r name path type recursive confirm age note <<< "$item"
        kb=$(custom_rule_size_kb "$path" "$type" "$recursive" "$age")
        [[ "$kb" =~ ^[0-9]+$ ]] && total=$((total + kb))
    done
    echo "$total"
}

# 统一执行 CLEAN_RULES 中的全部规则 (新增目标只需改配置)
cleanup_custom_rules() {
    echo -e "\n${YELLOW}正在按配置清理自定义目录/文件...${NC}"
    echo -e "  ${BLUE}规则来源: 脚本顶部 CLEAN_RULES 配置区${NC}"
    if [[ ${#CLEAN_RULES[@]} -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 未配置清理规则"
        return 0
    fi
    local item name path type recursive confirm age note
    local failed=0
    for item in "${CLEAN_RULES[@]}"; do
        IFS='|' read -r name path type recursive confirm age note <<< "$item"
        custom_rule_cleanup "$name" "$path" "$type" "$recursive" "$confirm" "$age" "$note" || failed=$((failed + 1))
    done
    if [[ $failed -eq 0 ]]; then
        echo -e "\n  ${GREEN}✓${NC} 配置规则全部执行完成"
        log_action "SUCCESS" "配置规则清理完成: ${#CLEAN_RULES[@]} 条"
        return 0
    fi
    echo -e "\n  ${RED}✗${NC} 配置规则执行完成，失败 ${failed} 条"
    log_action "ERROR" "配置规则清理失败 ${failed} 条"
    return 1
}

# 38: npx 缓存 (规则见 CLEAN_RULES)
cleanup_npx_cache() {
    custom_rule_by_name "npx 缓存"
}

# 获取当前用户可用的临时目录
# TMPDIR 可能被 IDE/自动化工具改写为不存在的路径，因此需要回退到系统临时目录
user_temp_root() {
    local d=""
    # macOS 上应用实际使用每用户临时目录；TMPDIR 可能被 IDE/自动化工具改写
    if [[ "$OS_TYPE" == "macOS" ]]; then
        d=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)
    fi
    d="${d%/}"
    if [[ -z "$d" || ! -d "$d" ]]; then
        d="${TMPDIR:-}"
        d="${d%/}"
    fi
    [[ -n "$d" && -d "$d" ]] || d="/tmp"
    printf '%s\n' "$d"
}

# 列出可清理的 Qoder CLI 任务目录 (3 天前创建且近 1 天无写入)
qoder_cli_old_task_dirs() {
    local tmp_root
    tmp_root=$(user_temp_root)
    [[ -n "$tmp_root" && -d "$tmp_root" ]] || return 0
    local dir t
    shopt -s nullglob
    for dir in "$tmp_root"/qoder-cli-*; do
        [[ -d "$dir" ]] || continue
        while IFS= read -r t; do
            [[ -n "$t" ]] || continue
            # 目录内仍有近 1 天写入的文件时视为活跃任务，跳过
            [[ -n "$(find "$t" -type f -mtime -1 -print -quit 2>/dev/null)" ]] && continue
            printf '%s\n' "$t"
        done < <(find "$dir" -mindepth 2 -maxdepth 2 -type d -mtime +3 2>/dev/null)
    done
    shopt -u nullglob
}

# 清理 Qoder CLI 任务临时目录 ($TMPDIR/qoder-cli-*/<项目>/<任务>)
# 这些目录保存每次 CLI 任务的工作副本，只删除 3 天前且近 1 天无写入的任务目录，
# 并顺手移除清空后的项目占位目录；不触碰 ~/.qoder 的配置、会话历史与 file-history。
cleanup_qoder_cli_temp() {
    echo -e "\n${YELLOW}正在清理 Qoder CLI 临时任务目录...${NC}"
    local tmp_root
    tmp_root=$(user_temp_root)
    if [[ -z "$tmp_root" || ! -d "$tmp_root" ]]; then
        echo -e "  ${YELLOW}-${NC} 无法定位用户临时目录，跳过"
        return 0
    fi

    local task_dirs=() t kb total_kb=0
    while IFS= read -r t; do
        [[ -n "$t" ]] && task_dirs+=("$t")
    done < <(qoder_cli_old_task_dirs)
    if [[ ${#task_dirs[@]} -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 未发现 3 天前且无近期写入的 Qoder CLI 任务目录"
        return 0
    fi
    for t in "${task_dirs[@]}"; do
        kb=$(du -sk "$t" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + kb))
    done
    local total_size
    total_size=$(format_size_kb "$total_kb")
    echo -e "  - 可清理任务目录: ${#task_dirs[@]} 个，共 ${YELLOW}${total_size}${NC}"
    if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "清理 Qoder CLI 临时任务目录" "$total_size"; then
        echo -e "  ${YELLOW}-${NC} 已跳过 Qoder CLI 临时任务目录"
        return 0
    fi
    local deleted=0
    for t in "${task_dirs[@]}"; do
        rm -rf -- "$t" 2>/dev/null && ((deleted++))
    done
    local roots=() dir
    shopt -s nullglob
    for dir in "$tmp_root"/qoder-cli-*; do
        [[ -d "$dir" ]] && roots+=("$dir")
    done
    shopt -u nullglob
    for dir in "${roots[@]}"; do
        find "$dir" -mindepth 1 -maxdepth 1 -type d -empty -delete 2>/dev/null
        rmdir "$dir" 2>/dev/null || true
    done
    echo -e "  ${GREEN}✓${NC} 已清理 Qoder CLI 临时任务目录: ${deleted} 个，释放约 ${total_size}"
    log_action "SUCCESS" "清理 Qoder CLI 临时任务目录: ${total_size}"
}

# 清理系统日志 (/private/var/log)
# 持续写入的日志只截断不删除 (保留文件与 inode)，轮转日志/无线日志按 7 天前删除。
cleanup_system_var_logs() {
    echo -e "\n${YELLOW}正在清理系统日志 (/private/var/log)...${NC}"
    if [[ ! -d /private/var/log ]]; then
        echo -e "  ${YELLOW}-${NC} /private/var/log 不存在，跳过"
        return 0
    fi
    ensure_sudo "truncate -s 0 /private/var/log/install.log" || return 0

    local truncate_files=(/private/var/log/install.log /private/var/log/system.log /private/var/log/daily.out)
    local f kb total_kb=0
    for f in "${truncate_files[@]}"; do
        [[ -f "$f" ]] || continue
        kb=$(sudo du -k "$f" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + kb))
    done
    local old_count
    old_count=$(sudo find /private/var/log -type f \( -name '*.log.[0-9]*' -o -name '*.gz' -o -name 'wifi-*.log' \) -mtime +7 2>/dev/null | wc -l | tr -d ' ')
    local total_size
    total_size=$(format_size_kb "$total_kb")
    echo -e "  - 可截断日志: ${#truncate_files[@]} 个 ($total_size)，7 天前轮转日志: $old_count 个"
    if [[ $total_kb -eq 0 && "$old_count" -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 无可清理的日志，已跳过"
        return 0
    fi
    if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "截断系统日志并删除过期轮转日志" "$total_size"; then
        echo -e "  ${YELLOW}-${NC} 已跳过系统日志清理"
        return 0
    fi
    for f in "${truncate_files[@]}"; do
        [[ -f "$f" ]] || continue
        sudo truncate -s 0 "$f" 2>/dev/null
    done
    sudo find /private/var/log -type f \( -name '*.log.[0-9]*' -o -name '*.gz' -o -name 'wifi-*.log' \) -mtime +7 -delete 2>/dev/null
    echo -e "  ${GREEN}✓${NC} 已截断系统日志并删除过期轮转日志"
    log_action "SUCCESS" "清理系统日志: $total_size, 轮转日志 $old_count 个"
}

# 41: /opt/tmp 过期部署包 (规则见 CLEAN_RULES)
cleanup_opt_tmp() {
    custom_rule_by_name "/opt/tmp 过期部署包"
}

# 42: pnpm store (规则见 CLEAN_RULES，交互执行时会二次确认)
cleanup_pnpm_store_full() {
    custom_rule_by_name "pnpm store"
}

# 菜单组合项: 把同类清理合并为一个入口, 减少菜单项数量
# 单项函数仍然保留, 组合项只做编排, 便于按需拆分/复用
# 更新器下载包与旧版本备份残留（已完成下载/已废弃的副本，纯垃圾，不触碰正在使用的程序与数据）
# 每行输出一个候选路径，供扫描估算与执行共用
# 是否存在"正在安装 / 已下载待安装"的应用更新
# 更新进行中删除载荷会导致安装失败, App 会反复提示重启并每次重新下载数百 MB
updater_install_pending() {
    local installed staged
    pgrep -x ShipIt >/dev/null 2>&1 && return 0
    installed=$(defaults read "/Applications/Trae CN.app/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null)
    [[ -n "$installed" ]] || return 1
    for staged in "$HOME"/Library/Caches/*.ShipIt/update.*/*.app/Contents/Info.plist; do
        [[ -f "$staged" ]] || continue
        # 超过 3 天仍未装成功视为失效残留, 允许清理
        [[ -n "$(find "$staged" -maxdepth 0 -mtime +3 2>/dev/null)" ]] && continue
        [[ "$(defaults read "$staged" CFBundleShortVersionString 2>/dev/null)" != "$installed" ]] && return 0
    done
    return 1
}

updater_backup_residue_list() {
    local p tmp_root
    local -a raw=()
    # macOS Sparkle/ShipIt 与 Electron 更新包（下载完成后常驻留数 GB）
    # 待安装的更新载荷必须保留: 删掉后 ShipIt 无包可装, 重启仍是旧版本并再次提示更新
    # 无待安装时, 安装状态文件与下载续传目录也一并清理
    if ! updater_install_pending; then
        for p in "$HOME"/Library/Caches/*.ShipIt/update.* \
                 "$HOME"/Library/Caches/*/update.zip \
                 "$HOME"/Library/Caches/*/pending \
                 "$HOME/Library/Caches/cn.trae.app.ShipIt/ShipItState.plist" \
                 "$HOME/Library/Caches/Trae CN/resume"; do
            [[ -e "$p" || -L "$p" ]] && raw+=("$p")
        done
    fi
    # Sparkle/ShipIt 更新日志（频繁更新会持续增长，保留状态文件）
    for p in "$HOME"/Library/Caches/*.ShipIt/ShipIt_*.log \
             "$HOME/Library/Application Support/Google/GoogleUpdater/"*.old; do
        [[ -f "$p" ]] && raw+=("$p")
    done
    # ShipIt 临时目录中的旧版应用副本（更新完成后遗留，常驻数 GB；更新进行中不清理）
    if ! pgrep -x ShipIt >/dev/null 2>&1; then
        tmp_root=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)
        [[ -n "$tmp_root" ]] || tmp_root="${TMPDIR:-/tmp}"
        if [[ -n "$tmp_root" && -d "$tmp_root" ]]; then
            for p in "$tmp_root"/*.ShipIt.*; do
                [[ -d "$p" && ! -L "$p" ]] && raw+=("$p")
            done
        fi
    fi
    # 旧二进制、数据库备份、历史修复备份、扩展备份、失败安装残留
    for p in "$HOME"/.local/bin/*.old \
             "$HOME"/.local/share/opencode/opencode.db.bak.* \
             "$HOME"/.codex/backups/history-repair-* \
             "$HOME"/.appium.backups/extensions-* \
             "$HOME"/.hermes/hermes-agent.failed-* \
             "$HOME"/.hermes/hermes-agent.bak.*; do
        [[ -e "$p" || -L "$p" ]] && raw+=("$p")
    done
    (( ${#raw[@]} )) && printf '%s\n' "${raw[@]}" | awk '!seen[$0]++'
}

cleanup_updater_and_backup_residue() {
    echo -e "\n${YELLOW}正在清理更新器下载包与旧版本备份...${NC}"
    if updater_install_pending; then
        echo -e "  ${YELLOW}-${NC} 检测到待安装的应用更新, 已保留更新载荷 (避免打断安装后反复提示重启)"
    fi
    local p kb total=0 cleaned=0
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        kb=$(du -sk "$p" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || continue
        if [[ "$DRY_RUN" == true ]]; then
            echo -e "${YELLOW}[DRY-RUN]${NC} rm -rf -- $p"
            total=$((total + kb)); ((cleaned++))
            continue
        fi
        if rm -rf -- "$p" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 ${p/#$HOME/~} ($(format_size_kb "$kb"))"
            total=$((total + kb)); ((cleaned++))
        else
            echo -e "  ${RED}✗${NC} 清理失败: ${p/#$HOME/~}"
        fi
    done < <(updater_backup_residue_list)
    if (( cleaned == 0 )); then
        echo -e "  ${YELLOW}-${NC} 未发现更新器下载包或旧版本备份"
    else
        echo -e "  ${GREEN}✓${NC} 共清理 $(format_size_kb "$total")"
    fi
    return 0
}

# 旧安装包（Downloads/Desktop 下超过 N 天的 dmg/pkg；默认 30 天，可调 OLD_INSTALLER_DAYS）
old_installer_files() {
    local days="${OLD_INSTALLER_DAYS:-30}"
    [[ "$days" =~ ^[0-9]+$ ]] || days=30
    find "$HOME/Downloads" "$HOME/Desktop" -maxdepth 2 -type f \
        \( -iname '*.dmg' -o -iname '*.pkg' -o -iname '*.mpkg' \) \
        -mtime +"$days" -print 2>/dev/null
}

cleanup_old_installers() {
    local days="${OLD_INSTALLER_DAYS:-30}"
    [[ "$days" =~ ^[0-9]+$ ]] || days=30
    echo -e "\n${YELLOW}正在清理 ${days} 天前的旧安装包...${NC}"
    local p kb total=0 total_kb=0 cleaned=0
    local -a files=()
    while IFS= read -r p; do
        [[ -n "$p" ]] && files+=("$p")
    done < <(old_installer_files)
    if [[ ${#files[@]} -eq 0 ]]; then
        echo -e "  ${YELLOW}-${NC} 未发现超过 ${days} 天的 dmg/pkg 安装包"
        return 0
    fi
    for p in "${files[@]}"; do
        kb=$(du -sk "$p" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + kb))
    done
    echo -e "  - 发现 ${#files[@]} 个旧安装包，共 $(format_size_kb "$total_kb")"
    if [[ "$DRY_RUN" == true ]]; then
        for p in "${files[@]}"; do
            echo -e "  ${YELLOW}[DRY-RUN]${NC} 删除 ${p/#$HOME/~}"
        done
        return 0
    fi
    if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "删除 ${days} 天前的旧安装包" "$(format_size_kb "$total_kb")"; then
        echo -e "  ${YELLOW}-${NC} 已跳过"
        return 0
    fi
    for p in "${files[@]}"; do
        kb=$(du -sk "$p" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if rm -f -- "$p" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已删除 ${p/#$HOME/~} ($(format_size_kb "$kb"))"
            total=$((total + kb)); cleaned=$((cleaned + 1))
        else
            echo -e "  ${RED}✗${NC} 删除失败: ${p/#$HOME/~}"
        fi
    done
    echo -e "  ${GREEN}✓${NC} 已清理 ${cleaned}/${#files[@]} 个旧安装包，共 $(format_size_kb "$total")"
    log_action "SUCCESS" "清理旧安装包: ${cleaned} 个 ($(format_size_kb "$total"))"
}

# 可重建的依赖与编译产物（不影响源码/配置/数据；删除后首次使用需重新 npm install 或编译）
rebuildable_artifacts_list() {
    local p
    local -a paths=(
        "$HOME/.understand-anything/repo/node_modules"
        "$HOME/.local/share/ai-hub/rtk-mcp/target"
        "$HOME/.config/opencode/node_modules"
        "$HOME/.config/vllm/nccl"
        "$HOME/workspace/appAutoTest/javaAppTest/web-service/target"
        "$HOME/workspace/appAutoTest/javaAppTest/apps/target"
    )
    for p in "${paths[@]}"; do
        [[ -d "$p" ]] && printf '%s\n' "$p"
    done
}

cleanup_rebuildable_artifacts() {
    echo -e "\n${YELLOW}正在清理可重建依赖与编译产物...${NC}"
    echo -e "  ${YELLOW}-${NC} 仅删除 node_modules / target / nccl 等可重建产物，不触碰源码与数据"
    local p kb total=0 cleaned=0
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        kb=$(du -sk "$p" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || continue
        if [[ "$DRY_RUN" == true ]]; then
            echo -e "${YELLOW}[DRY-RUN]${NC} rm -rf -- $p"
            total=$((total + kb)); ((cleaned++))
            continue
        fi
        if rm -rf -- "$p" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 ${p/#$HOME/~} ($(format_size_kb "$kb"))"
            total=$((total + kb)); ((cleaned++))
        else
            echo -e "  ${RED}✗${NC} 清理失败: ${p/#$HOME/~}"
        fi
    done < <(rebuildable_artifacts_list)
    if (( cleaned == 0 )); then
        echo -e "  ${YELLOW}-${NC} 未发现可重建依赖或编译产物"
    else
        echo -e "  ${GREEN}✓${NC} 共清理 $(format_size_kb "$total")（首次使用相关工具需重新构建）"
    fi
    return 0
}

# 用户目录下已卸载 IDE/编辑器的孤儿配置残留（规则化识别，不写死任何目录名）
# 判定规则（需全部满足，避免误删活跃工具的配置）：
#   1) 结构: $HOME 下一级隐藏目录，argv.json 含 VS Code 系标识，或有 extensions/extensions.json
#   2) 空扩展: extensions.json 为空数组 []（或不存在）
#   3) 体积小: 总大小 <= ORPHAN_IDE_MAX_KB（默认 1024 KB）
#   4) 长期未用: 目录内没有近 ORPHAN_IDE_IDLE_DAYS（默认 90）天修改过的文件
#   5) 无对应应用: 由目录名推导关键字，在 /Applications、~/Applications、应用支持目录均找不到
# 只读输出候选目录的绝对路径，每行一个。
orphan_ide_config_dirs() {
    local max_kb="${ORPHAN_IDE_MAX_KB:-1024}" idle_days="${ORPHAN_IDE_IDLE_DAYS:-90}"
    [[ "$max_kb" =~ ^[0-9]+$ ]] || max_kb=1024
    [[ "$idle_days" =~ ^[0-9]+$ ]] || idle_days=90
    local dir argv ext key short app_root kb
    shopt -s nullglob
    for dir in "$HOME"/.*; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        argv="${dir}/argv.json"; ext="${dir}/extensions/extensions.json"
        # 规则 1: VS Code 系 IDE 用户目录骨架
        if [[ -f "$argv" ]] && grep -q -E 'crash-reporter-id|VS Code' "$argv" 2>/dev/null; then
            :
        elif [[ -f "$ext" ]]; then
            :
        else
            continue
        fi
        # 规则 2: 没有已安装扩展
        if [[ -f "$ext" ]] && [[ "$(tr -d '[:space:]' < "$ext" 2>/dev/null)" != "[]" ]]; then
            continue
        fi
        # 规则 3: 体积上限
        kb=$(du -sk "$dir" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || continue
        (( kb <= max_kb )) || continue
        # 规则 4: 近 idle_days 天无写入
        [[ -z "$(find "$dir" -type f -mtime -"$idle_days" -print -quit 2>/dev/null)" ]] || continue
        # 规则 5: 由目录名推导应用关键字（不写死具体应用名）
        key="${dir##*/}"; key="${key#.}"
        [[ ${#key} -ge 3 ]] || continue
        short="${key:0:5}"
        for app_root in "/Applications" "$HOME/Applications" "$HOME/Library/Application Support"; do
            [[ -d "$app_root" ]] || continue
            if [[ -n "$(find "$app_root" -maxdepth 1 -iname "*${short}*" -print -quit 2>/dev/null)" ]]; then
                continue 2
            fi
        done
        printf '%s\n' "$dir"
    done
    shopt -u nullglob
}

cleanup_orphan_ide_configs() {
    echo -e "\n${YELLOW}正在按规则清理孤儿 IDE 配置残留...${NC}"
    echo -e "  ${BLUE}规则: VS Code 系骨架 + 空扩展 + 小于 ${ORPHAN_IDE_MAX_KB:-1024}KB + ${ORPHAN_IDE_IDLE_DAYS:-90} 天未写入 + 无对应应用${NC}"
    local p kb total_kb=0 total=0 cleaned=0
    local -a dirs=()
    while IFS= read -r p; do
        [[ -n "$p" ]] && dirs+=("$p")
    done < <(orphan_ide_config_dirs)
    if (( ${#dirs[@]} == 0 )); then
        echo -e "  ${YELLOW}-${NC} 未发现孤儿 IDE 配置目录"
        return 0
    fi
    for p in "${dirs[@]}"; do
        kb=$(du -sk "$p" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        total_kb=$((total_kb + kb))
        echo -e "  - 候选: ${p/#$HOME/~} ($(format_size_kb "$kb"))"
    done
    if [[ "$DRY_RUN" == true ]]; then
        echo -e "  ${YELLOW}[DRY-RUN]${NC} 仅列出候选，未删除"
        return 0
    fi
    if [[ $BATCH_MODE -eq 0 ]] && ! confirm_action "删除上述 ${#dirs[@]} 个孤儿 IDE 配置目录" "$(format_size_kb "$total_kb")"; then
        echo -e "  ${YELLOW}-${NC} 已跳过"
        return 0
    fi
    for p in "${dirs[@]}"; do
        kb=$(du -sk "$p" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if rm -rf -- "$p" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 ${p/#$HOME/~} ($(format_size_kb "$kb"))"
            total=$((total + kb)); cleaned=$((cleaned + 1))
        else
            echo -e "  ${RED}✗${NC} 清理失败: ${p/#$HOME/~}"
        fi
    done
    echo -e "  ${GREEN}✓${NC} 共清理 ${cleaned}/${#dirs[@]} 个目录（$(format_size_kb "$total")）"
    log_action "SUCCESS" "清理孤儿 IDE 配置残留: ${cleaned} 个 ($(format_size_kb "$total"))"
}

cleanup_ide_caches() {
    # VS Code/Cursor/TRAE 的 CachedExtensionVSIXs 已由 Electron 白名单覆盖, 不再单独调用, 避免重复统计
    cleanup_electron_app_caches
    cleanup_jetbrains_caches
    cleanup_sublime_caches
    # Eclipse P2 插件池需重装插件, 可重建但体积大: 单独运行时询问; 清单整体确认后自动放行
    if [[ -d "$HOME/.p2" ]] && { [[ -t 0 ]] || [[ "${CLEANUP_CONFIRMED:-0}" == "1" ]]; }; then
        if confirm_subitem "同时清理 Eclipse P2 插件池 (~/.p2, 需重装插件)" "$(get_dir_size "$HOME/.p2")"; then
            cleanup_eclipse_p2
        fi
    fi
}

cleanup_logs_diagnostics_audit() {
    cleanup_all_logs_states_macos
    cleanup_system_diagnostics
    cleanup_audit_logs
    cleanup_system_var_logs
}

# 清理 zsh 补全缓存的多余副本：~/.zcompdump.<主机名>.<pid>
# 多个 zsh 并发启动时各自写一份带 PID 后缀的副本，长期累积在用户目录；
# 主文件 .zcompdump 与 .zcompdump.zwc 保留，zsh 下次启动会自动重建，删除无副作用。
cleanup_zsh_compdump_dups() {
    local f files=() kb=0 count=0
    for f in "$HOME"/.zcompdump.*; do
        [[ -f "$f" ]] || continue
        # 仅匹配末端为数字 PID 的副本，避免误删 .zwc 等其他文件
        [[ "$(basename "$f")" =~ \.[0-9]+$ ]] || continue
        files+=("$f")
    done
    if [[ ${#files[@]} -eq 0 ]]; then
        echo -e "  - 未发现 zsh 补全缓存副本，跳过"
        return 0
    fi
    local size_kb
    for f in "${files[@]}"; do
        size_kb=$(du -sk "$f" 2>/dev/null | cut -f1)
        [[ "$size_kb" =~ ^[0-9]+$ ]] && kb=$((kb + size_kb))
    done
    if ! confirm_subitem "清理 zsh 补全缓存副本 (${#files[@]} 个, 主文件保留)" "$(format_size_kb "$kb")"; then
        return 0
    fi
    for f in "${files[@]}"; do
        rm -f "$f" 2>/dev/null && count=$((count + 1))
    done
    echo -e "  ${GREEN}✓${NC} 已清理 zsh 补全缓存副本: ${count} 个，释放 $(format_size_kb "$kb")"
}

cleanup_temp_all() {
    cleanup_sys_tmp_update
    cleanup_var_folders_tmp
    cleanup_opt_tmp
    cleanup_zsh_compdump_dups
}

cleanup_dev_caches_all() {
    cleanup_dev_caches
    cleanup_dot_cache_dev
    cleanup_npx_cache
}

# 构建工具缓存: 安全项直接清理, 依赖仓库类交互式二次确认
cleanup_build_tool_caches() {
    cleanup_gradle_cache
    cleanup_cargo_cache
    cleanup_go_cache

    # 其他常见包管理器/构建工具缓存 (存在才处理, 删除后可重新下载)
    local dirs=(
        "$HOME/.nuget/packages"
        "$HOME/Library/Caches/composer" "$HOME/.composer/cache"
        "$HOME/Library/Caches/bazel" "$HOME/.cache/bazel"
        "$HOME/Library/Caches/Yarn" "$HOME/.cache/yarn"
        "$HOME/.bun/install/cache"
    )
    echo -e "\n${YELLOW}正在清理其他构建/包管理器缓存...${NC}"
    local d kb cleaned=0
    for d in "${dirs[@]}"; do
        [[ -d "$d" ]] || continue
        kb=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        [[ "$kb" -eq 0 ]] && continue
        if rm -rf "${d:?}/"* 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 ${d/#$HOME/~} ($(format_size_kb "$kb"))"
            ((cleaned++))
        else
            echo -e "  ${RED}✗${NC} 清理失败: ${d/#$HOME/~}"
        fi
    done
    [[ $cleaned -eq 0 ]] && echo -e "  - 未检测到其他构建工具缓存"

    # 体积大、需要重新下载的依赖仓库：交互时单独确认；
    # 整体已确认 (CLEANUP_CONFIRMED=1, 含 --run/定时任务) 时以 --safe 安全模式自动执行，不再询问
    if [[ -t 0 || "${CLEANUP_CONFIRMED:-0}" == "1" ]]; then
        if [[ -d "$HOME/.m2/repository" ]]; then
            local m2_size
            m2_size=$(get_dir_size "$HOME/.m2/repository")
            # 扫描清单已整体确认 (CLEANUP_CONFIRMED=1) 时不再重复询问；
            # 单独运行本菜单项（未整体确认）仍会询问，避免静默触发长时间依赖扫描
            if confirm_action "同时智能清理 Maven 本地仓库 (~/.m2, 保留活跃依赖)" "$m2_size"; then
                cleanup_maven_repo
            fi
        fi
        if [[ -d "$HOME/Library/pnpm/store" ]]; then
            local pnpm_size
            pnpm_size=$(get_dir_size "$HOME/Library/pnpm/store")
            if confirm_action "同时清空 pnpm store (依赖将重新下载)" "$pnpm_size"; then
                cleanup_pnpm_store_full
            fi
        fi
    fi
}

cleanup_qoder_all() {
    cleanup_qoder_cache
    cleanup_qoder_cli_temp
}

cleanup_agent_data() {
    cleanup_codex_sessions
    cleanup_agent_session_caches
}

cleanup_orphans_backups() {
    cleanup_expired_backups
    cleanup_orphan_appdata
    cleanup_app_residue
}

# 扩展缓存: IDE / 构建工具 / AI 客户端

# JetBrains 可重建目录白名单: 只列索引/缓存/日志/临时目录, 不含 config/plugins/项目文件
JETBRAINS_CACHE_SUBS=(caches index log logs tmp compile-server system)

# 清理与扫描共用同一份目录清单, 避免“扫描说有、清理没删”或重复统计。
# 输出换行分隔的路径 (路径本身不含换行)。
jetbrains_cache_dirs() {
    local root product sub d
    for root in \
        "$HOME/Library/Caches/JetBrains" \
        "$HOME/Library/Application Support/JetBrains" \
        "$HOME/Library/Caches/Google" \
        "$HOME/Library/Application Support/Google"; do
        [[ -d "$root" ]] || continue
        while IFS= read -r -d '' product; do
            [[ "$root" == */Google && "$(basename "$product")" != AndroidStudio* ]] && continue
            for sub in "${JETBRAINS_CACHE_SUBS[@]}"; do
                d="$product/$sub"
                [[ -d "$d" ]] && printf '%s\n' "$d"
            done
        done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
    done
    [[ -d "$HOME/Library/Logs/JetBrains" ]] && printf '%s\n' "$HOME/Library/Logs/JetBrains"
}

jetbrains_cache_kb() {
    local d k total=0
    while IFS= read -r d; do
        [[ -n "$d" ]] || continue
        k=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$k" =~ ^[0-9]+$ ]] && total=$((total + k))
    done < <(jetbrains_cache_dirs)
    echo "$total"
}

# JetBrains 系 IDE (IDEA/PyCharm/WebStorm/GoLand/CLion/Android Studio)
cleanup_jetbrains_caches() {
    echo -e "\n${YELLOW}正在清理 JetBrains 系 IDE 缓存...${NC}"
    local d kb cleaned=0
    while IFS= read -r d; do
        [[ -n "$d" && -d "$d" ]] || continue
        kb=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        [[ "$kb" -eq 0 ]] && continue
        if rm -rf "${d:?}/"* 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 ${d/#$HOME/~} ($(format_size_kb "$kb"))"
            ((cleaned++))
        else
            echo -e "  ${RED}✗${NC} 清理失败: ${d/#$HOME/~}"
        fi
    done < <(jetbrains_cache_dirs)
    [[ $cleaned -eq 0 ]] && echo -e "  - 未检测到 JetBrains 缓存"
}

# Sublime Text 缓存
cleanup_sublime_caches() {
    local d cleaned=0
    shopt -s nullglob
    for d in "$HOME/Library/Caches/com.sublimetext."*; do
        [[ -d "$d" ]] || continue
        if rm -rf "${d:?}/"* 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} 已清理 ${d/#$HOME/~}"
            ((cleaned++))
        fi
    done
    shopt -u nullglob
    [[ $cleaned -eq 0 ]] && echo -e "  - 未检测到 Sublime Text 缓存"
}

# 清空目录内容 (保留目录本身), 供扩展缓存复用
clear_dir_contents() {
    local d="$1" name="$2" kb
    [[ -d "$d" ]] || return 0
    kb=$(du -sk "$d" 2>/dev/null | cut -f1)
    [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
    [[ "$kb" -eq 0 ]] && return 0
    if rm -rf "${d:?}/"* 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} 已清理 ${name} ($(format_size_kb "$kb"))"
        return 0
    fi
    echo -e "  ${RED}✗${NC} 清理失败: ${name}"
    return 1
}

# Codex CLI 缓存 (不包含会话历史)
cleanup_codex_cli_cache() {
    echo -e "\n${YELLOW}正在清理 Codex CLI 缓存...${NC}"
    clear_dir_contents "$HOME/.codex/cache" "Codex cache"
}

# Claude Code 缓存 (不包含会话与项目记录)
cleanup_claude_cache() {
    echo -e "\n${YELLOW}正在清理 Claude Code 缓存...${NC}"
    clear_dir_contents "$HOME/.claude/cache" "Claude cache"
    clear_dir_contents "$HOME/.claude/shell-snapshots" "Claude shell snapshots"
    if [[ -d "$HOME/.claude/backups" ]]; then
        find "$HOME/.claude/backups" -type f -mtime +30 -delete 2>/dev/null
    fi
}

# Gemini CLI 临时文件
cleanup_gemini_cache() {
    echo -e "\n${YELLOW}正在清理 Gemini CLI 临时文件...${NC}"
    clear_dir_contents "$HOME/.gemini/tmp" "Gemini tmp"
}

# TRAE CN 客户端缓存 (不包含插件、技能与会话)
cleanup_trae_cn_cache() {
    echo -e "\n${YELLOW}正在清理 TRAE CN 客户端缓存...${NC}"
    clear_dir_contents "$HOME/.trae-cn/hub_event_cache" "TRAE 事件缓存"
    clear_dir_contents "$HOME/.trae-cn/trae-browser-screenshots" "TRAE 浏览器截图缓存"
    local part sub
    for part in "$HOME/Library/Application Support/Trae CN"/Partitions/*; do
        [[ -d "$part" ]] || continue
        for sub in "Cache" "Code Cache" "GPUCache" "DawnGraphiteCache" "DawnWebGPUCache"; do
            [[ -d "$part/$sub" ]] && clear_dir_contents "$part/$sub" "TRAE WebView 缓存 ($(basename "$part")/$sub)"
        done
    done
}

# ai-hub 下载的本地工具仓库依赖 (node_modules)
# 这些目录是 ai-hub 安装工具时落地/克隆的源码依赖, 删除后重新执行 ai-hub 安装即可恢复。
ai_hub_node_modules_kb() {
    scan_find_kb "$HOME/.local/share/ai-hub" -maxdepth 2 -type d -name node_modules -prune
}

cleanup_ai_hub_node_modules() {
    echo -e "\n${YELLOW}正在清理 ai-hub 本地工具依赖 (node_modules)...${NC}"
    local root="$HOME/.local/share/ai-hub" d kb total=0 cleaned=0
    [[ -d "$root" ]] || { echo -e "  - 未发现 ai-hub 本地安装目录"; return 0; }
    while IFS= read -r -d '' d; do
        kb=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        [[ "$kb" -eq 0 ]] && continue
        if rm -rf "${d:?}" 2>/dev/null; then
            total=$((total + kb)); ((cleaned++))
            echo -e "  ${GREEN}✓${NC} 已清理 ${d/#$HOME/~} ($(format_size_kb "$kb"))"
        else
            echo -e "  ${RED}✗${NC} 清理失败: ${d/#$HOME/~}"
        fi
    done < <(find "$root" -maxdepth 2 -type d -name node_modules -print0 2>/dev/null)
    (( cleaned == 0 )) && echo -e "  - 未检测到可清理的 node_modules"
    return 0
}

# Agent 运行时依赖 (node_modules / venv / 二进制)
# 这些是各 Agent 工具安装时落地的依赖, 删除后重新安装即可恢复;
# 若对应进程正在运行则整体跳过, 避免清掉运行中程序的文件。
agent_runtime_dep_kb() {
    local kb=0 d k
    for d in \
        "$HOME/.hermes/hermes-agent/node_modules" \
        "$HOME/.hermes/hermes-agent/venv" \
        "$HOME/.codex/packages" \
        "$HOME/.local/share/opencode/bin"; do
        [[ -d "$d" ]] || continue
        k=$(du -sk "$d" 2>/dev/null | cut -f1)
        [[ "$k" =~ ^[0-9]+$ ]] && kb=$((kb + k))
    done
    echo "$kb"
}

cleanup_agent_runtime_deps() {
    echo -e "\n${YELLOW}正在清理 Agent 运行时依赖 (可重新安装恢复)...${NC}"
    local cleaned=0 kb total=0

    if hermes_busy; then
        echo -e "  ${YELLOW}⏭${NC} Hermes 正在运行，跳过 hermes-agent 依赖"
    else
        local d
        for d in "$HOME/.hermes/hermes-agent/node_modules" "$HOME/.hermes/hermes-agent/venv"; do
            [[ -d "$d" ]] || continue
            kb=$(du -sk "$d" 2>/dev/null | cut -f1)
            [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
            [[ "$kb" -eq 0 ]] && continue
            if rm -rf "${d:?}" 2>/dev/null; then
                total=$((total + kb)); ((cleaned++))
                echo -e "  ${GREEN}✓${NC} 已清理 ${d/#$HOME/~} ($(format_size_kb "$kb"))"
            else
                echo -e "  ${RED}✗${NC} 清理失败: ${d/#$HOME/~}"
            fi
        done
    fi

    if pgrep -f "codex" >/dev/null 2>&1; then
        echo -e "  ${YELLOW}⏭${NC} Codex 正在运行，跳过 ~/.codex/packages"
    elif [[ -d "$HOME/.codex/packages" ]]; then
        kb=$(du -sk "$HOME/.codex/packages" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if [[ "$kb" -gt 0 ]] && rm -rf "${HOME:?}/.codex/packages" 2>/dev/null; then
            total=$((total + kb)); ((cleaned++))
            echo -e "  ${GREEN}✓${NC} 已清理 ~/.codex/packages ($(format_size_kb "$kb"))"
        fi
    fi

    if pgrep -f "opencode" >/dev/null 2>&1; then
        echo -e "  ${YELLOW}⏭${NC} opencode 正在运行，跳过其二进制"
    elif [[ -d "$HOME/.local/share/opencode/bin" ]]; then
        kb=$(du -sk "$HOME/.local/share/opencode/bin" 2>/dev/null | cut -f1)
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if [[ "$kb" -gt 0 ]] && rm -rf "${HOME:?}/.local/share/opencode/bin" 2>/dev/null; then
            total=$((total + kb)); ((cleaned++))
            echo -e "  ${GREEN}✓${NC} 已清理 ~/.local/share/opencode/bin ($(format_size_kb "$kb"))"
        fi
    fi

    (( cleaned == 0 )) && echo -e "  - 无可清理的 Agent 运行时依赖"
    return 0
}

# AI 客户端统一入口: Codex/opencode/Qoder/TRAE/Hermes/Claude/Gemini/Comate 等
# 默认只清缓存/日志/临时文件; 体积大或含历史数据的项在交互时单独确认
cleanup_ai_clients() {
    cleanup_qoder_all
    # 仅截断日志/删快照/VACUUM，不删除会话历史
    cleanup_agent_session_caches
    [[ -d "$HOME/.codex" ]] && cleanup_codex_cli_cache
    [[ -d "$HOME/.claude" ]] && cleanup_claude_cache
    [[ -d "$HOME/.gemini" ]] && cleanup_gemini_cache
    [[ -d "$HOME/.trae-cn" ]] && cleanup_trae_cn_cache
    [[ -d "$HOME/.hermes" ]] && cleanup_hermes_cache
    cleanup_ai_app_caches
    if [[ -d "$HOME/Library/Application Support/Doubao" ]]; then
        cleanup_doubao_cache
    fi

    if [[ -t 0 || "${CLEANUP_CONFIRMED:-0}" == "1" ]]; then
        local trae_tools="$HOME/Library/Application Support/TRAE SOLO CN/ModularData/ai-agent/vm/tools"
        if [[ -d "$trae_tools" ]]; then
            if confirm_subitem "同时清理 TRAE AI Agent 沙箱工具链 (需重新下载)" "$(get_dir_size "$trae_tools")"; then
                cleanup_trae_agent_sandbox
            fi
        fi
        if [[ -d "$HOME/.local/share/uv/tools" ]]; then
            if confirm_subitem "同时清理 uv tool 工具 (保留 Python 解释器与项目 .venv)" "$(get_dir_size "$HOME/.local/share/uv/tools")"; then
                cleanup_uv_tool_data
            fi
        fi
        # 会话历史不可恢复: cleanup_codex_sessions 内部会单独确认, 此处不再重复询问
        [[ -d "$HOME/.codex/sessions" ]] && cleanup_codex_sessions
        if [[ -d "$HOME/.local/share/ai-hub" ]]; then
            local aihub_kb
            aihub_kb=$(ai_hub_node_modules_kb)
            if [[ "$aihub_kb" =~ ^[0-9]+$ ]] && [[ "$aihub_kb" -gt 0 ]]; then
                if confirm_subitem "同时清理 ai-hub 本地工具依赖 node_modules (重新 ai-hub 安装可恢复)" "$(format_size_kb "$aihub_kb")"; then
                    cleanup_ai_hub_node_modules
                fi
            fi
        fi
        # Hermes gateway 周期: 交互会话在跑 → hermes 相关大型项整体跳过;
        # 仅 gateway 守护在跑 → 询问一次「停止 gateway → 清理 → 自动重启」,
        # 之后依赖/pm 工具/安装目录才能真正清理 (gateway 占用 ~/.hermes/tools 与安装目录)
        local hermes_gw_stopped=0
        if hermes_interactive_running; then
            echo -e "  ${YELLOW}⏭${NC} Hermes 交互会话正在运行，跳过依赖/pm 工具/安装目录清理"
        elif hermes_gateway_running && [[ $BATCH_MODE -eq 0 && -t 0 ]]; then
            # gateway 停启是服务生命周期操作 (非文件删除), 即使扫描清单已确认也单独询问
            if confirm_action_always "停止 Hermes gateway 守护进程后清理大型项 (清理完自动重启 gateway)" ""; then
                if hermes_gateway_stop; then
                    hermes_gw_stopped=1
                    echo -e "  ${GREEN}✓${NC} Hermes gateway 已停止，开始清理"
                else
                    echo -e "  ${YELLOW}⏭${NC} gateway 停止失败，跳过相关清理"
                fi
            fi
        fi
        local ar_kb
        ar_kb=$(agent_runtime_dep_kb)
        if [[ "$ar_kb" =~ ^[0-9]+$ ]] && [[ "$ar_kb" -gt 0 ]]; then
            if confirm_subitem "同时清理 Agent 运行时依赖 (hermes/codex/opencode, 重装可恢复)" "$(format_size_kb "$ar_kb")"; then
                cleanup_agent_runtime_deps
            fi
        fi
        # Hermes pm 工具缓存 (chromium/uv/python 等版本化目录, hermes pm 可重新下载)
        if [[ -d "$HOME/.hermes/tools" ]]; then
            local hk=0 hdir hsize
            while IFS= read -r -d '' hdir; do
                hsize=$(du -sk "$hdir" 2>/dev/null | cut -f1)
                [[ "$hsize" =~ ^[0-9]+$ ]] && hk=$((hk + hsize))
            done < <(find "$HOME/.hermes/tools" -maxdepth 1 -mindepth 1 -type d -not -name '.*' -print0 2>/dev/null)
            if [[ "$hk" =~ ^[0-9]+$ && "$hk" -gt 0 ]]; then
                if confirm_subitem "同时清理 Hermes pm 工具缓存 (chromium/uv/python 等, 需 hermes pm 重新下载)" "$(format_size_kb "$hk")"; then
                    cleanup_hermes_tools
                fi
            fi
        fi
        # Hermes 安装事务残留 (~/.hermes/installs, 安装历史记录)
        if [[ -d "$HOME/.hermes/installs" ]]; then
            local ihk
            ihk=$(du -sk "$HOME/.hermes/installs" 2>/dev/null | cut -f1)
            if [[ "$ihk" =~ ^[0-9]+$ && "$ihk" -gt 0 ]]; then
                if confirm_subitem "同时清理 Hermes 安装事务残留 (~/.hermes/installs)" "$(format_size_kb "$ihk")"; then
                    if rm -rf "${HOME:?}/.hermes/installs/"* 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已清理 ~/.hermes/installs"
                    else
                        echo -e "  ${RED}✗${NC} 清理 installs 失败"
                    fi
                fi
            fi
        fi
        # Hermes 安装目录整体 (源码/venv/node_modules, 官方安装器重装恢复)
        # 警告: 删除后 hermes 命令立即不可用; 重装 = 官方安装脚本 (更新到同一状态),
        # 但新版要求 macOS 13+ (node 26 dyld), 旧系统重装会失败, 恢复前 hermes 停摆
        local hermes_install_deleted=0
        if [[ -d "$HOME/.hermes/hermes-agent" ]]; then
            local hakb
            hakb=$(du -sk "$HOME/.hermes/hermes-agent" 2>/dev/null | cut -f1)
            if [[ "$hakb" =~ ^[0-9]+$ && "$hakb" -gt 0 ]]; then
                if confirm_subitem "同时删除 Hermes 安装目录 (源码+venv, 重装恢复; hermes 将不可用直至重装)" "$(format_size_kb "$hakb")"; then
                    if hermes_busy; then
                        echo -e "  ${YELLOW}⏭${NC} Hermes 正在运行，跳过安装目录删除"
                    elif rm -rf "${HOME:?}/.hermes/hermes-agent" 2>/dev/null; then
                        echo -e "  ${GREEN}✓${NC} 已删除 ~/.hermes/hermes-agent ($(format_size_kb "$hakb"))"
                        hermes_install_deleted=1
                        echo -e "  ${YELLOW}提示${NC}: 重装 = bash \"ai/hermes-agent/hermes-agent.sh\" install; 配置在 ~/.hermes/config.yaml 不受影响"
                    else
                        echo -e "  ${RED}✗${NC} 删除安装目录失败 (可能被占用)"
                    fi
                fi
            fi
        fi
        # gateway 周期收尾: 重启 Hermes gateway (清理已完成, 恢复后台服务);
        # 若本次已删除安装目录, gateway 运行时文件不存在, 重启必然失败 — 跳过并提示重装后 launchd 自动拉起
        if [[ "${hermes_gw_stopped:-0}" == "1" ]]; then
            if [[ "${hermes_install_deleted:-0}" == "1" ]]; then
                echo -e "  ${YELLOW}提示${NC}: 本次已删除 Hermes 安装目录, gateway 暂不重启; 重装后 launchd (KeepAlive) 会自动拉起"
            else
                echo -e "\n${YELLOW}正在重启 Hermes gateway...${NC}"
                if hermes_gateway_start; then
                    sleep 2
                    if hermes_gateway_running; then
                        echo -e "  ${GREEN}✓${NC} Hermes gateway 已重启"
                    else
                        echo -e "  ${YELLOW}提示${NC}: gateway 尚未就绪，可手动: launchctl load ~/Library/LaunchAgents/ai.hermes.gateway.plist"
                    fi
                else
                    echo -e "  ${RED}✗${NC} gateway 重启失败，请手动: launchctl load ~/Library/LaunchAgents/ai.hermes.gateway.plist"
                fi
            fi
        fi
    fi
}

# Xcode 统一入口: 衍生数据/归档/设备支持/模拟器缓存 + CommandLineTools
# 注意: CommandLineTools 删除属于高风险操作, cleanup_xcode_clt 内部会强制确认
cleanup_xcode_all() {
    echo -e "\n${YELLOW}正在清理 Xcode 缓存与组件...${NC}"
    cleanup_xcode_derived_data
    local d
    for d in \
        "$HOME/Library/Developer/Xcode/iOS DeviceSupport" \
        "$HOME/Library/Developer/Xcode/watchOS DeviceSupport" \
        "$HOME/Library/Developer/Xcode/tvOS DeviceSupport" \
        "$HOME/Library/Developer/CoreSimulator/Caches" \
        "$HOME/Library/Caches/com.apple.dt.Xcode"; do
        [[ -d "$d" ]] || continue
        clear_dir_contents "$d" "${d/#$HOME/~}"
    done
    cleanup_xcode_clt
}

# 统计指定 Electron 应用列表的运行时缓存大小 (KB)
scan_electron_apps_kb() {
    local app sub d paths=()
    for app in "$@"; do
        d="$HOME/Library/Application Support/$app"
        [[ -d "$d" ]] || continue
        for sub in "${ELECTRON_SAFE_SUBS[@]}"; do
            [[ -d "$d/$sub" ]] || continue
            paths+=("$d/$sub")
        done
    done
    scan_paths_kb "${paths[@]}"
}

# 组合项扫描: 在子 shell 中复用单项 scan_item 的预估逻辑, 避免重复实现
scan_component_size() {    local f="$1"
    (
        export DISK_CLEAN_SCAN_ONLY=1
        scan_item "" "$f" ""
        printf '%s\n' "${SCAN_RESULT_SIZES[0]}"
    )
}

# 汇总多个大小文本 (1.2GB/300MB/4KB), 忽略"未估算/执行时扫描"
sum_scan_sizes() {
    printf '%s\n' "$@" | awk '
        {
            if ($0 ~ /^[0-9]+(\.[0-9]+)?(KB|MB|GB)$/) {
                unit = substr($0, length($0) - 1)
                num = substr($0, 1, length($0) - 2) + 0
                if (unit == "GB") kb += num * 1048576
                else if (unit == "MB") kb += num * 1024
                else kb += num
            }
        }
        END {
            if (kb >= 1048576) printf "%.1fGB", kb / 1048576
            else if (kb >= 1024) printf "%.1fMB", kb / 1024
            else printf "%dKB", kb
        }'
}

composite_scan_size() {
    local comp sizes=() partial=0 size total
    for comp in "$@"; do
        size=$(scan_component_size "$comp")
        [[ "$size" != *权限不足* ]] || partial=1
        sizes+=("$size")
    done
    total=$(sum_scan_sizes "${sizes[@]}")
    if [[ "$partial" -eq 1 ]]; then
        printf '%s（部分权限不足/未估算）\n' "$total"
    else
        printf '%s\n' "$total"
    fi
}


# 组合项: 应用缓存与容器 + 壁纸缓存
cleanup_app_caches_all_macos() {
    cleanup_all_app_caches_macos
    cleanup_wallpaper_cache
}

# 组合项: 办公软件 + 即时通讯缓存
cleanup_office_im_apps() {
    cleanup_office_apps
    cleanup_im_apps
}

# 组合项: 过期备份/残留应用数据 + 失效启动器图标
cleanup_residue_all_macos() {
    cleanup_orphans_backups
    cleanup_launchpad_entries
}

# 组合项: Hermes 失败安装残留 + 安装前空间回收
cleanup_hermes_all() {
    cleanup_hermes_install_residue
    cleanup_hermes_install_prep
}

# 组合项: 大文件扫描 + 重复文件检测 (只扫描不删除)
scan_large_and_duplicates() {
    scan_large_files
    detect_duplicate_files
}

# 12. macOS: 清理所有 / Linux: (同 10)
cleanup_all_macos() {
    echo -e "\n${YELLOW}正在执行全部 macOS 清理...${NC}"
    if confirm_action "执行所有清理项目"; then
        cleanup_ide_caches
        cleanup_all_app_caches_macos
        cleanup_updater_and_backup_residue
        cleanup_logs_diagnostics_audit
        cleanup_sys_tmp_update
        cleanup_var_folders_tmp
        cleanup_dev_caches_all
        cleanup_build_tool_caches
        cleanup_ai_clients
        cleanup_office_apps
        cleanup_im_apps
        cleanup_misc_app_caches
        cleanup_orphans_backups
        cleanup_browsers
        cleanup_downloads_history
        cleanup_empty_dirs
        cleanup_wallpaper_cache
        cleanup_garageband_logic
        cleanup_xcode_all
        cleanup_trash_dev_caches
        cleanup_old_installers
        echo -e "${GREEN}✓ 全部 macOS 清理完成${NC}"
    else
        echo -e "${YELLOW}已取消全部清理${NC}"
    fi
}

# ncdu 子菜单 - 选择扫描用户目录还是根目录
launch_ncdu_menu() {
    echo -e "\n${YELLOW}启动磁盘分析工具 (ncdu)${NC}"
    echo "请选择要扫描的目录:"
    echo "  1. 分析主目录 ($HOME) - 不需要管理员权限"
    echo "  2. 分析根目录 (/) - 需要管理员权限"
    echo "  0. 取消"
    
    read -p "请选择 (0-2): " ncdu_choice
    
    case "$ncdu_choice" in
        1)
            launch_ncdu_home
            ;;
        2)
            launch_ncdu_root
            ;;
        0)
            echo -e "${YELLOW}已取消${NC}"
            ;;
        *)
            echo -e "${RED}无效选择${NC}"
            ;;
    esac
}

# 启动 ncdu 分析主目录
launch_ncdu_home() {
    echo -e "\n${YELLOW}正在启动磁盘使用情况分析工具...${NC}"
    if command -v ncdu &> /dev/null; then
        if [[ -t 1 ]]; then
            echo -e "${YELLOW}启动 ncdu 分析主目录...${NC}"
            echo -e "${YELLOW}提示: 按 ? 键查看帮助，q 键退出${NC}"
            ncdu "$HOME"
        else
            echo -e "${RED}错误: 无法在当前环境中启动 ncdu，需要终端支持${NC}"
        fi
    else
        echo -e "${YELLOW}ncdu 未安装${NC}"
        echo "安装命令:"
        if [[ "$OS_TYPE" == "macOS" ]]; then
            echo "  brew install ncdu"
        else
            echo "  sudo apt install ncdu  (Ubuntu/Debian)"
            echo "  sudo dnf install ncdu  (CentOS/RHEL/Fedora)"
            echo "  sudo pacman -S ncdu    (Arch Linux)"
        fi
    fi
}

# 14/9. 启动 ncdu 分析根目录
launch_ncdu_root() {
    echo -e "\n${YELLOW}正在启动系统级磁盘使用情况分析...${NC}"
    if command -v ncdu &> /dev/null; then
        if [[ -t 1 ]]; then
            echo -e "${YELLOW}启动 ncdu 分析根目录 (需要管理员权限)...${NC}"
            echo -e "${YELLOW}提示: 按 ? 键查看帮助，q 键退出${NC}"
            ensure_sudo "ncdu /" || return 1
            sudo ncdu /
        else
            echo -e "${RED}错误: 无法在当前环境中启动 ncdu，需要终端支持${NC}"
        fi
    else
        echo -e "${YELLOW}ncdu 未安装${NC}"
        echo "安装命令:"
        if [[ "$OS_TYPE" == "macOS" ]]; then
            echo "  brew install ncdu"
        else
            echo "  sudo apt install ncdu  (Ubuntu/Debian)"
            echo "  sudo dnf install ncdu  (CentOS/RHEL/Fedora)"
            echo "  sudo pacman -S ncdu    (Arch Linux)"
        fi
    fi
}

# 0. 退出
exit_script() {
    echo -e "\n${GREEN}感谢使用磁盘清理工具！${NC}"
    echo -e "${GREEN}安全提示: 保持至少 10% 的磁盘空间可用有助于系统性能。${NC}"
    exit 0
}

# 扫描功能 - 获取所有可清理项目的大小

# 使用普通数组存储扫描结果（兼容 macOS 旧版 bash）
# 索引对应菜单编号，值对应大小
declare -a SCAN_RESULT_NAMES
declare -a SCAN_RESULT_SIZES

# 获取数组索引（将菜单编号映射到数组索引）
get_scan_index() {
    local num="$1"
    echo "$((num))"
}

# 扫描单个项目
scan_item() {
    local num="$1"
    local func="$2"
    local name="$3"
    local idx=$(get_scan_index "$num")
    
    SCAN_RESULT_NAMES[$idx]="$name"
    
    case "$func" in

        cfgmenu:*)
            # 配置菜单：按规则聚合估算，动作类型由配置决定
            SCAN_RESULT_SIZES[$idx]=$(cfg_menu_scan "${func#cfgmenu:}")
            return 0
            ;;

        "cleanup_launchpad_entries")
            local launchpad_count
            launchpad_count=$(run_launchpad_cleanup count) || { SCAN_RESULT_SIZES[$idx]="未估算"; return 0; }
            SCAN_RESULT_SIZES[$idx]="$launchpad_count 个疑似失效图标"
            ;;

        "cleanup_jenkins")
            # 需要外部指定任务全名 (JENKINS_CLEAN_JOBS) 才能估算; 未配置时显示提示而非"扫描失败"
            if [[ -z "${JENKINS_CLEAN_JOBS:-}" ]]; then
                SCAN_RESULT_SIZES[$idx]="需配置"
            else
                SCAN_RESULT_SIZES[$idx]=$(run_jenkins_cleanup --dry-run --summary 2>/dev/null) || SCAN_RESULT_SIZES[$idx]='扫描失败'
            fi
            ;;
        "cleanup_trash_dev_caches")
            local td_kb=0 d kb
            # 废纸篓
            if [[ "$OS_TYPE" == "macOS" ]]; then
                d="$HOME/.Trash"
            else
                d="$HOME/.local/share/Trash"
            fi
            [[ -d "$d" ]] && { kb=$(du -sk "$d" 2>/dev/null | cut -f1); [[ "$kb" =~ ^[0-9]+$ ]] && td_kb=$((td_kb + kb)); }
            # Playwright
            d="$HOME/.cache/ms-playwright"; [[ -d "$d" ]] && { kb=$(du -sk "$d" 2>/dev/null | cut -f1); [[ "$kb" =~ ^[0-9]+$ ]] && td_kb=$((td_kb + kb)); }
            # Ollama
            d="$HOME/.ollama"; [[ -d "$d" ]] && { kb=$(du -sk "$d" 2>/dev/null | cut -f1); [[ "$kb" =~ ^[0-9]+$ ]] && td_kb=$((td_kb + kb)); }
            # HuggingFace
            d="$HOME/.cache/huggingface"; [[ -d "$d" ]] && { kb=$(du -sk "$d" 2>/dev/null | cut -f1); [[ "$kb" =~ ^[0-9]+$ ]] && td_kb=$((td_kb + kb)); }
            # Rustup downloads
            d="$HOME/.rustup/downloads"; [[ -d "$d" ]] && { kb=$(du -sk "$d" 2>/dev/null | cut -f1); [[ "$kb" =~ ^[0-9]+$ ]] && td_kb=$((td_kb + kb)); }
            # Spotify cache
            d="$HOME/Library/Application Support/Spotify/Cache"; [[ -d "$d" ]] && { kb=$(du -sk "$d" 2>/dev/null | cut -f1); [[ "$kb" =~ ^[0-9]+$ ]] && td_kb=$((td_kb + kb)); }
            if [[ $td_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$td_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_all_app_caches_macos")
            # ~/Library/Caches: 清理函数会删除所有内容，报告完整大小
            local size1=$(get_dir_size "$HOME/Library/Caches")
            # ~/Library/Containers: 只删 Cache.db 和 Caches 子目录，只统计这些的大小
            local containers_cache_kb=0
            if [[ -d "$HOME/Library/Containers" ]]; then
                # 匹配的 Caches 已由 du 递归统计，不再 find 遍历其内部。
                containers_cache_kb=$(scan_find_kb "$HOME/Library/Containers" \( -name "Cache.db" -o -name "Caches" -type d \) -prune)
            fi
            local size2
            if [[ $containers_cache_kb -gt 0 ]]; then
                size2=$(awk -v k="$containers_cache_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                size2="0KB"
            fi
            # ~/Library/Mail: 只清理 V 目录下的 Envelope Index 等缓存
            local mail_cache_kb=0
            if [[ -d "$HOME/Library/Mail" ]]; then
                mail_cache_kb=$(scan_find_kb "$HOME/Library/Mail" \( -name "Envelope Index" -o -name "Envelope Index-shm" -o -name "Envelope Index-wal" \))
            fi
            local size3
            if [[ $mail_cache_kb -gt 0 ]]; then
                size3=$(awk -v k="$mail_cache_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                size3="0KB"
            fi
            SCAN_RESULT_SIZES[$idx]=$(echo "$size1 $size2 $size3" | awk '{sum=0; for(i=1;i<=NF;i++){val=$i; while(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB)/)){m=substr(val,RSTART,RLENGTH); u=substr(m,match(m,/[A-Z]/)); n=substr(m,1,match(m,/[A-Z]/)-1)+0; if(u=="GB") sum+=n*1024; else if(u=="MB") sum+=n; else if(u=="KB") sum+=n/1024; val=substr(val,RSTART+RLENGTH)}} if(sum>=1024) printf "%.1fGB", sum/1024; else if(sum>0) printf "%.1fMB", sum; else print "0KB"}')
            ;;
        "cleanup_all_logs_states_macos")
            local size1=$(get_dir_size "/Library/Logs/DiagnosticReports")
            local size2=$(get_dir_size "$HOME/Library/Logs")
            local size3=$(get_dir_size "$HOME/Library/Autosave Information")
            local size4=$(get_dir_size "$HOME/Library/Saved Application State")
            SCAN_RESULT_SIZES[$idx]=$(echo "$size1 $size2 $size3 $size4" | awk '{sum=0; for(i=1;i<=NF;i++){val=$i; while(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB)/)){m=substr(val,RSTART,RLENGTH); u=substr(m,match(m,/[A-Z]/)); n=substr(m,1,match(m,/[A-Z]/)-1)+0; if(u=="GB") sum+=n*1024; else if(u=="MB") sum+=n; else if(u=="KB") sum+=n/1024; val=substr(val,RSTART+RLENGTH)}} if(sum>=1024) printf "%.1fGB", sum/1024; else if(sum>0) printf "%.1fMB", sum; else print "0KB"}')
            ;;
        "cleanup_sys_tmp_update")
            local size1=$(get_dir_size "/tmp")
            local size2=$(get_dir_size "/Library/Caches/com.apple.SoftwareUpdate")
            SCAN_RESULT_SIZES[$idx]=$(echo "$size1 $size2" | awk '{sum=0; for(i=1;i<=NF;i++){val=$i; while(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB)/)){m=substr(val,RSTART,RLENGTH); u=substr(m,match(m,/[A-Z]/)); n=substr(m,1,match(m,/[A-Z]/)-1)+0; if(u=="GB") sum+=n*1024; else if(u=="MB") sum+=n; else if(u=="KB") sum+=n/1024; val=substr(val,RSTART+RLENGTH)}} if(sum>=1024) printf "%.1fGB", sum/1024; else if(sum>0) printf "%.1fMB", sum; else print "0KB"}')
            ;;
        "cleanup_dev_caches")
            local brew_size="0KB"
            if command -v brew &> /dev/null; then
                local brew_cache
                brew_cache=$(brew --cache 2>/dev/null)
                [[ -n "$brew_cache" && -e "$brew_cache" ]] && brew_size=$(get_dir_size "$brew_cache")
            fi
            
            local npm_size="0KB"
            if command -v npm &> /dev/null; then
                local npm_cache=$(npm config get cache 2>/dev/null)
                [[ -n "$npm_cache" && -d "$npm_cache" ]] && npm_size=$(get_dir_size "$npm_cache")
            fi
            
            local docker_size="0KB"
            if command -v docker &> /dev/null && docker info >/dev/null 2>&1; then
                docker_size=$(docker system df 2>/dev/null | awk 'NR>1 {print $4}' | awk '{val=$1; if(match(val,/[0-9]+(\.[0-9]+)?(KB|MB|GB|B)/)){m=substr(val,RSTART,RLENGTH); u=substr(m,match(m,/[A-Z]/)); n=substr(m,1,match(m,/[A-Z]/)-1)+0; if(u=="GB") sum+=n*1024; else if(u=="MB") sum+=n; else if(u=="KB") sum+=n/1024; else if(u=="B") sum+=n/1024/1024}} END{if(sum>=1024) printf "%.1fGB", sum/1024; else if(sum>0) printf "%.1fMB", sum; else print "0KB"}')
            fi
            
            SCAN_RESULT_SIZES[$idx]=$(echo "$brew_size $npm_size $docker_size" | awk '{sum=0; for(i=1;i<=NF;i++){val=$i; while(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB)/)){m=substr(val,RSTART,RLENGTH); u=substr(m,match(m,/[A-Z]/)); n=substr(m,1,match(m,/[A-Z]/)-1)+0; if(u=="GB") sum+=n*1024; else if(u=="MB") sum+=n; else if(u=="KB") sum+=n/1024; val=substr(val,RSTART+RLENGTH)}} if(sum>=1024) printf "%.1fGB", sum/1024; else if(sum>0) printf "%.1fMB", sum; else print "0KB"}')
            ;;
        "cleanup_dot_cache_dev")
            local total_kb=0
            local dot_subs=(uv codex-runtimes puppeteer chrome-devtools-mcp node opencode vscode-ripgrep netscan)
            for sub in "${dot_subs[@]}"; do
                local sd="$HOME/.cache/$sub"
                [[ -d "$sd" ]] || continue
                local skb
                skb=$(du -sk "$sd" 2>/dev/null | cut -f1)
                [[ "$skb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + skb))
            done
            if [[ $total_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$total_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_chrome_code_sign_clones")
            local chrome_clone_dir
            chrome_clone_dir="$(chrome_code_sign_clone_dir || true)"
            if [[ -n "$chrome_clone_dir" && -d "$chrome_clone_dir" ]]; then
                SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$chrome_clone_dir")
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_gradle_cache")
            local total_kb=0
            for gsub in caches wrapper/dists; do
                local gd="$HOME/.gradle/$gsub"
                [[ -d "$gd" ]] || continue
                local gkb
                gkb=$(du -sk "$gd" 2>/dev/null | cut -f1)
                [[ "$gkb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + gkb))
            done
            if [[ $total_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$total_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_cargo_cache")
            local total_kb=0
            for csub in cache src; do
                local cd="$HOME/.cargo/registry/$csub"
                [[ -d "$cd" ]] || continue
                local ckb
                ckb=$(du -sk "$cd" 2>/dev/null | cut -f1)
                [[ "$ckb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + ckb))
            done
            if [[ $total_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$total_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_go_cache")
            local total_kb=0
            local go_root="${GOPATH:-$HOME/go}"
            for gsub in pkg/mod pkg/sumdb bin; do
                local gd="$go_root/$gsub"
                [[ -d "$gd" ]] || continue
                local gkb
                gkb=$(du -sk "$gd" 2>/dev/null | cut -f1)
                [[ "$gkb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + gkb))
            done
            if [[ $total_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$total_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_vscode_extension_cache")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/Library/Application Support/Code/CachedExtensionVSIXs")
            ;;
        "cleanup_maven_repo")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/.m2/repository")
            ;;
        "cleanup_xcode_derived_data")
            local size1=$(get_dir_size "$HOME/Library/Developer/Xcode/DerivedData")
            local size2=$(get_dir_size "$HOME/Library/Developer/Xcode/Archives")
            SCAN_RESULT_SIZES[$idx]=$(echo "$size1 $size2" | awk '{sum=0; for(i=1;i<=NF;i++){val=$i; while(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB)/)){m=substr(val,RSTART,RLENGTH); u=substr(m,match(m,/[A-Z]/)); n=substr(m,1,match(m,/[A-Z]/)-1)+0; if(u=="GB") sum+=n*1024; else if(u=="MB") sum+=n; else if(u=="KB") sum+=n/1024; val=substr(val,RSTART+RLENGTH)}} if(sum>=1024) printf "%.1fGB", sum/1024; else if(sum>0) printf "%.1fMB", sum; else print "0KB"}')
            ;;
        "cleanup_downloads_history")
            local size1=$(get_dir_size "$HOME/Downloads")
            local size2="0KB"
            if [[ -f "$HOME/Library/Safari/Downloads.plist" ]]; then size2=$(get_dir_size "$HOME/Library/Safari/Downloads.plist"); fi
            SCAN_RESULT_SIZES[$idx]=$(echo "$size1 $size2" | awk '{sum=0; for(i=1;i<=NF;i++){val=$i; while(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB)/)){m=substr(val,RSTART,RLENGTH); u=substr(m,match(m,/[A-Z]/)); n=substr(m,1,match(m,/[A-Z]/)-1)+0; if(u=="GB") sum+=n*1024; else if(u=="MB") sum+=n; else if(u=="KB") sum+=n/1024; val=substr(val,RSTART+RLENGTH)}} if(sum>=1024) printf "%.1fGB", sum/1024; else if(sum>0) printf "%.1fMB", sum; else print "0KB"}')
            ;;
        "cleanup_orphan_appdata")
            # 扫描阶段：调用函数（scan-only 模式只算大小，不弹 TUI、不删）
            # 函数写入 SCAN_RESULT_SIZES[0]，复制到当前项编号
            cleanup_orphan_appdata
            SCAN_RESULT_SIZES[$idx]="${SCAN_RESULT_SIZES[0]:-0KB}"
            ;;
        "cleanup_audit_logs")
            SCAN_RESULT_SIZES[$idx]=$(scan_protected_dir_size /private/var/audit)
            ;;
        "cleanup_system_diagnostics")
            SCAN_RESULT_SIZES[$idx]=$(scan_protected_dir_size /private/var/db/diagnostics)
            ;;
        "cleanup_expired_backups")
            local total_kb=0
            shopt -s nullglob
            for bd in "$HOME"/open-webui.backup.*; do
                [[ -d "$bd" ]] || continue
                local bkb
                bkb=$(du -sk "$bd" 2>/dev/null | cut -f1)
                [[ "$bkb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + bkb))
            done
            shopt -u nullglob
            if [[ $total_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$total_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_qoder_cache")
            local qkb=0
            for qd in "$HOME/.qoder/cache" "$HOME/.qoder/tmp"; do
                [[ -d "$qd" ]] || continue
                local q
                q=$(du -sk "$qd" 2>/dev/null | cut -f1)
                [[ "$q" =~ ^[0-9]+$ ]] && qkb=$((qkb + q))
            done
            local qs
            qs=$(scan_find_kb "$HOME/.qoder/projects" -type f -name '*.jsonl' -mtime +30)
            [[ "$qs" =~ ^[0-9]+$ ]] && qkb=$((qkb + qs))
            if [[ $qkb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$qkb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_hermes_cache")
            local total_kb=0
            for hd in "$HOME/.hermes/cache" "$HOME/.hermes/hermes-agent/.git"; do
                [[ -e "$hd" ]] || continue
                local hkb
                hkb=$(du -sk "$hd" 2>/dev/null | cut -f1)
                [[ "$hkb" =~ ^[0-9]+$ ]] && total_kb=$((total_kb + hkb))
            done
            if [[ $total_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$total_kb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_hermes_install_residue")
            local residue_kb=0 residue_d residue_kb_one
            shopt -s nullglob
            for residue_d in "$HOME/.hermes"/hermes-agent.failed-* "$HOME/.cache/uv"; do
                [[ -e "$residue_d" ]] || continue
                residue_kb_one=$(du -sk "$residue_d" 2>/dev/null | cut -f1)
                [[ "$residue_kb_one" =~ ^[0-9]+$ ]] && residue_kb=$((residue_kb + residue_kb_one))
            done
            shopt -u nullglob
            if command -v brew >/dev/null 2>&1; then
                local residue_brew
                residue_brew=$(brew --cache 2>/dev/null || true)
                if [[ -d "$residue_brew" ]]; then
                    residue_kb_one=$(du -sk "$residue_brew" 2>/dev/null | cut -f1)
                    [[ "$residue_kb_one" =~ ^[0-9]+$ ]] && residue_kb=$((residue_kb + residue_kb_one))
                fi
            fi
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$residue_kb")
            ;;
        "cleanup_hermes_install_prep")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_hermes_install_residue cleanup_dot_cache_dev cleanup_build_tool_caches cleanup_trash_dev_caches)
            ;;
        "cleanup_var_folders_tmp")
            SCAN_RESULT_SIZES[$idx]=$(scan_protected_dir_size /private/var/folders)
            ;;
        "cleanup_eclipse_p2")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/.p2")
            ;;
        "cleanup_codex_sessions")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/.codex/sessions")
            ;;
        "cleanup_uv_tool_data")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/.local/share/uv/tools")
            ;;
        "cleanup_agent_session_caches")
            local akb=0
            local ak
            ak=$(find "$HOME/.local/state" -type f -name '*.log' -size +100M -exec du -k {} + 2>/dev/null | awk '{sum+=$1} END {print int(sum)}')
            [[ "$ak" =~ ^[0-9]+$ ]] && akb=$((akb + ak))
            if [[ -d "$HOME/.local/share/opencode/snapshot" ]]; then
                ak=$(du -sk "$HOME/.local/share/opencode/snapshot" 2>/dev/null | cut -f1)
                [[ "$ak" =~ ^[0-9]+$ ]] && akb=$((akb + ak))
            fi
            if [[ $akb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$akb" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_garageband_logic")
            local size1=$(get_dir_size "/Library/Application Support/GarageBand")
            local size2=$(get_dir_size "/Library/Application Support/Logic")
            SCAN_RESULT_SIZES[$idx]=$(echo "$size1 $size2" | awk '{sum=0; for(i=1;i<=NF;i++){val=$i; while(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB)/)){m=substr(val,RSTART,RLENGTH); u=substr(m,match(m,/[A-Z]/)); n=substr(m,1,match(m,/[A-Z]/)-1)+0; if(u=="GB") sum+=n*1024; else if(u=="MB") sum+=n; else if(u=="KB") sum+=n/1024; val=substr(val,RSTART+RLENGTH)}} if(sum>=1024) printf "%.1fGB", sum/1024; else if(sum>0) printf "%.1fMB", sum; else print "0KB"}')
            ;;
        "cleanup_xcode_clt")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "/Library/Developer/CommandLineTools")
            ;;
        "cleanup_wallpaper_cache")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/Library/Application Support/com.apple.wallpaper")
            ;;
        "cleanup_user_cache_menu")
            if [[ "$OS_TYPE" == "macOS" ]]; then
                SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/Library/Caches")
            else
                SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/.cache")
            fi
            ;;
        "cleanup_temp_menu")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "/tmp")
            ;;
        "cleanup_downloads")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/Downloads")
            ;;
        "cleanup_safari_history")
            if [[ -f "$HOME/Library/Safari/Downloads.plist" ]]; then
                SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/Library/Safari/Downloads.plist")
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_diagnostic_reports")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "/Library/Logs/DiagnosticReports")
            ;;
        "cleanup_software_update_cache")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "/Library/Caches/com.apple.SoftwareUpdate")
            ;;
        "cleanup_homebrew")
            if command -v brew &> /dev/null; then
                local brew_cache
                brew_cache=$(brew --cache 2>/dev/null)
                if [[ -n "$brew_cache" && -e "$brew_cache" ]]; then
                    SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$brew_cache")
                else
                    SCAN_RESULT_SIZES[$idx]="0KB"
                fi
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_npm_docker")
            local npm_size="0KB"
            local docker_size="0KB"
            if command -v npm &> /dev/null; then
                local npm_cache
                npm_cache=$(npm config get cache 2>/dev/null)
                [[ -n "$npm_cache" && -d "$npm_cache" ]] && npm_size=$(get_dir_size "$npm_cache")
            fi
            if command -v docker &> /dev/null; then
                if docker info >/dev/null 2>&1; then
                    docker_size=$(docker system df 2>/dev/null | awk 'NR>1 {print $4}' | awk '{
                        val=$1;
                        if(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB|B)/)) {
                            match_str = substr(val, RSTART, RLENGTH);
                            unit = substr(match_str, match(match_str, /[A-Z]/));
                            num = substr(match_str, 1, match(match_str, /[A-Z]/)-1) + 0;
                            if(unit == "GB") sum += num * 1024;
                            else if(unit == "MB") sum += num;
                            else if(unit == "KB") sum += num / 1024;
                            else if(unit == "B") sum += num / 1024 / 1024;
                        }
                    } END {
                        if (sum >= 1024) printf "%.1fGB", sum/1024;
                        else if (sum > 0) printf "%.1fMB", sum;
                        else print "0KB"
                    }')
                fi
            fi
            SCAN_RESULT_SIZES[$idx]=$(echo "$npm_size $docker_size" | awk '{
                sum = 0;
                for(i=1; i<=NF; i++) {
                    val = $i;
                    while(match(val, /[0-9]+(\.[0-9]+)?(KB|MB|GB)/)) {
                        match_str = substr(val, RSTART, RLENGTH);
                        num = substr(match_str, 1, match(match_str, /[A-Z]/)-1) + 0;
                        unit = substr(match_str, match(match_str, /[A-Z]/));
                        if(unit == "GB") sum += num * 1024;
                        else if(unit == "MB") sum += num;
                        else if(unit == "KB") sum += num / 1024;
                        val = substr(val, RSTART + RLENGTH);
                    }
                }
                if (sum >= 1024) printf "%.1fGB", sum/1024;
                else if (sum > 0) printf "%.1fMB", sum;
                else printf "0KB";
            }')
            ;;
        "cleanup_logs_autosave")
            local total_size=0
            local logs_size="0KB"
            local autosave_size="0KB"
            local saved_state_size="0KB"
            
            [[ -d "$HOME/Library/Logs" ]] && logs_size=$(get_dir_size "$HOME/Library/Logs")
            [[ -d "$HOME/Library/Autosave Information" ]] && autosave_size=$(get_dir_size "$HOME/Library/Autosave Information")
            [[ -d "$HOME/Library/Saved Application State" ]] && saved_state_size=$(get_dir_size "$HOME/Library/Saved Application State")
            
            # 取第一个非 0KB/N/A 的值
            if [[ "$logs_size" != "0KB" && "$logs_size" != "N/A" ]]; then
                SCAN_RESULT_SIZES[$idx]="$logs_size"
            elif [[ "$autosave_size" != "0KB" && "$autosave_size" != "N/A" ]]; then
                SCAN_RESULT_SIZES[$idx]="$autosave_size"
            elif [[ "$saved_state_size" != "0KB" && "$saved_state_size" != "N/A" ]]; then
                SCAN_RESULT_SIZES[$idx]="$saved_state_size"
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_containers_cache")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/Library/Containers")
            ;;
        "cleanup_mail_quicklook")
            local mail_size="0KB"
            local ql_size="0KB"
            [[ -d "$HOME/Library/Mail" ]] && mail_size=$(get_dir_size "$HOME/Library/Mail")
            [[ -d "$HOME/Library/Caches/com.apple.quicklook" ]] && ql_size=$(get_dir_size "$HOME/Library/Caches/com.apple.quicklook")
            
            if [[ "$mail_size" != "0KB" && "$mail_size" != "N/A" ]]; then
                SCAN_RESULT_SIZES[$idx]="$mail_size"
            elif [[ "$ql_size" != "0KB" && "$ql_size" != "N/A" ]]; then
                SCAN_RESULT_SIZES[$idx]="$ql_size"
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_linux_system_cache"|"cleanup_linux_specific"|"cleanup_package_manager_cache")
            local var_size=$(get_dir_size "/var/cache")
            local cache_size=$(get_dir_size "$HOME/.cache")
            if [[ "$var_size" != "0KB" && "$var_size" != "N/A" ]]; then
                SCAN_RESULT_SIZES[$idx]="$var_size"
            elif [[ "$cache_size" != "0KB" && "$cache_size" != "N/A" ]]; then
                SCAN_RESULT_SIZES[$idx]="$cache_size"
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "launch_ncdu_menu")
            SCAN_RESULT_SIZES[$idx]="工具"
            ;;
        "cleanup_all_macos"|"cleanup_all_linux")
            SCAN_RESULT_SIZES[$idx]="批量"
            ;;
        "cleanup_app_data_cache")
            local total_kb=0
            shopt -s nullglob
            local sub_patterns=("logs" "Logs" "*/logs" "*/Logs" "vm/images" "*/vm/images" "*/ai-agent/vm/images" "ModularData/ai-agent/vm/images")
            local dirs_to_scan=()
            for app_dir in "$HOME/Library/Application Support/"*; do
                if [[ -d "$app_dir" ]]; then
                    for pattern in "${sub_patterns[@]}"; do
                        for target_dir in "$app_dir"/$pattern; do
                            if [[ -d "$target_dir" ]]; then
                                local is_dup=0
                                for existing in "${dirs_to_scan[@]}"; do
                                    if [[ "$existing" == "$target_dir" ]]; then
                                        is_dup=1
                                        break
                                    fi
                                done
                                if [[ $is_dup -eq 0 ]]; then
                                    dirs_to_scan+=("$target_dir")
                                fi
                            fi
                        done
                    done
                fi
            done
            shopt -u nullglob
            if [[ ${#dirs_to_scan[@]} -gt 0 ]]; then
                for d in "${dirs_to_scan[@]}"; do
                    local size_kb
                    size_kb=$(du -sk "$d" 2>/dev/null | cut -f1)
                    if [[ "$size_kb" =~ ^[0-9]+$ ]]; then
                        total_kb=$((total_kb + size_kb))
                    fi
                done
            fi
            if [[ $total_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$total_kb" 'BEGIN {
                    if (k >= 1048576) printf "%.1fGB", k/1048576;
                    else if (k >= 1024) printf "%.1fMB", k/1024;
                    else printf "%dKB", k;
                }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_linux_system_cache")
            local _kb=0 _k
            for _d in /var/cache /opt/var/cache; do
                [[ -d "$_d" ]] || continue
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$_kb")
            ;;
        "cleanup_package_manager_cache")
            local _kb=0 _k
            for _d in /var/cache/apt/archives /var/cache/apt /var/cache/dnf /var/cache/yum /var/cache/pacman/pkg /var/cache/zypp; do
                [[ -d "$_d" ]] || continue
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done
            # apt lists 可重建
            [[ -d /var/lib/apt/lists ]] && { _k=$(du -sk /var/lib/apt/lists 2>/dev/null | cut -f1); [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k)); }
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$_kb")
            ;;
        "cleanup_linux_logs_crash")
            local _kb=0 _k
            # journald
            if command -v journalctl &>/dev/null; then
                local _jbytes
                _jbytes=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9]+' | head -1)
                # journalctl reports bytes-ish in some locales; safer to du the dirs
            fi
            for _d in /var/log/journal /run/log/journal /var/log /opt/var/log /var/crash /opt/var/crash; do
                [[ -e "$_d" ]] || continue
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$_kb")
            ;;
        "cleanup_linux_user_caches")
            local _kb=0 _k _d
            for _d in "$HOME/.cache" "$HOME/.cache/thumbnails" "$HOME/.thumbnails" "$HOME/.cache/fontconfig"; do
                [[ -d "$_d" ]] || continue
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done
            # Electron caches under ~/.config
            while IFS= read -r -d '' _d; do
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done < <(find "$HOME/.config" -maxdepth 2 -type d \( -name "Cache" -o -name "Code Cache" -o -name "GPUCache" -o -name "CachedData" -o -name "CacheStorage" -o -name "DawnCache" -o -name "DawnWebGPUCache" \) -print0 2>/dev/null)
            # browser caches
            for _d in "$HOME/.cache/mozilla" "$HOME/.cache/google-chrome" "$HOME/.cache/chromium" "$HOME/.cache/microsoft-edge" "$HOME/.cache/BraveSoftware"; do
                [[ -d "$_d" ]] || continue
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done
            # Trash
            if [[ -d "$HOME/.local/share/Trash" ]]; then
                _k=$(du -sk "$HOME/.local/share/Trash" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            fi
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$_kb")
            ;;
        "cleanup_system_tmp_linux")
            local _kb=0 _k _d
            for _d in /var/tmp /opt/var/tmp; do
                [[ -d "$_d" ]] || continue
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$_kb")
            ;;
        "cleanup_linux_app_residue")
            local _kb=0 _k
            for _d in "$HOME/.cache/JetBrains" "$HOME/.local/share/JetBrains" "$HOME/.deepinwine" "$HOME/.cache/wine"; do
                [[ -d "$_d" ]] || continue
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$_kb")
            ;;
        "cleanup_snap_flatpak_residue")
            local _kb=0 _k
            for _d in /var/lib/snapd/cache /opt/var/lib/snapd/cache "$HOME/.local/share/flatpak" "$HOME/.cache/flatpak"; do
                [[ -d "$_d" ]] || continue
                _k=$(du -sk "$_d" 2>/dev/null | cut -f1)
                [[ "$_k" =~ ^[0-9]+$ ]] && _kb=$((_kb + _k))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$_kb")
            ;;
        "cleanup_doubao_cache")
            local db_size=0
            local db_root="$HOME/Library/Application Support/Doubao"
            if [[ -d "$db_root" ]]; then
                for dsub in gecko_cache sdk_storage/log hot_fix sandbox_runtime installed_versions; do
                    local ddir="$db_root/$dsub"
                    [[ -d "$ddir" ]] || continue
                    local dkb
                    dkb=$(du -sk "$ddir" 2>/dev/null | cut -f1)
                    [[ "$dkb" =~ ^[0-9]+$ ]] && db_size=$((db_size + dkb))
                done
            fi
            if [[ $db_size -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$db_size" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_chrome_appdata_cache")
            local ch_size=0
            local ch_root="$HOME/Library/Application Support/Google/Chrome"
            if [[ -d "$ch_root" ]]; then
                for csub in component_crx_cache screen_ai optimization_guide_model_store WasmTtsEngine; do
                    local cdir="$ch_root/$csub"
                    [[ -d "$cdir" ]] || continue
                    local ckb
                    ckb=$(du -sk "$cdir" 2>/dev/null | cut -f1)
                    [[ "$ckb" =~ ^[0-9]+$ ]] && ch_size=$((ch_size + ckb))
                done
                local swd="$ch_root/Default/Service Worker/CacheStorage"
                if [[ -d "$swd" ]]; then
                    local swkb
                    swkb=$(du -sk "$swd" 2>/dev/null | cut -f1)
                    [[ "$swkb" =~ ^[0-9]+$ ]] && ch_size=$((ch_size + swkb))
                fi
            fi
            if [[ $ch_size -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$ch_size" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_wechat_cache")
            local wx_size=0
            local wx_root="$HOME/Library/Containers/com.tencent.xinWeChat/Data"
            if [[ -d "$wx_root" ]]; then
                local swx
                swx=$(find "$wx_root/Library/Application Support/com.tencent.xinWeChat" -type d -name "Stickers" 2>/dev/null | head -1)
                [[ -n "$swx" && -d "$swx" ]] && wx_size=$((wx_size + $(du -sk "$swx" 2>/dev/null | cut -f1)))
                local rwx
                rwx=$(find "$wx_root/Library/Application Support/com.tencent.xinWeChat" -type d -name "MMResourceMgr" 2>/dev/null | head -1)
                [[ -n "$rwx" && -d "$rwx" ]] && wx_size=$((wx_size + $(du -sk "$rwx" 2>/dev/null | cut -f1)))
                [[ -d "$wx_root/Library/Caches" ]] && wx_size=$((wx_size + $(du -sk "$wx_root/Library/Caches" 2>/dev/null | cut -f1)))
            fi
            if [[ $wx_size -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(awk -v k="$wx_size" 'BEGIN { if (k>=1048576) printf "%.1fGB", k/1048576; else if (k>=1024) printf "%.1fMB", k/1024; else printf "%dKB", k }')
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_trae_agent_sandbox")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/Library/Application Support/TRAE SOLO CN/ModularData/ai-agent/vm/tools")
            ;;
        "cleanup_electron_app_caches")
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$(scan_electron_apps_kb "${IDE_ELECTRON_APPS[@]}")")
            ;;
        "cleanup_ai_app_caches")
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$(scan_electron_apps_kb "${AI_ELECTRON_APPS[@]}")")
            ;;
        "cleanup_jetbrains_caches")
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$(jetbrains_cache_kb)")
            ;;
        "cleanup_sublime_caches")
            local sb_kb=0 sb_d sb_k
            shopt -s nullglob
            for sb_d in "$HOME/Library/Caches/com.sublimetext."*; do
                [[ -d "$sb_d" ]] || continue
                sb_k=$(du -sk "$sb_d" 2>/dev/null | cut -f1)
                [[ "$sb_k" =~ ^[0-9]+$ ]] && sb_kb=$((sb_kb + sb_k))
            done
            shopt -u nullglob
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$sb_kb")
            ;;
        "cleanup_codex_cli_cache")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/.codex/cache")
            ;;
        "cleanup_claude_cache")
            local cl_kb=0 cl_d cl_k
            for cl_d in "$HOME/.claude/cache" "$HOME/.claude/shell-snapshots"; do
                [[ -d "$cl_d" ]] || continue
                cl_k=$(du -sk "$cl_d" 2>/dev/null | cut -f1)
                [[ "$cl_k" =~ ^[0-9]+$ ]] && cl_kb=$((cl_kb + cl_k))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$cl_kb")
            ;;
        "cleanup_gemini_cache")
            SCAN_RESULT_SIZES[$idx]=$(get_dir_size "$HOME/.gemini/tmp")
            ;;
        "cleanup_trae_cn_cache")
            local tc_kb=0 tc_d tc_k tc_part
            for tc_d in "$HOME/.trae-cn/hub_event_cache" "$HOME/.trae-cn/trae-browser-screenshots"; do
                [[ -d "$tc_d" ]] || continue
                tc_k=$(du -sk "$tc_d" 2>/dev/null | cut -f1)
                [[ "$tc_k" =~ ^[0-9]+$ ]] && tc_kb=$((tc_kb + tc_k))
            done
            for tc_part in "$HOME/Library/Application Support/Trae CN"/Partitions/*; do
                [[ -d "$tc_part" ]] || continue
                for tc_d in "$tc_part/Cache" "$tc_part/Code Cache" "$tc_part/GPUCache" "$tc_part/DawnGraphiteCache" "$tc_part/DawnWebGPUCache"; do
                    [[ -d "$tc_d" ]] || continue
                    tc_k=$(du -sk "$tc_d" 2>/dev/null | cut -f1)
                    [[ "$tc_k" =~ ^[0-9]+$ ]] && tc_kb=$((tc_kb + tc_k))
                done
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$tc_kb")
            ;;
        "cleanup_im_apps")
            local im_sizes=() im_kb=0 im_entry im_bid im_cache im_k
            im_sizes+=("$(composite_scan_size cleanup_wechat_cache)")
            for im_entry in "${IM_CONTAINER_APPS[@]}"; do
                im_bid="${im_entry%%::*}"
                for im_cache in "$HOME/Library/Containers/$im_bid/Data/Library/Caches" "$HOME/Library/Caches/$im_bid"; do
                    [[ -d "$im_cache" ]] || continue
                    im_k=$(du -sk "$im_cache" 2>/dev/null | cut -f1)
                    [[ "$im_k" =~ ^[0-9]+$ ]] && im_kb=$((im_kb + im_k))
                done
            done
            im_sizes+=("$(format_size_kb "$im_kb")")
            im_sizes+=("$(format_size_kb "$(scan_electron_apps_kb "${IM_ELECTRON_APPS[@]}")")")
            SCAN_RESULT_SIZES[$idx]=$(sum_scan_sizes "${im_sizes[@]}")
            ;;
        "cleanup_office_apps")
            local of_kb=0 of_root of_sub of_d of_k of_upd of_rule
            for of_root in "${OFFICE_ELECTRON_ROOTS[@]}"; do
                [[ -d "$of_root" ]] || continue
                for of_sub in "${OFFICE_ELECTRON_SUBS[@]}"; do
                    of_d="$of_root/$of_sub"
                    [[ -d "$of_d" ]] || continue
                    of_k=$(du -sk "$of_d" 2>/dev/null | cut -f1)
                    [[ "$of_k" =~ ^[0-9]+$ ]] && of_kb=$((of_kb + of_k))
                done
                while IFS= read -r of_upd; do
                    [[ -n "$of_upd" && -d "$of_upd" ]] || continue
                    of_k=$(du -sk "$of_upd" 2>/dev/null | cut -f1)
                    [[ "$of_k" =~ ^[0-9]+$ ]] && of_kb=$((of_kb + of_k))
                done < <(find "$of_root" -maxdepth 2 -type d -name "auto-updater" 2>/dev/null)
            done
            for of_rule in "${OFFICE_CACHE_RULES[@]}"; do
                parse_office_rule "$of_rule"
                [[ -d "$OFF_PATH" ]] || continue
                of_k=$(du -sk "$OFF_PATH" 2>/dev/null | cut -f1)
                [[ "$of_k" =~ ^[0-9]+$ ]] && of_kb=$((of_kb + of_k))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$of_kb")
            ;;
        "cleanup_browsers")
            local br_kb=0 br_root br_sizes=()
            for br_root in \
                "$HOME/Library/Application Support/Google/Chrome" \
                "$HOME/Library/Application Support/Microsoft Edge" \
                "$HOME/Library/Application Support/BraveSoftware/Brave-Browser" \
                "$HOME/Library/Application Support/Arc/User Data" \
                "$HOME/Library/Application Support/Vivaldi" \
                "$HOME/Library/Application Support/Chromium" \
                "$HOME/Library/Application Support/com.operasoftware.Opera"; do
                br_kb=$((br_kb + $(chromium_browser_cache_kb "$br_root")))
            done
            br_kb=$((br_kb + $(firefox_cache_kb) + $(safari_cache_kb)))
            for br_root in \
                "$HOME/.bb-browser/browser/user-data" \
                "$HOME/.bb-browser/clean-profile" \
                "$HOME/.bb-browser/chrome-data" \
                "$HOME/.bb-browser/dingtalk-profile"; do
                br_kb=$((br_kb + $(chromium_browser_cache_kb "$br_root")))
            done
            br_sizes=("$(format_size_kb "$br_kb")" "$(composite_scan_size cleanup_chrome_code_sign_clones)")
            SCAN_RESULT_SIZES[$idx]=$(sum_scan_sizes "${br_sizes[@]}")
            ;;
        "cleanup_ide_caches")
            # CachedExtensionVSIXs 已包含在 Electron 白名单内; Eclipse P2 体积单独计入, 不重复统计
            local ide_sizes=() ide_kb=0 ide_k
            ide_sizes+=("$(format_size_kb "$(scan_electron_apps_kb "${IDE_ELECTRON_APPS[@]}")")")
            ide_sizes+=("$(composite_scan_size cleanup_jetbrains_caches cleanup_sublime_caches)")
            if [[ -d "$HOME/.p2" ]]; then
                ide_k=$(du -sk "$HOME/.p2" 2>/dev/null | cut -f1)
                [[ "$ide_k" =~ ^[0-9]+$ ]] && ide_kb=$ide_k
            fi
            [[ $ide_kb -gt 0 ]] && ide_sizes+=("$(format_size_kb "$ide_kb")")
            SCAN_RESULT_SIZES[$idx]=$(sum_scan_sizes "${ide_sizes[@]}")
            ;;
        "cleanup_misc_app_caches")
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$(scan_electron_apps_kb "${MISC_ELECTRON_APPS[@]}")")
            ;;
        "cleanup_logs_diagnostics_audit")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_all_logs_states_macos cleanup_system_diagnostics cleanup_audit_logs cleanup_system_var_logs)
            ;;
        "cleanup_temp_all")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_sys_tmp_update cleanup_var_folders_tmp cleanup_opt_tmp)
            ;;
        "cleanup_dev_caches_all")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_dev_caches cleanup_dot_cache_dev cleanup_npx_cache)
            ;;
        "cleanup_build_tool_caches")
            local bt_sizes=() bt_kb=0 bt_d bt_k
            bt_sizes+=("$(composite_scan_size cleanup_gradle_cache cleanup_cargo_cache cleanup_go_cache)")
            for bt_d in "$HOME/.nuget/packages" "$HOME/Library/Caches/composer" "$HOME/.composer/cache" "$HOME/Library/Caches/bazel" "$HOME/.cache/bazel" "$HOME/Library/Caches/Yarn" "$HOME/.cache/yarn" "$HOME/.bun/install/cache"; do
                [[ -d "$bt_d" ]] || continue
                bt_k=$(du -sk "$bt_d" 2>/dev/null | cut -f1)
                [[ "$bt_k" =~ ^[0-9]+$ ]] && bt_kb=$((bt_kb + bt_k))
            done
            bt_sizes+=("$(format_size_kb "$bt_kb")")
            SCAN_RESULT_SIZES[$idx]=$(sum_scan_sizes "${bt_sizes[@]}")
            ;;
        "cleanup_qoder_all")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_qoder_cache cleanup_qoder_cli_temp)
            ;;
        "cleanup_agent_data")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_codex_sessions cleanup_agent_session_caches)
            ;;
        "cleanup_ai_clients")
            local ac_sizes=() ac_kb
            ac_sizes+=("$(composite_scan_size cleanup_qoder_all cleanup_agent_session_caches cleanup_codex_cli_cache cleanup_claude_cache cleanup_gemini_cache cleanup_trae_cn_cache cleanup_hermes_cache cleanup_ai_app_caches cleanup_doubao_cache)")
            ac_kb=$(ai_hub_node_modules_kb)
            [[ "$ac_kb" =~ ^[0-9]+$ ]] && [[ "$ac_kb" -gt 0 ]] && ac_sizes+=("$(format_size_kb "$ac_kb")")
            ac_kb=$(agent_runtime_dep_kb)
            [[ "$ac_kb" =~ ^[0-9]+$ ]] && [[ "$ac_kb" -gt 0 ]] && ac_sizes+=("$(format_size_kb "$ac_kb")")
            SCAN_RESULT_SIZES[$idx]=$(sum_scan_sizes "${ac_sizes[@]}")
            ;;
        "cleanup_xcode_all")
            local xc_kb=0 xc_d xc_k
            for xc_d in \
                "$HOME/Library/Developer/Xcode/DerivedData" \
                "$HOME/Library/Developer/Xcode/Archives" \
                "$HOME/Library/Developer/Xcode/iOS DeviceSupport" \
                "$HOME/Library/Developer/Xcode/watchOS DeviceSupport" \
                "$HOME/Library/Developer/Xcode/tvOS DeviceSupport" \
                "$HOME/Library/Developer/CoreSimulator/Caches" \
                "$HOME/Library/Caches/com.apple.dt.Xcode"; do
                [[ -d "$xc_d" ]] || continue
                xc_k=$(du -sk "$xc_d" 2>/dev/null | cut -f1)
                [[ "$xc_k" =~ ^[0-9]+$ ]] && xc_kb=$((xc_kb + xc_k))
            done
            if [[ -d /Library/Developer/CommandLineTools ]]; then
                xc_k=$(du -sk /Library/Developer/CommandLineTools 2>/dev/null | cut -f1)
                [[ "$xc_k" =~ ^[0-9]+$ ]] && xc_kb=$((xc_kb + xc_k))
            fi
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$xc_kb")
            ;;
        "cleanup_orphans_backups")
            # cleanup_orphan_appdata 扫描时返回"执行时扫描", 需保留该标记
            local ob_sizes=()
            ob_sizes+=("$(scan_component_size cleanup_expired_backups)")
            ob_sizes+=("$(scan_component_size cleanup_orphan_appdata)")
            ob_sizes+=("$(scan_component_size cleanup_app_residue)")
            local has_unestimated=0
            for ob_s in "${ob_sizes[@]}"; do
                [[ "$ob_s" == "执行时扫描" ]] && { has_unestimated=1; break; }
            done
            if [[ $has_unestimated -eq 1 ]]; then
                SCAN_RESULT_SIZES[$idx]="执行时扫描"
            else
                SCAN_RESULT_SIZES[$idx]=$(sum_scan_sizes "${ob_sizes[@]}")
            fi
            ;;
        "cleanup_app_residue")
            local ar_kb=0 ar_installed ar_rule
            ar_installed=$(installed_app_bundle_ids)
            for ar_rule in "${APP_RESIDUE_RULES[@]}"; do
                parse_residue_rule "$ar_rule"
                ar_kb=$((ar_kb + $(app_residue_rule_kb "$RES_PATH_RE" "$RES_ID_RE" "$ar_installed")))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$ar_kb")
            ;;
        "cleanup_npx_cache")
            SCAN_RESULT_SIZES[$idx]=$(custom_rule_size_by_name "npx 缓存")
            ;;
        "cleanup_qoder_cli_temp")
            local qoder_kb=0 qoder_t k
            while IFS= read -r qoder_t; do
                [[ -n "$qoder_t" ]] || continue
                k=$(du -sk "$qoder_t" 2>/dev/null | cut -f1)
                [[ "$k" =~ ^[0-9]+$ ]] && qoder_kb=$((qoder_kb + k))
            done < <(qoder_cli_old_task_dirs)
            if [[ $qoder_kb -gt 0 ]]; then
                SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$qoder_kb")
            else
                SCAN_RESULT_SIZES[$idx]="0KB"
            fi
            ;;
        "cleanup_system_var_logs")
            local varlog_kb=0 vf vk
            for vf in /private/var/log/install.log /private/var/log/system.log /private/var/log/daily.out; do
                [[ -f "$vf" ]] || continue
                vk=$(du -k "$vf" 2>/dev/null | cut -f1)
                [[ "$vk" =~ ^[0-9]+$ ]] && varlog_kb=$((varlog_kb + vk))
            done
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$varlog_kb")
            ;;
        "cleanup_opt_tmp")
            SCAN_RESULT_SIZES[$idx]=$(custom_rule_size_by_name "/opt/tmp 过期部署包")
            ;;
        "cleanup_pnpm_store_full")
            SCAN_RESULT_SIZES[$idx]=$(custom_rule_size_by_name "pnpm store")
            ;;
        "cleanup_custom_rules")
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$(custom_rules_total_kb)")
            ;;
        "scan_large_files"|"detect_duplicate_files"|"cleanup_empty_dirs"|"cleanup_git_repos"|"cleanup_maven_old_versions")
            SCAN_RESULT_SIZES[$idx]="执行时扫描"
            ;;
        "cleanup_python_versions")
            SCAN_RESULT_SIZES[$idx]=$(python_versions_total_size)
            ;;
        "cleanup_updater_and_backup_residue")
            local ub_kb=0 ub_p ub_item_kb
            while IFS= read -r ub_p; do
                ub_item_kb=$(du -sk "$ub_p" 2>/dev/null | cut -f1)
                [[ "$ub_item_kb" =~ ^[0-9]+$ ]] && ub_kb=$((ub_kb + ub_item_kb))
            done < <(updater_backup_residue_list)
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$ub_kb")
            ;;
        "cleanup_rebuildable_artifacts")
            local ra_kb=0 ra_p ra_item_kb
            while IFS= read -r ra_p; do
                ra_item_kb=$(du -sk "$ra_p" 2>/dev/null | cut -f1)
                [[ "$ra_item_kb" =~ ^[0-9]+$ ]] && ra_kb=$((ra_kb + ra_item_kb))
            done < <(rebuildable_artifacts_list)
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$ra_kb")
            ;;
        "cleanup_orphan_ide_configs")
            local oc_kb=0 oc_p oc_item_kb
            while IFS= read -r oc_p; do
                oc_item_kb=$(du -sk "$oc_p" 2>/dev/null | cut -f1)
                [[ "$oc_item_kb" =~ ^[0-9]+$ ]] && oc_kb=$((oc_kb + oc_item_kb))
            done < <(orphan_ide_config_dirs)
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$oc_kb")
            ;;
        "cleanup_old_installers")
            local oi_kb=0 oi_p oi_item_kb
            while IFS= read -r oi_p; do
                oi_item_kb=$(du -sk "$oi_p" 2>/dev/null | cut -f1)
                [[ "$oi_item_kb" =~ ^[0-9]+$ ]] && oi_kb=$((oi_kb + oi_item_kb))
            done < <(old_installer_files)
            SCAN_RESULT_SIZES[$idx]=$(format_size_kb "$oi_kb")
            ;;
        "cleanup_app_caches_all_macos")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_all_app_caches_macos cleanup_wallpaper_cache)
            ;;
        "cleanup_office_im_apps")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_office_apps cleanup_im_apps)
            ;;
        "cleanup_residue_all_macos")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_orphans_backups cleanup_launchpad_entries)
            ;;
        "cleanup_hermes_all")
            SCAN_RESULT_SIZES[$idx]=$(composite_scan_size cleanup_hermes_install_residue cleanup_hermes_install_prep)
            ;;
        "scan_large_and_duplicates")
            SCAN_RESULT_SIZES[$idx]="执行时扫描"
            ;;
        "cleanup_desktop_entries")
            local de_count
            de_count=$(desktop_entry_candidates) || return 1
            de_count=$(printf '%s\n' "$de_count" | awk -F'\t' 'NF>=3{n++} END{print n+0}')
            SCAN_RESULT_SIZES[$idx]=$([[ "$de_count" -gt 0 ]] && echo "${de_count} 项" || echo "0KB")
            ;;
        *)
            SCAN_RESULT_SIZES[$idx]="未估算"
            ;;
    esac
    return 0
}

# 扫描所有项目
scan_all_items() {
    echo -e "${YELLOW}正在扫描可清理项目...${NC}"
    SCAN_RESULT_NAMES=()
    SCAN_RESULT_SIZES=()
    
    # 清理过期缓存
    clean_expired_cache
    
    for item in "${MENU_ITEMS[@]}"; do
        IFS='|' read -r num name default system func cat <<< "$item"
        [[ "$system" != "both" && "$system" != "$(echo "$OS_TYPE" | tr '[:upper:]' '[:lower:]')" ]] && continue
        [[ "$num" == "0" ]] && continue  # 跳过退出选项
        
        echo -n "."
        scan_item "$num" "$func" "$name"
    done
    echo ""
    echo -e "${GREEN}扫描完成!${NC}\n"
}

# 并行扫描功能 - 提升扫描速度

# 并行扫描项目（使用后台进程）
scan_items_parallel() {
    local items=("$@")
    local pids=()
    local tmp_dir="/tmp/disk_cleanup_scan_$$"
    
    mkdir -p "$tmp_dir"
    
    # 启动并行扫描
    for item in "${items[@]}"; do
        IFS='|' read -r num name default system func cat <<< "$item"
        [[ "$system" != "both" && "$system" != "$(echo "$OS_TYPE" | tr '[:upper:]' '[:lower:]')" ]] && continue
        [[ "$num" == "0" ]] && continue
        
        (
            local idx=$(get_scan_index "$num")
            local size="0KB"
            
            # 根据函数获取大小
            case "$func" in
                "cleanup_user_cache_menu")
                    if [[ "$OS_TYPE" == "macOS" ]]; then
                        size=$(get_dir_size "$HOME/Library/Caches")
                    else
                        size=$(get_dir_size "$HOME/.cache")
                    fi
                    ;;
                "cleanup_temp_menu")
                    size=$(get_dir_size "/tmp")
                    ;;
                "cleanup_downloads")
                    size=$(get_dir_size "$HOME/Downloads")
                    ;;
                *)
                    size=$(scan_item_and_get_size "$num" "$func")
                    ;;
            esac
            
            echo "$num|$size" > "$tmp_dir/$num"
        ) &
        pids+=($!)
    done
    
    # 等待所有扫描完成
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null
    done
    
    # 收集结果
    for item in "${items[@]}"; do
        IFS='|' read -r num name default system func cat <<< "$item"
        [[ -f "$tmp_dir/$num" ]] || continue
        
        local result=$(cat "$tmp_dir/$num")
        local result_num="${result%%|*}"
        local result_size="${result##*|}"
        
        local idx=$(get_scan_index "$num")
        SCAN_RESULT_NAMES[$idx]="$name"
        SCAN_RESULT_SIZES[$idx]="$result_size"
    done
    
    # 清理临时文件
    rm -rf "$tmp_dir"
}

# 扫描单项并返回大小
scan_item_and_get_size() {
    local num="$1"
    local func="$2"
    
    case "$func" in
        "cleanup_user_cache_menu")
            if [[ "$OS_TYPE" == "macOS" ]]; then
                get_dir_size "$HOME/Library/Caches"
            else
                get_dir_size "$HOME/.cache"
            fi
            ;;
        "cleanup_temp_menu")
            get_dir_size "/tmp"
            ;;
        "cleanup_downloads")
            get_dir_size "$HOME/Downloads"
            ;;
        "cleanup_homebrew")
            if command -v brew &> /dev/null; then
                local brew_cache
                brew_cache=$(brew --cache 2>/dev/null)
                if [[ -n "$brew_cache" && -e "$brew_cache" ]]; then
                    get_dir_size "$brew_cache"
                else
                    echo "0KB"
                fi
            else
                echo "0KB"
            fi
            ;;
        "cleanup_python_versions")
            python_versions_total_size
            ;;
        *)
            echo "0KB"
            ;;
    esac
}

# 智能排序功能 - 优先显示大文件

# 按大小排序扫描结果（从大到小）
sort_scan_results_by_size() {
    local sorted_indices=()
    
    # 创建临时数组用于排序
    declare -a size_values
    declare -a item_indices
    
    for item in "${MENU_ITEMS[@]}"; do
        IFS='|' read -r num name default system func cat <<< "$item"
        [[ "$system" != "both" && "$system" != "$(echo "$OS_TYPE" | tr '[:upper:]' '[:lower:]')" ]] && continue
        [[ "$num" == "0" ]] && continue
        
        local idx=$(get_scan_index "$num")
        local size="${SCAN_RESULT_SIZES[$idx]:-0KB}"
        
        # 转换为 KB 数值用于排序
        local size_kb=0
        if [[ "$size" =~ ^([0-9.]+)(GB|MB|KB)$ ]]; then
            local num_part="${BASH_REMATCH[1]}"
            local unit="${BASH_REMATCH[2]}"
            case "$unit" in
                GB) size_kb=$(awk -v n="$num_part" 'BEGIN {printf "%.0f", n*1048576}') ;;
                MB) size_kb=$(awk -v n="$num_part" 'BEGIN {printf "%.0f", n*1024}') ;;
                KB) size_kb=$(awk -v n="$num_part" 'BEGIN {printf "%.0f", n}') ;;
            esac
        fi
        
        size_values+=("$size_kb")
        item_indices+=("$num")
    done
    
    # 冒泡排序（从大到小）
    local n=${#size_values[@]}
    for ((i=0; i<n-1; i++)); do
        for ((j=0; j<n-i-1; j++)); do
            if (( size_values[j] < size_values[j+1] )); then
                # 交换
                local tmp="${size_values[j]}"
                size_values[j]="${size_values[j+1]}"
                size_values[j+1]="$tmp"
                
                tmp="${item_indices[j]}"
                item_indices[j]="${item_indices[j+1]}"
                item_indices[j+1]="$tmp"
            fi
        done
    done
    
    # 返回排序后的索引
    SORTED_ITEM_INDICES=("${item_indices[@]}")
}

# 显示排序后的扫描结果
display_sorted_scan_results() {
    sort_scan_results_by_size
    
    echo -e "${YELLOW}扫描结果 (按大小排序，大文件优先):${NC}\n"
    
    SELECTED_ITEMS=()
    
    for num in "${SORTED_ITEM_INDICES[@]}"; do
        local idx=$(get_scan_index "$num")
        local name="${SCAN_RESULT_NAMES[$idx]}"
        local size="${SCAN_RESULT_SIZES[$idx]}"
        local marker=" "
        
        # 有内容的默认勾选
        if is_selectable_scan_size "$size"; then
            # 查找对应的 func
            for item in "${MENU_ITEMS[@]}"; do
                IFS='|' read -r item_num item_name item_default item_system item_func <<< "$item"
                if [[ "$item_num" == "$num" ]]; then
                    case "$item_func" in
                        "cleanup_all_macos"|"cleanup_all_linux"|"launch_ncdu_menu")
                            ;;
                        *)
                            marker="*"
                            SELECTED_ITEMS+=($num)
                            ;;
                    esac
                    break
                fi
            done
        fi
        
        printf " [%s] %-2s %-40s " "$marker" "$num" "$name"
        echo -e "${YELLOW}${size}${NC}"
    done
    
    echo ""
    echo -e "${BLUE}提示:${NC}"
    echo "  • 输入数字切换勾选状态 (如: 1,3,5 或 1 3 5)"
    echo "  • 输入 a 全选, 输入 n 取消全选"
    echo "  • 直接回车开始清理已勾选项目"
    echo "  • 输入 q 退出"
}

# 显示扫描结果并让用户选择
display_scan_results() {
    echo -e "${YELLOW}扫描结果 (带 * 的将被清理):${NC}\n"
    
    # 清空之前的选择
    SELECTED_ITEMS=()
    
    local idx=0
    for item in "${MENU_ITEMS[@]}"; do
        IFS='|' read -r num name default system func cat <<< "$item"
        [[ "$system" != "both" && "$system" != "$(echo "$OS_TYPE" | tr '[:upper:]' '[:lower:]')" ]] && continue
        [[ "$num" == "0" ]] && continue
        
        local idx2=$(get_scan_index "$num")
        local size="${SCAN_RESULT_SIZES[$idx2]}"
        local marker=" "
        
        # 有内容的默认勾选，但排除特殊选项（清理所有、ncdu工具等）
        local should_select=0
        if is_selectable_scan_size "$size"; then
            # 排除"清理所有"和"ncdu"等特殊选项
            case "$func" in
                "cleanup_all_macos"|"cleanup_all_linux"|"launch_ncdu_menu")
                    should_select=0
                    ;;
                *)
                    should_select=1
                    ;;
            esac
        fi
        
        if [[ $should_select -eq 1 ]]; then
            marker="*"
            SELECTED_ITEMS+=($num)
        fi
        
        # 先打印基本信息，再单独打印带颜色的大小
        printf " [%s] %-2s %-40s " "$marker" "$num" "$name"
        echo -e "${YELLOW}${size}${NC}"
        ((idx++))
    done
    
    echo ""
    echo -e "${BLUE}提示:${NC}"
    echo "  • 输入数字切换勾选状态 (如: 1,3,5 或 1 3 5)"
    echo "  • 输入 a 全选, 输入 n 取消全选"
    echo "  • 直接回车开始清理已勾选项目"
    echo "  • 输入 q 退出"
}

# 切换项目的勾选状态
toggle_selection() {
    local num="$1"
    local found=0
    local new_selection=()
    
    # 检查是否已在选择列表中
    for item in "${SELECTED_ITEMS[@]}"; do
        if [[ "$item" == "$num" ]]; then
            found=1
        else
            new_selection+=($item)
        fi
    done
    
    # 如果未找到，添加；如果找到，移除（上面已处理）
    if [[ $found -eq 0 ]]; then
        new_selection+=($num)
    fi
    
    SELECTED_ITEMS=(${new_selection[@]})
}

# TUI 交互式菜单系统

# 扫描选中的项目 (并行加速)
scan_selected_workers() (
    local tmp_dir="$1" timeout="$2" max_jobs="$3" pid item item_num num name default system func idx elapsed
    local pids=() numbers=() started=() funcs=() names=()
    local i remaining next=0 completed=0 total=0
    # 每个扫描任务独立进程组，超时时连同 du/find 等子进程停止。
    # 关闭扫描子进程的 job control，让其后代留在同一组。
    set -m
    trap 'for pid in "${pids[@]}"; do
        [[ -n "$pid" ]] || continue
        kill -TERM -- "-$pid" 2>/dev/null || true
        kill -KILL -- "-$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    for item_num in "${SELECTED_ITEMS[@]}"; do
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            [[ "$num" == "$item_num" ]] || continue
            numbers+=("$num")
            funcs+=("$func")
            names+=("$name")
            break
        done
    done
    total=${#numbers[@]}
    remaining=0
    local scan_start=$SECONDS last_output=$SECONDS
    local progress_interval="${SCAN_PROGRESS_INTERVAL:-60}"
    [[ "$progress_interval" =~ ^[0-9]{1,5}$ ]] || progress_interval=60
    printf '并行扫描: %s 项，最多 %s 个任务同时运行\n' "$total" "$max_jobs"

    while (( completed < total )); do
        while (( next < total && remaining < max_jobs )); do
            num="${numbers[$next]}"
            func="${funcs[$next]}"
            name="${names[$next]}"
            (
                set +m
                export DISK_CLEAN_SCAN_ONLY=1
                idx=$(get_scan_index "$num")
                if scan_item "$num" "$func" "$name"; then
                    printf '%s\n' "${SCAN_RESULT_SIZES[$idx]:-未估算}" > "$tmp_dir/$num"
                else
                    printf '%s\n' "扫描失败" > "$tmp_dir/$num"
                fi
            ) </dev/null >/dev/null 2>&1 &
            pids[$next]=$!
            started[$next]=$SECONDS
            next=$((next + 1))
            remaining=$((remaining + 1))
        done
        for ((i=0; i<next; i++)); do
            pid="${pids[$i]}"
            [[ -n "$pid" ]] || continue
            elapsed=$((SECONDS - started[i]))
            if ! kill -0 "$pid" 2>/dev/null; then
                wait "$pid" 2>/dev/null || true
                [[ -s "$tmp_dir/${numbers[$i]}" ]] || printf '%s\n' "扫描失败" > "$tmp_dir/${numbers[$i]}"
                pids[$i]=""
            elif (( elapsed >= timeout )); then
                    kill -TERM -- "-$pid" 2>/dev/null || true
                    kill -KILL -- "-$pid" 2>/dev/null || true
                    wait "$pid" 2>/dev/null || true
                    printf '超时(>%ss)\n' "$timeout" > "$tmp_dir/${numbers[$i]}"
                    pids[$i]=""
            fi
            if [[ -z "${pids[$i]}" ]]; then
                completed=$((completed + 1))
                remaining=$((remaining - 1))
                printf '  [%s/%s] %s %s: %s (%ss)\n' "$completed" "$total" "${numbers[$i]}" "${names[$i]}" \
                    "$(cat "$tmp_dir/${numbers[$i]}" 2>/dev/null)" "$elapsed"
                last_output=$SECONDS
            fi
        done
        # 心跳: 仅在长时间没有任何输出时打印，避免某个慢项卡住时反复刷同一行
        if (( progress_interval > 0 && remaining > 0 && SECONDS - last_output >= progress_interval )); then
            local slowest=0 slow_num="" waited
            for ((i=0; i<next; i++)); do
                [[ -z "${pids[$i]}" ]] && continue
                waited=$((SECONDS - started[i]))
                if (( waited > slowest )); then slowest=$waited; slow_num="${numbers[$i]}"; fi
            done
            printf '  扫描中: 已完成 %s/%s，耗时 %ss；仍在扫描:' "$completed" "$total" "$((SECONDS - scan_start))"
            for ((i=0; i<next; i++)); do
                [[ -z "${pids[$i]}" ]] || printf ' %s' "${numbers[$i]}"
            done
            if [[ -n "$slow_num" ]]; then
                printf ' (最慢: %s 已 %ss)\n' "$slow_num" "$slowest"
            else
                printf '\n'
            fi
            last_output=$SECONDS
        fi
        (( completed < total )) || break
        (( next >= total || remaining >= max_jobs )) || continue
        sleep 0.2
    done
)

# 扫描并发度默认值: 按 CPU 核数 (2-8), 可用 SCAN_MAX_JOBS 覆盖
default_scan_jobs() {
    local n
    n=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
    [[ "$n" =~ ^[0-9]+$ ]] || n=4
    (( n < 2 )) && n=2
    (( n > 8 )) && n=8
    echo "$n"
}

scan_selected_items() {
    echo -e "\n${YELLOW}正在扫描选中的项目...${NC}"
    SCAN_RESULT_NAMES=()
    SCAN_RESULT_SIZES=()

    local tmp_dir timeout="${SCAN_ITEM_TIMEOUT:-300}" max_jobs="${SCAN_MAX_JOBS:-$(default_scan_jobs)}" scan_rc=0 scan_started=$SECONDS
    local item_num item num name default system func
    if [[ ! "$timeout" =~ ^[1-9][0-9]{0,5}$ ]]; then
        echo "SCAN_ITEM_TIMEOUT 必须为正整数" >&2
        return 2
    fi
    if [[ ! "$max_jobs" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]]; then
        echo "SCAN_MAX_JOBS 必须为 1-32 之间的整数" >&2
        return 2
    fi
    tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/disk_cleanup_scan.XXXXXX") || return 1
    # 所有工作进程均已重定向；屏蔽 Bash 的后台 job 状态通知。
    scan_selected_workers "$tmp_dir" "$timeout" "$max_jobs" 2>/dev/null || scan_rc=$?
    
    # 收集结果
    for item_num in "${SELECTED_ITEMS[@]}"; do
        local result_file="$tmp_dir/$item_num"
        [[ "$item_num" =~ ^[0-9]+$ ]] || continue
        local result_size
        result_size=$(cat "$result_file" 2>/dev/null) || result_size="扫描失败"
        local idx=$(get_scan_index "$item_num")
        # 从 MENU_ITEMS 查找名称
        local item_name=""
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            [[ "$num" == "$item_num" ]] && { item_name="$name"; break; }
        done
        SCAN_RESULT_NAMES[$idx]="$item_name"
        SCAN_RESULT_SIZES[$idx]="$result_size"
        rm -f -- "$result_file"
    done
    
    rmdir "$tmp_dir" || return 1
    [[ "$scan_rc" -eq 0 ]] || return "$scan_rc"
    echo ""
    echo -e "${GREEN}扫描完成! 总耗时 $((SECONDS - scan_started)) 秒${NC}\n"
}
# 批量执行模式标志
BATCH_MODE=0
# 预演模式（只扫描不删除）
DRY_RUN=0
# JSON 摘要输出（仅 stdout 输出单行 JSON，其他输出走 stderr）
JSON_OUTPUT=0
# cron 任务唯一标识（用于 install/remove/list 匹配）
CRON_MARKER="disk-clean.sh-auto"

# 显示帮助
show_help() {
    cat <<'EOF'
磁盘清理工具 - 用法

交互模式:
  ./disk-clean.sh                  启动交互式 TUI 菜单 (默认)

非交互模式 (按推荐执行, 适合定时/自动化):
  ./disk-clean.sh --safe           执行所有"默认选中"的安全清理项 (纯缓存无风险, 推荐; --auto 为别名)
  ./disk-clean.sh --all            执行所有菜单项 (含高风险/需提权操作, 不推荐定时使用)
  ./disk-clean.sh --run 1,2,6      按菜单编号执行, 逗号/空格分隔
  ./disk-clean.sh --run 17         清理重复/失效启动器入口 (.desktop)，系统级失效软链自动提权
  ./disk-clean.sh --run 8          macOS 清理过期备份/残留应用数据 + 失效 Launchpad 图标（逐项确认，先备份）
  ./disk-clean.sh --run 18         清理过期 Maven 失败下载标记（保留全部制品与来源元数据）
  ./disk-clean.sh --run 24         Hermes 失败安装残留与安装前可重建缓存回收
  ./disk-clean.sh --list           列出所有菜单项及编号/风险等级

Jenkins 专项（在线 API，不直接删除数据目录；需要管理员权限和 Python 3）:
  ./disk-clean.sh --jenkins --jenkins-jobs my-job --dry-run
  ./disk-clean.sh --jenkins --jenkins-jobs my-job --jenkins-days 0 --jenkins-keep 1
  --jenkins-url URL               默认 JENKINS_URL 或 http://localhost:8080
  --jenkins-jobs NAME[,NAME]      必须指定任务全名；不使用通配符
  --jenkins-keep N                保留最近 N 条构建，默认 2，最少 1
  --jenkins-days N                仅清理 N 天前的记录，默认 7；0 不限制年龄
  --jenkins-generated             同时清理闲置 Jenkins 工作区的 Maven target
  认证: JENKINS_AUTH_FILE 指向权限 600 的 user:token 文件，或设置 JENKINS_USER/JENKINS_API_TOKEN。
  保留最近成功和永久保留记录；跳过运行/排队任务、外部工作区和符号链接。

通用选项:
  ./disk-clean.sh --dry-run ...    预演模式: 只扫描不删除, 显示预计释放空间
  SCAN_ITEM_TIMEOUT=300           单项扫描超时秒数；扫描阶段不弹出 sudo 密码提示
  SCAN_MAX_JOBS=6                 最大并行扫描项数（1-32），避免磁盘 I/O 争用
  SCAN_PROGRESS_INTERVAL=60       扫描心跳间隔秒数，仅在长时间无输出时提示（0 关闭心跳）
  ./disk-clean.sh --json           stdout 仅输出单行 JSON 摘要；进度/日志输出到 stderr
  ./disk-clean.sh --quiet          静默模式: 减少输出, 仅输出摘要 (配合非交互)
  ./disk-clean.sh --check-config   只校验并打印内嵌清理配置（菜单/规则/提权/确认），不扫描不删除
  ./disk-clean.sh --help           显示此帮助

配置驱动清理 (新增清理项只改配置, 不写函数):
  规则与菜单内嵌在脚本顶部的 CLEAN_CONFIG_JSON，可整份拷贝到其他主机直接运行。
  菜单字段: id / num / title / category / platforms / default_checked / rules
  规则字段: id / name / path / action / confirm / older_than_days / age_env /
            max_depth / children / privilege / files[]
  动作类型: purge_children (清空目录内容) / delete_self (删除目录或文件本身) /
            match_files (按文件名前后缀正则+天数匹配) / purge_named_children (按子目录名白名单)
  提权三态: required 固定提权 / auto 扫描时探测可写性 / never 不提权
  依赖: 解析配置需要 jq 或 python3 之一；两者都缺时给出安装提示并仅使用内置菜单。

定时任务管理 (使用 crontab):
  ./disk-clean.sh --install-cron                    安装默认定时任务 (每周日凌晨3点, --safe)
  ./disk-clean.sh --install-cron --schedule "0 2 * * *"   自定义 cron 表达式
  ./disk-clean.sh --install-cron --mode auto             使用 --auto 代替 --safe
  ./disk-clean.sh --list-cron                      查看当前已安装的 disk-clean 定时任务
  ./disk-clean.sh --remove-cron                    移除所有 disk-clean 相关定时任务

退出码: 0=成功  1=部分失败  2=参数/环境错误
EOF
}

# 列出所有菜单项 (非交互可见)
list_menu_items() {
    echo "菜单项 (${OS_TYPE}):"
    echo "------------------------------------------------------------------"
    printf " %-3s %-6s %-40s %s\n" "编号" "默认" "名称" "分类"
    echo "------------------------------------------------------------------"
    local c item num name default system func cat ci=0
    for c in "${CATEGORIES[@]}"; do
        if [[ -n "${CATEGORY_HINTS[ci]:-}" ]]; then
            echo " [${c}] · ${CATEGORY_HINTS[ci]}"
        else
            echo " [${c}]"
        fi
        ci=$((ci + 1))
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            menu_item_available "$system" "$func" || continue
            [[ "$cat" == "$c" ]] || continue
            local marker=" "
            [[ "$default" == "true" ]] && marker="*"
            printf " %-3s %-6s %-40s %s\n" "$num" "$marker" "$name" "$func"
        done
    done
    echo " [控制]"
    for item in "${MENU_ITEMS[@]}"; do
        IFS='|' read -r num name default system func cat <<< "$item"
        [[ "$cat" == "控制" ]] || continue
        menu_item_available "$system" "$func" || continue
        printf " %-3s %-6s %-40s %s\n" "$num" " " "$name" "$func"
    done
    echo "------------------------------------------------------------------"
    echo "带 * 为默认选中项 (--safe 模式执行)"
}

# 按预设模式收集 SELECTED_ITEMS
collect_selected_items() {
    local mode="$1"  # default | safe | all | "1,2,6"
    SELECTED_ITEMS=()
    if [[ "$mode" == "safe" || "$mode" == "default" ]]; then
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            menu_item_available "$system" "$func" || continue
            [[ "$num" == "0" ]] && continue
            [[ "$default" == "true" ]] && SELECTED_ITEMS+=("$num")
        done
    elif [[ "$mode" == "all" ]]; then
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            menu_item_available "$system" "$func" || continue
            [[ "$num" == "0" ]] && continue
            # 组合项已包含全部单项，避免 --all 时重复执行
            [[ "$func" == "cleanup_all_macos" || "$func" == "cleanup_all_linux" ]] && continue
            SELECTED_ITEMS+=("$num")
        done
    else
        # 自定义编号: "1,2,6" 或 "1 2 6"；未知编号仅告警并跳过
        local IFS=', '
        local item num known=()
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num _ <<< "$item"
            known+=("$num")
        done
        for n in $mode; do
            [[ "$n" =~ ^[0-9]+$ ]] || continue
            if printf '%s\n' "${known[@]}" | grep -qx -- "$n"; then
                SELECTED_ITEMS+=("$n")
            else
                printf "  ${YELLOW}⚠ 未知编号 %s，已跳过（用 --list 查看可用编号）${NC}\n" "$n" >&2
            fi
        done
    fi
    CLEAN_REQUESTED_MODE="$mode"
}

json_escape() {
    local s="${1:-}"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

size_to_kb() {
    local size="${1:-0KB}"
    echo "$size" | awk '{
        val=$0
        sum=0
        while(match(val, /-?[0-9]+(\.[0-9]+)?(KB|MB|GB|B)/)) {
            m=substr(val,RSTART,RLENGTH)
            u=substr(m,match(m,/[A-Z]/))
            n=substr(m,1,match(m,/[A-Z]/)-1)+0
            if(u=="GB") sum+=n*1048576
            else if(u=="MB") sum+=n*1024
            else if(u=="KB") sum+=n
            else if(u=="B") sum+=n/1024
            val=substr(val,RSTART+RLENGTH)
        }
        printf "%.0f\n", sum
    }'
}

json_mode_name() {
    local mode="${1:-run}"
    case "$mode" in
        safe|default) echo "safe" ;;
        all) echo "all" ;;
        auto) echo "auto" ;;
        *) echo "run" ;;
    esac
}

freed_human_from_kb() {
    local freed_kb="${1:-0}"
    [[ "$freed_kb" =~ ^-?[0-9]+$ ]] || freed_kb=0
    if [[ "$freed_kb" -gt 0 ]]; then
        format_size_kb "$freed_kb"
    elif [[ "$freed_kb" -lt 0 ]]; then
        printf '减少 %s' "$(format_size_kb $((-freed_kb)))"
    else
        printf '0KB'
    fi
}

count_item_statuses() {
    local item_num idx status
    COUNT_SUCCESS=0
    COUNT_FAIL=0
    COUNT_SKIPPED=0
    for item_num in "${SELECTED_ITEMS[@]}"; do
        idx=$(get_scan_index "$item_num")
        status="${CLEAN_ITEM_STATUS[$idx]:-skip}"
        case "$status" in
            success) ((COUNT_SUCCESS++)) ;;
            fail) ((COUNT_FAIL++)) ;;
            *) ((COUNT_SKIPPED++)) ;;
        esac
    done
}

output_json_summary() {
    local success_count="${1:-0}"
    local fail_count="${2:-0}"
    local freed_kb="${3:-0}"
    local skipped_count="${4:-0}"
    local freed_human
    local mode dry
    local json=""

    [[ "$freed_kb" =~ ^-?[0-9]+$ ]] || freed_kb=0
    freed_human=$(freed_human_from_kb "$freed_kb")
    mode=$(json_mode_name "${CLEAN_REQUESTED_MODE:-run}")
    [[ "$DRY_RUN" -eq 1 ]] && dry=true || dry=false

    json="{\"mode\":\"$mode\",\"dry_run\":$dry,\"success\":$success_count,\"fail\":$fail_count,\"skipped\":$skipped_count,\"freed_human\":\"$(json_escape "$freed_human")\",\"freed_kb\":$freed_kb,\"items\":["
    local item_num idx name size status first=1
    for item_num in "${SELECTED_ITEMS[@]}"; do
        idx=$(get_scan_index "$item_num")
        name="${SCAN_RESULT_NAMES[$idx]}"
        size="${SCAN_RESULT_SIZES[$idx]}"
        status="${CLEAN_ITEM_STATUS[$idx]:-skip}"
        [[ -n "$name" ]] || name="未知项目"
        [[ -n "$size" ]] || size="0KB"
        [[ $first -eq 0 ]] && json+=","
        json+="{\"id\":$item_num,\"name\":\"$(json_escape "$name")\",\"size_human\":\"$(json_escape "$size")\",\"status\":\"$status\"}"
        first=0
    done
    json+="]}"
    printf '%s\n' "$json"
}

# 非交互执行核心 (BATCH_MODE=1, 逐项执行, 不进 TUI)
CLEAN_REQUESTED_MODE=""
declare -a CLEAN_ITEM_STATUS
JSON_SUMMARY_EMITTED=0

record_item_status() {
    local item_num="$1" status="$2" idx
    idx=$(get_scan_index "$item_num")
    CLEAN_ITEM_STATUS[$idx]="$status"
}

emit_json_summary_once() {
    local success_count="${1:-0}" fail_count="${2:-0}" freed_kb="${3:-0}" skipped_count="${4:-0}"
    if [[ "${JSON_OUTPUT:-0}" -eq 1 && "${JSON_SUMMARY_EMITTED:-0}" -eq 0 ]]; then
        JSON_SUMMARY_EMITTED=1
        if { true >&3; } 2>/dev/null; then
            output_json_summary "$success_count" "$fail_count" "$freed_kb" "$skipped_count" >&3
        else
            output_json_summary "$success_count" "$fail_count" "$freed_kb" "$skipped_count"
        fi
    fi
}

run_non_interactive() {
    if [[ ${#SELECTED_ITEMS[@]} -eq 0 ]]; then
        echo -e "${RED}错误: 没有可执行的清理项${NC}" >&2
        if [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
            CLEAN_ITEM_STATUS=()
            emit_json_summary_once 0 0 0 0
        fi
        return 2
    fi
    # 非交互模式: 精简输出；扫描进度不打印，仅输出选中项与最终摘要
    scan_selected_items >/dev/null || {
        local scan_rc=$?
        if [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
            # 扫描失败时，仍按请求的 items 输出 JSON（状态默认 skip）
            local i
            for i in "${!SELECTED_ITEMS[@]}"; do
                record_item_status "${SELECTED_ITEMS[$i]}" "skip"
            done
            count_item_statuses
            emit_json_summary_once "$COUNT_SUCCESS" "$COUNT_FAIL" 0 "$COUNT_SKIPPED"
        fi
        return $scan_rc
    }
    local total_size_str="0 MB"
    local sizes_to_sum=""
    local has_real=0
    for item_num in "${SELECTED_ITEMS[@]}"; do
        local idx=$(get_scan_index "$item_num")
        local name="${SCAN_RESULT_NAMES[$idx]}"
        local size="${SCAN_RESULT_SIZES[$idx]}"
        printf "  %-3s %-55s %s\n" "[$item_num]" "$name" "${size}"
        sizes_to_sum+="${size} "
        if [[ "$size" != "0KB" && "$size" != "N/A" && "$size" != "0B" ]]; then
            has_real=1
        fi
        record_item_status "$item_num" "skip"
    done
    if [[ -n "$sizes_to_sum" ]]; then
        total_size_str=$(sum_scan_sizes $sizes_to_sum)
    fi
    [[ "$has_real" -eq 1 ]] && echo -e "${YELLOW}预计可释放: ${total_size_str}${NC}"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        # 执行期扫描的清理项也要列出真实候选；函数在 DRY_RUN 下只读。
        local item entry num name default system func
        for item in "${SELECTED_ITEMS[@]}"; do
            for entry in "${MENU_ITEMS[@]}"; do
                IFS='|' read -r num name default system func cat <<< "$entry"
                [[ "$num" == "$item" ]] || continue
                case "$func" in
                    cleanup_desktop_entries|cleanup_maven_old_versions|cleanup_launchpad_entries)
                        if menu_item_available "$system" "$func"; then "$func" || return 1; fi ;;
                esac
                break
            done
        done
        echo -e "${GREEN}✓ 预演模式, 未执行任何删除操作${NC}"
        count_item_statuses
        # 预演不计算实际释放，按 0KB 输出（同源：数值+格式化字符串由同一来源生成）
        emit_json_summary_once "$COUNT_SUCCESS" "$COUNT_FAIL" 0 "$COUNT_SKIPPED"
        return 0
    fi

    echo -e "${YELLOW}开始执行清理...${NC}"
    BATCH_MODE=1
    CLEANUP_CONFIRMED=1   # --run/非交互模式: 用户已通过命令行/模式选择明确授权, 不再逐项重复询问
    local avail_before
    avail_before=$(df -k / 2>/dev/null | awk 'NR==2{print $4}')
    for item_num in "${SELECTED_ITEMS[@]}"; do
        if [[ "$CLI_QUIET" -eq 1 ]]; then
            execute_single_item "$item_num" >/dev/null 2>&1
        else
            execute_single_item "$item_num"
        fi
        # 记录每项执行状态：仅 status=fail 计入 fail；skip 保持 skip；成功为 success
        record_item_status "$item_num" "$LAST_ITEM_STATUS"
    done
    BATCH_MODE=0

    # 单行摘要：成功/失败/跳过 + 实际释放空间（同源：freed_kb 数值 + format_size_kb）
    local freed_kb=0
    local avail_after
    avail_after=$(df -k / 2>/dev/null | awk 'NR==2{print $4}')
    if [[ -n "$avail_before" && -n "$avail_after" && "$avail_before" =~ ^[0-9]+$ && "$avail_after" =~ ^[0-9]+$ ]]; then
        freed_kb=$((avail_after - avail_before))
    fi
    local freed_str
    freed_str=$(freed_human_from_kb "$freed_kb")

    count_item_statuses
    echo -e "${GREEN}执行完成${NC}: 成功=${COUNT_SUCCESS}, 跳过=${COUNT_SKIPPED}, 失败=${COUNT_FAIL}；实际释放: ${YELLOW}${freed_str}${NC}"
    log_action "INFO" "[非交互] mode=$CLI_MODE success=$COUNT_SUCCESS skip=$COUNT_SKIPPED fail=$COUNT_FAIL expected=$total_size_str freed_kb=$freed_kb freed=$freed_str"
    emit_json_summary_once "$COUNT_SUCCESS" "$COUNT_FAIL" "$freed_kb" "$COUNT_SKIPPED"
    [[ "$COUNT_FAIL" -eq 0 ]] && return 0 || return 1
}

# cron 定时任务管理
CRON_SCHEDULE_DEFAULT="0 3 * * 0"   # 默认: 每周日 03:00
CRON_MODE_DEFAULT="safe"            # 默认: --safe 模式 (最保守)

_install_cron_comment() {
    echo "# disk-clean.sh-auto (managed by disk-clean.sh --install-cron / --remove-cron, DO NOT EDIT MANUALLY)"
}

# 检查 cron 条目是否已存在 (避免重复安装)
cron_has_entry() {
    crontab -l 2>/dev/null | grep -Fq "$CRON_MARKER"
}

list_cron() {
    echo -e "${BLUE}当前 disk-clean.sh 相关 cron 任务:${NC}"
    local entries
    entries=$(crontab -l 2>/dev/null | grep -F "$CRON_MARKER")
    if [[ -z "$entries" ]]; then
        echo "  (未安装)"
    else
        echo "$entries" | awk '{print "  " $0}'
    fi
}

install_cron() {
    local schedule="$1"
    local mode="$2"
    local script_abs
    script_abs=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
    local log_dir="$HOME/.cache/disk-clean-logs"
    mkdir -p "$log_dir"
    local log_file="$log_dir/clean-$(date '+%Y%m').log"

    if [[ ! -x "$script_abs" ]]; then
        chmod +x "$script_abs" 2>/dev/null || true
    fi

    if cron_has_entry; then
        echo -e "${YELLOW}检测到已存在的 disk-clean cron 任务, 先移除再安装${NC}"
        remove_cron --silent
    fi

    local comment="$(_install_cron_comment)"
    local entry="${schedule} /bin/bash '${script_abs}' --${mode} --quiet >> '${log_file}' 2>&1  # ${CRON_MARKER}"

    # 合并: 现有 crontab (非 disk-clean 的行) + 注释 + 新条目
    {
        crontab -l 2>/dev/null | grep -v -F "$CRON_MARKER" | grep -v -F "$(echo "$comment" | sed 's/# //')" || true
        echo ""
        echo "$comment"
        echo "$entry"
    } | crontab - 2>/dev/null

    if [[ $? -eq 0 ]]; then
        echo -e "${GREEN}✓ cron 定时任务已安装${NC}"
        echo -e "  调度:    ${YELLOW}${schedule}${NC}"
        echo -e "  模式:    ${YELLOW}--${mode}${NC}"
        echo -e "  脚本:    ${script_abs}"
        echo -e "  日志:    ${log_file}"
        echo ""
        echo -e "${BLUE}安装后的 crontab 条目:${NC}"
        list_cron
        echo ""
        echo -e "${YELLOW}提示: 使用 '${0} --list-cron' 查看, '${0} --remove-cron' 可随时移除${NC}"
        return 0
    else
        echo -e "${RED}✗ crontab 写入失败, 请检查权限或手动安装:${NC}"
        echo "  crontab -e  # 添加以下行:"
        echo "  $entry"
        return 1
    fi
}

remove_cron() {
    local silent="$1"
    if ! cron_has_entry; then
        if [[ "$silent" != "--silent" ]]; then
            echo -e "${YELLOW}- 未发现 disk-clean.sh 相关定时任务, 无需移除${NC}"
        fi
        return 0
    fi
    local before_count
    before_count=$(crontab -l 2>/dev/null | grep -c -F "$CRON_MARKER" || true)
    crontab -l 2>/dev/null | grep -v -F "$CRON_MARKER" | crontab - 2>/dev/null
    if [[ $? -eq 0 ]]; then
        if [[ "$silent" != "--silent" ]]; then
            echo -e "${GREEN}✓ 已移除 ${before_count} 条 disk-clean 定时任务${NC}"
        fi
        return 0
    else
        echo -e "${RED}✗ crontab 写入失败${NC}"
        return 1
    fi
}

# CLI 参数解析
CLI_MODE=""        # auto | safe | all | <编号列表> | "" (交互)
CLI_QUIET=0
ACTION=""          # "" | install-cron | remove-cron | list-cron | list-menu | help
CRON_SCHEDULE="$CRON_SCHEDULE_DEFAULT"
CRON_MODE="$CRON_MODE_DEFAULT"

parse_cli_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --auto|--default|--safe)
                CLI_MODE="safe" ;;
            --all)
                CLI_MODE="all" ;;
            --run)
                [[ $# -lt 2 ]] && { echo -e "${RED}--run 需要参数, 如: --run 1,2,6${NC}" >&2; return 2; }
                CLI_MODE="$2"; shift ;;
            --jenkins)
                ACTION="jenkins" ;;
            --jenkins-url|--jenkins-jobs|--jenkins-keep|--jenkins-days)
                [[ $# -lt 2 || "$2" == --* ]] && { echo "$1 需要参数" >&2; return 2; }
                case "$1" in
                    --jenkins-url) JENKINS_CLEAN_URL="$2" ;;
                    --jenkins-jobs) JENKINS_CLEAN_JOBS="$2" ;;
                    --jenkins-keep) JENKINS_CLEAN_KEEP="$2" ;;
                    --jenkins-days) JENKINS_CLEAN_DAYS="$2" ;;
                esac
                shift ;;
            --jenkins-generated)
                JENKINS_CLEAN_GENERATED=1 ;;
            --dry-run)
                DRY_RUN=1 ;;
            --check-config)
                ACTION="check-config" ;;
            --json)
                JSON_OUTPUT=1 ;;
            --quiet|-q)
                CLI_QUIET=1 ;;
            --install-cron)
                ACTION="install-cron" ;;
            --remove-cron|--uninstall-cron)
                ACTION="remove-cron" ;;
            --list-cron)
                ACTION="list-cron" ;;
            --schedule)
                [[ $# -lt 2 ]] && { echo -e "${RED}--schedule 需要参数, 如: --schedule '0 2 * * *'${NC}" >&2; return 2; }
                CRON_SCHEDULE="$2"; shift ;;
            --mode)
                [[ $# -lt 2 ]] && { echo -e "${RED}--mode 需要参数: safe|auto${NC}" >&2; return 2; }
                case "$2" in
                    safe|auto) CRON_MODE="$2" ;;
                    *) echo -e "${RED}--mode 仅支持 safe|auto${NC}" >&2; return 2 ;;
                esac
                shift ;;
            --list|--list-menu)
                ACTION="list-menu" ;;
            -h|--help)
                ACTION="help" ;;
            *)
                echo -e "${RED}未知参数: $1${NC}" >&2
                echo "使用 --help 查看帮助" >&2
                return 2
                ;;
        esac
        shift
    done
    return 0
}

# 静默模式下减少颜色 (重定向到文件时自动降级)
if [[ "$CLI_QUIET" -eq 1 || ! -t 1 ]]; then
    RED=""; GREEN=""; YELLOW=""; BLUE=""; NC=""
fi

if [[ "$CLI_QUIET" -eq 1 ]]; then
    show_disk_usage() { :; }
fi

parse_cli_args "$@"
cli_ret=$?
if [[ "$cli_ret" -ne 0 ]]; then
    exit "$cli_ret"
fi

# JSON 模式: stdout 保留给单行 JSON, 人类可读输出全部转到 stderr
# 仅对实际清理/预演流程生效，避免影响 help/list/install/remove 等管理命令输出。
if [[ "$JSON_OUTPUT" -eq 1 ]]; then
    case "$ACTION" in
        help|list-menu|list-cron|remove-cron|install-cron|check-config) ;;
        *) exec 3>&1; exec 1>&2 ;;
    esac
fi

# 按 ACTION 分派: cron 管理 / help / list 等在交互菜单前执行
case "$ACTION" in
    jenkins)
        init_log
        BATCH_MODE=1
        cleanup_jenkins
        jenkins_ret=$?
        show_disk_usage
        exit "$jenkins_ret" ;;
    help)
        show_help
        exit 0 ;;
    check-config)
        show_config
        exit $? ;;
    list-menu)
        list_menu_items
        exit 0 ;;
    list-cron)
        list_cron
        exit 0 ;;
    remove-cron)
        remove_cron
        exit $? ;;
    install-cron)
        install_cron "$CRON_SCHEDULE" "$CRON_MODE"
        exit $? ;;
esac

# 执行单个清理项（必须在非交互分支调用前定义）
LAST_ITEM_STATUS="ok"
execute_single_item() {
    local choice="$1"
    LAST_ITEM_STATUS="ok"

    for item in "${MENU_ITEMS[@]}"; do
        IFS='|' read -r num name default system func cat <<< "$item"
        if [[ "$num" == "$choice" ]]; then
            if ! menu_item_available "$system" "$func"; then
                echo -e "${YELLOW}提示: 选项 $choice ($name) 在当前系统不可用或依赖缺失，已跳过${NC}"
                LAST_ITEM_STATUS="skip"
                return 0
            fi
            if [[ "$func" == cfgmenu:* ]]; then
                cfg_menu_apply "${func#cfgmenu:}"
            else
                "$func"
            fi
            local ret=$?
            if [[ "$ret" -ne 0 ]]; then
                LAST_ITEM_STATUS="fail"
            fi
            return $ret
        fi
    done

    echo -e "${RED}无效选择: $choice${NC}"
    LAST_ITEM_STATUS="fail"
    return 1
}

# 本轮勾选项是否含需要管理员权限的操作
# 用法: selected_items_need_sudo "${items_to_clean[@]}"
# 用一次 declare -f + awk 构建「需交互提权函数集合 + 完整调用图」，再做传递闭包 BFS，
# 确保任意深度的调用（如 cleanup_logs_diagnostics_audit -> cleanup_all_logs_states_macos
# -> cleanup_diagnostic_reports -> cleanup ... "true"）都能在回车确认后一次性提权，
# 不会在清理中途才弹出 sudo 密码提示。兼容 bash 3.2。
selected_items_need_sudo() {
    local choice item num name default system func line sudo_funcs="" call_graph=""
    local all_funcs graph neighbors cur queue visited tok

    # 配置菜单：直接按规则的 privilege 字段判定，无需静态分析函数体
    local _pick _iname _idef _isys _ifunc _icat
    for choice in "$@"; do
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num _iname _idef _isys _ifunc _icat <<< "$item"
            [[ "$num" == "$choice" ]] || continue
            if [[ "$_ifunc" == cfgmenu:* ]]; then
                cfg_menu_needs_sudo "${_ifunc#cfgmenu:}" && return 0
            fi
            break
        done
    done

    # awk -v 不能携带换行，函数名清单用空格分隔传入
    all_funcs=$(declare -F | awk '{print $3}' | tr '\n' ' ')
    # awk 一次性解析全部函数体：排除注释与双引号字符串；sudo -n 不提示密码；
    # cleanup / cleanup_generic 只在调用点显式传 "true" 才需要提权。
    graph=$(declare -f | awk -v funcs="$all_funcs" '
        BEGIN {
            n = split(funcs, a, /[[:space:]]+/);
            for (i = 1; i <= n; i++) if (a[i] != "") is_func[a[i]] = 1;
            in_func = 0;
        }
        /^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)/ && !in_func {
            cur = $1;
            has_sudo = 0; split("", edges); in_func = 1; next;
        }
        in_func && /^\}[[:space:]]*$/ {
            if (cur == "show_help" || cur == "cleanup" || cur == "cleanup_generic") {
                # 条件型 sudo 函数：仅靠调用点是否传 "true" 判定，不向下展开其 ensure_sudo 边
                has_sudo = 0;
            } else {
                s = "";
                for (c in edges) s = s c " ";
                if (s != "") print "C|" cur "|" s;
            }
            if (has_sudo) print "S|" cur;
            in_func = 0; next;
        }
        in_func {
            if ($0 ~ /^[[:space:]]*#/) next;
            line = $0;
            gsub(/"[^"]*"/, "", line);
            chk = line;
            gsub(/sudo -n /, "", chk);
            if (chk ~ /(^|[^A-Za-z0-9_])(sudo|ensure_sudo)([[:space:]]|$|[;|&])/) has_sudo = 1;
            if (line ~ /(^|[^A-Za-z0-9_])(cleanup|cleanup_generic)[[:space:]]/ && \
                $0 ~ /(^|[^A-Za-z0-9_])"?true"?([^A-Za-z0-9_]|$)/) has_sudo = 1;
            rest = line;
            while (match(rest, /[A-Za-z_][A-Za-z0-9_]*/)) {
                tok = substr(rest, RSTART, RLENGTH);
                if ((tok in is_func) && tok != cur) edges[tok] = 1;
                rest = substr(rest, RSTART + RLENGTH);
            }
        }
    ')

    while IFS= read -r line; do
        case "$line" in
            S\|*) sudo_funcs+="|${line#S|}" ;;   # 用 | 分隔，便于 BFS 精确匹配
            C\|*) call_graph+="${line#C|}"$'\n' ;;
        esac
    done <<< "$graph"

    for choice in "$@"; do
        func=""
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            if [[ "$num" == "$choice" ]]; then break; fi
            func=""
        done
        [[ -n "$func" ]] || continue

        # 从菜单函数出发做调用图 BFS，任一可达节点需要提权即返回 0
        queue="$func"
        visited=""
        while [[ -n "$queue" ]]; do
            cur="${queue%%$'\n'*}"
            if [[ "$queue" == *$'\n'* ]]; then
                queue="${queue#*$'\n'}"
            else
                queue=""
            fi
            [[ -z "$cur" || "$visited" == *"|$cur|"* ]] && continue
            visited+="|$cur|"
            case "${sudo_funcs}|" in
                *"|$cur|"*) return 0 ;;
            esac
            neighbors=""
            while IFS= read -r line; do
                if [[ "$line" == "$cur|"* ]]; then
                    neighbors="${line#*|}"
                    break
                fi
            done <<< "$call_graph"
            if [[ -n "$neighbors" ]]; then
                for tok in $neighbors; do
                    queue+="$tok"$'\n'
                done
            fi
        done
    done
    return 1
}

# 非交互清理
if [[ -n "$CLI_MODE" ]]; then
    collect_selected_items "$CLI_MODE"
    init_log
    run_non_interactive
    exit $?
fi

# 无参数/非终端时: 若有终端进交互; 若 cron/管道触发但未指定模式, 自动退化为 --safe
if [[ ! -t 0 || ! -t 1 ]]; then
    echo -e "${YELLOW}未在终端中运行, 自动使用 --safe 模式${NC}"
    collect_selected_items "safe"
    CLEANUP_CONFIRMED=1   # 无人值守模式: 安全项自动放行, 不逐项询问
    init_log
    run_non_interactive
    exit $?
fi

# 初始化日志（函数已定义后调用）
init_log


# 交互式 TUI 菜单
# --- TUI 树形菜单辅助 ---
# 某分类下当前系统可用的清理项编号
tui_cat_items() {
    local cat="$1" item num name default system func icat
    for item in "${MENU_ITEMS[@]}"; do
        IFS='|' read -r num name default system func icat <<< "$item"
        menu_item_available "$system" "$func" || continue
        [[ "$num" == "0" ]] && continue
        [[ "$func" == "exit_script" || "$func" == "cleanup_all_macos" || "$func" == "cleanup_all_linux" ]] && continue
        [[ "$icat" == "$cat" ]] && printf '%s\n' "$num"
    done
}

tui_is_selected() {
    local n="$1" s
    for s in "${SELECTED_ITEMS[@]}"; do
        [[ "$s" == "$n" ]] && return 0
    done
    return 1
}

tui_toggle_num() {
    local n="$1" s out=() found=0
    for s in "${SELECTED_ITEMS[@]}"; do
        if [[ "$s" == "$n" ]]; then found=1; else out+=("$s"); fi
    done
    (( found )) || out+=("$n")
    SELECTED_ITEMS=("${out[@]}")
}

tui_item_name() {
    local want="$1" item num name default system func icat
    for item in "${MENU_ITEMS[@]}"; do
        IFS='|' read -r num name default system func icat <<< "$item"
        [[ "$num" == "$want" ]] && { printf '%s\n' "$name"; return; }
    done
}

tui_cat_index() {
    local c="$1" i
    for ((i=0; i<${#TUI_CAT_ORDER[@]}; i++)); do
        [[ "${TUI_CAT_ORDER[i]}" == "$c" ]] && { echo "$i"; return; }
    done
    echo -1
}

# 构建可见行: 分类行 + 已展开分类的子项 (默认全部收起)
tui_build_rows() {
    TUI_ROWS_TYPE=(); TUI_ROWS_NUM=(); TUI_ROWS_NAME=(); TUI_ROWS_MARK=(); TUI_ROWS_CAT=()
    local c n item cnt sel mark arrow ci
    for c in "${TUI_CAT_ORDER[@]}"; do
        cnt=0; sel=0; local -a kids=()
        while IFS= read -r n; do
            [[ -n "$n" ]] || continue
            kids+=("$n"); ((cnt++))
            tui_is_selected "$n" && ((sel++))
        done < <(tui_cat_items "$c")
        (( cnt == 0 )) && continue
        mark=" "
        (( sel == cnt )) && mark="*"
        (( sel > 0 && sel < cnt )) && mark="-"
        ci=$(tui_cat_index "$c")
        arrow="▶"
        [[ $ci -ge 0 && "${TUI_CAT_EXPANDED[ci]}" == "1" ]] && arrow="▼"
        local hint=""
        [[ $ci -ge 0 && -n "${CATEGORY_HINTS[ci]:-}" ]] && hint=" · ${CATEGORY_HINTS[ci]}"
        TUI_ROWS_TYPE+=("cat"); TUI_ROWS_NUM+=(""); TUI_ROWS_CAT+=("$c")
        TUI_ROWS_MARK+=("$mark"); TUI_ROWS_NAME+=("$arrow $c${hint}")
        [[ "$arrow" == "▼" ]] || continue
        for item in "${kids[@]}"; do
            mark=" "
            tui_is_selected "$item" && mark="*"
            TUI_ROWS_TYPE+=("item"); TUI_ROWS_NUM+=("$item"); TUI_ROWS_CAT+=("$c")
            TUI_ROWS_MARK+=("$mark"); TUI_ROWS_NAME+=("$(tui_item_name "$item")")
        done
    done
}

# 交互式 TUI 菜单 (initial: 二级树; scan_result: 平铺清单)
interactive_tui_menu() {
    local prompt="$1"
    local mode="${2:-initial}"
    local -a opt_sizes=()
    local i key idx n item_num c total rendered=0 current_idx=0 redraw=1
    local line num_padded display_size sizes_to_sum sum_str

    TUI_ROWS_TYPE=(); TUI_ROWS_NUM=(); TUI_ROWS_NAME=(); TUI_ROWS_MARK=(); TUI_ROWS_CAT=()
    TUI_CAT_ORDER=(); TUI_CAT_EXPANDED=()

    if [[ "$mode" == "initial" ]]; then
        for c in "${CATEGORIES[@]}"; do
            [[ -n "$(tui_cat_items "$c")" ]] || continue
            TUI_CAT_ORDER+=("$c"); TUI_CAT_EXPANDED+=("0")
        done
        tui_build_rows
    else
        for item_num in "${SELECTED_ITEMS[@]}"; do
            idx=$(get_scan_index "$item_num")
            opt_sizes+=("${SCAN_RESULT_SIZES[$idx]}")
            TUI_ROWS_TYPE+=("item"); TUI_ROWS_NUM+=("$item_num"); TUI_ROWS_CAT+=("")
            TUI_ROWS_MARK+=("*"); TUI_ROWS_NAME+=("${SCAN_RESULT_NAMES[$idx]}")
        done
        [[ ${#TUI_ROWS_TYPE[@]} -eq 0 ]] && return 1
    fi

    tput civis
    cleanup_tui() {
        tput cnorm
    }
    trap cleanup_tui EXIT INT TERM

    echo -e "${YELLOW}${prompt}${NC}"
    echo ""

    while true; do
        total=${#TUI_ROWS_TYPE[@]}
        if [[ $redraw -eq 1 ]]; then
            (( rendered > 0 )) && printf '\033[%dA\033[J' "$rendered"
            for ((i=0; i<total; i++)); do
                if [[ "${TUI_ROWS_TYPE[i]}" == "cat" ]]; then
                    line="  [${TUI_ROWS_MARK[i]}] ${TUI_ROWS_NAME[i]}"
                else
                    num_padded=$(printf "%2s" "${TUI_ROWS_NUM[i]}")
                    display_size=""
                    [[ ${#opt_sizes[@]} -gt 0 ]] && display_size="${opt_sizes[i]}"
                    line="      [${TUI_ROWS_MARK[i]}] ${num_padded}  ${TUI_ROWS_NAME[i]}"
                    [[ -n "$display_size" ]] && line="$line ($display_size)"
                fi
                if [[ $i -eq $current_idx ]]; then
                    echo -e "\r\033[K${BLUE}>${line}${NC}"
                else
                    echo -e "\r\033[K ${line}"
                fi
            done
            rendered=$total
            if [[ "$mode" == "scan_result" ]]; then
                sizes_to_sum=""
                for ((i=0; i<total; i++)); do
                    [[ "${TUI_ROWS_MARK[i]}" == "*" ]] && sizes_to_sum+="${opt_sizes[i]} "
                done
                sum_str=$(sum_scan_sizes $sizes_to_sum)
                echo -e "\r\033[K----------------------------------------"
                echo -e "\r\033[K当前已勾选项目总计可清理: ${GREEN}${sum_str}${NC}"
                rendered=$((rendered + 2))
            fi
            if [[ "$mode" == "initial" ]]; then
                echo -e "\r\033[K${BLUE}操作: ↑/↓ 移动 · ←/→ 收起/展开 · 空格 勾选 · a 全选 · n 全不选 · 回车 确认 · q 退出${NC}"
            else
                echo -e "\r\033[K${BLUE}操作: ↑/↓ 移动 · 空格 勾选 · a 全选 · n 全不选 · 回车 确认 · q 返回${NC}"
            fi
            rendered=$((rendered + 1))
            redraw=0
        fi

        IFS= read -rsn1 key
        if [[ "$key" == $'\x1b' ]]; then
            read -rsn2 key
            case "$key" in
                "[A")
                    ((current_idx--))
                    (( current_idx < 0 )) && current_idx=$((total - 1))
                    redraw=1 ;;
                "[B")
                    ((current_idx++))
                    (( current_idx >= total )) && current_idx=0
                    redraw=1 ;;
                "[C")
                    if [[ "$mode" == "initial" && "${TUI_ROWS_TYPE[current_idx]}" == "cat" ]]; then
                        idx=$(tui_cat_index "${TUI_ROWS_CAT[current_idx]}")
                        if [[ $idx -ge 0 && "${TUI_CAT_EXPANDED[idx]}" != "1" ]]; then
                            TUI_CAT_EXPANDED[idx]=1
                            tui_build_rows
                            total=${#TUI_ROWS_TYPE[@]}
                            redraw=1
                        fi
                    fi ;;
                "[D")
                    if [[ "$mode" == "initial" ]]; then
                        if [[ "${TUI_ROWS_TYPE[current_idx]}" == "cat" ]]; then
                            idx=$(tui_cat_index "${TUI_ROWS_CAT[current_idx]}")
                            if [[ $idx -ge 0 && "${TUI_CAT_EXPANDED[idx]}" == "1" ]]; then
                                TUI_CAT_EXPANDED[idx]=0
                                tui_build_rows
                                total=${#TUI_ROWS_TYPE[@]}
                                redraw=1
                            fi
                        else
                            for ((i=current_idx; i>=0; i--)); do
                                [[ "${TUI_ROWS_TYPE[i]}" == "cat" ]] && { current_idx=$i; break; }
                            done
                            redraw=1
                        fi
                    fi ;;
            esac
            continue
        fi

        case "$key" in
            " ")
                if [[ "$mode" == "initial" && "${TUI_ROWS_TYPE[current_idx]}" == "cat" ]]; then
                    local c2="${TUI_ROWS_CAT[current_idx]}" n2 all=1
                    while IFS= read -r n2; do
                        [[ -n "$n2" ]] || continue
                        tui_is_selected "$n2" || { all=0; break; }
                    done < <(tui_cat_items "$c2")
                    while IFS= read -r n2; do
                        [[ -n "$n2" ]] || continue
                        if (( all )); then
                            tui_is_selected "$n2" && tui_toggle_num "$n2"
                        else
                            tui_is_selected "$n2" || tui_toggle_num "$n2"
                        fi
                    done < <(tui_cat_items "$c2")
                    tui_build_rows
                else
                    local n3="${TUI_ROWS_NUM[current_idx]}"
                    tui_toggle_num "$n3"
                    if [[ "$mode" == "initial" ]]; then
                        tui_build_rows
                    elif tui_is_selected "$n3"; then
                        TUI_ROWS_MARK[current_idx]="*"
                    else
                        TUI_ROWS_MARK[current_idx]=" "
                    fi
                fi
                total=${#TUI_ROWS_TYPE[@]}
                redraw=1 ;;
            "a"|"A")
                SELECTED_ITEMS=()
                if [[ "$mode" == "initial" ]]; then
                    for c in "${TUI_CAT_ORDER[@]}"; do
                        while IFS= read -r n; do
                            [[ -n "$n" ]] || continue
                            tui_is_selected "$n" || SELECTED_ITEMS+=("$n")
                        done < <(tui_cat_items "$c")
                    done
                    tui_build_rows
                else
                    for ((i=0; i<total; i++)); do
                        SELECTED_ITEMS+=("${TUI_ROWS_NUM[i]}"); TUI_ROWS_MARK[i]="*"
                    done
                fi
                total=${#TUI_ROWS_TYPE[@]}
                redraw=1 ;;
            "n"|"N")
                SELECTED_ITEMS=()
                if [[ "$mode" == "initial" ]]; then
                    tui_build_rows
                else
                    for ((i=0; i<total; i++)); do TUI_ROWS_MARK[i]=" "; done
                fi
                total=${#TUI_ROWS_TYPE[@]}
                redraw=1 ;;
            "")
                break ;;
            "q"|"Q")
                cleanup_tui
                trap - EXIT INT TERM
                if [[ "$mode" == "initial" ]]; then
                    exit_script
                else
                    return 2
                fi ;;
        esac
    done

    cleanup_tui
    trap - EXIT INT TERM
    echo ""
    return 0
}

# 主循环
while true; do
    # 初始化推荐选择
    if [[ ${#SELECTED_ITEMS[@]} -eq 0 ]]; then
        for item in "${MENU_ITEMS[@]}"; do
            IFS='|' read -r num name default system func cat <<< "$item"
            [[ "$system" != "both" && "$system" != "$(echo "$OS_TYPE" | tr '[:upper:]' '[:lower:]')" ]] && continue
            [[ "$num" == "0" ]] && continue
            # 使用 default 字段判断是否默认选中（true=安全自动选中）
            [[ "$default" == "true" ]] && SELECTED_ITEMS+=($num)
        done
    fi

    # 步骤1: 显示初始菜单
    interactive_tui_menu "请选择要扫描的项目 (带 * 为推荐清理项):" "initial"
    if [[ ${#SELECTED_ITEMS[@]} -eq 0 ]]; then
        echo -e "${RED}未选择任何项目，请至少选择一个${NC}"
        sleep 1
        continue
    fi
    
    # 步骤2: 扫描选中的项目
    scan_selected_items || { echo -e "${RED}扫描已中止，请重新选择。${NC}"; continue; }
    
    # 步骤3: 保留所有选中的项（含扫描为 0/空 的项），
    # 显示阶段统一以 0KB 呈现，避免勾选项从清单中消失。
    # （原逻辑按大小过滤会隐藏 0KB 项，用户要求全部显示）
    filtered_items=()
    for item_num in "${SELECTED_ITEMS[@]}"; do
        idx=$(get_scan_index "$item_num")
        scan_size="${SCAN_RESULT_SIZES[$idx]:-}"
        if is_selectable_scan_size "$scan_size"; then
            filtered_items+=("$item_num")
        elif [[ "$scan_size" == "执行时扫描" ]]; then
            filtered_items+=("$item_num")
        else
            # 0KB/空/无效大小：仍保留显示，执行阶段自然跳过
            filtered_items+=("$item_num")
        fi
    done
    if [[ ${#filtered_items[@]} -eq 0 ]]; then
        echo -e "${YELLOW}所有选中的项目均为空，无需清理${NC}"
        sleep 1
        continue
    fi
    SELECTED_ITEMS=("${filtered_items[@]}")

    # 步骤4: 显示将要清理的项目清单
    echo -e "\n${YELLOW}扫描完成，以下项目将被清理:${NC}\n"
    
    items_to_clean=("${SELECTED_ITEMS[@]}")

    # 提前判断本轮是否需要管理员授权，供确认提示与前置授权复用
    NEED_SUDO_FOR_BATCH=false
    if selected_items_need_sudo "${items_to_clean[@]}"; then
        NEED_SUDO_FOR_BATCH=true
    fi
    
    # 显示将要清理的项目
    for item_num in "${items_to_clean[@]}"; do
        idx=$(get_scan_index "$item_num")
        name="${SCAN_RESULT_NAMES[$idx]}"
        size="${SCAN_RESULT_SIZES[$idx]:-}"
        # 保留超时、权限不足及失败等状态，不伪装成 0KB。
        size=$(normalize_scan_size "$size")
        printf "  ✓ %-2s %-40s " "$item_num" "$name"
        echo -e "${YELLOW}${size}${NC}"
    done
    echo ""
    
    # 计算清理前的总大小
    sizes_to_sum=""
    for item_num in "${items_to_clean[@]}"; do
        idx=$(get_scan_index "$item_num")
        sizes_to_sum+="${SCAN_RESULT_SIZES[$idx]} "
    done
    total_size_str="0 MB"
    if [[ -n "$sizes_to_sum" ]]; then
        total_size_str=$(sum_scan_sizes $sizes_to_sum)
    fi
    
    # 步骤3.5: 执行前确认。清单已列出，提示合并为一行：回车执行、q 取消。
    sudo_hint=""
    if [[ "$NEED_SUDO_FOR_BATCH" == "true" ]]; then
        sudo_hint=" ${YELLOW}(含需提权项, 回车后将请求管理员密码)${NC}"
    fi
    echo ""
    show_disk_usage
    echo -ne "  - 共 ${#items_to_clean[@]} 项，预计释放 ${GREEN}${total_size_str}${NC}${sudo_hint}，按 ${GREEN}回车${NC} 执行，按 ${YELLOW}q${NC} 取消: "
    read -r confirm_input
    if [[ "$confirm_input" == "q" || "$confirm_input" == "Q" ]]; then
        echo -e "${YELLOW}已取消执行，返回主菜单${NC}"
        sleep 1
        continue
    fi
    # 只认空回车执行，其它输入一律视为取消，避免误触直接删除
    if [[ -n "$confirm_input" ]]; then
        echo -e "${YELLOW}已取消执行，返回主菜单${NC}"
        sleep 1
        continue
    fi

    # 前置提权: 勾选项含需管理员权限的操作时, 在"回车确认"后、执行循环前
    # 一次性完成授权, 避免清理执行到一半才弹出密码提示。
    # 各清理函数内的 ensure_sudo 仍然保留, 预认证成功时直接复用 SUDO_READY。
    if [[ "$NEED_SUDO_FOR_BATCH" == "true" ]]; then
        if ! ensure_sudo; then
            echo -e "${YELLOW}授权失败或已跳过，取消本轮执行，返回主菜单${NC}"
            sleep 1
            continue
        fi
    fi

    BATCH_MODE=1
    CLEANUP_CONFIRMED=1   # 扫描结果已整体确认, 执行阶段 confirm_action 不再逐项重复询问
    success_count=0
    fail_count=0
    
    for item_num in "${items_to_clean[@]}"; do
        if execute_single_item "$item_num"; then
            ((success_count++))
        else
            ((fail_count++))
        fi
    done
    
    BATCH_MODE=0
    
    echo -e "\n${GREEN}执行完成${NC}: 成功=${success_count}, 失败=${fail_count}"
    show_disk_usage
    continue
done
