#!/usr/bin/env bash
#
# 脚本名称: gimp.sh
# 功能说明: 一键安装/卸载 GIMP（官方 3.2 系列发行版），并为图片批量添加倾斜平铺水印
#   - macOS: 按 CPU 架构下载分架构 DMG，安装到 /Applications/Gimp.app
#   - Linux: 下载官方 AppImage，安装到 $INSTALL_DIR/gimp（默认 ~/.local/bin/gimp）
#   - 下载优先使用 adl（本机可用时），回退 curl / wget；下载后做 SHA256 校验
#   - 幂等: 已安装且版本与锁定版本一致时直接返回，不重复下载
#   - 默认下载到用户下载目录 $HOME/Downloads，安装成功后清理安装包
#   - watermark: 通过 GIMP 3 Script-Fu 批处理生成倾斜平铺水印副本（不覆盖原图/已有输出）
#     支持本地图片与 http/https 网络图片；水印文本、角度、疏密、字号、深浅等均可参数化传入
#     输出采用同目录临时文件原子落盘，失败不留下半成品；支持 --dry-run 预检参数与路径
#
# 作者: ops
# 日期: 2026-12-27
# 版本: 1.0.0
#
# 安装模式: binary（下载官方发行版二进制包）
#
# 用法:
#   bash gimp.sh                         # 未安装则安装；已安装则选择更新或卸载
#   bash gimp.sh install                 # 安装
#   bash gimp.sh update                  # 强制更新到锁定版本
#   bash gimp.sh uninstall               # 卸载（无需确认，-y/--yes 兼容保留）
#   bash gimp.sh status                  # 只读检查（与 --check 等价）
#   bash gimp.sh watermark -i PATH -t TEXT # 生成倾斜平铺水印副本
#   bash gimp.sh --help                  # 帮助
#
# 环境变量:
#   GIMP_VERSION      锁定版本（默认 3.2.8；系列 URL 自动推导为 v3.2，换 3.3.x 需同步 GIMP_BASE_URL）
#   GIMP_BASE_URL     资源基础 URL（默认 https://download.gimp.org/gimp/v<major.minor>）
#   DOWNLOAD_DIR      下载目录（默认 $HOME/Downloads）
#   INSTALL_DIR       Linux 下 AppImage 安装目录（默认 $HOME/.local/bin，root 建议 /usr/local/bin）
#   GIMP_WM_TIMEOUT   水印批处理超时秒数（默认 300）
#
# 退出码: 0 成功 / 1 执行失败 / 2 参数错误

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GIMP_VERSION="${GIMP_VERSION:-3.2.8}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
case "$(uname -s)" in
    Darwin) OS="macos" ;;
    Linux)
        OS="linux"
        INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"
        ;;
    *) OS="" ;;
esac

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

# 全局开关（main 解析后赋值，函数里按需读取）
DRY_RUN=0
REINSTALL=0
SKIP_CHECKSUM=0
FORCE_ACTION=0
PURGE_DATA=0
JSON_OUTPUT=0

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gimp-install.XXXXXX")"
WM_TMP_OUTPUT=""
MOUNTED_VOLUME=""
VERIFIED_SHA256=""
cleanup() {
    local rc=$?
    if [[ -n "$MOUNTED_VOLUME" ]] && command_exists hdiutil; then
        hdiutil detach "$MOUNTED_VOLUME" >/dev/null 2>&1 || true
        MOUNTED_VOLUME=""
    fi
    if [[ -n "$WM_TMP_OUTPUT" && ( -e "$WM_TMP_OUTPUT" || -L "$WM_TMP_OUTPUT" ) ]]; then
        rm -f "$WM_TMP_OUTPUT" || true
    fi
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR" || true
    fi
    return $rc
}
trap cleanup EXIT

require_supported_os() {
    [[ -n "$OS" ]] || error_exit "不支持的操作系统: $(uname -s)（仅支持 macOS / Linux）"
}

# 统一依赖检查：缺少必需命令时集中报错，而不是执行到一半才失败
check_dependencies() {
    local stage="$1"
    case "$stage" in
        download)
            if ! command_exists curl && ! command_exists wget && [[ -z "$(find_adl || true)" ]]; then
                error_exit "缺少下载工具：需要 adl、curl 或 wget 之一"
            fi
            if [[ "$SKIP_CHECKSUM" -ne 1 ]] && ! command_exists sha256sum && ! command_exists shasum; then
                error_exit "缺少 SHA256 校验工具（sha256sum / shasum）；如确需跳过校验请显式加 --skip-checksum"
            fi
            if [[ "$OS" == "macos" ]]; then
                command_exists hdiutil || error_exit "缺少 hdiutil（macOS 系统自带），无法挂载 DMG"
                command_exists ditto || error_exit "缺少 ditto（macOS 系统自带），无法复制应用"
                if ! command_exists defaults && ! command_exists plutil; then
                    error_exit "缺少 defaults / plutil，无法读取应用版本"
                fi
            else
                command_exists cp || error_exit "缺少 cp 命令"
                command_exists chmod || error_exit "缺少 chmod 命令"
            fi
            ;;
        watermark)
            command_exists file || log_warn "未找到 file，将跳过输出文件类型校验"
            ;;
    esac
}

usage() {
    cat <<'USAGE'
GIMP 一键安装/卸载与图片水印脚本（官方 3.2 系列，macOS / Linux）

用法:
  bash gimp.sh                        未安装则安装；已安装则选择更新或卸载
  bash gimp.sh install                安装
  bash gimp.sh update                 强制更新到锁定版本
  bash gimp.sh uninstall              卸载（无需确认；--purge 同时清理用户数据）
  bash gimp.sh uninstall --yes        同上（-y/--yes 仅为兼容旧调用保留）
  bash gimp.sh status [--json]        只读检查安装状态（与 --check 等价）
  bash gimp.sh --check                只读检查安装状态与版本漂移
  bash gimp.sh watermark -i PATH -t TEXT
                                      生成倾斜平铺水印副本（不覆盖原图）
  bash gimp.sh --help                 本帮助

通用选项:
  -I, --install      安装
  -U, --update       强制更新到锁定版本
  -u, --uninstall    卸载
  -S, --status       查看状态
  -h, --help         显示帮助
  -R, --reinstall    已安装也强制重新下载并安装
  -k, --skip-checksum 跳过 SHA256 校验
  -F, --force        强制关闭正在运行的 GIMP 后继续
  -P, --purge        卸载时同时删除用户配置与数据目录
  -j, --json         配合 status/--check，stdout 仅输出单行 JSON
  -D, --dry-run      配合 install，打印将执行的步骤而不下载/安装
  -y, --yes          兼容旧调用保留，卸载不再需要该参数

watermark 参数（均可选，除输入图片）:
  -i, --input PATH      输入图片（本地路径或 http/https URL）
  -o, --output PATH     输出图片完整路径
  -d, --output-dir DIR  输出目录
  -n, --output-name NAME 输出文件名
  -t, --text TEXT       水印文本（默认: 仅入职发薪专用）
  -a, --angle DEGREES   倾斜角度（默认: -25）
  -c, --count NUMBER    基准水印块数量（默认: 20）
  -s, --spacing RATIO   间距倍率（默认: 0.6）
  -f, --font-size PX    字号（默认: 0，按画幅自动）
  -r, --font-ratio PCT  自动字号占图片宽度的比例（默认: 3.0）
  -p, --opacity PCT     不透明度（默认: 35）
  -C, --color COLOR     颜色（默认: 90,90,90）
  -w, --overwrite       允许覆盖已有输出

示例:
  bash gimp.sh watermark -i ~/Documents/photo.jpg --font-ratio 3.0 --spacing 0.6 --opacity 35
  bash gimp.sh watermark -i https://example.com/photo.jpg --output-name protected.jpg
  bash gimp.sh watermark -i ~/Documents/photo.jpg --output-name marked-print.jpg
  bash gimp.sh watermark -i ~/Documents/photo.jpg --font-size 36 --opacity 35

环境变量:
  GIMP_VERSION   锁定版本（默认 3.2.8）
  GIMP_BASE_URL  资源基础 URL（默认 https://download.gimp.org/gimp/v<major.minor>）
  DOWNLOAD_DIR   下载目录（默认 $HOME/Downloads）
  INSTALL_DIR    Linux AppImage 安装目录（默认 $HOME/.local/bin）

安装模式: binary（下载官方发行版，SHA256 校验，下载优先 adl，回退 curl/wget）
退出码:   0 成功 / 1 执行失败 / 2 参数错误
USAGE
}

# 推导资源基础 URL: 3.2.8 -> https://download.gimp.org/gimp/v3.2
base_url() {
    local series
    series="$(printf '%s' "$GIMP_VERSION" | cut -d. -f1-2)"
    printf '%s' "${GIMP_BASE_URL:-https://download.gimp.org/gimp/v${series}}"
}

# 检测 adl（优先下载通道，回退 curl/wget）；未找到返回非零
find_adl() {
    command -v adl 2>/dev/null
}

# 下载文件: adl 优先，失败回退 curl，再回退 wget
# 先下载到 <文件名>.part，成功后原子改名为目标文件，避免半成品留在下载目录
# download_file <url> <目标目录> <文件名>
download_file() {
    local url="$1" target_dir="$2" filename="$3"
    local adl_cmd part final
    mkdir -p "$target_dir" || error_exit "创建下载目录失败: ${target_dir}"
    final="${target_dir%/}/${filename}"
    part="${final}.part"
    rm -f "$part"
    adl_cmd="$(find_adl || true)"
    if [[ -n "$adl_cmd" ]]; then
        log_info "使用 adl 下载: ${filename} -> ${target_dir}/"
        if "$adl_cmd" "$url" "$target_dir" "$filename"; then
            if [[ -s "$final" ]]; then
                return 0
            fi
            log_warn "adl 产物为空，回退 curl/wget"
        else
            log_warn "adl 下载失败，回退 curl/wget"
        fi
        rm -f "$final"
    fi
    if command_exists curl; then
        log_info "使用 curl 下载: ${filename}"
        if ! curl -fL --retry 3 --connect-timeout 30 -o "$part" "$url"; then
            if command_exists wget; then
                log_info "curl 失败，回退 wget"
                rm -f "$part"
                wget -O "$part" "$url" \
                    || { rm -f "$part"; error_exit "所有下载源均不可用（adl/curl/wget）: ${url}"; }
            else
                rm -f "$part"
                error_exit "curl 下载失败且 wget 不可用: ${url}"
            fi
        fi
    else
        command_exists wget || error_exit "curl / wget / adl 均不可用，无法下载"
        log_info "使用 wget 下载: ${filename}"
        wget -O "$part" "$url" || { rm -f "$part"; error_exit "wget 下载失败: ${url}"; }
    fi
    [[ -s "$part" ]] || { rm -f "$part"; error_exit "下载文件为空: ${final}"; }
    mv -f "$part" "$final" || { rm -f "$part"; error_exit "下载文件落盘失败: ${final}"; }
    return 0
}

# 计算文件 SHA256（缺少工具时返回非零）
sha256_of() {
    local file="$1"
    if command_exists sha256sum; then
        sha256sum "$file" | awk '{print $1}'
    elif command_exists shasum; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        return 1
    fi
}

# SHA256 校验: 从同目录下载 SHA256SUMS 比对
verify_sha256() {
    local file="$1" filename="$2" url_dir="$3"
    local sums="${TMP_DIR}/SHA256SUMS" expected actual
    if command_exists curl; then
        curl -fL --retry 2 -o "$sums" "${url_dir}/SHA256SUMS" \
            || error_exit "SHA256SUMS 下载失败: ${url_dir}/SHA256SUMS"
    elif command_exists wget; then
        wget -O "$sums" "${url_dir}/SHA256SUMS" \
            || error_exit "SHA256SUMS 下载失败: ${url_dir}/SHA256SUMS"
    else
        error_exit "curl / wget 均不可用，无法下载 SHA256SUMS"
    fi
    [[ -s "$sums" ]] || error_exit "SHA256SUMS 为空: ${url_dir}/SHA256SUMS"
    expected="$(awk -v f="$filename" '{ h=$1; name=$NF; sub(/^\*/, "", name); if (name==f) { print h; exit } }' "$sums")"
    [[ -n "$expected" ]] || error_exit "SHA256SUMS 中未找到 ${filename} 的校验值"
    if [[ "$SKIP_CHECKSUM" -eq 1 ]]; then
        log_warn "已按 --skip-checksum 跳过 SHA256 校验（期望值 ${expected}，未验证）"
        return 0
    fi
    if ! actual="$(sha256_of "$file")"; then
        error_exit "未找到 sha256sum / shasum，无法校验 ${filename}；如确需跳过请显式加 --skip-checksum"
    fi
    actual="$(printf '%s' "$actual" | tr 'A-F' 'a-f')"
    expected="$(printf '%s' "$expected" | tr 'A-F' 'a-f')"
    [[ "$actual" == "$expected" ]] || error_exit "SHA256 校验失败: ${filename}（期望 ${expected}，实际 ${actual}）"
    log_info "SHA256 校验通过: ${filename}"
    VERIFIED_SHA256="$actual"
}

# 规范路径（尽量解析符号链接与 ../）；用于判断输出与输入是否同一文件
canonical_path() {
    local p="$1" dir base
    if command_exists realpath; then
        realpath "$p" 2>/dev/null && return 0
    fi
    base="$(basename "$p")"
    dir="$(dirname "$p")"
    while [[ ! -d "$dir" && "$dir" != "/" && -n "$dir" && "$dir" != "." ]]; do
        base="$(basename "$dir")/${base}"
        dir="$(dirname "$dir")"
    done
    if [[ -d "$dir" ]]; then
        printf '%s/%s\n' "$(cd "$dir" && pwd -P)" "$base"
    else
        printf '%s/%s\n' "$dir" "$base"
    fi
}

# GIMP 进程是否正在运行
gimp_running() {
    pgrep -f 'Gimp.app|/gimp( |$)' >/dev/null 2>&1
}

# 安装/卸载前确认 GIMP 未在运行；交互可询问退出，非交互要求 --force
ensure_not_running() {
    local action="$1" ans
    gimp_running || return 0
    if [[ "$FORCE_ACTION" -eq 1 ]]; then
        log_warn "检测到 GIMP 正在运行（--force 继续${action}，可能导致文件占用）"
        return 0
    fi
    if [[ -t 0 ]]; then
        printf '检测到 GIMP 正在运行，是否尝试退出后继续%s？(y/N): ' "$action"
        read -r ans || ans=""
        if [[ "$ans" == "y" || "$ans" == "Y" ]]; then
            if [[ "$OS" == "macos" ]]; then
                osascript -e 'tell application "Gimp" to quit' >/dev/null 2>&1 || true
            else
                pkill -TERM -f 'Gimp.app|/gimp( |$)' >/dev/null 2>&1 || true
            fi
            local i
            for i in 1 2 3 4 5; do
                gimp_running || { log_info "GIMP 已退出"; return 0; }
                sleep 1
            done
            error_exit "GIMP 仍在运行，请手动退出后重试（或加 --force 强制继续）"
        fi
        error_exit "已取消${action}"
    fi
    error_exit "检测到 GIMP 正在运行，请先退出；非交互环境可显式加 --force 继续${action}"
}

# ---------- macOS ----------

mac_app_path="/Applications/Gimp.app"

mac_installed_version() {
    [[ -d "$mac_app_path" ]] || return 1
    if command_exists defaults; then
        defaults read "$mac_app_path/Contents/Info" CFBundleShortVersionString 2>/dev/null || return 1
    else
        # plutil 兜底（defaults 与 plutil 均为 macOS 自带）
        plutil -p "$mac_app_path/Contents/Info.plist" 2>/dev/null \
            | grep 'CFBundleShortVersionString' | sed 's/.*=> *"//; s/"$//' || return 1
    fi
}

mount_dmg() {
    local dmg="$1" out
    out="$(hdiutil attach "$dmg" -nobrowse -readonly -noverify 2>/dev/null | grep -o '/Volumes/.*' | tail -1 || true)"
    if [[ -z "$out" ]]; then
        log_warn "-noverify 快速挂载失败，重试完整挂载"
        out="$(hdiutil attach "$dmg" -nobrowse -readonly 2>/dev/null | grep -o '/Volumes/.*' | tail -1 || true)"
    fi
    [[ -n "$out" ]] || return 1
    printf '%s' "$out"
}

# macOS 原子安装：挂载 → 复制到临时 App → 校验 → 备份旧版 → 替换 → 验证 → 清理/回滚
install_macos() {
    local arch dmg_file url mounted app_src installed
    local staging backup staged_ver restored
    case "$(uname -m)" in
        arm64)  arch="arm64" ;;
        x86_64) arch="x86_64" ;;
        *) error_exit "不支持的 macOS 架构: $(uname -m)" ;;
    esac
    dmg_file="gimp-${GIMP_VERSION}-${arch}.dmg"
    url="$(base_url)/macos/${dmg_file}"

    if installed="$(mac_installed_version 2>/dev/null)"; then
        if [[ "$installed" == "$GIMP_VERSION" && "$REINSTALL" -ne 1 ]]; then
            log_info "GIMP ${installed} 已安装 (${mac_app_path})，跳过安装"
            return 0
        fi
        [[ "$REINSTALL" -eq 1 ]] || log_warn "版本漂移: 已安装 ${installed}，脚本锁定 ${GIMP_VERSION}；将安装锁定版本（不静默升级/降级）"
    else
        log_info "GIMP 未安装"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_info "dry-run: 将下载 ${url}，校验 SHA256 后安装到 ${mac_app_path}（未执行）"
        return 0
    fi

    check_dependencies download
    ensure_not_running "安装/升级"

    log_info "下载 ${dmg_file} -> ${DOWNLOAD_DIR}/"
    download_file "$url" "$DOWNLOAD_DIR" "$dmg_file"
    verify_sha256 "${DOWNLOAD_DIR}/${dmg_file}" "$dmg_file" "$(base_url)/macos"

    mounted="$(mount_dmg "${DOWNLOAD_DIR}/${dmg_file}" || true)"
    [[ -n "$mounted" && -d "$mounted" ]] || error_exit "DMG 挂载失败: ${DOWNLOAD_DIR}/${dmg_file}"
    MOUNTED_VOLUME="$mounted"

    app_src="$(find "$mounted" -maxdepth 2 -name '*.app' -print -quit)"
    [[ -n "$app_src" ]] || error_exit "DMG 中未找到 .app: ${mounted}"

    # 临时副本与备份放在临时目录，避免被 Spotlight/Launchpad 识别为已安装的 App
    staging="${TMP_DIR}/Gimp.app.new"
    backup="${TMP_DIR}/Gimp.app.bak"
    restored=0

    rm -rf "$staging" 2>/dev/null || true
    log_info "复制应用到临时位置: ${staging}"
    if ! ditto "$app_src" "$staging" 2>/dev/null; then
        log_warn "ditto 复制到临时位置失败，尝试 sudo"
        if ! sudo ditto "$app_src" "$staging"; then
            rm -rf "$staging" 2>/dev/null || true
            error_exit "安装失败: 无法复制应用到临时位置（旧版本未被修改）"
        fi
    fi

    # 校验临时副本结构
    if [[ ! -d "${staging}/Contents" ]]; then
        rm -rf "$staging" 2>/dev/null || true
        error_exit "临时副本结构校验失败（缺少 Contents 目录），旧版本未被修改"
    fi
    staged_ver="$(defaults read "${staging}/Contents/Info" CFBundleShortVersionString 2>/dev/null \
        || plutil -p "${staging}/Contents/Info.plist" 2>/dev/null | sed -n 's/.*CFBundleShortVersionString.*=> *"\(.*\)".*/\1/p' | head -1)"
    [[ -n "$staged_ver" ]] || log_warn "未能读取临时副本版本号"
    if [[ -n "$staged_ver" && "$staged_ver" != "$GIMP_VERSION" ]]; then
        rm -rf "$staging" 2>/dev/null || true
        error_exit "DMG 内应用版本 ${staged_ver} 与锁定版本 ${GIMP_VERSION} 不一致，旧版本未被修改"
    fi
    if command_exists codesign; then
        if codesign --verify --deep --strict "$staging" >/dev/null 2>&1; then
            log_info "应用签名校验通过"
        else
            log_warn "应用签名校验未通过（可能为未签名/adhoc 构建），继续安装"
        fi
    fi

    # 备份旧版本（重命名为 .bak.<时间戳>）
    if [[ -d "$mac_app_path" ]]; then
        log_info "备份旧版本: ${backup}"
        if ! mv "$mac_app_path" "$backup" 2>/dev/null; then
            if ! sudo mv "$mac_app_path" "$backup"; then
                rm -rf "$staging" 2>/dev/null || true
                error_exit "安装失败: 无法备份旧版本 ${mac_app_path}（旧版本保持原样）"
            fi
        fi
    fi

    # 原子替换（跨分区时回退为 ditto 复制）
    log_info "安装到 ${mac_app_path} ..."
    if ! mv "$staging" "$mac_app_path" 2>/dev/null; then
        if ! sudo mv "$staging" "$mac_app_path" 2>/dev/null; then
            ditto "$staging" "$mac_app_path" 2>/dev/null \
                || sudo ditto "$staging" "$mac_app_path" 2>/dev/null || true
        fi
    fi
    if [[ ! -d "$mac_app_path" ]]; then
        log_error "替换失败，尝试回滚旧版本"
        if [[ -d "$backup" ]]; then
            restore_mac_backup "$backup" "$mac_app_path" && restored=1
        fi
        rm -rf "$staging" 2>/dev/null || true
        error_exit "安装失败: ${mac_app_path} 不存在（回滚${restored}）"
    fi

    # 验证新版本
    installed="$(mac_installed_version 2>/dev/null || true)"
    if [[ -z "$installed" || "$installed" != "$GIMP_VERSION" ]]; then
        log_error "新版本校验失败（实际 ${installed:-未知}，期望 ${GIMP_VERSION}），回滚旧版本"
        rm -rf "$mac_app_path" 2>/dev/null || sudo rm -rf "$mac_app_path" 2>/dev/null || true
        if [[ -d "$backup" ]]; then
            restore_mac_backup "$backup" "$mac_app_path" && restored=1 && log_warn "已恢复旧版本"
        fi
        error_exit "新版本校验失败（无法读取版本号）；已回滚=${restored}"
    fi

    # 在删除备份前完成最终健康检查，检查失败仍可回滚旧版本
    if ! verify_gimp_install "$mac_app_path"; then
        log_error "最终健康检查失败，回滚旧版本"
        rm -rf "$mac_app_path" 2>/dev/null || sudo rm -rf "$mac_app_path" 2>/dev/null || true
        if [[ -d "$backup" ]]; then
            restore_mac_backup "$backup" "$mac_app_path" && restored=1
        fi
        error_exit "GIMP 安装健康检查失败（已回滚=${restored}）"
    fi

    # 成功后删除备份、清理其余旧版本残留并卸载 DMG
    if [[ -d "$backup" ]]; then
        rm -rf "$backup" 2>/dev/null || sudo rm -rf "$backup" 2>/dev/null || true
    fi
    cleanup_old_macos_versions
    hdiutil detach "$mounted" >/dev/null 2>&1 || true
    MOUNTED_VOLUME=""

    rm -f "${DOWNLOAD_DIR}/${dmg_file}"
    log_info "安装包已清理: ${DOWNLOAD_DIR}/${dmg_file}"

    log_info "安装完成: GIMP ${installed} (${mac_app_path})"
    log_info "验证: open -a Gimp 或 ls ${mac_app_path}/Contents/MacOS/"
    return 0
}

# 列出当前目标之外仍存在的 GIMP 应用（旧版本 / 上次升级残留的备份与临时目录）
list_other_macos_gimp_apps() {
    local dir app bid
    for dir in /Applications "$HOME/Applications"; do
        [[ -d "$dir" ]] || continue
        for app in "$dir"/[Gg][Ii][Mm][Pp]*.app \
                   "$dir"/.Gimp.app.bak "$dir"/.Gimp.app.bak.* \
                   "$dir"/.Gimp.app.new "$dir"/.Gimp.app.new.*; do
            [[ -e "$app" || -L "$app" ]] || continue
            [[ "$app" == "$mac_app_path" ]] && continue
            printf '%s\n' "$app"
        done
    done
    # 按 Bundle ID 兜底扫描其它位置/其它命名的 GIMP 应用
    for dir in /Applications "$HOME/Applications" "$HOME/Desktop" "$HOME/Downloads"; do
        [[ -d "$dir" ]] || continue
        while IFS= read -r app; do
            [[ -n "$app" ]] || continue
            [[ "$app" == "$mac_app_path" ]] && continue
            bid="$(defaults read "${app}/Contents/Info" CFBundleIdentifier 2>/dev/null || true)"
            case "$bid" in
                org.gimp.gimp*) printf '%s\n' "$app" ;;
            esac
        done < <(find "$dir" -maxdepth 3 -name '*.app' 2>/dev/null)
    done
}

# 刷新 Launchpad/Dock 缓存，并清理历史 .Gimp.app.bak* 残留分组图标
refresh_launchpad() {
    [[ "$OS" == "macos" ]] || return 0
    if command_exists killall; then
        killall Launchpad >/dev/null 2>&1 || true
        killall Dock >/dev/null 2>&1 || true
        sleep 1
    fi
    # macOS 12 的 Launchpad 把分组名持久化在 com.apple.dock.launchpad/db/db；
    # 仅 killall Dock 不会清掉历史 .Gimp.app.bak* 分组，这里定点删除孤儿分组并保留其中的真实应用。
    local lp_db="" candidate
    for candidate in \
        "$(dirname "${TMPDIR:-/tmp}")/0/com.apple.dock.launchpad/db/db" \
        "$HOME/Library/Application Support/Dock/"*.db; do
        [[ -f "$candidate" ]] || continue
        if command_exists sqlite3 && sqlite3 "$candidate" \
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='groups';" 2>/dev/null | grep -q 1; then
            lp_db="$candidate"
            break
        fi
    done
    if [[ -n "$lp_db" ]] && command_exists sqlite3; then
        local ids id sql
        ids="$(sqlite3 "$lp_db" "SELECT item_id FROM groups WHERE title LIKE '%.Gimp.app.bak%';" 2>/dev/null || true)"
        for id in $ids; do
            [[ "$id" =~ ^[0-9]+$ ]] || continue
            sql="UPDATE items SET parent_id=(SELECT parent_id FROM items WHERE rowid=${id}) \
                 WHERE parent_id IN (SELECT rowid FROM items WHERE parent_id=${id}) AND type=4; \
                 DELETE FROM groups WHERE item_id IN (SELECT rowid FROM items WHERE parent_id=${id}); \
                 DELETE FROM items WHERE parent_id IN (SELECT rowid FROM items WHERE parent_id=${id}); \
                 DELETE FROM groups WHERE item_id=${id}; \
                 DELETE FROM items WHERE rowid=${id};"
            sqlite3 "$lp_db" "$sql" >/dev/null 2>&1 \
                || log_warn "Launchpad 残留分组清理失败: ${id}"
        done
        # 备份包内嵌的 Python.framework/Versions/*/Resources/Python.app 会被 Launchpad
        # 误索引为独立「Python」应用；按 bookmark 中残留的 .Gimp.app.bak 路径定点移除。
        local bad_apps
        bad_apps="$(sqlite3 "$lp_db" \
            "SELECT item_id FROM apps WHERE instr(lower(hex(bookmark)), '2e47696d702e6170702e62616b')>0;" 2>/dev/null || true)"
        for id in $bad_apps; do
            [[ "$id" =~ ^[0-9]+$ ]] || continue
            sqlite3 "$lp_db" "DELETE FROM items WHERE rowid=${id};" >/dev/null 2>&1 \
                || log_warn "Launchpad 残留应用清理失败: ${id}"
        done
    fi
    if command_exists killall; then
        killall Dock >/dev/null 2>&1 || true
    fi
}

# 从备份恢复旧版本（跨分区时使用 ditto）
restore_mac_backup() {
    local backup="$1" target="$2"
    if mv "$backup" "$target" 2>/dev/null; then
        return 0
    fi
    if sudo mv "$backup" "$target" 2>/dev/null; then
        return 0
    fi
    if ditto "$backup" "$target" 2>/dev/null || sudo ditto "$backup" "$target" 2>/dev/null; then
        rm -rf "$backup" 2>/dev/null || true
        return 0
    fi
    return 1
}

cleanup_old_macos_versions() {
    local app removed_any=0
    while IFS= read -r app; do
        [[ -n "$app" ]] || continue
        log_info "清理旧版本/残留: ${app}"
        if ! rm -rf "$app" 2>/dev/null; then
            sudo rm -rf "$app" 2>/dev/null || log_warn "清理失败（权限不足）: ${app}"
        fi
        removed_any=1
    done < <(list_other_macos_gimp_apps | sort -u)
    if [[ "$removed_any" -eq 1 ]]; then
        refresh_launchpad
    fi
    return 0
}

uninstall_macos() {
    local removed=0 p
    if [[ "$OS" == "macos" ]]; then
        ensure_not_running "卸载"
    fi
    # 主目标与其它所有 GIMP 应用（旧版本、备份、上次升级残留）一并卸载
    for p in "$mac_app_path" "$HOME/Applications/Gimp.app"; do
        if [[ -e "$p" || -L "$p" ]]; then
            rm -rf "$p" 2>/dev/null || { log_warn "普通权限删除失败，尝试 sudo: $p"; sudo rm -rf "$p" || error_exit "卸载失败: ${p}（普通权限与 sudo 均失败）"; }
            log_info "已卸载: $p"
            removed=1
        fi
    done
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        [[ -e "$p" || -L "$p" ]] || continue
        log_info "发现旧版本/残留，一并卸载: $p"
        rm -rf "$p" 2>/dev/null || sudo rm -rf "$p" 2>/dev/null || { log_warn "卸载失败（权限不足）: $p"; continue; }
        removed=1
    done < <(list_other_macos_gimp_apps | sort -u)
    if [[ "$removed" -eq 1 ]]; then
        refresh_launchpad
    fi
    if [[ "$PURGE_DATA" -eq 1 ]]; then
        for p in "$HOME/.config/GIMP" "$HOME/Library/Application Support/GIMP" "$HOME/Library/Caches/GIMP"; do
            if [[ -d "$p" ]]; then
                rm -rf "$p" 2>/dev/null || sudo rm -rf "$p" 2>/dev/null || true
                log_info "已清理用户数据: $p"
            fi
        done
    fi
    if [[ "$removed" -eq 0 ]]; then
        # 即使文件已不在，也刷新一次 Launchpad，清掉历史残留图标
        refresh_launchpad
        log_info "GIMP 未安装（/Applications 与 ~/Applications 均无 GIMP 应用），无需卸载（已刷新 Launchpad 缓存）"
        return 0
    fi
    if [[ "$PURGE_DATA" -ne 1 ]]; then
        log_info "用户数据保留在 ~/.config/GIMP 与 ~/Library/Application Support/GIMP（--purge 可一并清理）"
    fi
    return 0
}

# ---------- Linux ----------

linux_arch() {
    case "$(uname -m)" in
        x86_64|AMD64) printf 'x86_64' ;;
        aarch64|arm64) printf 'aarch64' ;;
        *) error_exit "不支持的 Linux 架构: $(uname -m)" ;;
    esac
}

# 尽力探测某 GIMP 二进制的版本号（无 FUSE 时 AppImage 无法自执行，返回空）
gimp_version_of() {
    local bin="$1" ver
    [[ -x "$bin" ]] || return 1
    ver="$("$bin" --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)"
    [[ -n "$ver" ]] || return 1
    printf '%s' "$ver"
}

# 旁车文件：记录安装版本与校验值，规避无 FUSE 时无法执行 AppImage 读取版本
linux_version_file() { printf '%s/gimp.version' "${INSTALL_DIR%/}"; }
linux_sha_file()     { printf '%s/gimp.sha256' "${INSTALL_DIR%/}"; }

# 已安装版本：优先读旁车文件，回退二进制探测；都不可用返回非零
linux_installed_version() {
    local target="$1" vf ver
    vf="$(linux_version_file)"
    if [[ -f "$vf" ]]; then
        ver="$(tr -d '[:space:]' < "$vf" 2>/dev/null || true)"
        if [[ -n "$ver" ]]; then
            printf '%s' "$ver"
            return 0
        fi
    fi
    gimp_version_of "$target"
}

# 系统 PATH 中是否存在 gimp（用于 status 提示，非本脚本安装路径）
system_gimp_version() {
    local bin ver
    command -v gimp >/dev/null 2>&1 || return 1
    bin="$(command -v gimp)"
    [[ "$bin" == "${INSTALL_DIR%/}/gimp" ]] && return 1
    ver="$(gimp --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)"
    [[ -n "$ver" ]] || return 1
    printf '%s' "$ver"
}

install_linux() {
    local arch file url target installed backup restored=0 runtime
    arch="$(linux_arch)"
    file="GIMP-${GIMP_VERSION}-${arch}.AppImage"
    url="$(base_url)/linux/${file}"
    target="${INSTALL_DIR%/}/gimp"
    local tmp_target="${target}.tmp.$$"

    if [[ -x "$target" ]]; then
        installed="$(linux_installed_version "$target" 2>/dev/null || true)"
        if [[ "$REINSTALL" -ne 1 ]]; then
            if [[ -z "$installed" ]]; then
                log_warn "GIMP 已安装 (${target}) 但版本未知（缺旁车文件且无法探测）；使用 --reinstall 可强制重装"
                return 0
            fi
            if [[ "$installed" == "$GIMP_VERSION" ]]; then
                log_info "GIMP ${installed} 已安装 (${target})，跳过安装"
                return 0
            fi
            log_warn "版本漂移: 已安装 ${installed}，脚本锁定 ${GIMP_VERSION}；将安装锁定版本（不静默升级/降级）"
        fi
    else
        log_info "GIMP 未安装"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_info "dry-run: 将下载 ${url}，校验 SHA256 后安装到 ${target}（未执行）"
        return 0
    fi

    check_dependencies download
    ensure_not_running "安装/升级"
    log_info "下载 ${file} -> ${DOWNLOAD_DIR}/"
    download_file "$url" "$DOWNLOAD_DIR" "$file"
    verify_sha256 "${DOWNLOAD_DIR}/${file}" "$file" "$(base_url)/linux"

    mkdir -p "$INSTALL_DIR" || error_exit "创建安装目录失败: ${INSTALL_DIR}"
    rm -f "$tmp_target"
    cp "${DOWNLOAD_DIR}/${file}" "$tmp_target" || error_exit "复制到 ${tmp_target} 失败（目录不可写？）"
    chmod +x "$tmp_target" || { rm -f "$tmp_target"; error_exit "chmod +x 失败: ${tmp_target}"; }
    [[ -s "$tmp_target" ]] || { rm -f "$tmp_target"; error_exit "临时安装文件为空"; }
    backup="${target}.bak.$(date '+%Y%m%d%H%M%S').$$"
    if [[ -e "$target" || -L "$target" ]]; then
        mv "$target" "$backup" || { rm -f "$tmp_target"; error_exit "无法备份旧版本: ${target}"; }
    fi
    if ! mv -f "$tmp_target" "$target"; then
        rm -f "$tmp_target" 2>/dev/null || true
        if [[ -e "$backup" || -L "$backup" ]]; then mv "$backup" "$target" 2>/dev/null || true; fi
        error_exit "原子替换失败，旧版本已尝试恢复: ${target}"
    fi

    runtime="$(gimp_version_of "$target" 2>/dev/null || true)"
    if [[ -n "$runtime" && "$runtime" != "$GIMP_VERSION" ]]; then
        log_error "新版本运行检查失败（实际 ${runtime}，期望 ${GIMP_VERSION}），回滚旧版本"
        rm -f "$target" 2>/dev/null || true
        if [[ -e "$backup" || -L "$backup" ]]; then
            mv "$backup" "$target" 2>/dev/null || true
            restored=1
        fi
        error_exit "GIMP 安装健康检查失败（已回滚=${restored}）"
    fi

    if ! printf '%s\n' "$GIMP_VERSION" > "$(linux_version_file)" 2>/dev/null; then
        log_warn "无法写入版本旁车文件: $(linux_version_file)"
    fi
    if [[ -n "$VERIFIED_SHA256" ]]; then
        if ! printf '%s\n' "$VERIFIED_SHA256" > "$(linux_sha_file)" 2>/dev/null; then
            log_warn "无法写入 SHA256 旁车文件: $(linux_sha_file)"
        fi
    fi

    verify_gimp_install "$target" || {
        log_error "GIMP 安装健康检查失败，回滚旧版本"
        rm -f "$target" 2>/dev/null || true
        if [[ -e "$backup" || -L "$backup" ]]; then
            mv "$backup" "$target" 2>/dev/null || true
            restored=1
        fi
        error_exit "GIMP 安装健康检查失败（已回滚=${restored}）"
    }
    rm -f "$backup" 2>/dev/null || true
    # 清理历史残留（旧备份 / 临时文件）
    local stale
    for stale in "${target}".bak.* "${target}".tmp.*; do
        [[ -e "$stale" || -L "$stale" ]] || continue
        log_info "清理旧版本/残留: ${stale}"
        rm -f "$stale" 2>/dev/null || sudo rm -f "$stale" 2>/dev/null || true
    done

    rm -f "${DOWNLOAD_DIR}/${file}"
    log_info "安装包已清理: ${DOWNLOAD_DIR}/${file}"

    case ":${PATH}:" in
        *":${INSTALL_DIR}:") ;;
        *) log_warn "${INSTALL_DIR} 不在 PATH，终端请执行: export PATH=\"${INSTALL_DIR}:\$PATH\"（已写入 ~/.profile 则重新登录即可）" ;;
    esac

    log_info "安装完成: GIMP ${GIMP_VERSION} (${target})"
    log_info "验证: ${target} --version；若系统缺少 FUSE，可执行 ${target} --appimage-extract 解包运行"
    return 0
}

uninstall_linux() {
    local target="${INSTALL_DIR%/}/gimp" p
    if [[ ! -e "$target" && ! -L "$target" ]]; then
        log_info "GIMP 未安装（${target} 不存在），无需卸载"
        return 0
    fi
    ensure_not_running "卸载"
    rm -f "$target" || { log_warn "普通权限删除失败，尝试 sudo"; sudo rm -f "$target" || error_exit "卸载失败: ${target}（普通权限与 sudo 均失败）"; }
    local stale
    for stale in "${target}".bak.* "${target}".tmp.*; do
        [[ -e "$stale" || -L "$stale" ]] || continue
        rm -f "$stale" 2>/dev/null || sudo rm -f "$stale" 2>/dev/null || true
        log_info "已清理旧版本/残留: ${stale}"
    done
    rm -f "$(linux_version_file)" "$(linux_sha_file)" 2>/dev/null || true
    if [[ "$PURGE_DATA" -eq 1 ]]; then
        for p in "$HOME/.config/GIMP" "$HOME/.cache/gimp"; do
            if [[ -d "$p" ]]; then
                rm -rf "$p" 2>/dev/null || sudo rm -rf "$p" 2>/dev/null || true
                log_info "已清理用户数据: $p"
            fi
        done
    else
        log_info "用户数据保留在 ~/.config/GIMP（--purge 可一并清理）"
    fi
    log_info "已卸载 GIMP (${target})"
    return 0
}

# ---------- status / check（只读） ----------

# 输出 JSON 字符串值，避免路径或版本中的引号、反斜杠破坏 --json 输出。
json_escape() {
    printf '%s' "$1" | awk 'BEGIN { ORS="" }
        {
            gsub(/\\/, "\\\\");
            gsub(/"/, "\\\"");
            gsub(/\r/, "\\r");
            if (NR > 1) printf "\\n";
            printf "%s", $0;
        }'
}

do_check() {
    local installed="" target="" state="" checksum_ok="" path="" source=""
    if [[ "$OS" == "macos" ]]; then
        path="$mac_app_path"
        installed="$(mac_installed_version 2>/dev/null || true)"
        if [[ -n "$installed" ]]; then
            state="installed"
        else
            state="not-installed"
        fi
        source="dmg"
    else
        target="${INSTALL_DIR%/}/gimp"
        path="$target"
        if [[ -x "$target" ]]; then
            installed="$(linux_installed_version "$target" 2>/dev/null || true)"
            if [[ -n "$installed" ]]; then
                state="installed"
            else
                state="installed-version-unknown"
            fi
            local sf expected actual
            sf="$(linux_sha_file)"
            if [[ -f "$sf" ]]; then
                expected="$(tr -d '[:space:]' < "$sf" 2>/dev/null || true)"
                actual="$(sha256_of "$target" 2>/dev/null || true)"
                if [[ -n "$expected" && -n "$actual" ]]; then
                    if [[ "$(printf '%s' "$actual" | tr 'A-F' 'a-f')" == "$(printf '%s' "$expected" | tr 'A-F' 'a-f')" ]]; then
                        checksum_ok="true"
                    else
                        checksum_ok="false"
                    fi
                fi
            fi
        elif installed="$(system_gimp_version 2>/dev/null || true)" && [[ -n "$installed" ]]; then
            state="system-installed"
        else
            state="not-installed"
        fi
        source="appimage"
    fi

    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        local drift="false"
        if [[ -n "$installed" && "$installed" != "$GIMP_VERSION" ]]; then drift="true"; fi
        local cs="null"
        if [[ "$checksum_ok" == "true" ]]; then cs="true"; elif [[ "$checksum_ok" == "false" ]]; then cs="false"; fi
        local j_os j_state j_version j_locked j_path j_source
        j_os="$(json_escape "$OS")"
        j_state="$(json_escape "$state")"
        j_version="$(json_escape "$installed")"
        j_locked="$(json_escape "$GIMP_VERSION")"
        j_path="$(json_escape "$path")"
        j_source="$(json_escape "$source")"
        printf '{"os":"%s","state":"%s","installed":%s,"version":"%s","locked":"%s","drift":%s,"checksum_ok":%s,"path":"%s","source":"%s"}\n' \
            "$j_os" "$j_state" "$([[ "$state" == installed || "$state" == installed-version-unknown ]] && echo true || echo false)" \
            "$j_version" "$j_locked" "$drift" "$cs" "$j_path" "$j_source"
        return 0
    fi

    log_info "脚本锁定版本: ${GIMP_VERSION}"
    case "$state" in
        installed)
            log_info "已安装: GIMP ${installed} (${path})"
            [[ "$installed" == "$GIMP_VERSION" ]] || log_warn "版本漂移: 已安装 ${installed} ≠ 锁定 ${GIMP_VERSION}（可用 GIMP_VERSION=${installed} 对齐，或执行 install --reinstall）"
            ;;
        installed-version-unknown)
            log_info "已安装: GIMP 版本未知 (${path})（缺少旁车文件且无法探测，可用 --reinstall 重装）"
            ;;
        system-installed)
            log_info "系统 gimp: ${installed}（非本脚本安装，安装路径 ${path}）"
            ;;
        *)
            log_info "未安装（${path} 不存在）"
            ;;
    esac
    if [[ "$checksum_ok" == "false" ]]; then
        log_warn "已安装文件 SHA256 与安装时记录的校验值不一致（文件可能损坏或被替换）"
    elif [[ "$checksum_ok" == "true" ]]; then
        log_info "已安装文件 SHA256 校验通过"
    fi
    if [[ "$OS" == "macos" ]]; then
        local old_app
        while IFS= read -r old_app; do
            [[ -n "$old_app" ]] || continue
            log_warn "检测到残留的旧版本/备份: ${old_app}（执行 update 或 install --reinstall 会自动清理）"
        done < <(list_other_macos_gimp_apps)
    fi
    return 0
}

# ---------- watermark（基于 GIMP 3 Script-Fu 批处理） ----------

# watermark 默认参数
WM_INPUT=""
WM_OUTPUT=""
WM_OUTPUT_DIR=""
WM_OUTPUT_NAME=""
WM_SRC_FILE=""
WM_SRC_BASE=""
WM_TEXT="仅入职发薪专用"
WM_ANGLE="-25"
WM_COUNT="20"
WM_SPACING="0.6"
WM_OPACITY="35"
WM_FONT_SIZE="0"
WM_FONT_RATIO="3.0"
WM_COLOR="90,90,90"
WM_OVERWRITE=0
WM_DRY_RUN=0
WM_TIMEOUT="${GIMP_WM_TIMEOUT:-300}"

usage_error() {
    log_error "$1"
    usage
    exit 2
}

# 转义 Scheme 字符串中的反斜杠、双引号与换行，避免水印文本破坏脚本
scheme_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n\r' '  '
}

find_gimp_bin() {
    local bin
    if [[ "$OS" == "macos" ]]; then
        for bin in /Applications/Gimp.app/Contents/MacOS/gimp-3.2 \
                   /Applications/Gimp.app/Contents/MacOS/gimp; do
            [[ -x "$bin" ]] && { printf '%s' "$bin"; return 0; }
        done
    else
        for bin in "${INSTALL_DIR%/}/gimp" "$(command -v gimp 2>/dev/null || true)"; do
            [[ -x "$bin" ]] && { printf '%s' "$bin"; return 0; }
        done
    fi
    return 1
}

# 安装后的统一健康检查：macOS 必须匹配 Info.plist 和锁定版本；Linux
# 能执行 AppImage 时严格校验版本，缺少 FUSE 时保留安装并给出明确告警。
verify_gimp_install() {
    local path="$1" actual bin runtime
    if [[ "$OS" == "macos" ]]; then
        actual="$(mac_installed_version 2>/dev/null || true)"
        if [[ -z "$actual" || "$actual" != "$GIMP_VERSION" ]]; then
            log_error "GIMP 安装健康检查失败：实际版本 ${actual:-未知}，期望 ${GIMP_VERSION}"
            return 1
        fi
        bin="$(find_gimp_bin 2>/dev/null || true)"
        if [[ -n "$bin" ]]; then
            runtime="$(gimp_version_of "$bin" 2>/dev/null || true)"
            if [[ -n "$runtime" && "$runtime" != "$GIMP_VERSION" ]]; then
                log_error "GIMP 可执行文件版本 ${runtime} 与锁定版本 ${GIMP_VERSION} 不一致"
                return 1
            fi
        else
            log_error "GIMP 安装健康检查失败：未找到可执行文件 (${path})"
            return 1
        fi
        return 0
    fi

    if [[ ! -x "$path" ]]; then
        log_error "GIMP 安装健康检查失败：文件不可执行 (${path})"
        return 1
    fi
    runtime="$(gimp_version_of "$path" 2>/dev/null || true)"
    if [[ -n "$runtime" ]]; then
        if [[ "$runtime" != "$GIMP_VERSION" ]]; then
            log_error "GIMP 可执行文件版本 ${runtime} 与锁定版本 ${GIMP_VERSION} 不一致"
            return 1
        fi
        log_info "GIMP 运行健康检查通过: ${runtime}"
    else
        log_warn "GIMP AppImage 无法执行版本检查，可能缺少 FUSE；文件已完成 SHA256 校验，可使用 --appimage-extract 验证运行"
    fi
}

# 生成参数化 Script-Fu：text angle-deg count spacing opacity font-size font-ratio color
# GIMP 3 的数组型 PDB 返回值形如 (#(id ...))，必须用 wm-first 先解出向量再 vector-ref，
# 直接对返回值做 cadr/car 会触发 "car: argument 1 must be: pair"
# write_watermark_scm <scm文件> <文本> <角度> <数量> <间距倍率> <不透明度> <字号> <字号比例> <r> <g> <b> <输入转义路径> <输出转义路径>
write_watermark_scm() {
    local scm_file="$1" text="$2" angle="$3" count="$4" spacing="$5" opacity="$6" \
          font_size="$7" font_ratio="$8" r="$9" g="${10}" b="${11}" \
          input_esc="${12}" output_esc="${13}"
    text="$(scheme_escape "$text")"
    cat > "$scm_file" <<'SCM'
; GIMP 3.2 Script-Fu 参数化倾斜平铺水印
; GIMP 3 数组型 PDB 返回值形如 (#(id ...))，用 wm-first 解包避免 car 作用于向量
(define (wm-first v) (if (pair? v) (car v) v))
(define (wm-prefix? s p)
  (let ((ls (string-length s)) (lp (string-length p)))
    (and (>= ls lp) (string=? (substring s 0 lp) p))))

(define (gimp-tiled-watermark text angle-deg count spacing opacity font-size font-ratio color)
  (let* ((img (vector-ref (wm-first (gimp-get-images)) 0))
         (w (wm-first (gimp-image-get-width img)))
         (h (wm-first (gimp-image-get-height img)))
         (px-size (if (> font-size 0)
                      font-size
                      (max 12 (inexact->exact (round (* w (/ font-ratio 100.0)))))))
         (angle (* angle-deg (/ 3.141592653589793 180.0)))
         (font (wm-first (gimp-context-get-font)))
         (layers (wm-first (gimp-image-get-layers img)))
         (n (vector-length layers)))
    ; 清理此前脚本生成的水印图层，保留原始底图
    (let loop ((i 0))
      (when (< i n)
        (let* ((lid (vector-ref layers i))
               (nm (wm-first (gimp-item-get-name lid))))
          (when (or (wm-prefix? nm "watermark")
                    (string=? nm text))
            (gimp-image-remove-layer img lid)))
        (loop (+ i 1))))
    (gimp-context-set-foreground color)
    (let* ((base (wm-first (gimp-text-layer-new img text font px-size 0))))
      (gimp-image-insert-layer img base 0 0)
      (gimp-item-set-name base "watermark-base")
      (gimp-layer-set-opacity base opacity)
      (gimp-item-transform-rotate base angle TRUE 0.0 0.0)
      (let* ((bw (wm-first (gimp-drawable-get-width base)))
             (bh (wm-first (gimp-drawable-get-height base)))
             (target (max 1 (inexact->exact (round (/ count (* spacing spacing))))))
             (cols (max 1 (inexact->exact (round (sqrt (* target (/ (+ w bw) (+ h bh))))))))
             (rows (max 1 (inexact->exact (round (/ target cols)))))
             (pitch-x (/ (+ w (* 0.5 bw)) cols))
             (pitch-y (/ (+ h (* 0.5 bh)) rows)))
        (let yloop ((r 0))
          (when (< r rows)
            (let* ((cy (+ (- (* 0.25 bh)) (* (+ r 0.5) pitch-y)))
                   (y (inexact->exact (truncate (- cy (/ bh 2)))))
                   (stagger (if (= (modulo r 2) 1) (/ pitch-x 2) 0)))
              (let xloop ((c 0))
                (when (< c cols)
                  (let* ((cx (+ (- (* 0.25 bw)) (* (+ c 0.5) pitch-x) stagger))
                         (x (inexact->exact (truncate (- cx (/ bw 2)))))
                         (copy (wm-first (gimp-layer-copy base TRUE))))
                    (gimp-image-insert-layer img copy 0 0)
                    (gimp-item-set-name copy "watermark")
                    (gimp-layer-set-offsets copy x y))
                  (xloop (+ c 1)))))
            (yloop (+ r 1))))
        (gimp-image-remove-layer img base)
        (gimp-displays-flush)
        (list "ok" (* cols rows) bw bh)))))
SCM
    cat >> "$scm_file" <<SCM
(gimp-tiled-watermark "${text}" ${angle} ${count} ${spacing} ${opacity} ${font_size} ${font_ratio} (list ${r} ${g} ${b}))
(let* ((img (vector-ref (car (gimp-get-images)) 0))
       (flat (car (gimp-image-flatten img))))
  (gimp-file-save RUN-NONINTERACTIVE img "${output_esc}" flat))
SCM
}

# 准备输入图片：本地文件直接使用；http/https 下载到临时目录（结束时自动清理）
# 设置 WM_SRC_FILE（本地路径）与 WM_SRC_BASE（用于推导输出文件名）
prepare_wm_input() {
    local url_path base name ext mime dest
    if [[ "$WM_INPUT" =~ ^https?:// ]]; then
        url_path="${WM_INPUT%%\?*}"
        url_path="${url_path%%\#*}"
        base="$(basename "$url_path")"
        [[ -n "$base" && "$base" != "/" ]] || base="image.jpg"
        name="${base%.*}"
        ext="${base##*.}"
        if [[ "$ext" == "$base" ]]; then
            dest="${TMP_DIR}/wm-remote"
            download_file "$WM_INPUT" "$TMP_DIR" "wm-remote"
            if command_exists file; then
                mime="$(file -b --mime-type "$dest" 2>/dev/null || true)"
                case "$mime" in
                    image/png) ext="png" ;;
                    *) ext="jpg" ;;
                esac
            else
                ext="jpg"
            fi
            mv "$dest" "${dest}.${ext}" || error_exit "重命名远程图片失败: ${dest}"
            dest="${dest}.${ext}"
        else
            download_file "$WM_INPUT" "$TMP_DIR" "$base"
            dest="${TMP_DIR}/${base}"
        fi
        WM_SRC_FILE="$dest"
        WM_SRC_BASE="${name}.${ext}"
        log_info "网络图片已下载: ${WM_INPUT} -> ${WM_SRC_FILE}"
    else
        [[ -f "$WM_INPUT" ]] || error_exit "输入图片不存在: ${WM_INPUT}"
        WM_SRC_FILE="$WM_INPUT"
        WM_SRC_BASE="$(basename "$WM_INPUT")"
    fi
}

do_watermark() {
    [[ -n "$WM_INPUT" ]] || usage_error "watermark 需要输入图片，请使用 -i/--input"

    # 参数校验
    printf '%s' "$WM_ANGLE" | grep -Eq '^-?[0-9]+([.][0-9]+)?$' || usage_error "倾斜角度必须为数字: ${WM_ANGLE}"
    awk -v v="$WM_ANGLE" 'BEGIN { exit !(v >= -360 && v <= 360) }' \
        || usage_error "倾斜角度须在 -360~360 度之间: ${WM_ANGLE}"
    printf '%s' "$WM_COUNT" | grep -Eq '^[1-9][0-9]*$' || usage_error "水印数量必须为正整数: ${WM_COUNT}"
    printf '%s' "$WM_SPACING" | grep -Eq '^[0-9]+([.][0-9]+)?$' || usage_error "间距倍率必须为数字: ${WM_SPACING}"
    awk -v v="$WM_SPACING" 'BEGIN { exit !(v >= 0.2 && v <= 5.0) }' \
        || usage_error "间距倍率须在 0.2~5.0 之间（越小越密，越大越疏）: ${WM_SPACING}"
    printf '%s' "$WM_FONT_SIZE" | grep -Eq '^(0|[1-9][0-9]*)$' || usage_error "字号必须为非负整数（0=自动）: ${WM_FONT_SIZE}"
    printf '%s' "$WM_FONT_RATIO" | grep -Eq '^[0-9]+([.][0-9]+)?$' || usage_error "字号比例必须为数字: ${WM_FONT_RATIO}"
    awk -v v="$WM_FONT_RATIO" 'BEGIN { exit !(v >= 0.5 && v <= 20.0) }' \
        || usage_error "字号比例须在 0.5~20.0 之间（占图宽百分比）: ${WM_FONT_RATIO}"
    printf '%s' "$WM_OPACITY" | grep -Eq '^[0-9]+([.][0-9]+)?$' || usage_error "不透明度必须为数字: ${WM_OPACITY}"
    awk -v v="$WM_OPACITY" 'BEGIN { exit !(v > 0 && v <= 100) }' \
        || usage_error "不透明度须在 (0, 100] 范围内: ${WM_OPACITY}"
    # 颜色支持 R,G,B 或 #RRGGBB / RRGGBB
    local hex c_r c_g c_b
    hex="$(printf '%s' "$WM_COLOR" | sed 's/^#//')"
    if printf '%s' "$hex" | grep -Eq '^[0-9a-fA-F]{6}$'; then
        c_r="$(printf '%d' "0x${hex%????}")"
        c_g="$(printf '%d' "0x$(printf '%s' "$hex" | cut -c3-4)")"
        c_b="$(printf '%d' "0x${hex#????}")"
        WM_COLOR="${c_r},${c_g},${c_b}"
    fi
    printf '%s' "$WM_COLOR" | grep -Eq '^[0-9]{1,3},[0-9]{1,3},[0-9]{1,3}$' \
        || usage_error "颜色格式须为 R,G,B（0~255）或 #RRGGBB: ${WM_COLOR}"
    local r g b rest v
    r="${WM_COLOR%%,*}"
    rest="${WM_COLOR#*,}"
    g="${rest%%,*}"
    b="${rest#*,}"
    for v in "$r" "$g" "$b"; do
        awk -v v="$v" 'BEGIN { exit !(v >= 0 && v <= 255) }' \
            || usage_error "颜色分量须在 0~255 之间: ${WM_COLOR}"
    done

    local scm_file="${TMP_DIR}/watermark.scm"
    prepare_wm_input

    # 输出路径与格式校验（默认不覆盖原图）
    local base name out_dir ext out_name
    base="$WM_SRC_BASE"
    name="${base%.*}"
    ext="${base##*.}"
    ext="$(printf '%s' "$ext" | tr 'A-Z' 'a-z')"
    case "$ext" in
        jpg|jpeg|png) ;;
        *) ext="jpg" ;;
    esac
    if [[ -n "$WM_OUTPUT_NAME" && "$WM_OUTPUT_NAME" == */* ]]; then
        usage_error "输出文件名不能包含路径分隔符，请改用 --output-dir 指定目录"
    fi
    if [[ -n "$WM_OUTPUT" ]]; then
        out_dir="$(dirname "$WM_OUTPUT")"
    elif [[ -n "$WM_OUTPUT_DIR" ]]; then
        out_dir="$WM_OUTPUT_DIR"
    elif [[ "$WM_INPUT" =~ ^https?:// ]]; then
        out_dir="${HOME}/Documents"
    else
        out_dir="$(dirname "$WM_SRC_FILE")"
    fi
    if [[ -z "$WM_OUTPUT" ]]; then
        if [[ -n "$WM_OUTPUT_NAME" ]]; then
            out_name="$WM_OUTPUT_NAME"
            case "$out_name" in
                *.*) ;;
                *) out_name="${out_name}.${ext}" ;;
            esac
        else
            out_name="${name}-watermarked.${ext}"
        fi
        WM_OUTPUT="${out_dir%/}/${out_name}"
    fi
    ext="${WM_OUTPUT##*.}"
    ext="$(printf '%s' "$ext" | tr 'A-Z' 'a-z')"
    case "$ext" in
        jpg|jpeg|png) ;;
        *) error_exit "水印输出仅支持 jpg / jpeg / png: ${WM_OUTPUT}" ;;
    esac
    if [[ "$(canonical_path "$WM_OUTPUT")" == "$(canonical_path "$WM_SRC_FILE")" && "$WM_OVERWRITE" -ne 1 ]]; then
        error_exit "输出与输入为同一文件，默认拒绝覆盖原图；请指定 --output/--output-name 或显式加 --overwrite"
    fi
    if [[ ( -e "$WM_OUTPUT" || -L "$WM_OUTPUT" ) && "$WM_OVERWRITE" -ne 1 ]]; then
        error_exit "输出文件已存在（含失效符号链接）: ${WM_OUTPUT}；为避免覆盖已有图片请换 --output/--output-name，或显式加 --overwrite"
    fi

    local font_desc
    if [[ "$WM_FONT_SIZE" -gt 0 ]]; then
        font_desc="${WM_FONT_SIZE}px（固定）"
    else
        font_desc="自动 ${WM_FONT_RATIO}% 图宽"
    fi
    log_info "水印参数: 文本=${WM_TEXT} 角度=${WM_ANGLE}° 基准数=${WM_COUNT} 间距倍率=${WM_SPACING} 字号=${font_desc} 不透明度=${WM_OPACITY}% 颜色=${WM_COLOR}"
    log_info "输入: ${WM_INPUT}"
    log_info "实际读取: ${WM_SRC_FILE}"
    log_info "输出目录: ${out_dir}"
    log_info "输出: ${WM_OUTPUT}"
    if [[ "$WM_DRY_RUN" -eq 1 ]]; then
        log_info "dry-run: 参数与路径校验通过，未调用 GIMP"
        return 0
    fi

    mkdir -p "$out_dir" || error_exit "创建输出目录失败: ${out_dir}"
    [[ -w "$out_dir" ]] || error_exit "输出目录不可写: ${out_dir}"
    local out_tmp="${out_dir%/}/.${WM_OUTPUT##*/}.$$.${RANDOM:-0}.${ext}"
    while [[ -e "$out_tmp" || -L "$out_tmp" ]]; do
        out_tmp="${out_dir%/}/.${WM_OUTPUT##*/}.$$.${RANDOM:-0}${RANDOM:-0}.${ext}"
    done
    WM_TMP_OUTPUT="$out_tmp"

    check_dependencies watermark

    local gimp_bin ver in_esc out_esc scm_esc driver driver_esc
    gimp_bin="$(find_gimp_bin 2>/dev/null || true)"
    [[ -n "$gimp_bin" ]] || error_exit "未找到 GIMP 3 可执行文件，请先运行 bash gimp.sh install"
    ver="$("$gimp_bin" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)"
    case "$ver" in
        3.*) ;;
        *) error_exit "水印功能需要 GIMP 3.x（当前: ${ver:-未知}）" ;;
    esac

    in_esc="$(scheme_escape "$WM_SRC_FILE")"
    out_esc="$(scheme_escape "$out_tmp")"
    scm_esc="$(scheme_escape "$scm_file")"
    write_watermark_scm "$scm_file" "$WM_TEXT" "$WM_ANGLE" "$WM_COUNT" \
        "$WM_SPACING" "$WM_OPACITY" "$WM_FONT_SIZE" "$WM_FONT_RATIO" "$r" "$g" "$b" \
        "$in_esc" "$out_esc"
    driver="${TMP_DIR}/watermark-run.scm"
    driver_esc="$(scheme_escape "$driver")"
    cat > "$driver" <<SCM
(gimp-file-load RUN-NONINTERACTIVE "${in_esc}" "${in_esc}")
(load "${scm_esc}")
SCM

    local batch_log="${TMP_DIR}/gimp-batch.log"
    local batch_keep="${out_dir%/}/gimp-watermark.log"
    local batch_pid waited=0 rc=0 timed_out=0
    "$gimp_bin" -n -i --quit --batch-interpreter=plug-in-script-fu-eval \
        -b "(load \"${driver_esc}\")" >"$batch_log" 2>&1 &
    batch_pid=$!
    while kill -0 "$batch_pid" 2>/dev/null; do
        if [[ "$waited" -ge "$WM_TIMEOUT" ]]; then
            timed_out=1
            log_error "GIMP 批处理超过 ${WM_TIMEOUT} 秒，尝试终止进程 ${batch_pid}"
            kill -TERM "$batch_pid" 2>/dev/null || true
            sleep 2
            kill -KILL "$batch_pid" 2>/dev/null || true
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    if [[ "$timed_out" -eq 1 ]]; then
        cp -f "$batch_log" "$batch_keep" 2>/dev/null || true
        rm -f "$out_tmp" 2>/dev/null || true
        WM_TMP_OUTPUT=""
        error_exit "GIMP 水印批处理超时（${WM_TIMEOUT}s），日志: ${batch_keep}"
    fi
    wait "$batch_pid" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        cat "$batch_log" >&2
        cp -f "$batch_log" "$batch_keep" 2>/dev/null || true
        rm -f "$out_tmp" 2>/dev/null || true
        WM_TMP_OUTPUT=""
        error_exit "GIMP 水印批处理失败（退出码 ${rc}），日志: ${batch_keep}"
    fi
    if grep -qiE 'execution error|error:|critical|failed' "$batch_log"; then
        cat "$batch_log" >&2
        cp -f "$batch_log" "$batch_keep" 2>/dev/null || true
        rm -f "$out_tmp" 2>/dev/null || true
        WM_TMP_OUTPUT=""
        error_exit "GIMP Script-Fu 执行报错，日志: ${batch_keep}"
    fi
    if [[ ! -s "$out_tmp" ]]; then
        cp -f "$batch_log" "$batch_keep" 2>/dev/null || true
        rm -f "$out_tmp" 2>/dev/null || true
        WM_TMP_OUTPUT=""
        error_exit "输出图片未生成或为空: ${WM_OUTPUT}（日志: ${batch_keep}）"
    fi
    if command_exists file; then
        local mime
        mime="$(file -b --mime-type "$out_tmp" 2>/dev/null || true)"
        case "$mime" in
            image/*) ;;
            *) rm -f "$out_tmp" 2>/dev/null || true; WM_TMP_OUTPUT=""
               error_exit "输出文件类型异常（${mime:-未知}），可能不是有效图片: ${WM_OUTPUT}" ;;
        esac
    fi
    mv -f "$out_tmp" "$WM_OUTPUT" || error_exit "原子落盘失败: ${WM_OUTPUT}"
    WM_TMP_OUTPUT=""
    log_info "水印生成完成: ${WM_OUTPUT}"
    return 0
}

# ---------- main ----------

gimp_is_installed() {
    if [[ "$OS" == "macos" ]]; then
        [[ -d "$mac_app_path" ]]
    else
        [[ -x "${INSTALL_DIR%/}/gimp" ]]
    fi
}

choose_noarg_action() {
    if ! gimp_is_installed; then
        action="install"
        return 0
    fi
    if [[ ! -t 0 ]]; then
        error_exit "GIMP 已安装；无参非交互执行无法选择操作，请明确指定 install、update 或 uninstall"
    fi
    printf '检测到 GIMP 已安装，请选择操作：\n'
    printf '  1) 更新到脚本锁定版本 (%s)\n' "$GIMP_VERSION"
    printf '  2) 卸载 GIMP\n'
    printf '  0) 取消\n'
    printf '请输入选项 [0/1/2]: '
    read -r ans || ans=""
    case "$ans" in
        1) action="update"; REINSTALL=1 ;;
        2) action="uninstall" ;;
        0|'') log_info "已取消"; exit 0 ;;
        *) error_exit "无效选项: ${ans}（请输入 0、1 或 2）" ;;
    esac
}

main() {
    local action="install" no_args=1
    [[ $# -gt 0 ]] && no_args=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            install|-I) action="install"; shift ;;
            update|-U) action="update"; shift ;;
            status|-S|--check) action="status"; shift ;;
            uninstall|-u) action="uninstall"; shift ;;
            watermark) action="watermark"; shift ;;
            -i|--input|-o|--output|-d|--output-dir|-n|--output-name|-t|--text|-a|--angle|-c|--count|-s|--spacing|-f|--font-size|-r|--font-ratio|-p|--opacity|-C|--color)
                [[ $# -ge 2 ]] || usage_error "参数 $1 缺少值"
                case "$1" in
                    -i|--input) WM_INPUT="$2" ;;
                    -o|--output) WM_OUTPUT="$2" ;;
                    -d|--output-dir) WM_OUTPUT_DIR="$2" ;;
                    -n|--output-name) WM_OUTPUT_NAME="$2" ;;
                    -t|--text) WM_TEXT="$2" ;;
                    -a|--angle) WM_ANGLE="$2" ;;
                    -c|--count) WM_COUNT="$2" ;;
                    -s|--spacing) WM_SPACING="$2" ;;
                    -p|--opacity) WM_OPACITY="$2" ;;
                    -f|--font-size) WM_FONT_SIZE="$2" ;;
                    -r|--font-ratio) WM_FONT_RATIO="$2" ;;
                    -C|--color) WM_COLOR="$2" ;;
                esac
                shift 2 ;;
            -D|--dry-run) WM_DRY_RUN=1; DRY_RUN=1; shift ;;
            -w|--overwrite) WM_OVERWRITE=1; shift ;;
            -R|--reinstall) REINSTALL=1; shift ;;
            -k|--skip-checksum) SKIP_CHECKSUM=1; shift ;;
            -F|--force) FORCE_ACTION=1; shift ;;
            -P|--purge) PURGE_DATA=1; shift ;;
            -j|--json) JSON_OUTPUT=1; shift ;;
            --yes|-y) shift ;; # 兼容旧调用，卸载不再需要确认
            --help|-h|help) usage; exit 0 ;;
            *)
                log_error "未知参数: $1；水印输入必须使用 -i/--input，不支持位置参数"; usage; exit 2 ;;
        esac
    done
    require_supported_os
    if [[ "$no_args" -eq 1 ]]; then
        choose_noarg_action
    fi
    case "$action" in
        update) REINSTALL=1; action="install" ;;
    esac

    case "$action" in
        status)
            do_check
            ;;
        install)
            if [[ "$OS" == "macos" ]]; then
                install_macos
            else
                install_linux
            fi
            ;;
        uninstall)
            # -y/--yes 仅为兼容旧调用保留，不再交互确认
            if [[ "$OS" == "macos" ]]; then
                uninstall_macos
            else
                uninstall_linux
            fi
            ;;
        watermark)
            do_watermark
            ;;
    esac
    exit 0
}

main "$@"
