#!/usr/bin/env bash
# ZeroTier One 包管理模式：macOS、Linux；不自动加入网络
set -euo pipefail
trap 'echo "操作失败（第 $LINENO 行），请检查包源和权限" >&2' ERR
die() { echo "$*" >&2; exit 1; }
action= dry=0 yes=0
for arg in "$@"; do
    case "$arg" in
        -h|--help) echo '用法：zerotier.sh [--install|--update|--uninstall|--check] [--dry-run] [-y|--yes]'; exit 0 ;;
        --dry-run) dry=1 ;;
        -y|--yes) yes=1 ;;
        install|update|uninstall|status|--install|--update|--uninstall|--check)
            [[ -z "$action" ]] || exit 2
            action=${arg#--} ;;
        *) echo "参数错误，请查看 --help" >&2; exit 2 ;;
    esac
done
action=${action:-install}
pkg=zerotier-one
case "$(uname -s)" in
    Darwin) pm=brew ;;
    Linux)
        if command -v apt-get >/dev/null; then pm=apt-get
        elif command -v dnf >/dev/null; then pm=dnf
        else pm=yum; fi ;;
    *) die "当前系统不支持" ;;
esac
command -v "$pm" >/dev/null || die "缺少 $pm"
installed() {
    case "$pm" in
        brew) brew list --cask "$pkg" >/dev/null 2>&1 ;;
        apt-get) [[ "$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null)" == 'install ok installed' ]] ;;
        *) rpm -q "$pkg" >/dev/null 2>&1 ;;
    esac
}
echo "$(uname -sm) / $pm / $action" >&2
if [[ "$action" == status || "$action" == check ]]; then
    echo "目标版本：已配置软件源提供的版本（未锁定）"
    if installed; then
        case "$pm" in
            brew) brew list --versions --cask "$pkg" ;;
            apt-get) dpkg-query -W "$pkg" ;;
            *) rpm -q "$pkg" ;;
        esac
    else echo "未检测到包管理器安装记录"; fi
    if command -v zerotier-cli >/dev/null; then
        zerotier-cli info || die "请检查服务和 CLI 权限"
    fi
    exit 0
fi
if installed; then
    if [[ "$action" == install ]]; then echo "已安装，使用 --update 更新"; exit 0; fi
else
    if command -v zerotier-cli >/dev/null || [[ -d "/Applications/ZeroTier One.app" ]]; then
        die "非当前包管理器安装，请使用原安装渠道"
    fi
    case "$action" in
        uninstall) echo "未安装"; exit 0 ;;
        update) die "请先安装" ;;
    esac
fi
if [[ "$pm" == brew ]]; then
    case "$action" in
        update) cmd=(brew upgrade --cask "$pkg") ;;
        *) cmd=(brew "$action" --cask "$pkg") ;;
    esac
else
    case "$action" in
        uninstall) cmd=("$pm" remove -y "$pkg") ;;
        update) cmd=("$pm" upgrade -y "$pkg")
            if [[ "$pm" == apt-get ]]; then cmd=(apt-get install --only-upgrade -y "$pkg"); fi ;;
        install) cmd=("$pm" install -y "$pkg") ;;
    esac
    if [[ "$EUID" != 0 ]]; then cmd=(sudo "${cmd[@]}"); fi
fi
if [[ "$dry" == 1 ]]; then echo "预览：${cmd[*]}"; exit 0; fi
if [[ "$action" == uninstall && "$yes" == 0 ]]; then
    [[ -t 0 ]] || die "非交互卸载需 --yes"
    read -rp "可能中断远程连接，确认卸载？[y/N] " reply
    [[ "$reply" == y || "$reply" == Y ]] || exit 0
fi
"${cmd[@]}"
if [[ "$action" == uninstall ]]; then
    if installed; then die "卸载后仍有安装记录"; fi
else
    installed || die "未检测到安装记录，请检查包源"
    zerotier-cli -v
fi
