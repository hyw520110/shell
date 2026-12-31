#!/usr/bin/env bash
# 仅停止当前用户和安装目录下的 Nacos，避免影响同机其他 Java 服务。
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
case "${1:-}" in
    --help|-h) echo "用法：bash stop.sh [--check|--dry-run]；仅向当前实例发送 TERM" ; exit 0 ;;
    --check|--dry-run|"") ;;
    *) echo "不支持的停止参数" >&2; exit 2 ;;
esac
[[ -s "$root/target/nacos-server.jar" && -s "$root/conf/application.properties" ]] || {
    echo "未找到目标 Nacos 实例：$root" >&2; exit 1
}
instance_pids() {
    ps -ww -A -o uid= -o pid= -o comm= -o args= | awk -v home="$root" -v uid="$(id -u)" '
        $1==uid && $3 ~ /(^|\/)java$/ && index($0,"nacos-server.jar") &&
        (index($0,home "/target/nacos-server.jar") || index($0,"-Dnacos.home=" home " ") ||
         index($0,"-Dnacos.home=" home "/")) {print $2}'
}
pids=$(instance_pids)
if [ -z "$pids" ]; then echo "当前 Nacos 未运行"; exit 0; fi
[[ "$pids" =~ ^[1-9][0-9]+$ ]] || { echo "多个进程匹配，停止自动操作" >&2; exit 1; }
echo "当前 Nacos：$root（PID $pids）"
[ -z "${1:-}" ] || exit 0
[ "$(instance_pids)" = "$pids" ] || { echo "进程已变更，请复查" >&2; exit 1; }
kill -TERM "$pids"
for ((n=0;n<40;n++)); do
    current=$(instance_pids)
    if [ -z "$current" ]; then echo "当前 Nacos 已停止"; exit 0; fi
    [ "$current" = "$pids" ] || { echo "出现新实例，停止操作" >&2; exit 1; }
    sleep 1
done
echo "等待退出超时，保留现场，不强杀或卸载" >&2
exit 1
