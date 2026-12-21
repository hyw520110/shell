#!/data/data/com.termux/files/usr/bin/bash
# Termux 端：检测传统 TCP 调试；通过 Shizuku 控制原生无线调试。
set -euo pipefail

RISH="$HOME/.local/lib/shizuku/rish"
die() { printf '[adb] ERROR: %s\n' "$*" >&2; exit 1; }

shell_cmd() {
    [ -x "$RISH" ] || die "请先配置 shizuku.sh"
    RISH_APPLICATION_ID=com.termux RISH_PRESERVE_ENV=0 timeout 30 "$RISH" -c "$1"
}

status() {
    local result tcp_port
    tcp_port=$(getprop service.adb.tcp.port)
    if [[ "$tcp_port" =~ ^[1-9][0-9]*$ ]]; then
        printf 'mode=tcp\nenabled=1\nport=%s\n' "$tcp_port"
        return 0
    fi
    result=$(shell_cmd 'state=$(settings get global adb_wifi_enabled) || exit 1; port=$(getprop service.adb.tls.port); printf "enabled=%s\nport=%s\n" "$state" "$port"' 2>&1) ||
        die "无线调试状态读取失败，请检查 Shizuku 服务"
    result=$(printf '%s\n' "$result" | tr -d '\r')
    printf '%s\n' "$result"
    grep -Eq '^enabled=[01]$' <<<"$result" || die "设备未返回有效的无线调试状态"
}

switch_wifi() {
    local desired="$1" result port i tcp_port
    tcp_port=$(getprop service.adb.tcp.port)
    if [[ "$tcp_port" =~ ^[1-9][0-9]*$ ]]; then
        if [ "$desired" = 1 ]; then
            status
            return 0
        fi
        die "传统 TCP 调试已开启（端口 $tcp_port）；关闭需由已连接的 ADB 客户端执行 adb -s 手机IP:$tcp_port usb。关闭后可能需要 USB 才能重新开启。"
    fi
    # desired 由下方分支固定为 0 或 1，不接受任意命令参数。
    shell_cmd "settings put global adb_wifi_enabled $desired" ||
        die "无线调试切换命令失败"
    for ((i=0; i<10; i++)); do
        result=$(status) || die "切换后无法核对状态"
        port=$(printf '%s\n' "$result" | awk -F= '$1=="port" {print $2}')
        if grep -Fqx "enabled=$desired" <<<"$result"; then
            if [ "$desired" = 1 ] && [[ "$port" =~ ^[1-9][0-9]*$ ]]; then
                printf '%s\n' "$result"
                return 0
            elif [ "$desired" = 0 ] && ! [[ "$port" =~ ^[1-9][0-9]*$ ]]; then
                printf '%s\n' "$result"
                return 0
            fi
        fi
        sleep 1
    done
    printf '%s\n' "$result"
    die "无线调试尚未达到目标状态，请检查手机的网络信任提示及 Shizuku"
}

case "${1:-status}" in
    on) switch_wifi 1 ;;
    off) switch_wifi 0 ;;
    status) status ;;
    -h|--help) printf '用法: %s {on|off|status}\n' "$0" ;;
    *) die "用法: $0 {on|off|status}" ;;
esac
