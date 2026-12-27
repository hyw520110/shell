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
#   bash gimp.sh                     # 安装（默认）
#   bash gimp.sh install             # 安装
#   bash gimp.sh uninstall          # 卸载（交互确认）
#   bash gimp.sh uninstall --yes    # 跳过确认直接卸载
#   bash gimp.sh status             # 只读检查（与 --check 等价）
#   bash gimp.sh --check            # 只读检查安装状态与版本漂移
#   bash gimp.sh watermark <图片> [参数]  # 生成倾斜平铺水印副本
#   bash gimp.sh --help             # 帮助
#
# 环境变量:
#   GIMP_VERSION   锁定版本（默认 3.2.8；系列 URL 自动推导为 v3.2，换 3.3.x 需同步 GIMP_BASE_URL）
#   GIMP_BASE_URL  资源基础 URL（默认 https://download.gimp.org/gimp/v<major.minor>）
#   DOWNLOAD_DIR   下载目录（默认 $HOME/Downloads）
#   INSTALL_DIR    Linux 下 AppImage 安装目录（默认 $HOME/.local/bin，root 建议 /usr/local/bin）
#
# 退出码: 0 成功 / 1 执行失败 / 2 参数错误

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GIMP_VERSION="${GIMP_VERSION:-3.2.8}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
if [[ "$(uname -s)" == "Darwin" ]]; then
    OS="macos"
else
    OS="linux"
    INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"
fi

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gimp-install.XXXXXX")"
WM_TMP_OUTPUT=""
trap 'rm -rf "$TMP_DIR"; [[ -z "$WM_TMP_OUTPUT" ]] || rm -f "$WM_TMP_OUTPUT"' EXIT

usage() {
    cat <<'USAGE'
GIMP 一键安装/卸载与图片水印脚本（官方 3.2 系列，macOS / Linux）

用法:
  bash gimp.sh                        安装（默认）
  bash gimp.sh uninstall              卸载（交互确认）
  bash gimp.sh uninstall --yes        跳过确认直接卸载
  bash gimp.sh status                 只读检查安装状态（与 --check 等价）
  bash gimp.sh --check                只读检查安装状态与版本漂移
  bash gimp.sh watermark <图片>       生成倾斜平铺水印副本（不覆盖原图）
  bash gimp.sh --help                 本帮助

watermark 参数（均可选，除输入图片）:
  --input <路径|URL>    输入图片，支持本地文件与 http/https URL（也可作为位置参数传入）
  --output <路径>       输出图片完整路径（优先于 --output-name / --output-dir；支持 jpg/png）
  --output-dir <目录>   输出目录（默认与本地源图同目录；网络源图默认 $HOME/Documents）
  --output-name <名称>  输出文件名（可不含扩展名，默认 <原名>-watermarked.<扩展名>）
  --text <文本>         水印文本（默认: 仅入职发薪专用）
  --angle <角度>        倾斜角度，单位度，负数向左倾（默认: -25）
  --count <数量>        基准水印块数量（默认: 20，按画幅自动均衡换算行列）
  --spacing <倍率>      间距倍率，调疏密：1.0 均衡，>1 更稀疏，<1 更密集（默认: 0.6）
  --font-size <像素>    字号（>0 时优先；默认 0 表示按画幅自动）
  --font-ratio <百分比> 自动字号占图片宽度的比例，适配不同分辨率与打印（默认: 3.0）
  --opacity <百分比>    不透明度，调深浅 0~100（默认: 35，打印可见）
  --color <R,G,B|#RRGGBB> 水印颜色，调深浅（默认: 90,90,90；支持十六进制如 #5A5A5A）
  --dry-run             仅校验参数并打印输入/输出路径，不调用 GIMP
  --overwrite           允许覆盖已有输出或与输入同路径（默认拒绝，便于对比）

示例:
  bash gimp.sh watermark ~/Documents/photo.jpg --font-ratio 3.0 --spacing 0.6 --opacity 35
  bash gimp.sh watermark https://example.com/photo.jpg --output-name protected.jpg
  bash gimp.sh watermark ~/Documents/photo.jpg --output-name marked-print.jpg
  bash gimp.sh watermark ~/Documents/photo.jpg --font-size 36 --opacity 35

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

# 检测 adl（优先下载通道，回退 curl/wget）
find_adl() {
    command -v adl 2>/dev/null || true
}

# 下载文件: adl 优先，失败回退 curl，再回退 wget
# download_file <url> <目标目录> <文件名>
download_file() {
    local url="$1" target_dir="$2" filename="$3"
    local adl_cmd
    mkdir -p "$target_dir" || error_exit "创建下载目录失败: ${target_dir}"
    if adl_cmd="$(find_adl)"; then
        log_info "使用 adl 下载: ${filename} -> ${target_dir}/"
        if "$adl_cmd" "$url" "$target_dir" "$filename"; then
            [[ -s "${target_dir}/${filename}" ]] && return 0
        fi
        log_warn "adl 下载失败或产物为空，回退 curl"
    fi
    if command_exists curl; then
        log_info "使用 curl 下载: ${filename}"
        if ! curl -fL --retry 3 --connect-timeout 30 -o "${target_dir}/${filename}" "$url"; then
            if command_exists wget; then
                log_info "curl 失败，回退 wget"
                wget -O "${target_dir}/${filename}" "$url" \
                    || error_exit "所有下载源均不可用（adl/curl/wget）: ${url}"
            else
                error_exit "curl 下载失败且 wget 不可用: ${url}"
            fi
        fi
    else
        command_exists wget || error_exit "curl / wget / adl 均不可用，无法下载"
        log_info "使用 wget 下载: ${filename}"
        wget -O "${target_dir}/${filename}" "$url" \
            || error_exit "wget 下载失败: ${url}"
    fi
    [[ -s "${target_dir}/${filename}" ]] || error_exit "下载文件为空: ${target_dir}/${filename}"
    return 0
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
    if command_exists sha256sum; then
        actual="$(sha256sum "$file" | awk '{print $1}')"
    elif command_exists shasum; then
        actual="$(shasum -a 256 "$file" | awk '{print $1}')"
    else
        log_warn "未找到 sha256sum / shasum，跳过校验"
        return 0
    fi
    actual="$(printf '%s' "$actual" | tr 'A-F' 'a-f')"
    expected="$(printf '%s' "$expected" | tr 'A-F' 'a-f')"
    [[ "$actual" == "$expected" ]] || error_exit "SHA256 校验失败: ${filename}（期望 ${expected}，实际 ${actual}）"
    log_info "SHA256 校验通过: ${filename}"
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

install_macos() {
    local arch dmg_file url mounted app_src
    case "$(uname -m)" in
        arm64)  arch="arm64" ;;
        x86_64) arch="x86_64" ;;
        *) error_exit "不支持的 macOS 架构: $(uname -m)" ;;
    esac
    dmg_file="gimp-${GIMP_VERSION}-${arch}.dmg"
    url="$(base_url)/macos/${dmg_file}"

    local installed
    if installed="$(mac_installed_version 2>/dev/null)"; then
        if [[ "$installed" == "$GIMP_VERSION" ]]; then
            log_info "GIMP ${installed} 已安装 (${mac_app_path})，跳过安装"
            return 0
        fi
        log_warn "版本漂移: 已安装 ${installed}，脚本锁定 ${GIMP_VERSION}；将安装锁定版本（不静默升级/降级）"
    else
        log_info "GIMP 未安装"
    fi

    log_info "下载 ${dmg_file} -> ${DOWNLOAD_DIR}/"
    download_file "$url" "$DOWNLOAD_DIR" "$dmg_file"
    verify_sha256 "${DOWNLOAD_DIR}/${dmg_file}" "$dmg_file" "$(base_url)/macos"

    mounted="$(mount_dmg "${DOWNLOAD_DIR}/${dmg_file}" || true)"
    [[ -n "$mounted" && -d "$mounted" ]] || error_exit "DMG 挂载失败: ${DOWNLOAD_DIR}/${dmg_file}"
    app_src="$(find "$mounted" -maxdepth 2 -name '*.app' -print -quit)"
    [[ -n "$app_src" ]] || error_exit "DMG 中未找到 .app: $mounted"

    log_info "安装到 ${mac_app_path} ..."
    if [[ -d "$mac_app_path" ]]; then
        rm -rf "$mac_app_path" || { log_warn "旧版本删除失败，尝试 sudo"; sudo rm -rf "$mac_app_path" || error_exit "旧版本删除失败: ${mac_app_path}（普通权限与 sudo 均失败）"; }
    fi
    ditto "$app_src" "$mac_app_path" 2>/dev/null \
        || { log_warn "ditto 失败，尝试 sudo"; sudo ditto "$app_src" "$mac_app_path" || error_exit "安装失败: 复制应用到 ${mac_app_path} 失败（普通权限与 sudo 均失败）"; }
    hdiutil detach "$mounted" >/dev/null 2>&1 || true

    [[ -d "$mac_app_path" ]] || error_exit "安装失败: ${mac_app_path} 不存在"
    rm -f "${DOWNLOAD_DIR}/${dmg_file}"
    log_info "安装包已清理: ${DOWNLOAD_DIR}/${dmg_file}"

    log_info "安装完成: GIMP ${GIMP_VERSION} (${mac_app_path})"
    log_info "验证: open -a Gimp 或 ls ${mac_app_path}/Contents/MacOS/"
    return 0
}

uninstall_macos() {
    local removed=0
    local p
    for p in "$mac_app_path" "$HOME/Applications/Gimp.app"; do
        if [[ -d "$p" ]]; then
            rm -rf "$p" 2>/dev/null || { log_warn "普通权限删除失败，尝试 sudo: $p"; sudo rm -rf "$p" || error_exit "卸载失败: ${p}（普通权限与 sudo 均失败）"; }
            log_info "已卸载: $p"
            removed=1
        fi
    done
    if [[ "$removed" -eq 0 ]]; then
        log_info "GIMP 未安装（/Applications 与 ~/Applications 均无 Gimp.app），无需卸载"
        return 0
    fi
    log_info "用户数据保留在 ~/.config/GIMP 与 ~/Library/Application Support/GIMP，如需彻底清理请手动删除"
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
    local arch file url target installed
    arch="$(linux_arch)"
    file="GIMP-${GIMP_VERSION}-${arch}.AppImage"
    url="$(base_url)/linux/${file}"
    target="${INSTALL_DIR%/}/gimp"

    # 幂等: 目标二进制已存在即视为已安装（无 FUSE 时无法探测版本，仍不重复下载）
    if [[ -x "$target" ]]; then
        if installed="$(gimp_version_of "$target" 2>/dev/null)"; then
            if [[ "$installed" == "$GIMP_VERSION" ]]; then
                log_info "GIMP ${installed} 已安装 (${target})，跳过安装"
                return 0
            fi
            log_warn "版本漂移: 已安装 ${installed}，脚本锁定 ${GIMP_VERSION}；将安装锁定版本（不静默升级/降级）"
        else
            log_info "GIMP 已安装 (${target})，版本无法探测（缺少 FUSE 时属正常），跳过安装"
            return 0
        fi
    else
        log_info "GIMP 未安装"
    fi

    log_info "下载 ${file} -> ${DOWNLOAD_DIR}/"
    download_file "$url" "$DOWNLOAD_DIR" "$file"
    verify_sha256 "${DOWNLOAD_DIR}/${file}" "$file" "$(base_url)/linux"

    mkdir -p "$INSTALL_DIR" || error_exit "创建安装目录失败: ${INSTALL_DIR}"
    cp "${DOWNLOAD_DIR}/${file}" "$target" || error_exit "复制到 ${target} 失败（目录不可写？）"
    chmod +x "$target" || error_exit "chmod +x 失败: ${target}"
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
    local target="${INSTALL_DIR%/}/gimp"
    if [[ ! -e "$target" ]]; then
        log_info "GIMP 未安装（${target} 不存在），无需卸载"
        return 0
    fi
    rm -f "$target" || { log_warn "普通权限删除失败，尝试 sudo"; sudo rm -f "$target" || error_exit "卸载失败: ${target}（普通权限与 sudo 均失败）"; }
    log_info "已卸载 GIMP (${target})"
    log_info "用户数据保留在 ~/.config/GIMP，如需彻底清理请手动删除"
    return 0
}

# ---------- status / check（只读） ----------

do_check() {
    local installed="" target=""
    log_info "脚本锁定版本: ${GIMP_VERSION}"
    if [[ "$OS" == "macos" ]]; then
        installed="$(mac_installed_version 2>/dev/null || true)"
        if [[ -n "$installed" ]]; then
            log_info "已安装: GIMP ${installed} (${mac_app_path})"
            [[ "$installed" == "$GIMP_VERSION" ]] || log_warn "版本漂移: 已安装 ${installed} ≠ 锁定 ${GIMP_VERSION}（可用 GIMP_VERSION=${installed} 对齐，或卸载后重装）"
        else
            log_info "未安装（${mac_app_path} 不存在）"
        fi
    else
        target="${INSTALL_DIR%/}/gimp"
        if [[ -x "$target" ]]; then
            installed="$(gimp_version_of "$target" 2>/dev/null || true)"
            if [[ -n "$installed" ]]; then
                log_info "已安装: GIMP ${installed} (${target})"
                [[ "$installed" == "$GIMP_VERSION" ]] || log_warn "版本漂移: 已安装 ${installed} ≠ 锁定 ${GIMP_VERSION}（可用 GIMP_VERSION=${installed} 对齐，或卸载后重装）"
            else
                log_info "已安装: GIMP 版本无法探测 (${target})（缺少 FUSE 时属正常）"
            fi
        else
            installed="$(system_gimp_version 2>/dev/null || true)"
            if [[ -n "$installed" ]]; then
                log_info "系统 gimp: ${installed}（非本脚本安装，安装路径 ${target}）"
            else
                log_info "未安装（${target} 与 PATH 中均无 gimp）"
            fi
        fi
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
    [[ -n "$WM_INPUT" ]] || usage_error "watermark 需要输入图片（--input 或位置参数）"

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
    if [[ "$WM_OUTPUT" == "$WM_SRC_FILE" && "$WM_OVERWRITE" -ne 1 ]]; then
        error_exit "输出与输入相同，默认拒绝覆盖原图；请指定 --output/--output-name 或显式加 --overwrite"
    fi
    if [[ -e "$WM_OUTPUT" && "$WM_OVERWRITE" -ne 1 ]]; then
        error_exit "输出文件已存在: ${WM_OUTPUT}；为避免覆盖已有图片请换 --output/--output-name，或显式加 --overwrite"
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
    local out_tmp="${out_dir%/}/.${WM_OUTPUT##*/}.$$.${ext}"
    WM_TMP_OUTPUT="$out_tmp"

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

    "$gimp_bin" -n -i --quit --batch-interpreter=plug-in-script-fu-eval \
        -b "(load \"${driver_esc}\")" >"${TMP_DIR}/gimp-batch.log" 2>&1 \
        || { cat "${TMP_DIR}/gimp-batch.log" >&2; error_exit "GIMP 水印批处理失败"; }
    if grep -qE 'execution error|Error:' "${TMP_DIR}/gimp-batch.log"; then
        cat "${TMP_DIR}/gimp-batch.log" >&2
        error_exit "GIMP Script-Fu 执行报错"
    fi
    [[ -s "$out_tmp" ]] || error_exit "输出图片未生成或为空: ${WM_OUTPUT}"
    mv -f "$out_tmp" "$WM_OUTPUT" || error_exit "原子落盘失败: ${WM_OUTPUT}"
    WM_TMP_OUTPUT=""
    log_info "水印生成完成: ${WM_OUTPUT}"
    return 0
}

# ---------- main ----------

main() {
    local action="install" assume_yes=0 ans
    while [[ $# -gt 0 ]]; do
        case "$1" in
            install|status|--check) action="$1"; shift ;;
            uninstall) action="uninstall"; shift ;;
            watermark) action="watermark"; shift ;;
            --input|--output|--output-dir|--output-name|--text|--angle|--count|--spacing|--opacity|--font-size|--font-ratio|--color)
                [[ $# -ge 2 ]] || usage_error "参数 $1 缺少值"
                case "$1" in
                    --input) WM_INPUT="$2" ;;
                    --output) WM_OUTPUT="$2" ;;
                    --output-dir) WM_OUTPUT_DIR="$2" ;;
                    --output-name) WM_OUTPUT_NAME="$2" ;;
                    --text) WM_TEXT="$2" ;;
                    --angle) WM_ANGLE="$2" ;;
                    --count) WM_COUNT="$2" ;;
                    --spacing) WM_SPACING="$2" ;;
                    --opacity) WM_OPACITY="$2" ;;
                    --font-size) WM_FONT_SIZE="$2" ;;
                    --font-ratio) WM_FONT_RATIO="$2" ;;
                    --color) WM_COLOR="$2" ;;
                esac
                shift 2 ;;
            --dry-run) WM_DRY_RUN=1; shift ;;
            --overwrite) WM_OVERWRITE=1; shift ;;
            --yes|-y) assume_yes=1; shift ;;
            --help|-h|help) usage; exit 0 ;;
            *)
                if [[ "$action" == "watermark" && "$1" != -* && -z "$WM_INPUT" ]]; then
                    WM_INPUT="$1"; shift
                else
                    log_error "未知参数: $1"; usage; exit 2
                fi ;;
        esac
    done
    case "$action" in
        --check) action="status" ;;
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
            # 非交互（CI/被其他脚本调用）不等待键盘：自动采用默认继续并告警
            if [[ ! -t 0 ]]; then
                [[ "$assume_yes" -eq 1 ]] || log_warn "非交互环境，自动确认卸载（如需取消请加 --yes 明确表达）"
                assume_yes=1
            fi
            if [[ "$assume_yes" -ne 1 ]]; then
                printf '确认卸载 GIMP？(y/N): '
                read -r ans || ans=""
                [[ "$ans" == "y" || "$ans" == "Y" ]] || { log_info "已取消"; exit 0; }
            fi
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
