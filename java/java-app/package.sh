#!/usr/bin/env bash

# 通用打包脚本
# 支持指定 Maven profile，并自动分析服务依赖顺序，更新部署脚本。

set -euo pipefail  # 严格错误处理模式

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    printf '需要 Bash 4.4 或更高版本\n' >&2
    exit 1
fi

# --- 全局变量定义 ---
readonly POM_NAME="pom.xml"
readonly GRADLE_BUILD_NAMES=(build.gradle build.gradle.kts)
readonly GRADLE_SETTINGS_NAMES=(settings.gradle settings.gradle.kts)
readonly GRADLE_CONFIG_NAMES=("${GRADLE_BUILD_NAMES[@]}" "${GRADLE_SETTINGS_NAMES[@]}")
readonly MAIN_SOURCE_PATH="src/main"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_NAME="${0##*/}"
project_root_candidate="$SCRIPT_DIR"
while [ "$project_root_candidate" != / ]; do
    for project_config in "$POM_NAME" "${GRADLE_CONFIG_NAMES[@]}"; do
        [ ! -f "$project_root_candidate/$project_config" ] || break 2
    done
    project_root_candidate=$(dirname "$project_root_candidate")
done
if [ "$project_root_candidate" = / ]; then project_root_candidate="$SCRIPT_DIR"; fi
readonly PROJECT_ROOT_DIR="$project_root_candidate"
readonly ROOT_POM="$PROJECT_ROOT_DIR/$POM_NAME"
readonly DEFAULT_MAVEN_PROFILE="dev"
readonly DEP_FILE_IGNORE_ENTRY=".service-order.conf"
readonly DEP_FILE_OVERRIDE_ENTRY=".service-order.override"
readonly DEP_FILE="$PROJECT_ROOT_DIR/$DEP_FILE_IGNORE_ENTRY"
readonly DEP_FILE_OVERRIDE="$PROJECT_ROOT_DIR/$DEP_FILE_OVERRIDE_ENTRY"
# 读取人工顺序文件时区分两个数组的标记行；artifactId 不可能包含 '#'，不会与真实服务名冲突。
readonly OVERRIDE_PATHS_MARKER="#--module-paths--#"
# 全局变量
MAVEN_PROFILE="${DEFAULT_MAVEN_PROFILE}"
TARGET_MODULE=""
BUILDER_CHOICE=""  # "mvnd" 或 "mvn"，空=自动探测
OFFLINE_MODE=false
UPDATE_SNAPSHOTS=false
CLEAN_BUILD=false
SKIP_TESTS=true
FLATTEN_SKIP="${FLATTEN_SKIP:-true}"
PARALLEL_THREADS="1C"
BUILD_COMMAND=""
BUILD_LOG_FILE=""
VERBOSE_MODE=false
BUILD_PROGRESS_INTERVAL_SECONDS="${BUILD_PROGRESS_INTERVAL_SECONDS:-30}"
BUILD_PROGRESS_STARTED_AT=""
BUILD_PROGRESS_TTY=false
INSTALL_MODE=false
FAILURE_REPORTED=false
# 动态变更模块检测的计划与成功快照
DYNAMIC_CHANGED_MODULES=()
DYNAMIC_CHANGES_DETECTED=false
DYNAMIC_CHANGES_RESULT=0
ALL_SOURCE_MODULES_CHANGED=false
BUILD_SNAPSHOT_FILE=""
BUILD_PENDING_SNAPSHOT=""
COMMON_MODULES_TO_INSTALL=()
MAVEN_MODULES_TO_BUILD=()
MAVEN_ROOT_COORDINATE=""
MAVEN_ROOT_INSTALL_REQUIRED=true
# 本次是否真正执行了 Maven 构建（false=跳过构建复用产物）
BUILD_EXECUTED=false
FULL_BUILD=false
BUILD_FORCE=false
SHARED_BUILD_SYSTEM_MARKER=""
PREVIEW_MODE=false
# 部署包生成统计，用于在无实际产出时给出明确提示
DEPLOY_PACKAGE_CREATED=0
DEPLOY_ASSEMBLY_SKIPPED=0
CHANGE_BASE="${GIT_PREVIOUS_SUCCESSFUL_COMMIT:-}"
MAVEN_SETTINGS="${MAVEN_SETTINGS:-}"
BUILD_LOCK_DIR=""
PROJECT_HASH=""
DISCOVERED_MODULES=""
SHA256_FILES=()
SHA256_STREAM=()
ACTIVE_STAGE_DIR=""
ACTIVE_PACKAGE_FILE=""
BUILD_SYSTEM=""  # maven 或 gradle，由 detect_build_system 填充
cpu_cores=2  # 默认值

# 获取CPU核心数的函数
get_cpu_cores() {
    local cores=2  # 默认值
    case "$(uname -s)" in
        Linux)
            if command -v nproc >/dev/null 2>&1; then
                cores=$(nproc)
            fi
            ;;
        Darwin)
            if command -v sysctl >/dev/null 2>&1; then
                cores=$(sysctl -n hw.logicalcpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
            fi
            ;;
        *)
            cores=2
            ;;
    esac
    echo "$cores"
}

# 返回第一个实际存在的候选配置文件，保持 Groovy DSL 优先于 Kotlin DSL。
first_config_file() {
    local directory=$1 name; shift
    for name in "$@"; do
        if [ -f "$directory/$name" ]; then printf '%s\n' "$directory/$name"; return 0; fi
    done
    return 1
}

has_gradle_config() { first_config_file "$PROJECT_ROOT_DIR" "${GRADLE_CONFIG_NAMES[@]}" >/dev/null; }
gradle_build_file() { first_config_file "$1" "${GRADLE_BUILD_NAMES[@]}"; }

first_executable() {
    local candidate
    for candidate in "$@"; do
        [ -n "$candidate" ] || continue
        candidate=$(command -v "$candidate" 2>/dev/null || true)
        if [ -n "$candidate" ] && [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
    done
    return 1
}

system_gradle_command() { first_executable gradle "${GRADLE_HOME:+$GRADLE_HOME/bin/gradle}"; }
system_maven_command() { first_executable mvn "${MAVEN_HOME:+$MAVEN_HOME/bin/mvn}"; }
system_mvnd_command() { first_executable mvnd "${MVND_HOME:+$MVND_HOME/bin/mvnd}"; }

# 双构建项目优先系统 Gradle；显式 Maven 参数仍选择 Maven。
detect_build_system() {
    case "$BUILDER_CHOICE" in mvn|mvnd) echo maven; return 0 ;; gradle) echo gradle; return 0 ;; esac
    if [ -f "$ROOT_POM" ] && maven_options_requested; then echo maven; return 0; fi
    if has_gradle_config && system_gradle_command >/dev/null; then echo gradle; return 0; fi
    if [ -f "$ROOT_POM" ]; then
        echo maven
        return 0
    fi
    if has_gradle_config; then
        echo gradle
    else
        echo maven
    fi
}

maven_options_requested() {
    [ "$INSTALL_MODE" = true ] || [ "$MAVEN_PROFILE" != "$DEFAULT_MAVEN_PROFILE" ] ||
        { [ -n "${MAVEN_COMMAND:-}" ] && [ "$MAVEN_COMMAND" != auto ]; } ||
        [ -n "$MAVEN_SETTINGS" ] || [ -n "${MAVEN_GLOBAL_SETTINGS:-}" ]
}

# Gradle 以 settings 声明为准；支持静态 include 的 Groovy/Kotlin 写法及嵌套项目。
gradle_module_dirs() {
    local settings modules rel
    if gradle_build_file "$PROJECT_ROOT_DIR" >/dev/null; then printf '.\n'; fi
    settings=$(first_config_file "$PROJECT_ROOT_DIR" "${GRADLE_SETTINGS_NAMES[@]}") || return 0
    if ! modules=$(awk '
        BEGIN { q=sprintf("%c",39); dq=sprintf("%c",34); quote="[" q dq "]"; active=0 }
        {
            line=$0; sub(/\/\/.*$/, "", line)
            if (line ~ /^[[:space:]]*includeFlat[[:space:](]/ || line ~ /projectDir[[:space:]]*=/) { bad=1; next }
            if (!active) {
                if (line !~ /^[[:space:]]*include[[:space:](]/) next
                sub(/^[[:space:]]*include[[:space:]]*/, "", line)
                active=1; paren=(line ~ /^\(/)
            }
            while (match(line, quote "[^" q dq "]+" quote)) {
                value=substr(line,RSTART+1,RLENGTH-2)
                sub(/^:/,"",value); gsub(/:/,"/",value)
                if (value !~ /^[A-Za-z0-9_.-]+(\/[A-Za-z0-9_.-]+)*$/ || value ~ /(^|\/)\.\.?($|\/)/) bad=1
                else if (!seen[value]++) print value
                line=substr(line,1,RSTART-1) substr(line,RSTART+RLENGTH)
            }
            gsub(/[[:space:]]/,"",line)
            if (line ~ /[^(),;]/) bad=1
            if (paren ? line ~ /\)/ : line !~ /,$/) active=0
        }
        END { if (bad || active) exit 1 }
    ' "$settings"); then
        log_error "无法静态解析 Gradle 模块声明（动态 include、自定义 projectDir 或 includeFlat 需显式适配）: $settings"
        return 1
    fi
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        [ -d "$PROJECT_ROOT_DIR/$rel" ] || { log_error "Gradle 声明的模块目录不存在: $rel"; return 1; }
        printf '%s\n' "$rel"
    done <<< "$modules"
}

# Gradle 项目名：根项目读 settings.gradle 的 rootProject.name，子模块用目录名。
gradle_project_name() {
    local module_dir=${1:-$PROJECT_ROOT_DIR}
    case "$module_dir" in
        "$PROJECT_ROOT_DIR"|"$PROJECT_ROOT_DIR/.") ;;
        *)
            printf '%s' "$(basename "$module_dir")"
            return 0
            ;;
    esac
    local name=""
    local f
    for f in "${GRADLE_SETTINGS_NAMES[@]}"; do
        f="$PROJECT_ROOT_DIR/$f"
        [ -f "$f" ] || continue
        name=$(sed -n "s/.*rootProject\\.name[[:space:]]*=[[:space:]]*['\"]\\{0,1\\}\\([A-Za-z0-9_.-]*\\)['\"]\\{0,1\\}.*/\\1/p" "$f" | head -1)
        [ -n "$name" ] && break
    done
    printf '%s' "${name:-$(basename "$PROJECT_ROOT_DIR")}"
}

# 显示帮助信息
show_help() {
    cat << EOF
用法: $0 [选项] [Maven Profile]

  同时存在 ${POM_NAME} 与 Gradle 构建文件时，默认优先 gradle > mvnd > mvn。
  Gradle 按项目声明构建普通 JAR 或 Spring Boot JAR。

参数:
  Maven Profile        Maven 构建配置文件 (默认: dev)

选项:
  -m, --module=<modules>   指定要构建的模块（支持逗号分隔的多个模块名，支持模糊匹配）
  -P, --profile=<profile>  指定 Maven profile（默认: dev）
  -o, --offline       离线构建模式
  --update-snapshots  强制检查依赖更新并重新构建（不能与 --offline 同用）
  --clean             强制清理构建产物后构建（默认增量）
  --no-clean          不执行清理阶段
  --with-tests        执行测试
  --install           所选模块均使用 install；默认先安装内部依赖，再打包其余模块
  -f, --force-build   忽略成功快照，重新执行全量构建
  --change-base COMMIT 将指定 Git 基线后的变更纳入构建计划
  -s, --settings FILE 指定 Maven settings.xml
  -b, --builder=<gradle|mvnd|mvn> 选择构建工具（默认 gradle > mvnd > mvn；均不可用则报错）
  -t, --threads=<num> 并行线程数（默认: 1C，显式参数优先生效）
  -v, --verbose       详细输出模式，显示变更模块中的 Git 变更文件（相对路径）及实时构建输出
  -l, --list-modules  列出所有可用模块；配合 --format 输出可部署服务清单
  --gen-deps          扫描全部可部署模块并生成服务依赖顺序文件 (.service-order.conf)
  --format=<format>   配合 --list-modules 使用，支持 table、tsv、deploy-tsv（末列为制品目录）
  -n, --dry-run       只显示将要执行的命令，不实际执行
  -h, --help         显示此帮助信息

取值选项支持 -t 2、--threads 2、--threads=2；短选项不合并（用 -o -v，不用 -ov）。

示例:
  $0                                    # 使用默认配置构建所有模块
  $0 -P prod                              # 使用 prod profile 构建
  $0 -m <module>                       # 构建指定模块
  $0 -P prod --offline -m <module>     # 离线构建指定模块
  $0 --no-clean --with-tests          # 不清理且执行测试
  $0 --list-modules                   # 列出所有可用模块
  $0 --list-modules --format=tsv      # 输出 CI 可解析的可部署服务清单
  $0 --gen-deps                  # 生成服务依赖顺序文件（供 deploy.sh 使用）
  $0 -n -b mvn -t 2 -P prod -m <module> # 预览构建命令

环境变量:
  JAVA_HOME           Java 安装目录
  MAVEN_OPTS          Maven JVM 选项
  FLATTEN_SKIP        是否跳过 flatten-maven-plugin（默认: true）
  STARTUP_LOG_LEVEL   DEBUG 显示构建模块及其他调试信息（默认: INFO）
  BUILD_PROGRESS_INTERVAL_SECONDS  非交互输出首次慢构建提示阈值（默认: 30 秒，仅提示一次）
                                  交互终端按秒原地刷新计时

EOF
}
# --- 2. 颜色定义 ---
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m' # No Color

# 日志函数
log_info() {
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${GREEN}[INFO]${NC} $*" >&2
}

log_error() {
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${RED}[ERROR]${NC} $*" >&2
}

log_warn() {
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${YELLOW}[WARN]${NC} $*" >&2
}

log_debug() {
    if [[ "$VERBOSE_MODE" == true || "${STARTUP_LOG_LEVEL:-INFO}" == DEBUG ]]; then
        echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${BLUE}[DEBUG]${NC} $*" >&2
    fi
}

# macOS 的 BSD tar 会在 locale 不存在时返回失败。某些终端环境会注入
# C.UTF-8，但本机 locale 列表未必提供该名称，导致 Maven 已成功后在生成
# 部署包阶段因 tar 退出码 1 误报整次打包失败。
normalize_locale() {
    local configured_locale="${LC_ALL:-}"
    local available_locales=""
    local locale_name=""
    local locale_valid=false

    available_locales=$(locale -a 2>/dev/null || true)
    if [ -n "$configured_locale" ]; then
        while IFS= read -r locale_name; do
            if [ "$locale_name" = "$configured_locale" ]; then
                locale_valid=true
                break
            fi
        done <<< "$available_locales"
    fi

    if [ "$locale_valid" = true ]; then
        return 0
    fi

    for locale_name in en_US.UTF-8 zh_CN.UTF-8 C; do
        while IFS= read -r available_locale; do
            if [ "$available_locale" = "$locale_name" ]; then
                export LC_ALL="$locale_name"
                unset LC_CTYPE
                # 仅当用户显式设置了不可用的 locale 才告警；未设置（自动回退）保持静默。
                if [ -n "$configured_locale" ]; then
                    log_warn "LC_ALL=$configured_locale 不可用，改用 LC_ALL=$locale_name"
                fi
                return 0
            fi
        done <<< "$available_locales"
    done
    unset LC_ALL LC_CTYPE
    log_warn "未找到可用 LC_ALL，已清除无效 locale 环境变量"
}

normalize_locale

# 错误退出函数
die() {
    log_error "$*"
    FAILURE_REPORTED=true
    exit 1
}

# 交互终端原地显示计时；不使用外部 date 命令逐秒计算。
render_build_progress() {
    local label=$1 elapsed=$2
    [ "$elapsed" -ge 0 ] || elapsed=0
    printf '\r\033[2K%s %02d:%02d（分:秒）' "$label" \
        "$((elapsed / 60))" "$((elapsed % 60))"
}

stop_build_progress() {
    if [ -n "${BUILD_PROGRESS_PID:-}" ]; then
        kill "$BUILD_PROGRESS_PID" 2>/dev/null || true
        wait "$BUILD_PROGRESS_PID" 2>/dev/null || true
        BUILD_PROGRESS_PID=""
    fi
    if [ -n "$BUILD_PROGRESS_STARTED_AT" ]; then
        if [[ "$BUILD_PROGRESS_TTY" == true ]]; then
            render_build_progress "${BUILD_TOOL_LABEL:-Maven} 本阶段耗时" "$((SECONDS - BUILD_PROGRESS_STARTED_AT))"
            printf '\n'
        fi
        BUILD_PROGRESS_STARTED_AT=""
    fi
}

ensure_project_hash() {
    ensure_hash_tools || return 1
    [ -n "$PROJECT_HASH" ] || PROJECT_HASH=$(printf '%s' "$PROJECT_ROOT_DIR" | sha256_stream | cut -c1-16)
}

ensure_hash_tools() {
    [ "${#SHA256_FILES[@]}" -eq 0 ] || return 0
    if command -v sha256sum >/dev/null 2>&1; then
        SHA256_FILES=(sha256sum); SHA256_STREAM=(sha256sum)
    elif command -v shasum >/dev/null 2>&1; then
        SHA256_FILES=(shasum -a 256); SHA256_STREAM=(shasum -a 256)
        if command -v openssl >/dev/null 2>&1; then SHA256_STREAM=(openssl dgst -sha256 -r); fi
    else die '缺少 SHA-256 工具，请安装 sha256sum 或 shasum'; fi
}

sha256_stream() {
    ensure_hash_tools || return 1
    "${SHA256_STREAM[@]}" | awk '{print $1}'
}

# 双构建工具共用 target，锁放在项目输出目录之外，避免 clean 删除锁。
acquire_build_lock() {
    ensure_project_hash || return 1
    local lock="$HOME/.cache/java-build-lock-$PROJECT_HASH" lock_error
    mkdir -p "${lock%/*}" || die '无法创建构建锁目录'
    if ! lock_error=$(mkdir "$lock" 2>&1); then
        [ -d "$lock" ] || die "无法创建构建锁: ${lock}（${lock_error}）"
        local owner="未知"
        [ ! -f "$lock/pid" ] || owner=$(cat "$lock/pid" 2>/dev/null || printf '未知')
        die "项目已有构建锁（PID: ${owner}，${lock}）；请确认该构建已结束后再处理锁"
    fi
    if ! printf '%s\n' "$$" > "$lock/pid"; then rm -f "$lock/pid"; rmdir "$lock" 2>/dev/null || true; die '无法记录构建锁'; fi
    BUILD_LOCK_DIR="$lock"
}

# 清理函数
cleanup() {
    local exit_code=$?
    stop_build_progress
    if [ -n "${BUILD_PID:-}" ]; then
        kill -TERM "$BUILD_PID" 2>/dev/null || true
        wait "$BUILD_PID" 2>/dev/null || true
    fi
    if [ $exit_code -ne 0 ] && [[ "${FAILURE_REPORTED:-false}" != true ]]; then
        log_error "构建过程异常退出，退出码: $exit_code"
    fi
    # 临时输出仅供本次构建分析；完整结果由调用方控制台保留。
    if [ -n "${BUILD_LOG_FILE:-}" ] && [ -f "$BUILD_LOG_FILE" ]; then rm -f -- "$BUILD_LOG_FILE"; fi
    if [ -n "${BUILD_PENDING_SNAPSHOT:-}" ]; then rm -f -- "$BUILD_PENDING_SNAPSHOT"; fi
    [ -z "$ACTIVE_PACKAGE_FILE" ] || rm -f -- "$ACTIVE_PACKAGE_FILE"
    [ -z "$ACTIVE_STAGE_DIR" ] || rm -rf -- "$ACTIVE_STAGE_DIR"
    if [ -n "$BUILD_LOCK_DIR" ] && [ "$(cat "$BUILD_LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then
        rm -f "$BUILD_LOCK_DIR/pid"
        rmdir "$BUILD_LOCK_DIR" 2>/dev/null || true
    fi
}

# 设置信号处理
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM


# 解析命令行参数
parse_arguments() {
    local dry_run=false
    local list_modules=false
    local generate_dep_file=false
    local output_format=""
    local show_help=false
    local clean_explicit=false

    while [[ $# -gt 0 ]]; do
        case $1 in
            -f|--force-build) BUILD_FORCE=true; shift ;;
            --update-snapshots) UPDATE_SNAPSHOTS=true; shift ;;
            --change-base|-s|--settings|--profile|--module)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "参数 $1 缺少值"
                case "$1" in
                    --change-base) CHANGE_BASE="$2" ;;
                    -s|--settings) MAVEN_SETTINGS="$2" ;;
                    --profile) MAVEN_PROFILE="$2" ;;
                    --module) TARGET_MODULE="$2" ;;
                esac
                shift 2 ;;
            -b|--builder|-t|--threads)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "参数 $1 缺少值"
                local option="$1" value="$2"
                case "$option" in
                    -b|--builder) option=--builder ;;
                    -t|--threads) option=--threads ;;
                esac
                shift 2
                set -- "$option=$value" "$@"
                ;;
            --settings=*)
                MAVEN_SETTINGS="${1#*=}"
                [ -n "$MAVEN_SETTINGS" ] || die "选项 --settings 需要一个参数"
                shift
                ;;
            -m|-m=*|--module=*)
                if [[ "$1" == -m ]]; then
                    # 处理 -m module 形式
                    if [[ $# -gt 1 && -n "$2" && "$2" != -* ]]; then
                        TARGET_MODULE="$2"
                        shift 2
                    else
                        die "选项 -m 需要一个参数"
                    fi
                elif [[ "$1" == -m=* ]]; then
                    # 处理 -m=module 形式
                    TARGET_MODULE="${1#-m=}"
                    shift
                else
                    # 处理 --module=module 形式
                    TARGET_MODULE="${1#--module=}"
                    shift
                fi
                [ -n "$TARGET_MODULE" ] || die "选项 --module 需要一个参数"
                ;;
            -P*)
                # 处理 -Ptest, -P=test 和 -P test 形式
                if [[ "$1" == -P* ]] && [[ "$1" != "-P" ]]; then
                    MAVEN_PROFILE="${1#-P}"
                    # 如果以=开头，提取等号后的值
                    if [[ "$MAVEN_PROFILE" == =* ]]; then
                        MAVEN_PROFILE="${MAVEN_PROFILE#=}"
                        if [[ -z "$MAVEN_PROFILE" ]]; then
                            die "选项 -P 需要一个参数"
                        fi
                    fi
                    shift
                elif [[ "$1" == "-P" ]]; then
                    if [[ $# -gt 1 && -n "$2" && "$2" != -* ]]; then
                        MAVEN_PROFILE="$2"
                        shift 2
                    else
                        die "选项 -P 需要一个参数"
                    fi
                fi
                ;;
            --profile=*)
                MAVEN_PROFILE="${1#--profile=}"
                [ -n "$MAVEN_PROFILE" ] || die "选项 --profile 需要一个参数"
                shift
                ;;
            -o|--offline)
                OFFLINE_MODE=true
                shift
                ;;
            --no-clean)
                CLEAN_BUILD=false
                clean_explicit=true
                shift
                ;;
            --clean) CLEAN_BUILD=true; clean_explicit=true; shift ;;
            --with-tests)
                SKIP_TESTS=false
                shift
                ;;
            --install)
                INSTALL_MODE=true
                shift
                ;;
            -v|--verbose)
                VERBOSE_MODE=true
                shift
                ;;
            --builder=*)
                BUILDER_CHOICE="${1#--builder=}"
                if [[ "$BUILDER_CHOICE" != "mvnd" && "$BUILDER_CHOICE" != "mvn" && "$BUILDER_CHOICE" != "gradle" ]]; then
                    die "无效的 --builder 值: ${BUILDER_CHOICE}。应为 gradle、mvnd 或 mvn"
                fi
                shift
                ;;
            --threads=*)
                local thread_value="${1#--threads=}"
                # 验证线程参数格式（数字或带C后缀的格式）
                if [[ "$thread_value" =~ ^[1-9][0-9]*C?$ ]]; then
                    PARALLEL_THREADS="$thread_value"
                else
                    die "无效的线程参数: ${thread_value}。应为数字或带C后缀的格式（如 4 或 2C）"
                fi
                shift
                ;;
            -l|--list-modules)
                list_modules=true
                shift
                ;;
            --gen-deps)
                generate_dep_file=true
                shift
                ;;
            --format)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die '--format 需要参数'
                output_format="$2"; shift 2 ;;
            --format=*)
                output_format="${1#--format=}"
                shift
                ;;
            -n|--dry-run)
                dry_run=true
                shift
                ;;
            -h|--help)
                show_help=true
                shift
                ;;
            *)
                # 如果参数不是选项，可能是一个 Maven profile
                if [[ "$1" == -* ]]; then
                    die "未知选项: $1。使用 -h 或 --help 查看帮助信息。"
                else
                    MAVEN_PROFILE="$1"
                    shift
                fi
                ;;
        esac
    done
    
    # 只有不进入构建环境初始化的查询操作需要在这里探测构建系统。
    if [ "$list_modules" = true ] || [ "$generate_dep_file" = true ]; then BUILD_SYSTEM=$(detect_build_system); fi
    # 处理特殊操作
    if [[ "$show_help" == true ]]; then
        show_help
        exit 0
    fi
    if [ "$dry_run" = true ] && [ "$generate_dep_file" = true ]; then die '--gen-deps 不能与 --dry-run 同时使用'; fi
    if [ "$BUILD_FORCE" = true ] && [ "$clean_explicit" = false ]; then CLEAN_BUILD=true; fi
    [ "$CLEAN_BUILD" != true ] || [ -n "$TARGET_MODULE" ] || BUILD_FORCE=true
    
    if [[ "$list_modules" == true ]]; then
        ensure_module_registry || return 1
        list_available_modules "$output_format"
        exit $?
    fi

    if [[ "$generate_dep_file" == true ]]; then
        acquire_build_lock
        ensure_module_registry || return 1
        generate_dependency_file "true"
        exit $?
    fi

    if [[ "$dry_run" == true ]]; then
        perform_dry_run || return $?
        exit 0
    fi

}

# 从 pom.xml 中提取模块列表到临时文件
# 去掉 XML 注释，避免注释中的 <module>/<dependency> 被误判为真实配置。
strip_xml_comments() {
    awk '
    BEGIN { in_comment = 0 }
    {
        line = $0
        while (length(line) > 0) {
            if (!in_comment) {
                idx = index(line, "<!--")
                if (idx > 0) {
                    prefix = substr(line, 1, idx - 1)
                    print prefix
                    line = substr(line, idx + 4)
                    in_comment = 1
                } else {
                    print line
                    break
                }
            } else {
                idx = index(line, "-->")
                if (idx > 0) {
                    line = substr(line, idx + 3)
                    in_comment = 0
                } else {
                    break
                }
            }
        }
    }' "$1" 2>/dev/null
}

extract_modules_from_pom() {
    local pom_file=$1
    local temp_file=$2
    local modules; modules=$(strip_xml_comments "$pom_file" | awk '
        BEGIN { RS="<"; FS=">" }
        $1 == "module" { value=$2; gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", value); if (value != "") print value }
    ') || return 1
    if [ "$temp_file" = /dev/stdout ]; then
        if [ -n "$modules" ]; then printf '%s\n' "$modules"; fi
    elif [ -n "$modules" ]; then
        printf '%s\n' "$modules" > "$temp_file" || return 1
    else
        : > "$temp_file" || return 1
    fi
    return 0
}

# 两种构建系统共用模块枚举、匹配与服务行格式。
discover_modules() {
    if [ -n "$DISCOVERED_MODULES" ]; then printf '%s\n' "$DISCOVERED_MODULES"; return 0; fi
    if [ "$BUILD_SYSTEM" = gradle ]; then gradle_module_dirs; else maven_reactor_modules; fi
}

ensure_module_registry() {
    [ -n "$DISCOVERED_MODULES" ] || DISCOVERED_MODULES=$(discover_modules) || return 1
    [ -n "$DISCOVERED_MODULES" ] || { log_error '未发现项目构建模块'; return 1; }
}

list_available_modules() {
    local output_format="${1:-}" modules rel count=0
    case "$output_format" in
        table)
            printf '%-5s %-45s %-25s %-25s\n' "序号" "模块路径" "服务名" "Helm Key"
            collect_selected_deployable_module_rows | while IFS=$'\t' read -r order module_path service_name helm_key; do
                printf '%-5s %-45s %-25s %-25s\n' "$order" "$module_path" "$service_name" "$helm_key"
            done
            return $? ;;
        tsv) collect_selected_deployable_module_rows; return $? ;;
        deploy-tsv)
            # deploy.sh 使用构建器实际输出目录；普通 tsv 的 Helm 列保持不变。
            collect_selected_deployable_module_rows | while IFS=$'\t' read -r order module_path service_name helm_key; do
                local dir
                dir=$(module_output_dir "$PROJECT_ROOT_DIR/$module_path") || return 1
                [ "$BUILD_SYSTEM" != gradle ] || dir="$dir/package"
                printf '%s\t%s\t%s\t%s\n' "$order" "$module_path" "$service_name" "$dir"
            done
            return $? ;;
        '') ;;
        *) die "不支持的输出格式: ${output_format}。支持 table、tsv、deploy-tsv" ;;
    esac
    modules=$(discover_modules) || return 1
    log_info "应用服务模块列表:"
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        if is_deployable_module "$PROJECT_ROOT_DIR/$rel"; then
            printf "  %-40s [✓]\n" "$rel"
            count=$((count+1))
        else
            printf "  %-40s [ ]\n" "$rel"
        fi
    done <<< "$modules"
    echo "说明: [✓] = 可部署模块（$count 个可部署）"
}

collect_deployable_module_rows_unsorted() {
    local modules rel module_dir service_name order=0
    modules=$(discover_modules) || return 1
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        module_dir="$PROJECT_ROOT_DIR/$rel"
        is_deployable_module "$module_dir" || continue
        service_name=$(get_artifact_id_from_pom "$module_dir/$POM_NAME") || return 1
        [ -n "$service_name" ] || return 1
        order=$((order+1))
        # 第四列是既有 CI/部署 TSV 契约，仍保留 Helm Key。
        printf '%s\t%s\t%s\t%s\n' "$order" "$rel" "$service_name" "$service_name"
    done <<< "$modules"
}

row_service_name() {
    local row=$1
    row=${row#*$'\t'}; row=${row#*$'\t'}
    printf '%s' "${row%%$'\t'*}"
}

row_module_path() {
    local row=$1
    row=${row#*$'\t'}
    printf '%s' "${row%%$'\t'*}"
}

service_api_artifact() {
    local service_name=$1
    if [[ "$service_name" == *-service ]]; then
        echo "${service_name%-service}-api"
    else
        echo "${service_name}-api"
    fi
}

# 提取真正参与编译/运行的直接依赖，输出 groupId|artifactId。
# 默认仅 compile/runtime；安装规划额外包含 provided，启用测试时也包含 test。
# dependencyManagement（仅版本声明）、插件依赖和 system scope 不作为内部依赖边。
pom_dependencies() {
    local pom_file=$1
    local dependency_mode=${2:-runtime} include_tests=false
    if [ "$dependency_mode" = build ] && [ "$SKIP_TESTS" = false ]; then include_tests=true; fi
    [ -f "$pom_file" ] || return 0
    # 以 "<" 为记录分隔符，单行/多行 POM 都能正确切出 dependency 块。
    # 先剥离 XML 注释，避免注释掉的依赖参与排序。
    strip_xml_comments "$pom_file" | awk -v mode="$dependency_mode" -v include_tests="$include_tests" '
        BEGIN { RS="<"; FS=">"; in_dm=0; in_plugin=0; in_dep=0; g=""; a=""; s="" }
        {
            tag=$1
            if (tag == "dependencyManagement") { in_dm=1; next }
            if (tag == "/dependencyManagement") { in_dm=0; next }
            if (tag == "plugin") { in_plugin=1; next }
            if (tag == "/plugin") { in_plugin=0; next }
            if (in_dm || in_plugin) next
            if (tag == "dependency") { in_dep=1; g=""; a=""; s=""; next }
            if (tag == "/dependency") {
                if (in_dep && a != "" && (s == "" || s == "compile" || s == "runtime" ||
                    (mode == "build" && s == "provided") ||
                    (include_tests == "true" && s == "test"))) print g "|" a
                in_dep=0; next
            }
            if (!in_dep) next
            val=$2; gsub(/[ \t\r\n]/, "", val)
            if (tag == "groupId") g=val
            else if (tag == "artifactId") a=val
            else if (tag == "scope") s=val
        }
    '
}

row_runtime_dependencies() {
    local current_row=$1
    shift
    local current_service; current_service=$(row_service_name "$current_row")
    local module_path; module_path=$(row_module_path "$current_row")
    if [ "$BUILD_SYSTEM" = gradle ]; then
        local gradle_file dependencies candidate dep_path
        gradle_file=$(gradle_build_file "$PROJECT_ROOT_DIR/$module_path") || return 1
        dependencies=$(awk '
            BEGIN { q=sprintf("%c",39) sprintf("%c",34); lit="[" q "][^" q "]+[" q "]" }
            /^[[:space:]]*(api|implementation|runtimeOnly)[[:space:](]/ {
                if (match($0,"project[[:space:]]*\\([[:space:]]*(path[[:space:]]*[:=][[:space:]]*)?" lit)) {
                    v=substr($0,RSTART,RLENGTH); sub(/^[^\047\042]*[\047\042]/,"",v); sub(/[\047\042]$/,"",v)
                    sub(/^:/,"",v); gsub(/:/,"/",v); print v
                }
            }
        ' "$gradle_file") || return 1
        for candidate in "$@"; do
            dep_path=$(row_module_path "$candidate")
            [ "$dep_path" != "$module_path" ] || continue
            if printf '%s\n' "$dependencies" | grep -Fxq "$dep_path"; then row_service_name "$candidate"; printf '\n'; fi
        done
        [ -f "$PROJECT_ROOT_DIR/$module_path/$POM_NAME" ] || return 0
    fi
    local pom_file="$PROJECT_ROOT_DIR/$module_path/$POM_NAME"
    [ -f "$pom_file" ] || return 0

    local deps; deps=$(pom_dependencies "$pom_file") || return 0
    [ -n "$deps" ] || return 0

    local candidate_row
    for candidate_row in "$@"; do
        local candidate_service; candidate_service=$(row_service_name "$candidate_row")
        [ "$candidate_service" = "$current_service" ] && continue

        local api_artifact; api_artifact=$(service_api_artifact "$candidate_service")
        local candidate_pom="$PROJECT_ROOT_DIR/$(row_module_path "$candidate_row")/$POM_NAME"
        local candidate_group=""
        [ -f "$candidate_pom" ] && candidate_group=$(pom_module_group_id "$candidate_pom")

        # 既识别 ${service}-api，也识别直接依赖对方服务 jar（与 Python 坐标匹配对齐）
        local dep_group dep_artifact
        while IFS='|' read -r dep_group dep_artifact; do
            [ -n "$dep_artifact" ] || continue
            if [ "$dep_artifact" != "$api_artifact" ] && [ "$dep_artifact" != "$candidate_service" ]; then
                continue
            fi
            # groupId 显式声明且非 ${属性} 时须与候选服务一致，避免跨 group 同名误判
            if [ -n "$dep_group" ] && [ -n "$candidate_group" ] && [[ "$dep_group" != \$\{* ]] && [ "$dep_group" != "$candidate_group" ]; then
                continue
            fi
            echo "$candidate_service"
            break
        done <<< "$deps"
    done
}

# 编译依赖与部署依赖分别计算，复用同一个稳定拓扑排序。
topological_order() {
    local -n graph=$1; shift
    local nodes=("$@") node dep progressed remaining=$# ready
    local -A present=() emitted=()
    for node in "${nodes[@]}"; do present["$node"]=1; done
    while [ "$remaining" -gt 0 ]; do
        progressed=false
        for node in "${nodes[@]}"; do
            [ "${emitted[$node]+x}" != x ] || continue
            ready=true
            while IFS= read -r dep; do
                [ -n "$dep" ] && [ "${present[$dep]+x}" = x ] || continue
                if [ "${emitted[$dep]+x}" != x ]; then ready=false; break; fi
            done <<< "${graph[$node]:-}"
            [ "$ready" = true ] || continue
            printf '%s\n' "$node"
            emitted["$node"]=1
            remaining=$((remaining-1)); progressed=true
        done
        [ "$progressed" = true ] || { log_error "依赖图存在环，无法生成安全构建或启动顺序"; return 1; }
    done
}

sort_deployable_module_rows_bash() {
    local raw_rows=() row service nodes=() sorted order=0
    local -A runtime_deps=() rows_by_service=()
    while IFS= read -r row; do [ -z "$row" ] || raw_rows+=("$row"); done
    [ "${#raw_rows[@]}" -gt 0 ] || return 0
    for row in "${raw_rows[@]}"; do
        service=$(row_service_name "$row")
        [ "${rows_by_service[$service]+x}" != x ] || { log_error "重复服务名: $service"; return 1; }
        rows_by_service["$service"]="$row"; nodes+=("$service")
        runtime_deps["$service"]=$(row_runtime_dependencies "$row" "${raw_rows[@]}") || return 1
    done
    sorted=$(topological_order runtime_deps "${nodes[@]}") || return 1
    while IFS= read -r service; do
        [ -n "$service" ] || continue
        row="${rows_by_service[$service]}"
        order=$((order+1))
        printf '%s\t%s\t%s\t%s\n' "$order" "$(row_module_path "$row")" "$service" "${row##*$'\t'}"
    done <<< "$sorted"
}

collect_deployable_module_rows() {
    collect_deployable_module_rows_unsorted | sort_deployable_module_rows_bash
}

# 预览构建命令
explain_build_request() {
    local plan_rows order path app helm checked=() affected_apps=()
    plan_rows=$(collect_selected_deployable_module_rows) || return 1
    while IFS=$'\t' read -r order path app helm; do
        [ -n "$app" ] || continue
        checked+=("$app")
        if [ -n "$TARGET_MODULE" ] || [ "$BUILD_FORCE" = true ] || [ "$UPDATE_SNAPSHOTS" = true ] || [ "$ALL_SOURCE_MODULES_CHANGED" = true ] ||
           array_contains "$path" ${DYNAMIC_CHANGED_MODULES[@]+"${DYNAMIC_CHANGED_MODULES[@]}"}; then
            affected_apps+=("$app")
        fi
    done <<< "$plan_rows"
    if [ "${#checked[@]}" -gt 0 ]; then
        if [ "$BUILD_SYSTEM" = gradle ] && [ "${#DYNAMIC_CHANGED_MODULES[@]}" -gt 0 ] && [ -z "$TARGET_MODULE" ]; then
            log_info "直接命中应用: ${affected_apps[*]:-无}；下游由 Gradle 任务图判断"
        else
            log_info "源码构建候选应用: ${affected_apps[*]:-无}"
        fi
        log_debug "校验归档输入: ${checked[*]}（运行脚本、依赖或资源变化也可能需要重新打包）"
    fi
    if [ -z "$TARGET_MODULE" ] && [ "${DYNAMIC_CHANGES_RESULT:-1}" = 0 ] && [ "$BUILD_FORCE" != true ]; then
        log_debug '无直接变更；仍按部署包输入检查资源和启停脚本'
    fi
    [ "$BUILD_FORCE" != true ] || log_info '构建原因: 强制全量或显式清理'
    [ "$UPDATE_SNAPSHOTS" != true ] || log_info '构建原因: 刷新依赖'
    [ -z "$TARGET_MODULE" ] || log_info "指定模块: $TARGET_MODULE"
    [ "$SKIP_TESTS" = true ] || log_info '构建原因: 执行测试'
    [ "$INSTALL_MODE" != true ] || log_info '构建原因: 显式安装'
    return 0
}

perform_dry_run() {
    PREVIEW_MODE=true
    setup_build_environment
    ensure_module_registry || return 1
    prepare_shared_build_switch
    if [ -z "$TARGET_MODULE" ]; then detect_changed_modules || return 1; fi
    explain_build_request || return 1
    if should_skip_build; then
        log_info "源码无变更，无需构建（预览；部署包按输入签名校验）"
        return 0
    fi
    build_maven_command > /dev/null || return $?

    # 显示配置
    echo "构建配置:"
    echo "  构建工具: $BUILD_COMMAND"
    [ "$BUILD_SYSTEM" != maven ] || echo "  Maven Profile: $MAVEN_PROFILE"
    echo "  目标模块: ${TARGET_MODULE:-"所有模块"}"
    echo "  离线模式: $OFFLINE_MODE"
    echo "  清理构建: $CLEAN_BUILD"
    echo "  跳过测试: $SKIP_TESTS"
    echo "  并行线程: $PARALLEL_THREADS"
    echo "  详细输出: $VERBOSE_MODE"
    echo

    echo "将要执行的命令:"
    if [ "$BUILD_SYSTEM" = maven ]; then
        execute_maven_build_plan true
    else
        printf '%q ' "$BUILD_COMMAND" "${BUILD_ARGS[@]}"
        printf '\n'
    fi
    echo

    if [ -n "$TARGET_MODULE" ]; then
        echo "匹配的模块:"
        local matched; matched=$(find_matching_modules "$TARGET_MODULE")
        if [ -n "$matched" ]; then
            printf '%s\n' "${matched//,/$'\n'}" | while read -r module; do
                echo "  - $module"
            done
        else
            echo "(无) 将构建全部模块"
        fi
    fi
}

# 检查 Java 版本
check_java_version() {
    log_debug "检查 Java 环境..."
    local java_command=java
    if [ -n "${JAVA_HOME:-}" ]; then java_command="$JAVA_HOME/bin/java"; fi
    if ! command -v "$java_command" >/dev/null 2>&1; then
        die "未检测到 Java 运行时环境。请确保 Java 已正确安装并配置 PATH。"
    fi

    local version_output
    if ! version_output=$("$java_command" -version 2>&1); then
        die "未检测到有效的 Java 运行时环境 (或仅存在 macOS 默认存根)。请确保 JDK 已正确安装并配置 PATH。"
    fi

    local current_raw="" java_version_pattern='(openjdk|java) version "([^"]+)"'
    if [[ "$version_output" =~ $java_version_pattern ]]; then current_raw="${BASH_REMATCH[2]}"; fi
    local current_version="${current_raw%%.*}"
    if [ "$current_version" = 1 ]; then current_version="${current_raw#*.}"; current_version="${current_version%%.*}"; fi

    local required_version=""
    local required_version_property=""
    if [ -f "$ROOT_POM" ]; then
        # 同时支持 Spring Boot 常用的 java.version 和 Maven 编译属性。
        # 不使用 grep 管道：未匹配时 grep 返回 1，在 pipefail + set -e 下
        # 会让打包在真正执行 Maven 前异常退出。
        required_version=$(awk '
            /<java.version>/ {
                value=$0
                sub(/.*<java.version>/, "", value)
                sub(/<\/java.version>.*/, "", value)
                print value
                exit
            }
        ' "$ROOT_POM")
        if [ -n "$required_version" ]; then
            required_version_property="java.version"
        fi
        if [ -z "$required_version" ]; then
            required_version=$(awk '
                /<maven.compiler.source>/ {
                    value=$0
                    sub(/.*<maven.compiler.source>/, "", value)
                    sub(/<\/maven.compiler.source>.*/, "", value)
                    print value
                    exit
                }
            ' "$ROOT_POM")
            if [ -n "$required_version" ]; then
                required_version_property="maven.compiler.source"
            fi
        fi
    fi

    if [ -z "${current_version}" ]; then
        die "无法检测 Java 版本"
    fi

    if [[ "$required_version" = 1.* ]]; then required_version="${required_version#*.}"; fi
    # 激活 profile 中声明的 java.version（profile 属性优先于根属性）
    if [ -z "$required_version" ] && [ -f "$ROOT_POM" ]; then
        local active=",$MAVEN_PROFILE,"
        required_version=$(strip_xml_comments "$ROOT_POM" | awk -v active="$active" '
            {
                if ($0 ~ /<profile>/) {
                    id=""
                    if (match($0, /<id>[^<]*</)) id=substr($0, RSTART+4, RLENGTH-5)
                    if (index(active, "," id ",") > 0) {
                        v=$0
                        sub(/.*<java.version>/, "", v)
                        sub(/<\/java.version>.*/, "", v)
                        if (v != "") print v
                    }
                }
            }
        ')
        if [ -n "$required_version" ]; then required_version_property="profile java.version"; fi
    fi
    # Spring Boot 版本（仅用于日志提示）
    if [ -f "$ROOT_POM" ]; then
        local boot_version; boot_version=$(strip_xml_comments "$ROOT_POM" | awk '
            /<spring-boot.version>/ { v=$0; sub(/.*<spring-boot.version>/, "", v); sub(/<\/spring-boot.version>.*/, "", v); print v; exit }
        ')
        if [ -z "$boot_version" ]; then
            boot_version=$(strip_xml_comments "$ROOT_POM" | awk '
                /<parent>/ { in_parent=1 }
                in_parent && /<artifactId>[[:space:]]*spring-boot-starter-parent/ { is_sb=1 }
                in_parent && /<\/parent>/ { in_parent=0 }
                is_sb && /<version>/ { v=$0; sub(/.*<version>/, "", v); sub(/<\/version>.*/, "", v); print v; exit }
            ')
        fi
        [ -n "$boot_version" ] && log_debug "Spring Boot: ${boot_version}；构建 JDK: ${current_raw}"
    fi
    if [[ -n "$required_version" && ! "$required_version" =~ ^[0-9]+$ ]]; then
        log_warn "POM Java 版本需要 Maven 解析，交由构建器校验"
        required_version=""
    fi
    if [ -n "${required_version}" ] && [ "${current_version}" -lt "${required_version}" ]; then
        die "Java 版本不匹配: 当前 ${current_version}，需要 ${required_version} 或更高版本"
    fi

    if [ -n "$required_version" ]; then
        log_debug "Java 版本检查通过: 当前 ${current_version}，POM ${required_version_property}=${required_version}"
    else
        # POM 未声明 Java 版本时，以系统 java -version 检测结果作为默认版本。
        log_debug "POM 未声明 java.version 或 maven.compiler.source，使用系统默认 Java 版本: ${current_version}"
    fi

    # 显示 Java 环境信息
    if [[ "$VERBOSE_MODE" == true ]]; then
        log_debug "JAVA_HOME: ${JAVA_HOME:-"未设置"}"
        log_debug "Java 路径: $(command -v "$java_command")"
    fi
}

# 选择已安装的 Maven 工具，不执行安装。
setup_maven_daemon() {
    log_debug "配置 Maven 构建工具..."

    # --builder 显式指定时跳过自动探测
    if [ -n "$BUILDER_CHOICE" ]; then
        case "$BUILDER_CHOICE" in
            mvnd)
                if BUILD_COMMAND=$(system_mvnd_command); then
                    return 0
                fi
                log_info "未找到 mvnd，尝试其他可用 Maven 工具"
                BUILDER_CHOICE=""
                ;;
            mvn)
                if BUILD_COMMAND=$(system_maven_command); then return 0; fi
                log_info "未找到 mvn，尝试其他可用 Maven 工具"
                BUILDER_CHOICE=""
                ;;
        esac
    fi

    # 调用方已通过 MAVEN_COMMAND 指定工具时，直接校验并使用该工具。
    if [ -n "${MAVEN_COMMAND:-}" ] && [ "$MAVEN_COMMAND" != auto ]; then
        BUILD_COMMAND=$(first_executable "$MAVEN_COMMAND") || die "MAVEN_COMMAND 不可执行"
        return 0
    fi
    # 自动选择 mvnd，再回退普通 Maven。
    if BUILD_COMMAND=$(system_mvnd_command) || BUILD_COMMAND=$(system_maven_command); then return 0; fi

    die "无可用构建工具：请按项目配置安装 gradle、mvnd 或 mvn"
}

# 检查 assembly plugin
has_assembly_plugin() {
    local pom_file=$1
    if [ ! -f "$pom_file" ]; then
        return 1
    fi
    grep -q "<artifactId>maven-assembly-plugin</artifactId>" "$pom_file"
}

# 检查插件
has_spring_boot_plugin() {
    local pom_file=$1
    if [ ! -f "$pom_file" ]; then
        return 1
    fi
    grep -q "<artifactId>spring-boot-maven-plugin</artifactId>" "$pom_file"
}

has_main_class_config() {
    local pom_file=$1
    if [ ! -f "$pom_file" ]; then
        return 1
    fi
    grep -q "<mainClass>" "$pom_file"
}

has_application_entrypoint() {
    local module_dir=$1
    if [ ! -d "$module_dir/$MAIN_SOURCE_PATH/java" ]; then
        return 1
    fi
    find "$module_dir/$MAIN_SOURCE_PATH/java" -type f -name "*Application.java" -print -quit | grep -q .
}

# 普通库及外置依赖应用使用 jar；显式启用 Spring Boot 可执行包的模块使用 bootJar。
gradle_archive_task() {
    local file
    file=$(gradle_build_file "$1") || { printf 'jar\n'; return 0; }
    awk '
        {
            line=$0; sub(/\/\/.*$/, "", line)
            if (line ~ /^[[:space:]]*(id[[:space:](]|apply[[:space:]]+plugin[[:space:]]*:)/ &&
                line ~ /[\047\042]org\.springframework\.boot[\047\042]/ && line !~ /apply[[:space:]]+false/) boot=1
            if (line ~ /(^[[:space:]]*bootJar[[:space:]]*\{|tasks\.named[[:space:]]*\([[:space:]]*[\047\042]bootJar[\047\042][[:space:]]*\))/) { boot=1; block=1 }
            if ((block || line ~ /bootJar\.enabled/) && line ~ /enabled[[:space:]]*(=[[:space:]]*false|\.set[[:space:]]*\([[:space:]]*false)/) disabled=1
            if (block && line ~ /\}/) block=0
        }
        END { print (boot && !disabled ? "bootJar" : "jar") }
    ' "$file"
}

is_deployable_module() {
    local module_dir=$1
    if [ "$BUILD_SYSTEM" = gradle ]; then
        local gradle_file; gradle_file=$(gradle_build_file "$module_dir") || return 1
        # 可部署判定：产出可执行 jar（Main-Class 或 bootJar 任务），且存在源码目录。
        # 不能用 org.springframework.boot 字样判断：普通模块也会声明 BOM 或 starter。
        grep -q 'Main-Class' "$gradle_file" 2>/dev/null || [ "$(gradle_archive_task "$module_dir")" = bootJar ] || return 1
        [ -d "$module_dir/$MAIN_SOURCE_PATH/java" ] || [ -d "$module_dir/$MAIN_SOURCE_PATH/kotlin" ] || return 1
        return 0
    fi
    local pom_file="$module_dir/$POM_NAME"
    if [ ! -f "$pom_file" ]; then
        return 1
    fi
    # 父 POM 的插件管理也可能声明 assembly；聚合模块本身不发布为服务。
    if [ "$(awk -v RS='<' -F'>' '$1=="packaging" {gsub(/[[:space:]]/, "", $2); print $2; exit}' "$pom_file")" = pom ]; then
        return 1
    fi
    if has_assembly_plugin "$pom_file"; then
        return 0
    fi
    if ! has_main_class_config "$pom_file" && ! has_spring_boot_plugin "$pom_file"; then
        return 1
    fi
    has_application_entrypoint "$module_dir"
}

# 读取静态 Gradle 输出目录，兼容旧 buildDir 和 layout.buildDirectory。
gradle_output_dir() {
    local module_dir="$1" file configured=""
    if file=$(gradle_build_file "$module_dir"); then
        configured=$(sed -nE "s/^[[:space:]]*buildDir[[:space:]]*=[[:space:]]*['\"]([A-Za-z0-9_.-]+)['\"].*/\1/p; s/^[[:space:]]*layout\.buildDirectory[[:space:]]*=[[:space:]]*file\(['\"]([A-Za-z0-9_.-]+)['\"]\).*/\1/p" "$file" | tail -1)
    fi
    case "$configured" in .|..) die "不安全的 Gradle buildDir: $configured" ;; esac
    printf '%s/%s\n' "$module_dir" "${configured:-build}"
}

module_output_dir() {
    if [ "$BUILD_SYSTEM" = gradle ]; then gradle_output_dir "$1"; else printf '%s/target\n' "$1"; fi
}

module_resource_dir() {
    local output; output=$(module_output_dir "$1") || return 1
    if [ "$BUILD_SYSTEM" = gradle ]; then printf '%s/resources/main\n' "$output"; else printf '%s/classes\n' "$output"; fi
}

# 共用 target/ 时，两套构建器不能复用对方产物；仅切换构建系统才强制全量 clean。
prepare_shared_build_switch() {
    [ -f "$ROOT_POM" ] && has_gradle_config || return 0
    local rel dir output previous="" opposite=false shared=false candidate modules
    modules=$(gradle_module_dirs) || return 1
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        dir="$PROJECT_ROOT_DIR/$rel"
        [ "$rel" != . ] || dir="$PROJECT_ROOT_DIR"
        output=$(gradle_output_dir "$dir") || return 1
        [ "$output" = "$dir/target" ] || continue
        shared=true
        if [ "$BUILD_SYSTEM" = maven ]; then
            for candidate in "$output/libs/"*.jar; do [ ! -f "$candidate" ] || opposite=true; done
        else
            for candidate in "$output/"*.jar; do [ ! -f "$candidate" ] || opposite=true; done
        fi
    done <<< "$modules"
    [ "$shared" = true ] || return 0
    SHARED_BUILD_SYSTEM_MARKER="$PROJECT_ROOT_DIR/target/.package-build-system"
    if [ -f "$SHARED_BUILD_SYSTEM_MARKER" ]; then previous=$(cat "$SHARED_BUILD_SYSTEM_MARKER"); fi
    if { [ -n "$previous" ] && [ "$previous" != "$BUILD_SYSTEM" ]; } || [ "$opposite" = true ]; then
        [ -z "$TARGET_MODULE" ] || die "共用 target 切换构建系统需先执行全量构建（不指定 -m）"
        log_info "检测构建工具切换（${previous:-旧产物} -> ${BUILD_SYSTEM}），执行全量 clean 构建"
        CLEAN_BUILD=true
        BUILD_FORCE=true
        if [ "$PREVIEW_MODE" = true ]; then DYNAMIC_CHANGES_DETECTED=true; DYNAMIC_CHANGED_MODULES=(); DYNAMIC_CHANGES_RESULT=1; fi
    fi
}

commit_shared_build_system() {
    [ -n "$SHARED_BUILD_SYSTEM_MARKER" ] || return 0
    mkdir -p "$(dirname "$SHARED_BUILD_SYSTEM_MARKER")" || return 1
    printf '%s\n' "$BUILD_SYSTEM" > "$SHARED_BUILD_SYSTEM_MARKER"
}

# 只读取项目自身坐标，缺省时继承 parent；不把依赖或插件坐标当成自身坐标。
pom_module_identity_value() {
    strip_xml_comments "$1" | awk -v field="$2" '
        BEGIN { RS="<"; FS=">"; depth=0; parent=0; own=""; inherited="" }
        {
            raw=$1; tag=raw; sub(/[ \t\r\n].*$/, "", tag)
            if (tag == "" || tag ~ /^[!?]/) next
            if (tag ~ /^\//) {
                if (tag == "/parent") parent=0
                depth--; next
            }
            value=$2; gsub(/[ \t\r\n]/, "", value)
            if (depth == 1 && tag == "parent") parent=1
            if (depth == 1 && tag == field) own=value
            if (depth == 2 && parent && tag == field) inherited=value
            if (raw !~ /\/[ \t\r\n]*$/) depth++
        }
        END { print (own != "" ? own : inherited) }
    '
}

pom_module_group_id() {
    pom_module_identity_value "$1" groupId
}

# 不执行 Maven 来查询仓库路径；无法可靠解析覆盖配置时保守地安装父 POM。
maven_local_repository() {
    local settings repository="" builder global_settings file
    case "${MAVEN_OPTS:-} ${MAVEN_ARGS:-} ${JAVA_TOOL_OPTIONS:-} ${JDK_JAVA_OPTIONS:-}" in
        *maven.repo.local*) return 1 ;;
    esac
    for file in "$PROJECT_ROOT_DIR/.mvn/maven.config" "$PROJECT_ROOT_DIR/.mvn/jvm.config"; do
        if [ -f "$file" ] && grep -q 'maven.repo.local' "$file"; then return 1; fi
    done
    builder=$(command -v "$BUILD_COMMAND" 2>/dev/null) || return 1
    global_settings="${MAVEN_GLOBAL_SETTINGS:-}"
    if [ -z "$global_settings" ]; then
        if [[ "$(basename "$builder")" == mvnd* ]]; then
            global_settings="$(dirname "$builder")/../mvn/conf/settings.xml"
        else
            global_settings="$(dirname "$builder")/../conf/settings.xml"
        fi
    fi
    # 用户 settings 优先，全局 settings 次之；普通默认仓库为 ~/.m2/repository。
    for settings in "${MAVEN_SETTINGS:-$HOME/.m2/settings.xml}" "$global_settings"; do
        [ -f "$settings" ] || continue
        repository=$(strip_xml_comments "$settings" | awk -v RS='<' -F'>' '$1 ~ /^localRepository[[:space:]]*$/ {value=$2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); print value; exit}')
        [ -n "$repository" ] && break
    done
    repository="${repository:-$HOME/.m2/repository}"
    repository="${repository//\$\{user.home\}/$HOME}"
    [[ "$repository" == /* && "$repository" != *'$'* ]] || return 1
    printf '%s\n' "$repository"
}

# 直接核对实际安装的父 POM，而非 Git 状态或子模块是否需要重编译。
# 无本地制品、坐标未解析或仓库位置不确定时仍 install -N，避免子模块解析到失效父 POM。
root_pom_is_installed() {
    local pom="$ROOT_POM" group artifact version repository installed
    group=$(pom_module_group_id "$pom")
    artifact=$(get_artifact_id_from_pom "$pom")
    version=$(pom_module_identity_value "$pom" version)
    [[ "$group" =~ ^[A-Za-z0-9_.-]+$ && "$artifact" =~ ^[A-Za-z0-9_.-]+$ && "$version" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
    repository=$(maven_local_repository) || return 1
    installed="$repository/${group//./\/}/$artifact/$version/$artifact-$version.pom"
    [ -f "$installed" ] && cmp -s "$pom" "$installed"
}

# 返回真实 groupId:artifactId 匹配的内部依赖路径；不使用服务名/-api 命名推断。
pom_parent_coordinates() {
    strip_xml_comments "$1" | awk '
        BEGIN { RS="<"; FS=">"; depth=0; parent=0; g=""; a="" }
        {
            tag=$1; sub(/[ \t\r\n].*$/, "", tag)
            if (tag == "" || tag ~ /^[!?]/) next
            if (tag ~ /^\//) { if (tag == "/parent") parent=0; depth--; next }
            if (depth == 1 && tag == "parent") parent=1
            value=$2; gsub(/[ \t\r\n]/, "", value)
            if (depth == 2 && parent && tag == "groupId") g=value
            if (depth == 2 && parent && tag == "artifactId") a=value
            if ($1 !~ /\/[ \t\r\n]*$/) depth++
        }
        END { if (g != "" && a != "") print g "|" a }
    '
}

# 复用声明的 reactor 递归，不扫描 target，也不因缺少 src 而丢弃聚合/BOM 模块。
maven_reactor_modules() {
    local modules; modules=$(expand_selected_module_path .) || return 1
    if [ "$modules" = . ]; then printf '.\n'
    else printf '%s\n' "$modules" | awk '$0 != "." && !seen[$0]++'; fi
}

maven_module_rows() {
    local modules module artifact group order=0
    modules=$(discover_modules) || return 1
    while IFS= read -r module; do
        artifact=$(get_artifact_id_from_pom "$PROJECT_ROOT_DIR/$module/$POM_NAME")
        group=$(pom_module_group_id "$PROJECT_ROOT_DIR/$module/$POM_NAME")
        if [ -z "$artifact" ] || [ -z "$group" ] || [[ "$group:$artifact" == *'${'* ]]; then
            log_error "模块自身坐标缺失或含未解析属性，无法安全规划安装: $module"
            return 1
        fi
        order=$((order + 1))
        printf '%s\t%s\t%s\t%s\n' "$order" "$module" "$artifact" "$group"
    done <<< "$modules"
}

row_internal_dependencies() {
    local current=$1
    shift
    local dependencies candidate dep_group dep_artifact candidate_module candidate_artifact candidate_group parent
    local current_module=${current#*$'\t'} current_group=${current##*$'\t'}
    current_module=${current_module%%$'\t'*}
    dependencies=$(pom_dependencies "$PROJECT_ROOT_DIR/$current_module/$POM_NAME" build) || return 1
    parent=$(pom_parent_coordinates "$PROJECT_ROOT_DIR/$current_module/$POM_NAME") || return 1
    dependencies+=$'\n'"$parent"
    if [ -n "$parent" ] && [ "$parent" = "$MAVEN_ROOT_COORDINATE" ]; then
        dependencies+=$'\n'"$(pom_dependencies "$ROOT_POM" build)"
    fi
    for candidate in "$@"; do
        # 图匹配的内层循环只做 Bash 字段拆分，避免每条边 fork 多个子 shell。
        candidate_module=${candidate#*$'\t'}; candidate_module=${candidate_module%%$'\t'*}
        candidate_artifact=${candidate#*$'\t'}; candidate_artifact=${candidate_artifact#*$'\t'}; candidate_artifact=${candidate_artifact%%$'\t'*}
        candidate_group=${candidate##*$'\t'}
        [ "$candidate_module" != "$current_module" ] || continue
        while IFS='|' read -r dep_group dep_artifact; do
            [ -n "$dep_artifact" ] && [ "$dep_artifact" = "$candidate_artifact" ] || continue
            case "$dep_group" in
                '${project.groupId}'|'${pom.groupId}') dep_group="$current_group" ;;
                '${project.parent.groupId}'|'${pom.parent.groupId}') dep_group="${parent%%|*}" ;;
                *'${'*) log_error "内部依赖 groupId 含未解析属性，无法安全规划安装: $current_module -> $dep_artifact"; return 1 ;;
            esac
            if [ "$dep_group" = "$candidate_group" ]; then
                printf '%s\n' "$candidate_module"
                break
            fi
        done <<< "$dependencies"
    done
}

ensure_maven_root_coordinate() {
    [ -n "$MAVEN_ROOT_COORDINATE" ] || MAVEN_ROOT_COORDINATE="$(pom_module_group_id "$ROOT_POM")|$(get_artifact_id_from_pom "$ROOT_POM")"
}

# 同一轮仅解析一次 Maven 依赖图，供变更传播及安装计划复用。
ensure_maven_graph() {
    [ "${MAVEN_GRAPH_READY:-false}" != true ] || return 0
    local module="" row rows dep all_rows=()
    rows=$(maven_module_rows) || return 1
    ensure_maven_root_coordinate
    MAVEN_GRAPH_MODULES=()
    declare -gA MAVEN_GRAPH_DEPS=() MAVEN_GRAPH_CONSUMERS=()
    while IFS= read -r row; do [ -z "$row" ] || all_rows+=("$row"); done <<< "$rows"
    for row in ${all_rows[@]+"${all_rows[@]}"}; do
        module=$(row_module_path "$row")
        MAVEN_GRAPH_MODULES+=("$module")
        MAVEN_GRAPH_DEPS["$module"]=$(row_internal_dependencies "$row" ${all_rows[@]+"${all_rows[@]}"}) || return 1
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            MAVEN_GRAPH_CONSUMERS["$dep"]="${MAVEN_GRAPH_CONSUMERS[$dep]:+${MAVEN_GRAPH_CONSUMERS[$dep]},}$module"
        done <<< "${MAVEN_GRAPH_DEPS[$module]}"
    done
    MAVEN_GRAPH_READY=true
}

# 被至少一个其它模块真实依赖的模块需要安装，是否有 Application 入口与此无关。
plan_common_module_installs() {
    COMMON_MODULES_TO_INSTALL=()
    MAVEN_MODULES_TO_BUILD=()
    [ "$BUILD_SYSTEM" = maven ] || return 0
    local selected=",$1," module="" dep="" progressed=true
    ensure_maven_graph || return 1
    if [ "${#MAVEN_GRAPH_MODULES[@]}" -eq 1 ] && [ "${MAVEN_GRAPH_MODULES[0]}" = . ]; then return 0; fi
    local -A emitted=()
    while [ -n "$1" ] && [ "$progressed" = true ]; do
        progressed=false
        for module in "${MAVEN_GRAPH_MODULES[@]}"; do
            [[ "$selected" == *",$module,"* ]] || continue
            while IFS= read -r dep; do
                [ -n "$dep" ] || continue
                if [[ "$selected" != *",$dep,"* ]]; then
                    selected+="$dep,"
                    progressed=true
                fi
            done <<< "${MAVEN_GRAPH_DEPS[$module]}"
        done
    done
    local sorted
    sorted=$(topological_order MAVEN_GRAPH_DEPS "${MAVEN_GRAPH_MODULES[@]}") || return 1
    while IFS= read -r module; do
        [ -n "$module" ] || continue
        if [ -z "$1" ] || [[ "$selected" = *",$module,"* ]]; then
            MAVEN_MODULES_TO_BUILD+=("$module")
            if [ "${MAVEN_GRAPH_CONSUMERS[$module]+x}" = x ]; then
                COMMON_MODULES_TO_INSTALL+=("$module")
                log_debug "内部依赖安装计划: ${module:-}（依赖者: ${MAVEN_GRAPH_CONSUMERS[$module]}）"
            fi
        fi
    done <<< "$sorted"
    return 0
}

get_artifact_id_from_pom() {
    local pom_file=$1
    if [ "$BUILD_SYSTEM" = gradle ]; then
        gradle_project_name "$(dirname "$pom_file")"
        return 0
    fi
    strip_xml_comments "$pom_file" | awk 'BEGIN {RS="<"; FS=">"; artifact=""} $1=="parent" {parent=1} $1=="/parent" {parent=0; next} !parent && $1=="artifactId" && artifact=="" {artifact=$2} END {gsub(/[ \t\r\n]/, "", artifact); print artifact}'
}

# 查找匹配的模块（支持模糊匹配模块名）
expand_selected_module_path() {
    local relative="$1" visited="${2:-}" absolute child children
    absolute=$(cd "$PROJECT_ROOT_DIR/$relative" && pwd -P) || return 1
    [[ "$absolute" = "$PROJECT_ROOT_DIR" || "$absolute" = "$PROJECT_ROOT_DIR/"* ]] || { log_error "模块路径越出项目目录: $relative"; return 1; }
    if [ "$absolute" = "$PROJECT_ROOT_DIR" ]; then relative=.; else relative="${absolute#"$PROJECT_ROOT_DIR"/}"; fi
    [[ "$visited" != *"|$absolute|"* ]] || { log_error '模块声明存在循环'; return 1; }
    printf '%s\n' "$relative"
    children=$(extract_modules_from_pom "$absolute/$POM_NAME" /dev/stdout) || return 1
    while IFS= read -r child; do
        [ -n "$child" ] || continue
        [ -f "$absolute/$child/$POM_NAME" ] || { log_error "模块 POM 不存在: $relative/$child"; return 1; }
        expand_selected_module_path "$relative/$child" "$visited|$absolute|" || return 1
    done <<< "$children"
}

find_matching_modules() {
    local requested="$1" modules root_name token rel match expanded result=()
    local tokens=() exact=() fuzzy=()
    [ -n "$requested" ] || return 0
    modules=$(discover_modules) || return 1
    root_name=$(get_artifact_id_from_pom "$ROOT_POM") || return 1
    IFS=',' read -r -a tokens <<< "$requested"
    for token in "${tokens[@]}"; do
        token="${token//[[:space:]]/}"; [ "$token" != "./" ] || token=.; token="${token#./}"
        [ -n "$token" ] || { log_error "模块参数不能为空"; return 1; }
        exact=(); fuzzy=(); match=""
        if [ "$token" = . ] || [ "$token" = "$root_name" ]; then
            match=.
        else
            while IFS= read -r rel; do
                [ -n "$rel" ] || continue
                if [ "$rel" = "$token" ]; then match="$rel"; break; fi
                if [ "${rel##*/}" = "$token" ]; then exact+=("$rel")
                elif [[ "$rel" = *"$token"* ]]; then fuzzy+=("$rel"); fi
            done <<< "$modules"
            if [ -z "$match" ]; then
                if [ "${#exact[@]}" -gt 0 ]; then fuzzy=("${exact[@]}"); fi
                [ "${#fuzzy[@]}" -gt 0 ] || { log_error "未找到模块: $token"; return 1; }
                [ "${#fuzzy[@]}" -eq 1 ] || { log_error "模块匹配不唯一: $token -> ${fuzzy[*]}，请指定完整路径"; return 1; }
                match="${fuzzy[0]}"
            fi
        fi
        if [ "$BUILD_SYSTEM" = maven ]; then
            expanded=$(expand_selected_module_path "$match") || return 1
            while IFS= read -r rel; do [ -z "$rel" ] || result+=("$rel"); done <<< "$expanded"
        else
            result+=("$match")
        fi
    done
    printf '%s\n' "${result[@]}" | awk 'NF && !seen[$0]++' | paste -sd ',' -
}

# 构建 Gradle 命令：按模块声明选择 jar 或 bootJar，不强制改变项目包类型。
build_gradle_command() {
    local gradle_args=() prefixes=() selected module_path task_prefix task modules boot=false scoped=false
    if [ -n "$TARGET_MODULE" ]; then
        selected=$(find_matching_modules "$TARGET_MODULE") || return 1
        IFS=',' read -r -a prefixes <<< "$selected"
        if array_contains . "${prefixes[@]}"; then prefixes=(.); fi
    else prefixes=(.); fi
    if array_contains . "${prefixes[@]}"; then
        modules=$(discover_modules) || return 1
        while IFS= read -r module_path; do
            [ -n "$module_path" ] || continue
            if [ "$(gradle_archive_task "$PROJECT_ROOT_DIR/$module_path")" = bootJar ]; then boot=true; break; fi
        done <<< "$modules"
        if [ "$boot" = true ]; then
            prefixes=(); scoped=true
            while IFS= read -r module_path; do
                [ -n "$module_path" ] || continue
                local dir="$PROJECT_ROOT_DIR/$module_path" file
                file=$(gradle_build_file "$dir") || continue
                if [ "$(gradle_archive_task "$dir")" = bootJar ] || [ -d "$dir/$MAIN_SOURCE_PATH" ] || grep -E "['\"](java|java-library|application|org\.jetbrains\.kotlin\.jvm)['\"]" "$file" | grep -Evq 'apply[[:space:]]+false'; then
                    prefixes+=("$module_path")
                fi
            done <<< "$modules"
            [ "${#prefixes[@]}" -gt 0 ] || die '未找到可打包的 Gradle 模块'
        fi
    fi
    for module_path in "${prefixes[@]}"; do
        task_prefix=""
        if [ "$module_path" != . ]; then task_prefix=":${module_path//\//:}:"; elif [ "$scoped" = true ]; then task_prefix=:; fi
        if [ "$CLEAN_BUILD" = true ]; then gradle_args+=("${task_prefix}clean"); fi
    done
    for module_path in "${prefixes[@]}"; do
        task_prefix=""
        if [ "$module_path" != . ]; then task_prefix=":${module_path//\//:}:"; elif [ "$scoped" = true ]; then task_prefix=:; fi
        task=$(gradle_archive_task "$PROJECT_ROOT_DIR/$module_path") || return 1
        gradle_args+=("${task_prefix}${task}")
        if [ "$SKIP_TESTS" = false ]; then gradle_args+=("${task_prefix}check"); fi
    done
    [ "$SKIP_TESTS" != true ] || gradle_args+=(-x test)
    if [[ "$OFFLINE_MODE" == true ]]; then
        gradle_args+=("--offline")
    fi
    if [ -n "$PARALLEL_THREADS" ]; then
        local workers="$PARALLEL_THREADS"
        if [[ "$workers" = *C ]]; then workers=$(( ${workers%C} * cpu_cores )); fi
        gradle_args+=("--max-workers" "$workers" --parallel)
    fi
    if [ "$UPDATE_SNAPSHOTS" = true ]; then gradle_args+=(--refresh-dependencies); fi
    BUILD_ARGS=("${gradle_args[@]}")
    printf '%q ' "$BUILD_COMMAND" "${gradle_args[@]}"
    printf '\n'
}

# 构建 Maven 命令
build_maven_command() {
    if [ "$BUILD_SYSTEM" = gradle ]; then
        build_gradle_command
        return
    fi
    local maven_args=()

    # 模块选择需要先于 goal 判定：公共库模块参与构建时只能用 install 刷新本地仓库。
    local modules_to_build=""
    if [ -n "$TARGET_MODULE" ]; then
        modules_to_build=$(find_matching_modules "$TARGET_MODULE") || return 1
        [ -n "$modules_to_build" ] || { log_error '所选模块为空'; return 1; }
    else
        # 动态变更模块检测：仅当未显式指定模块时启用。
        # detect_changed_modules 幂等，可安全调用；结果为全局 DYNAMIC_CHANGED_MODULES。
        detect_changed_modules || return 1
        local m
        for m in "${DYNAMIC_CHANGED_MODULES[@]+"${DYNAMIC_CHANGED_MODULES[@]}"}"; do
            modules_to_build+="${modules_to_build:+,}$m"
        done
        if [ -n "$modules_to_build" ]; then
            log_debug "构建集合: $modules_to_build"
        else
            # 首次运行或无变更：detect_changed_modules 返回 1 表示首次（全量），
            # 返回 0 表示无变更。无变更时 build_maven_command 仍生成全量命令，
            # 由 execute_build 决定是否实际执行。
            if [ "${DYNAMIC_CHANGES_RESULT:-0}" = "0" ]; then
                log_debug "无变更模块，由 execute_build 决定是否跳过构建"
            fi
        fi
    fi

    plan_common_module_installs "$modules_to_build" || return 1
    MAVEN_ROOT_INSTALL_REQUIRED=true
    if [ "${#MAVEN_MODULES_TO_BUILD[@]}" -gt 0 ] && root_pom_is_installed; then
        MAVEN_ROOT_INSTALL_REQUIRED=false
    fi
    # 参数只描述单模块构建；具体目录和 install/package 由拓扑计划决定。
    # 基础命令
    if [[ "$CLEAN_BUILD" == true ]]; then
        maven_args+=("clean")
    fi
    if [[ "$INSTALL_MODE" == true ]]; then
        maven_args+=("install")
        log_debug "使用 install goal（产物同时刷新 ~/.m2）"
    else
        maven_args+=("package")
    fi
    maven_args+=("-B" "-ntp" "-e")
    if [ "$UPDATE_SNAPSHOTS" = true ]; then maven_args+=("-U"); fi

    # 跳过测试
    if [[ "$SKIP_TESTS" == true ]]; then
        maven_args+=("-Dmaven.test.skip=true")
    fi

    # CI/本地打包通常不应改写 .flattened-pom.xml；发布流程需要执行 flatten 时可设置 FLATTEN_SKIP=false。
    if [[ "$FLATTEN_SKIP" == true ]]; then
        maven_args+=("-Dflatten.skip=true")
    fi

    # 并行构建参数
    # mvn 使用 -T 参数，mvnd 使用 --threads 参数
    if [ -n "$PARALLEL_THREADS" ]; then
        if [[ "$BUILD_COMMAND" == *"mvnd"* ]]; then
            maven_args+=("--threads" "$PARALLEL_THREADS")
        elif [[ "$BUILD_COMMAND" == *"mvn"* ]]; then
            maven_args+=("-T" "$PARALLEL_THREADS")
        fi
    fi

    # Maven profile (总是添加，除非是默认的dev profile)
    if [ "$MAVEN_PROFILE" != "$DEFAULT_MAVEN_PROFILE" ]; then
        maven_args+=("-P$MAVEN_PROFILE")
    fi

    # 离线模式
    if [[ "$OFFLINE_MODE" == true ]]; then
        maven_args+=("--offline")
    fi

    if [ -n "$MAVEN_SETTINGS" ]; then
        [ -f "$MAVEN_SETTINGS" ] || die 'Maven settings 文件不存在'
        maven_args+=("--settings" "$MAVEN_SETTINGS")
    fi
    if [ -n "${MAVEN_GLOBAL_SETTINGS:-}" ]; then
        [ -f "$MAVEN_GLOBAL_SETTINGS" ] || die 'Maven global settings 文件不存在'
        maven_args+=("--global-settings" "$MAVEN_GLOBAL_SETTINGS")
    fi

    BUILD_ARGS=("${maven_args[@]}")
    execute_maven_build_plan true
}

# 设置构建环境
setup_build_environment() {
    if [ "$OFFLINE_MODE" = true ] && [ "$UPDATE_SNAPSHOTS" = true ]; then die '--offline 不能与 --update-snapshots 同用'; fi

    # 检测构建系统并检查项目根目录
    BUILD_SYSTEM=$(detect_build_system)
    if [ "$BUILD_SYSTEM" = gradle ]; then
        if has_gradle_config && BUILD_COMMAND=$(system_gradle_command); then
            :
        elif [ -f "$ROOT_POM" ]; then
            log_info "Gradle 构建入口不可用，自动回退 Maven"
            BUILD_SYSTEM=maven
            BUILDER_CHOICE=""
        else
            die "未找到可用的系统 Gradle 或 Gradle 构建文件: $PROJECT_ROOT_DIR"
        fi
    fi
    if [ "$BUILD_SYSTEM" = gradle ]; then BUILD_TOOL_LABEL=Gradle; else BUILD_TOOL_LABEL=Maven; fi
    log_debug "构建系统: $BUILD_SYSTEM"
    if [ "$BUILD_SYSTEM" = gradle ]; then
        if maven_options_requested; then die "Gradle 不支持 Maven profile、install 或 settings，请使用 mvnd/mvn"; fi
    else
        if [ ! -f "$ROOT_POM" ]; then
            die "未找到根 pom.xml 文件: $ROOT_POM"
        fi
        setup_maven_daemon
    fi
    if [ -n "$MAVEN_SETTINGS" ]; then
        [ -f "$MAVEN_SETTINGS" ] || die 'Maven settings 文件不存在'
        MAVEN_SETTINGS="$(cd "$(dirname "$MAVEN_SETTINGS")" && pwd -P)/$(basename "$MAVEN_SETTINGS")"
    fi
    if [ -n "${MAVEN_GLOBAL_SETTINGS:-}" ]; then
        [ -f "$MAVEN_GLOBAL_SETTINGS" ] || die 'Maven global settings 文件不存在'
        export MAVEN_GLOBAL_SETTINGS="$(cd "$(dirname "$MAVEN_GLOBAL_SETTINGS")" && pwd -P)/$(basename "$MAVEN_GLOBAL_SETTINGS")"
    fi
    # 检查 Java 环境
    check_java_version
    if [ -n "$CHANGE_BASE" ]; then
        git -C "$PROJECT_ROOT_DIR" rev-parse --verify "${CHANGE_BASE}^{commit}" >/dev/null 2>&1 || die "无效 Git 构建基线: $CHANGE_BASE"
    fi
    # 重新获取CPU核心数以确保准确性
    cpu_cores=$(get_cpu_cores)
	# 计算推荐线程数：1C 是最安全的选择，避免OOM
    # 设置 Maven 环境变量
    export MAVEN_OPTS="${MAVEN_OPTS:-"-Xmx2048m"}"

    log_debug "构建工具: $BUILD_COMMAND"
    log_debug "目标模块: ${TARGET_MODULE:-"所有模块"}"
    log_debug "离线模式: $OFFLINE_MODE"
    log_debug "并行线程: $PARALLEL_THREADS"
}

# 显示完整失败输出，保留异常上下文及所有原因链。
print_build_failure_output() {
    local log_file=$1

    log_error "=== 完整构建输出 ==="
    cat "$log_file" >&2
}

print_reactor_summary() {
    local log_file=$1
    local root_artifact; root_artifact=$(get_artifact_id_from_pom "$ROOT_POM")

    if [ ! -f "$log_file" ]; then
        return 0
    fi

    local summary; summary=$(awk '
        /Reactor Summary/ { in_summary=1; next }
        in_summary && /BUILD (SUCCESS|FAILURE)/ { exit }
        in_summary && /^\[INFO\] -+$/ { next }
        in_summary && /^\[INFO\] $/ { next }
        in_summary && /^\[INFO\]/ {
            line=$0
            sub(/^\[INFO\] /, "", line)
            if (match(line, /(SUCCESS|FAILURE|SKIPPED)[[:space:]]+\[[^]]+\][[:space:]]*$/)) {
                status=substr(line, RSTART, RLENGTH)
                name=substr(line, 1, RSTART - 1)
                gsub(/[ .]+$/, "", name)
                gsub(/[[:space:]]+/, " ", status)
                if (name == root_artifact) {
                    print name ": " status
                } else {
                    print "  - " name ": " status
                }
            }
        }
    ' root_artifact="$root_artifact" "$log_file")

    if [ -n "$summary" ]; then
        log_info "模块结果:"
        echo "$summary"
    fi
}

# 构建计划只读检测；成功构建和制品校验后才提交快照。
detect_changed_modules() {
    [ "$DYNAMIC_CHANGES_DETECTED" != true ] || return 0
    DYNAMIC_CHANGES_DETECTED=true
    DYNAMIC_CHANGED_MODULES=()
    DYNAMIC_CHANGES_RESULT=1
    detect_source_changes || return 1
    return 0
}

# 共用源码和构建配置内容指纹；批量哈希配置文件，保持既有快照语义。
module_source_fingerprint() {
    local module_dir=$1; shift
    ensure_hash_tools || return 1
    local f configs=()
    for f in "$@"; do [ ! -f "$f" ] || configs+=("$f"); done
    {
        if [ -d "$module_dir/$MAIN_SOURCE_PATH" ]; then find "$module_dir/$MAIN_SOURCE_PATH" -type f -exec "${SHA256_FILES[@]}" {} +; fi
        if [ "${#configs[@]}" -gt 0 ]; then "${SHA256_FILES[@]}" "${configs[@]}"; fi
    } | sort | sha256_stream
}

# 配置文件清单与原有快照保持一致；父配置变化作用于全部对应子模块。
module_fingerprint_configs() {
    local module_dir=$1 name ancestor
    if [ "$BUILD_SYSTEM" = gradle ]; then
        for name in "${GRADLE_BUILD_NAMES[@]}"; do printf '%s/%s\n' "$module_dir" "$name"; done
        for name in "${GRADLE_CONFIG_NAMES[@]}"; do printf '%s/%s\n' "$PROJECT_ROOT_DIR" "$name"; done
        if [ "$module_dir" != "$PROJECT_ROOT_DIR" ]; then
            ancestor=$(dirname "$module_dir")
            while [ "$ancestor" != "$PROJECT_ROOT_DIR" ]; do
                for name in "${GRADLE_BUILD_NAMES[@]}"; do printf '%s/%s\n' "$ancestor" "$name"; done
                ancestor=$(dirname "$ancestor")
            done
        fi
    else
        printf '%s\n' "$ROOT_POM"
        ancestor="$module_dir"
        while [ "$ancestor" != "$PROJECT_ROOT_DIR" ]; do
            printf '%s/%s\n' "$ancestor" "$POM_NAME"
            ancestor=$(dirname "$ancestor")
        done
    fi
}

# Maven 变更向下游传播；Gradle 自身的任务图负责增量编译。
expand_maven_changes() {
    [ "$BUILD_SYSTEM" = maven ] || return 0
    ensure_maven_graph || return 1
    local -A changed_set=()
    local module dep expanded=true
    for module in "${DYNAMIC_CHANGED_MODULES[@]}"; do changed_set["$module"]=1; done
    while [ "$expanded" = true ]; do
        expanded=false
        for module in "${MAVEN_GRAPH_MODULES[@]}"; do
            [ "${changed_set[$module]+x}" != x ] || continue
            while IFS= read -r dep; do
                [ -n "$dep" ] || continue
                if [ "${changed_set[$dep]+x}" = x ]; then changed_set["$module"]=1; expanded=true; break; fi
            done <<< "${MAVEN_GRAPH_DEPS[$module]}"
        done
    done
    DYNAMIC_CHANGED_MODULES=()
    for module in "${MAVEN_GRAPH_MODULES[@]}"; do
        if [ "${changed_set[$module]+x}" = x ]; then DYNAMIC_CHANGED_MODULES+=("$module"); fi
    done
    return 0
}

git_baseline_changes() {
    [ -n "$CHANGE_BASE" ] || return 0
    git -C "$PROJECT_ROOT_DIR" diff --relative --name-only "$CHANGE_BASE" -- .
}

# 文件路径匹配与模块变更检测共用同一源码和构建配置范围。
module_input_path_matches() {
    local changed_path=$1 prefix=$2 config
    shift 2
    [[ "$changed_path" = "${prefix}${MAIN_SOURCE_PATH}/"* ]] && return 0
    for config in "$@"; do
        [ "$changed_path" != "${config#"$PROJECT_ROOT_DIR"/}" ] || return 0
    done
    return 1
}

# 模块快照保存的是汇总哈希；详细模式复用 Git 路径，不重复计算或保存文件级哈希。
verbose_changed_paths() {
    local baseline_files=$1
    if ! git -C "$PROJECT_ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then return 0; fi
    {
        if [ -n "$CHANGE_BASE" ]; then
            printf '%s\n' "$baseline_files"
        elif git -C "$PROJECT_ROOT_DIR" rev-parse --verify HEAD >/dev/null 2>&1; then
            git -C "$PROJECT_ROOT_DIR" -c core.quotePath=false diff --relative --name-only HEAD -- .
        else
            git -C "$PROJECT_ROOT_DIR" -c core.quotePath=false diff --relative --name-only -- .
            git -C "$PROJECT_ROOT_DIR" -c core.quotePath=false diff --cached --relative --name-only -- .
        fi
        git -C "$PROJECT_ROOT_DIR" -c core.quotePath=false ls-files --others --exclude-standard -- .
    } | awk 'NF && !seen[$0]++'
}

detect_source_changes() {
    ensure_project_hash || return 1
    case "$BUILD_SYSTEM" in
        gradle) BUILD_SNAPSHOT_FILE="$HOME/.cache/gradle-build-snapshot-$PROJECT_HASH.txt" ;;
        maven) BUILD_SNAPSHOT_FILE="$HOME/.cache/java-build-snapshot-$PROJECT_HASH.txt" ;;
    esac
    local -A prev_fingerprints=() curr_fingerprints=()
    local m fp
    if [ -f "$BUILD_SNAPSHOT_FILE" ]; then
        while IFS=: read -r m fp; do [ -z "$m" ] || prev_fingerprints["$m"]="$fp"; done < "$BUILD_SNAPSHOT_FILE"
    fi
    local modules module module_dir m configs=() config_rows fingerprint baseline_files changed_path prefix baseline_changed count=0 first_time=() git_hits=() hash_hits=()
    local verbose_paths="" reported_paths=()
    baseline_files=$(git_baseline_changes) || return 1
    if [ "$VERBOSE_MODE" = true ]; then verbose_paths=$(verbose_changed_paths "$baseline_files") || return 1; fi
    modules=$(discover_modules) || return 1
    while IFS= read -r module; do
        [ -n "$module" ] || continue
        count=$((count+1))
        module_dir="$PROJECT_ROOT_DIR/$module"
        if [ "$BUILD_SYSTEM" = gradle ] && [ "$module" = . ]; then module_dir="$PROJECT_ROOT_DIR"; fi
        config_rows=$(module_fingerprint_configs "$module_dir") || return 1
        configs=()
        while IFS= read -r fp; do [ -z "$fp" ] || configs+=("$fp"); done <<< "$config_rows"
        fingerprint=$(module_source_fingerprint "$module_dir" "${configs[@]}") || return 1
        curr_fingerprints["$module"]="$fingerprint"
        baseline_changed=false; prefix="$module/"; [ "$module" != . ] || prefix=""
        while IFS= read -r changed_path; do
            [ -n "$changed_path" ] || continue
            if module_input_path_matches "$changed_path" "$prefix" "${configs[@]+"${configs[@]}"}"; then baseline_changed=true; break; fi
        done <<< "$baseline_files"
        if [ "$baseline_changed" = true ] || [ "${prev_fingerprints[$module]+x}" != x ] || [ "${prev_fingerprints[$module]}" != "$fingerprint" ]; then
            DYNAMIC_CHANGED_MODULES+=("$module")
            if [ "${prev_fingerprints[$module]+x}" != x ]; then
                first_time+=("$module")
            elif [ "${prev_fingerprints[$module]}" != "$fingerprint" ]; then
                hash_hits+=("$module")
            fi
            if [ "$baseline_changed" = true ]; then git_hits+=("$module"); fi
            if [ "$VERBOSE_MODE" = true ]; then
                while IFS= read -r changed_path; do
                    [ -n "$changed_path" ] || continue
                    if module_input_path_matches "$changed_path" "$prefix" "${configs[@]+"${configs[@]}"}"; then reported_paths+=("$changed_path"); fi
                done <<< "$verbose_paths"
            fi
        fi
    done <<< "$modules"
    [ "$count" -gt 0 ] || { log_error '未发现构建模块'; return 1; }
    local removed=false
    for m in "${!prev_fingerprints[@]}"; do [ "${curr_fingerprints[$m]+x}" = x ] || removed=true; done
    if [ "${#DYNAMIC_CHANGED_MODULES[@]}" -eq 0 ] && [ "$removed" = false ]; then DYNAMIC_CHANGES_RESULT=0; return 0; fi
    [ "${#DYNAMIC_CHANGED_MODULES[@]}" -ne "$count" ] || ALL_SOURCE_MODULES_CHANGED=true
    if [ "${#DYNAMIC_CHANGED_MODULES[@]}" -gt 0 ]; then log_info "直接变更模块: ${DYNAMIC_CHANGED_MODULES[*]}"; fi
    [ "${#first_time[@]}" -eq 0 ] || log_info "首次构建或新增模块: ${first_time[*]}"
    [ "${#git_hits[@]}" -eq 0 ] || log_info "Git 基线命中: ${git_hits[*]}"
    [ "${#hash_hits[@]}" -eq 0 ] || log_debug "源码或构建配置与成功快照不同: ${hash_hits[*]}"
    if [ "$VERBOSE_MODE" = true ] && [ "${#DYNAMIC_CHANGED_MODULES[@]}" -gt 0 ]; then
        if [ "${#reported_paths[@]}" -gt 0 ]; then
            log_info '变更文件（Git 路径，仅辅助定位，不等同于快照差异）:'
            printf '  %s\n' "${reported_paths[@]}" | sort -u >&2
        else log_debug '模块指纹已变化，但 Git 无对应文件差异可列出（可用 --change-base 指定 Git 基线）'; fi
    fi
    if [ "$removed" = true ]; then
        log_info '检测到模块结构变化，执行全量 clean 构建'
        ALL_SOURCE_MODULES_CHANGED=true; BUILD_FORCE=true; CLEAN_BUILD=true
        DYNAMIC_CHANGED_MODULES=()
    else
        local direct_modules=(${DYNAMIC_CHANGED_MODULES[@]+"${DYNAMIC_CHANGED_MODULES[@]}"}) affected=()
        expand_maven_changes || return 1
        if [ "$BUILD_SYSTEM" = maven ]; then
            for m in ${DYNAMIC_CHANGED_MODULES[@]+"${DYNAMIC_CHANGED_MODULES[@]}"}; do
                if ! array_contains "$m" ${direct_modules[@]+"${direct_modules[@]}"}; then affected+=("$m"); fi
            done
            if [ "${#affected[@]}" -gt 0 ]; then log_info "依赖受影响模块: ${affected[*]}"; fi
        elif [ "${#direct_modules[@]}" -gt 0 ]; then
            log_debug 'Gradle 按任务图确定受影响模块，未额外推算依赖'
        fi
        if [ "$BUILD_SYSTEM" = maven ] && [ "${#DYNAMIC_CHANGED_MODULES[@]}" -eq "$count" ]; then DYNAMIC_CHANGED_MODULES=(); fi
    fi
    DYNAMIC_CHANGES_RESULT=1
    if [ "$PREVIEW_MODE" = false ]; then
        BUILD_PENDING_SNAPSHOT=$(mktemp "${TMPDIR:-/tmp}/java-build-snapshot.XXXXXX") || return 1
        for m in "${!curr_fingerprints[@]}"; do printf '%s:%s\n' "$m" "${curr_fingerprints[$m]}" >> "$BUILD_PENDING_SNAPSHOT"; done
    fi
}

# 仅确认构建产物存在；依赖解析和编译由构建工具负责。
build_artifacts_present() {
    local rel module_dir service jar modules
    modules=$(discover_modules) || return 1
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        module_dir="$PROJECT_ROOT_DIR/$rel"
        is_deployable_module "$module_dir" || continue
        # Assembly 有自己的出包格式，不强制要求普通可启动 JAR。
        if [ "$BUILD_SYSTEM" = maven ] && has_assembly_plugin "$module_dir/$POM_NAME"; then continue; fi
        service=$(get_artifact_id_from_pom "$module_dir/$POM_NAME") || return 1
        if ! jar=$(find_boot_jar_for_module "$module_dir" "$service" 2>/dev/null) || [ ! -f "$jar" ]; then
            log_info "模块 $rel 产物缺失或不可读，需要构建"
            return 1
        fi
    done <<< "$modules"
    return 0
}

should_skip_build() {
    [ -z "$TARGET_MODULE" ] && [ "$INSTALL_MODE" != true ] && [ "$SKIP_TESTS" = true ] &&
        [ "$BUILD_FORCE" != true ] && [ "$UPDATE_SNAPSHOTS" != true ] && [ "$CLEAN_BUILD" != true ] &&
        [ "$DYNAMIC_CHANGES_RESULT" = 0 ] &&
        [ "${#DYNAMIC_CHANGED_MODULES[@]}" -eq 0 ] && build_artifacts_present
}

commit_build_snapshot() {
    [ -n "$BUILD_PENDING_SNAPSHOT" ] || return 0
    local staged="${BUILD_SNAPSHOT_FILE}.tmp.$$"
    mkdir -p "$(dirname "$BUILD_SNAPSHOT_FILE")" || return 1
    if ! cp "$BUILD_PENDING_SNAPSHOT" "$staged" || ! mv -f "$staged" "$BUILD_SNAPSHOT_FILE"; then
        rm -f -- "$staged"
        return 1
    fi
    rm -f -- "$BUILD_PENDING_SNAPSHOT"
    BUILD_PENDING_SNAPSHOT=""
}

# 各阶段复用相同的日志、进度和可回收 PID；cd 后 exec 保持 PID 指向 Maven。
run_build_command() {
    local directory=$1
    shift
    local maven_exit_code display_directory
    case "$directory" in
        "$PROJECT_ROOT_DIR"|"$PROJECT_ROOT_DIR/."|"$PROJECT_ROOT_DIR/") display_directory=. ;;
        "$PROJECT_ROOT_DIR/"*) display_directory="./${directory#"$PROJECT_ROOT_DIR/"}" ;;
        *) display_directory="$directory" ;;
    esac
    log_info "执行目录: $display_directory"
    log_info "执行命令: $*"
    if [[ "$VERBOSE_MODE" == true ]]; then
        if (cd -- "$directory" && exec "$@") 2>&1 | tee -a "$BUILD_LOG_FILE"; then
            maven_exit_code=0
        else
            maven_exit_code=${PIPESTATUS[0]}
            [ "$maven_exit_code" -ne 0 ] || maven_exit_code=1
        fi
    else
        (cd -- "$directory" && exec "$@") >> "$BUILD_LOG_FILE" 2>&1 &
        BUILD_PID=$!
        BUILD_PROGRESS_STARTED_AT=$SECONDS
        BUILD_PROGRESS_TTY=false
        if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
            BUILD_PROGRESS_TTY=true
            render_build_progress "${BUILD_TOOL_LABEL:-Maven} 构建进行中，已耗时" 0
        fi
        (
            while sleep 1; do
                kill -0 "$BUILD_PID" 2>/dev/null || exit 0
                elapsed=$((SECONDS - BUILD_PROGRESS_STARTED_AT))
                if [[ "$BUILD_PROGRESS_TTY" == true ]]; then
                    render_build_progress "${BUILD_TOOL_LABEL:-Maven} 构建进行中，已耗时" "$elapsed"
                elif [ "$elapsed" -ge "$BUILD_PROGRESS_INTERVAL_SECONDS" ]; then
                    # CI、重定向和管道不写控制字符；每阶段只输出一次慢构建提示。
                    printf '%s 构建进行中，已耗时 %ds\n' "${BUILD_TOOL_LABEL:-Maven}" "$elapsed"
                    exit 0
                fi
            done
        ) &
        BUILD_PROGRESS_PID=$!
        if wait "$BUILD_PID"; then maven_exit_code=0; else maven_exit_code=$?; fi
        BUILD_PID=""
        stop_build_progress
    fi
    return "$maven_exit_code"
}

# 同一份命令计划用于预览和实测；每个模块只执行一次 Maven 生命周期。
run_maven_module_step() {
    local directory=$1 goal=$2 parent=$3 preview=$4 arg
    local args=()
    if [ "$CLEAN_BUILD" = true ] && [ "$parent" = false ]; then args+=(clean); fi
    args+=("$goal")
    for arg in "${BUILD_ARGS[@]}"; do
        case "$arg" in clean|package|install) ;; *) args+=("$arg") ;; esac
    done
    if [ "$parent" = true ]; then args+=(-N); fi
    if [ "$preview" = true ]; then
        printf '(cd %q && ' "$directory"
        printf '%q ' "$BUILD_COMMAND" "${args[@]}"
        printf ')\n'
    else
        run_build_command "$directory" "$BUILD_COMMAND" "${args[@]}"
    fi
}

execute_maven_build_plan() {
    local preview=${1:-false} module="" phase goal common
    if [ "${#MAVEN_MODULES_TO_BUILD[@]}" -eq 0 ]; then
        # 单模块项目无子模块，直接构建自身。
        if [ "$preview" = true ]; then
            printf '(cd %q && ' "$PROJECT_ROOT_DIR"
            printf '%q ' "$BUILD_COMMAND" "${BUILD_ARGS[@]}"
            printf ')\n'
        else
            run_build_command "$PROJECT_ROOT_DIR" "$BUILD_COMMAND" "${BUILD_ARGS[@]}"
        fi
        return $?
    fi
    # 父 POM 仅在仓库中缺失或内容不一致时非递归安装。
    if [ "$MAVEN_ROOT_INSTALL_REQUIRED" = true ]; then
        if [ "$preview" = false ]; then log_debug "父 POM 未安装、内容已变更或仓库无法确认，执行 install -N"; fi
        run_maven_module_step "$PROJECT_ROOT_DIR" install true "$preview" || return $?
    else
        if [ "$preview" = false ]; then log_debug "父 POM 与本地仓库一致，跳过 install -N"; fi
    fi
    for phase in install package; do
        for module in "${MAVEN_MODULES_TO_BUILD[@]}"; do
            case "$module" in /*|..|../*|*/../*|*/..) log_error "非法模块路径: $module"; return 1 ;; esac
            goal=package
            if [ "$INSTALL_MODE" = true ]; then
                goal=install
            else
                for common in ${COMMON_MODULES_TO_INSTALL[@]+"${COMMON_MODULES_TO_INSTALL[@]}"}; do
                    if [ "$module" = "$common" ]; then goal=install; break; fi
                done
            fi
            [ "$goal" = "$phase" ] || continue
            if [ "$preview" = false ]; then log_debug "构建模块: ${module}（目标: ${goal}）"; fi
            local non_recursive=false
            if strip_xml_comments "$PROJECT_ROOT_DIR/$module/$POM_NAME" | grep -qE '<packaging>[[:space:]]*pom[[:space:]]*</packaging>'; then non_recursive=true; fi
            run_maven_module_step "$PROJECT_ROOT_DIR/$module" "$goal" "$non_recursive" "$preview" || return $?
        done
    done
    return 0
}


# 执行构建
execute_build() {
    [[ "$BUILD_PROGRESS_INTERVAL_SECONDS" =~ ^[1-9][0-9]*$ ]] || die "BUILD_PROGRESS_INTERVAL_SECONDS 必须为正整数"

    # 动态变更检测先行：detect_changed_modules 幂等，此处首次调用会真正检测。
    # build_maven_command 内部也会调用（幂等），但这里先调用以便提前判断是否跳过。
    if [ -z "$TARGET_MODULE" ]; then detect_changed_modules || return 1; fi
    explain_build_request || return 1
    if [ "$BUILD_FORCE" = true ] || [ "$UPDATE_SNAPSHOTS" = true ]; then DYNAMIC_CHANGES_RESULT=1; DYNAMIC_CHANGED_MODULES=(); fi

    # 无变更模块（DYNAMIC_CHANGES_RESULT=0 且数组空）→ 跳过 Maven 构建，直接复用现有产物。
    # 首次运行（DYNAMIC_CHANGES_RESULT=1）或变更模块存在时正常构建。
    if should_skip_build; then
        # Gradle 分支额外要求产物存在：跳过构建前必须确认 build/libs 已有可部署 jar。
        # 显式 --install 是安装动作，即使内容未变也不能据此断言仓库已同步。
        log_info "源码无变更，无需构建"
        return 0
    fi

    # 按原始变更集区分全量与增量；依赖展开到所有模块并不等于全量构建。
    local total_modules=0 module
    if [ -z "$TARGET_MODULE" ]; then
        while IFS= read -r module; do
            [ -n "$module" ] && [ "$module" != . ] || continue
            total_modules=$((total_modules+1))
        done <<< "$DISCOVERED_MODULES"
        if [ "${#DYNAMIC_CHANGED_MODULES[@]}" -gt 1 ] && [ "${#DYNAMIC_CHANGED_MODULES[@]}" -eq "$total_modules" ]; then
            FULL_BUILD=true
        fi
    fi
    if [ -z "$TARGET_MODULE" ] && {
        [ "$BUILD_FORCE" = true ] || [ "$UPDATE_SNAPSHOTS" = true ] || [ "$ALL_SOURCE_MODULES_CHANGED" = true ] ||
        { [ "$DYNAMIC_CHANGES_RESULT" = 0 ] && [ "${#DYNAMIC_CHANGED_MODULES[@]}" -eq 0 ]; }
    }; then
        FULL_BUILD=true
    fi

    local maven_command
    # 在当前 shell 组装参数数组，避免路径含空格时字符串拆分破坏命令。
    BUILD_LOG_FILE=$(mktemp "${TMPDIR:-/tmp}/java-build.XXXXXX") || die '无法创建构建临时文件'
    if build_maven_command > "$BUILD_LOG_FILE"; then
        :
    else
        local plan_status=$?
        log_error "构建计划生成失败，取消 Maven 执行"
        return "$plan_status"
    fi
    maven_command=$(head -n 1 "$BUILD_LOG_FILE")
    log_debug "开始构建: $maven_command"

    # 切换到项目根目录
    cd "$PROJECT_ROOT_DIR" || die "无法切换到项目目录: $PROJECT_ROOT_DIR"
    # 安静模式输出进度，失败时完整回放；详细模式直接实时输出。
    local build_start_time; build_start_time=$(date +%s)
    local maven_exit_code
    CMD_ARRAY=("$BUILD_COMMAND" "${BUILD_ARGS[@]}")
    log_debug "使用构建工具: $BUILD_COMMAND"
    if [ "$BUILD_SYSTEM" = maven ]; then
        if execute_maven_build_plan false; then maven_exit_code=0; else maven_exit_code=$?; fi
    else
        if run_build_command "$PROJECT_ROOT_DIR" "${CMD_ARRAY[@]}"; then maven_exit_code=0; else maven_exit_code=$?; fi
    fi

    local build_end_time; build_end_time=$(date +%s)
    local build_duration=$((build_end_time - build_start_time))

    if [ $maven_exit_code -ne 0 ] || grep -q "Exception in thread" "$BUILD_LOG_FILE"; then
        if [ "$maven_exit_code" -eq 0 ]; then maven_exit_code=1; fi
        log_error "构建失败（退出码: ${maven_exit_code}，耗时: ${build_duration}s）"
        if [[ "$VERBOSE_MODE" != true ]]; then
            print_build_failure_output "$BUILD_LOG_FILE"
        fi
        FAILURE_REPORTED=true
        return "$maven_exit_code"
    fi

    if [[ "$VERBOSE_MODE" == true ]]; then
        print_reactor_summary "$BUILD_LOG_FILE"
    fi
    BUILD_EXECUTED=true
    log_info "构建成功（耗时: ${build_duration}s）"
    return 0
}

# 部署包输入签名：jar 内容 + .env + classes 资源 + mapper/字体/图片目录，
# 与 python 版语义一致（路径\0内容\0 逐文件哈希），bash shasum 实现。
compute_input_signature() {
    local jar_file=$1 module_dir=$2
    shift 2
    local f classes_root dirs=()
    classes_root=$(module_resource_dir "$module_dir") || return 1
    for f in "$classes_root/mapper" "$module_dir/$MAIN_SOURCE_PATH/resources/fonts" "$module_dir/$MAIN_SOURCE_PATH/resources/images" "$module_dir/$MAIN_SOURCE_PATH/resources/defaultImages"; do
        [ ! -d "$f" ] || dirs+=("$f")
    done
    {
        printf 'deploy-layout-v3\0'
        printf '%s\0' "$jar_file"; cat "$jar_file" || return 1; printf '\0'
        for f in "$module_dir/.env" "$@"; do
            [ -f "$f" ] || continue
            printf '%s\0' "$f"; cat "$f" || return 1; printf '\0'
        done
        for f in "$classes_root"/*.yaml "$classes_root"/*.yml \
                 "$classes_root"/*.xml "$classes_root"/*.properties; do
            [ -f "$f" ] || continue
            printf '%s\0' "$f"; cat "$f" || return 1; printf '\0'
        done
        if [ "${#dirs[@]}" -gt 0 ]; then
            find "${dirs[@]}" -type f | sort | while IFS= read -r f; do
                printf '%s\0' "$f"; cat "$f" || return 1; printf '\0'
            done || return 1
        fi
    } | sha256_stream
}

# 读取 JAR 主清单的 Class-Path（含续行），仅接受构建器约定的外置 lib 路径。
jar_manifest_classpath() {
    unzip -p "$1" META-INF/MANIFEST.MF | awk '
        { sub(/\r$/, "") }
        /^Class-Path: / { value=substr($0,13); active=1; next }
        active && /^ / { value=value substr($0,2); next }
        active { active=0 }
        END { print value }
    '
}

# 分析构建输出并更新依赖配置文件
analyze_build_output() {
    # 仅全量构建成功后校验；独立刷新顺序文件使用 --gen-deps。
    if [ "$BUILD_EXECUTED" != true ] || [ "$FULL_BUILD" != true ]; then return 0; fi
    log_debug "校验服务依赖顺序文件..."
    generate_dependency_file false || {
        local status=$?
        log_error "服务依赖顺序校验失败，保留现有文件并停止打包"
        return "$status"
    }
}

collect_selected_deployable_module_rows() {
    if [ -z "$TARGET_MODULE" ]; then collect_deployable_module_rows; return; fi
    local selected module_path row prefix _order _service _helm; selected=$(find_matching_modules "$TARGET_MODULE") || return 1
    [ -n "$selected" ] || { log_error "未匹配到模块: $TARGET_MODULE"; return 1; }
    selected="${selected//,/$'\n'}"
    while IFS= read -r row; do
        IFS=$'\t' read -r _order module_path _service _helm <<< "$row"
        while IFS= read -r prefix; do
            if [[ "$prefix" = . || "$module_path" = "$prefix" || "$module_path" = "$prefix/"* ]]; then
                printf '%s\n' "$row"
                break
            fi
        done <<< "$selected"
    done < <(collect_deployable_module_rows)
}

find_boot_jar_for_module() {
    local module_dir=$1
    local artifact_id=$2
    if [ "$BUILD_SYSTEM" = gradle ]; then
        local candidates=() candidate output archive_task
        output=$(gradle_output_dir "$module_dir") || return 1
        archive_task=$(gradle_archive_task "$module_dir") || return 1
        for candidate in "$output/libs/"*.jar; do
            [ -f "$candidate" ] || continue
            case "${candidate##*/}" in *-sources.jar|*-javadoc.jar|*-tests.jar) continue ;; esac
            if [ "$archive_task" = bootJar ]; then
                case "${candidate##*/}" in *-plain.jar) continue ;; esac
                unzip -p "$candidate" META-INF/MANIFEST.MF 2>/dev/null | grep -qE '^Main-Class: org\.springframework\.boot\.loader\.' || continue
            fi
            candidates+=("$candidate")
        done
        if [ "${#candidates[@]}" -eq 0 ]; then
            log_error "未找到 $artifact_id 的 JAR（$output/libs），请检查 Gradle 产物或执行干净构建"
            return 1
        fi
        if [ "${#candidates[@]}" -eq 1 ]; then
            printf '%s\n' "${candidates[0]}"
            return 0
        fi
        log_error "$output/libs 存在多个 JAR 候选，无法唯一确认 ${artifact_id}，请执行干净构建"
        return 1
    fi

    local properties="$module_dir/target/maven-archiver/pom.properties" version="" candidate
    if [ -f "$properties" ]; then
        version=$(sed -n 's/^version=//p' "$properties" | tr -d '\r' | head -n 1)
        if [ -n "$version" ] && [ -f "$module_dir/target/$artifact_id-$version.jar" ]; then
            printf '%s\n' "$module_dir/target/$artifact_id-$version.jar"
            return 0
        fi
    fi
    local candidates=()
    for candidate in "$module_dir/target/"*.jar; do
        [ -f "$candidate" ] || continue
        case "$(basename "$candidate")" in original-*|*-sources.jar|*-javadoc.jar|*-tests.jar) continue ;; esac
        candidates+=("$candidate")
    done
    # 不猜版本或使用文件时间选择旧包；标准构建优先采用 Maven 写出的坐标。
    if [ ${#candidates[@]} -eq 1 ]; then
        if [ -z "$version" ]; then
            printf '%s\n' "${candidates[0]}"
            return 0
        fi
    fi
    log_error "无法唯一确认 $artifact_id 的当前 JAR，请检查 Maven 产物或执行干净构建"
    return 1
}

copy_if_exists() {
    local source_path=$1
    local target_path=$2

    if [ -e "$source_path" ]; then
        mkdir -p "$(dirname "$target_path")"
        cp -R "$source_path" "$target_path"
    fi
}

find_runtime_script() {
    local name="$1" directory
    for directory in "${JAVA_RUNTIME_SCRIPTS_DIR:-$PROJECT_ROOT_DIR/scripts/java-app}" "$PROJECT_ROOT_DIR/scripts" "$PROJECT_ROOT_DIR" "$SCRIPT_DIR"; do
        if [ -f "$directory/$name" ]; then printf '%s\n' "$directory/$name"; return 0; fi
    done
}

# 压缩包采用原子替换，旧包存在时也需要为新归档预留空间。
ensure_archive_space() {
    local directory=$1; shift
    local required available
    required=$(du -sk "$@" | awk '{n+=$1} END {print n+16384}') || return 1
    available=$(df -Pk "$directory" | awk 'NR==2 {print $4}') || return 1
    [[ "$required" =~ ^[0-9]+$ && "$available" =~ ^[0-9]+$ ]] || { log_error '无法确认部署打包磁盘空间'; return 1; }
    if [ "$available" -lt "$required" ]; then
        log_error "部署打包磁盘空间不足（预估需 $((required/1024)) MiB，可用 $((available/1024)) MiB）"
        return 1
    fi
}

create_boot_deploy_package() {
    local service_name=$1
    local module_dir=$2
    local jar_file=$3
    # 归一化路径（根模块传入 "." 时消除 ./ 前缀）
    module_dir=$(cd "$module_dir" 2>/dev/null && pwd -P) || module_dir="$PROJECT_ROOT_DIR"
    local jar_base version stage_dir package_root package_name package_file

    jar_base=$(basename "$jar_file" .jar)
    version="${jar_base#${service_name}-}"
    if [ "$BUILD_SYSTEM" = gradle ] && [ "$jar_base" = "$version" ]; then
        local gradle_file gradle_version
        if gradle_file=$(gradle_build_file "$module_dir"); then
            gradle_version=$(sed -nE "s/^[[:space:]]*version[[:space:]]*=[[:space:]]*['\"]([A-Za-z0-9_.+-]+)['\"].*/\1/p" "$gradle_file" | head -1)
            [ -z "$gradle_version" ] || version="$gradle_version"
        fi
    fi
    if [ "$BUILD_SYSTEM" = maven ] && [ -f "$module_dir/target/maven-archiver/pom.properties" ]; then
        local maven_version; maven_version=$(sed -n 's/^version=//p' "$module_dir/target/maven-archiver/pom.properties" | tr -d '\r' | head -n 1)
        [ -z "$maven_version" ] || version="$maven_version"
    fi
    package_name="${service_name}-${version}-bin"
    # Maven/Gradle 部署包分别位于各自配置的构建输出目录。
    local artifact_dir; artifact_dir=$(module_output_dir "$module_dir") || return 1
    if [ "$BUILD_SYSTEM" = gradle ]; then artifact_dir="$artifact_dir/package"; fi
    mkdir -p "$artifact_dir" || { log_error "无法创建部署包目录: $artifact_dir"; return 1; }
    package_file="${artifact_dir}/${package_name}.tar.gz"
    local input_signature="" receipt="${package_file}.inputs.sha256" runtime_inputs=() runtime_scripts=() script_name runtime_script
    local manifest_classpath entry dependency dep_sources=() dep_destinations=() dep_index
    manifest_classpath=$(jar_manifest_classpath "$jar_file") || { log_error "无法读取 JAR 主清单: $jar_file"; return 1; }
    local manifest_entries=()
    IFS=' ' read -r -a manifest_entries <<< "$manifest_classpath"
    for entry in "${manifest_entries[@]}"; do
        case "$entry" in
            lib/*.jar|../lib/*.jar) ;;
            *) log_error "不支持的 JAR Class-Path 条目: $entry"; return 1 ;;
        esac
        dependency="${entry##*/}"
        if [ "$entry" != "lib/$dependency" ] && [ "$entry" != "../lib/$dependency" ]; then log_error "不安全的 Class-Path 条目: $entry"; return 1; fi
        local dep_source="$(dirname "$jar_file")/$entry"
        dep_sources+=("$dep_source")
        # 主 JAR 在部署包 lib/；保留 Manifest 约定的相对路径。
        case "$entry" in lib/*) dep_destinations+=("lib/lib/$dependency") ;; *) dep_destinations+=("lib/$dependency") ;; esac
        runtime_inputs+=("$dep_source")
    done
    for script_name in start.sh stop.sh status.sh skywalking-agent.sh; do
        runtime_script=$(find_runtime_script "$script_name")
        if [ -n "$runtime_script" ]; then runtime_inputs+=("$runtime_script"); runtime_scripts+=("$runtime_script"); fi
    done
    input_signature=$(compute_input_signature "$jar_file" "$module_dir" "${runtime_inputs[@]+"${runtime_inputs[@]}"}") || { log_error "无法校验部署包输入: $service_name"; return 1; }
    if [ -f "$package_file" ] && [ -f "$receipt" ] && [ "$(cat "$receipt")" = "$input_signature" ]; then
        log_debug "部署包输入未变化，复用现有产物: ${package_file#"$PROJECT_ROOT_DIR"/}"
        return 0
    fi

    local package_start=$SECONDS space_inputs=("$jar_file" "${runtime_inputs[@]}") item resources_root
    resources_root=$(module_resource_dir "$module_dir") || return 1
    for item in "$resources_root" "$module_dir/$MAIN_SOURCE_PATH/resources/fonts" "$module_dir/$MAIN_SOURCE_PATH/resources/images" "$module_dir/$MAIN_SOURCE_PATH/resources/defaultImages" "$module_dir/.env"; do
        [ ! -e "$item" ] || space_inputs+=("$item")
    done
    ensure_archive_space "$artifact_dir" "${space_inputs[@]}" || return 1

    # 暂存目录与构建产物同一文件系统；JAR 使用硬链接暂存，避免重复占用磁盘。
    stage_dir=$(mktemp -d "${artifact_dir}/.stage.XXXXXX") || return 1
    ACTIVE_STAGE_DIR="$stage_dir"
    package_root="${stage_dir}/${package_name}"
    mkdir -p "${package_root}/bin" "${package_root}/lib"

    for runtime_script in "${runtime_scripts[@]}"; do
        cp "$runtime_script" "${package_root}/bin/" || { rm -rf "$stage_dir"; return 1; }
        chmod +x "${package_root}/bin/${runtime_script##*/}"
    done

    if ! ln "$jar_file" "${package_root}/lib/" 2>/dev/null; then
        cp "$jar_file" "${package_root}/lib/" || { rm -rf "$stage_dir"; return 1; }
    fi
    for dep_index in "${!dep_sources[@]}"; do
        local dest="${package_root}/${dep_destinations[$dep_index]}"
        mkdir -p "$(dirname "$dest")" || { rm -rf "$stage_dir"; return 1; }
        if ! ln "${dep_sources[$dep_index]}" "$dest" 2>/dev/null; then
            cp "${dep_sources[$dep_index]}" "$dest" || { rm -rf "$stage_dir"; return 1; }
        fi
    done

    if [ -f "${module_dir}/.env" ]; then
        cp "${module_dir}/.env" "${package_root}/.env"
        log_info "已将 ${module_dir}/.env 打包进部署包"
    fi

    local classes_dir; classes_dir=$(module_resource_dir "$module_dir") || { rm -rf "$stage_dir"; return 1; }
    if [ -d "$classes_dir" ]; then
        mkdir -p "${package_root}/conf"
        find "$classes_dir" -maxdepth 1 -type f \( -name "*.yml" -o -name "*.yaml" -o -name "*.xml" -o -name '*.properties' \) \
            -exec cp {} "${package_root}/conf/" \; 2>/dev/null || true

        if [ -d "${classes_dir}/mapper" ]; then
            cp -R "${classes_dir}/mapper" "${package_root}/mapper"
        fi
    fi

    local resources_dir="$module_dir/$MAIN_SOURCE_PATH/resources"
    if [ -d "$resources_dir" ]; then
        copy_if_exists "${resources_dir}/fonts" "${package_root}/fonts"
        copy_if_exists "${resources_dir}/images" "${package_root}/images"
        copy_if_exists "${resources_dir}/defaultImages" "${package_root}/defaultImages"
    fi

    local pending_package; pending_package=$(mktemp "${artifact_dir}/.package.XXXXXX") || { rm -rf "$stage_dir"; return 1; }
    ACTIVE_PACKAGE_FILE="$pending_package"
    # GNU tar 支持稳定排序和时间戳；BSD tar 保留原格式，由部署端做内容核对。
    local tar_options=()
    if tar --version 2>/dev/null | grep -q 'GNU tar'; then
        tar_options+=(--sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner)
    fi
    if ! COPYFILE_DISABLE=1 tar ${tar_options[@]+"${tar_options[@]}"} -czf "$pending_package" -C "$stage_dir" "$package_name" || ! mv "$pending_package" "$package_file"; then
        rm -f "$pending_package"; rm -rf "$stage_dir"; return 1
    fi
    rm -rf "$stage_dir"
    ACTIVE_STAGE_DIR=""
    ACTIVE_PACKAGE_FILE=""
    if [ -n "$input_signature" ]; then printf '%s\n' "$input_signature" > "$receipt" || return 1; fi
    DEPLOY_PACKAGE_CREATED=$((DEPLOY_PACKAGE_CREATED + 1))
    log_info "已生成部署包: ./${package_file#$PROJECT_ROOT_DIR/}（耗时: $((SECONDS-package_start))s）"
}

# 删除过期的依赖顺序文件（服务数不足或已无部署需求时）
remove_dependency_file() {
    [ -f "$DEP_FILE" ] || return 0
    if rm -f "$DEP_FILE"; then
        log_info "已删除过期的服务依赖顺序文件: $DEP_FILE_IGNORE_ENTRY"
    else
        log_warn "删除过期服务依赖顺序文件失败: $DEP_FILE"
        return 1
    fi
}

# 项目结构指纹只读取声明的模块、构建配置和可部署判定。
structure_fingerprint() {
    local f script_file="$SCRIPT_DIR/$SCRIPT_NAME" modules rel module_dir name
    modules=$(discover_modules) || return 1
    {
        # 服务顺序文件格式版本，调整格式时递增；脚本内容也纳入指纹。
        printf '\n--- order-format: 2; builder: %s ---\n' "$BUILD_SYSTEM"
        if [ -f "$script_file" ]; then
            printf '\n--- algorithm: %s ---\n' "$SCRIPT_NAME"
            cat "$script_file" 2>/dev/null
        fi
        if [ "$BUILD_SYSTEM" = gradle ]; then
            for name in "${GRADLE_CONFIG_NAMES[@]}"; do f="$PROJECT_ROOT_DIR/$name"; [ ! -f "$f" ] || { printf '\n--- %s ---\n' "$name"; cat "$f"; }; done
        elif [ -f "$ROOT_POM" ]; then cat "$ROOT_POM"; fi
        while IFS= read -r rel; do
            [ -n "$rel" ] || continue
            module_dir="$PROJECT_ROOT_DIR/$rel"
            printf '\n--- module: %s ---\n' "$rel"
            if is_deployable_module "$module_dir"; then printf 'deployable\n'; fi
            if [ "$BUILD_SYSTEM" = gradle ]; then
                for name in "${GRADLE_BUILD_NAMES[@]}"; do f="$module_dir/$name"; [ ! -f "$f" ] || cat "$f"; done
            else cat "$module_dir/$POM_NAME"; fi
        done <<< "$modules"
    } | sha256_stream
}

dependency_file_is_current() {
    [ -f "$DEP_FILE" ] || return 1
    local recorded; recorded=$(awk -F ': ' '/^# structure-fingerprint: / { print $2; exit }' "$DEP_FILE")
    [ -n "$recorded" ] || return 1
    [ "$recorded" = "$1" ]
}

# 在子 shell 中加载人工顺序文件，避免污染当前 shell。
# 输出两段文本：先每行一个服务名，遇到标记行后每行一个模块路径。
read_override_arrays() {
    (
        # shellcheck disable=SC1090
        . "$DEP_FILE_OVERRIDE" >/dev/null 2>&1 || exit 1
        printf '%s\n' "${SERVICE_DEPENDENCY_ORDER[@]+"${SERVICE_DEPENDENCY_ORDER[@]}"}"
        printf '%s\n' "$OVERRIDE_PATHS_MARKER"
        printf '%s\n' "${SERVICE_MODULE_PATHS[@]+"${SERVICE_MODULE_PATHS[@]}"}"
    )
}

# 数组是否包含指定元素（bash 3.2 无关联数组，线性查找足够）。
array_contains() {
    local needle=$1
    shift
    local item
    for item in "$@"; do
        [ "$item" = "$needle" ] && return 0
    done
    return 1
}

# 人工覆盖：存在 .service-order.override 时优先采用，用于静态分析
# 无法识别的运行时依赖（HTTP / 网关 / 注册中心调用）。
# 采用前会校验服务名合法性、重复项和模块路径，避免 start.sh --all 运行期才报错。
apply_service_order_override() {
    [ -f "$DEP_FILE_OVERRIDE" ] || return 1
    if ! grep -q 'SERVICE_DEPENDENCY_ORDER' "$DEP_FILE_OVERRIDE"; then
        log_error "人工顺序文件未定义 SERVICE_DEPENDENCY_ORDER: $DEP_FILE_OVERRIDE_ENTRY"
        return 1
    fi
    if ! bash -n "$DEP_FILE_OVERRIDE" 2>/dev/null; then
        log_error "人工顺序文件存在语法错误: $DEP_FILE_OVERRIDE_ENTRY"
        return 1
    fi

    local loaded
    if ! loaded=$(read_override_arrays); then
        log_error "人工顺序文件无法加载（请确认使用 bash 数组语法）: $DEP_FILE_OVERRIDE_ENTRY"
        return 1
    fi

    local override_services=() override_paths=()
    local state=order line
    while IFS= read -r line; do
        if [ "$line" = "$OVERRIDE_PATHS_MARKER" ]; then
            state=paths
            continue
        fi
        [ -n "$line" ] || continue
        if [ "$state" = order ]; then
            override_services+=("$line")
        else
            override_paths+=("$line")
        fi
    done <<< "$loaded"

    if [ ${#override_services[@]} -eq 0 ]; then
        log_error "人工顺序文件的 SERVICE_DEPENDENCY_ORDER 为空: $DEP_FILE_OVERRIDE_ENTRY"
        return 1
    fi

    # 对照实际可部署模块校验服务名；使用未排序版本，避免 POM 存在环时无法校验。
    local known_rows _order known_path known_service _helm
    if ! known_rows=$(collect_deployable_module_rows_unsorted); then
        log_error "无法枚举可部署服务，暂不能校验人工顺序文件: $DEP_FILE_OVERRIDE_ENTRY"
        return 1
    fi
    local known_services=()
    while IFS=$'\t' read -r _order known_path known_service _helm; do
        [ -n "$known_service" ] || continue
        known_services+=("$known_service")
    done <<< "$known_rows"

    local svc
    local checked=()
    for svc in "${override_services[@]}"; do
        if array_contains "$svc" "${checked[@]+"${checked[@]}"}"; then
            log_error "人工顺序文件存在重复服务: $svc ($DEP_FILE_OVERRIDE_ENTRY)"
            return 1
        fi
        checked+=("$svc")
        if ! array_contains "$svc" "${known_services[@]+"${known_services[@]}"}"; then
            log_error "人工顺序文件包含未知服务: ${svc}（不在可部署模块中）: $DEP_FILE_OVERRIDE_ENTRY"
            return 1
        fi
    done

    local known
    for known in "${known_services[@]+"${known_services[@]}"}"; do
        if ! array_contains "$known" "${override_services[@]}"; then
            log_warn "人工顺序文件未包含服务 ${known}，start.sh --all 将不会启动它: $DEP_FILE_OVERRIDE_ENTRY"
        fi
    done

    if [ ${#override_paths[@]} -eq 0 ]; then
        log_warn "人工顺序文件未定义 SERVICE_MODULE_PATHS（仅影响可读性，不影响启停）: $DEP_FILE_OVERRIDE_ENTRY"
    else
        if [ ${#override_paths[@]} -ne ${#override_services[@]} ]; then
            log_warn "人工顺序文件的 SERVICE_MODULE_PATHS 数量(${#override_paths[@]})与服务数量(${#override_services[@]})不一致: $DEP_FILE_OVERRIDE_ENTRY"
        fi
        local p
        for p in "${override_paths[@]}"; do
            [ -d "$PROJECT_ROOT_DIR/$p" ] || log_warn "人工顺序文件的模块路径不存在: $p ($DEP_FILE_OVERRIDE_ENTRY)"
        done
    fi

    ensure_dependency_file_ignored
    local temp_file; temp_file=$(mktemp)
    {
        echo "# 由 $SCRIPT_NAME 依据人工覆盖文件生成，请勿手动编辑此文件"
        echo "# 来源: $DEP_FILE_OVERRIDE_ENTRY"
        cat "$DEP_FILE_OVERRIDE"
    } > "$temp_file"

    # 内容未变化时不重写，避免每次构建都刷新 mtime。
    if [ -f "$DEP_FILE" ] && cmp -s "$temp_file" "$DEP_FILE"; then
        rm -f "$temp_file"
        log_debug "人工服务启动顺序未变化，跳过写入: $DEP_FILE_IGNORE_ENTRY"
        return 0
    fi
    if ! mv "$temp_file" "$DEP_FILE"; then
        rm -f "$temp_file"
        log_error "写入服务依赖顺序文件失败: $DEP_FILE"
        return 1
    fi
    log_info "已采用人工服务启动顺序: $DEP_FILE_OVERRIDE_ENTRY"
}

# 独立生成服务依赖顺序文件（不依赖构建日志，通过扫描全部可部署模块）
# 供 --gen-deps 命令和构建后的结构校验复用
generate_dependency_file() {
    local force="${1:-false}"

    # 人工覆盖优先于自动指纹判断：即使 .service-order.conf 已是“当前结构”，
    # 新增/更新的 override 也必须生效；否则用户只有 --gen-deps(force) 才会采纳。
    if [ -f "$DEP_FILE_OVERRIDE" ]; then
        apply_service_order_override || return 1
        return 0
    fi

    local fingerprint; fingerprint=$(structure_fingerprint) || return 1
    if [ "$force" != "true" ] && dependency_file_is_current "$fingerprint"; then
        log_debug "服务依赖顺序文件与当前项目结构一致，跳过生成: $DEP_FILE_IGNORE_ENTRY"
        return 0
    fi

    local rows
    if ! rows=$(collect_deployable_module_rows); then
        log_error "无法计算服务依赖顺序（可能存在依赖环或 POM 解析失败），保留现有文件"
        return 1
    fi

    write_dependency_file "$rows" "$fingerprint"
}

create_missing_boot_deploy_packages() {
    # 不依赖依赖顺序文件；显式选择模块时只生成所选模块的部署包。
    # 单服务时无 .service-order.conf，此函数仍需能发现服务并打包；
    # 多服务时文件仅用于部署/启动脚本编排顺序，不影响这里打包。
    local service_name
    local module_path
    local selected_rows
    local boot_candidates=0
    DEPLOY_PACKAGE_CREATED=0
    DEPLOY_ASSEMBLY_SKIPPED=0
    selected_rows=$(collect_selected_deployable_module_rows) || return 1
    while IFS=$'\t' read -r _order module_path service_name _helm_key; do
        [ -z "$service_name" ] && continue
        local module_dir="$PROJECT_ROOT_DIR/$module_path"

        if [ "$BUILD_SYSTEM" = maven ] && has_assembly_plugin "$module_dir/$POM_NAME"; then
            DEPLOY_ASSEMBLY_SKIPPED=$((DEPLOY_ASSEMBLY_SKIPPED + 1))
            continue
        fi

        if ! is_deployable_module "$module_dir"; then
            continue
        fi

        boot_candidates=$((boot_candidates + 1))
        local jar_file; jar_file=$(find_boot_jar_for_module "$module_dir" "$service_name") || return 1
        if [ -z "$jar_file" ]; then
            log_error "未找到 $service_name 的可执行 jar，无法生成部署包"
            return 1
        fi

        create_boot_deploy_package "$service_name" "$module_dir" "$jar_file" || return $?
    done <<< "$selected_rows"

    # 没有任何实际产出时给出明确原因，避免“跳过 Maven 后无输出”被误认为卡住或失败。
    if [ "$DEPLOY_PACKAGE_CREATED" -eq 0 ] && [ "$BUILD_EXECUTED" != true ]; then
        if [ "$boot_candidates" -eq 0 ] && [ "$DEPLOY_ASSEMBLY_SKIPPED" -gt 0 ]; then
            log_debug "无需额外生成部署包"
        elif [ "$boot_candidates" -gt 0 ]; then
            log_debug "部署包输入未变化，复用现有产物，无需重新打包"
        else
            log_debug "未发现需要生成部署包的可部署模块，跳过"
        fi
    fi
}
ensure_dependency_file_ignored() {
    local gitignore_file_name=".gitignore"
    local gitignore_file="$PROJECT_ROOT_DIR/$gitignore_file_name"

    if [ ! -f "$gitignore_file" ]; then
        : > "$gitignore_file" || { log_warn "无法创建$gitignore_file_name: $gitignore_file"; return 0; }
        log_info "已创建$gitignore_file_name"
    fi

    local entry
    for entry in "$DEP_FILE_IGNORE_ENTRY" "$DEP_FILE_OVERRIDE_ENTRY"; do
        if grep -qxF "$entry" "$gitignore_file"; then continue; fi
        printf '%s\n' "$entry" >> "$gitignore_file"
        log_info "已在${gitignore_file_name}中添加: $entry"
    done
}

# 生成并写入依赖顺序配置文件；入参是已按依赖顺序排列好的模块行。
write_dependency_file() {
    local rows=$1 fingerprint=$2

    local ordered_services=()
    local module_paths=()
    local _order module_path service_name _helm_key
    # TSV 的 Helm Key 保留供 CI 使用，服务顺序不重复存储。
    while IFS=$'\t' read -r _order module_path service_name _helm_key; do
        [ -n "$service_name" ] || continue
        ordered_services+=("$service_name")
        module_paths+=("$module_path")
    done <<< "$rows"

    if [ ${#ordered_services[@]} -le 1 ]; then
        log_debug "仅 ${#ordered_services[@]} 个可部署服务，无需服务依赖顺序文件"
        remove_dependency_file
        return 0
    fi

    local services="${ordered_services[*]}"
    local module_path_values="${module_paths[*]}"
    ensure_dependency_file_ignored
    log_info "开始生成服务依赖顺序文件..."
    # 写入文件
    {
        echo "# 由${SCRIPT_NAME}在 $(date '+%Y-%m-%d %H:%M:%S') 自动生成,请勿手动编辑此文件"
        echo "# 如需人为调整顺序，创建$DEP_FILE_OVERRIDE_ENTRY"
        echo "readonly SERVICE_DEPENDENCY_ORDER=(\"${services// /\" \"}\")"
        echo "readonly SERVICE_MODULE_PATHS=(\"${module_path_values// /\" \"}\")"
    } > "$DEP_FILE"
    
    log_info "已生成服务依赖顺序文件: ./$DEP_FILE_IGNORE_ENTRY"
    log_debug "服务依赖顺序: $services"
}


# 主函数
main() {
    local script_start_time=$SECONDS scan_end build_end
    log_debug "项目根目录: $PROJECT_ROOT_DIR"

    # 解析参数
    parse_arguments "$@"

    # 设置构建环境
    setup_build_environment
    acquire_build_lock
    ensure_module_registry || return 1
    prepare_shared_build_switch

    # 执行构建
    scan_end=$SECONDS
    if execute_build; then
        build_end=$SECONDS
        analyze_build_output || { local status=$?; log_error "解析构建结果失败（退出码: ${status}）"; return "$status"; }
        # 脚本不触发 Maven 重编译，但部署脚本/资源变化仍需按输入签名更新归档。
        create_missing_boot_deploy_packages || { local status=$?; log_error "生成部署包失败（退出码: ${status}）"; df -h "$PROJECT_ROOT_DIR" "${TMPDIR:-/tmp}" >&2 || true; return "$status"; }
        commit_build_snapshot || { log_error "保存构建成功快照失败"; return 1; }
        commit_shared_build_system || { log_error "保存共用构建目录状态失败"; return 1; }
        log_info "构建耗时: 准备 $((scan_end-script_start_time))s，检测与编译 $((build_end-scan_end))s，归档与快照 $((SECONDS-build_end))s"
        exit 0
    else
        exit $?
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then main "$@"; fi
