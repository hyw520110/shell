#!/bin/bash

# 只读检测：不执行安装逻辑，不启动服务。
if [ "${1:-}" = --check ]; then
    root="${2:-$HOME/vscode}"
    marker=""
    marker=$(type -P code) || marker=""
    for file in "$HOME/.local/share/vscode/bin/code" "/Applications/Visual Studio Code.app"; do
        if { [ -f "$file" ] && [ -s "$file" ]; } || [ -d "$file/Contents/MacOS" ]; then marker="$file"; break; fi
    done
    if [ -z "$marker" ]; then echo "未检测到安装 | 不适用"; exit 1; fi
    state="工具，无需常驻"
    printf '已安装：%s | %s\n' "$marker" "$state"
    exit 0
fi

# Visual Studio Code 一键安装配置脚本
# 支持检测、安装、配置 VS Code

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# 日志函数
log_info() {
    echo -e "${GREEN}[INFO]${NC} $*"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $*"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*"
}

# 检测VS Code是否已安装
check_installed() {
    # 方法1: 检查code命令
    if command -v code &> /dev/null; then
        return 0
    fi
    
    # 方法2: 检查/Applications (macOS)
    if [ -d "/Applications/Visual Studio Code.app" ]; then
        return 0
    fi
    
    # 方法3: 检查Linux常见安装位置
    if [ -f "/usr/share/code/code" ] || [ -f "/usr/bin/code" ]; then
        return 0
    fi

    # 方法4: 用户目录安装（tar.gz 免 root 方案）
    if [ -x "$HOME/.local/share/vscode/bin/code" ] || [ -L "$HOME/.local/bin/code" ]; then
        return 0
    fi

    return 1
}

# 获取VS Code版本信息
get_version() {
    if command -v code &> /dev/null; then
        code --version 2>&1 | head -1
    elif [ -d "/Applications/Visual Studio Code.app" ]; then
        defaults read /Applications/Visual\ Studio\ Code.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo ""
    elif [ -f "/usr/share/code/code" ]; then
        /usr/share/code/code --version 2>&1 | head -1
    elif [ -x "$HOME/.local/share/vscode/bin/code" ]; then
        "$HOME/.local/share/vscode/bin/code" --version 2>&1 | head -1
    else
        echo ""
    fi
}

# 检测系统类型
detect_os() {
    local os_type=$(uname -s)
    case "$os_type" in
        Linux*)
            echo "linux"
            ;;
        Darwin*)
            echo "macos"
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

# 检测Linux发行版
detect_linux_distro() {
    if [ -f /etc/os-release ]; then
        # 在子进程读取，避免污染当前 shell 的 ID/NAME 等变量
        local id like
        id=$(. /etc/os-release 2>/dev/null; echo "${ID:-unknown}")
        like=$(. /etc/os-release 2>/dev/null; echo "${ID_LIKE:-}")
        case "$id" in
            ubuntu|debian|linuxmint|pop|deepin|uos|kali|raspbian|elementary|zorin)
                echo "$id"
                ;;
            *)
                # 未列入白名单的 deb 系（含 deepin/UOS 变体）按 debian 家族处理
                case " $like " in
                    *debian*|*ubuntu*) echo "debian" ;;
                    *rhel*|*fedora*|*centos*) echo "fedora" ;;
                    *arch*) echo "arch" ;;
                    *) echo "$id" ;;
                esac
                ;;
        esac
    elif [ -f /etc/redhat-release ]; then
        echo "rhel"
    elif [ -f /etc/debian_version ]; then
        echo "debian"
    else
        echo "unknown"
    fi
}

# 安装VS Code（macOS）
install_vscode_macos() {
    log_info "在 macOS 上安装 Visual Studio Code..."
    
    # 使用Homebrew安装
    if command -v brew &> /dev/null; then
        log_info "使用 Homebrew 安装..."
        brew install --cask visual-studio-code
        return 0
    fi
    
    # 下载DMG并安装
    local DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
    local download_file="VSCode-darwin-universal.dmg"
    
    # 确保下载目录存在
    mkdir -p "$DOWNLOAD_DIR"
    
    log_info "下载 Visual Studio Code DMG..."
    log_info "保存目录: $DOWNLOAD_DIR"
    
    # 检查文件是否已存在
    if [ -f "$DOWNLOAD_DIR/$download_file" ]; then
        log_info "文件已存在，跳过下载: $DOWNLOAD_DIR/$download_file"
    else
        if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
            adl "https://code.visualstudio.com/sha/download?build=stable&os=darwin-universal" "$DOWNLOAD_DIR" "$download_file"
        else
            curl -L -o "$DOWNLOAD_DIR/$download_file" "https://code.visualstudio.com/sha/download?build=stable&os=darwin-universal"
        fi
    fi
    
    log_info "挂载 DMG..."
    hdiutil attach "$DOWNLOAD_DIR/$download_file" -nobrowse -readonly
    
    log_info "复制到 /Applications..."
    cp -R "/Volumes/Visual Studio Code/Visual Studio Code.app" /Applications/
    
    log_info "卸载 DMG..."
    hdiutil detach "/Volumes/Visual Studio Code"
    
    log_info "Visual Studio Code 安装完成！"
    # 默认安装成功即删除安装包；KEEP_PACKAGE=1 时保留
    if [ "${KEEP_PACKAGE:-0}" != "1" ]; then
        rm -f -- "$DOWNLOAD_DIR/$download_file" "$DOWNLOAD_DIR/$download_file.url" 2>/dev/null || true
        log_info "已删除安装包: $DOWNLOAD_DIR/$download_file"
    fi
}

# 安装VS Code（Linux）
# 统一走官方 tar.gz 安装到用户目录：不依赖 root/sudo，也不受发行版软件源差异影响
# （Deepin/UOS 等 deb 系发行版的原 apt 源方案常因 sudo 与源签名失败）。
install_vscode_linux() {
    local distro=$(detect_linux_distro)
    log_info "在 Linux ($distro) 上安装 Visual Studio Code（用户目录，无需 root）..."

    install_vscode_linux_tarball
}

install_vscode_linux_tarball() {
    local arch
    case "$(uname -m)" in
        x86_64|amd64) arch="x64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7l|armhf) arch="armhf" ;;
        *)
            log_error "不支持的 CPU 架构: $(uname -m)"
            return 1
            ;;
    esac

    local download_dir="${DOWNLOAD_DIR:-$HOME/Downloads}"
    local install_dir="$HOME/.local/share/vscode"
    local archive="$download_dir/vscode-stable-linux-${arch}.tar.gz"
    local url="https://code.visualstudio.com/sha/download?build=stable&os=linux-${arch}"

    mkdir -p "$download_dir" "$install_dir"

    if [ -f "$archive" ] && tar -tzf "$archive" >/dev/null 2>&1; then
        log_info "发现完整安装包，跳过下载: $archive"
    else
        log_info "下载 VS Code: $url"
        if command -v adl &> /dev/null && adl --help >/dev/null 2>&1; then
            adl "$url" "$download_dir" "$(basename "$archive")" || true
        fi
        if [ ! -s "$archive" ]; then
            curl -fL --retry 3 --connect-timeout 15 -o "$archive" "$url" || {
                log_error "下载失败: $url"
                return 1
            }
        fi
        if ! tar -tzf "$archive" >/dev/null 2>&1; then
            log_error "下载结果校验失败（不是有效 tar.gz）: $archive"
            rm -f "$archive"
            return 1
        fi
    fi

    log_info "解压到 $install_dir ..."
    if ! tar -xzf "$archive" -C "$install_dir" --strip-components=1 --overwrite; then
        log_error "解压失败: $archive"
        return 1
    fi

    local code_bin="$install_dir/bin/code"
    if [ ! -x "$code_bin" ]; then
        log_error "安装校验失败: $code_bin 不存在或不可执行"
        return 1
    fi

    mkdir -p "$HOME/.local/bin"
    ln -sf "$code_bin" "$HOME/.local/bin/code"

    local desktop_dir="$HOME/.local/share/applications"
    mkdir -p "$desktop_dir"
    cat > "$desktop_dir/code.desktop" << EOF
[Desktop Entry]
Name=Visual Studio Code
Comment=Code Editing. Redefined.
Exec=$code_bin %F
Icon=$install_dir/resources/app/resources/linux/code.png
Terminal=false
Type=Application
Categories=Development;IDE;
StartupNotify=true
EOF
    chmod +x "$desktop_dir/code.desktop"

    case ":$PATH:" in
        *":$HOME/.local/bin:"*) ;;
        *) export PATH="$HOME/.local/bin:$PATH" ;;
    esac
    hash -r 2>/dev/null || true

    log_info "Visual Studio Code 安装完成: $install_dir"
    log_info "命令入口: $HOME/.local/bin/code"
}

# 安装VS Code
install_vscode() {
    local os=$(detect_os)
    
    log_info "开始安装 Visual Studio Code..."
    
    case "$os" in
        macos)
            install_vscode_macos
            ;;
        linux)
            install_vscode_linux
            ;;
        *)
            log_error "不支持的操作系统: $os"
            return 1
            ;;
    esac
}

# 配置VS Code（安装常用扩展）
configure_vscode() {
    if ! command -v code &> /dev/null; then
        log_warn "VS Code 未安装，跳过配置"
        return 1
    fi
    
    log_info "配置 Visual Studio Code..."
    
    # Java扩展
    log_info "安装 Java 扩展..."
    code --install-extension vscjava.vscode-java-pack
    
    # Python扩展
    log_info "安装 Python 扩展..."
    code --install-extension ms-python.python
    
    # Git扩展
    log_info "安装 Git 扩展..."
    code --install-extension eamodio.gitlens
    
    # 中文语言包
    log_info "安装中文语言包..."
    code --install-extension MS-CEINTL.vscode-language-pack-zh-hans
    
    log_info "Visual Studio Code 配置完成！"
}

# 卸载 Visual Studio Code（应用 + CLI 符号链接；用户数据默认保留，--purge 才删）
uninstall_vscode_linux() {
    local app="$HOME/.local/share/vscode" cli="$HOME/.local/bin/code"
    local desktop="$HOME/.local/share/applications/code.desktop"
    if [[ "$HOME" != /* || "$HOME" == / || -L "$app" ]]; then
        log_error "用户目录无效或程序目录是符号链接，停止卸载"
        return 1
    fi
    if [ -d "$app" ]; then
        if [ ! -f "$app/bin/code" ] || [ ! -f "$app/resources/app/product.json" ]; then
            log_error "无法确认是脚本安装的 VS Code，保留目录: $app"
            return 1
        fi
        rm -rf -- "$app"
    fi
    if [ -L "$cli" ] && [ "$(readlink "$cli")" = "$app/bin/code" ]; then
        rm -f -- "$cli"
    fi
    if [ -f "$desktop" ] && grep -Fxq "Exec=$app/bin/code %F" "$desktop"; then
        rm -f -- "$desktop"
    fi
    if [ "${PURGE_USER_DATA:-0}" = 1 ]; then
        rm -rf -- "$HOME/.vscode" "$HOME/.config/Code" "$HOME/.cache/Code"
    fi
    log_info "用户目录版 VS Code 清理完成，不处理系统软件包"
}

uninstall_vscode() {
    if [ "$(uname -s)" = Linux ]; then
        uninstall_vscode_linux
        return
    fi
    local app="/Applications/Visual Studio Code.app"
    local cli="/usr/local/bin/code"
    local userdata="$HOME/.vscode"
    local app_support="$HOME/Library/Application Support/Code"
    local caches="$HOME/Library/Caches/com.microsoft.VSCode"

    if [ ! -d "$app" ] && [ ! -e "$cli" ]; then
        log_warn "Visual Studio Code 似乎未安装（无 .app 且无 CLI 链接）"
    fi

    # 退出正在运行的实例
    if pgrep -f "Visual Studio Code" >/dev/null 2>&1; then
        log_info "检测到 VS Code 正在运行，尝试退出..."
        osascript -e 'tell application "Visual Studio Code" to quit' 2>/dev/null || true
        sleep 2
        pkill -f "Visual Studio Code" 2>/dev/null || true
    fi

    # 删除 CLI 符号链接（若是断裂或指向该 app 的链接）
    if [ -L "$cli" ]; then
        local target
        target=$(readlink "$cli" 2>/dev/null)
        if [ -n "$target" ] && [[ "$target" == *"Visual Studio Code.app"* ]]; then
            log_info "删除 CLI 符号链接: $cli"
            rm -f -- "$cli" 2>/dev/null || true
        else
            log_info "CLI 链接 $cli 指向 ${target}（非本 app），跳过"
        fi
    fi

    # 删除应用本体（带前缀保护，杜绝 rm -rf 空值事故）
    if [ -d "$app" ]; then
        log_info "删除应用: $app"
        rm -rf -- "$app" 2>/dev/null || {
            log_warn "无法删除 ${app}，尝试 sudo"
            sudo rm -rf -- "$app" 2>/dev/null || log_error "删除失败: $app"
        }
    fi

    # 用户数据（默认保留；--purge 才删除）
    if [ "${PURGE_USER_DATA:-0}" = "1" ]; then
        for p in "$userdata" "$app_support" "$caches"; do
            if [ -e "$p" ]; then
                log_info "删除用户数据: $p"
                rm -rf -- "$p" 2>/dev/null || true
            fi
        done
    else
        log_info "用户数据保留: $HOME/.vscode（如需一并删除请用 --purge）"
    fi

    # 验证卸载干净
    if [ -d "$app" ] || [ -L "$cli" ]; then
        log_error "卸载不完整，仍有残留"
        return 1
    fi
    log_info "Visual Studio Code 卸载完成"
}

# 显示使用帮助
show_help() {
    cat << EOF
Visual Studio Code 一键安装配置脚本

用法: $0 [选项]

选项:
  -h, --help       显示此帮助信息
  -v, --version    显示版本信息（空表示未安装）
  -i, --install    安装 Visual Studio Code
  -p, --plugins    配置常用插件（需要已安装）
  -u, --uninstall  卸载 Visual Studio Code（保留用户数据；加 --purge 一并删除用户数据）

示例:
  $0              # 交互式安装
  $0 --version    # 检查是否已安装
  $0 --install    # 直接安装
  $0 --plugins    # 配置常用插件
  $0 --uninstall  # 卸载（保留用户数据）
  $0 --uninstall --purge  # 卸载并删除用户数据

EOF
}

# 主函数
main() {
    case "${1:-}" in
        -h|--help)
            show_help
            ;;
        -v|--version)
            get_version
            ;;
        -p|--plugins)
            configure_vscode
            ;;
        -u|--uninstall)
            if [[ "${2:-}" == "--purge" ]]; then
                PURGE_USER_DATA=1
            fi
            uninstall_vscode
            ;;
        -i|--install|"")
            if check_installed; then
                log_warn "Visual Studio Code 已安装"
                echo "版本: $(get_version)"
                if [ -t 0 ]; then
                    read -p "是否重新安装? (y/N): " reinstall || reinstall=""
                    if [ "$reinstall" != "y" ] && [ "$reinstall" != "Y" ]; then
                        exit 0
                    fi
                else
                    log_info "非交互模式且已安装，跳过重复安装"
                    exit 0
                fi
            fi
            
            install_vscode || exit 1
            
            # 安装成功后配置插件（非交互模式跳过，避免阻塞与大量网络传输）
            if [ -t 0 ]; then
                read -p "是否配置常用插件? (Y/n): " config_plugins || config_plugins="n"
                if [ "$config_plugins" != "n" ] && [ "$config_plugins" != "N" ]; then
                    configure_vscode || log_warn "部分扩展安装失败，可稍后执行 $0 --plugins 重试"
                fi
            else
                log_info "非交互模式：跳过插件配置（可执行 $0 --plugins）"
            fi
            ;;
        *)
            log_error "未知选项: $1"
            show_help
            exit 1
            ;;
    esac
}

main "$@"
