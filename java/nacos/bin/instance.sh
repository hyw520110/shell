#!/usr/bin/env bash
# 单机 Nacos 备份卸载和离线重装。拒绝运行中实例，不调用数据库重建或清理服务。
set -euo pipefail
umask 077
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
die() { printf 'Nacos 操作中止：%s\n' "$*" >&2; exit 1; }
case "${1:-}" in
    -h|--help) echo "通过 nacos.sh --bind-dev 目录 本机IP [--dry-run]、--uninstall 或 --restore-from 备份目录 --package 本机压缩包 操作"; exit ;;
    --check) exec bash "$here/../nacos.sh" "$@" ;;
    --uninstall|--restore|--preflight|--bind-dev) ;;
    *) die "未知参数" ;;
esac
target=${2:-}
home=$(cd "$HOME" && pwd -P)
[[ "$target" = /*/nacos && ! -L "$target" ]] || die "需指定独立 nacos 目录，不能是软链接"
parent=$(cd "$(dirname "$target")" && pwd -P) || die "父目录不存在"
target="$parent/nacos"
[[ "$parent" = "$home" || "$parent" = "$home/"* ]] && [[ "$target" != "$home" && "$parent" != *'/.git/'* ]] || die "仅允许用户应用目录"
check_tree() {
    [[ -d "$1" && -O "$1" && ! -L "$1" && -s "$1/target/nacos-server.jar" &&
       -s "$1/conf/application.properties" && ! -e "$1/.git" ]] || die "目录不完整或不归当前用户所有"
    local links
    links=$(find "$1" -type l -print -quit) || die "无法核对文件结构"
    [ -z "$links" ] || die "实例含符号链接，请手动核实"
}
check_stopped() {
    local result
    result=$(ps -ww -A -o comm= -o args= | awk -v root="$target/" '
        $1 ~ /(^|\/)java$/ && index($0,root) && index($0,"nacos-server.jar") {print "active"}') || die "读不到进程表"
    [ -z "$result" ] || die "当前实例尚在运行，请先优雅停止"
    # 相对路径启动的老实例可能只在工作目录中体现安装位置。
    if [ -d /proc/self ]; then
        local proc
        for proc in /proc/[0-9]*/cwd; do
            [ -O "${proc%/*}" ] || continue
            if [[ "$proc" -ef "$target" || "$proc" -ef "$target/bin" ]]; then
                if [ -r "${proc%/*}/comm" ] && grep -qx java "${proc%/*}/comm"; then
                    die "安装目录仍存在 Java 进程，请核对所属实例"
                fi
            fi
        done
    fi
}
check_package() {
    local package="$1"
    [[ -f "$package" && ! -L "$package" ]] || die "安装包无效"
    tar -tzf "$package" | awk 'index($0,"nacos/")!=1 || /(^|\/)\.\.(\/|$)/ {bad=1} END{exit bad}' || die "包内路径异常"
    tar -tvzf "$package" | awk '!/^[-d]/ {bad=1} END{exit bad}' || die "压缩包含链接或非普通条目"
}
if [ "$1" = --bind-dev ]; then
    # 只配置已初始化的独立实例，不新建账号、变更鉴权或启停服务。
    [[ $# -eq 3 || ( $# -eq 4 && "$4" = --dry-run ) ]] || die "用法：--bind-dev 安装目录 本机开发网卡IPv4 [--dry-run]"
    addr=$3
    [[ "$addr" =~ ^[0-9]+(\.[0-9]+){3}$ && "$addr" != 127.* && "$addr" != 0.* ]] || die "需提供本机开发网卡地址"
    check_tree "$target"
    check_stopped
    unit=/etc/systemd/system/shell-dev-lan.service
    [ -f "$unit" ] && [ ! -L "$unit" ] && [ ! -w "$unit" ] && systemctl is-active --quiet shell-dev-lan.service ||
        die "尚未启用网段防护，不调整监听"
    read -r tag owner nic cidr rest < "$unit"
    [[ "$tag $owner" = "# shell-dev-lan" && -z "$rest" && "$nic" =~ ^[[:alnum:]_.-]+$ && "$nic" != -* ]] || die "无法识别防护配置"
    ip -o -4 address show dev "$nic" scope global | awk -v addr="$addr" '{split($4,a,"/");if(a[1]==addr)ok=1}END{exit !ok}' || die "地址不在受保护网卡上"
    ip -4 route show dev "$nic" scope link | awk -v net="$cidr" '$1==net{ok=1}END{exit !ok}' || die "开发网段发生变化，请核实"
    conf="$target/conf/application.properties"
    rules=/etc/shell-dev-lan.nft
    [ -f "$rules" ] && [ ! -L "$rules" ] && [ ! -w "$rules" ] || die "无法核对开发网段规则"
    # 旧版单元即使处于 active，也可能未限制独立控制台的 8080 端口。
    for port in 8080 8848 9848 7848 9849; do
        awk -v p="$port" -v prefix="iifname \"$nic\" ip saddr $cidr " '
            /tcp dport \{/ {
                line=$0; sub(/^ +/,"",line)
                list=line; sub(/^.*\{ */,"",list); sub(/ *\}.*/,"",list); gsub(/ /,"",list)
                if (index("," list ",", "," p ",")==0) next
                if (index(line,prefix)==1 && / accept$/) allow=1
                if (line ~ /^tcp dport / && / drop$/) deny=1
            }
            END {exit !(deny && (p==7848 || p==9849 ? !allow : allow))}
        ' "$rules" || die "开发网段规则未覆盖 TCP $port，请先复核 --apply 预览和实际规则"
    done
    awk -F= '/^[[:space:]]*(server.port|nacos.server.port|nacos.console.port)[[:space:]]*=/ {
        gsub(/[[:space:]]/,""); if ($2 != ($1=="nacos.console.port" ? 8080 : 8848)) exit 1
    }' "$conf" || die "非默认端口需单独核对防火墙，未调整监听"
    for key in nacos.core.auth.enabled nacos.core.auth.console.enabled nacos.core.auth.admin.enabled; do
        awk -F= -v k="$key" '$1==k{v=$2;n++}END{exit !(n==1 && v=="true")}' "$conf" || die "请先明确启用 $key"
    done
    for key in nacos.core.auth.plugin.nacos.token.secret.key nacos.core.auth.server.identity.key nacos.core.auth.server.identity.value; do
        awk -F= -v k="$key" '$1==k && length($2)>0 && $2 !~ /^[$]/{n++}END{exit n!=1}' "$conf" || die "请核实鉴权密钥是否已初始化"
    done
    bash "$here/check-mysql.sh" --check "$target" --require-admin || die "现有库未通过管理员校验，不开放控制台"
    echo "受控开发网段：$nic $cidr；本机绑定 $addr；保留原有认证和端口。"
    [ "${4:-}" != --dry-run ] || exit 0
    temp=$(mktemp "$target/conf/.lan.XXXXXXXX")
    trap 'rm -f -- "$temp"' EXIT
    LC_ALL=C awk -v addr="$addr" '
        BEGIN {k["server.address"]=1;k["nacos.console.address"]=1;k["nacos.inetutils.ip-address"]=1}
        {p=$0; sub(/=.*/, "",p); gsub(/^[[:space:]]+|[[:space:]]+$/, "",p); if(!(p in k))print}
        END {print "server.address=" addr; print "nacos.console.address=" addr; print "nacos.inetutils.ip-address=" addr}
    ' "$conf" > "$temp"
    if cmp -s "$temp" "$conf"; then echo "地址无需更改"; exit 0; fi
    backup=$(mktemp "$target/conf/application.properties.before-lan.XXXXXXXX")
    cat "$conf" > "$backup"
    chmod 600 "$backup" "$temp"
    echo "原配置备份：$backup"
    check_stopped
    mv -f "$temp" "$conf"
    echo "监听配置已更新；请单独启动并复核控制台和 gRPC 端口。"
    exit 0
fi
if [ "$1" = --preflight ]; then
    check_tree "$target"
    check_stopped
    check_package "$3"
    tar -tzf "$3" | awk '
        {seen[$0]++}
        END {exit !(seen["nacos/bin/startup.sh"]==1 && seen["nacos/bin/shutdown.sh"]==1 &&
                    seen["nacos/target/nacos-server.jar"]==1 &&
                    (seen["nacos/conf/mysql-schema.sql"]==1 || seen["nacos/conf/nacos-mysql.sql"]==1))}' ||
        die "安装包缺少必需文件或存在重复核心条目"
    exit 0
fi
if [ "$1" = --uninstall ]; then
    check_tree "$target"
    for svc in /etc/systemd/system/nacos.service /usr/lib/systemd/system/nacos.service "$HOME/.config/systemd/user/nacos.service"; do
        if [ -f "$svc" ] && grep -Fq "$target/" "$svc"; then die "先解除目标实例的服务托管"; fi
    done
    check_stopped
    if [ "${3:-}" != true ]; then
        read -r -p '卸载已停止的 Nacos 并完整保留备份？[y/N] ' answer || answer=n
        [[ "$answer" = y || "$answer" = Y ]] || exit 2
    fi
    if [ -n "${DEV_NACOS_VAULT:-}" ]; then
        vault=$DEV_NACOS_VAULT
        [[ "$vault" = "$parent"/.nacos-kept.???????? && -O "$vault" && -d "$vault" && ! -L "$vault" &&
           ! -e "$vault/nacos" && ! -L "$vault/nacos" ]] || die "指定的私有备份目录不安全或已占用"
    else
        vault=$(mktemp -d "$parent/.nacos-kept.XXXXXXXX")
    fi
    check_stopped
    # 防止目标在等待确认时变化；停机卸载只移动核实的目录，不跟随意外链接。
    check_tree "$target"
    mv -n -- "$target" "$vault/nacos"
    [ ! -e "$target" ] && [ -d "$vault/nacos" ] || die "目标已被占用，拒绝覆盖"
    printf 'Nacos 已卸载，保留数据库、初始化标记和完整备份：%s/nacos\n' "$vault"
    exit
fi
saved=${3:-}
package=${4:-}
[[ -n "$saved" && "$saved" = "$parent"/.nacos-kept.????????/nacos && ! -L "${saved%/*}" &&
   ! -e "$target" && ! -L "$target" && -f "$package" && ! -L "$package" ]] || die "备份、安装包或目标不符合要求"
check_tree "$saved"
check_stopped
tmp=$(mktemp -d "$parent/.nacos-new.XXXXXXXX")
trap 'if [[ "$tmp" == */.nacos-new.???????? ]]; then rm -rf -- "$tmp"; fi' EXIT
cp -- "$package" "$tmp/server.tar.gz"
package="$tmp/server.tar.gz"
check_package "$package"
tar -xzf "$package" -C "$tmp" --no-same-owner
new="$tmp/nacos"
cmp -s "$new/target/nacos-server.jar" "$saved/target/nacos-server.jar" || die "压缩包与原版本不一致"
for item in conf data plugins; do
    if [ -d "$saved/$item" ]; then
        mkdir -p "$new/$item"
        cp -a "$saved/$item/." "$new/$item/"
    fi
done
chmod 600 "$new/conf/application.properties"
for helper in start.sh stop.sh check-mysql.sh; do install -m 700 "$here/$helper" "$new/bin/$helper"; done
chmod 700 "$new/bin/startup.sh" "$new/bin/shutdown.sh"
bash "$here/check-mysql.sh" --check "$new"
check_stopped
if [ "$(uname -s)" = Linux ]; then
    mv -Tn -- "$new" "$target"
else
    # BSD mv 不支持 -T；同一用户目录禁止覆盖，完成后再核实层级。
    [[ ! -e "$target" && ! -L "$target" ]] || die "安装目录已存在"
    mv -n -- "$new" "$target"
fi
[ ! -e "$new" ] || die "安装位置被占用"
check_tree "$target"
echo "Nacos 同版本重装完成，已恢复配置并复检数据库；未自动启动。"
