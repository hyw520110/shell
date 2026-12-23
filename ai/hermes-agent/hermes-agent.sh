#!/usr/bin/env bash
# AI Hub 工具入口，文件名与 hermes-agent 配置 ID 对齐。
# Hermes Agent 一键安装 / 更新 / 卸载 / 状态
# 用法: hermes.sh <install|update|uninstall|status|install-mcp|cleanup-source>

set -uo pipefail

HERMES_HOME="${HERMES_HOME:-${HOME:-}/.hermes}"
UV_INDEX="${UV_INDEX_URL:-https://mirrors.aliyun.com/pypi/simple/}"
OFFICIAL_INSTALLER="https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh"
LOG_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/ai-hub/logs"
LOG=""
# GitHub 直连不通且无代理时使用的加速镜像（<host>/https://github.com/... 形式）
GIT_MIRRORS=(
    "https://ghproxy.net"
    "https://gh-proxy.com"
    "https://ghfast.top"
)
MIRROR=""
# 安装失败时保留半成品并恢复经过校验的旧安装；不触碰会话、配置和凭据。
INSTALL_REPO=""
MOVED_REPO=""

info() { printf '%s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }
die() { printf '错误: %s\n' "$*" >&2; exit 1; }

check_home() {
    if [[ -z "${HOME:-}" || "$HOME" == "/" ]]; then
        die "HOME 为空或为 /，拒绝执行（避免误删系统目录）"
    fi
}

check_install_disk_space() {
    local free_kib min_mb min_kib
    min_mb="${AI_HUB_HERMES_MIN_FREE_MB:-2048}"
    free_kib=$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2 {print $4}')
    [[ "$free_kib" =~ ^[0-9]+$ && "$min_mb" =~ ^[0-9]+$ ]] || return 0
    min_kib=$((min_mb * 1024))
    if [[ "$free_kib" -lt "$min_kib" ]]; then
        warn "磁盘可用空间不足：当前约 $((free_kib / 1024)) MiB，至少需要 ${min_mb} MiB"
        die "请先清理磁盘空间后再安装 Hermes；为避免破坏现有安装，本次未开始下载"
    fi
}

# 官方安装脚本会用 git / curl 拉仓库和依赖，需要把代理传进去，否则会卡住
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

github_reachable() {
    curl -fsS -m 6 -o /dev/null https://github.com 2>/dev/null
}

# 逐个镜像试 git ls-remote，找到第一个真正能代理 git 的
detect_git_mirror() {
    local m
    for m in "${GIT_MIRRORS[@]}"; do
        if timeout 12 git ls-remote --heads "$m/https://github.com/NousResearch/hermes-agent.git" HEAD >/dev/null 2>&1; then
            printf '%s' "$m"
            return 0
        fi
    done
    return 1
}

# 用 GIT_CONFIG_* 注入 url.insteadOf，只作用于本次进程，不改任何 git 配置文件
setup_git_mirror() {
    local m
    if ! m=$(detect_git_mirror); then
        return 1
    fi
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="url.${m}/https://github.com/.insteadOf"
    export GIT_CONFIG_VALUE_0="https://github.com/"
    MIRROR="$m"
    info "已切换 GitHub 镜像: $m"
    return 0
}

setup_proxy() {
    local proxy np
    if proxy=$(detect_proxy); then
        export HTTP_PROXY="$proxy" HTTPS_PROXY="$proxy" ALL_PROXY="$proxy" \
            http_proxy="$proxy" https_proxy="$proxy" all_proxy="$proxy"
        # git 不读大小写混写的变量时，用 GIT_CONFIG_* 再兜一层
        export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.proxy" GIT_CONFIG_VALUE_0="$proxy"
        # api.github.com 的匿名配额按出口 IP 计：走代理会落到被共享耗尽的 IP 上，
        # 直连仍有余量。只让 API 绕过代理，git 与 raw 继续走代理。
        np="${no_proxy:-${NO_PROXY:-}}"
        case ",$np," in
            *,api.github.com,*) ;;
            *) np="${np:+$np,}api.github.com" ;;
        esac
        export NO_PROXY="$np" no_proxy="$np"
        info "使用代理: ${proxy}（api.github.com 直连，避开共享 IP 的 API 限流）"
    elif github_reachable; then
        info "未检测到代理，但 github.com 可直连"
    else
        warn "未检测到可用代理且 github.com 不可达，尝试 GitHub 镜像"
        setup_git_mirror || warn "未找到可用镜像，直连执行（GitHub 访问失败时会停在 git clone）"
    fi
    export GIT_TERMINAL_PROMPT=0
}

# Ctrl-C 不能走 show_failure；单独提供回滚函数，确保中断安装也不丢旧版本。
restore_moved_repo() {
    if [[ -n "${MOVED_REPO:-}" && -d "$MOVED_REPO" && -n "${INSTALL_REPO:-}" ]] && hermes_runtime_tree_usable "$MOVED_REPO"; then
        local failed="${INSTALL_REPO}.failed.$(date +%Y%m%d-%H%M%S)"
        if [[ -e "$INSTALL_REPO" || -L "$INSTALL_REPO" ]]; then
            mv "$INSTALL_REPO" "$failed" || return 1
            info "新安装半成品已保留: $failed"
        fi
        mv "$MOVED_REPO" "$INSTALL_REPO" || return 1
        info "已恢复之前可用的 Hermes 安装: $INSTALL_REPO"
        MOVED_REPO=""
    fi
}

on_install_interrupt() {
    warn "收到中断信号，停止安装并尝试恢复旧 Hermes 代码目录"
    restore_moved_repo || warn "自动恢复失败，请保留 Hermes 备份目录"
    exit 130
}

# 失败时把日志尾部打出来并暂停，避免 TUI 刷新导致错误一闪而过
show_failure() {
    local rc="$1"

    # cmd_install 只移动代码目录。新安装失败时，恢复可启动的旧代码目录；
    # 新半成品改名保留，便于诊断，不做 rm -rf。
    if [[ -n "${MOVED_REPO:-}" && -d "$MOVED_REPO" && -n "${INSTALL_REPO:-}" ]]; then
        if hermes_runtime_tree_usable "$MOVED_REPO"; then
            local failed="${INSTALL_REPO}.failed.$(date +%Y%m%d-%H%M%S)"
            if [[ -e "$INSTALL_REPO" || -L "$INSTALL_REPO" ]]; then
                if mv "$INSTALL_REPO" "$failed"; then
                    info "新安装半成品已保留: $failed"
                else
                    warn "无法隔离新安装半成品: $INSTALL_REPO"
                    failed=""
                fi
            fi
            if [[ -n "$failed" || ! -e "$INSTALL_REPO" ]]; then
                if mv "$MOVED_REPO" "$INSTALL_REPO"; then
                    info "已恢复之前可用的 Hermes 安装: $INSTALL_REPO"
                    MOVED_REPO=""
                else
                    warn "恢复旧 Hermes 安装失败，请保留备份目录: $MOVED_REPO"
                fi
            fi
        else
            warn "旧 Hermes 目录未通过完整性检查，保留原样，不自动恢复: $MOVED_REPO"
        fi
    fi

    printf '\n错误: 安装失败（退出码 %s）\n' "$rc" >&2
    if [[ -n "$LOG" && -s "$LOG" ]]; then
        printf '最近日志:\n' >&2
        tail -n 20 "$LOG" >&2
        # node 二进制与系统 libc++ 不兼容（dyld 符号缺失）时的可操作提示：
        # hermes 新版固定 node 26+，要求 macOS 13+，旧系统装不上。
        if grep -q 'staged entry failed verification' "$LOG" 2>/dev/null && grep -q 'dyld' "$LOG" 2>/dev/null; then
            printf '\n提示: node 二进制与当前 macOS 版本不兼容（hermes 新版固定 node 26+，要求 macOS 13+）。\n' >&2
            printf '      升级 macOS，或等待上游给出旧系统兼容构建；wrapper 已对 macOS 12 自动锁定兼容提交，\n' >&2
            printf '      仍失败时可手动指定 HERMES_INSTALL_COMMIT=<提交> 重装。\n' >&2
        fi
        printf '完整日志: %s\n' "$LOG" >&2
    fi
    if [[ -t 0 && "${AI_HUB_NON_INTERACTIVE:-0}" != "1" && "${AI_HUB_NO_PAUSE:-0}" != "1" ]]; then
        read -rsn1 -p "按任意键返回菜单..." || true
        printf '\n'
    fi
    exit 1
}

# 仅判断代码检出是否完整，不把 .git 存在误认为安装成功。
hermes_checkout_usable() {
    local dir="$1"
    [[ -d "$dir/.git" ]] || return 1
    [[ -f "$dir/pyproject.toml" && -f "$dir/hermes_bootstrap.py" ]] || return 1
    [[ -f "$dir/hermes_cli/__init__.py" ]] || return 1
    git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1
}

# 旧安装没有 .git 也可以恢复：验证 launcher 和源码，不把会话/配置纳入迁移。
hermes_runtime_tree_usable() {
    local dir="$1"
    [[ -x "$dir/.hermes/bin/hermes" ]] || return 1
    [[ -f "$dir/pyproject.toml" && -f "$dir/hermes_cli/__init__.py" ]] || return 1
    [[ -f "$dir/hermes_bootstrap.py" ]]
}

# PATH 中可能还留着已失效的 wrapper；command -v 只能证明文件存在，
# 不能证明 Hermes 真能启动。
hermes_command_usable() {
    command -v hermes >/dev/null 2>&1 || return 1
    hermes --version >/dev/null 2>&1
}

ensure_uv() {
    command -v uv >/dev/null 2>&1 && return 0
    command -v curl >/dev/null 2>&1 || die "未找到 curl，无法安装 uv"
    info "未找到 uv，正在安装..."
    curl -LsSf https://astral.sh/uv/install.sh | sh || die "uv 安装失败"
    export PATH="$HOME/.local/bin:$PATH"
    command -v uv >/dev/null 2>&1 || die "uv 安装后仍不可用，请检查 PATH"
}

# Intel Mac 上 cryptography 50.0.0 只有 arm64 wheel，x64 需要源码构建（需 Rust）。
# 安装前确保 rustc 可用；已安装则跳过。
RUST_SH="${AI_HUB_RUST_SH:-}"
ensure_rust() {
    if command -v rustc >/dev/null 2>&1; then
        info "Rust 已就绪: $(rustc --version 2>/dev/null)"
        return 0
    fi
    if [[ -x "$RUST_SH" ]]; then
        info "检测到 Rust 未安装，执行 rust.sh install（cryptography 源码构建需要）..."
        bash "$RUST_SH" install -m rsproxy -p minimal || warn "Rust 安装失败，cryptography 可能无法源码构建"
        export PATH="$HOME/.cargo/bin:$PATH"
        rustc --version 2>/dev/null && return 0
    fi
    warn "Rust 不可用，Intel Mac 上 cryptography==50.0.0 将无法源码构建"
}

install_mcp() {
    local repo="$HERMES_HOME/hermes-agent"
    [[ -d "$repo" ]] || die "未找到 ${repo}，请先执行 install"
    # 优先走 hermes 自带的 pm：它套用 pyproject 的 override 和 vetted 锁文件。
    # 直接用 uv pip install 会因 pillow==13.0.0 override 与 browser-harness
    # 的精确 pin 冲突而求解失败。
    if command -v hermes >/dev/null 2>&1; then
        info "通过 hermes pm 安装 MCP 依赖..."
        if ( cd "$repo" && hermes pm install --extra mcp ); then
            info "MCP 依赖就绪"
            return 0
        fi
        warn "MCP 依赖未安装，可稍后手动执行: cd \"$repo\" && hermes pm install --extra mcp"
        return 0
    fi
    cd "$repo" || die "无法进入 $repo"
    if [[ ! -x venv/bin/python ]]; then
        info "创建 Python 虚拟环境..."
        UV_INDEX_URL="$UV_INDEX" uv venv venv || die "创建虚拟环境失败"
    fi
    if ! venv/bin/python -c 'import mcp' >/dev/null 2>&1; then
        info "安装 MCP 依赖..."
        UV_INDEX_URL="$UV_INDEX" uv pip install --python venv/bin/python -e ".[mcp]" \
            || warn "MCP 依赖安装失败，可稍后手动重试"
    fi
    info "MCP 依赖就绪"
}

cmd_install() {
    check_home
    check_install_disk_space
    setup_proxy

    local repo="$HERMES_HOME/hermes-agent" rc tmp moved
    INSTALL_REPO="$repo"
    MOVED_REPO=""
    mkdir -p "$LOG_DIR" || die "无法创建日志目录 $LOG_DIR"
    LOG="$LOG_DIR/hermes-install-$(date +%Y%m%d-%H%M%S).log"

    # 官方安装器的硬性要求：目标目录必须是完整 git 检出。
    # 仅有 .git 的半成品也必须先移走，否则会在坏状态上继续安装。
    # 移走是 rename 不占额外磁盘；安装成功后自动清理旧目录释放空间。
    if [[ -d "$repo" ]] && ! hermes_checkout_usable "$repo"; then
        moved="${repo}.bak.$(date +%Y%m%d-%H%M%S)"
        MOVED_REPO="$moved"
        warn "安装目录 ${repo} 不完整，移走备份到 ${moved}"
        if ! mv "$repo" "$moved"; then
            die "移走旧目录失败: ${repo}"
        fi
        info "已移走旧安装目录（安装失败时保留，成功后自动清理）"
    fi

    tmp=$(mktemp "${TMPDIR:-/tmp}/aihub-hermes.XXXXXX") || die "创建临时文件失败"
    trap 'rm -f -- "$tmp"' EXIT
    trap 'on_install_interrupt' INT TERM

    # macOS 12 及以下：pm 时代（8 月底起）固定 node 26.x，其 darwin-x64 构建
    # 要求 macOS 13+（dyld 符号缺失，装上也跑不了）。回退到 pm 引入之前的
    # 提交：那时安装器优先复用系统/Hermes 管理的 node（本机 ~/.hermes/node
    # 里的 v22.23.2 可用），不下载 node 26。HERMES_INSTALL_COMMIT 可覆盖。
    local installer="$OFFICIAL_INSTALLER" commit_args=""
    local ver major
    ver="$(sw_vers -productVersion 2>/dev/null || true)"
    major="${ver%%.*}"
    if [[ -n "${HERMES_INSTALL_COMMIT:-}" ]]; then
        installer="https://raw.githubusercontent.com/NousResearch/hermes-agent/${HERMES_INSTALL_COMMIT}/scripts/install.sh"
        commit_args="--commit $HERMES_INSTALL_COMMIT --force-commit"
        info "按 HERMES_INSTALL_COMMIT 锁定安装提交: $HERMES_INSTALL_COMMIT"
    elif [[ "$major" =~ ^[0-9]+$ && "$major" -lt 13 ]]; then
        installer="https://raw.githubusercontent.com/NousResearch/hermes-agent/6e294f543d4d759caa7bbbf12711a3a920ef634c/scripts/install.sh"
        commit_args="--commit 6e294f543d4d759caa7bbbf12711a3a920ef634c --force-commit"
        info "macOS ${ver}：锁定 pm 之前提交 6e294f54（2026-08-29，安装器复用 node 22）"
    fi
    # 让安装器的 node 探测优先看到 ~/.hermes/node 里的 v22.23.2（满足
    # 22.22+），从而跳过 node 26 下载——26 的 darwin-x64 构建跑不了 macOS 12。
    export PATH="$HERMES_HOME/node/bin:$PATH"

    ensure_uv
    ensure_rust
    info "下载官方安装脚本..."
    if ! curl -fsSL -o "$tmp" "$installer"; then
        if [[ -n "${MIRROR:-}" ]]; then
            info "直连失败，改用镜像下载安装脚本..."
            curl -fsSL -o "$tmp" "$MIRROR/$installer" || show_failure 1
        else
            show_failure 1
        fi
    fi
    info "执行安装（pip 镜像: ${UV_INDEX}）..."
    UV_INDEX_URL="$UV_INDEX" bash "$tmp" $commit_args 2>&1 | tee "$LOG"
    rc=${PIPESTATUS[0]}
    [[ $rc -eq 0 ]] || show_failure "$rc"

    # 安装成功：清理移走的旧目录（纯安装产物；配置在 config.yaml、数据在
    # HERMES_HOME 其他位置，均不受影响）
    if [[ -n "${moved:-}" && -d "${moved}" ]]; then
        remove_path "$moved" "旧安装目录" || true
    fi

    install_mcp
    info "Hermes Agent 安装完成。重新加载 shell 后运行 'hermes setup' 完成配置。"
    info "安装日志: $LOG"
}

cmd_update() {
    check_home
    setup_proxy
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    LOG="$LOG_DIR/hermes-update-$(date +%Y%m%d-%H%M%S).log"

    local repo="$HERMES_HOME/hermes-agent"
    if [[ -d "$repo/.git" ]]; then
        if hermes_command_usable; then
            # macOS 12 及以下：上游 main 固定 node 26.15.x（要求 macOS 13+），
            # 直接 hermes update 会把可用版本升级成跑不起来的版本。
            local uver umajor
            uver="$(sw_vers -productVersion 2>/dev/null || true)"
            umajor="${uver%%.*}"
            if [[ "$umajor" =~ ^[0-9]+$ && "$umajor" -lt 13 && -z "${HERMES_INSTALL_COMMIT:-}" ]]; then
                warn "本机 macOS ${uver}：上游 main 固定 node 26.15.x（要求 macOS 13+），"
                warn "直接 hermes update 会升级成无法运行的版本，已跳过本次更新。"
                info "上游发布兼容构建后可用 HERMES_INSTALL_COMMIT=<提交> bash hermes-agent.sh install 升级"
                return 0
            fi
            info "执行 hermes update ..."
            hermes update 2>&1 | tee "$LOG"
            local rc=${PIPESTATUS[0]}
            [[ $rc -eq 0 ]] || show_failure "$rc"
            install_mcp
        else
            warn "未检测到 hermes 命令，转为执行安装"
            cmd_install
        fi
    else
        # 安装目录不是 git 仓库（.git 丢失，如被清理工具误删）时
        # hermes update 会报 "Not a git repository"。官方安装脚本的
        # 设计即「重跑安装 = 更新到同一状态」，回退走安装流程：
        # 恢复 git 检出并更新到最新。
        warn "安装目录 $repo 不是 git 仓库（.git 缺失），hermes update 不可用"
        info "改用官方安装脚本重装（等价于更新到最新状态）..."
        cmd_install
    fi
}

# 删除前做三层判断：路径为空 / 高风险路径 / 是否真实存在
remove_path() {
    local path="$1" desc="$2"
    if [[ -z "$path" ]]; then
        warn "跳过 ${desc}：路径为空"
        return 0
    fi
    case "$path" in
        /|"$HOME"|"$HOME/")
            warn "拒绝删除高风险路径: $path"
            return 1
            ;;
    esac
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        info "$desc 不存在，跳过: $path"
        return 0
    fi
    if rm -rf -- "$path"; then
        info "已删除 $desc: $path"
    else
        warn "删除 $desc 失败: $path"
        return 1
    fi
}

cmd_uninstall() {
    check_home
    pkill -f 'hermes gateway' >/dev/null 2>&1 || true
    remove_path "$HERMES_HOME" "配置目录"
    remove_path "$HOME/.local/share/hermes" "数据目录"
    local f
    for f in "$HOME/.bashrc.d/hermes"* "$HOME/.zshrc.d/hermes"*; do
        [[ -e "$f" ]] || continue
        rm -f -- "$f" && info "已删除 shell 配置: $f"
    done
    info "Hermes Agent 已卸载"
}

cmd_status() {
    if command -v hermes >/dev/null 2>&1; then
        info "hermes: $(command -v hermes)"
        if ! hermes --version 2>/dev/null; then
            warn "hermes wrapper 存在但不可执行，建议通过 AI Hub 执行 install 修复"
        fi
    else
        info "hermes: 未安装"
    fi
    if [[ -d "$HERMES_HOME" ]]; then
        info "配置目录: $HERMES_HOME"
    else
        info "配置目录: 不存在 ($HERMES_HOME)"
    fi
}

# 仅清理安装事务留下的旧/失败源码目录和暂存物。
# 当前 ~/.hermes/hermes-agent 不能删除：launcher 会从该目录加载 hermes_cli。
# 会话、配置、凭据和当前运行时均不在清理范围内。
cmd_cleanup_source() {
    check_home
    local cleaned=0 path size
    local -a targets=()
    shopt -s nullglob
    targets+=("$HERMES_HOME"/hermes-agent.bak.*)
    targets+=("$HERMES_HOME"/hermes-agent.failed-*)
    targets+=("$HERMES_HOME"/installs/*)
    targets+=("$HERMES_HOME"/tools/.staging-* "$HERMES_HOME"/tools/fetch-* "$HERMES_HOME"/tools/.install.lock)
    shopt -u nullglob

    for path in "${targets[@]}"; do
        [[ -e "$path" || -L "$path" ]] || continue
        [[ "$path" != "$HERMES_HOME/hermes-agent" ]] || continue
        size=$(du -sh "$path" 2>/dev/null | awk '{print $1}')
        if rm -rf -- "$path" 2>/dev/null; then
            info "已清理 Hermes 安装残留: ${path#$HOME/}${size:+ ($size)}"
            cleaned=$((cleaned + 1))
        else
            warn "清理 Hermes 安装残留失败: $path"
        fi
    done
    if [[ "$cleaned" -eq 0 ]]; then
        info "未发现可清理的 Hermes 安装源码残留；当前安装目录已保留: $HERMES_HOME/hermes-agent"
    else
        info "已清理 $cleaned 个 Hermes 安装残留；当前安装目录未删除"
    fi
}

case "${1:-}" in
    install) cmd_install ;;
    update) cmd_update ;;
    uninstall) cmd_uninstall ;;
    status) cmd_status ;;
    install-mcp) install_mcp ;;
    cleanup|cleanup-source|cleanup-residue) cmd_cleanup_source ;;
    *) die "用法: $(basename "$0") <install|update|uninstall|status|install-mcp|cleanup-source>" ;;
esac
