#!/usr/bin/env bash
#
# 脚本名称: vnt.sh
# 功能说明: 安装/更新/卸载 VNT 客户端（vnt2_cli / vnt2_ctrl / vnt2_web）与自托管服务端 vnts2
#   VNT（vnt-dev/vnt，Apache-2.0）是 Rust 实现的 P2P 异地组网工具，
#   所有节点填相同「组网编号 + 服务端」即可组成虚拟局域网，适合做 Tailscale 的开源备胎。
#   - 客户端: macOS / Linux（官方 musl 二进制，glibc 系统同样可运行），安装到用户目录，无需 root
#   - 服务端: vnts2 单二进制（自托管，Web 管理 29871 / 客户端接入 29872），可选注册 systemd user 服务
#   - 不自动启动组网（组网编号/密码需用户自己填写，脚本不代持）
#
# 作者: ops
# 日期: 2026-12-30
# 版本: 1.0.0
#
# 安装模式: binary（GitHub Releases 官方二进制，adl 优先 / curl / wget 回退）
#
set -euo pipefail

VNT_VERSION="${VNT_VERSION:-2.0.13}"
VNTS_VERSION="${VNTS_VERSION:-2.0.10}"
VNT_HOME="${VNT_HOME:-$HOME/.local/share/vnt}"
VNTS_HOME="${VNTS_HOME:-$HOME/.local/share/vnts}"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"


log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

DRY=0
ASSUME_YES=0
UNINSTALL_ALL=0
SERVICE=0
command_exists() { command -v "$1" >/dev/null 2>&1; }

# 参数只允许一个动作；显式选择最新版，不根据空变量自动升级。
umask 077
LATEST=0
ACTION=""
for arg in "$@"; do
    case "$arg" in
        -h|--help)
            cat <<'EOF'
用法：bash vnt.sh [操作] [选项]
  install（默认） | update [--latest]  安装或更新客户端
  server                              安装服务端
  --service                           注册并启动 Linux 用户服务（需预先配置）
  --check | check                     只读检查安装情况
  --status | status                   同时要求客户端已组网，或服务端处于运行状态
  uninstall [--all] [-y|--yes]        卸载当前客户端；--all 包括服务端，保留配置
  --dry-run                           仅预览，不下载、不写入
版本：VNT_VERSION 默认 2.0.13，VNTS_VERSION 默认 2.0.10。
服务配置：~/.config/vnt/config.toml 和 ~/.config/vnts/config.toml，权限 600。
EOF
            exit 0 ;;
        --dry-run) DRY=1 ;;
        --yes|-y) ASSUME_YES=1 ;;
        --all) UNINSTALL_ALL=1 ;;
        --service) SERVICE=1 ;;
        --latest) LATEST=1 ;;
        check|--check|status|--status)
            case "$ACTION" in ""|check|status) ;; *) exit 2 ;; esac
            case "$arg" in *status) ACTION=status ;; *) ACTION=${ACTION:-check} ;; esac ;;
        install|update|server|uninstall)
            [[ -z "$ACTION" ]] || { log_error "不能组合多个操作"; exit 2; }
            ACTION="$arg" ;;
        *) log_error "未知参数: ${arg}（--help 查看用法）"; exit 2 ;;
    esac
done
ACTION=${ACTION:-install}
if [[ "$LATEST" == 1 && "$ACTION" != update ]] ||
   [[ "$ACTION" != uninstall && ( "$ASSUME_YES" == 1 || "$UNINSTALL_ALL" == 1 ) ]] ||
   [[ "$SERVICE" == 1 && "$ACTION" != install && "$ACTION" != update && "$ACTION" != server ]]; then
    log_error "参数组合无效，请查看 --help"; exit 2
fi
valid_version() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
valid_version "$VNT_VERSION" && valid_version "$VNTS_VERSION" || { log_error "版本号应为三段数字"; exit 2; }

detect_target() {
    case "$(uname -s)" in
        Darwin)
            case "$(uname -m)" in
                arm64)  printf 'aarch64-apple-darwin' ;;
                x86_64) printf 'x86_64-apple-darwin' ;;
                *) error_exit "不支持的 macOS 架构: $(uname -m)" ;;
            esac ;;
        Linux)
            case "$(uname -m)" in
                x86_64|amd64)  printf 'x86_64-unknown-linux-musl' ;;
                aarch64|arm64) printf 'aarch64-unknown-linux-musl' ;;
                armv7l)        printf 'armv7-unknown-linux-musleabihf' ;;
                *) error_exit "不支持的 Linux 架构: $(uname -m)" ;;
            esac ;;
        *) error_exit "当前系统 $(uname -s) 不支持（Windows 请自行从 GitHub Releases 下载 msi）" ;;
    esac
}

TARGET="$(detect_target)"

# 仅管理本脚本登记的版本，兼容旧版查询，但不自动接管旧目录。
client_bins="vnt2_cli vnt2_ctrl vnt2_web"
units="$HOME/.config/systemd/user"
tag='# 由 network/vnt/vnt.sh 管理'
stage=
cleanup() {
    if [[ -n "$stage" && "$stage" == "$root"/.stage.???????? && -d "$stage" && ! -L "$stage" ]]; then
        rm -rf -- "$stage"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

safe_dir() {
    local path="$1" p
    [[ "$HOME" == /* && "$HOME" != / && "$path" == "$HOME/"* && "$path" != */ && "$path" != *//* &&
       "$path" =~ ^[a-zA-Z0-9_./+-]+$ && "/$path/" != */../* && "/$path/" != */./* ]] ||
        error_exit "目录必须为用户目录下的规范绝对路径：$path"
    p="$path"
    while [[ "$p" != "$HOME" ]]; do
        [[ ! -L "$p" ]] || error_exit "拒绝通过软链操作目录：$p"
        p="${p%/*}"
    done
}
managed() {
    local d="$1" v
    v="${d##*/v}"
    valid_version "$v" && [[ -d "$d" && ! -L "$d" && -f "$d/.vnt-managed" && ! -L "$d/.vnt-managed" ]] &&
        [[ "$(cat "$d/.vnt-managed")" == "$tag $v" ]]
}
current_dir() {
    local link="$BIN_DIR/vnt2_cli" path
    [[ -L "$link" ]] || return 1
    path=$(readlink "$link") || return 1
    [[ "$path" == "$VNT_HOME"/v*/vnt2_cli ]] || return 1
    path="${path%/*}"
    [[ "$path" == "$VNT_HOME/v${path##*/v}" ]] && valid_version "${path##*/v}" || return 1
    printf '%s\n' "$path"
}
unit_owned() {
    [[ -f "$1" && ! -L "$1" ]] && grep -Fxq "$tag" "$1"
}
check_service() {
    local name="$1"
    systemctl --user is-enabled --quiet "$name" && systemctl --user is-active --quiet "$name"
}
pre_service() {
    [[ "$(uname -s)" == Linux ]] && command_exists systemctl || error_exit "自启仅支持 Linux systemd"
    safe_dir "$units"
    safe_dir "$cfg"
    [[ ! -e "$unit" && ! -L "$unit" ]] || unit_owned "$unit" || error_exit "已有非托管单元，请先人工备份迁移：$unit"
    if unit_owned "$unit"; then
        grep -Fq "ExecStart=$root/v" "$unit" || error_exit "原单元使用其他安装根目录"
    fi
    [[ "$DRY" == 0 ]] || return 0
    local f="$cfg/config.toml"
    [[ -s "$f" && -f "$f" && -O "$f" && ! -L "$f" && "$(stat -c %a "$f")" == 600 ]] ||
        error_exit "请先准备本人所有、权限 600 的配置：$f"
    systemctl --user show-environment >/dev/null || error_exit "无法连接 systemd 用户会话"
}
activate() {
    local args="" tmp was_active=0 was_enabled=0
    [[ "$role" != vnt ]] || args=" --conf $cfg/config.toml"
    mkdir -p "$units"
    tmp=$(mktemp "$units/.$role.XXXXXXXX")
    cat >"$tmp" <<EOF
$tag
[Unit]
Description=VNT $role
[Service]
WorkingDirectory=$cfg
ExecStart=$exe$args
UMask=0077
Restart=on-failure
RestartSec=5
[Install]
WantedBy=default.target
EOF
    if [[ -f "$unit" ]]; then
        if systemctl --user is-active --quiet "$role.service"; then was_active=1; fi
        if systemctl --user is-enabled --quiet "$role.service"; then was_enabled=1; fi
        cp "$unit" "$stage/previous"
        cp "$unit" "$tmp.bak"
        log_info "旧单元备份：$tmp.bak"
    fi
    mv -f "$tmp" "$unit"
    if systemctl --user daemon-reload && systemctl --user enable "$role.service" &&
       systemctl --user restart "$role.service" && sleep 2 && check_service "$role.service"; then
        log_info "$role.service 已启用且运行中"
        if ! command_exists loginctl || [[ "$(loginctl show-user "$(id -u)" -p Linger 2>/dev/null)" != Linger=yes ]]; then
            log_warn "未确认无人登录自启，请核实 loginctl enable-linger"
        fi
        return 0
    fi
    log_error "服务未通过验证，请检查配置、用户会话及 TUN 权限"
    if [[ -f "$stage/previous" ]]; then
        systemctl --user stop "$role.service" || log_warn "新进程可能尚未退出"
        cp "$stage/previous" "$unit"
        if [[ "$was_enabled" == 0 ]]; then systemctl --user disable "$role.service" || log_warn "请核实自启状态"; fi
    else
        systemctl --user disable --now "$role.service" || log_warn "未能停用新单元"
        rm -f "$unit"
    fi
    systemctl --user daemon-reload || log_warn "请手动重载单元"
    if [[ "$was_active" == 1 ]]; then systemctl --user start "$role.service" || log_warn "请手动核实旧服务"; fi
    return 1
}

# 读取发布元数据，只使用官方仓库中匹配架构的资产。
fetch() {
    local url="$1" out="$2"
    if command_exists adl && adl "$url" "${out%/*}" "${out##*/}" && [[ -s "$out" ]]; then
        return 0
    fi
    if command_exists curl; then
        curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --max-time 300 -o "$out" "$url"
    elif command_exists wget; then
        wget --https-only -t 2 -T 60 -O "$out" "$url"
    else
        error_exit "缺少 adl、curl 或 wget"
    fi
    [[ -s "$out" ]] || error_exit "下载为空"
}
verify_binary() {
    local magic
    [[ -s "$1" && -f "$1" && ! -L "$1" ]] || error_exit "缺少程序：${1##*/}"
    magic=$(od -An -N4 -tx1 "$1" | tr -d ' \n')
    case "$TARGET:$magic" in
        *linux*:7f454c46|*darwin:cffaedfe|*darwin:feedfacf|*darwin:cafebabe) ;;
        *) error_exit "程序格式不匹配：${1##*/}" ;;
    esac
}
prepare() {
    local ref="tags/v$version" asset hash actual n member
    command_exists jq || error_exit "读取 GitHub 发布信息需要 jq"
    [[ "$LATEST" != 1 ]] || ref=latest
    fetch "https://api.github.com/repos/vnt-dev/$role/releases/$ref" "$stage/release.json"
    version=$(jq -er '.tag_name | sub("^v";"")' "$stage/release.json")
    valid_version "$version" || error_exit "发布版本无效"
    [[ "$LATEST" == 1 || "$version" == "$pin" ]] || error_exit "发布版本不符"
    set_paths
    if managed "$dest"; then
        for n in $bins; do verify_binary "$dest/$n"; done
        log_info "已安装：$dest"
        return 0
    fi
    [[ ! -e "$dest" && ! -L "$dest" ]] || error_exit "目标已存在，请检查：$dest"
    if [[ "$role" == vnt ]]; then
        asset=$(jq -er --arg target "$TARGET" '[.assets[].name | select(contains($target) and endswith(".zip") and startswith("vnt2-"))] | if length==1 then .[0] else empty end' "$stage/release.json") ||
            error_exit "没有唯一匹配的客户端压缩包：$TARGET"
        [[ "$asset" =~ ^[A-Za-z0-9_.+-]+$ ]] || error_exit "资产名无效"
    else asset="$binary"; fi
    hash=$(jq -er --arg name "$asset" '.assets[] | select(.name==$name) | .digest // ""' "$stage/release.json") ||
        error_exit "发布页没有匹配的资产：$asset"
    [[ "$hash" =~ ^sha256:[a-f0-9]{64}$ ]] || error_exit "官方未提供可用 SHA-256，停止安装"
    fetch "https://github.com/vnt-dev/$role/releases/download/v$version/$asset" "$stage/artifact"
    if command_exists sha256sum; then actual=$(sha256sum "$stage/artifact")
    else actual=$(shasum -a 256 "$stage/artifact"); fi
    [[ "${actual%% *}" == "${hash#sha256:}" ]] || error_exit "SHA-256 不一致，未切换版本"
    mkdir "$stage/pkg"
    if [[ "$role" == vnt ]]; then
        command_exists unzip || error_exit "缺少 unzip"
        unzip -Z1 "$stage/artifact" >"$stage/files"
        for n in $client_bins; do
            member=$(awk -F/ -v n="$n" '$NF==n{print}' "$stage/files")
            [[ "$member" =~ ^[a-zA-Z0-9_./+-]+$ && "$member" != -* ]] || error_exit "压缩包内程序缺失或重复：$n"
            unzip -p "$stage/artifact" "$member" >"$stage/pkg/$n"
        done
    else
        mv "$stage/artifact" "$stage/pkg/$binary"
    fi
    for n in $bins; do
        verify_binary "$stage/pkg/$n"
        chmod 700 "$stage/pkg/$n"
    done
    echo "$tag $version" >"$stage/pkg/.vnt-managed"
    mv "$stage/pkg" "$dest"
    log_info "已校验并安装：$dest"
}
set_paths() {
    dest="$root/v$version"
    if [[ "$role" == vnt ]]; then
        binary=vnt2_cli; bins="$client_bins"
    else
        binary="vnts2-$TARGET-v$version"; bins="$binary"
    fi
    exe="$dest/$binary"
}

check_state() {
    local dir n rc=0 server=0
    printf '客户端锁定版本：%s；服务端锁定版本：%s\n' "$VNT_VERSION" "$VNTS_VERSION"
    if dir=$(current_dir) && [[ -x "$dir/vnt2_cli" ]]; then
        echo "客户端已安装：${dir##*/}"
        [[ "$dir" == "$VNT_HOME/v$VNT_VERSION" ]] || log_warn "客户端版本漂移"
        for n in $client_bins; do
            if [[ ! -x "$dir/$n" || ! -L "$BIN_DIR/$n" || "$(readlink "$BIN_DIR/$n")" != "$dir/$n" ]]; then
                log_warn "缺失或链接不一致：$n"; rc=1
            fi
        done
        if command_exists pgrep && pgrep -x vnt2_cli >/dev/null; then
            echo "客户端进程：运行中"
            if command_exists timeout && timeout 5 "$dir/vnt2_ctrl" info 2>/dev/null |
                awk 'tolower($0) ~ /^[[:space:]]*(status|connection status|状态|连接状态)[[:space:]]*[:=][[:space:]]*(connected|online|已连接|已上线)[[:space:]]*$/ {ok=1}END{exit !ok}'; then
                echo "组网：控制接口报告在线（未验证对端）"
            else
                echo "组网：无法确认，请在本机核实 vnt2_ctrl info"
                [[ "$ACTION" != status ]] || rc=1
            fi
        else
            echo "客户端进程：未启动或无法确认"
            [[ "$ACTION" != status ]] || rc=1
        fi
    else
        echo "客户端：未发现有效软链"
        rc=1
    fi
    for dir in "$VNTS_HOME"/v*; do
        [[ -x "$dir/vnts2-$TARGET-${dir##*/}" ]] || continue
        echo "服务端已安装：${dir##*/}"
        server=1
    done
    for n in vnt vnts; do
        if unit_owned "$units/$n.service"; then
            if command_exists systemctl && check_service "$n.service"; then
                echo "$n：已启用且运行中"
            else
                echo "$n：未启用、未运行或无法确认"
                [[ "$ACTION" != status ]] || rc=1
            fi
        fi
    done
    if [[ "$server" == 1 && ! -x "$BIN_DIR/vnt2_cli" ]]; then
        if [[ "$ACTION" == check ]] || check_service vnts.service; then rc=0; fi
    fi
    return "$rc"
}

uninstall() {
    local current="" d n file answer count=0
    current=$(current_dir || true)
    for d in "$VNT_HOME"/v* "$VNTS_HOME"/v*; do
        [[ "$UNINSTALL_ALL" == 1 || "$d" == "$current" ]] || continue
        managed "$d" || continue
        log_info "将移除托管程序：$d（保留配置、数据和其他文件）"
        count=$((count+1))
    done
    if [[ "$count" == 0 ]]; then log_info "没有可卸载的托管版本，旧目录或非托管文件保留"; return 0; fi
    [[ "$DRY" == 0 ]] || return 0
    if [[ "$ASSUME_YES" != 1 ]]; then
        read -r -p "确认卸载？[y/N] " answer || answer=n
        [[ "$answer" == y || "$answer" == Y ]] || return 0
    fi
    for n in vnt vnts; do
        if [[ "$n" == vnts && "$UNINSTALL_ALL" != 1 ]]; then continue; fi
        file="$units/$n.service"
        if unit_owned "$file"; then
            systemctl --user disable --now "$n.service" || error_exit "停止失败，保留程序"
            rm -f "$file"
            systemctl --user daemon-reload
        fi
    done
    for d in "$VNT_HOME"/v* "$VNTS_HOME"/v*; do
        [[ "$UNINSTALL_ALL" == 1 || "$d" == "$current" ]] || continue
        managed "$d" || continue
        if [[ "${d%/*}" == "$VNT_HOME" ]]; then
            for n in $client_bins; do
                file="$BIN_DIR/$n"
                if [[ -L "$file" && "$(readlink "$file")" == "$d/$n" ]]; then rm -f "$file"; fi
                rm -f "$d/$n"
            done
        else
            rm -f "$d/vnts2-$TARGET-${d##*/}"
        fi
        rm -f "$d/.vnt-managed"
        rmdir "$d" 2>/dev/null || log_info "保留其他文件：$d"
    done
}

case "$ACTION" in check|status) if check_state; then exit 0; else exit 1; fi ;; esac
safe_dir "$VNT_HOME"; safe_dir "$VNTS_HOME"; safe_dir "$BIN_DIR"; safe_dir "$units"
[[ "$VNT_HOME" != "$VNTS_HOME" ]] || error_exit "客户端、服务端不能共用目录"
if [[ "$ACTION" == uninstall ]]; then uninstall; exit 0; fi
role=vnt; root="$VNT_HOME"; version="$VNT_VERSION"
if [[ "$ACTION" == server ]]; then role=vnts; root="$VNTS_HOME"; version="$VNTS_VERSION"; fi
pin="$version"
cfg="$HOME/.config/$role"
unit="$units/$role.service"
set_paths
if [[ "$SERVICE" == 1 ]]; then pre_service; fi
if [[ "$DRY" == 1 ]]; then
    if [[ "$LATEST" == 1 ]]; then log_info "预览：查询最新稳定版 $role，安装到 $root"
    else log_info "预览：$role $TARGET -> $dest"; fi
    if [[ "$SERVICE" == 1 ]]; then log_info "预览：使用 $cfg/config.toml 注册 $unit"; fi
    exit 0
fi
if [[ "$role" == vnt ]]; then
    old=$(current_dir || true)
    for n in $client_bins; do
        file="$BIN_DIR/$n"
        if [[ -e "$file" || -L "$file" ]]; then
            [[ -n "$old" && -L "$file" && "$(readlink "$file")" == "$old/$n" ]] ||
                error_exit "不覆盖其他程序或软链：$file"
        fi
    done
fi
mkdir -p "$root"
stage=$(mktemp -d "$root/.stage.XXXXXXXX")
if [[ "$LATEST" == 0 && ( -e "$dest" || -L "$dest" ) ]]; then
    managed "$dest" || error_exit "不覆盖旧版或非托管目录：$dest，请先备份并移走"
    for n in $bins; do verify_binary "$dest/$n"; done
    log_info "已安装：$dest"
else
    prepare
fi
if [[ "$SERVICE" == 1 ]]; then
    if ! activate; then
        exit 1
    fi
elif unit_owned "$unit"; then
    log_warn "原服务仍使用原版本；确认后加 --service 切换"
fi
if [[ "$role" == vnt ]]; then
    mkdir -p "$BIN_DIR"
    for n in $client_bins; do
        ln -s "$dest/$n" "$stage/$n"
        if [[ -L "$BIN_DIR/$n" ]]; then rm -f "$BIN_DIR/$n"; fi
        if ! mv "$stage/$n" "$BIN_DIR/$n"; then
            for n in $client_bins; do
                if [[ -L "$BIN_DIR/$n" && "$(readlink "$BIN_DIR/$n")" == "$dest/$n" ]]; then rm -f "$BIN_DIR/$n"; fi
                if [[ -n "$old" && ! -e "$BIN_DIR/$n" && ! -L "$BIN_DIR/$n" ]]; then ln -s "$old/$n" "$BIN_DIR/$n"; fi
            done
            error_exit "软链切换失败，已尝试恢复原链接"
        fi
    done
    log_info "客户端入口：$BIN_DIR/vnt2_cli；使用 --conf 指定私有配置"
else
    log_info "服务端程序：$exe；请在 $cfg 中使用独立配置"
fi
