#!/usr/bin/env bash
set -euo pipefail
DRY_RUN=0
args=(); argc=0
for arg in "$@"; do
    if [[ "$arg" == --dry-run ]]; then DRY_RUN=1
    else args+=("$arg"); argc=$((argc+1)); fi
done
if (( argc )); then set -- "${args[@]}"; else set --; fi
action="${1:---help}"
[[ $# -eq 0 ]] || shift
uint() { [[ "$1" =~ ^[0-9]{1,10}$ ]]; }
positive() { uint "$1" && (( 10#$1 > 0 )); }
require_linux_root() {
    [[ "$DRY_RUN" == 0 ]] || return 0
    [[ "$(uname -s)" == Linux ]] || { echo '该操作仅支持 Linux' >&2; return 1; }
    [[ "$(id -u)" == 0 ]] || { echo '该操作需要 root 权限' >&2; return 1; }
    command -v sysctl >/dev/null || { echo '需要 sysctl' >&2; return 1; }
}
set_kernel() {
    if [[ "$DRY_RUN" == 1 ]]; then printf 'sysctl -w %s=%s\n' "$1" "$2"
    else sysctl -w "$1=$2"; fi
}
drop_caches() {
    local type="$1"
    [[ "$type" =~ ^[123]$ ]] || { echo '清理类型仅支持 1/2/3' >&2; return 1; }
    if [[ "$DRY_RUN" == 1 ]]; then echo sync
    else sync; fi
    set_kernel vm.drop_caches "$type"
}
case "$action" in
    -h|--help)
        cat <<EOF
用法: $0 <命令> [参数] [--dry-run]
  clean [1|2|3]                手动清理，默认类型 3，先 sync
  monitor [memavailable] [MB] [秒] [类型]
                               默认 MemAvailable <=512 MB，每 5 秒，类型 3
  monitor zone [秒]             按 Normal zone 水位监控，默认每秒；依次清类型 3、1
  config [GB]                  兼容旧配置：extra=3*GB GiB，min=GB GiB，默认 15
  config --extra-kbytes N --min-kbytes N [--swappiness 0..100]
                               独立设置数值，不隐式修改 swappiness
  status                       查看内存与内核缓存参数，支持 macOS 内存状态
EOF
        ;;
    status)
        if [[ "$(uname -s)" == Darwin ]]; then vm_stat; sysctl -n hw.memsize
        else free -h; sysctl vm.min_free_kbytes vm.extra_free_kbytes vm.swappiness 2>/dev/null || true; fi ;;
    clean)
        [[ $# -le 1 ]] || { echo 'clean 只接受一个清理类型' >&2; exit 1; }
        type="${1:-3}"
        [[ "$type" =~ ^[123]$ ]] || { echo '清理类型仅支持 1/2/3' >&2; exit 1; }
        require_linux_root
        if [[ "$DRY_RUN" == 0 ]]; then free -h; fi
        drop_caches "$type"
        if [[ "$DRY_RUN" == 0 ]]; then free -h; fi ;;
    config)
        extra=""; minimum=""; swappiness=""
        if [[ $# == 0 || "$1" != --* ]]; then
            [[ $# -le 1 ]] || { echo 'config [GB] 参数过多' >&2; exit 1; }
            gb="${1:-15}"
            uint "$gb" || { echo 'GB 必须为非负整数' >&2; exit 1; }
            extra=$((3*10#$gb*1024*1024)); minimum=$((10#$gb*1024*1024))
        else
            while [[ $# -gt 0 ]]; do
                [[ $# -gt 1 ]] || { echo '配置选项缺少数值' >&2; exit 1; }
                uint "$2" || { echo '内核配置值必须为非负整数' >&2; exit 1; }
                case "$1" in
                    --extra-kbytes) extra=$((10#$2)) ;;
                    --min-kbytes) minimum=$((10#$2)) ;;
                    --swappiness) swappiness=$((10#$2)); (( swappiness<=100 )) || { echo 'swappiness 范围为 0..100' >&2; exit 1; } ;;
                    *) echo "未知配置参数: $1" >&2; exit 1 ;;
                esac
                shift 2
            done
            [[ -n "$extra" && -n "$minimum" ]] || { echo '请同时指定 extra-kbytes 和 min-kbytes' >&2; exit 1; }
        fi
        require_linux_root
        set_kernel vm.extra_free_kbytes "$extra"
        set_kernel vm.min_free_kbytes "$minimum"
        if [[ -n "$swappiness" ]]; then set_kernel vm.swappiness "$swappiness"; fi ;;
    monitor)
        mode=memavailable
        case "${1:-}" in memavailable|zone) mode="$1"; shift ;; esac
        if [[ "$mode" == zone ]]; then
            [[ $# -le 1 ]] || { echo 'zone 只接受检查间隔' >&2; exit 1; }
            interval="${1:-1}"
        else
            [[ $# -le 3 ]] || { echo 'MemAvailable 参数过多' >&2; exit 1; }
            threshold="${1:-512}"; interval="${2:-5}"; type="${3:-3}"
            uint "$threshold" && [[ "$type" =~ ^[123]$ ]] || { echo '无效的阈值或清理类型' >&2; exit 1; }
        fi
        positive "$interval" || { echo '检查间隔必须为正整数' >&2; exit 1; }
        require_linux_root
        echo "监控模式: ${mode}；间隔: ${interval}s；Ctrl-C 停止"
        [[ "$DRY_RUN" == 0 ]] || exit 0
        trap 'exit 0' INT TERM
        while true; do
            if [[ "$mode" == memavailable ]]; then
                available=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo)
                uint "$available" || { echo '未取得 MemAvailable' >&2; exit 1; }
                if (( available/1024 <= 10#$threshold )); then drop_caches "$type"; fi
            else
                # 汇总所有 Normal zone，避免多 NUMA 节点产生多行数值。
                read -r pages high < <(awk '
                    function flush_zone() {
                        if (!normal) return
                        if (!water || (!modern && !legacy)) {bad=1; return}
                        total+=(modern ? modern_pages : legacy_pages); high+=zone_high; zones++
                    }
                    /^Node .*zone/ {
                        flush_zone(); normal=($NF=="Normal")
                        modern=legacy=water=0; modern_pages=legacy_pages=zone_high=0
                    }
                    normal && $1=="nr_free_pages" {legacy_pages=$2; legacy=1}
                    normal && $1=="pages" && $2=="free" {modern_pages=$3; modern=1}
                    normal && $1=="high" {zone_high=$2; water=1}
                    END {flush_zone(); if(zones && !bad) print total,high}
                ' /proc/zoneinfo) || { echo '未取得 Normal zone 水位' >&2; exit 1; }
                if (( pages<=high )); then drop_caches 3; drop_caches 1; fi
            fi
            sleep "$interval"
        done ;;
    *) echo "未知命令: $action" >&2; exit 1 ;;
esac
