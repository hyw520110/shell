#!/usr/bin/env bash

# Rust 一键安装 / 更新 / 卸载脚本（rustup）
# 基于官方 rustup (https://rustup.rs)，兼容 macOS 与 Linux
# 官方安装: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
# 官方卸载: rustup self uninstall

set -euo pipefail

# ---------- 常量 ----------
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly CYAN='\033[0;36m'
readonly BOLD='\033[1m'
readonly NC='\033[0m'

readonly RUSTUP_INIT_URL="https://sh.rustup.rs"

# 国内镜像（RUSTUP_DIST_SERVER / RUSTUP_UPDATE_ROOT / rustup-init.sh / cargo 稀疏索引）
# 地址均已实测可用；未指定 --mirror 时完全沿用当前环境变量，默认走官方源
declare -r MIRRORS="official|rsproxy|aliyun|ustc"

# ---------- 全局变量 ----------
ACTION="install"
TOOLCHAIN="stable"
PROFILE="default"
MIRROR=""
MIRROR_SPECIFIED=false
CARGO_MIRROR=""
YES=false
DRY_RUN=false
FORCE=false
NO_MODIFY_PATH=false
COMPONENTS=()
TARGETS=()
INIT_SCRIPT=""
RUSTUP_INIT=""

# 临时文件统一在退出时清理（RETURN trap 在 set -e 的 exit 路径上不可靠）
trap 'if [[ -n "$INIT_SCRIPT" ]]; then rm -f "$INIT_SCRIPT"; fi' EXIT

# ---------- 工具函数 ----------
log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[ OK ]${NC} $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error()   { echo -e "${RED}[FAIL]${NC} $*" >&2; }
log_step()    { echo -e "\n${CYAN}${BOLD}>>> $*${NC}"; }

die() { log_error "$*"; exit 1; }

run() {
    if [[ "$DRY_RUN" == true ]]; then
        echo -e "${YELLOW}[DRY-RUN]${NC} $*"
        return 0
    fi
    "$@"
}

show_usage() {
    cat << 'EOF'
Rust 一键安装 / 更新 / 卸载（基于官方 rustup，兼容 macOS / Linux）

用法: ./rust.sh [命令] [选项]

命令:
    install       安装 Rust（默认命令；已安装则跳过）
    update        更新工具链（rustup update，含 rustup 自更新）
    uninstall     彻底卸载 rustup/工具链、~/.cargo 残留及 Homebrew 安装的 rust
    status        查看当前 Rust 环境状态

选项:
    -y, --yes                  兼容参数（保留，不弹交互确认）
    -m, --mirror NAME          rustup 下载镜像: official|rsproxy|aliyun|ustc
                               不指定时先探测当前源，不可达则自动切换国内镜像
    --cargo-mirror NAME        crates.io 稀疏索引镜像: rsproxy|aliyun|ustc
                               （仅安装时写入 ~/.cargo/config.toml，已有配置则跳过）
    -t, --toolchain NAME       默认工具链 (默认: stable，可为 nightly / 1.85.0 等)
    -p, --profile NAME         安装组件集: minimal|default|complete (默认: default)
    -c, --component NAME       附加组件，可重复，如 rustfmt clippy rust-src
    --target NAME              附加编译目标，可重复，如 wasm32-unknown-unknown
    --no-modify-path           让 rustup 不修改 shell 配置文件中的 PATH
    --force                    已安装时仍重新执行 rustup-init
    --dry-run                  仅打印将要执行的命令，不实际改动
    -h, --help                 显示此帮助

镜像说明（地址均已实测）:
    official  https://static.rust-lang.org                     （默认）
    rsproxy   https://rsproxy.cn
    aliyun    https://mirrors.aliyun.com/rustup
    ustc      https://mirrors.ustc.edu.cn/rust-static

示例:
    ./rust.sh                                  # 一键安装 stable
    ./rust.sh install -m rsproxy --cargo-mirror rsproxy   # 国内镜像安装
    ./rust.sh install -t nightly -p minimal -c rustfmt -c clippy
    ./rust.sh update -m rsproxy                # 用同一镜像更新
    ./rust.sh uninstall                        # 直接卸载 rustup、工具链与 ~/.cargo
    ./rust.sh status

安装后:
    source "$HOME/.cargo/env"   或重开终端
    rustc --version && cargo --version
EOF
}

detect_os() {
    case "$(uname -s)" in
        Darwin*) echo "macOS" ;;
        Linux*)  echo "Linux" ;;
        *)       echo "unknown" ;;
    esac
}

# 返回 rustup / cargo 的安装根目录（遵循官方 CARGO_HOME / RUSTUP_HOME）
cargo_home()  { echo "${CARGO_HOME:-$HOME/.cargo}"; }
rustup_home() { echo "${RUSTUP_HOME:-$HOME/.rustup}"; }

rustup_binary() {
    local bin
    if command -v rustup >/dev/null 2>&1; then
        command -v rustup
        return 0
    fi
    bin="$(cargo_home)/bin/rustup"
    if [[ -x "$bin" ]]; then
        echo "$bin"
        return 0
    fi
    return 1
}

is_installed() { rustup_binary >/dev/null 2>&1; }

# 让当前脚本内的 rustc/cargo/rustup 可用（rustup-init 会生成 env 文件）
load_cargo_env() {
    local env_file="$(cargo_home)/env"
    if [[ -f "$env_file" ]]; then
        # shellcheck disable=SC1090
        . "$env_file"
    else
        export PATH="$(cargo_home)/bin:$PATH"
    fi
}

# rustup-init 二进制的 host triple，用于探测下载源是否可达
detect_host_triple() {
    local arch
    case "$(uname -m)" in
        x86_64|amd64)  arch="x86_64" ;;
        aarch64|arm64) arch="aarch64" ;;
        *)             arch="$(uname -m)" ;;
    esac
    case "$(uname -s)" in
        Darwin*) echo "${arch}-apple-darwin" ;;
        *)       echo "${arch}-unknown-linux-gnu" ;;
    esac
}

# 只读探测 URL 可达性（Range 请求，不下载完整文件）
probe_url() {
    local url="$1" code="" attempt
    # CDN 偶发抖动时重试一次，避免误判导致不必要的镜像切换
    for attempt in 1 2; do
        if command -v curl >/dev/null 2>&1; then
            code=$(curl --proto '=https' --tlsv1.2 -fsSL --max-time 8 -r 0-0 \
                        -o /dev/null -w '%{http_code}' "$url" 2>/dev/null) || { code=""; continue; }
            [[ "$code" =~ ^[23] ]] && return 0
        else
            wget -q --spider --timeout=8 "$url" >/dev/null 2>&1 && return 0
        fi
    done
    return 1
}

# 镜像需同时满足: 能下载 rustup-init 二进制 + 能下载工具链 manifest
mirror_reachable() {
    local name="$1" vals dist update init triple
    vals=$(mirror_values "$name") || return 1
    IFS='|' read -r dist update init <<< "$vals"
    triple=$(detect_host_triple)
    probe_url "$update/dist/$triple/rustup-init" || return 1
    probe_url "$dist/dist/channel-rust-stable.toml" || return 1
    return 0
}

# 安装/更新前确保下载源可用：显式指定则尊重用户，未指定则自动回退国内镜像
# rustup-init.sh 内部默认从 https://static.rust-lang.org/rustup 下载安装器，
# 国内网络常在此报 SSL_ERROR_SYSCALL，因此必须同时设置 RUSTUP_UPDATE_ROOT
ensure_mirror() {
    [[ "$ACTION" == "install" || "$ACTION" == "update" ]] || return 0

    if [[ -n "$MIRROR" ]]; then
        if ! mirror_reachable "$MIRROR"; then
            log_warn "镜像 $MIRROR 探测不可用（可能受网络/代理影响），仍按指定值继续"
        fi
        apply_mirror
        return 0
    fi

    local current="${RUSTUP_UPDATE_ROOT:-https://static.rust-lang.org/rustup}"
    local current_dist="${RUSTUP_DIST_SERVER:-https://static.rust-lang.org}"
    local triple
    triple=$(detect_host_triple)
    if probe_url "$current/dist/$triple/rustup-init" && probe_url "$current_dist/dist/channel-rust-stable.toml"; then
        log_info "当前 Rust 下载源可达: $current"
        return 0
    fi

    log_warn "当前下载源不可达: ${current}（国内网络常见），自动切换国内镜像"
    local candidate
    for candidate in rsproxy aliyun ustc; do
        if mirror_reachable "$candidate"; then
            MIRROR="$candidate"
            apply_mirror
            log_success "已自动切换到镜像: $candidate"
            return 0
        fi
        log_warn "镜像 $candidate 不可达，继续尝试下一个"
    done
    die "所有下载源均不可达，请检查网络/代理，或显式指定: $0 $ACTION -m rsproxy"
}

mirror_values() {
    # 输出: dist_server|update_root|init_url
    case "$1" in
        official) echo "https://static.rust-lang.org|https://static.rust-lang.org/rustup|$RUSTUP_INIT_URL" ;;
        rsproxy)  echo "https://rsproxy.cn|https://rsproxy.cn/rustup|https://rsproxy.cn/rustup-init.sh" ;;
        aliyun)   echo "https://mirrors.aliyun.com/rustup|https://mirrors.aliyun.com/rustup/rustup|https://mirrors.aliyun.com/repo/rust/rustup-init.sh" ;;
        ustc)     echo "https://mirrors.ustc.edu.cn/rust-static|https://mirrors.ustc.edu.cn/rust-static/rustup|$RUSTUP_INIT_URL" ;;
        *) return 1 ;;
    esac
}

cargo_index_url() {
    case "$1" in
        rsproxy) echo "sparse+https://rsproxy.cn/index/" ;;
        aliyun)  echo "sparse+https://mirrors.aliyun.com/crates.io-index/" ;;
        ustc)    echo "sparse+https://mirrors.ustc.edu.cn/crates.io-index/" ;;
        *) return 1 ;;
    esac
}

# 应用镜像环境变量：显式指定才覆盖，否则保留用户已有设置
apply_mirror() {
    [[ -z "$MIRROR" ]] && return 0
    local vals dist update init
    vals=$(mirror_values "$MIRROR") || die "未知镜像: ${MIRROR}（可选: ${MIRRORS}）"
    IFS='|' read -r dist update init <<< "$vals"
    if [[ "$MIRROR" == "official" ]]; then
        unset RUSTUP_DIST_SERVER RUSTUP_UPDATE_ROOT
        RUSTUP_INIT="$init"
        log_info "使用官方源 (static.rust-lang.org)"
    else
        export RUSTUP_DIST_SERVER="$dist"
        export RUSTUP_UPDATE_ROOT="$update"
        RUSTUP_INIT="$init"
        log_info "使用镜像: $MIRROR"
        log_info "  RUSTUP_DIST_SERVER=$dist"
        log_info "  RUSTUP_UPDATE_ROOT=$update"
    fi
}

check_prerequisites() {
    local os
    os=$(detect_os)
    case "$os" in
        macOS|Linux) log_info "系统: $os ($(uname -m))" ;;
        *) die "仅支持 macOS / Linux，当前系统: $(uname -s)" ;;
    esac

    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        die "需要 curl 或 wget 下载 rustup-init"
    fi

    # cc 只是编译 Rust 程序时的链接器，安装 rustup 本身不强制要求
    if ! command -v cc >/dev/null 2>&1; then
        if [[ "$os" == "macOS" ]]; then
            log_warn "未检测到 C 编译器，编译 Rust 程序前请执行: xcode-select --install"
        else
            log_warn "未检测到 C 编译器，编译 Rust 程序前请安装 build-essential / gcc"
        fi
    fi
}

download_file() {
    local url="$1" dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl --proto '=https' --tlsv1.2 -fsSL "$url" -o "$dest"
    else
        wget -q "$url" -O "$dest"
    fi
}

# 执行 rustup-init；下载器与探测链路不同时可能探测通过但安装失败，故失败后换镜像重试
run_installer() {
    local init_script="$1"
    shift
    local args=("$@") candidate

    if sh "$init_script" "${args[@]}"; then
        return 0
    fi
    # 显式指定镜像时尊重用户选择，不擅自更换
    [[ "$MIRROR_SPECIFIED" == true ]] && die "rustup 安装失败，请检查网络/代理或改用其它 -m 镜像"

    log_warn "当前下载源安装失败（常见于 static.rust-lang.org 被阻断），尝试国内镜像重试"
    for candidate in rsproxy aliyun ustc; do
        [[ "$candidate" == "$MIRROR" ]] && continue
        mirror_reachable "$candidate" || continue
        MIRROR="$candidate"
        apply_mirror
        download_file "$RUSTUP_INIT" "$init_script" || continue
        [[ -s "$init_script" ]] || continue
        log_warn "改用镜像 $candidate 重新安装"
        if sh "$init_script" "${args[@]}"; then
            return 0
        fi
    done
    die "所有镜像均安装失败，请检查网络/代理后重试（可显式指定 -m rsproxy）"
}

# ---------- 命令实现 ----------
do_install() {
    check_prerequisites

    if is_installed && [[ "$FORCE" != true ]]; then
        log_success "Rust 已安装: $(rustup_binary)"
        load_cargo_env
        rustc --version 2>/dev/null || true
        cargo --version 2>/dev/null || true
        log_info "如需升级请执行: $0 update；如需重装请加 --force"
        return 0
    fi

    INIT_SCRIPT=$(mktemp "${TMPDIR:-/tmp}/rustup-init.XXXXXX") || die "无法创建临时文件"
    local init_script="$INIT_SCRIPT"

    log_step "下载 rustup-init.sh"
    log_info "$RUSTUP_INIT"
    if [[ "$DRY_RUN" == true ]]; then
        log_warn "试运行：跳过下载，仅展示安装命令"
    else
        download_file "$RUSTUP_INIT" "$init_script" || die "下载 rustup-init.sh 失败: $RUSTUP_INIT"
        [[ -s "$init_script" ]] || die "下载内容为空: $RUSTUP_INIT"
        head -n 1 "$init_script" | grep -qE '^#!|shell|sh' || die "下载内容不是合法的安装脚本"
    fi

    local -a args=(-y --default-toolchain "$TOOLCHAIN" --profile "$PROFILE")
    [[ "$NO_MODIFY_PATH" == true ]] && args+=(--no-modify-path)
    local item
    for item in "${COMPONENTS[@]}"; do args+=(-c "$item"); done
    for item in "${TARGETS[@]}";    do args+=(-t "$item"); done

    log_step "安装 Rust (toolchain=$TOOLCHAIN, profile=$PROFILE)"
    if [[ "$DRY_RUN" == true ]]; then
        echo -e "${YELLOW}[DRY-RUN]${NC} sh <rustup-init.sh> ${args[*]}"
    else
        run_installer "$init_script" "${args[@]}"
    fi

    [[ "$DRY_RUN" == true ]] && return 0

    load_cargo_env
    log_step "验证安装"
    rustup --version || die "rustup 不可用"
    rustc --version  || die "rustc 不可用"
    cargo --version  || die "cargo 不可用"

    if [[ -n "$CARGO_MIRROR" ]]; then
        write_cargo_mirror
    fi

    log_success "Rust 安装完成"
    log_info "当前 shell 若仍找不到 rustc，请执行: source $(cargo_home)/env （或重开终端）"
}

write_cargo_mirror() {
    local index cfg
    index=$(cargo_index_url "$CARGO_MIRROR") || die "未知 cargo 镜像: ${CARGO_MIRROR}（可选: rsproxy|aliyun|ustc）"
    cfg="$(cargo_home)/config.toml"

    # 兼容旧版 cargo 使用的无扩展名 config
    if [[ -f "$(cargo_home)/config" ]]; then cfg="$(cargo_home)/config"; fi

    if [[ -f "$cfg" ]] && grep -qE '^\[source\.crates-io\]|replace-with' "$cfg"; then
        log_warn "$cfg 已有 crates.io 源配置，跳过写入（避免覆盖你的自定义配置）"
        return 0
    fi

    log_step "配置 crates.io 稀疏索引镜像: $CARGO_MIRROR"
    run mkdir -p "$(cargo_home)"
    if [[ "$DRY_RUN" != true ]]; then
        cat >> "$cfg" << EOF

# 由 rust.sh 添加（cargo >= 1.68 支持稀疏索引）
[source.crates-io]
replace-with = 'mirror'

[source.mirror]
registry = "$index"

[registries.crates-io]
protocol = "sparse"
EOF
        log_success "已写入 $cfg"
    fi
}

do_update() {
    check_prerequisites
    is_installed || die "未检测到 rustup，请先执行: $0 install"

    load_cargo_env
    local bin
    bin=$(rustup_binary)

    log_step "更新 Rust 工具链"
    log_info "更新前: $(rustc --version 2>/dev/null || echo 'rustc 不可用')"
    if [[ "$TOOLCHAIN" == "stable" ]]; then
        run "$bin" update || die "更新失败（网络不佳时可加 -m rsproxy 等镜像）"
    else
        run "$bin" update "$TOOLCHAIN" || die "更新失败（网络不佳时可加 -m rsproxy 等镜像）"
    fi

    [[ "$DRY_RUN" == true ]] && return 0
    log_info "更新后: $(rustc --version)"
    log_success "更新完成（rustup update 同时会检查 rustup 自身更新）"
}

list_profile_lines() {
    local f
    for f in "$HOME/.zshrc" "$HOME/.zprofile" "$HOME/.bash_profile" "$HOME/.bashrc" "$HOME/.profile"; do
        [[ -f "$f" ]] || continue
        if grep -nE '\.cargo/env|\.cargo/bin' "$f" 2>/dev/null; then
            echo "    ^ 文件: $f"
        fi
    done
}

# 清理包管理器安装的 Rust（Homebrew 自动卸载；其它包管理器给出准确命令）
uninstall_pkg_rust() {
    local p pkgs=() mgr_list

    if command -v brew >/dev/null 2>&1; then
        mgr_list=$(brew list --formula 2>/dev/null) || mgr_list=""
        pkgs=()
        for p in rust rustup; do
            if printf '%s\n' "$mgr_list" | grep -qx "$p"; then
                pkgs+=("$p")
            fi
        done
        if (( ${#pkgs[@]} > 0 )); then
            log_warn "检测到 Homebrew 安装的 Rust: ${pkgs[*]}，一并卸载"
            if [[ "$DRY_RUN" == true ]]; then
                echo -e "${YELLOW}[DRY-RUN]${NC} brew uninstall ${pkgs[*]}"
                echo -e "${YELLOW}[DRY-RUN]${NC} 若被依赖阻止，自动回退: brew uninstall --ignore-dependencies ${pkgs[*]}"
            elif brew uninstall "${pkgs[@]}"; then
                log_success "已通过 Homebrew 卸载: ${pkgs[*]}"
            else
                # Homebrew 常因 rust 被其它已装 formula 作为构建依赖（如 cargo-c/rav1e/ripgrep/ruby）
                # 拒绝卸载；此时强制移除，已安装包的现有二进制不受影响，仅后续重装需重新编译。
                log_warn "常规卸载被依赖阻止，尝试强制卸载（不影响已安装包的现有二进制，后续重装可能需要重新编译）"
                if brew uninstall --ignore-dependencies "${pkgs[@]}"; then
                    log_success "已通过 Homebrew 强制卸载: ${pkgs[*]}（忽略构建依赖）"
                else
                    log_error "Homebrew 卸载失败，请手动执行: brew uninstall --ignore-dependencies ${pkgs[*]}"
                    return 1
                fi
            fi
        fi
    fi

    if command -v dpkg-query >/dev/null 2>&1; then
        pkgs=()
        for p in rustc cargo rustup; do
            dpkg-query -W -f='${Package}\n' "$p" 2>/dev/null | grep -qx "$p" && pkgs+=("$p")
        done
        (( ${#pkgs[@]} > 0 )) && log_warn "检测到 apt 安装的 Rust (${pkgs[*]})，请执行: sudo apt purge -y ${pkgs[*]}"
    fi
    if command -v rpm >/dev/null 2>&1; then
        pkgs=()
        for p in rust cargo rustup; do
            rpm -q "$p" >/dev/null 2>&1 && pkgs+=("$p")
        done
        (( ${#pkgs[@]} > 0 )) && log_warn "检测到 RPM 安装的 Rust (${pkgs[*]})，请执行: sudo dnf remove -y ${pkgs[*]}"
    fi
    if command -v pacman >/dev/null 2>&1; then
        pacman -Q rust rustup >/dev/null 2>&1 && log_warn "检测到 pacman 安装的 Rust，请执行: sudo pacman -Rns rust rustup"
    fi
}

do_uninstall() {
    check_prerequisites
    local ch rh bin d
    ch=$(cargo_home); rh=$(rustup_home)

    # 1. rustup 安装: 官方自卸载（会读取 stdin 询问确认，用管道喂入 y）
    if bin=$(rustup_binary); then
        load_cargo_env
        log_warn "卸载将删除 rustup、所有工具链，以及整个 $ch 目录"
        log_warn "包含通过 cargo install 安装的二进制（可先执行 cargo install --list 备份清单）"
        if [[ "$DRY_RUN" == true ]]; then
            echo -e "${YELLOW}[DRY-RUN]${NC} printf 'y\\n' | $bin self uninstall"
        else
            log_step "执行 rustup self uninstall"
            if ! printf 'y\n' | "$bin" self uninstall; then
                die "卸载失败，可手动执行: $bin self uninstall"
            fi
        fi
    else
        log_info "未检测到 rustup，继续清理残留目录与包管理器安装的 Rust"
    fi

    # 2. rustup 自卸载常留下 ~/.cargo 空清单/配置文件，统一清理残留目录
    for d in "$ch" "$rh"; do
        [[ -n "$d" && "$d" != "/" && "$d" != "$HOME" ]] || continue
        if [[ -d "$d" || -L "$d" ]]; then
            if [[ "$DRY_RUN" == true ]]; then
                echo -e "${YELLOW}[DRY-RUN]${NC} rm -rf -- $d"
            else
                log_step "清理残留目录: $d"
                rm -rf -- "$d" || die "删除残留目录失败: $d"
            fi
        fi
    done

    # 3. 包管理器安装的 Rust（如 Homebrew rust formula 提供 cargo / rustc）
    uninstall_pkg_rust || true

    if [[ "$DRY_RUN" == true ]]; then
        log_step "检查 shell 配置中的 PATH 残留"
        local lines
        lines=$(list_profile_lines)
        [[ -n "$lines" ]] && echo "$lines"
        return 0
    fi

    # 4. 刷新命令哈希并严格验证是否仍有 rustup / cargo / rustc 可用
    hash -r
    local c p leftovers="" brew_prefix=""
    for c in rustup cargo rustc; do
        p=$(command -v "$c" 2>/dev/null) || continue
        [[ -n "$p" ]] && leftovers+="  $c -> $p"$'\n'
    done
    if command -v brew >/dev/null 2>&1; then
        brew_prefix=$(brew --prefix 2>/dev/null) || brew_prefix=""
        if [[ -n "$brew_prefix" && -d "$brew_prefix/Cellar/rust" ]]; then
            leftovers+="  Homebrew Cellar 残留: $brew_prefix/Cellar/rust"$'\n'
        fi
    fi
    if [[ -n "$leftovers" ]]; then
        log_error "Rust 未卸载干净，仍检测到以下残留:"
        printf '%s' "$leftovers"
        log_info "若由 Homebrew 依赖阻止，请执行: brew uninstall --ignore-dependencies rust"
        log_info "若当前终端仍缓存旧路径，请执行: hash -r"
        die "卸载未完成"
    fi
    log_success "rustup / cargo / rustc 均已不可用，Rust 已卸载干净"

    # rustup 自卸载通常不会回滚 shell 配置；只提示，不自动改动用户配置文件
    log_step "检查 shell 配置中的 PATH 残留"
    lines=$(list_profile_lines)
    if [[ -n "$lines" ]]; then
        echo "$lines"
        log_warn "以上行请按需手动删除，避免 PATH 指向不存在的 $ch/bin"
    else
        log_success "未发现 .cargo 相关 PATH 配置"
    fi
    log_success "卸载完成"
}

do_status() {
    log_step "Rust 环境状态"
    log_info "系统:          $(detect_os) ($(uname -m))"
    log_info "CARGO_HOME:    $(cargo_home)"
    log_info "RUSTUP_HOME:   $(rustup_home)"
    log_info "RUSTUP_DIST_SERVER=${RUSTUP_DIST_SERVER:-<默认 https://static.rust-lang.org>}"
    log_info "RUSTUP_UPDATE_ROOT=${RUSTUP_UPDATE_ROOT:-<默认 https://static.rust-lang.org/rustup>}"

    if ! is_installed; then
        log_warn "未检测到 rustup（可执行: $0 install）"
        return 0
    fi
    load_cargo_env
    local bin
    bin=$(rustup_binary)
    log_info "rustup 路径:   $bin"
    log_info "rustup:        $($bin --version 2>/dev/null | head -1)"
    log_info "rustc:         $(rustc --version 2>/dev/null || echo 不可用)"
    log_info "cargo:         $(cargo --version 2>/dev/null || echo 不可用)"
    log_info "默认工具链:    $($bin default 2>/dev/null || echo 未知)"
    echo -e "${BLUE}[INFO]${NC} 已安装工具链:"
    "$bin" toolchain list 2>/dev/null | sed 's/^/    /' || true
}

# ---------- 参数解析 ----------
parse_args() {
    if [[ $# -gt 0 ]]; then
        case "$1" in
            install|update|uninstall|status) ACTION="$1"; shift ;;
            -h|--help) show_usage; exit 0 ;;
            -*) : ;;
            *) die "未知命令: $1（可用: install|update|uninstall|status）" ;;
        esac
    fi

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)        show_usage; exit 0 ;;
            -y|--yes)         YES=true ;;
            --dry-run)        DRY_RUN=true ;;
            --force)          FORCE=true ;;
            --no-modify-path) NO_MODIFY_PATH=true ;;
            -m|--mirror)      [[ $# -ge 2 ]] || die "$1 缺少参数"; MIRROR="$2"; MIRROR_SPECIFIED=true; shift ;;
            --cargo-mirror)   [[ $# -ge 2 ]] || die "$1 缺少参数"; CARGO_MIRROR="$2"; shift ;;
            -t|--toolchain)   [[ $# -ge 2 ]] || die "$1 缺少参数"; TOOLCHAIN="$2"; shift ;;
            -p|--profile)     [[ $# -ge 2 ]] || die "$1 缺少参数"; PROFILE="$2"; shift ;;
            -c|--component)   [[ $# -ge 2 ]] || die "$1 缺少参数"; COMPONENTS+=("$2"); shift ;;
            --target)         [[ $# -ge 2 ]] || die "$1 缺少参数"; TARGETS+=("$2"); shift ;;
            *) die "未知选项: $1（用 --help 查看用法）" ;;
        esac
        shift
    done

    # 校验枚举值
    if [[ -n "$MIRROR" ]] && ! mirror_values "$MIRROR" >/dev/null; then
        die "未知镜像: ${MIRROR}（可选: ${MIRRORS}）"
    fi
    if [[ -n "$CARGO_MIRROR" ]] && ! cargo_index_url "$CARGO_MIRROR" >/dev/null; then
        die "未知 cargo 镜像: ${CARGO_MIRROR}（可选: rsproxy|aliyun|ustc）"
    fi
    case "$PROFILE" in
        minimal|default|complete) ;;
        *) die "未知 profile: ${PROFILE}（可选: minimal|default|complete）" ;;
    esac
    if [[ "$ACTION" != "install" && -n "$CARGO_MIRROR" ]]; then
        log_warn "--cargo-mirror 仅在 install 时生效，已忽略"
        CARGO_MIRROR=""
    fi

    RUSTUP_INIT="$RUSTUP_INIT_URL"
}

main() {
    parse_args "$@"
    ensure_mirror
    case "$ACTION" in
        install)   do_install ;;
        update)    do_update ;;
        uninstall) do_uninstall ;;
        status)    do_status ;;
    esac
}

main "$@"
