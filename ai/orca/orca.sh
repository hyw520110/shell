#!/usr/bin/env bash
# Orca (ADE - Agent Development Environment) 自动下载安装脚本
# 由 stablyai 开源 (MIT License, 209k+ stars)
# 桌面 Electron 应用，集成 AI 编程智能体、终端、浏览器、Git、代码审查
# 支持 macOS 12.0+（旧版 v1.0.98）、macOS 13.4+（新版 latest）、Windows、Linux
#
# 安装方式: 从 GitHub Releases 下载 DMG → 挂载 → 原子替换到 /Applications → 卸载
# 下载优先使用 adl (Aria2 Downloader)，未安装时回退 curl
# 兼容 Bash 3.2+ (macOS)
#
# 用法:
#   bash orca.sh                        自动选择版本（macOS <13.4 → v1.0.98，≥13.4 → latest）
#   bash orca.sh --version 1.0.98      安装指定版本
#   bash orca.sh --version latest      强制最新版（macOS <13.4 会报错）
#   bash orca.sh --check               仅检查安装状态
#   bash orca.sh --uninstall           卸载 Orca
#   bash orca.sh --yes                 非交互模式（跳过确认）
#
# 环境变量:
#   DOWNLOAD_DIR   下载目录 (默认 $TMPDIR)
#   INSTALL_DIR    安装目录 (默认 /Applications)

set -euo pipefail

SCRIPT_NAME="orca.sh"
APP_NAME="Orca"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
APP_PATH="$INSTALL_DIR/Orca.app"
CLI_CMD="orca"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-${TMPDIR:-/tmp}}"
# 新版 Orca (v1.4.x): electron-builder mac.minimumSystemVersion = '13.4'
MIN_MACOS_VERSION_LATEST="13.4"
# 旧版 Orca (v1.0.98): Info.plist LSMinimumSystemVersion = '12.0'
MIN_MACOS_VERSION_LEGACY="12.0"
# macOS < 13.4 时自动使用的兼容版本
LEGACY_VERSION="1.0.98"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
log_success() { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()         { log_error "$*"; exit 1; }

# ---------- 参数解析 ----------
ACTION="install"
ASSUME_YES=false
PINNED_VERSION=""   # 用户手动指定的版本；空 = 自动选择

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)      ACTION="check" ;;
        --uninstall)  ACTION="uninstall" ;;
        --version)    shift; [[ -n "${1:-}" ]] || die "--version 需要参数"; PINNED_VERSION="$1" ;;
        -v)           shift; [[ -n "${1:-}" ]] || die "-v 需要参数"; PINNED_VERSION="$1" ;;
        --yes|-y)     ASSUME_YES=true ;;
        --help|-h)
            cat <<'HELP'
Orca — 本地 AI 编程智能体工作台

  本地 AI 编程智能体工作台：用你自己的 Claude Code / Codex / Cursor CLI 等
  30+ 种订阅，把多个 Agent 放进各自独立的 git worktree 并行干活，互不干扰。
  Orca 不提供模型，负责隔离工作区、分屏监控、diff 审查与提交。

上手流程（应用内操作）:
  1. 侧栏 Add Repo 添加本地仓库（自动取默认分支为 base ref）
  2. 点仓库旁 + 创建 worktree，输入任务名并选择起始分支
  3. 在启动器里选 Agent（也可用终端里的 agent combobox，或选 Chat UI）
  4. 重复 2-3 建多个 worktree，贴同一段 prompt 让多个 Agent 竞速
  5. Cmd-K 跳转工作区/标签；侧栏状态灯查看「工作中 / 已完成 / 等待你」
  6. 打开 diff 视图逐行批注反馈，选定方案后直接 commit & push

常用技巧:
  拖动标签到边缘分屏，Agent / 终端 / 浏览器 / diff 并排显示
  Design Mode 在内置浏览器点元素，复制 HTML/样式发给 Agent
  GitHub / Linear / Jira 任务可直接开启工作区；Bot + Schedule 定时或事件触发
  orca CLI 可在终端建 worktree、启动 worker、编排自动化

文档: https://orca.dev/docs  (新手必读: https://orca.dev/docs/first-session)
HELP
            exit 0 ;;
        *) die "未知参数: $1" ;;
    esac
    shift
done

# ---------- 工具函数 ----------
detect_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64)            echo "x64" ;;
        arm64|aarch64)     echo "arm64" ;;
        *)                 die "不支持的架构: $arch" ;;
    esac
}

file_size() {
    local f="$1"
    if [[ "$(uname)" == "Darwin" ]]; then
        stat -f%z "$f" 2>/dev/null || echo 0
    else
        stat -c%s "$f" 2>/dev/null || echo 0
    fi
}

# 返回当前 macOS 版本 (如 12.7.6)，非 Darwin 返回 0
macos_version() {
    if [[ "$(uname)" == "Darwin" ]]; then
        sw_vers -productVersion 2>/dev/null || echo "0"
    else
        echo "0"
    fi
}

# 判断 当前版本 >= 最低版本 (只比较 major.minor，patch 忽略)
macos_version_ge() {
    local current="$1" min="$2"
    local cm cmr mm mmr
    cm=$(echo "$current" | cut -d. -f1)
    cmr=$(echo "$current" | cut -d. -f2)
    mm=$(echo "$min" | cut -d. -f1)
    mmr=$(echo "$min" | cut -d. -f2)
    [[ "$cm" -gt "$mm" ]] && return 0
    [[ "$cm" -eq "$mm" && "$cmr" -ge "$mmr" ]] && return 0
    return 1
}

# 根据 macOS 版本自动选择 Orca 版本
# 用户手动指定 PINNED_VERSION 时优先使用；否则 macOS <13.4 用 v1.0.98，否则用 latest
resolve_version() {
    if [[ -n "$PINNED_VERSION" ]]; then
        echo "$PINNED_VERSION"
        return
    fi
    if [[ "$(uname)" == "Darwin" ]]; then
        local cur
        cur=$(macos_version)
        if ! macos_version_ge "$cur" "$MIN_MACOS_VERSION_LATEST"; then
            echo "$LEGACY_VERSION"
            return
        fi
    fi
    echo "latest"
}

# 生成下载 URL: version=latest 用 releases/latest；否则用 tag
# 旧版文件名: Orca-{ver}-mac.zip (Intel) / orca-macos-x64.dmg
# 新版文件名: orca-macos-x64.dmg (Intel) / orca-macos-arm64.dmg (arm64)
dmg_filename() {
    local arch="$1" ver="$2"
    # 旧版 v1.x 有 DMG，优先用 DMG
    if [[ "$ver" == "latest" ]]; then
        case "$arch" in
            x64)    echo "orca-macos-x64.dmg" ;;
            arm64)  echo "orca-macos-arm64.dmg" ;;
        esac
    else
        case "$arch" in
            x64)    echo "orca-macos-x64.dmg" ;;
            arm64)  echo "orca-macos-arm64.dmg" ;;
        esac
    fi
}

release_base() {
    local ver="$1"
    if [[ "$ver" == "latest" ]]; then
        echo "https://github.com/stablyai/orca/releases/latest/download"
    else
        echo "https://github.com/stablyai/orca/releases/download/v$ver"
    fi
}

# 优先 adl，回退 curl (参照 trae.sh 模式)
# 代理 7890 可用时关闭自动镜像（代理已加速）；否则保留默认镜像兜底
download_file() {
    local url="$1"
    local target_dir="$2"
    local filename="$3"
    local target_file="$target_dir/$filename"

    if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
        # 检测代理是否可用
        local proxy_available=false
        if [[ -n "${http_proxy:-}" || -n "${HTTP_PROXY:-}" || -n "${ADL_PROXY:-}" ]]; then
            # 有代理环境变量 → 代理可用
            proxy_available=true
        elif curl -s -o /dev/null --connect-timeout 2 -x http://127.0.0.1:7890 https://github.com/favicon.ico 2>/dev/null; then
            # 无环境变量但 7890 端口可达 → 代理可用
            proxy_available=true
        fi

        if $proxy_available; then
            ADL_AUTO_MIRROR=0 adl "$url" "$target_dir" "$filename"
        else
            # 代理不可用，保留 adl 默认行为（自动为 GitHub 添加镜像兜底）
            adl "$url" "$target_dir" "$filename"
        fi
    else
        log_warn "未找到 adl，使用 curl 下载"
        curl -fL --retry 3 --connect-timeout 10 --max-time 0 -o "$target_file" "$url"
    fi
}

validate_dmg() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        log_error "下载文件不存在: $file"
        return 1
    fi
    local size
    size=$(file_size "$file")
    if [[ "$size" -lt 100000000 ]]; then
        log_error "下载文件过小 ($size bytes)，可能是 404 或错误页: $file"
        return 1
    fi
    if file "$file" 2>/dev/null | grep -Eiq 'HTML|text|JSON|XML'; then
        log_error "下载结果不是 DMG 镜像: $(file "$file")"
        return 1
    fi
    if command -v hdiutil >/dev/null 2>&1; then
        hdiutil imageinfo "$file" >/dev/null 2>&1 || true
    fi
    return 0
}

# 原子安装 .app 到 /Applications (参照 trae.sh 模式)。
# 不能直接 cp -R 到已存在的旧包上：会把新旧 bundle 递归合并，
# Electron 的 Versions/Current、Framework 顶层链接等符号链接会撞上旧包里的同名目录。
install_app_bundle() {
    local src="$1"
    if [[ ! -d "$src" ]]; then
        log_error "应用目录不存在: $src"
        return 1
    fi

    local bundle staging dest backup
    bundle=$(basename "$src")
    dest="$INSTALL_DIR/$bundle"
    staging="$INSTALL_DIR/.$bundle.staging.$$"
    backup="$INSTALL_DIR/.$bundle.backup.$$"

    # 旧版本仍在运行时文件可能被锁，且替换后它运行的还是旧二进制
    if [[ -e "$dest" || -L "$dest" ]]; then
        local app_bundle_id
        app_bundle_id="${bundle%.app}"
        osascript -e "tell application \"$app_bundle_id\" to quit" >/dev/null 2>&1 || true
        pkill -f "$dest/Contents/MacOS/" >/dev/null 2>&1 || true
        sleep 1
    fi

    rm -rf "$staging" "$backup" 2>/dev/null || true

    # ditto 保留符号链接、资源分叉和签名信息，比 cp -R 更贴近 Finder 拖拽安装
    if command -v ditto >/dev/null 2>&1; then
        ditto "$src" "$staging" || {
            log_error "复制 $bundle 失败（检查 $INSTALL_DIR 写入权限）"
            rm -rf "$staging"
            return 1
        }
    else
        cp -R "$src" "$staging" || {
            log_error "复制 $bundle 失败（检查 $INSTALL_DIR 写入权限）"
            rm -rf "$staging"
            return 1
        }
    fi

    if [[ ! -f "$staging/Contents/Info.plist" ]]; then
        log_error "复制结果不完整，缺少 Contents/Info.plist: $staging"
        rm -rf "$staging"
        return 1
    fi

    if [[ -e "$dest" || -L "$dest" ]]; then
        mv "$dest" "$backup" || {
            log_error "无法移除旧版本: $dest"
            rm -rf "$staging"
            return 1
        }
    fi

    mv "$staging" "$dest" || {
        log_error "无法安装到 ${dest}，正在回滚"
        [[ -e "$backup" ]] && mv "$backup" "$dest"
        rm -rf "$staging"
        return 1
    }

    rm -rf "$backup"
    return 0
}

# ---------- 状态检查 ----------
app_installed() {
    [[ -d "$APP_PATH" ]]
}

app_version() {
    if [[ -f "$APP_PATH/Contents/Info.plist" ]]; then
        defaults read "$APP_PATH/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "unknown"
    else
        echo "not-installed"
    fi
}

arch_match() {
    local bin arch sys_arch
    bin=$(find "$APP_PATH/Contents/MacOS" -type f -perm +111 2>/dev/null | head -1)
    [[ -z "$bin" ]] && return 1
    arch=$(file "$bin" 2>/dev/null | grep -oE 'x86_64|arm64' | head -1)
    sys_arch=$(uname -m)
    case "$arch" in
        x86_64)  [[ "$sys_arch" == "x86_64" ]] ;;
        arm64)   [[ "$sys_arch" == "arm64" ]] ;;
        *)       return 1 ;;
    esac
}

# 保证从 Dock/Finder 启动的 Orca 能找到 Homebrew 的 gh
# GUI 应用默认只继承 /usr/bin:/bin:/usr/sbin:/sbin，不含 Homebrew 的 bin 目录
ensure_gh_ready() {
    [[ "$(uname)" == "Darwin" ]] || return 0

    # 缺失时用 brew 安装
    if ! command -v gh >/dev/null 2>&1; then
        log_warn "检测到 GitHub CLI (gh) 未安装，Orca 需要它来读取 PR / Issue / Checks"
        if command -v brew >/dev/null 2>&1; then
            log_info "正在通过 brew 安装 gh..."
            if $ASSUME_YES; then
                brew install gh 2>/dev/null || log_warn "gh 安装失败，请手动运行: brew install gh"
            else
                local install_gh
                read -r -p "安装 gh? [Y/n] " install_gh
                [[ "$install_gh" =~ ^[Nn]$ ]] || brew install gh 2>/dev/null || log_warn "gh 安装失败，请手动运行: brew install gh"
            fi
        else
            log_warn "Homebrew 未安装，请手动安装: brew install gh"
        fi
    fi

    # 为 GUI 应用补充 PATH（launchctl setenv 对之后启动的桌面应用生效）
    # 必须保留系统默认路径 /usr/bin:/bin:/usr/sbin:/sbin，否则其他 GUI 应用会异常
    local cur_path="/usr/bin:/bin:/usr/sbin:/sbin"
    local old_path add_dir d
    old_path=$(launchctl getenv PATH 2>/dev/null || true)
    for add_dir in /opt/homebrew/bin /usr/local/bin; do
        [[ -x "${add_dir}/gh" ]] || continue
        cur_path="${add_dir}:${cur_path}"
        break
    done
    local old_dirs=()
    IFS=: read -r -a old_dirs <<< "$old_path"
    for d in "${old_dirs[@]}"; do
        [[ -n "$d" ]] || continue
        case ":${cur_path}:" in
            *":${d}:"*) ;;
            *) cur_path="${cur_path}:${d}" ;;
        esac
    done
    if [[ "$cur_path" != "$old_path" ]]; then
        launchctl setenv PATH "$cur_path" 2>/dev/null || true
        log_info "已为桌面应用补充 gh 所在目录到 GUI PATH"
    fi

    # 登录时自动注入，避免重启后失效
    local agent="$HOME/Library/LaunchAgents/com.local.gui-path.plist"
    if [[ -x "/usr/local/bin/gh" || -x "/opt/homebrew/bin/gh" ]]; then
        mkdir -p "$(dirname "$agent")"
        cat > "$agent" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.local.gui-path</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/launchctl</string>
    <string>setenv</string>
    <string>PATH</string>
    <string>${cur_path}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
PLIST
        launchctl load "$agent" 2>/dev/null || true
        log_info "已配置登录时自动注入 GUI PATH"
    fi

    if command -v gh >/dev/null 2>&1; then
        if gh auth status >/dev/null 2>&1; then
            log_info "GitHub CLI 已就绪"
        else
            log_warn "GitHub CLI 尚未登录，请运行 gh auth login（Orca 才能读取 PR/Issue）"
        fi
        if pgrep -f "Orca.app/Contents/MacOS" >/dev/null 2>&1; then
            log_warn "Orca 已在运行，退出并重新打开后才会刷新 GitHub CLI 检测"
        fi
    fi
}

# 解析符号链接最终目标（兼容 macOS：BSD readlink 不支持 -f）
resolve_symlink() {
    local p="$1"
    while [[ -L "$p" ]]; do
        local d
        d=$(cd "$(dirname "$p")" && pwd)
        p=$(readlink "$p")
        [[ "$p" != /* ]] && p="$d/$p"
    done
    printf '%s' "$p"
}

# 只读探测：orca CLI 是否已注册且指向本应用包内（供 --check / install 复用）
orca_cli_registered() {
    local launcher="$APP_PATH/Contents/Resources/bin/orca"
    local cur
    if ! app_installed || [[ ! -x "$launcher" ]]; then
        return 1
    fi
    cur=$(command -v orca 2>/dev/null || true)
    [[ -n "$cur" ]] || return 1
    [[ "$(resolve_symlink "$cur")" == "$(resolve_symlink "$launcher")" ]]
}

# 只读报告 CLI 注册状态（--check 使用；注册动作只在 install 路径发生）
report_orca_cli() {
    [[ "$(uname)" == "Darwin" ]] || return 0
    if orca_cli_registered; then
        log_info "orca CLI 已注册: $(command -v orca)"
    else
        log_info "orca CLI 未注册，执行 install 时会自动注册"
    fi
}

# 注册 orca CLI：桌面应用自带启动器（Contents/Resources/bin/orca），
# 软链到 /usr/local/bin（与 GUI 内建 CLI 安装器同路径），终端与 Agent 即可直接调用 orca 命令。
ensure_orca_cli() {
    [[ "$(uname)" == "Darwin" ]] || return 0
    local launcher="$APP_PATH/Contents/Resources/bin/orca"
    if ! app_installed || [[ ! -x "$launcher" ]]; then
        return 0
    fi

    # 已注册且指向正确则跳过
    if orca_cli_registered; then
        log_info "orca CLI 已注册: $(command -v orca)"
        return 0
    fi

    local target_dir target
    if [[ -w /usr/local/bin ]]; then
        target_dir="/usr/local/bin"
    else
        target_dir="$HOME/.local/bin"
        mkdir -p "$target_dir"
    fi
    target="$target_dir/orca"
    ln -sf "$launcher" "$target"
    log_success "orca CLI 已注册: $target → $launcher"

    # ~/.local/bin 不在默认 GUI/登录 PATH 时提示
    if [[ "$target_dir" == "$HOME/.local/bin" ]] && ! command -v orca >/dev/null 2>&1; then
        log_warn "$target_dir 不在 PATH，终端请执行: export PATH=\"\$HOME/.local/bin:\$PATH\""
    fi
}

# ---------- check ----------
cmd_check() {
    log_info "检查 Orca 安装状态..."

    # macOS 版本兼容性提示
    if [[ "$(uname)" == "Darwin" ]]; then
        local cur_ver
        cur_ver=$(macos_version)
        if ! macos_version_ge "$cur_ver" "$MIN_MACOS_VERSION_LATEST"; then
            log_info "当前 macOS ${cur_ver}：最新版需 ${MIN_MACOS_VERSION_LATEST}+，旧版 v${LEGACY_VERSION} 支持 macOS ${MIN_MACOS_VERSION_LEGACY}+"
        fi
    fi

    if app_installed; then
        local ver
        ver=$(app_version)
        log_success "Orca 已安装: v$ver"
        if arch_match; then
            log_info "架构匹配: $(uname -m)"
        else
            log_warn "架构不匹配: 系统 $(uname -m)"
        fi
        ensure_gh_ready
        report_orca_cli
    else
        log_warn "Orca 未安装 ($APP_PATH 不存在)"
    fi

    local data_dir="$HOME/Library/Application Support/Orca"
    [[ -d "$data_dir" ]] && log_info "数据目录: $data_dir"

    local pid
    pid=$(pgrep -f 'Orca.app/Contents/MacOS' 2>/dev/null | head -1)
    [[ -n "$pid" ]] && log_info "Orca 正在运行 (PID: ${pid})"
    return 0
}

# ---------- uninstall ----------
cmd_uninstall() {
    if ! app_installed; then
        log_info "Orca 未安装，无需卸载"
        return 0
    fi

    if pgrep -f "Orca.app/Contents/MacOS" 2>/dev/null; then
        log_info "正在关闭 Orca..."
        pkill -f "Orca.app/Contents/MacOS" 2>/dev/null || true
        sleep 2
    fi

    log_warn "将删除 $APP_PATH (保留用户数据 $HOME/Library/Application Support/Orca)"
    if ! $ASSUME_YES; then
        local confirm
        read -r -p "确认卸载? [y/N] " confirm
        [[ ! "$confirm" =~ ^[Yy]$ ]] && { log_info "已取消"; return 0; }
    fi

    rm -rf "$APP_PATH" && log_success "Orca 已卸载"
    # 清理 orca CLI 软链（仅删除指向本应用包内的）
    local cli_link
    for cli_link in /usr/local/bin/orca "$HOME/.local/bin/orca"; do
        if [[ -L "$cli_link" ]] && [[ "$(readlink "$cli_link")" == "$APP_PATH"/* ]]; then
            rm -f "$cli_link" && log_info "已清理 CLI 软链: $cli_link"
        fi
    done
    log_info "如需清除用户数据: rm -rf \"$HOME/Library/Application Support/Orca\""

    local launch_agent="$HOME/Library/LaunchAgents/com.stablyai.orca.plist"
    [[ -f "$launch_agent" ]] && rm -f "$launch_agent" && log_info "已清理 LaunchAgent"
}

# ---------- install ----------
cmd_install() {
    local arch
    arch=$(detect_arch)

    # 解析目标版本
    local ver
    ver=$(resolve_version)

    # macOS 版本兼容性检查
    if [[ "$(uname)" == "Darwin" ]]; then
        local cur_ver min_ver
        cur_ver=$(macos_version)
        if [[ "$ver" == "latest" ]]; then
            min_ver="$MIN_MACOS_VERSION_LATEST"
        else
            min_ver="$MIN_MACOS_VERSION_LEGACY"
        fi
        if ! macos_version_ge "$cur_ver" "$min_ver"; then
            log_error "当前 macOS $cur_ver 低于 Orca v$ver 最低要求 $min_ver"
            if [[ "$ver" == "latest" ]]; then
                die "请升级 macOS 到 ${min_ver}，或安装旧版: bash $SCRIPT_NAME --version $LEGACY_VERSION"
            else
                die "请升级 macOS 到 $min_ver 后再安装 Orca"
            fi
        fi
    fi

    # ── 先检测已安装，同版本直接返回 ──
    if app_installed; then
        local old_ver
        old_ver=$(app_version)
        # 同版本已安装则跳过（latest 无法比对，始终更新）
        if [[ "$ver" != "latest" && "$old_ver" == "$ver" ]]; then
            log_success "Orca v$old_ver 已安装，无需重复下载"
            ensure_gh_ready
            ensure_orca_cli
            return 0
        fi
        log_info "已安装 v$old_ver，将更新到目标版本"
        if ! $ASSUME_YES; then
            local do_update
            read -r -p "更新到 v$ver? [Y/n] " do_update
            [[ "$do_update" =~ ^[Nn]$ ]] && { log_info "已取消"; return 0; }
        fi
    fi

    # ── 需要下载时才准备 URL ──
    if [[ -z "$PINNED_VERSION" && "$(uname)" == "Darwin" ]]; then
        local cur
        cur=$(macos_version)
        if ! macos_version_ge "$cur" "$MIN_MACOS_VERSION_LATEST"; then
            log_info "macOS ${cur} 低于最新版要求 ${MIN_MACOS_VERSION_LATEST}，自动使用 v${LEGACY_VERSION}"
        fi
    fi
    local dmg_name
    dmg_name=$(dmg_filename "$arch" "$ver")
    local base_url
    base_url=$(release_base "$ver")
    local url="$base_url/$dmg_name"
    local dmg_path="$DOWNLOAD_DIR/$dmg_name"
    local mount_point="/Volumes/Orca-install-$$"

    log_info "下载 Orca v$ver ($arch, ~340MB)..."
    log_info "URL: $url"

    # 校验
    if ! validate_dmg "$dmg_path"; then
        rm -f "$dmg_path"
        die "下载文件无效"
    fi
    local size
    size=$(file_size "$dmg_path")
    log_success "下载完成: $dmg_name ($((size / 1048576))MB)"

    # 挂载
    log_info "挂载 DMG..."
    if ! hdiutil attach "$dmg_path" -nobrowse -quiet -mountpoint "$mount_point" 2>/dev/null; then
        hdiutil attach "$dmg_path" -nobrowse -quiet || die "DMG 挂载失败"
    fi

    # 原子安装到 /Applications
    log_info "安装到 $APP_PATH..."
    local app_in_dmg=""
    if [[ -d "$mount_point/Orca.app" ]]; then
        app_in_dmg="$mount_point/Orca.app"
    else
        app_in_dmg=$(ls -d "$mount_point"/Orca*.app 2>/dev/null | head -1)
        [[ -n "$app_in_dmg" ]] || die "DMG 内未找到 Orca.app"
    fi

    if ! install_app_bundle "$app_in_dmg"; then
        hdiutil detach "$mount_point" 2>/dev/null || true
        die "安装失败"
    fi

    hdiutil detach "$mount_point" 2>/dev/null || true
    rm -f "$dmg_path"

    # 清除 Gatekeeper 隔离属性
    xattr -dr com.apple.quarantine "$APP_PATH" 2>/dev/null || true

    log_success "Orca 安装完成: $APP_PATH"

    ensure_gh_ready
    ensure_orca_cli

    # 使用指南
    cat <<GUIDE >&2
${BLUE}────────────────────────────────────────────────────────────${NC}
  Orca 上手指南
${BLUE}────────────────────────────────────────────────────────────${NC}
  用你自己的 Claude Code / Codex / Cursor CLI 等订阅驱动多个 Agent，
  每个任务一个独立 git worktree，并行开发、逐行审 diff、应用内提交。

  1. Add Repo      侧栏添加本地仓库，默认分支作为 base ref
  2. 点 +           建 worktree（输入任务名），启动器里选 Agent
  3. 多路竞速       重复建多个 worktree，贴同一 prompt 对比结果
  4. Cmd-K          快速跳转工作区/标签；侧栏灯看 Agent 状态
  5. Review & Ship  diff 行内批注反馈，选定后 commit & push

  分屏：拖标签到边缘；Design Mode：点浏览器元素发给 Agent
  终端/Agent 自动化：orca CLI 已注册，如 orca status / orca worktree ls
  文档: https://orca.dev/docs/first-session
${BLUE}────────────────────────────────────────────────────────────${NC}
GUIDE

    if ! $ASSUME_YES; then
        local open_now
        read -r -p "现在打开 Orca? [Y/n] " open_now
        [[ "$open_now" =~ ^[Nn]$ ]] || open "$APP_PATH" 2>/dev/null || true
    fi
}

# ---------- 主流程 ----------
case "$ACTION" in
    check)     cmd_check ;;
    uninstall) cmd_uninstall ;;
    install)   cmd_install ;;
esac
