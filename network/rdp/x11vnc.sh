#!/usr/bin/env bash
# 共享当前账号已登录的 X11 会话。无常驻进程，不在远端开放 TCP 端口。
set -euo pipefail
fail() { printf '错误：%s\n' "$*" >&2; exit 1; }
trap 'fail "桌面共享失败，行号 $LINENO"' ERR
usage() {
    echo "用法：bash x11vnc.sh --check | --prepare [--dry-run] | --uninstall"
    echo "使用本人已有桌面；--serve 只供 SSH 隧道调用。"
}
private="$HOME/.local/share/shell-x11vnc"
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --prepare|--uninstall|--check|--serve) ;;
    *) usage >&2; exit 2 ;;
esac
[[ "$(uname -s)" == Linux && "$EUID" != 0 ]] || fail "请以远端普通用户身份执行"
grep -Eiq '^ID="?deepin"?$' /etc/os-release || fail "当前系统尚未适配"
umask 077
[[ -n "$HOME" && "$HOME" == /* && "$HOME" != / && ! -L "$HOME/.local" && ! -L "$HOME/.local/share" && ! -L "$private" ]] || fail "安装路径不安全"
if [[ "$1" == --prepare ]]; then
    [[ $# == 1 || ( $# == 2 && $2 == --dry-run ) ]] || exit 2
    if command -v x11vnc >/dev/null; then echo "沿用系统 x11vnc"; exit 0; fi
    if [[ -f "$private/.managed" && -x "$private/usr/bin/x11vnc" ]]; then echo "已有用户版程序"; exit 0; fi
    [[ ! -e "$private" ]] || fail "不覆盖非托管目录"
    command -v socat >/dev/null || fail "缺少 socat，请联系管理员"
    plan=$(LC_ALL=C apt-get -s install --no-install-recommends x11vnc)
    if grep -q '^Remv ' <<< "$plan"; then fail "依赖冲突"; fi
    packages=$(awk '/^Inst (x11vnc|libvncserver1|libvncclient1|libtk8.6)(:.*)? /{print $2}' <<<"$plan")
    [[ " $packages " == *x11vnc* ]] || fail "未找到 x11vnc 软件包"
    printf '仅在用户目录解包，不执行安装钩子：\n%s\n' "$packages"
    [[ ${2:-} != --dry-run ]] || exit 0
    mkdir -p "$HOME/.local/share"
    tmp=$(mktemp -d "$HOME/.local/share/.desktop.XXXXXXXX")
    clean() {
        if [[ -n "$tmp" && "$tmp" == "$HOME"/.local/share/.desktop.???????? && -d "$tmp" && ! -L "$tmp" ]]; then rm -rf -- "$tmp"; fi
    }
    trap clean EXIT
    cd "$tmp"
    mkdir pkg
    while IFS= read -r p; do
        [[ "$p" =~ ^[a-zA-Z0-9.:+-]+$ ]] || exit 2
        LC_ALL=C apt-get -o Acquire::AllowInsecureRepositories=false -o Acquire::Retries=2 download "$p"
        files=("$tmp/${p%%:*}_"*.deb)
        [[ ${#files[@]} == 1 && -f "${files[0]}" ]] || fail "下载包不唯一"
        [[ "$(dpkg-deb -f "${files[0]}" Package)" == "${p%%:*}" ]] || fail "包名不符"
        sha=$(apt-cache show "$p=$(dpkg-deb -f "${files[0]}" Version)" | awk '/^SHA256: / && !s {s=$2}END{print s}')
        [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || fail "缺少官方校验值"
        printf '%s  %s\n' "$sha" "${files[0]}" | sha256sum -c --status || fail "软件包校验失败"
        dpkg-deb -x "${files[0]}" pkg
    done <<<"$packages"
    LD_LIBRARY_PATH="$tmp/pkg/usr/lib/$(uname -m)-linux-gnu" "$tmp/pkg/usr/bin/x11vnc" -version >/dev/null 2>&1 || fail "运行库验证失败"
    echo 'shell-x11vnc-v1' >pkg/.managed
    mv -nT pkg "$private"
    [[ ! -e pkg ]] || fail "路径已存在，未覆盖"
    echo "用户目录已就绪，不启动常驻服务"
    exit 0
fi
if [[ $1 == --uninstall ]]; then
    [[ $# == 1 && -f "$private/.managed" && ! -L "$private/.managed" && -O "$private" && "$(cat "$private/.managed")" == shell-x11vnc-v1 ]] || fail "非托管安装"
    # 可逆停用，保留完整目录供用户核对。
    saved=$(mktemp -d "$HOME/.local/share/.desktop-kept.XXXXXXXX")
    mv "$private" "$saved/"
    echo "已移出使用路径：$saved；已有会话请手工断开"
    exit 0
fi
if [[ "$1" == --serve ]]; then
    [[ ( $# == 2 || ( $# == 3 && "${3:-}" == poll ) ) && "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
else [[ $# == 1 ]] || exit 2; fi
for tool in socat flock timeout; do
    command -v "$tool" >/dev/null || fail "缺少 $tool"
done
if [[ -x "$private/usr/bin/x11vnc" && -f "$private/.managed" ]]; then
    export PATH="$private/usr/bin:$PATH"
    export LD_LIBRARY_PATH="$private/usr/lib/$(uname -m)-linux-gnu"
fi
command -v x11vnc >/dev/null || fail "缺少桌面共享工具，请先 --prepare"
runtime=/run/user/$(id -u)
[[ -O "$runtime" && ! -L "$runtime" && "$(stat -c %a "$runtime")" == 700 ]] || fail "缺少私有用户会话目录"
command -v xdpyinfo >/dev/null || fail "缺少 xdpyinfo，无法核实图形会话"
export DISPLAY=:0
if command -v loginctl >/dev/null && sessions=$(loginctl list-sessions --no-legend --no-pager 2>/dev/null); then
    user_id=$(id -u)
    user_name=$(id -un)
    greeter=false
    graphical=false
    while read -r sid uid rest; do
        [[ "$sid" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        props=$(loginctl show-session "$sid" -p Class -p Type -p Display -p Remote -p State 2>/dev/null) || continue
        [[ "$props" == *Remote=no* && "$props" != *State=closing* ]] || continue
        if [[ "$props" == *Class=greeter* ]]; then greeter=true; continue; fi
        [[ "$uid" == "$user_id" && "$props" == *Class=user* ]] || continue
        case "$props" in
            *Type=x11*)
                graphical=true
                current=$(awk -F= '$1=="Display"{print $2}' <<<"$props")
                if [[ "$current" =~ ^:[0-9]+([.][0-9]+)?$ ]] && DISPLAY="$current" xdpyinfo >/dev/null 2>&1; then
                    export DISPLAY="$current"
                    break
                fi ;;
            *Type=wayland*) graphical=true ;;
        esac
    done <<< "$sessions"
    if $greeter && ! $graphical; then
        echo "$(hostname -s)：SSH 已连接，目标机停在登录界面。请在目标机用 $user_name 登录图形桌面，登录后可锁屏，请勿注销。" >&2
        exit 1
    fi
fi
if ! xdpyinfo >/dev/null 2>&1; then
    echo "未检测到本人可访问的 X11 桌面，请先在目标机登录一次，不会绕过登录界面" >&2
    exit 1
fi
echo "$(hostname -s)：已确认本人可访问的 X11 桌面（$DISPLAY）" >&2
if [[ "$1" == --check ]]; then exit 0; fi
sock="$runtime/desktop-$2"
mkdir -m 700 "$sock"
listener=""
stop_listener() {
    if [[ -n "$listener" ]]; then
        kill "$listener" 2>/dev/null || :
        wait "$listener" 2>/dev/null || :
        listener=""
    fi
}
cleanup() {
    stop_listener
    rm -f "$sock/stream" "$sock/viewer.lock" "$sock/stop"
    rmdir "$sock" 2>/dev/null || :
}
trap cleanup EXIT
trap 'exit 130' HUP TERM INT
# 屏幕共享可能先短连探测。仅在等待正式连接时允许重试，每条流独立运行一次。
cd "$sock"
# 短探测结束前到达的第二条连接会排队；每次只有一条流可访问桌面。
# 由进程锁判断会话是否存活，不依赖不同发行版的 x11vnc 回调行为。
# 优先按桌面变化采集，缺少扩展时由程序自行降级；兼容模式使用全屏轮询。
vnc_args="flock -w 5 viewer.lock timeout 12h x11vnc -norc -inetd -q -once -noclipboard -wait 20 -defer 15"
if [[ "${3:-auto}" == poll ]]; then vnc_args="$vnc_args -noxdamage"; fi
socat -T 1800 'UNIX-LISTEN:stream,mode=0600,fork,max-children=2' \
    "EXEC:$vnc_args" &
listener=$!
deadline=$((SECONDS + 60))
idle=-1
while [[ ! -e stop ]]; do
    if ! kill -0 "$listener" 2>/dev/null; then wait "$listener" || exit "$?"; exit 1; fi
    if [[ ! -f viewer.lock ]]; then
        (( SECONDS < deadline )) || fail "60 秒内未收到连接，隧道已关闭"
    elif flock -n viewer.lock true; then
        if (( idle < 0 )); then idle=$SECONDS; fi
        if (( SECONDS - idle >= 4 )); then break; fi
    else
        idle=-1
    fi
    sleep 0.3
done
