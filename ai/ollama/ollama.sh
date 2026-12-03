#!/usr/bin/env bash
# Ollama 唯一入口：安装、服务和模型操作分别执行。
set -euo pipefail
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/ai-hub/ollama"
PID_FILE="$STATE_DIR/serve.pid"
LOG_FILE="${OLLAMA_LOG_FILE:-$STATE_DIR/serve.log}"
export OLLAMA_HOST="${OLLAMA_HOST:-127.0.0.1:11434}"
export OLLAMA_NUM_PARALLEL="${OLLAMA_NUM_PARALLEL:-4}"
export OLLAMA_MAX_LOADED_MODELS="${OLLAMA_MAX_LOADED_MODELS:-2}"
DRY_RUN=false
FORCE=false
REMOVE_MODELS=false
REMOVE_CONFIG=false

help() {
    cat <<'EOF'
用法: ollama.sh <命令> [参数] [--dry-run]
  install / update            安装或更新程序，不启动服务、不下载模型
  start / stop / restart      管理本脚本启动的服务
  status / logs / doctor      状态、最近 100 行日志、环境检查
  cli <参数...>              透传 Ollama 原生命令
  model list                  列出本地模型
  model pull <模型>           显式下载模型
  model run <模型> [提示词]   运行本地模型，缺失时提示先 pull
  model rm <模型>             删除指定模型
  model import <名称> <GGUF>  从本地 GGUF 创建模型
  uninstall [--force]         仅删除程序，保留模型和配置
      --models / --config / --all  额外删除当前用户模型/配置
  -h / --help

环境变量: OLLAMA_HOST、OLLAMA_MODELS、OLLAMA_LOG_FILE、OLLAMA_VERSION。
macOS 12/13 默认兼容版本 v0.9.5；安装前检查 App 最低系统版本。
Linux 通过官方归档安装到 /usr/local，需要 tar、zstd 和 sudo 权限。
外部服务（App、brew services、systemd、Docker）由各自管理器停止。
Docker / Open WebUI 参考资源保留在 ai/ollama。
EOF
}
fail() { echo "[ollama] $*" >&2; return 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "缺少命令: $1"; }
run() {
    if [[ "$DRY_RUN" == true ]]; then printf '[dry-run]'; printf ' %q' "$@"; printf '\n';
    else "$@"; fi
}
root() { if [[ "$(id -u)" == 0 ]]; then run "$@"; else run sudo "$@"; fi; }
cli_path() {
    if command -v ollama >/dev/null 2>&1; then command -v ollama
    elif [[ -x /Applications/Ollama.app/Contents/Resources/ollama ]]; then echo /Applications/Ollama.app/Contents/Resources/ollama
    else fail "未安装 Ollama，请先执行 install"; fi
}
api_url() {
    local host="$OLLAMA_HOST"
    case "$host" in 0.0.0.0:*) host="127.0.0.1:${host##*:}" ;; esac
    case "$host" in http://*|https://*) echo "$host" ;; *) echo "http://$host" ;; esac
}
healthy() { curl -fsS --connect-timeout 1 --max-time 2 "$(api_url)/api/version" >/dev/null 2>&1; }
owned_pid() {
    [[ -f "$PID_FILE" && ! -L "$PID_FILE" ]] || return 1
    local pid command
    read -r pid < "$PID_FILE"
    [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 1 ]] || return 1
    command=$(ps -p "$pid" -o command= 2>/dev/null) || return 1
    [[ "$command" == *ollama*" serve" ]] || return 1
    [[ "$(ps -p "$pid" -o uid= | tr -d ' ')" == "$(id -u)" ]] || return 1
    echo "$pid"
}
download() {
    [[ "$1" == https://* ]] || return 1
    curl --fail --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 1800 --retry 2 -o "$2" "$1"
}
version_ge() {
    awk -v a="$1" -v b="$2" 'BEGIN {na=split(a,x,"."); nb=split(b,y,"."); n=na>nb?na:nb;
        for(i=1;i<=n;i++){if(x[i]+0>y[i]+0)exit 0;if(x[i]+0<y[i]+0)exit 1} exit 0}'
}
install_program() (
    local action="$1" os arch tmp version url required current previous
    os=$(uname -s); arch=$(uname -m)
    case "$os:$arch" in Darwin:arm64|Darwin:x86_64|Linux:aarch64|Linux:arm64|Linux:x86_64) ;;
        *) fail "不支持的平台: $os/$arch"; exit 1 ;; esac
    [[ "$DRY_RUN" == false ]] || { echo "[dry-run] $action Ollama ($os/$arch)，不启动服务或下载模型"; exit 0; }
    if [[ "$action" == install ]] && cli_path >/dev/null 2>&1; then echo "Ollama 已安装（更新请执行 update）"; exit 0; fi
    need curl
    if healthy; then fail "请先通过所属管理器停止 Ollama 服务，再安装或更新"; exit 1; fi
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/ai-hub-ollama.XXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    version="${OLLAMA_VERSION:-}"
    [[ -z "$version" || "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][a-zA-Z0-9.-]+)?$ ]] || { fail "无效版本号"; exit 1; }
    if [[ "$os" == Darwin ]]; then
        need unzip
        current=$(sw_vers -productVersion)
        version_ge "$current" 12.0 || { fail "需要 macOS 12 或更高版本"; exit 1; }
        if [[ -z "$version" ]] && ! version_ge "$current" 14.0; then version=v0.9.5; fi
        if [[ -n "$version" ]]; then url="https://github.com/ollama/ollama/releases/download/v${version#v}/Ollama-darwin.zip"
        else url="https://github.com/ollama/ollama/releases/latest/download/Ollama-darwin.zip"; fi
        download "$url" "$tmp/ollama.zip"
        unzip -q "$tmp/ollama.zip" 'Ollama.app/*' -d "$tmp"
        required=$(plutil -extract LSMinimumSystemVersion raw -o - "$tmp/Ollama.app/Contents/Info.plist")
        [[ -n "$required" ]] && version_ge "$current" "$required" || { fail "安装包需要 macOS ${required}，当前 $current"; exit 1; }
        [[ -x "$tmp/Ollama.app/Contents/Resources/ollama" ]] || { fail "安装包缺少 CLI"; exit 1; }
        previous="/Applications/.Ollama.ai-hub-previous.app"
        [[ ! -e "$previous" ]] || { fail "请先处理上次暂存 App: $previous"; exit 1; }
        [[ ! -e /Applications/Ollama.app ]] || root mv /Applications/Ollama.app "$previous"
        if ! root cp -R "$tmp/Ollama.app" /Applications/Ollama.app; then
            root rm -rf /Applications/Ollama.app
            [[ ! -e "$previous" ]] || root mv "$previous" /Applications/Ollama.app
            exit 1
        fi
        root mkdir -p /usr/local/bin
        if [[ ! -e /usr/local/bin/ollama && ! -L /usr/local/bin/ollama ]]; then
            root ln -s /Applications/Ollama.app/Contents/Resources/ollama /usr/local/bin/ollama
        fi
        [[ ! -e "$previous" ]] || root rm -rf "$previous"
    else
        need tar; need zstd
        case "$arch" in x86_64) arch=amd64 ;; *) arch=arm64 ;; esac
        if [[ -n "$version" ]]; then url="https://github.com/ollama/ollama/releases/download/v${version#v}/ollama-linux-$arch.tar.zst"
        else url="https://ollama.com/download/ollama-linux-$arch.tar.zst"; fi
        download "$url" "$tmp/ollama.tar.zst"
        mkdir "$tmp/new"
        tar --zstd -xf "$tmp/ollama.tar.zst" -C "$tmp/new"
        [[ -x "$tmp/new/bin/ollama" && -d "$tmp/new/lib/ollama" ]] || { fail "安装包结构无效"; exit 1; }
        previous=/usr/local/lib/ollama.ai-hub-previous
        [[ ! -e "$previous" ]] || { fail "请先处理上次暂存目录: $previous"; exit 1; }
        root mkdir -p /usr/local/bin /usr/local/lib
        [[ ! -e /usr/local/bin/ollama ]] || cp /usr/local/bin/ollama "$tmp/previous-bin"
        [[ ! -e /usr/local/lib/ollama ]] || root mv /usr/local/lib/ollama "$previous"
        if ! root cp -R "$tmp/new/lib/ollama" /usr/local/lib/ollama || ! root cp "$tmp/new/bin/ollama" /usr/local/bin/ollama; then
            root rm -rf /usr/local/lib/ollama
            [[ ! -e "$previous" ]] || root mv "$previous" /usr/local/lib/ollama
            if [[ -f "$tmp/previous-bin" ]]; then root cp "$tmp/previous-bin" /usr/local/bin/ollama; else root rm -f /usr/local/bin/ollama; fi
            exit 1
        fi
        [[ ! -e "$previous" ]] || root rm -rf "$previous"
    fi
    echo "安装完成；请显式执行 start 和 model pull <模型>。"
)
start_service() {
    [[ "$DRY_RUN" == false ]] || { echo "[dry-run] 启动本地 ollama serve"; return 0; }
    local bin pid n
    bin=$(cli_path) || return 1
    need curl
    if healthy; then echo "Ollama 服务已运行: $(api_url)"; return 0; fi
    if owned_pid >/dev/null; then fail "已有服务进程但不可用，请检查 logs"; return 1; fi
    mkdir -p "$STATE_DIR" "$(dirname "$LOG_FILE")"
    nohup "$bin" serve >>"$LOG_FILE" 2>&1 < /dev/null &
    pid=$!; printf '%s\n' "$pid" > "$PID_FILE"
    for ((n=0;n<15;n++)); do
        if healthy; then echo "Ollama 已启动，PID=$pid"; return 0; fi
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    kill "$pid" 2>/dev/null || true
    rm -f "$PID_FILE"
    fail "服务未就绪，请检查 $LOG_FILE"
}
stop_service() {
    [[ "$DRY_RUN" == false ]] || { echo "[dry-run] 停止本脚本记录的 Ollama 服务"; return 0; }
    local pid n
    if ! pid=$(owned_pid); then
        if healthy; then fail "服务由其他管理器启动，请使用 App / brew services / systemd / Docker 停止"; return 1; fi
        echo "本脚本没有运行中的 Ollama 服务"; return 0
    fi
    kill "$pid"
    for ((n=0;n<15;n++)); do
        if ! kill -0 "$pid" 2>/dev/null; then rm -f "$PID_FILE"; echo "Ollama 已停止"; return 0; fi
        sleep 1
    done
    fail "服务未在 15 秒内退出，保留 PID 供检查"
}
uninstall_program() {
    if [[ "$DRY_RUN" == true ]]; then
        echo "[dry-run] 卸载 Ollama 程序（Homebrew 或本入口安装的 App / /usr/local 文件）"
        echo "[dry-run] 删除默认模型=${REMOVE_MODELS}；删除配置和日志=${REMOVE_CONFIG}"
        return 0
    fi
    if [[ "$DRY_RUN" == false && "$FORCE" == false ]]; then
        [[ -t 0 ]] || { fail "非交互卸载请指定 --force，或先使用 --dry-run"; return 1; }
        local answer
        read -r -p "卸载 Ollama（models=$REMOVE_MODELS, config=${REMOVE_CONFIG}）？[y/N] " answer
        [[ "$answer" == y || "$answer" == Y ]] || return 0
    fi
    if [[ "$REMOVE_MODELS" == true && "${OLLAMA_MODELS:-$HOME/.ollama/models}" != "$HOME/.ollama/models" ]]; then
        fail "自定义 OLLAMA_MODELS 请手动清理"; return 1
    fi
    if [[ "$DRY_RUN" == false ]]; then stop_service || return 1; fi
    if command -v brew >/dev/null 2>&1 && brew list --formula ollama >/dev/null 2>&1; then
        run brew uninstall --formula ollama
    else
        case "$(uname -s)" in
            Darwin)
                root rm -rf /Applications/Ollama.app
                if [[ -L /usr/local/bin/ollama && "$(readlink /usr/local/bin/ollama)" == /Applications/Ollama.app/Contents/Resources/ollama ]]; then root rm -f /usr/local/bin/ollama; fi ;;
            Linux) root rm -f /usr/local/bin/ollama; root rm -rf /usr/local/lib/ollama ;;
            *) fail "不支持的平台"; return 1 ;;
        esac
    fi
    [[ "$REMOVE_MODELS" == false ]] || run rm -rf "$HOME/.ollama/models"
    if [[ "$REMOVE_CONFIG" == true ]]; then run rm -f "$HOME/.ollama/config.json"; run rm -f "$PID_FILE" "$LOG_FILE"; fi
    echo "Ollama 卸载完成（models=$REMOVE_MODELS, config=${REMOVE_CONFIG}）"
}
model_action() (
    local action="${1:-}" bin tmp
    [[ $# == 0 ]] || shift
    case "$action" in
        list) [[ $# == 0 ]] || { fail "model list 不接受参数"; exit 2; } ;;
        pull|rm) [[ $# == 1 ]] || { fail "model $action 需要一个模型名"; exit 2; } ;;
        run) [[ $# -ge 1 ]] || { fail "model run 需要模型名"; exit 2; } ;;
        import) [[ $# == 2 && -f "$2" && "$2" != *$'\n'* && "$2" != *'"""'* ]] || { fail "需要名称和有效 GGUF 文件"; exit 2; } ;;
        *) fail "未知模型命令: $action"; exit 2 ;;
    esac
    [[ "$action" == list || ( -n "${1:-}" && "${1:-}" != -* ) ]] || { fail "无效模型名"; exit 2; }
    if [[ "$DRY_RUN" == true ]]; then printf '[dry-run] model %s' "$action"; printf ' %q' "$@"; printf '\n'; exit 0; fi
    bin=$(cli_path)
    case "$action" in
        run) "$bin" show "$1" >/dev/null || { fail "本地没有该模型，请先执行 model pull $1"; exit 1; }; "$bin" run "$@" ;;
        import)
            tmp=$(mktemp "${TMPDIR:-/tmp}/ollama-modelfile.XXXXXX")
            trap 'rm -f "$tmp"' EXIT
            printf 'FROM """%s/%s"""\n' "$(cd "$(dirname "$2")" && pwd)" "$(basename "$2")" > "$tmp"
            "$bin" create "$1" -f "$tmp" ;;
        *) "$bin" "$action" "$@" ;;
    esac
)
main() {
    local action="${1:---help}" arg
    [[ $# == 0 ]] || shift
    local args=()
    for arg in "$@"; do
        if [[ "$action" == cli ]]; then args+=("$arg"); continue; fi
        case "$arg" in
            --dry-run) DRY_RUN=true ;;
            --force) [[ "$action" == uninstall ]] || { fail "--force 仅用于 uninstall"; return 2; }; FORCE=true ;;
            --models) REMOVE_MODELS=true ;;
            --config) REMOVE_CONFIG=true ;;
            --all) REMOVE_MODELS=true; REMOVE_CONFIG=true ;;
            *) args+=("$arg") ;;
        esac
    done
    [[ "$action" == uninstall || ( "$REMOVE_MODELS" == false && "$REMOVE_CONFIG" == false ) ]] || { fail "清理选项仅用于 uninstall"; return 2; }
    case "$action" in model|cli) ;; *) [[ ${#args[@]} == 0 ]] || { fail "多余参数: ${args[*]}"; return 2; } ;; esac
    case "$action" in
        -h|--help|help) help ;;
        install|update) install_program "$action" ;;
        start) start_service ;;
        stop) stop_service ;;
        restart) stop_service && start_service ;;
        status) if healthy; then echo "Ollama 服务可用: $(api_url)"; else echo "Ollama 服务未就绪"; return 1; fi ;;
        logs) [[ -f "$LOG_FILE" ]] || { fail "日志不存在: $LOG_FILE"; return 1; }; tail -n 100 "$LOG_FILE" ;;
        doctor) echo "平台: $(uname -s)/$(uname -m)"; cli_path || return 1; echo "模型目录: ${OLLAMA_MODELS:-$HOME/.ollama/models}"; main status ;;
        cli) local bin; bin=$(cli_path) || return 1; "$bin" "${args[@]}" ;;
        model) model_action "${args[@]}" ;;
        uninstall) uninstall_program ;;
        *) fail "未知命令: ${action}（使用 --help 查看帮助）"; return 2 ;;
    esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
