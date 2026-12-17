#!/usr/bin/env bash

set -euo pipefail

RTK_GIT_URL="${RTK_GIT_URL:-https://github.com/rtk-ai/rtk}"

log() { printf '[RTK] %s\n' "$*"; }
warn() { printf '[RTK][WARN]  %s\n' "$*" >&2; }
error() { printf '[RTK][ERROR]  %s\n' "$*" >&2; }
command_exists() { command -v "$1" >/dev/null 2>&1; }

load_cargo_env() {
    local cargo_env="${HOME}/.cargo/env"
    if [[ -f "$cargo_env" ]]; then
        # shellcheck source=/dev/null
        source "$cargo_env"
    fi
    export PATH="${HOME}/.cargo/bin:${PATH:-}"
}

confirm_yes() {
    local prompt="$1"
    local answer=""

    if [[ -t 0 ]]; then
        read -r -p "$prompt [Y/n]: " answer
        answer=${answer:-Y}
        [[ "$answer" =~ ^[Yy]$ ]]
    else
        [[ "${AI_HUB_ASSUME_YES:-0}" == "1" ]]
    fi
}

download_file() {
    local url="$1"
    local out="$2"

    if [[ "${AI_HUB_USE_ADL:-1}" != "0" ]] && command_exists adl; then
        log "使用 adl 下载: $url"
        adl "$url" "$(dirname "$out")" "$(basename "$out")"
    elif command_exists curl; then
        curl --proto '=https' --tlsv1.2 -sSf "$url" -o "$out"
    elif command_exists wget; then
        wget -q "$url" -O "$out"
    else
        error "需要 curl、wget 或 adl 下载依赖"
        return 1
    fi
}

install_system_package() {
    local pkg="$1"

    case "$(uname -s 2>/dev/null)" in
        Darwin)
            if command_exists brew; then
                brew install "$pkg"
            else
                error "未检测到 Homebrew，请先安装 $pkg"
                return 1
            fi
            ;;
        Linux)
            if command_exists apt-get; then
                sudo apt-get update
                sudo apt-get install -y "$pkg"
            elif command_exists yum; then
                sudo yum install -y "$pkg"
            elif command_exists dnf; then
                sudo dnf install -y "$pkg"
            elif command_exists apk; then
                sudo apk add "$pkg"
            else
                error "未找到可用包管理器，请手动安装 $pkg"
                return 1
            fi
            ;;
        *)
            error "未知系统，请手动安装 $pkg"
            return 1
            ;;
    esac
}

ensure_git() {
    if command_exists git; then
        log "git 已就绪: $(git --version 2>/dev/null | head -1)"
        return 0
    fi

    warn "RTK 通过 Git 仓库安装，需要 git"
    if confirm_yes "是否安装 git?"; then
        install_system_package git
    else
        error "已取消。请先安装 git 后重试"
        return 1
    fi
}

install_rust_toolchain() {
    if command_exists rustup; then
        log "rustup 已存在，更新 Rust 工具链..."
        rustup update
        load_cargo_env
        command_exists cargo
        return $?
    fi

    local rustup_init
    rustup_init=$(mktemp "${TMPDIR:-/tmp}/rtk-rustup.XXXXXX") || return 1

    log "下载 rustup 安装脚本..."
    if ! download_file "https://sh.rustup.rs" "$rustup_init" || [[ ! -s "$rustup_init" ]]; then
        rm -f "$rustup_init"
        error "rustup 安装脚本下载失败"
        return 1
    fi

    log "安装 Rust stable 工具链..."
    sh "$rustup_init" -y --default-toolchain stable
    local rc=$?
    rm -f "$rustup_init"
    [[ $rc -eq 0 ]] || return $rc

    load_cargo_env
    command_exists cargo
}

ensure_cargo() {
    load_cargo_env
    if command_exists cargo; then
        log "cargo 已就绪: $(cargo --version 2>/dev/null)"
        return 0
    fi

    warn "未检测到 cargo，RTK 需要 Rust/Cargo 安装"
    if confirm_yes "是否安装 Rust 工具链?"; then
        install_rust_toolchain || {
            error "Rust/Cargo 安装失败，请手动安装: https://rustup.rs/"
            return 1
        }
    else
        error "已取消。请先安装 Rust/Cargo 后重试: https://rustup.rs/"
        return 1
    fi

    load_cargo_env
    if command_exists cargo; then
        log "cargo 已就绪: $(cargo --version 2>/dev/null)"
        return 0
    fi

    error "Rust 安装后 cargo 仍不可用，请执行: source ${HOME}/.cargo/env"
    return 1
}

install_rtk() {
    local force="${1:-false}"

    ensure_git
    ensure_cargo

    if command_exists rtk && [[ "$force" != "true" ]]; then
        log "RTK 已安装: $(rtk --version 2>/dev/null || echo '已安装')"
        return 0
    fi

    if [[ "$force" == "true" ]]; then
        log "安装/更新 RTK..."
        cargo install --git "$RTK_GIT_URL" --force
    else
        log "安装 RTK..."
        cargo install --git "$RTK_GIT_URL"
    fi

    load_cargo_env
    if command_exists rtk; then
        log "RTK 安装完成: $(rtk --version 2>/dev/null || echo '已安装')"
    else
        error "RTK 安装后命令仍不可用，请检查 ${HOME}/.cargo/bin 是否在 PATH 中"
        return 1
    fi
}

uninstall_rtk() {
    load_cargo_env

    if command_exists cargo; then
        if cargo uninstall rtk; then
            log "RTK 已卸载"
        else
            warn "cargo uninstall rtk 未成功，可能 RTK 未通过 cargo 安装或已卸载"
        fi
    elif [[ -f "${HOME}/.cargo/bin/rtk" ]]; then
        rm -f "${HOME}/.cargo/bin/rtk"
        log "已删除 ${HOME}/.cargo/bin/rtk"
    else
        log "未检测到 RTK，无需卸载"
    fi
}

status_rtk() {
    load_cargo_env
    if command_exists cargo; then
        cargo --version
    else
        echo "Cargo 未安装"
    fi

    if command_exists rtk; then
        rtk --version 2>/dev/null || echo "RTK 已安装"
    else
        echo "RTK 未安装"
    fi
}

rtk_cli_main() {
    local ACTION="${1:-install}"
case "$ACTION" in
    install)
        install_rtk false
        ;;
    update)
        install_rtk true
        ;;
    uninstall)
        uninstall_rtk
        ;;
    status|check)
        status_rtk
        ;;
    *)
        error "未知操作: $ACTION"
        echo "用法: $0 {install|update|uninstall|status}"
        exit 1
        ;;
esac
}

# MCP 的函数和工作目录只在子 shell 内生效。
rtk_mcp_main() (
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
CYAN=$'\033[0;36m'
NC=$'\033[0m'

info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }

REPO_URL="https://github.com/ousamabenyounes/rtk-mcp"
INSTALL_DIR="${HOME}/.local/share/ai-hub/rtk-mcp"
BINARY="${INSTALL_DIR}/target/release/rtk-mcp"
load_cargo_env

# === 检查 cargo 是否可用 ===
check_cargo() {
    local ver
    if command -v cargo &>/dev/null && ver=$(cargo --version 2>&1); then
        ok "cargo 已安装: $ver"
        return 0
    else
        warn "cargo 未安装或不可执行: ${ver:-未找到命令}"
        return 1
    fi
}

# === 检查 Rust 工具链 ===
check_rust() {
    local ver compiler="${RUSTC:-rustc}"
    if command -v "$compiler" &>/dev/null && ver=$("$compiler" --version 2>&1); then
        ok "Rust 已安装: $ver"
        return 0
    else
        warn "Rust 编译器未安装或不可执行: ${ver:-未找到命令}"
        return 1
    fi
}

# === 安装 Rust (rustup) ===
install_rust() {
    info "正在安装 Rust 工具链..."

    # 检查是否已安装 rustup
    if command -v rustup &>/dev/null; then
        info "rustup 已存在，执行更新..."
        rustup update || { error "Rust 工具链更新失败"; return 1; }
        ok "Rust 工具链更新完成"
    else
        # 下载并运行 rustup 安装脚本
        local rustup_init
        rustup_init=$(mktemp /tmp/rustup-init.XXXXX)

        info "下载 rustup 安装脚本..."
        if command -v curl &>/dev/null; then
            curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs -o "$rustup_init" || {
                rm -f "$rustup_init"; error "rustup 安装脚本下载失败"; return 1;
            }
        elif command -v wget &>/dev/null; then
            wget -q https://sh.rustup.rs -O "$rustup_init" || {
                rm -f "$rustup_init"; error "rustup 安装脚本下载失败"; return 1;
            }
        else
            error "需要 curl 或 wget 来下载 rustup"
            rm -f "$rustup_init"
            return 1
        fi

        # 检查下载是否成功
        if [[ ! -s "$rustup_init" ]]; then
            error "rustup 安装脚本下载失败"
            rm -f "$rustup_init"
            return 1
        fi

        # 非交互式安装 (默认选项: 1 - 默认安装)
        info "执行 rustup 安装 (默认选项)..."
        local rustup_rc=0
        sh "$rustup_init" -y --default-toolchain stable || rustup_rc=$?
        rm -f "$rustup_init"
        [[ $rustup_rc -eq 0 ]] || { error "Rust 工具链安装失败"; return "$rustup_rc"; }

        # 加载 cargo 环境
        local cargo_env="${HOME}/.cargo/env"
        if [[ -f "$cargo_env" ]]; then
            # shellcheck source=/dev/null
            source "$cargo_env"
        fi

        if ! command -v cargo &>/dev/null; then
            export PATH="${HOME}/.cargo/bin:${PATH:-}"
        fi

        if command -v cargo &>/dev/null; then
            ok "Rust 工具链安装成功: $(rustc --version)"
        else
            error "Rust 安装后 cargo 仍不可用，请手动执行:"
            echo "  source ${HOME}/.cargo/env"
            return 1
        fi
    fi
}

# === 检查 git ===
check_git() {
    if command -v git &>/dev/null; then
        ok "git 已安装: $(git --version 2>/dev/null | head -1)"
        return 0
    else
        error "git 未安装，请先安装 git"
        echo "  macOS: brew install git"
        echo "  Linux: sudo apt install git / sudo yum install git"
        return 1
    fi
}

# === 克隆或更新仓库 ===
clone_or_update() {
    if [[ -d "${INSTALL_DIR}/.git" ]]; then
        local changes
        changes=$(git -C "$INSTALL_DIR" status --porcelain) || return 1
        if [[ -n "$changes" ]]; then
            error "安装仓库存在本地修改，已停止更新并保留全部文件: $INSTALL_DIR"
            error "如需构建本地修改，请执行: bash \"$0\" build mcp"
            return 1
        fi
        info "更新已有仓库..."
        git -C "$INSTALL_DIR" pull --ff-only || {
            error "git pull 失败，保留现有仓库，请检查网络或分支状态后重试: $INSTALL_DIR"
            return 1
        }
    else
        info "克隆 rtk-mcp 仓库..."
        mkdir -p "$(dirname "$INSTALL_DIR")"
        git clone "$REPO_URL" "$INSTALL_DIR" || return 1
    fi
    ok "仓库准备完成: $INSTALL_DIR"
}

# === 构建空间预检（MiB；可通过 RTK_MCP_MIN_FREE_MB 调整）===
check_build_space() {
    local minimum="${RTK_MCP_MIN_FREE_MB:-2048}" location available
    [[ "$minimum" =~ ^[1-9][0-9]{0,5}$ ]] || {
        error "RTK_MCP_MIN_FREE_MB 必须为 1 到 999999 的整数"
        return 1
    }
    for location in "$INSTALL_DIR" "${CARGO_HOME:-$HOME/.cargo}" "${TMPDIR:-/tmp}"; do
        while [[ ! -d "$location" && "$location" != / ]]; do location=$(dirname "$location"); done
        available=$(LC_ALL=C df -Pk "$location" | awk 'NR==2 {print $4}') || return 1
        [[ "$available" =~ ^[0-9]+$ ]] || { error "无法读取可用磁盘空间: $location"; return 1; }
        if (( available < minimum * 1024 )); then
            error "磁盘空间不足: $location 可用 $((available / 1024)) MiB，至少需要 $minimum MiB；未开始构建"
            return 1
        fi
    done
}

# === 构建项目 ===
build_rtk_mcp() {
    check_cargo || return 1
    check_rust || return 1
    check_build_space || return 1
    local jobs="${RTK_MCP_BUILD_JOBS:-2}"
    [[ "$jobs" =~ ^[1-9][0-9]?$ ]] || { error "RTK_MCP_BUILD_JOBS 必须为 1 到 99 的整数"; return 1; }
    info "构建 rtk-mcp (release 模式)..."
    echo "  这可能需要几分钟时间，取决于网络和机器性能..."

    cd "$INSTALL_DIR" || return 1

    # 检查 Cargo.toml 是否存在
    if [[ ! -f "Cargo.toml" ]]; then
        error "Cargo.toml 不存在，仓库可能不完整"
        return 1
    fi

    local build_log backup="" rc
    build_log=$(mktemp "${TMPDIR:-/tmp}/rtk-mcp-build.XXXXXX") || return 1
    if [[ -f "$BINARY" ]]; then
        backup="${build_log}.previous"
        cp -p "$BINARY" "$backup" || { rm -f "$build_log"; return 1; }
        info "旧二进制备份: $backup"
    fi
    local build_args=(build --release -j "$jobs")
    [[ ! -f Cargo.lock ]] || build_args+=(--locked)
    info "执行目录: $INSTALL_DIR"
    info "执行命令: cargo ${build_args[*]}"
    if cargo "${build_args[@]}" 2>&1 | tee "$build_log"; then
        :
    else
        rc=$?
        error "构建失败 (退出码: $rc)，完整日志: $build_log"
        [[ -z "$backup" ]] || error "旧二进制备份保留在: $backup"
        return "$rc"
    fi

    if [[ -x "$BINARY" ]]; then
        ok "构建成功: $BINARY"
        local size
        size=$(du -h "$BINARY" | cut -f1)
        echo "  二进制大小: $size"
        rm -f "$build_log"
    else
        error "构建完成但未找到可执行文件: $BINARY；日志: $build_log"
        return 1
    fi
}

# === 检查 RTK (可选依赖) ===
check_rtk() {
    if command -v rtk &>/dev/null; then
        ok "RTK 已安装: $(rtk --version 2>/dev/null || echo '已安装')"
    else
        info "RTK 未安装 (可选依赖，rtk-mcp 可独立工作)"
        echo "  如需安装 RTK: cargo install rtk"
    fi
}

# === 完整安装流程 ===
install() {
    echo "========================================"
    echo "  rtk-mcp 安装"
    echo "  仓库: $REPO_URL"
    echo "========================================"
    echo ""

    # 1. 检查 git
    if ! check_git; then
        return 1
    fi
    check_build_space || return 1
    echo ""

    # 2. 检查 cargo，不可用则安装 Rust
    if ! check_cargo || ! check_rust; then
        echo ""
        echo "rtk-mcp 需要 Rust/Cargo 编译环境"
        if confirm_yes "是否安装 Rust 工具链?"; then
            install_rust || return 1
        else
            error "需要 cargo 才能继续安装"
            return 1
        fi
    fi
    load_cargo_env
    check_cargo || return 1
    check_rust || return 1
    check_build_space || return 1
    echo ""

    # 3. 克隆/更新代码
    clone_or_update || return 1
    echo ""

    # 4. 构建
    build_rtk_mcp || return 1
    echo ""

    # 5. 检查 RTK
    check_rtk
}

# === 卸载 ===
uninstall() {
    info "卸载 rtk-mcp..."

    if [[ -d "$INSTALL_DIR" ]]; then
        rm -rf "$INSTALL_DIR"
        ok "已删除: $INSTALL_DIR"
    else
        warn "安装目录不存在: $INSTALL_DIR"
    fi

    ok "卸载完成"
}

# === 状态检查 ===
check_status() {
    echo -e "${CYAN}=== rtk-mcp 状态检查 ===${NC}"
    echo ""

    # Rust 环境
    echo -e "${CYAN}Rust 环境:${NC}"
    if command -v rustc &>/dev/null; then
        ok "rustc $(rustc --version 2>/dev/null)"
    else
        warn "rustc 未安装"
    fi

    if command -v cargo &>/dev/null; then
        ok "cargo $(cargo --version 2>/dev/null)"
    else
        warn "cargo 未安装"
    fi

    # 仓库
    echo ""
    echo -e "${CYAN}仓库:${NC}"
    if [[ -d "${INSTALL_DIR}/.git" ]]; then
        local branch commit
        branch=$(git -C "$INSTALL_DIR" branch --show-current 2>/dev/null || echo "未知")
        commit=$(git -C "$INSTALL_DIR" log -1 --format="%h" 2>/dev/null || echo "未知")
        ok "仓库存在: $INSTALL_DIR (分支: $branch, 提交: $commit)"
    else
        warn "仓库未克隆: $INSTALL_DIR"
    fi

    # 二进制
    echo ""
    echo -e "${CYAN}二进制:${NC}"
    if [[ -x "$BINARY" ]]; then
        ok "rtk-mcp 已构建: $BINARY"
        local size
        size=$(du -h "$BINARY" | cut -f1)
        echo "  大小: $size"
    else
        warn "rtk-mcp 未构建"
    fi

    # RTK
    echo ""
    echo -e "${CYAN}RTK (可选):${NC}"
    if command -v rtk &>/dev/null; then
        ok "rtk $(rtk --version 2>/dev/null || echo '已安装')"
    else
        warn "rtk 未安装"
    fi
}


    case "$1" in
        install|update) install ;;
        build) [[ -d "${INSTALL_DIR}/.git" ]] || { error "仓库不存在，请先执行 install mcp"; return 1; }; build_rtk_mcp ;;
        status|check) check_status ;;
        uninstall) uninstall ;;
    esac
)

rtk_main() {
    local action="${1:-install}" component="${2:-cli}"
    case "$action" in
        -h|--help|help)
            printf "用法: %s {install|update|uninstall|status|build} [cli|mcp|all]\n默认只管理 CLI；build 仅支持 mcp。\n" "$0"
            printf 'MCP 构建环境变量: RTK_MCP_MIN_FREE_MB=2048（最小可用 MiB），RTK_MCP_BUILD_JOBS=2（编译并发）。\n'
            return 0 ;;
        install|update|uninstall|status|check|build) ;;
        *) error "未知操作: $action"; return 2 ;;
    esac
    [[ $# -le 2 ]] || { error "参数过多"; return 2; }
    case "$component" in
        cli|mcp|all) ;;
        *) error "未知组件: $component"; return 2 ;;
    esac
    [[ "$action" != build || "$component" == mcp ]] || { error "build 仅支持 mcp"; return 2; }
    case "$component" in
        cli) rtk_cli_main "$action" ;;
        mcp) rtk_mcp_main "$action" ;;
        all) rtk_cli_main "$action"; rtk_mcp_main "$action" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    rtk_main "$@"
fi
