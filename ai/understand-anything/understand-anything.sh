#!/usr/bin/env bash
# 官方源码与原生技能入口；源码安装、项目分析和仪表盘分别执行。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
UPSTREAM=https://github.com/Egonex-AI/Understand-Anything.git

usage() {
    cat <<'EOF'
用法: bash understand-anything.sh <命令> [选项]
命令:
  install / update   下载/更新官方源码，注册客户端原生技能
  uninstall          仅删除当前目标中指向本插件的技能链接
  status             检查实际技能链接，不下载、不构建
  build              安装锁定依赖并构建 core / dashboard
  analyze            调用已登录的 AI 客户端执行官方 understand 技能
  dashboard          读取已有图谱，前台启动本地仪表盘；Ctrl+C 停止
选项:
  --host codex|opencode   目标客户端，默认 codex
  --skills-dir DIR       客户端技能目录；Codex 支持独立 profile
  --project DIR          analyze / dashboard 必填，可指定子目录
  --language LANG        分析语言，默认 zh
  --exclude GLOBS        附加排除项（逗号分隔）
  --full                 强制全量分析；默认由上游增量分析
  --port PORT            仪表盘端口，默认 5173，仅监听 127.0.0.1
  --dry-run              只显示计划，不下载、不写配置、不调用模型
  -h, --help             显示帮助
源码: ${UA_DIR:-~/.understand-anything/repo}；优先使用 giter clone。
安装不自动构建或分析。build/analyze/dashboard 需要 Node.js >=18.12 和 pnpm/corepack。
分析会调用模型，写指定项目的 .ua/（兼容已有 .understand-anything/）。
卸载保留共享源码、运行链接及项目图谱，不修改项目 AGENTS.md 或 Git hooks。
EOF
}

# 日志函数只输出；调用方显式返回退出码，避免 set -e 抢先把参数错误变成 1。
fail() { printf '[ERROR]  %s\n' "$*" >&2; }

absolute_path() {
    case "$1" in '~/'*) printf '%s/%s\n' "$HOME" "${1#\~/}" ;; *) printf '%s\n' "$1" ;; esac
}

safe_directory() {
    local p="$1"
    [[ "$p" == /* && "$p" != / && "$p" != "$HOME" && "$p" != *$'\n'* && "$p" != *$'\t'* ]] || return 1
    case "$p/" in */../*|*/./*) return 1 ;; esac
}

# 不创建目录，先解析已有祖先的符号链接，再检查实际落点。
canonical_path() {
    local base="$1" suffix=""
    while [[ ! -d "$base" ]]; do
        suffix="/$(basename "$base")$suffix"
        base="$(dirname "$base")"
    done
    printf '%s%s\n' "$(cd "$base" && pwd -P)" "$suffix"
}

require_repo() {
    [[ -d "$source_dir/.git" && -f "$plugin/skills/understand/SKILL.md" && -f "$plugin/skills/understand-dashboard/SKILL.md" ]] || {
        fail "未找到完整的官方源码，请先执行 install: $source_dir"; return 1;
    }
    local remote
    remote=$(git -C "$source_dir" remote get-url origin) || return 1
    [[ "$remote" == "$UPSTREAM" || "$remote" == "${UPSTREAM%.git}" ]] || { fail '源码 origin 不是官方 HTTPS 仓库'; return 1; }
}

check_space() {
    local parent="$source_dir" kb
    while [[ ! -d "$parent" ]]; do parent="$(dirname "$parent")"; done
    kb=$(df -Pk "$parent" | awk 'NR == 2 {print $4}')
    [[ "$kb" =~ ^[0-9]+$ ]] && (( kb >= $1 * 1024 )) || {
        fail "此操作至少需要 ${1} MiB 可用空间，请先释放空间"; return 1;
    }
}

prepare_source() {
    command -v git >/dev/null || { fail '需要 git'; return 1; }
    check_space 512 || return 1
    if [[ -e "$source_dir" ]]; then
        require_repo || return 1
        [[ -z "$(git -C "$source_dir" status --porcelain)" ]] || { fail '源码存在本地修改，保留现场并停止'; return 1; }
        if [[ "$action" == update ]]; then
            git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=30 -C "$source_dir" fetch origin main || return 1
            git -C "$source_dir" merge --ff-only FETCH_HEAD || return 1
        fi
    else
        [[ "$action" != update ]] || { fail '尚未安装，请先执行 install'; return 1; }
        mkdir -p "$(dirname "$source_dir")" || return 1
        local parent
        parent="$(cd "$(dirname "$source_dir")" && pwd -P)"
        case "$parent/" in "$REPO_ROOT/"*) fail '源码安装目录不能位于运维仓库'; return 1 ;; esac
        if [[ -f "$REPO_ROOT/git/giter.sh" ]]; then
            GITER_CLONE_TIMEOUT="${GITER_CLONE_TIMEOUT:-600}" bash "$REPO_ROOT/git/giter.sh" clone \
                "$UPSTREAM" "$source_dir" --depth 1 --branch main || return 1
        elif command -v giter >/dev/null 2>&1; then
            GITER_CLONE_TIMEOUT="${GITER_CLONE_TIMEOUT:-600}" giter clone "$UPSTREAM" "$source_dir" --depth 1 --branch main || return 1
        else
            git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=30 clone --single-branch --depth 1 "$UPSTREAM" "$source_dir" || return 1
        fi
        require_repo || return 1
    fi
}

link_available() {
    local dest="$1" expected="$2"
    if [[ -L "$dest" ]]; then
        [[ "$(readlink "$dest")" == "$expected" ]] || { fail "已有其他来源的链接，拒绝覆盖: $dest"; return 1; }
    elif [[ -e "$dest" ]]; then
        fail "已有文件或目录，拒绝覆盖: $dest"; return 1
    fi
}

register_skills() {
    local skill name
    # 先检查整批冲突，避免发现冲突前已经改写了部分目标。
    link_available "$HOME/.understand-anything-plugin" "$plugin" || return 1
    for skill in "$plugin"/skills/*; do
        [[ -f "$skill/SKILL.md" ]] || continue
        name="${skill##*/}"
        link_available "$skills_dir/$name" "$skill" || return 1
    done
    mkdir -p "$skills_dir" || return 1
    [[ -L "$HOME/.understand-anything-plugin" ]] || ln -s "$plugin" "$HOME/.understand-anything-plugin" || return 1
    for skill in "$plugin"/skills/*; do
        [[ -f "$skill/SKILL.md" ]] || continue
        name="${skill##*/}"
        [[ -L "$skills_dir/$name" ]] || ln -s "$skill" "$skills_dir/$name" || return 1
    done
    check_installed || return 1
    echo '已注册官方 understand 系列技能；未分析项目，未启用提交钩子或 MCP。'
}

check_installed() {
    local name
    [[ -f "$plugin/skills/understand/SKILL.md" ]] || { fail '官方源码尚未安装'; return 1; }
    [[ -L "$HOME/.understand-anything-plugin" && "$(readlink "$HOME/.understand-anything-plugin")" == "$plugin" ]] || {
        fail '插件运行链接缺失或指向其他来源'; return 1;
    }
    for name in understand understand-dashboard; do
        [[ -L "$skills_dir/$name" && "$(readlink "$skills_dir/$name")" == "$plugin/skills/$name" && -f "$skills_dir/$name/SKILL.md" ]] || {
            fail "技能未安装、来源不同或链接失效: $skills_dir/$name"; return 1;
        }
    done
    printf '已安装: %s (%s)\n源码: %s\n' "$host" "$skills_dir" "$source_dir"
}

unregister_skills() {
    local link target count=0
    for link in "$skills_dir"/*; do
        [[ -L "$link" ]] || continue
        target=$(readlink "$link")
        case "$target" in "$plugin/skills/"*)
            target="${target#"$plugin/skills/"}"
            [[ -n "$target" && "$target" != */* && "$target" != . && "$target" != .. ]] || continue
            rm -f "$link" || return 1
            count=$((count + 1)) ;;
        esac
    done
    printf '已移除 %s 个 %s 技能链接；保留共享源码、运行链接及项目图谱。\n' "$count" "$host"
}

prepare_node() {
    command -v node >/dev/null || { fail '需要 Node.js >=18.12'; return 1; }
    node -e 'const [a,b]=process.versions.node.split(".").map(Number);if(a<18||(a===18&&b<12))process.exit(1)' || {
        fail '需要 Node.js >=18.12'; return 1;
    }
    if command -v pnpm >/dev/null 2>&1; then PNPM=(pnpm)
    elif command -v corepack >/dev/null 2>&1; then PNPM=(corepack pnpm)
    else fail '需要 pnpm（上游 packageManager 指定版本），或启用 corepack'; return 1; fi
}

build_core() {
    require_repo && prepare_node && check_space 2048 || return 1
    if [[ ! -f "$source_dir/node_modules/.modules.yaml" ]]; then
        (cd "$source_dir" && "${PNPM[@]}" install --frozen-lockfile) || return 1
    fi
    (cd "$source_dir" && "${PNPM[@]}" --filter @understand-anything/core build) || return 1
    [[ -f "$plugin/packages/core/dist/index.js" ]] || { fail '构建返回但缺少 core/dist/index.js'; return 1; }
}

resolve_project() {
    [[ -n "$project" && -d "$project" ]] || { fail '请通过 --project 指定已有项目目录'; return 1; }
    project="$(cd "$project" && pwd -P)"
    safe_directory "$project" || { fail '项目不能是根目录或整个用户目录'; return 1; }
    if [[ -d "$project/.understand-anything" ]]; then data_dir="$project/.understand-anything"
    else data_dir="$project/.ua"; fi
    [[ ! -L "$data_dir" ]] || { fail '图谱数据目录不能是指向其他位置的符号链接'; return 1; }
}

check_graph() {
    [[ -f "$data_dir/knowledge-graph.json" && ! -L "$data_dir/knowledge-graph.json" ]] || { fail '未找到普通图谱文件，请先执行 analyze'; return 1; }
    node -e 'const fs=require("fs"),p=process.argv[1];try{if(fs.statSync(p).size>128*1024*1024)throw Error();const g=JSON.parse(fs.readFileSync(p,"utf8"));if(!Array.isArray(g.nodes)||!Array.isArray(g.edges))throw Error();console.log(`图谱: ${g.nodes.length} 节点 / ${g.edges.length} 关系`)}catch{console.error("图谱无效或不可读：请核对 JSON 及 nodes/edges 结构（最大 128 MiB）");process.exit(1)}' "$data_dir/knowledge-graph.json"
}

main() {
    local action="${1:-help}" host=codex skills_dir="" project="" data_dir="" language=zh
    local exclude='**/target/**,**/node_modules/**,**/logs/**,**/.git/**' full=false port=5173 dry_run=false
    local source_dir plugin
    local PNPM=()
    [[ $# -eq 0 ]] || shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --host|--skills-dir|--project|--language|--exclude|--port)
                [[ $# -gt 1 && -n "$2" && "$2" != --* ]] || { fail "缺少 $1 的参数"; return 2; }
                case "$1" in
                    --host) host="$2" ;; --skills-dir) skills_dir="$2" ;; --project) project=$(absolute_path "$2") ;;
                    --language) language="$2" ;; --exclude) exclude="$exclude,$2" ;; --port) port="$2" ;;
                esac
                shift 2 ;;
            --full) full=true; shift ;;
            --dry-run) dry_run=true; shift ;;
            -h|--help) usage; return 0 ;;
            *) fail "未知参数: $1"; return 2 ;;
        esac
    done
    case "$action" in help|-h|--help) usage; return 0 ;; install|update|uninstall|status|build|analyze|dashboard) ;; *) usage >&2; return 2 ;; esac
    case "$host" in codex|opencode) ;; *) fail '支持的客户端: codex / opencode'; return 2 ;; esac
    [[ "$language" =~ ^[a-zA-Z][a-zA-Z-]*$ ]] || { fail '语言标识无效'; return 2; }
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || { fail '端口必须是 1–65535'; return 2; }
    source_dir=$(absolute_path "${UA_DIR:-$HOME/.understand-anything/repo}")
    source_dir="${source_dir%/}"
    safe_directory "$source_dir" && [[ ! -L "$source_dir" ]] || { fail 'UA_DIR 必须是独立的绝对目录，不能是符号链接'; return 2; }
    source_dir=$(canonical_path "$source_dir")
    safe_directory "$source_dir" || { fail '源码目录实际落点无效'; return 2; }
    case "$source_dir/" in "$REPO_ROOT/"*) fail '源码安装目录不能位于运维仓库'; return 2 ;; esac
    plugin="$source_dir/understand-anything-plugin"
    if [[ -z "$skills_dir" ]]; then
        if [[ "$host" == codex ]]; then skills_dir="${CODEX_HOME:-$HOME/.codex}/skills"
        else skills_dir="$HOME/.config/opencode/skills"; fi
    else
        skills_dir=$(absolute_path "$skills_dir")
        [[ "$host" != codex || "$skills_dir" != */skills/ai-hub ]] || skills_dir="${skills_dir%/ai-hub}"
    fi
    safe_directory "$skills_dir" || { fail '技能目录必须是独立的绝对路径'; return 2; }
    skills_dir=$(canonical_path "$skills_dir")
    safe_directory "$skills_dir" || { fail '技能目录实际落点无效'; return 2; }
    [[ "$host" != codex || "$skills_dir" == */skills ]] || { fail 'Codex 技能目录须以 /skills 或 /skills/ai-hub 结尾'; return 2; }
    case "$skills_dir/" in "$REPO_ROOT/"*|"$source_dir/"*) fail '技能目录不能位于源码安装目录或运维仓库'; return 2 ;; esac
    case "$action" in analyze|dashboard) resolve_project || return 2 ;; esac
    if [[ "$dry_run" == true ]]; then
        printf '[dry-run] %s；客户端: %s\n源码: %s\n技能目录: %s\n' "$action" "$host" "$source_dir" "$skills_dir"
        if [[ "$action" == analyze ]]; then printf '项目: %s\n语言: %s；排除: %s；强制全量: %s\n' "$project" "$language" "$exclude" "$full"; fi
        if [[ "$action" == dashboard ]]; then printf '图谱目录: %s\n仪表盘: 127.0.0.1:%s（前台）\n' "$data_dir" "$port"; fi
        return 0
    fi
    case "$action" in
        status) check_installed ;;
        uninstall) unregister_skills ;;
        install|update)
            case "$(uname -s)" in Darwin|Linux) ;; *) fail '仅支持 macOS / Linux'; return 1 ;; esac
            prepare_source && register_skills ;;
        build)
            build_core || return 1
            (cd "$source_dir" && "${PNPM[@]}" --filter @understand-anything/dashboard build) ;;
        analyze)
            command -v "$host" >/dev/null || { fail "需要已安装并登录的客户端: $host"; return 1; }
            check_installed && build_core || return 1
            local prompt args previous='missing' current
            printf -v args '%q --language %q --exclude %q' "$project" "$language" "$exclude"
            [[ "$full" != true ]] || args="$args --full"
            printf -v prompt 'Use the installed understand skill ($understand on Codex). Read %q and follow its workflow.\nArguments: %s\nRespect the project AGENTS.md. Analyze only the specified project. Do not edit application code/configuration, start application/device services, invoke other graph tools, enable auto-update hooks, commit, or push. Keep credentials and personal data out of summaries. Write analysis artifacts only in the project data directory; do not redirect to a parent repository/worktree.\n' "$skills_dir/understand/SKILL.md" "$args"
            [[ ! -f "$data_dir/knowledge-graph.json" ]] || previous=$(cksum < "$data_dir/knowledge-graph.json")
            echo '将执行官方 AI 分析流程（可能产生模型费用），输出目录:' "$data_dir"
            if [[ "$host" == codex ]]; then
                # 将可写工作区收窄到图谱目录；项目代码由显式分析路径只读访问。
                mkdir -p "$data_dir" || return 1
                (unset UA_DIR; CODEX_HOME="${skills_dir%/skills}" UNDERSTAND_NO_WORKTREE_REDIRECT=1 codex exec --cd "$data_dir" --sandbox workspace-write --skip-git-repo-check "$prompt") || return $?
            else
                (unset UA_DIR; cd "$project" && UNDERSTAND_NO_WORKTREE_REDIRECT=1 opencode run "$prompt") || return $?
            fi
            check_graph || return 1
            current=$(cksum < "$data_dir/knowledge-graph.json")
            [[ "$current" != "$previous" ]] || echo '图谱内容未变化；可能是增量分析无变更，不能据此宣称已全量重建。'
            echo '客户端执行结束，图谱文件可解析；架构和业务语义仍需结合源码核对。' ;;
        dashboard)
            command -v node >/dev/null || { fail '需要 Node.js'; return 1; }
            check_graph && build_core || return 1
            echo '仪表盘以前台方式运行，Ctrl+C 停止；未启动全库分析或常驻 MCP。'
            (cd "$source_dir" && GRAPH_DIR="$project" "${PNPM[@]}" --filter @understand-anything/dashboard exec vite --host 127.0.0.1 --port "$port" --strictPort) ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
