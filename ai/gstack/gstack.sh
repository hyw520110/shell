#!/usr/bin/env bash
# gstack 官方安装流程入口；源码与运行文件保存在用户目录。
set -euo pipefail

usage() {
    cat <<'EOF'
用法: bash gstack.sh <install|update|status> --host <codex|opencode> [选项]
  --skills-dir DIR  AI Hub 的客户端技能目录（Codex 支持独立 profile）
  --dry-run         只显示操作，不下载、不写文件
  -h, --help        显示帮助
源码目录: ${GSTACK_INSTALL_DIR:-~/gstack}
首次克隆优先调用 giter clone（代理探测 + 浅克隆），缺失时回退 git clone。
安装沿用官方 setup，默认 Core 技能、gstack- 前缀，不预下载浏览器。
update 只接受干净的官方仓库并执行 fast-forward；不覆盖本地修改。
EOF
}

main() {
    local action="${1:-help}" host="" skills_dir="" dry_run=false
    [[ $# -eq 0 ]] || shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --host|--skills-dir)
                [[ $# -gt 1 && -n "$2" && "$2" != --* ]] || { echo "缺少 $1 的参数" >&2; return 2; }
                if [[ "$1" == --host ]]; then host="$2"; else skills_dir="$2"; fi
                shift 2 ;;
            --dry-run) dry_run=true; shift ;;
            -h|--help) usage; return 0 ;;
            *) echo "未知参数: $1" >&2; return 2 ;;
        esac
    done
    case "$action" in help|-h|--help) usage; return 0 ;; install|update|status) ;; *) usage >&2; return 2 ;; esac
    case "$host" in codex|opencode) ;; *) echo '请选择 --host codex 或 opencode' >&2; return 2 ;; esac

    # setup 在客户端原生目录注册，不能把官方多技能包塞进 ai-hub/gstack 说明目录。
    if [[ "$host" == codex ]]; then
        if [[ -n "$skills_dir" ]]; then
            case "$skills_dir" in
                */skills/ai-hub) export CODEX_HOME="${skills_dir%/skills/ai-hub}" ;;
                */skills) export CODEX_HOME="${skills_dir%/skills}" ;;
                *) echo 'Codex 技能目录应以 /skills 或 /skills/ai-hub 结尾' >&2; return 2 ;;
            esac
        fi
        skills_dir="${CODEX_HOME:-$HOME/.codex}/skills"
    else
        [[ -z "$skills_dir" || "$skills_dir" == "$HOME/.config/opencode/skills" ]] || {
            echo '官方 OpenCode setup 仅支持 ~/.config/opencode/skills，拒绝写入其他目标' >&2; return 2;
        }
        skills_dir="$HOME/.config/opencode/skills"
    fi
    local source_dir="${GSTACK_INSTALL_DIR:-$HOME/gstack}"
    [[ "$source_dir" == /* && "$source_dir" != / && "$source_dir" != "$HOME" ]] || {
        echo 'GSTACK_INSTALL_DIR 必须是独立的绝对路径' >&2; return 2;
    }
    if [[ "$action" == status ]]; then
        if [[ -f "$skills_dir/gstack/SKILL.md" && -f "$skills_dir/gstack-review/SKILL.md" ]]; then
            echo "已安装: $host ($skills_dir)"; return 0
        fi
        echo "未安装或技能不完整: $host ($skills_dir)"; return 1
    fi
    if [[ "$dry_run" == true ]]; then
        printf '[dry-run] %s gstack: %s\n' "$action" "$source_dir"
        printf '[dry-run] 客户端: %s; 技能目录: %s\n' "$host" "$skills_dir"
        echo '[dry-run] 官方 setup --host <客户端> --prefix --no-browser --yes'
        return 0
    fi
    case "$(uname -s)" in Darwin|Linux) ;; *) echo '仅支持 macOS / Linux' >&2; return 1 ;; esac
    case "$(uname -m)" in x86_64|arm64|aarch64) ;; *) echo '当前 CPU 架构不受支持' >&2; return 1 ;; esac
    command -v git >/dev/null || { echo '需要 git' >&2; return 1; }
    local script_root
    script_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
    [[ ! -L "$source_dir" ]] || { echo '源码目录不能是符号链接' >&2; return 1; }
    mkdir -p "$(dirname "$source_dir")"
    source_dir="$(cd "$(dirname "$source_dir")" && pwd -P)/$(basename "$source_dir")"
    case "$source_dir/" in "$script_root/"*) echo '安装目录不能位于运维仓库内' >&2; return 1 ;; esac
    [[ -w "$(dirname "$source_dir")" ]] || { echo '安装目录不可写' >&2; return 1; }
    local available_kb
    available_kb=$(df -Pk "$(dirname "$source_dir")" | awk 'NR == 2 {print $4}')
    [[ "$available_kb" =~ ^[0-9]+$ ]] || { echo '无法确认磁盘可用空间，停止安装' >&2; return 1; }
    if (( available_kb < 2097152 )); then
        echo "安装/更新至少需要 2 GiB 可用空间（当前 ${available_kb} KiB），请先释放空间" >&2
        return 1
    fi
    echo "环境: $(uname -s)/$(uname -m)；可用空间: ${available_kb} KiB"
    if [[ -e "$source_dir" ]]; then
        [[ -d "$source_dir/.git" && -f "$source_dir/setup" ]] || { echo '目录已存在但不是 gstack 仓库，拒绝覆盖' >&2; return 1; }
        local remote
        remote=$(git -C "$source_dir" remote get-url origin)
        [[ "$remote" == https://github.com/garrytan/gstack.git ]] || { echo '仓库来源不是官方 HTTPS 地址，拒绝执行' >&2; return 1; }
        [[ -z "$(git -C "$source_dir" status --porcelain)" ]] || { echo 'gstack 存在本地修改，保留现场并停止' >&2; return 1; }
        if [[ "$action" == update ]]; then
            git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=30 -C "$source_dir" fetch origin main
            git -C "$source_dir" merge --ff-only FETCH_HEAD
        fi
    else
        [[ "$action" != update ]] || { echo '尚未安装，请先执行 install' >&2; return 1; }
        local giter_script="$script_root/git/giter.sh"
        if [[ -f "$giter_script" ]]; then
            GITER_CLONE_TIMEOUT="${GITER_CLONE_TIMEOUT:-600}" bash "$giter_script" clone \
                https://github.com/garrytan/gstack.git "$source_dir" --depth 1 --branch main
        elif command -v giter >/dev/null 2>&1; then
            GITER_CLONE_TIMEOUT="${GITER_CLONE_TIMEOUT:-600}" giter clone \
                https://github.com/garrytan/gstack.git "$source_dir" --depth 1 --branch main
        else
            git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=30 clone --single-branch --depth 1 \
                https://github.com/garrytan/gstack.git "$source_dir"
        fi
    fi
    echo "源码: $source_dir"
    echo "客户端: ${host}；官方 setup 将编译工具并注册技能/客户端 hooks（如支持）"
    (cd "$source_dir" && bash ./setup --host "$host" --prefix --no-browser --yes)
    [[ -f "$skills_dir/gstack/SKILL.md" && -f "$skills_dir/gstack-review/SKILL.md" ]] || {
        echo 'setup 已返回，但未找到完整的客户端技能，请查看官方 setup 输出' >&2; return 1;
    }
    echo "已就绪: $host ($skills_dir)"
    echo '请在项目目录开启新会话；Codex 使用 $gstack-review，OpenCode 使用 /gstack-review。'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
