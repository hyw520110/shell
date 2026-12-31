#!/usr/bin/env bash
#
# 脚本名称: tailscale.sh
# 功能说明: 安装/更新/卸载/检查 Tailscale（跨网远程组网，适合公司与回家直连）
#   - macOS: 通过 Homebrew 安装/更新 Tailscale.app（brew --cask）；已安装则跳过安装
#     macOS 12 (Monterey) 无法安装当前 Tailscale（要求 macOS 13+），自动锁定到最后一个兼容版本 1.102.4（官方 .pkg）
#   - Linux: 优先使用官方包仓库安装脚本（https://tailscale.com/install.sh）或系统包管理器
#   - 幂等: 已安装时安装动作直接返回并输出版本；支持 --check 只读状态检查
#   - 不自动执行 `tailscale up`（需用户手动登录绑定账号，避免脚本代持身份）
#
# 作者: ops
# 日期: 2026-12-28
# 版本: 1.1.0
#
# 安装模式: package（包管理器 / 官方仓库安装脚本）
#
# 用法:
#   bash tailscale.sh                 # 安装（默认）
#   bash tailscale.sh install         # 安装
#   bash tailscale.sh update          # 更新到仓库最新版（未安装则执行安装）
#   bash tailscale.sh uninstall       # 卸载（交互确认）
#   bash tailscale.sh uninstall --yes # 跳过确认
#   bash tailscale.sh status          # 只读检查（= --check）
#   bash tailscale.sh install --signed-source  显式使用官方签名 bookworm 软件源
#   bash tailscale.sh --connect        打开客户端登录或连接 Linux 服务
#   bash tailscale.sh --dry-run        预览操作
#   bash tailscale.sh --help
#
# 环境变量:
#   TAILSCALE_ALLOW_INSTALL_SCRIPT=1  Linux 下允许使用官方 install.sh（默认 0；设为 0 则仅用系统包管理器）
#   TAILSCALE_VERSION                 可选版本锁定（如 1.106.6）；默认空=跟随官方滚动更新，
#                                     设置后 --check 会比较已安装版本与锁定版本并提示版本漂移
#   MACOS12_PIN=1.102.4               macOS 12 下自动锁定的 Tailscale 版本（最后一个兼容 12 的官方 .pkg）
#
# 退出码: 0 成功 / 1 执行失败 / 2 参数错误

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAILSCALE_ALLOW_INSTALL_SCRIPT="${TAILSCALE_ALLOW_INSTALL_SCRIPT:-0}"
TAILSCALE_VERSION="${TAILSCALE_VERSION:-}"
# macOS 12 (Monterey) 无法安装当前 Tailscale（要求 macOS 13+）；自动锁定到最后一个兼容的官方 .pkg 版本。
# 官方已下架 1.102.5，故默认用 1.102.4（仍可从 https://pkgs.tailscale.com/stable 下载）。
MACOS12_PIN="${MACOS12_PIN:-1.102.4}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

usage() {
    cat <<'USAGE'
Tailscale 安装/卸载/状态检查（macOS / Linux）

用法:
  bash tailscale.sh                   安装（默认）
  bash tailscale.sh install           安装
  bash tailscale.sh update            更新（未安装则安装）
  bash tailscale.sh uninstall         卸载（交互确认）
  bash tailscale.sh uninstall --yes   跳过确认
  bash tailscale.sh status            只读检查（与 --check 等价）
  bash tailscale.sh --check           只读检查
  bash tailscale.sh --installed       仅检查客户端是否可执行
  bash tailscale.sh --online          检查本机是否已登录且在线（需要 jq）
  bash tailscale.sh --service-check   检查系统服务是否自启且运行
  bash tailscale.sh --peer-ip 名称    检查本机与指定设备在线，输出唯一组网 IPv4（需要 jq）
  bash tailscale.sh --setup-node      交互式安装、启用服务并按需登录；可加 --dry-run
  bash tailscale.sh install --signed-source --verify-package  校验只读版安装包，不安装
  bash tailscale.sh install --signed-source  按挂载方式选择签名源或独立安装
  bash tailscale.sh --connect        打开客户端登录或连接 Linux 服务
  bash tailscale.sh --dry-run        预览操作
  bash tailscale.sh --help            帮助

环境变量:
  TAILSCALE_ALLOW_INSTALL_SCRIPT=1    Linux 允许使用官方 https://tailscale.com/install.sh（默认 0）
                                      设为 0 则仅使用系统包管理器（apt/dnf/yum）

  TAILSCALE_VERSION                   可选版本锁定；默认空=跟随官方滚动更新，设置后 --check 提示版本漂移

说明:
  - 脚本只负责安装/更新/卸载，不自动执行 `tailscale up`（登录绑定需人工确认）。
  - macOS 通过 Homebrew cask 安装/更新 Tailscale.app；Linux 通过官方仓库/包管理器安装/更新。
  - 回家/公司跨网远程推荐两端都装 Tailscale 并登录同一 tailnet。

退出码: 0 成功 / 1 执行失败 / 2 参数错误
USAGE
}

detect_os() {
    case "$(uname -s)" in
        Darwin) OS="macos" ;;
        Linux)
            OS="linux"
            DISTRO="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"' | tr 'A-Z' 'a-z')"
            ;;
        *) error_exit "不支持的操作系统: $(uname -s)" ;;
    esac
}

if ! command_exists tailscale && [[ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]]; then
    tailscale() { /Applications/Tailscale.app/Contents/MacOS/Tailscale "$@"; }
fi

tailscale_version() {
    local detected
    if [[ "${OS:-}" == macos && -d /Applications/Tailscale.app ]]; then
        detected=$(/usr/bin/defaults read /Applications/Tailscale.app/Contents/Info CFBundleShortVersionString 2>/dev/null || true)
        if [[ -n "$detected" ]]; then printf '%s\n' "$detected"; return 0; fi
    fi
    if command_exists tailscale; then
        tailscale version 2>/dev/null | awk 'NR==1 && $1 ~ /^[0-9]+[.][0-9]+[.][0-9]+/ {print $1}' || true
        return 0
    fi
    if [[ "${OS:-}" == "macos" ]] && [[ -d "/Applications/Tailscale.app" ]]; then
        /usr/bin/defaults read /Applications/Tailscale.app/Contents/Info CFBundleShortVersionString 2>/dev/null || true
        return 0
    fi
    return 1
}

tailscale_installed() {
    command_exists tailscale || { [[ "${OS:-}" == "macos" ]] && [[ -d "/Applications/Tailscale.app" ]]; }
}

# 只使用一次本机状态快照。不打印控制台链接、账号、设备列表等原始信息。
inspect_network() {
    local peer="${1:-}" result
    command -v tailscale >/dev/null || error_exit "未找到组网客户端，请先安装"
    command -v jq >/dev/null || error_exit "检查组网在线状态需要 jq"
    result=$(tailscale status --json 2>/dev/null | jq -er --arg name "$peer" '
        if .BackendState != "Running" then "stopped"
        elif .Self.Online != true then "offline"
        elif $name == "" then "running"
        else
            [(.Peer // {})[] | select((.HostName // "" | ascii_downcase) == ($name | ascii_downcase))] as $peers |
            if ($peers|length)==0 then "absent"
            elif ($peers|length)>1 then "ambiguous"
            elif $peers[0].Online!=true then "peer_offline"
            else [$peers[0].TailscaleIPs[]? | select(test("^100[.][0-9]+[.][0-9]+[.][0-9]+$"))] |
                if length==1 then .[0] else "no_ip" end
            end
        end') || error_exit "无法读取组网状态，请检查本机客户端及授权"
    case "$result" in
        running) log_info "本机已登录且在线" ;;
        stopped) error_exit "本机组网未运行，请核实登录及连接状态" ;;
        offline) error_exit "本机组网离线" ;;
        absent) error_exit "当前网络未找到目标设备：$peer" ;;
        ambiguous) error_exit "当前网络有同名设备：$peer，拒绝自动选取" ;;
        peer_offline) error_exit "$peer 当前离线，请检查电源和组网服务" ;;
        *) [[ "$result" =~ ^100[.]([6-9][0-9]|1[01][0-9]|12[0-7])[.][0-9]{1,3}[.][0-9]{1,3}$ ]] ||
               error_exit "未取得唯一有效的组网 IPv4 地址"
           printf '%s\n' "$result" ;;
    esac
}

check_node_service() {
    command -v systemctl >/dev/null || error_exit "此检查需要 systemd"
    systemctl is-enabled --quiet tailscaled && systemctl is-active --quiet tailscaled ||
        error_exit "tailscaled 未通过开机自启与运行验证"
}

setup_node() {
    if [[ "$1" == 1 ]]; then
        log_info "预览：安装缺失客户端、启用自启服务，未登录时由本人授权，不修改 SSH"
        return 0
    fi
    [[ "$OS" == linux ]] && command -v systemctl >/dev/null || error_exit "仅支持使用 systemd 的目标机"
    [[ -t 0 && -t 1 ]] || error_exit "请在本人交互终端执行节点配置"
    if ! tailscale_installed; then
        bash "$SCRIPT_DIR/tailscale.sh" install --signed-source
    fi
    sudo systemctl enable --now tailscaled
    check_node_service
    if ! tailscale ip -4 >/dev/null 2>&1; then
        sudo tailscale up
    fi
    if command -v jq >/dev/null; then inspect_network; fi
    tailscale ip -4
}

do_check() {
    local ver ip status_out latest=""
    log_info "系统: $(uname -s) $(uname -m)"
    if [ -n "$TAILSCALE_VERSION" ]; then
        log_info "脚本锁定版本: Tailscale ${TAILSCALE_VERSION}"
    else
        log_info "脚本锁定版本: 无（跟随官方滚动更新）"
    fi
    if tailscale_installed; then
        ver="$(tailscale_version || true)"
        log_info "已安装版本: Tailscale ${ver:-版本未知}"
        if [ -n "$TAILSCALE_VERSION" ] && [ -n "$ver" ] && [ "$ver" != "$TAILSCALE_VERSION" ]; then
            log_warn "版本漂移：已安装 ${ver}，与脚本锁定版本 ${TAILSCALE_VERSION} 不一致，请执行 update 或调整 TAILSCALE_VERSION"
        fi
        if [[ "${OS:-}" == "macos" ]] && command_exists brew && brew list --cask tailscale >/dev/null 2>&1; then
            latest="$(brew info --cask tailscale 2>/dev/null | head -1 | awk '{print $NF}' | tr -d ':,')"
            [ -n "$latest" ] && log_info "仓库可用版本: ${latest}"
        elif command_exists apt-cache && dpkg -s tailscale >/dev/null 2>&1; then
            latest="$(apt-cache policy tailscale 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
            [ -n "$latest" ] && log_info "仓库可用版本: ${latest}"
        fi
        if command_exists tailscale; then
            status_out="$(tailscale status --peers=false 2>/dev/null | head -1 || true)"
            ip="$(tailscale ip -4 2>/dev/null | head -1 || true)"
            [[ -n "$ip" ]] && log_info "Tailscale IPv4: ${ip}"
            [[ -n "$status_out" ]] && log_info "状态: ${status_out}"
            if [[ -z "$ip" ]]; then
                log_warn "未检测到 Tailscale IPv4，可能尚未登录（请手动执行: sudo tailscale up 或打开 Tailscale.app）"
            fi
        fi
    else
        log_info "未安装 Tailscale"
        return 1
    fi
    if [[ "${OS:-}" == "macos" ]]; then
        command_exists brew && log_info "Homebrew: $(command -v brew)" || log_warn "未找到 Homebrew（macOS 安装需要 brew）"
    fi
    return 0
}

macos_major() {
    sw_vers -productVersion 2>/dev/null | awk -F. '{print $1}'
}

install_macos_pkg() {
    # 通过官方 .pkg 下载并安装指定版本（用于 macOS 12 锁定版本场景）
    local ver="$1" pkg tmpdir v2
    command_exists curl || error_exit "需要 curl 以下载 Tailscale .pkg"
    [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || error_exit "版本格式错误"
    tmpdir="$(mktemp -d /tmp/ts-pkg.XXXXXXXX)" || error_exit "无法创建临时目录"
    TS_TMP="$tmpdir"
    trap 'rm -rf "${TS_TMP:?}"' EXIT
    pkg="${tmpdir}/Tailscale-${ver}-macos.pkg"
    log_info "下载 Tailscale ${ver} 官方 .pkg..."
    if ! curl --proto "=https" --max-time 180 -fL --retry 2 -o "$pkg" "https://pkgs.tailscale.com/stable/Tailscale-${ver}-macos.pkg"; then
        log_error "下载失败: Tailscale-${ver}-macos.pkg（该版本可能已从官方下架，请调整 TAILSCALE_VERSION）"
        rm -rf "$tmpdir"
        return 1
    fi
    if ! /usr/sbin/pkgutil --check-signature "$pkg" | grep -F 'Developer ID Installer: Tailscale Inc.' >/dev/null; then
        error_exit "无法确认安装包签名，取消安装"
    fi
    sudo /usr/sbin/installer -pkg "$pkg" -target /
    if ! command_exists tailscale && [[ ! -d "/Applications/Tailscale.app" ]]; then
        log_error "安装后未检测到 Tailscale（.app 或 CLI 均缺失）"
        return 1
    fi
    rm -rf "$tmpdir"
    v2=$(/usr/bin/defaults read /Applications/Tailscale.app/Contents/Info CFBundleShortVersionString 2>/dev/null || true)
    [[ "$v2" == "$ver" ]] || error_exit "安装后版本不符：期望 $ver，实际 ${v2:-未知}"
    log_info "安装完成: Tailscale $v2"
    log_info "下一步（需人工确认登录）: sudo tailscale up 或在 Tailscale.app 中登录同一 tailnet"
    return 0
}

install_macos() {
    local major ver
    major="$(macos_major)"
    if tailscale_installed; then
        ver="$(tailscale_version || true)"
        log_info "Tailscale 已安装 (${ver:-未知版本})，跳过安装"
        return 0
    fi
    # macOS 12 或显式指定版本 → 走官方 .pkg 下载；否则（macOS 13+）走 Homebrew cask
    if [ -n "$TAILSCALE_VERSION" ] || [ "$major" = "12" ]; then
        if [ -z "$TAILSCALE_VERSION" ]; then
            TAILSCALE_VERSION="$MACOS12_PIN"
            log_warn "macOS 12 (Monterey) 无法安装当前 Tailscale（要求 macOS 13+），自动锁定到最后一个兼容版本 ${MACOS12_PIN}"
        fi
        install_macos_pkg "$TAILSCALE_VERSION"
        return $?
    fi
    command_exists brew || error_exit "macOS 安装 Tailscale 需要 Homebrew，请先安装 brew 或从 App Store 安装 Tailscale"
    log_info "通过 Homebrew 安装 Tailscale..."
    brew list --cask tailscale >/dev/null 2>&1 && log_info "brew cask tailscale 已存在" || brew install --cask tailscale
    ver="$(tailscale_version || true)"
    log_info "安装完成: Tailscale ${ver:-已安装}"
    log_info "下一步（需人工确认登录）: 打开 Tailscale.app 登录，或执行: sudo tailscale up"
    return 0
}

# 发行版代号可能与软件源代号不同。只在用户显式指定并确认兼容基线时使用。
# 不可变系统：只读提取签名仓库内的程序与服务单元，不执行 deb 维护脚本。
usr_is_readonly() {
    local flags
    flags=$(findmnt -n -o OPTIONS -T /usr/share/keyrings) || error_exit "无法识别 /usr 挂载状态"
    [[ ",$flags," == *,ro,* ]]
}

install_local_bundle() (
    set -euo pipefail
    local arch flags url=https://pkgs.tailscale.com/stable/debian work rel hash v file sum part
    local cli=/usr/local/bin/tailscale daemon=/usr/local/sbin/tailscaled
    local unit=/etc/systemd/system/tailscaled.service
    local marker='# shell-managed: tailscale-local-v1'
    local fingerprint=2596A99EAAB33821893C0A79458CA832957F5868
    local created_cli=0 created_daemon=0 created_unit=0 done_ok=0
    for part in curl gpgv dpkg dpkg-deb sha256sum systemctl findmnt gzip tar; do
        command_exists "$part" || error_exit "缺少 $part"
    done
    arch=$(dpkg --print-architecture)
    case "$arch" in amd64|arm64) ;; *) error_exit "未适配的架构：$arch" ;; esac
    for part in /usr/local/bin /usr/local/sbin /etc/systemd/system /var/lib; do
        [[ -d "$part" && ! -L "$part" && "$(stat -c %u "$part")" == 0 ]] || error_exit "目标目录不安全：$part"
        flags=$(findmnt -n -o OPTIONS -T "$part")
        [[ ",$flags," == *,rw,* ]] || error_exit "目录挂载为只读：$part"
    done
    for part in "$cli" "$daemon" "$unit"; do
        [[ ! -e "$part" && ! -L "$part" ]] || error_exit "保留已有文件，请先核实：$part"
    done
    [[ "$(systemctl show -p LoadState tailscaled.service)" == LoadState=not-found ]] || error_exit "已有其他 tailscaled 单元，未覆盖"
    [[ -c /dev/net/tun ]] || error_exit "未找到 /dev/net/tun"
    umask 077
    work=$(mktemp -d /tmp/tailscale-local.XXXXXXXX)
    clean_local_bundle() {
        local code=$?
        trap - EXIT
        if [[ "$done_ok" != 1 ]]; then
            if [[ "$created_unit" == 1 ]]; then
                sudo systemctl disable --now tailscaled.service || log_warn "请核实服务状态"
                sudo rm -f -- "$unit" || log_warn "请核实服务文件"
                sudo systemctl daemon-reload || log_warn "请重载 systemd"
            fi
            if [[ "$created_daemon" == 1 ]]; then sudo rm -f -- "$daemon" || log_warn "请核实服务程序"; fi
            if [[ "$created_cli" == 1 ]]; then sudo rm -f -- "$cli" || log_warn "请核实客户端程序"; fi
        fi
        if [[ "$work" == /tmp/tailscale-local.???????? && -d "$work" && -O "$work" && ! -L "$work" ]]; then
            rm -rf -- "$work"
        fi
        exit "$code"
    }
    trap clean_local_bundle EXIT
    trap 'exit 130' INT TERM HUP
    cd "$work"
    fetch_ts() { curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 10 --max-time 240 "$url/$1" -o "$2"; }
    fetch_ts bookworm.noarmor.gpg key
    fetch_ts dists/bookworm/InRelease release
    gpgv --status-fd 1 --keyring "$work/key" "$work/release" 2>/dev/null |
        awk -v fp="$fingerprint" '$2=="VALIDSIG" && ($3==fp || $NF==fp){ok=1}END{exit !ok}' ||
        error_exit "官方签名验证失败，未安装"
    rel="main/binary-$arch/Packages.gz"
    hash=$(awk -v f="$rel" '/^SHA256:/{s=1;next} /^[^ ]/{s=0} s && $3==f {print $1}' release)
    [[ "$hash" =~ ^[a-f0-9]{64}$ ]] || error_exit "索引中无唯一 SHA-256"
    fetch_ts "dists/bookworm/$rel" index.gz
    printf '%s  index.gz\n' "$hash" | sha256sum -c --status || error_exit "索引校验失败"
    gzip -dc index.gz | awk -v RS="" -F'\n' '/^Package: tailscale\n/ {
        v=""; f=""; h=""
        for(i=1;i<=NF;i++) {
            if($i~/^Version: /)v=substr($i,10)
            if($i~/^Filename: /)f=substr($i,11)
            if($i~/^SHA256: /)h=substr($i,9)
        }
        if(v~/^[0-9]+\.[0-9]+\.[0-9]+$/) print v,f,h
    }' | LC_ALL=C sort -k1,1Vr >versions
    read -r v file sum <versions || error_exit "无兼容的稳定版本"
    [[ "$file" == "pool/tailscale_${v}_${arch}.deb" && "$sum" =~ ^[0-9a-f]{64}$ ]] || error_exit "官方包元数据不符"
    log_info "检测到只读 /usr，使用官方包 $v（$arch）；不重挂载、不写 APT 源"
    fetch_ts "$file" ts.deb
    printf '%s  ts.deb\n' "$sum" | sha256sum -c --status || error_exit "官方包 SHA-256 不匹配"
    [[ "$(dpkg-deb -f ts.deb Package)" == tailscale && "$(dpkg-deb -f ts.deb Version)" == "$v" &&
       "$(dpkg-deb -f ts.deb Architecture)" == "$arch" ]] || error_exit "包名、架构或版本不符"
    dpkg-deb --fsys-tarfile ts.deb | tar -xf - ./usr/bin/tailscale ./usr/sbin/tailscaled ./lib/systemd/system/tailscaled.service
    for part in usr/bin/tailscale usr/sbin/tailscaled lib/systemd/system/tailscaled.service; do
        [[ -s "$part" && -f "$part" && ! -L "$part" ]] || error_exit "包内缺少文件：$part"
    done
    {
        echo "$marker"
        sed -e 's|/usr/sbin/tailscaled|/usr/local/sbin/tailscaled|g' \
            -e 's|^EnvironmentFile=/etc/default/tailscaled$|Environment="PORT=41641" "FLAGS="|' lib/systemd/system/tailscaled.service
    } >tailscaled.service
    grep -q '^ExecStart=/usr/local/sbin/tailscaled ' tailscaled.service &&
        grep -q '^Environment="PORT=41641"' tailscaled.service || error_exit "官方单元格式有变化，停止安装"
    if [[ "${1:-}" == --verify-package ]]; then
        log_info "官方程序包与服务模板已验证，未提权、未安装"
        exit 0
    fi
    echo "接下来需要目标主机当前登录账号的 sudo 密码。"
    sudo -v
    sudo install -o root -g root -m 0755 usr/bin/tailscale "$cli"
    created_cli=1
    sudo install -o root -g root -m 0755 usr/sbin/tailscaled "$daemon"
    created_daemon=1
    sudo install -o root -g root -m 0644 tailscaled.service "$unit"
    created_unit=1
    sudo systemctl daemon-reload
    sudo systemctl enable --now tailscaled.service
    systemctl is-enabled --quiet tailscaled.service && systemctl is-active --quiet tailscaled.service || error_exit "服务启动检查失败"
    "$cli" version >/dev/null
    done_ok=1
    log_info "安装成功：$v，已启用开机自启；登录授权需本人确认。"
)

prepare_signed_source() (
    set -euo pipefail
    local key=/usr/share/keyrings/tailscale-archive-keyring.gpg
    local list=/etc/apt/sources.list.d/tailscale.list
    local url=https://pkgs.tailscale.com/stable/debian tmp item candidate
    grep -Eiq '^ID="?deepin"?$' /etc/os-release && grep -q '^bookworm' /etc/debian_version ||
        error_exit "当前系统或软件源基线不兼容，未修改软件源"
    command_exists curl && command_exists apt-get && command_exists gpgv || error_exit "缺少 curl、apt-get 或 gpgv"
    tmp=$(mktemp -d)
    trap 'rm -f "$tmp/key" "$tmp/list" "$tmp/release"; rmdir "$tmp" || :' EXIT
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 50 --retry 2 "$url/bookworm.noarmor.gpg" -o "$tmp/key"
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 50 --retry 2 "$url/dists/bookworm/InRelease" -o "$tmp/release"
    gpgv --keyring "$tmp/key" "$tmp/release" >/dev/null 2>&1 || error_exit "无法验证 Tailscale 仓库签名"
    printf 'deb [signed-by=%s] %s bookworm main\n' "$key" "$url" >"$tmp/list"
    for item in "$key" "$list"; do
        [[ ! -L "$item" ]] || error_exit "拒绝覆盖软链：$item"
        if [[ -e "$item" ]]; then
            candidate="$tmp/key"; if [[ "$item" == "$list" ]]; then candidate="$tmp/list"; fi
            [[ -f "$item" ]] && cmp -s "$candidate" "$item" || error_exit "已有不同配置，保留原文件：$item"
        fi
    done
    if [[ ! -f "$key" ]]; then sudo install -m 644 "$tmp/key" "$key"; fi
    if [[ ! -f "$list" ]]; then sudo install -m 644 "$tmp/list" "$list"; fi
    log_info "已验证专用软件源。回退时仅移除本次新增的 $list 和 $key"
)

install_linux() {
    local ver
    if tailscale_installed; then
        ver="$(tailscale_version || true)"
        log_info "Tailscale 已安装 (${ver:-未知版本})，跳过安装"
        return 0
    fi

    # 优先系统包管理器已配置仓库的场景；否则使用官方安装脚本（可关闭）
    if command_exists apt-get; then
        if dpkg -s tailscale >/dev/null 2>&1; then
            log_info "tailscale 包已安装，跳过"
            return 0
        fi
    elif command_exists dnf; then
        if rpm -q tailscale >/dev/null 2>&1; then
            log_info "tailscale 包已安装，跳过"
            return 0
        fi
    elif command_exists yum; then
        if rpm -q tailscale >/dev/null 2>&1; then
            log_info "tailscale 包已安装，跳过"
            return 0
        fi
    fi

    if [[ "$TAILSCALE_ALLOW_INSTALL_SCRIPT" == "1" ]]; then
        command_exists curl || error_exit "需要 curl 以使用官方安装脚本（或设置 TAILSCALE_ALLOW_INSTALL_SCRIPT=0 改用包管理器）"
        log_info "使用 Tailscale 官方安装脚本（会配置官方仓库并安装）..."
        log_warn "将从 https://tailscale.com/install.sh 下载并执行官方安装脚本；如不允许请设置 TAILSCALE_ALLOW_INSTALL_SCRIPT=0"
        ( tmp="$(mktemp /tmp/ts-install.XXXXXXXX)"
          trap 'rm -f "${tmp:?}"' EXIT
          curl --proto '=https' -fsSL --retry 2 --max-time 90 https://tailscale.com/install.sh -o "$tmp"
          sh "$tmp"
        )
    else
        log_info "TAILSCALE_ALLOW_INSTALL_SCRIPT=0，仅尝试系统包管理器..."
        if command_exists apt-get; then
            sudo apt-get update -y
            sudo apt-get install -y --no-remove tailscale
        elif command_exists dnf; then
            sudo dnf install -y tailscale
        elif command_exists yum; then
            sudo yum install -y tailscale
        else
            error_exit "未找到支持的包管理器，且已禁用官方安装脚本"
        fi
    fi

    if command_exists systemctl; then
        sudo systemctl enable --now tailscaled
        systemctl is-enabled --quiet tailscaled && systemctl is-active --quiet tailscaled || error_exit "tailscaled 未通过开机自启与运行验证"
    fi

    ver="$(tailscale_version || true)"
    command_exists tailscale || error_exit "安装后未找到 tailscale 命令"
    log_info "安装完成: Tailscale ${ver:-已安装}"
    log_info "下一步（需人工确认登录）: sudo tailscale up"
    return 0
}

update_macos() {
    local major before after
    major="$(macos_major)"
    if ! tailscale_installed; then
        log_info "Tailscale 未安装，转为执行安装"
        install_macos
        return $?
    fi
    before="$(tailscale_version || true)"
    local target="${TAILSCALE_VERSION:-}" app=/Applications/Tailscale.app
    if [[ "$major" == 12 && -z "$target" ]]; then target="$MACOS12_PIN"; fi
    if [[ -n "$target" ]]; then
        [[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || error_exit "版本格式错误"
        before=$(/usr/bin/defaults read "$app/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)
        [[ "$before" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || error_exit "无法识别应用版本，停止自动更新"
        if [[ "$before" == "$target" ]]; then log_info "已是目标版本 $target"; return 0; fi
        if ! awk -v a="$before" -v b="$target" 'BEGIN{split(a,x,"[.]");split(b,y,"[.]");for(i=1;i<=3;i++)if(x[i]+0!=y[i]+0)exit(x[i]+0>y[i]+0);exit 1}'; then
            error_exit "拒绝降级：$before -> $target"
        fi
        if [[ -e "$app/Contents/_MASReceipt/receipt" ]] || { command_exists brew && brew list --cask tailscale >/dev/null 2>&1; }; then
            error_exit "请通过原安装渠道更新，不使用 pkg 覆盖"
        fi
        /usr/sbin/pkgutil --file-info "$app/Contents/MacOS/Tailscale" | grep -E '^pkgid: (io|com)\.tailscale[.]' >/dev/null || error_exit "无法确定官方 pkg 来源，请手动核对"
        install_macos_pkg "$target"
        return $?
    fi
    if command_exists brew && brew list --cask tailscale >/dev/null 2>&1; then
        log_info "通过 Homebrew 更新 Tailscale...（当前 ${before:-未知版本}）"
        brew upgrade --cask tailscale
    elif [[ -d "/Applications/Tailscale.app" ]]; then
        log_warn "检测到 Tailscale.app 非 brew 安装（如 App Store/官方 .pkg 版），请在 App Store 或重新下载 .pkg 中更新；当前版本 ${before:-未知}"
        return 0
    else
        log_info "未找到可更新的安装通道，转为安装流程"
        install_macos
        return $?
    fi
    after="$(tailscale_version || true)"
    log_info "更新完成: ${before:-未知} -> ${after:-未知}"
    if [ -n "$TAILSCALE_VERSION" ] && [ -n "$after" ] && [ "$after" != "$TAILSCALE_VERSION" ]; then
        log_warn "版本漂移：更新后版本 ${after} 与锁定版本 ${TAILSCALE_VERSION} 不一致"
    fi
    return 0
}

update_linux() {
    if grep -Fqx '# shell-managed: tailscale-local-v1' /etc/systemd/system/tailscaled.service 2>/dev/null; then
        error_exit "当前为只读系统的独立安装，不能使用 APT 更新；请先备份状态再手动升级"
    fi
    local before after
    if ! tailscale_installed; then
        log_info "Tailscale 未安装，转为执行安装"
        install_linux
        return $?
    fi
    before="$(tailscale_version || true)"
    log_info "更新 Tailscale...（当前 ${before:-未知版本}）"
    if command_exists apt-get && dpkg -s tailscale >/dev/null 2>&1; then
        sudo apt-get update -y
        sudo apt-get install -y --only-upgrade tailscale
    elif command_exists dnf && rpm -q tailscale >/dev/null 2>&1; then
        sudo dnf upgrade -y tailscale
    elif command_exists yum && rpm -q tailscale >/dev/null 2>&1; then
        sudo yum update -y tailscale
    elif [[ "$TAILSCALE_ALLOW_INSTALL_SCRIPT" == "1" ]]; then
        log_info "未识别到系统包，改用官方安装脚本更新"
        ( tmp="$(mktemp /tmp/ts-install.XXXXXXXX)"
          trap 'rm -f "${tmp:?}"' EXIT
          curl --proto '=https' -fsSL --retry 2 --max-time 90 https://tailscale.com/install.sh -o "$tmp"
          sh "$tmp"
        )
    else
        error_exit "未找到可更新的包管理器，且已禁用官方安装脚本"
    fi
    after="$(tailscale_version || true)"
    log_info "更新完成: ${before:-未知} -> ${after:-未知}"
    if [ -n "$TAILSCALE_VERSION" ] && [ -n "$after" ] && [ "$after" != "$TAILSCALE_VERSION" ]; then
        log_warn "版本漂移：更新后版本 ${after} 与锁定版本 ${TAILSCALE_VERSION} 不一致"
    fi
    return 0
}

uninstall_macos() {
    local ans
    if ! tailscale_installed; then
        log_info "Tailscale 未安装，无需卸载"
        return 0
    fi
    if [[ "${ASSUME_YES:-0}" -ne 1 ]]; then
        if [[ ! -t 0 ]]; then
            error_exit "非交互卸载必须显式指定 --yes"
        fi
        printf '确认卸载 Tailscale？(y/N): '
        read -r ans || ans=""
        [[ "$ans" == "y" || "$ans" == "Y" ]] || { log_info "已取消"; exit 0; }
    fi
    if command_exists brew && brew list --cask tailscale >/dev/null 2>&1; then
        brew uninstall --cask tailscale
    elif [[ -d "/Applications/Tailscale.app" ]]; then
        error_exit "请按原安装渠道卸载 Tailscale.app，不自动删除设备身份"
    else
        error_exit "无法确定安装渠道"
    fi
    log_info "已卸载 Tailscale（用户登录状态/钥匙串数据可能保留）"
    return 0
}

uninstall_linux() {
    if grep -Fqx '# shell-managed: tailscale-local-v1' /etc/systemd/system/tailscaled.service 2>/dev/null; then
        local answer
        if [[ "${ASSUME_YES:-0}" != 1 ]]; then
            read -r -p "停用并移除本脚本安装的本地版（保留节点身份）？[y/N] " answer || return 1
            [[ "$answer" == y || "$answer" == Y ]] || return 0
        fi
        sudo systemctl disable --now tailscaled.service
        sudo rm -f -- /etc/systemd/system/tailscaled.service /usr/local/sbin/tailscaled /usr/local/bin/tailscale
        sudo systemctl daemon-reload
        log_info "已卸载本地版，保留 /var/lib/tailscale"
        return 0
    fi
    local ans
    if ! tailscale_installed; then
        log_info "Tailscale 未安装，无需卸载"
        return 0
    fi
    if [[ "${ASSUME_YES:-0}" -ne 1 ]]; then
        if [[ ! -t 0 ]]; then
            error_exit "非交互卸载必须显式指定 --yes"
        fi
        printf '确认卸载 Tailscale？(y/N): '
        read -r ans || ans=""
        [[ "$ans" == "y" || "$ans" == "Y" ]] || { log_info "已取消"; exit 0; }
    fi
    if command_exists systemctl; then
        sudo systemctl disable --now tailscaled >/dev/null 2>&1 || true
    fi
    if command_exists apt-get && dpkg -s tailscale >/dev/null 2>&1; then
        sudo apt-get remove -y tailscale
    elif command_exists dnf && rpm -q tailscale >/dev/null 2>&1; then
        sudo dnf remove -y tailscale
    elif command_exists yum && rpm -q tailscale >/dev/null 2>&1; then
        sudo yum remove -y tailscale
    else
        log_warn "未识别的安装方式，请手动卸载 tailscale 包"
    fi
    log_info "已卸载 Tailscale（/var/lib/tailscale 状态可能保留，需彻底清理请手动删除）"
    return 0
}

main() {
    local peer="" action="" dry=0 signed_source=0 verify_package=0
    ASSUME_YES=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --peer-ip)
                [[ -z "$action" && "${2:-}" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]] || { log_error "--peer-ip 需要唯一的设备短名"; exit 2; }
                action=peer-ip; peer=$2; shift 2 ;;
            install|update|status|uninstall|--connect|--check|--online|--installed|--service-check|--setup-node)
                [[ -z "$action" ]] || { log_error "只能指定一个操作"; exit 2; }
                action="${1#--}"
                if [[ "$action" == check ]]; then action=status; fi
                shift ;;
            --verify-package) verify_package=1; shift ;;
            --signed-source) signed_source=1; shift ;;
            --dry-run) dry=1; shift ;;
            --yes|-y) ASSUME_YES=1; shift ;;
            --help|-h|help) usage; exit 0 ;;
            *) log_error "未知参数: $1"; usage; exit 2 ;;
        esac
    done

    action=${action:-install}
    if [[ "$signed_source" == 1 && ( "$action" != install || "$TAILSCALE_ALLOW_INSTALL_SCRIPT" != 0 ) ]]; then
        log_error "--signed-source 仅用于 install，不能与在线安装脚本组合"; exit 2
    fi
    if [[ "$verify_package" == 1 && ( "$signed_source" != 1 || "$dry" == 1 ) ]]; then
        log_error "--verify-package 仅配合 install --signed-source 使用"; exit 2
    fi
    detect_os
    case "$action" in
        setup-node) setup_node "$dry"; return 0 ;;
        installed|online|peer-ip|service-check)
            [[ "$dry" == 0 ]] || { log_error "只读检查不需要 --dry-run"; exit 2; }
            case "$action" in
                installed) tailscale_installed || error_exit "组网客户端未安装" ;;
                online) inspect_network ;;
                peer-ip) inspect_network "$peer" ;;
                service-check) check_node_service ;;
            esac
            return 0 ;;
    esac
    if [[ "$OS" == linux && -n "$TAILSCALE_VERSION" && ( "$action" == update || "$action" == install ) ]]; then
        error_exit "Linux 未实现精确版本锁定，请通过发行版包管理器指定版本"
    fi
    if [[ "$signed_source" == 1 && "$OS" == linux && "$DISTRO" == deepin ]] && usr_is_readonly; then
        if [[ "$dry" == 1 ]]; then
            log_info "预览：只读 /usr，验证并提取官方程序至 /usr/local，服务单元放入 /etc/systemd/system，不改 APT 或挂载"
            return 0
        fi
        if ! tailscale_installed; then
            if [[ "$verify_package" == 1 ]]; then install_local_bundle --verify-package
            else install_local_bundle; fi
            return 0
        fi
    fi
    if [[ "$verify_package" == 1 ]]; then error_exit "仅适用于 /usr 只读且尚未安装客户端的目标主机"; fi
    if [[ "$signed_source" == 1 && "$dry" == 1 ]]; then
        log_info "预览：使用 Tailscale 官方签名 Debian bookworm 源，仅适用于兼容 bookworm 的系统；不登录、不改 SSH"
        return 0
    fi
    if [[ "$dry" == 1 && ( "$action" == install || "$action" == update ) ]]; then
        local channel=系统软件源 target="${TAILSCALE_VERSION:-未指定}"
        if [[ "$OS" == macos ]]; then
            if [[ "$(macos_major)" == 12 && -z "$TAILSCALE_VERSION" ]]; then target="$MACOS12_PIN"; fi
            if [[ -e /Applications/Tailscale.app/Contents/_MASReceipt/receipt ]]; then channel="App Store（手动）"
            elif command_exists brew && brew list --cask tailscale >/dev/null 2>&1; then channel="brew cask"
            elif tailscale_installed; then channel="需核对安装来源"
            elif [[ "$target" != 未指定 ]]; then channel="官方 pkg"
            else channel="brew cask"; fi
        elif [[ "$TAILSCALE_ALLOW_INSTALL_SCRIPT" == 1 ]]; then channel="系统软件源或官方脚本"; fi
        log_info "$OS: $action（预览） 渠道: $channel 当前版本: $(tailscale_version || echo 未安装) 目标版本: $target"
        return 0
    fi
    if [[ "$dry" == 1 ]]; then log_info "$OS: $action（仅预览，不执行）"; return 0; fi

    case "$action" in
        connect)
            tailscale_installed || error_exit "请先安装 Tailscale"
            if [[ "$OS" == macos ]]; then open -a Tailscale; else sudo tailscale up; fi ;;
        status) do_check ;;
        install)
            if [[ "$OS" == linux && "$DISTRO" == deepin ]] && ! tailscale_installed && usr_is_readonly; then
                error_exit "/usr 只读，请显式使用 install --signed-source"
            fi
            if [[ "$signed_source" == 1 ]] && ! tailscale_installed; then
                [[ "$OS" == linux ]] || error_exit "当前系统不支持该安装方式"
                prepare_signed_source
            fi
            if [[ "$OS" == "macos" ]]; then install_macos; else install_linux; fi
            ;;
        update)
            if [[ "$OS" == "macos" ]]; then update_macos; else update_linux; fi
            ;;
        uninstall)
            if [[ "$OS" == "macos" ]]; then uninstall_macos; else uninstall_linux; fi
            ;;
    esac
    exit 0
}

main "$@"
