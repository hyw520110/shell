#!/usr/bin/env bash
# CyberStrike 本地安装与生命周期管理封装（二进制分发版）。
#
# 设计边界：
#   - 仅支持 macOS/Linux 的本地部署；上游发布预编译二进制（Go 单文件）。
#   - 从 GitHub Releases 下载对应平台二进制，不本地构建、不建 venv。
#   - 不自动启用 C2、WebShell、外部 MCP 或远程暴露。
#   - 二进制与版本记录保存在用户目录，不写入当前仓库之外的临时目录。
#   - 安装包默认下载到用户下载目录，安装成功后自动删除。

set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
while [ -L "$SCRIPT_PATH" ]; do
  SCRIPT_PATH="$(readlink "$SCRIPT_PATH")"
done
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"

CYBERSTRIKE_REPOSITORY="${CYBERSTRIKE_REPOSITORY:-https://github.com/CyberStrikeus/CyberStrike}"
CYBERSTRIKE_VERSION="${CYBERSTRIKE_VERSION:-}"   # 指定版本（可带 v 前缀）；空 = releases/latest
CYBERSTRIKE_ROOT="${CYBERSTRIKE_ROOT:-${HOME}/.local/share/cyberstrike-ai}"
CYBERSTRIKE_BINARY="${CYBERSTRIKE_BINARY:-$CYBERSTRIKE_ROOT/bin/cyberstrike}"
CYBERSTRIKE_DOWNLOAD_DIR="${CYBERSTRIKE_DOWNLOAD_DIR:-${HOME}/Downloads}"
CYBERSTRIKE_PID_FILE="${CYBERSTRIKE_PID_FILE:-$CYBERSTRIKE_ROOT/cyberstrike.pid}"
CYBERSTRIKE_STOP_TIMEOUT="${CYBERSTRIKE_STOP_TIMEOUT:-10}"
# 漏洞挖掘工作仓库；start 时自动切换到该目录，可用环境变量或 start <路径> 覆盖
CYBERSTRIKE_WORKDIR="${CYBERSTRIKE_WORKDIR:-${HOME}/workspace/security}"
MARKER="$CYBERSTRIKE_ROOT/.managed-by-shell"
VERSION_FILE="$CYBERSTRIKE_ROOT/.managed-version"

# 统一日志格式：[INFO|WARN|ERROR] 消息；外部工具输出也归一化到该格式
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
log() { printf '[INFO] %s\n' "$*"; }
ok() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
has() { command -v "$1" >/dev/null 2>&1; }

# 归一化 adl / curl / unzip 等外部命令输出，统一为 [INFO]/[WARN]/[ERROR]
normalize_output() {
  awk '
    function emit(level, msg) {
      if (level == "WARN") { printf "[WARN] %s\n", msg > "/dev/stderr"; fflush("/dev/stderr") }
      else if (level == "ERROR") { printf "[ERROR] %s\n", msg > "/dev/stderr"; fflush("/dev/stderr") }
      else { printf "[INFO] %s\n", msg; fflush() }
    }
    function handle(line) {
      gsub(/\033\[[0-9;]*m/, "", line)
      if (line ~ /^[[:space:]]*\[(INFO|OK|DEBUG)\][[:space:]]*/) {
        sub(/^[[:space:]]*\[(INFO|OK|DEBUG)\][[:space:]]*/, "", line)
        emit("INFO", line)
      } else if (line ~ /^[[:space:]]*\[WARN(ING)?\][[:space:]]*/) {
        sub(/^[[:space:]]*\[WARN(ING)?\][[:space:]]*/, "", line)
        emit("WARN", line)
      } else if (line ~ /^[[:space:]]*\[ERROR\][[:space:]]*/) {
        sub(/^[[:space:]]*\[ERROR\][[:space:]]*/, "", line)
        emit("ERROR", line)
      } else if (line != "") {
        emit("INFO", line)
      }
    }
    {
      line = $0
      gsub(/\r/, "\n", line)
      n = split(line, parts, "\n")
      for (i = 1; i <= n; i++) handle(parts[i])
    }
  '
}

show_help() {
  cat <<EOF
CyberStrike 本地安装与生命周期管理（二进制分发）

用法：$(basename "$0") <命令>

命令：
  install              下载预编译二进制并安装到用户目录（已安装则跳过；--force 强制重装）
                       同时调用 envs 将 bin 目录加入 PATH、写入 CYBERSTRIKE_WORKDIR
  update               备份记录后重新下载最新二进制
  start [工作目录]      自动批量停止冲突实例，切换到工作目录后前台启动 CyberStrike TUI
                       不传目录时使用 CYBERSTRIKE_WORKDIR（默认 ~/workspace/security）
  stop                 批量停止全部 CyberStrike 实例（含其它方式启动的）
  restart [工作目录]    重启
  status               查看安装、版本和进程状态
  env                  调用 envs 配置 PATH 与 CYBERSTRIKE_WORKDIR（幂等）
  link                 重建命令软链（~/.local/bin/cyberstrike-ai.sh 与二进制目录下的 csk）
  mcp list             查看内置 MCP 启用状态（只读，不启动 server）
  mcp install <目标>   持久安装 MCP 包并启用（推荐，绕过 npx -y 首次启动超时）
  mcp enable <目标>    启用 MCP；目标可为 core（推荐组）、all 或空格分隔的名称
  mcp disable <目标>   禁用 MCP；目标可为 all 或空格分隔的名称
  uninstall --yes      删除本脚本创建的用户目录

任意路径启动：
  csk                  等价于 start（自动批量停冲突实例并切到 CYBERSTRIKE_WORKDIR）
  csk <工作目录>        指定工作目录启动；csk stop/status 等仍可用子命令
  cyberstrike          原生二进制 TUI，工作目录为当前目录（不带冲突实例清理）

环境变量：
  CYBERSTRIKE_REPOSITORY  GitHub 仓库，默认 CyberStrikeus/CyberStrike
  CYBERSTRIKE_VERSION    指定安装版本（如 2.0.0 或 v2.0.0）；空 = 最新稳定版
  CYBERSTRIKE_ROOT         安装根目录，默认 ~/.local/share/cyberstrike-ai
  CYBERSTRIKE_BINARY       二进制路径，默认 $CYBERSTRIKE_ROOT/bin/cyberstrike
  CYBERSTRIKE_DOWNLOAD_DIR 安装包下载目录，默认 ~/Downloads（安装成功后自动删除）
  CYBERSTRIKE_WORKDIR      启动工作目录，默认 ~/workspace/security
  CYBERSTRIKE_MCP_CONFIG   MCP 配置文件，默认 $CYBERSTRIKE_WORKDIR/cyberstrike.json（项目级）
  CYBERSTRIKE_MCP_HOME     MCP 包持久安装目录，默认 $CYBERSTRIKE_ROOT/mcp
  CYBERSTRIKE_STOP_TIMEOUT 批量停止时等待优雅退出的总秒数，默认 10（超时后一次强制终止进程树）

MCP 默认全部禁用（上游安全默认：npx -y 会下载并运行外部包）。
推荐按需启用 core 组：cve / osint / dns-security / github-security / supply-chain；
cloud-audit 为占位包，darknet/satellite/steganography/mcp-scanner 与漏洞挖掘弱相关。

安全默认：不自动配置 API Key，不启用 C2/WebShell/外部 MCP，
不进行远程扫描或自动提交；仅本地使用。
EOF
}

require_platform() {
  case "$(uname -s 2>/dev/null)" in
    Darwin|Linux) ;;
    *) die "不支持的操作系统：$(uname -s 2>/dev/null)" ;;
  esac
}

require_commands() {
  local missing=() command_name
  for command_name in "$@"; do
    has "$command_name" || missing+=("$command_name")
  done
  [ "${#missing[@]}" -eq 0 ] || die "缺少依赖：${missing[*]}"
}

validate_root_path() {
  case "$CYBERSTRIKE_ROOT" in
    ''|/|.|..|"$HOME"|"$HOME/")
      die "拒绝使用过宽的安装目录：$CYBERSTRIKE_ROOT"
      ;;
  esac
}

# 平台目标：os-arch（无 AVX2 的旧 CPU 加 -baseline 后缀）
detect_target() {
  require_commands curl unzip
  local raw_os os arch combo
  raw_os=$(uname -s)
  os=$(printf '%s' "$raw_os" | tr '[:upper:]' '[:lower:]')
  case "$raw_os" in
    Darwin*) os="darwin" ;;
    Linux*) os="linux" ;;
    *) die "不支持的操作系统：$raw_os" ;;
  esac
  arch=$(uname -m)
  case "$arch" in
    x86_64) arch="x64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) die "不支持的架构：$arch" ;;
  esac
  combo="$os-$arch"
  case "$combo" in
    linux-x64|linux-arm64|darwin-x64|darwin-arm64) ;;
    *) die "不支持的 OS/Arch：$combo" ;;
  esac
  # 官方安装器同样逻辑：无 AVX2 时下载 -baseline 构建
  if [ "$arch" = "x64" ]; then
    local avx2="0"
    if [ "$os" = "darwin" ]; then
      avx2=$(sysctl -n hw.optional.avx2_0 2>/dev/null || echo 0)
    fi
    [ "$avx2" != "1" ] && combo="$combo-baseline"
  fi
  printf '%s' "$combo"
}

# 版本号解析：指定优先，否则 releases/latest
resolve_version() {
  local requested="${CYBERSTRIKE_VERSION#v}"
  if [ -n "$requested" ]; then
    printf '%s' "$requested"
    return 0
  fi
  local tag
  tag=$(curl -fsS --max-time 30 "https://api.github.com/repos/${CYBERSTRIKE_REPOSITORY#https://github.com/}/releases/latest" \
    | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p')
  [ -n "$tag" ] || die "无法获取最新版本，请检查网络或用 CYBERSTRIKE_VERSION 指定"
  printf '%s' "$tag"
}

# 下载预编译二进制：releases zip → 下载到用户下载目录 → 解压到 bin/ → 清理安装包
download_binary() {
  local target version filename url archive tmpdir
  target=$(detect_target)
  version=$(resolve_version)
  filename="cyberstrike-${target}.zip"
  url="${CYBERSTRIKE_REPOSITORY}/releases/download/v${version}/${filename}"
  log "下载 CyberStrike v${version}（${target}）"
  mkdir -p "$CYBERSTRIKE_DOWNLOAD_DIR" || die "无法创建下载目录：$CYBERSTRIKE_DOWNLOAD_DIR"
  archive="$CYBERSTRIKE_DOWNLOAD_DIR/$filename"
  # 已有完整旧包时先移除；保留 .aria2 控制文件以便失败后断点续传
  if [ -e "$archive" ] && [ ! -e "$archive.aria2" ]; then
    rm -f -- "$archive"
  fi
  tmpdir=$(mktemp -d)
  # 与 ai/trae/trae.sh 一致：adl 可用时优先走下载加速，否则回退 curl
  if has adl && adl --help >/dev/null 2>&1; then
    log "使用 adl 加速下载"
    local -a adl_env=(NO_COLOR=1 ADL_COLOR=never)
    local proxy
    proxy="${ADL_PROXY:-${HTTPS_PROXY:-${https_proxy:-${HTTP_PROXY:-${http_proxy:-${ALL_PROXY:-${all_proxy:-}}}}}}}"
    # 本地代理可用时直接走代理，不加 GitHub 镜像、不测速；否则交回 adl 自动择优
    if [ -n "$proxy" ] && curl -fsSI --max-time 5 --proxy "$proxy" https://github.com/favicon.ico >/dev/null 2>&1; then
      log "本地代理可用，直接使用代理下载（不添加镜像）：$proxy"
      adl_env+=(ADL_AUTO_MIRROR=0 ADL_PROXY="$proxy" ADL_PROXY_MODE=proxy ADL_PROXY_SPEED_TEST=0)
    fi
    if ! env "${adl_env[@]}" adl "$url" "$CYBERSTRIKE_DOWNLOAD_DIR" "$filename" 2>&1 | normalize_output; then
      rm -rf -- "$tmpdir"
      die "下载失败：${url}（安装包已保留在 $CYBERSTRIKE_DOWNLOAD_DIR 以便续传）"
    fi
  else
    warn "未找到 adl，使用 curl 下载"
    if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 600 -o "$archive" "$url" 2>&1 | normalize_output; then
      rm -rf -- "$tmpdir"
      die "下载失败：$url"
    fi
  fi
  if [ ! -s "$archive" ]; then
    rm -rf -- "$tmpdir"
    die "下载文件为空：$url"
  fi
  if ! unzip -q "$archive" -d "$tmpdir" 2>&1 | normalize_output; then
    rm -rf -- "$tmpdir"
    die "解压失败：$filename"
  fi
  mkdir -p "$(dirname "$CYBERSTRIKE_BINARY")"
  # 官方包内层为 cyberstrike-<target>/cyberstrike；兼容直接平铺两种布局
  local inner_bin="$tmpdir/cyberstrike-${target}/cyberstrike"
  if [ -x "$inner_bin" ]; then
    cp "$inner_bin" "$CYBERSTRIKE_BINARY"
  elif [ -x "$tmpdir/cyberstrike" ]; then
    cp "$tmpdir/cyberstrike" "$CYBERSTRIKE_BINARY"
  else
    rm -rf -- "$tmpdir"
    die "包内未找到 cyberstrike 可执行文件"
  fi
  chmod 0755 "$CYBERSTRIKE_BINARY"
  printf '%s\n' "$version" > "$VERSION_FILE"
  chmod 600 "$VERSION_FILE"
  rm -rf -- "$tmpdir"
  rm -f -- "$archive" "$archive.aria2"
  ok "已安装 CyberStrike v${version} → $CYBERSTRIKE_BINARY"
  ok "已清理安装包：$archive"
}

ensure_root_safe() {
  validate_root_path
  if [ -e "$CYBERSTRIKE_ROOT" ] && [ ! -f "$MARKER" ]; then
    die "目标目录已存在但没有本脚本管理标记，拒绝覆盖：$CYBERSTRIKE_ROOT"
  fi
  mkdir -p "$CYBERSTRIKE_ROOT"
}

# 命令软链：~/.local/bin 下放完整功能入口；二进制目录（由自动发现得出）放 csk 启动器
COMMAND_LINK="${HOME}/.local/bin/cyberstrike-ai.sh"
LAUNCHER_NAME="csk"

# CyberStrike 内置 MCP（上游默认全部 disabled，均为 npx -y 远程包）
# core = 漏洞挖掘推荐组；all = 全部内置项。名称须与上游配置键一致。
MCP_ALL=(github-security cve osint cloud-audit darknet dns-security supply-chain mcp-scanner steganography satellite)
MCP_CORE=(cve osint dns-security github-security supply-chain)
# npx -y 每次解析 registry，首次启动常超过上游 30s MCP 握手超时；改为持久安装 + 直接 node 入口
MCP_HOME="${CYBERSTRIKE_MCP_HOME:-$CYBERSTRIKE_ROOT/mcp}"

# 配置键 → npm 包名（与上游内置 command 一致）
mcp_pkg_name() {
  case "$1" in
    github-security) printf 'github-security-mcp' ;;
    cve) printf 'cve-mcp' ;;
    osint) printf 'osint-mcp-server' ;;
    cloud-audit) printf 'cloud-audit-mcp' ;;
    darknet) printf 'darknet-mcp-server' ;;
    dns-security) printf 'dns-security-mcp' ;;
    supply-chain) printf 'supply-chain-mcp-server' ;;
    mcp-scanner) printf 'mcp-security-scanner' ;;
    steganography) printf 'steganography-mcp' ;;
    satellite) printf 'satellite-mcp' ;;
    *) return 1 ;;
  esac
}

script_abs_path() { printf '%s' "$SCRIPT_DIR/$(basename "$SCRIPT_PATH")"; }

# 复用 find_cyberstrike_binary 的自动发现结果定位二进制目录，不硬编码安装路径
launcher_link_path() {
  local binary
  binary="$(find_cyberstrike_binary || true)"
  [ -n "$binary" ] || return 1
  printf '%s' "$(dirname "$binary")/$LAUNCHER_NAME"
}

# csk 启动器：指向本脚本，任意路径执行 csk 即等价于 start（含工作目录切换与冲突实例清理）
install_launcher_link() {
  local link script_abs current
  link="$(launcher_link_path)" || {
    warn "未定位到 CyberStrike 二进制目录，跳过创建 ${LAUNCHER_NAME} 启动器"
    return 0
  }
  script_abs="$(script_abs_path)"
  if [ -L "$link" ]; then
    current="$(readlink "$link")"
    [ "$current" = "$script_abs" ] && return 0
    # 兼容早期指向原生二进制的 csk 别名，替换为启动器
    if [ "$current" = "cyberstrike" ] || [ "$current" = "$(dirname "$link")/cyberstrike" ]; then
      rm -f -- "$link"
    else
      warn "跳过创建 ${LAUNCHER_NAME} 启动器：${link} 已指向 ${current}"
      return 0
    fi
  elif [ -e "$link" ]; then
    warn "跳过创建 ${LAUNCHER_NAME} 启动器：${link} 已存在且不是软链接"
    return 0
  fi
  ln -s "$script_abs" "$link" 2>/dev/null && \
    ok "已创建 ${LAUNCHER_NAME} 启动器：${link} → ${script_abs}（任意路径执行 ${LAUNCHER_NAME} 即启动）" || \
    warn "无法创建 ${LAUNCHER_NAME} 启动器：${link}"
  return 0
}

install_command_link() {
  local script_abs
  script_abs="$(script_abs_path)"
  [ -f "$script_abs" ] || return 0
  if [ -L "$COMMAND_LINK" ]; then
    [ "$(readlink "$COMMAND_LINK")" = "$script_abs" ] || \
      warn "跳过创建命令链接：$COMMAND_LINK 已指向 $(readlink "$COMMAND_LINK")"
  elif [ -e "$COMMAND_LINK" ]; then
    warn "跳过创建命令链接：$COMMAND_LINK 已存在且不是软链接"
  elif ! mkdir -p "$(dirname "$COMMAND_LINK")" 2>/dev/null; then
    warn "无法创建 $(dirname "$COMMAND_LINK")，请改用绝对路径启动"
  else
    ln -s "$script_abs" "$COMMAND_LINK" 2>/dev/null && ok "已创建命令链接：$COMMAND_LINK" || \
      warn "无法创建命令链接 ${COMMAND_LINK}，请改用绝对路径启动"
  fi
  install_launcher_link
  return 0
}

# 调用 envs 幂等配置 PATH 与默认工作目录，使任意路径下都能使用 cyberstrike
configure_envs() {
  if ! has envs; then
    warn '未找到 envs，跳过 PATH / CYBERSTRIKE_WORKDIR 配置'
    return 0
  fi
  local rc="" bin_dir output pair workdir_value
  case "$(basename "${SHELL:-}")" in
    bash) rc="${HOME}/.bashrc" ;;
    *) rc="${HOME}/.zshrc" ;;
  esac
  [ -f "$rc" ] || rc=""
  bin_dir="$(dirname "$CYBERSTRIKE_BINARY")"
  # 默认工作目录写成 $HOME 形式，避免把当前机器的主目录固化进 shell 配置；
  # 用户显式指定 CYBERSTRIKE_WORKDIR 时仍按原值写入。
  workdir_value="$CYBERSTRIKE_WORKDIR"
  [ "$workdir_value" = "${HOME}/workspace/security" ] && workdir_value='${HOME}/workspace/security'
  for pair in "PATH=${bin_dir}" "CYBERSTRIKE_WORKDIR=${workdir_value}"; do
    if [ -n "$rc" ]; then
      output="$(envs add "$pair" "$rc" 2>&1)" || { warn "envs 配置失败（${pair}）：${output}"; continue; }
    else
      output="$(envs add "$pair" 2>&1)" || { warn "envs 配置失败（${pair}）：${output}"; continue; }
    fi
    printf '%s\n' "$output" | normalize_output
  done
  return 0
}

backup_state() {
  local stamp backup
  stamp="$(date +%Y%m%d-%H%M%S)"
  backup="$CYBERSTRIKE_ROOT/backups/$stamp"
  mkdir -p "$backup"
  [ -f "$VERSION_FILE" ] && cp "$VERSION_FILE" "$backup/version"
  log "已备份版本记录：$backup"
}

cmd_install() {
  require_platform
  local force=false
  [ "${1:-}" = "--force" ] && force=true
  # 已安装且二进制可用时直接跳过下载，避免重复安装；更新请用 update，重装用 install --force
  if [ "$force" != true ] && [ -f "$MARKER" ] && [ -x "$CYBERSTRIKE_BINARY" ]; then
    local installed_version
    installed_version="$(cat "$VERSION_FILE" 2>/dev/null || echo 未知)"
    ok "CyberStrike 已安装（v${installed_version}），跳过重复下载；安装目录：${CYBERSTRIKE_ROOT}；二进制：${CYBERSTRIKE_BINARY}；如需更新请执行：$(basename "$0") update"
    install_command_link
    configure_envs
    return 0
  fi
  ensure_root_safe
  download_binary
  printf 'managed-by-shell\n' > "$MARKER"
  chmod 600 "$MARKER"
  install_command_link
  configure_envs
  ok "安装完成：$CYBERSTRIKE_ROOT"
  local launcher
  launcher="$(launcher_link_path || true)"
  if [ -L "$launcher" ]; then
    log "启动命令：${LAUNCHER_NAME}（任意路径可执行，默认工作目录：${CYBERSTRIKE_WORKDIR}）；也可直接执行 cyberstrike 使用原生 TUI"
  else
    log "启动命令：$(basename "$0") start（默认工作目录：${CYBERSTRIKE_WORKDIR}）"
  fi
}

cmd_update() {
  require_platform
  [ -f "$MARKER" ] || die "尚未安装，请先执行：$(basename "$0") install"
  backup_state
  download_binary
  ok "更新完成；C2、WebShell 和外部 MCP 保持不自动启用。"
}

read_pid() {
  [ -s "$CYBERSTRIKE_PID_FILE" ] || return 1
  tr -d '[:space:]' < "$CYBERSTRIKE_PID_FILE"
}

pid_running() {
  local pid="$1" stat
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  stat="$(ps -o stat= -p "$pid" 2>/dev/null || true)"
  case "$stat" in Z*) return 1 ;; esac
  return 0
}

# CyberStrike 自身日志目录（TUI 的运行日志写在这里，而非 stdout/stderr）
app_log_dir() {
  local data_dir="${HOME}/.local/share/cyberstrike"
  [ -d "$data_dir/log" ] && printf '%s' "$data_dir/log"
}

latest_app_log() {
  local dir
  dir="$(app_log_dir)" || return 1
  ls -t "$dir"/*.log 2>/dev/null | head -1
}

# 自动查找 cyberstrike 可执行文件：显式变量 → PATH → 常见安装位置
find_cyberstrike_binary() {
  local c
  if [ -n "$CYBERSTRIKE_BINARY" ] && [ -x "$CYBERSTRIKE_BINARY" ]; then
    printf '%s' "$CYBERSTRIKE_BINARY"; return 0
  fi
  if c=$(command -v cyberstrike 2>/dev/null) && [ -x "$c" ]; then
    printf '%s' "$c"; return 0
  fi
  for c in "$HOME/.local/share/cyberstrike-ai/bin/cyberstrike" "$HOME/.local/bin/cyberstrike"; do
    if [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  return 1
}

_file_id() {
  stat -f '%d:%i' "$1" 2>/dev/null || stat -c '%d:%i' "$1" 2>/dev/null
}

_CS_BINARY=""

# 按 inode 精确判断 PID 是否为目标 cyberstrike 二进制，避免误杀其它进程
_is_cyberstrike_pid() {
  local p="$1" exe target_id
  [ -n "$_CS_BINARY" ] || return 1
  has lsof || return 1
  exe=$(lsof -p "$p" -a -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
  [ -n "$exe" ] || return 1
  target_id=$(_file_id "$_CS_BINARY")
  [ -n "$target_id" ] && [ "$(_file_id "$exe")" = "$target_id" ]
}

# 自动发现所有运行中的 cyberstrike 实例：PID 文件 + 4096 监听 + 进程名筛选
find_cyberstrike_instances() {
  local p ids="" base
  base="$(basename "$_CS_BINARY")"
  if p="$(read_pid 2>/dev/null || true)" && pid_running "$p" && _is_cyberstrike_pid "$p"; then
    ids="$ids $p"
  fi
  if has lsof; then
    for p in $(lsof -nP -iTCP:4096 -sTCP:LISTEN -t 2>/dev/null || true); do
      _is_cyberstrike_pid "$p" && ids="$ids $p"
    done
  fi
  for p in $(pgrep -f "(^|/)${base}( |$)" 2>/dev/null || true); do
    _is_cyberstrike_pid "$p" && ids="$ids $p"
  done
  # 用 awk 而非 grep：空结果时返回 0，避免 set -euo pipefail 下静默退出；去掉末尾空格避免 PID 列表出现多余分隔符
  printf '%s' "$ids" | tr ' ' '\n' | awk '/^[0-9]+$/ { print }' | sort -nu | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

# 递归收集某个进程的所有后代 PID（只针对本脚本启动的进程树，不碰其它进程）
DESCENDANT_PIDS=""
collect_descendants() {
  local parent="$1" child
  for child in $(pgrep -P "$parent" 2>/dev/null || true); do
    DESCENDANT_PIDS="$DESCENDANT_PIDS $child"
    collect_descendants "$child"
  done
}

signal_tree() {
  local sig="$1" root_pid="$2" child
  DESCENDANT_PIDS=""
  collect_descendants "$root_pid"
  for child in $DESCENDANT_PIDS; do
    kill "-$sig" "$child" 2>/dev/null || true
  done
  kill "-$sig" "$root_pid" 2>/dev/null || true
}

# 批量停止所有实例：一次 TERM + 一个共享等待窗口 + 一次 KILL，不再逐个等待
# 结果通过全局变量 STOP_FOUND / STOP_REMAINING 返回
STOP_FOUND=false
STOP_REMAINING=""
stop_instances_batch() {
  local p pid candidates="" unique="" alive="" i next timeout="$CYBERSTRIKE_STOP_TIMEOUT"
  STOP_FOUND=false
  STOP_REMAINING=""
  pid="$(read_pid 2>/dev/null || true)"
  [ -n "$pid" ] && candidates="$candidates $pid"
  for p in $(find_cyberstrike_instances); do
    candidates="$candidates $p"
  done
  for p in $candidates; do
    case " $unique " in *" $p "*) continue ;; esac
    pid_running "$p" || continue
    unique="$unique $p"
  done
  unique="${unique# }"
  [ -n "$unique" ] || { rm -f "$CYBERSTRIKE_PID_FILE"; return 0; }

  STOP_FOUND=true
  log "批量停止 CyberStrike（PID ${unique// /, }）..."
  for p in $unique; do signal_tree TERM "$p"; done

  alive="$unique"
  for ((i=1; i<=timeout; i++)); do
    next=""
    for p in $alive; do pid_running "$p" && next="$next $p"; done
    alive="${next# }"
    [ -n "$alive" ] || break
    sleep 1
  done
  if [ -n "$alive" ]; then
    warn "部分进程未在 ${timeout} 秒内退出，强制终止进程树（PID ${alive// /, }）..."
    for p in $alive; do signal_tree KILL "$p"; done
    for i in 1 2 3; do
      next=""
      for p in $alive; do pid_running "$p" && next="$next $p"; done
      alive="${next# }"
      [ -n "$alive" ] || break
      sleep 1
    done
  fi
  rm -f "$CYBERSTRIKE_PID_FILE"
  STOP_REMAINING="$alive"
  [ -z "$alive" ]
}

cmd_start() {
  local binary caller_cwd workdir running
  caller_cwd="$PWD"
  binary="$(find_cyberstrike_binary)" || die "未找到可执行文件，请先执行：$(basename "$0") install"
  _CS_BINARY="$binary"
  # 自动查找并批量停止已有实例，避免 4096 端口冲突和多个实例并存
  running="$(find_cyberstrike_instances)"
  if [ -n "${running// /}" ]; then
    log "发现已运行的 CyberStrike 实例（PID ${running// /, }），批量停止以避免端口冲突..."
    stop_instances_batch || die "无法停止已有实例（PID ${STOP_REMAINING}），请手工处理"
  fi
  rm -f "$CYBERSTRIKE_PID_FILE"
  # 任意路径可执行；start [工作目录] 支持显式指定，其余参数透传给二进制
  workdir="${CYBERSTRIKE_WORKDIR}"
  if [ $# -gt 0 ] && [ -d "$1" ]; then
    workdir="$1"
    shift
  fi
  if [ -n "$workdir" ] && [ -d "$workdir" ]; then
    workdir="$(CDPATH= cd -P -- "$workdir" && pwd)"
  else
    warn "工作目录不存在（${workdir:-空}），改用当前目录：${caller_cwd}"
    workdir="$caller_cwd"
  fi
  cd -- "$workdir" || die "无法切换到工作目录：$workdir"
  local app_log
  app_log="$(latest_app_log || true)"
  log "前台启动 CyberStrike：${binary}（工作目录：${workdir}）"
  [ -n "$app_log" ] && log "程序日志：${app_log}"
  log "TUI 交互模式，按 Ctrl-C 或输入 /quit 退出"
  printf '%s\n' "$$" > "$CYBERSTRIKE_PID_FILE"
  # exec 让二进制完全接管 stdin/stdout/stderr，保证 TUI 键盘输入可用
  exec "$binary" "$@"
}

cmd_stop() {
  local binary
  binary="$(find_cyberstrike_binary || true)"
  [ -n "$binary" ] && _CS_BINARY="$binary"
  if stop_instances_batch; then
    [ "$STOP_FOUND" = true ] || log 'CyberStrike 未运行。'
    return 0
  fi
  warn "仍无法终止 PID ${STOP_REMAINING}，请手工检查：kill -9 ${STOP_REMAINING}"
  return 1
}

cmd_status() {
  local binary
  binary="$(find_cyberstrike_binary || true)"
  printf '安装目录：%s\n' "$CYBERSTRIKE_ROOT"
  if [ -f "$MARKER" ]; then
    printf '安装状态：已安装\n版本：%s\n' "$(cat "$VERSION_FILE" 2>/dev/null || echo 未知)"
  else
    printf '安装状态：未安装\n'
    return 0
  fi
  [ -n "$binary" ] && printf '二进制：%s\n' "$binary"
  printf '工作目录：%s\n' "$CYBERSTRIKE_WORKDIR"
  local pid running=""
  pid="$(read_pid || true)"
  if [ -n "$binary" ]; then
    _CS_BINARY="$binary"
    running="$(find_cyberstrike_instances)"
  elif pid_running "$pid"; then
    running="$pid"
  fi
  if [ -n "${running// /}" ]; then
    printf '进程状态：运行中（PID %s）\n' "${running// /, }"
  else
    printf '进程状态：未运行\n'
  fi
  if ! pid_running "$pid"; then rm -f "$CYBERSTRIKE_PID_FILE"; fi
}

cmd_uninstall() {
  [ "${1:-}" = "--yes" ] || die '卸载需要显式提供 --yes'
  validate_root_path
  [ -f "$MARKER" ] || die "未找到本脚本管理标记，拒绝删除：$CYBERSTRIKE_ROOT"
  cmd_stop || true
  local launcher
  launcher="$(launcher_link_path || true)"
  if [ -n "$launcher" ] && [ -L "$launcher" ] && [ "$(readlink "$launcher")" = "$(script_abs_path)" ]; then
    rm -f -- "$launcher"
  fi
  rm -rf -- "$CYBERSTRIKE_ROOT"
  if [ -L "$COMMAND_LINK" ] && [ "$(readlink "$COMMAND_LINK")" = "$(script_abs_path)" ]; then
    rm -f -- "$COMMAND_LINK"
  fi
  ok "已删除 CyberStrike 用户目录：$CYBERSTRIKE_ROOT"
}

# ── MCP 开关 ──────────────────────────────────────────────────────────────
# 上游默认全部 disabled；配置深合并只需写 mcp.<name>.enabled，type/command 从内置默认继承。
mcp_config_path() {
  printf '%s' "${CYBERSTRIKE_MCP_CONFIG:-${CYBERSTRIKE_WORKDIR}/cyberstrike.json}"
}

# 只读展示：合并全局与项目配置后列出每个内置 MCP 的状态，不启动 server
_mcp_show() {
  MCP_CONFIG="$(mcp_config_path)" MCP_ALL="${MCP_ALL[*]}" MCP_HOME="$MCP_HOME" python3 <<'PY'
import json, os, pathlib
pkg = {
    "github-security": "github-security-mcp", "cve": "cve-mcp",
    "osint": "osint-mcp-server", "cloud-audit": "cloud-audit-mcp",
    "darknet": "darknet-mcp-server", "dns-security": "dns-security-mcp",
    "supply-chain": "supply-chain-mcp-server", "mcp-scanner": "mcp-security-scanner",
    "steganography": "steganography-mcp", "satellite": "satellite-mcp",
}
conf = pathlib.Path(os.environ["MCP_CONFIG"])
global_conf = pathlib.Path.home() / ".config/cyberstrike/cyberstrike.json"
merged = {}
for p in (global_conf, conf):
    if p.is_file():
        try:
            d = json.loads(p.read_text(encoding="utf-8"))
        except Exception as e:
            print(f"[WARN] 忽略无法解析的配置 {p}: {e}")
            continue
        for name, v in (d.get("mcp") or {}).items():
            merged.setdefault(name, {}).update(v or {})
print(f"MCP 配置文件：{conf}")
print(f"全局配置：{global_conf}")
all_names = os.environ["MCP_ALL"].split()
on_count = 0
for name in all_names:
    on = bool(merged.get(name, {}).get("enabled", False))
    on_count += on
    source = "本地 node 入口（绕过 npx）" if merged.get(name, {}).get("command") else "npx -y " + pkg.get(name, "?")
    print(f"  [{'启用' if on else '禁用'}] {name:<18} {source}")
print(f"合计：{on_count}/{len(all_names)} 个启用（其余沿用上游默认 false）")
print(f"本地安装目录：{os.environ.get('MCP_HOME', '')}")
PY
}

# 幂等写入 enabled 字段，保留 $schema / provider 等其它配置；写前备份
_mcp_set() {
  local config="$1" value="$2"
  shift 2
  [ $# -gt 0 ] || die '用法：mcp enable|disable core|all|<名称...>'
  local names="$*"
  case "$names" in
    core) names="${MCP_CORE[*]}" ;;
    all) names="${MCP_ALL[*]}" ;;
  esac
  # 先校验名称再备份写入，避免无效操作也产生备份
  local n m valid
  for n in $names; do
    valid=false
    for m in "${MCP_ALL[@]}"; do
      [ "$n" = "$m" ] && { valid=true; break; }
    done
    [ "$valid" = true ] || die "未知 MCP：${n}；可选：${MCP_ALL[*]}"
  done
  local backup_dir="$CYBERSTRIKE_ROOT/backups" backup=""
  if [ -f "$config" ]; then
    mkdir -p "$backup_dir" 2>/dev/null || backup_dir="$(dirname "$config")"
    backup="$backup_dir/cyberstrike-json-$(date +%Y%m%d-%H%M%S)"
    cp "$config" "$backup" 2>/dev/null && log "已备份配置：${backup}" || backup=""
  fi
  MCP_CONFIG="$config" MCP_VALUE="$value" MCP_NAMES="$names" MCP_ALL="${MCP_ALL[*]}" \
  MCP_HOME="$MCP_HOME" MCP_NODE="$(command -v node 2>/dev/null || printf node)" python3 <<'PY'
import json, os, pathlib, stat, sys
conf = pathlib.Path(os.environ["MCP_CONFIG"])
valid = os.environ["MCP_ALL"].split()
names = os.environ["MCP_NAMES"].split()
unknown = [n for n in names if n not in valid]
if unknown:
    sys.exit("[ERROR] 未知 MCP：" + ", ".join(unknown) + "；可选：" + " ".join(valid))
value = os.environ["MCP_VALUE"] == "true"
data = {"$schema": "https://cyberstrike.io/config.json"}
if conf.is_file():
    data = json.loads(conf.read_text(encoding="utf-8"))
mcp = data.setdefault("mcp", {})
for n in names:
    entry = mcp.setdefault(n, {})
    if not isinstance(entry, dict):
        sys.exit(f"[ERROR] 配置中 mcp.{n} 不是对象，拒绝覆盖")
    entry["enabled"] = value
# 已持久安装的包直接写 command（node + 绝对入口），绕过 npx -y 的 registry 解析开销
home = pathlib.Path(os.environ["MCP_HOME"])
pkg = {
    "github-security": "github-security-mcp", "cve": "cve-mcp",
    "osint": "osint-mcp-server", "cloud-audit": "cloud-audit-mcp",
    "darknet": "darknet-mcp-server", "dns-security": "dns-security-mcp",
    "supply-chain": "supply-chain-mcp-server", "mcp-scanner": "mcp-security-scanner",
    "steganography": "steganography-mcp", "satellite": "satellite-mcp",
}
if value:
    for n in names:
        pj = home / "node_modules" / pkg[n] / "package.json"
        if pj.is_file():
            bins = list((json.loads(pj.read_text(encoding="utf-8")).get("bin") or {}).values())
            if bins:
                mcp[n]["command"] = [os.environ["MCP_NODE"], str((pj.parent / bins[0]).resolve())]
                # McpLocal schema 为 strict，type 为 discriminatedUnion 必填项
                mcp[n]["type"] = "local"
                print(f"[INFO] {n} 使用本地入口：{mcp[n]['command'][1]}")
else:
    # 回到 {enabled: false} 的 strict 形式，否则残留 type/command 会校验失败
    for n in names:
        mcp.get(n, {}).pop("command", None)
        mcp.get(n, {}).pop("type", None)
conf.parent.mkdir(parents=True, exist_ok=True)
tmp = conf.with_name(conf.name + ".tmp")
tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
if conf.is_file():
    os.chmod(tmp, stat.S_IMODE(conf.stat().st_mode))
else:
    os.chmod(tmp, 0o644)
os.replace(tmp, conf)
print(f"[INFO] 已{'启用' if value else '禁用'} {len(names)} 个 MCP：{' '.join(names)}")
print(f"[INFO] 配置已保存：{conf}")
PY
}

# 持久安装 MCP 包并写入本地 command，避免 npx -y 首次解析 registry 超过 30s 握手超时
cmd_mcp_install() {
  local names="${*:-core}"
  case "$names" in
    core) names="${MCP_CORE[*]}" ;;
    all) names="${MCP_ALL[*]}" ;;
  esac
  local n m valid pkgs=()
  for n in $names; do
    valid=false
    for m in "${MCP_ALL[@]}"; do
      [ "$n" = "$m" ] && { valid=true; break; }
    done
    [ "$valid" = true ] || die "未知 MCP：${n}；可选：${MCP_ALL[*]}"
    pkgs+=("$(mcp_pkg_name "$n")")
  done
  require_commands npm node
  mkdir -p "$MCP_HOME" || die "无法创建 MCP 安装目录：$MCP_HOME"
  log "安装 MCP 包到 ${MCP_HOME}：${pkgs[*]}"
  if ! (cd "$MCP_HOME" && npm install --no-audit --no-fund --loglevel=error "${pkgs[@]}") 2>&1 | normalize_output; then
    die "npm 安装失败；可检查 registry 后重试"
  fi
  _mcp_set "$(mcp_config_path)" true $names
  ok "MCP 安装并启用完成；下次 csk 启动直接走本地入口"
}

cmd_mcp() {
  local action="${1:-list}"
  shift || true
  require_commands python3
  case "$action" in
    list|ls|status) _mcp_show ;;
    install|prepare) cmd_mcp_install "$@" ;;
    enable|on) _mcp_set "$(mcp_config_path)" true "$@" ;;
    disable|off) _mcp_set "$(mcp_config_path)" false "$@" ;;
    *) die "未知 mcp 操作：${action}；可用：list / install / enable / disable" ;;
  esac
}

# 常见缩写/漏字容错：star/sta -> start 等
normalize_command() {
  case "$1" in
    i|inst) printf 'install' ;;
    u|up) printf 'update' ;;
    sta|star) printf 'start' ;;
    stp) printf 'stop' ;;
    rst) printf 'restart' ;;
    stat) printf 'status' ;;
    un|uni) printf 'uninstall' ;;
    h) printf 'help' ;;
    envs) printf 'env' ;;
    *) printf '%s' "$1" ;;
  esac
}

_edit_distance() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    la = length(a); lb = length(b)
    for (i = 0; i <= la; i++) d[i, 0] = i
    for (j = 0; j <= lb; j++) d[0, j] = j
    for (i = 1; i <= la; i++)
      for (j = 1; j <= lb; j++) {
        c = (substr(a, i, 1) == substr(b, j, 1)) ? 0 : 1
        x = d[i-1, j] + 1; y = d[i, j-1] + 1; z = d[i-1, j-1] + c
        d[i, j] = (x < y ? x : y); d[i, j] = (d[i, j] < z ? d[i, j] : z)
      }
    print d[la, lb]
  }'
}

# 以 csk 启动器别名调用时，默认等价于 start；未知首参当作工作目录/透传参数
is_launcher_invocation() { [ "$(basename "$0")" = "$LAUNCHER_NAME" ]; }

is_known_command() {
  case "$(normalize_command "${1:-}")" in
    install|update|start|stop|restart|status|env|link|mcp|uninstall|help|-h|--help) return 0 ;;
    *) return 1 ;;
  esac
}

_suggest_command() {
  local input="$1" c best="" best_score=99 score
  for c in install update start stop restart status env link mcp uninstall help; do
    if (( ${#input} >= 2 )) && [[ "$c" == "$input"* || "$input" == "$c"* ]]; then
      printf '%s' "$c"
      return 0
    fi
    score=$(_edit_distance "$input" "$c")
    if (( score < best_score )); then best_score=$score; best=$c; fi
  done
  if (( best_score <= 2 )); then printf '%s' "$best"; return 0; fi
  return 1
}

main() {
  local command canonical suggestion
  if is_launcher_invocation && ! is_known_command "${1:-}"; then
    set -- start "$@"
  fi
  command="${1:-help}"
  shift || true
  canonical=$(normalize_command "$command")
  case "$canonical" in
    install) cmd_install "$@" ;;
    update) cmd_update "$@" ;;
    start) cmd_start "$@" ;;
    stop) cmd_stop "$@" ;;
    restart) cmd_stop || true; cmd_start "$@" ;;
    status) cmd_status "$@" ;;
    env) configure_envs ;;
    link) install_command_link ;;
    mcp) cmd_mcp "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    help|-h|--help) show_help ;;
    *)
      suggestion=$(_suggest_command "$command" || true)
      if [[ -n "$suggestion" ]]; then
        die "未知命令：${command}；你是否想输入：${suggestion}？运行 $(basename "$0") --help 查看帮助"
      fi
      die "未知命令：${command}；运行 $(basename "$0") --help 查看帮助"
      ;;
  esac
}

main "$@"
