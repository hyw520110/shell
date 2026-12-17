#!/usr/bin/env bash
# Ventoy ISO 更新脚本
#
# 用法:
#   ./iso-update.sh [选项]
#
# 选项:
#   --dest DIR                  指定下载目录；默认自动检测 Ventoy U 盘
#                               未检测到时提示输入，回车则用 ~/Downloads
#   --filter KW[,KW...]        按文件名关键字筛选（AND 逻辑：须同时匹配所有关键字）
#                               例: --filter deepin  --filter live  --filter deepin,live
#                               不指定则遍历 U 盘所有 ISO 文件
#   --delete-old               新 ISO 校验通过后直接删除旧版本，不询问
#   --keep-old                 保留旧版本，不询问也不删除
#                               默认: 校验通过后交互询问是否删除旧版本
#   --check                     只校验已有 ISO，不下载
#   --dry-run                   只显示计划，不下载
#   --proxy MODE                auto（默认）/direct/proxy
#   --max-retries N             显式覆盖 adl 大文件尝试轮数，0 为不限；默认继承 adl
#   -h, --help                  显示帮助
#
# 特性:
#   - 使用项目内 network/tools/adl 或 PATH 中的 adl
#   - 支持断点续传，限制 aria2 并发，降低 ISO 站点限流概率
#   - 下载后强制 SHA256 校验
#   - 不删除旧 ISO；完整但校验错误的文件会改名保留
#   - 单个镜像失败后继续处理其他镜像，最后统一返回失败状态

set -euo pipefail

DEFAULT_DEST="/Volumes/Ventoy"
DEST="$DEFAULT_DEST"
FILTER="all"
DELETE_OLD=0
KEEP_OLD=0
MODE="download"
PROXY_MODE="auto"
MAX_RETRIES=""
DEST_EXPLICIT=0

# 在某些 macOS Bash/启动环境下，显式重新确认默认值，避免 set -u 报变量未绑定。
: "${DEFAULT_DEST:=/Volumes/Ventoy}"
: "${DEST:=$DEFAULT_DEST}"
: "${FILTER:=all}"

: "${DELETE_OLD:=0}"
: "${KEEP_OLD:=0}"
: "${MODE:=download}"
: "${PROXY_MODE:=auto}"
: "${DEST_EXPLICIT:=0}"

usage() {
    cat << 'USAGE'
用法: ./iso-update.sh [选项]

选项:
  --dest DIR                  指定下载目录；默认自动检测 Ventoy U 盘
                              未检测到时提示输入，回车则用 ~/Downloads
  --filter KW[,KW...]        按文件名关键字筛选（AND 逻辑：须同时匹配所有关键字）
                              例: --filter deepin  --filter live  --filter deepin,live
                              --filter deepin,live → 文件名同时含 deepin 和 live
                              不指定则遍历 U 盘所有 ISO 文件
  --check                     只校验已有 ISO，不下载
  --delete-old               新 ISO 校验通过后直接删除旧版本，不询问
  --keep-old                 保留旧版本，不询问也不删除
                              默认: 校验通过后交互询问是否删除旧版本
  --dry-run                   只显示计划，不下载
  --proxy MODE                auto（默认）/direct/proxy
  --max-retries N             显式覆盖 adl 大文件尝试轮数，0 为不限；默认继承 adl
  -h, --help                  显示帮助

环境变量:
  ISO_UPDATE_VERBOSE=1        显示下载器 [INFO]  过程日志（默认精简，仅保留进度/警告/错误）
USAGE
}

die_arg() {
    printf '[ERROR]  %s\n' "$*" >&2
    usage >&2
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dest)
            [[ $# -ge 2 ]] || die_arg "--dest 缺少目录"
            DEST="$2"
            DEST_EXPLICIT=1
            shift 2
            ;;
        --filter)
            [[ $# -ge 2 ]] || die_arg "--filter 缺少名称或标签"
            FILTER="$2"
            shift 2
            ;;
        --delete-old)
            DELETE_OLD=1
            shift
            ;;
        --keep-old)
            KEEP_OLD=1
            shift
            ;;
        --check)
            MODE="check"
            shift
            ;;
        --dry-run)
            MODE="dry-run"
            shift
            ;;
        --proxy)
            [[ $# -ge 2 ]] || die_arg "--proxy 缺少模式"
            PROXY_MODE="$2"
            shift 2
            ;;
        --max-retries)
            [[ $# -ge 2 ]] || die_arg "--max-retries 缺少数字"
            MAX_RETRIES="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            die_arg "未知选项: $1"
            ;;
        *)
            [[ "$DEST_EXPLICIT" -eq 0 && "$DEST" == "$DEFAULT_DEST" ]] || \
                die_arg "只能指定一个目标目录"
            DEST="$1"
            DEST_EXPLICIT=1
            shift
            ;;
    esac
done

# 自动检测 Ventoy U 盘（仅在未显式指定 --dest 或位置参数时）
if [[ "$DEST_EXPLICIT" -eq 0 ]]; then
    # Ventoy U 盘特征: /Volumes/Ventoy 或挂载卷中存在 ventoy 标记文件
    VENTOY_FOUND=""
    # 1. 检查默认路径
    if [[ -d "/Volumes/Ventoy" ]] && [[ -w "/Volumes/Ventoy" ]]; then
        VENTOY_FOUND="/Volumes/Ventoy"
    fi
    # 2. 扫描所有挂载卷，查找 Ventoy 标记 (ventoy.json 或 .ventoy2_disk)
    if [[ -z "$VENTOY_FOUND" ]]; then
        for _vol in /Volumes/*; do
            [[ -d "$_vol" ]] || continue
            [[ -w "$_vol" ]] || continue
            if [[ -f "$_vol/ventoy.json" || -f "$_vol/.ventoy2_disk" ]]; then
                VENTOY_FOUND="$_vol"
                break
            fi
        done
    fi

    if [[ -n "$VENTOY_FOUND" ]]; then
        DEST="$VENTOY_FOUND"
        DEFAULT_DEST="$DEST"
    else
        # 未检测到 Ventoy，提示用户输入
        printf '[提示] 未检测到 Ventoy U 盘\n'
        printf '请输入 ISO 下载目录（回车默认 ~/Downloads）: '
        read -r user_dest || true
        if [[ -n "$user_dest" ]]; then
            DEST="$user_dest"
            DEFAULT_DEST="$DEST"
        else
            DEST="${HOME}/Downloads"
            DEFAULT_DEST="$DEST"
        fi
        DEST_EXPLICIT=1  # 已确定目标，不再重复检测
    fi
fi

case "$PROXY_MODE" in
    direct|auto|proxy) ;;
    *) die_arg "--proxy 只支持: direct、auto、proxy" ;;
esac

[[ -z "$MAX_RETRIES" || "$MAX_RETRIES" =~ ^[0-9]+$ ]] || die_arg "--max-retries 必须是非负整数"
[[ "$DELETE_OLD" -eq 1 && "$KEEP_OLD" -eq 1 ]] && die_arg "--delete-old 与 --keep-old 不能同时使用"

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/$(basename -- "$0")"
USER_HOME="${HOME:-$(pwd)}"
case "$(uname -s)" in
    Darwin) STATE_DIR="${ISO_UPDATE_STATE_DIR:-$USER_HOME/Library/Logs/iso-update}" ;;
    *)      STATE_DIR="${ISO_UPDATE_STATE_DIR:-${XDG_STATE_HOME:-$USER_HOME/.local/state}/iso-update}" ;;
esac
LOCK_DIR="$STATE_DIR/iso-update.lock"
LOCK_PID_FILE="$LOCK_DIR/pid"
FAILED=0
DOWNLOAD_OK=0
VERIFIED_SUCCESS=0
LOCK_ACQUIRED=0
COLOR=0

mkdir -p "$STATE_DIR" || {
    printf '[ERROR]  无法创建状态目录: %s\n' "$STATE_DIR" >&2
    exit 1
}

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    COLOR=1
fi

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log() {
    local level="$1"
    shift
    local now="$(timestamp)"
    local plain_line="[$now] [$level]  $*"
    local icon="·"
    local color=""
    local reset=""

    case "$level" in
        OK)    icon="✓"; color="\033[32m" ;;
        WARN)  icon="!"; color="\033[33m" ;;
        ERROR) icon="✗"; color="\033[31m" ;;
        INFO)  icon="·"; color="\033[36m" ;;
    esac

    if [[ "$COLOR" -eq 1 ]]; then
        reset="\033[0m"
        printf '[%s] %b[%s]%b  %s\n' "$now" "$color" "$level" "$reset" "$*"
    else
        printf '%s\n' "$plain_line"
    fi
}

die() {
    log ERROR "$*"
    exit 1
}

find_running_owner() {
    local pid=""
    local command_line=""

    if [[ -f "$LOCK_PID_FILE" ]]; then
        IFS= read -r pid < "$LOCK_PID_FILE" || true
        if [[ "$pid" =~ ^[0-9]+$ ]]; then
            command_line="$(ps -p "$pid" -o command= 2>/dev/null || true)"
            if [[ "$command_line" == *"$SCRIPT_PATH"* ]] && kill -0 "$pid" 2>/dev/null; then
                printf '%s\n' "$pid"
                return 0
            fi
        fi
    fi

    # 兼容旧版本脚本创建的、没有 pid 文件的锁目录。
    ps -axo pid=,command= 2>/dev/null | awk \
        -v self="$$" -v script="$SCRIPT_PATH" \
        '$1 != self && index($0, script) { print $1; exit }'
}

format_download_output() {
    LC_ALL=C awk -v verbose="${ISO_UPDATE_VERBOSE:-0}" '
        {
            sub(/\r$/, "")
            # adl 的日志无条件带 ANSI 颜色码（\033[0;32m[INFO]\033[0m ...），
            # 行首是转义序列而非 [INFO]，先剥离颜色码再匹配。
            gsub(/\033\[[0-9;]*m/, "")
            if ($0 ~ /^\[#/) {
                amount = $2
                percent = ""
                if (match(amount, /\([0-9.]+%\)/)) {
                    percent = substr(amount, RSTART + 1, RLENGTH - 2)
                    amount = substr(amount, 1, RSTART - 1)
                }
                speed = "未知"
                eta = "计算中"
                for (i = 3; i <= NF; i++) {
                    if ($i ~ /^DL:/) { speed = substr($i, 4); sub(/\]$/, "", speed) }
                    if ($i ~ /^ETA:/) { eta = substr($i, 5); sub(/\]$/, "", eta) }
                }
                if (percent == "") percent = "等待连接"
                printf "[进度] %s | %s | %s/s | 剩余 %s\n", percent, amount, speed, eta
                fflush()
                next
            }
            if ($0 ~ /^[[:space:]]*$/ ||
                $0 ~ /^[[:space:]]*\*\*\* Download Progress Summary/ ||
                $0 ~ /^=+$/ || $0 ~ /^-+$/ || $0 ~ /^FILE: /) next
            # 无条件丢弃（不依赖 verbose，任何模式都生效）：
            # - aria2 重试噪音：每次镜像失败固定输出（CUID#/Exception/->/will resume/If there are），
            #   最终失败仍由脚本 [WARN]  报告；其他 [ERROR]  保留。
            # - 文件大小/大文件策略/下载源/开始下载/环境变量代理：脚本或测速行已覆盖。
            if ($0 ~ /CUID#[0-9]+ - Download aborted/ ||
                $0 ~ /^Exception: \[AbstractCommand/ ||
                $0 ~ /^ *-> \[[A-Za-z]+\.cc:/ ||
                $0 ~ /^aria2 will resume download/ ||
                $0 ~ /^If there are any errors, then see the log file/ ||
                $0 ~ /^\[INFO\] 下载源/ ||
                $0 ~ /^\[INFO\] 开始下载/ ||
                $0 ~ /^\[INFO\] 文件大小/ ||
                $0 ~ /^\[INFO\] 检测到大文件策略/ ||
                $0 ~ /^\[INFO\] 检测到环境变量代理/ ||
                $0 ~ /aria2 已安装/ ||
                # curl/wget 回退噪音：curl 进度行（% Total/Dload/--:--:--）、
                # curl 错误行、wget dyld 崩溃块（dyld[/Referenced from/Reason/Abort trap/tee）
                $0 ~ /^[[:space:]]*% Total/ ||
                $0 ~ /^[[:space:]]*Dload/ ||
                $0 ~ /--:--:--/ ||
                $0 ~ /^curl: \([0-9]+\)/ ||
                $0 ~ /^dyld\[[0-9]+\]:/ ||
                $0 ~ /^[[:space:]]*Referenced from: / ||
                $0 ~ /^[[:space:]]*Reason: tried:/ ||
                $0 ~ /Abort trap:/ ||
                $0 ~ /\| tee \"/) next
            # 保留行加工：测速与「选择代理/直连」（选择行去掉重复的代理地址）。
            if ($0 ~ /测速/ || $0 ~ /选择代理下载/ || $0 ~ /选择直连下载/) {
                sub(/: http[^[:space:]]*$/, "")
                print
                fflush()
                next
            }
            # adl 的 [INFO]  过程日志默认丢弃（verbose=1 保留其余过程日志）
            if (verbose != "1" && $0 ~ /^\[INFO\]/) next
            print
            fflush()
        }'
}


render_download_output() {
    local dynamic=0
    [[ -t 1 ]] && dynamic=1
    LC_ALL=C awk -v dynamic="$dynamic" '
        /^\[进度\]/ {
            if (dynamic) printf "\r\033[K%s", $0
            else print
            fflush()
            next
        }
        {
            if (dynamic) printf "\r\033[K"
            print
            fflush()
        }'
}




cleanup() {
    if [[ "$LOCK_ACQUIRED" -eq 1 ]]; then
        rm -f "$LOCK_PID_FILE" 2>/dev/null || true
        rmdir "$LOCK_DIR" 2>/dev/null || true
    fi
}

trap cleanup EXIT
trap 'exit 130' INT TERM

find_adl() {
    local candidate

    for candidate in \
        "$SCRIPT_DIR/adl" \
        "$SCRIPT_DIR/../../network/tools/adl" \
        "$(pwd)/network/tools/adl" \
        "/Users/mac/workspace/shell/network/tools/adl"; do
        if [[ -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    command -v adl 2>/dev/null || true
}

sha256_file() {
    local file="$1"
    if command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 -r "$file" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        return 1
    fi
}

file_size() {
    if [[ "$(uname -s)" == "Darwin" ]]; then
        stat -f '%z' "$1"
    else
        stat -c '%s' "$1"
    fi
}

human_bytes() {
    awk -v bytes="${1:-0}" '
        BEGIN {
            split("B KiB MiB GiB TiB", unit)
            value = bytes + 0
            unit_index = 1
            while (value >= 1024 && unit_index < 5) {
                value /= 1024
                unit_index++
            }
            printf "%.2f %s", value, unit[unit_index]
        }'
}

percent_of() {
    awk -v current="${1:-0}" -v total="${2:-0}" \
        'BEGIN { if (total > 0) printf "%.1f%%", current * 100 / total; else printf "未知" }'
}

duration_text() {
    local seconds="${1:-0}"
    if [[ "$seconds" -ge 60 ]]; then
        printf '%sm%ss' "$((seconds / 60))" "$((seconds % 60))"
    else
        printf '%ss' "$seconds"
    fi
}

resolve_sourceforge_url() {
    local official_url="$1"
    local resolved=""

    if command -v curl >/dev/null 2>&1; then
        resolved=$(curl -fsSIL --max-time 30 -o /dev/null -w '%{url_effective}' \
            "$official_url" 2>/dev/null || true)
    fi

    if [[ "$resolved" == http://* || "$resolved" == https://* ]]; then
        printf '%s\n' "$resolved"
    else
        printf '%s\n' "$official_url"
    fi
}

# ISO 标签表: id:tag1,tag2,tag3
declare -A ISO_TAGS
ISO_TAGS=(
    [deepin]="live,os,desktop,linux,cjk"
    [clonezilla]="live,rescue,backup,disk"
    [manjaro]="live,os,desktop,linux"
    [openeuler]="os,server,linux"
    [ubuntu]="live,os,desktop,linux"
    [ubuntu-2404]="live,os,desktop,linux"
    [gparted]="live,tools,disk,partition"
    [supergrub2]="tools,rescue,boot"
    [netboot]="tools,boot"
    [tinycore]="live,os,minimal,linux"
    [systemrescue]="live,rescue,tools,disk"
    [memtest]="tools,test"
)

# 发行版关键字表: distro_id → 文件名关键字（用于匹配 U 盘 ISO）
declare -A DISTRO_KEYWORDS
DISTRO_KEYWORDS=(
    [deepin]="deepin-desktop"
    [deepin-live]="deepin-live"
    [clonezilla]="clonezilla"
    [manjaro]="manjaro"
    [openeuler]="openeuler"
    [ubuntu]="ubuntu"
    [ubuntu-2404]="ubuntu-24.04"
    [gparted]="gparted"
    [supergrub2]="supergrub"
    [netboot]="netboot"
    [tinycore]="tinycore"
    [systemrescue]="systemrescue"
    [memtest]="memtest"
    [linuxmint]="linuxmint"
    [mxlinux]="MX"
    [fedora]="Fedora"
    [zorin]="Zorin"
    [elementary]="elementaryos"
    [popos]="pop-os"
    [tails]="tails"
    [cachyos]="cachyos"
    [slax]="slax"
)

# 扫描 U 盘 ISO 文件，匹配已知发行版，构建选中列表
SELECTED_DISTROS=""
scan_usb_isos() {
    local iso_name=""
    local matched_distro=""
    shopt -s nocasematch
    for iso in "$DEST"/*.iso; do
        [[ -f "$iso" ]] || continue
        iso_name="$(basename "$iso")"
        for distro in "${!DISTRO_KEYWORDS[@]}"; do
            keyword="${DISTRO_KEYWORDS[$distro]}"
            if [[ "$iso_name" == *"$keyword"* ]]; then
                matched_distro="$distro"
                break
            fi
        done
        [[ -z "$matched_distro" ]] && continue
        # filter 指定时：ISO 文件名须匹配所有 filter 关键字（AND 逻辑）
        if [[ -n "$FILTER" && "$FILTER" != "all" ]]; then
            local filter_match=1
            _filter_rest="$FILTER"
            while [[ -n "$_filter_rest" ]]; do
                _f="${_filter_rest%%,*}"
                [[ "$iso_name" == *"$_f"* ]] || { filter_match=0; break; }
                [[ "$_filter_rest" == "$_f" ]] && break
                _filter_rest="${_filter_rest#*,}"
            done
            [[ "$filter_match" -eq 0 ]] && continue
        fi
        # 去重
        [[ " $SELECTED_DISTROS " == *" $matched_distro "* ]] && continue
        SELECTED_DISTROS+="$matched_distro "
    done
    shopt -u nocasematch
}

is_selected() {
    local iso_id="$1"
    local filename="$2"
    # 无 filter → 全选（下载新 ISO 或更新已有 ISO）
    [[ -z "$FILTER" || "$FILTER" == "all" ]] && return 0
    # filter 指定 → 检查发行版关键字或文件名是否匹配所有 filter 关键字（AND 逻辑）
    local keyword="${DISTRO_KEYWORDS[$iso_id]:-}"
    local filter_match=1
    shopt -s nocasematch
    _filter_rest="$FILTER"
    while [[ -n "$_filter_rest" ]]; do
        _f="${_filter_rest%%,*}"
        [[ "$filename" == *"$_f"* || "$keyword" == *"$_f"* ]] || { filter_match=0; break; }
        [[ "$_filter_rest" == "$_f" ]] && break
        _filter_rest="${_filter_rest#*,}"
    done
    shopt -u nocasematch
    [[ "$filter_match" -eq 1 ]] && return 0
    return 1
}

verify_existing() {
    local label="$1"
    local target="$2"
    local expected_sha="$3"
    local expected_size="${4:-0}"
    local actual_sha=""
    local actual_size=0
    local started_at=0
    local elapsed=0

    [[ -f "$target" ]] || return 1

    actual_size=$(file_size "$target" || printf '0')
    # aria2 的逻辑文件长度可能提前达到目标，断点记录才表示仍有待下载分块。
    if [[ "$MODE" == "download" && -f "$target.aria2" ]]; then
        return 1
    fi
    if [[ "$expected_size" != "0" ]]; then
        if [[ "$MODE" == "check" ]]; then
            log INFO "正在校验文件大小（$(human_bytes "$actual_size") / $(human_bytes "$expected_size")，$(percent_of "$actual_size" "$expected_size")）"
        else
            log INFO "正在校验哈希（文件大小 $(human_bytes "$actual_size") / $(human_bytes "$expected_size")，$(percent_of "$actual_size" "$expected_size")）"
        fi
        if [[ "$actual_size" -lt "$expected_size" ]]; then
            if [[ "$MODE" == "check" ]]; then
                log WARN "${label} 文件大小不足（当前 $(human_bytes "$actual_size") / 期望 $(human_bytes "$expected_size")）"
            else
                log INFO "文件尚未达到目标大小，跳过本轮 SHA256，直接继续断点续传"
            fi
            return 1
        fi
    else
        log INFO "正在校验 SHA256（文件大小 $(human_bytes "$actual_size")）"
    fi
    # --check 模式：只验证文件大小，跳过 SHA256（秒级完成）
    if [[ "$MODE" == "check" ]]; then
        if [[ "$expected_size" != "0" && "$actual_size" -eq "$expected_size" ]]; then
            log OK "${label} 文件大小正确（$(human_bytes "$actual_size")），可用"
            return 0
        elif [[ "$expected_size" == "0" ]]; then
            log OK "${label} 文件存在（$(human_bytes "$actual_size")），可用"
            return 0
        else
            log WARN "${label} 文件大小不匹配（当前 $(human_bytes "$actual_size") / 期望 $(human_bytes "$expected_size")）"
            return 1
        fi
    fi

    # download 模式：必须 SHA256 校验
    started_at=$(date +%s)
    # 后台 spinner：SHA256 大文件计算时显示实时进度
    local spinner_pid=""
    if [[ -t 1 ]]; then
        (
            local frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
            local i=0
            while :; do
                printf '\r%s  哈希计算中...' "${frames:$((i % 8)):1}"
                i=$((i + 1))
                sleep 0.5
            done
        ) &
        spinner_pid=$!
    fi
    actual_sha=$(sha256_file "$target" || true)
    elapsed=$(( $(date +%s) - started_at ))
    if [[ -n "$spinner_pid" ]]; then
        kill "$spinner_pid" 2>/dev/null || true
        wait "$spinner_pid" 2>/dev/null || true
        printf '\r\033[K'
    fi
    log INFO "哈希计算完成，耗时 $(duration_text "$elapsed")"
    if [[ "$actual_sha" == "$expected_sha" ]]; then
        if [[ "$MODE" == download && -f "$target.aria2" ]]; then
            rm -f "$target.aria2"
            log INFO "${label} 校验通过，已清理残留 .aria2 文件"
        fi
        log OK "${label} 哈希校验通过，文件可用"
        return 0
    fi

    log WARN "${label} 哈希不匹配（当前大小: $(human_bytes "$actual_size")）"
    [[ "$MODE" == "download" ]] || return 1

    # 已达到（或超过）期望大小但 SHA256 错误，不能再当作“未完成”续传。
    # 否则 aria2 可能长期保持连接，文件大小看似 100% 却永远不结束。
    if [[ "$expected_size" != "0" && "$actual_size" -ge "$expected_size" ]]; then
        local backup="$target.bad.$(date '+%Y%m%d-%H%M%S')"
        mv "$target" "$backup"
        if [[ -f "$target.aria2" ]]; then
            mv "$target.aria2" "$backup.aria2"
        fi
        log WARN "${label} 已达到目标大小但哈希不匹配，判定为损坏文件"
        log INFO "已保留坏文件: $(basename "$backup")，将重新下载干净副本"
        return 1
    fi

    # 仍小于目标大小时，保留断点文件继续续传。
    if [[ -f "$target.aria2" || ( "$expected_size" != "0" && "$actual_size" -lt "$expected_size" ) ]]; then
        log INFO "${label} 尚未完成，将保留 .aria2 并继续断点续传"
        return 1
    fi

    # 没有断点标记且大小已完整/未知时，不让 aria2 把坏文件误判成完成。
    local backup="$target.bad.$(date '+%Y%m%d-%H%M%S')"
    mv "$target" "$backup"
    log WARN "${label} 已移到 $(basename "$backup")，将重新下载干净副本"
    return 1
}

# 人类可读的文件大小
human_size() {
    local size="$1"
    if [[ "$size" -ge 1073741824 ]]; then
        awk -v s="$size" 'BEGIN { printf "%.1fG", s/1073741824 }'
    elif [[ "$size" -ge 1048576 ]]; then
        awk -v s="$size" 'BEGIN { printf "%.0fM", s/1048576 }'
    elif [[ "$size" -ge 1024 ]]; then
        awk -v s="$size" 'BEGIN { printf "%.0fK", s/1024 }'
    else
        printf '%sB' "$size"
    fi
}

# 新 ISO 校验通过后，清理同名旧版本
cleanup_old_versions() {
    local label="$1"
    local glob="$2"
    local new_file="$3"
    local -a old_files=()
    local f
    # shellcheck disable=SC2086
    for f in "$DEST"/$glob; do
        [[ -f "$f" ]] || continue
        [[ "$(basename "$f")" == "$new_file" ]] && continue
        old_files+=("$f")
    done
    [[ "${#old_files[@]}" -eq 0 ]] && return 0

    local listing=""
    local total=0
    for f in "${old_files[@]}"; do
        local sz
        sz=$(file_size "$f" || printf '0')
        listing+="  $(basename "$f") ($(human_size "$sz"))"$'\n'
        total=$((total + sz))
    done

    if [[ "$KEEP_OLD" -eq 1 ]]; then
        log INFO "保留 ${label} 旧版本（${#old_files[@]} 个，$(human_size "$total")）"
        return 0
    fi

    if [[ "$DELETE_OLD" -eq 1 ]]; then
        for f in "${old_files[@]}"; do
            rm -f -- "$f"
            log OK "已删除旧版本: $(basename "$f")"
        done
        return 0
    fi

    # 交互询问
    printf '检测到 %s 的旧版本:\n%s' "$label" "$listing"
    printf '释放空间约 %s。删除旧版本? [y/N] ' "$(human_size "$total")"
    local confirm
    read -r confirm || true
    if [[ "$confirm" == "y" || "$confirm" == "Y" ]]; then
        for f in "${old_files[@]}"; do
            rm -f -- "$f"
            log OK "已删除: $(basename "$f")"
        done
    else
        log INFO "保留旧版本: ${label}"
    fi
}

download_one() {
    local id="$1"
    local label="$2"
    local url="$3"
    local filename="$4"
    local expected_sha="$5"
    local expected_size="${6:-0}"
    local tags="${7:-}"
    local old_glob="${8:-}"
    # 统一 shift 8：old_glob 是第 8 个参数；此前恰好 8 参数（无镜像）的条目
    # 会残留 old_glob 进 mirrors，aria2 收到 "TinyCore-*.iso" 报 Unrecognized URI。
    if [[ $# -gt 8 ]]; then
        shift 8
    else
        shift "${#}"
    fi
    local target="$DEST/$filename"
    local -a mirrors=("$@")
    local -a env_args

    is_selected "$id" "$filename" || return 0
    DOWNLOAD_OK=0
    if [[ "$MODE" == "dry-run" ]]; then
        log INFO "计划下载: ${label} | ${url}"
        return 0
    fi

    if verify_existing "$label" "$target" "$expected_sha" "$expected_size"; then
        DOWNLOAD_OK=1
        log OK "已存在（$(human_bytes "$(file_size "$target")")），跳过下载"
        # 新 ISO 校验通过后，清理同名旧版本
        if [[ "$MODE" == "download" && -n "$old_glob" ]]; then
            cleanup_old_versions "$label" "$old_glob" "$filename"
        fi
        return 0
    fi

    if [[ "$MODE" == "check" ]]; then
        log WARN "${label} 尚未通过校验"
        FAILED=1
        return 0
    fi

    env_args=(
        "ADL_SHA256=$expected_sha"
        "ADL_PROGRESS=1"
        "ADL_PROGRESS_LOG=1"
        "ADL_SUMMARY_INTERVAL=3"
        "ADL_AUTO_MIRROR=0"
        "ADL_PROXY_MODE=$PROXY_MODE"
        "ADL_FILE_ALLOCATION=none"
        "ADL_ARIA2_SPLIT=4"
        "ADL_ARIA2_CONNECTIONS=4"
        "ADL_MIN_SPLIT_SIZE=8M"
    )
    if [[ -n "$MAX_RETRIES" ]]; then
        env_args+=("ADL_MAX_RETRIES_LARGE=$MAX_RETRIES")
    fi
    if [[ "$expected_size" != "0" ]]; then
        env_args+=("ADL_EXPECTED_SIZE_BYTES=$expected_size")
    fi

    if env "${env_args[@]}" "$ADL_BIN" --progress "$url" "$DEST" "$filename" "${mirrors[@]}" 2>&1 | format_download_output | render_download_output; then
        DOWNLOAD_OK=1 # 成功结果由 adl 统一输出。
    else
        local downloader_exit="${PIPESTATUS[0]}"
        if [[ "$downloader_exit" -eq 130 || "$downloader_exit" -eq 143 ]]; then
            return 130
        fi
        [[ ! -t 1 ]] || printf '\n'
        log ERROR "${label} 下载失败，继续处理其他 ISO"
        FAILED=1
    fi
}

download_memtest() {
    is_selected memtest "memtest86plus-8.10-x86_64-grub.iso" || return 0
    local label="Memtest86+ 8.10（x86_64 GRUB）"
    local filename="memtest86plus-8.10-x86_64-grub.iso"
    local iso_dest="$DEST"
    local target="$iso_dest/$filename"
    # 此 ISO SHA256 来自通过官方 SHA256 验证的 ZIP 中的 grub-memtest.iso。
    local iso_sha="4edc7bc982a71642a595ce97fd8affb1769cb3019fa2822d0fe095554ffb198d"
    local archive="mt86plus_8.10_x86_64.grub.iso.zip"
    local url="https://www.memtest.org/download/v8.10/$archive"
    if [[ "$MODE" == dry-run ]]; then
        log INFO "计划下载: ${label} | ${url}（自动解压为 ${filename}）"
        return 0
    fi
    if verify_existing "$label" "$target" "$iso_sha" 20207616; then
        return 0
    fi
    if [[ "$MODE" == check ]]; then
        log WARN "${label} 尚未通过校验"
        FAILED=1
        return 0
    fi
    if ! command -v unzip >/dev/null 2>&1; then
        log ERROR "${label} 需要 unzip 解压官方归档"
        FAILED=1
        return 0
    fi
    # ZIP 与断点位于用户目录；U 盘只保留最终 ISO。
    local DEST="$STATE_DIR/downloads"
    if ! mkdir -p "$DEST"; then
        log ERROR "无法创建归档暂存目录: $DEST"
        FAILED=1
        return 0
    fi
    download_one memtest "${label}（官方 ZIP）" "$url" "$archive" \
        "49a7ee7982d4683b8775ee9e79f499fc33d9ff0aac0a824243ab8462e2d14881" 6593407
    [[ "$DOWNLOAD_OK" -eq 1 ]] || return 0
    local staged_iso
    if ! staged_iso=$(mktemp "$iso_dest/.memtest-8.10.XXXXXX"); then
        log ERROR "无法创建 Memtest ISO 临时文件"
        FAILED=1
        return 0
    fi
    if unzip -p "$DEST/$archive" grub-memtest.iso > "$staged_iso" \
        && [[ "$(sha256_file "$staged_iso")" == "$iso_sha" ]] \
        && mv -- "$staged_iso" "$target"; then
        rm -f -- "$DEST/$archive"
        rmdir "$DEST" 2>/dev/null || true
        log OK "${label} ISO 已解压并校验通过"
    else
        rm -f -- "$staged_iso"
        log ERROR "${label} 解压或 ISO 校验失败，保留 ZIP 供重试"
        FAILED=1
    fi
}

[[ -d "$DEST" ]] || die "目标目录不存在: $DEST"
[[ -w "$DEST" ]] || die "目标目录不可写: $DEST"

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    # 锁目录已存在：检查 PID 是否还活着
    stale_pid="$(cat "$LOCK_PID_FILE" 2>/dev/null || true)"
    if [[ -z "$stale_pid" ]] || ! kill -0 "$stale_pid" 2>/dev/null; then
        # 无 PID 文件或 PID 已退出，清除残留锁后继续
        rm -rf "$LOCK_DIR"
        mkdir "$LOCK_DIR" 2>/dev/null || die "无法创建锁目录: $LOCK_DIR"
    else
        die "检测到另一个 iso-update 正在运行，请等待完成后再执行"
    fi
fi
LOCK_ACQUIRED=1
printf '%s\n' "$$" > "$LOCK_PID_FILE"

ADL_BIN="$(find_adl)"
if [[ "$MODE" == "download" && ( -z "$ADL_BIN" || ! -x "$ADL_BIN" ) ]]; then
    die "未找到 adl。请从项目目录运行，或将 adl 加入 PATH。"
fi

if ! command -v openssl >/dev/null 2>&1 \
    && ! command -v shasum >/dev/null 2>&1 \
    && ! command -v sha256sum >/dev/null 2>&1; then
    die "未找到 openssl/shasum/sha256sum，无法进行安全校验"
fi

# 兼容部分 macOS Bash 启动环境，避免 set -u 在日志阶段误报。
: "${DEFAULT_DEST:=/Volumes/Ventoy}"
: "${DEST:=$DEFAULT_DEST}"
: "${MODE:=download}"
: "${FILTER:=all}"

scan_usb_isos
log INFO "开始更新 ISO（筛选: ${FILTER}，目标: ${DEST}）"

download_one \
    "deepin-live" \
    "Deepin Live System 2.0" \
    "https://cdimage.deepin.com/live-system/deepin-live-system-2.0-amd64.iso" \
    "deepin-live-system-2.0-amd64.iso" \
    "498ba0a715dc5cf3142409f07e01cc669edad72d9a1ce88c89c251f806526959" \
    "403701760" \
    "live,os,linux,cjk" \
    "deepin-live-system-*.iso"

download_one \
    "deepin" \
    "Deepin 25.2.0" \
    "https://cdimage.deepin.com/releases/25.2.0/amd64/deepin-desktop-community-25.2.0-amd64.iso" \
    "deepin-desktop-community-25.2.0-amd64.iso" \
    "f875c9a605bfe6a8425d1d353a3c1ec755bf37f5b0a3231ca19e2145da0ff450" \
    "6976131072" \
    "live,os,desktop,linux,cjk" \
    "deepin-desktop-community-*-amd64.iso" \
    "https://mirrors.aliyun.com/deepin-cd/releases/25.2.0/amd64/deepin-desktop-community-25.2.0-amd64.iso" \
    "https://mirrors.nju.edu.cn/deepin-cd/releases/25.2.0/amd64/deepin-desktop-community-25.2.0-amd64.iso" \
    "https://mirrors.hust.edu.cn/deepin-cd/releases/25.2.0/amd64/deepin-desktop-community-25.2.0-amd64.iso"

if is_selected clonezilla "clonezilla-live-3.3.5-7-amd64.iso" && [[ "$MODE" == download ]]; then
    CLONEZILLA_URL="$(resolve_sourceforge_url \
        "https://sourceforge.net/projects/clonezilla/files/clonezilla_live_stable/3.3.5-7/clonezilla-live-3.3.5-7-amd64.iso/download")"
else
    CLONEZILLA_URL="https://sourceforge.net/projects/clonezilla/files/clonezilla_live_stable/3.3.5-7/clonezilla-live-3.3.5-7-amd64.iso/download"
fi
download_one \
    "clonezilla" \
    "Clonezilla 3.3.5-7" \
    "$CLONEZILLA_URL" \
    "clonezilla-live-3.3.5-7-amd64.iso" \
    "4e45d76586bfdfa41490141d5f416cfe8d84b9f655a572acd40001b24f123573" \
    "0" \
    "live,rescue,backup,disk" \
    "clonezilla-live-*-amd64.iso"

download_one \
    "manjaro" \
    "Manjaro KDE 26.1.0" \
    "https://download.manjaro.org/kde/26.1.0/manjaro-kde-26.1.0-260812-linux71.iso" \
    "manjaro-kde-26.1.0-260812-linux71.iso" \
    "711b64362abe0b45348dc33bd4a2c654641e069b50ae9ae37c01771da880aa99" \
    "5534201856" \
    "live,os,desktop,linux" \
    "manjaro-kde-*-linux*.iso"

download_one \
    "openeuler" \
    "openEuler 24.03 LTS SP2" \
    "https://repo.openeuler.org/openEuler-24.03-LTS-SP2/ISO/x86_64/openEuler-24.03-LTS-SP2-x86_64-dvd.iso" \
    "openEuler-24.03-LTS-SP2-x86_64-dvd.iso" \
    "6044b168ed08561b171dbd4559f7f3fcfa75ff2f3c286248c1919b601e21e1f2" \
    "4706009088" \
    "os,server,linux" \
    "openEuler-*-x86_64-dvd.iso"

download_one \
    "ubuntu" \
    "Ubuntu 26.04.1 LTS Desktop" \
    "https://releases.ubuntu.com/26.04.1/ubuntu-26.04.1-desktop-amd64.iso" \
    "ubuntu-26.04.1-desktop-amd64.iso" \
    "601e30fbf5d97759367c632e2c33630665039b7e2158fd068403da3ccf1bda1f" \
    "0" \
    "live,os,desktop,linux" \
    "ubuntu-*-desktop-amd64.iso" \
    "https://mirrors.aliyun.com/ubuntu-releases/26.04.1/ubuntu-26.04.1-desktop-amd64.iso" \
    "https://mirrors.tuna.tsinghua.edu.cn/ubuntu-releases/26.04.1/ubuntu-26.04.1-desktop-amd64.iso" \
    "https://mirrors.ustc.edu.cn/ubuntu-releases/26.04.1/ubuntu-26.04.1-desktop-amd64.iso"

download_one \
    "ubuntu-2404" \
    "Ubuntu 24.04.5.1 LTS Desktop" \
    "https://releases.ubuntu.com/24.04/ubuntu-24.04.5.1-desktop-amd64.iso" \
    "ubuntu-24.04.5.1-desktop-amd64.iso" \
    "4da4a0c9035da8e68a59a838674f403f0a54472c78a83b4fb7f78d03588f85a7" \
    "6250332160" \
    "live,os,desktop,linux" \
    "ubuntu-24.04*-desktop-amd64.iso" \
    "https://mirrors.aliyun.com/ubuntu-releases/24.04/ubuntu-24.04.5.1-desktop-amd64.iso" \
    "https://mirrors.huaweicloud.com/ubuntu-releases/24.04/ubuntu-24.04.5.1-desktop-amd64.iso" \
    "https://mirrors.tuna.tsinghua.edu.cn/ubuntu-releases/24.04/ubuntu-24.04.5.1-desktop-amd64.iso" \
    "https://mirrors.ustc.edu.cn/ubuntu-releases/24.04/ubuntu-24.04.5.1-desktop-amd64.iso"

download_one \
    "gparted" \
    "GParted Live 1.8.1-6" \
    "https://downloads.sourceforge.net/gparted/gparted-live-1.8.1-6-amd64.iso" \
    "gparted-live-1.8.1-6-amd64.iso" \
    "d789c38779f0d6f7026c12f44c2c52a04f66e28a1aea7d51f3045ad1bbf28411" \
    "0" \
    "live,tools,disk,partition" \
    "gparted-live-*-amd64.iso"

download_one \
    "supergrub2" "Super Grub2 Disk 2.06s4（多架构）" \
    "https://downloads.sourceforge.net/project/supergrub2/2.06s4/super_grub2_disk_2.06s4/supergrub2-classic-2.06s4-multiarch-CD.iso" \
    "supergrub2-classic-2.06s4-multiarch-CD.iso" \
    "d26ee9cda990051fbe4c2b367659df5156a130a7ada29f0b4fb0e65928d8ebab" "0" \
    "tools,rescue,boot"

download_one \
    "netboot" "netboot.xyz 3.0.3（BIOS/UEFI）" \
    "https://github.com/netbootxyz/netboot.xyz/releases/download/3.0.3/netboot.xyz.iso" \
    "netboot.xyz-3.0.3.iso" \
    "2206b05c1c7a8ec7a7a4356dd5f811e19c8081d7d5e2bc856f1f3f4059c5fed1" "0" \
    "tools,boot"

# 官方只提供 MD5；此 SHA256 来自通过官方 MD5 校验的 17.1 ISO。
# https://distro.ibiblio.org/tinycorelinux/17.x/x86/release/TinyCore-17.1.iso.md5.txt
download_one \
    "tinycore" "TinyCore 17.1（x86 图形版）" \
    "https://distro.ibiblio.org/tinycorelinux/17.x/x86/release/TinyCore-17.1.iso" \
    "TinyCore-17.1.iso" \
    "877f65d7e4fd2629ff06ebdd24dc982b50141fe3f8c8b0e7f01e089cec365357" "27262976" \
    "live,os,minimal,linux" \
    "TinyCore-*.iso"

download_one \
    "systemrescue" "SystemRescue 13.02（amd64）" \
    "https://fastly-cdn.system-rescue.org/releases/13.02/systemrescue-13.02-amd64.iso" \
    "systemrescue-13.02-amd64.iso" \
    "ad4d670b72859d887c7960142a9a9d36a3e50446694a035e254442f65d6e7572" "0" \
    "live,rescue,tools,disk" \
    "systemrescue-*-amd64.iso" \
    "https://downloads.sourceforge.net/project/systemrescuecd/sysresccd-x86/13.02/systemrescue-13.02-amd64.iso"

download_one \
    "linuxmint" \
    "Linux Mint 22.2 Cinnamon" \
    "https://mirrors.kernel.org/linuxmint/stable/22.2/linuxmint-22.2-cinnamon-64bit.iso" \
    "linuxmint-22.2-cinnamon-64bit.iso" \
    "759c9b5a2ad26eb9844b24f7da1696c705ff5fe07924a749f385f435176c2306" \
    "3055239168" \
    "live,os,desktop,linux" \
    "linuxmint-*-cinnamon-*.iso" \
    "https://mirrors.ustc.edu.cn/linuxmint/stable/22.2/linuxmint-22.2-cinnamon-64bit.iso"

download_one \
    "mxlinux" \
    "MX Linux 25.3 Xfce" \
    "https://sourceforge.net/projects/mx-linux/files/Final/Xfce/MX-25.3_Xfce_x64.iso/download" \
    "MX-25.3_Xfce_x64.iso" \
    "25b5ce20caeee1b0e50507291df5ac8a8211b1b9999d8dd7416da9b66ed9fbf9" \
    "2927624192" \
    "live,os,desktop,linux" \
    "MX-*_Xfce_*.iso"

download_one \
    "fedora" \
    "Fedora Workstation 43" \
    "https://download.fedoraproject.org/pub/fedora/linux/releases/43/Workstation/x86_64/iso/Fedora-Workstation-Live-43-1.6.x86_64.iso" \
    "Fedora-Workstation-Live-43-1.6.x86_64.iso" \
    "2a4a16c009244eb5ab2198700eb04103793b62407e8596f30a3e0cc8ac294d77" \
    "2742190080" \
    "live,os,desktop,linux" \
    "Fedora-Workstation-Live-*.iso"

download_one \
    "zorin" \
    "Zorin OS 18.2 Core" \
    "https://mirrors.edge.kernel.org/zorinos-isos/18/Zorin-OS-18.2-Core-64-bit.iso" \
    "Zorin-OS-18.2-Core-64-bit.iso" \
    "af074bb908490b31a9ccb0ae728b77a0928c8b53b35d0a527e772c94b01bbeac" \
    "4227858432" \
    "live,os,desktop,linux" \
    "Zorin-OS-*-Core-*.iso"

download_one \
    "elementary" \
    "elementary OS 8.1" \
    "https://dl.elementaryos.org/MTc5Njg4MjIyMQ==/elementaryos-8.1-stable-amd64.20260219.iso" \
    "elementaryos-8.1-stable-amd64.20260219.iso" \
    "bda93040d08c05911fb159f8150bf8f4ef2db6567ef6e2acd197cb6f395d3446" \
    "3335405568" \
    "live,os,desktop,linux" \
    "elementaryos-*.iso"

download_one \
    "popos" \
    "Pop!_OS 24.04 LTS" \
    "https://iso.pop-os.org/24.04/amd64/generic/29/pop-os_24.04_amd64_generic_29.iso" \
    "pop-os_24.04_amd64_generic_29.iso" \
    "49567ae95aedbfc0fd238893447df9b2dde3bc6eb7f28653257785a4a067d0b7" \
    "3265167360" \
    "live,os,desktop,linux" \
    "pop-os_*.iso"

download_one \
    "tails" \
    "Tails 7.19" \
    "https://download.tails.net/tails/stable/tails-amd64-7.19/tails-amd64-7.19.iso" \
    "tails-amd64-7.19.iso" \
    "6c5dc826088a08f08bfa8515a6abda64be46e8b0ad6ffb7231eb0f016c5098d5" \
    "1897570304" \
    "live,os,linux,security" \
    "tails-amd64-*.iso"

download_one \
    "cachyos" \
    "CachyOS Desktop" \
    "https://mirror.cachyos.org/ISO/desktop/261123/cachyos-desktop-linux-261123.iso" \
    "cachyos-desktop-linux-261123.iso" \
    "bb9d4c4091ef6445e78f1a67052d9d3f22bdff2608f3b2e226bac99bb0b708ec" \
    "3230695424" \
    "live,os,desktop,linux" \
    "cachyos-*.iso"

download_one \
    "slax" \
    "Slax 2026.13" \
    "https://www.slax.org/download/slax-2026.13-64bit-2.iso" \
    "slax-2026.13-64bit-2.iso" \
    "c5019bf0cb3094daf58c62ddff02f904385cf21067c192c950bf4fdf9dec0b97" \
    "508424192" \
    "live,os,minimal,linux" \
    "slax-*.iso"

download_memtest

if [[ "$FAILED" -ne 0 ]]; then
    log ERROR "任务完成，但有 ISO 下载失败；可直接重新执行，adl 会断点续传"
    exit 1
fi

if [[ "$MODE" != "dry-run" ]]; then
    VERIFIED_SUCCESS=1
fi
