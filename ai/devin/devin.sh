#!/bin/bash

# 只读检测：不执行安装逻辑，不启动服务。
if [ "${1:-}" = --check ]; then
    root="${2:-$HOME/devin}"
    marker=""
    marker=$(type -P devin) || marker=""
    for file in "/Applications/Devin.app" "/Applications/Devin Desktop.app"; do
        if { [ -f "$file" ] && [ -s "$file" ]; } || [ -d "$file/Contents/MacOS" ]; then marker="$file"; break; fi
    done
    if [ -z "$marker" ]; then echo "未检测到安装 | 不适用"; exit 1; fi
    state="工具，无需常驻"
    printf '已安装：%s | %s\n' "$marker" "$state"
    exit 0
fi
# Devin Desktop（原 Windsurf）跨平台安装 / 更新 / 状态脚本
#
# 官方下载页: https://windsurf.com/download
# 安装文档:   https://docs.devin.ai/desktop/install
# 版本列表:   https://docs.devin.ai/desktop/releases
#
# 实际情况（2026-12 核实）:
#   - Windsurf 已正式更名为 Devin Desktop（官方 FAQ: "Devin Desktop is the new name
#     for Windsurf"），旧名仅作为过渡保留。当前稳定版 v3.16.16 (2026-12-03)。
#   - 官方 redirect API 仍可用：https://windsurf.com/api/windsurf/download-redirect
#     带 build=<build>&isNext=<false|true>，307 跳到 windsurf-stable.codeiumdata.com 直链。
#     实测有效 build: darwin-arm64-dmg / darwin-x64-dmg / linux-x64 /
#     win32-x64-user / win32-arm64-user / win32-x64 / win32-arm64。
#     ★ linux-x64-deb 返回 400，故 Linux 不走 .deb 直链，改用官方仓库或 tar.gz。
#   - Linux 仓库 URL 仍沿用 windsurf 命名，但软件包已更名为 devin-desktop
#     （windsurf 是拉取 devin-desktop 的过渡包）。官方推荐包管理器安装以自动更新。
#   - 支持平台: macOS(arm64/x64 dmg)、Linux(x64 apt|dnf 仓库 / tar.gz)、
#     Windows(x64/arm64 exe)。Linux 要求 glibc >= 2.28。
#
# 接口（兼容 AI Hub 与手工调用）:
#   bash devin.sh [install|update]   安装 / 升级
#   bash devin.sh status             检测是否已安装（退出码 0=已装，1=未装）
#   bash devin.sh start              启动应用
#   bash devin.sh uninstall          卸载（Linux 走包管理器，macOS/Windows 给提示）
#   bash devin.sh -v|--version       打印已安装版本（未安装则静默）
#   bash devin.sh --print-url        仅打印当前平台的官方下载地址
#   bash devin.sh --force|--reinstall 强制重装
#   bash devin.sh -h|--help          帮助
#
# 环境变量:
#   DEVIN_CHANNEL=stable|next        下载频道（默认 stable）
#   DEVIN_INSTALL_METHOD=auto|apt|dnf|tar   Linux 安装方式（默认 auto）
#   DEVIN_PREFIX=<dir>               Linux tar 兜底安装前缀（默认 ~/.local/opt/devin-desktop）
#   DEVIN_SYSTEM_INSTALLER=1         Windows 使用系统级安装器（默认用户级）
#   DOWNLOAD_DIR=<dir>               安装包目录（默认 ~/Downloads）
#   KEEP_PACKAGE=1                   安装后保留安装包
#   AI_HUB_FORCE_REINSTALL=1         同 --force
#   AI_HUB_NON_INTERACTIVE=1         非交互（已安装则直接跳过）

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

APP_NAME="Devin Desktop"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
DOWNLOAD_API="https://windsurf.com/api/windsurf/download-redirect"
REPO_BASE="https://windsurf-stable.codeiumdata.com/wVxQEIWkwPUEAGf3"
APT_KEY_URL="$REPO_BASE/windsurf.gpg"
APT_REPO_LINE="deb [arch=amd64 signed-by=/etc/apt/keyrings/windsurf-stable.gpg] $REPO_BASE/apt stable main"
RPM_KEY_URL="$REPO_BASE/yum/RPM-GPG-KEY-windsurf"
RPM_REPO_URL="$REPO_BASE/yum/repo/"
CHANNEL="${DEVIN_CHANNEL:-stable}"
METHOD="${DEVIN_INSTALL_METHOD:-auto}"
KEEP_PACKAGE="${KEEP_PACKAGE:-0}"
PREFIX="${DEVIN_PREFIX:-$HOME/.local/opt/devin-desktop}"

PLATFORM="$(uname -s)"
case "$PLATFORM" in
    Darwin)                PLATFORM=mac ;;
    Linux)                 PLATFORM=linux ;;
    MINGW*|MSYS*|CYGWIN*) PLATFORM=windows ;;
    *)                     PLATFORM=unknown ;;
esac

# ---------------------------------------------------------------- 基础探测

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  echo "x64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)             echo "unknown" ;;
    esac
}

have_sudo() {
    [[ "$(id -u)" == "0" ]] && return 0
    sudo -n true >/dev/null 2>&1
}

is_next_flag() {
    if [[ "$CHANNEL" == "next" ]]; then echo "true"; else echo "false"; fi
}

# build 名与官方 releases 页面路径段保持一致（linux 只有 x64/tar.gz）
resolve_build() {
    local kind="$1" arch="$2"
    case "$PLATFORM:$kind" in
        mac:dmg)        printf 'darwin-%s-dmg' "$arch" ;;
        mac:zip)        printf 'darwin-%s' "$arch" ;;
        linux:tar)      printf 'linux-%s' "$arch" ;;
        windows:user)   printf 'win32-%s-user' "$arch" ;;
        windows:system) printf 'win32-%s' "$arch" ;;
        windows:zip)    printf 'win32-%s-archive' "$arch" ;;
        *) return 1 ;;
    esac
}

resolve_download_url() {
    local build="$1"
    printf '%s?build=%s&isNext=%s\n' "$DOWNLOAD_API" "$build" "$(is_next_flag)"
}

# 当前平台默认下载包（--print-url 用）
default_kind() {
    case "$PLATFORM" in
        mac)     echo "dmg" ;;
        linux)   echo "tar" ;;
        windows) if [[ "${DEVIN_SYSTEM_INSTALLER:-0}" == "1" ]]; then echo "system"; else echo "user"; fi ;;
        *)       return 1 ;;
    esac
}

print_default_url() {
    local arch kind build
    arch="$(detect_arch)"
    kind="$(default_kind)" || { log_error "不支持的平台: $(uname -s)"; return 1; }
    if [[ "$arch" == "unknown" ]]; then
        log_error "不支持的系统架构: $(uname -m)"
        return 1
    fi
    if [[ "$PLATFORM" == "linux" && "$arch" != "x64" ]]; then
        log_error "官方 Linux 构建仅提供 x64（当前: $(uname -m)）"
        return 1
    fi
    build="$(resolve_build "$kind" "$arch")" || { log_error "无法解析下载构建"; return 1; }
    resolve_download_url "$build"
}

# ---------------------------------------------------------------- 安装态检测

mac_app_path() {
    local candidate
    for candidate in "/Applications/Devin.app" "/Applications/Devin Desktop.app" "/Applications/Windsurf.app"; do
        if [[ -d "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    done
    return 1
}

check_installed() {
    case "$PLATFORM" in
        mac)
            if mac_app_path >/dev/null 2>&1; then return 0; fi
            return 1
            ;;
        linux)
            if command -v devin-desktop >/dev/null 2>&1; then return 0; fi
            if [[ -x /usr/bin/devin-desktop || -x /usr/local/bin/devin-desktop ]]; then return 0; fi
            if command -v dpkg >/dev/null 2>&1 && dpkg -s devin-desktop >/dev/null 2>&1; then return 0; fi
            if command -v rpm  >/dev/null 2>&1 && rpm -q devin-desktop  >/dev/null 2>&1; then return 0; fi
            if [[ -n "$(ls -A "$PREFIX" 2>/dev/null || true)" ]]; then return 0; fi
            return 1
            ;;
        windows)
            if [[ -d "/c/Program Files/Devin" || -d "/c/Program Files (x86)/Devin" ]]; then return 0; fi
            if [[ -n "${LOCALAPPDATA:-}" && -d "$LOCALAPPDATA/Programs/Devin" ]]; then return 0; fi
            return 1
            ;;
        *) return 1 ;;
    esac
}

get_version() {
    local app_path="" version=""
    case "$PLATFORM" in
        mac)
            app_path="$(mac_app_path 2>/dev/null || true)"
            if [[ -n "$app_path" ]]; then
                version="$(defaults read "$app_path/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true)"
            fi
            ;;
        linux)
            if command -v devin-desktop >/dev/null 2>&1; then
                version="$(devin-desktop --version 2>/dev/null | head -1 || true)"
            fi
            if [[ -z "$version" ]] && command -v dpkg-query >/dev/null 2>&1; then
                version="$(dpkg-query -W -f='${Version}' devin-desktop 2>/dev/null || true)"
            fi
            if [[ -z "$version" ]] && command -v rpm >/dev/null 2>&1; then
                version="$(rpm -q --qf '%{VERSION}' devin-desktop 2>/dev/null || true)"
            fi
            ;;
        windows) version="已安装" ;;
    esac
    if [[ -n "$version" ]]; then printf '%s\n' "$version"; else echo "已安装"; fi
}

# ---------------------------------------------------------------- 下载与校验

stat_size() {
    if stat -f%z "$1" >/dev/null 2>&1; then stat -f%z "$1"; else stat -c%s "$1"; fi
}

download_file() {
    local url="$1" target_dir="$2" filename="$3"
    local target_file="$target_dir/$filename"
    mkdir -p "$target_dir"
    if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
        adl "$url" "$target_dir" "$filename"
    elif command -v curl >/dev/null 2>&1; then
        curl -fL --retry 3 --connect-timeout 10 --max-time 0 -o "$target_file" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$target_file" "$url"
    else
        log_error "缺少下载工具：需要 adl / curl / wget 之一"
        return 1
    fi
}

validate_package() {
    local file="$1" kind="$2" size
    if [[ ! -f "$file" ]]; then
        log_error "下载文件不存在: $file"
        return 1
    fi
    size="$(stat_size "$file")"
    if [[ "$size" -lt 10485760 ]]; then
        log_error "下载文件过小 ($size bytes)，很可能是错误页: $file"
        return 1
    fi
    case "$kind" in
        dmg)
            if file "$file" | grep -Eiq 'HTML|text|JSON|XML'; then
                log_error "下载结果不是 DMG 镜像: $(file "$file")"; return 1
            fi
            if command -v hdiutil >/dev/null 2>&1; then
                hdiutil imageinfo "$file" >/dev/null 2>&1 || return 1
                hdiutil verify "$file" >/dev/null 2>&1 || return 1
            fi
            ;;
        tar)
            file "$file" | grep -Eiq 'gzip|tar' || {
                log_error "下载结果不是 tar.gz 包: $(file "$file")"; return 1; }
            ;;
        exe)
            head -c 2 "$file" | grep -q 'MZ' || {
                log_error "下载结果不是 Windows 可执行安装包: $(file "$file")"; return 1; }
            ;;
    esac
    return 0
}

# 下载到 DOWNLOAD_DIR 并校验，输出绝对路径
fetch_package() {
    local kind="$1" arch build url filename target_file
    arch="$(detect_arch)"
    build="$(resolve_build "$kind" "$arch")" || { log_error "该平台不支持 $kind 安装包"; return 1; }
    url="$(resolve_download_url "$build")"
    case "$kind" in
        tar) filename="Devin-linux-${arch}-${CHANNEL}.tar.gz" ;;
        dmg) filename="Devin-darwin-${arch}-${CHANNEL}.dmg" ;;
        exe) filename="DevinUserSetup-${arch}-${CHANNEL}.exe" ;;
        *)   filename="Devin-${PLATFORM}-${arch}-${CHANNEL}.${kind}" ;;
    esac
    target_file="$DOWNLOAD_DIR/$filename"

    if [[ -f "$target_file" ]] && validate_package "$target_file" "$kind"; then
        log_info "已存在且校验通过，跳过下载: $target_file"
        printf '%s\n' "$target_file"
        return 0
    fi

    log_info "准备下载 $APP_NAME ($kind, $arch, $CHANNEL)"
    log_info "下载地址: $url"
    rm -f -- "$target_file"
    download_file "$url" "$DOWNLOAD_DIR" "$filename"
    if ! validate_package "$target_file" "$kind"; then
        rm -f -- "$target_file"
        log_error "下载失败或文件无效，请检查网络/官方接口后重试"
        return 1
    fi
    printf '%s\n' "$target_file"
}

cleanup_package() {
    local file="$1"
    if [[ "$KEEP_PACKAGE" == "1" ]]; then
        log_info "已保留安装包: $file"
        return 0
    fi
    case "$file" in
        /*) rm -f -- "$file" 2>/dev/null || true; log_info "已删除安装包: $file" ;;
        *)  log_warn "跳过删除安装包（非绝对路径）: $file" ;;
    esac
}

# ---------------------------------------------------------------- 各平台安装

install_mac() {
    local dmg_path mount_output volume_path app_in_volume
    dmg_path="$(fetch_package dmg)" || return 1

    log_info "挂载镜像: $dmg_path"
    mount_output="$(hdiutil attach "$dmg_path" -nobrowse -readonly)"
    volume_path="$(printf '%s\n' "$mount_output" | grep -o '/Volumes/.*' | tail -1 || true)"
    if [[ -z "$volume_path" || ! -d "$volume_path" ]]; then
        log_error "无法找到挂载卷"
        hdiutil detach "$dmg_path" >/dev/null 2>&1 || true
        return 1
    fi
    log_info "发现挂载卷: $volume_path"

    app_in_volume="$(find "$volume_path" -maxdepth 1 \( -name 'Devin.app' -o -name 'Devin Desktop.app' -o -name 'Windsurf.app' -o -name '*.app' \) 2>/dev/null | head -1 || true)"
    if [[ -z "$app_in_volume" || ! -d "$app_in_volume" ]]; then
        log_error "未在镜像中找到 $APP_NAME 应用"
        hdiutil detach "$volume_path" >/dev/null 2>&1 || true
        return 1
    fi

    log_info "正在复制 $(basename "$app_in_volume") 到 /Applications ..."
    if ! cp -R "$app_in_volume" /Applications/ 2>/dev/null; then
        sudo cp -R "$app_in_volume" /Applications/
    fi
    hdiutil detach "$volume_path" >/dev/null 2>&1 || true
    cleanup_package "$dmg_path"
    check_installed || { log_error "安装后未检测到应用"; return 1; }
    log_info "$APP_NAME 安装完成（版本: $(get_version)）"
}

install_linux_apt() {
    local tmp_key
    tmp_key="$(mktemp 2>/dev/null || echo "/tmp/windsurf-stable-$$.gpg")"
    log_info "通过官方 apt 仓库安装 devin-desktop"
    sudo apt-get install -y wget gpg apt-transport-https
    curl -fsSL "$APT_KEY_URL" | gpg --dearmor > "$tmp_key" \
        || wget -qO- "$APT_KEY_URL" | gpg --dearmor > "$tmp_key"
    sudo install -D -o root -g root -m 644 "$tmp_key" /etc/apt/keyrings/windsurf-stable.gpg
    rm -f -- "$tmp_key"
    printf '%s\n' "$APT_REPO_LINE" | sudo tee /etc/apt/sources.list.d/windsurf.list >/dev/null
    sudo apt-get update
    sudo apt-get install -y devin-desktop
    log_info "devin-desktop 安装完成（版本: $(get_version)）"
}

install_linux_dnf() {
    local pkg_mgr="dnf"
    command -v dnf >/dev/null 2>&1 || pkg_mgr="yum"
    log_info "通过官方 rpm 仓库安装 devin-desktop（${pkg_mgr}）"
    sudo rpm --import "$RPM_KEY_URL"
    sudo tee /etc/yum.repos.d/windsurf.repo >/dev/null <<EOF
[windsurf]
name=Windsurf Repository
baseurl=$RPM_REPO_URL
enabled=1
gpgcheck=1
metadata_expire=1h
gpgkey=$RPM_KEY_URL
EOF
    sudo "$pkg_mgr" check-update || true
    sudo "$pkg_mgr" install -y devin-desktop
    log_info "devin-desktop 安装完成（版本: $(get_version)）"
}

install_linux_tar() {
    local tar_path bin=""
    tar_path="$(fetch_package tar)" || return 1
    log_info "解压安装到 ${PREFIX}（官方提示：tar 包不会自动更新）"
    mkdir -p "$PREFIX" "$HOME/.local/bin"
    if ! tar -xzf "$tar_path" -C "$PREFIX" 2>/dev/null; then
        log_error "解压失败: $tar_path"
        return 1
    fi
    bin="$(find "$PREFIX" -maxdepth 3 -type f \( -name 'devin-desktop' -o -name 'devin' -o -name 'code' \) -perm -u+x 2>/dev/null | head -1 || true)"
    if [[ -n "$bin" ]]; then
        chmod +x "$bin"
        ln -sf "$bin" "$HOME/.local/bin/devin-desktop"
        log_info "已创建命令: $HOME/.local/bin/devin-desktop"
    else
        log_warn "未在解压目录找到可执行文件，请从 $PREFIX 手动启动"
    fi
    cleanup_package "$tar_path"
    check_installed || { log_error "安装后未检测到 $PREFIX 内容"; return 1; }
    log_info "devin-desktop 安装完成（建议改用 apt/dnf 仓库以获得自动更新）"
}

install_linux() {
    local arch method
    arch="$(detect_arch)"
    if [[ "$arch" != "x64" ]]; then
        log_error "官方 Linux 构建仅提供 x64（当前: $(uname -m)）"
        return 1
    fi
    method="$METHOD"
    if [[ "$method" == "auto" ]]; then
        # 无 root/sudo 时自动回退到用户态 tar 安装，避免非交互环境卡住
        if command -v apt-get >/dev/null 2>&1 && have_sudo; then
            method="apt"
        elif { command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; } && have_sudo; then
            method="dnf"
        else
            log_warn "未检测到可用的包管理器或无免密 sudo，回退到 tar.gz 用户态安装"
            method="tar"
        fi
    fi
    case "$method" in
        apt)
            have_sudo || { log_error "apt 方式需要 sudo 权限，请改用 DEVIN_INSTALL_METHOD=tar"; return 1; }
            install_linux_apt
            ;;
        dnf|yum)
            have_sudo || { log_error "dnf 方式需要 sudo 权限，请改用 DEVIN_INSTALL_METHOD=tar"; return 1; }
            install_linux_dnf
            ;;
        tar) install_linux_tar ;;
        *)   log_error "未知安装方式: ${method}（可用 auto|apt|dnf|tar）"; return 1 ;;
    esac
}

install_windows() {
    local kind exe_path win_path installer_kind="用户级"
    kind="$(default_kind)" || { log_error "不支持的平台"; return 1; }
    if [[ "$kind" == "system" ]]; then installer_kind="系统级"; fi
    exe_path="$(fetch_package exe)" || return 1
    # MSYS/Git Bash 下把 POSIX 路径转成 Windows 路径
    if command -v cygpath >/dev/null 2>&1; then
        win_path="$(cygpath -w "$exe_path")"
    else
        win_path="$exe_path"
    fi
    log_info "启动 Windows 安装器（${installer_kind}）: $win_path"
    if command -v powershell >/dev/null 2>&1; then
        powershell -NoProfile -Command "Start-Process -FilePath '$win_path' -Wait" || {
            log_warn "自动调用安装器失败，请手动双击: $win_path"; }
    else
        log_warn "未找到 powershell，请手动双击安装: $win_path"
    fi
    # Windows 安装器可能被杀软/权限拦截，保留安装包便于手动重试
    log_info "安装包保留在: ${exe_path}（KEEP_PACKAGE=1 可显式保留）"
}

do_install() {
    case "$PLATFORM" in
        mac)     install_mac ;;
        linux)   install_linux ;;
        windows) install_windows ;;
        *)       log_error "不支持的操作系统: $(uname -s)"; return 1 ;;
    esac
}

# ---------------------------------------------------------------- 其它动作

do_start() {
    local app_path=""
    case "$PLATFORM" in
        mac)
            app_path="$(mac_app_path 2>/dev/null || true)"
            if [[ -n "$app_path" ]]; then open -a "$app_path"; else log_error "未安装 $APP_NAME"; return 1; fi
            ;;
        linux)
            if command -v devin-desktop >/dev/null 2>&1; then
                nohup devin-desktop >/dev/null 2>&1 &
            elif [[ -x "$HOME/.local/bin/devin-desktop" ]]; then
                nohup "$HOME/.local/bin/devin-desktop" >/dev/null 2>&1 &
            else
                log_error "未安装 devin-desktop"; return 1
            fi
            ;;
        windows) log_warn "请在开始菜单启动 Devin Desktop" ;;
        *)       log_error "不支持的平台"; return 1 ;;
    esac
    log_info "已启动 $APP_NAME"
}

do_uninstall() {
    case "$PLATFORM" in
        mac)
            local app_path
            app_path="$(mac_app_path 2>/dev/null || true)"
            if [[ -n "$app_path" ]]; then
                log_warn "请手动删除应用（脚本不自动删除 /Applications 内容）: $app_path"
            else
                log_info "$APP_NAME 未安装"
            fi
            ;;
        linux)
            if command -v apt-get >/dev/null 2>&1 && dpkg -s devin-desktop >/dev/null 2>&1; then
                sudo apt-get remove -y devin-desktop
            elif command -v dnf >/dev/null 2>&1 && rpm -q devin-desktop >/dev/null 2>&1; then
                sudo dnf remove -y devin-desktop
            elif command -v yum >/dev/null 2>&1 && rpm -q devin-desktop >/dev/null 2>&1; then
                sudo yum remove -y devin-desktop
            elif [[ -d "$PREFIX" ]]; then
                rm -rf -- "$PREFIX"
                rm -f -- "$HOME/.local/bin/devin-desktop"
                log_info "已移除 tar 安装: $PREFIX"
            else
                log_info "devin-desktop 未安装"
            fi
            ;;
        windows) log_warn "请通过 Windows「设置 → 应用」卸载 Devin Desktop" ;;
        *)       log_error "不支持的平台"; return 1 ;;
    esac
}

show_help() {
    cat <<EOF
${APP_NAME}（原 Windsurf）跨平台安装脚本

用法: bash devin.sh [动作|选项]

动作:
  install / update    安装或升级（默认动作）
  status              检测是否已安装（0=已装，1=未装）
  start               启动应用
  uninstall           卸载

选项:
  -v, --version       打印已安装版本（未安装则静默）
  --print-url         仅打印当前平台官方下载地址，不下载
  --force, --reinstall 强制重装
  -h, --help          显示本帮助

环境变量:
  DEVIN_CHANNEL=stable|next              下载频道（默认 stable）
  DEVIN_INSTALL_METHOD=auto|apt|dnf|tar   Linux 安装方式（默认 auto，无 sudo 自动回退 tar）
  DEVIN_PREFIX=<dir>                     Linux tar 兜底前缀（默认 ~/.local/opt/devin-desktop）
  DEVIN_SYSTEM_INSTALLER=1               Windows 用系统级安装器
  DOWNLOAD_DIR=<dir>                     安装包目录（默认 ~/Downloads）
  KEEP_PACKAGE=1                         保留安装包
  AI_HUB_FORCE_REINSTALL=1               同 --force
  AI_HUB_NON_INTERACTIVE=1               非交互，已安装直接跳过

平台支持:
  macOS   官方 DMG（arm64 / x64）
  Linux   官方 apt / dnf 仓库（自动更新）或 tar.gz 用户态兜底（仅 x64，glibc >= 2.28）
  Windows 用户级或系统级 .exe 安装器（需 Git Bash / MSYS）

官方来源:
  下载页 https://windsurf.com/download
  文档   https://docs.devin.ai/desktop/install
  版本   https://docs.devin.ai/desktop/releases
EOF
}

# ---------------------------------------------------------------- 入口

main() {
    local action="${1:-install}" force="${AI_HUB_FORCE_REINSTALL:-0}"

    case "$action" in
        -h|--help) show_help; exit 0 ;;
        -v|--version|version)
            # 未安装时静默输出空，便于脚本解析；不打印误导性的版本占位
            if check_installed; then get_version; fi
            exit 0
            ;;
        --print-url)        print_default_url; exit 0 ;;
        --force|--reinstall) force=1; action="install" ;;
        status)
            if check_installed; then
                log_info "$APP_NAME 已安装（版本: $(get_version)）"; exit 0
            fi
            log_info "$APP_NAME 未安装"; exit 1
            ;;
        start)     do_start; exit $? ;;
        uninstall) do_uninstall; exit $? ;;
        install|update) : ;;
        *)
            log_error "未知参数: $action"
            show_help >&2
            exit 2
            ;;
    esac

    if [[ "$PLATFORM" == "unknown" ]]; then
        log_error "不支持的操作系统: $(uname -s)（支持 macOS / Linux / Windows-Git Bash）"
        exit 1
    fi

    # update 语义是「升级到最新」，即使已安装也要执行；install 才默认跳过
    if [[ "$action" == "install" ]] && check_installed && [[ "$force" != "1" ]]; then
        log_warn "$APP_NAME 已安装（版本: $(get_version)）"
        if [[ "${AI_HUB_NON_INTERACTIVE:-0}" == "1" || ! -t 0 || ! -r /dev/tty ]]; then
            log_info "已安装，默认跳过；如需重装请设置 AI_HUB_FORCE_REINSTALL=1 或传 --force"
            exit 0
        fi
        local answer=""
        printf '是否重新安装? (y/N): ' > /dev/tty
        IFS= read -r answer < /dev/tty || answer=""
        if [[ ! "$answer" =~ ^[Yy]$ ]]; then
            log_info "已跳过"; exit 0
        fi
        log_info "确认重装 $APP_NAME"
    fi

    do_install
}

main "$@"
