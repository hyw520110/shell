#!/usr/bin/env bash
# 只读统计 GitLab 项目和分支，报表保存到源码仓库外。
set -euo pipefail
umask 077
URL="${GITLAB_URL:-}" TOKEN="${GITLAB_TOKEN:-${PRIVATE_TOKEN:-}}" TOKEN_FILE=""
OUTPUT="${GITLAB_REPORT_DIR:-$HOME/reports/gitlab}" TIMEOUT=30 MAX_PAGES=100 ZIP=true DRY_RUN=false
WORK="" REPORT="" READY=false
error() { printf '[ERROR]  %s\n' "$*" >&2; }
help() {
    cat <<'EOF'
用法: GitLabAPI.sh [URL [TOKEN]] [选项]
  --url URL           GitLab 实例地址，也可设置 GITLAB_URL
  --token-file FILE   从凭据文件读取 Token；也可设置 GITLAB_TOKEN/PRIVATE_TOKEN
  --output DIR        报表父目录（默认 ~/reports/gitlab），每次创建独立目录
  --timeout SECONDS   单次请求超时，1..300（默认 30）
  --max-pages N       每个接口的分页上限，1..1000（默认 100，超过时报错）
  --no-zip            不打包；缺少 zip 时仍生成 JSON/HTML
  --dry-run           只预览，不联网、不写文件
  -h, --help          显示帮助
仅使用 GET；不修改 GitLab 数据。不输出 Token，不自动安装依赖。
EOF
}
cleanup() {
    [[ -z "$WORK" ]] || rm -rf -- "$WORK"
    [[ "$READY" == true || -z "$REPORT" ]] || rm -rf -- "$REPORT"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
positional=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) help; exit 0 ;;
        --url|--token-file|--output|--timeout|--max-pages)
            [[ $# -ge 2 && -n "$2" ]] || { error "参数缺少值: $1"; exit 2; }
            case "$1" in
                --url) URL="$2" ;; --token-file) TOKEN_FILE="$2" ;;
                --output) OUTPUT="$2" ;; --timeout) TIMEOUT="$2" ;; --max-pages) MAX_PAGES="$2" ;;
            esac
            shift 2 ;;
        --no-zip) ZIP=false; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        -*) error "未知选项: $1"; exit 2 ;;
        *)
            case "$positional" in 0) URL="$1" ;; 1) TOKEN="$1" ;; *) error '位置参数过多'; exit 2 ;; esac
            positional=$((positional+1)); shift ;;
    esac
done
URL="${URL%/}"
[[ "$URL" =~ ^https?://[^[:space:]]+$ && "$URL" != *'?'* && "$URL" != *'#'* && "$URL" != *'@'* && "$URL" != *'\'* ]] || { error '请提供不含凭据、查询或片段的 HTTP/HTTPS 实例 URL'; exit 2; }
[[ "$TIMEOUT" =~ ^[1-9][0-9]{0,2}$ ]] && (( TIMEOUT <= 300 )) || { error '超时必须为 1..300'; exit 2; }
[[ "$MAX_PAGES" =~ ^[1-9][0-9]{0,3}$ ]] && (( MAX_PAGES <= 1000 )) || { error '分页上限必须为 1..1000'; exit 2; }
real_path() {
    local p="$1" parent leaf
    p="${p/#\~/$HOME}"; [[ "$p" == /* ]] || p="$PWD/$p"
    if [[ -d "$p" ]]; then (cd -- "$p" && pwd -P); return; fi
    [[ ! -e "$p" && ! -L "$p" ]] || { error '输出父路径不是可解析目录'; return 1; }
    parent=$(real_path "$(dirname -- "$p")") || return
    leaf=$(basename -- "$p")
    case "$leaf" in .) printf '%s\n' "$parent" ;; ..) dirname -- "$parent" ;; *) printf '%s/%s\n' "${parent%/}" "$leaf" ;; esac
}
OUTPUT=$(real_path "$OUTPUT")
[[ "$OUTPUT" != / && "$OUTPUT" != "$(cd "$HOME" && pwd -P)" ]] || { error '输出必须使用独立子目录'; exit 2; }
probe="$OUTPUT"
while [[ "$probe" != / ]]; do
    [[ ! -f "$probe/AGENTS.md" || ! -f "$probe/ai/ai-hub.sh" ]] || { error '报表必须保存到运维源码仓库外'; exit 2; }
    probe=$(dirname -- "$probe")
done
if "$DRY_RUN"; then
    printf '预览: GET %s/api/v4/projects；分页读取项目及分支；输出父目录 %s\n' "$URL" "$OUTPUT"
    exit 0
fi
for dep in curl jq; do command -v "$dep" >/dev/null || { error "缺少依赖: $dep"; exit 1; }; done
if [[ -n "$TOKEN_FILE" ]]; then
    [[ -f "$TOKEN_FILE" && -r "$TOKEN_FILE" ]] || { error '凭据文件不存在或不可读'; exit 2; }
    IFS= read -r TOKEN < "$TOKEN_FILE" || [[ -n "$TOKEN" ]] || { error '凭据文件为空'; exit 2; }
fi
if [[ -z "$TOKEN" && -t 0 ]]; then
    read -r -s -p '请输入 GitLab Token: ' TOKEN || { printf '\n' >&2; exit 1; }
    printf '\n' >&2
fi
[[ -n "$TOKEN" && "$TOKEN" != *$'\r'* && "$TOKEN" != *$'\n'* ]] || { error '需要有效的 GitLab Token'; exit 2; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/gitlab-report.XXXXXX")
printf 'PRIVATE-TOKEN: %s\n' "$TOKEN" > "$WORK/auth-header"
unset TOKEN GITLAB_TOKEN PRIVATE_TOKEN
mkdir -p -- "$OUTPUT"
REPORT=$(mktemp -d "$OUTPUT/gitlab-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")

fetch_pages() {
    local endpoint="$1" destination="$2" page=1 count next code records
    records=$(mktemp "$WORK/pages.XXXXXX")
    while :; do
        (( page <= MAX_PAGES )) || { error "分页超过上限: $endpoint"; return 1; }
        if ! code=$(curl --silent --show-error --connect-timeout 5 --max-time "$TIMEOUT" --retry 1 --retry-delay 1 \
            --header "@$WORK/auth-header" --dump-header "$WORK/headers" --output "$WORK/body" --write-out '%{http_code}' \
            "$URL/api/v4/$endpoint?per_page=100&page=$page"); then
            error "请求失败: $endpoint"; return 1
        fi
        [[ "$code" == 200 ]] || { error "HTTP $code: $endpoint"; return 1; }
        jq -e 'type == "array"' "$WORK/body" >/dev/null || { error "接口未返回 JSON 数组: $endpoint"; return 1; }
        count=$(jq 'length' "$WORK/body")
        jq -c '.[]' "$WORK/body" >> "$records"
        next=$(awk -F': *' 'tolower($1)=="x-next-page" {gsub(/\r/,"",$2); print ($2=="" ? "end" : $2)}' "$WORK/headers" | tail -n 1)
        [[ "$next" != end ]] || break
        if [[ -n "$next" ]]; then
            [[ "$next" =~ ^[1-9][0-9]{0,3}$ ]] && (( next > page )) || { error '分页游标无效或重复'; return 1; }
            page="$next"
        elif (( count < 100 )); then break
        else page=$((page+1)); fi
    done
    jq -s '.' "$records" > "$destination"
}
fetch_pages projects "$WORK/projects.json"
jq -c 'unique_by(.id) | .[]' "$WORK/projects.json" > "$WORK/project-lines"
: > "$WORK/details"
while IFS= read -r project; do
    id=$(printf '%s\n' "$project" | jq -er '.id | select(type=="number" and .>0 and floor==.)') || { error '项目 ID 无效'; exit 1; }
    fetch_pages "projects/$id/repository/branches" "$WORK/branches.json"
    jq -cn --argjson project "$project" --slurpfile branches "$WORK/branches.json" \
        '$project + {branches: ($branches[0] | sort_by(.name)), branch_count: ($branches[0] | length)}' >> "$WORK/details"
done < "$WORK/project-lines"
jq -s 'sort_by(.name_with_namespace // .name // "" | ascii_downcase)' "$WORK/details" > "$REPORT/projects.json"
jq --arg generated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg url "$URL" \
    '{generated_at:$generated_at,url:$url,projects:length,branches:([.[].branch_count]|add // 0),empty_projects:([.[]|select(.branch_count==0)]|length)}' \
    "$REPORT/projects.json" > "$REPORT/summary.json"
for kind in active empty; do
    if [[ "$kind" == active ]]; then file=GitLab_result.html; else file=unoccupied_projects_lists.html; fi
    {
        printf '<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>GitLab 仓库统计</title><table border="1"><tr><th>项目</th><th>描述</th><th>分支</th><th>仓库 URL</th><th>创建时间</th><th>最后活动</th></tr>\n'
        jq -r --arg kind "$kind" '
            .[] | select(if $kind=="empty" then .branch_count==0 else .branch_count>0 end) |
            . as $p | (if .branch_count==0 then ["无分支"] else [.branches[].name] end)[] as $branch |
            [($p.name_with_namespace // $p.name // ""), ($p.description // ""), $branch,
             ($p.http_url_to_repo // ""), ($p.created_at // ""), ($p.last_activity_at // "")] |
            "<tr>" + (map("<td>" + (. | tostring | @html) + "</td>") | join("")) + "</tr>"
        ' "$REPORT/projects.json"
        printf '</table></html>\n'
    } > "$REPORT/$file"
done
if "$ZIP"; then
    if command -v zip >/dev/null; then
        (cd "$REPORT" && zip -q report.zip projects.json summary.json GitLab_result.html unoccupied_projects_lists.html)
    else printf '[WARN]  未安装 zip，已生成 JSON/HTML。\n' >&2; fi
fi
READY=true
printf '[INFO]  报表目录: %s\n' "$REPORT"
jq -r '"项目: \(.projects)，分支: \(.branches)，无分支项目: \(.empty_projects)"' "$REPORT/summary.json"
