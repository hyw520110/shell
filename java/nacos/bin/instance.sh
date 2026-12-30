#!/usr/bin/env bash
# 单机 Nacos 备份卸载和离线重装。拒绝运行中实例，不调用数据库重建或清理服务。
set -euo pipefail
umask 077
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
die() { printf 'Nacos 操作中止：%s\n' "$*" >&2; exit 1; }
case "${1:-}" in
    -h|--help) echo "通过 nacos.sh --uninstall 或 --restore-from 备份目录 --package 本机压缩包 操作"; exit ;;
    --check) exec bash "$here/../nacos.sh" "$@" ;;
    --uninstall|--restore) ;;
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
    [ -z "$(find "$1" -type l -print -quit)" ] || die "实例含符号链接，请手动核实"
}
check_stopped() {
    local result
    result=$(ps -ww -A -o comm= -o args= | awk -v root="$target/" '
        $1 ~ /(^|\/)java$/ && index($0,root) && index($0,"nacos-server.jar") {print "active"}') || die "读不到进程表"
    [ -z "$result" ] || die "当前实例尚在运行，请先优雅停止"
}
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
    vault=$(mktemp -d "$parent/.nacos-kept.XXXXXXXX")
    check_stopped
    mv -- "$target" "$vault/nacos"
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
tar -tzf "$package" | awk 'index($0,"nacos/")!=1 || /(^|\/)\.\.(\/|$)/ {bad=1} END{exit bad}' || die "包内路径异常"
tar -tvzf "$package" | awk '!/^[-d]/ {bad=1} END{exit bad}' || die "压缩包含链接或非普通条目"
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
mv -Tn -- "$new" "$target"
[ ! -e "$new" ] || die "安装位置被占用"
echo "Nacos 同版本重装完成，已恢复配置并复检数据库；未自动启动。"
