#!/usr/bin/env bash
# Codex MCP/Skill 配置与同步入口。
# 本脚本只处理 Codex 配置、MCP 注册和 Skill 同步，不执行扫描或测试命令。

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd)
AI_HUB="$ROOT_DIR/ai/ai-hub.sh"
ROUTING="$ROOT_DIR/ai/scripts/codex-routing.sh"
CODEX_TARGET="${SRC_CODEX_TARGET:-codex}"

die() { printf '[codex-src-profile] 错误: %s\n' "$*" >&2; exit 1; }
info() { printf '[codex-src-profile] %s\n' "$*"; }

[[ -x "$AI_HUB" ]] || die "未找到可执行 ai-hub.sh: $AI_HUB"
[[ -x "$ROUTING" ]] || die "未找到可执行 codex-routing.sh: $ROUTING"

install_skills() {
    local skill
    for skill in security-audit skillspector tscanplus security-auditor; do
        info "同步 Skill: $skill -> $CODEX_TARGET"
        bash "$AI_HUB" -s -i "$skill" "$CODEX_TARGET"
    done
}

register_mcp() {
    local id="${1:-}"
    case "$id" in
        zap)
            local url="${ZAP_MCP_URL:-http://127.0.0.1:8282}"
            [[ "$url" == http://127.0.0.1:* || "$url" == http://localhost:* ]] || \
                die 'ZAP MCP URL 必须指向 localhost'
            info "注册 ZAP Streamable HTTP MCP：$url"
            codex mcp add --url "$url" zap
            bash "$ROUTING" --profile src-recon apply
            ;;
        burp)
            local jar="${BURP_MCP_PROXY_JAR:-$HOME/.burp-mcp/mcp-proxy-all.jar}"
            [[ -f "$jar" ]] || die "未找到 Burp MCP stdio proxy：$jar；先在 Burp 中安装官方 MCP 扩展并导出 proxy JAR"
            info "注册 Burp MCP stdio proxy（默认关闭）"
            codex mcp add burp -- java -jar "$jar" --sse-url "${BURP_MCP_SSE_URL:-http://127.0.0.1:9876}"
            bash "$ROUTING" --profile src-recon apply
            ;;
        tscanplus)
            info "注册 MCP 配置（保持默认关闭）：$id -> $CODEX_TARGET"
            bash "$AI_HUB" -m -i "$id" "$CODEX_TARGET"
            ;;
        *)
            die "只允许注册 zap、burp 或 tscanplus"
            ;;
    esac
}

profile_action() {
    local profile="${1:-src-recon}" action="${2:-status}"
    case "$profile" in
        src-recon|src-web-review|src-manual-pentest) ;;
        *) die "未知 profile: $profile" ;;
    esac
    case "$action" in
        status|plan|apply|rollback) ;;
        *) die "未知操作: $action" ;;
    esac
    bash "$ROUTING" --profile "$profile" "$action"
}

usage() {
    cat <<'EOF'
用法：codex-src-profile.sh <命令> [参数]

命令：
  skills                         同步 Codex Skills
  register-mcp <zap|burp|tscanplus>
                                 注册 MCP 配置，默认保持关闭
  profile <id> <status|plan|apply|rollback>
                                 管理 src-recon、src-web-review、src-manual-pentest
  status                         查看当前 Codex 相关 MCP 状态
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
