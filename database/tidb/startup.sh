#!/bin/bash

# TiDB 启动脚本

set -e
# 路径保护：不创建目录，不安装依赖，兼容 macOS/Linux Bash。
OPS_REPOSITORY_ROOT="${OPS_REPOSITORY_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
ops_real_path() {
    local path="$1" parent leaf
    path="${path/#\~/$HOME}"
    [[ "$path" == /* ]] || path="$PWD/$path"
    if [[ -d "$path" ]]; then (cd -- "$path" && pwd -P); return; fi
    [[ "$path" != / ]] || { printf '/\n'; return; }
    parent=$(ops_real_path "$(dirname -- "$path")") || return
    leaf=$(basename -- "$path")
    case "$leaf" in
        .) printf '%s\n'  "$parent";;
        ..) dirname -- "$parent" ;;
        *) printf '%s/%s\n'  "${parent%/}" "$leaf";;
    esac
}
ops_external_dir() {
    local target root home probe
    [[ -n "${1:-}" ]] || { echo '目录不能为空' >&2; return 1; }
    target=$(ops_real_path "$1") || return
    root=$(ops_real_path "$OPS_REPOSITORY_ROOT") || return
    home=$(ops_real_path "$HOME") || return
    case "$target" in /|"$home"|"$root"|"$root"/*)
        echo "拒绝使用根目录、用户主目录或运维仓库作为安装/数据目录: $target" >&2; return 1 ;;
    esac
    case "$root/" in "$target/"*) echo "目录包含运维仓库，拒绝操作: $target" >&2; return 1 ;; esac
    probe="$target"
    while [[ "$probe" != / ]]; do
        if [[ -f "$probe/ai/ai-hub.sh" && -f "$probe/AGENTS.md" ]]; then
            echo "目标位于运维仓库内: $target" >&2; return 1
        fi
        probe=$(dirname -- "$probe")
    done
    [[ ! -e "$target" || -d "$target" ]] || { echo "目标不是目录: $target" >&2; return 1; }
    [[ ! -L "$target" ]] || { echo "目标为无法解析的符号链接: $target" >&2; return 1; }
    printf '%s\n'  "$target"
}


# === 颜色定义 ===
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

# === 常量定义 ===
readonly DEFAULT_INSTALL_DIR="/opt/tidb"
readonly DOCKER_COMPOSE_FILE="docker-compose.yml"

# === 全局变量 ===
INSTALL_DIR="$DEFAULT_INSTALL_DIR"

# === 工具函数 ===
print_info() {
    echo -e "${BLUE}[INFO]${NC} $*"
}

print_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $*"
}

print_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $*"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $*" >&2
}

# === 显示帮助信息 ===
show_usage() {
    cat << 'EOF'
TiDB 启动脚本

用法: ./startup.sh [选项]

选项:
    -d, --dir DIR       安装目录 (默认: /opt/tidb)
    -m, --mode MODE     模式: auto|docker|host (默认: auto)
    -h, --help          显示此帮助信息

示例:
    ./startup.sh                      # 自动模式启动
    ./startup.sh --mode docker        # Docker 模式启动
    ./startup.sh --mode host          # 主机模式启动
EOF
}

# === 解析命令行参数 ===
parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            -d|--dir)
                INSTALL_DIR="$2"
                shift 2
                ;;
            -m|--mode)
                MODE="$2"
                shift 2
                ;;
            -h|--help)
                show_usage
                exit 0
                ;;
            *)
                print_error "未知选项: $1"
                show_usage
                exit 1
                ;;
        esac
    done
}

# === 检查是否已安装 ===
check_installed() {
    if [[ ! -d "$INSTALL_DIR" ]]; then
        print_error "TiDB 未安装，请先运行 install.sh"
        exit 1
    fi
}

# === 检测模式 ===
detect_mode() {
    if [[ -n "$MODE" ]]; then
        return 0
    fi
    
    if [[ -f "$INSTALL_DIR/$DOCKER_COMPOSE_FILE" ]]; then
        MODE="docker"
    elif [[ -f "$INSTALL_DIR/start-host.sh" ]]; then
        MODE="host"
    else
        print_error "无法确定安装模式"
        exit 1
    fi
}

# === Docker 模式启动 ===
start_docker_mode() {
    print_info "启动 Docker 模式 TiDB..."
    
    cd "$INSTALL_DIR"
    docker compose up -d
    
    print_success "TiDB 启动成功"
    print_info "连接信息: mysql -h 127.0.0.1 -P 4000 -u root"
    print_info "查看日志: docker compose -f $INSTALL_DIR/$DOCKER_COMPOSE_FILE logs -f"
}

# === 主机模式启动 ===
start_host_mode() {
    print_info "启动主机模式 TiDB..."
    
    cd "$INSTALL_DIR"
    
    if [[ -f "start-host.sh" ]]; then
        ./start-host.sh
    else
        print_error "未找到 start-host.sh"
        exit 1
    fi
    
    print_success "TiDB 启动成功"
    print_info "连接信息: mysql -h 127.0.0.1 -P 4000 -u root"
}

# === 主函数 ===
main() {
    # 解析参数
    parse_arguments "$@"
    INSTALL_DIR=$(ops_external_dir "$INSTALL_DIR")
    
    # 检查是否已安装
    check_installed
    
    # 检测模式
    detect_mode
    
    # 根据模式启动
    if [[ "$MODE" == "docker" ]]; then
        start_docker_mode
    elif [[ "$MODE" == "host" ]]; then
        start_host_mode
    else
        print_error "未知模式: $MODE"
        exit 1
    fi
}

# === 执行主函数 ===
main "$@"
