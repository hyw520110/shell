#!/usr/bin/env bash
# 卸载指定 Redis 实例，默认将整个实例移到私有备份，不清理系统配置或其他实例。
# 用法：bash uninstall.sh [--dry-run|--yes] [-d 目录]；仅支持用户目录单机安装。
set +x
set -euo pipefail
umask 077
die() { echo "Redis 卸载中止：$*" >&2; exit 1; }
dest= dry=false yes=false
while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) echo "用法：$0 [-d 目录] [--yes|--dry-run]；先核对进程并保存数据，再移到同级备份。"; exit ;;
        --check) exec bash "$(dirname "$0")/install.sh" --check "${2:-$HOME/redis}" ;;
        --dry-run) dry=true; shift ;;
        --yes|-y) yes=true; shift ;;
        -d|--dir|--install-dir) [ -n "${2:-}" ] && [ -z "$dest" ] || exit 2; dest=$2; shift 2 ;;
        -*) echo "未知选项 $1" >&2; exit 2 ;;
        *) [ -z "$dest" ] || exit 2; dest=$1; shift ;;
    esac
done
dest=${dest:-$HOME/redis}
dest=${dest%/}
[[ "$dest" == /*/redis && ! -L "$dest" && "$dest" != *'/../'* && "$dest" != *'/./'* ]] || die "需要明确的独立 redis 目录，拒绝符号链接和上层路径"
[ -d "$dest" ] || die "目标不存在：$dest"
dest=$(cd -P -- "$dest" && pwd -P)
home=$(cd -P -- "$HOME" && pwd -P)
[[ "$dest" == "$home/"*/redis || "$dest" == "$home/redis" ]] || die "不接管其他用户或系统安装"
[[ "$dest" != "$home" && -O "$dest" && ! -e "$dest/.git" && ! -L "$dest/.git" ]] || die "拒绝非本人的目录、家目录或仓库"
for f in bin lib data conf conf/redis.conf redis.pid bin/redis-cli lib/redis-server bin/redis-server; do
    [ ! -L "$dest/$f" ] || die "存在意外符号链接：$f"
done
conf="$dest/conf/redis.conf"
[ -s "$conf" ] && [ -x "$dest/bin/redis-server" ] && [ -x "$dest/bin/redis-cli" ] && [ -d "$dest/data" ] ||
    die "目标不是符合一键安装约定的 Redis 实例"
port=$(awk '$1=="port"{print $2}' "$conf")
[[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$port" -le 65535 ] || die "端口配置不唯一或无效"
grep -Eq '^bind[[:space:]]+127[.]0[.]0[.]1([[:space:]]|$)' "$conf" || die "需配置回环管理地址"
command -v ss >/dev/null || die "需要 ss 核实端口"
if [ -d "$dest/data" ] && command -v mountpoint >/dev/null && mountpoint -q "$dest/data"; then die "数据目录是独立挂载点"; fi
if command -v systemctl >/dev/null; then
    for svc in redis redis-server; do
        cmd=$(systemctl show "$svc" -p ExecStart --value 2>/dev/null || :)
        [[ "$cmd" != *"$dest/"* ]] || die "实例由系统服务托管，先单独处理对应服务"
    done
fi
cli() {
    REDISCLI_AUTH="$(awk '$1=="requirepass"{print $2}' "$conf")" \
        timeout 12 "$dest/bin/redis-cli" --raw -h 127.0.0.1 -p "$port" "$@"
}
listeners=$(ss -H -lnt "sport = :$port") || die "无法读取监听端口"
pid=
if [ -n "$listeners" ]; then
    command -v timeout >/dev/null || die "缺少 timeout"
    pid=$(cli info server 2>/dev/null | awk -F: '$1=="process_id"{gsub(/\r/,"",$2);print $2}') || die "无法认证，未停服务"
    [[ "$pid" =~ ^[1-9][0-9]*$ && -d /proc/$pid && -O /proc/$pid ]] || die "无法确认进程身份"
    [[ "/proc/$pid/exe" -ef "$dest/lib/redis-server" || "/proc/$pid/exe" -ef "$dest/bin/redis-server" ]] ||
        die "监听端口不属于指定实例"
    [[ "/proc/$pid/cwd" -ef "$dest/data" ]] || die "实例的数据目录不匹配"
    cli info clients | tr -d '\r' | grep -qx 'connected_clients:1' || die "有其他客户端在使用，稍后重试"
    cli info replication | tr -d '\r' | grep -qx 'connected_slaves:0' || die "有副本或无法确认，停止操作"
fi
echo "目标：$dest；端口：$port；进程：${pid:-已停止}。保留凭据、数据、程序，不改系统级文件。"
[ "$dry" != true ] || exit 0
if [ "$yes" != true ]; then
    read -r -p '是否卸载并保留完整备份？[y/N] ' reply || reply=n
    [[ "$reply" = y || "$reply" = Y ]] || { echo "已取消"; exit 2; }
fi
parent=$(dirname "$dest")
vault=$(mktemp -d "$parent/.redis-kept.XXXXXXXX")
if [ -n "$pid" ]; then
    cli shutdown save >/dev/null || die "未能完成持久化并退出"
    for i in {1..40}; do [ -d "/proc/$pid" ] || break; sleep .25; done
    [ ! -d "/proc/$pid" ] || die "进程仍在运行，不移动文件"
fi
[ -z "$(ss -H -lnt "sport = :$port" || echo unknown)" ] || die "端口仍在监听，保留原目录"
for proc in /proc/[0-9]*/exe; do
    if [[ "$proc" -ef "$dest/lib/redis-server" || "$proc" -ef "$dest/bin/redis-server" ]]; then die "仍有同目录 Redis 实例在运行"; fi
done
mv -- "$dest" "$vault/redis"
echo "Redis 已卸载，原目录保留于：$vault/redis"
