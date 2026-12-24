#!/usr/bin/env bash
# ai-hub 安装 CyberStrike 同源 MCP 包的助手。
# 复用 ai/cyberstrike-ai/cyberstrike-ai.sh mcp install：持久安装 + 自动发现 bin 入口，
# 避免 npx -y 每次解析 registry 导致 MCP 客户端 30s 握手超时。
# 用法: cyberstrike-mcp.sh install <id...> | check <id> | entry <id> | list
set -euo pipefail

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
AI_DIR="${AI_HUB_SCRIPT_DIR:-$(CDPATH= cd -- "$SELF_DIR/../.." && pwd)}"
CS_SCRIPT="$AI_DIR/cyberstrike-ai/cyberstrike-ai.sh"
MCP_HOME="${CYBERSTRIKE_MCP_HOME:-${HOME}/.local/share/cyberstrike-ai/mcp}"

IDS=(github-security cve osint dns-security supply-chain)

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

pkg_for() {
  case "$1" in
    github-security) printf 'github-security-mcp' ;;
    cve) printf 'cve-mcp' ;;
    osint) printf 'osint-mcp-server' ;;
    dns-security) printf 'dns-security-mcp' ;;
    supply-chain) printf 'supply-chain-mcp-server' ;;
    *) return 1 ;;
  esac
}

entry_for() {
  local id="$1" pkg pj rel
  pkg="$(pkg_for "$id")" || return 1
  pj="$MCP_HOME/node_modules/$pkg/package.json"
  [ -f "$pj" ] || return 1
  rel="$(node -e 'const b=require(process.argv[1]).bin||{};process.stdout.write(Object.values(b)[0]||"")' "$pj" 2>/dev/null || true)"
  [ -n "$rel" ] || return 1
  printf '%s' "$MCP_HOME/node_modules/$pkg/$rel"
}

cmd_install() {
  [ $# -gt 0 ] || die '用法: cyberstrike-mcp.sh install <id...>'
  local id pkgs=()
  for id in "$@"; do
    pkg_for "$id" >/dev/null || die "未知 MCP id：$id；可选：${IDS[*]}"
    pkgs+=("$(pkg_for "$id")")
  done
  if [ -f "$CS_SCRIPT" ]; then
    bash "$CS_SCRIPT" mcp install "$@"
    return 0
  fi
  # cyberstrike-ai.sh 不存在时退化为独立持久安装，不写 CyberStrike 自身配置
  printf '[INFO] 未找到 cyberstrike-ai.sh，独立安装到 %s\n' "$MCP_HOME"
  command -v npm >/dev/null 2>&1 || die '缺少 npm'
  mkdir -p "$MCP_HOME"
  (cd "$MCP_HOME" && npm install --no-audit --no-fund --loglevel=error "${pkgs[@]}")
  printf '[INFO] 已安装 %s 个 MCP 包\n' "${#pkgs[@]}"
}

cmd_check() {
  local id="${1:-}" entry
  pkg_for "$id" >/dev/null 2>&1 || { printf '未安装（未知 id：%s）\n' "$id"; return 1; }
  if entry="$(entry_for "$id")" && [ -f "$entry" ]; then
    printf '已安装\n'
  else
    printf '未安装\n'
    return 1
  fi
}

cmd_entry() {
  local id="${1:-}" entry
  entry="$(entry_for "$id")" || die "未安装或无法解析入口：$id"
  [ -f "$entry" ] || die "入口不存在：$entry"
  printf '%s\n' "$entry"
}

case "${1:-}" in
  install) shift; cmd_install "$@" ;;
  check) shift; cmd_check "${1:-}" ;;
  entry) shift; cmd_entry "${1:-}" ;;
  list) printf '%s\n' "${IDS[*]}" ;;
  *) printf '用法: %s install <id...> | check <id> | entry <id> | list\n' "$(basename "$0")"; exit 1 ;;
esac
