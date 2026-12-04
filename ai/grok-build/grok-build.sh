#!/usr/bin/env bash
# xAI Grok Build —— 官方终端编码 Agent（命令 grok）跨平台安装 / 更新 / 状态 / 卸载
#
# 官方资料（2026-12 核实）:
#   文档      https://x.ai/docs/build/overview
#   发布公告  https://x.ai/news/grok-build-cli
#   安装命令  macOS / Linux / WSL / Git Bash : curl -fsSL https://x.ai/cli/install.sh | bash
#             Windows PowerShell             : irm https://x.ai/cli/install.ps1 | iex
#   安装位置  ~/.grok/bin/grok （Windows %USERPROFILE%\.grok\bin\grok.exe）
#   自更新    grok update      自卸载  grok uninstall      版本  grok --version
#   配置      ~/.grok/config.toml     凭证  ~/.grok/auth.json
#   登录      首次启动浏览器登录 / grok login --device-auth / XAI_API_KEY
#   订阅      SuperGrok 或 X Premium Plus（也可用 XAI_API_KEY 按量付费）
#
# 用法:
#   grok-build.sh install [--force]   安装（已安装默认跳过，--force 重装）
#   grok-build.sh update             用官方 grok update 升级（未装则先安装）
#   grok-build.sh status             检查安装状态（已装 exit 0 / 未装 exit 1）
#   grok-build.sh start              启动交互式 TUI（非交互模式只给出提示）
#   grok-build.sh uninstall          卸载（优先官方 grok uninstall）
#   grok-build.sh -v|--version       显示版本（未安装时静默）
#   grok-build.sh --print-url        打印当前平台的官方安装脚本 URL
#   grok-build.sh --help             帮助
#
# 环境变量:
#   AI_HUB_NON_INTERACTIVE=1  非交互（跳过所有确认、不启动 TUI）
#   XAI_API_KEY               无浏览器 / CI 环境的 API Key 鉴权
#   ADL_PROXY / HTTPS_PROXY   下载与执行官方安装脚本时使用的代理
#
# 注意：仓库另有社区第三方 @vibe-kit/grok-cli（工具 id: grok），命令名同样是
#       grok，且共用 ~/.grok/ 目录。本脚本只认定 ~/.grok/bin/ 下的官方二进制，
#       避免把社区版误判为 Grok Build；安装前若检测到冲突会给出警告。

set -uo pipefail

APP_NAME="Grok Build"
INSTALL_SH_URL="https://x.ai/cli/install.sh"
INSTALL_PS1_URL="https://x.ai/cli/install.ps1"
DOCS_URL="https://x.ai/docs/build/overview"
GROK_HOME="${HOME:-}/.grok"
GROK_BIN_DIR="$GROK_HOME/bin"
GROK_BIN="$GROK_BIN_DIR/grok"
CONFIG_FILE="$GROK_HOME/config.toml"
AUTH_FILE="$GROK_HOME/auth.json"
LOG_DIR="${XDG_CACHE_HOME:-${HOME:-}/.cache}/ai-hub/logs"

info() { printf '%s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }
die()  { printf '错误: %s\n' "$*" >&2; exit 1; }

check_home() {
    if [[ -z "${HOME:-}" || "$HOME" == "/" ]]; then
        die "HOME 为空或为 /，拒绝执行（避免误操作系统目录）"
    fi
}

# ==================== 平台与代理 ====================

detect_platform() {
    case "$(uname -s 2>/dev/null || printf 'unknown')" in
        Darwin)                printf 'mac' ;;
        Linux)                 printf 'linux' ;;   # 含 WSL
        MINGW*|MSYS*|CYGWIN*) printf 'windows' ;;
        *)                     printf 'unknown' ;;
    esac
}

# 官方安装脚本内部的 curl / git 下载常需代理，否则会卡住
detect_proxy() {
    local v p
    for v in ADL_PROXY HTTPS_PROXY https_proxy ALL_PROXY all_proxy HTTP_PROXY http_proxy; do
        p="${!v:-}"
        if [[ -n "$p" ]]; then
            printf '%s' "$p"
            return 0
        fi
    done
    local cands=(
        "http://127.0.0.1:7890"
        "socks5h://127.0.0.1:7890"
        "socks5h://127.0.0.1:7891"
        "http://127.0.0.1:7897"
        "socks5h://127.0.0.1:1080"
        "socks5h://127.0.0.1:10871"
        "socks5h://127.0.0.1:10808"
        "http://127.0.0.1:8080"
    )
    for p in "${cands[@]}"; do
        if curl -fsS -m 3 -x "$p" -o /dev/null "https://www.gstatic.com/generate_204" 2>/dev/null; then
            printf '%s' "$p"
            return 0
        fi
    done
    return 1
}

with_proxy() {
    local proxy
    if proxy=$(detect_proxy); then
        HTTP_PROXY="$proxy" HTTPS_PROXY="$proxy" ALL_PROXY="$proxy" \
            http_proxy="$proxy" https_proxy="$proxy" all_proxy="$proxy" "$@"
    else
        "$@"
    fi
}

# ==================== 安装状态识别 ====================
# 只认定官方安装器放在 ~/.grok/bin/ 的二进制，避免与社区版 grok 混淆。

grok_path() {
    local p
    if [[ -x "$GROK_BIN" ]]; then
        printf '%s' "$GROK_BIN"
        return 0
    fi
    if [[ -x "$GROK_BIN.exe" ]]; then
        printf '%s' "$GROK_BIN.exe"
        return 0
    fi
    p="$(command -v grok 2>/dev/null || true)"
    if [[ -n "$p" && "$p" == *"/.grok/bin/"* ]]; then
        printf '%s' "$p"
        return 0
    fi
    return 1
}

is_official_grok() {
    grok_path >/dev/null 2>&1
}

# 与社区第三方 @vibe-kit/grok-cli（工具 id: grok）的命令名冲突检测
detect_conflict() {
    local p
    p="$(command -v grok 2>/dev/null || true)"
    [[ -z "$p" ]] && return 0
    [[ "$p" == *"/.grok/bin/"* ]] && return 0
    warn "检测到已存在 grok 命令: $p"
    warn "它可能来自社区第三方 @vibe-kit/grok-cli（工具 id: grok），而非官方 Grok Build"
    warn "两者命令名相同、且共用 ${GROK_HOME}/ 目录；官方安装器会覆盖该命令"
    warn "建议二选一：卸载社区版后再装，或保留社区版并改用其配置"
    if [[ "${AI_HUB_NON_INTERACTIVE:-0}" == "1" ]]; then
        warn "非交互模式，继续安装"
        return 0
    fi
    if [[ -t 0 ]]; then
        read -r -p "仍要继续安装官方 Grok Build？[y/N] " ans || true
        case "${ans:-}" in
            y|Y) return 0 ;;
            *)   die "已取消安装" ;;
        esac
    fi
    return 0
}

remove_path() {
    local path="$1" desc="$2"
    if [[ -z "$path" ]]; then
        warn "跳过 ${desc}：路径为空"
        return 0
    fi
    case "$path" in
        /|"$HOME"|"$HOME/"|"$GROK_HOME"|"$GROK_HOME/")
            warn "拒绝删除高风险路径: $path"
            return 1
            ;;
    esac
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        info "${desc} 不存在，跳过: $path"
        return 0
    fi
    if rm -rf -- "$path"; then
        info "已删除 ${desc}: $path"
    else
        warn "删除 ${desc} 失败: $path"
        return 1
    fi
}

# ==================== 安装 / 更新 ====================

auth_hint() {
    info ""
    info "首次使用：在项目目录执行 grok，会打开浏览器完成登录"
    info "  无浏览器 / SSH / CI：grok login --device-auth 或导出 XAI_API_KEY"
    info "  需要 SuperGrok 或 X Premium Plus 订阅（也支持 API Key 按量付费）"
    info "  文档: ${DOCS_URL}"
}

run_official_installer() {
    local platform tmpdir="" proxy rc=0
    platform="$(detect_platform)"

    if [[ "$platform" == "windows" ]] && command -v powershell.exe >/dev/null 2>&1; then
        info "执行官方 Windows PowerShell 安装器: irm ${INSTALL_PS1_URL} | iex"
        # irm 走 .NET 网络栈，代理变量仅作兜底（通常读取系统代理设置）
        if proxy=$(detect_proxy); then
            HTTP_PROXY="$proxy" HTTPS_PROXY="$proxy" ALL_PROXY="$proxy" \
                powershell.exe -NoProfile -ExecutionPolicy Bypass \
                -Command "irm '${INSTALL_PS1_URL}' | iex" || rc=$?
        else
            powershell.exe -NoProfile -ExecutionPolicy Bypass \
                -Command "irm '${INSTALL_PS1_URL}' | iex" || rc=$?
        fi
        [[ $rc -eq 0 ]] || die "官方 PowerShell 安装器执行失败（退出码 $rc）"
        return 0
    fi

    if [[ "$platform" == "unknown" ]]; then
        warn "无法识别平台，按 macOS / Linux 方式尝试官方 install.sh"
    fi

    # 先下载到本地再执行：便于审计内容、注入代理，且不依赖管道退出码
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/aihub-grok-build.XXXXXX")" || die "创建临时目录失败"
    trap 'if [[ -n "${tmpdir:-}" ]]; then rm -rf -- "$tmpdir"; fi' EXIT

    info "下载官方安装脚本: ${INSTALL_SH_URL}"
    with_proxy curl -fsSL --max-time 60 -o "$tmpdir/install.sh" "$INSTALL_SH_URL" \
        || die "下载官方安装脚本失败（检查网络 / 代理后重试）"
    [[ -s "$tmpdir/install.sh" ]] || die "官方安装脚本为空"

    info "执行官方安装脚本"
    if proxy=$(detect_proxy); then
        info "使用代理执行安装: $proxy"
        HTTP_PROXY="$proxy" HTTPS_PROXY="$proxy" ALL_PROXY="$proxy" \
            http_proxy="$proxy" https_proxy="$proxy" \
            bash "$tmpdir/install.sh" || rc=$?
    else
        info "未检测到可用代理，直连执行安装"
        bash "$tmpdir/install.sh" || rc=$?
    fi
    [[ $rc -eq 0 ]] || die "官方安装脚本执行失败（退出码 $rc）"

    rm -rf -- "$tmpdir" && tmpdir=""
    return 0
}

verify_installed() {
    if is_official_grok; then
        return 0
    fi
    # 官方安装器可能把 PATH 写入 shell 配置但当前会话尚未生效
    if [[ -x "$GROK_BIN" || -x "$GROK_BIN.exe" ]]; then
        return 0
    fi
    return 1
}

do_install() {
    local force="${1:-0}"
    check_home
    if [[ "$force" != "1" ]] && is_official_grok; then
        info "${APP_NAME} 已安装（$(do_version)）"
        info "如需重装请加 --force；升级请执行 update"
        return 0
    fi
    detect_conflict
    run_official_installer
    if ! verify_installed; then
        die "安装脚本执行完毕，但未在 ${GROK_BIN_DIR}/ 找到 grok 可执行文件；请新开终端后执行 grok --version 验证"
    fi
    info "${APP_NAME} 安装完成: $(grok_path)"
    auth_hint
}

do_update() {
    local p rc=0
    check_home
    if p="$(grok_path)"; then
        info "执行官方自更新: grok update"
        if with_proxy "$p" update; then
            info "${APP_NAME} 已更新: $("$p" --version 2>/dev/null || printf '版本未知')"
            return 0
        fi
        warn "grok update 失败，回退为重新运行官方安装脚本"
        rc=1
    else
        info "${APP_NAME} 未安装，直接执行安装"
    fi
    detect_conflict
    run_official_installer
    if ! verify_installed; then
        die "更新后仍未找到 grok 可执行文件"
    fi
    info "${APP_NAME}更新/安装完成: $(grok_path)"
    return $rc
}

do_status() {
    local p
    if p="$(grok_path)"; then
        info "${APP_NAME}: $p"
        "$p" --version 2>/dev/null || info "(版本信息获取失败)"
        return 0
    fi
    if command -v grok >/dev/null 2>&1; then
        warn "存在 grok 命令，但不是官方 ${APP_NAME}（路径: $(command -v grok)）"
        warn "可能来自社区第三方 @vibe-kit/grok-cli（工具 id: grok），本工具按未安装处理"
        return 1
    fi
    info "${APP_NAME}: 未安装"
    return 1
}

do_version() {
    local p
    p="$(grok_path)" || return 0
    "$p" --version 2>/dev/null || true
}

do_start() {
    local p
    check_home
    p="$(grok_path)" || die "${APP_NAME} 未安装，请先执行 install"
    if [[ "${AI_HUB_NON_INTERACTIVE:-0}" == "1" ]]; then
        info "非交互模式：请在项目目录手动执行 grok 启动交互式 TUI"
        info "无头用法示例: grok -p \"Explain this codebase\" --output-format streaming-json"
        return 0
    fi
    if [[ ! -t 0 ]]; then
        info "当前无交互终端，改为输出启动指引：在项目目录执行 grok"
        return 0
    fi
    info "启动 ${APP_NAME} TUI（退出请按 Ctrl+C 或使用 /quit）"
    exec "$p"
}

do_uninstall() {
    local p rc=0
    check_home
    if p="$(grok_path)"; then
        info "执行官方卸载: grok uninstall"
        if "$p" uninstall; then
            info "${APP_NAME} 已通过官方命令卸载"
        else
            warn "官方卸载命令失败，改为清理安装目录"
            rc=1
        fi
    else
        info "${APP_NAME} 未安装（未发现 ${GROK_BIN_DIR}/grok）"
    fi
    # 兜底：只清理官方二进制目录，绝不删整个 ~/.grok（社区版共用该目录）
    if [[ -d "$GROK_BIN_DIR" ]]; then
        remove_path "$GROK_BIN_DIR" "Grok Build 二进制目录" || rc=1
    fi
    info "配置 ${CONFIG_FILE} 与凭证 ${AUTH_FILE} 已保留，如需彻底清理请手动删除"
    info "若 shell 配置中仍有 ~/.grok/bin 的 PATH 行，也请手动移除"
    return $rc
}

do_print_url() {
    case "$(detect_platform)" in
        windows)
            if command -v powershell.exe >/dev/null 2>&1; then
                printf '%s\n' "$INSTALL_PS1_URL"
            else
                printf '%s\n' "$INSTALL_SH_URL"
            fi
            ;;
        *) printf '%s\n' "$INSTALL_SH_URL" ;;
    esac
}

show_help() {
    cat <<EOF
${APP_NAME}（xAI 官方终端编码 Agent，命令 grok）跨平台安装脚本

用法: $(basename "$0") <命令> [选项]

命令:
  install [--force]   安装；已安装默认跳过，--force 强制重装
  update              用官方 grok update 升级（未安装则先安装）
  status              检查安装状态（已安装 exit 0 / 未安装 exit 1）
  start               启动交互式 TUI（非交互模式只输出指引）
  uninstall           卸载（优先官方 grok uninstall）
  -v, --version       显示版本（未安装时静默）
  --print-url         打印当前平台的官方安装脚本 URL
  -h, --help          显示本帮助

平台:
  macOS / Linux / WSL / Git Bash : ${INSTALL_SH_URL}
  Windows PowerShell             : ${INSTALL_PS1_URL}
  安装位置: ~/.grok/bin/grok（Windows %USERPROFILE%\\.grok\\bin\\grok.exe）

环境变量:
  AI_HUB_NON_INTERACTIVE=1  非交互，跳过所有确认
  XAI_API_KEY               无浏览器 / CI 环境的 API Key 鉴权
  ADL_PROXY / HTTPS_PROXY   下载与执行安装脚本时使用的代理

注意:
  仓库另有社区第三方 @vibe-kit/grok-cli（工具 id: grok），命令名同为 grok，
  且共用 ~/.grok/ 目录。本脚本只认定 ~/.grok/bin/ 下的官方二进制。
  订阅要求：SuperGrok 或 X Premium Plus，也支持 XAI_API_KEY 按量付费。

文档: ${DOCS_URL}
EOF
}

# ==================== 入口 ====================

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
