#!/usr/bin/env bash
# 共享已登录的 X11 桌面。服务端只用私有 Unix 套接字，客户端仅监听回环。
set -euo pipefail
fail() { printf '错误：%s\n' "$*" >&2; exit 1; }
trap 'fail "操作失败，行号 $LINENO"' ERR
usage() {
    echo "用法：bash desktop.sh --connect 或 --probe，后接 sky、dev1 或对应 -home 别名"
    echo "服务端准备、检查和卸载请用 x11vnc.sh（仍兼容旧参数）"
    echo "不安装桌面，不启用自动登录；退出后关闭 SSH 隧道。"
}
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --probe|--connect)
        [[ $# == 2 && "$(uname -s)" == Darwin ]] || { usage; exit 2; }
        host=$2
        case "$host" in sky|dev1|sky-home|dev1-home) ;; *) fail "仅接受 sky、dev1 或对应 -home 别名" ;; esac
        export LC_ALL=C LANG=C
        opts=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=6 -o ServerAliveInterval=15 -o ServerAliveCountMax=2 -o ControlMaster=no -o ControlPath=none)
        expected=${host%-home}
        [[ -r "$here/x11vnc.sh" ]] || fail "缺少同目录的 x11vnc.sh"
        if [[ "$host" == *-home ]]; then
            vpn_ip=$(bash "$here/../tailscale/tailscale.sh" --peer-ip "$expected") || exit 1
            configured=$(ssh -G "$host" 2>/dev/null | awk '$1=="hostname"{print $2; exit}') || fail "无法读取 SSH 配置"
            [[ -n "$vpn_ip" && "$configured" == "$vpn_ip" ]] || fail "$host 的 SSH 地址与组网设备不符，请核对别名，不会回退到内网"
            opts+=(-o "HostName=$vpn_ip")
            echo "$host：VPN 在线，目标地址匹配"
        fi
        identity=$(ssh "${opts[@]}" "$host" 'printf "%s %s" "$(hostname -s)" "$(id -u)"') || fail "$host：SSH 不可达，请核实网络、主机密钥和账号"
        read -r actual uid_remote extra <<< "$identity"
        [[ "$actual" == "$expected" && -z "$extra" ]] || fail "SSH 目标主机名不符"
        echo "$host：SSH 连接和目标主机名核对通过"
        # 远端使用本次传入的脚本，不依赖远端仓库版本或工作目录。
        [[ "$uid_remote" =~ ^[0-9]+$ ]] || exit 2
        suffix="$$.$RANDOM.$RANDOM"
        sock="/run/user/$uid_remote/desktop-$suffix"
        port=$(( 49152 + RANDOM % 15000 ))
        ssh "${opts[@]}" -o ExitOnForwardFailure=yes -T -L "127.0.0.1:$port:$sock/stream" "$host" "bash -s -- --serve $suffix" <"$here/x11vnc.sh" &
        pid=$!
        stop_tunnel() {
            # SSH 远程命令由脚本文件供给，客户端关闭时未必向后台监听器传递 HUP。
            if [[ "${ready:-false}" == true ]] && kill -0 "$pid" 2>/dev/null; then
                ssh "${opts[@]}" "$host" "test ! -d '$sock' || touch '$sock/stop'" </dev/null 2>/dev/null || :
            fi
            if kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null || :; fi
            wait "$pid" 2>/dev/null || :
        }
        trap stop_tunnel EXIT
        trap 'exit 130' INT TERM HUP
        ready=false
        for i in 1 2 3 4 5; do
            sleep 1
            if ! kill -0 "$pid" 2>/dev/null; then
                # 远端已输出具体失败原因，不重复报成隧道故障。
                trap - EXIT
                wait "$pid" || exit "$?"
                fail "图形会话在连接前已结束"
            fi
            if ssh "${opts[@]}" "$host" "test -S '$sock/stream'"; then ready=true; break; fi
        done
        $ready || fail "远端会话未就绪"
        if [[ "$1" == --probe ]]; then
            # 模拟先探测、再重连。只读协议头，不发起桌面初始化。
            for attempt in 1 2; do
                header=""
                IFS= read -r -t 8 header <"/dev/tcp/127.0.0.1/$port" || fail "第 ${attempt} 次 RFB 问候失败"
                [[ "$header" == "RFB 003."* ]] || fail "未收到 RFB 问候"
            done
            echo "$host：SSH 隧道和两次图形握手通过，未获取桌面画面"
            exit 0
        fi
        echo "仅共享当前远端桌面，关闭会话或按 Ctrl+C 即断开。"
        open "vnc://127.0.0.1:$port"
        wait "$pid"
        exit 0 ;;
    --check|--prepare|--uninstall)
        # 兼容已部署的命令，管理动作只交给服务端入口。
        exec bash "$here/x11vnc.sh" "$@" ;;
    *) usage >&2; exit 2 ;;
esac
