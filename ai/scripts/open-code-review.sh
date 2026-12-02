#!/usr/bin/env bash
# Alibaba open-code-review 官方客户端集成。
# 用法：open-code-review.sh <status|install|uninstall> [opencode|antigravity|codex|all]

set -uo pipefail

readonly OCR_REPO="https://github.com/alibaba/open-code-review"
readonly OCR_OPENCODE_PLUGIN_URL="https://raw.githubusercontent.com/alibaba/open-code-review/main/plugins/open-code-review/opencode/open-code-review.ts"
readonly OPENCODE_DIR="${HOME:-}/.config/opencode"
readonly OPENCODE_PLUGIN="${OPENCODE_DIR}/plugins/open-code-review.ts"

info() { printf '[open-code-review] %s\n' "$*"; }
warn() { printf '[open-code-review] 警告: %s\n' "$*" >&2; }
die() { printf '[open-code-review] 错误: %s\n' "$*" >&2; return 1; }

require_home() {
    [[ -n "${HOME:-}" && "$HOME" != "/" ]] || { warn 'HOME 为空或为 /，拒绝操作'; return 1; }
}

detect_proxy() {
    local name value candidate
    for name in HTTPS_PROXY https_proxy ALL_PROXY all_proxy HTTP_PROXY http_proxy; do
        value="${!name:-}"
        [[ -n "$value" ]] && { printf '%s' "$value"; return 0; }
    done
    for candidate in \
        http://127.0.0.1:7890 \
        socks5h://127.0.0.1:7890 \
        socks5h://127.0.0.1:7891 \
        http://127.0.0.1:7897 \
        socks5h://127.0.0.1:1080; do
        if curl -fsS -m 3 -x "$candidate" -o /dev/null https://raw.githubusercontent.com 2>/dev/null; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

with_proxy() {
    local proxy
    if proxy=$(detect_proxy); then
        info "使用代理下载官方文件: $proxy"
        HTTP_PROXY="$proxy" HTTPS_PROXY="$proxy" ALL_PROXY="$proxy" \
            http_proxy="$proxy" https_proxy="$proxy" all_proxy="$proxy" "$@"
    else
        "$@"
    fi
}

backup_file() {
    local file="$1"
    [[ -e "$file" ]] || return 0
    local stamp backup
    stamp=$(date +%Y%m%d_%H%M%S)
    backup="${file}.backup.${stamp}"
    cp -p -- "$file" "$backup" || return 1
    info "已备份: $backup"
}

status_opencode() {
    if command -v opencode >/dev/null 2>&1; then
        info "OpenCode: $(opencode --version 2>/dev/null || true)"
    else
        warn 'OpenCode 未找到'
    fi
    if [[ -f "$OPENCODE_PLUGIN" ]]; then
        info "OpenCode OCR 插件: 已安装 ($OPENCODE_PLUGIN)"
    else
        info 'OpenCode OCR 插件: 未安装'
    fi
    if [[ -f "$OPENCODE_DIR/package.json" ]]; then
        if jq -e '.dependencies["@opencode-ai/plugin"] and .dependencies["@opencode/plugin"]' "$OPENCODE_DIR/package.json" >/dev/null 2>&1; then
            info 'OpenCode 插件依赖: 已登记'
        else
            info 'OpenCode 插件依赖: 未完整登记'
        fi
    fi
}

status_antigravity() {
    if command -v agy >/dev/null 2>&1; then
        info "Antigravity: $(agy --version 2>/dev/null || true)"
        if agy plugin list --json 2>/dev/null | grep -Fq 'open-code-review'; then
            info 'Antigravity OCR 插件: 已安装'
        else
            info 'Antigravity OCR 插件: 未确认安装'
        fi
    else
        warn 'agy 未找到'
    fi
}

status_codex() {
    if command -v codex >/dev/null 2>&1; then
        info "Codex: $(codex --version 2>/dev/null || true)"
        if codex plugin marketplace list 2>/dev/null | grep -Fq 'alibaba/open-code-review'; then
            info 'Codex OCR marketplace: 已添加'
        else
            info 'Codex OCR marketplace: 未确认添加'
        fi
    else
        warn 'codex 未找到'
    fi
}

status() {
    local target="${1:-all}"
    case "$target" in
        opencode) status_opencode ;;
        antigravity) status_antigravity ;;
        codex) status_codex ;;
        hermes) info 'Hermes：使用 ai-hub 生成的通用 open-code-review / delegate Skill，无官方插件' ;;
        all) status_opencode; status_antigravity; status_codex; status hermes ;;
        *) warn "未知目标: $target"; return 2 ;;
    esac
}

install_opencode() {
    require_home || return 1
    command -v curl >/dev/null 2>&1 || { warn '缺少 curl'; return 1; }
    command -v npm >/dev/null 2>&1 || { warn '缺少 npm'; return 1; }
    mkdir -p "$OPENCODE_DIR/plugins" || return 1

    local tmpdir plugin_tmp
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/open-code-review.XXXXXX") || return 1
    plugin_tmp="$tmpdir/open-code-review.ts"
    trap 'rm -rf -- "${tmpdir:-}"' RETURN

    with_proxy curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
        -o "$plugin_tmp" "$OCR_OPENCODE_PLUGIN_URL" || { warn '下载 OpenCode 官方插件失败'; return 1; }
    [[ -s "$plugin_tmp" ]] || { warn '官方插件文件为空'; return 1; }
    grep -q 'ocr_review' "$plugin_tmp" || { warn '插件内容校验失败，未发现 ocr_review'; return 1; }

    backup_file "$OPENCODE_PLUGIN" || return 1
    cp -p -- "$plugin_tmp" "$OPENCODE_PLUGIN" || return 1
    info "已安装 OpenCode 插件: $OPENCODE_PLUGIN"

    backup_file "$OPENCODE_DIR/package.json" || return 1
    [[ -e "$OPENCODE_DIR/package-lock.json" ]] && backup_file "$OPENCODE_DIR/package-lock.json" || true
    (cd "$OPENCODE_DIR" && npm install --save '@opencode-ai/plugin' '@opencode/plugin@beta') || {
        warn 'OpenCode 插件依赖安装失败；已保留插件文件和配置备份'
        return 1
    }
}

install_antigravity() {
    command -v agy >/dev/null 2>&1 || { warn 'agy 未找到'; return 1; }
    agy plugin install "$OCR_REPO"
}

install_codex() {
    command -v codex >/dev/null 2>&1 || { warn 'codex 未找到'; return 1; }
    codex plugin marketplace add "$OCR_REPO"
}

install_target() {
    case "${1:-}" in
        opencode) install_opencode ;;
        antigravity) install_antigravity ;;
        codex) install_codex ;;
        hermes) info 'Hermes 无官方插件，使用 ai-hub 生成的两个 Skill 即可' ;;
        all)
            local rc=0 target
            for target in opencode antigravity codex hermes; do
                install_target "$target" || rc=1
            done
            return "$rc"
            ;;
        *) warn '用法: install <opencode|antigravity|codex|hermes|all>'; return 2 ;;
    esac
}

uninstall_opencode() {
    require_home || return 1
    if [[ -f "$OPENCODE_PLUGIN" ]]; then
        rm -f -- "$OPENCODE_PLUGIN" || return 1
        info "已移除 OpenCode OCR 插件: $OPENCODE_PLUGIN"
    else
        info 'OpenCode OCR 插件不存在，跳过'
    fi
    info '未自动删除 npm 依赖或备份；如其他插件仍使用它们，请保留。'
}

uninstall_target() {
    case "${1:-}" in
        opencode) uninstall_opencode ;;
        antigravity|codex|hermes) warn "$1 没有安全、通用的官方卸载命令；请使用对应客户端的插件管理命令"; return 1 ;;
        all) uninstall_opencode ;;
        *) warn '用法: uninstall <opencode|all>'; return 2 ;;
    esac
}

main() {
    local action="${1:-status}" target="${2:-all}"
    case "$action" in
        status) status "$target" ;;
        install) install_target "$target" ;;
        uninstall) uninstall_target "$target" ;;
        *) warn '用法: open-code-review.sh <status|install|uninstall> [opencode|antigravity|codex|hermes|all]'; return 2 ;;
    esac
}

main "$@"
