#!/bin/bash

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

check_command() {
    command -v "$1" &> /dev/null
}

get_latest_version() {
    curl -fsSL --connect-timeout 15 --max-time 30 --retry 2 "https://api.github.com/repos/ValueCell-ai/ClawX/releases/latest" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/'
}

get_download_url() {
    local version="$1"
    local os="$2"
    local arch="$3"
    local download_url=""

    case "$os" in
        darwin)
            if [[ "$arch" == "arm64" ]]; then
                download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-mac-arm64.dmg"
            else
                download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-mac-x64.dmg"
            fi
            ;;
        win32|windows)
            if [[ "$arch" == "arm64" ]]; then
                download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-win-arm64.exe"
            else
                download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-win-x64.exe"
            fi
            ;;
        linux)
            if command -v dpkg &> /dev/null; then
                if [[ "$arch" == "arm64" ]]; then
                    download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-linux-arm64.deb"
                else
                    download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-linux-amd64.deb"
                fi
            elif command -v rpm &> /dev/null; then
                download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-linux-x86_64.rpm"
            else
                if [[ "$arch" == "arm64" ]]; then
                    download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-linux-arm64.AppImage"
                else
                    download_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-linux-x86_64.AppImage"
                fi
            fi
            ;;
    esac

    echo "$download_url"
}

check_clawx_installed() {
    case "$(uname)" in
        Darwin)
            test -d "/Applications/ClawX.app"
            ;;
        Linux)
            command -v ClawX &> /dev/null || test -f "/usr/bin/ClawX" || test -f "$HOME/.local/bin/ClawX"
            ;;
        MINGW*|CYGWIN*|MSYS*)
            command -v ClawX.exe &> /dev/null || test -f "$PROGRAMFILES/ClawX/ClawX.exe"
            ;;
    esac
}

get_system_info() {
    local os=""
    local arch=$(uname -m)

    case "$(uname)" in
        Darwin)  os="darwin" ;;
        Linux)   os="linux" ;;
        MINGW*|CYGWIN*|MSYS*) os="win32" ;;
        *)       echo -e "${RED}❌ 不支持的操作系统${NC}"; exit 1 ;;
    esac

    if [[ "$arch" == "arm64" || "$arch" == "aarch64" ]]; then
        arch="arm64"
    else
        arch="x64"
    fi

    echo "$os $arch"
}

download() {
    [[ "$1" == https://* ]] || return 1
    curl -fL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 1800 --retry 2 -o "$2" "$1"
}
install_darwin() (
    local tmp mounted=false previous=/Applications/.ClawX.ai-hub-previous.app
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/clawx.XXXXXX")
    trap 'if [[ "$mounted" == true ]]; then hdiutil detach "$tmp/mount" >/dev/null 2>&1 || true; fi; rm -rf "$tmp"' EXIT
    download "$1" "$tmp/ClawX.dmg"
    hdiutil attach "$tmp/ClawX.dmg" -mountpoint "$tmp/mount" -nobrowse
    mounted=true
    [[ -d "$tmp/mount/ClawX.app" ]] || { echo "安装包缺少 ClawX.app" >&2; exit 1; }
    [[ ! -e "$previous" ]] || { echo "请先处理上次暂存 App: $previous" >&2; exit 1; }
    [[ ! -d /Applications/ClawX.app ]] || mv /Applications/ClawX.app "$previous"
    if ! cp -R "$tmp/mount/ClawX.app" /Applications/ClawX.app; then
        rm -rf /Applications/ClawX.app
        [[ ! -d "$previous" ]] || mv "$previous" /Applications/ClawX.app
        exit 1
    fi
    [[ ! -d "$previous" ]] || rm -rf "$previous"
    echo "ClawX 安装完成"
)

install_linux() (
    local deb_url="$1"
    local rpm_url="$2"
    local appimage_url="$3"
    local tmp download_file
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/clawx.XXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    download_file="$tmp/ClawX"

    if command -v dpkg &> /dev/null; then
        echo -e "${YELLOW}正在下载 DEB 包...${NC}"
        download "$deb_url" "${download_file}.deb"
        echo "正在安装..."
        sudo dpkg -i "${download_file}.deb"
        rm -f "${download_file}.deb"
        echo -e "${GREEN}✅ 安装成功！${NC}"
        echo -e "启动 ClawX: ${YELLOW}ClawX${NC}"
    elif command -v rpm &> /dev/null; then
        echo -e "${YELLOW}正在下载 RPM 包...${NC}"
        download "$rpm_url" "${download_file}.rpm"
        echo "正在安装..."
        sudo rpm -U "${download_file}.rpm"
        rm -f "${download_file}.rpm"
        echo -e "${GREEN}✅ 安装成功！${NC}"
        echo -e "启动 ClawX: ${YELLOW}ClawX${NC}"
    else
        echo -e "${YELLOW}正在下载 AppImage...${NC}"
        download "$appimage_url" "${download_file}.AppImage"
        chmod +x "${download_file}.AppImage"
        echo -e "${GREEN}✅ 下载成功！${NC}"
        echo ""
        mkdir -p "$HOME/.local/bin"
        mv "${download_file}.AppImage" "$HOME/.local/bin/ClawX"
        echo "AppImage 已安装到: $HOME/.local/bin/ClawX"
    fi
)

install_windows() {
    local exe_path="$TEMP/ClawX-Setup.exe"

    echo -e "${YELLOW}正在下载 ClawX 安装程序...${NC}"
    download "$1" "$exe_path"

    echo "正在启动安装程序..."
    "$exe_path"

    rm -f "$exe_path"
}

install_main() {
    echo -e "${YELLOW}正在获取最新版本...${NC}"
    local version
    version=$(get_latest_version) || return 1
    if [ -z "$version" ]; then
        echo -e "${RED}❌ 无法获取最新版本${NC}"
        exit 1
    fi
    echo -e "最新版本: ${GREEN}$version${NC}"
    echo ""

    read -r os arch <<< "$(get_system_info)"
    echo "检测到平台: $os ($arch)"

    local download_url=$(get_download_url "$version" "$os" "$arch")
    if [ -z "$download_url" ]; then
        echo -e "${RED}❌ 不支持的平台${NC}"
        exit 1
    fi
    echo "下载链接: $download_url"
    echo ""

    case "$os" in
        darwin)
            install_darwin "$download_url"
            ;;
        linux)
            local deb_url=$(get_download_url "$version" "$os" "$arch")
            local rpm_url="https://github.com/ValueCell-ai/ClawX/releases/download/${version}/ClawX-${version}-linux-x86_64.rpm"
            local appimage_url="$download_url"
            install_linux "$deb_url" "$rpm_url" "$appimage_url"
            ;;
        win32)
            install_windows "$download_url"
            ;;
    esac

    echo ""
    echo -e "${BLUE}================================================${NC}"
    echo -e "${GREEN}ClawX 特性：${NC}"
    echo -e "  • OpenClaw AI Agent 图形管理界面"
    echo -e "  • 多渠道 AI 对话管理"
    echo -e "  • 定时任务自动化"
    echo -e "  • Skills 市场"
    echo -e "  • 安全的 API 密钥存储"
    echo -e "${BLUE}================================================${NC}"
}

help() {
    cat <<'EOF'
用法: clawx.sh <install|update|uninstall|status> [--dry-run]
  install    安装 ClawX；已安装则跳过
  update     重新下载并更新 ClawX
  uninstall  卸载程序，保留用户配置
  status     查看程序是否安装
  -h/--help  显示帮助
EOF
}

uninstall_clawx() {
    case "$(uname -s)" in
        Darwin)
            rm -rf /Applications/ClawX.app
            # 仅移除指向 ClawX App 的链接。
            if [[ -L /usr/local/bin/ClawX && "$(readlink /usr/local/bin/ClawX)" == /Applications/ClawX.app/* ]]; then rm -f /usr/local/bin/ClawX; fi ;;
        Linux)
            if command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W clawx >/dev/null 2>&1; then sudo dpkg -r clawx
            elif command -v rpm >/dev/null 2>&1 && rpm -q clawx >/dev/null 2>&1; then sudo rpm -e clawx
            elif [[ -f "$HOME/.local/bin/ClawX" ]]; then rm -f "$HOME/.local/bin/ClawX"
            elif check_clawx_installed; then echo "请使用安装 ClawX 时的包管理器卸载" >&2; return 1; fi ;;
        *) echo "请在系统应用管理中卸载 ClawX" >&2; return 1 ;;
    esac
}
main() {
    local action="${1:---help}" dry=false
    [[ $# == 0 ]] || shift
    if [[ "${1:-}" == --dry-run ]]; then dry=true; shift; fi
    [[ $# == 0 ]] || { echo "不支持的参数: $*" >&2; return 2; }
    case "$action" in
        -h|--help|help) help ;;
        status) if check_clawx_installed; then echo "ClawX 已安装"; else echo "ClawX 未安装"; return 1; fi ;;
        install|update|uninstall)
            if [[ "$dry" == true ]]; then echo "[dry-run] ClawX $action"; return 0; fi
            if [[ "$action" == uninstall ]]; then uninstall_clawx
            elif [[ "$action" == install ]] && check_clawx_installed; then echo "ClawX 已安装"
            else install_main; fi ;;
        *) echo "未知命令: $action" >&2; return 2 ;;
    esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
