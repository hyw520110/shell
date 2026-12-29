#!/usr/bin/env bash
# 安装、更新或卸载 bsdtar；用户模式只管理自己的命令和运行库，不替换系统 tar。
set -euo pipefail
export LC_ALL=C
name=${BASH_SOURCE[0]##*/}
action=install scope=auto yes=false
root="${HOME:?无法确定用户主目录}/.local/opt/bsdtar"
link="$HOME/.local/bin/bsdtar"
pkg=libarchive-tools
tmp=""
log_info() { printf '[INFO] %s\n' "$*" >&2; }
error_exit() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() { echo '参数错误，请使用 --help 查看用法' >&2; exit 2; }
trap 'error_exit "第 $LINENO 行执行失败，请检查软件源和目录权限"' ERR
cleanup() {
    if [ -n "$tmp" ] && [ -d "$tmp" ]; then
        rm -rf "$tmp"
        if [ "$created" = true ]; then rmdir "$root" 2>/dev/null || log_info '保留非空安装目录'; fi
    fi
}
created=false
trap cleanup EXIT

help() {
    cat <<EOF
用法：bash $name [install|update|uninstall|--check] [--user|--system] [-y|--yes]
  install      默认安装。已有可用的 bsdtar 时不重复安装。
  update       从已配置的 APT 软件源更新，不执行系统整体升级。
  uninstall    只移除所选方式安装的工具，不自动清除其他依赖。
  --check      只检查命令和版本，不联网、不写文件。
  --user       安装到 ~/.local/bin，运行库放在 ~/.local/opt/bsdtar。
  --system     使用系统包管理器安装，需已具备 root 权限。
  -y, --yes    同意卸载。非交互卸载必须提供此参数。
普通用户默认 --user，root 默认 --system。支持 Debian/Ubuntu（含 WSL）。
可通过 BSDTAR_VERSION 指定 libarchive-tools 的完整包版本；默认使用本机 APT 候选版本。
EOF
}

check_root() { [ "$EUID" -eq 0 ] || error_exit '系统模式需要 root，请用 sudo 执行或改用 --user'; }
check_os() {
    [ "$(uname -s)" = Linux ] && [ -r /etc/debian_version ] || error_exit '安装和移除仅支持 Ubuntu、Debian 和对应的 WSL 发行版'
    local tool
    for tool in apt-get apt-cache dpkg-query dpkg-deb dpkg; do
        command -v "$tool" >/dev/null || error_exit "缺少 $tool"
    done
}
managed() {
    [ -L "$link" ] && [ "$(readlink "$link")" = "$root/current/bsdtar" ] &&
        [ -L "$root/current" ] && [ -f "$root/current/.owned" ] &&
        [ "$(cat "$root/current/.owned")" = install-bsdtar-v1 ]
}
check_tool() {
    local exe=$1 v
    [ -x "$exe" ] || return 1
    v=$("$exe" --version 2>/dev/null) || return 1
    [[ "$v" == *bsdtar* ]] || return 1
    printf '%s：%s\n' "$exe" "${v%%$'\n'*}"
}
confirm() {
    if [ "$yes" != true ]; then
        [ -t 0 ] || error_exit '非交互卸载需要 --yes'
        local reply
        read -r -p "确认卸载 $scope 模式的 bsdtar？[y/N] " reply || exit 1
        [[ "$reply" = y || "$reply" = Y ]] || { log_info '已取消'; exit 0; }
    fi
}
# APT 使用已签名的软件包索引。用户模式不调用 sudo，也不写入 dpkg 数据库。
extract_deb() {
    local package=$1 version=$2 sha file
    sha=$(apt-cache show "$package=$version" | awk '/^SHA256:/ && !n++ {print $2}')
    [[ "$sha" =~ ^[a-f0-9]{64}$ ]] || error_exit "$package 没有有效的 SHA-256，请先刷新 APT 索引"
    (
        cd "$tmp"
        apt-get -o Acquire::Retries=2 -o APT::Get::AllowUnauthenticated=false download "$package=$version"
    ) || error_exit "$package 下载失败，请检查 APT 软件源和索引"
    set -- "$tmp/${package}_"*.deb
    [ "$#" -eq 1 ] && [ -s "$1" ] || error_exit "$package 下载文件无效"
    file=$1
    printf '%s  %s\n' "$sha" "$file" | sha256sum -c - >/dev/null || error_exit "$package 校验失败"
    dpkg-deb -x "$file" "$tmp/files"
}

user_install() {
    local version=$1 library old="" dest
    if managed; then
        old=$(readlink "$root/current")
        [[ "$old" =~ ^release\.[A-Za-z0-9]+$ ]] || error_exit '当前安装记录异常，拒绝覆盖'
        if [ "$(cat "$root/current/.version")" = "$version" ] && check_tool "$link"; then
            log_info "已是目标版本：$version"; return
        fi
    elif [ -e "$link" ] || [ -L "$link" ] || [ -e "$root" ] || [ -L "$root" ]; then
        error_exit '目标位置已有其他文件，请先核对，不自动覆盖'
    fi
    umask 077
    mkdir -p "${link%/*}"
    if [ ! -d "$root" ]; then mkdir -p "$root"; created=true; fi
    test -d "$root" && test ! -L "$root" && test -O "$root" || error_exit '用户安装目录不安全'
    tmp=$(mktemp -d "$root/.install.XXXXXXXX")
    library=$(apt-cache show "$pkg=$version" | awk '/^Depends:/ && !n++ {gsub(/,/, " "); for(i=2;i<=NF;i++) if ($i ~ /^libarchive[0-9]+(t64)?$/) print $i}')
    [[ "$library" =~ ^libarchive[0-9]+(t64)?$ ]] || error_exit '无法从 APT 确认 libarchive 运行库'
    log_info "准备安装 $pkg 和 $library，版本 $version"
    extract_deb "$pkg" "$version"
    extract_deb "$library" "$version"
    mkdir "$tmp/release"
    mv "$tmp/files/usr/bin/bsdtar" "$tmp/release/bsdtar.bin"
    set -- "$tmp"/files/usr/lib/*/libarchive.so.[0-9]*
    for library in "$@"; do
        if [ -L "$library" ] && [ -f "$library" ]; then break; fi
    done
    [[ -L "$library" && -f "$library" && ${library##*/} =~ ^libarchive\.so\.[0-9]+$ ]] || error_exit '找不到 libarchive 运行库'
    cp -pL "$library" "$tmp/release/${library##*/}"
    cat > "$tmp/release/bsdtar" <<'LAUNCH'
#!/bin/sh
set -eu
dir=$(dirname "$(readlink -f "$0")")
LD_LIBRARY_PATH="$dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" exec "$dir/bsdtar.bin" "$@"
LAUNCH
    chmod 755 "$tmp/release/bsdtar"
    echo install-bsdtar-v1 > "$tmp/release/.owned"
    printf '%s\n' "$version" > "$tmp/release/.version"
    check_tool "$tmp/release/bsdtar" >/dev/null || error_exit 'bsdtar 缺少运行库，原版本保持不变'
    dest="release.${tmp##*.}"
    mv -T "$tmp/release" "$root/$dest"
    ln -s "$dest" "$tmp/current"
    mv -Tf "$tmp/current" "$root/current"
    if [ -z "$old" ] && ! ln -s "$root/current/bsdtar" "$link"; then
        rm -f "$root/current"; rm -rf "$root/$dest"
        error_exit '无法创建用户命令，已撤销本次安装'
    fi
    if ! check_tool "$link"; then
        if [ -n "$old" ]; then ln -s "$old" "$tmp/restore"; mv -Tf "$tmp/restore" "$root/current"
        else rm -f "$link" "$root/current"; fi
        rm -rf "$root/$dest"
        error_exit '安装验证失败，已撤销本次切换'
    fi
    created=false
    if [ -n "$old" ]; then rm -rf "$root/$old"; fi
    case ":${PATH}:" in *":$HOME/.local/bin:"*) ;; *) log_info '当前终端未包含 ~/.local/bin，请在调用前设置 PATH' ;; esac
}

main() {
    local arg executable="" version current="" chosen=false
    for arg in "$@"; do
        case "$arg" in
            --help|-h) help; return ;;
            install|--install|update|--update|uninstall|--uninstall|--check|check)
                [ "$chosen" = false ] || usage_error
                action=${arg#--}; chosen=true ;;
            --user|--system) [ "$scope" = auto ] || usage_error; scope=${arg#--} ;;
            -y|--yes) yes=true ;;
            *) usage_error ;;
        esac
    done
    if [ "$scope" = auto ]; then
        if [ "$EUID" = 0 ]; then scope=system; else scope=user; fi
    fi
    if [ "$scope" = system ]; then executable=/usr/bin/bsdtar
    elif managed; then executable="$link"
    else executable=$(command -v bsdtar || true); fi
    if [ "$action" = check ]; then
        check_tool "$executable" || error_exit '没有找到可用的 bsdtar'
        return
    fi
    check_os
    if [ "$scope" = system ]; then check_root; fi
    if [ "$action" = uninstall ]; then
        if [ "$scope" = user ]; then
            if ! managed; then log_info '未安装本脚本管理的用户版，无需卸载';return;fi
            local old
            old=$(readlink "$root/current")
            [[ "$old" =~ ^release\.[a-zA-Z0-9]+$ ]] || error_exit '安装目录异常'
            confirm
            rm -f "$link" "$root/current"
            rm -rf "$root/$old"
            rmdir "$root" 2>/dev/null || log_info '目录中有其他文件，已保留'
        else
            if ! dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null |grep -qx installed; then log_info '尚未安装，无需卸载';return;fi
            confirm
            apt-get -s remove "$pkg" | awk -v p="$pkg" '/^Remv / && $2!=p {exit 1}' || error_exit '卸载会影响其他软件，请先人工核对依赖'
            apt-get -y remove "$pkg"
        fi
        log_info '已卸载 bsdtar'
        return
    fi
    if [ "$action" = install ] && [ -z "${BSDTAR_VERSION:-}" ] && check_tool "$executable"; then log_info '已安装 bsdtar';return;fi
    if [ "$scope" = system ]; then apt-get update;fi
    version=${BSDTAR_VERSION:-$(apt-cache policy "$pkg" | awk '/Candidate:/ {print $2}')}
    [[ "$version" =~ ^[0-9][A-Za-z0-9._:+~-]*$ ]] || error_exit '找不到候选版本，请先更新 APT 索引'
    if [ "$scope" = user ]; then
        if managed; then current=$(cat "$root/current/.version"); fi
        if [ -n "$current" ] && dpkg --compare-versions "$version" lt "$current";then error_exit '不自动降级';fi
        user_install "$version"
    else
        apt-get install --no-install-recommends --no-remove -y "$pkg=$version"
        check_tool /usr/bin/bsdtar || error_exit '安装后检查失败，请运行 apt-get -f install 检查依赖'
    fi
}

main "$@"
