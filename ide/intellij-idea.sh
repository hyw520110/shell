#!/bin/bash

# 只读检测：不执行安装逻辑，不启动服务。
if [ "${1:-}" = --check ]; then
    root="${2:-$HOME/idea}"
    marker=""
    marker=$(type -P idea) || marker=""
    for file in "$HOME/.local/share/JetBrains/IntelliJIdea/bin/idea.sh" "/Applications/IntelliJ IDEA.app" "/Applications/IntelliJ IDEA CE.app"; do
        if { [ -f "$file" ] && [ -s "$file" ]; } || [ -d "$file/Contents/MacOS" ]; then marker="$file"; break; fi
    done
    if [ -z "$marker" ]; then echo "未检测到安装 | 不适用"; exit 1; fi
    state="工具，无需常驻"
    printf '已安装：%s | %s\n' "$marker" "$state"
    exit 0
fi

# IntelliJ IDEA 一键安装配置脚本
# 支持检测、安装、配置 IntelliJ IDEA

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# 配置变量
# 官方已弃用 ideaIC- 前缀，Linux 包统一为 idea-<版本>.tar.gz
IDEA_VERSION="${IDEA_VERSION:-2025.3}"
IDEA_DOWNLOAD_URL="https://download.jetbrains.com/idea/idea-${IDEA_VERSION}.tar.gz"
IDEA_INSTALL_DIR="/opt/idea"
IDEA_DESKTOP_FILE="/usr/share/applications/intellij-idea.desktop"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"

# 非 root 的 Linux 环境默认安装到用户目录，保证检测/安装/启动器路径一致
if [ "$(uname -s)" = "Linux" ] && [ "$EUID" -ne 0 ]; then
    IDEA_INSTALL_DIR="$HOME/.local/share/JetBrains/IntelliJIdea"
    IDEA_DESKTOP_FILE="$HOME/.local/share/applications/intellij-idea.desktop"
fi

# 日志函数
log_info() {
    echo -e "${GREEN}[INFO]${NC} $*" >&2
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $*" >&2
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*" >&2
}

# 检测IntelliJ IDEA是否已安装
check_installed() {
    # 方法1: 检查idea命令
    if command -v idea &> /dev/null; then
        return 0
    fi
    
    # 方法2: 检查安装目录
    if [ -d "$IDEA_INSTALL_DIR" ] && [ -f "$IDEA_INSTALL_DIR/bin/idea.sh" ]; then
        return 0
    fi
    
    # 方法3: 检查是否已安装到用户目录（必须有 bin/idea.sh，空目录不算已安装）
    local user_idea_dir="$HOME/.local/share/JetBrains/IntelliJIdea"
    if [ -d "$user_idea_dir" ] && [ -f "$user_idea_dir/bin/idea.sh" ]; then
        return 0
    fi
    
    # 方法4: 检查/Applications (macOS) - 需验证主二进制非空，避免空壳误判为已安装
    local mac_app=""
    if [ -d "/Applications/IntelliJ IDEA.app" ]; then
        mac_app="/Applications/IntelliJ IDEA.app"
    elif [ -d "/Applications/IntelliJ IDEA CE.app" ]; then
        mac_app="/Applications/IntelliJ IDEA CE.app"
    fi
    if [ -n "$mac_app" ]; then
        local exe
        exe=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$mac_app/Contents/Info.plist" 2>/dev/null)
        if [ -n "$exe" ] && [ -s "$mac_app/Contents/MacOS/$exe" ]; then
            return 0
        else
            # 目录存在但二进制为空/缺失 = 安装不完整，视为未安装（触发重装）
            log_warn "检测到 IntelliJ 安装不完整（二进制为空/缺失），将重新安装"
            return 1
        fi
    fi
    
    return 1
}

# 获取IntelliJ IDEA版本信息
get_version() {
    if command -v idea &> /dev/null; then
        idea --version 2>&1 | head -1
    elif [ -f "$IDEA_INSTALL_DIR/bin/idea.sh" ]; then
        "$IDEA_INSTALL_DIR/bin/idea.sh" --version 2>&1 | head -1
    elif [ -d "/Applications/IntelliJ IDEA.app" ]; then
        defaults read /Applications/IntelliJ\ IDEA.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo ""
    elif [ -d "/Applications/IntelliJ IDEA CE.app" ]; then
        defaults read /Applications/IntelliJ\ IDEA\ CE.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo ""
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

# 检测系统架构
detect_arch() {
    local arch=$(uname -m)
    case "$arch" in
        x86_64)
            echo "x64"
            ;;
        aarch64|arm64)
            echo "arm64"
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

# 下载IntelliJ IDEA
download_idea() {
    local os=$(detect_os)
    local arch=$(detect_arch)
    local download_url
    local download_file
    
    if [ "$os" == "macos" ]; then
        if [ "$arch" == "arm64" ] || [ "$arch" == "aarch64" ]; then
            download_url="https://download.jetbrains.com/idea/ideaIC-${IDEA_VERSION}-aarch64.dmg"
            download_file="ideaIC-${IDEA_VERSION}-aarch64.dmg"
        else
            download_url="https://download.jetbrains.com/idea/ideaIC-${IDEA_VERSION}.dmg"
            download_file="ideaIC-${IDEA_VERSION}.dmg"
        fi
    else
        download_url="$IDEA_DOWNLOAD_URL"
        download_file="idea-${IDEA_VERSION}.tar.gz"
    fi
    
    log_info "下载 IntelliJ IDEA..."
    log_info "下载地址: $download_url"
    log_info "保存目录: $DOWNLOAD_DIR"
    
    if [ ! -d "$DOWNLOAD_DIR" ]; then
        log_info "创建下载目录: $DOWNLOAD_DIR"
        mkdir -p "$DOWNLOAD_DIR"
    fi
    
    local target_file="$DOWNLOAD_DIR/$download_file"
    
    # 检查文件是否已存在并验证完整性
    if [ -f "$target_file" ]; then
        log_info "发现已存在的文件: $target_file"
        
        local valid=true
        if [ "$os" == "macos" ]; then
            log_info "验证 DMG 文件完整性..."
            if ! hdiutil imageinfo "$target_file" &>/dev/null; then
                log_warn "DMG 文件损坏或不完整"
                valid=false
            fi
        else
            log_info "验证压缩包完整性..."
            if ! tar -tzf "$target_file" &>/dev/null; then
                log_warn "压缩包损坏或不完整"
                valid=false
            fi
        fi
        
        if [ "$valid" == "true" ]; then
            log_info "文件验证通过，跳过下载"
            echo "$DOWNLOAD_DIR"
            return 0
        else
            log_warn "删除损坏的文件并重新下载..."
            rm -f "$target_file"
        fi
    fi
    
    # 优先使用统一的下载工具 adl，缺失时用 curl 兜底（非定制环境常见）
    mkdir -p "$DOWNLOAD_DIR" || return 1
    if command -v adl &>/dev/null && adl --help >/dev/null 2>&1; then
        adl "$download_url" "$DOWNLOAD_DIR" "$download_file" || {
            log_error "adl 下载失败: $download_url"
            return 1
        }
    else
        log_warn "未找到 adl，改用 curl 下载"
        curl -fL --retry 3 --connect-timeout 15 -o "$target_file" "$download_url" || {
            log_error "下载失败: $download_url"
            return 1
        }
    fi

    if [ ! -s "$target_file" ]; then
        log_error "下载失败（文件不存在或为空）: $target_file"
        return 1
    fi
    if [ "$os" != "macos" ] && ! tar -tzf "$target_file" &>/dev/null; then
        log_error "下载文件校验失败（不是有效 tar.gz）: $target_file"
        return 1
    fi

    echo "$DOWNLOAD_DIR"
}

# 安装IntelliJ IDEA
install_idea() {
    local os=$(detect_os)
    local arch=$(detect_arch)
    local download_file
    
    log_info "开始安装 IntelliJ IDEA..."
    
    if [ "$os" == "linux" ] && [ "$EUID" -ne 0 ]; then
        log_warn "Linux系统需要root权限安装到系统目录"
        log_warn "将尝试安装到用户目录: $HOME/.local/share/JetBrains/IntelliJIdea"
        IDEA_INSTALL_DIR="$HOME/.local/share/JetBrains/IntelliJIdea"
    fi
    
    local download_dir
    download_dir=$(download_idea) || {
        log_error "下载失败"
        return 1
    }
    
    if [ -z "$download_dir" ] || [ ! -d "$download_dir" ]; then
        log_error "无效的下载目录: $download_dir"
        return 1
    fi
    
    cd "$download_dir" || {
        log_error "无法进入下载目录: $download_dir"
        return 1
    }
    
    if [ "$os" == "macos" ]; then
        if [ "$arch" == "arm64" ] || [ "$arch" == "aarch64" ]; then
            download_file="ideaIC-${IDEA_VERSION}-aarch64.dmg"
        else
            download_file="ideaIC-${IDEA_VERSION}.dmg"
        fi
        log_info "安装到 /Applications..."
        
        # 挂载并获取挂载点
        local mount_output
        mount_output=$(hdiutil attach "$download_file" -nobrowse -readonly)
        
        local volume_path
        volume_path=$(echo "$mount_output" | grep -o "/Volumes/.*" | tail -1)
        
        if [ -z "$volume_path" ] || [ ! -d "$volume_path" ]; then
            log_error "无法找到挂载的 DMG 卷"
            hdiutil detach "$download_file" 2>/dev/null || true
            return 1
        fi
        
        log_info "发现挂载卷: $volume_path"
        
        local app_path=$(find "$volume_path" -maxdepth 1 -name "*.app" | head -1)
        if [ -n "$app_path" ] && [ -d "$app_path" ]; then
            # 先移除旧版（若存在），避免 cp -R 合并残留；仅删 IntelliJ 系列，杜绝 rm -rf 空值事故
            local app_name=$(basename "$app_path")
            if [ -n "$app_name" ] && [[ "$app_name" == *IntelliJ*.app ]]; then
                rm -rf "/Applications/$app_name" 2>/dev/null || true
            else
                log_warn "跳过旧版删除（app 名不匹配 IntelliJ）: $app_name"
            fi
            cp -R "$app_path" /Applications/
            # 完整性校验：主二进制必须非空，否则判定安装失败
            local installed_exe
            installed_exe=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "/Applications/$app_name/Contents/Info.plist" 2>/dev/null)
            if [ -z "$installed_exe" ] || [ ! -s "/Applications/$app_name/Contents/MacOS/$installed_exe" ]; then
                log_error "安装完整性校验失败：主二进制为空或缺失，请重新下载/安装"
                hdiutil detach "$volume_path" 2>/dev/null || true
                return 1
            fi
            log_info "完整性校验通过: $app_name 主二进制非空"
        else
            log_error "未在卷中找到 IntelliJ IDEA 应用"
            ls -la "$volume_path/" 2>/dev/null || true
            hdiutil detach "$volume_path" 2>/dev/null || true
            return 1
        fi
        
        hdiutil detach "$volume_path"
    else
        download_file="idea-${IDEA_VERSION}.tar.gz"
        # Linux: 解压并安装
        log_info "安装到 $IDEA_INSTALL_DIR..."
        mkdir -p "$IDEA_INSTALL_DIR"
        if ! tar -xzf "$download_file" -C "$IDEA_INSTALL_DIR" --strip-components=1; then
            log_error "解压 IntelliJ IDEA 失败: $download_file"
            return 1
        fi
        # 完整性校验：官方包必须带 bin/idea.sh，否则视为安装失败
        if [ ! -f "$IDEA_INSTALL_DIR/bin/idea.sh" ]; then
            log_error "安装校验失败：$IDEA_INSTALL_DIR/bin/idea.sh 不存在"
            return 1
        fi
        chmod +x "$IDEA_INSTALL_DIR/bin/idea.sh" 2>/dev/null || true

        # 创建桌面快捷方式
        create_desktop_shortcut
    fi
    
    # 创建命令行启动器
    create_command_launcher
    
    log_info "IntelliJ IDEA 安装完成！"
    # 默认安装成功即删除安装包；KEEP_PACKAGE=1 时保留
    if [ "${KEEP_PACKAGE:-0}" != "1" ] && [ -n "$download_dir" ] && [ -n "$download_file" ]; then
        local pkg_abs="$download_dir/$download_file"
        case "$pkg_abs" in
            /*) rm -f -- "$pkg_abs" "$pkg_abs.url" 2>/dev/null || true && log_info "已删除安装包: $pkg_abs" ;;
            *) log_warn "跳过删除安装包（非绝对路径）: $pkg_abs" ;;
        esac
    fi
}

# 创建桌面快捷方式
create_desktop_shortcut() {
    local desktop_file="$IDEA_DESKTOP_FILE"
    local desktop_dir
    desktop_dir="$(dirname "$desktop_file")"

    if [ ! -d "$desktop_dir" ] || [ ! -w "$desktop_dir" ]; then
        desktop_file="$HOME/.local/share/applications/intellij-idea.desktop"
        desktop_dir="$(dirname "$desktop_file")"
    fi

    if ! mkdir -p "$desktop_dir" 2>/dev/null || [ ! -w "$desktop_dir" ]; then
        log_warn "无法写入桌面快捷方式目录，跳过创建"
        return 0
    fi

    log_info "创建桌面快捷方式: $desktop_file"

    cat > "$desktop_file" << EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=IntelliJ IDEA
Comment=Capable and Ergonomic IDE for JVM
Exec=$IDEA_INSTALL_DIR/bin/idea.sh
Icon=$IDEA_INSTALL_DIR/bin/idea.png
Terminal=false
Categories=Development;IDE;
EOF
    
    chmod +x "$desktop_file"
}

# 创建命令行启动器
create_command_launcher() {
    local launcher_dir="/usr/local/bin"

    # 只有目录可写才落到系统目录，否则一律用用户目录（非 root 场景）
    if [ ! -d "$launcher_dir" ] || [ ! -w "$launcher_dir" ]; then
        launcher_dir="$HOME/.local/bin"
        mkdir -p "$launcher_dir"
    fi
    
    log_info "创建命令行启动器..."
    
    cat > "$launcher_dir/idea" << 'EOF'
#!/bin/bash
if [ -f "/opt/idea/bin/idea.sh" ]; then
    /opt/idea/bin/idea.sh "$@"
elif [ -f "$HOME/.local/share/JetBrains/IntelliJIdea/bin/idea.sh" ]; then
    "$HOME/.local/share/JetBrains/IntelliJIdea/bin/idea.sh" "$@"
elif [ -d "/Applications/IntelliJ IDEA.app" ]; then
    open -a "IntelliJ IDEA" "$@"
else
    echo "IntelliJ IDEA 未安装"
    exit 1
fi
EOF
    
    chmod +x "$launcher_dir/idea"
}

# 显示使用帮助
show_help() {
    cat << EOF
IntelliJ IDEA 一键安装配置脚本

用法: $0 [选项]

选项:
  -h, --help     显示此帮助信息
  -v, --version  显示版本信息（空表示未安装）
  -i, --install  安装 IntelliJ IDEA

示例:
  $0              # 交互式安装
  $0 --version    # 检查是否已安装
  $0 --install    # 直接安装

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
        -i|--install|"")
            if check_installed; then
                log_warn "IntelliJ IDEA 已安装"
                echo "版本: $(get_version)"
                # 非交互（脚本批量安装）下不阻塞等待输入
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
            install_idea
            ;;
        --force)
            install_idea
            ;;
        *)
            log_error "未知选项: $1"
            show_help
            exit 1
            ;;
    esac
}

main "$@"
