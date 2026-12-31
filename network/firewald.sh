#!/usr/bin/env bash
# firewald.sh：管理 Linux 防火墙。默认读取状态；不改 SSH，不清空原规则。
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
die() { echo "错误：$*" >&2; exit 1; }
usage() {
    cat <<'USAGE'
用法：bash network/firewald.sh [操作] [--backend auto|nft|ufw|firewalld|iptables|pf] [--dry-run]
  --status, --check            查看防火墙和当前规则，默认操作
  --enable                     启用现有配置，不安装后端
  --open 端口[/tcp|udp]         放行端口，默认 TCP
  --close 端口[/tcp|udp]        拒绝端口的外部访问
  --from IPv4/CIDR             指定可信来源（不自动放行全网）
  --zone 名称                   firewalld 区域（默认使用默认区域）
  --apply 网卡 直连网段          建立开发网段限制，兼容旧入口
  --remove 网卡 直连网段         移除开发网段限制，须显式 --yes
  --scan                        探测本机监听端口，按进程关键词匹配开发服务并显示结果（只读）
  --detect                      与 --apply 联用：按实际监听端口+进程关键词生成限制列表，并入现有配置
  --keywords REGEX              覆盖默认进程关键词列表（配合 --scan / --detect 使用）
  --dry-run                    只预览，不写配置（旧用法：--dry-run 网卡 直连网段）
  --yes                        确认移除保护或远程启用防火墙
示例：sudo bash network/firewald.sh --open 6379/tcp --from 192.168.1.0/24
      sudo bash network/firewald.sh --close 6379/tcp
      bash network/firewald.sh --scan
      sudo bash network/firewald.sh --apply enp2s0 192.168.1.0/24 --detect --dry-run
仅管理本脚本所属的 nft 表；不支持自动更改其他 nft 表或 PF 规则。
iptables 变更仅本次运行有效。端口规则不等价于服务已监听。
USAGE
}
action= backend=auto spec= network= iface= source_ip= zone= dry=false yes=false
use_detect=false
service_kw='mysqld|mariadb|postgres|redis|nginx|httpd|apache|caddy|haproxy|tengine|java|node|python|ruby|php-fpm|nacos|elastic|kibana|prometheus|grafana|telegraf|minio|zookeeper|kafka|rabbitmq|memcached|verdaccio|mihomo|clash'
tcp_block=7848,9849 udp_block=
detect_warn_procinfo=0
unit=/etc/systemd/system/shell-dev-lan.service
conf=/etc/shell-dev-lan.nft
choose() { [ -z "$action" ] || die "只能指定一个操作"; action=$1; }
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -s|--check|--status|status|--list) choose status; shift ;;
        --enable|enable) choose enable; shift ;;
        --open|open|--allow|--close|close|--deny)
            [ $# -ge 2 ] || die "缺少端口"
            case "$1" in --open|open|--allow) choose open ;; *) choose close ;; esac
            spec=$2; shift 2 ;;
        --backend|--zone|--from)
            [ $# -ge 2 ] && [[ -n "$2" && "$2" != -* ]] || die "选项缺少值"
            case "$1" in --backend) backend=$2 ;; --zone) zone=$2 ;; --from) source_ip=$2 ;; esac
            shift 2 ;;
        --apply|--remove)
            [ $# -ge 3 ] || die "需要网卡和开发网段"
            choose "${1#--}"; iface=$2; network=$3; shift 3 ;;
        --scan|--list-services|scan) choose detect; shift ;;
        --detect) use_detect=true; shift ;;
        --keywords)
            [ $# -ge 2 ] && [[ -n "$2" && "$2" != -* ]] || die "--keywords 缺少值"
            service_kw=$2; shift 2 ;;
        --dry-run)
            dry=true; shift
            if [ $# -eq 2 ] && [[ "$1" != -* && "$2" == */* && "$1" != open && "$1" != close ]]; then
                choose apply; iface=$1; network=$2; shift 2
            fi ;;
        --yes|-y) yes=true; shift ;;
        *) die "未知参数：$1" ;;
    esac
done
action=${action:-status}
valid_net() {
    [[ "$1" =~ ^[0-9.]+/[0-9]{1,2}$ ]] &&
      awk -v s="$1" 'BEGIN{split(s,t,"/");if(t[2]<1 || t[2]>32 || split(t[1],a,".")!=4)exit 1;
        for(i=1;i<=4;i++)if(a[i]!~/^(0|[1-9][0-9]*)$/||a[i]>255)exit 1}'
}
if [ -n "$source_ip" ]; then
    [ "$action" = open ] || die "--from 仅用于放行"
    valid_net "$source_ip" || die "请提供非全网 IPv4 CIDR，单机请用 /32"
fi
if [[ "$action" = open || "$action" = close ]]; then
    [ -n "$spec" ] || die "端口不能为空"
fi
if [ -n "$spec" ]; then
    [[ "$spec" =~ ^[1-9][0-9]{0,4}(/tcp|/udp)?$ ]] || die "端口格式应为 6379 或 6379/tcp"
    port=${spec%/*}; proto=${spec#*/}; [ "$proto" != "$spec" ] || proto=tcp
    [ "$port" -le 65535 ] || die "端口超出范围"
    if [ "$proto" = tcp ]; then
        ssh_port=${SSH_CONNECTION:-}; ssh_port=${ssh_port##* }
        [[ "$port" != 22 && "$port" != "$ssh_port" ]] || die "不修改 SSH 端口"
        if command -v ss >/dev/null && ss -H -lntp "sport = :$port" 2>/dev/null | grep -q sshd; then die "端口属于 SSH"; fi
    fi
fi
[[ -z "$zone" || "$zone" =~ ^[A-Za-z0-9_.-]+$ ]] || die "区域格式错误"
have() { command -v "$1" >/dev/null 2>&1; }
omit_ports() { # $1=端口列表 $2=逗号分隔的需排除端口
    printf '%s\n' "$1" | tr ',' '\n' | awk -v omit="$2" '
        BEGIN { n = split(omit, a, ",") }
        NF { v = $1; for (i = 1; i <= n; i++) if (v == a[i]) next; print v }
    ' | sort -nu | paste -sd, -
}
# 收集「协议<TAB>端口<TAB>进程名」：监听端口且进程名匹配关键词。
# 需要管理员权限才能读到其他进程的信息；读不到的监听端口跳过并计数。
detect_collect() {
    local kw=$1 line addr port proc proto f last
    local ignored=0
    if have ss; then
        for proto in tcp udp; do
            if [ "$proto" = tcp ]; then f=-lntp; else f=-lnup; fi
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                addr=$(printf '%s\n' "$line" | awk '{print $4}')
                port=${addr##*:}
                [[ $port =~ ^[1-9][0-9]*$ ]] || continue
                proc=$(printf '%s\n' "$line" | sed -n 's/.*users:((\("\([^"]*\)"\).*/\2/p' | head -n 1)
                if [ -z "$proc" ]; then
                    ignored=$((ignored + 1))
                    continue
                fi
                if printf '%s\n' "$proc" | grep -Eqi "$kw"; then
                    printf '%s\t%s\t%s\n' "$proto" "$port" "$proc"
                fi
            done < <(ss -H "$f" 2>/dev/null || true)
        done
    elif have lsof; then
        for proto in tcp udp; do
            if [ "$proto" = tcp ]; then f='-iTCP -sTCP:LISTEN'; else f=-iUDP; fi
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                proc=${line%% *}
                [ -n "$proc" ] || continue
                last=$(printf '%s\n' "$line" | awk '{print $9}')
                case "$last" in *'->'*) continue ;; esac
                port=${last##*:}
                [[ $port =~ ^[0-9]+$ ]] || continue
                if printf '%s\n' "$proc" | grep -Eqi "$kw"; then
                    printf '%s\t%s\t%s\n' "$proto" "$port" "$proc"
                fi
            done < <(lsof -nP $f 2>/dev/null || true)
        done
    elif have netstat; then
        for proto in tcp udp; do
            if [ "$proto" = tcp ]; then f="-lntp"; else f="-lnup"; fi
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                addr=$(printf '%s\n' "$line" | awk '{print $4}')
                port=${addr##*:}
                [[ $port =~ ^[0-9]+$ ]] || continue
                last=${line##* }
                case "$last" in
                    */*) proc=${last##*/} ;;
                    *) continue ;;
                esac
                if printf '%s\n' "$proc" | grep -Eqi "$kw"; then
                    printf '%s\t%s\t%s\n' "$proto" "$port" "$proc"
                fi
            done < <(netstat "$f" 2>/dev/null || true)
        done
    else
        die "缺少 ss/lsof/netstat，无法探测监听端口"
    fi
    # 计数在命令替换的子 Shell 中，用专门的记录传回；不混入端口数组。
    printf 'skipped\t%d\t-\n' "$ignored"

}
# 只读展示探测结果；供 --scan 使用
detect_report() {
    local raw
    detect_warn_procinfo=0
    raw=$(detect_collect "$service_kw")
    detect_warn_procinfo=$(printf '%s\n' "$raw" | awk -F'\t' '$1=="skipped"{print $2+0}')
    raw=$(printf '%s\n' "$raw" | awk -F'\t' '$1!="skipped"')
    local management="${SSH_CONNECTION:-}"
    management=${management##* }
    raw=$(printf '%s\n' "$raw" | awk -F'\t' -v ssh="$management" '
        $1=="tcp" && ($2==22 || $2==ssh || $3 ~ /^sshd/) {next}
        $2>=1 && $2<=65535 && !seen[$1,$2]++ {print}')

    echo "进程关键词：$service_kw"
    local ssh_listener="${SSH_CONNECTION:-}"
    ssh_listener=${ssh_listener##* }
    raw=$(printf '%s\n' "$raw" | awk -F'\t' -v port="$ssh_listener" '
        $1=="tcp" && ($2==22 || $2==port || $3 ~ /^sshd/) {next}
        $2>=1 && $2<=65535 && !seen[$1,$2]++ {print}')
    if [ -n "$raw" ]; then
        echo "匹配的监听端口："
        printf '%s\n' "$raw" | awk -F'\t' '{printf "  %-4s %s (%s)\n", $1, $2, $3}'
        echo "派生限制列表（排除仅本机 $tcp_block）："
        echo "  tcp: $(omit_ports "$(printf '%s\n' "$raw" | awk -F'\t' '$1=="tcp"{print $2}' | sort -nu | paste -sd, -)" "$tcp_block")"
        echo "  udp: $(omit_ports "$(printf '%s\n' "$raw" | awk -F'\t' '$1=="udp" && $2>0 && $2<=65535 {print $2}' | sort -nu | paste -sd, -)" "$udp_block")"
    else
        echo "没有匹配关键词的监听端口"
    fi
    if [ "$detect_warn_procinfo" -gt 0 ]; then
        echo "警告：$detect_warn_procinfo 个监听端口读不到进程信息（非管理员运行？），未计入结果"
    fi
    echo "提示：确认后执行 --apply <网卡> <直连网段> --detect 生成限制规则"
}
[ "$use_detect" = true ] && {
    [ "$action" = apply ] || [ "$action" = detect ] || die "--detect 仅与 --apply 或 --scan 联用"
}
guard=false
[ ! -e "$unit" ] || guard=true
if [[ "$action" = apply || "$action" = remove || ( "$backend" = auto && "$guard" = true ) ]]; then
    [[ "$backend" = auto || "$backend" = nft || "$backend" = nftables ]] || die "开发网段规则只由 nft 管理"
    backend=nft
fi
if [[ "$action" = detect ]]; then
    detect_report
    exit 0
fi
if [ "$backend" = auto ]; then
    if [ "$(uname -s)" = Darwin ]; then backend=pf
    elif have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then backend=firewalld
    elif have ufw && LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then backend=ufw
    elif have systemctl && systemctl is-active --quiet nftables; then backend=nft
    elif have iptables && ! have nft; then backend=iptables
    elif have nft; then backend=nft
    elif have ufw; then backend=ufw
    elif have firewall-cmd; then backend=firewalld
    else die "无可用后端，请明确指定 --backend 或安装系统防火墙"; fi
fi
case "$backend" in nft|nftables) backend=nft; tool=nft ;; firewalld) tool=firewall-cmd ;; ufw|iptables) tool=$backend ;; pf) tool=pfctl ;; *) die "不支持后端：$backend" ;; esac
[ -z "$zone" ] || [ "$backend" = firewalld ] || die "--zone 仅用于 firewalld"
if [ "$dry" != true ] || [ "$action" = status ]; then have "$tool" || die "缺少命令 $tool"; fi
run() {
    if [ "$dry" = true ]; then printf '预览：'; printf ' %q' "$@"; echo
    else "$@"; fi
}
echo "防火墙后端：$backend"
if [[ "$action" = status ]]; then
    if have ss; then echo "本机实际监听："; ss -H -lntu | awk '{print $1, $5}'; fi
    if [ "$EUID" != 0 ]; then
        echo "非管理员无法完整读取过滤规则。请使用 sudo 再查。"
        if have systemctl; then systemctl is-active shell-dev-lan.service nftables.service firewalld.service ufw.service || true; fi
        exit 3
    fi
    case "$backend" in
        nft)
            if [ "$guard" = true ]; then
                read -r brand label iface network extra < "$unit"
                [[ "$brand $label" = "# shell-dev-lan" && -z "$extra" ]] || die "无法识别现有服务"
            else nft list ruleset; exit 0; fi ;;
        ufw) ufw status verbose; exit ;;
        firewalld) firewall-cmd --state; firewall-cmd --list-all-zones; exit ;;
        iptables) iptables -S INPUT; exit ;;
        pf) pfctl -s info; pfctl -sr; exit ;;
    esac
fi
[ "$dry" = true ] || [ "$EUID" = 0 ] || die "请在服务器终端通过 sudo 执行"
if [[ "$action" = enable && -n "${SSH_CONNECTION:-}" && "$yes" != true && "$dry" != true ]]; then
    die "远程启用前请确认已有规则允许 SSH；核对后再加 --yes"
fi
if [[ "$action" = enable ]]; then
    case "$backend" in
        nft)
            if [ "$guard" = true ]; then
                run nft -c -f "$conf"; run systemctl enable shell-dev-lan.service; run systemctl restart shell-dev-lan.service
                [ "$dry" = true ] || nft list table inet shell_dev_lan
            else
                [ -s /etc/nftables.conf ] || die "未找到已配置的 nftables 服务，请先用 --apply"
                if grep -Eq '^[[:space:]]*flush[[:space:]]+ruleset' /etc/nftables.conf; then die "系统配置会清空规则集，拒绝自动启用"; fi
                run nft -c -f /etc/nftables.conf; run systemctl enable --now nftables
            fi ;;
        firewalld) run systemctl enable --now firewalld ;;
        ufw) run ufw --force enable ;;
        iptables) run systemctl enable --now iptables ;;
        pf) run pfctl -E ;;
    esac
    exit
fi
if [[ "$action" = open || "$action" = close ]]; then
    if [ "$guard" = true ] && [ "$backend" != nft ]; then die "当前有开发网段策略，避免混用后端"; fi
    if [ "$action" = open ] && [ -z "$source_ip" ] && [ "$backend" != nft ]; then
        die "请通过 --from 指定可信网段"
    fi
    case "$backend" in
        pf) die "PF 仅支持状态和启用，未预设受管锚点时不改系统规则" ;;
        firewalld)
            if [ -z "$zone" ]; then if [ "$dry" = true ]; then zone=public; else zone=$(firewall-cmd --get-default-zone); fi; fi
            [[ "$zone" =~ ^[A-Za-z0-9_.-]+$ ]] || die "无法确定区域"
            deny="rule priority=\"-110\" port port=\"$port\" protocol=\"$proto\" drop"
            allow="rule priority=\"-120\" family=\"ipv4\" source address=\"$source_ip\" port port=\"$port\" protocol=\"$proto\" accept"
            for scope in permanent runtime; do
                args=(--zone="$zone")
                [ "$scope" != permanent ] || args+=(--permanent)
                existing=""; if [ "$dry" != true ]; then existing=$(firewall-cmd "${args[@]}" --list-rich-rules); fi
                while IFS= read -r rule; do
                    if [[ "$rule" == 'rule priority="-120" '* && "$rule" == *"port port=\"$port\" protocol=\"$proto\" accept" ]]; then
                        run firewall-cmd "${args[@]}" --remove-rich-rule="$rule"
                    fi
                done <<< "$existing"
                if ! grep -Fxq "$deny" <<< "$existing"; then run firewall-cmd "${args[@]}" --add-rich-rule="$deny"; fi
                if [ "$action" = open ]; then run firewall-cmd "${args[@]}" --add-rich-rule="$allow"; fi
            done
            exit ;;
        ufw)
            # 仅移除之前由本工具添加的放行项；保留原有兜底拒绝。
            listing=""
            if [ "$dry" != true ]; then
                listing=$(LC_ALL=C ufw status numbered)
                grep -qx "Status: active" <<< "$listing" || die "请先核实 SSH 并启用 ufw"
                while read -r n; do
                    if [[ "$n" =~ ^[0-9]+$ ]]; then run ufw --force delete "$n"; fi
                done < <(awk -v label="shell-allow-$proto-$port" '
                    $NF==label && /^\[/ {v=$0;sub(/^[[] */,"",v);sub(/].*/,"",v);print v}' <<< "$listing" | sort -rn)
            fi
            if ! grep -Fq "# shell-deny-$proto-$port" <<< "$listing"; then
                run ufw insert 1 deny in proto "$proto" to any port "$port" comment "shell-deny-$proto-$port"
            fi
            if [ "$action" = open ]; then run ufw insert 1 allow in proto "$proto" from "$source_ip" to any port "$port" comment "shell-allow-$proto-$port"; fi
            run ufw status numbered; exit ;;
        iptables)
            chain="SHELL_${proto}_$port"
            if iptables -w -nL "$chain" >/dev/null 2>&1; then
                iptables -w -C INPUT ! -i lo -p "$proto" --dport "$port" -j "$chain" || die "同名链不属于本脚本"
                [ "$(iptables -w -S "$chain" | grep -c '^-A ')" -le 2 ] || die "现有链含未识别规则"
                run iptables -w -R "$chain" 1 -j DROP
                if [ "$dry" = false ] && [ "$(iptables -w -S "$chain" | grep -c '^-A ')" -eq 2 ]; then
                    run iptables -w -D "$chain" 2
                fi
            else
                run iptables -w -N "$chain"
                run iptables -w -A "$chain" -j DROP
                run iptables -w -I INPUT 1 ! -i lo -p "$proto" --dport "$port" -j "$chain"
            fi
            if [ "$action" = open ]; then run iptables -w -I "$chain" 1 -s "$source_ip" -j ACCEPT; fi
            echo "iptables 仅修改运行时 IPv4。"; exit ;;
        nft)
            if [ -e "$conf" ] && [ ! -r "$conf" ]; then die "已有防火墙，普通账号无权读配置，请用 sudo 预览该端口"; fi
            [ -r "$conf" ] && [ -r "$unit" ] || die "请先 --apply 网卡 开发网段"
            read -r prefix owner iface network extra < "$conf"
            [[ "$prefix $owner" = "# shell-dev-lan" && -z "$extra" ]] || die "无法识别网段标记"
            [ -z "$source_ip" ] || [ "$source_ip" = "$network" ] || die "来源必须与已安装的开发网段一致"
            if [ "$proto" = tcp ] && [[ "$port" = 7848 || "$port" = 9849 ]]; then die "内部端口固定仅本机可用"; fi ;;
    esac
fi

valid_net "$network" && [[ "$iface" =~ ^[a-zA-Z0-9_.-]+$ && "$iface" != -* && "$iface" != lo ]] || die "网卡或网段格式无效"
have awk || die "缺少 awk"
if [[ "$action" != remove && "$action" != status ]]; then
    if have ip; then
        ip -4 route show dev "$iface" scope link | awk -v net="$network" '$1==net{ok=1} END{exit !ok}' ||
            die "网段不匹配该网卡的直连路由"
    elif [ "$dry" = true ] && [ ! -e "$unit" ] && [ "$action" = apply ]; then
        echo "离线预览：本机没有 Linux ip 命令，尚未验证目标机的网卡和直连路由。" >&2
    else
        die "需要 ip 校验网卡和直连路由"
    fi
fi
tag="# shell-dev-lan $iface $network"
for path in "$unit" "$conf"; do
    if [ -e "$path" ] && [ ! -r "$path" ]; then die "当前账号无权读取已有规则，请使用 sudo 再预览；不会用默认值覆盖。"; fi
    if [ -L "$path" ] || { [ -e "$path" ] && ! grep -qxF "$tag" "$path"; }; then
        die "配置与给定网卡或网段不一致，拒绝覆盖：$path"
    fi
done
if [[ "$action" = apply && ! -e "$conf" && -e "$unit" ]]; then die "已有防火墙单元但配置缺失；请先恢复备份"; fi
if [ "$action" = status ]; then
    nft list table inet shell_dev_lan
    systemctl is-enabled shell-dev-lan.service
    systemctl is-active shell-dev-lan.service
    exit
fi
if [ "$action" = remove ]; then
    [[ -f "$unit" && -f "$conf" ]] || die "缺少本脚本的配置"
    [ "$yes" = true ] || [ "$dry" = true ] || die "先将服务改为本机地址，确认无暴露风险后再加 --yes"
    run systemctl disable --now shell-dev-lan.service
    if nft list table inet shell_dev_lan >/dev/null 2>&1; then run nft delete table inet shell_dev_lan; fi
    run rm -f -- "$unit" "$conf"
    run systemctl daemon-reload
    exit
fi
if [ ! -e "$conf" ] && [ "$EUID" = 0 ] && [ "$dry" != true ]; then
    nft list tables >/dev/null || die "无法读取规则表"
    if nft list table inet shell_dev_lan >/dev/null 2>&1; then die "现有同名表不受脚本管理"; fi
fi
tcp_in=3306,6379,8080,8091,8848,9848
tcp_block=7848,9849
udp_in= udp_block=
if [ -e "$conf" ]; then
    # 兼容旧版配置，从旧文件提取精确端口，不 source 配置。
    parse_ports() {
        awk -v proto="$1" -v kind="$2" '
           index($0,proto" dport {") {
               v=$0; sub(/^.*dport [\{]/,"",v); sub(/[}].*/,"",v); gsub(/[[:space:]]/,"",v)
               if (kind=="allow" && /ip saddr/ && / accept$/)print v
               if (kind=="block" && / drop$/ && !/ip saddr/) print v
           }' "$conf"
    }
    for pr in tcp udp; do
        allow=$(parse_ports "$pr" allow)
        # 生成器始终先写受限服务的兜底拒绝，再写额外禁用项。
        block=$(awk -v proto="$pr" -v allow="$allow" '
            index($0,proto" dport {") && / drop$/ {
                v=$0; sub(/^.*dport [{]/,"",v); sub(/[}].*/,"",v); gsub(/[[:space:]]/,"",v)
                if (v!=allow) print v
            }' "$conf" | paste -sd, -)
        for val in "$allow" "$block"; do [[ -z "$val" || "$val" =~ ^[0-9]+(,[0-9]+)*$ ]] || die "端口列表异常"; done
        if [ "$pr" = tcp ]; then tcp_in=$allow; tcp_block=$block; else udp_in=$allow; udp_block=$block; fi
    done
fi
ports() {
    printf '%s,%s\n' "$1" "$2" | tr ',' '\n' | awk -v omit="$3" 'NF && $1!=omit {print $1}' | sort -nu | paste -sd, -
}
if [ "$use_detect" = true ] && [ "$action" = apply ]; then
    # 按实际监听端口+进程关键词生成限制列表，并入（不覆盖）现有配置中的端口
    detect_warn_procinfo=0
    raw=$(detect_collect "$service_kw")
    detect_warn_procinfo=$(printf '%s\n' "$raw" | awk -F'\t' '$1=="skipped"{print $2+0}')
    raw=$(printf '%s\n' "$raw" | awk -F'\t' '$1!="skipped"')
    d_tcp=$(printf '%s\n' "$raw" | awk -F'\t' '$1=="tcp" && $3 !~ /^sshd/ && $2>0 && $2<=65535{print $2}' | sort -nu | paste -sd, -)
    d_udp=$(printf '%s\n' "$raw" | awk -F'\t' '$1=="udp" && $2>0 && $2<=65535 {print $2}' | sort -nu | paste -sd, -)
    d_tcp=$(omit_ports "$d_tcp" "$tcp_block")
    d_udp=$(omit_ports "$d_udp" "$udp_block")
    # 显式关闭和 SSH 保护优先；探测不是更改管理入口的授权。
    management=${SSH_CONNECTION:-}
    management=${management##* }
    d_tcp=$(omit_ports "$d_tcp" "22,$management")
    if [ "$detect_warn_procinfo" -gt 0 ]; then echo "警告：有 $detect_warn_procinfo 个监听项未显示进程，未自动纳入。" >&2; fi
    if [ -z "$d_tcp" ] && [ -z "$d_udp" ]; then
        die "--detect 未探测到匹配关键词的服务端口，拒绝生成空限制规则。可用 --scan 查看详情、--keywords 调整关键词，或去掉 --detect 使用内置默认端口"
    fi
    echo "--detect：本次限制列表 tcp=[$d_tcp] udp=[$d_udp]（已合并现有配置）"
    tcp_in=$(ports "$tcp_in" "$d_tcp" "")
    udp_in=$(ports "$udp_in" "$d_udp" "")
fi
if [[ "$action" = open || "$action" = close ]]; then
    in= out=
    if [ "$action" = open ]; then in=$port; else out=$port; fi
    if [ "$proto" = tcp ]; then
        tcp_in=$(ports "$tcp_in" "$in" "$out"); tcp_block=$(ports "$tcp_block" "$out" "$in")
    else
        udp_in=$(ports "$udp_in" "$in" "$out"); udp_block=$(ports "$udp_block" "$out" "$in")
    fi
fi
tcp_block=$(ports "$tcp_block" 7848,9849 "")
rules() {
    printf '%s\n' "$tag" 'table inet shell_dev_lan' 'delete table inet shell_dev_lan' 'table inet shell_dev_lan {' \
        '  chain incoming {' '    type filter hook input priority -10; policy accept;' '    iifname "lo" accept'
    for pr in tcp udp; do
        if [ "$pr" = tcp ]; then allow=$tcp_in; block=$tcp_block; else allow=$udp_in; block=$udp_block; fi
        if [ -n "$block" ]; then printf '    %s dport { %s } drop\n' "$pr" "$block"; fi
        if [ -n "$allow" ]; then
            printf '    iifname "%s" ip saddr %s %s dport { %s } accept\n' "$iface" "$network" "$pr" "$allow"
            printf '    %s dport { %s } drop\n' "$pr" "$allow"
        fi
    done
    printf '%s\n' '  }' '}'
}
if [ "$dry" = true ]; then rules; exit 0; fi
have systemctl || die "缺少 systemctl"
umask 077
tmp=$(mktemp -d /etc/.dev-lan.XXXXXXXX)
trap 'rm -f -- "$tmp/rules" "$tmp/unit"; rmdir "$tmp"' EXIT
rules > "$tmp/rules"
nft -c -f "$tmp/rules"
cat > "$tmp/unit" <<EOF
$tag
[Unit]
Description=Restrict development services to the directly connected LAN
After=nftables.service
Before=network-pre.target
Wants=network-pre.target
DefaultDependencies=no
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$(command -v nft) -f $conf
[Install]
WantedBy=multi-user.target
EOF
for f in "$unit" "$conf"; do
    if [ -f "$f" ]; then
        backup=$(mktemp "$f.bak.XXXXXXXX")
        cp -p "$f" "$backup"
        printf '原文件备份：%s\n' "$backup"
    fi
done
install -m 644 "$tmp/unit" "$unit"
install -m 600 "$tmp/rules" "$conf"
systemctl daemon-reload
systemctl enable shell-dev-lan.service
systemctl restart shell-dev-lan.service
nft list table inet shell_dev_lan
echo "已限制来源。其他防火墙仍然生效；服务还需单独配置监听、认证和启动。"
