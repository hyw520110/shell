#!/bin/bash

# 通用启动脚本
# 支持启动查看日志并监听启动成功或启动失败自动退出

set -euo pipefail  # 严格模式：遇到错误立即退出，未定义变量报错，管道错误传播

# --- 公共变量定义 ---
# 获取当前 IP 时忽略的虚拟网卡；可通过部署目录 .env 覆盖。
NETWORK_IGNORED="${NETWORK_IGNORED:-uengine0,xdroid0,br*,ve*,docker*,veth*,lo}"
# 当前内网网卡；为空时启动脚本按默认出口自动识别。
NETWORK_PREFERRED="${NETWORK_PREFERRED:-}"
# 当前服务注册到 Nacos 的内网 IP；为空时按 NETWORK_PREFERRED 自动识别。
NETWORK_PREFERRED_IP="${NETWORK_PREFERRED_IP:-}"

# --- 全局变量定义 ---
readonly CURRENT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ "$(basename "$CURRENT_DIR")" = bin ]; then BASE_DIR="${CURRENT_DIR%/*}"; else BASE_DIR="$CURRENT_DIR"; fi
BASE_DIR="${APP_HOME:-$BASE_DIR}"
DEVELOPMENT_MODULE=""
DEVELOPMENT_MODE=false
BUILD_PROJECT_DIR=""
LAUNCH_KIND=jar
LAUNCH_PREVIEW=false
JAVA_ENTRY=()
FOREGROUND=auto
START_ALL=false
QUIET_START=false
SKIP_DEVELOPMENT_SELECTION=false
resolve_start_directory() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --base-dir) [[ $# -ge 2 ]] || { echo '--base-dir 需要目录' >&2; return 1; }; BASE_DIR="$2"; shift 2 ;;
            --dry-run) LAUNCH_PREVIEW=true; shift ;;
            -n|--app-name) [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { echo '--app-name 需要应用名；静默启动请用 -q/--no-startup-log' >&2; return 1; }; [ -z "$DEVELOPMENT_MODULE" ] || { echo "不能重复指定应用名" >&2; return 2; }; DEVELOPMENT_MODULE="$2"; shift 2 ;;
            -j|--jvm-opts|-t|--timeout|-p|--debug-port|--skywalking-backend|--skywalking-log-level|--skywalking-opts|--log-context) [[ $# -ge 2 ]] || return 1; shift 2 ;;
            --all) START_ALL=true; SKIP_DEVELOPMENT_SELECTION=true; shift ;;
            -c|--console) [ "$FOREGROUND" != false ] || { echo '不能同时指定 --console 和 --background' >&2; return 2; }; FOREGROUND=true; shift ;;
            -b|--background) [ "$FOREGROUND" != true ] || { echo '不能同时指定 --console 和 --background' >&2; return 2; }; FOREGROUND=false; shift ;;
            -q|--no-startup-log) QUIET_START=true; shift ;;
            -h|--help) SKIP_DEVELOPMENT_SELECTION=true; shift ;;
            *) shift ;;
        esac
    done
}
# 输出选中的下标；菜单走 stderr，避免污染调用者的命令替换结果。
select_start_candidate() {
    local selected=0 input="" key suffix i count=$# answer matches match
    local labels=("$@")
    if [ "$count" -eq 1 ]; then printf '0\n'; return 0; fi
    if [ ! -t 0 ] || [ ! -t 2 ] || [ "${TERM:-dumb}" = dumb ]; then
        printf '存在多个可启动候选，请使用 -n 指定模块或在交互终端选择：\n' >&2
        printf '  %s\n' "$@" >&2
        return 1
    fi
    printf '请选择启动应用（↑↓ 移动，回车确认；也可输入编号或名称）：\n' >&2
    while :; do
        for ((i=0; i<count; i++)); do
            if [ "$i" -eq "$selected" ]; then
                printf '\033[7m> %d. %s\033[0m\033[K\n' "$((i+1))" "${labels[i]}" >&2
            else printf '  %d. %s\033[K\n' "$((i+1))" "${labels[i]}" >&2; fi
        done
        printf '输入: %s\033[K' "$input" >&2
        if ! IFS= read -rsn1 key; then printf '\n' >&2; return 1; fi
        case "$key" in
            '')
                if [ -z "$input" ]; then printf '\n' >&2; printf '%s\n' "$selected"; return 0; fi
                if [[ "$input" =~ ^[0-9]+$ ]] && [ "${#input}" -le 9 ]; then
                    answer=$((10#$input))
                    if [ "$answer" -ge 1 ] && [ "$answer" -le "$count" ]; then printf '\n' >&2; printf '%s\n' "$((answer-1))"; return 0; fi
                else
                    matches=0; match=0
                    for ((i=0; i<count; i++)); do
                        case "${labels[i]}" in "$input"|"$input/"*|*/"$input"|*/"$input/"*) matches=$((matches+1)); match=$i ;; esac
                    done
                    if [ "$matches" -eq 1 ]; then printf '\n' >&2; printf '%s\n' "$match"; return 0; fi
                fi
                printf '\a' >&2; input="" ;;
            $'\033')
                if IFS= read -rsn1 -t 1 suffix && [[ "$suffix" == '[' || "$suffix" == O ]] && IFS= read -rsn1 -t 1 suffix; then
                    case "$suffix" in A) selected=$(((selected+count-1)%count)); input="" ;; B) selected=$(((selected+1)%count)); input="" ;; esac
                fi ;;
            $'\177'|$'\b') input=${input%?} ;;
            [[:print:]]) input+="$key" ;;
        esac
        printf '\r\033[%dA' "$count" >&2
    done
}

# 只沿 POM 声明的模块递归，避免扫描源码、证据及其他无关目录。
development_pom_dirs() {
    local module=$1 child directory
    printf '%s\n' "$module"
    while IFS= read -r child; do
        [ -n "$child" ] || continue
        directory=$(cd "$module/$child" 2>/dev/null && pwd -P) || continue
        [[ "$directory" == "$module/"* && -f "$directory/pom.xml" ]] || continue
        development_pom_dirs "$directory"
    done < <(awk -v RS='<' -F'>' '$1=="module" {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2}' "$module/pom.xml")
}

is_development_application() {
    [ -f "$1/pom.xml" ] &&
        [ "$(awk -v RS='<' -F'>' '$1 == "packaging" {gsub(/[[:space:]]/, "", $2); print $2; exit}' "$1/pom.xml")" != pom ]
}

development_output_dirs() {
    local module=$1 file configured=""
    printf '%s/target\n' "$module"
    for file in "$module/build.gradle" "$module/build.gradle.kts"; do
        [ -f "$file" ] || continue
        configured=$(sed -nE "s/^[[:space:]]*buildDir[[:space:]]*=[[:space:]]*['\"]([A-Za-z0-9_.-]+)['\"].*/\1/p; s/^[[:space:]]*layout\\.buildDirectory[[:space:]]*=[[:space:]]*file\\(['\"]([A-Za-z0-9_.-]+)['\"]\\).*/\1/p" "$file" | tail -1)
        configured=${configured:-build}
        case "$configured" in .|..|target) ;; *) printf '%s/%s\n' "$module" "$configured" ;; esac
        break
    done
}

# 基于部署包名匹配，不解压 JAR，不读取 Manifest。多个版本不猜测。
application_jar() {
    local dir=$1 app=$2 file stem
    local exact=() versions=() all=()
    for file in "$dir/"*.jar; do
        [ -f "$file" ] && [ ! -L "$file" ] || continue
        stem=${file##*/}; stem=${stem%.jar}
        case "$stem" in original-*|*-sources|*-javadoc|*-tests|*-test|*-plain) continue ;; esac
        all+=("$file")
        case "$stem" in
            "$app") exact+=("$file") ;;
            "$app"-[0-9]*|"$app"-SNAPSHOT) versions+=("$file") ;;
        esac
    done
    if [ "${#exact[@]}" -eq 1 ]; then printf '%s\n' "${exact[0]}"
    elif [ "${#versions[@]}" -eq 1 ]; then printf '%s\n' "${versions[0]}"
    elif [ "${#all[@]}" -eq 1 ] && [ "${3:-}" = single ]; then printf '%s\n' "${all[0]}"
    elif [ "${#all[@]}" -gt 0 ]; then echo "无法唯一匹配 $app 的 JAR: $dir" >&2; return 2
    else return 1; fi
}

module_artifact_name() {
    local id
    id=$(awk -v RS='<' -F'>' '
        $1=="parent" {parent=1}
        $1=="/parent" {parent=0}
        !parent && $1=="artifactId" {gsub(/[[:space:]]/,"",$2); print $2; exit}
    ' "$1/pom.xml")
    [[ "$id" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || id=${1##*/}
    printf '%s\n' "$id"
}

# 仅 class 直启才需要类名，从本模块源码入口对应的编译文件获得。
compiled_entry() {
    local module=$1 dir=$2 src path entry
    [ -d "$module/src/main/java" ] || return 1
    while IFS= read -r -d '' src; do
        path=${src#"$module/src/main/java/"}
        [ -f "$dir/${path%.java}.class" ] || continue
        grep -Eq 'static[[:space:]]+void[[:space:]]+main[[:space:]]*\(' "$src" || continue
        entry=${path%.java}
        printf '%s\n' "${entry//\//.}"
    done < <(find "$module/src/main/java" -type f -name '*.java' -print0)
}

development_archive() {
    local out f
    for f in "$1/"*.tar.gz "$1/package/"*.tar.gz; do
        [ ! -f "$f" ] || printf '%s\n' "$f"
    done
}

# 只在没有可直接使用的构建结果时处理归档，避免重复解包。绝不执行包内的脚本。
archive_launch_jar() (
    local archive=$1 app=$2 base digest stage root
    if command -v sha256sum >/dev/null; then digest=$(sha256sum < "$archive" | awk '{print $1}') || return 1
    else digest=$(shasum -a 256 < "$archive" | awk '{print $1}') || return 1; fi
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
    base="${archive%/*}/.launch"
    root="$base/$digest"
    [ ! -L "$base" ] && [ ! -L "$root" ] || return 1
    if [ ! -d "$root" ]; then
        LC_ALL=C tar -tvzf "$archive" | awk '
            substr($1,1,1) !~ /^[-d]$/ {bad=1}
            {p=$NF;split(p,a,"/"); if(!root)root=a[1]
             if($0 ~ /(^|[[:space:]\/])\.\.([[:space:]\/]|$)/ || !a[1] || root!=a[1] || p ~ /^\//)bad=1}
            END {exit (bad || !root)}' || return 1
        if [ "$LAUNCH_PREVIEW" = true ]; then printf '%s\n' "$archive"; return 0; fi
        mkdir -p "$base" || return 1
        stage=$(mktemp -d "$base/.extract.XXXXXX") || return 1
        trap 'if [ -d "$stage" ] && [[ "$stage" == "$base/.extract."* ]]; then rm -rf -- "$stage"; fi' EXIT
        tar -xzf "$archive" -C "$stage" --strip-components=1 || return 1
        application_jar "$stage/lib" "$app" >/dev/null || return 1
        mkdir "$root" || return 1
        if ! mv "$stage" "$root/payload"; then rmdir "$root" 2>/dev/null || true; return 1; fi
    fi
    [ ! -L "$root/payload" ] || return 1
    if [ -d "$root/payload" ]; then root="$root/payload"; fi
    [ ! -L "$root/lib" ] || return 1
    application_jar "$root/lib" "$app"
)

resolve_java_entry() {
    local app out file dir cls cp extra rc selected archives=() entries=()
    if [ "$DEVELOPMENT_MODE" = true ]; then
        app=$(module_artifact_name "$BASE_DIR") || return 1
        while IFS= read -r out; do
            for dir in "$out/libs" "$out"; do
                if jar_file=$(application_jar "$dir" "$app" single); then
                    JAVA_ENTRY=(-jar "$jar_file"); LAUNCH_KIND=jar; return 0
                else rc=$?; [ "$rc" != 2 ] || return 1; fi
            done
            for cls in "$out/classes/java/main" "$out/classes/kotlin/main" "$out/classes"; do
                [ -d "$cls" ] || continue
                while IFS= read -r entry; do [ -z "$entry" ] || entries+=("$entry"); done < <(compiled_entry "$BASE_DIR" "$cls")
                [ "${#entries[@]}" -gt 0 ] || continue
                [ "${#entries[@]}" -eq 1 ] || { echo '存在多个启动类，无法自动选择' >&2; return 1; }
                cp="$cls"
                for extra in "$out/classes/java/main" "$out/classes/kotlin/main" "$out/resources/main" "$out/dependency" "$out/lib" "$out/libs/lib"; do
                    [ -d "$extra" ] && [ "$extra" != "$cls" ] || continue
                    case "$extra" in */dependency|*/lib) cp+=":$extra/*" ;; *) cp+=":$extra" ;; esac
                done
                jar_file=${entries[0]}; JAVA_ENTRY=(-cp "$cp" "$jar_file"); LAUNCH_KIND=class; return 0
            done
            while IFS= read -r file; do [ -z "$file" ] || archives+=("$file"); done < <(development_archive "$out")
        done < <(development_output_dirs "$BASE_DIR")
        if [ "${#archives[@]}" -gt 0 ]; then
            [ "${#archives[@]}" -eq 1 ] || { echo '存在多个部署包，请清理过期版本' >&2; return 1; }
            jar_file=$(archive_launch_jar "${archives[0]}" "$app") || return 1
            LAUNCH_KIND=tar.gz; JAVA_ENTRY=(-jar "$jar_file"); return 0
        fi
        if [ "${AUTO_BUILD_ON_START:-false}" = true ] && [ -f "$BUILD_PROJECT_DIR/package.sh" ]; then
            local path=${BASE_DIR#"$BUILD_PROJECT_DIR"/}
            [ "$BASE_DIR" != "$BUILD_PROJECT_DIR" ] || path=.
            (cd "$BUILD_PROJECT_DIR" && bash ./package.sh -m "$path") >&2 || return 1
            AUTO_BUILD_ON_START=false resolve_java_entry; return $?
        fi
        echo "未找到可启动的应用，请先在项目根目录执行 ./package.sh。当前目录： $BASE_DIR" >&2; return 1
    fi
    jar_file=$(application_jar "$BASE_DIR/lib" "$APP_NAME" single) || return 1
    JAVA_ENTRY=(-jar "$jar_file"); LAUNCH_KIND=jar
}

resolve_development_module() {
    local module relative selected modules=() labels=() applications=() application_names=()
    while IFS= read -r module; do
        is_development_application "$module" || continue
        relative=${module#"$BUILD_PROJECT_DIR"/}
        [ "$module" != "$BUILD_PROJECT_DIR" ] || relative=.
        if [ -n "$DEVELOPMENT_MODULE" ]; then
            [[ "$relative" == "$DEVELOPMENT_MODULE" || "${module##*/}" == "$DEVELOPMENT_MODULE" || ( "$relative" == . && "$DEVELOPMENT_MODULE" = "$BUILD_PROJECT_DIR" ) ]] || continue
        fi
        modules+=("$module"); labels+=("$relative")
        # 聚合工程优先展示应用，普通模块仍可用 -n 明确选择。
        if grep -Eq '<artifactId>[[:space:]]*(spring-boot-maven-plugin|maven-(jar|shade|assembly)-plugin)[[:space:]]*</artifactId>' "$module/pom.xml" ||
           [ -n "$(find "$module/src/main" -type f -name '*Application.java' -print -quit 2>/dev/null || true)" ]; then
            applications+=("$module"); application_names+=("$relative")
        fi
    done < <(development_pom_dirs "$BUILD_PROJECT_DIR" | awk '!seen[$0]++')
    [ "${#modules[@]}" -gt 0 ] || { echo '没有匹配的应用模块，请检查项目 pom.xml 和应用名' >&2; return 1; }
    if [ -z "$DEVELOPMENT_MODULE" ] && [ "${#applications[@]}" -gt 0 ]; then
        modules=("${applications[@]}"); labels=("${application_names[@]}")
    fi
    selected=$(select_start_candidate "${labels[@]}") || return 1
    BASE_DIR=${modules[selected]}
}
resolve_start_directory "$@"
if [ "$START_ALL" = true ] && [ -n "$DEVELOPMENT_MODULE" ]; then echo '--all 和 --app-name 不能同时使用' >&2; exit 2; fi
if [ "$FOREGROUND" = true ] && { [ "$START_ALL" = true ] || [ "$QUIET_START" = true ]; }; then
    echo '前台启动只支持单个应用，不能与 --all 或 --no-startup-log 同用' >&2
    exit 2
fi
BASE_DIR=$(cd "$BASE_DIR" && pwd -P) || { echo '应用目录不存在' >&2; exit 1; }
if [ "${CURRENT_DIR##*/}" != bin ] && [ -f "$BASE_DIR/pom.xml" ]; then
    DEVELOPMENT_MODE=true
    BUILD_PROJECT_DIR=$BASE_DIR
    # 帮助和批量部署不要求选择开发模块。
    if [ "$SKIP_DEVELOPMENT_SELECTION" = false ]; then resolve_development_module || exit 1; fi
elif [ -n "$DEVELOPMENT_MODULE" ]; then
    [[ "$DEVELOPMENT_MODULE" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ ]] || { echo '部署应用名无效' >&2; exit 2; }
    if [ "${BASE_DIR##*/}" != "$DEVELOPMENT_MODULE" ]; then
        destination="$BASE_DIR/$DEVELOPMENT_MODULE"
        [ -d "$destination/lib" ] && [ ! -L "$destination" ] || { echo '请使用 --base-dir 指定包含应用的部署根目录' >&2; exit 2; }
        BASE_DIR=$destination
    fi
fi
if [ -d "$BASE_DIR/lib" ] || [ "$(basename "$CURRENT_DIR")" = bin ]; then
    SERVICES_BASE_DIR="${SERVICES_BASE_DIR:-${BASE_DIR%/*}}"
else
    SERVICES_BASE_DIR="${SERVICES_BASE_DIR:-$HOME/webapps}"
fi
readonly APP_NAME="$(basename "${BASE_DIR}")"
readonly LOG_DIR="${LOG_DIR:-${BASE_DIR}/logs}"
readonly LOG_FILE="${LOG_DIR}/${APP_NAME}.log"

# --- 日志轮转配置 ---
# 启动前，若历史控制台日志超过该字节阈值则归档压缩，避免跨重启累积成巨文件。
# 可用环境变量 LOG_ROTATE_THRESHOLD / LOG_ROTATE_KEEP 覆盖。
readonly LOG_ROTATE_THRESHOLD="${LOG_ROTATE_THRESHOLD:-$((100 * 1024 * 1024))}"
readonly LOG_ROTATE_KEEP="${LOG_ROTATE_KEEP:-5}"
readonly PID_FILE="${BASE_DIR}/${APP_NAME}.pid"

# 加载全局级自定义环境变量 (如 NACOS_DISCOVERY_NAMESPACE)
if [ -f "${SERVICES_BASE_DIR}/.env" ]; then
    set -a
    source "${SERVICES_BASE_DIR}/.env"
    set +a
fi

# 加载应用级自定义环境变量 (如 CUSTOM_JVM_OPTS)
if [ -f "${BASE_DIR}/.env" ]; then
    set -a
    source "${BASE_DIR}/.env"
    set +a
fi

if [ "${NO_STARTUP_LOG:-}" = true ]; then QUIET_START=true; fi
if [ "$FOREGROUND" = true ] && [ "$QUIET_START" = true ]; then
    echo '前台启动不能关闭启动日志' >&2
    exit 2
fi
if [ "$FOREGROUND" = auto ]; then
    FOREGROUND=false
    if [ "$DEVELOPMENT_MODE" = true ] && [ "$START_ALL" = false ] && [ "$QUIET_START" = false ] && [[ -t 0 && -t 1 ]]; then
        FOREGROUND=true
    fi
fi

# --- 文件描述符限制检测与自动提升 ---
# macOS 默认 256 过低，导致 Dubbo/Nacos/MySQL/WebSocket 等连接密集型服务 FD 耗尽后出现
# NoRouteToHostException、连接被强制关闭等异常。此处在启动前统一检测并尝试提升。
readonly DEFAULT_MAX_OPEN_FILES=65536
readonly MAX_OPEN_FILES="${MAX_OPEN_FILES:-${DEFAULT_MAX_OPEN_FILES}}"
ensure_file_descriptor_limit() {
    local soft hard
    [[ "$MAX_OPEN_FILES" =~ ^[1-9][0-9]{0,9}$ ]] || die 'MAX_OPEN_FILES 必须为正整数（最多 10 位）'
    soft=$(ulimit -Sn 2>/dev/null || echo unknown)
    if [ "$soft" = unlimited ] || { [[ "$soft" =~ ^[0-9]+$ ]] && [ "$soft" -ge "$MAX_OPEN_FILES" ]; }; then
        return 0
    fi

    # 只提升当前进程及其子进程的软限制，不降低继承的硬上限，也不修改宿主机。
    if ulimit -Sn "$MAX_OPEN_FILES" 2>/dev/null; then return 0; fi
    hard=$(ulimit -Hn 2>/dev/null || echo unknown)
    if [[ "$hard" =~ ^[0-9]+$ ]] && [ "$hard" -gt 0 ] && [ "$hard" -lt "$MAX_OPEN_FILES" ]; then
        ulimit -Sn "$hard" 2>/dev/null || true
    fi
    soft=$(ulimit -Sn 2>/dev/null || echo unknown)
    log_warn "文件描述符限制未达目标：当前软限制=${soft}，硬限制=${hard}，目标=${MAX_OPEN_FILES}；按现有限制继续启动。"
    print_fd_persistent_instructions "$hard"
}

print_fd_persistent_instructions() {
    local hard=$1
    printf '可复制以下命令检查当前终端的软、硬限制：\nulimit -Sn; ulimit -Hn\n' >&2
    case "$(uname -s)" in
        Darwin)
            printf '检查 macOS 会话和内核上限：\nlaunchctl limit maxfiles; sysctl kern.maxfilesperproc kern.maxfiles\n' >&2
            if [[ "$hard" =~ ^[0-9]+$ ]] && [ "$hard" -lt "$MAX_OPEN_FILES" ]; then
                printf '仅当 launchd 软硬上限都不足且内核允许时，管理员可临时提升（影响新进程，非永久设置）：\nsudo launchctl limit maxfiles %s %s\n' "$MAX_OPEN_FILES" "$MAX_OPEN_FILES" >&2
            fi
            ;;
        Linux)
            if [[ "$hard" =~ ^[0-9]+$ ]] && [ "$hard" -lt "$MAX_OPEN_FILES" ]; then
                printf '若登录硬限制不足，可为当前用户配置 PAM 限制，重新登录后验证：\n' >&2
                printf 'printf "%%s - nofile %s\\n" "$(id -un)" | sudo tee -a /etc/security/limits.d/90-"$(id -un)"-nofile.conf\n' "$MAX_OPEN_FILES" >&2
            fi
            printf 'systemd 服务请单独在服务的 [Service] 中设置 LimitNOFILE=%s。\n' "$MAX_OPEN_FILES" >&2
            ;;
    esac
    printf '硬限制允许时，当前终端执行：\nulimit -Sn %s\n' "$MAX_OPEN_FILES" >&2
    printf '若需每次打开终端自动生效，可将上一行加入对应的 ~/.zshrc 或 ~/.bashrc。\n' >&2
}

readonly DEFAULT_STARTUP_TIMEOUT=30
if [[ "${SPRING_PROFILES_ACTIVE:-}" == *"prod"* ]] || [[ "${APP_ENV:-}" == "prod" ]]; then
    readonly DEFAULT_JVM_OPTS="-Xms1024m -Xmx1024m"
elif [[ "${SPRING_PROFILES_ACTIVE:-}" == *"test"* ]] || [[ "${APP_ENV:-}" == "test" ]] || [[ "${SPRING_PROFILES_ACTIVE:-}" == *"uat"* ]]; then
    readonly DEFAULT_JVM_OPTS="-Xms512m -Xmx512m"
else
    readonly DEFAULT_JVM_OPTS="-Xms256m -Xmx256m"
fi
readonly JAVA17_JVM_OPTS="-XX:-UseContainerSupport"
readonly JAVA21_JVM_OPTS="-XX:+UseZGC -XX:+ZGenerational -Dspring.threads.virtual.enabled=true"
readonly DEFAULT_NON_PROXY_HOSTS="${NON_PROXY_HOSTS:-localhost|127.*|192.168.*|*.local|xxl-admin|xxl-job-admin|nacos-server|redis-server|mysql-server}"
readonly DEFAULT_DEBUG_PORT=5005
readonly DEFAULT_LOG_CONTEXT=50
# 成功关键字命中后继续观察的秒数，避免应用刚暴露端口后又因注册中心等异步初始化失败退出。
readonly DEFAULT_STARTUP_STABILIZE_SECONDS=5
# 端口排除模式（默认排除以222开头的5位端口，即22200-22299）
PORT_EXCLUDE_PATTERN="${PORT_EXCLUDE_PATTERN:-^222[0-9][0-9]$}"
success_keywords="Started .* in|Tomcat started on port|Undertow started on port|Application startup completed|Started .*Application[.]kt|Netty started on port|已启动|启动完成|应用已启动|服务已启动|Application running|started successfully|服务已运行"
error_keywords="APPLICATION FAILED TO START|Failed to start|Error starting ApplicationContext|Application startup failed|Application run failed|java[.]lang[.]OutOfMemoryError|BindException|BeanCreationException|failed to load|Injection of autowired dependencies failed|UnsatisfiedDependencyException|Started container failed|Failed to start bean|Unable to start web server|RemotingConnectException"
# 通用日志函数
log_message() {
    local level=$1
    shift
    case "$level" in
        "ERROR")
            # 使用红色显示整个日志行
            printf "\033[31m%s\033[0m\n" "$(date '+%Y-%m-%d %H:%M:%S') [$level] $*" >&2
            ;;
        "WARN")
            # 使用黄色显示整个日志行
            printf "\033[33m%s\033[0m\n" "$(date '+%Y-%m-%d %H:%M:%S') [$level] $*" >&2
            ;;
        *)
            # INFO和其他级别正常显示，也重定向到 stderr
            echo "$(date '+%Y-%m-%d %H:%M:%S') [$level] $*" >&2
            ;;
    esac
}

log_info() { log_message "INFO" "$@"; }
log_warn() { log_message "WARN" "$@"; }
log_error() { log_message "ERROR" "$@"; }

# 在日志函数定义完成后，执行文件描述符限制提升

# 错误退出函数
die() {
    log_error "$*"
    exit 1
}
# 显示帮助信息
show_help() {
    cat << EOF
通用启动脚本，用于启动应用并监听启动状态

用法: $0 [选项]

开发模式：按 pom.xml 识别应用；单个应用自动选择，多个应用可通过 -n 指定。
交互开发单应用默认前台；部署、批量、非交互或静默启动默认后台。

选项:
  -f, --force                 强制重启（如果应用已在运行，则先停止再启动）
  -c, --console              单应用前台运行，Ctrl+C 停止，控制台实时输出，不做后台就绪检查
  READY_MODE=process|tcp|http  后台就绪探测，配合 READY_PORT 或 READY_URL；默认沿用日志与端口判断
  -b, --background            后台运行，执行启动与稳定性检查
  -j, --jvm-opts <opts>        指定JVM选项，默认"$DEFAULT_JVM_OPTS"
  -t, --timeout <秒>           启动超时时间，默认为${DEFAULT_STARTUP_TIMEOUT}秒
  -p, --debug-port <端口>      调试端口，默认为$DEFAULT_DEBUG_PORT
  --base-dir <目录>            指定当前应用目录
  -n, --app-name <应用名>     开发模式按应用名或模块路径选择；部署模式选择当前目录下的服务
  开发模式自动选取可用 JAR、已编译 class 或 tar.gz；部署模式仅按应用名称匹配 JAR。
  --dry-run                  只显示自动选择的启动入口，不解包、不启动 JVM。
  --skywalking                 启用 SkyWalking Agent
  --skywalking-backend <地址>   指定 SkyWalking 后端，优先于自动探测
  --skywalking-log-level <级别> 指定应用日志上报到 SkyWalking 的级别，默认 OFF
  --skywalking-opts <opts>     追加 SkyWalking/JVM 代理选项
  -q, --no-startup-log             启动过程中不输出应用日志，只显示等待进度条，但启动失败时仍会输出异常日志
  --log-context <行数>          指定异常日志输出的上下文行数，默认为${DEFAULT_LOG_CONTEXT}
  --debug                      启用调试模式
  -h, --help                   显示此帮助信息
  --all                        (批量) 按依赖顺序启动 '$SERVICES_BASE_DIR' 目录下的所有服务

环境变量:
  PORT_EXCLUDE_PATTERN         端口排除正则表达式，默认排除以222开头的5位端口（22200-22299）
                               例如：export PORT_EXCLUDE_PATTERN="^222[0-9]{2}$"
  NON_PROXY_HOSTS              JVM 不走代理的主机名名单，默认保留 xxl-admin、xxl-job-admin、nacos-server、redis-server、mysql-server；设置此变量可覆盖
  SKYWALKING_AGENT_JAR         指定 skywalking-agent.jar 路径，优先级最高
  SW_AGENT_COLLECTOR_BACKEND_SERVICES 优先使用指定的后端地址；未设置时探测常见本机和服务地址
  SKYWALKING_GRPC_LOG_LEVEL    是否通过 SkyWalking 上报应用日志，默认 OFF；可设 INFO/WARN/ERROR
  SKYWALKING_AGENT_HOME        Agent 下载/缓存根目录，默认 $HOME/.skywalking/agents
  SKYWALKING_AGENT_DOWNLOAD_DIR Agent tgz 下载缓存目录，默认 $HOME/Downloads
  SKYWALKING_AGENT_VERSION     Agent 版本，默认读取 pom.xml 的 skywalking.version；可设为 latest 从 Apache 发布目录检测
  SKYWALKING_AGENT_AUTO_DOWNLOAD 是否自动下载缺失 Agent，默认 true；设为 false 可禁用下载
  SKYWALKING_AGENT_DOWNLOAD_URL 自定义 Agent tgz 下载地址
  SKYWALKING_AGENT_ADL         自定义 adl 下载脚本路径；未设置时自动检测 PATH
  SKYWALKING_AGENT_SEARCH_DIRS  额外 Agent jar 查找目录，多个目录用冒号分隔；默认只查缓存根目录
  SKYWALKING_AGENT_LOG_LEVEL   Agent 自身日志级别，默认 WARN
  SKYWALKING_AGENT_LOG_OUTPUT  Agent 自身日志输出，默认 FILE
  SKYWALKING_APP_AGENT_DIR     当前应用独立 Agent 目录，默认 $HOME/.skywalking/agents/apps/$APP_NAME
  STARTUP_STABILIZE_SECONDS    日志显示启动成功后，继续观察进程的秒数，默认 ${DEFAULT_STARTUP_STABILIZE_SECONDS}；设为 0 可跳过
  JAVA_BIN                     指定 java 可执行文件路径，优先级最高
  JAVA_HOME                    指定 JDK 安装目录，优先使用 \$JAVA_HOME/bin/java
  MAX_OPEN_FILES               进程最大文件描述符数，默认 ${DEFAULT_MAX_OPEN_FILES}
                               macOS 默认 256 过低会导致连接密集型服务 FD 耗尽，脚本会自动尝试提升
                               无法提升时（硬上限受限）仅告警不中断启动
  LOG_ROTATE_THRESHOLD           启动前轮转历史控制台日志的字节阈值，默认 104857600 (100MB)
  LOG_ROTATE_KEEP                保留最近几份历史日志（按文件名中的时间排序），默认 5

EOF
}
# 脚本退出时运行的清理函数
# 各脚本独立分发。锁位于服务目录之外，目录切换、强制重启和回滚期间由调用方持有。
OWNED_SERVICE_LOCKS=()
release_service_locks() {
    local path
    for path in ${OWNED_SERVICE_LOCKS[@]+"${OWNED_SERVICE_LOCKS[@]}"}; do
        [ "$(cat "$path/pid" 2>/dev/null || true)" = "$$" ] || continue
        rm -f -- "$path/pid" && rmdir -- "$path" 2>/dev/null || true
    done
    OWNED_SERVICE_LOCKS=()
}

acquire_service_lock() {
    local root name path owner
    [ -n "$1" ] && [ "$1" != / ] || return 1
    root=$(cd "$(dirname "${1%/}")" && pwd -P) || return 1
    name=${1%/}; name=${name##*/}
    [[ -n "$name" && "$name" != . && "$name" != .. && "$name" != *$'\n'* ]] || return 1
    path="$root/.deploy-locks/$name"
    if [ -n "${SERVICE_LOCK_OWNER:-}" ] && [[ "$SERVICE_LOCK_OWNER" =~ ^[0-9]+$ ]] &&
        [ "$(cat "$path/pid" 2>/dev/null || true)" = "$SERVICE_LOCK_OWNER" ] && kill -0 "$SERVICE_LOCK_OWNER" 2>/dev/null; then
        return 0
    fi
    [ ! -L "$root/.deploy-locks" ] || { echo '拒绝使用软链接锁目录' >&2; return 1; }
    mkdir -p "$root/.deploy-locks" || return 1
    if ! mkdir "$path" 2>/dev/null; then
        owner=$(cat "$path/pid" 2>/dev/null || true)
        printf '服务 %s 正在启停或发布，或有遗留锁（PID=%s），请先核实：%s\n' "$name" "${owner:-未知}" "$path" >&2
        return 1
    fi
    if ! printf '%s\n' "$$" > "$path/pid"; then rmdir "$path" 2>/dev/null || true; return 1; fi
    OWNED_SERVICE_LOCKS+=("$path")
    export SERVICE_LOCK_OWNER=$$
}

trap release_service_locks EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
setup_directories() {
    if [ ! -d "$LOG_DIR" ]; then
        mkdir -p "$LOG_DIR" || die "无法创建日志目录: $LOG_DIR"
    fi

    if [ ! -w "$LOG_DIR" ]; then
        die "日志目录不可写: $LOG_DIR"
    fi
}

check_if_running() {
    local force_restart=${1:-false}
    if [ -f "$PID_FILE" ]; then
        local pid
        pid=$(cat "$PID_FILE")
        local command_line state
        command_line=$(ps -p "$pid" -o command= 2>/dev/null || true)
        state=$(ps -p "$pid" -o stat= 2>/dev/null || true)
        if [[ "$pid" =~ ^[0-9]+$ && "$command_line" == *"$BASE_DIR/"* && -n "$state" && "$state" != *Z* ]]; then
            if [ "$force_restart" = true ]; then
                log_info "应用 $APP_NAME 已在运行 (PID: $pid)，使用 -f 参数将强制停止后重启..."
                # 调用 stop.sh -f 来停止应用
                local stop_script="${CURRENT_DIR}/stop.sh"
                if [ -f "$stop_script" ]; then
                    log_info "正在执行: $stop_script -f"
                    "$stop_script" --base-dir "$BASE_DIR" -f
                    # 等待一段时间确保应用已完全停止
                    sleep 3
                else
                    log_error "停止脚本不存在: $stop_script"
                    die "无法停止已运行的应用"
                fi
            else
                die "应用 $APP_NAME 已在运行 (PID: $pid)"
            fi
        else
            log_warn "发现过期的PID文件，将删除"
            rm -f "$PID_FILE"
        fi
    fi
}

sed_file() {
    local pattern="$1"
    local replacement="$2"
    local file="$3"

    if [[ "$(uname -s)" == "Darwin"* ]]; then
        sed -i '' "s#${pattern}#${replacement}#" "$file"
        else
         sed -i "s#${pattern}#${replacement}#" "$file"
     fi
}

is_usable_java_binary() {
    local candidate="$1"

    [ -n "$candidate" ] || return 1
    [ -x "$candidate" ] || return 1
    "$candidate" -version >/dev/null 2>&1
}

print_java_candidates_from_commands() {
    local candidate=""

    candidate="$(command -v java 2>/dev/null || true)"
    [ -n "$candidate" ] && echo "$candidate"

    if command -v which >/dev/null 2>&1; then
        which -a java 2>/dev/null || true
    fi

    if command -v whereis >/dev/null 2>&1; then
        { whereis java 2>/dev/null || true; } | tr ' ' '\n' | while IFS= read -r candidate; do
            case "$candidate" in
                ""|"java:"|*.gz|*.1|*/man/*)
                    continue
                    ;;
            esac
            [ -x "$candidate" ] && echo "$candidate"
        done
    fi
}

print_java_candidates_from_java_home() {
    local candidate_java_home=""
    local version=""

    [ -x /usr/libexec/java_home ] || return 0

    for version in 21 17 11 8; do
        candidate_java_home=$(/usr/libexec/java_home -v "$version" 2>/dev/null || true)
        [ -n "$candidate_java_home" ] && echo "$candidate_java_home/bin/java"
    done

    candidate_java_home=$(/usr/libexec/java_home 2>/dev/null || true)
    [ -n "$candidate_java_home" ] && echo "$candidate_java_home/bin/java"
}

print_java_candidates_from_brew() {
    local brew_bin=""
    local formula=""
    local prefix=""

    brew_bin="$(command -v brew 2>/dev/null || true)"
    if [ -z "$brew_bin" ]; then
        for brew_bin in /opt/homebrew/bin/brew /usr/local/bin/brew; do
            [ -x "$brew_bin" ] && break
            brew_bin=""
        done
    fi

    [ -n "$brew_bin" ] || return 0

    for formula in openjdk@21 openjdk; do
        prefix=$("$brew_bin" --prefix "$formula" 2>/dev/null || true)
        [ -n "$prefix" ] && echo "$prefix/bin/java"
    done
}

print_java_candidates_from_install_roots() {
    local root=""

    for root in \
        /opt/homebrew \
        /usr/local \
        /Library/Java/JavaVirtualMachines \
        "$HOME/jdk" \
        "$HOME/.jdk" \
        "$HOME/.sdkman/candidates/java" \
        "$HOME/.jenv/versions"; do
        [ -d "$root" ] || continue
        find "$root" -maxdepth 8 -path "*/bin/java" \( -type f -o -type l \) 2>/dev/null || true
    done
}

resolve_java_binary() {
    local candidate=""

    if [ -n "${JAVA_BIN:-}" ]; then
        if is_usable_java_binary "$JAVA_BIN"; then
            echo "$JAVA_BIN"
            return 0
        fi
        die "JAVA_BIN 指向的 Java 不可用: $JAVA_BIN"
    fi

    if [ -n "${JAVA_HOME:-}" ]; then
        if is_usable_java_binary "${JAVA_HOME}/bin/java"; then
            echo "${JAVA_HOME}/bin/java"
            return 0
        fi
        die "JAVA_HOME 指向的 Java 不可用: ${JAVA_HOME}/bin/java"
    fi

    while IFS= read -r candidate; do
        if is_usable_java_binary "$candidate"; then
            echo "$candidate"
            return 0
        fi
    done < <(
        {
            print_java_candidates_from_commands
            print_java_candidates_from_java_home
            print_java_candidates_from_brew
            print_java_candidates_from_install_roots
        } | awk 'NF && !seen[$0]++'
    )

    candidate="$(command -v java 2>/dev/null || true)"
    if [ -n "$candidate" ]; then
        log_warn "检测到 java 命令，但无法正常执行: $candidate"
    fi

    die "未找到可用的 Java 运行时。请安装 JDK 17/21，或设置 JAVA_HOME/JAVA_BIN。"
}

load_skywalking_agent_script() {
    local skywalking_script="${CURRENT_DIR}/skywalking-agent.sh"

    if [ -f "$skywalking_script" ]; then
        # shellcheck source=/dev/null
        source "$skywalking_script"
    else
        log_warn "SkyWalking Agent 脚本不存在，跳过自动启用: $skywalking_script"
    fi
}

load_skywalking_agent_script

# 自动检测无有效 IPv4 的物理网卡,加入忽略列表避免 Java NIO/Dubbo 选择无效网卡
# 兼容双网卡场景:有线网卡未接线(inactive/无 IP)时自动忽略,无需在 .env 硬编码
detect_inactive_interfaces() {
    local inactive_list=""
    local iface=""
    local ip_addr=""

    if [[ "$(uname -s)" == "Darwin" ]]; then
        # macOS: 检测 en* 物理网卡,无 IPv4 即视为无效
        for iface in $(ifconfig -a 2>/dev/null | grep -E '^en[0-9]+:' | cut -d: -f1); do
            ip_addr=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
            if [ -z "$ip_addr" ]; then
                [ -n "$inactive_list" ] && inactive_list="${inactive_list},"
                inactive_list="${inactive_list}${iface}"
            fi
        done
    elif [[ "$(uname -s)" == "Linux" ]] && [ -d /sys/class/net ]; then
        # Linux: 检测常见物理网卡前缀(eth/enp/ens/eno/enx),无 IPv4 即视为无效
        for iface in $(ls /sys/class/net/ 2>/dev/null | grep -E '^(eth|enp|ens|eno|enx)[0-9]+'); do
            ip_addr=$(ip -4 addr show "$iface" 2>/dev/null | awk '/inet / {sub(/\/.*/, "", $2); print $2; exit}')
            if [ -z "$ip_addr" ]; then
                [ -n "$inactive_list" ] && inactive_list="${inactive_list},"
                inactive_list="${inactive_list}${iface}"
            fi
        done
    fi

    echo "$inactive_list"
}

print_default_network_interface() {
    local iface=""

    if command -v ip >/dev/null 2>&1; then
        iface=$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}' || true)
        [ -n "$iface" ] || iface=$(ip route 2>/dev/null | awk '/^default/ {print $5; exit}' || true)
    fi

    if [ -z "$iface" ] && command -v route >/dev/null 2>&1; then
        iface=$(route -n get default 2>/dev/null | awk '/interface:/ {print $2; exit}' || true)
    fi

    if [ -z "$iface" ] && command -v netstat >/dev/null 2>&1; then
        iface=$(netstat -rn 2>/dev/null | awk '($1 == "default" || $1 == "0.0.0.0") {print $NF; exit}' || true)
    fi

    echo "$iface"
}

print_ipv4_for_interface() {
    local iface="$1"
    local ip_addr=""

    [ -n "$iface" ] || return 0

    if command -v ip >/dev/null 2>&1; then
        ip_addr=$(ip -4 addr show "$iface" 2>/dev/null | awk '/inet / {sub(/\/.*/, "", $2); print $2; exit}' || true)
    fi

    if [ -z "$ip_addr" ] && command -v ipconfig >/dev/null 2>&1; then
        ip_addr=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
    fi

    if [ -z "$ip_addr" ] && command -v ifconfig >/dev/null 2>&1; then
        ip_addr=$(ifconfig "$iface" 2>/dev/null | awk '/inet / && $2 != "127.0.0.1" {print $2; exit}' || true)
    fi

    echo "$ip_addr"
}

print_first_private_ipv4() {
    local ip_addr=""

    if command -v hostname >/dev/null 2>&1; then
        ip_addr=$(hostname -I 2>/dev/null | tr ' ' '\n' | awk '/^(10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|192\.168\.)/ {print; exit}' || true)
    fi

    if [ -z "$ip_addr" ] && command -v ifconfig >/dev/null 2>&1; then
        ip_addr=$(ifconfig 2>/dev/null | awk '/inet / && $2 ~ /^(10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|192\.168\.)/ {print $2; exit}' || true)
    fi

    echo "$ip_addr"
}

resolve_network_settings() {
    local first_iface=""
    local inactive_ifaces=""

    # 自动检测无有效 IPv4 的物理网卡,追加到忽略列表(重复条目不影响 Java 解析)
    inactive_ifaces=$(detect_inactive_interfaces)
    if [ -n "$inactive_ifaces" ]; then
        NETWORK_IGNORED="${NETWORK_IGNORED},${inactive_ifaces}"
    fi

    if [ -z "${NETWORK_PREFERRED:-}" ]; then
        NETWORK_PREFERRED=$(print_default_network_interface)
    fi

    first_iface="${NETWORK_PREFERRED%%,*}"
    if [ -z "${NETWORK_PREFERRED_IP:-}" ] && [ -n "$first_iface" ]; then
        NETWORK_PREFERRED_IP=$(print_ipv4_for_interface "$first_iface")
    fi

    if [ -z "${NETWORK_PREFERRED_IP:-}" ]; then
        NETWORK_PREFERRED_IP=$(print_first_private_ipv4)
    fi
}

# 构建JVM选项
build_jvm_opts() {
    local jvm_opts="${1:-${CUSTOM_JVM_OPTS:-$DEFAULT_JVM_OPTS}}"
    local java_bin="${2:-}"
    local java_version=""
    local major_version=""

    if [ -z "$java_bin" ]; then
        java_bin=$(resolve_java_binary)
    fi

    # 动态解析当前服务目录下的 bootstrap.yaml 来获取QOS端口
    # qus官方文档：https://cn.dubbo.apache.org/zh-cn/overview/mannual/java-sdk/reference-manual/qos/overview/
    local bootstrap_file
    bootstrap_file=$(find "$BASE_DIR" -maxdepth 1 -name "bootstrap.y*ml" | head -n 1)
    local qos_opts=""
    if [[ -f "$bootstrap_file" ]]; then
        local qos_port
        # 使用健壮的awk命令来解析端口
        qos_port=$(awk '/qos:/ {found=1} found && /port:/ {print $2; exit}' "$bootstrap_file" | tr -d '[:space:]')
        if [[ "$qos_port" =~ ^[0-9]+$ ]]; then
            qos_opts="-Ddubbo.application.qos-enable=true -Ddubbo.application.qos-port=$qos_port"
        fi
    fi

    jvm_opts="$jvm_opts $qos_opts"

    resolve_network_settings

    # 添加网络接口相关的JVM参数
    # 注意：macOS(Darwin) 下 Zulu 21 添加 preferIPv4Stack/ignored-interfaces/use-only-site-local-interfaces
    # 会导致 Nacos gRPC 客户端 NoRouteToHostException，因此 macOS 下仅保留 Nacos 配置参数和 IP 注册参数
    if [[ "$(uname -s)" != "Darwin" ]]; then
        jvm_opts="$jvm_opts -Djava.net.preferIPv4Stack=true -Dspring.cloud.inetutils.ignored-interfaces=$NETWORK_IGNORED -Dnacos.inetutils.ignored-interfaces=$NETWORK_IGNORED -Dnacos.inetutils.use-only-site-local-interfaces=true -Ddubbo.network.interface.ignored=$NETWORK_IGNORED"
    fi
    jvm_opts="$jvm_opts -Dnacos.config.longPollTimeout=60000 -Dnacos.config.retryTime=3000 -Dnacos.config.maxRetryCount=3"
    if [[ "$jvm_opts" != *"-Dhttp.nonProxyHosts="* ]]; then
        jvm_opts="$jvm_opts -Dhttp.nonProxyHosts=$DEFAULT_NON_PROXY_HOSTS"
    fi
    if [[ "$jvm_opts" != *"-Dhttps.nonProxyHosts="* ]]; then
        jvm_opts="$jvm_opts -Dhttps.nonProxyHosts=$DEFAULT_NON_PROXY_HOSTS"
    fi
    if [ -n "${NETWORK_PREFERRED:-}" ]; then
        jvm_opts="$jvm_opts -Ddubbo.network.interface.preferred=$NETWORK_PREFERRED"
    fi
    if [ -n "${NETWORK_PREFERRED_IP:-}" ]; then
        jvm_opts="$jvm_opts -Dspring.cloud.nacos.discovery.ip=$NETWORK_PREFERRED_IP -Dnacos.discovery.ip=$NETWORK_PREFERRED_IP -Dxxl.job.executor.ip=$NETWORK_PREFERRED_IP"
    fi

    # 检测Java版本，如果是JDK 17，则添加相应的JVM参数避免Cgroup错误
    if [ -x "$java_bin" ]; then
        java_version=$("$java_bin" -version 2>&1 | head -1 | cut -d'"' -f2 || true)
        # 提取主版本号，处理不同的Java版本格式（例如"1.8.0_301", "11.0.12", "17.0.1"等）
        if [[ $java_version =~ ^1\.([0-9]+)\. ]]; then
            # Java 8及更早版本的格式 (1.x.x_x)
            major_version="${BASH_REMATCH[1]}"
        elif [[ $java_version =~ ^([0-9]+)\. ]]; then
            # Java 9及更高版本的格式 (x.x.x)
            major_version="${BASH_REMATCH[1]}"
        else
            # 直接尝试获取
            major_version=$(echo "$java_version" | cut -d'.' -f1)
        fi
        if [ "$major_version" = "17" ]; then
            # 添加禁用注册MBean的参数，避免Druid的Cgroup相关NPE
            jvm_opts="$jvm_opts $JAVA17_JVM_OPTS"
        elif [ "$major_version" = "21" ]; then
            # Java 21 最佳实践: 启用分代ZGC和虚拟线程
            jvm_opts="$jvm_opts $JAVA21_JVM_OPTS"
        fi
    fi

    # 添加调试选项
    if [ "${DEBUG_MODE:-}" = "debug" ]; then
        local debug_port="${DEBUG_PORT:-$DEFAULT_DEBUG_PORT}"
        local debug_address="${DEBUG_ADDRESS:-*:$debug_port}"
        local debug_opts="-agentlib:jdwp=transport=dt_socket,server=y,suspend=n,address=$debug_address"
        jvm_opts="$jvm_opts $debug_opts"
    fi

    if command -v configure_skywalking_jvm_opts >/dev/null 2>&1; then
        local sw_result=""
        if [ -f "$BASE_DIR/pom.xml" ] || [ -d "$BASE_DIR/src" ]; then
            sw_result=$(SKYWALKING_ENABLED="${SKYWALKING_ENABLED:-false}" configure_skywalking_jvm_opts "$jvm_opts" 2>/dev/null) || true
        else
            sw_result=$(configure_skywalking_jvm_opts "$jvm_opts" 2>/dev/null) || true
        fi
        if [ -n "$sw_result" ]; then
            jvm_opts="$sw_result"
        fi
    fi

    # 添加SkyWalking代理选项（来自命令行参数）
    if [ -n "${SKYWALKING_AGENT_OPTS:-}" ]; then
        jvm_opts="$jvm_opts $SKYWALKING_AGENT_OPTS"
    fi

    # 通用增强：检测应用目录下的外部 logback 和 Spring 配置
    # 1. conf/logback.xml 存在时，通过 -Dlogging.config 覆盖 jar 内默认 logback 路径
    #    解决部分应用（如 xxl-job-admin）jar 内 logback.xml 硬编码不可写路径的问题
    # 2. conf/application.properties 或 conf/application.yml 存在时，
    #    通过 -Dspring.config.additional-location 注入外部配置，覆盖 jar 内默认值
    local config_dir="${BASE_DIR}/conf"
    [ -d "$config_dir" ] || config_dir="${BASE_DIR}/config"
    local external_logback="${config_dir}/logback.xml"
    if [ -f "$external_logback" ]; then
        jvm_opts="$jvm_opts -Dlogging.config=${external_logback}"
    fi
    if [ -f "$config_dir/application.properties" ] || [ -f "$config_dir/application.yml" ] || [ -f "$config_dir/application.yaml" ]; then
        jvm_opts="$jvm_opts -Dspring.config.additional-location=file:${config_dir}/"
    fi

    echo "$jvm_opts"
}
# 获取应用端口（返回所有监听端口，用空格分隔）
get_process_port() {
    local pid=$1
    local ports=""
    local filtered_ports=""

    if ! [[ "$pid" =~ ^[0-9]+$ ]]; then
        return
    fi

    # 优先使用ss命令，更现代高效
    if command -v ss >/dev/null 2>&1; then
        ports=$(ss -tlpn | grep "pid=$pid" | awk '{print $4}' | sed 's/.*://' | sort -u | tr '\n' ' ' | sed 's/ $//')
    fi

    # 如果ss命令不可用，优先尝试lsof（跨平台兼容性更好，尤其是macOS）
    if [ -z "$ports" ] && command -v lsof >/dev/null 2>&1; then
        ports=$(lsof -a -p "$pid" -iTCP -sTCP:LISTEN -P -n 2>/dev/null | awk 'NR>1 {print $9}' | sed 's/.*://' | sort -u | tr '\n' ' ' | sed 's/ $//')
    fi

    # 如果都没有，则回退到netstat (注意: -tlpn在macOS上会报错)
    if [ -z "$ports" ] && command -v netstat >/dev/null 2>&1; then
        ports=$(netstat -anp 2>/dev/null | grep "$pid/java" | awk '{print $4}' | sed 's/.*://' | sort -u | tr '\n' ' ' | sed 's/ $//' || echo "")
    fi

    # 过滤掉排除的端口
    if [ -n "$ports" ] && [ -n "${PORT_EXCLUDE_PATTERN:-}" ]; then
        for port in $ports; do
            if ! [[ "$port" =~ $PORT_EXCLUDE_PATTERN ]]; then
                filtered_ports="$filtered_ports$port "
            fi
        done
        ports="${filtered_ports% }"
    fi

    echo "$ports"
}

# 检查端口是否监听（支持多个端口，用空格分隔）
check_port_listening() {
    local ports="$1"
    local timeout=1
    local all_ok=true

    # 如果没有端口，返回成功
    if [ -z "$ports" ]; then
        return 0
    fi

    # 遍历所有端口进行检查
    for port in $ports; do
        if ! [[ "$port" =~ ^[0-9]+$ ]]; then
            continue
        fi

        # 跳过排除的端口
        if [ -n "${PORT_EXCLUDE_PATTERN:-}" ] && [[ "$port" =~ $PORT_EXCLUDE_PATTERN ]]; then
            continue
        fi

        local port_ok=false
        if command -v ss >/dev/null 2>&1; then
            if ss -tln | grep -q ":${port} "; then
                port_ok=true
            fi
        elif command -v lsof >/dev/null 2>&1; then
            if lsof -iTCP:"${port}" -sTCP:LISTEN -P -n 2>/dev/null | grep -q "LISTEN"; then
                port_ok=true
            fi
        elif command -v netstat >/dev/null 2>&1; then
            if netstat -an 2>/dev/null | grep -E -q "[.:]${port}[[:space:]].*LISTEN"; then
                port_ok=true
            fi
        else
            # 使用timeout和nc进行端口检查，作为备用方案
            if timeout "$timeout" bash -c "</dev/null >/dev/tcp/localhost/$port" 2>/dev/null; then
                port_ok=true
            fi
        fi

        if [ "$port_ok" = false ]; then
            all_ok=false
            break
        fi
    done

    [ "$all_ok" = true ] && return 0 || return 1
}

get_file_size() {
    local file_path="$1"

    if [ ! -f "$file_path" ]; then
        echo 0
        return 0
    fi

    if stat --version >/dev/null 2>&1; then
        stat -c%s "$file_path"
    else
        stat -f%z "$file_path"
    fi
}

# 轮转扁平的启动控制台日志：超过阈值时归档并 gzip，避免跨重启累积成巨文件
# 归档名为 <log>.yyyyMMdd_HHmmss.gz，仅保留最近 LOG_ROTATE_KEEP 代。
rotate_log_file() {
    local log_file="$1"
    [ -f "$log_file" ] || return 0

    local size
    size=$(get_file_size "$log_file")
    if [ "$size" -le "$LOG_ROTATE_THRESHOLD" ]; then
        return 0
    fi

    local stamp
    stamp=$(date '+%Y%m%d_%H%M%S')
    local archive="${log_file}.${stamp}"
    if mv -f "$log_file" "$archive" && gzip -f "$archive"; then
        log_info "已轮转历史控制台日志: ${log_file} (${size} 字节) -> ${archive}.gz"
    else
        log_warn "日志轮转失败，继续沿用原日志文件"
        [ -f "$archive" ] && mv -f "$archive" "$log_file" 2>/dev/null || true
    fi

    # 清理超出保留代数的旧归档
    local old_archives
    old_archives=$(ls -1t "${log_file}".*.gz 2>/dev/null | tail -n +$((LOG_ROTATE_KEEP + 1)) || true)
    if [ -n "$old_archives" ]; then
        rm -f $old_archives 2>/dev/null || true
    fi
}

wait_for_startup_stability() {
    local pid="$1"
    local last_size="$2"
    local log_start_size="$3"
    local start_ts="$4"
    local show_logs="$5"
    local stabilize_seconds="${STARTUP_STABILIZE_SECONDS:-$DEFAULT_STARTUP_STABILIZE_SECONDS}"

    if ! [[ "$stabilize_seconds" =~ ^[0-9]+$ ]] || [ "$stabilize_seconds" -le 0 ]; then
        return 0
    fi

    log_info "进入启动稳定观察窗口 (${stabilize_seconds}s)..." >&2

    local elapsed=0
    while [ "$elapsed" -lt "$stabilize_seconds" ]; do
        sleep 1

        if ! kill -0 "$pid" 2>/dev/null; then
            log_error "应用进程 (PID: $pid) 在启动稳定观察期内终止！" >&2
            extract_error_log "$error_keywords" "$log_start_size" "$start_ts"
            return 1
        fi

        local current_size
        current_size=$(get_file_size "$LOG_FILE")
        if [ "$current_size" -gt "$last_size" ]; then
            local new_content
            new_content=$(tail -c "+$((last_size + 1))" "$LOG_FILE")

            if [ "$show_logs" = true ]; then
                printf '%s\n' "$new_content"
            fi

            local error_line
            error_line=$(echo "$new_content" | awk -v keywords="$error_keywords" '$0 ~ keywords { print $0; exit; }')
            if [ -n "$error_line" ]; then
                log_error "服务 $APP_NAME 启动稳定观察期内发现关键错误:" >&2
                extract_error_log "$error_keywords" "$log_start_size" "$start_ts"
                return 1
            fi

            last_size=$current_size
        fi

        elapsed=$((elapsed + 1))
    done

    return 0
}

# 启动应用
start_application() {
    local jar_file="$1"
    local jvm_opts="$2"
    local java_bin="${3:-java}"
    local detached_env=(env BUILD_ID=dontKillMe JENKINS_NODE_COOKIE=dontKillMe)

    local mode=后台
    unset SERVICE_LOCK_OWNER
    [ "$FOREGROUND" != true ] || mode=前台
    log_info "启动 ${APP_NAME}（${mode}）: ${jar_file#"$BASE_DIR"/}"
    if [ "${DEBUG_MODE:-}" = debug ] || [ "${debug_mode:-}" = true ]; then
        # 不回显参数值，兼容密码、带凭据的 URL 和任意自定义代理参数。
        local flag names=""
        local -a jvm_flags=()
        read -r -a jvm_flags <<< "$jvm_opts" || true
        for flag in ${jvm_flags[@]+"${jvm_flags[@]}"}; do
            case "$flag" in -D*=*) flag=${flag%%=*}; [[ "$flag" =~ ^-D[A-Za-z0-9_.-]+$ ]] || continue; names="$names $flag=***" ;; esac
        done
        log_info "Java: ${java_bin}；仅列出属性名，参数值已隐藏:$names"
    fi
    # 切换到应用目录
    cd "$BASE_DIR" || die "无法切换到应用目录: $BASE_DIR"

    if [ "$FOREGROUND" = true ]; then
        log_info "前台运行 ${APP_NAME}，按 Ctrl+C 停止"
        # 保留终端输入和输出；由脚本等待 JVM，转发信号并回收本次 PID 文件。
        # shellcheck disable=SC2086
        "$java_bin" $jvm_opts "${JAVA_ENTRY[@]}" <&0 &
        local app_pid=$! status=0 interrupted=0
        trap 'interrupted=130; kill -TERM "$app_pid" 2>/dev/null || true' INT
        trap 'interrupted=143; kill -TERM "$app_pid" 2>/dev/null || true' TERM
        if ! printf '%s\n' "$app_pid" > "$PID_FILE"; then
            kill -TERM "$app_pid" 2>/dev/null || true
            wait "$app_pid" 2>/dev/null || true
            die "无法记录前台应用 PID"
        fi
        release_service_locks
        wait "$app_pid" || status=$?
        if [ "$interrupted" -ne 0 ]; then
            wait "$app_pid" 2>/dev/null || true
            status=$interrupted
        fi
        trap - INT TERM
        if [ "$(cat "$PID_FILE" 2>/dev/null)" = "$app_pid" ]; then rm -f -- "$PID_FILE"; fi
        exit "$status"
    fi
    log_info "日志文件: $LOG_FILE"

    # 启动应用。优先脱离当前会话，避免远程部署 SSH 会话结束时误杀 Java 进程。
    if command -v setsid >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        nohup setsid "${detached_env[@]}" "$java_bin" $jvm_opts "${JAVA_ENTRY[@]}" >> "$LOG_FILE" 2>&1 </dev/null &
    elif command -v perl >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        nohup perl -MPOSIX=setsid -e 'setsid() or die "setsid failed: $!"; exec @ARGV or die "exec failed: $!"' "${detached_env[@]}" "$java_bin" $jvm_opts "${JAVA_ENTRY[@]}" >> "$LOG_FILE" 2>&1 </dev/null &
    else
        # shellcheck disable=SC2086
        nohup "${detached_env[@]}" "$java_bin" $jvm_opts "${JAVA_ENTRY[@]}" >> "$LOG_FILE" 2>&1 </dev/null &
    fi
    local app_pid=$!
    disown "$app_pid" 2>/dev/null || true

    # 保存PID
    echo "$app_pid" > "$PID_FILE"
    log_info "$APP_NAME 应用已启动PID: $app_pid"

    return 0
}

# 检查启动状态
# READY_MODE=process|tcp|http；HTTP 对 Actuator 检查顶层 status，普通端点接受 2xx。
probe_service() {
    local mode=$1 endpoint=$2 seconds=${3:-3} response code body
    case "$mode" in
        process) return 0 ;; # 调用方已验证 PID 归属和存活
        tcp)
            command -v nc >/dev/null 2>&1 || { echo 'TCP 探测需要 nc' >&2; return 2; }
            [[ "$endpoint" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$endpoint" -le 65535 ] || return 2
            nc -z -w "$seconds" 127.0.0.1 "$endpoint" >/dev/null 2>&1 ;;
        http)
            command -v curl >/dev/null 2>&1 || { echo 'HTTP 探测需要 curl' >&2; return 2; }
            [[ "$endpoint" =~ ^https?://[^[:space:]]+$ ]] || return 2
            response=$(curl -sS --connect-timeout "$seconds" --max-time "$seconds" -w '\n%{http_code}' "$endpoint" 2>/dev/null) || return 1
            code=${response##*$'\n'}
            [[ "$code" =~ ^2[0-9][0-9]$ ]] || return 1
            body=${response%$'\n'*}
            case "${endpoint%%\?*}" in
                */actuator/health|*/actuator/health/*) ;;
                *) [[ "$body" =~ ^[[:space:]]*\{ ]] || return 0 ;;
            esac
            if command -v jq >/dev/null 2>&1; then
                printf '%s' "$body" | jq -es 'length == 1 and (.[0] | type == "object" and .status == "UP")' >/dev/null 2>&1
            else
                echo 'JSON 健康检查需要 jq' >&2; return 2
            fi ;;
        *) echo 'READY_MODE 仅支持 process、tcp、http' >&2; return 2 ;;
    esac
}

check_startup_status() {
    local timeout=$1
    local probe_target=""
    case "${READY_MODE:-}" in
        http) probe_target=${READY_URL:-http://127.0.0.1:${READY_PORT:-}/actuator/health} ;;
        tcp) probe_target=${READY_PORT:-} ;;
    esac
    local show_logs=$2 # true 显示日志, false 显示进度条
    local log_start_size=${3:-}

    local pid
    pid=$(cat "$PID_FILE")

    # ISO 8601 format (e.g., 2023-10-27T15:01:01+08:00)
    local start_ts
    if date --version >/dev/null 2>&1; then
        start_ts=$(date --iso-8601=seconds)
    else
        start_ts=$(date -u +"%Y-%m-%dT%H:%M:%S%z" | sed 's/\(..\)$/:\1/')
    fi

    log_info "开始监听启动状态 (超时: ${timeout}s, 启动时间: ${start_ts})..." >&2

    # 等待日志文件出现
    local wait_count=0
    while [ ! -f "$LOG_FILE" ] && [ $wait_count -lt 20 ]; do # 10秒
        sleep 0.5
        ((wait_count++))
    done

    if [ ! -f "$LOG_FILE" ]; then
        touch "$LOG_FILE" || die "无法创建日志文件: $LOG_FILE"
    fi
    
    if [ -z "$log_start_size" ]; then
        log_start_size=$(get_file_size "$LOG_FILE")
    fi
    local last_size=$log_start_size

    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        if [ "$show_logs" = false ]; then
            show_progress "$elapsed" "正在启动 $APP_NAME..."
        fi

        if ! kill -0 "$pid" 2>/dev/null; then
            if [ "$show_logs" = false ]; then echo >&2; fi
            log_error "应用进程 (PID: $pid) 意外终止！" >&2
            extract_error_log "$error_keywords" "$log_start_size" "$start_ts"
            return 1
        fi

        local current_size
        current_size=$(get_file_size "$LOG_FILE")

        if [ "$current_size" -gt "$last_size" ]; then
            local new_content
            new_content=$(tail -c "+$((last_size + 1))" "$LOG_FILE")
            
            if [ "$show_logs" = true ]; then
                printf '%s\n' "$new_content"
            fi

            # 本次启动窗口内，关键启动错误优先于成功关键字判定，避免 listener/container 失败被误判为启动成功。
            local error_line
            error_line=$(echo "$new_content" | awk -v keywords="$error_keywords" '$0 ~ keywords { print $0; exit; }')

            if [ -n "$error_line" ]; then
                if [ "$show_logs" = false ]; then
                    # 结束进度条并输出错误及上下文
                    printf "\r%-60s\n" " " >&2
                fi
                log_error "服务 $APP_NAME 启动失败！日志中发现关键错误:" >&2
                extract_error_log "$error_keywords" "$log_start_size" "$start_ts"
                return 1
            fi

            local success_line
            success_line=$(echo "$new_content" | awk -v keywords="$success_keywords" '$0 ~ keywords { print $0; exit; }')
            
            if [ -z "${READY_MODE:-}" ] && [ -n "$success_line" ]; then
                if [ "$show_logs" = false ]; then
                    # 结束进度条并换行
                    show_progress "$timeout" "启动成功"
                    printf "\r%-60s\n" " " >&2
                fi
                log_info "服务 $APP_NAME 日志显示启动成功！正在验证端口..." >&2
                local app_ports
                app_ports=$(get_process_port "$pid")
                if [ -n "$app_ports" ]; then
                    if check_port_listening "$app_ports"; then
                        log_info "端口 $app_ports 已成功监听。" >&2
                        wait_for_startup_stability "$pid" "$current_size" "$log_start_size" "$start_ts" "$show_logs"
                        return $?
                    else
                        log_error "服务日志显示已启动，但端口 $app_ports 未在监听。" >&2
                        return 1
                    fi
                else
                    log_info "未检测到监听端口，仅检查进程与启动日志。" >&2
                    wait_for_startup_stability "$pid" "$current_size" "$log_start_size" "$start_ts" "$show_logs"
                    return $?
                fi
            fi

            last_size=$current_size
        fi

        if [ -n "${READY_MODE:-}" ] && { [ "$READY_MODE" != process ] || [ -n "${success_line:-}" ]; }; then
            local probe_status=0
            probe_service "$READY_MODE" "$probe_target" 2 || probe_status=$?
            if [ "$probe_status" -eq 0 ]; then
                [ "$show_logs" = true ] || printf '\n' >&2
                wait_for_startup_stability "$pid" "$current_size" "$log_start_size" "$start_ts" "$show_logs" || return 1
                kill -0 "$pid" 2>/dev/null && probe_service "$READY_MODE" "$probe_target" 2
                return $?
            fi
            if [ "$probe_status" -eq 2 ]; then log_error '就绪探针配置或工具无效'; return 1; fi
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done

    if [ "$show_logs" = false ]; then echo >&2; fi 
    if [ -n "${READY_MODE:-}" ]; then log_error "就绪探测超时: $READY_MODE"; return 1; fi
    log_warn "服务 $APP_NAME 启动日志监听超时 (${timeout}秒)！" >&2
    log_info "将进行最终状态检查 (进程和端口)..." >&2

    # 超时后进行最终检查
    if ! kill -0 "$pid" 2>/dev/null; then
        log_error "最终检查失败：应用进程 (PID: $pid) 已不存在！" >&2
        extract_error_log "$error_keywords" "$log_start_size" "$start_ts"
        return 1
    fi

    local app_ports
    app_ports=$(get_process_port "$pid")
    if [ -n "$app_ports" ]; then
        if check_port_listening "$app_ports"; then
            log_info "最终检查成功：进程存活且端口 $app_ports 已监听。" >&2
            log_warn "虽然日志未输出成功关键字，但服务可能已启动。请手动确认服务状态。" >&2
            return 0
        else
            log_error "最终检查失败：进程存活，但端口 $app_ports 未在监听。" >&2
            extract_error_log "$error_keywords" "$log_start_size" "$start_ts"
            return 1
        fi
    else
        log_warn "未检测到服务监听任何端口，无法进行端口检查。" >&2
        log_info "最终检查通过：进程存活。" >&2
        log_warn "虽然日志未输出成功关键字，但服务可能已启动。请手动确认服务状态。" >&2
        return 0
    fi
}

# 验证应用状态
verify_application() {
    if [ ! -f "$PID_FILE" ]; then
        return 1
    fi

    local pid
    pid=$(cat "$PID_FILE")

    if ! kill -0 "$pid" 2>/dev/null; then
        log_error "应用进程不存在 (PID: $pid)"
        rm -f "$PID_FILE"
        return 1
    fi

    log_info "应用进程正常运行 (PID: $pid)"
    return 0
}

# 自定义进度条函数（无百分比显示，显示动画效果）
show_progress() {
    local indicator
    local elapsed=$1
    local msg="$2"
    local indicator_chars=('|' '/' '-' '\\')
    local indicator_index=$((elapsed % 4))
    indicator="${indicator_chars[$indicator_index]}"
    # 显示动画效果
    printf "\r${indicator} ${msg}%.0s" " "{1..50}
}


# 提取异常日志
extract_error_log() {
    local error_keywords=$1
    local start_offset=$2
    local start_ts=$3
    local ctx_lines=${LOG_CONTEXT:-$DEFAULT_LOG_CONTEXT}

    if [ ! -f "$LOG_FILE" ]; then
        log_warn "日志文件不存在: $LOG_FILE" >&2
        return
    fi

    # 从本次启动偏移量提取错误上下文；无关键字命中时保留最近日志，避免 JVM 提前退出却看不到原因。
    tail -c "+$((start_offset + 1))" "$LOG_FILE" | awk -v keywords="$error_keywords" -v ctx="$ctx_lines" '
        BEGIN { after=0; if (ctx<1) ctx=1 }
        {
            recent[(NR-1)%ctx]=$0
            if ($0 ~ keywords) {
                matched=1
                printf "\033[31m%s\033[0m\n", $0
                after = ctx
                next
            }
            if (after > 0) {
                print $0
                after--
            }
        }
        END {
            if (!matched) for (i=(NR>ctx ? NR-ctx : 0); i<NR; i++) print recent[i%ctx]
        }
    ' >&2
}

# 批量启动所有服务
batch_start_all_services() {
    local passthrough_args=("$@")
    log_info "开始按依赖顺序批量启动位于 ${SERVICES_BASE_DIR} 下的所有服务..."
    
    if [ ! -d "$SERVICES_BASE_DIR" ]; then
        die "服务基础目录 ${SERVICES_BASE_DIR} 不存在。"
    fi

    local overall_status=0
    for service_name in ${SERVICE_DEPENDENCY_ORDER[@]+"${SERVICE_DEPENDENCY_ORDER[@]}"}; do
        [[ "$service_name" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && "$service_name" != . && "$service_name" != .. ]] || { log_error '服务目录名称无效'; overall_status=1; continue; }
        local service_dir="${SERVICES_BASE_DIR}/${service_name}"
        
        # 使用 ps 和 grep 检查服务是否已在运行
        # 匹配类似 "java -jar /path/to/app-service/lib/app-service-1.0.jar" 的进程
        if ps -eo comm=,args= | awk -v directory="$service_dir/" '$1 ~ /(^|\/)java$/ && index($0, directory) {found=1} END {exit !found}'; then
            # 检查是否传递了 -f 参数
            local force_flag=false
            for arg in ${passthrough_args[@]+"${passthrough_args[@]}"}; do
                if [[ "$arg" == "-f" || "$arg" == "--force" ]]; then
                    force_flag=true
                    break
                fi
            done
            
            if [ "$force_flag" = true ]; then
                log_info "服务 $service_name 似乎已在运行，由于指定了 -f 参数将强制重启..."
            else
                log_info "服务 $service_name 似乎已在运行，跳过。"
                continue
            fi
        fi

        if [ -d "$service_dir" ]; then
            local start_script_path="${service_dir}/bin/start.sh"
            local candidate
            for candidate in "$service_dir/bin/start.sh" "$service_dir/start.sh" "$service_dir/bin/startup.sh" "$service_dir/startup.sh"; do
                if [ -f "$candidate" ]; then start_script_path="$candidate"; break; fi
            done
            if [ -f "$start_script_path" ]; then
                log_info "准备启动服务: $service_name"
                # 调用该服务自己的启动脚本，并传递所有额外参数
                if ! (cd "$service_dir" && bash "$start_script_path" --background ${passthrough_args[@]+"${passthrough_args[@]}"}); then
                    log_error "启动服务 $service_name 失败！"
                    overall_status=1
                    # 默认不使用 fail-fast，继续尝试启动其他服务
                fi
            else
                log_error "未找到服务启动入口: $service_name"
                overall_status=1
            fi
        else
            log_error "服务目录不存在: $service_name"
            overall_status=1
        fi
    done

    echo # 添加换行
    if [ "$overall_status" -eq 0 ]; then
        log_info "所有已找到的服务均已成功发出启动命令。"
    else
        die "部分服务启动失败，请检查以上日志。"
    fi
    return $overall_status
}

# 主函数
main() {
    # --- 1. 参数解析 ---
    local all_args=("$@")


    # 如果是批量模式，则委托给批量启动函数
    if [ "$START_ALL" = true ]; then
        if [[ -z ${SERVICE_DEPENDENCY_ORDER+x} ]]; then
            local service_order_file="${BASE_DIR}/.service-order.conf"
            [ -f "$service_order_file" ] || service_order_file="${SERVICES_BASE_DIR}/.service-order.conf"
            SERVICE_DEPENDENCY_ORDER=()
            if [ -f "$service_order_file" ]; then
                source "$service_order_file"
            elif [ -d "$SERVICES_BASE_DIR" ]; then
                while IFS= read -r service_dir; do
                    SERVICE_DEPENDENCY_ORDER+=("$(basename "$service_dir")")
                done < <(find "$SERVICES_BASE_DIR" -maxdepth 1 -mindepth 1 -type d | sort)
            fi
        fi
        local passthrough_args=()
        for arg in ${all_args[@]+"${all_args[@]}"}; do
            # 过滤掉 --all 参数本身
            if [[ "$arg" != "--all" ]]; then
                passthrough_args+=("$arg")
            fi
        done
        batch_start_all_services ${passthrough_args[@]+"${passthrough_args[@]}"}
        exit $?
    fi

    # --- 单服务启动逻辑 (原始逻辑) ---
    local jvm_opts=""
    local startup_timeout=${STARTUP_TIMEOUT:-$DEFAULT_STARTUP_TIMEOUT}
    local debug_port=""
    local skywalking_opts=""
    local debug_mode=false
    local no_startup_log=false
    local context_lines=$DEFAULT_LOG_CONTEXT
    local force_restart=false

    if [ "${DEBUG_MODE:-}" = "debug" ]; then
        debug_mode=true
    fi

    # 解析单服务启动的参数
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f|--force) force_restart=true; shift 1 ;;
            -c|--console|-b|--background) shift ;;
            --dry-run) shift ;;
            --base-dir) shift 2 ;;
            -n|--app-name) shift 2 ;;
            -j|--jvm-opts) jvm_opts="$2"; shift 2 ;;
            -t|--timeout) startup_timeout="$2"; shift 2 ;;
            -p|--debug-port) debug_port="$2"; shift 2 ;;
            --skywalking) export SKYWALKING_ENABLED=true; shift ;;
            --skywalking-backend) export SKYWALKING_ENABLED=true SW_AGENT_COLLECTOR_BACKEND_SERVICES="$2"; shift 2 ;;
            --skywalking-log-level) export SKYWALKING_GRPC_LOG_LEVEL="$(echo "$2" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
            --skywalking-opts) skywalking_opts="$2"; export SKYWALKING_AGENT_OPTS="$2"; shift 2 ;;
            -q|--no-startup-log) no_startup_log=true; shift 1 ;;
            --log-context) context_lines="$2"; shift 2 ;;
            --debug) debug_mode=true; shift 1 ;;
            -h|--help) show_help; exit 0 ;;
            *) die "未知参数: $1" ;;
        esac
    done
    
    export LOG_CONTEXT="$context_lines"

    local jar_file
    resolve_java_entry || die "无法确定 $APP_NAME 的启动入口"
    if [ "$LAUNCH_PREVIEW" = true ]; then
        printf '应用: %s  方式: %s  入口: %s\n' "$APP_NAME" "$LAUNCH_KIND" "${jar_file#"$BASE_DIR"/}"
        return 0
    fi
    ensure_file_descriptor_limit
    setup_directories
    if [ "$FOREGROUND" = false ]; then
        case "${READY_MODE:-}" in
            ""|process) ;;
            tcp|http)
                if [ "$READY_MODE" = tcp ] || [ -z "${READY_URL:-}" ]; then
                    [[ "${READY_PORT:-}" =~ ^[1-9][0-9]{0,4}$ && "$READY_PORT" -le 65535 ]] || die '请指定有效的 READY_PORT'
                elif [[ ! "$READY_URL" =~ ^https?://[^[:space:]]+$ ]]; then die 'READY_URL 地址无效'; fi
                if [ "$READY_MODE" = tcp ]; then command -v nc >/dev/null || die 'TCP 探测需要 nc'
                else command -v curl >/dev/null || die 'HTTP 探测需要 curl'; fi ;;
            *) die 'READY_MODE 应为 process、tcp 或 http' ;;
        esac
    fi
    acquire_service_lock "$BASE_DIR" || exit 1
    check_if_running "$force_restart"
    # 启动前轮转历史控制台日志，避免跨重启累积成巨文件
    if [ "$FOREGROUND" = false ]; then rotate_log_file "$LOG_FILE"; fi
    local java_bin
    java_bin=$(resolve_java_binary)

    local final_jvm_opts
    final_jvm_opts=$(build_jvm_opts "$jvm_opts" "$java_bin") || die '生成 JVM 参数失败'
    local startup_log_offset=0
    if [ "$FOREGROUND" = false ]; then startup_log_offset=$(get_file_size "$LOG_FILE"); fi

    start_application "$jar_file" "$final_jvm_opts" "$java_bin" || die "启动应用失败"

    if [ "${NO_STARTUP_LOG:-}" = "true" ]; then
        no_startup_log=true
    fi
    
    local show_logs=true
    if [ "$no_startup_log" = true ]; then
        show_logs=false
    fi

    if check_startup_status "$startup_timeout" "$show_logs" "$startup_log_offset"; then
        if verify_application; then
            log_info "$APP_NAME 应用启动完成"
            exit 0
        else
            die "应用启动后验证失败"
        fi
    else
        local launch_pid
        launch_pid=$(cat "$PID_FILE" 2>/dev/null || true)
        if [[ "$launch_pid" =~ ^[0-9]+$ ]] && kill -0 "$launch_pid" 2>/dev/null; then
            log_warn "就绪未确认，进程仍存活，保留 PID 文件避免重复启动: $launch_pid"
        else
            rm -f "$PID_FILE"
        fi
        die "应用启动失败"
    fi
}

# 参数处理
case "${1:-}" in
    -h|--help)
        show_help
        exit 0
        ;;
    *)
        main "$@"
        ;;
esac
