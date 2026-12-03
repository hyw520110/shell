#!/usr/bin/env bash
# Codex CLI / app 安装、路由与 MCP/Skills 配置统一入口。
set -euo pipefail

CODEX_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CODEX_AI_DIR="$(cd "$CODEX_SCRIPT_DIR/.." && pwd)"
CODEX_REPO_DIR="$(dirname "$CODEX_AI_DIR")"

codex_error() { printf '[codex] 错误: %s\n' "$*" >&2; }

codex_usage() {
    cat <<EOF
用法: $0 <命令> [参数]

安装与卸载（不指定组件时仅操作 CLI）：
  install [cli|app|all]           安装 npm CLI、桌面应用或两者
  uninstall [cli|app|all]         卸载所选组件，保留用户配置
  status [cli|app|all]            查看安装状态，默认 all

路由与配置（不会执行扫描）：
  routing [--profile <id>] <status|plan|apply|rollback>
                                 默认使用 coding-default 路由
  profile <id> [status|plan|apply|rollback]
                                 按 ID 管理路由，省略操作时查看状态
  skills                         同步既有 Codex Skills 清单
  register-mcp <zap|burp|tscanplus>
                                 注册指定 MCP，沿用默认关闭策略
  mcp-status                     查看相关 MCP 的启用状态
  -h, --help                     显示本帮助，不安装或写入配置

兼容选项：
  --install                      等同 install all
  --install-cli / --install-app   等同 install cli / install app
  --uninstall                    等同 uninstall app
  --status                       等同 status all

示例：
  $0 install cli
  $0 install app
  $0 install all
  $0 routing plan
  $0 profile src-recon plan

CLI 需要可用的 npm；桌面应用继续使用仓库 ide/install-codex.sh 的平台和兼容性检查。
EOF
}

codex_component_action() {
    local action="$1" component="${2:-cli}"
    [[ $# -le 2 ]] || { codex_error '参数过多'; return 2; }
    case "$component" in cli|app|all) ;; *) codex_error "未知组件: $component"; return 2 ;; esac
    if [[ "$component" == cli || "$component" == all ]]; then
        case "$action" in
            install)
                command -v npm >/dev/null 2>&1 || { codex_error '未找到 npm，请先配置 Node.js/npm 环境'; return 1; }
                npm install -g @openai/codex
                ;;
            uninstall)
                command -v npm >/dev/null 2>&1 || { codex_error '未找到 npm，无法卸载 npm CLI'; return 1; }
                npm uninstall -g @openai/codex
                ;;
            status)
                if command -v codex >/dev/null 2>&1; then codex --version; else printf 'Codex CLI: 未安装\n'; fi
                ;;
        esac
    fi
    if [[ "$component" == app || "$component" == all ]]; then
        case "$action" in
            install) bash "$CODEX_REPO_DIR/ide/install-codex.sh" --install-app ;;
            uninstall) bash "$CODEX_REPO_DIR/ide/install-codex.sh" --uninstall ;;
            status)
                local name found=false
                for name in Codex ChatGPT 'OpenAI Codex'; do
                    if [[ -d "/Applications/$name.app" ]]; then printf 'Codex App: /Applications/%s.app\n' "$name"; found=true; fi
                done
                [[ "$found" == true ]] || printf 'Codex App: 未安装\n'
                ;;
        esac
    fi
}

# 路由策略在子 shell 中执行，隔离配置变量、工作目录与清理 trap。
codex_routing() (
    local SCRIPT_DIR="$CODEX_SCRIPT_DIR"
PROFILE_ID="${CODEX_ROUTING_PROFILE:-coding-default}"
if [[ "${1:-}" == "--profile" ]]; then
    [[ -n "${2:-}" ]] || { printf '[codex-routing] 错误: --profile 缺少 profile id\n' >&2; exit 2; }
    PROFILE_ID="$2"
    shift 2
fi
[[ $# -le 1 ]] || { codex_error "routing 参数过多"; exit 2; }
[[ "$PROFILE_ID" =~ ^[a-z][a-z0-9_-]*$ ]] || { codex_error "非法 profile ID"; exit 2; }
case "${1:-status}" in
    -h|--help|help) printf "用法: %s routing [--profile <id>] <status|plan|apply|rollback>\n" "$0"; exit 0 ;;
    status|plan|apply|rollback) ;;
    *) codex_error "未知路由操作: ${1:-}"; exit 2 ;;
esac
PROFILE_FILE="$SCRIPT_DIR/../conf/routing/${PROFILE_ID}.json"
CODEX_HOME_DIR="${CODEX_HOME:-${HOME:-}/.codex}"
CODEX_CONFIG="$CODEX_HOME_DIR/config.toml"
BACKUP_ROOT="$CODEX_HOME_DIR/backups/$PROFILE_ID"

die() { printf '[codex-routing] 错误: %s\n' "$*" >&2; exit 1; }
info() { printf '[codex-routing] %s\n' "$*"; }

[[ -n "${HOME:-}" && "$HOME" != "/" ]] || die 'HOME 为空或为 /，拒绝执行'
command -v jq >/dev/null 2>&1 || die '缺少 jq'
[[ -f "$PROFILE_FILE" ]] || die "路由 profile 不存在: $PROFILE_FILE"
jq empty "$PROFILE_FILE" >/dev/null || die '路由 profile 不是合法 JSON'

profile_list() {
    local key="$1"
    jq -r --arg key "$key" '.[$key][]?' "$PROFILE_FILE"
}

profile_has() {
    local key="$1" value="$2"
    jq -e --arg value "$value" --arg key "$key" '.[$key] // [] | index($value) != null' "$PROFILE_FILE" >/dev/null
}

status() {
    info "profile: $(jq -r '.id + " / " + .description' "$PROFILE_FILE")"
    info "Skill 常驻: $(jq -r '.skill_always | length' "$PROFILE_FILE") 个；显式调用: $(jq -r '.skill_explicit_only | length' "$PROFILE_FILE") 个"
    if command -v codex >/dev/null 2>&1 && [[ -f "$CODEX_CONFIG" ]]; then
        codex mcp list --json 2>/dev/null | jq -r '.[] | [.name, (if .enabled then "enabled" else "disabled" end)] | @tsv' | sort
    else
        info '未找到 Codex 或 config.toml，跳过运行时状态检查'
    fi
}

plan() {
    info "${PROFILE_ID} 不会删除 Skill，只会按 profile 调整 MCP 启用状态。"
    printf '%s\n' '--- MCP default enabled ---'
    profile_list mcp_enabled | sed 's/^/- /'
    printf '%s\n' '--- MCP default disabled ---'
    profile_list mcp_default_disabled | sed 's/^/- /'
    printf '%s\n' '--- Skill always-on ---'
    profile_list skill_always | sed 's/^/- /'
    printf '%s\n' '--- Skill explicit-only ---'
    profile_list skill_explicit_only | sed 's/^/- /'
    printf '%s\n' '--- mutual exclusion groups ---'
    jq -r '.mutual_exclusion_groups[] | "- \(.id): \(.members | join(", "))"' "$PROFILE_FILE"
}

backup_config() {
    [[ -f "$CODEX_CONFIG" ]] || die "Codex 配置不存在: $CODEX_CONFIG"
    local stamp backup_dir
    stamp=$(date +%Y%m%d_%H%M%S)
    backup_dir="$BACKUP_ROOT/$stamp"
    mkdir -p "$backup_dir"
    cp -p -- "$CODEX_CONFIG" "$backup_dir/config.toml"
    printf '%s\n' "$backup_dir/config.toml"
}

apply_policy() {
    local backup temp disabled_csv enabled_csv
    backup=$(backup_config)
    disabled_csv=$(jq -r '.mcp_default_disabled | join(",")' "$PROFILE_FILE")
    enabled_csv=$(jq -r '.mcp_enabled | join(",")' "$PROFILE_FILE")
    temp=$(mktemp "${TMPDIR:-/tmp}/codex-routing.XXXXXX")
    ROUTING_TEMP="$temp"
    trap 'rm -f -- "$ROUTING_TEMP"' EXIT

    awk -v disabled="$disabled_csv" -v enabled="$enabled_csv" '
        BEGIN {
            count = split(disabled, names, ",")
            for (i = 1; i <= count; i++) if (names[i] != "") deny[names[i]] = 1
            count = split(enabled, allow_names, ",")
            for (i = 1; i <= count; i++) if (allow_names[i] != "") allow[allow_names[i]] = 1
            in_target = 0
            target_has_enabled = 0
        }
        function finish_target() {
            if (in_target && !target_has_enabled) {
                if (target in allow) print "enabled = true"
                else if (target in deny) print "enabled = false"
                else return
                changed[target] = 1
            }
        }
        /^\[/ {
            # A top-level server header is either [mcp_servers."name"] or
            # [mcp_servers.name]. Nested tool sections must not inherit the flag.
            if ($0 ~ /^\[mcp_servers\."[^"]+"\]$/ || $0 ~ /^\[mcp_servers\.[A-Za-z0-9_-]+\]$/) {
                finish_target()
                in_target = 0
                target_has_enabled = 0
                target = $0
                sub(/^\[mcp_servers\./, "", target)
                sub(/^"/, "", target)
                sub(/"?\]$/, "", target)
                if (target in deny || target in allow) in_target = 1
                print
                next
            }
            finish_target()
            in_target = 0
            target_has_enabled = 0
        }
        in_target && /^enabled[[:space:]]*=/ {
            if (target in allow) sub(/=.*/, "= true")
            else if (target in deny) sub(/=.*/, "= false")
            changed[target] = 1
            target_has_enabled = 1
        }
        { print }
        END {
            finish_target()
            for (name in deny) if (!(name in changed)) missing[name] = 1
            for (name in allow) if (!(name in changed)) missing[name] = 1
            for (name in missing) print "# codex-routing: target MCP section missing: " name > "/dev/stderr"
        }
    ' "$CODEX_CONFIG" > "$temp"

    cp -p -- "$temp" "$CODEX_CONFIG"
    info "已应用 ${PROFILE_ID} MCP 启用/关闭策略"
    info "配置备份: $backup"
    info '未删除 Skill；重启 Codex 后，项目/全局 AGENTS.md 仍负责 Skill 路由。'
}

rollback() {
    [[ -d "$BACKUP_ROOT" ]] || die "没有找到备份目录: $BACKUP_ROOT"
    local latest backup current
    latest=$(for backup in "$BACKUP_ROOT"/????????_??????/config.toml; do
        [[ -f "$backup" ]] && printf '%s\n' "$backup"
    done | sort | tail -n 1)
    [[ -n "$latest" && -f "$latest" ]] || die "没有找到 ${PROFILE_ID} 配置备份"
    current="${CODEX_CONFIG}.before-rollback.$(date +%Y%m%d_%H%M%S)"
    [[ -f "$CODEX_CONFIG" ]] && cp -p -- "$CODEX_CONFIG" "$current"
    cp -p -- "$latest" "$CODEX_CONFIG"
    info "已回滚 Codex 配置: $latest"
    [[ -f "$current" ]] && info "回滚前配置备份: $current"
}

case "${1:-status}" in
    status) status ;;
    plan) plan ;;
    apply) apply_policy ;;
    rollback) rollback ;;
    *) die '用法: codex.sh routing [--profile <id>] <status|plan|apply|rollback>' ;;
esac
)

codex_install_skills() {
    local skill
    for skill in security-audit skillspector tscanplus security-auditor; do
        bash "$CODEX_AI_DIR/ai-hub.sh" -s -i "$skill" "${SRC_CODEX_TARGET:-codex}"
    done
}

codex_register_mcp() {
    local id="${1:-}"
    [[ $# -eq 1 ]] || { codex_error 'register-mcp 需要一个 MCP ID'; return 2; }
    case "$id" in
        zap)
            local url="${ZAP_MCP_URL:-http://127.0.0.1:8282}"
            [[ "$url" == http://127.0.0.1:* || "$url" == http://localhost:* ]] || { codex_error 'ZAP MCP URL 必须指向 localhost'; return 1; }
            codex mcp add --url "$url" zap
            codex_routing --profile src-recon apply
            ;;
        burp)
            local jar="${BURP_MCP_PROXY_JAR:-$HOME/.burp-mcp/mcp-proxy-all.jar}"
            [[ -f "$jar" ]] || { codex_error '未找到 Burp MCP stdio proxy，请先从 Burp 扩展导出 JAR'; return 1; }
            codex mcp add burp -- java -jar "$jar" --sse-url "${BURP_MCP_SSE_URL:-http://127.0.0.1:9876}"
            codex_routing --profile src-recon apply
            ;;
        tscanplus) bash "$CODEX_AI_DIR/ai-hub.sh" -m -i "$id" "${SRC_CODEX_TARGET:-codex}" ;;
        *) codex_error '只允许注册 zap、burp 或 tscanplus'; return 2 ;;
    esac
}

codex_main() {
    local command="${1:---help}"
    [[ $# -eq 0 ]] || shift
    case "$command" in
        -h|--help|help) codex_usage ;;
        install|uninstall) codex_component_action "$command" "$@" ;;
        status) codex_component_action status "${1:-all}" "${@:2}" ;;
        --install|--install-cli|--install-app|--uninstall|--status)
            [[ $# -eq 0 ]] || { codex_error '兼容选项不接受额外参数'; return 2; }
            case "$command" in
                --install) codex_component_action install all ;;
                --install-cli) codex_component_action install cli ;;
                --install-app) codex_component_action install app ;;
                --uninstall) codex_component_action uninstall app ;;
                --status) codex_component_action status all ;;
            esac
            ;;
        routing) codex_routing "$@" ;;
        profile)
            case "${1:-}" in -h|--help|help) codex_usage; return 0 ;; esac
            [[ $# -ge 1 && $# -le 2 ]] || { codex_error '用法: profile <id> [status|plan|apply|rollback]'; return 2; }
            codex_routing --profile "$1" "${2:-status}"
            ;;
        skills) [[ $# -eq 0 ]] || { codex_error 'skills 不接受额外参数'; return 2; }; codex_install_skills ;;
        register-mcp) codex_register_mcp "$@" ;;
        mcp-status)
            [[ $# -eq 0 ]] || { codex_error 'mcp-status 不接受额外参数'; return 2; }
            codex mcp list --json | jq -r '.[] | select(.name | test("zap|burp|tscanplus|pentest-mcp"; "i")) | [.name, (if .enabled then "enabled" else "disabled" end)] | @tsv'
            ;;
        *) codex_error "未知命令: $command"; codex_usage >&2; return 2 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    codex_main "$@"
fi
