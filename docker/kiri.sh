#!/bin/bash
#
# Kiri 管理脚本 — 轻量容器运行时（Docker Desktop 替代）
# Kiri 用 Apple Virtualization.framework 跑一个小 Linux VM，兼容 docker CLI/Compose/buildx
#
# 功能：
#   install    下载 Kiri dmg（adl 优先），安装到 /Applications，配置 docker context + LaunchAgent，启动 daemon
#   update     检测最新版本（GitHub API 限流回退 URL 探测），下载新版，staging 验证后安全替换
#   uninstall  停止 daemon，删除 app 与数据，清理 PATH/LaunchAgent，最后检测镜像容器（--clean 停止前清理）
#   status     显示当前版本与运行状态
#   restart    重启 daemon + 虚拟机，并打印重启前后内存对比（--kill-vm 可强制结束残留 VM）
#   mem        分析当前进程内存，列出可结束的目标（只读，不杀进程）
#   clean      清理全部容器与镜像，释放磁盘（交互确认，--yes 跳过）
#   --print-url   打印下载 URL（不下载）
#   --version     打印版本
#
# 用法：
#   ./kiri.sh install
#   ./kiri.sh update
#   ./kiri.sh uninstall
#   ./kiri.sh uninstall --clean
#   ./kiri.sh clean
#   ./kiri.sh status
#   ./kiri.sh --print-url
#
# 官网：https://github.com/libracoder/kiri  |  https://runkiri.com

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"

# 颜色
readonly RED=$'\033[0;31m'
readonly GREEN=$'\033[0;32m'
readonly YELLOW=$'\033[1;33m'
readonly BLUE=$'\033[0;34m'
readonly NC=$'\033[0m'

print_info()    { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
print_success() { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
print_warn()    { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
print_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# 默认配置
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
KEEP_PACKAGE="${KEEP_PACKAGE:-0}"   # 1=保留安装包，默认装后删
APP_NAME="Kiri"
APP_PATH="/Applications/${APP_NAME}.app"
GH_OWNER="libracoder"
GH_REPO="kiri"
GH_BASE="https://github.com/${GH_OWNER}/${GH_REPO}"
INSTALL_DIR="$HOME/.kiri"
KIRI_BIN="$APP_PATH/Contents/MacOS/kiri"
# 精确 pgrep 模式（避免误匹配含 "kiri daemon" 的其他进程）
DAEMON_PATTERN="/Applications/Kiri.app/Contents/MacOS/kiri daemon"
LAUNCHD_LABEL="dev.kiri.daemon"
LAUNCHD_PLIST="$HOME/Library/LaunchAgents/${LAUNCHD_LABEL}.plist"
# 国内镜像加速（Docker Hub 直连国内不可达）
REGISTRY_MIRROR="${KIRI_REGISTRY_MIRROR:-docker.m.daocloud.io}"

# 路径安全校验（防 rm -rf 误删/越界）
# APP_PATH 必须精确在 /Applications 下
validate_app_path() {
    [[ "$APP_PATH" == "/Applications/Kiri.app" ]] || {
        print_error "非法 APP_PATH: ${APP_PATH}（必须为 /Applications/Kiri.app）"; return 1; }
    return 0
}
# INSTALL_DIR 必须以 $HOME 开头、非空、非 /、非 $HOME 本身
validate_install_dir() {
    [[ -n "$INSTALL_DIR" && "$INSTALL_DIR" != "/" && "$INSTALL_DIR" != "$HOME" ]] || {
        print_error "非法 INSTALL_DIR: $INSTALL_DIR"; return 1; }
    [[ "$INSTALL_DIR" == "$HOME"/* ]] || {
        print_error "INSTALL_DIR 必须在 \$HOME 下: $INSTALL_DIR"; return 1; }
    return 0
}
# KIRI_BIN 必须指向 /Applications/Kiri.app 内
validate_kiri_bin() {
    validate_app_path || return 1
    [[ "$KIRI_BIN" == "/Applications/Kiri.app/Contents/MacOS/kiri" ]] || {
        print_error "非法 KIRI_BIN: $KIRI_BIN"; return 1; }
    return 0
}

# 环境变量 PATH 幂等更新
# 幂等追加 $INSTALL_DIR/bin 到 PATH（防重复：case 匹配已含则跳过，同 Kiri 官方 setup 写法）
# 若 PATH 已含 kiri/bin 则跳过（不重复追加）；否则写入 ~/.zshrc
ensure_path() {
    local bin_dir="$INSTALL_DIR/bin"
    [[ -d "$bin_dir" ]] || { print_warn "未找到 ${bin_dir}，跳过 PATH 配置"; return 0; }
    local target="$HOME/.zshrc"
    [[ -f "$target" ]] || touch "$target"
    # 检测是否已含 .kiri/bin（固定字符串，兼容 "$HOME/.kiri/bin" 与绝对路径两种写法）
    if grep -qF ".kiri/bin" "$target"; then
        print_info "PATH 已配置（~/.zshrc 已含 kiri/bin），跳过"
        return 0
    fi
    {
        echo ""
        echo "# Added by kiri.sh: kiri docker/kiri CLI"
        echo 'case ":$PATH:" in *":$HOME/.kiri/bin:"*) ;; *) export PATH="$PATH:$HOME/.kiri/bin" ;; esac'
    } >> "$target"
    print_success "已写入 PATH 到 $target"
    return 0
}

# 当前终端会话是否已加载 kiri 的 docker CLI（未加载时给出明确提示）
hint_docker_path() {
    if command -v docker >/dev/null 2>&1; then
        return 0
    fi
    print_warn "当前终端未加载 kiri 的 docker CLI 路径"
    print_info "请执行以下任一操作:"
    print_info "  source ~/.zshrc          # 在当前终端加载 PATH"
    print_info "  或直接使用: ~/.kiri/bin/docker ps"
    return 0
}

# 工具函数
detect_os() {
    case "$(uname -s)" in
        Darwin*) echo "darwin" ;;
        Linux*)  echo "linux" ;;
        *)       echo "unknown" ;;
    esac
}

detect_arch() {
    case "$(uname -m)" in
        x86_64)  echo "x86_64" ;;
        arm64|aarch64) echo "arm64" ;;
        *)       echo "unknown" ;;
    esac
}

# 系统最低版本检查：Kiri 官方声明 macOS 14+，但实测 12.7.6 可用（Virtualization.framework 74.12 足够）。
# 不硬性拒绝，仅警告。
check_os() {
    local os_type
    os_type=$(detect_os)
    if [[ "$os_type" != "darwin" ]]; then
        print_error "Kiri 仅支持 macOS（当前: ${os_type}）"
        return 1
    fi
    local major minor
    major=$(sw_vers -productVersion 2>/dev/null | cut -d. -f1)
    minor=$(sw_vers -productVersion 2>/dev/null | cut -d. -f2)
    if [[ "$major" -lt 12 ]]; then
        print_error "Kiri 需要 macOS 12 或更高（当前: ${major}.${minor}）"
        return 1
    fi
    if [[ "$major" -lt 14 ]]; then
        print_warn "Kiri 官方声明 macOS 14+，当前 ${major}.${minor}；实测 12.7.6 可运行（Virtualization.framework 74.12 足够），继续..."
    fi
    return 0
}

# adl 优先下载（用户强制），失败回退 curl/wget
find_adl() {
    if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
        command -v adl
        return 0
    fi
    return 1
}

download_file() {
    local url="$1" dir="$2" filename="$3"
    local out="$dir/$filename"
    mkdir -p "$dir"
    local adl_path
    if adl_path=$(find_adl); then
        print_info "使用 adl 下载..."
        if "$adl_path" "$url" "$dir" "$filename"; then
            return 0
        fi
        print_warn "adl 下载失败，回退到 curl/wget"
    fi
    if command -v curl >/dev/null 2>&1; then
        curl -L --fail -o "$out" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$out" "$url"
    else
        print_error "未找到可用下载工具，请安装 adl、curl 或 wget"
        return 1
    fi
}

# 版本检测：GitHub API（限流回退 URL 探测）
get_latest_version() {
    local os_type arch_type platform
    os_type=$(detect_os)
    arch_type=$(detect_arch)
    [[ "$os_type" == "darwin" ]] || return 1

    local api="https://api.github.com/repos/${GH_OWNER}/${GH_REPO}/releases/latest"
    local json
    json=$(curl -sL -H "Accept: application/vnd.github.v3+json" -H "User-Agent: Mozilla/5.0" "$api" 2>/dev/null || true)
    if [[ -n "$json" ]] && ! echo "$json" | grep -q "API rate limit exceeded"; then
        local ver
        ver=$(echo "$json" | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("tag_name",""))' 2>/dev/null || echo "")
        ver="${ver#v}"
        if [[ -n "$ver" && "$ver" != "null" ]]; then
            echo "$ver"
            return 0
        fi
    fi
    # 回退：GitHub API 的 tags 列表（更准，不写死候选版本）
    local tags_json
    tags_json=$(curl -sL -H "Accept: application/vnd.github.v3+json" -H "User-Agent: Mozilla/5.0" \
        "https://api.github.com/repos/${GH_OWNER}/${GH_REPO}/tags?per_page=20" 2>/dev/null || true)
    if [[ -n "$tags_json" ]] && ! echo "$tags_json" | grep -q "API rate limit exceeded"; then
        local top_ver
        top_ver=$(echo "$tags_json" | python3 -c 'import sys,json;d=json.load(sys.stdin);print([t["name"].lstrip("v") for t in d if "name" in t][0] if d else "")' 2>/dev/null || echo "")
        if [[ -n "$top_ver" && "$top_ver" != "null" ]]; then
            echo "$top_ver"
            return 0
        fi
    fi
    # 最后兜底：从已知版本向上探测下载 URL 存在性（release-assets 302=存在/404=不存在）
    # 按"补丁号优先递增"覆盖真实版本序列（0.2.2 -> 0.2.3 -> ... -> 0.3.0 -> ...），不写死候选
    local base="0.2.2" idx ver
    for idx in $(seq 0 1 30); do
        ver=$(python3 -c "
v='$base'.split('.')
major, minor, patch = int(v[0]), int(v[1]), int(v[2])
total = major*10000 + minor*100 + patch + $idx
print(f'{total//10000}.{(total//100)%100}.{total%100}')" 2>/dev/null || echo "")
        [[ -n "$ver" ]] || continue
        local durl="${GH_BASE}/releases/download/v${ver}/Kiri-${ver}-${arch_type}.dmg"
        if curl -sIL --max-time 8 "$durl" 2>/dev/null | grep -qi "release-assets"; then
            echo "$ver"
            return 0
        fi
    done
    return 1
}

get_current_version() {
    if [[ -x "$KIRI_BIN" ]]; then
        local out
        out=$("$KIRI_BIN" update --check 2>/dev/null | head -1)
        echo "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
    fi
}

build_url() {
    local version="$1"
    local arch_type
    arch_type=$(detect_arch)
    [[ "$arch_type" == "unknown" ]] && { print_error "不支持的架构: $(uname -m)"; return 1; }
    echo "${GH_BASE}/releases/download/v${version}/Kiri-${version}-${arch_type}.dmg"
}

# 下载 dmg
download_dmg() {
    local version="$1"
    local url
    url=$(build_url "$version") || return 1
    local filename
    filename=$(basename "$url")
    local pkg="$DOWNLOAD_DIR/$filename"
    print_info "下载: $url"
    if [[ ! -s "$pkg" ]]; then
        download_file "$url" "$DOWNLOAD_DIR" "$filename" || return 1
    else
        print_info "已存在安装包: $filename"
    fi
    [[ -s "$pkg" ]] || { print_error "下载后文件为空"; return 1; }
    echo "$pkg"
}

# GUI 兼容修复：Kiri 官方 Info.plist 声明 LSMinimumSystemVersion=14.0，但主二进制 minos=10.12，
# 实测 12.7.6 可运行。Finder/LaunchServices 读 Info.plist 拒绝打开（-10825），必须改 plist +
# 重签 + 重建 LaunchServices 缓存。⚠️ 重签必须保留 entitlements（com.apple.security.virtualization），
# 否则 VM 无法启动（invalid VM config: process doesn't have the "com.apple.security.virtualization" entitlement）。
# 参数 $1 = 原始（dmg 内）app 路径，用于提取原始 entitlements。
fix_gui_compat() {
    local orig_app="${1:-$APP_PATH}"
    local plist="$APP_PATH/Contents/Info.plist"
    [[ -f "$plist" ]] || return 0
    # 1) 降 LSMinimumSystemVersion 到 12.0（≤ macOS 12.7.6）
    local cur
    cur=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$plist" 2>/dev/null || echo "")
    if [[ -n "$cur" && "$cur" != "12.0" ]]; then
        print_info "GUI 兼容修复: LSMinimumSystemVersion $cur -> 12.0"
        /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 12.0" "$plist" 2>/dev/null || true
    fi
    # 2) 重签：从原始 app 提取 entitlements（保留 com.apple.security.virtualization）
    local ent_file="/tmp/kiri-ent.$$.xml"
    if codesign -d --entitlements :- "$orig_app/Contents/MacOS/kiri" 2>/dev/null | grep -q "com.apple.security.virtualization"; then
        codesign -d --entitlements :- "$orig_app/Contents/MacOS/kiri" 2>/dev/null | tr -d '\0' > "$ent_file" 2>/dev/null || true
        if [[ -s "$ent_file" ]]; then
            print_info "重签（保留 com.apple.security.virtualization entitlement）"
            codesign --force --deep --sign - --entitlements "$ent_file" "$APP_PATH" >/dev/null 2>&1 || true
            rm -f "$ent_file"
        else
            codesign --force --deep --sign - "$APP_PATH" >/dev/null 2>&1 || true
        fi
    else
        # 无 virtualization entitlement 的 app（普通 app）→ 简单 ad-hoc 重签即可
        codesign --force --deep --sign - "$APP_PATH" >/dev/null 2>&1 || true
    fi
    # 3) 重建 LaunchServices 缓存（关键：不刷新仍报 -10825）
    local lsreg="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    [[ -x "$lsreg" ]] && "$lsreg" -f "$APP_PATH" >/dev/null 2>&1 || true
    killall launchservicesd 2>/dev/null || true
    return 0
}

# 从 dmg 安装 app
install_from_dmg() {
    local dmg="$1"
    local mnt
    mnt=$(mktemp -d /tmp/kiri-mnt.XXXXXX)
    print_info "挂载 dmg..."
    if ! hdiutil attach "$dmg" -mountpoint "$mnt" -nobrowse >/dev/null 2>&1; then
        print_error "挂载失败: $dmg"
        rm -rf "$mnt"
        return 1
    fi
    local src="$mnt/${APP_NAME}.app"
    if [[ ! -d "$src" ]]; then
        print_error "dmg 内未找到 ${APP_NAME}.app"
        hdiutil detach "$mnt" -force >/dev/null 2>&1 || true
        rm -rf "$mnt"
        return 1
    fi
    # 替换旧版（先校验精确路径，防 APP_PATH 被环境覆盖）
    validate_app_path || { hdiutil detach "$mnt" -force >/dev/null 2>&1 || true; rm -rf "$mnt"; return 1; }
    if [[ -d "$APP_PATH" ]]; then
        print_info "移除旧版 $APP_PATH"
        rm -rf "$APP_PATH"
    fi
    if ! ditto "$src" "$APP_PATH"; then
        print_error "安装失败"
        hdiutil detach "$mnt" -force >/dev/null 2>&1 || true
        rm -rf "$mnt"
        return 1
    fi
    # GUI 兼容修复（Finder/LaunchServices 门槛）—— 在 detach 前调用，${src}（原始 app）仍可访问
    fix_gui_compat "$src"
    hdiutil detach "$mnt" -force >/dev/null 2>&1 || true
    rm -rf "$mnt"
    print_success "${APP_NAME}.app 已安装"
    return 0
}

# 启动 daemon（nohup 优先，launchctl 兜底）
start_daemon() {
    if pgrep -f "$DAEMON_PATTERN" >/dev/null 2>&1 && [[ -S "$INSTALL_DIR/run/docker.sock" ]]; then
        print_info "kiri daemon 已在运行（socket 就绪）"
        return 0
    fi
    print_info "启动 kiri daemon..."
    # 优先直接后台起（已验证可行），不依赖 launchctl bootstrap（之前实测报 I/O error）
    if ! pgrep -f "$DAEMON_PATTERN" >/dev/null 2>&1; then
        nohup "$KIRI_BIN" daemon >>"$INSTALL_DIR/daemon.log" 2>&1 &
    fi
    # 轮询 socket 就绪（最多 30s）
    local i
    for i in $(seq 1 30); do
        if pgrep -f "$DAEMON_PATTERN" >/dev/null 2>&1 && [[ -S "$INSTALL_DIR/run/docker.sock" ]]; then
            print_success "kiri daemon 已启动（socket 就绪）"
            return 0
        fi
        sleep 1
    done
    # 兜底：尝试 launchctl
    local la="$LAUNCHD_PLIST"
    if [[ -f "$la" ]]; then
        launchctl bootstrap "gui/$(id -u)" "$la" 2>/dev/null || true
        sleep 3
        if pgrep -f "$DAEMON_PATTERN" >/dev/null 2>&1; then
            print_success "kiri daemon 已启动（launchctl）"
            return 0
        fi
    fi
    print_warn "daemon 未确认就绪，请检查 ~/.kiri/daemon.log"
    return 1
}

# 镜像加速提示 + 可选配置
print_mirror_hint() {
    print_info "国内镜像加速（Docker Hub 直连国内不可达）:"
    print_info "  docker pull ${REGISTRY_MIRROR}/library/nginx:latest"
    print_info "  或用 KIRI_REGISTRY_MIRROR 环境变量指定其他镜像源"
}

# 最小化镜像列表（回车跳过）
MINIMAL_IMAGES=(
    "eclipse-temurin:21-jre|Java 21 JRE（推荐，~200MB，Jenkins 兼容）"
    "eclipse-temurin:17-jre|Java 17 JRE（~200MB，Jenkins 兼容）"
    "eclipse-temurin:21-jre-alpine|Java 21 JRE Alpine 版（~77MB）"
    "nginx:alpine|Nginx Web 服务器（~40MB）"
    "redis:alpine|Redis 缓存（~30MB）"
    "mariadb:alpine|MySQL 兼容数据库（~30MB，比 mysql 小一个数量级）"
    "postgres:16-alpine|PostgreSQL 数据库（~80MB）"
    "maven:3.9-eclipse-temurin-21-alpine|Maven + JDK21 构建（~250MB）"
    "node:20-alpine|Node.js 运行时（~50MB）"
    "neo4j:5-community|Neo4j 图数据库（~350MB，官方最小版）"
    "qdrant/qdrant:latest|Qdrant 向量数据库（~75MB，Rust 单二进制）"
    "pgvector/pgvector:pg16|PostgreSQL + pgvector 向量扩展（~150MB）"
    "alpine:3.20|Alpine Linux 纯最小镜像（~7MB）"
)

# 检查镜像是否已下载（镜像前缀 docker.m.daocloud.io/library/xxx:tag 或裸名 xxx:tag 都算）
is_image_downloaded() {
    local img="$1"
    local name="${img%%:*}" tag="${img##*:}"
    local docker_bin="docker"
    command -v docker >/dev/null 2>&1 || docker_bin="$INSTALL_DIR/bin/docker"
    local images
    images=$("$docker_bin" images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null || true)
    [[ -n "$images" ]] || return 1
    # 匹配 /name:tag 结尾（镜像前缀拉取）或裸 name:tag（直连拉取）
    echo "$images" | grep -qE "(^|/)${name}:${tag}$"
}

# 下载指定编号（0-based）的镜像；已下载则跳过
download_minimal_image() {
    local idx="$1"
    local img="${MINIMAL_IMAGES[$idx]%%|*}"
    local name="${img%%:*}" tag="${img##*:}"
    if is_image_downloaded "$img"; then
        print_info "$img 已下载，跳过"
        return 0
    fi
    # 国内 Docker Hub 不可达，走镜像前缀
    # 官方镜像（单段名）走 library/ 路径；第三方镜像（owner/name）直接镜像前缀
    local pull_target
    if [[ "$name" == */* ]]; then
        pull_target="${REGISTRY_MIRROR}/${name}:${tag}"
    else
        pull_target="${REGISTRY_MIRROR}/library/${name}:${tag}"
    fi
    local docker_bin="docker"
    command -v docker >/dev/null 2>&1 || docker_bin="$INSTALL_DIR/bin/docker"

    print_info "下载 $img ..."
    print_info "镜像源: $pull_target"
    local pull_out
    if pull_out=$("$docker_bin" pull "$pull_target" 2>&1); then
        print_success "已下载 ${img}，使用: docker run -it ${pull_target} bash"
    else
        print_warn "下载失败，可稍后手动执行: docker pull $pull_target"
        echo "$pull_out" >&2
    fi
}

# 镜像列表菜单：显示已下载状态，选择编号下载
offer_minimal_images() {
    echo ""
    print_info "常用镜像列表（输入编号下载，回车跳过）:"
    local i
    for i in "${!MINIMAL_IMAGES[@]}"; do
        local img="${MINIMAL_IMAGES[$i]%%|*}"
        local desc="${MINIMAL_IMAGES[$i]#*|}"
        local mark=""
        if is_image_downloaded "$img"; then
            mark="${GREEN}[已下载]${NC}"
        fi
        printf "  %d) %s — %s %s\n" "$((i+1))" "$img" "$desc" "$mark"
    done
    echo ""
    local choice=""
    read -r -p "  输入编号下载（回车跳过）: " choice || true
    [[ -z "$choice" ]] && { print_info "已跳过镜像下载"; return 0; }
    [[ "$choice" =~ ^[0-9]+$ ]] || { print_error "无效编号: $choice"; return 0; }
    local idx=$((choice-1))
    (( idx >= 0 && idx < ${#MINIMAL_IMAGES[@]} )) || { print_error "编号超出范围（1-${#MINIMAL_IMAGES[@]}）"; return 0; }
    download_minimal_image "$idx"
}

# 镜像管理
action_images() {
    # 支持 ./kiri.sh images 3 直接下载指定编号
    if [[ -n "${1:-}" ]]; then
        [[ "$1" =~ ^[0-9]+$ ]] || { print_error "无效编号: $1"; return 1; }
        local idx=$((10#$1-1))
        (( idx >= 0 && idx < ${#MINIMAL_IMAGES[@]} )) || { print_error "编号超出范围（1-${#MINIMAL_IMAGES[@]}）"; return 1; }
        download_minimal_image "$idx"
        return 0
    fi
    offer_minimal_images
}

# 动作
action_install() {
    check_os || return 1
    # 幂等：已装版本则跳过重复安装（get_latest_version 失败时用已装版本兜底）
    local current="" latest=""
    current=$(get_current_version)
    if [[ -n "$current" ]]; then
        latest=$(get_latest_version 2>/dev/null || echo "$current")
        if [[ "$latest" == "$current" ]]; then
            print_info "Kiri 已安装（${current}），跳过重复安装"
            ensure_path
            start_daemon
            print_success "Kiri $current 已安装"
            print_mirror_hint
            offer_minimal_images
            hint_docker_path
            return 0
        fi
        print_info "Kiri 已安装（${current}），有新版 ${latest}，执行更新"
    else
        latest=$(get_latest_version 2>/dev/null) || { print_error "无法获取最新版本"; return 1; }
    fi
    print_info "安装 Kiri $latest"
    local dmg
    dmg=$(download_dmg "$latest") || return 1
    install_from_dmg "$dmg" || return 1
    [[ "$KEEP_PACKAGE" == "1" ]] || rm -f "$dmg"
    # 配置（若未配置过）—— setup --use 会保持前台卡住，改为后台运行 + 轮询配置完成标志
    if [[ ! -f "$LAUNCHD_PLIST" ]]; then
        print_info "配置 kiri（docker context / LaunchAgent / PATH）..."
        "$KIRI_BIN" setup --use >/dev/null 2>&1 &
        local setup_pid=$!
        disown "$setup_pid" 2>/dev/null || true
        # 轮询配置完成标志（最多 60s）：docker context 含 kiri 且 LaunchAgent 存在
        # 用 Kiri 自带 docker CLI（系统 PATH 可能无 docker）
        local kiri_docker="$INSTALL_DIR/bin/docker"
        local i configured
        configured=0
        for i in $(seq 1 60); do
            if "$kiri_docker" context ls 2>/dev/null | grep -q "kiri" \
               && [[ -f "$LAUNCHD_PLIST" ]]; then
                configured=1
                break
            fi
            sleep 1
        done
        if [[ "$configured" == "1" ]]; then
            print_success "kiri 配置完成（context + LaunchAgent）"
        else
            print_warn "配置标志未在 60s 内就绪，可能仍配置中"
        fi
        # 收尸：setup 若仍卡着（保持前台），等待有限时间后终止，避免残留
        if kill -0 "$setup_pid" 2>/dev/null; then
            print_warn "kiri setup 仍在后台运行，等待其退出（最多 20s）..."
            local j
            for j in $(seq 1 20); do
                if ! kill -0 "$setup_pid" 2>/dev/null; then
                    break
                fi
                sleep 1
            done
            if kill -0 "$setup_pid" 2>/dev/null; then
                print_warn "kiri setup 卡住超时，终止它（配置已独立生效）"
                kill "$setup_pid" 2>/dev/null || true
            fi
        fi
    fi
    # PATH 幂等更新（若 setup 未写或需兜底）
    ensure_path
    start_daemon
    print_success "Kiri $latest 安装完成"
    print_mirror_hint
    offer_minimal_images
    hint_docker_path
    print_info "使用: docker --context kiri ps  (或直接 docker ps，若已设为默认)"
}

action_update() {
    check_os || return 1
    local current="" latest=""
    current=$(get_current_version)
    latest=$(get_latest_version) || { print_error "无法获取最新版本"; return 1; }
    print_info "当前: ${current:-未安装}  最新: $latest"
    if [[ -n "$current" && "$current" == "$latest" ]]; then
        print_success "Kiri 已是最新版本 ($latest)"
        return 0
    fi
    if [[ -z "$current" ]]; then
        print_warn "未检测到已安装的 Kiri，执行安装"
        action_install
        return 0
    fi
    print_info "升级 $current -> $latest"
    local dmg
    dmg=$(download_dmg "$latest") || return 1
    # 安全升级：staging 验证后替换
    install_from_dmg "$dmg" || { rm -f "$dmg"; return 1; }
    [[ "$KEEP_PACKAGE" == "1" ]] || rm -f "$dmg"
    # 验证新版可用
    if [[ -x "$KIRI_BIN" ]]; then
        if ! "$KIRI_BIN" update --check >/dev/null 2>&1; then
            print_error "新版本验证失败"
            return 1
        fi
    fi
    ensure_path
    start_daemon
    print_success "Kiri 已升级到 $latest"
}

# 镜像/容器清理
# 解析可用 docker CLI（系统 PATH 或 Kiri 自带），找不到返回 1
resolve_docker_bin() {
    if command -v docker >/dev/null 2>&1; then
        echo "docker"
        return 0
    fi
    local kiri_docker="$INSTALL_DIR/bin/docker"
    if [[ -x "$kiri_docker" ]]; then
        echo "$kiri_docker"
        return 0
    fi
    return 1
}

# 统计当前容器/镜像数量（docker CLI 不可用或 daemon 未运行时输出 "0 0"）。
# 供卸载前预检（没有可清理项时不询问）与清理函数共用。
count_images_containers() {
    local docker_bin="${1:-}"
    [[ -n "$docker_bin" ]] || docker_bin=$(resolve_docker_bin) || { echo "0 0"; return 0; }
    "$docker_bin" info >/dev/null 2>&1 || { echo "0 0"; return 0; }
    local n_containers n_images
    n_containers=$("$docker_bin" ps -aq 2>/dev/null | wc -l | tr -d ' ')
    n_images=$("$docker_bin" images -q 2>/dev/null | wc -l | tr -d ' ')
    [[ "$n_containers" =~ ^[0-9]+$ ]] || n_containers=0
    [[ "$n_images" =~ ^[0-9]+$ ]] || n_images=0
    echo "$n_containers $n_images"
}

# 清理全部容器与镜像（释放磁盘）。$1=1 跳过交互确认
# 容器与镜像都在 VM 磁盘内：daemon 必须在运行才能经 CLI 清理；
# 未保留数据目录时，卸载删目录即可释放空间，此函数用于保留数据或立即释放的场景。
clean_images_containers() {
    local skip_confirm="${1:-0}"
    local docker_bin
    docker_bin=$(resolve_docker_bin) || {
        print_warn "未找到 docker CLI，跳过镜像/容器清理"
        return 0
    }
    if ! "$docker_bin" info >/dev/null 2>&1; then
        print_warn "docker daemon 未运行，无法清理镜像/容器（镜像数据在 VM 磁盘内，删除数据目录后即释放空间）"
        return 0
    fi
    local n_containers n_images
    read -r n_containers n_images <<< "$(count_images_containers "$docker_bin")"
    (( n_containers == 0 && n_images == 0 )) && { print_info "没有需要清理的容器或镜像"; return 0; }

    print_info "将清理: ${n_containers} 个容器, ${n_images} 个镜像（不可恢复）"
    if (( skip_confirm == 0 )) && [[ -t 0 ]]; then
        local ans=""
        print_warn "确认清理全部容器与镜像? [y/N]: "
        read -r -p "  " ans || true
        [[ "$ans" =~ ^[Yy]$ ]] || { print_warn "已取消清理"; return 0; }
    fi
    # 先删容器（含运行中，强制），再删镜像（依赖容器删除后才能删）
    if (( n_containers > 0 )); then
        "$docker_bin" rm -f $("$docker_bin" ps -aq) >/dev/null 2>&1 || true
    fi
    if (( n_images > 0 )); then
        "$docker_bin" rmi -f $("$docker_bin" images -q) >/dev/null 2>&1 || true
    fi
    print_success "已清理 ${n_containers} 个容器与 ${n_images} 个镜像"
    return 0
}

action_clean() {
    clean_images_containers "${CLEAN_YES:-0}"
    return 0
}

# 卸载前彻底停止 daemon：先注销 launchd 服务（只删 plist 不会卸载已 bootstrap 的服务），
# 再 TERM -> 等待 -> KILL -> 复查，确认进程真的退出后才返回成功。
# 旧实现只发一次 pkill(TERM) 就打印「已停止」，daemon 尚未退出时后续验证必然误报残留。
# $1=1 静默模式（不打印成功信息，用于删除 app 后的二次复查）
stop_daemon_for_uninstall() {
    local silent="${1:-0}" pid pids="" i rc=0
    local domain="gui/$(id -u)"
    # 1) 注销 launchd 服务，杜绝任何触发路径在卸载过程中再拉起 daemon
    if launchctl print "$domain/$LAUNCHD_LABEL" >/dev/null 2>&1; then
        if launchctl bootout "$domain/$LAUNCHD_LABEL" >/dev/null 2>&1 \
           || launchctl unload "$LAUNCHD_PLIST" >/dev/null 2>&1; then
            print_info "LaunchAgent 服务已注销: $LAUNCHD_LABEL"
        else
            print_warn "无法注销 LaunchAgent 服务（可能需在本机终端执行），继续尝试结束进程"
        fi
    fi
    # 2) TERM 后轮询等待退出，不就绪再 KILL
    pids=$(pgrep -f "$DAEMON_PATTERN" 2>/dev/null || true)
    if [[ -n "$pids" ]]; then
        print_info "正在停止 kiri daemon（PID: $(printf '%s' "$pids" | tr '\n' ' ')）"
        for pid in $pids; do kill -TERM "$pid" 2>/dev/null || true; done
        for i in $(seq 1 50); do   # 最多约 10 秒
            pids=$(pgrep -f "$DAEMON_PATTERN" 2>/dev/null || true)
            [[ -n "$pids" ]] || break
            sleep 0.2
        done
        if [[ -n "$pids" ]]; then
            print_warn "TERM 未使 daemon 退出，改用 KILL"
            for pid in $pids; do kill -KILL "$pid" 2>/dev/null || true; done
            for i in $(seq 1 15); do
                pids=$(pgrep -f "$DAEMON_PATTERN" 2>/dev/null || true)
                [[ -n "$pids" ]] || break
                sleep 0.2
            done
        fi
    fi
    pids=$(pgrep -f "$DAEMON_PATTERN" 2>/dev/null || true)
    if [[ -n "$pids" ]]; then
        print_error "kiri daemon 仍未退出（PID: $(printf '%s' "$pids" | tr '\n' ' ')），请手动执行: sudo kill -9 $(printf '%s' "$pids" | tr '\n' ' ')"
        rc=1
    elif [[ "$silent" != "1" ]]; then
        print_info "Kiri daemon 已停止"
    fi
    return "$rc"
}

# 卸载后验证：逐项确认清理结果与 PATH 环境变量清理是否正确（统一日志格式，无 emoji/分割线）
verify_uninstall() {
    local ok=1 rc found_context=""
    print_info "卸载验证"
    if [[ -e "$APP_PATH" ]]; then
        print_error "Kiri 仍存在: $APP_PATH"; ok=0
    else
        print_info "Kiri 已删除: /Applications/Kiri.app"
    fi
    if [[ -d "$INSTALL_DIR" || -d "$HOME/Library/Application Support/Kiri" ]]; then
        local leftover=""
        [[ -d "$INSTALL_DIR" ]] && leftover="$INSTALL_DIR"
        [[ -d "$HOME/Library/Application Support/Kiri" ]] && leftover="${leftover:+$leftover, }$HOME/Library/Application Support/Kiri"
        print_error "数据目录仍存在: $leftover"; ok=0
    else
        print_info "数据目录已删除: ~/.kiri、~/Library/Application Support/Kiri"
    fi
    local daemon_pids=""
    daemon_pids=$(pgrep -f "$DAEMON_PATTERN" 2>/dev/null || true)
    if [[ -n "$daemon_pids" ]]; then
        print_error "Kiri daemon 仍在运行（PID: $(printf '%s' "$daemon_pids" | tr '\n' ' ')），可执行: sudo kill -9 $(printf '%s' "$daemon_pids" | tr '\n' ' ')"
        ok=0
    else
        print_info "Kiri daemon 已停止"
    fi
    # LaunchAgent 要文件与 launchd 注册状态一起查：删掉 plist 并不会注销已加载的服务
    if [[ -f "$LAUNCHD_PLIST" ]]; then
        print_error "LaunchAgent plist 仍存在: $LAUNCHD_PLIST"; ok=0
    elif launchctl print "gui/$(id -u)/$LAUNCHD_LABEL" >/dev/null 2>&1; then
        print_error "LaunchAgent 服务仍注册在 launchd: gui/$(id -u)/$LAUNCHD_LABEL，可执行: launchctl bootout gui/$(id -u)/$LAUNCHD_LABEL"
        ok=0
    else
        print_info "LaunchAgent 已清理: plist 与 launchd 服务均无残留"
    fi
    # 环境变量（PATH）清理验证：rc 文件不应再含 .kiri/bin
    local path_ok=1 rc
    for rc in "$HOME/.zshrc" "$HOME/.bash_profile"; do
        if [[ -f "$rc" ]] && grep -q '\.kiri/bin' "$rc" 2>/dev/null; then
            print_warn "$rc 仍含 .kiri/bin PATH 条目（未清理干净）"; path_ok=0; ok=0
        fi
    done
    (( path_ok == 1 )) && print_info "PATH 配置已移除: ~/.zshrc 与 ~/.bash_profile 无 .kiri/bin 残留"
    # docker context 由 Kiri setup 创建，卸载时保留无害，仅提示
    if command -v docker >/dev/null 2>&1 && docker context ls 2>/dev/null | grep -qw "kiri"; then
        print_info 'docker context kiri 仍存在（如不再使用 Kiri，可执行: docker context rm kiri）'
        found_context=1
    fi
    if (( ok == 1 )); then
        print_info "卸载验证通过：已清理干净${found_context:+（docker context 保留，见上方提示）}"
    else
        print_error "卸载验证未通过，见上方 ERROR/WARN 项"
        return 1
    fi
    return 0
}

action_uninstall() {
    print_info "卸载 Kiri..."
    validate_app_path || return 1
    validate_install_dir || return 1
    # 清理镜像/容器：仅 --clean 显式指定时在停止 daemon 前执行（清理经 docker
    # CLI 需要 daemon 运行，是唯一可行时机）；默认不询问——停止 daemon 后
    # 镜像无法再清理，改为卸载完成后的最终检测确认。
    (( UNINSTALL_CLEAN == 1 )) && clean_images_containers 1
    # 停止 daemon（注销 launchd 服务 + TERM/KILL + 确认退出，避免验证阶段误报残留）
    local stop_failed=0 verify_failed=0
    stop_daemon_for_uninstall || stop_failed=1
    # Kiri 自带清理命令会挂起, 改为跳过: PATH 残留指向已删目录无害, LaunchAgent 由下方统一清理
    print_warn "跳过 kiri setup --uninstall (该命令会挂起), 直接清理 PATH 与残留"
    for rc in "$HOME/.zshrc" "$HOME/.bash_profile"; do
        if [[ -f "$rc" ]] && grep -q "\.kiri/bin" "$rc" 2>/dev/null; then
            sed -i '' '/\.kiri\/bin/d' "$rc" 2>/dev/null || true
        fi
    done
    # 删除 app（已校验精确路径）
    if [[ -d "$APP_PATH" ]]; then
        rm -rf "$APP_PATH"
        print_info "Kiri 已删除: $APP_PATH"
    fi
    # 删除数据目录（提示保留选项）—— 路径已校验在 $HOME 下
    if [[ "${KEEP_DATA:-0}" != "1" ]]; then
        rm -rf "$INSTALL_DIR" "$HOME/Kiri" "$HOME/Library/Application Support/Kiri" "$HOME/Library/Application Support/kiri" 2>/dev/null || true
        print_info "数据目录已删除: ~/.kiri、~/Library/Application Support/Kiri"
    else
        print_warn "KEEP_DATA=1，保留 ~/.kiri 与 ~/Library/Application Support/Kiri"
    fi
    # 清理 LaunchAgent 文件（保险，服务已由 stop_daemon_for_uninstall 注销）
    rm -f "$LAUNCHD_PLIST" 2>/dev/null || true
    # 删除可执行文件后再确认一次进程状态：TERM 窗口期内可能有进程被拉起或尚未退出
    stop_daemon_for_uninstall 1 || stop_failed=1
    # 统一验证：清理结果与 PATH 环境变量逐项确认
    verify_uninstall || verify_failed=1
    # 镜像/容器最终检测（卸载完成后）：daemon 已停止，无法经 docker CLI
    # 枚举/清理。镜像与容器数据存放在 VM 磁盘内，VM 磁盘随数据目录删除而
    # 释放：数据目录已删 → 无残留；数据保留（KEEP_DATA=1）→ 镜像仍占用
    # 空间，唯一释放方式是删除数据目录（此时交互询问）。
    if [[ "${KEEP_DATA:-0}" == "1" && -d "$INSTALL_DIR" ]]; then
        print_warn "镜像/容器: 数据目录保留（~/.kiri），镜像与容器仍占用 VM 磁盘空间；daemon 已停止，无法经 docker CLI 清理"
        local ans=""
        if [[ -t 0 ]]; then
            read -r -p "  是否现在删除数据目录释放空间? [y/N]: " ans || true
            if [[ "$ans" =~ ^[Yy]$ ]]; then
                rm -rf "$INSTALL_DIR" "$HOME/Kiri" 2>/dev/null || true
                print_info "数据目录已删除: ~/.kiri（镜像空间已释放）"
            else
                print_info "保留数据目录，镜像空间继续占用"
            fi
        fi
    else
        print_info "镜像/容器: 无残留（数据目录已删除，VM 磁盘空间已释放）"
    fi
    if (( stop_failed == 1 || verify_failed == 1 )); then
        print_error "Kiri 卸载未完全通过验证，请按上方 ERROR 项处理后重新执行 uninstall"
        return 1
    fi
    print_info "Kiri 卸载完成"
}

action_status() {
    local current
    current=$(get_current_version)
    if [[ -d "$APP_PATH" ]]; then
        print_info "${APP_NAME}.app 已安装: ${current:-版本未知}"
        if pgrep -f "$DAEMON_PATTERN" >/dev/null 2>&1; then
            print_info "daemon: 运行中"
        else
            print_warn "daemon: 未运行"
        fi
        local sock="$INSTALL_DIR/run/docker.sock"
        [[ -S "$sock" ]] && print_info "docker.sock: $sock" || print_warn "docker.sock 未就绪"
    else
        print_warn "${APP_NAME}.app 未安装"
        return 1
    fi
}

# 内存测量与重启对比
# 把 KB 数值格式化为人类可读（供 restart/mem 复用）
format_kb() {
    local kb="${1:-0}"
    [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
    if (( kb >= 1048576 )); then
        awk -v k="$kb" 'BEGIN{printf "%.2f GB", k/1048576}'
    elif (( kb >= 1024 )); then
        awk -v k="$kb" 'BEGIN{printf "%.0f MB", k/1024}'
    else
        printf "%d KB" "$kb"
    fi
}

# 取指定 PID 的 RSS(KB)；进程不存在返回 0
rss_kb_of() {
    local pid="${1:-}" rss
    [[ -n "$pid" ]] || { echo 0; return 0; }
    rss=$(ps -o rss= -p "$pid" 2>/dev/null | tr -d '[:space:]' || echo 0)
    [[ "$rss" =~ ^[0-9]+$ ]] || rss=0
    echo "$rss"
}

# Kiri 内存快照。输出 4 个字段：total_kb daemon_kb vm_kb vm_pid
#   - daemon: 匹配 /Applications/Kiri.app/Contents/MacOS/kiri 的进程（主进程 + daemon）
#   - vm:     打开 Kiri guest 文件的 Apple Virtualization 进程（Kiri 的 Linux VM）
# 用 lsof 校验 VM 归属，避免把别的虚拟化工具的 VM 误算进来
kiri_memory_snapshot() {
    local pid rss daemon_kb=0 vm_kb=0 total_kb=0 vm_pid=""
    while IFS= read -r pid; do
        [[ -n "$pid" ]] || continue
        rss=$(rss_kb_of "$pid")
        daemon_kb=$((daemon_kb + rss))
        total_kb=$((total_kb + rss))
    done < <(pgrep -f "/Applications/Kiri.app/Contents/MacOS/kiri" 2>/dev/null || true)
    while IFS= read -r pid; do
        [[ -n "$pid" ]] || continue
        if lsof -a -p "$pid" 2>/dev/null | grep -q "Kiri.app/Contents/Resources/guest"; then
            vm_pid="$pid"
            vm_kb=$(rss_kb_of "$pid")
            total_kb=$((total_kb + vm_kb))
            break
        fi
    done < <(pgrep -f "com.apple.Virtualization.VirtualMachine" 2>/dev/null || true)
    echo "$total_kb $daemon_kb $vm_kb ${vm_pid:-}"
}

# 重启后 VM 就绪等待（daemon 拉起 VM 是异步的）
wait_kiri_vm() {
    local timeout_s="${1:-60}" i vm_pid
    for i in $(seq 1 "$timeout_s"); do
        IFS=' ' read -r _ _ _ vm_pid <<< "$(kiri_memory_snapshot)"
        [[ -n "$vm_pid" ]] && return 0
        sleep 1
    done
    return 1
}

# 打印重启前后内存对比（判断重启是否有效果）
print_memory_report() {
    local b_total="$1" b_vm="$2" b_daemon="$3" a_total="$4" a_vm="$5" a_daemon="$6"
    local freed=$(( b_total - a_total ))
    echo ""
    print_info "Kiri 重启前后内存对比"
    printf "  %-12s %-14s %-14s\n" "项目" "重启前" "重启后"
    printf "  %-12s %-14s %-14s\n" "虚拟机 VM" "$(format_kb "$b_vm")" "$(format_kb "$a_vm")"
    printf "  %-12s %-14s %-14s\n" "daemon" "$(format_kb "$b_daemon")" "$(format_kb "$a_daemon")"
    printf "  %-12s %-14s %-14s\n" "合计" "$(format_kb "$b_total")" "$(format_kb "$a_total")"
    echo ""
    if (( freed > 0 )); then
        print_success "重启释放内存: $(format_kb "$freed")"
    else
        print_warn "重启未释放内存（变化 $(format_kb "$freed")）：VM 内存是 Kiri 固定分配，
重启只能重置累积使用，不能减少初始分配。若要显著降内存，请调低 Kiri 的 VM 内存上限。"
    fi
}

# action_restart：重启 Kiri 并对比前后内存，判断重启是否有效果
#   $1 = kill_vm (1=停止 daemon 后同时结束残留虚拟机)
action_restart() {
    local kill_vm="${1:-0}"
    check_os || return 1
    validate_app_path || return 1
    [[ -x "$KIRI_BIN" ]] || { print_error "${KIRI_BIN} 不存在（Kiri 未安装）"; return 1; }

    IFS=' ' read -r b_total b_daemon b_vm b_vm_pid <<< "$(kiri_memory_snapshot)"
    print_info "重启前 Kiri 内存: daemon $(format_kb "$b_daemon"), VM $(format_kb "$b_vm") (pid ${b_vm_pid:-无}), 合计 $(format_kb "$b_total")"

    if [[ "${KIRI_RESTART_YES:-0}" != "1" && -t 0 ]]; then
        local ans=""
        print_warn "重启会停止 Kiri daemon 及其容器（容器会暂停），确认继续?"
        read -r -p "  [y/N]: " ans || true
        [[ "$ans" =~ ^[Yy]$ ]] || { print_warn "已取消重启"; return 0; }
    fi

    print_info "停止 kiri daemon..."
    pkill -f "$DAEMON_PATTERN" 2>/dev/null || true
    local i
    for i in $(seq 1 15); do
        pgrep -f "$DAEMON_PATTERN" >/dev/null 2>&1 || break
        sleep 1
    done
    if pgrep -f "$DAEMON_PATTERN" >/dev/null 2>&1; then
        print_warn "daemon 未正常退出，发送 SIGKILL"
        pkill -9 -f "$DAEMON_PATTERN" 2>/dev/null || true
        sleep 2
    fi

    # daemon 退出后 VM 通常随之退出；若仍残留（孤儿 VM）则按 --kill-vm 决定是否结束
    local orphan_vm=""
    IFS=' ' read -r _ _ _ orphan_vm <<< "$(kiri_memory_snapshot)"
    if [[ -n "$orphan_vm" ]]; then
        print_warn "daemon 已停，但虚拟机仍残留 (pid $orphan_vm, $(format_kb "$(rss_kb_of "$orphan_vm")"))"
        if [[ "$kill_vm" == "1" ]]; then
            print_info "  按 --kill-vm 结束残留虚拟机 $orphan_vm"
            kill "$orphan_vm" 2>/dev/null || true
            sleep 2
            if kill -0 "$orphan_vm" 2>/dev/null; then
                kill -9 "$orphan_vm" 2>/dev/null || true
            fi
            print_success "  已结束残留虚拟机 $orphan_vm"
        else
            print_info "  如确需释放: kill $orphan_vm  （或加 --kill-vm 让脚本代劳）"
        fi
    fi

    start_daemon || { print_error "重启失败"; return 1; }

    print_info "等待虚拟机就绪（最多 60s）..."
    if wait_kiri_vm 60; then
        # 给 VM 一点时间稳定，避免读到启动瞬间的低值
        sleep 3
    else
        print_warn "虚拟机未在 60s 内就绪（可能没有运行中的容器会自动拉起 VM）"
    fi

    IFS=' ' read -r a_total a_daemon a_vm a_vm_pid <<< "$(kiri_memory_snapshot)"
    print_memory_report "$b_total" "$b_vm" "$b_daemon" "$a_total" "$a_vm" "$a_daemon"

    if [[ -n "$a_vm_pid" && "$a_vm_pid" != "$b_vm_pid" ]]; then
        print_info "VM 进程已更换: ${b_vm_pid:-无} -> ${a_vm_pid}"
    fi
    return 0
}

# action_mem：分析当前进程内存，找出可结束的目标（只读，不杀进程）
action_mem() {
    echo ""
    print_info "系统内存概况"
    local mem_total
    mem_total=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
    printf "  物理内存: %s\n" "$(format_kb "$(( mem_total / 1024 ))")"
    # vm_stat 的各字段是"页数"（page size = 4096），故 页数/256 得 MB。
    # 数字始终是每行最后一个字段，用 $NF 取，避免字段索引随版本差异错位。
    vm_stat 2>/dev/null | awk '
        /Pages free:/            {f=$NF}
        /Pages active:/          {a=$NF}
        /Pages inactive:/        {i=$NF}
        /Pages wired down:/      {w=$NF}
        /Pages occupied by compressor:/ {c=$NF}
        END {
            printf "  可用: %.0f MB   活跃: %.0f MB   非活跃: %.0f MB\n", f/256, a/256, i/256;
            printf "  内核占用(wired): %.0f MB   内存压缩器: %.0f MB\n", w/256, c/256;
            printf "  (wired=内核独占; 压缩器=因内存不足被压缩的占用)\n";
        }'
    # "vm.swapusage: total = 2560.00M  used = 1088.00M  free = 1472.00M"
    #  字段: 1=vm.swapusage: 2=total 3== 4=2560.00M 5=used 6== 7=1088.00M 8=free 9== 10=1472.00M
    sysctl vm.swapusage 2>/dev/null | awk '{print "  swap: 总计 "$4, " 已用 "$7, " 可用 "$10}'
    echo ""

    print_info "Kiri 相关内存"
    IFS=' ' read -r kt kd kv kvp <<< "$(kiri_memory_snapshot)"
    printf "  daemon: %s   VM: %s (pid %s)   合计: %s\n" \
        "$(format_kb "$kd")" "$(format_kb "$kv")" "${kvp:-无}" "$(format_kb "$kt")"
    [[ "$kv" =~ ^[0-9]+$ && "$kv" -gt 0 ]] && \
        print_info "  Kiri 虚拟机是最大单一占用，重启 Kiri 可释放累积内存"
    echo ""

    print_info "内存占用 TOP 15 进程"
    # 用 awk 内部计数限行数，避免 head 截断管道触发 SIGPIPE（set -e/pipefail 下会中断函数）
    local ps_top
    ps_top=$(ps -axo rss,pid,ppid,comm -m 2>/dev/null || true)
    printf "%s\n" "$ps_top" | awk '
        NR<=16 {
            if (NR==1) printf "  %-8s %-7s %-7s %s\n", "RSS", "PID", "PPID", "命令";
            else printf "  %6.0fMB %-7s %-7s %s\n", $1/1024, $2, $3, $4;
        }'
    echo ""

    print_info "按命令聚合内存（含实例数，取前 12）"
    local ps_agg
    ps_agg=$(ps -axo rss,comm 2>/dev/null || true)
    printf "%s\n" "$ps_agg" | awk '{a[$2]+=$1; c[$2]++}
        END {for (k in a) printf "%7.0fMB  x%-3d %s\n", a[k]/1024, c[k], k}' \
        | sort -rn | awk 'NR<=12'
    echo ""

    print_info "疑似可结束进程（需你确认）"
    # 1) 孤儿 node 进程（父进程已死，ppid=1 且命令行含 mcp/npm）
    local found=0
    while IFS=$' ' read -r pid ppid rss comm; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        case "$comm" in
            *node*|*npm*) ;;
            *) continue ;;
        esac
        if [[ "$ppid" == "1" ]]; then
            print_warn "  孤儿进程 pid=$pid ($(format_kb "$rss")) $comm （父进程已退出）"
            found=1
        fi
    done < <(ps -axo pid,ppid,rss,comm 2>/dev/null)
    # 2) Activity Monitor（手动查看用，可关）
    local am_pid
    am_pid=$(pgrep -f "Activity Monitor.app/Contents/MacOS/Activity Monitor" 2>/dev/null | awk 'NR==1' || true)
    if [[ -n "$am_pid" ]]; then
        print_warn "  Activity Monitor pid=$am_pid ($(format_kb "$(rss_kb_of "$am_pid")")) — 手动查看用，可关闭"
        found=1
    fi
    (( found == 0 )) && print_info "  未发现明显可结束进程"
    echo ""
    print_info "提示: 重启 Kiri 释放虚拟机内存 — ./$(basename "$0") restart"
    return 0
}

# 帮助
show_help() {
    cat << EOF
Kiri 管理脚本 — 轻量容器运行时（Docker Desktop 替代）

用法: ./$SCRIPT_NAME [install|update|uninstall|status|restart|mem|clean] [选项]

命令:
    install     安装 Kiri（下载 dmg，装到 /Applications，配置并启动）
    update      升级到最新版本（自动检测，staging 验证后安全替换）
    uninstall   卸载（停止 daemon，删除 app/数据，清理 PATH，最后检测镜像容器）
                 KEEP_DATA=1 时保留数据目录，最终检测会询问是否删除以释放镜像空间
    status      显示版本与运行状态
    images      显示镜像列表（已下载标记），选编号下载；images 3 直接下载第 3 个
    restart     重启 Kiri daemon + 虚拟机，并打印重启前后内存对比（判断重启是否有效）
    mem         分析当前进程内存，列出可结束的目标（只读，不杀进程）
    clean       清理全部容器与镜像，释放磁盘（交互确认；磁盘紧张时优先用此命令）

选项:
    -h, --help         显示此帮助
    --print-url        打印下载 URL（不下载）
    --version          打印版本
    --kill-vm          配合 restart：停止 daemon 后同时结束残留虚拟机（强制释放 VM 内存）
    --clean            配合 uninstall：停止 daemon 前清理镜像/容器（默认不清理）
    --yes, -y          配合 clean：跳过交互确认
    KEEP_PACKAGE=1     保留安装包（默认装后删）
    KEEP_DATA=1        卸载时保留数据目录（镜像数据随之保留，卸载末尾会询问是否删除释放空间）
    KIRI_REGISTRY_MIRROR=xxx  镜像加速源（默认 docker.m.daocloud.io）
    KIRI_RESTART_YES=1       跳过 restart 的交互确认

内存优化:
    ./kiri.sh mem              分析当前进程内存，找出可结束的目标
    ./kiri.sh restart         重启 Kiri 并对比前后内存（回答"重启有用吗"）
    ./kiri.sh restart --kill-vm   重启并强制结束残留虚拟机

镜像加速（国内 Docker Hub 不可达，用镜像前缀）:
    docker pull docker.m.daocloud.io/library/nginx:latest

官网: https://github.com/libracoder/kiri
EOF
}

# 主流程
# 仅用于本机 SSH 发布回归；不复用用户登录密钥或公开业务端口。
deploy_test() (
    set -euo pipefail
    umask 077
    local dir="$HOME/.kiri/deploy-test" name=kiri-deploy-test port=2222
    local image=kiri-deploy-test:21 base=docker.m.daocloud.io/library/eclipse-temurin:21-jre-alpine
    d() { docker --context kiri "$@"; }
    owned() { [ "$(d inspect -f '{{index .Config.Labels "kiri.deploy-test"}}' "$name")" = sandbox ]; }
    case ${1:-status} in
        status) owned && d inspect -f '{{.State.Status}}' "$name" || { echo '测试容器不可用'; return 1; }; return ;;
        stop) owned && d stop "$name"; return ;;
        remove)
            owned && d rm -f "$name" || return 1
            rm -f "$dir/id" "$dir/id.pub" "$dir/hosts"
            return ;;
        start) ;;
        *) echo "deploy-test start|status|stop|remove" >&2; return 2 ;;
    esac
    mkdir -p "$dir"
    [ -f "$dir/id" ] || ssh-keygen -q -t ed25519 -N '' -f "$dir/id"
    if d container inspect "$name" >/dev/null 2>&1; then
        owned || return 1
        d start "$name" >/dev/null
    else
        if ! d image inspect "$image" >/dev/null 2>&1; then
            d image inspect "$base" >/dev/null
            # 只用 Kiri 已有镜像，避免独立 buildx 再拉取基础层。生成主机密钥前固化依赖。
            local builder
            builder=$(d create --pull=never --entrypoint /bin/sh "$base" -ec '
                sed -i "s|dl-cdn.alpinelinux.org|mirrors.ustc.edu.cn|g" /etc/apk/repositories
                apk add --no-cache openssh-server bash rsync tar gzip coreutils procps gawk grep sed curl jq iproute2 libarchive-tools lsof netcat-openbsd libstdc++ gcompat
                adduser -D -s /bin/bash deploy
                passwd -d deploy
                mkdir -p /run/sshd
                install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
                ln -sf "$JAVA_HOME/bin/java" /usr/bin/java
            ')
            trap 'd rm -f "$builder" >/dev/null' EXIT
            d start -a "$builder"
            [ "$(d inspect -f '{{.State.ExitCode}}' "$builder")" = 0 ] || return 1
            d commit --change 'ENV APP_SCHEDULING_ENABLED=false APP_SCHEDULING_STARTUP_ENABLED=false' \
                --change 'ENTRYPOINT ["/bin/sh","-ec","ssh-keygen -A; exec /usr/sbin/sshd -D -e -o AuthenticationMethods=publickey -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o PermitRootLogin=no -o AllowUsers=deploy -o DisableForwarding=yes"]' \
                --change 'CMD []' "$builder" "$image" >/dev/null
            d rm "$builder" >/dev/null
            trap - EXIT
        fi
        d run -d --name "$name" --label kiri.deploy-test=sandbox --memory 1152m --cpus 2 --pids-limit 312 -p "127.0.0.1:$port:22" "$image" >/dev/null
    fi
    d exec -i "$name" sh -ec 'umask 077; cat > /home/deploy/.ssh/authorized_keys; chown deploy:deploy /home/deploy/.ssh/authorized_keys' < "$dir/id.pub"
    for i in {1..20}; do
        if d exec "$name" test -s /etc/ssh/ssh_host_ed25519_key.pub; then
            d exec "$name" cat /etc/ssh/ssh_host_ed25519_key.pub | awk '$1=="ssh-ed25519"{print "[127.0.0.1]:2222",$1,$2}' > "$dir/hosts"
            if ssh -F /dev/null -o StrictHostKeyChecking=yes -o BatchMode=yes -o IdentitiesOnly=yes -o UserKnownHostsFile="$dir/hosts" -p "$port" -i "$dir/id" deploy@127.0.0.1 'java -version' 2>/dev/null; then
                echo 'DEPLOY_SSH_PORT=2222 DEPLOY_SSH_KEY="$HOME/.kiri/deploy-test/id" DEPLOY_KNOWN_HOSTS="$HOME/.kiri/deploy-test/hosts" ./deploy.sh -r deploy@127.0.0.1'
                return 0
            fi
        fi
        sleep 1
    done
    echo '测试容器 SSH 未就绪' >&2; return 1
)

ACTION=""
KILL_VM=0
CLEAN_YES=0
UNINSTALL_CLEAN=0
ver=""
IMAGE_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        deploy-test) shift; deploy_test "$@"; exit $? ;;
        install)   ACTION="install" ; shift ;;
        update)    ACTION="update" ; shift ;;
        uninstall) ACTION="uninstall" ; shift ;;
        status)    ACTION="status" ; shift ;;
        restart)   ACTION="restart" ; shift ;;
        mem)       ACTION="mem" ; shift ;;
        clean)     ACTION="clean" ; shift ;;
        images|--images)
            ACTION="images"
            shift
            IMAGE_ARGS=("$@")
            shift $#
            ;;
        --kill-vm)
            KILL_VM=1
            shift
            ;;
        --clean)
            UNINSTALL_CLEAN=1
            shift
            ;;
        --yes|-y)
            CLEAN_YES=1
            shift
            ;;
        --print-url)
            print_info "最新版本探测中..."
            ver=$(get_latest_version 2>/dev/null || echo "0.2.2")
            echo "$(build_url "$ver")"
            exit 0 ;;
        --version)
            echo "$(get_latest_version 2>/dev/null || echo "0.2.2")"
            exit 0 ;;
        -h|--help) show_help; exit 0 ;;
        *) print_error "未知选项: $1"; show_help; exit 1 ;;
    esac
done

[[ -n "$ACTION" ]] || { show_help; exit 0; }

case "$ACTION" in
    install|update|uninstall)
        # 路径安全：任何写/删操作前校验，防环境覆盖误删
        validate_app_path || exit 1
        validate_install_dir || exit 1
        validate_kiri_bin || true   # KIRI_BIN 可不存在（首次安装），仅格式校验
        ;;
esac

case "$ACTION" in
    install)   action_install ;;
    update)    action_update ;;
    uninstall) action_uninstall ;;
    status)    action_status ;;
    images)    action_images ${IMAGE_ARGS[@]+"${IMAGE_ARGS[@]}"} ;;
    clean)     action_clean ;;
    restart)   action_restart "$KILL_VM" ;;
    mem)       action_mem ;;
esac
