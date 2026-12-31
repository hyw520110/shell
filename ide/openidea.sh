#!/bin/bash
# OpenIDEA 一键安装/更新/卸载脚本（macOS / Linux）
# 官方: https://github.com/l0ng-ai/openidea (Apache 2.0)
# OpenIDEA 是 Rust 核心 + Tauri 的 IntelliJ IDEA 风格原生 IDE（非 JetBrains 官方）
#
# 用法:
#   ./openidea.sh              安装/更新到最新版
#   ./openidea.sh install      安装/更新到最新版
#   ./openidea.sh update       更新到最新版
#   ./openidea.sh status        查看安装状态与版本
#   ./openidea.sh uninstall     卸载
#   ./openidea.sh --print-url    打印最新版下载 URL
#   ./openidea.sh --version 0.1.50   安装指定版本
#   ./openidea.sh --format deb   指定安装包格式（macOS: dmg；Linux: deb|rpm|appimage）
#
# openidea-server（手机端/SSH 远程后端，独立于桌面 IDE）:
#   ./openidea.sh server install [ver]    安装/更新 server 到 ~/.local/bin
#   ./openidea.sh server status           查看 server 安装与运行状态
#   ./openidea.sh server pair             配对手机（显示配对码）
#   ./openidea.sh server devices list     查看/管理已授权设备
#   ./openidea.sh server serve            前台启动服务（P2P / SSH 接入）
#   ./openidea.sh server web [--web-dir D] 以 Web 模式启动（需自备前端 dist）
#   ./openidea.sh server service          安装 systemd 用户服务（开机自启，仅 Linux）
#   ./openidea.sh server service-remove   移除用户服务
#   ./openidea.sh server uninstall        卸载 server
#
# 环境变量:
#   DOWNLOAD_DIR    下载目录 (默认 ~/Downloads)
#   KEEP_PACKAGE    1=安装成功后保留安装包 (默认 0=删除)
#   FORMAT          安装包格式 auto|dmg|deb|rpm|appimage（默认 auto：macOS 用 dmg，
#                   Linux 有 apt 用 deb、有 rpm 用 rpm、否则用 AppImage）
#   SERVER_BIN_DIR  openidea-server 安装目录 (默认 ~/.local/bin)
#   OPENIDEA_HOST   server web 监听地址 (默认 127.0.0.1)
#   OPENIDEA_PORT   server web 监听端口 (默认 8080)
#   ADL             adl 可执行文件路径（默认自动查找 PATH 与仓库 network/tools/adl）

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OS="$(uname -s)"
# 公共安装函数（内联，自包含）
log_info()  { echo "[INFO]  $*" >&2; }
log_warn()  { echo "[WARN]  $*" >&2; }
log_error() { echo "[ERROR] $*" >&2; }
log_ok()    { echo "[INFO]  $*" >&2; }

# 平台校验：仅支持 macOS 与 Linux；Windows 请用官方 setup.exe / msi / portable.zip
require_supported_os() {
    case "$OS" in
        Darwin|Linux) return 0 ;;
    esac
    log_error "当前系统 $OS 不支持：openidea.sh 仅适用于 macOS 与 Linux"
    log_info "Windows 请使用官方 OpenIDEA_<版本>_x64-setup.exe 或 portable.zip"
    return 1
}

# 检测 adl（优先）
# 查找顺序: $ADL > PATH > 仓库内 network/tools/adl
find_adl() {
    local candidates=() c
    [[ -n "${ADL:-}" ]] && candidates+=("$ADL")
    c=$(command -v adl 2>/dev/null) && candidates+=("$c")

    local script_dir
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
    [[ -n "$script_dir" ]] && candidates+=("$script_dir/../network/tools/adl")
    candidates+=("$HOME/work/shell/network/tools/adl")

    for c in "${candidates[@]}"; do
        [[ -n "$c" && -x "$c" ]] || continue
        if "$c" --help >/dev/null 2>&1; then
            printf '%s\n' "$c"
            return 0
        fi
    done
    return 1
}

# 远端文件大小（跟随重定向；取不到返回空）
remote_size() {
    curl -fsIL --connect-timeout 10 --max-time 30 -A "ai-hub-installer/1.0" "$1" 2>/dev/null \
        | tr -d '\r' \
        | awk 'tolower($1)=="content-length:" && $2 ~ /^[0-9]+$/ { v=$2 } END { if (v != "") print v }'
}

file_size() { wc -c < "$1" 2>/dev/null | tr -d ' '; }

human_size() {
    awk -v b="${1:-0}" 'BEGIN {
        u[1]="B"; u[2]="KiB"; u[3]="MiB"; u[4]="GiB"; u[5]="TiB"; i=1;
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (i == 1) printf "%.0f %s", b, u[i]; else printf "%.1f %s", b, u[i]
    }'
}

# 安装包状态: missing | partial | complete | invalid
# partial = 已下载但未下完（有 .aria2 断点），不可删除，交给下载器续传
package_state() {
    local file="$1" url="${2:-}" size expected
    [[ -e "$file" ]] || { echo missing; return 0; }
    [[ -f "$file" ]] || { echo invalid; return 0; }

    size=$(file_size "$file"); size="${size:-0}"
    [[ "$size" -gt 0 ]] || { echo partial; return 0; }

    expected=""
    [[ -n "$url" ]] && expected=$(remote_size "$url")
    if [[ "$expected" =~ ^[0-9]+$ && "$expected" -gt 0 ]]; then
        if   [[ "$size" -eq "$expected" ]]; then echo complete
        elif [[ "$size" -lt "$expected" ]]; then echo partial
        else echo invalid
        fi
        return 0
    fi

    # 远端大小取不到时只做格式启发，无法断言是否下完
    if head -c 512 "$file" 2>/dev/null | tr -d '\0' | LC_ALL=C grep -qiE '<html|<!doctype|<\?xml'; then
        echo invalid
        return 0
    fi
    echo complete
}

# 下载文件（adl 优先；断点文件保留交给下载器续传，不预先删除）
download_file() {
    local url="$1" target_dir="$2" filename="$3"
    local target_file="$target_dir/$filename"
    mkdir -p "$target_dir"

    [[ "$(package_state "$target_file" "$url")" == "complete" ]] && return 0

    local adl_cmd state
    if adl_cmd=$(find_adl); then
        "$adl_cmd" "$url" "$target_dir" "$filename" || log_warn "adl 下载未成功，改用 curl 续传"
        state=$(package_state "$target_file" "$url")
        [[ "$state" == "complete" ]] && return 0
        [[ "$state" == "invalid" ]] && return 1
        log_warn "adl 结束后仍未下载完整（$state），改用 curl 续传"
    else
        log_warn "未找到可用的 adl，改用 curl 下载"
    fi

    local resume=0
    local curl_args=(-fL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 0)
    if [[ -s "$target_file" ]]; then
        curl_args+=(-C -)
        resume=1
    fi
    if ! curl "${curl_args[@]}" -o "$target_file" "$url"; then
        if [[ "$resume" == "1" ]]; then
            log_warn "服务器不支持断点续传，改为整包下载: $filename"
            rm -f "$target_file" "$target_file.aria2" 2>/dev/null || true
            curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 0 \
                -o "$target_file" "$url" || return 1
        else
            return 1
        fi
    fi
    [[ "$(package_state "$target_file" "$url")" == "complete" ]] \
        || { log_error "下载后校验失败: $filename"; return 1; }
    return 0
}

# ---------- 提权 ----------
# 桌面会话优先 pkexec（图形授权框），非 root 且无 pkexec 时退回 sudo
run_privileged() {
    if [[ "$(id -u)" -eq 0 ]]; then
        DEBIAN_FRONTEND=noninteractive "$@"
        return $?
    fi
    local pk sudo_cmd
    pk=$(command -v pkexec 2>/dev/null)
    if [[ -n "$pk" ]]; then
        log_info "需要管理员权限，正在请求系统授权（pkexec）..."
        "$pk" env DEBIAN_FRONTEND=noninteractive \
            PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" "$@"
        return $?
    fi
    sudo_cmd=$(command -v sudo 2>/dev/null)
    if [[ -n "$sudo_cmd" ]]; then
        log_info "需要管理员权限，正在请求系统授权（sudo）..."
        "$sudo_cmd" env DEBIAN_FRONTEND=noninteractive "$@"
        return $?
    fi
    log_error "需要管理员权限，但未找到 pkexec/sudo，请手动执行安装命令"
    return 1
}

# ---------- macOS ----------
# 挂载 DMG 并返回卷路径
mount_dmg() {
    local dmg_path="$1"
    local mount_output
    # -noverify: 跳过校验和（大 dmg 校验慢易超时，WPS 教训）；检测挂载失败
    mount_output=$(hdiutil attach "$dmg_path" -nobrowse -readonly -noverify 2>/dev/null)
    [[ -n "$mount_output" ]] || { log_error "hdiutil attach 失败: $dmg_path"; return 1; }
    printf '%s\n' "$mount_output" | grep -o "/Volumes/.*" | tail -1
}

# 安全复制 .app 到 /Applications（带空值保护 + 精确匹配删除旧版）
# install_app_from_path <源app路径> <应用名>
install_app_from_path() {
    local src_app="$1" app_name="$2"
    [[ -n "$app_name" ]] || { log_error "应用名为空，拒绝安装"; return 1; }
    [[ "$app_name" == *.app ]] || app_name="$app_name.app"
    # 空值保护：禁止删除空/根/Applications 本身
    local target="/Applications/$app_name"
    [[ "$target" == "/Applications/"* ]] && [[ "$target" != "/Applications/" ]] || { log_error "非法目标路径: $target"; return 1; }
    if [[ -d "$target" ]]; then
        log_info "替换旧版本: $target"
        rm -rf "$target" 2>/dev/null || { log_warn "无法删除旧版（可能权限），尝试 sudo"; sudo rm -rf "$target" 2>/dev/null || true; }
    fi
    cp -R "$src_app" /Applications/ 2>/dev/null || sudo cp -R "$src_app" /Applications/
    [[ -d "$target" ]] || { log_error "复制失败: $target 不存在"; return 1; }
    return 0
}

# 从 DMG 安装 <dmg文件> <应用名或通配>
install_from_dmg() {
    local dmg_path="$1" app_glob="$2"
    [[ -f "$dmg_path" ]] || { log_error "DMG 不存在: $dmg_path"; return 1; }
    local vol
    vol=$(mount_dmg "$dmg_path")
    [[ -n "$vol" && -d "$vol" ]] || { log_error "挂载失败: $dmg_path"; return 1; }
    local app_path
    app_path=$(find "$vol" -maxdepth 1 -iname "$app_glob" -type d 2>/dev/null | head -1)
    if [[ -z "$app_path" || ! -d "$app_path" ]]; then
        # 兜底：任意 .app
        app_path=$(find "$vol" -maxdepth 1 -iname "*.app" -type d 2>/dev/null | head -1)
    fi
    if [[ -z "$app_path" || ! -d "$app_path" ]]; then
        hdiutil detach "$vol" -force -quiet 2>/dev/null || true
        log_error "未在 DMG 内找到 .app ($app_glob)"; return 1
    fi
    local app_name
    app_name=$(basename "$app_path")
    install_app_from_path "$app_path" "$app_name"
    hdiutil detach "$vol" -force -quiet 2>/dev/null || true
}

# 从 zip 安装（解压后找 .app）<zip文件> <应用名或通配>
install_from_zip() {
    local zip_path="$1" app_glob="$2"
    [[ -f "$zip_path" ]] || { log_error "zip 不存在: $zip_path"; return 1; }
    local extract_dir
    extract_dir=$(mktemp -d /tmp/app-extract.XXXXXX) || { log_error "mktemp 失败"; return 1; }
    unzip -q -o "$zip_path" -d "$extract_dir" 2>/dev/null || { log_error "解压失败: $zip_path"; rm -rf "$extract_dir"; return 1; }
    local app_path
    app_path=$(find "$extract_dir" -maxdepth 2 -iname "$app_glob" -type d 2>/dev/null | head -1)
    if [[ -z "$app_path" || ! -d "$app_path" ]]; then
        app_path=$(find "$extract_dir" -maxdepth 2 -iname "*.app" -type d 2>/dev/null | head -1)
    fi
    if [[ -z "$app_path" || ! -d "$app_path" ]]; then
        log_error "未在 zip 内找到 .app ($app_glob)"; rm -rf "$extract_dir"; return 1
    fi
    local app_name
    app_name=$(basename "$app_path")
    install_app_from_path "$app_path" "$app_name"
    rm -rf "$extract_dir" 2>/dev/null || true
}

# ---------- Linux ----------
# deb 包名（来源于包内 control: Package: open-idea）
DEB_PKG="open-idea"
RPM_PKG="open-idea"
APPIMAGE_HOME="$HOME/Applications"
APPIMAGE_DEST="$APPIMAGE_HOME/OpenIDEA.AppImage"
STATE_DIR="$HOME/.local/share/openidea"

verify_openidea_bin() {
    hash -r 2>/dev/null || true
    command -v openidea >/dev/null 2>&1 && return 0
    [[ -x /usr/bin/openidea ]] && return 0
    log_error "安装后未找到 openidea 命令（可能安装未生效）"
    return 1
}

# 从 deb 安装（apt 优先，自动解决依赖；失败回退 dpkg）
install_from_deb() {
    local pkg="$1"
    [[ -f "$pkg" ]] || { log_error "deb 不存在: $pkg"; return 1; }
    local apt_cmd dpkg_cmd
    if apt_cmd=$(command -v apt-get 2>/dev/null); then
        log_info "安装 deb（apt 自动解决依赖）: $(basename "$pkg")"
        if run_privileged "$apt_cmd" install -y "$pkg"; then
            verify_openidea_bin && return 0
        fi
        log_warn "apt 安装未成功，改用 dpkg -i 重试"
    fi
    dpkg_cmd=$(command -v dpkg 2>/dev/null) || { log_error "未找到 dpkg，无法安装 deb"; return 1; }
    run_privileged "$dpkg_cmd" -i "$pkg" || {
        log_error "dpkg 安装失败（可能缺少依赖，可执行 sudo apt-get -f install 修复）"
        return 1
    }
    verify_openidea_bin
}

# 从 rpm 安装（dnf/zypper 优先，自动解决依赖；否则 rpm -Uvh）
install_from_rpm() {
    local pkg="$1"
    [[ -f "$pkg" ]] || { log_error "rpm 不存在: $pkg"; return 1; }
    local dnf_cmd zypper_cmd rpm_cmd
    if dnf_cmd=$(command -v dnf 2>/dev/null); then
        log_info "安装 rpm（dnf 自动解决依赖）: $(basename "$pkg")"
        run_privileged "$dnf_cmd" install -y "$pkg" && { verify_openidea_bin && return 0; }
        log_warn "dnf 安装未成功，改用 rpm -Uvh 重试"
    elif zypper_cmd=$(command -v zypper 2>/dev/null); then
        log_info "安装 rpm（zypper）: $(basename "$pkg")"
        run_privileged "$zypper_cmd" --non-interactive install --allow-unsigned-rpm "$pkg" \
            && { verify_openidea_bin && return 0; }
        log_warn "zypper 安装未成功，改用 rpm -Uvh 重试"
    fi
    rpm_cmd=$(command -v rpm 2>/dev/null) || { log_error "未找到 rpm，无法安装 rpm 包"; return 1; }
    run_privileged "$rpm_cmd" -Uvh --replacepkgs "$pkg" || {
        log_error "rpm 安装失败（可能缺少依赖）"
        return 1
    }
    verify_openidea_bin
}

# 安装 AppImage（免 root，放到 ~/Applications 并建立命令与菜单入口）
# $1=AppImage 路径 $2=版本号
install_from_appimage() {
    local pkg="$1" ver="${2:-}"
    [[ -f "$pkg" ]] || { log_error "AppImage 不存在: $pkg"; return 1; }
    mkdir -p "$APPIMAGE_HOME" "$HOME/.local/bin" \
             "$HOME/.local/share/applications" "$STATE_DIR" || {
        log_error "创建安装目录失败"; return 1; }
    install -m 755 "$pkg" "$APPIMAGE_DEST" || { log_error "复制 AppImage 失败: $APPIMAGE_DEST"; return 1; }
    ln -sfn "$APPIMAGE_DEST" "$HOME/.local/bin/openidea"

    cat > "$HOME/.local/share/applications/openidea.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=OpenIDEA
Comment=An open-source IDE inspired by IntelliJ IDEA
Exec="$APPIMAGE_DEST" %F
Icon=openidea
Terminal=false
Categories=Development;IDE;
StartupWMClass=OpenIDEA
EOF

    [[ -n "$ver" ]] && printf '%s\n' "$ver" > "$STATE_DIR/version"

    # 图标：从 AppImage 内提取 .DirIcon（失败不影响使用）
    local icon_dir="$HOME/.local/share/icons/hicolor/256x256/apps" tmpd
    mkdir -p "$icon_dir"
    tmpd=$(mktemp -d 2>/dev/null) || tmpd=""
    if [[ -n "$tmpd" ]]; then
        ( cd "$tmpd" && "$APPIMAGE_DEST" --appimage-extract .DirIcon >/dev/null 2>&1 ) || true
        [[ -f "$tmpd/squashfs-root/.DirIcon" ]] \
            && cp -f "$tmpd/squashfs-root/.DirIcon" "$icon_dir/openidea.png" 2>/dev/null || true
        rm -rf "$tmpd" 2>/dev/null || true
    fi
    [[ -x "$APPIMAGE_DEST" ]] || { log_error "AppImage 不可执行: $APPIMAGE_DEST"; return 1; }
    return 0
}

# 主入口：install_app <名称> <URL> <包类型dmg|zip|deb|rpm|appimage> [app_glob] [版本]
install_app() {
    local name="$1" url="$2" pkg_type="$3" app_glob="${4:-*.app}" ver="${5:-}"
    local download_dir="${DOWNLOAD_DIR:-$HOME/Downloads}"
    local filename
    filename=$(basename "$url")
    filename="${filename%%\?*}"  # 去掉 query string
    local pkg_path="$download_dir/$filename"

    local state have total
    state=$(package_state "$pkg_path" "$url")
    case "$state" in
        complete)
            log_info "安装包已完整，跳过下载: $filename（$(human_size "$(file_size "$pkg_path")")）"
            ;;
        partial)
            have=$(file_size "$pkg_path"); have="${have:-0}"
            total=$(remote_size "$url")
            if [[ "$total" =~ ^[0-9]+$ && "$total" -gt 0 ]]; then
                log_info "发现未下载完的安装包: $filename（已下载 $(human_size "$have") / $(human_size "$total")，继续断点续传）"
            else
                log_info "发现未下载完的安装包: $filename（已下载 $(human_size "$have")，继续断点续传）"
            fi
            download_file "$url" "$download_dir" "$filename" || { log_error "下载失败: $name"; return 1; }
            ;;
        invalid)
            log_warn "安装包内容异常（疑似错误页或已损坏），清空后重新下载: $filename"
            rm -f "$pkg_path" "$pkg_path.aria2" 2>/dev/null || true
            download_file "$url" "$download_dir" "$filename" || { log_error "下载失败: $name"; return 1; }
            ;;
        *)
            log_info "开始下载: $name（$filename）"
            download_file "$url" "$download_dir" "$filename" || { log_error "下载失败: $name"; return 1; }
            ;;
    esac

    case "$pkg_type" in
        dmg)
            [[ "$OS" == "Darwin" ]] || { log_error "dmg 安装包仅适用于 macOS"; return 1; }
            install_from_dmg "$pkg_path" "$app_glob" || return 1 ;;
        zip)
            install_from_zip "$pkg_path" "$app_glob" || return 1 ;;
        deb)
            install_from_deb "$pkg_path" || return 1 ;;
        rpm)
            install_from_rpm "$pkg_path" || return 1 ;;
        appimage)
            install_from_appimage "$pkg_path" "$ver" || return 1 ;;
        *)
            log_error "不支持的包类型: $pkg_type"; return 1 ;;
    esac

    # 安装成功后清理安装包
    if [[ "${KEEP_PACKAGE:-0}" != "1" ]]; then
        rm -f "$pkg_path" 2>/dev/null || true
        log_info "已清理安装包: $filename"
    fi
    log_ok "$name 安装完成"
    return 0
}
# 公共安装函数结束


APP_NAME="OpenIDEA"
APP_GLOB="OpenIDEA.app"
TARGET="/Applications/OpenIDEA.app"
REPO="l0ng-ai/openidea"

DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"

# 选择安装包格式：auto 时按平台与包管理器决定
detect_format() {
    local fmt="${FORMAT:-auto}"
    case "$fmt" in
        auto|"")
            case "$OS" in
                Darwin) echo dmg ;;
                Linux)
                    if command -v dpkg >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
                        echo deb
                    elif command -v rpm >/dev/null 2>&1; then
                        echo rpm
                    else
                        echo appimage
                    fi
                    ;;
                *) echo "" ;;
            esac
            ;;
        dmg|deb|rpm|appimage) echo "$fmt" ;;
        *) log_error "不支持的格式: $fmt（可选 auto|dmg|deb|rpm|appimage）" >&2; echo "" ;;
    esac
}

# 按系统架构 + 包格式选资产架构名（GitHub release 命名规则）
# dmg: x64/aarch64 | deb: amd64/arm64 | rpm: x86_64/aarch64 | AppImage: amd64/aarch64
detect_asset_arch() {
    local fmt="$1"
    case "$(uname -m)" in
        x86_64|amd64)
            case "$fmt" in
                dmg)       echo "x64" ;;
                rpm)       echo "x86_64" ;;
                *)         echo "amd64" ;;
            esac
            ;;
        arm64|aarch64)
            case "$fmt" in
                deb)       echo "arm64" ;;
                dmg|rpm|appimage) echo "aarch64" ;;
                *)         echo "aarch64" ;;
            esac
            ;;
        *) echo "" ;;
    esac
}

# 从 GitHub release 资产里取指定版本、平台、架构的下载 URL
# $1=版本号(可省 v) $2=格式 $3=资产架构
asset_url() {
    local ver="$1" fmt="$2" arch="$3"
    ver="${ver#v}"
    local api="https://api.github.com/repos/$REPO/releases/tags/v$ver"
    local json
    json=$(curl -fsSL --max-time 25 -A "ai-hub-installer/1.0" "$api" 2>/dev/null) || return 1
    [[ -n "$json" ]] || return 1
    printf '%s' "$json" | python3 -c '
import json, sys, re
payload = json.load(sys.stdin)
ver = sys.argv[1].lstrip("v")
fmt = sys.argv[2]
arch = sys.argv[3]

if fmt == "dmg":
    want = "OpenIDEA_%s_%s.dmg" % (ver, arch)
elif fmt == "deb":
    want = "OpenIDEA_%s_%s.deb" % (ver, arch)
elif fmt == "appimage":
    want = "OpenIDEA_%s_%s.AppImage" % (ver, arch)
elif fmt == "rpm":
    want = "OpenIDEA-%s-1.%s.rpm" % (ver, arch)
else:
    sys.exit(2)

assets = {a["name"]: a["browser_download_url"] for a in payload.get("assets", [])}
if want in assets:
    print(assets[want])
    sys.exit(0)

# 模糊回退：同版本、同架构、同格式的资产（容忍命名细节变化）
pat = re.compile(r"(^|[_-])%s([_.-]|$)" % re.escape(arch))
for name, url in assets.items():
    low = name.lower()
    if ver not in name or not pat.search(name):
        continue
    if fmt == "rpm" and low.endswith(".rpm"):
        print(url); sys.exit(0)
    if fmt == "deb" and low.endswith(".deb"):
        print(url); sys.exit(0)
    if fmt == "appimage" and low.endswith(".appimage"):
        print(url); sys.exit(0)
    if fmt == "dmg" and low.endswith(".dmg"):
        print(url); sys.exit(0)
sys.exit(3)
' "$ver" "$fmt" "$arch"
}

# 取最新版号 (releases/latest)
latest_version() {
    local json
    json=$(curl -fsSL --max-time 25 -A "ai-hub-installer/1.0" \
        "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null) || return 1
    [[ -n "$json" ]] || return 1
    printf '%s' "$json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"].lstrip("v"))'
}

resolve_url() {
    local ver="${1:-}" fmt arch
    fmt=$(detect_format)
    [[ -n "$fmt" ]] || return 1
    require_supported_os || return 1
    case "$OS:$fmt" in
        Darwin:deb|Darwin:rpm|Darwin:appimage)
            log_error "macOS 仅支持 dmg 安装包（当前格式: $fmt）"; return 1 ;;
        Linux:dmg)
            log_error "Linux 不支持 dmg，请用 --format deb|rpm|appimage"; return 1 ;;
    esac
    arch=$(detect_asset_arch "$fmt")
    [[ -n "$arch" ]] || { log_error "不支持的系统架构: $(uname -m)"; return 1; }
    [[ -n "$ver" ]] || { ver=$(latest_version) || { log_error "无法获取 OpenIDEA 最新版本号"; return 1; }; }
    log_info "目标版本: $ver ($fmt / $arch)"
    asset_url "$ver" "$fmt" "$arch"
}

# ---------- openidea-server（无头远程后端，供手机端 / SSH 连接本机） ----------
# 与桌面 IDE 分开发布：openidea-server-<os>-<arch>.gz，解压得到单文件二进制
SERVER_BIN_DIR="${SERVER_BIN_DIR:-$HOME/.local/bin}"
SERVER_SERVICE="openidea-server.service"

server_platform() {
    case "$OS" in
        Darwin) echo macos ;;
        Linux)  echo linux ;;
        *)      echo "" ;;
    esac
}

# server 资产架构命名：x86_64 / aarch64
server_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  echo "x86_64" ;;
        arm64|aarch64) echo "aarch64" ;;
        *)             echo "" ;;
    esac
}

# 从 release 资产里取 server 压缩包 URL
# $1=版本号(可省 v) $2=平台(linux|macos) $3=架构(x86_64|aarch64)
server_asset_url() {
    local ver="$1" plat="$2" arch="$3"
    ver="${ver#v}"
    local api="https://api.github.com/repos/$REPO/releases/tags/v$ver"
    local json
    json=$(curl -fsSL --max-time 25 -A "ai-hub-installer/1.0" "$api" 2>/dev/null) || return 1
    [[ -n "$json" ]] || return 1
    printf '%s' "$json" | python3 -c '
import json, sys
payload = json.load(sys.stdin)
ver, plat, arch = sys.argv[1].lstrip("v"), sys.argv[2], sys.argv[3]
assets = {a["name"]: a["browser_download_url"] for a in payload.get("assets", [])}
want = "openidea-server-%s-%s.gz" % (plat, arch)
if want in assets:
    print(assets[want]); sys.exit(0)
# 模糊回退：同平台同架构的 server 压缩包（容忍命名细节变化）
for name, url in assets.items():
    low = name.lower()
    if not low.startswith("openidea-server-") or not low.endswith(".gz"):
        continue
    if plat in low and arch in low:
        print(url); sys.exit(0)
sys.exit(3)
' "$ver" "$plat" "$arch"
}

# sha256 工具跨平台（Linux: sha256sum / macOS: shasum）
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" 2>/dev/null | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
    fi
}

# 校验 sha256：$1=文件 $2=.sha256 文件（首列 64 位十六进制）
verify_sha256() {
    local file="$1" sha_file="$2" expected actual
    [[ -s "$sha_file" ]] || { log_warn "无 sha256 校验文件，跳过校验"; return 0; }
    expected=$(awk 'NR==1 {print $1}' "$sha_file" 2>/dev/null | tr 'A-F' 'a-f')
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        log_warn "sha256 文件格式异常，跳过校验: $(basename "$sha_file")"
        return 0
    fi
    actual=$(sha256_of "$file")
    [[ -n "$actual" ]] || { log_warn "本机缺少 sha256 工具，跳过校验"; return 0; }
    if [[ "$actual" != "$expected" ]]; then
        log_error "sha256 校验失败: $(basename "$file")（期望 $expected，实际 $actual）"
        return 1
    fi
    log_info "sha256 校验通过"
}

server_bin_path() {
    local p
    p=$(command -v openidea-server 2>/dev/null || true)
    [[ -n "$p" ]] && { printf '%s\n' "$p"; return 0; }
    [[ -x "$SERVER_BIN_DIR/openidea-server" ]] && { printf '%s\n' "$SERVER_BIN_DIR/openidea-server"; return 0; }
    return 1
}

server_version_text() {
    local bin="$1" out=""
    [[ -x "$bin" ]] || return 1
    out=$("$bin" --version 2>/dev/null | head -1) || true
    [[ -n "$out" ]] || out=$("$bin" --help 2>/dev/null | head -1) || true
    printf '%s\n' "$out"
}

server_in_path() {
    case ":$PATH:" in
        *":$(dirname "$SERVER_BIN_DIR")/bin:"*|*":$SERVER_BIN_DIR:"*) return 0 ;;
        *) return 1 ;;
    esac
}

install_server() {
    require_supported_os || return 1
    local ver="${1:-}" plat arch url gz_name gz_path sha_name sha_path existing
    plat=$(server_platform)
    arch=$(server_arch)
    [[ -n "$plat" && -n "$arch" ]] || { log_error "不支持的系统/架构: $OS $(uname -m)"; return 1; }
    [[ -n "$ver" ]] || { ver=$(latest_version) || { log_error "无法获取最新版本号"; return 1; }; }
    log_info "openidea-server 目标版本: $ver（$plat / $arch）"

    # 已装同版本则直接返回
    if existing=$(server_bin_path); then
        local cur
        cur=$(server_version_text "$existing")
        if [[ -n "$cur" && "$cur" == *"$ver"* ]]; then
            log_info "openidea-server 已是 $ver，跳过安装: $existing"
            return 0
        fi
    fi

    url=$(server_asset_url "$ver" "$plat" "$arch") || {
        log_error "未找到匹配的 server 包: v$ver $plat $arch"
        log_info "可在 https://github.com/$REPO/releases 手动查看可用资产"
        return 1
    }
    log_info "下载地址: $url"

    gz_name=$(basename "$url"); gz_name="${gz_name%%\?*}"
    gz_path="$DOWNLOAD_DIR/$gz_name"
    sha_name="$gz_name.sha256"
    sha_path="$DOWNLOAD_DIR/$sha_name"

    # 下载 + 校验；sha256 不匹配（镜像返回错误内容）时删包重下一次
    local attempt verified=0
    for attempt in 1 2; do
        download_file "$url" "$DOWNLOAD_DIR" "$gz_name" \
            || { log_error "下载失败: $gz_name"; return 1; }
        [[ -s "$sha_path" ]] || curl -fsSL --max-time 30 -A "ai-hub-installer/1.0" \
            -o "$sha_path" "$url.sha256" 2>/dev/null \
            || log_warn "下载 sha256 失败，跳过校验"
        if verify_sha256 "$gz_path" "$sha_path"; then
            verified=1; break
        fi
        log_warn "第 $attempt 次校验未通过，删除损坏文件后重试"
        rm -f "$gz_path" "$gz_path.aria2" "$sha_path" 2>/dev/null || true
    done
    [[ "$verified" == "1" ]] || {
        log_error "安装包校验连续失败，请检查网络/代理后重试"
        return 1
    }

    # 解压到同盘临时文件，成功后再原子替换，避免留下半截二进制
    local tmp
    tmp=$(mktemp "$DOWNLOAD_DIR/.openidea-server.XXXXXX") || { log_error "mktemp 失败"; return 1; }
    if ! gzip -dc "$gz_path" > "$tmp" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null || true
        log_error "解压失败: $gz_name"
        return 1
    fi
    chmod 755 "$tmp" 2>/dev/null || true

    local dst="$SERVER_BIN_DIR/openidea-server"
    if [[ -w "$SERVER_BIN_DIR" || ! -e "$SERVER_BIN_DIR" ]]; then
        mkdir -p "$SERVER_BIN_DIR" || { rm -f "$tmp"; log_error "创建目录失败: $SERVER_BIN_DIR"; return 1; }
        mv -f "$tmp" "$dst" || { rm -f "$tmp"; log_error "写入失败: $dst"; return 1; }
    else
        log_info "目标目录不可写，请求管理员权限: $SERVER_BIN_DIR"
        if ! run_privileged cp -f "$tmp" "$dst"; then
            rm -f "$tmp" 2>/dev/null || true; log_error "写入失败: $dst"; return 1
        fi
        run_privileged chmod 755 "$dst" 2>/dev/null || true
        rm -f "$tmp" 2>/dev/null || true
    fi
    hash -r 2>/dev/null || true

    if [[ "${KEEP_PACKAGE:-0}" != "1" ]]; then
        rm -f "$gz_path" "$sha_path" 2>/dev/null || true
    fi

    log_ok "openidea-server $ver 安装完成: $dst"
    if ! server_in_path; then
        log_warn "$SERVER_BIN_DIR 不在 PATH，SSH 远程连接会找不到该命令"
        log_info "请把下面一行加入 ~/.bashrc：export PATH=\"\$HOME/.local/bin:\$PATH\""
    fi
    log_info "下一步：$0 server pair（手机配对）或 $0 server service（开机自启）"
    return 0
}

server_status() {
    local bin cur
    if ! bin=$(server_bin_path); then
        echo "server 状态: 未安装"
        echo "  安装: $0 server install"
        return 0
    fi
    cur=$(server_version_text "$bin")
    echo "server 状态: 已安装"
    echo "  版本: ${cur:-未知}"
    echo "  路径: $bin"
    server_in_path || echo "  PATH: 未包含 $(dirname "$bin")（SSH 连接会找不到命令）"
    if pgrep -x openidea-server >/dev/null 2>&1; then
        echo "  进程: 运行中"
    else
        echo "  进程: 未运行"
    fi
    if [[ -d "$HOME/.openidea/run" ]]; then
        local sock
        sock=$(find "$HOME/.openidea/run" -maxdepth 1 -name '*.sock' 2>/dev/null | head -1)
        [[ -n "$sock" ]] && echo "  Socket: $sock"
    fi
    if command -v systemctl >/dev/null 2>&1; then
        local st
        st=$(systemctl --user is-active "$SERVER_SERVICE" 2>/dev/null || true)
        [[ -n "$st" ]] && echo "  用户服务: $st"
    fi
    return 0
}

server_run() {
    local bin
    bin=$(server_bin_path) || {
        log_error "未安装 openidea-server，先执行: $0 server install"; return 1; }
    log_info "执行: $bin $*"
    exec "$bin" "$@"
}

# Web 模式：浏览器 / 局域网通过 HTTP 访问，未显式指定 host/port 时补默认值
# 注意：release 的 server 包不含前端 dist，需 --web-dir 指定构建产物，否则会启动失败
server_web() {
    local bin has_host=0 has_port=0 has_webdir=0 a
    bin=$(server_bin_path) || {
        log_error "未安装 openidea-server，先执行: $0 server install"; return 1; }
    for a in "$@"; do
        case "$a" in
            --host)    has_host=1 ;;
            --port)    has_port=1 ;;
            --web-dir) has_webdir=1 ;;
        esac
    done
    if [[ "$has_webdir" == "0" ]]; then
        local cand=""
        for cand in "$PWD/dist" "$(dirname "${BASH_SOURCE[0]}")/../dist" "$HOME/.openidea/web"; do
            [[ -d "$cand" ]] && { has_webdir=1; break; }
        done
        if [[ "$has_webdir" == "1" ]]; then
            set -- "$@" --web-dir "$cand"
        else
            log_error "Web 模式需要前端 dist 目录，发布包内不含"
            log_info "请用 --web-dir <目录> 指定已构建的前端，或改用: $0 server serve（P2P/SSH 接入）"
            return 1
        fi
    fi
    local args=(--web)
    [[ "$has_host" == "1" ]] || args+=(--host "${OPENIDEA_HOST:-127.0.0.1}")
    [[ "$has_port" == "1" ]] || args+=(--port "${OPENIDEA_PORT:-8080}")
    args+=("$@")
    log_info "Web 模式启动（访问 token 见启动日志，或用 --token 指定）"
    exec "$bin" "${args[@]}"
}

server_print_url() {
    local ver="${1:-}" plat arch
    plat=$(server_platform); arch=$(server_arch)
    [[ -n "$plat" && -n "$arch" ]] || { log_error "不支持的系统/架构"; return 1; }
    [[ -n "$ver" ]] || { ver=$(latest_version) || { log_error "无法获取最新版本号"; return 1; }; }
    server_asset_url "$ver" "$plat" "$arch"
}

# 安装 systemd 用户服务（仅 Linux；macOS 用 launchd，未提供）
server_service_install() {
    [[ "$OS" == "Linux" ]] || { log_error "仅 Linux 支持 systemd 用户服务"; return 1; }
    command -v systemctl >/dev/null 2>&1 || { log_error "未找到 systemctl"; return 1; }
    systemctl --user show-environment >/dev/null 2>&1 || {
        log_error "systemd --user 不可用（无用户会话总线），请在桌面会话内执行"; return 1; }

    local bin unit_dir unit
    bin=$(server_bin_path) || { log_error "未安装 openidea-server，先执行: $0 server install"; return 1; }
    unit_dir="$HOME/.config/systemd/user"
    unit="$unit_dir/$SERVER_SERVICE"
    mkdir -p "$unit_dir" || { log_error "创建目录失败: $unit_dir"; return 1; }

    cat > "$unit" <<EOF
[Unit]
Description=OpenIDEA Server (remote backend)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$bin --serve
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
EOF

    systemctl --user daemon-reload || { log_error "daemon-reload 失败"; return 1; }
    systemctl --user enable --now "$SERVER_SERVICE" || {
        log_error "服务启动失败，查看日志: journalctl --user -u $SERVER_SERVICE -n 50"; return 1; }
    log_ok "已启用用户服务: $SERVER_SERVICE（开机自启）"
    log_info "查看状态: systemctl --user status $SERVER_SERVICE"
    log_info "查看日志: journalctl --user -u $SERVER_SERVICE -f"
    return 0
}

server_service_remove() {
    local unit="$HOME/.config/systemd/user/$SERVER_SERVICE"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user disable --now "$SERVER_SERVICE" 2>/dev/null || true
    fi
    rm -f "$unit" 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user daemon-reload 2>/dev/null || true
    fi
    return 0
}

server_uninstall() {
    server_service_remove
    local bin
    if ! bin=$(server_bin_path); then
        log_info "openidea-server 未安装"
        return 0
    fi
    if ! rm -f "$bin" 2>/dev/null; then
        run_privileged rm -f "$bin" || { log_error "删除失败: $bin"; return 1; }
    fi
    hash -r 2>/dev/null || true
    log_ok "已卸载 openidea-server: $bin"
    log_info "配对记录等用户数据保留在 ~/.config/openidea / ~/.local/share/openidea（如存在），如需彻底清理请手动删除"
    return 0
}

server_dispatch() {
    local sub="${1:-install}"
    shift || true
    case "$sub" in
        install|update|"")  install_server "${1:-}" ;;
        status|--status)    server_status ;;
        serve)              server_run --serve "$@" ;;
        web)                server_web "$@" ;;
        pair)               server_run pair "$@" ;;
        devices)            server_run devices "$@" ;;
        service)            server_service_install ;;
        service-remove)     server_service_remove; log_ok "已移除用户服务 $SERVER_SERVICE" ;;
        uninstall)          server_uninstall ;;
        url|--url)          server_print_url "${1:-}" ;;
        *)
            log_error "未知 server 子命令: $sub"
            log_info "支持: install [ver] | status | url [ver] | pair | devices | serve | service | service-remove | uninstall"
            return 1 ;;
    esac
}

# 安全卸载 macOS: 变量非空 + 必须是 /Applications 下的 OpenIDEA.app
safe_rm_app() {
    local target="$1"
    [[ -n "$target" ]] || { log_error "目标路径为空，拒绝删除"; return 1; }
    [[ "$target" == "/Applications/"* ]] || { log_error "非法目标路径: $target"; return 1; }
    [[ "$(basename "$target")" == "OpenIDEA.app" ]] || { log_error "非预期 app 名: $target"; return 1; }
    rm -rf "$target" 2>/dev/null || sudo rm -rf "$target" 2>/dev/null || {
        log_error "删除失败（可能无权限）: $target"; return 1; }
}

do_uninstall() {
    case "$OS" in
        Darwin)
            if [[ ! -d "$TARGET" ]]; then
                log_info "$APP_NAME 未安装"
                return 0
            fi
            safe_rm_app "$TARGET" || return 1
            log_ok "已卸载 $APP_NAME"
            ;;
        Linux)
            linux_uninstall
            ;;
        *)
            log_error "不支持的系统: $OS"; return 1 ;;
    esac
}

linux_pkg_installed_deb() {
    local st
    st=$(dpkg-query -W -f='${db:Status-Abbrev}' "$DEB_PKG" 2>/dev/null)
    [[ "$st" == "ii"* ]]
}

linux_pkg_installed_rpm() {
    command -v rpm >/dev/null 2>&1 || return 1
    rpm -q "$RPM_PKG" >/dev/null 2>&1
}

linux_appimage_installed() { [[ -x "$APPIMAGE_DEST" ]]; }

linux_status() {
    local found="" method="" ver="未知"
    if command -v dpkg-query >/dev/null 2>&1 && linux_pkg_installed_deb; then
        found=1; method="deb"
        ver=$(dpkg-query -W -f='${Version}' "$DEB_PKG" 2>/dev/null); ver="${ver:-未知}"
    elif linux_pkg_installed_rpm; then
        found=1; method="rpm"
        ver=$(rpm -q --qf '%{VERSION}' "$RPM_PKG" 2>/dev/null); ver="${ver:-未知}"
    elif linux_appimage_installed; then
        found=1; method="appimage"
        [[ -f "$STATE_DIR/version" ]] && ver=$(cat "$STATE_DIR/version" 2>/dev/null)
        ver="${ver:-未知}"
    fi

    if [[ -z "$found" ]]; then
        echo "安装状态: 未安装"
        return 0
    fi
    echo "安装状态: 已安装（$method）"
    echo "  版本: $ver"
    local bin
    bin=$(command -v openidea 2>/dev/null || true)
    echo "  路径: ${bin:-$APPIMAGE_DEST}"
    if pgrep -x openidea >/dev/null 2>&1 || pgrep -f "OpenIDEA.AppImage" >/dev/null 2>&1; then
        echo "  进程: 运行中"
    else
        echo "  进程: 未运行"
    fi
}

linux_uninstall() {
    if command -v dpkg-query >/dev/null 2>&1 && linux_pkg_installed_deb; then
        local apt_cmd
        if apt_cmd=$(command -v apt-get 2>/dev/null); then
            run_privileged "$apt_cmd" remove -y "$DEB_PKG" || {
                log_error "卸载失败: $DEB_PKG"; return 1; }
        else
            run_privileged dpkg -r "$DEB_PKG" || { log_error "卸载失败: $DEB_PKG"; return 1; }
        fi
        log_ok "已卸载 $APP_NAME（deb: $DEB_PKG）"
        return 0
    fi
    if linux_pkg_installed_rpm; then
        local dnf_cmd
        if dnf_cmd=$(command -v dnf 2>/dev/null); then
            run_privileged "$dnf_cmd" remove -y "$RPM_PKG" || { log_error "卸载失败: $RPM_PKG"; return 1; }
        else
            run_privileged rpm -e "$RPM_PKG" || { log_error "卸载失败: $RPM_PKG"; return 1; }
        fi
        log_ok "已卸载 $APP_NAME（rpm: $RPM_PKG）"
        return 0
    fi
    if linux_appimage_installed; then
        rm -f "$APPIMAGE_DEST" "$HOME/.local/bin/openidea" \
              "$HOME/.local/share/applications/openidea.desktop" 2>/dev/null || true
        rm -rf "$STATE_DIR" 2>/dev/null || true
        log_ok "已卸载 $APP_NAME（AppImage）"
        return 0
    fi
    log_info "$APP_NAME 未安装"
}

do_status() {
    case "$OS" in
        Darwin)
            if [[ -d "$TARGET" ]]; then
                echo "安装状态: 已安装"
                local ver
                ver=$(defaults read "$TARGET/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null)
                echo "  版本: ${ver:-未知}"
                if pgrep -f "$TARGET/Contents/MacOS/" >/dev/null 2>&1; then
                    echo "  进程: 运行中"
                else
                    echo "  进程: 未运行"
                fi
            else
                echo "安装状态: 未安装"
            fi
            ;;
        Linux)
            linux_status
            ;;
        *)
            log_error "不支持的系统: $OS"; return 1 ;;
    esac
}

launch_app() {
    local fmt="$1"
    case "$fmt" in
        dmg)
            log_info "启动 $APP_NAME..."
            open -a "$APP_NAME" 2>/dev/null || true
            ;;
        deb|rpm)
            log_info "启动 $APP_NAME..."
            if command -v openidea >/dev/null 2>&1; then
                setsid openidea >/dev/null 2>&1 &
            elif [[ -x /usr/bin/openidea ]]; then
                setsid /usr/bin/openidea >/dev/null 2>&1 &
            fi
            ;;
        appimage)
            log_info "启动 $APP_NAME..."
            if [[ -x "$APPIMAGE_DEST" ]]; then
                setsid "$APPIMAGE_DEST" >/dev/null 2>&1 &
            fi
            ;;
    esac
}

install_latest() {
    require_supported_os || return 1
    local ver="${1:-}" fmt arch url
    fmt=$(detect_format)
    [[ -n "$fmt" ]] || return 1

    case "$OS:$fmt" in
        Darwin:deb|Darwin:rpm|Darwin:appimage)
            log_error "macOS 仅支持 dmg 安装包（当前格式: $fmt）"; return 1 ;;
        Linux:dmg)
            log_error "Linux 不支持 dmg，请用 --format deb|rpm|appimage"; return 1 ;;
    esac

    arch=$(detect_asset_arch "$fmt")
    [[ -n "$arch" ]] || { log_error "不支持的系统架构: $(uname -m)"; return 1; }
    [[ -n "$ver" ]] || { ver=$(latest_version) || { log_error "无法获取 OpenIDEA 最新版本号"; return 1; }; }
    log_info "目标版本: $ver（$fmt / $arch）"

    url=$(asset_url "$ver" "$fmt" "$arch") || {
        log_error "未找到匹配的安装包: v$ver $fmt $arch"
        log_info "可在 https://github.com/$REPO/releases 手动查看可用资产"
        return 1
    }
    log_info "下载地址: $url"

    # install_app 负责下载 (adl 优先) + 平台安装 + 装后删包
    install_app "$APP_NAME" "$url" "$fmt" "$APP_GLOB" "$ver" || return 1

    launch_app "$fmt"
}

# 子命令分发
if [[ "${1:-}" == "--format" ]]; then
    FORMAT="${2:-}"
    [[ -n "$FORMAT" ]] || { log_error "--format 需要参数: auto|dmg|deb|rpm|appimage"; exit 1; }
    shift 2
fi

cmd="${1:-install}"
case "$cmd" in
    status|--status)            do_status; exit $? ;;
    uninstall|--uninstall)      do_uninstall; exit $? ;;
    server|--server)            server_dispatch "${@:2}"; exit $? ;;
    --print-url)               resolve_url "${2:-}"; exit $? ;;
    --version)                 shift; install_latest "${1:-}"; exit $? ;;
    install|update|update-all)  install_latest; exit $? ;;
    -h|--help|help)
        sed -n '2,35p' "$0"; exit 0 ;;
    *)
        log_error "未知子命令: $cmd"
        log_info "支持: install/update/status/uninstall/server/--print-url/--version <ver>/--format <fmt>"
        exit 1 ;;
esac
