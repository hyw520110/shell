#!/usr/bin/env bash

# Install, update, inspect, or uninstall QoderWork for macOS.
# Supports two editions:
#   global - QoderWork.app      (国际版)
#   cn     - QoderWork CN.app   (国内版)
#
# Official downloads:
#   global: https://download.qoder.com/qoder-work/releases/latest/
#   cn:     https://static.qoder.com.cn/qoder-work-cn/releases/latest/

set -euo pipefail

APP_NAME_GLOBAL="QoderWork.app"
APP_NAME_GLOBAL_LEGACY="Qoder.app"
APP_NAME_CN="QoderWork CN.app"
APP_NAME_CN_LEGACY="QoderWorkCN.app"

GLOBAL_APP_NAMES=("$APP_NAME_GLOBAL" "$APP_NAME_GLOBAL_LEGACY")
CN_APP_NAMES=("$APP_NAME_CN" "$APP_NAME_CN_LEGACY")

SYSTEM_APP_DIR="/Applications"
USER_APP_DIR="${HOME}/Applications"

ACTION=""
REGION="${QODERWORK_REGION:-global}"
REGION_EXPLICIT=0
if [[ -n "${QODERWORK_REGION:-}" ]]; then
    REGION_EXPLICIT=1
fi
ALL=0
DRY_RUN=0
FORCE_UPDATE="${QODERWORK_FORCE_UPDATE:-0}"
APP_DIR_OVERRIDE="${QODERWORK_APP_DIR:-}"
LOCAL_DMG="${QODERWORK_DMG:-}"

TMP_DIR=""
MOUNT_DIR=""
MOUNTED=0
STAGING_APP=""

log() { printf '[qoderwork] %s\n' "$*"; }
warn() { printf '[qoderwork] warning: %s\n' "$*" >&2; }
die() { printf '[qoderwork] error: %s\n' "$*" >&2; exit 1; }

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
用法: qoderwork.sh [install|update|status|uninstall|start] [选项]

版本:
  --region global   国际版 QoderWork（默认，QoderWork.app）
  --region cn       国内版 QoderWork CN（QoderWork CN.app）

选项:
  --all             卸载/查看全部版本
  --dry-run         仅显示下载地址和目标路径，不下载不安装
  -h, --help        显示帮助

环境变量:
  QODERWORK_REGION=global|cn
  QODERWORK_FORCE_UPDATE=1
  QODERWORK_APP_DIR=/path
  QODERWORK_DMG=/path/to/QoderWork.dmg
  QODERWORK_SKIP_VERIFY=1

示例:
  qoderwork.sh install --region cn
  qoderwork.sh install --region global
  qoderwork.sh update
  qoderwork.sh status
  qoderwork.sh uninstall --all
EOF
}

normalize_region() {
    case "${1:-global}" in
        global|intl|international|国际|国际版) printf 'global\n' ;;
        cn|china|中国|国内|国内版) printf 'cn\n' ;;
        *) die "未知版本: $1（可选 global|cn）" ;;
    esac
}

region_label() {
    case "$1" in
        global) printf '国际版\n' ;;
        cn) printf '国内版\n' ;;
    esac
}

region_app_names() {
    case "$1" in
        global) printf '%s\n' "${GLOBAL_APP_NAMES[@]}" ;;
        cn) printf '%s\n' "${CN_APP_NAMES[@]}" ;;
    esac
}

region_primary_name() {
    case "$1" in
        global) printf '%s\n' "$APP_NAME_GLOBAL" ;;
        cn) printf '%s\n' "$APP_NAME_CN" ;;
    esac
}

region_dmg_name() {
    case "$1" in
        global) printf 'QoderWork.dmg\n' ;;
        cn) printf 'QoderWorkCN.dmg\n' ;;
    esac
}

region_dmg_url() {
    local region="$1" arch
    arch=$(host_arch)
    case "$region" in
        global)
            case "$arch" in
                arm64) printf 'https://download.qoder.com/qoder-work/releases/latest/QoderWork-arm64.dmg\n' ;;
                x86_64) printf 'https://download.qoder.com/qoder-work/releases/latest/QoderWork-x64.dmg\n' ;;
                *) die "不支持的 macOS CPU 架构: $arch" ;;
            esac
            ;;
        cn)
            case "$arch" in
                arm64) printf 'https://static.qoder.com.cn/qoder-work-cn/releases/latest/QoderWorkCN-arm64.dmg\n' ;;
                x86_64) printf 'https://static.qoder.com.cn/qoder-work-cn/releases/latest/QoderWorkCN-x64.dmg\n' ;;
                *) die "不支持的 macOS CPU 架构: $arch" ;;
            esac
            ;;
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

find_app_paths_for_region() {
    local region="$1" dir name path
    local -a dirs=("$SYSTEM_APP_DIR" "$USER_APP_DIR")
    if [[ -n "$APP_DIR_OVERRIDE" && "$APP_DIR_OVERRIDE" != "$SYSTEM_APP_DIR" && "$APP_DIR_OVERRIDE" != "$USER_APP_DIR" ]]; then
        dirs=("$APP_DIR_OVERRIDE" "${dirs[@]}")
    fi
    for dir in "${dirs[@]}"; do
        while IFS= read -r name; do
            path="$dir/$name"
            if [[ -d "$path" ]]; then
                printf '%s\n' "$path"
            fi
        done < <(region_app_names "$region")
    done
}

first_app_path_for_region() {
    local region="$1" path found=""
    while IFS= read -r path; do
        if [[ -z "$found" && -n "$path" ]]; then
            found="$path"
        fi
    done < <(find_app_paths_for_region "$region")
    printf '%s\n' "$found"
}

ensure_safe_app_path() {
    local region="$1" path="$2" name dir
    if [[ -z "$path" ]]; then
        return 1
    fi
    while IFS= read -r name; do
        if [[ "$(basename "$path")" != "$name" ]]; then
            continue
        fi
        dir=$(dirname "$path")
        if [[ "$dir" == "$SYSTEM_APP_DIR" || "$dir" == "$USER_APP_DIR" ]]; then
            return 0
        fi
        if [[ -n "$APP_DIR_OVERRIDE" && "$dir" == "$APP_DIR_OVERRIDE" ]]; then
            return 0
        fi
    done < <(region_app_names "$region")
    return 1
}

status_region() {
    local region="$1" path version bundle found=0
    while IFS= read -r path; do
        found=1
        printf '%s: %s\n' "$(region_label "$region")" "$path"
        version=$(defaults read "$path/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true)
        bundle=$(defaults read "$path/Contents/Info.plist" CFBundleIdentifier 2>/dev/null || true)
        if [[ -n "$version" ]]; then
            printf '  version: %s\n' "$version"
        fi
        if [[ -n "$bundle" ]]; then
            printf '  bundle: %s\n' "$bundle"
        fi
    done < <(find_app_paths_for_region "$region")
    if (( found == 0 )); then
        printf '%s: 未安装\n' "$(region_label "$region")"
        return 1
    fi
    return 0
}

status_all() {
    local any=0
    if status_region global; then
        any=1
    fi
    if status_region cn; then
        any=1
    fi
    if (( any == 0 )); then
        return 1
    fi
    return 0
}

verify_dmg() {
    local path="$1" size
    if [[ ! -f "$path" ]]; then
        die "DMG 不存在: $path"
    fi
    size=$(stat -f%z "$path" 2>/dev/null || echo 0)
    if (( size < 10 * 1024 * 1024 )); then
        die "DMG 体积异常: ${path}（${size} bytes）"
    fi
    if head -c 512 "$path" | grep -qi '<html'; then
        die "下载结果不是 DMG（可能是 HTML 错误页）: $path"
    fi
    if [[ "${QODERWORK_SKIP_VERIFY:-0}" != "1" ]] && command_exists hdiutil; then
        if ! hdiutil verify "$path" >/dev/null 2>&1; then
            die "DMG 校验失败: $path"
        fi
    fi
}

download_dmg() {
    local region="$1" url="$2" dmg_path="$3" name
    name=$(basename "$dmg_path")
    log "下载 $(region_label "$region") QoderWork DMG（$(host_arch)）"
    log "来源: $url"
    if command_exists adl && adl --help >/dev/null 2>&1; then
        log "使用 adl 多线程下载（断点续传）"
        if ! adl "$url" "$(dirname "$dmg_path")" "$name"; then
            warn "adl 下载失败，回退 curl"
            curl -fL --retry 3 --connect-timeout 15 -o "$dmg_path" "$url"
        fi
    else
        warn "未找到 adl，回退 curl 下载"
        curl -fL --retry 3 --connect-timeout 15 -o "$dmg_path" "$url"
    fi
}

cleanup() {
    if [[ "${MOUNTED:-0}" -eq 1 && -n "${MOUNT_DIR:-}" ]]; then
        hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || true
    fi
    if [[ -n "${STAGING_APP:-}" && -d "${STAGING_APP:-}" ]]; then
        rm -rf -- "$STAGING_APP"
    fi
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}
trap cleanup EXIT

install_region() {
    local region="$1" force="${2:-0}"
    local existing target_dir url dmg_name dmg_path mounted_app name dest staging found old
    existing=$(first_app_path_for_region "$region")
    if [[ -n "$existing" && "$force" != "1" ]]; then
        log "$(region_label "$region")已安装: ${existing}（执行 update 或设置 QODERWORK_FORCE_UPDATE=1 可更新）"
        status_region "$region" || true
        return 0
    fi

    if [[ -n "$existing" ]]; then
        target_dir=$(dirname "$existing")
    else
        target_dir=$(resolve_app_dir)
    fi
    url=$(region_dmg_url "$region")
    dmg_name=$(region_dmg_name "$region")

    if [[ "$DRY_RUN" == "1" ]]; then
        printf 'version: %s\n' "$(region_label "$region")"
        printf 'app: %s\n' "$(region_primary_name "$region")"
        printf 'url: %s\n' "$url"
        printf 'target: %s/%s\n' "$target_dir" "$(region_primary_name "$region")"
        return 0
    fi

    mkdir -p "$target_dir" || die "无法创建安装目录: $target_dir"
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/qoderwork.XXXXXX")
    MOUNT_DIR="$TMP_DIR/mnt"
    mkdir -p "$MOUNT_DIR"

    if [[ -n "$LOCAL_DMG" ]]; then
        dmg_path="$LOCAL_DMG"
        log "使用本地 DMG: $dmg_path"
    else
        dmg_path="$TMP_DIR/$dmg_name"
        download_dmg "$region" "$url" "$dmg_path"
    fi
    verify_dmg "$dmg_path"

    log "挂载 DMG 并安装 $(region_label "$region") 到 $target_dir"
    hdiutil attach "$dmg_path" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null
    MOUNTED=1

    mounted_app=""
    found=0
    while IFS= read -r name; do
        if (( found == 0 )); then
            mounted_app=$(find "$MOUNT_DIR" -maxdepth 2 -type d -name "$name" -print -quit 2>/dev/null || true)
            if [[ -n "$mounted_app" ]]; then
                found=1
            fi
        fi
    done < <(region_app_names "$region")

    if [[ -z "$mounted_app" || ! -d "$mounted_app" ]]; then
        die "DMG 中未找到 $(region_primary_name "$region")"
    fi

    dest="$target_dir/$(basename "$mounted_app")"
    staging="$target_dir/.qoderwork-staging.$$"
    STAGING_APP="$staging"
    ditto "$mounted_app" "$staging"

    while IFS= read -r old; do
        if [[ -z "$old" ]]; then
            continue
        fi
        ensure_safe_app_path "$region" "$old" || die "拒绝覆盖非预期路径: $old"
        rm -rf -- "$old"
    done < <(find_app_paths_for_region "$region")

    rm -rf -- "$dest"
    mv "$staging" "$dest"
    STAGING_APP=""
    log "安装完成: $dest"
    status_region "$region" || true
}

uninstall_region() {
    local region="$1" path found=0
    while IFS= read -r path; do
        if [[ -z "$path" ]]; then
            continue
        fi
        ensure_safe_app_path "$region" "$path" || die "拒绝删除非预期路径: $path"
        rm -rf -- "$path"
        log "已卸载 $(region_label "$region"): $path"
        found=1
    done < <(find_app_paths_for_region "$region")
    if (( found == 0 )); then
        log "$(region_label "$region")未安装"
    fi
}

start_region() {
    local region="$1" app
    app=$(first_app_path_for_region "$region")
    if [[ -z "$app" ]]; then
        die "$(region_label "$region")未安装"
    fi
    log "启动 $(region_label "$region"): $app"
    open "$app"
}

start_action() {
    if (( REGION_EXPLICIT )); then
        start_region "$REGION"
        return
    fi
    if [[ -n "$(first_app_path_for_region cn)" ]]; then
        start_region cn
        return
    fi
    if [[ -n "$(first_app_path_for_region global)" ]]; then
        start_region global
        return
    fi
    die "未安装任何 QoderWork 版本"
}

update() {
    local -a regions=()
    local r
    if (( REGION_EXPLICIT )); then
        regions=("$REGION")
    else
        if [[ -n "$(first_app_path_for_region global)" ]]; then
            regions+=("global")
        fi
        if [[ -n "$(first_app_path_for_region cn)" ]]; then
            regions+=("cn")
        fi
    fi
    if (( ${#regions[@]} == 0 )); then
        die "未安装任何 QoderWork 版本，请先执行 install"
    fi
    for r in "${regions[@]}"; do
        install_region "$r" 1
    done
}

while (($#)); do
    case "$1" in
        install|update|status|uninstall|start)
            if [[ -n "$ACTION" ]]; then
                die "只能指定一个操作"
            fi
            ACTION="$1"
            shift
            ;;
        --region)
            if [[ $# -lt 2 ]]; then
                die "--region 需要参数"
            fi
            REGION="$2"
            REGION_EXPLICIT=1
            shift 2
            ;;
        --region=*)
            REGION="${1#*=}"
            REGION_EXPLICIT=1
            shift
            ;;
        --all)
            ALL=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "未知参数: $1"
            ;;
    esac
done

ACTION="${ACTION:-install}"
REGION=$(normalize_region "$REGION")

if (( ALL )) && [[ "$ACTION" != "uninstall" && "$ACTION" != "status" ]]; then
    die "--all 仅用于 uninstall 或 status"
fi
if (( DRY_RUN )) && [[ "$ACTION" != "install" && "$ACTION" != "update" ]]; then
    die "--dry-run 仅用于 install 或 update"
fi

case "$ACTION" in
    install)
        install_region "$REGION" "$FORCE_UPDATE"
        ;;
    update)
        update
        ;;
    status)
        if (( ALL )); then
            status_all
        elif (( REGION_EXPLICIT )); then
            status_region "$REGION"
        else
            status_all
        fi
        ;;
    uninstall)
        if (( ALL )); then
            uninstall_region global
            uninstall_region cn
        else
            uninstall_region "$REGION"
        fi
        ;;
    start)
        start_action
        ;;
esac
