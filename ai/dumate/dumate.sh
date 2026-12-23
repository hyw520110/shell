#!/usr/bin/env bash
# DuMate (百度千帆桌面版) - 自动下载安装脚本
# 通过官方更新源 (electron-updater generic provider) 的 latest-*.yml 解析最新版，
# macOS 下载 arm64 DMG（官方仅发布 arm64 构建，Intel Mac 不支持），
# Linux 下载 amd64 .deb 并用 dpkg 安装。兼容 Bash 3.2+ (macOS/Linux)。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="DuMate"
APP_PATH="/Applications/DuMate.app"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
# 官方 electron-updater 更新源（generic provider）
UPDATE_BASE="${DUMATE_UPDATE_BASE:-https://dumate-app-public.cdn.bcebos.com/release-info/artifacts-update}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

detect_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64) echo "x64" ;;
        arm64|aarch64) echo "arm64" ;;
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

# 解析官方 latest-*.yml，输出 "version<TAB>filename"
# yml 结构简单（version + files[0].url），用 grep/sed 解析，无需 python
resolve_release_info() {
    local yml_file="$1"
    local version filename
    version=$(sed -n 's/^version:[[:space:]]*//p' "$yml_file" 2>/dev/null | head -1)
    filename=$(sed -n 's/^[[:space:]]*- url:[[:space:]]*//p' "$yml_file" 2>/dev/null | head -1)
    [ -n "$version" ] || { log_error "未能从 $yml_file 解析出版本号"; return 1; }
    [ -n "$filename" ] || { log_error "未能从 $yml_file 解析出下载文件名"; return 1; }
    printf '%s\t%s\n' "$version" "$filename"
}

fetch_latest_yml() {
    local platform="$1"
    curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 \
        -o "$2" "${UPDATE_BASE}/latest-${platform}.yml" || {
        log_error "下载 latest-${platform}.yml 失败: ${UPDATE_BASE}/latest-${platform}.yml"
        return 1
    }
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
        hdiutil imageinfo "$file" >/dev/null 2>&1 || { log_error "DMG 镜像结构校验失败"; return 1; }
        hdiutil verify "$file" >/dev/null 2>&1 || log_warn "DMG 校验和未通过，继续尝试安装"
    fi
}

validate_deb() {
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
        log_error "下载结果不是 .deb 安装包: $(file "$file")"
        return 1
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

check_installed() {
    if [ "$(uname -s)" = "Darwin" ]; then
        [ -d "$APP_PATH" ]
    else
        [ -d "/opt/$APP_NAME" ] || command -v dumate >/dev/null 2>&1
    fi
}

get_version() {
    if [ "$(uname -s)" = "Darwin" ]; then
        if [ -d "$APP_PATH" ]; then
            defaults read "$APP_PATH/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo ""
        else
            echo ""
        fi
    else
        # Linux: 优先 dpkg 元数据，兜底目录探测
        if command -v dpkg >/dev/null 2>&1; then
            local pkg
            pkg=$(dpkg-query -W -f='${Package}\t${Version}\n' 2>/dev/null | grep -iE '^(dumate|com\.baidu\.qianfan)' | head -1 || true)
            [ -n "$pkg" ] && { echo "${pkg#*$'\t'}"; return 0; }
        fi
        echo ""
    fi
}

install_macos() {
    local latest_version="$1"
    local filename="$2"
    local url="${UPDATE_BASE}/${filename}"
    local target_file="$DOWNLOAD_DIR/$filename"

    if [ -f "$target_file" ] && [ -f "$target_file.url" ] && [ "$(cat "$target_file.url")" = "$url" ]; then
        log_info "发现已存在的安装包: $filename"
        if validate_dmg "$target_file"; then
            log_info "安装包校验通过，跳过下载"
        else
            log_warn "安装包损坏，重新下载"
            rm -f "$target_file" "$target_file.url"
        fi
    fi

    if [ ! -f "$target_file" ]; then
        log_info "开始下载 DuMate ${latest_version:-最新版} (macOS arm64) ..."
        log_info "下载地址: $url"
        download_file "$url" "$DOWNLOAD_DIR" "$filename" || return 1
        if ! validate_dmg "$target_file"; then
            rm -f "$target_file"
            log_error "下载失败或文件无效，请检查网络后重试"
            return 1
        fi
        printf '%s\n' "$url" > "$target_file.url"
    fi

    log_info "挂载镜像: $filename"
    local mp
    mp=$(mktemp -d "${TMPDIR:-/tmp}/dumate-mount.XXXXXX") || return 1
    local attach_rc=0
    hdiutil attach "$target_file" -nobrowse -readonly -mountpoint "$mp" >/dev/null 2>&1 || attach_rc=$?
    if [ "$attach_rc" -ne 0 ]; then
        log_error "DMG 挂载失败"
        rmdir "$mp" 2>/dev/null || true
        return 1
    fi

    local app_in_volume
    app_in_volume=$(find "$mp" -maxdepth 1 -type d -iname "*dumate*.app" 2>/dev/null | head -1)
    if [ -z "$app_in_volume" ] || [ ! -d "$app_in_volume" ]; then
        log_error "未在镜像中找到 DuMate.app"
        hdiutil detach "$mp" >/dev/null 2>&1 || true
        rmdir "$mp" 2>/dev/null || true
        return 1
    fi

    log_info "正在安装到 /Applications ..."
    local tmp_app="/Applications/.DuMate.app.new.$$"
    rm -rf "$tmp_app"
    if ! cp -R "$app_in_volume" "$tmp_app"; then
        rm -rf "$tmp_app" 2>/dev/null || true
        hdiutil detach "$mp" >/dev/null 2>&1 || true
        rmdir "$mp" 2>/dev/null || true
        log_error "复制应用失败"
        return 1
    fi
    hdiutil detach "$mp" >/dev/null 2>&1 || true
    rmdir "$mp" 2>/dev/null || true

    if [ -d "$APP_PATH" ]; then
        log_info "正在替换旧版本应用..."
        osascript -e 'quit app "DuMate"' >/dev/null 2>&1 || true
        sleep 1
        rm -rf "$APP_PATH"
    fi
    if ! mv "$tmp_app" "$APP_PATH"; then
        rm -rf "$tmp_app" 2>/dev/null || true
        log_error "替换应用失败"
        return 1
    fi

    rm -f -- "$target_file" "$target_file.url" && log_info "已清理安装包: $filename" || log_warn "安装成功，但安装包清理失败: $target_file"

    local new_ver
    new_ver=$(get_version)
    log_info "DuMate 安装完成！当前版本: ${new_ver:-${latest_version:-未知}}"
}

install_linux() {
    local latest_version="$1"
    local filename="$2"
    local url="${UPDATE_BASE}/${filename}"
    local target_file="$DOWNLOAD_DIR/$filename"

    if [ -f "$target_file" ] && [ -f "$target_file.url" ] && [ "$(cat "$target_file.url")" = "$url" ]; then
        log_info "发现已存在的安装包: $filename"
        if validate_deb "$target_file"; then
            log_info "安装包校验通过，跳过下载"
        else
            log_warn "安装包损坏，重新下载"
            rm -f "$target_file" "$target_file.url"
        fi
    fi

    if [ ! -f "$target_file" ]; then
        log_info "开始下载 DuMate ${latest_version:-最新版} (Linux amd64) ..."
        log_info "下载地址: $url"
        download_file "$url" "$DOWNLOAD_DIR" "$filename" || return 1
        if ! validate_deb "$target_file"; then
            rm -f "$target_file"
            log_error "下载失败或文件无效，请检查网络后重试"
            return 1
        fi
        printf '%s\n' "$url" > "$target_file.url"
    fi

    command -v dpkg >/dev/null 2>&1 || { log_error "未找到 dpkg，无法安装 .deb"; return 1; }

    log_info "正在安装 .deb ..."
    if sudo dpkg -i "$target_file"; then
        # 补齐依赖（Deepin/Debian 系通用）
        sudo apt-get --fix-broken install -y >/dev/null 2>&1 || log_warn "apt --fix-broken 执行失败，若应用启动缺依赖请手动运行: sudo apt --fix-broken install"
        rm -f -- "$target_file" "$target_file.url" && log_info "已清理安装包: $filename" || true
        log_info "DuMate 安装完成！当前版本: ${latest_version:-未知}"
    else
        log_error "dpkg 安装失败，可尝试: sudo apt --fix-broken install 后重试"
        return 1
    fi
}

usage() {
    echo '用法: dumate.sh [--yes] [--force] [--print-url] [-v|--version] [--help]'
    echo '  --yes        非交互：已安装且非最新时直接更新，不询问'
    echo '  --force      忽略版本比较，强制重装最新版'
    echo '  --print-url  仅打印当前平台的最新下载地址'
    echo '  -v/--version 打印已安装版本'
}

main() {
    case "${1:-}" in
        -v|--version)
            get_version
            exit 0
            ;;
        --print-url)
            local os arch tmp yml info version filename
            os=$(uname -s)
            arch=$(detect_arch)
            if [ "$arch" = "unknown" ]; then
                log_error "不支持的系统架构: $(uname -m)"
                exit 1
            fi
            if [ "$os" = "Darwin" ]; then
                [ "$arch" = "arm64" ] || { log_error "DuMate macOS 版仅有 arm64 构建，Intel Mac 不受支持"; exit 1; }
                yml=mac
            else
                [ "$arch" = "x64" ] || { log_error "DuMate Linux 版仅有 amd64 构建，不支持 $(uname -m)"; exit 1; }
                yml=linux
            fi
            tmp=$(mktemp "${TMPDIR:-/tmp}/dumate-latest.XXXXXX")
            fetch_latest_yml "$yml" "$tmp"
            info=$(resolve_release_info "$tmp")
            version="${info%%$'\t'*}"
            filename="${info#*$'\t'}"
            echo "${UPDATE_BASE}/${filename}"
            exit 0
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        --yes|--force|"") ;;
        *)
            echo "未知参数: ${1:-}" >&2
            usage >&2
            exit 2
            ;;
    esac

    local os arch yml tmp info version filename
    os=$(uname -s)
    arch=$(detect_arch)
    if [ "$arch" = "unknown" ]; then
        log_error "不支持的系统架构: $(uname -m)"
        return 1
    fi

    if [ "$os" = "Darwin" ]; then
        if [ "$arch" != "arm64" ]; then
            log_error "DuMate macOS 版仅有 arm64 (Apple Silicon) 构建，Intel Mac 无法运行官方安装包"
            echo "官方 macOS 下载仅包含 arm64 镜像（详见 latest-mac.yml），无 Intel (x86_64) 版本。"
            echo "如需使用 DuMate，请在 Deepin/Debian (amd64) 等 Linux 机器上运行本脚本，或等待官方发布 Intel 版。"
            return 3
        fi
        yml=mac
    elif [ "$os" = "Linux" ]; then
        if [ "$arch" != "x64" ]; then
            log_error "DuMate Linux 版仅有 amd64 (x86_64) 构建，不支持 $(uname -m) 架构"
            return 3
        fi
        yml=linux
    else
        log_error "不支持的操作系统: $os"
        return 3
    fi

    tmp=$(mktemp "${TMPDIR:-/tmp}/dumate-latest.XXXXXX")
    fetch_latest_yml "$yml" "$tmp" || { rm -f "$tmp"; return 1; }
    info=$(resolve_release_info "$tmp") || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    version="${info%%$'\t'*}"
    filename="${info#*$'\t'}"

    local force_reinstall=false
    case "${1:-}" in
        --force) force_reinstall=true ;;
    esac

    local installed_version=""
    if check_installed; then
        installed_version=$(get_version)
    fi

    if [ -n "$installed_version" ]; then
        log_info "当前已安装版本: $installed_version"
        if [ "$force_reinstall" = "true" ]; then
            log_info "按 --force 强制重装"
        elif [ -n "$version" ] && [ "$installed_version" = "$version" ]; then
            log_info "已是最新版本 v${installed_version}，无需更新"
            exit 0
        else
            log_info "发现新版本: v${installed_version} → v${version:-最新版}"
            if [ "${1:-}" != "--yes" ]; then
                if [ -t 0 ]; then
                    read -p "是否立即更新？(y/N): " answer
                    case "$answer" in
                        y|Y) ;;
                        *) echo "已取消更新"; exit 0 ;;
                    esac
                else
                    echo "非交互环境，跳过确认直接更新（或使用 --yes）" >&2
                fi
            fi
        fi
    else
        log_info "未检测到已安装的 DuMate，开始安装"
    fi

    if [ "$os" = "Darwin" ]; then
        install_macos "$version" "$filename"
    else
        install_linux "$version" "$filename"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
