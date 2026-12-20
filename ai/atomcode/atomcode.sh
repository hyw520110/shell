#!/usr/bin/env bash
# AtomCode —— CSDN / AtomGit 官方终端编码 Agent（命令 atomcode）跨平台安装 / 更新 / 状态 / 卸载
#
# 官方资料（2026-12 核实）:
#   文档      https://atomcode.atomgit.com/docs/zh/getting-started.html
#   配置      https://atomcode.atomgit.com/docs/zh/configuration.html
#   登录      https://atomcode.atomgit.com/docs/zh/login.html
#   安装      macOS / Linux / 鸿蒙 PC : curl -fsSL .../scripts/install.sh | sh
#             Windows PowerShell     : irm .../scripts/install.ps1 | iex
#             npm                    : npm install -g "@atomgit.com/atomcode"
#             Homebrew               : brew install --cask atomcode
#   安装位置  官方脚本默认 /usr/local/bin（可写时），否则 ~/.local/bin；本脚本固定用户态 ~/.local/bin 避免 sudo
#   数据目录  ~/.atomcode（config.toml、auth.toml、sessions、datalog）
#   自更新    TUI /upgrade；脚本版优先 atomcode upgrade，失败则重跑官方安装器
#   卸载      atomcode uninstall --yes --keep-data（保留 ~/.atomcode）
#
# 用法:
#   atomcode.sh install [--force]   安装（已安装默认跳过，--force 重装）
#   atomcode.sh update             升级（未装则先安装）
#   atomcode.sh status             检查安装状态（已装 exit 0 / 未装 exit 1）
#   atomcode.sh start              启动交互式 TUI（非交互模式只给出提示）
#   atomcode.sh uninstall          卸载程序，保留 ~/.atomcode 配置与会话
#   atomcode.sh -v|--version       显示版本（未安装时静默）
#   atomcode.sh --print-url        打印当前平台的官方安装脚本 URL
#   atomcode.sh --help             帮助
#
# 环境变量:
#   AI_HUB_NON_INTERACTIVE=1  非交互（不启动 TUI）
#   ATOMCODE_PREFIX           覆盖安装目录（默认 ~/.local/bin）
#   ATOMCODE_HOME             覆盖数据目录（默认 ~/.atomcode）
#   ATOMCODE_VERSION          指定官方 release tag
#   ADL_PROXY / HTTPS_PROXY   下载与执行官方安装脚本时使用的代理

set -uo pipefail

APP_NAME="AtomCode"
RAW_BASE="https://raw.atomgit.com/atomgit_atomcode/atomcode/raw/main"
INSTALL_SH_URL="$RAW_BASE/scripts/install.sh"
INSTALL_PS1_URL="$RAW_BASE/scripts/install.ps1"
DOCS_URL="https://atomcode.atomgit.com/docs/zh/getting-started.html"
CONFIG_DOCS_URL="https://atomcode.atomgit.com/docs/zh/configuration.html"
LOGIN_DOCS_URL="https://atomcode.atomgit.com/docs/zh/login.html"
PREFIX="${ATOMCODE_PREFIX:-${HOME:-}/.local/bin}"
DATA_DIR="${ATOMCODE_HOME:-${HOME:-}/.atomcode}"
CONFIG_FILE="$DATA_DIR/config.toml"
AUTH_FILE="$DATA_DIR/auth.toml"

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
        HarmonyOS|OpenHarmony) printf 'harmony' ;;
        MINGW*|MSYS*|CYGWIN*) printf 'windows' ;;
        *)                     printf 'unknown' ;;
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

atomcode_path() {
    local p
    for p in \
        "$PREFIX/atomcode" \
        "$PREFIX/atomcode.exe" \
        "/usr/local/bin/atomcode" \
        "$HOME/.atomcode/bin/atomcode" \
        "$HOME/.atomcode/bin/atomcode.exe"; do
        if [[ -x "$p" ]]; then
            printf '%s' "$p"
            return 0
        fi
    done
    p="$(command -v atomcode 2>/dev/null || true)"
    if [[ -n "$p" && -x "$p" ]]; then
        printf '%s' "$p"
        return 0
    fi
    return 1
}

verify_installed() {
    atomcode_path >/dev/null 2>&1
}

auth_hint() {
    info ""
    info "登录并开始使用："
    info "  在项目目录执行 atomcode，首次启动会进入 3 步向导"
    info "  AtomGit CodingPlan 登录: atomcode login（命令行）或 TUI 内 /login"
    info "  自有模型：TUI 内 /provider，或编辑 ${CONFIG_FILE}"
    info "  查看状态: atomcode status；退出登录: atomcode logout"
    info "  文档: ${DOCS_URL} / ${LOGIN_DOCS_URL}"
}

run_official_installer() {
    local platform tmpdir="" rc=0 script_path win_path
    platform="$(detect_platform)"

    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/aihub-atomcode.XXXXXX")" || die "创建临时目录失败"
    trap 'if [[ -n "${tmpdir:-}" ]]; then rm -rf -- "$tmpdir"; fi' EXIT

    if [[ "$platform" == "windows" ]]; then
        command -v powershell.exe >/dev/null 2>&1 \
            || die "Windows 平台需要 powershell.exe；请在 PowerShell 中执行: irm '${INSTALL_PS1_URL}' | iex"
        script_path="$tmpdir/install.ps1"
        info "下载官方 Windows 安装脚本: ${INSTALL_PS1_URL}"
        with_proxy curl -fsSL --max-time 60 -o "$script_path" "$INSTALL_PS1_URL" \
            || die "下载官方 PowerShell 安装脚本失败"
        [[ -s "$script_path" ]] || die "官方 PowerShell 安装脚本为空"
        grep -qi 'atomcode' "$script_path" || die "下载内容不像 AtomCode 官方安装脚本"
        if command -v cygpath >/dev/null 2>&1; then
            win_path="$(cygpath -w "$script_path" 2>/dev/null || printf '%s' "$script_path")"
        else
            win_path="$script_path"
        fi
        info "执行官方 PowerShell 安装脚本"
        with_proxy powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$win_path" || rc=$?
        [[ $rc -eq 0 ]] || die "官方 PowerShell 安装脚本执行失败（退出码 ${rc}）"
    else
        script_path="$tmpdir/install.sh"
        info "下载官方安装脚本: ${INSTALL_SH_URL}"
        with_proxy curl -fsSL --max-time 60 -o "$script_path" "$INSTALL_SH_URL" \
            || die "下载官方安装脚本失败"
        [[ -s "$script_path" ]] || die "官方安装脚本为空"
        grep -q 'atomcode' "$script_path" || die "下载内容不像 AtomCode 官方安装脚本"
        info "执行官方安装脚本（用户态安装到 ${PREFIX}）"
        with_proxy env HOME="$HOME" ATOMCODE_PREFIX="$PREFIX" ATOMCODE_HOME="$DATA_DIR" \
            ATOMCODE_VERSION="${ATOMCODE_VERSION:-}" sh "$script_path" || rc=$?
        [[ $rc -eq 0 ]] || die "官方安装脚本执行失败（退出码 ${rc}）"
    fi

    rm -rf -- "$tmpdir" && tmpdir=""
    return 0
}

do_install() {
    local force="${1:-0}"
    check_home
    if [[ "$force" != "1" ]] && atomcode_path >/dev/null 2>&1; then
        info "${APP_NAME} 已安装（$(do_version)）"
        info "如需重装请加 --force；升级请执行 update"
        return 0
    fi
    run_official_installer
    verify_installed || die "安装脚本执行完毕，但未找到 atomcode；请新开终端后执行 atomcode --version 验证"
    info "${APP_NAME} 安装完成: $(atomcode_path)"
    auth_hint
}

do_update() {
    local p=""
    check_home
    if p="$(atomcode_path)"; then
        info "尝试官方自更新: atomcode upgrade"
        if with_proxy "$p" upgrade; then
            info "${APP_NAME} 已更新: $("$p" --version 2>/dev/null || printf '版本未知')"
            return 0
        fi
        warn "atomcode upgrade 不可用或失败，回退为重新运行官方安装脚本"
    else
        info "${APP_NAME} 未安装，直接执行安装"
    fi
    run_official_installer
    verify_installed || die "更新后仍未找到 atomcode 可执行文件"
    info "${APP_NAME} 更新/安装完成: $(atomcode_path)"
}

do_status() {
    local p
    if p="$(atomcode_path)"; then
        info "${APP_NAME}: $p"
        "$p" --version 2>/dev/null || info "(版本信息获取失败)"
        [[ -f "$CONFIG_FILE" ]] && info "配置: $CONFIG_FILE" || info "配置: 尚未生成（首次运行向导或 /provider 后写入）"
        return 0
    fi
    info "${APP_NAME}: 未安装"
    return 1
}

do_version() {
    local p
    p="$(atomcode_path)" || return 0
    "$p" --version 2>/dev/null || true
}

do_start() {
    local p
    check_home
    p="$(atomcode_path)" || die "${APP_NAME} 未安装，请先执行 install"
    if [[ "${AI_HUB_NON_INTERACTIVE:-0}" == "1" || ! -t 0 ]]; then
        info "非交互模式：请在项目目录手动执行 atomcode 启动交互式 TUI"
        info "无头用法示例: atomcode -p \"分析当前项目并修复失败的测试\" -y"
        return 0
    fi
    info "启动 ${APP_NAME} TUI（退出请按 Ctrl+C 或 /quit）"
    exec "$p"
}

safe_remove_file() {
    local path="$1" desc="$2"
    [[ -n "$path" ]] || return 0
    if [[ -e "$path" || -L "$path" ]]; then
        if rm -f -- "$path"; then
            info "已删除 ${desc}: $path"
        else
            warn "删除 ${desc} 失败: $path"
            return 1
        fi
    fi
}

do_uninstall() {
    local p="" rc=0
    check_home
    if p="$(atomcode_path)"; then
        info "执行官方卸载（保留数据）: atomcode uninstall --yes --keep-data"
        if ! with_proxy "$p" uninstall --yes --keep-data; then
            warn "官方卸载命令失败，尝试 atomcode uninstall --keep-data"
            if ! with_proxy "$p" uninstall --keep-data; then
                warn "官方卸载命令不可用，改为只清理本脚本管理的二进制"
                rc=1
            fi
        fi
    fi

    # 兜底：只删除明确命名的二进制，不触碰 ~/.atomcode 数据目录
    safe_remove_file "$PREFIX/atomcode" "AtomCode 二进制" || rc=1
    safe_remove_file "$PREFIX/atomcode.exe" "AtomCode Windows 二进制" || rc=1
    safe_remove_file "/usr/local/bin/atomcode" "系统级 AtomCode 二进制" || rc=1

    info "数据目录 ${DATA_DIR} 已保留（${CONFIG_FILE}、${AUTH_FILE}、sessions、datalog）"
    info "若 shell 配置中仍有 ${PREFIX} 的 PATH 行，请手动移除"
    return $rc
}

do_print_url() {
    case "$(detect_platform)" in
        windows) printf '%s\n' "$INSTALL_PS1_URL" ;;
        *)       printf '%s\n' "$INSTALL_SH_URL" ;;
    esac
}

show_help() {
    cat <<EOF
${APP_NAME} （CSDN / AtomGit 官方终端编码 Agent，命令 atomcode）跨平台安装脚本

用法: $(basename "$0") <命令> [选项]

命令:
  install [--force]   安装；已安装默认跳过，--force 强制重装
  update              官方 upgrade 优先，失败则重跑官方安装脚本
  status              检查安装状态（已安装 exit 0 / 未安装 exit 1）
  start               启动交互式 TUI（非交互模式只输出指引）
  uninstall           卸载程序，保留 ~/.atomcode 配置与会话
  -v, --version       显示版本（未安装时静默）
  --print-url         打印当前平台的官方安装脚本 URL
  -h, --help          显示本帮助

平台:
  macOS / Linux / 鸿蒙 PC / WSL : ${INSTALL_SH_URL}
  Windows PowerShell            : ${INSTALL_PS1_URL}
  npm 备用安装: npm install -g "@atomgit.com/atomcode"
  Homebrew 备用安装: brew install --cask atomcode
  安装位置: ${PREFIX}/atomcode
  数据目录: ${DATA_DIR}（config.toml / auth.toml / sessions）

环境变量:
  AI_HUB_NON_INTERACTIVE=1  非交互，不启动 TUI
  ATOMCODE_PREFIX           覆盖安装目录
  ATOMCODE_HOME             覆盖数据目录
  ATOMCODE_VERSION          指定官方 release tag
  ADL_PROXY / HTTPS_PROXY   下载与执行安装脚本时使用的代理

登录:
  AtomGit CodingPlan: atomcode login（命令行）或 TUI 内 /login
  自有模型：TUI 内 /provider，或编辑 ${CONFIG_FILE}

文档: ${DOCS_URL}
配置: ${CONFIG_DOCS_URL}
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
