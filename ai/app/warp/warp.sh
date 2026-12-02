#!/bin/bash
# Warp 终端安装/卸载/状态脚本 (macOS/Linux/Windows)
# 函数化 CLI，符合 ai-hub.sh 注册表契约: install|update|status|uninstall

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log() { printf '[warp] %s\n' "$*"; }
warn() { printf '[warp] warning: %s\n' "$*" >&2; }
die() { printf '[warp] error: %s\n' "$*" >&2; exit 1; }

check_command() {
    command -v "$1" &> /dev/null
}

check_warp_installed() {
    if [[ "$(uname -s)" == "Darwin" ]]; then
        [[ -d "/Applications/Warp.app" || -d "$HOME/Applications/Warp.app" ]]
    elif [[ "$(uname -s)" == "Linux" ]]; then
        command -v warp-terminal &> /dev/null || command -v warp &> /dev/null
    elif [[ "$OSTYPE" == "msys"* || "$OSTYPE" == "cygwin"* || "$OSTYPE" == "win32"* ]]; then
        command -v warp &> /dev/null
    else
        return 1
    fi
}

warp_app_path() {
    if [[ -d "/Applications/Warp.app" ]]; then
        printf '%s\n' "/Applications/Warp.app"
    elif [[ -d "$HOME/Applications/Warp.app" ]]; then
        printf '%s\n' "$HOME/Applications/Warp.app"
    fi
}

# ---------- macOS 安装 (brew cask) ----------
install_macos() {
    if ! check_command brew; then
        die "Homebrew 未安装。请先安装: /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
    fi
    log "通过 Homebrew 安装 Warp..."
    brew install --cask warp
    if check_warp_installed; then
        log "✅ 安装成功！启动: open -a Warp"
    else
        die "安装失败"
    fi
}

# ---------- Linux 安装 (apt/yum) ----------
install_linux() {
    if check_command apt-get; then
        log "通过 apt 安装..."
        wget -q --content-disposition "https://app.warp.dev/download?package=deb" -O /tmp/warp-terminal.deb
        if sudo apt-get install -y /tmp/warp-terminal.deb; then
            rm -f /tmp/warp-terminal.deb
            log "✅ 安装成功！启动: warp-terminal"
        else
            rm -f /tmp/warp-terminal.deb
            die "安装失败"
        fi
    elif check_command yum; then
        log "通过 yum 安装..."
        wget -q --content-disposition "https://app.warp.dev/download?package=rpm" -O /tmp/warp-terminal.rpm
        if sudo yum install -y /tmp/warp-terminal.rpm; then
            rm -f /tmp/warp-terminal.rpm
            log "✅ 安装成功！启动: warp-terminal"
        else
            rm -f /tmp/warp-terminal.rpm
            die "安装失败"
        fi
    else
        die "不支持的包管理器，请使用 apt 或 yum"
    fi
}

# ---------- Windows 安装 (winget) ----------
install_windows() {
    if check_command winget; then
        log "通过 winget 安装..."
        winget install Warp.Warp --accept-source-agreements --accept-package-agreements
        if check_warp_installed; then
            log "✅ 安装成功！请在开始菜单找到 Warp 并启动"
        else
            die "安装失败"
        fi
    else
        die "winget 未安装，请从官网下载安装: https://warp.dev"
    fi
}

install() {
    if check_warp_installed; then
        log "Warp 已安装: $(warp_app_path || echo 'CLI')"
        return 0
    fi
    case "$(uname -s)" in
        Darwin) install_macos ;;
        Linux) install_linux ;;
        *)
            if [[ "$OSTYPE" == "msys"* || "$OSTYPE" == "cygwin"* || "$OSTYPE" == "win32"* ]]; then
                install_windows
            else
                die "不支持的操作系统: $OSTYPE (Warp 支持 macOS/Linux/Windows)"
            fi
            ;;
    esac
}

status() {
    if check_warp_installed; then
        local app
        app=$(warp_app_path || true)
        log "Warp: 已安装${app:+ ($app)}"
        if [[ -n "$app" ]] && check_command defaults; then
            defaults read "$app/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null | sed 's/^/version: /' || true
        fi
        return 0
    else
        log "Warp: 未安装"
        return 1
    fi
}

update() {
    if [[ "$(uname -s)" == "Darwin" ]]; then
        if check_command brew; then
            log "通过 Homebrew 更新 Warp..."
            brew upgrade --cask warp 2>/dev/null || brew install --cask warp
            status || true
        else
            install_macos
        fi
    else
        install
    fi
}

uninstall() {
    if ! check_warp_installed; then
        log "未找到 Warp 应用"
        return 0
    fi
    case "$(uname -s)" in
        Darwin)
            if check_command brew; then
                log "通过 Homebrew 卸载..."
                if brew uninstall --cask warp 2>/dev/null; then
                    log "✅ 已卸载 (brew)"
                    return 0
                fi
            fi
            local app
            app=$(warp_app_path || true)
            if [[ -n "$app" ]]; then
                log "删除 $app"
                rm -rf -- "$app" || sudo rm -rf -- "$app"
                log "✅ 已卸载"
            fi
            ;;
        *)
            die "当前平台请手动卸载 (apt/yum/winget)"
            ;;
    esac
}

case "${1:-install}" in
    install) install ;;
    update) update ;;
    status) status ;;
    uninstall) uninstall ;;
    -h|--help)
        printf '%s\n' '用法: warp.sh [install|update|status|uninstall]'
        printf '%s\n' 'Warp 终端 - AI 增强终端 (macOS brew / Linux apt·yum / Windows winget)'
        ;;
    *) die "未知操作: $1" ;;
esac
