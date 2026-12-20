#!/usr/bin/env bash
# 华为云码道 CodeArts CLI —— 官方终端编码 Agent（命令 codearts）跨平台安装 / 更新 / 状态 / 卸载
#
# 官方资料（2026-12 核实）:
#   文档      https://support.huaweicloud.com/usermanual-cli/codeartsagent_cli_0005.html
#   命令      https://support.huaweicloud.com/usermanual-cli/codeartsagent_cli_0034.html
#   安装      macOS / Linux : sh -c "$(curl -L .../install.sh)"
#             Windows PowerShell : irm .../install.ps1 | iex
#   安装位置  ~/.codeartsdoer/installers（PATH 加入该目录，bin/codearts 不直接加入 PATH）
#   配置      ~/.codeartsdoer/codearts_cli.json 或 ~/.codeartsdoer/codearts_cli.jsonc
#   自更新    codearts upgrade     官方卸载：codearts uninstall（交互式确认）
#   授权      浏览器登录，或 CODEARTS_CLI_AK / CODEARTS_CLI_SK 环境变量
#
# 用法:
#   codearts.sh install [--force]   安装（已安装默认跳过，--force 重装）
#   codearts.sh update             用官方 codearts upgrade 升级（未装则先安装）
#   codearts.sh status             检查安装状态（已装 exit 0 / 未装 exit 1）
#   codearts.sh start              启动交互式 TUI（非交互模式只给出提示）
#   codearts.sh uninstall          卸载安装目录，保留 ~/.codeartsdoer 配置与数据
#   codearts.sh -v|--version       显示版本（未安装时静默）
#   codearts.sh --print-url        打印当前平台的官方安装脚本 URL
#   codearts.sh --help             帮助
#
# 环境变量:
#   AI_HUB_NON_INTERACTIVE=1  非交互（跳过交互式卸载确认、不启动 TUI）
#   CODEARTS_INSTALL_ROOT     覆盖官方安装目录（默认 ~/.codeartsdoer/installers）
#   ADL_PROXY / HTTPS_PROXY   下载与执行官方安装脚本时使用的代理

set -uo pipefail

APP_NAME="华为云码道 CodeArts CLI"
BASE_URL="https://cnnorth4-cloudide-marketplace.obs.cn-north-4.myhuaweicloud.com/codearts/cli_tui/install_script"
INSTALL_SH_URL="$BASE_URL/install.sh"
INSTALL_PS1_URL="$BASE_URL/install.ps1"
VERSION_JSON_URL="$BASE_URL/codearts_cli_versioninfo_v1.0.json"
DOCS_URL="https://support.huaweicloud.com/usermanual-cli/codeartsagent_cli_0005.html"
COMMANDS_URL="https://support.huaweicloud.com/usermanual-cli/codeartsagent_cli_0034.html"
DATA_DIR="${HOME:-}/.codeartsdoer"
INSTALL_ROOT="${CODEARTS_INSTALL_ROOT:-$DATA_DIR/installers}"
CONFIG_JSON="$DATA_DIR/codearts_cli.json"
CONFIG_JSONC="$DATA_DIR/codearts_cli.jsonc"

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

# 官方安装器把启动脚本放在 ~/.codeartsdoer/installers/codearts，
# 真正的二进制在 installers/bin/codearts；PATH 只加入前者。
codearts_path() {
    local p
    for p in \
        "$INSTALL_ROOT/codearts" \
        "$INSTALL_ROOT/codearts.cmd" \
        "$INSTALL_ROOT/bin/codearts" \
        "$INSTALL_ROOT/bin/codearts.exe"; do
        if [[ -x "$p" || -f "$p" ]]; then
            printf '%s' "$p"
            return 0
        fi
    done
    p="$(command -v codearts 2>/dev/null || true)"
    if [[ -n "$p" && -x "$p" ]]; then
        printf '%s' "$p"
        return 0
    fi
    return 1
}

safe_remove_dir() {
    local path="$1" desc="$2" base parent
    [[ -n "$path" ]] || { warn "跳过 ${desc}：路径为空"; return 0; }
    case "$path" in
        /|"$HOME"|"$HOME/"|"$DATA_DIR"|"$DATA_DIR/")
            warn "拒绝删除高风险路径: $path"
            return 1
            ;;
    esac
    base="$(basename "$path")"
    parent="$(dirname "$path")"
    [[ "$base" == "installers" && "$parent" == "$DATA_DIR" ]] || {
        warn "拒绝删除非预期安装目录: $path"
        return 1
    }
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

verify_installed() {
    codearts_path >/dev/null 2>&1
}

auth_hint() {
    info ""
    info "登录并开始使用："
    info "  在项目目录执行 codearts，首次启动会自动打开华为云浏览器授权"
    info "  无桌面环境可设置 CODEARTS_CLI_AK / CODEARTS_CLI_SK 后执行 codearts models"
    info "  常用命令：codearts models、codearts run \"任务描述\"、codearts mcp、codearts help"
    info "  文档: ${DOCS_URL} / ${COMMANDS_URL}"
}

run_official_installer() {
    local platform tmpdir="" rc=0 script_path win_path
    platform="$(detect_platform)"

    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/aihub-codearts.XXXXXX")" || die "创建临时目录失败"
    trap 'if [[ -n "${tmpdir:-}" ]]; then rm -rf -- "$tmpdir"; fi' EXIT

    if [[ "$platform" == "windows" ]]; then
        command -v powershell.exe >/dev/null 2>&1 \
            || die "Windows 平台需要 powershell.exe（PowerShell）；请在 PowerShell 中执行: irm '${INSTALL_PS1_URL}' | iex"
        script_path="$tmpdir/install.ps1"
        info "下载官方 Windows 安装脚本: ${INSTALL_PS1_URL}"
        with_proxy curl -fsSL --max-time 60 -o "$script_path" "$INSTALL_PS1_URL" \
            || die "下载官方 PowerShell 安装脚本失败"
        [[ -s "$script_path" ]] || die "官方 PowerShell 安装脚本为空"
        grep -q 'codearts' "$script_path" || die "下载内容不像 CodeArts 官方安装脚本"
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
        grep -q 'codearts' "$script_path" || die "下载内容不像 CodeArts 官方安装脚本"
        info "执行官方安装脚本（版本清单: ${VERSION_JSON_URL}）"
        with_proxy env HOME="$HOME" bash "$script_path" || rc=$?
        [[ $rc -eq 0 ]] || die "官方安装脚本执行失败（退出码 ${rc}）"
    fi

    rm -rf -- "$tmpdir" && tmpdir=""
    return 0
}

do_install() {
    local force="${1:-0}"
    check_home
    if [[ "$force" != "1" ]] && codearts_path >/dev/null 2>&1; then
        info "${APP_NAME} 已安装（$(do_version)）"
        info "如需重装请加 --force；升级请执行 update"
        return 0
    fi
    run_official_installer
    verify_installed || die "安装脚本执行完毕，但未找到 codearts；请新开终端后执行 codearts --version 验证"
    info "${APP_NAME} 安装完成: $(codearts_path)"
    auth_hint
}

do_update() {
    local p rc=0
    check_home
    if p="$(codearts_path)"; then
        info "执行官方自更新: codearts upgrade"
        if with_proxy "$p" upgrade; then
            info "${APP_NAME} 已更新: $("$p" --version 2>/dev/null || printf '版本未知')"
            return 0
        fi
        warn "codearts upgrade 失败，回退为重新运行官方安装脚本"
        rc=1
    else
        info "${APP_NAME} 未安装，直接执行安装"
    fi
    run_official_installer
    verify_installed || die "更新后仍未找到 codearts 可执行文件"
    info "${APP_NAME} 更新/安装完成: $(codearts_path)"
    return $rc
}

do_status() {
    local p
    if p="$(codearts_path)"; then
        info "${APP_NAME}: $p"
        "$p" --version 2>/dev/null || info "(版本信息获取失败)"
        return 0
    fi
    info "${APP_NAME}: 未安装"
    return 1
}

do_version() {
    local p
    p="$(codearts_path)" || return 0
    "$p" --version 2>/dev/null || true
}

do_start() {
    local p
    check_home
    p="$(codearts_path)" || die "${APP_NAME} 未安装，请先执行 install"
    if [[ "${AI_HUB_NON_INTERACTIVE:-0}" == "1" || ! -t 0 ]]; then
        info "非交互模式：请在项目目录手动执行 codearts 启动交互式 TUI"
        info "无头用法示例: codearts run \"分析当前项目并修复失败的测试\""
        return 0
    fi
    info "启动 ${APP_NAME} TUI（退出请按 Ctrl+C）"
    exec "$p"
}

do_uninstall() {
    local p rc=0
    check_home
    p="$(codearts_path || true)"
    # 官方 codearts uninstall 需要交互选择 Yes，且会删除所有相关文件。
    # 这里默认只清理安装目录，避免误删 ~/.codeartsdoer 下的配置、会话与权限数据。
    if [[ -n "$p" && "${AI_HUB_NON_INTERACTIVE:-0}" != "1" && -t 0 ]]; then
        info "官方卸载命令需要交互确认: codearts uninstall（将删除所有相关文件）"
        info "本脚本默认跳过该命令，仅删除安装目录并保留配置与数据"
    fi
    safe_remove_dir "$INSTALL_ROOT" "CodeArts CLI 安装目录" || rc=1
    info "配置与数据目录 ${DATA_DIR} 已保留（${CONFIG_JSON} / ${CONFIG_JSONC}、cli-data 会话和权限配置）"
    info "若 shell 配置中仍有 ${INSTALL_ROOT} 的 PATH 行，请手动移除"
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
${APP_NAME} （华为云官方终端编码 Agent，命令 codearts）跨平台安装脚本

用法: $(basename "$0") <命令> [选项]

命令:
  install [--force]   安装；已安装默认跳过，--force 强制重装
  update              用官方 codearts upgrade 升级（未安装则先安装）
  status              检查安装状态（已安装 exit 0 / 未安装 exit 1）
  start               启动交互式 TUI（非交互模式只输出指引）
  uninstall           清理安装目录，保留 ~/.codeartsdoer 配置与数据
  -v, --version       显示版本（未安装时静默）
  --print-url         打印当前平台的官方安装脚本 URL
  -h, --help          显示本帮助

平台:
  macOS / Linux / WSL : ${INSTALL_SH_URL}
  Windows PowerShell  : ${INSTALL_PS1_URL}
  版本清单: ${VERSION_JSON_URL}
  安装位置: ${INSTALL_ROOT}
  配置位置: ${CONFIG_JSON}（或 .jsonc）

环境变量:
  AI_HUB_NON_INTERACTIVE=1  非交互，跳过确认
  CODEARTS_INSTALL_ROOT     覆盖安装目录
  CODEARTS_CLI_AK / CODEARTS_CLI_SK  无浏览器环境使用的华为云 AK/SK
  ADL_PROXY / HTTPS_PROXY   下载与执行安装脚本时使用的代理

授权与订阅:
  需先开通华为云码道（CodeArts）代码智能体套餐；首次运行 codearts 会自动打开浏览器授权。
  无桌面环境可使用 CODEARTS_CLI_AK / CODEARTS_CLI_SK。

文档: ${DOCS_URL}
命令: ${COMMANDS_URL}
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
