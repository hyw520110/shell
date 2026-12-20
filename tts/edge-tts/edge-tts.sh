#!/bin/bash

# Edge-TTS 一键安装脚本（系统 Python 直装，不创建虚拟环境）
# 支持 Linux 和 macOS；重复执行即升级；输出精简

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# 基础路径
BASE_DIR="$HOME/edge-tts"
BIN_DIR="$HOME/.local/bin"
LOG_DIR="$BASE_DIR/logs"

# pip --user 的脚本安装目录（macOS 为 ~/Library/Python/3.x/bin，Linux 为 ~/.local/bin）
USER_BIN_DIR="$(python3 -m site --user-base 2>/dev/null)/bin"
[[ -d "$USER_BIN_DIR" ]] || USER_BIN_DIR=""

# 检查操作系统
OS_TYPE=$(uname -s)
if [[ "$OS_TYPE" != "Linux" && "$OS_TYPE" != "Darwin" ]]; then
    echo -e "${RED}不支持的操作系统：$OS_TYPE${NC}"
    exit 1
fi

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# 检查是否已安装（命令可用或链接存在即视为已安装；
# 非交互 shell 的 PATH 可能不含 ~/.local/bin，故同时检查链接）
check_installed() {
    command_exists edge-tts || [ -e "$BIN_DIR/edge-tts" ]
}

# 检查 Python 环境
check_python() {
    if ! command_exists python3; then
        echo -e "${RED}未检测到 Python 3，请先安装 Python 3.8 或更高版本。${NC}"
        echo -e "Linux (Ubuntu/Debian): sudo apt install python3 python3-pip"
        echo -e "Linux (CentOS/RHEL): sudo yum install python3 python3-pip"
        echo -e "macOS: brew install python@3.12"
        exit 1
    fi

    if ! python3 -c "import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)" 2>/dev/null; then
        echo -e "${RED}Python 版本低于 3.8，无法继续安装。${NC}"
        exit 1
    fi

    if ! python3 -m pip --version >/dev/null 2>&1; then
        echo -e "${RED}未检测到 pip，请先安装 pip。${NC}"
        exit 1
    fi
}

# 安装/升级 edge-tts（系统 Python + pip --user；-q 静默依赖列表）
install_edge_tts() {
    # 升级 pip（失败不阻断）
    python3 -m pip install --user --upgrade pip -q 2>/dev/null || true

    # 已安装时升级到最新版；个别系统 Python 标记 externally-managed 时回退
    if ! python3 -m pip install --user --upgrade -q edge-tts; then
        python3 -m pip install --user --upgrade -q --break-system-packages edge-tts
    fi
}

# 创建全局命令链接（pip --user 脚本目录 -> ~/.local/bin）
create_global_command() {
    local symlink_path="$BIN_DIR/edge-tts"
    local target_path=""

    if [[ -n "$USER_BIN_DIR" && -f "$USER_BIN_DIR/edge-tts" ]]; then
        target_path="$USER_BIN_DIR/edge-tts"
    elif command_exists edge-tts; then
        target_path="$(command -v edge-tts)"
    fi

    if [[ -n "$target_path" ]] && { [ -L "$symlink_path" ] || [ -f "$symlink_path" ]; }; then
        if [[ "$(readlink "$symlink_path" 2>/dev/null)" != "$target_path" ]]; then
            rm -f "$symlink_path"
            ln -s "$target_path" "$symlink_path"
        fi
    elif [[ -n "$target_path" ]]; then
        ln -s "$target_path" "$symlink_path"
    fi
}

# 检查 PATH 是否包含 BIN_DIR
check_path() {
    if [[ ":$PATH:" != *":$BIN_DIR:"* ]]; then
        echo -e "${YELLOW}警告：$BIN_DIR 不在 PATH 中，全局命令 edge-tts 将不可用。${NC}"
        echo -e "请将以下内容添加到 ~/.bashrc 或 ~/.zshrc："
        echo -e "  ${BLUE}export PATH=\"\$HOME/.local/bin:\$PATH\"${NC}"
    fi
}

# 安装主流程（已安装即升级，输出精简）
install() {
    if check_installed; then
        install_edge_tts
        create_global_command
        echo -e "${GREEN}$(edge-tts --version 2>/dev/null | head -1) 已就绪${NC}"
        check_path
        return 0
    fi

    echo -e "${YELLOW}首次安装 Edge-TTS...${NC}"
    mkdir -p "$BASE_DIR" "$LOG_DIR" "$BIN_DIR"
    check_python
    install_edge_tts
    create_global_command
    check_path
    echo -e "${GREEN}$(edge-tts --version 2>/dev/null | head -1) 安装完成${NC}"
    echo -e "命令：edge-tts --text \"你好\" --write-media hello.mp3"
    echo -e "常用中文语音：zh-CN-XiaoxiaoNeural（女声，自然）、zh-CN-YunxiNeural（男声，自然）"
}

# 卸载
uninstall() {
    echo -e "${RED}即将卸载 Edge-TTS（删除链接 $BIN_DIR/edge-tts、目录 ${BASE_DIR}、pip 包）${NC}"
    read -p "确认卸载？(y/N) " confirm
    if [[ "$confirm" == "y" || "$confirm" == "Y" ]]; then
        rm -f "$BIN_DIR/edge-tts"
        rm -rf "$BASE_DIR"
        python3 -m pip uninstall -y edge-tts 2>/dev/null || true
        echo -e "${GREEN}卸载完成。${NC}"
    else
        echo -e "${YELLOW}已取消。${NC}"
    fi
}

# 帮助信息
show_help() {
    echo "使用方法：$0 [install|upgrade|uninstall|status|voices|help]"
    echo "  install    安装（已安装时升级）"
    echo "  upgrade    升级到最新版本"
    echo "  uninstall  卸载"
    echo "  status     检查安装状态"
    echo "  voices     列出可用语音"
}

# 检查状态
show_status() {
    if check_installed; then
        echo -e "${GREEN}✓ $(edge-tts --version 2>/dev/null | head -1)（命令: edge-tts）${NC}"
    else
        echo -e "${YELLOW}✗ Edge-TTS 未安装，运行 $0 install${NC}"
    fi
}

# 列出所有语音
list_voices() {
    if ! check_installed; then
        echo -e "${RED}Edge-TTS 未安装，运行 $0 install${NC}"
        exit 1
    fi
    edge-tts --list-voices
}

# 主函数
main() {
    case "${1:-install}" in
        install|upgrade|update) install ;;
        uninstall) uninstall ;;
        status) show_status ;;
        voices) list_voices ;;
        help|--help|-h) show_help ;;
        *) echo -e "${RED}未知命令：$1${NC}"; show_help; exit 1 ;;
    esac
}

main "$@"
