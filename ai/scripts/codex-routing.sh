#!/usr/bin/env bash
# Codex 场景路由：查看、演练、应用和回滚指定 MCP 策略。
# Skill 不删除；由 ai-hub 生成的 Skill 描述和 AGENTS.md 负责路由约束。

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROFILE_ID="${CODEX_ROUTING_PROFILE:-coding-default}"
if [[ "${1:-}" == "--profile" ]]; then
    [[ -n "${2:-}" ]] || { printf '[codex-routing] 错误: --profile 缺少 profile id\n' >&2; exit 2; }
    PROFILE_ID="$2"
    shift 2
fi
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
    trap 'rm -f -- "${temp:-}"' EXIT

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
    *) die '用法: codex-routing.sh [--profile <id>] <status|plan|apply|rollback>' ;;
esac
