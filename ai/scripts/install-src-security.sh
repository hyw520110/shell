#!/usr/bin/env bash
# 补天公益 SRC 的 Codex 安全 Skill/MCP 安装与路由入口。
# CLI 扫描器安装脚本位于 ../security 仓库，不在本脚本中重复实现。

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SHELL_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
AI_HUB="$SHELL_ROOT/ai/ai-hub.sh"
ROUTING="$SHELL_ROOT/ai/scripts/codex-routing.sh"
CODEX_TARGET="${SRC_CODEX_TARGET:-codex}"

die() { printf '[src-security] 错误: %s\n' "$*" >&2; exit 1; }
info() { printf '[src-security] %s\n' "$*"; }

[[ -x "$AI_HUB" ]] || die "未找到可执行 ai-hub.sh: $AI_HUB"
[[ -x "$ROUTING" ]] || die "未找到可执行 codex-routing.sh: $ROUTING"

install_skills() {
    local skill
    for skill in security-audit skillspector tscanplus security-auditor; do
        info "安装/同步 Skill: $skill -> $CODEX_TARGET"
        bash "$AI_HUB" -s -i "$skill" "$CODEX_TARGET"
    done
}

register_mcp() {
    local id="${1:-}"
    case "$id" in
        zap|burp|tscanplus)
            info "注册 MCP 配置（保持默认关闭）：$id -> $CODEX_TARGET"
            bash "$AI_HUB" -m -i "$id" "$CODEX_TARGET"
            ;;
        *)
            die "只允许注册 zap、burp 或 tscanplus；不自动注册 pentest-mcp"
            ;;
    esac
}

profile_action() {
    local profile="${1:-src-recon}" action="${2:-status}"
    case "$profile" in
        src-recon|src-web-review|src-manual-pentest) ;;
        *) die "未知 SRC profile: $profile" ;;
    esac
    case "$action" in
        status|plan|apply|rollback) ;;
        *) die "未知 profile 操作: $action" ;;
    esac
    bash "$ROUTING" --profile "$profile" "$action"
}

usage() {
    cat <<'EOF'
用法：install-src-security.sh <命令> [参数]

命令：
  skills                         安装/同步 SRC 所需 Codex Skills
  register-mcp <zap|burp|tscanplus>
                                 注册 MCP 配置，默认保持 MCP 关闭
  profile <id> <status|plan|apply|rollback>
                                 管理 src-recon、src-web-review、src-manual-pentest
  status                         查看当前 Codex 安全 MCP

说明：
  - 不自动安装 pentest-mcp、REA 或额外浏览器 MCP。
  - CLI 扫描器请在 /Users/mac/workspace/security 中使用对应脚本安装。
  - apply 会备份 ~/.codex/config.toml；仅对明确授权目标使用安全 profile。
EOF
}

case "${1:-status}" in
    skills) install_skills ;;
    register-mcp) shift; register_mcp "${1:-}" ;;
    profile) shift; profile_action "${1:-src-recon}" "${2:-status}" ;;
    status)
        codex mcp list --json | jq -r '.[] | select(.name | test("zap|burp|tscanplus|pentest-mcp"; "i")) | [.name, (if .enabled then "enabled" else "disabled" end)] | @tsv'
        ;;
    -h|--help|help) usage ;;
    *) usage; exit 2 ;;
esac
