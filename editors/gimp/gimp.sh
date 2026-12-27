#!/usr/bin/env bash
#
# 脚本名称: gimp.sh
# 功能说明: 一键安装/卸载 GIMP（官方 3.2 系列发行版）
#   - macOS: 按 CPU 架构下载分架构 DMG，安装到 /Applications/Gimp.app
#   - Linux: 下载官方 AppImage，安装到 $INSTALL_DIR/gimp（默认 ~/.local/bin/gimp）
#   - 下载优先使用 adl（本机可用时），回退 curl / wget；下载后做 SHA256 校验
#   - 幂等: 已安装且版本与锁定版本一致时直接返回，不重复下载
#   - 默认下载到用户下载目录 $HOME/Downloads，安装成功后清理安装包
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
trap 'rm -rf "$TMP_DIR"' EXIT

usage() {
    cat <<'USAGE'
GIMP 一键安装/卸载脚本（官方 3.2 系列，macOS / Linux）

用法:
  bash gimp.sh                     安装（默认）
  bash gimp.sh uninstall          卸载（交互确认）
  bash gimp.sh uninstall --yes    跳过确认直接卸载
  bash gimp.sh status              只读检查安装状态（与 --check 等价）
  bash gimp.sh --check             只读检查安装状态与版本漂移
  bash gimp.sh --help              本帮助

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

# ---------- main ----------

main() {
    local action="install" assume_yes=0 ans
    while [[ $# -gt 0 ]]; do
        case "$1" in
            install|status|--check) action="$1"; shift ;;
            uninstall) action="uninstall"; shift ;;
            --yes|-y) assume_yes=1; shift ;;
            --help|-h|help) usage; exit 0 ;;
            *) log_error "未知参数: $1"; usage; exit 2 ;;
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
    esac
    exit 0
}

main "$@"
