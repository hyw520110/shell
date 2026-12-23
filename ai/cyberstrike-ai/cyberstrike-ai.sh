#!/usr/bin/env bash
# CyberStrike 本地安装与生命周期管理封装（二进制分发版）。
#
# 设计边界：
#   - 仅支持 macOS/Linux 的本地部署；上游发布预编译二进制（Go 单文件）。
#   - 从 GitHub Releases 下载对应平台二进制，不本地构建、不建 venv。
#   - 不自动启用 C2、WebShell、外部 MCP 或远程暴露。
#   - 二进制与版本记录保存在用户目录，不写入当前仓库之外的临时目录。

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
CYBERSTRIKE_LOG_DIR="${CYBERSTRIKE_LOG_DIR:-$CYBERSTRIKE_ROOT/logs}"
CYBERSTRIKE_PID_FILE="${CYBERSTRIKE_PID_FILE:-$CYBERSTRIKE_ROOT/cyberstrike.pid}"
MARKER="$CYBERSTRIKE_ROOT/.managed-by-shell"
VERSION_FILE="$CYBERSTRIKE_ROOT/.managed-version"

die() { printf '[cyberstrike][ERROR]  %s\n' "$*" >&2; exit 1; }
log() { printf '[cyberstrike] %s\n' "$*"; }
ok() { printf '[cyberstrike][INFO]  %s\n' "$*"; }
warn() { printf '[cyberstrike][WARN]  %s\n' "$*" >&2; }
has() { command -v "$1" >/dev/null 2>&1; }

show_help() {
  cat <<EOF
CyberStrike 本地安装与生命周期管理（二进制分发）

用法：$(basename "$0") <命令>

命令：
  install              下载预编译二进制并安装到用户目录
  update               备份记录后重新下载最新二进制
  start                启动 CyberStrike（TUI，交互终端体验最佳）
  stop                 停止本脚本启动的进程
  restart              重启
  status               查看安装、版本和进程状态
  uninstall --yes      删除本脚本创建的用户目录

环境变量：
  CYBERSTRIKE_REPOSITORY  GitHub 仓库，默认 CyberStrikeus/CyberStrike
  CYBERSTRIKE_VERSION    指定安装版本（如 2.0.0 或 v2.0.0）；空 = 最新稳定版
  CYBERSTRIKE_ROOT       安装根目录，默认 ~/.local/share/cyberstrike-ai
  CYBERSTRIKE_BINARY     二进制路径，默认 $CYBERSTRIKE_ROOT/bin/cyberstrike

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

# 下载预编译二进制：releases zip → 解压到 bin/
download_binary() {
  local target version filename url tmpdir
  target=$(detect_target)
  version=$(resolve_version)
  filename="cyberstrike-${target}.zip"
  url="${CYBERSTRIKE_REPOSITORY}/releases/download/v${version}/${filename}"
  log "下载 CyberStrike v${version}（${target}）"
  tmpdir=$(mktemp -d)
  # 与 ai/trae/trae.sh 一致：adl 可用时优先走下载加速，否则回退 curl
  if has adl && adl --help >/dev/null 2>&1; then
    log "使用 adl 加速下载"
    adl "$url" "$tmpdir" "$filename" || die "下载失败：$url"
  else
    warn "未找到 adl，使用 curl 下载"
    curl -fsSL --retry 3 --connect-timeout 10 --max-time 600 -o "$tmpdir/$filename" "$url" || die "下载失败：$url"
  fi
  [ -s "$tmpdir/$filename" ] || die "下载文件为空：$url"
  unzip -q "$tmpdir/$filename" -d "$tmpdir" || die "解压失败：$filename"
  mkdir -p "$(dirname "$CYBERSTRIKE_BINARY")"
  # 官方包内层为 cyberstrike-<target>/cyberstrike；兼容直接平铺两种布局
  local inner_bin="$tmpdir/cyberstrike-${target}/cyberstrike"
  if [ -x "$inner_bin" ]; then
    cp "$inner_bin" "$CYBERSTRIKE_BINARY"
  else
    cp "$tmpdir/cyberstrike" "$CYBERSTRIKE_BINARY" 2>/dev/null || die "包内未找到 cyberstrike 可执行文件"
  fi
  chmod 0755 "$CYBERSTRIKE_BINARY"
  rm -rf "$tmpdir"
  printf '%s\n' "$version" > "$VERSION_FILE"
  chmod 600 "$VERSION_FILE"
  ok "已安装 CyberStrike v${version} → $CYBERSTRIKE_BINARY"
}

ensure_root_safe() {
  validate_root_path
  if [ -e "$CYBERSTRIKE_ROOT" ] && [ ! -f "$MARKER" ]; then
    die "目标目录已存在但没有本脚本管理标记，拒绝覆盖：$CYBERSTRIKE_ROOT"
  fi
  mkdir -p "$CYBERSTRIKE_ROOT"
}

# 在 ~/.local/bin 创建命令软链，使提示中的 cyberstrike-ai.sh start 可直接执行
COMMAND_LINK="${HOME}/.local/bin/cyberstrike-ai.sh"
install_command_link() {
  local script_abs="$SCRIPT_DIR/cyberstrike-ai.sh"
  [ -f "$script_abs" ] || return 0
  if [ -L "$COMMAND_LINK" ]; then
    [ "$(readlink "$COMMAND_LINK")" = "$script_abs" ] && return 0
    warn "跳过创建命令链接：$COMMAND_LINK 已指向 $(readlink "$COMMAND_LINK")"
    return 0
  fi
  if [ -e "$COMMAND_LINK" ]; then
    warn "跳过创建命令链接：$COMMAND_LINK 已存在且不是软链接"
    return 0
  fi
  mkdir -p "$(dirname "$COMMAND_LINK")" 2>/dev/null || {
    warn "无法创建 $(dirname "$COMMAND_LINK")，请改用绝对路径启动"
    return 0
  }
  ln -s "$script_abs" "$COMMAND_LINK" 2>/dev/null && ok "已创建命令链接：$COMMAND_LINK" || \
    warn "无法创建命令链接 ${COMMAND_LINK}，请改用绝对路径启动"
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
  ensure_root_safe
  download_binary
  printf 'managed-by-shell\n' > "$MARKER"
  chmod 600 "$MARKER"
  install_command_link
  ok "安装完成：$CYBERSTRIKE_ROOT"
  local start_cmd
  if has cyberstrike-ai.sh; then
    start_cmd="cyberstrike-ai.sh start"
  else
    start_cmd="$SCRIPT_DIR/cyberstrike-ai.sh start（或把 $(dirname "$COMMAND_LINK") 加入 PATH 后使用 cyberstrike-ai.sh start）"
  fi
  log "启动命令：${start_cmd}（TUI 交互终端体验最佳）"
}

cmd_update() {
  require_platform
  [ -f "$MARKER" ] || die "尚未安装，请先执行：$0 install"
  backup_state
  download_binary
  ok "更新完成；C2、WebShell 和外部 MCP 保持不自动启用。"
}

read_pid() {
  [ -s "$CYBERSTRIKE_PID_FILE" ] || return 1
  tr -d '[:space:]' < "$CYBERSTRIKE_PID_FILE"
}

pid_running() {
  local pid="$1"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

cmd_start() {
  [ -x "$CYBERSTRIKE_BINARY" ] || die "未找到可执行文件，请先执行：$0 install"
  local pid log_file
  if pid="$(read_pid || true)" && pid_running "$pid"; then
    ok "CyberStrike 已在运行：PID $pid"
    return 0
  fi
  mkdir -p "$CYBERSTRIKE_LOG_DIR"
  log_file="$CYBERSTRIKE_LOG_DIR/cyberstrike-$(date +%Y%m%d).log"
  umask 077
  log "启动 CyberStrike，日志：$log_file"
  (nohup "$CYBERSTRIKE_BINARY" >> "$log_file" 2>&1 & echo $! > "$CYBERSTRIKE_PID_FILE")
  sleep 2
  pid="$(read_pid || true)"
  if pid_running "$pid"; then
    ok "CyberStrike 已启动：PID $pid"
  else
    warn "进程未保持运行，请查看日志：$log_file"
    return 1
  fi
}

cmd_stop() {
  local pid
  pid="$(read_pid || true)"
  if ! pid_running "$pid"; then
    rm -f "$CYBERSTRIKE_PID_FILE"
    log 'CyberStrike 未运行。'
    return 0
  fi
  kill "$pid"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    pid_running "$pid" || break
    sleep 1
  done
  if pid_running "$pid"; then
    warn "进程未在 10 秒内退出，请手工检查 PID ${pid}；未强制 kill -9。"
    return 1
  fi
  rm -f "$CYBERSTRIKE_PID_FILE"
  ok 'CyberStrike 已停止。'
}

cmd_status() {
  printf '安装目录：%s\n' "$CYBERSTRIKE_ROOT"
  if [ -f "$MARKER" ]; then
    printf '安装状态：已安装\n版本：%s\n' "$(cat "$VERSION_FILE" 2>/dev/null || echo 未知)"
  else
    printf '安装状态：未安装\n'
    return 0
  fi
  local pid
  pid="$(read_pid || true)"
  if pid_running "$pid"; then
    printf '进程状态：运行中（PID %s）\n' "$pid"
  else
    printf '进程状态：未运行\n'
  fi
  printf '二进制：%s\n' "$CYBERSTRIKE_BINARY"
}

cmd_uninstall() {
  [ "${1:-}" = "--yes" ] || die '卸载需要显式提供 --yes'
  validate_root_path
  [ -f "$MARKER" ] || die "未找到本脚本管理标记，拒绝删除：$CYBERSTRIKE_ROOT"
  cmd_stop || true
  rm -rf -- "$CYBERSTRIKE_ROOT"
  if [ -L "$COMMAND_LINK" ] && [ "$(readlink "$COMMAND_LINK")" = "$SCRIPT_DIR/cyberstrike-ai.sh" ]; then
    rm -f -- "$COMMAND_LINK"
  fi
  ok "已删除 CyberStrike 用户目录：$CYBERSTRIKE_ROOT"
}

main() {
  local command="${1:-help}"
  shift || true
  case "$command" in
    install) cmd_install "$@" ;;
    update) cmd_update "$@" ;;
    start) cmd_start "$@" ;;
    stop) cmd_stop "$@" ;;
    restart) cmd_stop || true; cmd_start "$@" ;;
    status) cmd_status "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    help|-h|--help) show_help ;;
    *) die "未知命令：${command}；运行 $0 --help 查看帮助" ;;
  esac
}

main "$@"
