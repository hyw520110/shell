#!/bin/bash

# Nacos 安装入口脚本
# 本脚本为 bin/install.sh 的包装器，统一入口点
# 实际安装逻辑请参见 bin/install.sh


# 只读探测必须先于依赖初始化、下载、提权和交互。
if [ "${1:-}" = --check ]; then
    root="${2:-$HOME/nacos}"
    state="无法确认"
    if processes=$(ps -ww -A -o comm= -o args= 2>/dev/null); then
        if printf '%s\n' "$processes" | awk -v home="$root/" '
            $1 ~ /(^|\/)java$/ && index($0,home) && index($0,"nacos-server.jar") { seen=1 }
            END { exit !seen }'; then
            state="已启动"
        else
            state="未启动"
        fi
    fi
    for marker in "$root"/target/nacos-server.jar; do
        if [ -f "$marker" ] && [ -s "$marker" ]; then
            printf '已安装：%s | %s\n' "$marker" "$state"
            exit 0
        fi
    done
    if [[ "$state" == 已启动* ]]; then
        printf '安装位置待核实 | %s\n' "$state"
        exit 3
    fi
    state="不适用"
    printf '未检测到安装：%s | %s\n' "$root" "$state"
    exit 1
fi
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_SCRIPT="$SCRIPT_DIR/bin/install.sh"

if [ ! -f "$INSTALL_SCRIPT" ]; then
    echo "错误: 找不到安装脚本 $INSTALL_SCRIPT" >&2
    exit 1
fi

# 透传所有参数给实际安装脚本
exec bash "$INSTALL_SCRIPT" "$@"
