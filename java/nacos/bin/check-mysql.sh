#!/usr/bin/env bash
# 单机 Nacos 只读检查；只使用当前配置，不请求建库权限，也不初始化服务。
# 用法：bash check-mysql.sh --check [Nacos安装目录]
set +x
set -eu
case "${1:-}" in
    -h|--help) echo "用法：bash check-mysql.sh --check [Nacos安装目录]"; exit 0 ;;
    --check) ;;
    *) echo "需要指定 --check" >&2; exit 2 ;;
esac

root="${2:-$HOME/nacos}"
conf="$root/conf/application.properties"
fail() { printf '配置待修复：%s\n' "$1"; exit 4; }
get_property() {
    LC_ALL=C awk -v key="$1" '
        /^[[:space:]]*[#!]/ {next}
        {n=index($0,"="); if (!n) next; k=substr($0,1,n-1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
         if(k==key){value=substr($0,n+1); sub(/^[[:space:]]+/,"",value); sub(/\r$/,"",value)}}
        END {print value}' "$conf"
}
[ -r "$conf" ] || fail "缺少可读的 application.properties"
platform=$(get_property spring.sql.init.platform)
platform=${platform:-$(get_property spring.datasource.platform)}
case "$platform" in
    mysql) ;;
    derby) [ "${3:-}" != --require-admin ] || fail "开发网模式要求已初始化的 MySQL"; echo "使用内嵌数据库"; exit 0 ;;
    *) fail "未明确数据库类型，请检查 spring.sql.init.platform" ;;
esac
url=$(get_property db.url.0)
user=$(get_property db.user.0)
pw=$(get_property db.password.0)
[[ -n "$user" && -n "$pw" ]] || fail "数据库账号或密码为空"
[[ "$url" =~ ^jdbc:mysql://([a-zA-Z0-9._-]+)(:([0-9]+))?/([a-zA-Z0-9_-]+)(\?.*)?$ ]] || fail "数据库连接地址不完整"
host="${BASH_REMATCH[1]}"
port="${BASH_REMATCH[3]:-3306}"
db="${BASH_REMATCH[4]}"
[[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || fail "MySQL 端口无效"
case "$host" in
    localhost|127.0.0.1) ;;
    *) echo "数据库待核实：只读巡检不主动连接外部数据库"; exit 3 ;;
esac
client=$(type -P mysql || true)
if [ -z "$client" ] && [ -x "$HOME/mysql/bin/mysql" ]; then client="$HOME/mysql/bin/mysql"; fi
if [ -z "$client" ]; then echo "数据库待核实：缺少 mysql 客户端"; exit 3; fi
schema="$root/conf/mysql-schema.sql"
[ -r "$schema" ] || schema="$root/conf/nacos-mysql.sql"
[ -r "$schema" ] || fail "缺少安装版本对应的 MySQL 表结构文件"
tables=$(LC_ALL=C awk 'toupper($1)=="CREATE" && toupper($2)=="TABLE" {
    t=(toupper($3)=="IF" ? $6 : $3); sub(/\(.*/, "", t); gsub(/`/,"",t)
    if (t !~ /^[A-Za-z0-9_]+$/) exit 1; print t
}' "$schema") || fail "无法解析表结构文件"
printf '%s\n' "$tables" | grep -qx config_info || fail "未找到 config_info 建表语句"
query=""
for t in $tables; do query="$query SELECT 1 FROM \`$t\` LIMIT 0;"; done
# 变更监听范围前额外确认有已启用的管理员；不查询任何密码或配置记录。
if [ "${3:-}" = --require-admin ]; then
    query="$query SELECT EXISTS (SELECT 1 FROM roles r JOIN users u ON u.username=r.username WHERE u.enabled=1 AND r.role='ROLE_ADMIN');"
fi
if err=$(MYSQL_PWD="$pw" "$client" --no-defaults --connect-timeout=4 --protocol=tcp \
        -h "$host" -P "$port" -u "$user" --database="$db" -NB -e "$query" 2>&1); then
    if [ "${3:-}" = --require-admin ]; then
        [[ "$err" = 1 ]] || fail "请先在仅回环控制台完成管理员初始化"
    fi
    echo "数据库登录及表访问正常"
    exit 0
fi
case "$err" in
    *"ERROR 1045"*) fail "MySQL 登录被拒绝（1045）" ;;
    *"ERROR 1049"*) fail "目标数据库不存在（1049）" ;;
    *"ERROR 1146"*) fail "缺少必需表（1146），先核实已有数据" ;;
    *"ERROR 1044"*|*"ERROR 1142"*) fail "账号没有目标库或表的访问权限" ;;
    *) fail "无法访问目标库或表，请检查服务和连接配置" ;;
esac
