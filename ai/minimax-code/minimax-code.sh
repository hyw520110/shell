#!/usr/bin/env bash
# MiniMax Code —— 官方开源终端编码 Agent（命令 mcode）跨平台安装 / 更新 / 状态 / 卸载
#
# 官方资料（2026-12 核实）:
#   文档      https://agent.minimax.io/docs/cli/quick-start
#   FAQ       https://agent.minimax.io/docs/cli/faq
#   配置      https://agent.minimax.io/docs/cli/configuration
#   安装命令  macOS / Linux / WSL : curl -fsSL https://filecdn.minimax.chat/public/install.sh | bash
#             Windows PowerShell : irm https://filecdn.minimax.chat/public/install.ps1 | iex
#   安装位置  ~/.minimax-code/bin/mcode（可用 MCODE_INSTALL_DIR 覆盖）
#   数据目录  ~/.minimax（配置 config.yaml、会话、日志、登录态；可用 MINIMAX_DATA_DIR 覆盖）
#   自更新    mcode update     卸载：官方安装器无卸载参数，脚本版删除安装目录；npm 版用 npm uninstall
#   登录      mcode login / mcode login --region global / mcode logout
#   订阅      使用 M Plan 账号登录；也支持自定义 Provider / MiniMax API Key
#
# 用法:
#   minimax-code.sh install [--force]   安装（已安装默认跳过，--force 重装）
#   minimax-code.sh update             用官方 mcode update 升级（未装则先安装）
#   minimax-code.sh status             检查安装状态（已装 exit 0 / 未装 exit 1）
#   minimax-code.sh start              启动交互式 TUI（非交互模式只给出提示）
#   minimax-code.sh uninstall          卸载（保留 ~/.minimax 数据目录）
#   minimax-code.sh -v|--version       显示版本（未安装时静默）
#   minimax-code.sh --print-url        打印当前平台的官方安装脚本 URL
#   minimax-code.sh --help             帮助
#
# 环境变量:
#   AI_HUB_NON_INTERACTIVE=1  非交互（跳过所有确认、不启动 TUI）
#   MCODE_INSTALL_DIR         覆盖官方安装目录（默认 ~/.minimax-code）
#   MINIMAX_DATA_DIR          覆盖数据目录（默认 ~/.minimax）
#   MCODE_DOWNLOAD_MIRROR=cn  中国大陆下载镜像
#   ADL_PROXY / HTTPS_PROXY   下载与执行安装脚本时使用的代理
#
# 注意：本工具与现有「MiniMax CLI」（工具 id: minimax，命令 mmx，多模态通用工具）
#       是两个独立产品。本工具命令为 mcode，专注终端编码 Agent。

set -uo pipefail

APP_NAME="MiniMax Code"
INSTALL_SH_URL="https://filecdn.minimax.chat/public/install.sh"
INSTALL_PS1_URL="https://filecdn.minimax.chat/public/install.ps1"
DOCS_URL="https://agent.minimax.io/docs/cli/quick-start"
FAQ_URL="https://agent.minimax.io/docs/cli/faq"
INSTALL_DIR="${MCODE_INSTALL_DIR:-${HOME:-}/.minimax-code}"
MCODE_BIN="$INSTALL_DIR/bin/mcode"
DATA_DIR="${MINIMAX_DATA_DIR:-${HOME:-}/.minimax}"
CONFIG_FILE="$DATA_DIR/config.yaml"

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

mcode_path() {
    local p
    if [[ -x "$MCODE_BIN" ]]; then
        printf '%s' "$MCODE_BIN"
        return 0
    fi
    if [[ -x "$MCODE_BIN.exe" ]]; then
        printf '%s' "$MCODE_BIN.exe"
        return 0
    fi
    # 官方 npm 安装也会提供 mcode；命令名独特，可直接认定
    p="$(command -v mcode 2>/dev/null || true)"
    if [[ -n "$p" ]]; then
        printf '%s' "$p"
        return 0
    fi
    return 1
}

remove_path() {
    local path="$1" desc="$2"
    if [[ -z "$path" ]]; then
        warn "跳过 ${desc}：路径为空"
        return 0
    fi
    case "$path" in
        /|"$HOME"|"$HOME/"|"$DATA_DIR"|"$DATA_DIR/")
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
    info "登录并开始使用："
    info "  中国大陆账号: mcode login"
    info "  全球账号:     mcode login --region global"
    info "  在项目目录运行 mcode 启动 TUI；/status 查看账号、模型与运行状态"
    info "  M Plan 账号可直接使用；也支持自定义 Provider / MiniMax API Key"
    info "  文档: ${DOCS_URL}"
}

run_official_installer() {
    local platform tmpdir="" proxy rc=0
    platform="$(detect_platform)"

    # Alpine / musl：官方安装器明确不支持，提前给出可执行的 npm 替代路径
    if [[ "$platform" == "linux" ]] && [[ -r /etc/os-release ]] \
        && grep -qiE '^ID=(alpine|.*musl.*)' /etc/os-release 2>/dev/null; then
        die "官方安装器不支持 Alpine / musl Linux；请手动使用 npm 安装：npm install -g @minimax-ai/code（需 Node.js 22.19+ / 24.2+ / 25 / 26）"
    fi

    if [[ "$platform" == "windows" ]] && command -v powershell.exe >/dev/null 2>&1; then
        info "执行官方 Windows PowerShell 安装器: irm ${INSTALL_PS1_URL} | iex"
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

    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/aihub-minimax-code.XXXXXX")" || die "创建临时目录失败"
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
            MCODE_INSTALL_DIR="$INSTALL_DIR" MCODE_DOWNLOAD_MIRROR="${MCODE_DOWNLOAD_MIRROR:-}" \
            bash "$tmpdir/install.sh" || rc=$?
    else
        MCODE_INSTALL_DIR="$INSTALL_DIR" MCODE_DOWNLOAD_MIRROR="${MCODE_DOWNLOAD_MIRROR:-}" \
            bash "$tmpdir/install.sh" || rc=$?
    fi
    [[ $rc -eq 0 ]] || die "官方安装脚本执行失败（退出码 $rc）"

    rm -rf -- "$tmpdir" && tmpdir=""
    return 0
}

verify_installed() {
    mcode_path >/dev/null 2>&1
}

do_install() {
    local force="${1:-0}"
    check_home
    if [[ "$force" != "1" ]] && mcode_path >/dev/null 2>&1; then
        info "${APP_NAME} 已安装（$(do_version)）"
        info "如需重装请加 --force；升级请执行 update"
        return 0
    fi
    run_official_installer
    if ! verify_installed; then
        die "安装脚本执行完毕，但未找到 mcode；请新开终端后执行 mcode --version 验证"
    fi
    info "${APP_NAME} 安装完成: $(mcode_path)"
    auth_hint
}

do_update() {
    local p rc=0
    check_home
    if p="$(mcode_path)"; then
        info "执行官方自更新: mcode update"
        if with_proxy "$p" update; then
            info "${APP_NAME} 已更新: $("$p" --version 2>/dev/null || printf '版本未知')"
            return 0
        fi
        warn "mcode update 失败，回退为重新运行官方安装脚本"
        rc=1
    else
        info "${APP_NAME} 未安装，直接执行安装"
    fi
    run_official_installer
    if ! verify_installed; then
        die "更新后仍未找到 mcode 可执行文件"
    fi
    info "${APP_NAME} 更新/安装完成: $(mcode_path)"
    return $rc
}

do_status() {
    local p
    if p="$(mcode_path)"; then
        info "${APP_NAME}: $p"
        "$p" --version 2>/dev/null || info "(版本信息获取失败)"
        return 0
    fi
    info "${APP_NAME}: 未安装"
    return 1
}

do_version() {
    local p
    p="$(mcode_path)" || return 0
    "$p" --version 2>/dev/null || true
}

do_start() {
    local p
    check_home
    p="$(mcode_path)" || die "${APP_NAME} 未安装，请先执行 install"
    if [[ "${AI_HUB_NON_INTERACTIVE:-0}" == "1" ]]; then
        info "非交互模式：请在项目目录手动执行 mcode 启动交互式 TUI"
        info "无头用法示例: mcode exec \"Inspect the failing tests, fix them, and run the relevant tests\""
        return 0
    fi
    if [[ ! -t 0 ]]; then
        info "当前无交互终端，改为输出启动指引：在项目目录执行 mcode"
        return 0
    fi
    info "启动 ${APP_NAME} TUI（退出请按 Ctrl+C）"
    exec "$p"
}

do_uninstall() {
    local p npm_root rc=0
    check_home
    p="$(mcode_path || true)"

    if [[ -n "$p" ]]; then
        # 判断是否为 npm 全局安装（官方 npm 包也是合法安装方式）
        npm_root="$(npm root -g 2>/dev/null || true)"
        if [[ -n "$npm_root" && "$p" == "$npm_root/"* ]]; then
            info "检测到 npm 全局安装，执行: npm uninstall -g @minimax-ai/code"
            npm uninstall -g @minimax-ai/code || rc=1
        fi
    fi

    # 官方脚本版没有卸载子命令，只删除明确的安装目录；数据目录始终保留
    if [[ -d "$INSTALL_DIR" ]]; then
        info "官方安装器无卸载参数，清理安装目录: $INSTALL_DIR"
        remove_path "$INSTALL_DIR" "MiniMax Code 安装目录" || rc=1
    fi

    info "数据目录 ${DATA_DIR} 已保留（含 config.yaml、会话与登录态），如需彻底清理请手动删除"
    info "若 shell 配置中仍有 ${INSTALL_DIR}/bin 的 PATH 行，也请手动移除"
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
${APP_NAME}（MiniMax 官方开源终端编码 Agent，命令 mcode）跨平台安装脚本

用法: $(basename "$0") <命令> [选项]

命令:
  install [--force]   安装；已安装默认跳过，--force 强制重装
  update              用官方 mcode update 升级（未安装则先安装）
  status              检查安装状态（已安装 exit 0 / 未安装 exit 1）
  start               启动交互式 TUI（非交互模式只输出指引）
  uninstall           卸载（保留 ~/.minimax 数据目录）
  -v, --version       显示版本（未安装时静默）
  --print-url         打印当前平台的官方安装脚本 URL
  -h, --help          显示本帮助

平台:
  macOS / Linux / WSL : ${INSTALL_SH_URL}
  Windows PowerShell : ${INSTALL_PS1_URL}
  安装位置: ~/.minimax-code/bin/mcode
  数据目录: ~/.minimax（config.yaml / 会话 / 登录态）
  注意: 官方安装器不支持 Alpine / musl Linux

环境变量:
  AI_HUB_NON_INTERACTIVE=1  非交互，跳过所有确认
  MCODE_INSTALL_DIR         覆盖安装目录（默认 ~/.minimax-code）
  MINIMAX_DATA_DIR          覆盖数据目录（默认 ~/.minimax）
  MCODE_DOWNLOAD_MIRROR=cn  中国大陆下载镜像
  ADL_PROXY / HTTPS_PROXY   下载与执行安装脚本时使用的代理

订阅:
  使用 M Plan 账号登录（mcode login / mcode login --region global）
  也支持自定义 Provider / MiniMax API Key

注意:
  本工具与现有「MiniMax CLI」（id: minimax，命令 mmx，多模态通用工具）不同。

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
