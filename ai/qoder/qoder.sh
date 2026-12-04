#!/usr/bin/env bash

# 统一管理 Qoder 全家桶的安装 / 更新 / 状态 / 卸载 / 启动（macOS）。
#
# 集成 3 个组件，每个组件都支持国内版 / 国际版：
#   work  QoderWork 工作台（DMG）
#         国际版 QoderWork.app       bundle com.qoder.work
#         国内版 QoderWork CN.app    bundle com.qoder.work.cn
#   app   Qoder 桌面版（zip）
#         国际版 Qoder.app           bundle com.qoder.app.stable
#         国内版 Qoder CN.app        bundle com.qodercn.app
#   cli   Qoder CLI（npm）
#         国际版 @qoder-ai/qodercli  命令 qodercli / qoder
#         国内版 @qodercn-ai/qoderclicn 命令 qoderclicn / qodercn
#
# 官方入口:
#   QoderWork 国际: https://download.qoder.com/qoder-work/releases/latest/
#   QoderWork 国内: https://static.qoder.com.cn/qoder-work-cn/releases/latest/
#   Qoder 国际:     https://download.qoder.com/qoder-app/releases/latest/manifest.json
#   Qoder 国内:     https://static.qoder.com.cn/qoder-app/releases/latest/manifest.json
#   Qoder CLI 国际: https://qoder.com/cli
#   Qoder CLI 国内: https://qoder.cn/cli

set -euo pipefail

# ============================ 常量 ============================

# 各组件候选 App 名称（含历史命名）。
QODER_APP_NAMES_GLOBAL=("Qoder.app")
QODER_APP_NAMES_CN=("Qoder CN.app")
QODERWORK_GLOBAL_NAMES=("QoderWork.app" "Qoder.app")
QODERWORK_CN_NAMES=("QoderWork CN.app" "QoderWorkCN.app")

# bundle id 前缀，用于区分同名的 "Qoder.app"（桌面版 / 旧版 QoderWork）。
QODER_BUNDLE_GLOBAL_PREFIX="com.qoder.app"
QODER_BUNDLE_CN_PREFIX="com.qodercn.app"
QODERWORK_BUNDLE_GLOBAL="com.qoder.work"
QODERWORK_BUNDLE_CN="com.qoder.work.cn"

SYSTEM_APP_DIR="/Applications"
USER_APP_DIR="${HOME}/Applications"

ACTION=""
COMPONENT="${QODER_COMPONENT:-work}"
COMPONENT_EXPLICIT=0
[[ -n "${QODER_COMPONENT:-}" ]] && COMPONENT_EXPLICIT=1

REGION="${QODER_REGION:-${QODERWORK_REGION:-global}}"
REGION_EXPLICIT=0
if [[ -n "${QODER_REGION:-}" || -n "${QODERWORK_REGION:-}" ]]; then
    REGION_EXPLICIT=1
fi

REGISTRY="${QODER_NPM_REGISTRY:-}"
FORCE="${QODER_FORCE_UPDATE:-${QODERWORK_FORCE_UPDATE:-0}}"
DRY_RUN=0
PRINT_URL=0
ALL=0
APP_DIR_OVERRIDE="${QODER_APP_DIR:-${QODERWORK_APP_DIR:-}}"
LOCAL_DMG="${QODER_DMG:-${QODERWORK_DMG:-}}"
LOCAL_ZIP="${QODER_ZIP:-}"
SKIP_VERIFY="${QODER_SKIP_VERIFY:-${QODERWORK_SKIP_VERIFY:-0}}"
KEEP_ARCHIVE="${QODER_KEEP_ARCHIVE:-0}"

TMP_DIR=""
MOUNT_DIR=""
MOUNTED=0
STAGING_APP=""
DOWNLOADED_ARCHIVE=""

# ============================ 日志 / 工具 ============================

log()  { printf '[qoder] %s\n' "$*"; }
warn() { printf '[qoder] warning: %s\n' "$*" >&2; }
die()  { printf '[qoder] error: %s\n' "$*" >&2; exit 1; }

command_exists() { command -v "$1" >/dev/null 2>&1; }

# PATH 里经常没有 adl，再按环境变量和仓库内固定位置探测。
resolve_adl() {
    local c
    [[ "${QODER_USE_ADL:-${AI_HUB_USE_ADL:-1}}" != "0" ]] || return 1
    if [[ -n "${ADL_PATH:-}" && -x "${ADL_PATH}" ]]; then
        printf '%s\n' "${ADL_PATH}"
        return 0
    fi
    if c=$(command -v adl 2>/dev/null) && [[ -n "$c" && -x "$c" ]]; then
        printf '%s\n' "$c"
        return 0
    fi
    local script_dir
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    for c in \
        "$script_dir/../../network/tools/adl" \
        "$script_dir/../network/tools/adl" \
        "${HOME}/.local/bin/adl" \
        "/usr/local/bin/adl" \
        "/opt/homebrew/bin/adl"
    do
        if [[ -x "$c" ]]; then
            printf '%s\n' "$(cd "$(dirname "$c")" && pwd)/$(basename "$c")"
            return 0
        fi
    done
    return 1
}

host_arch() {
    # 优先识别真实硬件，避免在 Rosetta 终端里把 Apple Silicon 误判成 x86_64。
    if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == "1" ]]; then
        printf 'arm64\n'
    else
        uname -m
    fi
}

arch_token() {
    case "$(host_arch)" in
        arm64)  printf 'arm64\n' ;;
        x86_64) printf 'x64\n' ;;
        *)      die "不支持的 macOS CPU 架构: $(host_arch)" ;;
    esac
}

# 非交互 shell 下 npm 可能不在 PATH（如 fnm 管理），尽力激活。
ensure_npm() {
    command_exists npm && return 0
    if [[ -x "$HOME/.fnm/fnm" ]]; then
        eval "$("$HOME/.fnm/fnm" env 2>/dev/null)" >/dev/null 2>&1 || true
    elif command_exists fnm; then
        eval "$(fnm env 2>/dev/null)" >/dev/null 2>&1 || true
    fi
    if ! command_exists npm; then
        local d
        for d in "$HOME"/.fnm/node-versions/*/installation/bin \
                 "$HOME"/.local/share/fnm/node-versions/*/installation/bin \
                 "$HOME/Library/Application Support/fnm/node-versions/*/installation/bin"; do
            if [[ -x "$d/npm" ]]; then export PATH="$d:$PATH"; break; fi
        done
    fi
    command_exists npm
}

usage() {
    cat <<'EOF'
用法: qoder.sh [install|update|status|uninstall|start] [组件] [选项]

组件:
  work   QoderWork 工作台（DMG，默认；work 也兼容旧名 qoderwork）
  app    Qoder 桌面版（zip）
  cli    Qoder CLI（npm）
  qoder  Qoder 桌面版 + Qoder CLI
  all    QoderWork + Qoder 桌面版 + Qoder CLI

区域:
  --region global   国际版（默认）
  --region cn       国内版

选项:
  --component NAME  等价于位置参数 [组件]
  --product NAME    兼容旧参数，语义同 --component
  --registry URL    CLI 安装/更新使用的 npm registry
  --all             对当前组件的两个区域生效（仅 status / uninstall）
  -y, --yes         已安装时强制覆盖
      --dry-run     仅打印下载地址与目标路径，不执行
      --print-url   仅打印当前组件的下载地址 / npm 包名
  -h, --help        显示帮助

环境变量:
  QODER_REGION=global|cn         区域（旧变量 QODERWORK_REGION 仍可用）
  QODER_FORCE_UPDATE=1           强制覆盖已安装版本
  QODER_APP_DIR=/path            指定 App 安装目录
  QODER_ZIP=/path                用本地 zip 安装 Qoder 桌面版
  QODER_DMG=/path                用本地 DMG 安装 QoderWork
  QODER_NPM_REGISTRY=URL         CLI 的 npm registry
  QODER_SKIP_VERIFY=1            跳过归档 / bundle 校验
  QODER_KEEP_ARCHIVE=1           安装后保留下载的归档
  QODERWORK_*                    旧变量（REGION / FORCE_UPDATE / APP_DIR / DMG）仍兼容

示例:
  qoder.sh install                                  # QoderWork 国际版（默认，兼容旧 QoderWork 安装器）
  qoder.sh install work --region cn                 # QoderWork 国内版
  qoder.sh install app --region cn                  # Qoder 桌面国内版
  qoder.sh install cli --region global              # Qoder CLI 国际版
  qoder.sh install all --region cn                  # 国内版全家桶
  qoder.sh update                                   # 更新所有已安装组件
  qoder.sh status                                   # 查看全部组件状态
  qoder.sh uninstall work --region cn               # 卸载 QoderWork 国内版
  qoder.sh uninstall --all                          # 卸载 QoderWork 两个区域
  qoder.sh uninstall all --all                      # 卸载全部组件（两个区域）
  qoder.sh start app --region cn                    # 启动 Qoder 桌面国内版
EOF
}

# ============================ 归一化 ============================

normalize_component() {
    case "${1:-work}" in
        work|qoderwork|qoder-work|workbench) printf 'work\n' ;;
        app|desktop|qoder-app|qoderapp)      printf 'app\n' ;;
        cli|qoder-cli|qodercli)              printf 'cli\n' ;;
        qoder)                               printf 'qoder\n' ;;
        all)                                 printf 'all\n' ;;
        *) die "未知组件: $1（可选 work|app|cli|qoder|all）" ;;
    esac
}

normalize_region() {
    case "${1:-global}" in
        global|intl|international|国际|国际版) printf 'global\n' ;;
        cn|china|中国|国内|国内版)             printf 'cn\n' ;;
        *) die "未知区域: $1（可选 global|cn）" ;;
    esac
}

region_label() {
    case "$1" in
        global) printf '国际版\n' ;;
        cn)     printf '国内版\n' ;;
    esac
}

# 组件 -> 实际安装单元（work / app / cli）。
component_units() {
    case "$1" in
        work)  printf 'work\n' ;;
        app)   printf 'app\n' ;;
        cli)   printf 'cli\n' ;;
        qoder) printf 'app\ncli\n' ;;
        all)   printf 'work\napp\ncli\n' ;;
        *) die "未知组件: $1" ;;
    esac
}

variant_label() {
    local p="$1" r="$2"
    case "$p" in
        work) printf 'QoderWork %s' "$(region_label "$r")" ;;
        app)  printf 'Qoder 桌面 %s' "$(region_label "$r")" ;;
        cli)  printf 'Qoder CLI %s' "$(region_label "$r")" ;;
    esac
}

# ============================ 下载源 ============================

dmg_url() {
    local r="$1" arch
    arch=$(arch_token)
    case "$r" in
        global)
            case "$arch" in
                arm64) printf 'https://download.qoder.com/qoder-work/releases/latest/QoderWork-arm64.dmg\n' ;;
                x64)   printf 'https://download.qoder.com/qoder-work/releases/latest/QoderWork-x64.dmg\n' ;;
            esac ;;
        cn)
            case "$arch" in
                arm64) printf 'https://static.qoder.com.cn/qoder-work-cn/releases/latest/QoderWorkCN-arm64.dmg\n' ;;
                x64)   printf 'https://static.qoder.com.cn/qoder-work-cn/releases/latest/QoderWorkCN-x64.dmg\n' ;;
            esac ;;
    esac
}

app_manifest_url() {
    case "$1" in
        global) printf 'https://download.qoder.com/qoder-app/releases/latest/manifest.json\n' ;;
        cn)     printf 'https://static.qoder.com.cn/qoder-app/releases/latest/manifest.json\n' ;;
    esac
}

app_artifact_id() {
    case "$(arch_token)" in
        arm64) printf 'mac-arm64\n' ;;
        x64)   printf 'mac-x64\n' ;;
    esac
}

# 清单不可用时回退到官方 latest 安装器 zip（内部仍是嵌套 payload）。
app_fallback_url() {
    local r="$1" arch
    arch=$(arch_token)
    case "$r" in
        global) printf 'https://download.qoder.com/qoder-app/releases/latest/Qoder-Installer-mac-%s.zip\n' "$arch" ;;
        cn)     printf 'https://static.qoder.com.cn/qoder-app/releases/latest/Qoder-CN-Installer-mac-%s.zip\n' "$arch" ;;
    esac
}

# 输出: version <TAB> url <TAB> sha256
resolve_qoder_app_artifact() {
    local r="$1" manifest id json="" version="" url="" sha=""
    manifest=$(app_manifest_url "$r")
    id=$(app_artifact_id)

    if command_exists jq; then
        if json=$(curl -fsSL --retry 3 --connect-timeout 15 --max-time 60 "$manifest" 2>/dev/null); then
            version=$(printf '%s' "$json" | jq -r '.version // empty' 2>/dev/null || true)
            url=$(printf '%s' "$json" | jq -r --arg id "$id" '.artifacts[]? | select(.id == $id) | .url // empty' 2>/dev/null | head -1 || true)
            sha=$(printf '%s' "$json" | jq -r --arg id "$id" '.artifacts[]? | select(.id == $id) | .sha256 // empty' 2>/dev/null | head -1 || true)
        else
            warn "无法获取 Qoder 版本清单: $manifest"
        fi
    else
        warn "未找到 jq，跳过版本清单解析，使用 latest 安装包直链"
    fi

    if [[ -z "$url" ]]; then
        url=$(app_fallback_url "$r")
    fi
    printf '%s\t%s\t%s\n' "${version:-unknown}" "$url" "$sha"
}

cli_package() {
    case "$1" in
        global) printf '@qoder-ai/qodercli\n' ;;
        cn)     printf '@qodercn-ai/qoderclicn\n' ;;
    esac
}

cli_bins() {
    case "$1" in
        global) printf 'qodercli\nqoder\n' ;;
        cn)     printf 'qoderclicn\nqodercn\n' ;;
    esac
}

# 输出该组件的下载地址（app/work）或 npm 包名（cli）。
resolve_source() {
    local unit="$1" r="$2" artifact version url sha
    case "$unit" in
        work) dmg_url "$r" ;;
        app)
            artifact=$(resolve_qoder_app_artifact "$r")
            IFS=$'\t' read -r version url sha <<< "$artifact"
            printf '%s\n' "$url"
            ;;
        cli) printf 'npm:%s\n' "$(cli_package "$r")" ;;
        *) die "未知安装单元: $unit" ;;
    esac
}

# ============================ App 查找 / 安全 ============================

app_name_candidates() {
    local p="$1" r="$2"
    case "$p-$r" in
        app-global)  printf '%s\n' "${QODER_APP_NAMES_GLOBAL[@]}" ;;
        app-cn)      printf '%s\n' "${QODER_APP_NAMES_CN[@]}" ;;
        work-global) printf '%s\n' "${QODERWORK_GLOBAL_NAMES[@]}" ;;
        work-cn)     printf '%s\n' "${QODERWORK_CN_NAMES[@]}" ;;
    esac
}

app_bundle() {
    [[ -f "$1/Contents/Info.plist" ]] || return 0
    defaults read "$1/Contents/Info.plist" CFBundleIdentifier 2>/dev/null || true
}

app_version() {
    [[ -f "$1/Contents/Info.plist" ]] || return 0
    defaults read "$1/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true
}

# 归类：app-global / app-cn / work-global / work-cn / unknown
app_kind() {
    local path="$1" name bundle
    [[ -d "$path" ]] || return 1
    name=$(basename "$path")
    bundle=$(app_bundle "$path")
    case "$bundle" in
        "$QODER_BUNDLE_CN_PREFIX"*)     printf 'app-cn\n';      return 0 ;;
        "$QODER_BUNDLE_GLOBAL_PREFIX"*) printf 'app-global\n';  return 0 ;;
        "$QODERWORK_BUNDLE_CN")         printf 'work-cn\n';     return 0 ;;
        "$QODERWORK_BUNDLE_GLOBAL")     printf 'work-global\n'; return 0 ;;
    esac
    # plist 缺失时按名称兜底。
    case "$name" in
        "Qoder CN.app")                            printf 'app-cn\n' ;;
        "QoderWork CN.app"|"QoderWorkCN.app")      printf 'work-cn\n' ;;
        "QoderWork.app")                           printf 'work-global\n' ;;
        "Qoder.app")                               printf 'app-global\n' ;;
        *) return 1 ;;
    esac
}

app_belongs_to_product() {
    local p="$1" r="$2" path="$3" kind
    kind=$(app_kind "$path" 2>/dev/null || true)
    [[ "$kind" == "$p-$r" ]]
}

# 搜索所有 App 目录，返回属于指定组件的已安装路径。
find_installed_apps() {
    local p="$1" r="$2" dir name path
    local -a dirs=("$SYSTEM_APP_DIR" "$USER_APP_DIR")
    local -a names=()
    if [[ -n "$APP_DIR_OVERRIDE" && "$APP_DIR_OVERRIDE" != "$SYSTEM_APP_DIR" && "$APP_DIR_OVERRIDE" != "$USER_APP_DIR" ]]; then
        dirs=("$APP_DIR_OVERRIDE" "${dirs[@]}")
    fi
    while IFS= read -r name; do
        [[ -n "$name" ]] && names+=("$name")
    done < <(app_name_candidates "$p" "$r")

    for dir in "${dirs[@]}"; do
        [[ -d "$dir" ]] || continue
        for name in "${names[@]}"; do
            path="$dir/$name"
            if [[ -d "$path" ]] && app_belongs_to_product "$p" "$r" "$path"; then
                printf '%s\n' "$path"
            fi
        done
    done
}

first_installed_app() {
    local p="$1" r="$2" path found=""
    while IFS= read -r path; do
        if [[ -z "$found" && -n "$path" ]]; then
            found="$path"
        fi
    done < <(find_installed_apps "$p" "$r")
    printf '%s\n' "$found"
}

# 在目录（解压目录 / DMG 挂载点）中查找预期 App。
find_app_in_dir() {
    local dir="$1" p="$2" r="$3" name found=""
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        found=$(find "$dir" -maxdepth 3 -type d -name "$name" -print -quit 2>/dev/null || true)
        if [[ -n "$found" ]]; then
            printf '%s\n' "$found"
            return 0
        fi
    done < <(app_name_candidates "$p" "$r")

    found=$(find "$dir" -maxdepth 3 -type d -name '*.app' ! -name '*Installer.app' -print -quit 2>/dev/null || true)
    if [[ -n "$found" ]]; then
        warn "未命中预期名称，使用: $(basename "$found")"
        printf '%s\n' "$found"
        return 0
    fi
    return 1
}

ensure_safe_app_path() {
    local p="$1" r="$2" path="$3" dir
    [[ -n "$path" ]] || return 1
    app_belongs_to_product "$p" "$r" "$path" || return 1
    dir=$(dirname "$path")
    if [[ "$dir" == "$SYSTEM_APP_DIR" || "$dir" == "$USER_APP_DIR" ]]; then
        return 0
    fi
    [[ -n "$APP_DIR_OVERRIDE" && "$dir" == "$APP_DIR_OVERRIDE" ]]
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

verify_app_kind() {
    local p="$1" r="$2" path="$3" kind
    kind=$(app_kind "$path" 2>/dev/null || true)
    if [[ "$kind" == "$p-$r" ]]; then
        return 0
    fi
    if [[ "$SKIP_VERIFY" == "1" ]]; then
        warn "bundle 校验未通过（期望 $p-$r，实际 ${kind:-unknown}），已按 QODER_SKIP_VERIFY=1 继续"
        return 0
    fi
    die "安装包版本不匹配：期望 $p-$r，实际 ${kind:-unknown}（$path）"
}

# ============================ 归档校验 / 下载 ============================

verify_archive() {
    local path="$1" kind="$2" size
    [[ -f "$path" ]] || die "归档不存在: $path"
    size=$(stat -f%z "$path" 2>/dev/null || echo 0)
    if (( size < 10 * 1024 * 1024 )); then
        die "归档体积异常: ${path}（${size} bytes）"
    fi
    if head -c 512 "$path" | grep -qi '<html'; then
        die "下载结果不是归档（可能是 HTML 错误页）: $path"
    fi
    [[ "$SKIP_VERIFY" == "1" ]] && return 0
    case "$kind" in
        dmg) command_exists hdiutil && hdiutil verify "$path" >/dev/null 2>&1 || die "DMG 校验失败: $path" ;;
        zip) command_exists unzip && unzip -l "$path" >/dev/null 2>&1 || die "ZIP 校验失败: $path" ;;
    esac
}

verify_sha256() {
    local path="$1" expected="$2" actual
    [[ -n "$expected" && "$SKIP_VERIFY" != "1" ]] || return 0
    actual=$(shasum -a 256 "$path" | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
        die "SHA256 校验失败: $path（期望 $expected，实际 $actual）"
    fi
    log "SHA256 校验通过"
}

download_file() {
    local url="$1" dest="$2" name dir adl_bin
    name=$(basename "$dest")
    dir=$(dirname "$dest")
    log "下载 ${name} 来源: $url"
    mkdir -p "$dir"
    if adl_bin=$(resolve_adl); then
        log "使用 adl 多线程下载（断点续传）: $adl_bin"
        if "$adl_bin" "$url" "$dir" "$name" && [[ -s "$dest" ]]; then
            return 0
        fi
        warn "adl 下载失败，回退 curl"
        rm -f -- "$dest"
    fi
    curl -fL --retry 3 --connect-timeout 15 -o "$dest" "$url"
}

# 尽力退出运行中的 App，避免覆盖运行中的 bundle 导致损坏。
quit_app_if_running() {
    local app_path="$1" bundle
    bundle=$(app_bundle "$app_path")
    if pgrep -f "$app_path" >/dev/null 2>&1; then
        log "检测到 $(basename "$app_path") 正在运行，尝试退出..."
        [[ -n "$bundle" ]] && osascript -e "tell application id \"$bundle\" to quit" >/dev/null 2>&1 || true
        sleep 2
        pkill -f "$app_path" >/dev/null 2>&1 || true
        sleep 1
    fi
}

# ============================ 清理 ============================

cleanup() {
    if [[ "${MOUNTED:-0}" -eq 1 && -n "${MOUNT_DIR:-}" ]]; then
        hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || true
    fi
    if [[ -n "${STAGING_APP:-}" && -d "${STAGING_APP:-}" ]]; then
        rm -rf -- "$STAGING_APP"
    fi
    if [[ "${KEEP_ARCHIVE:-0}" != "1" && -n "${DOWNLOADED_ARCHIVE:-}" && -f "${DOWNLOADED_ARCHIVE:-}" ]]; then
        rm -f -- "$DOWNLOADED_ARCHIVE"
    fi
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}
trap cleanup EXIT

# ============================ 原子安装 App ============================

install_app_bundle() {
    local src_app="$1" target_dir="$2" p="$3" r="$4" dest staging old
    dest="$target_dir/$(basename "$src_app")"
    [[ -d "$dest" ]] && quit_app_if_running "$dest"
    staging="$target_dir/.qoder-staging.$$"
    STAGING_APP="$staging"
    ditto "$src_app" "$staging"

    # 清理该组件已安装的兼容命名 / 其它目录旧版本，避免残留。
    while IFS= read -r old; do
        [[ -z "$old" ]] && continue
        ensure_safe_app_path "$p" "$r" "$old" || die "拒绝覆盖非预期路径: $old"
        [[ "$old" == "$dest" ]] || quit_app_if_running "$old"
        rm -rf -- "$old"
    done < <(find_installed_apps "$p" "$r")

    rm -rf -- "$dest"
    mv "$staging" "$dest"
    STAGING_APP=""
    command_exists xattr && xattr -dr com.apple.quarantine "$dest" >/dev/null 2>&1 || true
    log "安装完成: $dest"
}

# 从 Qoder 桌面 zip 中提取 App：兼容「直接 App」和「Installer.app + payload/*.zip」两种结构。
extract_qoder_app_from_zip() {
    local archive="$1" r="$2" dest_dir="$3" entry inner
    mkdir -p "$dest_dir"
    entry=$(unzip -Z1 "$archive" 2>/dev/null | grep -E '(^|/)payload/[^/]+\.zip$' | head -1 || true)
    if [[ -n "$entry" ]]; then
        inner="$dest_dir/.payload.zip"
        unzip -p "$archive" "$entry" > "$inner"
        verify_archive "$inner" zip
        unzip -o -q "$inner" -d "$dest_dir"
        rm -f -- "$inner"
    else
        unzip -o -q "$archive" -d "$dest_dir"
    fi
    find_app_in_dir "$dest_dir" app "$r"
}

# ============================ 安装：Qoder 桌面版 ============================

install_qoder_app() {
    local r="$1" force="${2:-0}" existing target_dir artifact version url sha archive_path
    existing=$(first_installed_app app "$r")
    if [[ -n "$existing" && "$force" != "1" ]] && (( DRY_RUN == 0 )); then
        log "Qoder 桌面 $(region_label "$r")已安装: ${existing}（update 或 --yes 可更新）"
        return 0
    fi
    target_dir="$([[ -n "$existing" ]] && dirname "$existing" || resolve_app_dir)"

    artifact=$(resolve_qoder_app_artifact "$r")
    IFS=$'\t' read -r version url sha <<< "$artifact"

    if (( DRY_RUN )); then
        printf 'component: app\nregion:    %s\narch:      %s\nversion:   %s\nurl:       %s\ntarget:    %s/%s\n' \
            "$r" "$(host_arch)" "$version" "$url" "$target_dir" "$(app_name_candidates app "$r" | head -1)"
        return 0
    fi

    mkdir -p "$target_dir" || die "无法创建安装目录: $target_dir"
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/qoder.XXXXXX")

    if [[ -n "$LOCAL_ZIP" ]]; then
        archive_path="$LOCAL_ZIP"
        log "使用本地 zip: $archive_path"
    else
        archive_path="$TMP_DIR/$(basename "$url")"
        DOWNLOADED_ARCHIVE="$archive_path"
        download_file "$url" "$archive_path"
    fi
    verify_archive "$archive_path" zip
    verify_sha256 "$archive_path" "$sha"

    log "解包 Qoder 桌面 $(region_label "$r")（版本 ${version}）"
    local extracted_app
    extracted_app=$(extract_qoder_app_from_zip "$archive_path" "$r" "$TMP_DIR/extract") || die "zip 中未找到 Qoder App"
    verify_app_kind app "$r" "$extracted_app"
    log "提取到: $(basename "$extracted_app")（bundle: $(app_bundle "$extracted_app")）"

    install_app_bundle "$extracted_app" "$target_dir" app "$r"
    print_app_status app "$r" || true
}

# ============================ 安装：QoderWork ============================

install_qoderwork() {
    local r="$1" force="${2:-0}" existing target_dir url archive_path mounted_app
    existing=$(first_installed_app work "$r")
    if [[ -n "$existing" && "$force" != "1" ]] && (( DRY_RUN == 0 )); then
        log "QoderWork $(region_label "$r")已安装: ${existing}（update 或 --yes 可更新）"
        return 0
    fi
    target_dir="$([[ -n "$existing" ]] && dirname "$existing" || resolve_app_dir)"
    url=$(dmg_url "$r")

    if (( DRY_RUN )); then
        printf 'component: work\nregion:    %s\narch:      %s\nurl:       %s\ntarget:    %s/%s\n' \
            "$r" "$(host_arch)" "$url" "$target_dir" "$(app_name_candidates work "$r" | head -1)"
        return 0
    fi

    mkdir -p "$target_dir" || die "无法创建安装目录: $target_dir"
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/qoder.XXXXXX")
    MOUNT_DIR="$TMP_DIR/mnt"
    mkdir -p "$MOUNT_DIR"

    if [[ -n "$LOCAL_DMG" ]]; then
        archive_path="$LOCAL_DMG"
        log "使用本地 DMG: $archive_path"
    else
        archive_path="$TMP_DIR/$(basename "$url")"
        DOWNLOADED_ARCHIVE="$archive_path"
        download_file "$url" "$archive_path"
    fi
    verify_archive "$archive_path" dmg

    log "挂载 DMG 并安装 QoderWork $(region_label "$r") 到 $target_dir"
    hdiutil attach "$archive_path" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null
    MOUNTED=1

    mounted_app=$(find_app_in_dir "$MOUNT_DIR" work "$r" || true)
    [[ -n "$mounted_app" && -d "$mounted_app" ]] || die "DMG 中未找到 QoderWork App"
    verify_app_kind work "$r" "$mounted_app"

    install_app_bundle "$mounted_app" "$target_dir" work "$r"
    print_app_status work "$r" || true
}

# ============================ 安装 / 卸载：CLI ============================

cli_first_bin() {
    local r="$1" b
    while IFS= read -r b; do
        if command_exists "$b"; then
            printf '%s\n' "$b"
            return 0
        fi
    done < <(cli_bins "$r")
    return 1
}

install_qoder_cli() {
    local r="$1" force="${2:-0}" pkg bin
    local -a args=()
    ensure_npm || die "未找到 npm，请先安装 Node.js / npm"
    pkg=$(cli_package "$r")
    bin=$(cli_first_bin "$r" || true)

    if [[ -n "$bin" && "$force" != "1" ]] && (( DRY_RUN == 0 )); then
        log "Qoder CLI $(region_label "$r")已安装: $bin（$("$bin" --version 2>/dev/null || echo '?')）"
        return 0
    fi

    args=(install -g "$pkg")
    [[ -n "$REGISTRY" ]] && args+=(--registry "$REGISTRY")

    if (( DRY_RUN )); then
        printf 'component: cli\nregion:    %s\ncommand:   npm %s\npackage:   %s\nbin:       %s\n' \
            "$r" "${args[*]}" "$pkg" "$(printf '%s / ' $(cli_bins "$r") | sed 's# / $##')"
        return 0
    fi

    log "安装 Qoder CLI $(region_label "$r"): npm ${args[*]}"
    npm "${args[@]}"
    hash -r 2>/dev/null || true
    bin=$(cli_first_bin "$r" || true)
    [[ -n "$bin" ]] || die "安装完成但未找到命令（$(printf '%s ' $(cli_bins "$r"))），检查 PATH"
    log "安装完成: $bin → $("$bin" --version 2>/dev/null || echo '?')"
}

uninstall_qoder_cli() {
    local r="$1" pkg bin path
    ensure_npm || { warn "未找到 npm，跳过 Qoder CLI $(region_label "$r") 卸载"; return 1; }
    pkg=$(cli_package "$r")
    bin=$(cli_first_bin "$r" || true)

    if [[ -z "$bin" ]]; then
        log "Qoder CLI $(region_label "$r")未安装"
        return 0
    fi

    log "卸载 Qoder CLI $(region_label "$r"): npm uninstall -g $pkg"
    npm uninstall -g "$pkg" >/dev/null 2>&1 || true
    hash -r 2>/dev/null || true

    # 兼容旧版官方二进制安装器：清理仍残留在用户目录的入口点。
    while IFS= read -r b; do
        path=$(command -v "$b" 2>/dev/null || true)
        [[ -n "$path" ]] || continue
        case "$path" in
            "$HOME/.local/bin/"*|"$HOME/.qoder/bin/"*)
                rm -f -- "$path"
                log "已删除残留入口: $path"
                ;;
            *)
                warn "命令仍存在: $path（非 npm 安装，请手动确认）"
                ;;
        esac
    done < <(cli_bins "$r")
    log "Qoder CLI $(region_label "$r")已卸载"
}

# ============================ 状态输出 ============================

print_app_status() {
    local p="$1" r="$2" path ver bundle any=0
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        any=1
        ver=$(app_version "$path")
        bundle=$(app_bundle "$path")
        printf '%s: %s\n' "$(variant_label "$p" "$r")" "$path"
        [[ -n "$ver" ]] && printf '  version: %s\n' "$ver"
        [[ -n "$bundle" ]] && printf '  bundle:  %s\n' "$bundle"
    done < <(find_installed_apps "$p" "$r")
    if (( any == 0 )); then
        printf '%s: 未安装\n' "$(variant_label "$p" "$r")"
        return 1
    fi
    return 0
}

print_cli_status() {
    local r="$1" bin ver
    bin=$(cli_first_bin "$r" || true)
    if [[ -n "$bin" ]]; then
        ver=$("$bin" --version 2>/dev/null || echo '?')
        printf '%s: %s (v%s)\n' "$(variant_label cli "$r")" "$bin" "$ver"
    else
        printf '%s: 未安装\n' "$(variant_label cli "$r")"
        return 1
    fi
}

print_unit_status() {
    local unit="$1" r="$2"
    case "$unit" in
        work) print_app_status work "$r" ;;
        app)  print_app_status app "$r" ;;
        cli)  print_cli_status "$r" ;;
    esac
}

status_units() {
    local component="$1" r="$2" unit any=0
    while IFS= read -r unit; do
        print_unit_status "$unit" "$r" && any=1
    done < <(component_units "$component")
    (( any ))
}

status_all() {
    local any=0
    print_app_status work global && any=1
    print_app_status work cn && any=1
    print_app_status app global && any=1
    print_app_status app cn && any=1
    print_cli_status global && any=1
    print_cli_status cn && any=1
    if (( any == 0 )); then
        echo "Qoder 系列均未安装"
        return 1
    fi
    return 0
}

# ============================ 卸载 / 启动 ============================

uninstall_unit() {
    local unit="$1" r="$2" path found=0
    if [[ "$unit" == "cli" ]]; then
        uninstall_qoder_cli "$r"
        return
    fi
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        ensure_safe_app_path "$unit" "$r" "$path" || die "拒绝删除非预期路径: $path"
        quit_app_if_running "$path"
        rm -rf -- "$path"
        log "已卸载: $path"
        found=1
    done < <(find_installed_apps "$unit" "$r")
    if (( found == 0 )); then
        log "$(variant_label "$unit" "$r")未安装"
    fi
}

start_unit() {
    local unit="$1" r="$2" app bin
    if [[ "$unit" == "cli" ]]; then
        bin=$(cli_first_bin "$r" || true)
        [[ -n "$bin" ]] || die "Qoder CLI $(region_label "$r")未安装"
        log "启动: $bin"
        "$bin"
        return
    fi
    app=$(first_installed_app "$unit" "$r")
    [[ -n "$app" ]] || die "$(variant_label "$unit" "$r")未安装"
    log "启动: $app"
    open "$app"
}

start_any() {
    local unit r
    for unit in app work; do
        for r in global cn; do
            if [[ -n "$(first_installed_app "$unit" "$r")" ]]; then
                start_unit "$unit" "$r"
                return 0
            fi
        done
    done
    for r in global cn; do
        if [[ -n "$(cli_first_bin "$r" || true)" ]]; then
            start_unit cli "$r"
            return 0
        fi
    done
    die "未安装任何 Qoder 组件"
}

# ============================ 分发 ============================

install_units() {
    local component="$1" r="$2" force="$3" unit
    while IFS= read -r unit; do
        case "$unit" in
            work) install_qoderwork "$r" "$force" ;;
            app)  install_qoder_app "$r" "$force" ;;
            cli)  install_qoder_cli "$r" "$force" ;;
        esac
    done < <(component_units "$component")
}

uninstall_units() {
    local component="$1" r="$2" unit
    while IFS= read -r unit; do
        uninstall_unit "$unit" "$r"
    done < <(component_units "$component")
}

status_selection() {
    local component="$1" r="$2" unit
    while IFS= read -r unit; do
        print_unit_status "$unit" "$r"
    done < <(component_units "$component")
}

start_selection() {
    local component="$1" r="$2" unit
    while IFS= read -r unit; do
        if [[ "$unit" == "cli" ]]; then
            [[ -n "$(cli_first_bin "$r" || true)" ]] || continue
        else
            [[ -n "$(first_installed_app "$unit" "$r")" ]] || continue
        fi
        start_unit "$unit" "$r"
        return 0
    done < <(component_units "$component")
    die "$(variant_label "$unit" "$r")未安装"
}

update_all_installed() {
    local r count=0
    for r in global cn; do
        if [[ -n "$(first_installed_app work "$r")" ]]; then
            log "更新已安装: $(variant_label work "$r")"
            install_qoderwork "$r" 1
            count=$((count + 1))
        fi
        if [[ -n "$(first_installed_app app "$r")" ]]; then
            log "更新已安装: $(variant_label app "$r")"
            install_qoder_app "$r" 1
            count=$((count + 1))
        fi
        if cli_first_bin "$r" >/dev/null 2>&1; then
            log "更新已安装: $(variant_label cli "$r")"
            install_qoder_cli "$r" 1
            count=$((count + 1))
        fi
    done
    if (( count == 0 )); then
        die "未安装任何 Qoder 组件，请先执行 install"
    fi
}

print_selected_urls() {
    local component="$1" r="$2" unit src
    while IFS= read -r unit; do
        src=$(resolve_source "$unit" "$r")
        case "$src" in
            npm:*) printf '%s: %s\n' "$unit" "${src#npm:}" ;;
            *)     printf '%s: %s\n' "$unit" "$src" ;;
        esac
    done < <(component_units "$component")
}

# ============================ 参数解析 ============================

while (($#)); do
    case "$1" in
        install|update|status|uninstall|start)
            [[ -z "$ACTION" ]] || die "只能指定一个操作"
            ACTION="$1"
            shift
            ;;
        work|qoderwork|qoder-work|workbench|app|desktop|qoder-app|qoderapp|cli|qoder-cli|qodercli|qoder|all)
            [[ "$COMPONENT_EXPLICIT" == "1" ]] && die "只能指定一个组件"
            COMPONENT="$1"
            COMPONENT_EXPLICIT=1
            shift
            ;;
        --component)
            [[ $# -ge 2 ]] || die "--component 需要参数"
            COMPONENT="$2"
            COMPONENT_EXPLICIT=1
            shift 2
            ;;
        --component=*)
            COMPONENT="${1#*=}"
            COMPONENT_EXPLICIT=1
            shift
            ;;
        --product)
            [[ $# -ge 2 ]] || die "--product 需要参数"
            COMPONENT="$2"
            COMPONENT_EXPLICIT=1
            shift 2
            ;;
        --product=*)
            COMPONENT="${1#*=}"
            COMPONENT_EXPLICIT=1
            shift
            ;;
        --region)
            [[ $# -ge 2 ]] || die "--region 需要参数"
            REGION="$2"
            REGION_EXPLICIT=1
            shift 2
            ;;
        --region=*)
            REGION="${1#*=}"
            REGION_EXPLICIT=1
            shift
            ;;
        --registry)
            [[ $# -ge 2 ]] || die "--registry 需要参数"
            REGISTRY="$2"
            shift 2
            ;;
        --registry=*)
            REGISTRY="${1#*=}"
            shift
            ;;
        -y|--yes)
            FORCE=1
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
        --print-url)
            PRINT_URL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "未知参数: $1（用 --help 查看用法）"
            ;;
    esac
done

COMPONENT=$(normalize_component "$COMPONENT")
REGION=$(normalize_region "$REGION")
ACTION="${ACTION:-install}"

if (( ALL )) && [[ "$ACTION" != "uninstall" && "$ACTION" != "status" ]]; then
    die "--all 仅用于 uninstall 或 status"
fi
if (( DRY_RUN )) && [[ "$ACTION" != "install" && "$ACTION" != "update" ]]; then
    die "--dry-run 仅用于 install 或 update"
fi

if (( PRINT_URL )); then
    print_selected_urls "$COMPONENT" "$REGION"
    exit 0
fi

case "$ACTION" in
    install)
        install_units "$COMPONENT" "$REGION" "$FORCE"
        ;;
    update)
        if (( COMPONENT_EXPLICIT || REGION_EXPLICIT )); then
            install_units "$COMPONENT" "$REGION" 1
        else
            update_all_installed
        fi
        ;;
    status)
        if (( ALL )); then
            status_any=0
            for r in global cn; do
                status_selection "$COMPONENT" "$r" && status_any=1
            done
            (( status_any ))
        elif (( COMPONENT_EXPLICIT || REGION_EXPLICIT )); then
            status_selection "$COMPONENT" "$REGION"
        else
            status_all
        fi
        ;;
    uninstall)
        if (( ALL )); then
            for r in global cn; do
                uninstall_units "$COMPONENT" "$r"
            done
        elif (( COMPONENT_EXPLICIT || REGION_EXPLICIT )); then
            uninstall_units "$COMPONENT" "$REGION"
        else
            # 保持旧 QoderWork 安装器 的默认行为：只卸载国际版 QoderWork。
            uninstall_units work global
        fi
        ;;
    start)
        if (( COMPONENT_EXPLICIT || REGION_EXPLICIT )); then
            start_selection "$COMPONENT" "$REGION"
        else
            start_any
        fi
        ;;
esac
