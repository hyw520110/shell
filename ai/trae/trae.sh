#!/bin/bash

# 只读检测：不执行安装逻辑，不启动服务。
if [ "${1:-}" = --check ]; then
    root="${2:-$HOME/trae}"
    marker=""
    marker=$(type -P trae) || marker=""
    for file in "/Applications/Trae.app" "/Applications/TRAE.app" "$HOME/.local/share/trae/trae"; do
        if { [ -f "$file" ] && [ -s "$file" ]; } || [ -d "$file/Contents/MacOS" ]; then marker="$file"; break; fi
    done
    if [ -z "$marker" ]; then echo "未检测到安装 | 不适用"; exit 1; fi
    state="工具，无需常驻"
    printf '已安装：%s | %s\n' "$marker" "$state"
    exit 0
fi

# Trae 一键安装配置脚本 (字节跳动 AI IDE)
# Trae 是字节跳动推出的一款自适应 AI IDE

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# 配置变量
# 官方已合并 TraeWork/TraeCode 为统一 TRAE（主产品，国内版 TRAE_CN / 国际版 TRAE）；
# TraeWork 团队版（solo，TraeWork_CN）仍独立存在但非主产品，此处仅按地区选主产品。
APP_NAME="Trae"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
# Linux 用户级安装目录（不要求 root）
TRAE_LINUX_INSTALL_DIR="${TRAE_LINUX_INSTALL_DIR:-$HOME/.local/share/trae}"
# Linux 官方稳定版直链（已验证可下载；macOS 走官方 manifest JSON 动态解析）
TRAE_LINUX_URL="${TRAE_LINUX_URL:-https://lf-cdn.trae.ai/obj/trae-ai-sg/pkg/app/releases/stable/2.3.127175/linux/TRAE-linux-x64.tar.gz}"
TRAE_DOWNLOAD_REGION="${TRAE_DOWNLOAD_REGION:-sg}"
# 地区 CDN 不代表产品版本：中国版必须使用 /cn/latest 清单。
if [[ "$TRAE_DOWNLOAD_REGION" == cn ]]; then
    TRAE_DOWNLOAD_API="${TRAE_DOWNLOAD_API:-https://icube-normal.trae.ai/icube/api/v1/native/version/trae/cn/latest}"
else
    TRAE_DOWNLOAD_API="${TRAE_DOWNLOAD_API:-https://icube-normal.trae.ai/icube/api/v1/native/version/trae/latest}"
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

# 检测操作系统
detect_os() {
    case "$(uname -s)" in
        Linux*) echo "linux" ;;
        Darwin*) echo "macos" ;;
        *) echo "unknown" ;;
    esac
}

# 检测系统架构
detect_arch() {
    local arch=$(uname -m)
    case "$arch" in
        x86_64) echo "x64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) echo "unknown" ;;
    esac
}

stat_size() {
    if stat -f%z "$1" >/dev/null 2>&1; then
        stat -f%z "$1"
    else
        stat -c%s "$1"
    fi
}

python_bin() {
    if command -v python3 >/dev/null 2>&1; then
        command -v python3
    elif [ -x /usr/bin/python3 ]; then
        echo "/usr/bin/python3"
    else
        return 1
    fi
}

# 从 Trae 官网前端使用的官方 API 动态解析最新版 DMG。
resolve_download_url() {
    local arch="$1"
    local chip="apple"
    if [ "$arch" = "x64" ]; then
        chip="intel"
    fi

    local py
    py=$(python_bin) || {
        log_error "未找到 python3，无法解析 Trae 官方下载 JSON"
        return 1
    }

    "$py" - "$chip" "$TRAE_DOWNLOAD_REGION" "$TRAE_DOWNLOAD_API" <<'PY'
import json
import sys
import urllib.request

chip = sys.argv[1]
region = (sys.argv[2] or "sg").lower()
api = sys.argv[3]
if region == "us":
    region = "va"

request = urllib.request.Request(api, headers={"User-Agent": "ai-hub-installer/1.0"})
with urllib.request.urlopen(request, timeout=60) as response:
    payload = json.load(response)
# 官方已合并 TraeWork/TraeCode 为统一 TRAE：主产品 = manifest（国内版 TRAE_CN / 国际版 TRAE），
# solo（团队版 TraeWork_CN）非主产品，此处仅取主产品 manifest。
downloads = payload.get("data", {}).get("manifest", {}).get("darwin", {}).get("download", [])

preferred = None
for item in downloads:
    if (item.get("region") or "").lower() == region and item.get(chip):
        preferred = item
        break

if not preferred:
    raise SystemExit("Trae download URL not found in official manifest")

print(preferred[chip])
PY
}

validate_dmg() {
    local file="$1"

    if [ ! -f "$file" ]; then
        log_error "下载文件不存在: $file"
        return 1
    fi

    local size
    size=$(stat_size "$file")
    if [ "$size" -lt 10485760 ]; then
        log_error "下载文件过小 ($size bytes)，很可能是 404/错误页: $file"
        return 1
    fi

    if file "$file" | grep -Eiq 'HTML|text|JSON|XML'; then
        log_error "下载结果不是 DMG 镜像: $(file "$file")"
        return 1
    fi

    if command -v hdiutil >/dev/null 2>&1; then
        hdiutil imageinfo "$file" >/dev/null 2>&1 && hdiutil verify "$file" >/dev/null 2>&1
    fi
}

download_file() {
    local url="$1"
    local target_dir="$2"
    local filename="$3"
    local target_file="$target_dir/$filename"

    if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
        adl "$url" "$target_dir" "$filename"
    else
        log_warn "未找到 adl，使用 curl 下载"
        curl -fL --retry 3 --connect-timeout 10 --max-time 0 -o "$target_file" "$url"
    fi
}

# 安装 .app 到 /Applications。
# 不能直接 cp -R 到已存在的旧包上：那会把新旧 bundle 递归合并，Electron 的
# Versions/Current、Framework 顶层链接等符号链接会撞上旧包里的同名目录，
# 报 "cannot overwrite directory ... with non-directory"，并且留下半新半旧的包。
# 这里改为：完整复制到临时目录 -> 退出旧版本 -> 原子替换 -> 清理备份。
install_app_bundle() {
    local src="$1"
    if [ ! -d "$src" ]; then
        log_error "应用目录不存在: $src"
        return 1
    fi

    local bundle staging dest backup
    bundle=$(basename "$src")
    dest="$INSTALL_DIR/$bundle"
    staging="$INSTALL_DIR/.$bundle.staging.$$"
    backup="$INSTALL_DIR/.$bundle.backup.$$"

    # 旧版本仍在运行时文件可能被锁，且替换后它运行的还是旧二进制。
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        local app_bundle_id
        app_bundle_id="${bundle%.app}"
        osascript -e "tell application \"$app_bundle_id\" to quit" >/dev/null 2>&1 || true
        pkill -f "$dest/Contents/MacOS/" >/dev/null 2>&1 || true
        sleep 1
    fi

    rm -rf "$staging" "$backup" || {
        log_error "无法清理 $INSTALL_DIR 下的临时目录（检查目录写入权限）"
        return 1
    }
    # ditto 保留符号链接、资源分叉和签名信息，比 cp -R 更贴近 Finder 拖拽安装。
    if command -v ditto >/dev/null 2>&1; then
        if ! ditto "$src" "$staging"; then
            log_error "复制 $bundle 失败（检查 /Applications 写入权限）"
            rm -rf "$staging"
            return 1
        fi
    elif ! cp -R "$src" "$staging"; then
        log_error "复制 $bundle 失败（检查 /Applications 写入权限）"
        rm -rf "$staging"
        return 1
    fi

    if [ ! -f "$staging/Contents/Info.plist" ]; then
        log_error "复制结果不完整，缺少 Contents/Info.plist: $staging"
        rm -rf "$staging"
        return 1
    fi

    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if ! mv "$dest" "$backup"; then
            log_error "无法移除旧版本: $dest"
            rm -rf "$staging"
            return 1
        fi
    fi

    if ! mv "$staging" "$dest"; then
        log_error "无法安装到 ${dest}，正在回滚"
        [ -e "$backup" ] && mv "$backup" "$dest"
        rm -rf "$staging"
        return 1
    fi

    rm -rf "$backup"
    return 0
}

# 在 Linux 安装目录中定位可执行主程序
trae_linux_binary() {
    local dir="$1"
    local candidate
    for candidate in "$dir/trae" "$dir/bin/trae" "$dir/Trae" "$dir/bin/Trae"; do
        if [ -x "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done
    candidate=$(find "$dir" -maxdepth 3 -type f \( -name trae -o -name Trae \) -perm -u+x 2>/dev/null | head -1)
    [ -n "$candidate" ] && echo "$candidate"
}

# 检测是否已安装
check_installed() {
    if [ "$(detect_os)" = "linux" ]; then
        [ -n "$(trae_linux_binary "$TRAE_LINUX_INSTALL_DIR")" ]
        return $?
    fi

    if [ -d "/Applications/Trae.app" ] || [ -d "/Applications/TRAE SOLO CN.app" ] || ls -d /Applications/*Trae*.app &>/dev/null || ls -d /Applications/*trae*.app &>/dev/null; then
        return 0
    fi
    return 1
}

# 获取版本
get_version() {
    if [ "$(detect_os)" = "linux" ]; then
        local cfg
        cfg=$(find "$TRAE_LINUX_INSTALL_DIR" -maxdepth 4 -path "*resources/app/package.json" 2>/dev/null | head -1)
        if [ -n "$cfg" ]; then
            sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$cfg" | head -1
        else
            echo ""
        fi
        return 0
    fi

    local app_path=""
    if [ -d "/Applications/Trae.app" ]; then
        app_path="/Applications/Trae.app"
    elif [ -d "/Applications/TRAE SOLO CN.app" ]; then
        app_path="/Applications/TRAE SOLO CN.app"
    else
        app_path=$(ls -d /Applications/*Trae*.app 2>/dev/null | head -1)
        if [ -z "$app_path" ]; then
            app_path=$(ls -d /Applications/*trae*.app 2>/dev/null | head -1)
        fi
    fi

    if [ -n "$app_path" ] && [ -d "$app_path" ]; then
        defaults read "$app_path/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "已安装"
    else
        echo ""
    fi
}

# 下载 Trae
download_trae() {
    local arch=$(detect_arch)

    if [ "$arch" = "unknown" ]; then
        log_error "不支持的系统架构: $(uname -m)"
        return 1
    fi

    local download_url
    download_url=$(resolve_download_url "$arch") || return 1
    local download_file="Trae-${TRAE_DOWNLOAD_REGION}-darwin-${arch}.dmg"
    
    log_info "准备下载 Trae..."
    log_info "下载地址: $download_url"
    
    mkdir -p "$DOWNLOAD_DIR" || return 1
    local target_file="$DOWNLOAD_DIR/$download_file"
    
    # URL 随最新版本变化；只复用相同来源的完整镜像。
    if [ -f "$target_file" ] && [ -f "$target_file.url" ] && [ "$(cat "$target_file.url")" = "$download_url" ]; then
        log_info "发现已存在的文件: $target_file"
        log_info "正在验证镜像完整性..."
        
        # Trae 的 DMG 通常很大，校验结构和校验和
        if hdiutil imageinfo "$target_file" &>/dev/null && hdiutil verify "$target_file" &>/dev/null; then
            log_info "文件验证通过，跳过下载"
            echo "$target_file"
            return 0
        else
            log_warn "文件损坏或校验失败，准备处理..."
            rm -f "$target_file"
        fi
    fi
    
    download_file "$download_url" "$DOWNLOAD_DIR" "$download_file" || return 1

    log_info "正在验证下载结果..."
    if ! validate_dmg "$target_file"; then
        rm -f "$target_file"
        log_error "Trae 下载失败或文件无效，请检查官方接口/网络后重试"
        return 1
    fi
    
    printf '%s\n' "$download_url" > "$target_file.url"
    echo "$target_file"
}

# 下载 Trae（Linux）
download_trae_linux() {
    local arch
    arch=$(detect_arch)
    if [ "$arch" = "unknown" ]; then
        log_error "不支持的系统架构: $(uname -m)"
        return 1
    fi

    local url="$TRAE_LINUX_URL"
    if [ "$arch" = "arm64" ]; then
        url="${TRAE_LINUX_URL/-x64/-arm64}"
    fi

    mkdir -p "$DOWNLOAD_DIR" || return 1
    local target_file="$DOWNLOAD_DIR/TRAE-linux-${arch}.tar.gz"

    if [ -f "$target_file" ] && tar -tzf "$target_file" >/dev/null 2>&1; then
        log_info "发现完整安装包，跳过下载: $target_file"
        echo "$target_file"
        return 0
    fi

    log_info "下载地址: $url"
    if [ -f "$target_file" ]; then
        mv -f "$target_file" "${target_file}.broken.$(date +%Y%m%d%H%M%S)" || true
    fi

    if command -v adl &> /dev/null && adl --help >/dev/null 2>&1; then
        adl "$url" "$DOWNLOAD_DIR" "$(basename "$target_file")" || true
    fi
    if [ ! -s "$target_file" ]; then
        download_file "$url" "$DOWNLOAD_DIR" "$(basename "$target_file")" || return 1
    fi

    log_info "正在验证下载结果..."
    if ! tar -tzf "$target_file" >/dev/null 2>&1; then
        log_error "安装包校验失败（不是有效 tar.gz）: $target_file"
        return 1
    fi

    echo "$target_file"
}

# 安装 Trae（Linux，用户目录，无需 root）
install_trae_linux() {
    log_info "开始安装 Trae (Linux)..."

    local archive
    archive=$(download_trae_linux) || return 1
    if [ -z "$archive" ] || [ ! -f "$archive" ]; then
        log_error "安装包准备失败"
        return 1
    fi

    local staging
    staging=$(mktemp -d "$DOWNLOAD_DIR/.trae-extract.XXXXXX") || return 1

    log_info "解压安装包: $(basename "$archive")"
    if ! tar -xzf "$archive" -C "$staging"; then
        log_error "解压失败: $archive"
        return 1
    fi

    # 官方包顶层可能是单一目录（如 trae/），定位真正的应用根目录
    local app_root="$staging"
    local top_count top_entry
    top_count=$(find "$staging" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
    top_entry=$(find "$staging" -mindepth 1 -maxdepth 1 | head -1)
    if [ "$top_count" -eq 1 ] && [ -d "$top_entry" ]; then
        app_root="$top_entry"
    fi

    if [ -z "$(trae_linux_binary "$app_root")" ]; then
        log_error "安装校验失败：安装包中未找到 Trae 可执行文件"
        return 1
    fi

    mkdir -p "$(dirname "$TRAE_LINUX_INSTALL_DIR")" || return 1
    # 旧版本整体改名备份，避免新旧文件混杂
    if [ -d "$TRAE_LINUX_INSTALL_DIR" ] && [ -n "$(ls -A "$TRAE_LINUX_INSTALL_DIR" 2>/dev/null)" ]; then
        local backup="${TRAE_LINUX_INSTALL_DIR}.bak.$(date +%Y%m%d%H%M%S)"
        mv "$TRAE_LINUX_INSTALL_DIR" "$backup" || return 1
        log_info "旧版本已备份: $backup"
    elif [ -d "$TRAE_LINUX_INSTALL_DIR" ]; then
        rmdir "$TRAE_LINUX_INSTALL_DIR" 2>/dev/null || true
    fi

    if ! mv "$app_root" "$TRAE_LINUX_INSTALL_DIR"; then
        log_error "移动到安装目录失败: $TRAE_LINUX_INSTALL_DIR"
        return 1
    fi

    local bin_path
    bin_path=$(trae_linux_binary "$TRAE_LINUX_INSTALL_DIR")
    if [ -z "$bin_path" ]; then
        log_error "安装校验失败：$TRAE_LINUX_INSTALL_DIR 中未找到可执行文件"
        return 1
    fi
    chmod +x "$bin_path" 2>/dev/null || true

    # 用户级命令入口
    mkdir -p "$HOME/.local/bin"
    cat > "$HOME/.local/bin/trae" << EOF
#!/bin/sh
exec "$bin_path" "\$@"
EOF
    chmod +x "$HOME/.local/bin/trae"

    # 用户级桌面入口
    local desktop_dir="$HOME/.local/share/applications"
    mkdir -p "$desktop_dir"
    cat > "$desktop_dir/trae.desktop" << EOF
[Desktop Entry]
Name=Trae
Comment=Trae AI IDE
Exec=$bin_path %F
Terminal=false
Type=Application
Categories=Development;IDE;
StartupWMClass=Trae
EOF
    chmod +x "$desktop_dir/trae.desktop"

    case ":$PATH:" in
        *":$HOME/.local/bin:"*) ;;
        *) export PATH="$HOME/.local/bin:$PATH" ;;
    esac
    hash -r 2>/dev/null || true

    log_info "Trae 安装完成: $TRAE_LINUX_INSTALL_DIR"
    log_info "命令入口: $HOME/.local/bin/trae"
}

# 安装 Trae（按平台分发）
install_trae() {
    log_info "开始安装 Trae..."

    case "$(detect_os)" in
        linux)
            install_trae_linux
            return $?
            ;;
        macos)
            ;;
        *)
            log_error "不支持的平台: $(uname -s)"
            return 1
            ;;
    esac

    local dmg_path
    dmg_path=$(download_trae) || return 1
    
    log_info "挂载镜像: $dmg_path"
    local mount_output
    mount_output=$(hdiutil attach "$dmg_path" -nobrowse -readonly) || return 1
    
    local volume_path
    volume_path=$(echo "$mount_output" | grep -o "/Volumes/.*" | tail -1)
    
    if [ -z "$volume_path" ] || [ ! -d "$volume_path" ]; then
        log_error "无法找到挂载卷"
        hdiutil detach "$dmg_path" 2>/dev/null || true
        return 1
    fi
    
    log_info "发现挂载卷: $volume_path"
    
    local app_in_volume
    app_in_volume=$(find "$volume_path" -maxdepth 1 -type d -iname "*trae*.app" | head -1)
    if [ -z "$app_in_volume" ] || [ ! -d "$app_in_volume" ]; then
        log_error "未在镜像中找到 Trae 应用"
        hdiutil detach "$volume_path" 2>/dev/null || true
        return 1
    fi

    log_info "正在复制 $(basename "$app_in_volume") 到 $INSTALL_DIR..."
    if ! install_app_bundle "$app_in_volume"; then
        hdiutil detach "$volume_path" 2>/dev/null || true
        return 1
    fi

    hdiutil detach "$volume_path" || return 1
    if rm -f -- "$dmg_path" "$dmg_path.url"; then
        log_info "已删除安装包: $dmg_path"
    else
        log_warn "安装成功，但安装包清理失败: $dmg_path"
    fi
    log_info "Trae 安装完成！"
}

# 主函数
main() {
    if [[ "$1" == "-v" || "$1" == "--version" ]]; then
        get_version
        exit 0
    fi

    if [[ "$1" == "--print-url" ]]; then
        if [ "$(detect_os)" = "linux" ]; then
            if [ "$(detect_arch)" = "arm64" ]; then
                echo "${TRAE_LINUX_URL/-x64/-arm64}"
            else
                echo "$TRAE_LINUX_URL"
            fi
        else
            resolve_download_url "$(detect_arch)"
        fi
        exit 0
    fi

    if [[ "${1:-}" != "--yes" ]] && check_installed; then
        log_warn "已安装 TRAE 相关应用（版本: $(get_version)）"
        log_warn "官网已合并为统一 TRAE，如升级提示要求卸载旧版应用，请按提示操作"
        # 非交互（脚本批量安装）下不阻塞等待输入
        if [ -t 0 ]; then
            read -p "是否继续安装/替换? (y/N): " reinstall || reinstall=""
            if [[ ! "$reinstall" =~ ^[Yy]$ ]]; then
                exit 0
            fi
        else
            log_info "非交互模式且已安装，跳过重复安装"
            exit 0
        fi
    fi
    
    install_trae
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
