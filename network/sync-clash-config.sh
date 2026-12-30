#!/usr/bin/env bash
#
# 脚本名称: sync-clash-config.sh
# 功能说明: 自动发现本机已安装的 Clash 系客户端配置，按内容去重后列出供选择，
#           通过 SSH/scp 同步到目标主机对应客户端目录；目标为 Clash Verge Rev 时
#           自动注册 profiles.yaml 并激活选中配置（需重启应用时会自动启停）。
# 作者: opencode
# 日期: 2026-12-30
# 版本: 1.0.0
#
# 用法:
#   ./sync-clash-config.sh --host sky                 # 交互选择本机配置并同步到 sky
#   ./sync-clash-config.sh --host sky --check         # 只读：列出发现结果与目标状态
#   ./sync-clash-config.sh --host sky --dry-run       # 只打印将要执行的操作
#   ./sync-clash-config.sh --host sky --files 1,2     # 非交互同步指定序号
#   ./sync-clash-config.sh --host sky --all --yes     # 同步全部去重配置，所有确认取默认
#
# 环境变量:
#   CLASH_SYNC_TARGET_CLIENT  目标客户端 auto|verge|meta|mihomo（默认 auto）
#
# 安装模式: standalone

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/clash-sync.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

log_info()  { printf '[INFO]  %s\n' "$*" >&2; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }
error_exit() { log_error "$*"; exit 1; }
trap 'error_exit "脚本执行失败，行号: ${LINENO}"' ERR

# 选择函数在命令替换中执行，标准输出是管道，提示走标准错误。
has_tty() { [ -t 0 ] && [ -t 2 ]; }
command_exists() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# 参数
# ---------------------------------------------------------------------------
TARGET_HOST=""
SSH_PORT=""
SELECTION=""
SELECT_ALL=false
CHECK_ONLY=false
DRY_RUN=false
ASSUME_YES=false
NO_REGISTER=false
ACTIVATE_NAME=""
TARGET_CLIENT="${CLASH_SYNC_TARGET_CLIENT:-auto}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)
SCP_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

usage() {
    cat <<EOF
用法: $0 [选项] [目标主机]

自动发现本机 ClashX Meta / Clash Verge Rev / mihomo 的已安装配置，按内容去重后列出，
选择后同步到目标主机对应客户端目录；目标无该目录时询问是否创建（默认创建）。

选项:
  --host HOST         目标主机（~/.ssh/config 别名或 user@host，也可作为位置参数）
  --port PORT         SSH 端口（默认走 ~/.ssh/config）
  --files LIST        非交互选择，逗号分隔序号或文件名，如 1,3 或 free-nodes.yaml
  --all               选择全部去重后的配置
  --activate NAME     Verge Rev 目标下设为当前激活 profile 的文件名（默认仅首次激活）
  --no-register       仅拷贝文件到目标 profiles/，不修改 profiles.yaml
  --target-client X   目标客户端 auto|verge|meta|mihomo（默认按目标已安装情况自动探测；
                      仅列出目标平台可用的客户端，ClashX Meta 仅在 macOS 目标上可用）
  --check             只读：列出本机去重配置与目标目录/客户端状态，不写入
  --dry-run           打印将要执行的传输与注册操作，不实际执行
  --yes, -y           所有确认取默认（自动创建目录、自动激活首个配置）
  -h, --help          显示帮助

示例:
  $0 --host sky
  $0 --host sky --files 1,2 --yes
  $0 sky --all --check
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --host)        [ "$#" -ge 2 ] || error_exit "--host 缺少参数"; TARGET_HOST="$2"; shift 2 ;;
        --port)        [ "$#" -ge 2 ] || error_exit "--port 缺少参数"; SSH_PORT="$2"; shift 2 ;;
        --files)       [ "$#" -ge 2 ] || error_exit "--files 缺少参数"; SELECTION="$2"; shift 2 ;;
        --activate)    [ "$#" -ge 2 ] || error_exit "--activate 缺少参数"; ACTIVATE_NAME="$2"; shift 2 ;;
        --target-client) [ "$#" -ge 2 ] || error_exit "--target-client 缺少参数"; TARGET_CLIENT="$2"; shift 2 ;;
        --all)         SELECT_ALL=true; shift ;;
        --check)       CHECK_ONLY=true; shift ;;
        --dry-run)     DRY_RUN=true; shift ;;
        --yes|-y)      ASSUME_YES=true; shift ;;
        --no-register) NO_REGISTER=true; shift ;;
        -h|--help)     usage; exit 0 ;;
        -*)            error_exit "未知选项: $1" ;;
        *)             [ -z "$TARGET_HOST" ] || error_exit "目标主机重复指定: $1"; TARGET_HOST="$1"; shift ;;
    esac
done

case "$TARGET_CLIENT" in
    auto|verge|meta|mihomo) ;;
    *) error_exit "无效的 --target-client: ${TARGET_CLIENT}" ;;
esac

if [ -n "$SSH_PORT" ]; then
    case "$SSH_PORT" in
        ''|*[!0-9]*) error_exit "无效的 SSH 端口: ${SSH_PORT}" ;;
    esac
    SSH_OPTS+=(-p "$SSH_PORT")
    SCP_OPTS+=(-P "$SSH_PORT")
fi

command_exists ssh || error_exit "未找到 ssh 命令"
command_exists scp || error_exit "未找到 scp 命令"
if command_exists shasum; then
    HASH_CMD=(shasum -a 256)
elif command_exists sha256sum; then
    HASH_CMD=(sha256sum)
else
    error_exit "未找到 shasum / sha256sum，无法为配置去重"
fi

remote_quote() {
    # 空字符串必须显式输出 ''，否则拼进远端命令行后参数会被吞掉，导致后续位置参数整体前移
    if [ -z "${1:-}" ]; then printf "''"; return 0; fi
    printf '%s' "$1" | sed "s/'/'\\\\''/g; s/^/'/; s/\$/'/"
}
ssh_run() { ssh "${SSH_OPTS[@]}" "$TARGET_HOST" "$@"; }
# 从 stdin 读取远端脚本，并对位置参数做安全引号转义（支持路径含空格）
ssh_run_stdin() {
    local args="" a
    for a in "$@"; do args="${args:+$args }$(remote_quote "$a")"; done
    ssh "${SSH_OPTS[@]}" "$TARGET_HOST" "bash -s ${args}"
}
scp_run() { scp -p "${SCP_OPTS[@]}" "$@"; }

# ---------------------------------------------------------------------------
# 1) 本机客户端与配置文件发现
# ---------------------------------------------------------------------------
CLIENT_NAMES=()   # meta | verge | mihomo
CLIENT_LABELS=()  # 显示名
CLIENT_DIRS=()    # 配置文件所在目录

verge_dirs_local() {
    # macOS 放在 Library/Application Support；Linux 放在 XDG 数据目录
    # 注意：Linux 下 .local/share 与 .local/share/io.github.clash-verge-rev.clash-verge-rev 是客户端数据的唯一位置，
    # 早期版本只列了 .config/clash-verge*，导致已安装却报“未发现本机已安装”的配置目录。
    printf '%s\n' \
        "$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev" \
        "${XDG_DATA_HOME:-$HOME/.local/share}/io.github.clash-verge-rev.clash-verge-rev" \
        "$HOME/.config/clash-verge-rev" \
        "$HOME/.config/clash-verge"
}

# ---------------------------------------------------------------------------
# 平台能力：按 uname 平台族判断客户端是否可能存在，不针对具体发行版硬编码
#   macOS: Clash Verge Rev / ClashX Meta / mihomo
#   Linux: Clash Verge Rev / mihomo（ClashX Meta 是 macOS 专属 GUI 客户端）
# ---------------------------------------------------------------------------
os_family() {
    case "${1:-$(uname -s)}" in
        Darwin) printf 'macos' ;;
        Linux)  printf 'linux' ;;
        *)      printf 'other' ;;
    esac
}

platform_display() {
    case "$1" in
        macos) printf 'macOS' ;;
        linux) printf 'Linux' ;;
        *)     printf '未知平台' ;;
    esac
}

client_label() {
    case "$1" in
        verge)  printf 'Clash Verge Rev' ;;
        meta)   printf 'ClashX Meta' ;;
        mihomo) printf 'mihomo' ;;
        *)      printf '%s' "$1" ;;
    esac
}

client_supported_on() {
    local client="$1" fam="$2"
    case "$client" in
        verge|mihomo) [ "$fam" = macos ] || [ "$fam" = linux ] ;;
        meta)         [ "$fam" = macos ] ;;
        *)            return 1 ;;
    esac
}

# 按平台输出可用客户端，顺序即菜单顺序（首个为默认）
list_supported_clients() {
    local fam="$1" c
    for c in verge meta mihomo; do
        client_supported_on "$c" "$fam" && printf '%s\n' "$c"
    done
}

supported_clients_text() {
    local fam="$1" out="" c
    while IFS= read -r c; do
        out="${out:+$out / }$(client_label "$c")"
    done < <(list_supported_clients "$fam")
    printf '%s' "$out"
}

discover_local_clients() {
    # ClashX Meta：仅 macOS 存在（Linux 上 ~/.config/clash.meta 只是内核配置目录，不是客户端）
    if client_supported_on meta "$(os_family)"; then
        if [ -d "$HOME/.config/clash.meta" ]; then
            CLIENT_NAMES+=(meta); CLIENT_LABELS+=("ClashX Meta"); CLIENT_DIRS+=("$HOME/.config/clash.meta")
        fi
    fi

    # Clash Verge Rev（配置在其 profiles/ 子目录）
    local d
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        if [ -d "$d/profiles" ]; then
            CLIENT_NAMES+=(verge); CLIENT_LABELS+=("Clash Verge Rev"); CLIENT_DIRS+=("$d/profiles")
            break
        fi
    done < <(verge_dirs_local)

    # 独立 mihomo
    if [ -d "$HOME/.config/mihomo" ]; then
        CLIENT_NAMES+=(mihomo); CLIENT_LABELS+=("mihomo"); CLIENT_DIRS+=("$HOME/.config/mihomo")
    fi
}

# 只保留像完整 Clash 配置的文件：非备份/伴生文件、>=1KB、含顶层 Clash 配置键
is_real_config() {
    local f="$1" base size
    base="$(basename "$f")"
    case "$base" in
        .*|*.bak*|*.backup*|*.state.json|Merge.yaml|Script.js|*.js) return 1 ;;
    esac
    size=$(wc -c < "$f" | tr -d ' ')
    [ "$size" -ge 1024 ] || return 1
    grep -Eq '^(proxies|proxy-groups|rules|mixed-port|port|dns):' "$f" || return 1
    return 0
}

HASH_INDEX="$TMP_DIR/hash.index"
: > "$HASH_INDEX"
SRC_HASHES=()
SRC_FILES=()      # 本地路径
SRC_BASES=()      # 文件名
SRC_CLIENTS=()    # 客户端类型
SRC_LABELS=()     # 客户端显示名
SRC_DUPS=()       # 去重掉的重复份数

collect_local_configs() {
    local ci dir f hash first_idx dup_of base
    for ci in "${!CLIENT_DIRS[@]}"; do
        dir="${CLIENT_DIRS[$ci]}"
        while IFS= read -r -d '' f; do
            is_real_config "$f" || continue
            hash="$("${HASH_CMD[@]}" "$f" | awk '{print $1}')"
            first_idx="$(awk -F '\t' -v h="$hash" '$1==h {print $2; exit}' "$HASH_INDEX")"
            if [ -n "$first_idx" ]; then
                dup_of="$first_idx"
                # 同一 hash 已收录，累计重复计数
                SRC_DUPS[$((dup_of - 1))]=$(( ${SRC_DUPS[$((dup_of - 1))]} + 1 ))
                awk -F '\t' -v i="$dup_of" '$2==i { $3=$3+1 } { print $1 "\t" $2 "\t" $3 }' \
                    "$HASH_INDEX" > "$HASH_INDEX.tmp"
                mv "$HASH_INDEX.tmp" "$HASH_INDEX"
                log_debug_dup "$dup_of" "$(basename "$f")"
                continue
            fi
            base="$(basename "$f")"
            SRC_HASHES+=("$hash")
            SRC_FILES+=("$f")
            SRC_BASES+=("$base")
            SRC_CLIENTS+=("${CLIENT_NAMES[$ci]}")
            SRC_LABELS+=("${CLIENT_LABELS[$ci]}")
            SRC_DUPS+=(0)
            printf '%s\t%s\t0\n' "$hash" "$((${#SRC_FILES[@]}))" >> "$HASH_INDEX"
        done < <(find "$dir" -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) -print0 2>/dev/null)
    done
}

log_debug_dup() {
    [ "${DEBUG:-0}" = "1" ] && log_info "去重: $2 与 #$1 内容相同" || true
}

# ---------------------------------------------------------------------------
# 2) 目标主机探测
# ---------------------------------------------------------------------------
# 输出格式：每行 KEY=VALUE
TARGET_OS=""
TARGET_HOME=""
TARGET_VERGE_APPDIR=""
TARGET_META_DIR=""
TARGET_MIHOMO_DIR=""
TARGET_VERGE_BIN=""
TARGET_MIHOMO_BIN=""
TARGET_RUNNING_VERGE=false

probe_remote() {
    local out
    out="$(ssh_run_stdin <<'REMOTE_PROBE'
#!/usr/bin/env bash
printf 'OS=%s\n' "$(uname -s)"
printf 'HOME=%s\n' "$HOME"
case "$(uname -s)" in
  Darwin)
    verge_dirs=("$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev")
    meta_dirs=("$HOME/.config/clash.meta")
    ;;
  *)
    verge_dirs=("$HOME/.local/share/io.github.clash-verge-rev.clash-verge-rev" \
                "$HOME/.config/clash-verge-rev" "$HOME/.config/clash-verge")
    meta_dirs=()
    ;;
esac

# 已初始化的配置目录
for d in "${verge_dirs[@]}"; do
  if [ -f "$d/profiles.yaml" ] || [ -f "$d/clash-verge.yaml" ] || [ -d "$d/profiles" ]; then
    printf 'VERGE_DIR=%s\n' "$d"
    break
  fi
done
for d in "${meta_dirs[@]}"; do
  if [ -d "$d" ]; then printf 'META_DIR=%s\n' "$d"; break; fi
done
[ -d "$HOME/.config/mihomo" ] && printf 'MIHOMO_DIR=%s\n' "$HOME/.config/mihomo"

# 已安装但尚未初始化（有程序无配置）也算探测到客户端
if command -v clash-verge >/dev/null 2>&1 || command -v verge-mihomo >/dev/null 2>&1; then
  printf 'VERGE_BIN=1\n'
fi
command -v mihomo >/dev/null 2>&1 && printf 'MIHOMO_BIN=1\n'

pgrep -x clash-verge >/dev/null 2>&1 && printf 'RUNNING_VERGE=1\n'
pgrep -x 'ClashX Meta' >/dev/null 2>&1 && printf 'RUNNING_META=1\n'
true
REMOTE_PROBE
)" || error_exit "无法连接目标主机 ${TARGET_HOST}"

    TARGET_VERGE_APPDIR=""; TARGET_META_DIR=""; TARGET_MIHOMO_DIR=""
    TARGET_VERGE_BIN=""; TARGET_MIHOMO_BIN=""; TARGET_RUNNING_VERGE=false
    while IFS='=' read -r k v; do
        case "$k" in
            OS)             TARGET_OS="$v" ;;
            HOME)           TARGET_HOME="$v" ;;
            VERGE_DIR)      TARGET_VERGE_APPDIR="$v" ;;
            META_DIR)       TARGET_META_DIR="$v" ;;
            MIHOMO_DIR)     TARGET_MIHOMO_DIR="$v" ;;
            VERGE_BIN)      TARGET_VERGE_BIN="$v" ;;
            MIHOMO_BIN)     TARGET_MIHOMO_BIN="$v" ;;
            RUNNING_VERGE)  TARGET_RUNNING_VERGE=true ;;
        esac
    done <<< "$out"
}

# 目标客户端对应的配置目录（按已安装情况或显式指定）；若不存在则给默认路径
resolve_target_dir() {
    local client="$1"
    [ -n "$TARGET_HOME" ] || error_exit "无法获取目标主机的 HOME 目录"
    case "$client" in
        verge)
            if [ -n "$TARGET_VERGE_APPDIR" ]; then
                TARGET_BASE_DIR="$TARGET_VERGE_APPDIR"
            elif [ "$TARGET_OS" = "Darwin" ]; then
                TARGET_BASE_DIR="$TARGET_HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
            else
                TARGET_BASE_DIR="$TARGET_HOME/.local/share/io.github.clash-verge-rev.clash-verge-rev"
            fi
            TARGET_DIR="$TARGET_BASE_DIR/profiles" ;;
        meta)
            TARGET_BASE_DIR="$TARGET_HOME/.config/clash.meta"
            TARGET_DIR="$TARGET_BASE_DIR" ;;
        mihomo)
            TARGET_BASE_DIR="$TARGET_HOME/.config/mihomo"
            TARGET_DIR="$TARGET_BASE_DIR" ;;
    esac
}

detect_target_client() {
    local fam choice="" i avail=() labels=() prompt
    fam="$(os_family "${TARGET_OS:-}")"

    # 显式指定时校验目标平台是否可能存在该客户端
    if [ "$TARGET_CLIENT" != "auto" ]; then
        if ! client_supported_on "$TARGET_CLIENT" "$fam"; then
            error_exit "目标主机 ${TARGET_HOST}（$(platform_display "$fam")）不支持 $(client_label "$TARGET_CLIENT")；可用: $(supported_clients_text "$fam")"
        fi
        printf '%s' "$TARGET_CLIENT"; return 0
    fi

    # 1) 已有配置目录：直接判定
    if [ -n "$TARGET_VERGE_APPDIR" ] || [ "$TARGET_RUNNING_VERGE" = true ]; then
        printf 'verge'; return 0
    fi
    if [ -n "$TARGET_META_DIR" ] && client_supported_on meta "$fam"; then
        printf 'meta'; return 0
    fi
    if [ -n "$TARGET_MIHOMO_DIR" ]; then
        printf 'mihomo'; return 0
    fi

    # 2) 已安装程序但尚未初始化：按程序判定，不再追问
    if [ -n "$TARGET_VERGE_BIN" ]; then
        log_warn "目标主机已安装 Clash Verge Rev，但尚无配置目录，将按默认路径创建。"
        printf 'verge'; return 0
    fi
    if [ -n "$TARGET_MIHOMO_BIN" ]; then
        log_warn "目标主机已安装 mihomo，但尚无配置目录，将按默认路径创建。"
        printf 'mihomo'; return 0
    fi

    # 3) 完全未安装：只列目标平台可用的客户端
    while IFS= read -r i; do
        avail+=("$i"); labels+=("$(client_label "$i")")
    done < <(list_supported_clients "$fam")

    log_warn "未在 ${TARGET_HOST}（$(platform_display "$fam")）发现已安装的 Clash 客户端；可选: $(supported_clients_text "$fam")"
    if [ "$ASSUME_YES" = true ] || [ "$CHECK_ONLY" = true ] || [ "$DRY_RUN" = true ] || ! has_tty; then
        printf '%s' "${avail[0]}"; return 0
    fi

    prompt="请选择目标客户端 ["
    for i in "${!avail[@]}"; do
        if [ "$i" -eq 0 ]; then
            prompt+="$((i + 1))=${labels[$i]}(默认)"
        else
            prompt+="/$((i + 1))=${labels[$i]}"
        fi
    done
    prompt+="]: "
    printf '%s' "$prompt" >&2
    read -r choice || true
    case "$choice" in
        '') printf '%s' "${avail[0]}" ;;
        *[!0-9]*)
            for i in "${!avail[@]}"; do
                if [ "${avail[$i]}" = "$choice" ]; then printf '%s' "$choice"; return 0; fi
            done
            log_warn "无效选择，使用默认 $(client_label "${avail[0]}")"
            printf '%s' "${avail[0]}" ;;
        *)
            if [ "$((10#$choice))" -ge 1 ] && [ "$((10#$choice))" -le "${#avail[@]}" ]; then
                printf '%s' "${avail[$((10#$choice - 1))]}"
            else
                log_warn "无效选择，使用默认 $(client_label "${avail[0]}")"
                printf '%s' "${avail[0]}"
            fi ;;
    esac
}

# ---------------------------------------------------------------------------
# 3) 列出配置并让用户选择
# ---------------------------------------------------------------------------
print_config_list() {
    local i size label dup
    printf '\n发现 %s 个已安装客户端，去重后共 %s 份配置：\n\n' "${#CLIENT_DIRS[@]}" "${#SRC_FILES[@]}"
    for i in "${!SRC_FILES[@]}"; do
        size="$(du -h "${SRC_FILES[$i]}" | awk '{print $1}')"
        label="${SRC_LABELS[$i]}"
        dup="${SRC_DUPS[$i]}"
        printf ' %2d) [%s] %s  (%s)  %s' "$((i + 1))" "$label" "${SRC_BASES[$i]}" "$size" "${SRC_FILES[$i]}"
        [ "$dup" -gt 0 ] && printf '  (已合并同内容 %s 份)' "$dup"
        printf '\n'
    done
    printf '\n'
}

select_indices() {
    local input=""
    if [ "$SELECT_ALL" = true ]; then
        for i in "${!SRC_FILES[@]}"; do printf '%s ' "$((i + 1))"; done
        return 0
    fi
    if [ -n "$SELECTION" ]; then
        input="$SELECTION"
    elif has_tty; then
        printf '请选择要传输的配置编号（逗号分隔，如 1,3；a=全部，q=取消）: ' >&2
        read -r input || true
    else
        error_exit "非交互模式请用 --files 或 --all 选择要传输的配置"
    fi

    case "$input" in
        q|Q|'') return 0 ;;
        a|A|all|ALL)
            for i in "${!SRC_FILES[@]}"; do printf '%s ' "$((i + 1))"; done
            return 0 ;;
    esac

    local item idx n="${#SRC_FILES[@]}" found
    IFS=',' read -r -a items <<< "$input"
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | tr -d '[:space:]')"
        [ -n "$item" ] || continue
        idx=""
        case "$item" in
            ''|*[!0-9]*)
                for i in "${!SRC_BASES[@]}"; do
                    if [ "${SRC_BASES[$i]}" = "$item" ]; then
                        [ -z "$idx" ] || error_exit "多个配置同名，请改用编号: $item"
                        idx="$((i + 1))"
                    fi
                done
                ;;
            *)
                if [ "$item" -ge 1 ] && [ "$item" -le "$n" ]; then idx="$((10#$item))"; fi
                ;;
        esac
        [ -n "$idx" ] || error_exit "无效选择: $item"
        printf '%s ' "$idx"
    done
}

# ---------------------------------------------------------------------------
# 4) 目标目录创建与文件传输
# ---------------------------------------------------------------------------
remote_mkdir() {
    local d="$1"
    ssh_run_stdin "$d" <<'REMOTE_MKDIR' >/dev/null
set -e
mkdir -p -- "$1"
REMOTE_MKDIR
}

remote_backup_if_exists() {
    local dest="$1"
    ssh_run_stdin "$dest" <<'REMOTE_BACKUP' >/dev/null
set -e
if [ -f "$1" ]; then
  cp -a -- "$1" "$1.bak.$(date +%Y%m%d%H%M%S)"
fi
REMOTE_BACKUP
}

remote_register_verge() {
    # $1: 目标 appdir（含 profiles.yaml），$2: 待激活文件名（可空），$3: 清单（每行 uid|name|file）
    local appdir="$1" activate_file="$2" manifest="$3" manifest_b64
    command_exists base64 || error_exit "未找到 base64 命令，无法注册 Verge Rev profile"
    # Base64 编码后仅含单行字符，避免多行清单在 SSH 命令行中被二次解析
    manifest_b64="$(printf '%s\n' "$manifest" | base64 | tr -d '\n')"
    ssh_run_stdin "$appdir" "$activate_file" "$manifest_b64" <<'REMOTE_REGISTER' | sed 's/^/  /' >&2
set -euo pipefail
APPDIR="$1"
ACTIVATE_FILE="$2"
MANIFEST_B64="$3"
PROFILES="$APPDIR/profiles.yaml"
[ -d "$APPDIR/profiles" ] || mkdir -p "$APPDIR/profiles"

WAS_RUNNING=0
SAVED_ENV=""
pid="$(pgrep -x clash-verge | head -n 1 || true)"
if [ -n "$pid" ]; then
  WAS_RUNNING=1
  if [ -r "/proc/$pid/environ" ]; then
    SAVED_ENV="$(tr '\0' '\n' < "/proc/$pid/environ" | grep -E '^(DISPLAY|WAYLAND_DISPLAY|XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS|HOME|USER|XDG_CURRENT_DESKTOP|DESKTOP_SESSION)=' || true)"
  fi
  pkill -TERM -x clash-verge 2>/dev/null || true
  for _ in $(seq 1 20); do pgrep -x clash-verge >/dev/null || break; sleep 0.5; done
  # 等待退出时的配置回写完成，否则会覆盖下面写入的 profiles.yaml
  sleep 1
fi

if [ -f "$PROFILES" ]; then
  cp -a "$PROFILES" "$PROFILES.bak.$(date +%Y%m%d%H%M%S)"
fi

RAW="$(mktemp)"
ENTRIES="$(mktemp)"
printf '%s\n' "$MANIFEST_B64" | base64 -d > "$RAW"

# 同文件更新时沿用原标识，避免内容变化后 current 指向已移除的条目。
if [ -f "$PROFILES" ]; then
  awk -F '|' '
    FILENAME == ARGV[1] {
      if ($0 ~ /^[[:space:]]*-[[:space:]]+uid:/) {
        u=$0; sub(/^.*uid:[[:space:]]*/, "", u); gsub(/["\047[:space:]]/, "", u)
      } else if ($0 ~ /^[[:space:]]+file:/ && u ~ /^[A-Za-z0-9_-]+$/) {
        f=$0; sub(/^[[:space:]]*file:[[:space:]]*/, "", f); gsub(/["\047]/, "", f)
        known[f]=u
      }
      next
    }
    {
      id=($3 in known ? known[$3] : $1)
      if (seen[id]++) exit 1
      print id "|" $2 "|" $3
    }
  ' "$PROFILES" "$RAW" > "$ENTRIES"
  mv "$ENTRIES" "$RAW"
  : > "$ENTRIES"
fi

# 生成 Clash Verge Rev 原生格式的条目（列表项与 items: 同级，顶格 "- uid:"）
NOW="$(date +%s)"
while IFS='|' read -r uid name file; do
  [ -n "$uid" ] || continue
  printf '%s\n' \
    "- uid: $uid" \
    "  type: local" \
    "  name: '$name'" \
    "  file: '$file'" \
    "  updated: $NOW" \
    "  option:" \
    "    merge: ''" \
    "    script: ''" \
    "    rules: ''" \
    "    proxies: ''" \
    "    groups: ''" >> "$ENTRIES"
done < "$RAW"

# 按整块移除同 uid 或同文件的旧条目，并把 items: null 规范为 items:
{
  if [ -f "$PROFILES" ]; then
    awk -v raw="$RAW" '
      BEGIN {
        while ((getline line < raw) > 0) {
          n=split(line, p, "|")
          if (n >= 3) { du[p[1]]=1; df[p[3]]=1 }
        }
        close(raw)
        block=""; drop=0; has_items=0
      }
      function flush() { if (block != "" && !drop) printf "%s", block; block=""; drop=0 }
      /^[[:space:]]*items:[[:space:]]*$/ || /^[[:space:]]*items:[[:space:]]*null[[:space:]]*$/ {
        flush(); has_items=1; print "items:"; next
      }
      /^[[:space:]]*-/ { flush() }
      /^[^[:space:]#-]/ { flush(); print; next }
      { block = block $0 "\n" }
      match($0, /uid:[[:space:]]*[^[:space:]]+/) {
        s=substr($0,RSTART,RLENGTH); sub(/uid:[[:space:]]*/,"",s)
        if (s in du) drop=1
      }
      match($0, /file:[[:space:]]*[^[:space:]]+/) {
        s=substr($0,RSTART,RLENGTH); sub(/file:[[:space:]]*/,"",s)
        gsub(/["\047]/, "", s)
        if (s in df) drop=1
      }
      END {
        flush()
        if (!has_items) print "items:"
      }
    ' "$PROFILES"
  else
    printf '# Profiles Config for Clash Verge\ncurrent: null\nitems:\n'
  fi
  cat "$ENTRIES"
} > "$PROFILES.tmp"
mv "$PROFILES.tmp" "$PROFILES"
chmod 600 "$PROFILES"

# 激活：显式指定优先；原 current 为空时激活第一个
activate_uid() {
  local u="$1"
  if grep -q '^current:' "$PROFILES"; then
    awk -v v="$u" '/^current:/ { print "current: " v; next } { print }' "$PROFILES" > "$PROFILES.t"
  else
    { printf 'current: %s\n' "$u"; cat "$PROFILES"; } > "$PROFILES.t"
  fi
  mv "$PROFILES.t" "$PROFILES"
}

if [ -n "$ACTIVATE_FILE" ]; then
  ACTIVATE_UID="$(awk -F '|' -v f="$ACTIVATE_FILE" '$3==f {print $1; exit}' "$RAW")"
  if [ -n "$ACTIVATE_UID" ]; then
    activate_uid "$ACTIVATE_UID"
    echo "已激活 profile: $ACTIVATE_FILE (uid=$ACTIVATE_UID)"
  fi
else
  CUR="$(sed -n 's/^current:[[:space:]]*//p' "$PROFILES" | head -n 1 | tr -d '"'\'' \t\r')"
  if [ -z "$CUR" ] || [ "$CUR" = "null" ]; then
    FIRST_UID="$(head -n 1 "$ENTRIES" | sed -n 's/^- uid:[[:space:]]*//p')"
    if [ -n "$FIRST_UID" ]; then
      activate_uid "$FIRST_UID"
      echo "已激活首个 profile: $FIRST_UID"
    fi
  fi
fi
rm -f "$ENTRIES" "$RAW"

if [ "$WAS_RUNNING" = "1" ]; then
  if [ -n "$SAVED_ENV" ]; then
    while IFS='=' read -r ek ev; do
      [ -n "$ek" ] && export "$ek=$ev"
    done <<< "$SAVED_ENV"
  fi
  nohup /usr/bin/clash-verge >/dev/null 2>&1 </dev/null &
  sleep 2
  echo "已重启 Clash Verge Rev"
else
  echo "Clash Verge Rev 原本未运行，请手动启动以加载新配置"
fi
REMOTE_REGISTER
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
main() {
    discover_local_clients
    if [ "${#CLIENT_DIRS[@]}" -eq 0 ]; then
        error_exit "未发现本机已安装的 ClashX Meta / Clash Verge Rev / mihomo 配置目录"
    fi
    collect_local_configs
    if [ "${#SRC_FILES[@]}" -eq 0 ]; then
        error_exit "未在已发现的配置目录中找到有效的 Clash 配置文件"
    fi
    print_config_list

    if [ "$TARGET_HOST" = "" ]; then
        if ! has_tty; then
            error_exit "非交互模式请用 --host 指定目标主机"
        fi
        printf '请输入目标主机（~/.ssh/config 别名或 user@host）: '
        read -r TARGET_HOST || true
    fi
    [ -n "$TARGET_HOST" ] || error_exit "目标主机不能为空"

    log_info "探测目标主机 ${TARGET_HOST} ..."
    probe_remote
    local client=""
    client="$(detect_target_client)"
    resolve_target_dir "$client"
    log_info "目标客户端: ${client}；目标目录: ${TARGET_HOST}:${TARGET_DIR}"

    if [ "$CHECK_ONLY" = true ]; then
        log_info "--check 完成：未传输任何文件"
        exit 0
    fi

    local chosen
    chosen="$(select_indices)"
    [ -n "$chosen" ] || { log_info "未选择配置，退出。"; exit 0; }

    # 在远端创建目录或写文件前完成整批校验。
    local selected_base previous_idx selected_idx
    local seen_indices=""
    for selected_idx in $chosen; do
        selected_base="${SRC_BASES[$((selected_idx - 1))]}"
        if [[ ! "$selected_base" =~ ^[[:alnum:]_.-]+$ ]]; then
            error_exit "配置文件名仅支持中英文、数字、点、下划线和短横线: $selected_base"
        fi
        for previous_idx in $seen_indices; do
            if [ "${SRC_BASES[$((previous_idx - 1))]}" = "$selected_base" ]; then
                error_exit "目标文件名重复，请分开选择或重命名: $selected_base"
            fi
        done
        seen_indices="$seen_indices $selected_idx"
    done

    local dir_exists=false
    if ssh_run_stdin "$TARGET_DIR" <<'REMOTE_EXISTS' >/dev/null 2>&1
[ -d "$1" ]
REMOTE_EXISTS
    then
        dir_exists=true
    fi

    if [ "$dir_exists" = false ]; then
        log_warn "目标目录 ${TARGET_HOST}:${TARGET_DIR} 不存在。"
        if [ "$CHECK_ONLY" = true ] || [ "$DRY_RUN" = true ]; then
            log_info "（只读模式，不创建目录）"
        else
            local answer=""
            if [ "$ASSUME_YES" = true ]; then
                answer="y"
            elif has_tty; then
                printf '是否创建目标目录? [Y/n] '
                read -r answer || true
            else
                answer="y"
            fi
            case "$answer" in
                n|N|no|NO) log_info "已取消创建目录，退出。"; exit 0 ;;
                *) remote_mkdir "$TARGET_DIR"; log_info "已创建目标目录: ${TARGET_DIR}" ;;
            esac
        fi
    fi

    local manifest="" idx base name uid activate_file=""
    for idx in $chosen; do
        base="${SRC_BASES[$((idx - 1))]}"
        name="${base%.*}"
        uid="L-${SRC_HASHES[$((idx - 1))]}"
        if [ "$client" = verge ]; then
            if [ -n "$manifest" ]; then
                manifest="${manifest}
${uid}|${name}|${base}"
            else
                manifest="${uid}|${name}|${base}"
            fi
        fi
    done

    if [ "$DRY_RUN" = true ]; then
        log_info "[dry-run] 目标客户端: ${client}，目标目录: ${TARGET_HOST}:${TARGET_DIR}"
        for idx in $chosen; do
            printf '  [dry-run] scp %s -> %s:%s/%s\n' \
                "${SRC_FILES[$((idx - 1))]}" "$TARGET_HOST" "$TARGET_DIR" "${SRC_BASES[$((idx - 1))]}" >&2
        done
        [ "$client" = verge ] && [ "$NO_REGISTER" = false ] && log_info "[dry-run] 更新 ${TARGET_HOST} 上 profiles.yaml 并按需重启 Clash Verge Rev" || true
        exit 0
    fi

    local dest
    for idx in $chosen; do
        base="${SRC_BASES[$((idx - 1))]}"
        dest="${TARGET_DIR}/${base}"
        remote_backup_if_exists "$dest"
        scp_run "${SRC_FILES[$((idx - 1))]}" "${TARGET_HOST}:${dest}"
        log_info "已传输: ${base} -> ${TARGET_HOST}:${dest}"
    done

    if [ "$client" = verge ] && [ "$NO_REGISTER" = false ] && [ -n "$manifest" ]; then
        activate_file=""
        if [ -n "$ACTIVATE_NAME" ]; then
            activate_file="$ACTIVATE_NAME"
        fi
        log_info "正在注册 Clash Verge Rev 配置到 profiles.yaml ..."
        remote_register_verge "$TARGET_BASE_DIR" "$activate_file" "$manifest"
    fi

    log_info "同步完成。已传输 $(printf '%s' "$chosen" | wc -w | tr -d ' ') 份配置到 ${TARGET_HOST}。"
}

main "$@"
