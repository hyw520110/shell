#!/usr/bin/env bash
#
# setup-ai-provider.sh - Configure AI provider/client wrappers and configs.
#
# Design overview
# - Provider isolation: Codex custom providers are written to ~/.codex-<provider>
#   so the default ~/.codex (Codex Desktop/official login) is not modified.
# - Config locations:
#   - Codex:   ~/.codex-<provider>/{config.toml,auth.json}
#   - Aider:   ~/.aider.model.{metadata.json,settings.yml}
#   - Qwen:    ~/.qwen-<provider>/settings.json
#   - Hermes:  ~/.hermes/config.yaml + ~/.hermes/.env (native providers and credentials)
#   - OpenCode:~/.config/opencode/opencode.json (providers.<name>)
#   - CyberStrike: ~/.config/cyberstrike/cyberstrike.json (provider.<name>)
# - Shell wrappers: managed block in ~/.bashrc/~/.zshrc exports API key env vars
#   and defines per-client functions (codex-*/claude-*/aider-*/qwen-*). Hermes
#   uses native config and no wrapper; OpenCode uses native config and no wrapper.
# - Auto-discovery: when no args/--auto-discover, probes OpenAI-compatible
#   /v1/models endpoints. URLs can be overridden via AI_PROVIDER_DISCOVERY_URLS
#   (comma-separated). Model list responses are cached under
#   ~/.cache/ai-provider/models-*.json to avoid repeated queries.
# - Safety: existing config files are backed up before overwrite; backup rotation
#   keeps recent copies (AI_PROVIDER_BACKUP_KEEP, default 3).
#

set -euo pipefail
umask 077

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

DEFAULT_CODEX_DIR="${HOME}/.codex"
ZSHRC="${HOME}/.zshrc"
BASHRC="${HOME}/.bashrc"

DEFAULT_MODEL="gpt-5.5"
DEFAULT_REASONING_EFFORT="high"
DEFAULT_WIRE_API="responses"
DEFAULT_OFFICIAL_BASE_URL="https://api.openai.com/v1"
DEFAULT_CLIENTS="codex"
DEFAULT_CONTEXT_WINDOW="32768"
DEFAULT_MAX_INPUT_TOKENS=""
DEFAULT_MAX_OUTPUT_TOKENS="8192"
DEFAULT_AIDER_TIMEOUT_SECONDS="180"
DEFAULT_AIDER_MAX_CHAT_HISTORY_TOKENS="12000"
DEFAULT_QWEN_TIMEOUT_MS="180000"
DEFAULT_HERMES_PROVIDER="openai-api"
DEFAULT_OPENCODE_CONFIG="${HOME}/.config/opencode/opencode.json"
DEFAULT_CYBERSTRIKE_CONFIG="${HOME}/.config/cyberstrike/cyberstrike.json"

info() {
    printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "$1"
}

success() {
    printf '%b[INFO]%b %s\n' "$GREEN" "$NC" "$1"
}

warn() {
    printf '%b[WARN]%b %s\n' "$YELLOW" "$NC" "$1"
}

error() {
    printf '%b[ERROR]%b %s\n' "$RED" "$NC" "$1" >&2
}

usage() {
    cat <<EOF
用法:
  $0 [选项]

选项:
  -p, --provider NAME       Provider 名称；默认从 base_url 的域名主体提取
  -k, --api-key KEY         API Key；不推荐在命令行传真实 key，优先交互输入
                            已保存的 Key 脱敏显示，回车复用，输入新值则更新
  --api-key-env NAME        密钥变量名；Hermes 写入自身 .env，其余 wrapper 写入 rc
                            默认: API_KEY_<PROVIDER>
  -b, --base-url URL        请求基础地址；默认: ${DEFAULT_OFFICIAL_BASE_URL}
  -m, --model MODEL         指定模型并跳过查询；省略时输入 Key 后查询全部模型
                            查询最多 8 秒，选择等待 30 秒；回车或超时使用默认模型
                            默认采用预设推荐模型；无预设时为 ${DEFAULT_MODEL}
                            模型列表通用排序：默认/推荐优先，其余按名称排序
                            OpenCode/Hermes 查询成功后合并全部模型，保留已有厂商和模型
  --reasoning-effort VALUE  reasoning effort；默认: ${DEFAULT_REASONING_EFFORT}
  --wire-api VALUE          wire_api；默认: ${DEFAULT_WIRE_API}
  --codex-home DIR          自定义 CODEX_HOME；默认: ~/.codex-<provider>
  --clients LIST            配置哪些客户端；原生多 provider 客户端不生成 wrapper
                            默认: ${DEFAULT_CLIENTS}
                            可选值: codex,claude,aider,qwen,hermes,opencode,cyberstrike，用逗号分隔
  --no-prefix               函数名不加 client 前缀，直接用 provider 名称
                            （仅单 client 时推荐；多 client 会函数名冲突）
  --claude-base-url URL     Claude Code 使用的 ANTHROPIC_BASE_URL；
                            默认从 base_url 去掉结尾 /v1
  --context-window TOKENS   Aider/Qwen 使用的上下文窗口；默认: ${DEFAULT_CONTEXT_WINDOW}
  --max-input-tokens TOKENS Aider 最大输入 tokens；默认与 --context-window 相同
  --max-output-tokens TOKENS
                            Aider/Qwen 默认最大输出 tokens；默认: ${DEFAULT_MAX_OUTPUT_TOKENS}
  --aider-timeout SECONDS   Aider 请求超时秒数；默认: ${DEFAULT_AIDER_TIMEOUT_SECONDS}
  --aider-max-chat-history-tokens TOKENS
                            Aider 历史上限；默认: ${DEFAULT_AIDER_MAX_CHAT_HISTORY_TOKENS}
  --aider-metadata-file FILE
                            Aider 模型元数据文件；默认: ~/.aider.model.metadata.json
  --aider-settings-file FILE
                            Aider 模型设置文件；默认: ~/.aider.model.settings.yml
  --qwen-home DIR           Qwen Code 隔离配置目录；默认: ~/.qwen-<provider>
  --qwen-timeout-ms MS      Qwen Code 请求超时毫秒数；默认: ${DEFAULT_QWEN_TIMEOUT_MS}
  --hermes-provider VALUE   Hermes Agent model.provider；默认: ${DEFAULT_HERMES_PROVIDER}
                            NVIDIA 官方接口使用: nvidia
  --opencode-config FILE    OpenCode 配置文件；默认: ${DEFAULT_OPENCODE_CONFIG}
  --cyberstrike-config FILE CyberStrike 配置文件；默认: ${DEFAULT_CYBERSTRIKE_CONFIG}
  --sync-cyberstrike        从 OpenCode 配置同步已有 provider（含内置 provider 的
                            apiKey 覆盖）到 CyberStrike；不写 shell rc，不启动客户端
  --preset ID               使用推荐预设填充默认值；仍需提供 API Key
  --ls                      查看推荐预设（只读）；可与 -p、--clients 组合过滤
  --auto-discover           自动发现本机/局域网 OpenAI-compatible 服务并补齐缺省参数
  --no-auto-discover        跳过自动发现，缺少参数时进入交互输入
  -y, --yes                 非交互确认应用配置
  -r, --remove [NAME]       移除 shell wrapper；不会删除 ~/.codex-<provider>
  --archive                 与 --remove 搭配，将 ~/.codex-<provider> 归档重命名
  -s, --show [NAME]         脱敏显示配置；指定 NAME 时显示 ~/.codex-NAME
  -h, --help                显示帮助

示例:
  $0 --ls
  $0 --ls -p openrouter,groq --clients aider,qwen,opencode
  $0 --preset openrouter -k sk-xxx --clients opencode
  $0 --preset agnes -k sk-xxx --clients cyberstrike
  $0 --preset scnet -k <API_KEY> --clients opencode,hermes
  $0 --preset scnet -k <API_KEY> -m <MODEL_ID> --clients codex,opencode
  $0 --sync-cyberstrike     # 同步 agnes-ai/teleai/zhipuai-coding-plan 等已有配置
  $0 -p token173 -k sk-xxx -b https://token173.com/v1 -m hermes
  $0 -p nvidia --clients hermes --hermes-provider nvidia \\
     -b https://integrate.api.nvidia.com/v1 -m deepseek-ai/deepseek-v4
  $0 --preset teleai -k <API_KEY> --clients hermes \\
     --context-window 256000 --max-output-tokens 64000
  $0                         # 自动发现本机/局域网模型服务
  $0 --auto-discover
  $0 -b https://token173.com/v1
  $0 -s token173
  $0 -r token173
  $0 -r token173 --archive

说明:
  自定义 provider 不会修改 ~/.codex/config.toml 或 ~/.codex/auth.json。
  Hermes 使用自身 config.yaml/.env，OpenCode 使用自身 providers 配置。
  只有 Codex/Claude/Aider/Qwen 的 wrapper 需要 shell rc 管理块。
  配置阶段会写入 ~/.codex-<provider>/auth.json；生成的 codex-<provider>
  函数只通过 CODEX_HOME=~/.codex-<provider> 启动 Codex。
  生成的 claude-<provider> 函数只在进程环境中设置 ANTHROPIC_API_KEY
  和 ANTHROPIC_BASE_URL，不会写入 ~/.claude。
EOF
}

mask_secret() {
    local secret="$1"
    local length=${#secret}

    if [[ -z "$secret" ]]; then
        printf '(empty)'
    elif (( length <= 12 )); then
        printf '****'
    else
        printf '%s****%s' "${secret:0:6}" "${secret: -4}"
    fi
}

toml_escape() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//$'\t'/\\t}
    value=${value//$'\r'/\\r}
    value=${value//$'\n'/\\n}
    printf '%s' "$value"
}

json_escape() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//$'\t'/\\t}
    value=${value//$'\r'/\\r}
    value=${value//$'\n'/\\n}
    printf '%s' "$value"
}

shell_quote() {
    # Use printf %q when available for robust quoting; normalize $'' to POSIX single-quote form.
    local value="$1"
    local quoted
    if quoted=$(printf '%q' "$value" 2>/dev/null); then
        if [[ "$quoted" == \$\'*\' ]]; then
            # Convert bash $'...' to plain single-quoted string where safe.
            local inner="${quoted:2:${#quoted}-3}"
            inner=${inner//\\\'/\'}
            inner=${inner//\'/\'\\\'\'}
            printf "'%s'" "$inner"
            return
        fi
        printf '%s' "$quoted"
        return
    fi
    printf "'%s'" "${value//\'/\'\\\'\'}"
}

shell_double_quote() {
    local value="$1"
    local quoted
    if quoted=$(printf '%q' "$value" 2>/dev/null); then
        # Keep double-quote form for readability in generated rc; fall back to %q only if needed.
        :
    fi
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//$'\t'/\\t}
    value=${value//$'\r'/\\r}
    value=${value//$'\n'/\\n}
    printf '"%s"' "$value"
}

strip_trailing_slashes() {
    local path="$1"

    while [[ "$path" != "/" && "$path" == */ ]]; do
        path="${path%/}"
    done
    printf '%s' "$path"
}

expand_home_path() {
    local path="$1"

    case "$path" in
        "~")
            path="$HOME"
            ;;
        "~/"*)
            path="${HOME}/${path#"~/"}"
            ;;
        '$HOME')
            path="$HOME"
            ;;
        '$HOME/'*)
            path="${HOME}/${path#"\$HOME/"}"
            ;;
        "\$HOME")
            path="$HOME"
            ;;
        "\$HOME/"*)
            path="${HOME}/${path#"\$HOME/"}"
            ;;
    esac

    strip_trailing_slashes "$path"
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

rotate_backups() {
    local target="$1"
    local keep="${2:-${AI_PROVIDER_BACKUP_KEEP:-3}}"
    local dir base f
    local -a backups=()

    [[ "$keep" =~ ^[0-9]+$ ]] || keep=3
    (( keep >= 0 )) || keep=3
    [[ -f "$target" || -e "$target" ]] || return 0

    dir=$(dirname "$target")
    base=$(basename "$target")
    while IFS= read -r f; do
        [[ -n "$f" ]] && backups+=("$f")
    done < <(ls -1t "$dir/${base}.backup."* 2>/dev/null || true)

    # 保留最近 keep 份；当超出时额外保留最早的一份作为兜底。
    if (( ${#backups[@]} <= keep )); then
        return 0
    fi

    local i oldest_idx=$(( ${#backups[@]} - 1 ))
    for (( i=keep; i<oldest_idx; i++ )); do
        rm -f -- "${backups[$i]}"
    done
}

slugify_provider_name() {
    local raw="$1"
    local slug

    slug=$(printf '%s' "$raw" \
        | tr '[:upper:]' '[:lower:]' \
        | sed -E 's/[^a-z0-9_-]+/-/g; s/^-+//; s/-+$//; s/-+/-/g')

    printf '%s' "${slug:-custom}"
}

validate_provider_name() {
    local provider_name="$1"

    if [[ ! "$provider_name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        error "Provider 名称只能包含字母、数字、下划线和连字符: $provider_name"
        exit 1
    fi
}

validate_key_env() {
    local key_env="$1"

    if [[ ! "$key_env" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        error "API Key 环境变量名不合法: $key_env"
        exit 1
    fi
}

validate_clients() {
    local clients="$1"
    local client
    local normalized
    local -a client_list
    normalized="${clients//[[:space:]]/}"

    if [[ -z "$normalized" ]]; then
        error "clients 不能为空"
        exit 1
    fi

    IFS=',' read -r -a client_list <<< "$normalized"
    for client in "${client_list[@]}"; do
        case "$client" in
            codex|claude|aider|qwen|hermes|opencode|cyberstrike)
                ;;
            *)
                error "不支持的 client: ${client}；可选值: codex, claude, aider, qwen, hermes, opencode, cyberstrike"
                exit 1
                ;;
        esac
    done
}

clients_need_wrappers() {
    local clients="$1" name
    for name in codex claude aider qwen; do
        client_enabled "$clients" "$name" && return 0
    done
    return 1
}

hermes_provider_ref() {
    case "$2" in
        openai-api|openai|custom) printf 'custom:%s' "$1" ;;
        *) printf '%s' "$2" ;;
    esac
}

validate_hermes_provider() {
    local hermes_provider="$1"

    if [[ ! "$hermes_provider" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
        error "Hermes provider 名称不合法: $hermes_provider"
        exit 1
    fi
}

validate_model_id() {
    local value="$1"
    if [[ -z "$value" || "$value" == *[[:space:][:cntrl:]]* ]]; then
        error "模型 ID 不能为空或包含空白、换行、终端控制字符；配置未写入"
        return 1
    fi
}

recommended_presets_tsv() {
    # id|name|base_url|model|clients|key_url|note
    cat <<'PRESETS'
openrouter|OpenRouter|https://openrouter.ai/api/v1|recursive/flint-v1.0:free|aider,qwen,hermes,opencode,cyberstrike|https://openrouter.ai/settings/keys|聚合多家模型；免费模型常以 :free 结尾，额度/可用性以平台当前政策为准
groq|Groq|https://api.groq.com/openai/v1|llama-3.3-70b-versatile|aider,qwen,hermes,opencode,cyberstrike|https://console.groq.com/keys|OpenAI-compatible；免费层级有速率限制，模型以控制台为准
gemini|Google Gemini|https://generativelanguage.googleapis.com/v1beta/openai/|gemini-2.5-flash|aider,qwen,hermes,opencode,cyberstrike|https://aistudio.google.com/apikey|Google AI Studio OpenAI-compatible 端点；免费额度/限制以 Google 当前政策为准
nvidia|NVIDIA NIM|https://integrate.api.nvidia.com/v1|meta/llama-3.1-70b-instruct|aider,qwen,hermes,opencode,cyberstrike|https://build.nvidia.com/|NVIDIA NIM；部分模型有免费额度，模型 ID 以控制台为准
sambanova|SambaNova Cloud|https://api.sambanova.ai/v1|gpt-oss-120b|aider,qwen,hermes,opencode,cyberstrike|https://cloud.sambanova.ai/apis|OpenAI-compatible；有免费层级但配额/可用模型以 /v1/models 和控制台为准
siliconflow|SiliconFlow|https://api.siliconflow.com/v1|Qwen/Qwen2.5-7B-Instruct|aider,qwen,hermes,opencode,cyberstrike|https://cloud.siliconflow.com/account/ak|OpenAI-compatible；新用户通常有免费额度/部分免费模型，额度与模型以控制台为准
cloudflare|Cloudflare Workers AI|https://api.cloudflare.com/client/v4/accounts/<ACCOUNT_ID>/ai/v1|@cf/meta/llama-3.1-8b-instruct|aider,qwen,hermes,opencode,cyberstrike|https://dash.cloudflare.com/profile/api-tokens|OpenAI-compatible；需将 <ACCOUNT_ID> 替换为你的账号ID，免费每日额度以 Cloudflare 当前政策为准
teleai|中国电信天翼AI星辰|https://api-maas.teleai.com.cn/v1|Xing4.1-Preview|aider,qwen,hermes,opencode,cyberstrike|https://www.teleai.com.cn/doc/gWIMlX7SG3URnprakWGF/zBu7z5IBYuEJwcDsFB8g|OpenAI-compatible Chat Completions（无 /responses）；编程与 Agent 推荐 Xing4.1-Preview（预览版），可选 Xing4.0-29B-A4B/TeleChat3-438B-A24B；需订阅对应模型并获取 API Key，实际权限以控制台为准
agnes|Agnes AI|https://api.agnes-ai.cn/v1|agnes-2.5-flash|aider,qwen,hermes,opencode,cyberstrike|https://agnes-ai.com/|免费多模态聚合 API（文本/图像/视频模型），OpenAI-compatible；编码推荐 agnes-2.5-flash，复杂任务可用 agnes-3.0-pro；模型列表以控制台为准
scnet|SCNet (超算互联网)|https://api.scnet.cn/api/llm/v1||aider,qwen,hermes,opencode,cyberstrike|https://www.scnet.cn|OpenAI-compatible Chat Completions（无 /responses，端点 https://api.scnet.cn/api/llm/v1/chat/completions）；API Key 在 SCNet 控制台获取（登录后 → LLM → API 密钥）；默认从 /models 自动选模型，也可用 --model 指定；免费档位日限约 3 次，sponsor 模式无限；macOS 客户端要求 >= 13.0
opencode|OpenCode Free|| |opencode|https://opencode.ai/|OpenCode 内置免费模型（opencode/*-free），无需在本脚本写入 provider；使用 opencode models 查看
PRESETS
}

preset_field() {
    local line="$1" idx="$2"
    printf '%s' "$line" | awk -F'|' -v i="$idx" '{print $i}'
}

find_preset() {
    local id="$1"
    local line
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        [[ "$(preset_field "$line" 1)" == "$id" ]] && { printf '%s\n' "$line"; return 0; }
    done < <(recommended_presets_tsv)
    return 1
}

preset_matches_filters() {
    local line="$1" filter_providers="$2" filter_clients="$3"
    local id clients c f matched
    id=$(preset_field "$line" 1)
    clients=$(preset_field "$line" 5)

    if [[ -n "$filter_providers" ]]; then
        matched=false
        IFS=',' read -r -a _fps <<< "${filter_providers//[[:space:]]/}"
        for f in "${_fps[@]}"; do
            [[ -z "$f" ]] && continue
            [[ "$id" == "$f" ]] && matched=true
        done
        [[ "$matched" == true ]] || return 1
    fi

    if [[ -n "$filter_clients" ]]; then
        matched=false
        IFS=',' read -r -a _fcs <<< "${filter_clients//[[:space:]]/}"
        for f in "${_fcs[@]}"; do
            [[ -z "$f" ]] && continue
            IFS=',' read -r -a _pcs <<< "${clients//[[:space:]]/}"
            for c in "${_pcs[@]}"; do
                [[ "$c" == "$f" ]] && matched=true
            done
        done
        [[ "$matched" == true ]] || return 1
    fi
    return 0
}

list_recommended_presets() {
    local filter_providers="$1" filter_clients="$2"
    local line id name base_url model clients key_url note
    local fc=",${filter_clients//[[:space:]]/},"
    local hermes_only=false
    [[ -n "$filter_clients" && "$fc" == ",hermes," ]] && hermes_only=true

    echo "推荐预设（免费/有免费层级，额度与模型可用性以平台当前政策为准）："
    echo ""

    if [[ "$hermes_only" == true ]]; then
        printf '%-12s %-14s %-28s %-46s %-14s %s\n' "ID" "PROVIDER" "MODEL" "BASE_URL" "HERMES" "KEY"
        printf '%-12s %-14s %-28s %-46s %-14s %s\n' "------------" "--------------" "----------------------------" "----------------------------------------------" "--------------" "------------------------------"
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            preset_matches_filters "$line" "$filter_providers" "$filter_clients" || continue
            id=$(preset_field "$line" 1)
            name=$(preset_field "$line" 2)
            base_url=$(preset_field "$line" 3)
            model=$(preset_field "$line" 4)
            key_url=$(preset_field "$line" 6)
            note=$(preset_field "$line" 7)
            [[ -z "$base_url" ]] && base_url="-"
            [[ -z "$model" ]] && model="-"
            local hp="openai-api"
            [[ "$id" == "nvidia" ]] && hp="nvidia"
            printf '%-12s %-14s %-28s %-46s %-14s %s\n' "$id" "$name" "$model" "$base_url" "$hp" "$key_url"
            printf '  %s\n' "$note"
        done < <(recommended_presets_tsv)
        echo ""
        echo "Hermes 说明："
        echo "  - 推荐用 --preset <id> -k <KEY> --clients hermes；NVIDIA 预设会自动设置 --hermes-provider nvidia"
        echo "  - 模型 ID 需以平台控制台/ /v1/models 为准；Hermes 无可用模型时优先检查 model/base_url/key"
        echo ""
        echo "用法: $0 --preset <id> -k <KEY> --clients hermes [--model ...]"
        return 0
    fi

    printf '%-12s %-18s %-18s %-34s %s\n' "ID" "CLIENTS" "MODEL" "BASE_URL" "KEY/NOTE"
    printf '%-12s %-18s %-18s %-34s %s\n' "------------" "------------------" "------------------" "----------------------------------" "------------------------------"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        preset_matches_filters "$line" "$filter_providers" "$filter_clients" || continue
        id=$(preset_field "$line" 1)
        name=$(preset_field "$line" 2)
        base_url=$(preset_field "$line" 3)
        model=$(preset_field "$line" 4)
        clients=$(preset_field "$line" 5)
        key_url=$(preset_field "$line" 6)
        note=$(preset_field "$line" 7)
        [[ -z "$base_url" ]] && base_url="-"
        [[ -z "$model" ]] && model="-"
        printf '%-12s %-18s %-18s %-34s %s\n' "$id" "$clients" "$model" "$base_url" "$key_url"
        printf '  %-10s %s\n' "" "$note"
    done < <(recommended_presets_tsv)

    if [[ -z "$filter_clients" || "$fc" == *",opencode,"* ]]; then
        echo ""
        echo "OpenCode 已内置免费模型（本机 opencode models 检测）："
        if command_exists opencode; then
            opencode models 2>/dev/null | grep -E '(-free$|opencode/)' | sed 's/^/  - /' || echo "  - (未检测到)"
        else
            echo "  - opencode 未安装或不在 PATH"
        fi
    fi
    if [[ -n "$filter_clients" && "$fc" == *",hermes,"* ]]; then
        echo ""
        echo "Hermes 说明："
        echo "  - Hermes 通过 OpenAI-compatible provider 接入；推荐使用 --preset openrouter/groq/gemini/nvidia"
        echo "  - NVIDIA 官方接口需 --hermes-provider nvidia（--preset nvidia 默认已设置）"
        echo "  - 模型 ID 需以平台控制台/ /v1/models 为准；Hermes 无可用模型时优先检查 model/base_url/key"
    fi
    echo ""
    echo "用法: $0 --preset <id> -k <KEY> [--clients ...] [--model ...]"
}

client_enabled() {
    local clients="$1"
    local target="$2"
    local client
    local normalized
    local -a client_list
    normalized="${clients//[[:space:]]/}"

    IFS=',' read -r -a client_list <<< "$normalized"
    for client in "${client_list[@]}"; do
        [[ "$client" == "$target" ]] && return 0
    done
    return 1
}

normalize_clients() {
    local clients="${1//[[:space:]]/}"
    local client out="" seen=","
    local -a client_list
    IFS=',' read -r -a client_list <<< "$clients"
    for client in "${client_list[@]}"; do
        [[ -z "$client" ]] && continue
        [[ "$seen" == *",$client,"* ]] && continue
        seen+="${client},"
        out+="${out:+,}${client}"
    done
    printf '%s' "$out"
}

extract_provider_name() {
    local url="$1"
    local host labels_count
    local -a labels

    host="${url#https://}"
    host="${host#http://}"
    host="${host#*@}"
    host="${host%%/*}"
    host="${host%%:*}"
    host="${host#www.}"

    IFS='.' read -r -a labels <<< "$host"
    labels_count=${#labels[@]}

    if (( labels_count >= 3 )) && [[ "${labels[0]}" =~ ^(api|gateway|openai|llm|models)$ ]]; then
        printf '%s\n' "${labels[1]}"
    elif (( labels_count >= 1 )); then
        printf '%s\n' "${labels[0]}"
    else
        printf 'custom\n'
    fi
}

provider_home_for() {
    local provider_name="$1"
    local home_suffix="$provider_name"

    if [[ "$home_suffix" == codex-* || "$home_suffix" == codex_* ]]; then
        home_suffix="${home_suffix#codex[-_]}"
    fi

    printf '%s/.codex-%s' "$HOME" "$home_suffix"
}

assert_safe_codex_home() {
    local codex_home="$1"
    local safe_home default_home

    safe_home=$(expand_home_path "$codex_home")
    default_home=$(expand_home_path "$DEFAULT_CODEX_DIR")

    if [[ -z "$safe_home" || "$safe_home" == "/" || "$safe_home" == "$HOME" ]]; then
        error "拒绝使用危险 CODEX_HOME: ${codex_home}"
        exit 1
    fi

    if [[ "$safe_home" == "$default_home" ]]; then
        error "拒绝写入默认 CODEX_HOME: ${DEFAULT_CODEX_DIR}"
        error "Codex App 使用默认 ~/.codex；自定义 Codex CLI provider 必须使用隔离目录，例如 ~/.codex-token173。"
        exit 1
    fi
}

key_env_for() {
    local provider_name="$1"
    local suffix
    suffix=$(printf '%s' "$provider_name" | tr '[:lower:]-' '[:upper:]_')
    printf 'API_KEY_%s' "$suffix"
}

read_saved_provider_key() {
    # 只解析配置数据，不 source/eval 用户的 rc 或 .env；stdout 仅供调用方捕获。
    local provider_name="$1" key_name="$2"
    local opencode_path codex_path
    opencode_path=$(expand_home_path "${opencode_config:-${HOME}/.config/opencode/opencode.json}")
    codex_path=$(expand_home_path "${codex_home:-$(provider_home_for "$provider_name")}")
    python3 - "$provider_name" "$key_name" "$opencode_path" "$codex_path" "${clients:-}" <<'PY'
import json, os, re, shlex, sys
from pathlib import Path

provider, key_name, opencode_path, codex_path, clients = sys.argv[1:]
home = Path.home()

def literal(value):
    if not isinstance(value, str) or not value or any(c in value for c in "\r\n\x00"):
        return ""
    match = re.fullmatch(r"\{env:([A-Za-z_][A-Za-z0-9_]*)\}", value)
    if match:
        return os.environ.get(match[1], "")
    match = re.fullmatch(r"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))", value)
    if match:
        return os.environ.get(match[1] or match[2], "")
    if value.startswith("{file:"):
        return ""
    return value

def assignment(text, name):
    value = ""
    for line in text.splitlines():
        match = re.match(r"^\s*(?:export\s+)?" + re.escape(name) + r"\s*=\s*(.*)$", line)
        if match:
            try:
                raw = match[1].rstrip()
                if raw.endswith("\\"):
                    raw = raw[:-1]
                parts = shlex.split(raw, comments=True)
                if len(parts) == 1:
                    value = literal(parts[0])
            except ValueError:
                pass
    return value

def opencode_key():
    path = Path(opencode_path)
    if not path.is_file():
        return ""
    cfg = json.loads(path.read_text(encoding="utf-8"))
    entry = cfg.get("providers", {}).get(provider, {})
    value = literal(entry.get("settings", {}).get("apiKey", ""))
    if value:
        return value
    # 标准 provider 段（内置 provider 的 apiKey 覆盖）
    return literal((cfg.get("provider", {}).get(provider, {}).get("options") or {}).get("apiKey", ""))

def cyberstrike_key():
    path = home / ".config/cyberstrike/cyberstrike.json"
    if not path.is_file():
        return ""
    cfg = json.loads(path.read_text(encoding="utf-8"))
    entry = cfg.get("provider", {}).get(provider, {})
    return literal((entry.get("options") or {}).get("apiKey", ""))

def hermes_key():
    env_path = home / ".hermes/.env"
    if not env_path.is_file():
        return ""
    name = key_name
    cfg_path = home / ".hermes/config.yaml"
    if cfg_path.is_file():
        try:
            import yaml
            cfg = yaml.safe_load(cfg_path.read_text(encoding="utf-8")) or {}
            name = cfg.get("providers", {}).get(provider, {}).get("key_env") or key_name
        except Exception:
            # 旧配置或缺少 YAML 解析器时，仍可读取本脚本约定的凭据变量。
            pass
    return assignment(env_path.read_text(encoding="utf-8"), name)

def codex_key():
    path = Path(codex_path) / "auth.json"
    return literal(json.loads(path.read_text(encoding="utf-8")).get("OPENAI_API_KEY", "")) if path.is_file() else ""

def wrapper_key():
    start, end = f"# >>> ai-provider: {provider} >>>", f"# <<< ai-provider: {provider} <<<"
    for filename in (".zshrc", ".bashrc"):
        path = home / filename
        if path.is_file():
            text = path.read_text(encoding="utf-8")
            if start in text and end in text:
                block = text.split(start, 1)[1].split(end, 1)[0]
                value = assignment(block, key_name) or assignment(block, "OPENAI_API_KEY")
                if value:
                    return value
    return ""

readers = {"opencode": opencode_key, "cyberstrike": cyberstrike_key, "hermes": hermes_key, "codex": codex_key}
# 优先本次所选客户端，再尝试同 provider 的其他客户端；不额外保存一份密钥。
order = list(dict.fromkeys(clients.split(",") + ["opencode", "cyberstrike", "hermes", "codex", "wrapper"]))
for client in order:
    try:
        value = readers.get(client, wrapper_key)()
    except (OSError, ValueError, TypeError, AttributeError):
        value = ""
    if value:
        sys.stdout.write(value)
        break
PY
}

provider_env_prefix_for() {
    local provider_name="$1"
    local suffix
    suffix=$(printf '%s' "$provider_name" | tr '[:lower:]-' '[:upper:]_')
    printf 'AI_%s' "$suffix"
}

claude_base_url_for() {
    local base_url="$1"
    local claude_base_url
    claude_base_url="${base_url%/}"

    if [[ "$claude_base_url" == */v1 ]]; then
        claude_base_url="${claude_base_url%/v1}"
    fi

    printf '%s' "$claude_base_url"
}

qwen_home_for() {
    local provider_name="$1"
    printf '%s/.qwen-%s' "$HOME" "$provider_name"
}

qwen_home_expr_for() {
    local provider_name="$1"
    local qwen_home="$2"
    local default_home
    qwen_home=$(expand_home_path "$qwen_home")
    default_home=$(qwen_home_for "$provider_name")

    if [[ "$qwen_home" == "$default_home" ]]; then
        printf '"$HOME/.qwen-%s"' "$provider_name"
    else
        home_path_expr_for "$qwen_home"
    fi
}

home_path_expr_for() {
    local path="$1"

    if [[ "$path" == "$HOME"/* ]]; then
        printf '"$HOME/%s"' "${path#"$HOME"/}"
    else
        shell_double_quote "$path"
    fi
}

codex_home_expr_for() {
    local provider_name="$1"
    local codex_home="$2"
    local default_home
    codex_home=$(expand_home_path "$codex_home")
    default_home=$(provider_home_for "$provider_name")

    if [[ "$codex_home" == "$default_home" ]]; then
        home_path_expr_for "$default_home"
    else
        home_path_expr_for "$codex_home"
    fi
}

detect_shell() {
    if [[ -n "${ZSH_VERSION:-}" ]] || [[ "${SHELL:-}" == */zsh ]]; then
        printf 'zsh\n'
    elif [[ -n "${BASH_VERSION:-}" ]] || [[ "${SHELL:-}" == */bash ]]; then
        printf 'bash\n'
    else
        printf 'unknown\n'
    fi
}

get_rc_file() {
    local shell_type="$1"

    case "$shell_type" in
        zsh)
            printf '%s\n' "$ZSHRC"
            ;;
        bash)
            printf '%s\n' "$BASHRC"
            ;;
        *)
            if [[ -f "$ZSHRC" ]]; then
                printf '%s\n' "$ZSHRC"
            elif [[ -f "$BASHRC" ]]; then
                printf '%s\n' "$BASHRC"
            else
                printf '%s\n' "$ZSHRC"
            fi
            ;;
    esac
}

generate_config_toml() {
    local provider_name="$1"
    local base_url="$2"
    local model="$3"
    local reasoning_effort="$4"
    local wire_api="$5"
    local project_dir="${6:-}"

    local provider_name_toml base_url_toml model_toml reasoning_toml wire_api_toml
    provider_name_toml=$(toml_escape "$provider_name")
    base_url_toml=$(toml_escape "$base_url")
    model_toml=$(toml_escape "$model")
    reasoning_toml=$(toml_escape "$reasoning_effort")
    wire_api_toml=$(toml_escape "$wire_api")

    cat <<EOF
model_provider = "${provider_name_toml}"
model = "${model_toml}"
model_reasoning_effort = "${reasoning_toml}"
disable_response_storage = true
personality = "pragmatic"

[model_providers.${provider_name}]
name = "${provider_name_toml}"
base_url = "${base_url_toml}"
wire_api = "${wire_api_toml}"
requires_openai_auth = false
EOF

    if [[ -n "$project_dir" ]]; then
        local project_dir_toml
        project_dir_toml=$(toml_escape "$project_dir")
        cat <<EOF

[projects."${project_dir_toml}"]
trust_level = "trusted"
EOF
    fi
}

generate_auth_json() {
    local api_key="$1"
    local api_key_json
    api_key_json=$(json_escape "$api_key")

    cat <<EOF
{
  "auth_mode": "apikey",
  "OPENAI_API_KEY": "${api_key_json}"
}
EOF
}

ensure_custom_home() {
    local codex_home="$1"

    assert_safe_codex_home "$codex_home"
    mkdir -p "$codex_home" "$codex_home/log"
    chmod 700 "$codex_home"
}

write_custom_config() {
    local codex_home="$1"
    local provider_name="$2"
    local base_url="$3"
    local model="$4"
    local reasoning_effort="$5"
    local wire_api="$6"
    local project_dir="$7"

    local config_file="${codex_home}/config.toml"
    local tmp_file="${config_file}.tmp.$$"
    local backup_file
    local project_dir_toml current_project_section

    project_dir_toml=$(toml_escape "$project_dir")
    current_project_section="[projects.\"${project_dir_toml}\"]"

    generate_config_toml "$provider_name" "$base_url" "$model" "$reasoning_effort" "$wire_api" "$project_dir" > "$tmp_file"
    if [[ -f "$config_file" ]]; then
        awk -v current_project="$current_project_section" '
            function starts_section(line) { return line ~ /^\[/ }
            function starts_project(line) { return line ~ /^\[projects\."/ }
            function starts_mcp(line) { return line ~ /^\[mcp_servers\./ }
            function starts_tui(line) { return line ~ /^\[tui\./ }

            starts_section($0) {
                keep = (starts_project($0) && $0 != current_project) || starts_mcp($0) || starts_tui($0)
                pending_blank = 0
                if (keep) {
                    print ""
                    print
                }
                next
            }

            keep {
                if ($0 == "") {
                    pending_blank = 1
                    next
                }
                if (pending_blank) {
                    print ""
                    pending_blank = 0
                }
                print
            }
        ' "$config_file" >> "$tmp_file"
    fi
    chmod 600 "$tmp_file"

    if [[ -f "$config_file" ]] && cmp -s "$tmp_file" "$config_file"; then
        rm -f "$tmp_file"
        success "配置文件未变化: $config_file"
        return
    fi

    if [[ -f "$config_file" ]]; then
        backup_file="${config_file}.backup.$(date +%Y%m%d_%H%M%S)"
        cp "$config_file" "$backup_file"
        rotate_backups "$config_file" "${AI_PROVIDER_BACKUP_KEEP:-3}"
        info "备份旧配置: $backup_file"
    fi

    mv "$tmp_file" "$config_file"
    success "写入配置文件: $config_file"
}

write_custom_auth() {
    local codex_home="$1"
    local api_key="$2"

    local auth_file="${codex_home}/auth.json"
    local tmp_file="${auth_file}.tmp.$$"
    local backup_file

    generate_auth_json "$api_key" > "$tmp_file"
    chmod 600 "$tmp_file"

    if [[ -f "$auth_file" ]] && cmp -s "$tmp_file" "$auth_file"; then
        rm -f "$tmp_file"
        success "认证文件未变化: $auth_file"
        return
    fi

    if [[ -f "$auth_file" ]]; then
        backup_file="${auth_file}.backup.$(date +%Y%m%d_%H%M%S)"
        cp "$auth_file" "$backup_file"
        rotate_backups "$auth_file" "${AI_PROVIDER_BACKUP_KEEP:-3}"
        info "备份旧认证文件: $backup_file"
    fi

    mv "$tmp_file" "$auth_file"
    success "写入认证文件: $auth_file"
}

write_aider_config() {
    local model="$1"
    local context_window="$2"
    local max_input_tokens="$3"
    local max_output_tokens="$4"
    local metadata_file="$5"
    local settings_file="$6"

    local metadata_dir settings_dir tmp_file model_key
    model_key="openai/${model}"
    metadata_dir=$(dirname "$metadata_file")
    settings_dir=$(dirname "$settings_file")
    mkdir -p "$metadata_dir" "$settings_dir"

    tmp_file="${metadata_file}.tmp.$$"
    if [[ -f "$metadata_file" ]]; then
        jq \
            --arg model_key "$model_key" \
            --argjson context_window "$context_window" \
            --argjson max_input_tokens "$max_input_tokens" \
            --argjson max_output_tokens "$max_output_tokens" \
            '. + {($model_key): {
                "max_tokens": $context_window,
                "max_input_tokens": $max_input_tokens,
                "max_output_tokens": $max_output_tokens,
                "input_cost_per_token": 0,
                "output_cost_per_token": 0,
                "litellm_provider": "openai",
                "mode": "chat"
            }}' "$metadata_file" > "$tmp_file"
    else
        jq -n \
            --arg model_key "$model_key" \
            --argjson context_window "$context_window" \
            --argjson max_input_tokens "$max_input_tokens" \
            --argjson max_output_tokens "$max_output_tokens" \
            '{($model_key): {
                "max_tokens": $context_window,
                "max_input_tokens": $max_input_tokens,
                "max_output_tokens": $max_output_tokens,
                "input_cost_per_token": 0,
                "output_cost_per_token": 0,
                "litellm_provider": "openai",
                "mode": "chat"
            }}' > "$tmp_file"
    fi
    chmod 600 "$tmp_file"
    if [[ -f "$metadata_file" ]] && cmp -s "$tmp_file" "$metadata_file"; then
        rm -f "$tmp_file"
        success "Aider 元数据未变化: $metadata_file"
    else
        mv "$tmp_file" "$metadata_file"
        success "写入 Aider 元数据: $metadata_file"
    fi

    tmp_file="${settings_file}.tmp.$$"
    if [[ -f "$settings_file" ]]; then
        awk -v model_key="$model_key" '
            /^- name:[[:space:]]*/ {
                if ($0 == "- name: " model_key) {
                    skip = 1
                    next
                }
                skip = 0
            }
            !skip { print }
        ' "$settings_file" > "$tmp_file"
        awk '
            NF { for (i = 0; i < blank; i++) print ""; blank = 0; print; next }
            { blank++ }
        ' "$tmp_file" > "${tmp_file}.normalized"
        mv "${tmp_file}.normalized" "$tmp_file"
        [[ -s "$tmp_file" ]] && printf '\n' >> "$tmp_file"
    else
        : > "$tmp_file"
    fi
    cat >> "$tmp_file" <<EOF
- name: ${model_key}
  edit_format: diff
  weak_model_name: ${model_key}
  use_repo_map: false
  lazy: true
  reminder: sys
  examples_as_sys_msg: true
  extra_params:
    max_tokens: ${max_output_tokens}
    temperature: 0.2
EOF
    chmod 600 "$tmp_file"
    if [[ -f "$settings_file" ]] && cmp -s "$tmp_file" "$settings_file"; then
        rm -f "$tmp_file"
        success "Aider 模型设置未变化: $settings_file"
    else
        mv "$tmp_file" "$settings_file"
        success "写入 Aider 模型设置: $settings_file"
    fi
}

write_qwen_config() {
    local provider_name="$1"
    local key_env="$2"
    local base_url="$3"
    local model="$4"
    local context_window="$5"
    local max_output_tokens="$6"
    local qwen_home="$7"
    local qwen_timeout_ms="$8"

    local settings_file tmp_file qwen_display_name
    settings_file="${qwen_home}/settings.json"
    qwen_display_name=$(printf '%s' "$model" | awk 'BEGIN { FS="[-_ ]+"; OFS=" " } { for (i = 1; i <= NF; i++) { $i = toupper(substr($i, 1, 1)) substr($i, 2) } print }')
    mkdir -p "$qwen_home"
    chmod 700 "$qwen_home"

    tmp_file="${settings_file}.tmp.$$"
    if [[ -f "$settings_file" ]]; then
        jq \
            --arg key_env "$key_env" \
            --arg base_url "$base_url" \
            --arg model "$model" \
            --arg qwen_display_name "$qwen_display_name" \
            --argjson context_window "$context_window" \
            --argjson max_output_tokens "$max_output_tokens" \
            --argjson qwen_timeout_ms "$qwen_timeout_ms" \
            '
            def provider: {
                "id": $model,
                "name": $qwen_display_name,
                "envKey": $key_env,
                "baseUrl": $base_url,
                "generationConfig": {
                    "timeout": $qwen_timeout_ms,
                    "contextWindowSize": $context_window,
                    "maxOutputTokens": $max_output_tokens,
                    "samplingParams": {
                        "max_tokens": $max_output_tokens,
                        "temperature": 0.2,
                        "top_p": 0.8
                    },
                    "temperature": 0.2,
                    "topP": 0.8,
                    "extra_body": {
                        "chat_template_kwargs": {
                            "enable_thinking": false
                        }
                    }
                }
            };
            .["$version"] = (.["$version"] // 4)
            | .env = ((.env // {}) + {($key_env): ("$" + $key_env)})
            | .model = {
                "name": $model,
                "skipStartupContext": true,
                "skipNextSpeakerCheck": true,
                "skipLoopDetection": true,
                "generationConfig": {
                    "timeout": $qwen_timeout_ms,
                    "contextWindowSize": $context_window,
                    "maxOutputTokens": $max_output_tokens,
                    "samplingParams": {
                        "max_tokens": $max_output_tokens,
                        "temperature": 0.2,
                        "top_p": 0.8
                    },
                    "temperature": 0.2,
                    "topP": 0.8,
                    "extra_body": {
                        "chat_template_kwargs": {
                            "enable_thinking": false
                        }
                    }
                }
            }
            | .modelProviders = (.modelProviders // {})
            | .modelProviders.openai = [provider]
            | .mcpServers = {}
            | del(.contentGenerator)
            | .memory = ((.memory // {}) + {
                "enableManagedAutoMemory": false,
                "enableManagedAutoDream": false,
                "enableAutoSkill": false
            })
            | .security = ((.security // {}) + {"auth": ((.security.auth // {}) + {"selectedType": "openai"})})
            | .telemetry = ((.telemetry // {}) + {"enabled": false})
            | .privacy = ((.privacy // {}) + {"usageStatisticsEnabled": false})
            ' "$settings_file" > "$tmp_file"
    else
        jq -n \
            --arg key_env "$key_env" \
            --arg base_url "$base_url" \
            --arg model "$model" \
            --arg qwen_display_name "$qwen_display_name" \
            --argjson context_window "$context_window" \
            --argjson max_output_tokens "$max_output_tokens" \
            --argjson qwen_timeout_ms "$qwen_timeout_ms" \
            '{
                "$version": 4,
                "env": {($key_env): ("$" + $key_env)},
                "model": {
                    "name": $model,
                    "skipStartupContext": true,
                    "skipNextSpeakerCheck": true,
                    "skipLoopDetection": true,
                    "generationConfig": {
                        "timeout": $qwen_timeout_ms,
                        "contextWindowSize": $context_window,
                        "maxOutputTokens": $max_output_tokens,
                        "samplingParams": {
                            "max_tokens": $max_output_tokens,
                            "temperature": 0.2,
                            "top_p": 0.8
                        },
                        "temperature": 0.2,
                        "topP": 0.8,
                        "extra_body": {
                            "chat_template_kwargs": {
                                "enable_thinking": false
                            }
                        }
                    }
                },
                "modelProviders": {
                    "openai": [{
                        "id": $model,
                        "name": $qwen_display_name,
                        "envKey": $key_env,
                        "baseUrl": $base_url,
                        "generationConfig": {
                            "timeout": $qwen_timeout_ms,
                            "contextWindowSize": $context_window,
                            "maxOutputTokens": $max_output_tokens,
                            "samplingParams": {
                                "max_tokens": $max_output_tokens,
                                "temperature": 0.2,
                                "top_p": 0.8
                            },
                            "temperature": 0.2,
                            "topP": 0.8,
                            "extra_body": {
                                "chat_template_kwargs": {
                                    "enable_thinking": false
                                }
                            }
                        }
                    }]
                },
                "mcpServers": {},
                "memory": {
                    "enableManagedAutoMemory": false,
                    "enableManagedAutoDream": false,
                    "enableAutoSkill": false
                },
                "security": {"auth": {"selectedType": "openai"}},
                "telemetry": {"enabled": false},
                "privacy": {"usageStatisticsEnabled": false}
            }' > "$tmp_file"
    fi
    chmod 600 "$tmp_file"
    if [[ -f "$settings_file" ]] && cmp -s "$tmp_file" "$settings_file"; then
        rm -f "$tmp_file"
        success "Qwen 配置未变化: $settings_file"
    else
        mv "$tmp_file" "$settings_file"
        success "写入 Qwen 配置: $settings_file"
    fi
}

canonicalize_provider_models() {
    local file="$1" format="$2" provider="$3" base_url="$4" catalog="$5"
    [[ "$base_url" == "https://api-maas.teleai.com.cn/v1" && "${catalog_verified:-false}" == true ]] || return 0
    python3 - "$file" "$format" "$provider" "$catalog" <<'PY'
import json, sys
from collections import defaultdict
path, fmt, provider, catalog = sys.argv[1:]
if fmt == "yaml":
    import yaml
    load, dump = yaml.safe_load, lambda value: yaml.safe_dump(value, allow_unicode=True, sort_keys=False)
else:
    load, dump = json.loads, lambda value: json.dumps(value, ensure_ascii=False, indent=2) + "\n"
with open(path, encoding="utf-8") as f:
    cfg = load(f.read())
models = cfg.get("providers", {}).get(provider, {}).get("models", {})
groups = defaultdict(set)
for model in json.loads(catalog):
    groups[model.casefold()].add(model)
aliases = {old: next(iter(groups[old.casefold()])) for old in models
           if len(groups[old.casefold()]) == 1 and old not in groups[old.casefold()]}
def merge(old, current):
    result = dict(old)
    for key, value in current.items():
        result[key] = merge(result[key], value) if isinstance(result.get(key), dict) and isinstance(value, dict) else value
    return result
for old, canonical in aliases.items():
    previous, current = models.pop(old), models.get(canonical, {})
    if isinstance(previous, dict) and isinstance(current, dict):
        combined = merge(previous, current)
        if previous.get("name") not in (None, old) and current.get("name") == canonical:
            combined["name"] = previous["name"]
        models[canonical] = combined
    else:
        models.setdefault(canonical, previous)
def references(value, in_provider=False):
    if isinstance(value, dict):
        for key, item in value.items():
            if key in ("model", "default", "default_model", "small_model", "smallModel", "fallback_model") and isinstance(item, str):
                if in_provider and item in aliases:
                    value[key] = aliases[item]
                elif item.startswith(provider + "/") and item[len(provider)+1:] in aliases:
                    value[key] = provider + "/" + aliases[item[len(provider)+1:]]
            references(value[key], in_provider)
    elif isinstance(value, list):
        for item in value:
            references(item, in_provider)
if aliases:
    references(cfg)
    references(cfg["providers"][provider], True)
    if fmt == "yaml" and isinstance(cfg.get("model"), dict) and cfg["model"].get("provider") == "custom:" + provider:
        references(cfg["model"], True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(dump(cfg))
PY
}

write_hermes_config() {
    local provider_name="$1"
    local key_env="$2"
    local base_url="$3"
    local model="$4"
    local hermes_provider="$5"
    local api_key="$6"
    local models_json="${7:-[]}"

    command_exists python3 || { error "配置 hermes client 需要 python3"; exit 1; }

    local hermes_home="${HOME}/.hermes"
    local config_file="$hermes_home/config.yaml"
    local tmp_file="${config_file}.tmp.$$"
    local env_file="$hermes_home/.env"
    local env_tmp_file="${env_file}.tmp.$$"
    local backup_file=""

    mkdir -p "$hermes_home"

    # Hermes 原生支持多 provider。OpenAI-compatible 端点使用 named custom provider：
    # providers.<name>.api/key_env/default_model，并把 model.provider 指向 custom:<name>。
    # NVIDIA 官方等特殊 provider 保留传入值并直接写入 model.provider。
    local hermes_cfg_provider="$hermes_provider"
    local model_provider_ref=""
    if [[ "$hermes_cfg_provider" == "openai-api" || "$hermes_cfg_provider" == "openai" || "$hermes_cfg_provider" == custom ]]; then
        hermes_cfg_provider="custom"
    fi
    model_provider_ref=$(hermes_provider_ref "$provider_name" "$hermes_provider")

    if ! HERMES_CONFIG_FILE="$config_file" \
         HERMES_PROVIDER_NAME="$provider_name" \
         HERMES_KEY_ENV="$key_env" \
         HERMES_BASE_URL="$base_url" \
         HERMES_MODEL="$model" \
         HERMES_MODELS_JSON="$models_json" \
         HERMES_CFG_PROVIDER="$hermes_cfg_provider" \
         HERMES_MODEL_PROVIDER_REF="$model_provider_ref" \
         HERMES_API_KEY="$api_key" \
         HERMES_ENV_FILE="$env_file" \
         HERMES_ENV_TMP_FILE="$env_tmp_file" \
         python3 - <<'PY' > "$tmp_file"
import copy, json, os, re, shlex, sys
try:
    import yaml
except Exception as e:
    print(f"PyYAML required: {e}", file=sys.stderr)
    sys.exit(2)

path = os.environ["HERMES_CONFIG_FILE"]
provider_name = os.environ["HERMES_PROVIDER_NAME"]
key_env = os.environ["HERMES_KEY_ENV"]
base_url = os.environ["HERMES_BASE_URL"]
model = os.environ["HERMES_MODEL"]
cfg_provider = os.environ["HERMES_CFG_PROVIDER"]
model_provider_ref = os.environ["HERMES_MODEL_PROVIDER_REF"]

cfg = {}
original_text = ""
if os.path.exists(path):
    with open(path, "r", encoding="utf-8") as f:
        original_text = f.read()
        loaded = yaml.safe_load(original_text)
    if isinstance(loaded, dict):
        cfg = loaded
    elif loaded is None:
        cfg = {}
    else:
        print(f"Unexpected config format in {path}", file=sys.stderr)
        sys.exit(3)

original_cfg = copy.deepcopy(cfg)

if cfg_provider == "custom":
    providers = cfg.get("providers")
    if not isinstance(providers, dict):
        providers = {}
    entry = providers.get(provider_name)
    if not isinstance(entry, dict):
        entry = {}
    entry["api"] = base_url
    entry["key_env"] = key_env
    entry["default_model"] = model
    model_entries = entry.get("models", {})
    if isinstance(model_entries, str):
        model_entries = {model_entries: {}}
    if isinstance(model_entries, list):
        model_entries = {m if isinstance(m, str) else m["id"]: ({} if isinstance(m, str) else m)
                         for m in model_entries if isinstance(m, str) or (isinstance(m, dict) and isinstance(m.get("id"), str))}
    if not isinstance(model_entries, dict):
        model_entries = {}
    for model_id in json.loads(os.environ["HERMES_MODELS_JSON"]) + [model]:
        model_entries.setdefault(model_id, {})
    entry["models"] = model_entries
    providers[provider_name] = entry
    cfg["providers"] = providers

model_cfg = cfg.get("model")
if not isinstance(model_cfg, dict):
    model_cfg = {}
model_cfg["provider"] = model_provider_ref
model_cfg["default"] = model
model_cfg["base_url"] = base_url
model_cfg["key_env"] = key_env
cfg["model"] = model_cfg

env_path = os.environ["HERMES_ENV_FILE"]
env_text = open(env_path, encoding="utf-8").read() if os.path.exists(env_path) else ""
assignment = re.compile(r'^[ \t]*(?:export[ \t]+)?' + re.escape(key_env) + r'[ \t]*=(.*)$', re.M)
replacement = key_env + "=" + json.dumps(os.environ["HERMES_API_KEY"], ensure_ascii=False)
matches = list(assignment.finditer(env_text))
unchanged = False
if matches:
    try:
        values = [shlex.split(match.group(1), comments=True) for match in matches]
        unchanged = all(parts == [os.environ["HERMES_API_KEY"]] for parts in values)
    except ValueError:
        pass
if unchanged:
    pass
elif matches:
    env_text = assignment.sub(lambda _: replacement, env_text)
else:
    env_text = env_text.rstrip("\n") + ("\n" if env_text else "") + replacement + "\n"
with open(os.environ["HERMES_ENV_TMP_FILE"], "w", encoding="utf-8") as f:
    f.write(env_text)

if original_text and cfg == original_cfg:
    sys.stdout.write(original_text)
else:
    yaml.safe_dump(cfg, sys.stdout, allow_unicode=True, sort_keys=False)
PY
    then
        rm -f "$tmp_file" "$env_tmp_file"
        error "写入 Hermes 配置失败: ${config_file}（需要 python3 + PyYAML）"
        exit 1
    fi

    canonicalize_provider_models "$tmp_file" yaml "$provider_name" "$base_url" "$models_json"
    chmod 600 "$tmp_file" "$env_tmp_file"
    if [[ -f "$env_file" ]] && cmp -s "$env_tmp_file" "$env_file"; then
        rm -f "$env_tmp_file"
    else
        if [[ -f "$env_file" ]]; then
            backup_file="${env_file}.backup.$(date +%Y%m%d_%H%M%S)"
            cp "$env_file" "$backup_file"
            rotate_backups "$env_file" "${AI_PROVIDER_BACKUP_KEEP:-3}"
            info "备份 Hermes 凭据文件: $backup_file"
        fi
        mv "$env_tmp_file" "$env_file"
        success "Hermes 凭据已保存: $env_file"
    fi
    if [[ -f "$config_file" ]] && cmp -s "$tmp_file" "$config_file"; then
        rm -f "$tmp_file"
        success "Hermes 配置未变化: $config_file"
    else
        if [[ -f "$config_file" ]]; then
            backup_file="${config_file}.backup.$(date +%Y%m%d_%H%M%S)"
            cp "$config_file" "$backup_file"
            rotate_backups "$config_file" "${AI_PROVIDER_BACKUP_KEEP:-3}"
            info "备份 Hermes 配置: $backup_file"
        fi
        mv "$tmp_file" "$config_file"
        success "写入 Hermes 配置: $config_file (providers.${provider_name}, model.provider=${model_provider_ref})"
    fi
}

opencode_config_expr_for() {
    local path="$1"
    path=$(expand_home_path "$path")
    if [[ "$path" == "$HOME"/* ]]; then
        printf '"$HOME/%s"' "${path#"$HOME"/}"
    else
        shell_double_quote "$path"
    fi
}

write_opencode_config() {
    local provider_name="$1"
    local base_url="$2"
    local api_key="$3"
    local model="$4"
    local opencode_config="$5"
    local models_json="${6:-[]}"

    command_exists jq || { error "配置 opencode client 需要 jq"; exit 1; }

    opencode_config=$(expand_home_path "$opencode_config")
    local config_dir tmp_file backup_file
    config_dir=$(dirname "$opencode_config")
    mkdir -p "$config_dir"

    tmp_file="${opencode_config}.tmp.$$"
    if [[ -f "$opencode_config" ]]; then
        jq --argjson models "$models_json" --arg pn "$provider_name" --arg base "$base_url" --arg key "$api_key" --arg model "$model" '.providers = (.providers // {}) |
             .providers[$pn] = ((.providers[$pn] // {}) + {
                "name": (.providers[$pn].name // $pn),
                "env": [("API_KEY_" + ($pn | gsub("-"; "_") | ascii_upcase))],
                "package": "@opencode/ai/providers/openai-compatible",
                "settings": ((.providers[$pn].settings // {}) + {
                    "baseURL": $base,
                    "apiKey": $key
                }),
                "models": (reduce ($models + [$model])[] as $id ((.providers[$pn].models // {});
                    .[$id] = ((.[$id] // {}) + {"name": (.[$id].name // $id)})))
             })' "$opencode_config" > "$tmp_file" || { rm -f "$tmp_file"; error "写入 OpenCode 配置失败: $opencode_config"; exit 1; }
    else
        jq -n --argjson models "$models_json" --arg pn "$provider_name" --arg base "$base_url" --arg key "$api_key" --arg model "$model" '{
                "$schema": "https://opencode.ai/config.json",
                "providers": {
                    ($pn): {
                        "name": $pn,
                        "env": [("API_KEY_" + ($pn | gsub("-"; "_") | ascii_upcase))],
                        "package": "@opencode/ai/providers/openai-compatible",
                        "settings": {
                            "baseURL": $base,
                            "apiKey": $key
                        },
                        "models": (reduce ($models + [$model])[] as $id ({}; .[$id] = {"name": $id}))
                    }
                }
            }' > "$tmp_file"
    fi

    canonicalize_provider_models "$tmp_file" json "$provider_name" "$base_url" "$models_json"
    chmod 600 "$tmp_file"
    if [[ -f "$opencode_config" ]] && jq -e --slurpfile candidate "$tmp_file" '. == $candidate[0]' "$opencode_config" >/dev/null; then
        rm -f "$tmp_file"
        success "OpenCode 配置未变化: $opencode_config"
        return
    fi

    if [[ -f "$opencode_config" ]]; then
        backup_file="${opencode_config}.backup.$(date +%Y%m%d_%H%M%S)"
        cp "$opencode_config" "$backup_file"
        rotate_backups "$opencode_config" "${AI_PROVIDER_BACKUP_KEEP:-3}"
        info "备份 OpenCode 配置: $backup_file"
    fi
    mv "$tmp_file" "$opencode_config"
    success "OpenCode 配置已保存: $opencode_config"
}

write_cyberstrike_config() {
    local provider_name="$1"
    local base_url="$2"
    local api_key="$3"
    local model="$4"
    local cyberstrike_config="$5"
    local models_json="${6:-[]}"

    command_exists jq || { error "配置 cyberstrike client 需要 jq"; exit 1; }
    cyberstrike_config=$(expand_home_path "$cyberstrike_config")
    local config_dir tmp_file backup_file
    config_dir=$(dirname "$cyberstrike_config")
    mkdir -p "$config_dir"

    tmp_file="${cyberstrike_config}.tmp.$$"
    if [[ -f "$cyberstrike_config" ]]; then
        jq --argjson models "$models_json" --arg pn "$provider_name" --arg base "$base_url" --arg key "$api_key" --arg model "$model" '
            .provider = (.provider // {}) |
            .provider[$pn] = ((.provider[$pn] // {}) + {
                "npm": (.provider[$pn].npm // "@ai-sdk/openai-compatible"),
                "name": (.provider[$pn].name // $pn),
                "options": ((.provider[$pn].options // {}) + (
                    (if $base != "" then {"baseURL": $base} else {} end) +
                    (if $key != "" then {"apiKey": $key} else {} end)
                )),
                "models": (reduce ($models + (if $model != "" then [$model] else [] end))[] as $id ((.provider[$pn].models // {});
                    .[$id] = ((.[$id] // {}) + {"name": (.[$id].name // $id)})))
            })' "$cyberstrike_config" > "$tmp_file" || { rm -f "$tmp_file"; error "写入 CyberStrike 配置失败: $cyberstrike_config"; exit 1; }
    else
        jq -n --argjson models "$models_json" --arg pn "$provider_name" --arg base "$base_url" --arg key "$api_key" --arg model "$model" '{
                "$schema": "https://cyberstrike.io/config.json",
                "provider": {
                    ($pn): {
                        "npm": "@ai-sdk/openai-compatible",
                        "name": $pn,
                        "options": {
                            "baseURL": $base,
                            "apiKey": $key
                        },
                        "models": (reduce ($models + (if $model != "" then [$model] else [] end))[] as $id ({}; .[$id] = {"name": $id}))
                    }
                }
            }' > "$tmp_file"
    fi
    chmod 600 "$tmp_file"
    if [[ -f "$cyberstrike_config" ]] && jq -e --slurpfile candidate "$tmp_file" '. == $candidate[0]' "$cyberstrike_config" >/dev/null; then
        rm -f "$tmp_file"
        success "CyberStrike 配置未变化: $cyberstrike_config"
        return
    fi
    if [[ -f "$cyberstrike_config" ]]; then
        backup_file="${cyberstrike_config}.backup.$(date +%Y%m%d_%H%M%S)"
        cp "$cyberstrike_config" "$backup_file"
        rotate_backups "$cyberstrike_config" "${AI_PROVIDER_BACKUP_KEEP:-3}"
        info "备份 CyberStrike 配置: $backup_file"
    fi
    mv "$tmp_file" "$cyberstrike_config"
    success "CyberStrike 配置已保存: $cyberstrike_config"
}

# 从 OpenCode 配置同步已有 provider 到 CyberStrike（自定义 providers + 内置 provider 覆盖）
sync_cyberstrike_from_opencode() {
    local source_config="$1" target_config="$2"
    command_exists python3 || { error "同步 CyberStrike 配置需要 python3"; exit 1; }
    source_config=$(expand_home_path "$source_config")
    target_config=$(expand_home_path "$target_config")
    [[ -f "$source_config" ]] || { error "未找到 OpenCode 配置: $source_config"; exit 1; }
    mkdir -p "$(dirname "$target_config")"
    local tmp_file backup_file summary
    tmp_file="${target_config}.tmp.$$"
    if ! summary=$(python3 - "$source_config" "$target_config" "$tmp_file" <<'PY'
import json, os, sys
from pathlib import Path

src, dst, tmp = sys.argv[1:]
source = json.loads(Path(src).read_text(encoding="utf-8"))
target = json.loads(Path(dst).read_text(encoding="utf-8")) if Path(dst).is_file() else {}
target.setdefault("$schema", "https://cyberstrike.io/config.json")
providers = target.setdefault("provider", {})
added = []

# 1) OpenCode 自定义 providers（复数段）→ CyberStrike 标准 provider 段
for name, entry in (source.get("providers") or {}).items():
    if not isinstance(entry, dict):
        continue
    settings = entry.get("settings") or {}
    base = settings.get("baseURL") or ""
    key = settings.get("apiKey") or ""
    item = providers.setdefault(name, {})
    item["npm"] = "@ai-sdk/openai-compatible"
    item["name"] = entry.get("name") or name
    opts = item.setdefault("options", {})
    if base:
        opts["baseURL"] = base
    if key:
        opts["apiKey"] = key
    models = item.setdefault("models", {})
    for mid, minfo in (entry.get("models") or {}).items():
        models[mid] = {"name": (minfo.get("name") if isinstance(minfo, dict) else None) or mid}
    added.append(f"{name}({len(models)} models)")

# 2) OpenCode 标准 provider 段（内置 provider 的 apiKey 覆盖）→ 仅合并 options，保留内置模型目录
for name, entry in (source.get("provider") or {}).items():
    if not isinstance(entry, dict):
        continue
    opts = entry.get("options") or {}
    if not opts:
        continue
    target_opts = providers.setdefault(name, {}).setdefault("options", {})
    for k, v in opts.items():
        target_opts[k] = v
    if name not in added:
        added.append(f"{name}(built-in override)")

Path(tmp).write_text(json.dumps(target, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
os.chmod(tmp, 0o600)
print(" | ".join(added))
PY
    ); then
        rm -f "$tmp_file"
        error "同步 CyberStrike 配置失败: $source_config"
        exit 1
    fi
    if [[ -f "$target_config" ]] && jq -e --slurpfile candidate "$tmp_file" '. == $candidate[0]' "$target_config" >/dev/null; then
        rm -f "$tmp_file"
        success "CyberStrike 配置未变化: $target_config"
        return 0
    fi
    if [[ -f "$target_config" ]]; then
        backup_file="${target_config}.backup.$(date +%Y%m%d_%H%M%S)"
        cp "$target_config" "$backup_file"
        rotate_backups "$target_config" "${AI_PROVIDER_BACKUP_KEEP:-3}"
        info "备份 CyberStrike 配置: $backup_file"
    fi
    mv "$tmp_file" "$target_config"
    info "同步 provider: ${summary:-无}"
    success "CyberStrike 配置已保存: $target_config"
}

generate_ai_provider_rc_block() {
    # Config via nameref associative array _CFG (see build_cfg in main).
    local -n _CFG="$1"
    local _include_helpers="${2:-false}"
    local provider_name="${_CFG[provider_name]}"
    local key_env="${_CFG[key_env]}"
    local api_key="${_CFG[api_key]}"
    local base_url="${_CFG[base_url]}"
    local model="${_CFG[model]}"
    local codex_home="${_CFG[codex_home]}"
    local clients="${_CFG[clients]}"
    clients_need_wrappers "$clients" || return 0
    local claude_base_url="${_CFG[claude_base_url]}"
    local aider_metadata_file="${_CFG[aider_metadata_file]}"
    local aider_settings_file="${_CFG[aider_settings_file]}"
    local aider_timeout_seconds="${_CFG[aider_timeout_seconds]}"
    local qwen_home="${_CFG[qwen_home]}"
    local qwen_timeout_ms="${_CFG[qwen_timeout_ms]}"
    local aider_max_chat_history_tokens="${_CFG[aider_max_chat_history_tokens]}"
    local max_output_tokens="${_CFG[max_output_tokens]}"
    local no_prefix="${_CFG[no_prefix]:-false}"
    local hermes_provider="${_CFG[hermes_provider]:-$DEFAULT_HERMES_PROVIDER}"
    local codex_home_expr claude_base_url_expr base_url_expr model_expr key_expr
    local env_prefix qwen_home_expr metadata_expr settings_expr timeout_seconds_expr qwen_timeout_ms_expr max_output_tokens_expr
    local qwen_only=false
    # 函数名：单 client 且启用 no_prefix 时直接用 provider_name；否则用 <client>-<provider>
    local codex_func claude_func aider_func qwen_func hermes_func
    if [[ "$no_prefix" == "true" ]]; then
        codex_func="$provider_name"; claude_func="$provider_name"; aider_func="$provider_name"
        qwen_func="$provider_name"; hermes_func="$provider_name"
    else
        codex_func="codex-${provider_name}"; claude_func="claude-${provider_name}"
        aider_func="aider-${provider_name}"; qwen_func="qwen-${provider_name}"; hermes_func="hermes-${provider_name}"
    fi
    codex_home_expr=$(codex_home_expr_for "$provider_name" "$codex_home")
    claude_base_url_expr=$(shell_double_quote "$claude_base_url")
    base_url_expr=$(shell_double_quote "$base_url")
    model_expr=$(shell_double_quote "$model")
    key_expr=$(shell_quote "$api_key")
    env_prefix=$(provider_env_prefix_for "$provider_name")
    qwen_home_expr=$(qwen_home_expr_for "$provider_name" "$qwen_home")
    metadata_expr=$(home_path_expr_for "$aider_metadata_file")
    settings_expr=$(home_path_expr_for "$aider_settings_file")
    timeout_seconds_expr="$aider_timeout_seconds"
    qwen_timeout_ms_expr=$(shell_double_quote "$qwen_timeout_ms")
    max_output_tokens_expr=$(shell_double_quote "$max_output_tokens")
    [[ "$clients" == "qwen" ]] && qwen_only=true

cat <<EOF
# >>> ai-provider: ${provider_name} >>>
EOF

    if [[ "$qwen_only" != "true" ]]; then
        cat <<EOF
export ${key_env}=${key_expr}
export ${env_prefix}_OPENAI_BASE_URL=${base_url_expr}
export ${env_prefix}_MODEL=${model_expr}
EOF
    fi

    if client_enabled "$clients" codex; then
        cat <<EOF
${codex_func}() {
  CODEX_HOME=${codex_home_expr} codex "\$@"
}
EOF
    fi

    if client_enabled "$clients" claude; then
        cat <<EOF
${claude_func}() {
  ANTHROPIC_API_KEY="\$${key_env}" ANTHROPIC_BASE_URL=${claude_base_url_expr} claude --bare "\$@"
}
EOF
    fi

    if client_enabled "$clients" aider; then
        cat <<EOF
${aider_func}() {
  AIDER_MODEL_METADATA_FILE=${metadata_expr} \\
  AIDER_MODEL_SETTINGS_FILE=${settings_expr} \\
  AIDER_OPENAI_API_BASE="\$${env_prefix}_OPENAI_BASE_URL" \\
  AIDER_OPENAI_API_KEY="\$${key_env}" \\
  aider --model "openai/\$${env_prefix}_MODEL" \\
        --openai-api-base "\$${env_prefix}_OPENAI_BASE_URL" \\
        --api-key "openai=\$${key_env}" \\
        --model-metadata-file ${metadata_expr} \\
        --model-settings-file ${settings_expr} \\
        --no-show-model-warnings \\
        --no-check-update \\
        --no-stream \\
        --map-tokens 0 \\
        --max-chat-history-tokens ${aider_max_chat_history_tokens} \\
        --no-restore-chat-history \\
        --timeout ${timeout_seconds_expr} \\
        "\$@"
}
EOF
    fi

    if client_enabled "$clients" qwen; then
        if [[ "$qwen_only" == "true" ]]; then
            cat <<EOF
${qwen_func}() {
  QWEN_HOME=${qwen_home_expr} \\
  QWEN_CODE_API_TIMEOUT_MS=${qwen_timeout_ms_expr} \\
  QWEN_CODE_MAX_OUTPUT_TOKENS=${max_output_tokens_expr} \\
  OPENAI_API_KEY=${key_expr} \\
  OPENAI_BASE_URL=${base_url_expr} \\
  OPENAI_MODEL=${model_expr} \\
  qwen --auth-type openai "\$@"
}
EOF
        else
            cat <<EOF
export ${env_prefix}_QWEN_HOME=${qwen_home_expr}
export ${env_prefix}_QWEN_TIMEOUT_MS=${qwen_timeout_ms_expr}
export ${env_prefix}_QWEN_MAX_OUTPUT_TOKENS=${max_output_tokens_expr}
${qwen_func}() {
  QWEN_HOME="\$${env_prefix}_QWEN_HOME" \\
  QWEN_CODE_API_TIMEOUT_MS="\$${env_prefix}_QWEN_TIMEOUT_MS" \\
  QWEN_CODE_MAX_OUTPUT_TOKENS="\$${env_prefix}_QWEN_MAX_OUTPUT_TOKENS" \\
  OPENAI_API_KEY="\$${key_env}" \\
  OPENAI_BASE_URL="\$${env_prefix}_OPENAI_BASE_URL" \\
  OPENAI_MODEL="\$${env_prefix}_MODEL" \\
  qwen --auth-type openai "\$@"
}
EOF
        fi
    fi
    cat <<EOF
# <<< ai-provider: ${provider_name} <<<
EOF
}

remove_managed_shell_function() {
    local rc_file="$1"
    local provider_name="$2"
    local remove_helpers="${3:-true}"

    [[ -f "$rc_file" ]] || return 0

    local tmp_file="${rc_file}.tmp.$$"
    local helpers_start="# >>> ai-provider helpers >>>"
    local helpers_end="# <<< ai-provider helpers <<<"
    local provider_start="# >>> ai-provider: ${provider_name} >>>"
    local provider_end="# <<< ai-provider: ${provider_name} <<<"
    local old_marker="# Codex custom provider function - ${provider_name}"
    local legacy_codex_func="codex-${provider_name}() {"
    local legacy_claude_func="claude-${provider_name}() {"
    local legacy_hermes_alias="alias hermes-${provider_name}="

    awk \
        -v helpers_start="$helpers_start" -v helpers_end="$helpers_end" \
        -v provider_start="$provider_start" -v provider_end="$provider_end" \
        -v old="$old_marker" \
        -v legacy_codex_func="$legacy_codex_func" \
        -v legacy_claude_func="$legacy_claude_func" \
        -v legacy_hermes_alias="$legacy_hermes_alias" \
        -v remove_helpers="$remove_helpers" '
        remove_helpers == "true" && index($0, helpers_start) == 1 { skip=1; removed=1; next }
        skip && index($0, helpers_end) == 1 { skip=0; next }
        index($0, provider_start) == 1 { skip=1; removed=1; next }
        skip && index($0, provider_end) == 1 { skip=0; next }
        skip { next }
        index($0, old) == 1 { oldskip=1; removed=1; next }
        index($0, legacy_codex_func) == 1 { oldskip=1; removed=1; next }
        index($0, legacy_claude_func) == 1 { oldskip=1; removed=1; next }
        index($0, legacy_hermes_alias) == 1 { removed=1; next }
        oldskip && /^}/ { oldskip=0; next }
        oldskip { next }
        { print }
        END { if (removed) exit 3 }
    ' "$rc_file" > "$tmp_file" || {
        local status=$?
        if [[ "$status" != 3 ]]; then
            mv "$tmp_file" "${tmp_file}.failed" 2>/dev/null || true
            return "$status"
        fi
    }

    mv "$tmp_file" "$rc_file"
}

update_shell_function() {
    local rc_file="$1"
    local -n _CFG="$2"
    local include_helpers=true
    local provider_name="${_CFG[provider_name]}"
    local key_env="${_CFG[key_env]}"
    local clients="${_CFG[clients]}"

    local candidate="${rc_file}.candidate.$$"
    if [[ -f "$rc_file" ]]; then
        cp -p "$rc_file" "$candidate"
    else
        touch "$candidate"
    fi
    remove_managed_shell_function "$candidate" "$provider_name" true
    local normalized_file="${candidate}.normalized"
    awk '
        NF { for (i = 0; i < blank; i++) print ""; blank = 0; print; next }
        { blank++ }
    ' "$candidate" > "$normalized_file"
    cat "$normalized_file" > "$candidate"
    rm -f "$normalized_file"
    [[ -s "$candidate" ]] && printf '\n' >> "$candidate"
    generate_ai_provider_rc_block "$2" "$include_helpers" >> "$candidate"
    if [[ -f "$rc_file" ]] && cmp -s "$candidate" "$rc_file"; then
        rm -f "$candidate"
        success "shell 配置未变化: $rc_file"
        return
    fi
    if [[ -f "$rc_file" ]]; then
        local backup_file="${rc_file}.backup.$(date +%Y%m%d_%H%M%S)"
        cp -p "$rc_file" "$backup_file"
        chmod 600 "$backup_file"
        rotate_backups "$rc_file" "${AI_PROVIDER_BACKUP_KEEP:-3}"
        info "备份 shell 配置: $backup_file"
    fi
    mv "$candidate" "$rc_file"
    success "写入 shell 配置: ${key_env}, clients=${clients} (到 ${rc_file})"
}

redact_file() {
    local file="$1"

    sed -E \
        -e 's#(base_url[[:space:]]*=[[:space:]]*").*(")#\1<redacted>\2#' \
        -e 's#("OPENAI_API_KEY"[[:space:]]*:[[:space:]]*").*(")#\1<redacted>\2#' \
        -e 's#(api[_-]?key|token)([[:space:]]*=[[:space:]]*").*(")#\1\2<redacted>\3#Ig' \
        "$file"
}

show_config() {
    local codex_home="$1"
    local config_file="${codex_home}/config.toml"
    local auth_file="${codex_home}/auth.json"

    echo ""
    echo "         Codex 配置"
    echo "CODEX_HOME: $codex_home"

    if [[ -f "$config_file" ]]; then
        printf '\n%b--- config.toml ---%b\n' "$BLUE" "$NC"
        redact_file "$config_file"
    else
        warn "config.toml 不存在: $config_file"
    fi

    if [[ -f "$auth_file" ]]; then
        printf '\n%b--- auth.json ---%b\n' "$BLUE" "$NC"
        redact_file "$auth_file"
    else
        warn "auth.json 不存在: $auth_file"
    fi

}

validate_config() {
    local -n _CFG="$1"
    local provider_name="${_CFG[provider_name]}"
    local api_key="${_CFG[api_key]}"
    local base_url="${_CFG[base_url]}"
    local codex_home="${_CFG[codex_home]}"
    local model="${_CFG[model]}"
    local reasoning_effort="${_CFG[reasoning_effort]}"
    local wire_api="${_CFG[wire_api]}"
    local key_env="${_CFG[key_env]}"
    local clients="${_CFG[clients]}"
    local claude_base_url="${_CFG[claude_base_url]}"
    local context_window="${_CFG[context_window]}"
    local max_output_tokens="${_CFG[max_output_tokens]}"
    local aider_timeout_seconds="${_CFG[aider_timeout_seconds]}"
    local aider_metadata_file="${_CFG[aider_metadata_file]}"
    local aider_settings_file="${_CFG[aider_settings_file]}"
    local qwen_home="${_CFG[qwen_home]}"
    local qwen_timeout_ms="${_CFG[qwen_timeout_ms]}"
    local max_input_tokens="${_CFG[max_input_tokens]}"
    local aider_max_chat_history_tokens="${_CFG[aider_max_chat_history_tokens]}"
    local rc_file="${_CFG[rc_file]}"
    local no_prefix="${_CFG[no_prefix]:-false}"
    local hermes_provider="${_CFG[hermes_provider]:-$DEFAULT_HERMES_PROVIDER}"
    local opencode_config="${_CFG[opencode_config]:-$DEFAULT_OPENCODE_CONFIG}"
    local _codex_fn _claude_fn _aider_fn _qwen_fn _hermes_fn
    if ! clients_need_wrappers "$clients"; then
        printf '\n配置预览\n'
        printf '  客户端: %s\n' "$clients"
        printf '  Provider: %s\n' "$provider_name"
        printf '  接口: %s\n' "$base_url"
        printf '  模型: %s/%s\n' "$provider_name" "$model"
        printf '  API Key: 已提供\n'
        if client_enabled "$clients" hermes; then
            printf '  Hermes 配置: %s/.hermes/config.yaml\n' "$HOME"
            printf '  Hermes 密钥: %s/.hermes/.env (%s)\n' "$HOME" "$key_env"
            printf '  Hermes 默认 provider: %s\n' "$(hermes_provider_ref "$provider_name" "$hermes_provider")"
        fi
        if client_enabled "$clients" opencode; then
            printf '  配置文件: %s\n' "$opencode_config"
            printf '  配置项: providers.%s（保留已有模型与其他配置）\n' "$provider_name"
        fi
        if client_enabled "$clients" cyberstrike; then
            printf '  CyberStrike 配置: %s\n' "${_CFG[cyberstrike_config]:-$DEFAULT_CYBERSTRIKE_CONFIG}"
            printf '  CyberStrike 配置项: provider.%s（保留已有模型与其他配置）\n' "$provider_name"
        fi
        return 0
    fi
    if [[ "$no_prefix" == "true" ]]; then
        _codex_fn="$provider_name"; _claude_fn="$provider_name"; _aider_fn="$provider_name"
        _qwen_fn="$provider_name"; _hermes_fn="$provider_name"
    else
        _codex_fn="codex-${provider_name}"; _claude_fn="claude-${provider_name}"
        _aider_fn="aider-${provider_name}"; _qwen_fn="qwen-${provider_name}"; _hermes_fn="hermes-${provider_name}"
    fi

    echo ""
    echo "         配置预览"
    echo "Provider 名称: $provider_name"
    if client_enabled "$clients" codex; then
        echo "CODEX_HOME: $codex_home"
    fi
    echo "Base URL: $base_url"
    echo "Model: $model"
    if client_enabled "$clients" codex; then
        echo "Reasoning effort: $reasoning_effort"
        echo "Wire API: $wire_api"
    fi
    echo "API Key 变量: $key_env"
    echo "API Key: $(mask_secret "$api_key")"
    [[ -z "$rc_file" ]] || echo "shell rc 文件: $rc_file"
    echo "Clients: $clients"
    if client_enabled "$clients" claude; then
        echo "Claude base URL: $claude_base_url"
    fi
    if client_enabled "$clients" aider || client_enabled "$clients" qwen; then
        echo "Context window: $context_window"
        echo "Max input tokens: $max_input_tokens"
        echo "Max output tokens: $max_output_tokens"
    fi
    if client_enabled "$clients" aider; then
        echo "Aider timeout: ${aider_timeout_seconds}s"
        echo "Aider max chat history: $aider_max_chat_history_tokens"
        echo "Aider metadata: $aider_metadata_file"
        echo "Aider settings: $aider_settings_file"
    fi
    if client_enabled "$clients" qwen; then
        echo "Qwen home: $qwen_home"
        echo "Qwen timeout: ${qwen_timeout_ms}ms"
    fi
    if client_enabled "$clients" hermes; then
        echo "Hermes config: ${HOME}/.hermes/config.yaml (model.provider=$(hermes_provider_ref "$provider_name" "$hermes_provider"))"
        echo "Hermes credentials: ${HOME}/.hermes/.env ($key_env)"
    fi
    if client_enabled "$clients" opencode; then
        echo "OpenCode config: ${opencode_config:-$DEFAULT_OPENCODE_CONFIG}"
    fi
    if client_enabled "$clients" cyberstrike; then
        echo "CyberStrike config: ${_CFG[cyberstrike_config]:-$DEFAULT_CYBERSTRIKE_CONFIG}"
    fi
    if client_enabled "$clients" codex || client_enabled "$clients" aider || client_enabled "$clients" qwen || client_enabled "$clients" hermes; then
        echo ""
        echo "将写入/更新配置:"
    fi
    if client_enabled "$clients" codex; then
        echo "  ${codex_home}/config.toml"
        echo "  ${codex_home}/auth.json"
    fi
    if client_enabled "$clients" aider; then
        echo "  ${aider_metadata_file}"
        echo "  ${aider_settings_file}"
    fi
    if client_enabled "$clients" qwen; then
        echo "  ${qwen_home}/settings.json"
    fi
    if client_enabled "$clients" hermes; then
        echo "  ${HOME}/.hermes/config.yaml"
    fi
    if client_enabled "$clients" opencode; then
        echo "  ${opencode_config:-$DEFAULT_OPENCODE_CONFIG} (providers.${provider_name})"
    fi
    if client_enabled "$clients" cyberstrike; then
        echo "  ${_CFG[cyberstrike_config]:-$DEFAULT_CYBERSTRIKE_CONFIG} (provider.${provider_name})"
    fi
    echo ""
    echo "客户端入口:"
    if client_enabled "$clients" codex; then
        echo "  ${_codex_fn}"
    fi
    if client_enabled "$clients" claude; then
        echo "  ${_claude_fn}"
    fi
    if client_enabled "$clients" aider; then
        echo "  ${_aider_fn}"
    fi
    if client_enabled "$clients" qwen; then
        echo "  ${_qwen_fn}"
    fi
    if client_enabled "$clients" hermes; then
        echo "  Hermes: hermes（原生 provider）"
    fi
    if client_enabled "$clients" opencode; then
        echo "  OpenCode: opencode（原生 provider）"
    fi
    if client_enabled "$clients" cyberstrike; then
        echo "  CyberStrike: cyberstrike-ai.sh start（原生 provider）"
    fi
}

confirm_apply() {
    local assume_yes="${1:-false}"
    local confirm

    if [[ "$assume_yes" == true ]]; then
        return 0
    fi

    echo ""
    printf '确认应用以上配置? [Y/n]: '
    read -r confirm
    if [[ "$confirm" =~ ^[Nn]$ ]]; then
        info "已取消"
        exit 0
    fi
}

normalize_base_url() {
    local url="$1"
    url="${url%/}"
    if [[ "$url" != */v1 ]]; then
        url="${url}/v1"
    fi
    printf '%s' "$url"
}

list_models_from_json() {
    local json="$1"
    if ! command_exists jq; then
        return 1
    fi
    printf '%s' "$json" | jq -r '
        (if type == "array" then . else [(.data[]?), (.models[]?)] end)
        | map(if type == "string" then . else .id? // .name? end)
        | map(select(type == "string" and length > 0) | select(test("[\\s\\x00-\\x1f\\x7f]") | not))
        | unique
        | .[]
    ' 2>/dev/null
}

select_preferred_model_from_json() {
    local json="$1"
    local preferred="${2:-}"
    local models

    models=$(list_models_from_json "$json") || return 1
    [[ -n "$models" ]] || return 1

    if [[ -n "$preferred" ]] && printf '%s\n' "$models" | grep -Fqx "$preferred"; then
        printf '%s\n' "$preferred"
        return 0
    fi

    printf '%s\n' "$models" | awk '
        BEGIN { best = "" }
        /:free$/ { print; found = 1; exit }
        /free/i && best == "" { best = $0 }
        /coder|code|coding/i && best == "" { best = $0 }
        /qwen|deepseek|llama|gemma|gpt/i && best == "" { best = $0 }
        best == "" { best = $0 }
        END { if (!found && best != "") print best }
    '
}

cache_models_json_path() {
    local base_url="$1"
    local api_key="${2:-}"
    local cache_dir="${AI_PROVIDER_CACHE_DIR:-${HOME}/.cache/ai-provider}"
    local key
    # 不同 Key 可能对应不同模型权限，缓存必须隔离；文件名不包含明文 Key。
    key=$(printf '%s\n%s' "$(normalize_base_url "$base_url")" "$api_key" |
        python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
    printf '%s/models-%s.json' "$cache_dir" "$key"
}

fetch_models_json() {
    local base_url="$1"
    local api_key="$2"
    local timeout_seconds="${3:-8}"
    local cache_ttl="${AI_PROVIDER_MODELS_CACHE_TTL:-3600}"
    local url cache_file cache_dir now mtime

    command_exists curl || return 1
    url=$(normalize_base_url "$base_url")
    cache_file=$(cache_models_json_path "$url" "$api_key")
    cache_dir=$(dirname "$cache_file")

    if [[ "$cache_ttl" =~ ^[0-9]+$ ]] && (( cache_ttl > 0 )) && [[ -f "$cache_file" ]]; then
        now=$(date +%s)
        mtime=$(stat -c %Y "$cache_file" 2>/dev/null || stat -f %m "$cache_file" 2>/dev/null || echo 0)
        if [[ "$mtime" =~ ^[0-9]+$ ]] && (( now - mtime < cache_ttl )); then
            cat "$cache_file"
            return 0
        fi
    fi

    local resp
    resp=$(curl -fsS --connect-timeout 3 --max-time "$timeout_seconds" \
        -H "Authorization: Bearer ${api_key}" \
        "${url}/models" 2>/dev/null) || return 1

    mkdir -p "$cache_dir"
    printf '%s' "$resp" > "${cache_file}.tmp.$$"
    chmod 600 "${cache_file}.tmp.$$"
    mv "${cache_file}.tmp.$$" "$cache_file"
    printf '%s' "$resp"
}

sort_model_ids() {
    # 通用排序：默认项置顶、推荐项随后，其余按名称排序，保留原始 ID。
    python3 -c '
import sys
default, *recommended = sys.argv[1:]
priority = {name.casefold(): i for i, name in enumerate(recommended)}
def order(model):
    if model == default:
        return (0, 0, "", "")
    name = model.casefold()
    if name in priority:
        return (1, priority[name], name, model)
    return (2, 0, name, model)
for model in sorted(set(sys.stdin.read().splitlines()) - {""}, key=order):
    print(model)
' "$@"
}

pick_model_interactively() {
    local base_url="$1"
    local api_key="$2"
    local current_model="$3"
    local timeout_seconds="${4:-8}"
    local selection_timeout="${5:-30}"
    local models_json models default_model
    local -a model_arr
    local i choice

    printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "正在获取模型列表: $(normalize_base_url "$base_url")/models (超时 ${timeout_seconds}s)..." >&2
    models_json=$(AI_PROVIDER_MODELS_CACHE_TTL=0 fetch_models_json "$base_url" "$api_key" "$timeout_seconds") || {
        warn "获取模型列表失败或超时，使用默认模型: ${current_model}（未验证模型权限）" >&2
        printf '%s' "$current_model"
        return 0
    }

    models=$(list_models_from_json "$models_json" || true)
    if [[ -z "$models" ]]; then
        warn "模型列表为空或格式不支持，使用默认模型: ${current_model}（未验证模型权限）" >&2
        printf '%s' "$current_model"
        return 0
    fi

    mapfile -t model_arr <<< "$models"
    if (( ${#model_arr[@]} == 0 )); then
        warn "未解析到可用模型，保留当前模型: ${current_model}" >&2
        printf '%s' "$current_model"
        return 0
    fi

    # 推荐模型优先；推荐模型缺席时，默认值仍必须来自接口返回的列表。
    local -a preferred_models=("$current_model")
    local teleai=false
    if [[ "$(normalize_base_url "$base_url")" == "https://api-maas.teleai.com.cn/v1" ]]; then
        teleai=true
        preferred_models+=("Xing4.0-29B-A4B" "TeleChat3-438B-A24B")
    fi
    default_model=""
    local preferred m
    for preferred in "${preferred_models[@]}"; do
        for m in "${model_arr[@]}"; do
            # TeleAI 的目录 ID 使用小写，而文档使用混合大小写。
            # 仅匹配时忽略大小写，写入时始终保留接口返回的原始 ID。
            if [[ "$m" == "$preferred" ]] || { [[ "$teleai" == true && "${m,,}" == "${preferred,,}" ]]; }; then
                default_model="$m"
                break 2
            fi
        done
    done
    if [[ -z "$default_model" ]]; then
        default_model=$(select_preferred_model_from_json "$models_json")
    fi
    if [[ "$default_model" != "$current_model" ]] && ! { [[ "$teleai" == true && "${default_model,,}" == "${current_model,,}" ]]; }; then
        warn "推荐/当前模型 ${current_model} 未出现在返回列表，改用列表中的默认模型: ${default_model}" >&2
    fi

    mapfile -t model_arr < <(printf '%s\n' "${model_arr[@]}" | sort_model_ids "$default_model" "${preferred_models[@]}")
    if [[ -n "${models_catalog_file:-}" ]]; then
        printf '%s\n' "${model_arr[@]}" > "$models_catalog_file"
    fi

    {
        echo ""
        echo "接口返回的全部模型（共 ${#model_arr[@]} 个；默认/推荐优先，其余按名称排序）:"
        echo "实际调用权限以服务商为准。"
        for i in "${!model_arr[@]}"; do
            local idx=$((i + 1))
            local mark=" "
            [[ "${model_arr[$i]}" == "$default_model" ]] && mark="*"
            printf "  %s %2d) %s\n" "$mark" "$idx" "${model_arr[$i]}"
        done
        echo "  * 默认: ${default_model}（回车或 ${selection_timeout} 秒未选择时使用）"
        echo ""
    } >&2

    if [[ ! -t 0 ]]; then
        printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "非交互输入，使用默认模型: ${default_model}" >&2
        printf '%s' "$default_model"
        return 0
    fi

    printf '请选择模型编号或输入模型ID (默认: %s, %ss 超时): ' "$default_model" "$selection_timeout" >&2
    if ! IFS= read -r -t "$selection_timeout" choice; then
        echo "" >&2
        printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "超时或无输入，使用默认模型: ${default_model}" >&2
        printf '%s' "$default_model"
        return 0
    fi

    choice=$(printf '%s' "$choice" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    if [[ -z "$choice" ]]; then
        printf '%s' "$default_model"
        return 0
    fi
    if [[ "$choice" =~ ^[0-9]+$ ]]; then
        for i in "${!model_arr[@]}"; do
            if [[ "$choice" =~ ^0*$((i + 1))$ ]]; then
                printf '%s' "${model_arr[$i]}"
                return 0
            fi
        done
        warn "模型编号超出范围，使用默认模型: ${default_model}" >&2
        printf '%s' "$default_model"
        return 0
    fi

    # 允许用户直接输入未显示的模型ID
    printf '%s' "$choice"
}

select_max_model_len_from_json() {
    local json="$1"
    local model_id="${2:-}"

    if ! command_exists jq; then
        return 1
    fi

    if [[ -n "$model_id" ]]; then
        printf '%s' "$json" | jq -r --arg model_id "$model_id" '
            [
              (.data[]? | select(.id == $model_id) | .max_model_len?),
              (.data[]? | select(.id == $model_id) | .max_context_length?),
              (.data[]? | select(.id == $model_id) | .context_length?),
              (.models[]? | select((.id? // .name?) == $model_id) | .max_model_len?),
              (.models[]? | select((.id? // .name?) == $model_id) | .context_length?)
            ]
            | map(select(type == "number" and . > 0))
            | first // empty
        ' 2>/dev/null
        return
    fi

    printf '%s' "$json" | jq -r '
        [
          (.data[]?.max_model_len?),
          (.data[]?.max_context_length?),
          (.data[]?.context_length?),
          (.models[]?.max_model_len?),
          (.models[]?.context_length?)
        ]
        | map(select(type == "number" and . > 0))
        | max // empty
    ' 2>/dev/null
}

discover_openai_compatible() {
    local api_key_hint="$1"
    local discovery_urls="${AI_PROVIDER_DISCOVERY_URLS:-}"
    local -a candidates
    local url models_json discovered_model discovered_context_window

    if [[ -n "$discovery_urls" ]]; then
        IFS=',' read -r -a candidates <<< "$discovery_urls"
    else
        candidates=(
            "http://studio:8001/v1"
            "http://studio:8000/v1"
            "http://studio.local:8000/v1"
            "http://studio.local:8001/v1"
            "http://localhost:8000/v1"
            "http://localhost:8001/v1"
            "http://127.0.0.1:8000/v1"
            "http://127.0.0.1:8001/v1"
            "http://localhost:8080/v1"
            "http://127.0.0.1:8080/v1"
            "http://localhost:11434/v1"
            "http://127.0.0.1:11434/v1"
        )
    fi

    command_exists curl || return 1

    for url in "${candidates[@]}"; do
        url=$(normalize_base_url "$url")
        info "自动发现: 探测 ${url}/models"
        if models_json=$(curl -fsS --connect-timeout 1 --max-time 2 \
            -H "Authorization: Bearer ${api_key_hint:-sk-local}" \
            "${url}/models" 2>/dev/null); then
            discovered_model=$(select_preferred_model_from_json "$models_json" || true)
            discovered_context_window=$(select_max_model_len_from_json "$models_json" "$discovered_model" || true)
            AUTO_DISCOVERED_BASE_URL="$url"
            AUTO_DISCOVERED_MODEL="${discovered_model:-studio-qwen-coder}"
            AUTO_DISCOVERED_CONTEXT_WINDOW="$discovered_context_window"
            return 0
        fi
    done

    return 1
}

prompt_for_missing_values() {
    if [[ -z "$base_url" ]]; then
        printf '请输入请求地址 (默认: %s): ' "$DEFAULT_OFFICIAL_BASE_URL"
        read -r base_url
        base_url="${base_url:-$DEFAULT_OFFICIAL_BASE_URL}"
    fi

    if [[ -z "$provider_name" ]]; then
        local default_name
        default_name=$(slugify_provider_name "$(extract_provider_name "$base_url")")
        printf '请输入 Provider 名称 (默认: %s): ' "$default_name"
        read -r provider_name
        provider_name="${provider_name:-$default_name}"
    fi
    provider_name=$(slugify_provider_name "$provider_name")
    validate_provider_name "$provider_name"

    if [[ "$base_url" == "$DEFAULT_OFFICIAL_BASE_URL" || "$base_url" == https://api.openai.com* ]]; then
        warn "官方地址建议保留给默认 ~/.codex 和 Codex Desktop；本脚本不会修改 ~/.codex。"
        if [[ -z "$api_key" ]]; then
            error "自定义隔离配置需要 API Key；官方账号请直接使用 codex login 或 codex app。"
            exit 1
        fi
    fi

    if [[ -z "$api_key" ]]; then
        # 可选环境变量在 set -u 下也必须安全读取；复用与写入端相同的名称规则。
        local key_var_name existing_key masked new_key
        key_var_name="${key_env:-$(key_env_for "$provider_name")}"
        validate_key_env "$key_var_name"
        existing_key="${!key_var_name:-}"
        if [[ -z "$existing_key" ]]; then
            existing_key=$(read_saved_provider_key "$provider_name" "$key_var_name")
        fi
        if [[ -n "$existing_key" ]]; then
            masked=$(mask_secret "$existing_key")
            printf '已有 API Key (脱敏): %s (回车使用默认，或输入新 key): ' "$masked"
            read -rs new_key
            echo ""
            if [[ -z "$new_key" ]]; then
                api_key="$existing_key"
            else
                api_key="$new_key"
            fi
        else
            printf '请输入 API Key (输入时不回显): '
            read -rs api_key
            echo ""
        fi
    fi

    if [[ -z "$api_key" ]]; then
        error "API Key 不能为空"
        exit 1
    fi

    if [[ "${model_explicit:-}" != true ]]; then
        local default_model="${model:-$DEFAULT_MODEL}"
        local scnet_preset=false
        [[ "$(normalize_base_url "$base_url")" == "https://api.scnet.cn/api/llm/v1" ]] && scnet_preset=true
        if [[ -z "$model" ]]; then
            if [[ "$scnet_preset" == true ]]; then
                # SCNet 模型以控制台/ /models 为准，不套用 OpenAI 默认模型 ID
                default_model=""
            elif client_enabled "$clients" hermes && [[ "$clients" == "hermes" ]]; then
                default_model="openai/gpt-oss-120b"
            else
                default_model="$DEFAULT_MODEL"
            fi
        fi
        if [[ -n "$api_key" && -n "$base_url" ]]; then
            model=$(pick_model_interactively "$base_url" "$api_key" "$default_model" 8)
        elif [[ -n "$default_model" ]]; then
            printf '请输入模型名称 (默认: %s): ' "$default_model"
            read -r model
            model="${model:-$default_model}"
        fi
        if [[ -z "$model" ]]; then
            error "未能从 SCNet 获取模型列表，请显式指定 --model <模型ID> 后重试"
            exit 1
        fi
        model_set=true
    fi

    if client_enabled "$clients" codex && [[ "${reasoning_set:-}" != true ]]; then
        printf '请输入 reasoning effort [minimal|low|medium|high|xhigh] (默认: %s): ' "$DEFAULT_REASONING_EFFORT"
        read -r reasoning_effort
        reasoning_effort="${reasoning_effort:-$DEFAULT_REASONING_EFFORT}"
    fi
}

remove_provider() {
    local provider_name="$1"
    local codex_home="$2"
    local archive="$3"
    codex_home=$(expand_home_path "$codex_home")

    local shell_type rc_file
    shell_type=$(detect_shell)
    rc_file=$(get_rc_file "$shell_type")

    remove_managed_shell_function "$rc_file" "$provider_name" false
    success "移除 shell wrapper: *-${provider_name} (从 ${rc_file})"

    if [[ "$archive" == true ]]; then
        if [[ "$codex_home" == "$(expand_home_path "$DEFAULT_CODEX_DIR")" ]]; then
            error "拒绝归档默认 CODEX_HOME: $codex_home"
            exit 1
        fi

        if [[ -d "$codex_home" ]]; then
            local archived_home
            archived_home="${codex_home}.archived.$(date +%Y%m%d_%H%M%S)"
            mv "$codex_home" "$archived_home"
            success "归档隔离目录: $archived_home"
        else
            warn "隔离目录不存在: $codex_home"
        fi
    else
        info "隔离目录未删除: $codex_home"
        info "如需归档，请确认不再使用后执行: $0 --remove $provider_name --archive"
    fi

    info "请执行: source ${rc_file}"
}

build_cfg() {
    # Populate associative array CFG from main-scope variables.
    local -n _cfg="$1"
    _cfg[provider_name]="$provider_name"
    _cfg[api_key]="$api_key"
    _cfg[base_url]="$base_url"
    _cfg[codex_home]="$codex_home"
    _cfg[model]="$model"
    _cfg[reasoning_effort]="$reasoning_effort"
    _cfg[wire_api]="$wire_api"
    _cfg[key_env]="$key_env"
    _cfg[clients]="$clients"
    _cfg[claude_base_url]="$claude_base_url"
    _cfg[context_window]="$context_window"
    _cfg[max_input_tokens]="$max_input_tokens"
    _cfg[max_output_tokens]="$max_output_tokens"
    _cfg[aider_timeout_seconds]="$aider_timeout_seconds"
    _cfg[aider_metadata_file]="$aider_metadata_file"
    _cfg[aider_settings_file]="$aider_settings_file"
    _cfg[qwen_home]="$qwen_home"
    _cfg[qwen_timeout_ms]="$qwen_timeout_ms"
    _cfg[aider_max_chat_history_tokens]="$aider_max_chat_history_tokens"
    _cfg[rc_file]="$rc_file"
    _cfg[no_prefix]="$no_prefix"
    _cfg[hermes_provider]="$hermes_provider"
    _cfg[opencode_config]="$opencode_config"
    _cfg[cyberstrike_config]="$cyberstrike_config"
}

main() {
    local original_arg_count=$#
    local -A CFG=()
    local provider_name=""
    local api_key=""
    local base_url=""
    local model=""
    local reasoning_effort="$DEFAULT_REASONING_EFFORT"
    local wire_api="$DEFAULT_WIRE_API"
    local wire_api_set=false
    local codex_home=""
    local key_env=""
    local clients="$DEFAULT_CLIENTS"
    local claude_base_url=""
    local context_window="$DEFAULT_CONTEXT_WINDOW"
    local max_input_tokens="$DEFAULT_MAX_INPUT_TOKENS"
    local max_output_tokens="$DEFAULT_MAX_OUTPUT_TOKENS"
    local aider_timeout_seconds="$DEFAULT_AIDER_TIMEOUT_SECONDS"
    local aider_max_chat_history_tokens="$DEFAULT_AIDER_MAX_CHAT_HISTORY_TOKENS"
    local aider_metadata_file="${HOME}/.aider.model.metadata.json"
    local aider_settings_file="${HOME}/.aider.model.settings.yml"
    local qwen_home=""
    local qwen_timeout_ms="$DEFAULT_QWEN_TIMEOUT_MS"
    local hermes_provider="$DEFAULT_HERMES_PROVIDER"
    local list_recommended=false
    local preset=""
    local opencode_config="$DEFAULT_OPENCODE_CONFIG"
    local cyberstrike_config="$DEFAULT_CYBERSTRIKE_CONFIG"
    local sync_cyberstrike=false
    local remove_mode=false
    local show_mode=false
    local archive=false
    local assume_yes=false
    local auto_discover=false
    local no_auto_discover=false
    local clients_set=false
    local model_set=false
    local model_explicit=false
    local reasoning_set=false
    local hermes_provider_set=false
    local no_prefix=false
    local provider_set=false
    local base_url_set=false
    local api_key_set=false
    local context_window_set=false
    local AUTO_DISCOVERED_BASE_URL=""
    local AUTO_DISCOVERED_MODEL=""
    local AUTO_DISCOVERED_CONTEXT_WINDOW=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -p|--provider)
                shift
                provider_name="${1:-}"
                [[ -n "$provider_name" ]] || { error "--provider 需要参数"; exit 1; }
                provider_set=true
                shift
                ;;
            -k|--api-key)
                shift
                api_key="${1:-}"
                [[ -n "$api_key" ]] || { error "--api-key 需要参数"; exit 1; }
                api_key_set=true
                shift
                ;;
            --api-key-env)
                shift
                key_env="${1:-}"
                [[ -n "$key_env" ]] || { error "--api-key-env 需要参数"; exit 1; }
                validate_key_env "$key_env"
                shift
                ;;
            -b|--base-url)
                shift
                base_url="${1:-}"
                [[ -n "$base_url" ]] || { error "--base-url 需要参数"; exit 1; }
                base_url_set=true
                shift
                ;;
            -m|--model)
                shift
                model="${1:-}"
                [[ -n "$model" ]] || { error "--model 需要参数"; exit 1; }
                model_set=true
                model_explicit=true
                shift
                ;;
            --reasoning-effort)
                shift
                reasoning_effort="${1:-}"
                [[ -n "$reasoning_effort" ]] || { error "--reasoning-effort 需要参数"; exit 1; }
                reasoning_set=true
                shift
                ;;
            --wire-api)
                shift
                wire_api="${1:-}"
                [[ -n "$wire_api" ]] || { error "--wire-api 需要参数"; exit 1; }
                wire_api_set=true
                shift
                ;;
            --codex-home)
                shift
                codex_home="${1:-}"
                [[ -n "$codex_home" ]] || { error "--codex-home 需要参数"; exit 1; }
                shift
                ;;
            --clients)
                shift
                clients="${1:-}"
                [[ -n "$clients" ]] || { error "--clients 需要参数"; exit 1; }
                clients_set=true
                shift
                ;;
            --no-prefix)
                no_prefix=true
                shift
                ;;
            --claude-base-url)
                shift
                claude_base_url="${1:-}"
                [[ -n "$claude_base_url" ]] || { error "--claude-base-url 需要参数"; exit 1; }
                shift
                ;;
            --context-window)
                shift
                context_window="${1:-}"
                [[ "$context_window" =~ ^[0-9]+$ ]] || { error "--context-window 需要正整数"; exit 1; }
                context_window_set=true
                shift
                ;;
            --max-input-tokens)
                shift
                max_input_tokens="${1:-}"
                [[ "$max_input_tokens" =~ ^[0-9]+$ ]] || { error "--max-input-tokens 需要正整数"; exit 1; }
                shift
                ;;
            --max-output-tokens)
                shift
                max_output_tokens="${1:-}"
                [[ "$max_output_tokens" =~ ^[0-9]+$ ]] || { error "--max-output-tokens 需要正整数"; exit 1; }
                shift
                ;;
            --aider-timeout)
                shift
                aider_timeout_seconds="${1:-}"
                [[ "$aider_timeout_seconds" =~ ^[0-9]+$ ]] || { error "--aider-timeout 需要正整数"; exit 1; }
                shift
                ;;
            --aider-max-chat-history-tokens)
                shift
                aider_max_chat_history_tokens="${1:-}"
                [[ "$aider_max_chat_history_tokens" =~ ^[0-9]+$ ]] || { error "--aider-max-chat-history-tokens 需要正整数"; exit 1; }
                shift
                ;;
            --aider-metadata-file)
                shift
                aider_metadata_file="${1:-}"
                [[ -n "$aider_metadata_file" ]] || { error "--aider-metadata-file 需要参数"; exit 1; }
                shift
                ;;
            --aider-settings-file)
                shift
                aider_settings_file="${1:-}"
                [[ -n "$aider_settings_file" ]] || { error "--aider-settings-file 需要参数"; exit 1; }
                shift
                ;;
            --qwen-home)
                shift
                qwen_home="${1:-}"
                [[ -n "$qwen_home" ]] || { error "--qwen-home 需要参数"; exit 1; }
                shift
                ;;
            --qwen-timeout-ms)
                shift
                qwen_timeout_ms="${1:-}"
                [[ "$qwen_timeout_ms" =~ ^[0-9]+$ ]] || { error "--qwen-timeout-ms 需要正整数"; exit 1; }
                shift
                ;;
            --hermes-provider)
                shift
                hermes_provider="${1:-}"
                [[ -n "$hermes_provider" ]] || { error "--hermes-provider 需要参数"; exit 1; }
                validate_hermes_provider "$hermes_provider"
                hermes_provider_set=true
                shift
                ;;
            --opencode-config)
                shift
                opencode_config="${1:-}"
                [[ -n "$opencode_config" ]] || { error "--opencode-config 需要参数"; exit 1; }
                shift
                ;;
            --cyberstrike-config)
                shift
                cyberstrike_config="${1:-}"
                [[ -n "$cyberstrike_config" ]] || { error "--cyberstrike-config 需要参数"; exit 1; }
                shift
                ;;
            --sync-cyberstrike)
                sync_cyberstrike=true
                shift
                ;;
            --preset)
                shift
                preset="${1:-}"
                [[ -n "$preset" ]] || { error "--preset 需要参数"; exit 1; }
                shift
                ;;
            --ls)
                list_recommended=true
                shift
                ;;
            -y|--yes)
                assume_yes=true
                shift
                ;;
            --auto-discover)
                auto_discover=true
                shift
                ;;
            --no-auto-discover)
                no_auto_discover=true
                shift
                ;;
            -r|--remove)
                remove_mode=true
                shift
                if [[ $# -gt 0 && ! "$1" =~ ^- ]]; then
                    provider_name="$1"
                    shift
                fi
                ;;
            --archive|--purge)
                archive=true
                shift
                ;;
            -s|--show)
                show_mode=true
                shift
                if [[ $# -gt 0 && ! "$1" =~ ^- ]]; then
                    provider_name="$1"
                    shift
                fi
                ;;
            -*)
                error "未知选项: $1"
                echo "使用 -h 查看帮助"
                exit 1
                ;;
            *)
                error "未知选项或不支持使用位置参数: $1"
                echo "使用 -h 查看帮助，请使用 -p、-k、-b 等长短参数格式传递"
                exit 1
                ;;
        esac
    done

    if [[ "$sync_cyberstrike" == true ]]; then
        sync_cyberstrike_from_opencode "$opencode_config" "$cyberstrike_config"
        exit 0
    fi

    if [[ "$list_recommended" == true ]]; then
        local ls_clients="$clients"
        [[ "$clients_set" != true ]] && ls_clients=""
        list_recommended_presets "$provider_name" "$ls_clients"
        exit 0
    fi

    if [[ -n "$preset" ]]; then
        local preset_line preset_name preset_base_url preset_model preset_clients
        preset_line=$(find_preset "$preset") || { error "未知推荐预设: ${preset}；使用 --ls 查看"; exit 1; }
        preset_name=$(preset_field "$preset_line" 1)
        preset_base_url=$(preset_field "$preset_line" 3)
        preset_model=$(preset_field "$preset_line" 4)
        preset_clients=$(preset_field "$preset_line" 5)
        if [[ "$preset_name" == "opencode" ]]; then
            warn "opencode 预设是 OpenCode 内置免费模型，无需本脚本写入 provider；请用: opencode models"
            exit 0
        fi
        base_url="${base_url:-$preset_base_url}"
        if [[ -z "$model" ]]; then
            model="$preset_model"
        fi
        if [[ "${clients_set:-}" != true ]]; then
            clients="$preset_clients"
        fi
        if [[ "${provider_set:-}" != true ]]; then
            provider_name="$preset_name"
        fi
        if [[ "$preset_name" == "nvidia" && "${hermes_provider_set:-}" != true ]]; then
            hermes_provider="nvidia"
        fi
        # SCNet 仅提供 Chat Completions，Codex 需使用 chat wire_api。
        if [[ "$preset_name" == "scnet" && "$wire_api_set" != true ]]; then
            wire_api="chat"
        fi
        model_set=true
        success "使用预设: ${preset}"
    fi

    if [[ "$show_mode" == true ]]; then
        provider_name=$(slugify_provider_name "${provider_name:-custom}")
        validate_provider_name "$provider_name"
        codex_home="${codex_home:-$(provider_home_for "$provider_name")}"
        codex_home=$(expand_home_path "$codex_home")
        show_config "$codex_home"
        exit 0
    fi

    if [[ "$remove_mode" == true ]]; then
        provider_name=$(slugify_provider_name "${provider_name:-custom}")
        validate_provider_name "$provider_name"
        codex_home="${codex_home:-$(provider_home_for "$provider_name")}"
        codex_home=$(expand_home_path "$codex_home")
        remove_provider "$provider_name" "$codex_home" "$archive"
        exit 0
    fi

    if [[ -n "$provider_name" ]]; then
        provider_name=$(slugify_provider_name "$provider_name")
        validate_provider_name "$provider_name"
    fi

    if [[ "$no_auto_discover" != true ]] && { [[ "$auto_discover" == true ]] || (( original_arg_count == 0 )); }; then
        local discovery_key_hint
        discovery_key_hint="${api_key:-${OPENAI_API_KEY:-sk-local}}"
        if discover_openai_compatible "$discovery_key_hint"; then
            base_url="${base_url:-$AUTO_DISCOVERED_BASE_URL}"
            if [[ "$model_set" != true ]]; then
                model="$AUTO_DISCOVERED_MODEL"
            fi
            if [[ "$provider_set" != true ]]; then
                provider_name=$(slugify_provider_name "$(extract_provider_name "$base_url")")
                [[ "$provider_name" == "localhost" || "$provider_name" == "127" ]] && provider_name="studio"
            fi
            if [[ "$api_key_set" != true ]]; then
                api_key="${api_key:-${OPENAI_API_KEY:-sk-studio}}"
            fi
            if [[ "$clients_set" != true ]]; then
                clients="qwen"
            fi
            if [[ "$context_window_set" != true && -n "$AUTO_DISCOVERED_CONTEXT_WINDOW" ]]; then
                context_window="$AUTO_DISCOVERED_CONTEXT_WINDOW"
            fi
            success "自动发现到 OpenAI-compatible 服务: ${base_url}，模型: ${model}，context=${context_window}，clients=${clients}"
        else
            warn "自动发现未找到可用 OpenAI-compatible 服务，将进入交互配置。"
        fi
    fi

    local models_catalog_file models_json catalog_verified=false
    models_catalog_file=$(mktemp "${TMPDIR:-/tmp}/ai-provider-models.XXXXXX")
    # 路径由 mktemp 生成，以 shell 转义后的字面量登记清理，避免函数返回后的局部变量失效。
    trap "rm -f -- $(printf '%q' "$models_catalog_file")" EXIT
    prompt_for_missing_values
    [[ ! -s "$models_catalog_file" ]] || catalog_verified=true
    models_json=$(jq -Rn --arg model "$model" '[inputs | select(length > 0)] + [$model] | unique' < "$models_catalog_file")
    rm -f -- "$models_catalog_file"
    if client_enabled "$clients" opencode || client_enabled "$clients" hermes; then
        info "本次合并模型数: $(jq 'length' <<< "$models_json")；默认选择: ${model}（保留已有厂商和模型）"
    fi
    codex_home="${codex_home:-$(provider_home_for "$provider_name")}"
    codex_home=$(expand_home_path "$codex_home")
    qwen_home="${qwen_home:-$(qwen_home_for "$provider_name")}"
    qwen_home=$(expand_home_path "$qwen_home")
    aider_metadata_file=$(expand_home_path "$aider_metadata_file")
    aider_settings_file=$(expand_home_path "$aider_settings_file")
    opencode_config=$(expand_home_path "$opencode_config")
    cyberstrike_config=$(expand_home_path "$cyberstrike_config")
    key_env="${key_env:-$(key_env_for "$provider_name")}"
    clients="${clients//[[:space:]]/}"
    claude_base_url="${claude_base_url:-$(claude_base_url_for "$base_url")}"
    max_input_tokens="${max_input_tokens:-$context_window}"
    validate_key_env "$key_env"
    validate_clients "$clients"
    validate_hermes_provider "$hermes_provider"
    validate_model_id "$model" || exit 1
    if client_enabled "$clients" codex; then
        assert_safe_codex_home "$codex_home"
    fi
    if [[ "$provider_name" == "studio" ]] && client_enabled "$clients" codex; then
        error "studio provider 只用于 Aider/Qwen 等 OpenAI-compatible 客户端；Codex 请继续使用官方账号或代理服务商。"
        exit 1
    fi

    local shell_type="" rc_file=""
    if clients_need_wrappers "$clients"; then
        shell_type=$(detect_shell)
        rc_file=$(get_rc_file "$shell_type")
    fi

    build_cfg CFG
    validate_config CFG
    confirm_apply "$assume_yes"

    if client_enabled "$clients" codex; then
        ensure_custom_home "$codex_home"
        write_custom_config "$codex_home" "$provider_name" "$base_url" "$model" "$reasoning_effort" "$wire_api" "$PWD"
        write_custom_auth "$codex_home" "$api_key"
    fi
    if client_enabled "$clients" aider; then
        write_aider_config "$model" "$context_window" "$max_input_tokens" "$max_output_tokens" "$aider_metadata_file" "$aider_settings_file"
    fi
    if client_enabled "$clients" qwen; then
        write_qwen_config "$provider_name" "$key_env" "$base_url" "$model" "$context_window" "$max_output_tokens" "$qwen_home" "$qwen_timeout_ms"
    fi
    if client_enabled "$clients" hermes; then
        write_hermes_config "$provider_name" "$key_env" "$base_url" "$model" "$hermes_provider" "$api_key" "$models_json"
    fi
    if client_enabled "$clients" opencode; then
        write_opencode_config "$provider_name" "$base_url" "$api_key" "$model" "$opencode_config" "$models_json"
    fi
    if client_enabled "$clients" cyberstrike; then
        write_cyberstrike_config "$provider_name" "$base_url" "$api_key" "$model" "$cyberstrike_config" "$models_json"
    fi
    if clients_need_wrappers "$clients"; then
        update_shell_function "$rc_file" CFG
    fi

    # 计算实际函数名用于提示
    local _fn_codex _fn_claude _fn_aider _fn_qwen _fn_hermes
    if [[ "$no_prefix" == "true" ]]; then
        _fn_codex="$provider_name"; _fn_claude="$provider_name"; _fn_aider="$provider_name"
        _fn_qwen="$provider_name"; _fn_hermes="$provider_name"
    else
        _fn_codex="codex-${provider_name}"; _fn_claude="claude-${provider_name}"
        _fn_aider="aider-${provider_name}"; _fn_qwen="qwen-${provider_name}"; _fn_hermes="hermes-${provider_name}"
    fi

    echo ""
    if ! clients_need_wrappers "$clients"; then
        if client_enabled "$clients" hermes; then
            printf '启动 Hermes: hermes\n'
            printf '默认模型: %s (%s)\n' "$model" "$(hermes_provider_ref "$provider_name" "$hermes_provider")"
        fi
        if client_enabled "$clients" opencode; then
            printf '启动: opencode\n'
            printf '模型: %s/%s（在客户端选择）\n' "$provider_name" "$model"
            printf '查看模型列表: opencode models\n'
        fi
        if client_enabled "$clients" cyberstrike; then
            printf '启动: cyberstrike-ai.sh start\n'
            printf '模型: %s/%s（在客户端 /models 选择）\n' "$provider_name" "$model"
            printf '查看自定义 provider: cyberstrike provider list\n'
        fi
        return 0
    fi
    success "配置完成！"
    echo ""
    echo "使用方式:"
    if clients_need_wrappers "$clients"; then
        echo "  1. 执行: source ${rc_file}"
    fi
    if client_enabled "$clients" codex; then
        echo "  2. 运行: ${_fn_codex}"
    fi
    if client_enabled "$clients" claude; then
        echo "  运行 Claude: ${_fn_claude}"
    fi
    if client_enabled "$clients" aider; then
        echo "  运行 Aider: ${_fn_aider}"
    fi
    if client_enabled "$clients" qwen; then
        echo "  运行 Qwen Code: ${_fn_qwen}"
    fi
    if client_enabled "$clients" hermes; then
        echo "  运行 Hermes: hermes (provider=$(hermes_provider_ref "$provider_name" "$hermes_provider"))"
    fi
    if client_enabled "$clients" opencode; then
        echo "  OpenCode: opencode；在客户端选择 ${provider_name}/${model}"
        echo "  查看模型列表: opencode models"
    fi
    if client_enabled "$clients" cyberstrike; then
        echo "  CyberStrike: cyberstrike-ai.sh start；在客户端 /models 选择 ${provider_name}/${model}"
        echo "  查看自定义 provider: cyberstrike provider list"
    fi
    echo ""
    if client_enabled "$clients" codex; then
        echo "直接运行 Codex:"
        echo "  CODEX_HOME=$(shell_quote "$codex_home") codex"
        echo ""
    fi
    if client_enabled "$clients" claude; then
        echo "直接运行 Claude:"
        echo "  ANTHROPIC_API_KEY=\"\$${key_env}\" ANTHROPIC_BASE_URL=$(shell_quote "$claude_base_url") claude --bare"
        echo ""
    fi
    if client_enabled "$clients" aider; then
        echo "直接运行 Aider:"
        echo "  AIDER_OPENAI_API_BASE=$(shell_quote "$base_url") AIDER_OPENAI_API_KEY=\"\$${key_env}\" aider --model $(shell_quote "openai/${model}") --no-stream"
        echo ""
    fi
    if client_enabled "$clients" qwen; then
        echo "直接运行 Qwen Code:"
        echo "  source $(shell_quote "$rc_file")"
        echo "  ${_fn_qwen}"
        echo ""
    fi
    if client_enabled "$clients" hermes; then
        echo "直接运行 Hermes:"
        echo "  hermes"
        echo ""
    fi
    echo ""
    if client_enabled "$clients" codex; then
        info "脱敏后的当前配置:"
        show_config "$codex_home"
    fi
}

main "$@"
