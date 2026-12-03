#!/usr/bin/env bash

# 一键安装 / 更新 / 查看 / 卸载 Qoder IDE（macOS）。
#
# 官方下载页: https://qoder.com/zh/download#ide
# 下载源（按 CPU 架构选择）:
#   arm64: https://download.qoder.com/release/latest/Qoder-IDE-darwin-arm64.dmg
#   x64:   https://download.qoder.com/release/latest/Qoder-IDE-darwin-x64.dmg
#
# 用法:
#   install-qoder-ide.sh [install|update|status|uninstall|start] [选项]
#
# 选项:
#   -y, --yes         已安装时强制覆盖（update 等价于 install --yes）
#       --dry-run     仅打印下载地址与目标路径，不下载不安装
#       --print-url   仅打印当前架构的下载地址并退出
#   -h, --help        显示帮助
#
# 环境变量:
#   QODER_IDE_FORCE_UPDATE=1   强制覆盖已安装版本
#   QODER_IDE_APP_DIR=/path    指定安装目录（默认 /Applications，无权限则 ~/Applications）
#   QODER_IDE_DMG=/path        使用本地 DMG 安装，跳过下载
#   QODER_IDE_SKIP_VERIFY=1    跳过 hdiutil verify 校验
#   QODER_IDE_KEEP_DMG=1       安装后保留下载的 DMG（默认删除）

set -euo pipefail

APP_NAME="Qoder IDE.app"
# 兼容历史/可能的命名：在 DMG 与已安装目录中按顺序查找。
APP_NAME_CANDIDATES=("Qoder IDE.app" "Qoder.app")

SYSTEM_APP_DIR="/Applications"
USER_APP_DIR="${HOME}/Applications"

ACTION=""
FORCE="${QODER_IDE_FORCE_UPDATE:-0}"
DRY_RUN=0
PRINT_URL=0
APP_DIR_OVERRIDE="${QODER_IDE_APP_DIR:-}"
LOCAL_DMG="${QODER_IDE_DMG:-}"
KEEP_DMG="${QODER_IDE_KEEP_DMG:-0}"

TMP_DIR=""
MOUNT_DIR=""
MOUNTED=0
STAGING_APP=""
DOWNLOADED_DMG=""

log()  { printf '[qoder-ide] %s\n' "$*"; }
warn() { printf '[qoder-ide] warning: %s\n' "$*" >&2; }
die()  { printf '[qoder-ide] error: %s\n' "$*" >&2; exit 1; }

command_exists() { command -v "$1" >/dev/null 2>&1; }

host_arch() {
    # 优先识别真实硬件，避免在 Rosetta 终端里把 Apple Silicon 误判成 x86_64。
    if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == "1" ]]; then
        printf 'arm64\n'
    else
        uname -m
    fi
}

usage() {
    cat <<'EOF'
用法: install-qoder-ide.sh [install|update|status|uninstall|start] [选项]

操作:
  install    安装 Qoder IDE（默认；已安装则跳过，加 --yes 强制覆盖）
  update     更新到最新版（等价于 install --yes）
  status     查看安装状态与版本
  uninstall  卸载 Qoder IDE（仅删除预期路径下的 App）
  start      启动已安装的 Qoder IDE

选项:
  -y, --yes       已安装时强制覆盖
      --dry-run   仅打印下载地址与目标路径
      --print-url 仅打印当前架构的下载地址
  -h, --help      显示帮助

环境变量:
  QODER_IDE_FORCE_UPDATE=1   强制覆盖已安装版本
  QODER_IDE_APP_DIR=/path    指定安装目录
  QODER_IDE_DMG=/path        使用本地 DMG
  QODER_IDE_SKIP_VERIFY=1    跳过 DMG 校验
  QODER_IDE_KEEP_DMG=1       安装后保留 DMG

示例:
  install-qoder-ide.sh
  install-qoder-ide.sh update
  install-qoder-ide.sh status
  install-qoder-ide.sh --print-url
EOF
}

dmg_url() {
    local arch
    arch=$(host_arch)
    case "$arch" in
        arm64)  printf 'https://download.qoder.com/release/latest/Qoder-IDE-darwin-arm64.dmg\n' ;;
        x86_64) printf 'https://download.qoder.com/release/latest/Qoder-IDE-darwin-x64.dmg\n' ;;
        *)      die "不支持的 macOS CPU 架构: $arch" ;;
    esac
}

dmg_filename() {
    local arch
    arch=$(host_arch)
    case "$arch" in
        arm64)  printf 'Qoder-IDE-darwin-arm64.dmg\n' ;;
        x86_64) printf 'Qoder-IDE-darwin-x64.dmg\n' ;;
        *)      die "不支持的 macOS CPU 架构: $arch" ;;
    esac
}

resolve_app_dir() {
    if [[ -n "$APP_DIR_OVERRIDE" ]]; then
        printf '%s\n' "$APP_DIR_OVERRIDE"
    elif [[ -w "$SYSTEM_APP_DIR" ]]; then
        printf '%s\n' "$SYSTEM_APP_DIR"
    else
        printf '%s\n' "$USER_APP_DIR"
    fi
}

# 列出所有预期的 App 路径（已存在的）。
find_app_paths() {
    local dir name path
    local -a dirs=("$SYSTEM_APP_DIR" "$USER_APP_DIR")
    if [[ -n "$APP_DIR_OVERRIDE" && "$APP_DIR_OVERRIDE" != "$SYSTEM_APP_DIR" && "$APP_DIR_OVERRIDE" != "$USER_APP_DIR" ]]; then
        dirs=("$APP_DIR_OVERRIDE" "${dirs[@]}")
    fi
    for dir in "${dirs[@]}"; do
        for name in "${APP_NAME_CANDIDATES[@]}"; do
            path="$dir/$name"
            if [[ -d "$path" ]]; then
                printf '%s\n' "$path"
            fi
        done
    done
}

first_app_path() {
    local path found=""
    while IFS= read -r path; do
        if [[ -z "$found" && -n "$path" ]]; then
            found="$path"
        fi
    done < <(find_app_paths)
    printf '%s\n' "$found"
}

ensure_safe_app_path() {
    local path="$1" name dir
    [[ -n "$path" ]] || return 1
    for name in "${APP_NAME_CANDIDATES[@]}"; do
        if [[ "$(basename "$path")" == "$name" ]]; then
            dir=$(dirname "$path")
            if [[ "$dir" == "$SYSTEM_APP_DIR" || "$dir" == "$USER_APP_DIR" ]]; then
                return 0
            fi
            if [[ -n "$APP_DIR_OVERRIDE" && "$dir" == "$APP_DIR_OVERRIDE" ]]; then
                return 0
            fi
        fi
    done
    return 1
}

get_app_version() {
    local path="$1"
    defaults read "$path/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true
}

get_app_bundle() {
    local path="$1"
    defaults read "$path/Contents/Info.plist" CFBundleIdentifier 2>/dev/null || true
}

status_cmd() {
    local path version bundle found=0
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        found=1
        printf '已安装: %s\n' "$path"
        version=$(get_app_version "$path")
        bundle=$(get_app_bundle "$path")
        [[ -n "$version" ]] && printf '  version: %s\n' "$version"
        [[ -n "$bundle"  ]] && printf '  bundle:  %s\n' "$bundle"
    done < <(find_app_paths)
    if (( found == 0 )); then
        printf '未安装\n'
        return 1
    fi
    return 0
}

verify_dmg() {
    local path="$1" size
    [[ -f "$path" ]] || die "DMG 不存在: $path"
    size=$(stat -f%z "$path" 2>/dev/null || echo 0)
    if (( size < 10 * 1024 * 1024 )); then
        die "DMG 体积异常: ${path}（${size} bytes）"
    fi
    if head -c 512 "$path" | grep -qi '<html'; then
        die "下载结果不是 DMG（可能是 HTML 错误页）: $path"
    fi
    if [[ "${QODER_IDE_SKIP_VERIFY:-0}" != "1" ]] && command_exists hdiutil; then
        if ! hdiutil verify "$path" >/dev/null 2>&1; then
            die "DMG 校验失败: $path"
        fi
    fi
}

download_dmg() {
    local url="$1" dmg_path="$2" name
    name=$(basename "$dmg_path")
    log "下载 Qoder IDE DMG（$(host_arch)）"
    log "来源: $url"
    if command_exists adl && adl --help >/dev/null 2>&1; then
        log "使用 adl 多线程下载（断点续传）"
        if ! adl "$url" "$(dirname "$dmg_path")" "$name"; then
            warn "adl 下载失败，回退 curl"
            curl -fL --retry 3 --connect-timeout 15 -o "$dmg_path" "$url"
        fi
    else
        curl -fL --retry 3 --connect-timeout 15 -o "$dmg_path" "$url"
    fi
}

# 尽力退出正在运行的 App，避免覆盖运行中的 Electron bundle 导致损坏。
quit_app_if_running() {
    local app_path="$1" bundle
    bundle=$(get_app_bundle "$app_path")
    if [[ -n "$bundle" ]]; then
        if pgrep -f "$app_path" >/dev/null 2>&1; then
            log "检测到 Qoder IDE 正在运行，尝试退出..."
            osascript -e "tell application id \"$bundle\" to quit" >/dev/null 2>&1 || true
            sleep 2
            pkill -f "$app_path" >/dev/null 2>&1 || true
            sleep 1
        fi
    fi
}

cleanup() {
    if [[ "${MOUNTED:-0}" -eq 1 && -n "${MOUNT_DIR:-}" ]]; then
        hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || true
    fi
    if [[ -n "${STAGING_APP:-}" && -d "${STAGING_APP:-}" ]]; then
        rm -rf -- "$STAGING_APP"
    fi
    if [[ -z "${KEEP_DMG:-0}" || "${KEEP_DMG:-0}" != "1" ]]; then
        if [[ -n "${DOWNLOADED_DMG:-}" && -f "${DOWNLOADED_DMG:-}" ]]; then
            rm -f -- "$DOWNLOADED_DMG"
        fi
    fi
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}
trap cleanup EXIT

install_cmd() {
    local force="${1:-0}"
    local existing target_dir url dmg_name dmg_path mounted_app name dest staging old

    existing=$(first_app_path)
    if [[ -n "$existing" && "$force" != "1" ]]; then
        log "Qoder IDE 已安装: ${existing}（执行 update 或加 --yes / QODER_IDE_FORCE_UPDATE=1 可更新）"
        status_cmd || true
        return 0
    fi

    if [[ -n "$existing" ]]; then
        target_dir=$(dirname "$existing")
    else
        target_dir=$(resolve_app_dir)
    fi
    url=$(dmg_url)
    dmg_name=$(dmg_filename)

    if (( DRY_RUN )); then
        printf 'arch:   %s\n' "$(host_arch)"
        printf 'app:    %s\n' "$APP_NAME"
        printf 'url:    %s\n' "$url"
        printf 'target: %s/%s\n' "$target_dir" "$APP_NAME"
        return 0
    fi

    mkdir -p "$target_dir" || die "无法创建安装目录: $target_dir"
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/qoder-ide.XXXXXX")
    MOUNT_DIR="$TMP_DIR/mnt"
    mkdir -p "$MOUNT_DIR"

    if [[ -n "$LOCAL_DMG" ]]; then
        dmg_path="$LOCAL_DMG"
        log "使用本地 DMG: $dmg_path"
    else
        dmg_path="$TMP_DIR/$dmg_name"
        DOWNLOADED_DMG="$dmg_path"
        download_dmg "$url" "$dmg_path"
    fi
    verify_dmg "$dmg_path"

    log "挂载 DMG 并安装到 $target_dir"
    hdiutil attach "$dmg_path" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null
    MOUNTED=1

    mounted_app=""
    for name in "${APP_NAME_CANDIDATES[@]}"; do
        mounted_app=$(find "$MOUNT_DIR" -maxdepth 2 -type d -name "$name" -print -quit 2>/dev/null || true)
        [[ -n "$mounted_app" ]] && break
    done
    # 兜底：未命中预期命名时取 DMG 中第一个 .app。
    if [[ -z "$mounted_app" || ! -d "$mounted_app" ]]; then
        mounted_app=$(find "$MOUNT_DIR" -maxdepth 2 -type d -name "*.app" -print -quit 2>/dev/null || true)
        [[ -n "$mounted_app" ]] && warn "DMG 中未找到预期名称，使用: $(basename "$mounted_app")"
    fi
    if [[ -z "$mounted_app" || ! -d "$mounted_app" ]]; then
        die "DMG 中未找到 Qoder IDE App"
    fi

    dest="$target_dir/$(basename "$mounted_app")"

    # 若目标已存在（覆盖安装），先退出运行中的实例。
    if [[ -d "$dest" ]]; then
        quit_app_if_running "$dest"
    fi

    staging="$target_dir/.qoder-ide-staging.$$"
    STAGING_APP="$staging"
    ditto "$mounted_app" "$staging"

    # 清理所有预期命名的旧安装（含兼容命名），确保不残留。
    while IFS= read -r old; do
        [[ -z "$old" ]] && continue
        ensure_safe_app_path "$old" || die "拒绝覆盖非预期路径: $old"
        rm -rf -- "$old"
    done < <(find_app_paths)

    rm -rf -- "$dest"
    mv "$staging" "$dest"
    STAGING_APP=""
    log "安装完成: $dest"

    # 隔离属性会导致首次打开提示“已损坏”，下载的 DMG 安装通常无需处理，这里仅提示。
    if command_exists xattr; then
        xattr -dr com.apple.quarantine "$dest" >/dev/null 2>&1 || true
    fi

    status_cmd || true
}

uninstall_cmd() {
    local path found=0
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        ensure_safe_app_path "$path" || die "拒绝删除非预期路径: $path"
        quit_app_if_running "$path"
        rm -rf -- "$path"
        log "已卸载: $path"
        found=1
    done < <(find_app_paths)
    if (( found == 0 )); then
        log "Qoder IDE 未安装"
    fi
}

start_cmd() {
    local app
    app=$(first_app_path)
    [[ -n "$app" ]] || die "Qoder IDE 未安装"
    log "启动: $app"
    open "$app"
}

while (($#)); do
    case "$1" in
        install|update|status|uninstall|start)
            [[ -z "$ACTION" ]] || die "只能指定一个操作"
            ACTION="$1"; shift ;;
        -y|--yes)
            FORCE=1; shift ;;
        --dry-run)
            DRY_RUN=1; shift ;;
        --print-url)
            PRINT_URL=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            die "未知参数: $1（用 --help 查看用法）" ;;
    esac
done

if (( PRINT_URL )); then
    dmg_url
    exit 0
fi

ACTION="${ACTION:-install}"

if (( DRY_RUN )) && [[ "$ACTION" != "install" && "$ACTION" != "update" ]]; then
    die "--dry-run 仅用于 install 或 update"
fi

case "$ACTION" in
    install) install_cmd "$FORCE" ;;
    update)  install_cmd 1 ;;
    status)  status_cmd ;;
    uninstall) uninstall_cmd ;;
    start)   start_cmd ;;
esac
