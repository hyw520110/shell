#!/usr/bin/env bash
# 美团妙手 CatPaw —— 官方 AI 工作台 / Agent 平台桌面客户端安装 / 更新 / 状态 / 卸载
#
# 官方资料（2026-12 核实）:
#   官网      https://catpaw.meituan.com/
#   文档      https://catpaw.meituan.com/docs
#   稳定版API https://catx.nocode.cn/api/gateway/ide/latest?platform=<platform>
#   内测版API https://catx.nocode.cn/api/gateway/ide/insider?platform=<platform>
#   platform  darwin-arm64 / darwin / win32-x64
#   官方形态  macOS 13+ / Windows 10 1809+ 桌面端；Linux 暂无原生包，可用 Web / Cloud
#   安装包    macOS .dmg、Windows .exe；API 返回 version 与 url
#
# 用法:
#   catpaw.sh install [--force]   安装（已安装默认跳过，--force 重装）
#   catpaw.sh update             重新下载官方最新包并安装
#   catpaw.sh status             检查安装状态（已装 exit 0 / 未装 exit 1）
#   catpaw.sh start              启动桌面应用（非交互模式只给出提示）
#   catpaw.sh uninstall          删除应用本体，保留用户数据
#   catpaw.sh -v|--version       显示版本（未安装时静默）
#   catpaw.sh --print-url        打印当前平台官方安装包 URL
#   catpaw.sh --help             帮助
#
# 环境变量:
#   AI_HUB_NON_INTERACTIVE=1  非交互（不启动应用；Windows 安装需显式静默参数）
#   CATPAW_CHANNEL            stable（默认）或 insider
#   CATPAW_DOWNLOAD_URL       覆盖官方 API 返回的安装包 URL（离线 / 镜像）
#   CATPAW_VERSION            与 CATPAW_DOWNLOAD_URL 搭配的本地版本号
#   CATPAW_APP_DIR            覆盖应用检测目录或 .app 路径
#   CATPAW_INSTALL_BASE       覆盖 macOS 安装目录（默认 /Applications）
#   CATPAW_WINDOWS_INSTALL_ARGS  Windows 安装器参数（非交互时需显式提供）
#   CATPAW_KEEP_PACKAGE=1     安装后保留下载包
#   ADL_PROXY / HTTPS_PROXY   下载与 API 请求使用的代理

set -uo pipefail

APP_NAME="美团妙手 CatPaw"
STABLE_API="https://catx.nocode.cn/api/gateway/ide/latest"
INSIDER_API="https://catx.nocode.cn/api/gateway/ide/insider"
HOMEPAGE="https://catpaw.meituan.com/"
DOCS_URL="https://catpaw.meituan.com/docs"
CHANNEL="${CATPAW_CHANNEL:-stable}"
APP_INSTALL_BASE="${CATPAW_INSTALL_BASE:-/Applications}"
VERSION_FILE="${HOME:-}/.config/ai-hub/catpaw.version"

info() { printf '%s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }
die()  { printf '错误: %s\n' "$*" >&2; exit 1; }

check_home() {
    if [[ -z "${HOME:-}" || "$HOME" == "/" ]]; then
        die "HOME 为空或为 /，拒绝执行（避免误操作系统目录）"
    fi
}

detect_platform() {
    case "$(uname -s 2>/dev/null || printf 'unknown')" in
        Darwin)                printf 'mac' ;;
        Linux)                 printf 'linux' ;;
        MINGW*|MSYS*|CYGWIN*) printf 'windows' ;;
        *)                     printf 'unknown' ;;
    esac
}

release_platform() {
    local platform arch
    platform="$(detect_platform)"
    case "$platform" in
        mac)
            arch="$(uname -m 2>/dev/null || true)"
            case "$arch" in
                arm64|aarch64) printf 'darwin-arm64' ;;
                x86_64|amd64)  printf 'darwin' ;;
                *) return 1 ;;
            esac
            ;;
        windows) printf 'win32-x64' ;;
        linux|unknown) return 1 ;;
    esac
}

proxy_value() {
    local p
    for p in "${ADL_PROXY:-}" "${HTTPS_PROXY:-}" "${https_proxy:-}" "${ALL_PROXY:-}" "${all_proxy:-}" "${HTTP_PROXY:-}" "${http_proxy:-}"; do
        if [[ -n "$p" ]]; then
            printf '%s' "$p"
            return 0
        fi
    done
    return 1
}

with_proxy() {
    local proxy
    if proxy="$(proxy_value)"; then
        HTTP_PROXY="$proxy" HTTPS_PROXY="$proxy" ALL_PROXY="$proxy" \
        http_proxy="$proxy" https_proxy="$proxy" all_proxy="$proxy" "$@"
    else
        "$@"
    fi
}

json_field() {
    local key="$1"
    if command -v jq >/dev/null 2>&1; then
        jq -r --arg k "$key" '(.data[$k] // .[$k] // "") | tostring'
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys; d=json.load(sys.stdin); data=d.get("data") if isinstance(d.get("data"),dict) else {}; print(str(data.get(sys.argv[1], d.get(sys.argv[1], ""))))' "$key"
    else
        sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -1
    fi
}

fetch_release() {
    local api platform response url version
    if [[ -n "${CATPAW_DOWNLOAD_URL:-}" ]]; then
        printf '%s\t%s\n' "$CATPAW_DOWNLOAD_URL" "${CATPAW_VERSION:-custom}"
        return 0
    fi
    case "$CHANNEL" in
        stable)  api="$STABLE_API" ;;
        insider) api="$INSIDER_API" ;;
        *) die "CATPAW_CHANNEL 只能是 stable 或 insider（当前: ${CHANNEL}）" ;;
    esac
    platform="$(release_platform)" || die "官方桌面安装器暂不支持当前平台；macOS 支持 arm64/x64，Windows 支持 x64，Linux 请使用 Web / Cloud"
    response="$(with_proxy curl -fsSL --max-time 30 --get --data-urlencode "platform=$platform" "$api")" \
        || die "获取 ${APP_NAME} 官方版本信息失败（platform=$platform, channel=${CHANNEL}）"
    url="$(printf '%s' "$response" | json_field url)"
    version="$(printf '%s' "$response" | json_field version)"
    [[ -n "$url" && "$url" != "null" ]] || die "官方 API 未返回安装包 URL（platform=$platform, channel=${CHANNEL}）"
    printf '%s\t%s\n' "$url" "${version:-unknown}"
}

installed_app_paths() {
    local p base name localapp
    if [[ -n "${CATPAW_APP_DIR:-}" && -d "$CATPAW_APP_DIR" ]]; then
        printf '%s\n' "$CATPAW_APP_DIR"
    fi
    for base in "$APP_INSTALL_BASE" "$HOME/Applications"; do
        for name in "妙手.app" "CatPaw.app" "CatPaw CN.app"; do
            p="$base/$name"
            [[ -d "$p" ]] && printf '%s\n' "$p"
        done
    done
    if [[ "$(detect_platform)" == "mac" ]] && command -v mdfind >/dev/null 2>&1; then
        p="$(mdfind "kMDItemCFBundleIdentifier == 'com.meituan.pcapp.catpaw'" 2>/dev/null | head -1 || true)"
        [[ -n "$p" && -d "$p" ]] && printf '%s\n' "$p"
    fi
    if [[ "$(detect_platform)" == "windows" ]]; then
        localapp=""
        if [[ -n "${LOCALAPPDATA:-}" ]] && command -v cygpath >/dev/null 2>&1; then
            localapp="$(cygpath -u "$LOCALAPPDATA" 2>/dev/null || true)"
        fi
        for p in \
            "/c/Program Files/妙手" "/c/Program Files/CatPaw" \
            "/c/Program Files (x86)/妙手" "/c/Program Files (x86)/CatPaw" \
            "${localapp:+$localapp/Programs/妙手}" "${localapp:+$localapp/Programs/CatPaw}"; do
            [[ -n "$p" && -d "$p" ]] && printf '%s\n' "$p"
        done
    fi
}

catpaw_app_path() {
    local p
    while IFS= read -r p; do
        if [[ -n "$p" && -d "$p" ]]; then
            printf '%s' "$p"
            return 0
        fi
    done < <(installed_app_paths | awk '!seen[$0]++')
    return 1
}

verify_installed() {
    catpaw_app_path >/dev/null 2>&1
}

write_version_marker() {
    local version="$1"
    mkdir -p "$(dirname "$VERSION_FILE")" || return 0
    printf '%s\n' "$version" > "$VERSION_FILE" || true
}

read_app_version() {
    local p="$1" v=""
    if [[ -f "$p/Contents/Info.plist" ]]; then
        if command -v plutil >/dev/null 2>&1; then
            v="$(plutil -extract CFBundleShortVersionString raw -o - "$p/Contents/Info.plist" 2>/dev/null || true)"
        fi
        if [[ -z "$v" ]] && command -v defaults >/dev/null 2>&1; then
            v="$(defaults read "$p/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)"
        fi
    fi
    if [[ -z "$v" && -f "$VERSION_FILE" ]]; then
        v="$(cat "$VERSION_FILE" 2>/dev/null || true)"
    fi
    printf '%s' "$v"
}

stat_size() {
    stat -f%z "$1" 2>/dev/null || stat -c%s "$1" 2>/dev/null || printf '0'
}

download_package() {
    local url="$1" dest="$2" size
    info "下载官方安装包: $url"
    with_proxy curl -fL --retry 3 --connect-timeout 10 --max-time 0 -o "$dest" "$url" \
        || die "下载安装包失败（检查网络 / 代理后重试）"
    [[ -s "$dest" ]] || die "下载文件为空"
    size="$(stat_size "$dest")"
    [[ "$size" -gt 10485760 ]] || die "下载文件过小 ($size bytes)，可能不是完整安装包"
    if file "$dest" 2>/dev/null | grep -Eiq 'HTML|text|JSON|XML'; then
        die "下载结果不是安装包: $(file -b "$dest" 2>/dev/null || printf '未知格式')"
    fi
}

safe_remove_app() {
    local path="$1" base
    [[ -n "$path" && "$path" != "/" && "$path" != "$HOME" ]] || { warn "拒绝删除高风险路径: ${path:-<空>}"; return 1; }
    base="$(basename "$path")"
    case "$base" in
        *CatPaw*|*catpaw*|妙手*) ;;
        *) warn "拒绝删除非 ${APP_NAME} 应用路径: $path"; return 1 ;;
    esac
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        return 0
    fi
    if rm -rf -- "$path"; then
        info "已删除应用本体: $path"
    else
        warn "删除应用本体失败: $path"
        return 1
    fi
}

install_dmg() {
    local dmg="$1" version="$2" mount_output volume app_src app_name install_base dest
    info "挂载 macOS DMG: $dmg"
    mount_output="$(hdiutil attach "$dmg" -nobrowse -readonly 2>&1)" || die "挂载 DMG 失败: $mount_output"
    volume="$(printf '%s\n' "$mount_output" | grep -o '/Volumes/.*' | tail -1 || true)"
    [[ -n "$volume" && -d "$volume" ]] || { hdiutil detach "$volume" >/dev/null 2>&1 || true; die "无法找到 DMG 挂载卷"; }
    app_src="$(find "$volume" -maxdepth 2 -type d -name '*.app' 2>/dev/null | head -1 || true)"
    if [[ -z "$app_src" || ! -d "$app_src" ]]; then
        hdiutil detach "$volume" >/dev/null 2>&1 || true
        die "DMG 中未找到 .app 应用包"
    fi
    app_name="$(basename "$app_src")"
    case "$app_name" in
        *CatPaw*.app|妙手*.app) ;;
        *) hdiutil detach "$volume" >/dev/null 2>&1 || true; die "DMG 中的应用名不符合预期: $app_name" ;;
    esac
    install_base="$APP_INSTALL_BASE"
    if [[ ! -w "$install_base" ]]; then
        install_base="$HOME/Applications"
        mkdir -p "$install_base"
    fi
    dest="$install_base/$app_name"
    safe_remove_app "$dest" || { hdiutil detach "$volume" >/dev/null 2>&1 || true; return 1; }
    info "安装到: $dest"
    if ! cp -R "$app_src" "$install_base/" 2>/dev/null; then
        if ! sudo cp -R "$app_src" "$install_base/"; then
            hdiutil detach "$volume" >/dev/null 2>&1 || true
            die "复制应用失败（可尝试 CATPAW_INSTALL_BASE=\$HOME/Applications）"
        fi
    fi
    hdiutil detach "$volume" >/dev/null 2>&1 || true
    write_version_marker "$version"
    [[ -d "$dest" ]] || die "安装后未找到应用: $dest"
}

install_exe() {
    local exe="$1" version="$2" win_path args
    if command -v cygpath >/dev/null 2>&1; then
        win_path="$(cygpath -w "$exe" 2>/dev/null || printf '%s' "$exe")"
    else
        win_path="$exe"
    fi
    args="${CATPAW_WINDOWS_INSTALL_ARGS:-}"
    if [[ "${AI_HUB_NON_INTERACTIVE:-0}" == "1" && -z "$args" ]]; then
        die "官方 Windows exe 未公开可靠静默参数；非交互模式请设置 CATPAW_WINDOWS_INSTALL_ARGS，或手动运行安装包: $win_path"
    fi
    command -v powershell.exe >/dev/null 2>&1 || die "Windows 平台需要 powershell.exe"
    info "启动官方 Windows 安装器: $win_path ${args}"
    if [[ -n "$args" ]]; then
        with_proxy powershell.exe -NoProfile -Command "Start-Process -FilePath '$win_path' -ArgumentList '$args' -Wait" \
            || die "Windows 安装器执行失败"
    else
        with_proxy powershell.exe -NoProfile -Command "Start-Process -FilePath '$win_path' -Wait" \
            || die "Windows 安装器执行失败"
    fi
    write_version_marker "$version"
    info "安装器已退出；请用 status 验证安装结果。如安装到自定义目录，可设置 CATPAW_APP_DIR"
}

do_install() {
    local force="${1:-0}" release url version tmpdir="" pkg platform
    check_home
    platform="$(detect_platform)"
    [[ "$platform" != "linux" ]] || die "${APP_NAME} 官方暂无 Linux 原生桌面包；请使用 https://catpaw.meituan.com/ 的 Web / Cloud 模式"
    if [[ "$force" != "1" ]] && catpaw_app_path >/dev/null 2>&1; then
        info "${APP_NAME} 已安装（$(do_version)）"
        info "如需重装请加 --force；升级请执行 update"
        return 0
    fi
    release="$(fetch_release)" || die "解析官方安装包信息失败"
    IFS=$'\t' read -r url version <<< "$release"
    [[ -n "$url" ]] || die "官方安装包 URL 为空"

    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/aihub-catpaw.XXXXXX")" || die "创建临时目录失败"
    trap 'if [[ -n "${tmpdir:-}" && "${CATPAW_KEEP_PACKAGE:-0}" != "1" ]]; then rm -rf -- "$tmpdir"; fi' EXIT
    pkg="$tmpdir/$(basename "$url")"
    download_package "$url" "$pkg"

    case "$platform" in
        mac)     install_dmg "$pkg" "$version" ;;
        windows) install_exe "$pkg" "$version" ;;
        *)       die "不支持的平台: $platform" ;;
    esac

    if [[ "${CATPAW_KEEP_PACKAGE:-0}" == "1" ]]; then
        info "已保留安装包: $pkg"
    else
        rm -rf -- "$tmpdir" && tmpdir=""
    fi
    if ! verify_installed; then
        warn "安装流程已结束，但未自动识别到应用路径；可设置 CATPAW_APP_DIR 后重试 status"
    fi
    info "${APP_NAME} 安装完成（版本 ${version}）"
    info "首次启动请用微信扫码或手机验证码登录；设置中可管理模型 / MCP / Skills"
    info "官网: ${HOMEPAGE} / 文档: ${DOCS_URL}"
}

do_update() {
    info "${APP_NAME}: 重新下载官方最新安装包并执行更新"
    do_install 1
}

do_status() {
    local p v
    if p="$(catpaw_app_path)"; then
        v="$(read_app_version "$p")"
        info "${APP_NAME}: $p"
        [[ -n "$v" ]] && info "版本: $v" || info "版本: 未能读取（可通过 --print-url 查询官方最新版本）"
        return 0
    fi
    info "${APP_NAME}: 未安装"
    return 1
}

do_version() {
    local p v
    p="$(catpaw_app_path)" || return 0
    v="$(read_app_version "$p")"
    [[ -n "$v" ]] && printf '%s\n' "$v"
    return 0
}

do_start() {
    local p
    check_home
    p="$(catpaw_app_path)" || die "${APP_NAME} 未安装，请先执行 install"
    if [[ "${AI_HUB_NON_INTERACTIVE:-0}" == "1" ]]; then
        info "非交互模式：请手动启动 ${APP_NAME}（${p}）"
        return 0
    fi
    case "$(detect_platform)" in
        mac)
            info "启动 ${APP_NAME}"
            open -a "$p" || die "启动失败: $p"
            ;;
        windows)
            if command -v powershell.exe >/dev/null 2>&1; then
                powershell.exe -NoProfile -Command "Start-Process -FilePath '$p'" || die "启动失败: $p"
            else
                die "请手动启动: $p"
            fi
            ;;
        *) die "当前平台无法自动启动，请手动打开: $p" ;;
    esac
}

do_uninstall() {
    local p rc=0
    check_home
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        safe_remove_app "$p" || rc=1
    done < <(installed_app_paths | awk '!seen[$0]++')
    if [[ -f "$VERSION_FILE" ]]; then
        rm -f -- "$VERSION_FILE" || rc=1
    fi
    info "用户配置、会话、Skills 与云端任务数据已保留；如需彻底清理请在应用设置中退出登录后手动删除应用数据目录"
    return $rc
}

do_print_url() {
    local release url version
    release="$(fetch_release)" || die "解析官方安装包信息失败"
    IFS=$'\t' read -r url version <<< "$release"
    printf '%s\n' "$url"
}

show_help() {
    cat <<EOF
${APP_NAME} （美团官方 AI 工作台 / Agent 平台桌面端）安装脚本

用法: $(basename "$0") <命令> [选项]

命令:
  install [--force]   安装；已安装默认跳过，--force 强制重装
  update              重新下载官方最新包并安装
  status              检查安装状态（已安装 exit 0 / 未安装 exit 1）
  start               启动桌面应用（非交互模式只输出指引）
  uninstall           删除应用本体，保留用户数据
  -v, --version       显示版本（未安装时静默）
  --print-url         打印当前平台官方安装包 URL
  -h, --help          显示本帮助

官方平台:
  macOS Apple Silicon : darwin-arm64
  macOS Intel         : darwin
  Windows x64         : win32-x64
  Linux               : 暂无原生桌面包，使用 Web / Cloud
  系统要求：macOS 13+，Windows 10 version 1809+

版本 API:
  stable  : ${STABLE_API}?platform=<platform>
  insider : ${INSIDER_API}?platform=<platform>

环境变量:
  AI_HUB_NON_INTERACTIVE=1  非交互，不启动应用
  CATPAW_CHANNEL            stable（默认）或 insider
  CATPAW_DOWNLOAD_URL       覆盖官方 API 返回的安装包 URL
  CATPAW_VERSION            与覆盖 URL 搭配的本地版本号
  CATPAW_APP_DIR            覆盖应用检测目录或 .app 路径
  CATPAW_INSTALL_BASE       覆盖 macOS 安装目录
  CATPAW_WINDOWS_INSTALL_ARGS  Windows 安装器参数（非交互时需显式提供）
  CATPAW_KEEP_PACKAGE=1     保留下载包

官网: ${HOMEPAGE}
文档: ${DOCS_URL}
EOF
}

main() {
    local action="${1:-}" force=0 arg
    shift || true
    for arg in "$@"; do
        case "$arg" in
            --force) force=1 ;;
            *) ;;
        esac
    done

    case "$action" in
        install)              do_install "$force" ;;
        update)               do_update ;;
        status)               do_status ;;
        start)                do_start ;;
        uninstall)            do_uninstall ;;
        -v|--version|version) do_version ;;
        --print-url)          do_print_url ;;
        -h|--help|help)       show_help ;;
        "")
            show_help
            exit 1
            ;;
        *)
            printf '错误: 未知命令 "%s"\n' "$action" >&2
            show_help >&2
            exit 1
            ;;
    esac
}

main "$@"
