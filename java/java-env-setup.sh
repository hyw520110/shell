#!/bin/bash
# Java环境集成自动化安装脚本
# 功能：根据用户选择的环境类型，推荐并自动安装所需的软件
# 使用：./java-env-setup.sh [--dev|--server|--auto]

# 解析密码模板时禁止将实参写入跟踪日志。
set +x
set -e

# 获取脚本所在目录
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

# 共享工具函数

# 下载目录
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"

# ------------------------------------------------------------------
# 仅传递工具路径，避免反复执行用户启动文件。
bootstrap_java_env() {
    if [ -z "${JAVA_HOME:-}" ] && [ -x "$HOME/jdk/current/bin/java" ]; then
        export JAVA_HOME="$HOME/jdk/current"
    fi
    if [ -z "${MAVEN_HOME:-}" ] && [ -x "$HOME/maven/current/bin/mvn" ]; then
        export MAVEN_HOME="$HOME/maven/current"
    fi
    if [ -z "${GRADLE_HOME:-}" ] && [ -x "$HOME/gradle/gradle-current/bin/gradle" ]; then
        export GRADLE_HOME="$HOME/gradle/gradle-current"
    fi
    if [ -z "${MVND_HOME:-}" ] && [ -x "$HOME/mvnd/bin/mvnd" ]; then
        export MVND_HOME="$HOME/mvnd"
    fi
    local p
    for p in "${JAVA_HOME:-}" "${MAVEN_HOME:-}" "${GRADLE_HOME:-}" "${MVND_HOME:-}" "$HOME/.local"; do
        [ -n "$p" ] && [ -d "$p/bin" ] || continue
        case ":$PATH:" in
            *":$p/bin:"*) ;;
            *) PATH="$p/bin:$PATH" ;;
        esac
    done
    export PATH
    hash -r 2>/dev/null || true
}

# 子脚本安装完成或卸载后刷新当前进程环境（新装的 JDK/Maven 等立即对后续子进程可见）
refresh_java_env() {
    bootstrap_java_env
}

bootstrap_java_env

adl_available() {
    type -P adl >/dev/null && adl --help >/dev/null 2>&1
}

# 仅首次引导扫描仓库，多个同名文件时由用户明确指定 PATH。
discover_repo_adl() {
    local root candidate found=""
    root="$(cd "$SCRIPT_DIR/.." && pwd -P)" || return 1
    while IFS= read -r -d '' candidate; do
        [[ -x "$candidate" ]] || continue
        [[ -z "$found" ]] || return 1
        found="$candidate"
    done < <(find "$root" -type d \( -name '.*' -o -name node_modules -o -name target \) -prune -o -type f -name adl -print0)
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

# ADL下载函数 - 优先使用adl工具
download_with_adl() {
    local url="$1"
    local output="$2"
    local filename="$(basename "$output")"
    local output_dir="$(dirname "$output")"

    # 确保输出目录存在
    mkdir -p "$output_dir"

    if adl_available; then
        adl "$url" "$output_dir" "$filename"
    elif command -v curl >/dev/null 2>&1; then
        curl -L --fail -o "$output" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$output" "$url"
    else
        echo "错误: 未找到可用下载工具，请安装 adl、curl 或 wget"
        return 1
    fi
}

# 检查文件完整性（基本大小检查）
check_file_valid() {
    local file="$1"
    local min_size="${2:-1000}"  # default 1KB
    [[ -f "$file" ]] && [[ -s "$file" ]] && [[ $(stat -f%z "$file" 2>/dev/null || stat -c%s "$file" 2>/dev/null) -gt $min_size ]]
}

get_shell_config_file() {
    local shell_name
    shell_name="$(basename "${SHELL:-}")"

    case "$shell_name" in
        zsh)
            if [ -f "$HOME/.zshrc" ]; then
                echo "$HOME/.zshrc"
            elif [ -f "$HOME/.zprofile" ]; then
                echo "$HOME/.zprofile"
            else
                echo "$HOME/.zshrc"
            fi
            ;;
        bash)
            if [ -f "$HOME/.bashrc" ]; then
                echo "$HOME/.bashrc"
            elif [ -f "$HOME/.bash_profile" ]; then
                echo "$HOME/.bash_profile"
            else
                echo "$HOME/.bashrc"
            fi
            ;;
        *)
            echo "$HOME/.zshrc"
            ;;
    esac
}

find_envs_cmd() {
    if command -v envs >/dev/null 2>&1; then
        command -v envs
    elif [ -x "/opt/homebrew/bin/envs" ]; then
        echo "/opt/homebrew/bin/envs"
    elif [ -x "$HOME/.local/bin/envs" ]; then
        echo "$HOME/.local/bin/envs"
    elif [ -x "$SCRIPT_DIR/../os/envs" ]; then
        echo "$SCRIPT_DIR/../os/envs"
    else
        return 1
    fi
}

prepend_common_tool_paths() {
    prepend_existing_path "/opt/homebrew/bin"
    prepend_existing_path "/usr/local/bin"
    prepend_existing_path "$HOME/.local/bin"
    prepend_existing_path "$HOME/bin"
    hash -r 2>/dev/null || true
}

ensure_envs_available() {
    prepend_common_tool_paths

    if command -v envs >/dev/null 2>&1; then
        echo -e "${GREEN}[INFO]  envs 已可用: $(command -v envs)${NC}"
        envs init >/dev/null 2>&1 || true
        return 0
    fi

    local repo_envs="$SCRIPT_DIR/../os/envs"
    if [ ! -x "$repo_envs" ]; then
        echo -e "${YELLOW}[WARN]  未找到 envs，后续环境变量写入将使用内置兜底方式${NC}"
        return 1
    fi

    echo -e "${BLUE}[INFO]  envs 不可用，执行 envs install...${NC}"
    if "$repo_envs" install >/dev/null 2>&1; then
        prepend_common_tool_paths
        if command -v envs >/dev/null 2>&1; then
            echo -e "${GREEN}[INFO]  envs 已安装并可用: $(command -v envs)${NC}"
            envs init >/dev/null 2>&1 || true
            return 0
        fi
    fi

    echo -e "${YELLOW}[WARN]  envs 安装后仍不可用，后续环境变量写入将使用内置兜底方式${NC}"
    return 1
}

ensure_adl_available() {
    prepend_common_tool_paths

    local candidate user_bin="$HOME/.local/bin"
    if ! adl_available; then
        if ! candidate=$(discover_repo_adl); then
            echo -e "${YELLOW}[WARN]  未找到唯一可执行的 adl，请检查 PATH 和执行权限，将回退到 curl/wget${NC}"
            return 1
        fi
        ( export PATH="${candidate%/*}:$PATH"; hash -r; adl_available ) || { echo "[WARN] adl 自检失败" >&2; return 1; }
        # 使用用户目录，不覆盖已有的工具；安装依赖失败也保留本次会话的下载入口。
        if [[ -L "$user_bin/adl" && ! -e "$user_bin/adl" ]]; then
            ln -sfn "$candidate" "$user_bin/adl" || true
        fi
        if mkdir -p "$user_bin" && { [[ "$user_bin/adl" -ef "$candidate" ]] || ln -s "$candidate" "$user_bin/adl" 2>/dev/null; }; then
            prepend_existing_path "$user_bin"
            add_path_entry "$user_bin" >/dev/null 2>&1 || true
        else
            export PATH="${candidate%/*}:$PATH"
            echo -e "${YELLOW}[WARN]  adl 仅在本次安装及其子进程中可用${NC}"
        fi
    fi
    hash -r
    echo -e "${GREEN}[INFO]  下载优先使用 adl: $(command -v adl)${NC}"
    if ! command -v aria2c >/dev/null 2>&1; then
        echo -e "${BLUE}[INFO]  初始化多线程下载依赖: adl --install${NC}"
        adl --install || echo -e "${YELLOW}[WARN]  adl 初始化未完成，请检查软件源和 sudo 权限${NC}"
        prepend_common_tool_paths
    fi
    if ! command -v aria2c >/dev/null 2>&1; then
        echo -e "${YELLOW}[WARN]  未检测到 aria2c，无法保证多线程下载${NC}"
    fi
    return 0
}

ensure_ip_tool_available() {
    prepend_common_tool_paths

    local repo_ip="$SCRIPT_DIR/../os/monitor/ip.sh"
    local user_bin="$HOME/.local/bin"
    local target_link="$user_bin/ip.sh"

    if command -v ip.sh >/dev/null 2>&1; then
        echo -e "${GREEN}[INFO]  ip.sh 已可用: $(command -v ip.sh)${NC}"
        ip.sh >/dev/null 2>&1 || true
        return 0
    fi

    if [ ! -x "$repo_ip" ]; then
        echo -e "${YELLOW}[WARN]  未找到 ip.sh，跳过本机 IP 工具前置检查${NC}"
        return 1
    fi

    if mkdir -p "$user_bin" && ln -s "$repo_ip" "$target_link" 2>/dev/null; then
        prepend_existing_path "$user_bin"
        add_path_entry "$user_bin" >/dev/null 2>&1 || true
    else
        prepend_existing_path "$SCRIPT_DIR/../os/monitor"
        add_path_entry "$SCRIPT_DIR/../os/monitor" >/dev/null 2>&1 || true
    fi

    if command -v ip.sh >/dev/null 2>&1; then
        echo -e "${GREEN}[INFO]  ip.sh 已配置并可用: $(command -v ip.sh)${NC}"
        ip.sh >/dev/null 2>&1 || true
        return 0
    fi

    echo -e "${YELLOW}[WARN]  ip.sh 配置后仍不可用，后续脚本将使用自身 IP 兜底逻辑${NC}"
    return 1
}

prepare_environment_tools() {
    export DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
    mkdir -p "$DOWNLOAD_DIR"
    prepend_common_tool_paths

    echo -e "${BLUE}[INFO]  下载目录: $DOWNLOAD_DIR${NC}"
    ensure_envs_available || true
    ensure_adl_available || true
    ensure_ip_tool_available || true
}

upsert_export_fallback() {
    local key="$1"
    local value="$2"
    local rc_file="$3"
    local tmp

    touch "$rc_file"
    tmp="$(mktemp)"

    awk -v key="$key" -v value="$value" '
        BEGIN { found = 0 }
        $0 ~ "^[[:space:]]*export[[:space:]]+" key "=" {
            if (!found) {
                print "export " key "=\"" value "\""
                found = 1
            }
            next
        }
        { print }
        END {
            if (!found) {
                print ""
                print "export " key "=\"" value "\""
            }
        }
    ' "$rc_file" > "$tmp"
    mv "$tmp" "$rc_file"
}

add_env_var() {
    local key="$1"
    local value="$2"
    local rc_file="${3:-$(get_shell_config_file)}"
    local envs_cmd

    if envs_cmd="$(find_envs_cmd 2>/dev/null)"; then
        if "$envs_cmd" add "${key}=${value}" "$rc_file" >/dev/null; then
            return 0
        fi
        echo -e "${YELLOW}[WARN]  envs 写入失败，改用内置方式: ${key}${NC}"
        upsert_export_fallback "$key" "$value" "$rc_file"
    else
        upsert_export_fallback "$key" "$value" "$rc_file"
    fi
}

add_path_entry() {
    local bin_dir="$1"
    local rc_file="${2:-$(get_shell_config_file)}"
    local envs_cmd

    [ -d "$bin_dir" ] || return 0

    # 去重检查: 如果 bin_dir 已在 PATH 行中，跳过
    if [ -f "$rc_file" ]; then
        local path_line
        path_line=$(grep -E '^[[:space:]]*export[[:space:]]+PATH=' "$rc_file" | head -1 || true)
        if [[ "$path_line" == *"$bin_dir"* ]]; then
            return 0
        fi
    fi

    if envs_cmd="$(find_envs_cmd 2>/dev/null)"; then
        if "$envs_cmd" add "PATH=${bin_dir}" "$rc_file" >/dev/null; then
            return 0
        fi
        echo -e "${YELLOW}[WARN]  envs 写入 PATH 失败，改用内置方式: ${bin_dir}${NC}"
    fi

    local current_value=""
    if [ -f "$rc_file" ]; then
        current_value="$(grep -E '^[[:space:]]*export[[:space:]]+PATH=' "$rc_file" | head -1 | sed 's/^[^=]*=//' | sed 's/^"//; s/"$//; s/^'\''//; s/'\''$//' || true)"
    fi
    if [ -n "$current_value" ]; then
        upsert_export_fallback "PATH" "${bin_dir}:${current_value}" "$rc_file"
    else
        upsert_export_fallback "PATH" "${bin_dir}:\$PATH" "$rc_file"
    fi
}

prepend_existing_path() {
    local bin_dir="$1"

    [ -d "$bin_dir" ] || return 0
    case ":$PATH:" in
        *":$bin_dir:"*) ;;
        *) export PATH="$bin_dir:$PATH" ;;
    esac
}

detect_java_home() {
    if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then
        echo "$JAVA_HOME"
    elif [ -x "$HOME/jdk/current/bin/java" ]; then
        echo "$HOME/jdk/current"
    elif [ -x "$HOME/jdk/jdk-21/bin/java" ]; then
        echo "$HOME/jdk/jdk-21"
    elif [ -x "/opt/jdk/jdk-21/bin/java" ]; then
        echo "/opt/jdk/jdk-21"
    elif [ -x "/opt/jdk/current/bin/java" ]; then
        echo "/opt/jdk/current"
    elif command -v /usr/libexec/java_home >/dev/null 2>&1; then
        /usr/libexec/java_home 2>/dev/null || true
    fi
}

detect_maven_home() {
    if [ -n "${MAVEN_HOME:-}" ] && [ -x "$MAVEN_HOME/bin/mvn" ]; then
        echo "$MAVEN_HOME"
    elif [ -x "$HOME/maven/current/bin/mvn" ]; then
        echo "$HOME/maven/current"
    elif [ -x "$HOME/.maven/current/bin/mvn" ]; then
        echo "$HOME/.maven/current"
    elif [ -x "/opt/maven/current/bin/mvn" ]; then
        echo "/opt/maven/current"
    fi
}

detect_gradle_home() {
    if [ -n "${GRADLE_HOME:-}" ] && [ -x "$GRADLE_HOME/bin/gradle" ]; then
        echo "$GRADLE_HOME"
    elif [ -x "$HOME/gradle/gradle-current/bin/gradle" ]; then
        echo "$HOME/gradle/gradle-current"
    elif [ -x "$HOME/gradle/current/bin/gradle" ]; then
        echo "$HOME/gradle/current"
    elif [ -x "$HOME/.gradle/gradle-current/bin/gradle" ]; then
        echo "$HOME/.gradle/gradle-current"
    elif [ -x "$HOME/.gradle/current/bin/gradle" ]; then
        echo "$HOME/.gradle/current"
    fi
}

detect_mvnd_home() {
    if [ -n "${MVND_HOME:-}" ] && [ -x "$MVND_HOME/bin/mvnd" ]; then
        echo "$MVND_HOME"
    elif [ -x "$HOME/mvnd/bin/mvnd" ]; then
        echo "$HOME/mvnd"
    elif [ -x "$HOME/mvnd/current/bin/mvnd" ]; then
        echo "$HOME/mvnd/current"
    elif [ -x "$HOME/.mvnd/bin/mvnd" ]; then
        echo "$HOME/.mvnd"
    elif [ -x "$HOME/.mvnd/current/bin/mvnd" ]; then
        echo "$HOME/.mvnd/current"
    elif [ -x "/opt/mvnd/current/bin/mvnd" ]; then
        echo "/opt/mvnd/current"
    fi
}

detect_arthas_home() {
    if [ -n "${ARTHAS_HOME:-}" ] && { [ -f "$ARTHAS_HOME/arthas-boot.jar" ] || [ -x "$ARTHAS_HOME/as.sh" ]; }; then
        echo "$ARTHAS_HOME"
    elif [ -f "$HOME/arthas/arthas-boot.jar" ] || [ -x "$HOME/arthas/as.sh" ]; then
        echo "$HOME/arthas"
    elif [ -f "$HOME/.arthas/arthas-boot.jar" ] || [ -x "$HOME/.arthas/as.sh" ]; then
        echo "$HOME/.arthas"
    fi
}

detect_mysql_home() {
    if [ -n "${MYSQL_HOME:-}" ] && [ -x "$MYSQL_HOME/bin/mysql" ]; then
        echo "$MYSQL_HOME"
    elif [ -x "$HOME/mysql/bin/mysql" ]; then
        echo "$HOME/mysql"
    elif [ -x "/opt/mysql/bin/mysql" ]; then
        echo "/opt/mysql"
    fi
}

detect_redis_home() {
    if [ -n "${REDIS_HOME:-}" ] && [ -x "$REDIS_HOME/bin/redis-server" ]; then
        echo "$REDIS_HOME"
    elif [ -x "$HOME/redis/bin/redis-server" ]; then
        echo "$HOME/redis"
    elif [ -x "/opt/redis/bin/redis-server" ]; then
        echo "/opt/redis"
    fi
}

detect_rocketmq_home() {
    if [ -n "${ROCKETMQ_HOME:-}" ] && [ -x "$ROCKETMQ_HOME/bin/mqadmin" ]; then
        echo "$ROCKETMQ_HOME"
    elif [ -x "$HOME/rocketmq/bin/mqadmin" ]; then
        echo "$HOME/rocketmq"
    elif [ -x "/opt/rocketmq/bin/mqadmin" ]; then
        echo "/opt/rocketmq"
    fi
}

configure_ssh_paths() (
    local rc="$HOME/.bashrc" tmp backup
    [[ "${SHELL:-}" == */bash && "$(uname -s)" == Linux ]] || return 0
    [[ -f "$rc" && -O "$rc" && ! -L "$rc" ]] || return 0
    umask 077
    tmp=$(mktemp "$rc.java.XXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    {
        echo '# >>> java-env-setup:ssh >>>'
        echo 'if [ -n "${SSH_CONNECTION:-}" ] && [ -n "${BASH_VERSION:-}" ]; then'
        declare -f bootstrap_java_env
        echo 'bootstrap_java_env'
        echo 'unset -f bootstrap_java_env'
        echo 'fi'
        echo '# <<< java-env-setup:ssh <<<'
        awk '/^# >>> java-env-setup:ssh >>>$/{if (block || seen++) exit 2; block=1;next}
             /^# <<< java-env-setup:ssh <<<$/{if (!block) exit 2; block=0;next}
             !block{print} END{if(block)exit 2}' "$rc"
    } > "$tmp" || return 1
    bash -n "$tmp" || return 1
    cmp -s "$rc" "$tmp" && return 0
    backup=$(mktemp "$rc.before-java.XXXXXX") || return 1
    cat "$rc" > "$backup" || return 1
    echo "SSH 环境备份：$backup"
    mv "$tmp" "$rc"
)

configure_java_tool_envs() {
    local rc_file="${1:-$(get_shell_config_file)}"
    local java_home maven_home gradle_home mvnd_home arthas_home
    local mysql_home redis_home rocketmq_home

    java_home="$(detect_java_home)"
    maven_home="$(detect_maven_home)"
    gradle_home="$(detect_gradle_home)"
    mvnd_home="$(detect_mvnd_home)"
    arthas_home="$(detect_arthas_home)"
    mysql_home="$(detect_mysql_home)"
    redis_home="$(detect_redis_home)"
    rocketmq_home="$(detect_rocketmq_home)"

    # envs 可用时 add_env_var 会自动把 $XXX_HOME/bin 加入 PATH (变量引用形式)
    # envs 不可用时需要手动 add_path_entry (展开形式)
    # 两种方式互斥，避免同一目录以两种形式重复出现在 PATH 中
    local has_envs=false
    find_envs_cmd >/dev/null 2>&1 && has_envs=true

    # 统一的 HOME + PATH 配置函数
    # 参数: env_key, home_path, path_subdir (bin 或空)
    configure_tool_env() {
        local env_key="$1"
        local home_path="$2"
        local path_subdir="${3:-bin}"

        export "$env_key"="$home_path"
        add_env_var "$env_key" "$home_path" "$rc_file"

        local bin_dir
        if [ -n "$path_subdir" ]; then
            bin_dir="$home_path/$path_subdir"
        else
            bin_dir="$home_path"
        fi

        # envs 不可用时手动把展开路径加入 PATH
        # envs 可用时 add_env_var 已自动加入变量引用形式 ($XXX_HOME/bin)
        $has_envs || add_path_entry "$bin_dir" "$rc_file"

        # 当前 session 立即生效
        prepend_existing_path "$bin_dir"
    }

    [ -n "$java_home" ]    && configure_tool_env "JAVA_HOME"    "$java_home"    "bin"
    [ -n "$maven_home" ]   && configure_tool_env "MAVEN_HOME"   "$maven_home"   "bin"
    [ -n "$gradle_home" ]  && {
        configure_tool_env "GRADLE_HOME" "$gradle_home" "bin"
        export GRADLE_USER_HOME="${GRADLE_USER_HOME:-$HOME/.gradle}"
        add_env_var "GRADLE_USER_HOME" "$GRADLE_USER_HOME" "$rc_file"
    }
    [ -n "$mvnd_home" ]    && configure_tool_env "MVND_HOME"    "$mvnd_home"    "bin"
    [ -n "$arthas_home" ]  && configure_tool_env "ARTHAS_HOME"  "$arthas_home"  ""
    [ -n "$mysql_home" ]   && configure_tool_env "MYSQL_HOME"   "$mysql_home"   "bin"
    [ -n "$redis_home" ]   && configure_tool_env "REDIS_HOME"   "$redis_home"   "bin"
    [ -n "$rocketmq_home" ] && configure_tool_env "ROCKETMQ_HOME" "$rocketmq_home" "bin"

    if $has_envs; then
        local envs_cmd
        envs_cmd="$(find_envs_cmd 2>/dev/null)"
        "$envs_cmd" dedup "$rc_file" >/dev/null || true
    fi

    # 重新排序: 确保所有 *_HOME 变量定义在 PATH 行之前
    # 否则 PATH 中的 $XXX_HOME/bin 引用会展开为空
    reorder_env_vars_before_path "$rc_file"

    hash -r 2>/dev/null || true
}

# 重新排序 rc 文件: 把 export XXX_HOME= 行移到 export PATH= 之前
reorder_env_vars_before_path() {
    local rc_file="$1"
    [ -f "$rc_file" ] || return 0

    local tmp
    tmp=$(mktemp)

    awk '
        /^export[[:space:]]+PATH=/ {
            path_lines[count++] = $0
            next
        }
        /^export[[:space:]]+[A-Z_]+_HOME=/ {
            home_lines[hcount++] = $0
            next
        }
        /^export[[:space:]]+GRADLE_USER_HOME=/ {
            home_lines[hcount++] = $0
            next
        }
        { other_lines[ocount++] = $0 }
        END {
            # 先输出其他行（保持原序）
            for (i = 0; i < ocount; i++) print other_lines[i]
            # 再输出 HOME 变量定义
            for (i = 0; i < hcount; i++) print home_lines[i]
            # 最后输出 PATH 行
            for (i = 0; i < count; i++) print path_lines[i]
        }
    ' "$rc_file" > "$tmp" && mv "$tmp" "$rc_file"
}

# 自动特权提升
require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "需要root权限，正在提权..."
        exec sudo "$0" "$@"
    fi
}

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
GRAY='\033[0;90m'
BOLD='\033[1m'
REVERSE='\033[7m'
NC='\033[0m'

# 全局变量
ENV_TYPE=""
AUTO_INSTALL=false
UNINSTALL_MODE=false
UNINSTALL_ALL=false
INSTALL_PARENT_DIR="$HOME"
APPS_LIST=""
JDK_VERSION_ARG=""
AUTO_START=false
NACOS_CLUSTER=false
SELECTED_APPS=()
INSTALLED_APPS=()
APP_MENU_OPTIONS=()
APP_MENU_INSTALLED=()
APP_MENU_PRESELECTED=""

INSTALL_RECORD_FILE="$HOME/.java_env_record"

# 获取缓存的版本信息
get_cached_version() {
    local app_name="$1"
    if [ -f "$INSTALL_RECORD_FILE" ]; then
        grep "^${app_name}:" "$INSTALL_RECORD_FILE" | cut -d':' -f2- | head -1
    fi
}

# 更新缓存的版本信息
update_cached_version() {
    local app_name="$1"
    local version="$2"
    touch "$INSTALL_RECORD_FILE"
    local tmp_file="${INSTALL_RECORD_FILE}.tmp"
    grep -v "^${app_name}:" "$INSTALL_RECORD_FILE" > "$tmp_file" || true
    if [ -n "$version" ]; then
        echo "${app_name}:${version}" >> "$tmp_file"
    fi
    mv "$tmp_file" "$INSTALL_RECORD_FILE"
}

# 定义Java开发环境推荐软件（按优先级排序：必需 → 推荐 → 可选）
DEV_APPS=(
    "JDK:jdk/jdk.sh:Java开发工具包:必需"
    "Git:../git/setup_git.sh:Git版本控制:必需"
    "Maven:build-tools/maven/maven.sh:Maven构建工具:推荐"
    "Gradle:build-tools/gradle/gradle.sh:Gradle构建工具:可选"
    "Arthas:arthas/arthas.sh:Java诊断工具:推荐"
    "mvnd:build-tools/mvnd/mvnd.sh:mvnd守护进程:可选"
)

# 定义IDE软件（仅在开发环境且有图形桌面时推荐）
IDE_APPS=(
    "IntelliJ IDEA:../ide/intellij-idea.sh:Java集成开发环境:可选"
    "Eclipse:../ide/eclipse.sh:Java集成开发环境:可选"
    "VS Code:../ide/vscode.sh:通用代码编辑器:可选"
    "Cursor:../ai/cursor/cursor.sh:AI增强型编辑器:可选"
    "Trae:../ai/trae/trae.sh:字节跳动AI IDE:可选"
    "Devin Desktop:../ai/devin/devin.sh:AI IDE（原 Windsurf，支持 macOS/Linux/Windows）:可选"
)

# 定义Java服务器环境推荐软件（按优先级排序：必需 → 推荐 → 可选）
SERVER_APPS=(
    "JDK:jdk/jdk.sh:Java运行环境:必需"
    "Maven:build-tools/maven/maven.sh:Maven构建工具:推荐"
    "Arthas:arthas/arthas.sh:Java诊断工具:推荐"
    "MySQL:../database/mysql/bin/install.sh:关系型数据库:推荐"
    "Nacos:nacos/nacos.sh:配置中心和服务发现:推荐"
    "Sentinel:sentinel-dashboard/sentinel.sh:流量控制:推荐"
    "Seata:seata/bin/seata.sh:分布式事务:推荐"
    "RocketMQ:../mq/rocketmq/bin/install.sh:消息队列:推荐"
    "Redis:../database/redis/bin/install.sh:缓存数据库:推荐"
    "Prometheus:../monitor/prometheus/bin/install.sh:监控告警:推荐"
    "Grafana:../monitor/grafana/install.sh:监控可视化:推荐"
    "Nginx:../web-server/nginx/bin/install.sh:Web服务器/反向代理:推荐"
    "MinIO:../middleware/minio/bin/minio.sh:S3兼容对象存储:推荐"
    "ELK:../middleware/elk/bin/elk.sh:日志收集分析平台:推荐"
    "Kafka:../mq/kafka/kafka.sh:分布式事件流平台:推荐"
    "XXL-Job:xxl-job/xxl-job.sh:分布式任务调度:推荐"
    "Nexus:nexus/bin/nexus.sh:私有Maven/NPM仓库:推荐"
    "SonarQube:../sonarqube/bin/sonarqube.sh:代码质量管控:推荐"
    "Dubbo Admin:dubbo-admin/dubbo-admin.sh:服务治理:推荐"
    "SkyWalking:../apm/skywalking/bin/install.sh:链路追踪:可选"
    "Jenkins:../cicd/jenkins/jenkins.sh:持续集成/CI:推荐"
    "Spug:../cicd/spug/bin/spug.sh:自动化发布/运维平台:可选"
    "ZooKeeper:zookeeper/zookeeper.sh:分布式协调服务:可选"
    "ActiveMQ:../mq/activemq/bin/install.sh:传统消息队列:可选"
    "MongoDB:../database/mongodb/install.sh:文档数据库:可选"
    "PostgreSQL:../database/postgresql/install.sh:企业级关系型数据库:可选"
    "Dependency Track:../dependency-track/bin/startup.sh:依赖安全分析:可选"
)

# 显示帮助信息
show_help() {
    echo -e "${YELLOW}用法:${NC}"
    echo "    $0 [选项]"
    echo ""
    echo -e "${YELLOW}选项:${NC}"
    echo "    --dev          安装Java开发环境"
    echo "    --status           只读检查安装和运行状态，可与 --check 联用；服务未启动、部分启动或状态不明时返回失败"
    echo "    --check        只读检测安装和启动状态，不下载、不写配置、不启停服务"
    echo '    --reset-pwd [模板]  指定 --apps Redis 或 Nacos（MySQL 业务账号）；默认随机 8 位'
    echo '    --reset-pwd -       隐藏输入或从标准输入读取；首尾 * 随机补位，模板请加单引号'
    echo '    JAVA_WEAK_PWD_FILE  本地弱口令词典，默认 ~/.local/share/java-env/weak-passwords.txt，缺失时仅用规则'
    echo '    --dry-run           预演改密，不写配置；--yes 确认账号独占及改密'
    echo "    示例：bash java/java-env-setup.sh --dev-server --check"
    echo "          bash java/java-env-setup.sh --check --apps MySQL,Redis,Nacos"
    echo "    --dev-server   JDK、Arthas、MySQL、Redis、Nacos、Jenkins；Maven 和 Seata 按需指定"
    echo "    --verify [--host 主机]  业务验证，默认 MySQL、Redis、Nacos；不安装或修改配置"
    echo "    开发服务器 Jenkins 仅监听本机，默认 8081，可用 JENKINS_HTTP_PORT 调整。"
    echo "    用户级服务随登录启动；无人登录时请检查 loginctl show-user \$USER -p Linger。"
    echo "    --remote tailscale | --frontend | --containers | --maintenance  专项巡检"
    echo "    --install-extras  仅安装显式选择的远程、前端或容器组件，不自动登录 VPN"
    echo "    --server       安装Java服务器环境"
    echo "    --auto         自动安装模式（跳过确认）"
    echo "    --apps LIST    指定要安装的软件列表（逗号分隔），例如: --apps \"JDK,Maven,MySQL\""
    echo "    --jdk-version VERSION  指定JDK版本号，跳过交互询问，例如: --jdk-version 21"
    echo "    --env KEY=VALUE  传递环境变量给安装脚本，可多次使用，例如: --env MYSQL_HOST=127.0.0.1"
    echo "    --auto-start   安装完成后自动启动服务（例如 Nacos）"
    echo "    --nacos-cluster 配置 Nacos 为集群模式（默认单机）"
    echo "    --redis-bind 地址        Redis 附加监听已受网段规则保护的本机地址"
    echo "    --apt-cache 目录        使用与本地 APT 索引校验一致的离线 Redis 包"
    echo "    --restore-from 目录     恢复指定 Redis 或 Nacos 卸载备份（仅单组件）"
    echo "    --package 文件          Nacos 重装时使用的同版本本机 tar.gz"
    echo "    --reinstall             单独重装已停止的 Nacos，保留原配置与数据，须配合 --apps Nacos --package"
    echo "    --dry-run               仅预演指定组件卸载，不停止进程或改文件"
    echo "    --uninstall    卸载模式（需配合 --apps 指定软件，或 --uninstall-all）"
    echo "    --uninstall-all  批量卸载所有已安装软件（自动检测，非交互式）"
    echo "    --install-parent DIR  安装父目录，默认: $HOME"
    echo "    --download-dir DIR    下载目录，默认: $HOME/Downloads"
    echo "    --help, -h     显示此帮助信息"
    echo ""
    echo -e "${YELLOW}示例:${NC}"
    echo "    $0 --dev              # 交互式安装开发环境"
    echo "    $0 --server --auto    # 自动安装服务器环境"
    echo "    $0 --server --auto --install-parent /opt"
    echo "    $0 --apps \"Nacos\" --env MYSQL_HOST=192.168.1.10 # 密码请交互输入"
    echo "    $0 --apps \"JDK,Maven,MySQL\" --jdk-version 17 # 批量非交互安装指定软件"
    echo "    $0 --uninstall --apps \"JDK,Maven,MySQL\"    # 批量卸载指定软件"
    echo "    $0 --uninstall-all                          # 批量卸载所有已安装软件"
    echo ""
    echo -e "${YELLOW}说明:${NC}"
    echo "    - 开发环境包含：JDK、Maven、Gradle、Git、Arthas等"
    echo "    - 服务器环境包含：JDK、Maven、Arthas、ZooKeeper、Nacos等"
    echo "    - 默认情况下会列出推荐软件，用户可以选择取消部分软件"
    echo "    - 使用 --auto 参数可以跳过确认，自动安装所有推荐软件"
    echo "    - 使用 --apps 参数时，可以跳过环境选择并精准安装指定的组件"
    echo ""
}

# 解析命令行参数
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --remote)
                [[ ${2:-} == tailscale ]] || { echo "请使用 --remote tailscale" >&2; return 2; }
                extra_flags+=(--remote tailscale); shift 2 ;;
            --frontend|--containers|--maintenance)
                extra_flags+=("$1"); shift ;;
            --install-extras) extra_install=true; shift ;;
            --verify) verify=true; CHECK_ONLY=true; shift ;;
            --host)
                [[ $# -ge 2 && "$2" != -* && -n "$2" ]] || return 2
                verify_host=$2; shift 2 ;;
            --status|--require-running) CHECK_ONLY=true; REQUIRE_RUNNING=true; shift ;;
            --reset-pwd|--reset-pwd=*)
                [[ "$reset_pwd" == false ]] || return 2
                reset_pwd=true
                if [[ "$1" == --reset-pwd=* ]]; then
                    pwd_pattern=${1#*=}
                elif [[ $# -gt 1 && "$2" != --* ]]; then
                    pwd_pattern=$2
                    shift
                fi
                shift ;;
            --yes) pwd_yes=true; shift ;;
            --check)
                audit_pwd=true
                CHECK_ONLY=true
                shift
                ;;
            --dev-server)
                DEV_SERVER_PROFILE=true
                ENV_TYPE="server"

                shift
                ;;
            --dev)
                ENV_TYPE="dev"
                shift
                ;;
            --server)
                ENV_TYPE="server"
                shift
                ;;
            --auto)
                AUTO_INSTALL=true
                shift
                ;;
            --apps)
                [ -n "${2:-}" ] || { echo "--apps 需要组件列表" >&2; exit 2; }
                APPS_LIST="$2"
                shift 2
                ;;
            --jdk-version)
                JDK_VERSION_ARG="$2"
                shift 2
                ;;
            --env|-e)
                export "$2"
                shift 2
                ;;
            --auto-start)
                AUTO_START=true
                shift
                ;;
            --nacos-cluster)
                NACOS_CLUSTER=true
                shift
                ;;
            --redis-bind|--apt-cache|--restore-from|--package)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "$1 需要指定参数" >&2; return 2; }
                case "$1" in
                    --redis-bind) REDIS_DEV_BIND=$2 ;;
                    --apt-cache) REDIS_DEV_CACHE=$2 ;;
                    --restore-from) DEV_BACKUP=$2 ;;
                    --package) DEV_PACKAGE=$2 ;;
                esac
                shift 2
                ;;
            --reinstall) REINSTALL_ONE=true; shift ;;
            --dry-run) UNINSTALL_PREVIEW=true; shift ;;
            --uninstall)
                UNINSTALL_MODE=true
                shift
                ;;
            --uninstall-all)
                UNINSTALL_MODE=true
                UNINSTALL_ALL=true
                AUTO_INSTALL=true
                shift
                ;;
            --install-parent|--base-dir)
                INSTALL_PARENT_DIR="${2/#\~/$HOME}"
                shift 2
                ;;
            --download-dir)
                DOWNLOAD_DIR="${2/#\~/$HOME}"
                shift 2
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                echo -e "${RED}未知参数: $1${NC}"
                show_help
                exit 1
                ;;
        esac
    done
}

get_install_child_name() {
    case "$1" in
        "JDK") echo "jdk" ;;
        "Maven") echo "maven" ;;
        "Gradle") echo "gradle" ;;
        "Arthas") echo "arthas" ;;
        "mvnd") echo "mvnd" ;;
        "Nacos") echo "nacos" ;;
        "Redis") echo "redis" ;;
        "MySQL") echo "mysql" ;;
        "RocketMQ") echo "rocketmq" ;;
        "Prometheus") echo "prometheus" ;;
        "Grafana") echo "grafana" ;;
        "Nginx") echo "nginx" ;;
        "MinIO") echo "minio" ;;
        "Sentinel") echo "sentinel" ;;
        "Seata") echo "seata" ;;
        "XXL-Job") echo "xxl-job" ;;
        "ZooKeeper") echo "zookeeper" ;;
        "ActiveMQ") echo "activemq" ;;
        "Nexus") echo "nexus" ;;
        "Kafka") echo "kafka" ;;
        "SonarQube") echo "sonarqube" ;;
        "Dubbo Admin") echo "dubbo-admin" ;;
        "Dependency Track") echo "dependency-track" ;;
        "ELK") echo "elk" ;;
        "Git") echo "git" ;;
        "IntelliJ IDEA") echo "idea" ;;
        "Eclipse") echo "eclipse" ;;
        "VS Code") echo "vscode" ;;
        "Cursor") echo "cursor" ;;
        "Trae") echo "trae" ;;
        "Devin Desktop") echo "devin" ;;
        "SkyWalking") echo "skywalking" ;;
        "Jenkins") echo "jenkins" ;;
        "Spug") echo "spug" ;;
        "MongoDB") echo "mongodb" ;;
        "PostgreSQL") echo "postgresql" ;;
        *) echo "" ;;
    esac
}

normalize_install_dir() {
    local base_dir="${1/#\~/$HOME}"
    local child="$2"

    [ -n "$child" ] || return 1
    [ -n "$base_dir" ] || base_dir="$HOME"

    base_dir="${base_dir%/}"
    if [ "$(basename "$base_dir")" = "$child" ]; then
        echo "$base_dir"
    else
        echo "$base_dir/$child"
    fi
}

# 获取软件版本号（从数组中获取脚本路径并调用）
# 参数：软件名称、脚本路径
# 返回：如果已安装则输出版本号，未安装则输出空字符串
get_software_version() {
    local name="$1"
    local script="$2"
    local version=""
    local install_child=""
    local app_install_dir=""

    local probe_path="$SCRIPT_DIR/$script" probe_text
    install_child="$(get_install_child_name "$name")"
    if [ -n "$install_child" ]; then app_install_dir="$(normalize_install_dir "$INSTALL_PARENT_DIR" "$install_child")"; fi
    if [ -f "$probe_path" ] && grep -Fq 'if [ "${1:-}" = --check ]; then' "$probe_path"; then
        if probe_text=$(LC_ALL=C bash "$probe_path" --check "$app_install_dir"); then
            printf '%s\n' "${probe_text#*：}"
        elif [[ "$?" = 3 || "$?" = 4 ]]; then
            printf '%s\n' "$probe_text"
        fi
        return 0
    fi
    local cached_version=""
    case $name in
        "JDK")
            if command -v java &>/dev/null; then
                # 捕获java -version的输出，但过滤掉macOS的错误信息
                version=$(java -version 2>&1 | head -1)
                # 如果是macOS的错误信息，说明没有真正安装
                if echo "$version" | grep -q "Unable to locate a Java Runtime\|操作无法完成"; then
                    version=""
                fi
            fi
            ;;
        "Gradle")
            if command -v gradle &>/dev/null; then
                version=$(gradle --version 2>&1 | grep "Gradle" | head -1)
            elif [ -d "$HOME/gradle/gradle-current" ] && [ -f "$HOME/gradle/gradle-current/bin/gradle" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "$HOME/gradle/current" ] && [ -f "$HOME/gradle/current/bin/gradle" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "$HOME/.gradle/gradle-current" ] && [ -f "$HOME/.gradle/gradle-current/bin/gradle" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "$HOME/.gradle/current" ] && [ -f "$HOME/.gradle/current/bin/gradle" ]; then
                version="已安装 (未加载到 PATH)"
            fi
            ;;
        "Git")
            if command -v git &>/dev/null; then
                version=$(git --version)
            fi
            ;;
        "Arthas")
            if [ -f "$HOME/arthas/arthas-boot.jar" ] || [ -f "$HOME/.arthas/lib/arthas-boot.jar" ] || command -v as.sh &>/dev/null; then
                version="已安装"
            elif [ -d "$HOME/arthas" ]; then
                version="已安装 (未配置启动脚本)"
            elif [ -d "$HOME/.arthas" ]; then
                version="已安装 (未配置启动脚本)"
            fi
            ;;
        "aria2")
            if command -v aria2c &>/dev/null; then
                version=$(aria2c --version | head -n 1)
            fi
            ;;
        "ZooKeeper")
            if command -v zkServer &>/dev/null; then
                version=$(zkServer --version 2>&1 | head -1)
            elif pgrep -f "zookeeper" >/dev/null 2>&1; then
                version="运行中"
            fi
            ;;
        "Nacos")
            if pgrep -f "nacos" >/dev/null 2>&1; then
                version="运行中"
            fi
            ;;
        "MySQL")
            if command -v mysql &>/dev/null; then
                version=$(mysql --version 2>&1 | head -1)
            elif command -v mysqld &>/dev/null; then
                version=$(mysqld --version 2>&1 | head -1)
            elif [ -x "$HOME/mysql/bin/mysql" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -x "/opt/mysql/bin/mysql" ]; then
                version="已安装 (未加载到 PATH)"
            elif ls /opt/homebrew/opt/mysql*/bin/mysql >/dev/null 2>&1; then
                version="已安装 (Homebrew)"
            elif pgrep -f "mysqld" >/dev/null 2>&1; then
                version="运行中"
            fi
            ;;
        "Redis")
            if command -v redis-server &>/dev/null; then
                version=$(redis-server --version 2>&1 | head -1)
            elif { [ -n "$app_install_dir" ] && [ -x "$app_install_dir/bin/redis-server" ]; } ||
                 pgrep -f "redis-server" >/dev/null 2>&1; then
                version="已安装"
            fi
            ;;
        "Sentinel")
            if pgrep -f "sentinel" >/dev/null 2>&1; then
                version="运行中"
            elif [ -n "$app_install_dir" ] && find "$app_install_dir" -maxdepth 2 -type f -name "sentinel-dashboard*.jar" 2>/dev/null | grep -q .; then
                version="已安装"
            elif [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ]; then
                version="已安装"
            fi
            ;;
        "Seata")
            if pgrep -f "seata" >/dev/null 2>&1; then
                version="运行中"
            fi
            ;;
        "Maven")
            if command -v mvn &>/dev/null; then
                version=$(mvn --version 2>&1 | head -1)
            elif [ -n "${MAVEN_HOME:-}" ] && [ -f "$MAVEN_HOME/bin/mvn" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "$HOME/maven/current" ] && [ -f "$HOME/maven/current/bin/mvn" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "/opt/maven/current" ] && [ -f "/opt/maven/current/bin/mvn" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "$HOME/.maven/current" ] && [ -f "$HOME/.maven/current/bin/mvn" ]; then
                version="已安装 (未加载到 PATH)"
            fi
            ;;
        "mvnd")
            if command -v mvnd &>/dev/null; then
                version=$(mvnd --version 2>&1 | grep "mvnd" | head -1)
            elif [ -n "${MVND_HOME:-}" ] && [ -f "$MVND_HOME/bin/mvnd" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "$HOME/mvnd/current" ] && [ -f "$HOME/mvnd/current/bin/mvnd" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -f "$HOME/mvnd/bin/mvnd" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "/opt/mvnd/current" ] && [ -f "/opt/mvnd/current/bin/mvnd" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -d "$HOME/.mvnd/current" ] && [ -f "$HOME/.mvnd/current/bin/mvnd" ]; then
                version="已安装 (未加载到 PATH)"
            elif [ -f "$HOME/.mvnd/bin/mvnd" ]; then
                version="已安装 (未加载到 PATH)"
            fi
            ;;
        "IntelliJ IDEA")
            if command -v idea &>/dev/null || [ -d "/Applications/IntelliJ IDEA.app" ] || [ -d "/Applications/IntelliJ IDEA CE.app" ] || [ -d "$HOME/.local/share/JetBrains/Toolbox/apps/IDEA" ]; then
                version="已安装"
            fi
            ;;
        "Eclipse")
            if command -v eclipse &>/dev/null || [ -d "/Applications/Eclipse.app" ]; then
                version="已安装"
            fi
            ;;
        "VS Code")
            if command -v code &>/dev/null || [ -d "/Applications/Visual Studio Code.app" ]; then
                version="已安装"
            fi
            ;;
        "Cursor")
            if command -v cursor &>/dev/null || [ -d "/Applications/Cursor.app" ]; then
                version="已安装"
            fi
            ;;
        "Trae")
            if [ -d "/Applications/Trae.app" ] || [ -d "/Applications/TRAE SOLO CN.app" ] || ls -d /Applications/*Trae*.app &>/dev/null || ls -d /Applications/*trae*.app &>/dev/null; then
                version="已安装"
            fi
            ;;
        "Devin Desktop")
            # Devin Desktop 为 Windsurf 更名后的名称；兼容新旧应用名与 Linux 命令
            if command -v devin-desktop >/dev/null 2>&1 || \
               [ -d "/Applications/Devin.app" ] || \
               [ -d "/Applications/Devin Desktop.app" ] || \
               [ -d "/Applications/Windsurf.app" ]; then
                version="已安装"
            fi
            ;;
        "Nexus")
            if [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ] || command -v nexus &>/dev/null; then
                version="已安装"
            fi
            ;;
        "SonarQube")
            if [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ] || command -v sonar &>/dev/null; then
                version="已安装"
            fi
            ;;
        "Dependency Track")
            if [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ]; then
                version="已安装"
            fi
            ;;
        "Nginx")
            if command -v nginx &>/dev/null ||
               { [ -n "$app_install_dir" ] && { [ -x "$app_install_dir/sbin/nginx" ] || [ -x "$app_install_dir/bin/nginx" ] || [ -d "$app_install_dir/conf" ]; }; } ||
               [ -d "/usr/local/nginx" ]; then
                version="已安装"
            fi
            ;;
        "MinIO")
            if command -v minio &>/dev/null ||
               { [ -n "$app_install_dir" ] && { [ -x "$app_install_dir/minio" ] || [ -x "$app_install_dir/bin/minio" ]; }; } ||
               [ -f "/usr/local/bin/minio" ]; then
                version="已安装"
            fi
            ;;
        "Prometheus")
            if command -v prometheus &>/dev/null ||
               { [ -n "$app_install_dir" ] && { [ -x "$app_install_dir/bin/prometheus" ] || [ -f "$app_install_dir/conf/prometheus.yml" ]; }; } ||
               pgrep -f "prometheus.*--config.file" >/dev/null 2>&1; then
                version="已安装"
            fi
            ;;
        "Grafana")
            if command -v grafana-server &>/dev/null ||
               { [ -n "$app_install_dir" ] && { [ -x "$app_install_dir/bin/grafana-server" ] || [ -f "$app_install_dir/conf/defaults.ini" ]; }; } ||
               pgrep -f "grafana-server" >/dev/null 2>&1; then
                version="已安装"
            fi
            ;;
        "ELK")
            if [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ] || [ -d "/opt/elasticsearch" ] || [ -d "/opt/logstash" ] || [ -d "/opt/kibana" ]; then
                version="已安装"
            fi
            ;;
        "Kafka")
            if [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ] || command -v kafka-server-start &>/dev/null; then
                version="已安装"
            fi
            ;;
        "RocketMQ")
            if pgrep -f "rocketmq|mqbroker|mqnamesrv" >/dev/null 2>&1 ||
               { [ -n "$app_install_dir" ] && { [ -x "$app_install_dir/bin/mqbroker" ] || [ -x "$app_install_dir/bin/mqnamesrv" ] || [ -d "$app_install_dir/lib" ]; }; } ||
               command -v mqbroker &>/dev/null || command -v mqnamesrv &>/dev/null; then
                version="已安装"
            fi
            ;;
        "XXL-Job")
            if [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ]; then
                version="已安装"
            fi
            ;;
        "ActiveMQ")
            if [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ] || command -v activemq &>/dev/null; then
                version="已安装"
            fi
            ;;
        "MongoDB")
            if command -v mongod &>/dev/null || { [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ]; }; then
                version="已安装"
            fi
            ;;
        "PostgreSQL")
            if command -v psql &>/dev/null || { [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ]; }; then
                version="已安装"
            fi
            ;;
        "Dubbo Admin")
            if [ -n "$app_install_dir" ] && [ -d "$app_install_dir" ]; then
                version="已安装"
            fi
            ;;
    esac

    # 原样输出版本号，不做任何处理
    if [ -n "$version" ]; then
        update_cached_version "$name" "$version"
    elif [ -n "$cached_version" ] && [ "$cached_version" != "FAILED" ]; then
        update_cached_version "$name" "FAILED"
    fi
    echo "$version"
}

# 检查软件是否已安装（通过版本号判断）
check_installed() {
    local app_name="$1"
    local script_path="$2"
    local version=$(get_software_version "$app_name" "$script_path")

    # 如果版本号不为空，则表示已安装
    [ -n "$version" ]
}

# 检测系统是否有图形桌面
has_graphical_desktop() {
    local os_type=$(uname -s)

    case "$os_type" in
        Darwin)
            # macOS通常都有图形界面
            return 0
            ;;
        Linux)
            # 检查DISPLAY环境变量或会话类型
            if [ -n "$DISPLAY" ] || [ -n "$WAYLAND_DISPLAY" ]; then
                return 0
            fi
            # 检查是否有桌面会话
            if [ -n "$XDG_SESSION_TYPE" ] && [ "$XDG_SESSION_TYPE" != "tty" ]; then
                return 0
            fi
            # 检查是否有X11运行
            if pgrep -x "Xorg" > /dev/null 2>&1 || pgrep -x "X11" > /dev/null 2>&1; then
                return 0
            fi
            return 1
            ;;
        *)
            return 1
            ;;
    esac
}

# 显示软件选择界面
show_app_selection() {
    local first_run="$1"
    shift
    local apps=("$@")
    local env_name=""
    local lines_printed=0

    if [ "$ENV_TYPE" == "dev" ]; then
        env_name="Java开发环境"
    else
        env_name="Java服务器环境"
    fi

    if [ "${MENU_IN_PLACE:-false}" == "true" ]; then
        if [ "${MENU_CURSOR_SAVED:-false}" == "true" ]; then
            printf "\033[u"
        else
            printf "\033[s"
            MENU_CURSOR_SAVED="true"
        fi
        printf "\033[J"
    fi

    echo -e "${GREEN}${env_name}软件选择${NC}"
    echo ""
    lines_printed=$((lines_printed + 2))

    # 显示表头
    printf "%1s%2s  %-4s  %-20s  %s\n" "" "#" "选择" "软件" "状态"
    lines_printed=$((lines_printed + 1))

    # 按数组顺序显示（已按优先级定义）
    for i in "${!apps[@]}"; do
        IFS=':' read -r name script desc priority <<< "${apps[$i]}"
        local status_text="" status_color="" select_text="" select_color="$NC"

        # 获取版本号（传入名称和脚本路径）
        local version=$(get_software_version "$name" "$script")

        if [ -n "$version" ]; then
            # 已安装显示版本号
            status_text="已安装 ($version)"
            status_color="$GREEN"
            select_color="$GRAY"
            # 始终不勾选已安装的软件
            SELECTED_APPS[$i]=0
        else
            # 未安装显示优先级
            status_text="未安装 ${priority}"
            status_color="$RED"
            # 只有在第一次运行时才设置默认选择
            if [ "$first_run" == "first" ]; then
                if [ "$priority" == "必需" ] || [ "$priority" == "推荐" ]; then
                    SELECTED_APPS[$i]=1
                else
                    SELECTED_APPS[$i]=0
                fi
            fi
        fi

        # 获取选择状态
        if [ "${SELECTED_APPS[$i]}" == "1" ]; then
            select_text="[✓]"
            select_color="$GREEN"
        else
            if [ "$UNINSTALL_MODE" == "true" ] && [ "${APP_MENU_INSTALLED[$i]:-0}" == "0" ]; then
                select_text="[-]"
            elif [ "$UNINSTALL_MODE" == "false" ] && [ "${APP_MENU_INSTALLED[$i]:-0}" == "1" ]; then
                select_text="[-]"
            else
                select_text="[ ]"
            fi
        fi

        # 显示一行
        local line_num=$((i+1))
        local cursor_text=" "
        if [ -n "${MENU_CURRENT_INDEX:-}" ] && [ "$MENU_CURRENT_INDEX" -eq "$i" ]; then
            cursor_text=">"
        fi

        # 使用printf构建格式化字符串（不含颜色）
        printf "%1s%2d  " "$cursor_text" "$line_num"

        # 输出带颜色的选择状态（不换行）
        echo -ne "${select_color}${select_text}${NC}  "

        # 输出软件信息（去掉描述列）
        printf "%-20s " "$name"

        # 输出带颜色的安装状态
        echo -e "${status_color}${status_text}${NC}"
        lines_printed=$((lines_printed + 1))
    done

    echo ""
    lines_printed=$((lines_printed + 1))

    if [ "${MENU_SHOW_PROMPT:-false}" == "true" ]; then
        if [ -n "${MENU_STATUS_MESSAGE:-}" ]; then
            echo -e "${MENU_STATUS_MESSAGE}"
            lines_printed=$((lines_printed + 1))
        fi
        echo -ne "${YELLOW}请选择 (↑/↓=移动, 数字=跳转定位, 空格=切换, a=全选, n=取消, 回车=确认): ${NC}"
        lines_printed=$((lines_printed + 1))
    fi

    MENU_RENDERED_LINES="$lines_printed"
}

java_menu_select() {
    local prompt="$1"
    local multi="$2"
    local allow_exit="$3"
    local preselected="$4"
    shift 4
    local options=("$@")

    local cur=0
    local count=${#options[@]}
    local selected=()
    local i ps

    for ((i=0; i<count; i++)); do
        selected[i]=false
        for ps in $preselected; do
            if [[ "$ps" == "$i" ]]; then
                selected[i]=true
                break
            fi
        done
    done

    if [[ ! -t 0 ]]; then
        echo "EXIT"
        return 0
    fi

    local original_tty_settings=""
    original_tty_settings="$(stty -g 2>/dev/null || echo "")"
    stty -echo -icanon min 1 time 0 2>/dev/null || true
    printf "\033[?25l" >&2
    while read -t 0.01 -n 1024 discard 2>/dev/null; do :; done

    local term_width
    term_width="$(tput cols 2>/dev/null || echo 80)"

    render_java_menu() {
        local start_line="$1"
        local is_first="$2"
        local lines_printed=0

        if [[ "$is_first" != "true" ]]; then
            printf "\r\033[%dA" "$start_line" >&2
        fi
        printf "\033[J" >&2

        printf "\r${CYAN}${prompt}${NC}\n" >&2
        if [[ "$multi" == "true" ]]; then
            printf "\r${YELLOW}(↑↓移动，数字跳转，空格勾选，回车确认%s)${NC}\n\n" "$([[ "$allow_exit" == "true" ]] && printf '，q 退出')" >&2
        else
            printf "\r${YELLOW}(↑↓移动，数字跳转，空格/回车确认%s)${NC}\n\n" "$([[ "$allow_exit" == "true" ]] && printf '，q 退出')" >&2
        fi
        lines_printed=3

        local max_len=$((term_width - 15))
        for ((i=0; i<count; i++)); do
            local display_line="${options[$i]}"
            display_line="${display_line//$'\n'/ }"
            if [[ $max_len -gt 10 && ${#display_line} -gt $max_len ]]; then
                display_line="${display_line:0:$max_len}..."
            fi

            local prefix="  "
            [[ $i -eq $cur ]] && prefix="${BLUE}> "

            local num=$((i + 1))
            if [[ "$multi" == "true" ]]; then
                local checkbox="[ ]"
                [[ "${selected[$i]}" == "true" ]] && checkbox="[x]"
                if [[ $i -eq $cur ]]; then
                    printf "\r${prefix}${checkbox} %2d. ${CYAN}${display_line}${NC}\n" "$num" >&2
                else
                    printf "\r${prefix}${checkbox} %2d. ${display_line}\n" "$num" >&2
                fi
            else
                if [[ $i -eq $cur ]]; then
                    printf "\r${prefix}%2d. ${CYAN}${display_line}${NC}\n" "$num" >&2
                else
                    printf "\r${prefix}%2d. ${display_line}\n" "$num" >&2
                fi
            fi
            lines_printed=$((lines_printed + 1))
        done

        if [[ "$allow_exit" == "true" ]]; then
            if [[ $cur -eq $count ]]; then
                printf "\r${BLUE}> q. 返回/退出${NC}\n" >&2
            else
                printf "\r  q. 返回/退出\n" >&2
            fi
            lines_printed=$((lines_printed + 1))
        fi

        return "$lines_printed"
    }

    local rendered_lines=0
    render_java_menu 0 true
    rendered_lines=$?

    local key="" char=""
    while true; do
        if ! IFS= read -rsn1 char; then
            break
        fi
        key="$char"

        if [[ "$char" == $'\x1b' ]]; then
            local old_stty_state rest=""
            old_stty_state="$(stty -g 2>/dev/null || echo "")"
            stty -icanon min 0 time 1 2>/dev/null || true
            IFS= read -rsn2 rest 2>/dev/null || true
            [[ -n "$old_stty_state" ]] && stty "$old_stty_state" 2>/dev/null || true
            key="${key}${rest}"
        fi

        local old_cur=$cur
        local old_selected_state="${selected[*]}"

        case "$key" in
            $'\x1b[A'|$'\x1bOA'|k|K)
                cur=$((cur - 1))
                ;;
            $'\x1b[B'|$'\x1bOB'|j|J)
                cur=$((cur + 1))
                ;;
            " ")
                if [[ "$multi" == "true" && $cur -lt $count ]]; then
                    if [[ "${selected[$cur]}" == "true" ]]; then
                        selected[$cur]=false
                    else
                        selected[$cur]=true
                    fi
                elif [[ "$multi" != "true" ]]; then
                    break
                fi
                ;;
            "")
                break
                ;;
            q|Q)
                if [[ "$allow_exit" == "true" ]]; then
                    cur=$count
                    break
                fi
                ;;
            [0-9])
                local num_str="$key"
                local next=""
                local prompt_line=$((rendered_lines + 2))
                printf "\r\033[${prompt_line}A\033[K${YELLOW}跳转至: ${num_str}_${NC}" >&2

                local bash_major="${BASH_VERSION%%.*}"
                if [[ "$bash_major" -ge 4 ]]; then
                    while IFS= read -rsn1 -t 0.4 next 2>/dev/null; do
                        if [[ "$next" =~ [0-9] ]]; then
                            num_str="${num_str}${next}"
                            if [[ $((10#$num_str)) -gt $count ]]; then
                                break
                            fi
                            printf "\r\033[${prompt_line}A\033[K${YELLOW}跳转至: ${num_str}_${NC}" >&2
                        else
                            break
                        fi
                    done
                else
                    local old_tty=""
                    old_tty="$(stty -g 2>/dev/null || echo "")"
                    stty -icanon min 0 time 4 2>/dev/null || true
                    while true; do
                        IFS= read -rsn1 next 2>/dev/null || break
                        [[ -n "$next" ]] || break
                        if [[ "$next" =~ [0-9] ]]; then
                            num_str="${num_str}${next}"
                            if [[ $((10#$num_str)) -gt $count ]]; then
                                break
                            fi
                            printf "\r\033[${prompt_line}A\033[K${YELLOW}跳转至: ${num_str}_${NC}" >&2
                        else
                            break
                        fi
                    done
                    [[ -n "$old_tty" ]] && stty "$old_tty" 2>/dev/null || true
                fi

                printf "\r\033[${prompt_line}A\033[K" >&2
                local num_idx=$((10#$num_str - 1))
                if [[ $num_idx -ge 0 && $num_idx -lt $count ]]; then
                    cur=$num_idx
                fi
                ;;
        esac

        local max_idx=$count
        [[ "$allow_exit" == "true" ]] && max_idx=$((max_idx + 1))
        if [[ $cur -lt 0 ]]; then
            cur=$((max_idx - 1))
        elif [[ $cur -ge $max_idx ]]; then
            cur=0
        fi

        if [[ $cur -ne $old_cur || "$old_selected_state" != "${selected[*]}" ]]; then
            render_java_menu "$rendered_lines" false
            rendered_lines=$?
        fi
    done

    [[ -n "$original_tty_settings" ]] && stty "$original_tty_settings" 2>/dev/null || true
    printf "\033[?25h" >&2

    if [[ "$cur" -eq "$count" && "$allow_exit" == "true" ]]; then
        echo "EXIT"
    else
        local results=()
        for ((i=0; i<count; i++)); do
            [[ "${selected[$i]}" == "true" ]] && results+=("$i")
        done
        results+=("$cur")
        echo "${results[@]}"
    fi
    return 0
}

build_app_menu_options() {
    local first_run="$1"
    shift
    local apps=("$@")
    local preselected=()
    local name script desc priority version status

    APP_MENU_OPTIONS=()
    APP_MENU_INSTALLED=()
    APP_MENU_PRESELECTED=""

    for i in "${!apps[@]}"; do
        IFS=':' read -r name script desc priority <<< "${apps[$i]}"
        version="$(get_software_version "$name" "$script")"

        if [ -n "$version" ]; then
            status="已安装: $version"
            APP_MENU_INSTALLED[$i]=1
            SELECTED_APPS[$i]=0
        else
            status="未安装"
            APP_MENU_INSTALLED[$i]=0
            if [ "$first_run" == "first" ]; then
                if [ "$priority" == "必需" ] || [ "$priority" == "推荐" ]; then
                    SELECTED_APPS[$i]=1
                else
                    SELECTED_APPS[$i]=0
                fi
            fi
            [ "${SELECTED_APPS[$i]:-0}" == "1" ] && preselected+=("$i")
        fi

        APP_MENU_OPTIONS+=("${name} - ${desc} [${priority}] - ${status}")
    done

    APP_MENU_PRESELECTED="${preselected[*]}"
}

# 用户选择软件
select_apps() {
    local apps=("$@")
    local env_name result preselected
    local tokens=()
    local selected_limit idx token

    if [ "$ENV_TYPE" == "dev" ]; then
        env_name="Java开发环境"
    else
        env_name="Java服务器环境"
    fi

    build_app_menu_options "first" "${apps[@]}"
    preselected="$APP_MENU_PRESELECTED"

    if [ ! -t 0 ]; then
        echo -e "${YELLOW}[WARN]  非交互终端，使用默认推荐选择${NC}"
        return 0
    fi

    result="$(java_menu_select "${env_name}软件选择" true true "$preselected" "${APP_MENU_OPTIONS[@]}")"
    if [ "$result" == "EXIT" ] || [ -z "$result" ]; then
        return 1
    fi

    for i in "${!apps[@]}"; do
        SELECTED_APPS[$i]=0
    done

    # java_menu_select 的多选结果格式: 已选择索引列表 + 当前光标索引。
    # 最后一项只表示光标位置，不代表选择状态。
    read -r -a tokens <<< "$result"
    selected_limit=$((${#tokens[@]} - 1))
    for ((i=0; i<selected_limit; i++)); do
        token="${tokens[$i]}"
        [[ "$token" =~ ^[0-9]+$ ]] || continue
        idx=$((10#$token))
        [[ "$idx" -ge 0 && "$idx" -lt "${#apps[@]}" ]] || continue
        if [ "$UNINSTALL_MODE" == "true" ]; then
            if [ "${APP_MENU_INSTALLED[$idx]:-0}" == "1" ]; then
                SELECTED_APPS[$idx]=1
            fi
        else
            if [ "${APP_MENU_INSTALLED[$idx]:-0}" == "0" ]; then
                SELECTED_APPS[$idx]=1
            fi
        fi
    done

    return 0
}

apply_app_dependencies() {
    local apps=("$@")
    local nacos_idx=-1
    local mysql_idx=-1
    local name script desc priority

    for i in "${!apps[@]}"; do
        IFS=':' read -r name script desc priority <<< "${apps[$i]}"
        case "$name" in
            "Nacos") nacos_idx="$i" ;;
            "MySQL") mysql_idx="$i" ;;
        esac
    done

    if [ -z "${DEV_BACKUP:-}" ] && [ "$nacos_idx" -ge 0 ] && [ "${SELECTED_APPS[$nacos_idx]}" == "1" ] && [ "$mysql_idx" -ge 0 ]; then
        IFS=':' read -r name script desc priority <<< "${apps[$mysql_idx]}"
        if [ "${SELECTED_APPS[$mysql_idx]}" != "1" ] && ! check_installed "$name" "$script"; then
            SELECTED_APPS[$mysql_idx]=1
            echo -e "${YELLOW}[WARN]  Nacos 依赖 MySQL，已自动将 MySQL 加入安装队列并前置安装${NC}"
        fi
    fi
}

# 安装软件
ensure_component_service() {
    case "$1" in
        Redis) bash "$2" --install-service "$3" ;;
        Jenkins) bash "$2" --install-service -d "$3" --bind 127.0.0.1 --port "${JENKINS_HTTP_PORT:-8081}" ;;
        MySQL|Nacos) bash "$2" --install-service --install-dir "$3" ;;
    esac
}

install_apps() {
    local apps=("$@")
    local mysql_failed=false
    local success_count=0
    local fail_count=0
    local skip_count=0

    # 获取脚本所在目录（java-env-setup.sh 所在的目录）
    local script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

    echo -e "${GREEN}开始安装软件${NC}"
    echo ""

    # JDK 版本询问（仅当 JDK 被选中时）
    local jdk_version="$JDK_VERSION_ARG"
    if [ -z "$jdk_version" ]; then
        for i in "${!apps[@]}"; do
            if [ "${SELECTED_APPS[$i]}" == "1" ]; then
                IFS=':' read -r name script desc priority <<< "${apps[$i]}"
                if [ "$name" == "JDK" ]; then
                    if [ "$AUTO_INSTALL" == "true" ] || [ -n "$APPS_LIST" ]; then
                        jdk_version="21"
                        echo -e "${YELLOW}非交互模式，默认选择JDK版本: $jdk_version${NC}"
                    else
                        echo -e "${BLUE}请选择要安装的JDK版本 (支持: 7 8 11 17 19 21)${NC}"
                        echo -e "${YELLOW}默认: 21 (30秒后自动选择)${NC}"
                        read -t 30 -p "请输入版本号: " jdk_version
                        if [ -z "$jdk_version" ]; then
                            jdk_version="21"
                            echo ""
                            echo "超时，使用默认版本: $jdk_version"
                        fi
                    fi
                    break
                fi
            fi
        done
    fi

    for i in "${!apps[@]}"; do
        if [ "${SELECTED_APPS[$i]}" == "1" ]; then
            IFS=':' read -r name script desc priority <<< "${apps[$i]}"

            echo -e "${BLUE}正在安装: $name${NC}"
            echo "  描述: $desc"
            echo "  优先级: $priority"
            echo "  脚本: $script"

            # 检查脚本是否存在（相对于 script_dir）
            local script_path="$script_dir/$script"
            if [ ! -f "$script_path" ]; then
                echo -e "${RED}  ✗ 脚本不存在: $script_path${NC}"
                fail_count=$((fail_count+1))
                continue
            fi


            # 开发服务器默认只补缺，残留目录必须手工核对后再安装。
            if [ "${DEV_SERVER_PROFILE:-false}" = true ]; then
                local probe_root probe_result probe_rc
                probe_root="$(normalize_install_dir "$INSTALL_PARENT_DIR" "$(get_install_child_name "$name")")"
                if ! grep -Fq 'if [ "${1:-}" = --check ]; then' "$script_path"; then
                    echo "未启用只读检测，拒绝自动安装：$name" >&2
                    fail_count=$((fail_count + 1))
                    continue
                fi
                if probe_result=$(LC_ALL=C bash "$script_path" --check "$probe_root"); then
                    echo "  $probe_result"
                    case "$name" in
                        MySQL|Redis|Nacos|Jenkins)
                            if [[ "$name" == Nacos && "$mysql_failed" == true && -z "${MYSQL_HOST:-}" ]]; then
                                echo "MySQL 未就绪，跳过 Nacos" >&2
                                fail_count=$((fail_count + 1))
                                continue
                            fi
                            if ! ensure_component_service "$name" "$script_path" "$probe_root"; then
                                fail_count=$((fail_count + 1))
                                if [[ "$name" == MySQL ]]; then mysql_failed=true; fi
                                continue
                            fi
                            ;;
                    esac
                    skip_count=$((skip_count + 1))
                    continue
                else
                    probe_rc=$?
                    if [ "$probe_rc" = 4 ]; then
                        echo "  检测异常：$probe_result" >&2
                        echo "  请先核实已有配置。Nacos 可使用 --repair-db 单独修复，不自动重装。" >&2
                    fi
                    local empty_jenkins=false
                    if [[ "$name" == Jenkins && "$probe_rc" == 1 && -d "$probe_root" && -O "$probe_root" &&
                          ! -L "$probe_root" && -r "$probe_root" && -x "$probe_root" ]] &&
                       [[ -z "$(find "$probe_root" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
                        empty_jenkins=true
                    fi
                    if [[ "$empty_jenkins" != true ]] && { [ "$probe_rc" != 1 ] || [ -e "$probe_root" ] || [ -L "$probe_root" ]; }; then
                        echo "  状态不明确，请核实后再安装：$probe_root" >&2
                        fail_count=$((fail_count + 1))
                        if [ "$name" = MySQL ]; then mysql_failed=true; fi
                        continue
                    fi
                fi
            fi

            # 执行安装脚本
            local -a install_cmd=(bash "$script_path")
            local install_child=""
            local app_install_dir=""
            install_child="$(get_install_child_name "$name")"
            if [ -n "$install_child" ]; then
                app_install_dir="$(normalize_install_dir "$INSTALL_PARENT_DIR" "$install_child")"
                echo "  安装目录: $app_install_dir"
            fi

            # JDK 需要传递版本号
            if [ "$name" == "JDK" ] && [ -n "$jdk_version" ]; then
                install_cmd+=(-v "$jdk_version")
                echo "  版本: $jdk_version"
            fi

            case "$name" in
                "Nacos")
                    if [ -n "$DEV_BACKUP" ]; then
                        install_cmd+=(--restore-from "$DEV_BACKUP" --package "$DEV_PACKAGE" -d "$app_install_dir")
                    else
                    if [ -n "$app_install_dir" ]; then
                        install_cmd+=(-d "$app_install_dir")
                    fi
                    if [ "$AUTO_START" == "true" ]; then
                        install_cmd+=(--auto-start)
                    fi
                    if [ "$NACOS_CLUSTER" == "true" ]; then
                        install_cmd+=(--cluster)
                    fi
                    fi
                    ;;
                "Jenkins")
                    if [[ "$DEV_SERVER_PROFILE" == true ]]; then
                        install_cmd+=(--mode host --bind 127.0.0.1 --port "${JENKINS_HTTP_PORT:-8081}")
                    fi
                    if [ -n "$app_install_dir" ]; then
                        install_cmd+=(-d "$app_install_dir")
                    fi
                    if [ "$AUTO_START" == "true" ] && [ "$DEV_SERVER_PROFILE" != true ]; then
                        install_cmd+=(--auto-start)
                    fi
                    if [ -n "$APPS_LIST" ] || [ "$AUTO_INSTALL" == "true" ]; then
                        install_cmd+=(--auto)
                    fi
                    ;;
                "Spug")
                    if [ -n "$app_install_dir" ]; then
                        install_cmd+=(-d "$app_install_dir")
                    fi
                    if [ "$AUTO_START" == "true" ]; then
                        install_cmd+=(--auto-start)
                    fi
                    ;;
                "JDK"|"Maven"|"Gradle"|"Arthas"|"mvnd"|"Prometheus"|"Grafana"|"Sentinel"|"Seata"|"XXL-Job"|"ZooKeeper"|"Nexus"|"Kafka"|"SonarQube"|"Dubbo Admin"|"Dependency Track"|"ELK"|"MinIO")
                    if [ -n "$app_install_dir" ]; then
                        install_cmd+=(-d "$app_install_dir")
                    fi
                    # ELK 主机模式有交互确认，批量安装时自动跳过
                    if [ "$name" == "ELK" ]; then
                        install_cmd+=(-y)
                    fi
                    ;;
                "Nginx")
                    if [ -n "$app_install_dir" ]; then
                        install_cmd+=(--dir "$app_install_dir")
                    fi
                    ;;
                "MySQL")
                    if [ -n "$app_install_dir" ]; then
                        install_cmd+=(--install-dir="$app_install_dir")
                    fi
                    ;;
                "Redis")
                    if [ "${DEV_SERVER_PROFILE:-false}" = true ]; then
                        if ! command -v apt-get >/dev/null; then
                            echo "当前系统不支持开发服务器的 APT 本机安装，已跳过 Redis。" >&2
                            fail_count=$((fail_count + 1))
                            continue
                        fi
                        install_cmd+=(--local-apt)
                    fi
                    if [ -n "$app_install_dir" ]; then
                        install_cmd+=("$app_install_dir")
                    fi
                    ;;
                "ActiveMQ")
                    if [ -n "$app_install_dir" ]; then
                        install_cmd+=(-d "$app_install_dir")
                    fi
                    ;;
            esac

            if [[ "$name" == Nacos && "$mysql_failed" == true && -z "${MYSQL_HOST:-}" ]]; then
                echo -e "${YELLOW}  跳过 Nacos：本机 MySQL 安装失败，请先恢复数据库或明确指定外部数据库。${NC}"
                skip_count=$((skip_count+1))
                continue
            fi
            if [ "$name" = Redis ] && [ "$DEV_SERVER_PROFILE" = true ]; then
                export REDIS_LAN_IP="$REDIS_DEV_BIND" REDIS_APT_CACHE="$REDIS_DEV_CACHE" DEV_RESTORE_FROM="$DEV_BACKUP"
            fi
            if "${install_cmd[@]}" 2>&1; then
                if [ "$DEV_SERVER_PROFILE" = true ] || [ -n "$DEV_BACKUP" ]; then
                    if ! LC_ALL=C bash "$script_path" --check "$app_install_dir"; then
                        echo "子脚本返回成功，但安装后复检失败：$name" >&2
                        fail_count=$((fail_count+1))
                        if [ "$name" = MySQL ]; then mysql_failed=true; fi
                        continue
                    fi
                fi
                # 安装成功后立即回灌新写入的环境变量，保证后续子脚本（如 Arthas 依赖 java）可见
                if [[ "$DEV_SERVER_PROFILE" == true ]] && ! ensure_component_service "$name" "$script_path" "$app_install_dir"; then
                    fail_count=$((fail_count + 1))
                    if [[ "$name" == MySQL ]]; then mysql_failed=true; fi
                    continue
                fi
                refresh_java_env
                echo -e "${GREEN}  ✓ $name 安装成功${NC}"
                success_count=$((success_count+1))
                INSTALLED_APPS+=("$name")
                update_cached_version "$name" "已安装"
            else
                echo -e "${RED}  ✗ $name 安装失败${NC}"
                fail_count=$((fail_count+1))
                if [[ "$name" == MySQL ]]; then mysql_failed=true; fi
                update_cached_version "$name" "FAILED"
            fi

            echo ""
        else
            skip_count=$((skip_count+1))
        fi
    done

    # 显示安装结果
    echo -e "${GREEN}安装完成${NC}"
    echo ""
    echo "  成功: $success_count 个"
    echo "  失败: $fail_count 个"
    echo "  跳过: $skip_count 个"
    echo ""

    if [ $success_count -gt 0 ]; then
        echo -e "${GREEN}已安装的软件:${NC}"
        for app in "${INSTALLED_APPS[@]}"; do
            echo "  - $app"
        done
        echo ""
    fi

    if [ $fail_count -gt 0 ]; then
        echo -e "${RED}安装失败的软件，请查看日志并手动重试${NC}"
        echo ""
        return 1
    fi
    return 0
}

# 卸载软件
uninstall_apps() {
    local apps=("$@")
    local success_count=0
    local fail_count=0
    local skip_count=0

    # 获取脚本所在目录（java-env-setup.sh 所在的目录）
    local script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

    echo -e "${GREEN}开始卸载软件${NC}"
    echo ""

    for i in "${!apps[@]}"; do
        if [ "${SELECTED_APPS[$i]}" == "1" ]; then
            IFS=':' read -r name script desc priority <<< "${apps[$i]}"

            echo -e "${BLUE}正在卸载: $name${NC}"
            echo "  描述: $desc"

            local script_path="$script_dir/$script"
            local child app_install_dir="" probe_rc result
            local -a uninstall_cmd=()
            child="$(get_install_child_name "$name")"
            if [ -n "$child" ]; then app_install_dir="$(normalize_install_dir "$INSTALL_PARENT_DIR" "$child")"; fi
            if [ ! -f "$script_path" ]; then
                echo "缺少 $name 脚本" >&2
                fail_count=$((fail_count+1))
                continue
            fi
            case "$name" in
                Redis) uninstall_cmd=(bash "$(dirname "$script_path")/uninstall.sh" -d "$app_install_dir") ;;
                Nacos) uninstall_cmd=(bash "$script_path" --uninstall -d "$app_install_dir") ;;
                MySQL) uninstall_cmd=(bash "$(dirname "$script_path")/uninstall.sh" "$app_install_dir") ;;
                JDK) uninstall_cmd=(bash "$script_path" uninstall -d "$app_install_dir") ;;
                Maven|Gradle|Arthas|mvnd|Seata) uninstall_cmd=(bash "$script_path" --uninstall -d "$app_install_dir") ;;
                *)
                    if [ "$INSTALL_PARENT_DIR" != "$HOME" ]; then
                        echo "组件不支持精确指定卸载目录，拒绝退回默认路径：$name" >&2
                        fail_count=$((fail_count+1)); continue
                    fi
                    if [ -f "$(dirname "$script_path")/uninstall.sh" ]; then
                        uninstall_cmd=(bash "$(dirname "$script_path")/uninstall.sh")
                    elif grep -Fq -- '--uninstall)' "$script_path"; then
                        uninstall_cmd=(bash "$script_path" --uninstall)
                    else
                        echo "缺少已确认的卸载入口：$name" >&2
                        fail_count=$((fail_count+1)); continue
                    fi ;;
            esac
            if [ "$UNINSTALL_PREVIEW" = true ]; then
                printf '预演：'; printf ' %q' "${uninstall_cmd[@]}"; echo
                skip_count=$((skip_count+1))
                continue
            fi
            if [[ "$name" = Redis || "$name" = Nacos ]]; then
                if [ "$AUTO_INSTALL" = true ]; then uninstall_cmd+=(--yes); fi
            fi
            if "${uninstall_cmd[@]}" 2>&1; then
                if grep -Fq 'if [ "${1:-}" = --check ]; then' "$script_path"; then
                    probe_rc=0
                    result=$(LC_ALL=C bash "$script_path" --check "$app_install_dir") || probe_rc=$?
                    if [ "$probe_rc" != 1 ] || { [ -n "$app_install_dir" ] && [ -e "$app_install_dir" ]; }; then
                        echo "  卸载后仍检测到实例或状态不明确：$name $result" >&2
                        fail_count=$((fail_count+1))
                        continue
                    fi
                    echo "  卸载后复检：$result"
                fi
                echo -e "${GREEN}  ✓ $name 卸载成功${NC}"
                success_count=$((success_count+1))
                update_cached_version "$name" "FAILED"
            else
                echo -e "${RED}  ✗ $name 卸载失败${NC}"
                fail_count=$((fail_count+1))
            fi

            echo ""
        else
            skip_count=$((skip_count+1))
        fi
    done

    # 显示卸载结果
    if [ "$UNINSTALL_PREVIEW" = true ]; then
        echo "预演完成，未执行卸载。"
    elif [ "$fail_count" -ne 0 ]; then
        echo "卸载未全部成功" >&2
    else
        echo "卸载完成"
    fi
    echo ""
    echo "  成功: $success_count 个"
    echo "  失败: $fail_count 个"
    echo "  跳过: $skip_count 个"
    echo ""
    [ "$fail_count" -eq 0 ]
}

# 卸载后清理 .bashrc/.zshrc 中的环境变量
cleanup_env_vars_after_uninstall() {
    local rc_file
    rc_file="$(get_shell_config_file)"
    [ -f "$rc_file" ] || return 0

    echo -e "${BLUE}[INFO]  清理 shell 配置文件中的环境变量: $rc_file${NC}"

    # 需要清理的环境变量 key
    local env_keys=(
        JAVA_HOME MAVEN_HOME GRADLE_HOME MVND_HOME ARTHAS_HOME
        MYSQL_HOME REDIS_HOME ROCKETMQ_HOME
    )

    local envs_cmd
    if envs_cmd="$(find_envs_cmd 2>/dev/null)"; then
        for key in "${env_keys[@]}"; do
            "$envs_cmd" remove "$key" "$rc_file" >/dev/null 2>&1 || true
        done
        # dedup 清理 PATH 中的残留引用
        "$envs_cmd" dedup "$rc_file" >/dev/null 2>&1 || true
    else
        # 无 envs: 使用 sed 删除 export XXX_HOME= 行
        for key in "${env_keys[@]}"; do
            local escaped_key
            escaped_key="$(printf '%s' "$key" | sed 's/[][\.*^$(){}?+|/]/\\&/g')"
            if [[ "$(uname)" == "Darwin" ]]; then
                sed -i '' "/^[[:space:]]*export[[:space:]]*${escaped_key}=/d" "$rc_file"
            else
                sed -i "/^[[:space:]]*export[[:space:]]*${escaped_key}=/d" "$rc_file"
            fi
        done
        # 清理 PATH 行中形如 $XXX_HOME/bin 的残留引用
        cleanup_path_var_refs "$rc_file"
    fi

    echo -e "${GREEN}[INFO]  环境变量清理完成${NC}"
}

# 清理 PATH 行中失效的 $XXX_HOME 引用和已不存在的目录
cleanup_path_var_refs() {
    local rc_file="$1"
    [ -f "$rc_file" ] || return 0

    local tmp
    tmp="$(mktemp)"

    # 只处理顶层的 export PATH= 行（行首无缩进），避免破坏 if/then 块内的 PATH 设置
    awk '
        /^export[[:space:]]+PATH=/ {
            line = $0
            # 提取 value 部分
            idx = index(line, "=")
            value = substr(line, idx + 1)
            # 去引号
            gsub(/^["\x27]/, "", value)
            gsub(/["\x27]$/, "", value)

            # 拆分冒号，过滤掉 $XXX_HOME 引用和不存在目录
            n = split(value, parts, ":")
            new_value = ""
            for (i = 1; i <= n; i++) {
                p = parts[i]
                # 跳过空
                if (p == "") continue
                # 跳过 $XXX_HOME 或 $XXX_HOME/xxx 形式的引用
                if (p ~ /^\$\{?[A-Za-z_][A-Za-z0-9_]*\}?/) continue
                # 跳过 $PATH 引用（保留）
                if (p == "$PATH") { new_value = (new_value == "" ? "$PATH" : new_value ":$PATH"); continue }
                # 跳过不存在的目录
                if (system("test -d " p) != 0) continue
                new_value = (new_value == "" ? p : new_value ":" p)
            }
            if (new_value == "") new_value = "$PATH"
            print "export PATH=\"" new_value "\""
            next
        }
        { print }
    ' "$rc_file" > "$tmp" && mv "$tmp" "$rc_file"
}

# 显示安装后建议
show_post_install_suggestions() {
    local env_name=""

    if [ "$ENV_TYPE" == "dev" ]; then
        env_name="开发"
    else
        env_name="服务器"
    fi

    echo -e "${YELLOW}${env_name}环境配置建议${NC}"
    echo ""

    if [ "$ENV_TYPE" == "dev" ]; then
        cat << 'EOF'
1. 配置环境变量
   - 将JAVA_HOME添加到PATH
   - 配置Maven的settings.xml（本地仓库、镜像源）

2. 配置Git
   - 设置用户名和邮箱: git config --global user.name "Your Name"
   - 生成SSH密钥: ssh-keygen -t rsa -C "your_email@example.com"

3. IDE配置
   - 安装IntelliJ IDEA或Eclipse
   - 配置JDK和Maven路径
   - 安装常用插件（Lombok、MyBatis等）

4. 开发工具
   - 配置Arthas用于线上问题诊断
   - 安装Postman或Swagger UI用于API测试

EOF
    else
        cat << 'EOF'
1. 配置JVM参数
   - 根据服务器内存调整JVM参数
   - 配置GC策略（如G1GC）

2. 配置中间件
   - 根据实际需要配置ZooKeeper集群
   - 配置Nacos作为配置中心
   - 配置Sentinel进行流量控制

3. 监控配置
   - 配置应用监控（如Prometheus + Grafana）
   - 配置日志收集（如ELK）

4. 安全配置
   - 配置防火墙规则
   - 限制Arthas访问权限
   - 配置HTTPS证书

EOF
    fi

    echo -e "${CYAN}查看详细配置说明: 查看各软件目录下的README.md${NC}"
    echo ""
}

# 密码仅在子 Shell 内处理，隔离临时变量、退出清理和权限设置。
manage_java_credentials() (
    set +x
    set -euo pipefail
    export LC_ALL=C
    umask 077
    fail() { echo "$1" >&2; exit 1; }
    mode=$1
    parent=${2:?需要安装父目录}
    apps=$(printf %s "${3:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')
    dir_for() {
        if [[ ${parent%/} == */"$1" ]]; then echo "${parent%/}"; else echo "${parent%/}/$1"; fi
    }
    nacos=$(dir_for nacos)
    redis=$(dir_for redis)
    mysql=$(dir_for mysql)
    props="$nacos/conf/application.properties"
    conf="$redis/conf/redis.conf"
    rc=0
    local dict=${JAVA_WEAK_PWD_FILE:-"$HOME/.local/share/java-env/weak-passwords.txt"}
    if [[ ! -f "$dict" || ! -r "$dict" || ! -s "$dict" ]]; then
        echo '弱口令词典缺失、为空或不可读，仅使用结构规则。' >&2
        dict=''
    elif [[ "$dict" != /* ]]; then
        dict="$PWD/$dict"
    fi
    selected() { [[ -z "$apps" || ",$apps," == *",$1,"* ]]; }
    # 仅读简单的本机单值，不执行配置，不把未解析的引用当成空密码。
    read_key() {
        awk -v key="$2" '
            /^[[:space:]]*[#!]/ {next}
            {sub(/\r$/,"");sub(/^[[:space:]]+/,""); i=index($0,"=")
             if(key=="requirepass"){if(tolower($1)!=key)next;sub(/^[^[:space:]]+[[:space:]]*/,"")}
             else {if(!i)next;k=substr($0,1,i-1);sub(/[[:space:]]+$/,"",k);if(k!=key)next
                   $0=substr($0,i+1);sub(/^[[:space:]]+/,"")}
             n++;v=$0}
            END {if(n!=1)exit 1;print v}' "$1"
    }
    # 基于结构识别，不把软件名或样例密码当作固定黑名单。可叠加单位的本地词典。
    weak() {
        local value=$1 lower i chunk
        (( ${#value} >= 6 )) || return 0
        [[ $value =~ [a-zA-Z] && $value =~ [^a-zA-Z] ]] || return 0
        lower=$(printf %s "$value" | tr '[:upper:]' '[:lower:]') || fail '无法计算口令特征'
        # 单个字母串仅在首尾添加数字或标点，以及连续、重复片段。
        [[ $lower =~ ^[^a-z]*[a-z]{3,}[^a-z]*$ ]] && return 0
        (( ${#lower} <= 128 )) || { echo '凭据超出当前策略支持长度' >&2; return 0; }
        for ((i=1;i<=${#lower}/2;i++)); do
            (( ${#lower}%i == 0 )) || continue
            chunk=${lower:0:i}
            while [[ ${#chunk} -lt ${#lower} ]]; do chunk="$chunk${lower:0:i}"; done
            [[ $chunk != "$lower" ]] || return 0
        done
        if ! printf %s "$lower" | awk '
            {for(i=1;i<=length($0);i++){
                c=substr($0,i,1);seen[c]=1
                pos=index("abcdefghijklmnopqrstuvwxyz",c)
                if(!pos && c~/[0-9]/)pos=100+c
                d=pos-prev
                run=(pos && prev && (d==1 || d==-1) ? (d==step ? run+1 : 2) : 1)
                if(run>=4)bad=1
                prev=pos;step=d
            }}
            END{for(c in seen)n++;exit (bad || n<5)}'; then return 0; fi
        if [[ -n $dict ]]; then
            # 从标准输入读取待查值，避免将密码放入外部命令参数。
            local result
            if result=$(printf '%s\n' "$lower" | awk '
                NR==1{p=$0;next} {sub(/\r$/,"");if(tolower($0)==p){print "hit";exit}}' - "$dict"); then
                [[ "$result" != hit ]] || return 0
            else
                echo '词典读取失败，本次仅使用结构规则。' >&2
                dict=''
            fi
        fi
        return 1
    }
    audit() {
        local label="$1" file="$2" key="$3" v bits
        if [[ ! -f $file || -L $file || ! -r $file ]]; then echo "$label：待核实（配置不可读）"; return 0; fi
        bits=$(stat -c %a "$file" 2>/dev/null || stat -f %Lp "$file") || return 1
        if (( (8#$bits & 077) != 0 )); then echo "$label：配置对其他用户开放，建议限制为 600"; rc=1; fi
        if ! v=$(read_key "$file" "$key") || [[ "$v" == *'${'* || "$v" == *\\* ]]; then
            echo "$label：待核实（缺少唯一明文配置、使用引用或转义）"; return 0
        fi
        if [[ "$key" == requirepass && ${#v} -ge 2 && "$v" == \"*\" ]]; then v=${v:1:${#v}-2};fi
        if [[ "$v" == *[[:space:]]* || "$v" == *\"* || "$v" == *"'"* ]]; then
            echo "$label：待核实（复杂格式）"; return 0
        fi
        if weak "$v"; then echo "$label：弱口令"; rc=1; else echo "$label：未命中弱口令规则"; fi
        if [[ -n "$v" && "$v" == "$previous" ]]; then echo "$label：发现跨组件口令复用"; rc=1; fi
        previous=$v
    }
    if [[ "$mode" == --check ]]; then
        previous=''
        if selected nacos || selected mysql; then
            if [[ -d $nacos ]]; then
            audit "Nacos → MySQL（db.password.0）" "$props" db.password.0
            if [[ -f $props && ! -L $props && -r $props ]]; then
                while IFS= read -r key; do
                    audit "Nacos → MySQL（$key）" "$props" "$key"
                done < <(awk -F '[[:space:]=:]+' '{sub(/^[[:space:]]+/,""); if($1 ~ /^db\.password\.[1-9][0-9]*$/ && !seen[$1]++)print $1}' "$props")
            fi
        fi
            if [[ -d $mysql ]]; then echo "MySQL：不能从服务端推断其他账号的密码强度"; fi
        fi
        if selected redis && [[ -d $redis ]]; then audit 'Redis（requirepass）' "$conf" requirepass; fi
        exit "$rc"
    fi

    # 每个首尾星号至少占一位；不带星号的短模板默认在右侧补齐。
    generate() {
        local pattern=$1 left=0 right=0 count random i
        [[ ${#pattern} -le 128 ]] || return 2
        while [[ $pattern == \** ]]; do left=$((left+1)); pattern=${pattern#?}; done
        while [[ $pattern == *\* ]]; do right=$((right+1)); pattern=${pattern%?}; done
        [[ "$pattern" =~ ^[A-Za-z0-9_@%+=.,:!-]*$ ]] || { echo '模板只允许字母、数字、_@%+=.,:!- 和首尾 *' >&2; return 2; }
        if (( left+right==0 && ${#pattern}>=6 )); then
            if weak "$pattern"; then echo '拒绝使用弱口令' >&2; return 2; fi
            new=$pattern
            return 0
        fi
        count=$((8-${#pattern}))
        (( count >= left+right )) || count=$((left+right))
        if (( left>0 && right==0 )); then left=$count
        elif (( left>0 )); then left=$((left+(count-left-right)/2)); fi
        for ((i=0;i<64;i++)); do
            random=$(openssl rand -base64 48 | tr -cd 'A-Za-z0-9' | cut -c1-"$count") || return 1
            [[ ${#random} == "$count" ]] || continue
            new="${random:0:left}$pattern${random:left}"
            if ! weak "$new"; then return 0; fi
        done
        fail '未生成符合策略的密码，请更换模板'
    }
    case "$apps" in
        redis) file=$conf; key=requirepass; label='Redis 默认用户' ;;
        nacos|mysql) file=$props; key=db.password.0; label='Nacos 使用的本机 MySQL 专用账号（不是 Nacos 控制台）' ;;
        *) echo '--reset-pwd 请用 --apps 指定单个组件：Redis、Nacos 或 MySQL（仅 Nacos 专用账号）' >&2; exit 2 ;;
    esac
    preview=${4:-false}
    yes=${5:-false}
    template=''
    if [[ ${6:-} == pattern ]]; then
        IFS= read -r template <&3 || exit 2
    elif [[ ${6:-} == stdin ]]; then
        if [[ -t 0 ]]; then
            IFS= read -rs -p '新密码或模板（留空随机生成）：' template || exit 2
            echo >&2
        else
            IFS= read -r template || [[ -n $template ]] || exit 2
        fi
    fi
    generate "$template" || exit $?
    [[ -f $file && -O $file && -r $file && ! -L $file ]] || fail '只处理当前用户拥有的普通配置文件'
    old=$(read_key "$file" "$key") || fail '凭据缺失或重复，不自动改密'
    [[ "$old" =~ ^[A-Za-z0-9_@%+=.,:!#-]+$ && "$old" != "$new" ]] || fail '原密码相同、为空或格式复杂，未修改'
    if [[ $apps == redis ]]; then
        cli="$redis/bin/redis-cli"
        [[ $preview == true || -x "$cli" ]] || fail '缺少实例对应的 redis-cli'
        if grep -Eiq '^[[:space:]]*(include|aclfile|user|replicaof|slaveof|masterauth)[[:space:]]|^[[:space:]]*cluster-enabled[[:space:]]+yes' "$file"; then
            fail '存在 ACL、集群、复制或外部配置，不自动修改'
        fi
        port=$(awk '$1=="port"{print $2}' "$file")
        [[ "$port" == 6379 ]] || fail '目前仅支持本机单实例 6379'
        redis_cmd() { REDISCLI_AUTH=$1 "$cli" -h 127.0.0.1 -p "$port" --raw "${@:2}" 2>/dev/null; }
        check_live() { [[ $(redis_cmd "$1" PING) == PONG ]]; }
        change_live() { [[ $(printf %s "$2" | redis_cmd "$1" -x CONFIG SET requirepass) == OK ]]; }
    else
        user=$(read_key "$props" db.user.0) || fail '无法确认数据库账号'
        url=$(read_key "$props" db.url.0) || fail '无法确认数据库地址'
        case "$(printf %s "$user" | tr '[:upper:]' '[:lower:]')" in root|admin|mysql|administrator) fail '禁止自动重置管理账号' ;; esac
        [[ $user =~ ^[a-zA-Z0-9_-]+$ &&
           $url =~ ^jdbc:mysql://(localhost|127\.0\.0\.1)(:3306)?/nacos(\?.*)?$ ]] || fail '仅允许本机 nacos 库非管理账号'
        if grep -Eq '^[[:space:]]*db\.(url|user|password)\.[1-9]' "$props"; then fail '多个数据源需人工确认'; fi
        cli="$mysql/bin/mysql"
        [[ $preview == true || -x $cli ]] || fail '缺少本机 mysql 客户端'
        sql() {
            MYSQL_PWD=$1 MYSQL_HISTFILE=/dev/null "$cli" --no-defaults --protocol=TCP --connect-timeout=4 -h 127.0.0.1 -P 3306 -u "$user" -NB nacos 2>/dev/null
        }
        check_live() { [[ $(printf 'SELECT 1; SELECT 1 FROM config_info LIMIT 0;\n' | sql "$1") == 1 ]]; }
        change_live() { printf "ALTER USER USER() IDENTIFIED BY '%s';\n" "$2" | sql "$1" >/dev/null; }
    fi
    echo "目标：$label；配置：$file。需确认此账号无其他使用方。"
    if [[ $preview == true ]]; then echo '预演：密码策略已通过，不连接服务、不写文件'; exit 0; fi
    [[ -O ${file%/*} && -w ${file%/*} && ! -L ${file%/*} ]] || fail '配置目录不允许更新'
    if [[ $yes != true ]]; then
        [[ -t 0 ]] || fail '非交互操作必须明确指定 --yes 确认独占账号'
        read -r -p '确认是独占账号且允许更新服务和配置？[y/N] ' answer
        [[ "$answer" == y || "$answer" == Y ]] || fail '已取消'
    fi
    check_live "$old" || fail '原凭据验证失败，未修改'
    work=$(mktemp -d "${file%/*}/.pwd.XXXXXXXX")
    trap 'rm -f -- "$work/new"; rmdir "$work" 2>/dev/null || :' EXIT
    backup="$work/original"
    cat "$file" > "$backup"
    printf '受保护的原配置：%s\n' "$backup"
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ $apps == redis && $line =~ ^[[:space:]]*requirepass[[:space:]]+ ]]; then
            printf 'requirepass %s\n' "$new"
        elif [[ $apps != redis && $line =~ ^[[:space:]]*db\.password\.0[[:space:]]*= ]]; then
            printf 'db.password.0=%s\n' "$new"
        else printf '%s\n' "$line"; fi
    done < "$backup" > "$work/new"
    [[ $(read_key "$work/new" "$key") == "$new" ]] && cmp -s "$file" "$backup" || fail '配置发生变化或无法安全更新'
    # 同时保留精确的新旧配置，连接中断时可由管理员核对实际状态。
    cp "$work/new" "$work/candidate"
    change_live "$old" "$new" || fail '服务端改密未确认，请核对受保护备份目录，未覆盖配置'
    if ! check_live "$new" || ! cmp -s "$file" "$backup" || ! mv "$work/new" "$file"; then
        if change_live "$new" "$old" && check_live "$old"; then fail '验证或写入失败，服务端密码已回退'; fi
        fail '回退未确认，请使用受保护目录中的 original、candidate 人工核对'
    fi
    echo '已更新本机服务及配置并验证新凭据。请核对其他客户端；未自动重启任何应用。'
    echo '验证业务后请安全清理备份目录内的 original 和 candidate，二者都含明文密码。'
    if [[ $apps != redis ]]; then echo '请安排重启 Nacos 并检查业务健康状态。'; fi
)

# 仅调用明确实现只读协议的脚本，避免旧安装器把未知参数当作安装请求。
check_environment() {
    local entry name script desc priority dir path child status rc target
    local entries=() requested=() seen="," found="," failures=0
    dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    case "$ENV_TYPE" in
        dev) entries=("${DEV_APPS[@]}" "${IDE_APPS[@]}") ;;
        server) entries=("${SERVER_APPS[@]}") ;;
        *) entries=("${DEV_APPS[@]}" "${SERVER_APPS[@]}" "${IDE_APPS[@]}") ;;
    esac
    if [ -n "$APPS_LIST" ]; then
        case "$APPS_LIST" in ,*|*,|*,,*) echo "组件名称不能为空" >&2; return 2 ;; esac
        IFS=',' read -r -a requested <<< "$APPS_LIST"
    fi
    printf '只读检测：%s（主机进程不区分多实例，不代表服务健康）\n' "$INSTALL_PARENT_DIR"
    if [[ "$audit_pwd" == true ]]; then
        manage_java_credentials --check "$INSTALL_PARENT_DIR" "$APPS_LIST" || failures=1
    fi
    local total=0 detected=0 active=0 stopped=0 uncertain=0
    for entry in "${entries[@]}"; do
        IFS=: read -r name script desc priority <<< "$entry"
        case "$seen" in *",$name,"*) continue ;; esac
        seen="$seen$name,"
        if [ -n "$APPS_LIST" ]; then
            local match=false
            for target in "${requested[@]}"; do
                if [ "$(printf %s "$target" | tr '[:upper:]' '[:lower:]' | sed 's/^ *//;s/ *$//')" = "$(printf %s "$name" | tr '[:upper:]' '[:lower:]')" ]; then
                    match=true
                    found="$found$target,"
                fi
            done
            [ "$match" = true ] || continue
        fi
        path="$dir/$script"
        child=$(get_install_child_name "$name")
        if [ ! -f "$path" ]; then
            status="缺少脚本：$script"
            failures=1
        elif grep -Fq 'if [ "${1:-}" = --check ]; then' "$path"; then
            if status=$(LC_ALL=C bash "$path" --check "$(normalize_install_dir "$INSTALL_PARENT_DIR" "$child")"); then
                :
            else
                rc=$?
                [[ "$rc" = 1 || "$rc" = 3 || "$rc" = 4 ]] || status="检测失败（退出码 $rc）"
                failures=1
            fi
        else
            status="安装和启动状态待核实（子脚本未支持只读检测）"
            failures=1
        fi
        if [ "$REQUIRE_RUNNING" = true ]; then
            case "$status" in
                *'| 已启动'*|*'| 工具'*|*'| 无需常驻'*) ;;
                *) failures=1 ;;
            esac
        fi
        total=$((total + 1))
        case "$status" in 已安装*) detected=$((detected + 1)) ;; esac
        case "$status" in
            *'| 已启动'*) active=$((active + 1)) ;;
            *'| 未启动'*) stopped=$((stopped + 1)) ;;
            *'| 无法确认'*|*'| 部分启动'*) uncertain=$((uncertain + 1)) ;;
        esac
        printf '%-18s %s\n' "$name" "$status"
    done
    for target in "${requested[@]}"; do
        case "$found" in *",$target,"*) ;; *) echo "未知组件：$target" >&2; return 2 ;; esac
    done
    printf '总计 %d，已安装 %d，已启动 %d，未启动 %d，运行状态待核实 %d（工具不计入服务）\n' "$total" "$detected" "$active" "$stopped" "$uncertain"
    if [ "$failures" -eq 0 ]; then
        echo "检测完成：所选组件均已检测到。"
    elif [ "$REQUIRE_RUNNING" = true ]; then
        echo "严格巡检未通过：请核实组件是否安装、配置是否可用、服务是否已启动。"
    else
        echo "检测完成：存在缺失、检测失败或尚未支持检测的组件。"
    fi
    return "$failures"
}

# 主函数
# 同版本离线重装只接管已停止的单机 Nacos。新目录、数据库和压缩包全部核对后才移动原目录。
reinstall_nacos() (
    set -eu
    umask 077
    local root package vault work src phase=preflight rc outcome
    root=$(normalize_install_dir "$INSTALL_PARENT_DIR" nacos)
    package="$DEV_PACKAGE"
    src="$SCRIPT_DIR/nacos/nacos.sh"
    [[ "$root" = "$HOME"/nacos || "$root" = "$HOME/"*/nacos ]] || { echo "只允许用户目录" >&2; exit 2; }
    [[ -d "$root" && ! -L "$root" && -s "$root/target/nacos-server.jar" ]] || { echo "未发现完整的 Nacos 安装" >&2; exit 1; }
    [[ -s "$package" && -f "$package" && ! -L "$package" ]] || { echo "指定的本机软件包不可用" >&2; exit 2; }
    local parent
    parent="$(cd "$(dirname "$root")" && pwd -P)"
    root="$parent/nacos"
    [ "$parent" = "$HOME" ] || [[ "$parent" = "$HOME/"* ]] || exit 2
    work=$(mktemp -d "$parent/.nacos-kept.XXXXXXXX")
    vault="$work"
    rollback_nacos() {
        local result=$?
        trap - EXIT INT TERM HUP
        if [[ "$phase" = removed && -d "$vault/nacos" ]]; then
            if [ ! -e "$root" ] && [ ! -L "$root" ]; then
                if mv -n -- "$vault/nacos" "$root" && [ ! -e "$vault/nacos" ]; then
                    echo "重装未完成，已恢复原目录，未启停其他服务。" >&2
                else
                    echo "还原失败，请核实：$vault/nacos" >&2
                fi
            else
                echo "目标已被占用，保留原备份：$vault/nacos" >&2
            fi
        fi
        rm -f -- "$work/archive.tgz" "$work/compare.jar"
        rmdir "$work" 2>/dev/null || :
        exit "$result"
    }
    trap rollback_nacos EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    bash "$src" --check "$root" || { echo "原实例或数据库检测异常，未执行卸载" >&2; exit 1; }
    cp -- "$package" "$work/archive.tgz"
    tar -xOzf "$work/archive.tgz" nacos/target/nacos-server.jar > "$work/compare.jar"
    cmp -s "$root/target/nacos-server.jar" "$work/compare.jar" || { echo "软件包版本不一致，保留原安装" >&2; exit 1; }
    bash "$SCRIPT_DIR/nacos/bin/instance.sh" --preflight "$root" "$work/archive.tgz" || exit 1
    if [ "$UNINSTALL_PREVIEW" = true ]; then
        echo "预演通过：$root，下一步将备份卸载、复查缺失、恢复同版本并校验原配置。"
        exit 0
    fi
    if [ "$AUTO_INSTALL" != true ]; then
        read -r -p "确认重装 $root 并完整保留原目录？[y/N] " outcome || outcome=n
        [[ "$outcome" = y || "$outcome" = Y ]] || exit 2
    fi
    # 由入口分配临时目录，不解析子进程本地化日志来猜测备份位置。
    phase=removed
    DEV_NACOS_VAULT="$vault" bash "$src" --uninstall --yes -d "$root"
    [ -d "$vault/nacos" ] && [ ! -e "$root" ] || { echo "卸载状态异常" >&2; exit 1; }
    rc=0
    bash "$src" --check "$root" || rc=$?
    [ "$rc" = 1 ] || { echo "卸载后应为未安装，实际返回 $rc" >&2; exit 1; }
    echo "卸载后只读复检通过：未安装（退出码 1）"
    bash "$src" --restore-from "$vault/nacos" --package "$work/archive.tgz" -d "$root"
    cmp -s "$root/conf/application.properties" "$vault/nacos/conf/application.properties" || { echo "恢复后的配置不一致" >&2; exit 1; }
    bash "$src" --check "$root" || exit 1
    phase=verified
    echo "重装后检测通过，保留原实例：$vault/nacos。未自动启动。"
)


main() {
    # 解析参数
    local audit_pwd=false reset_pwd=false pwd_yes=false pwd_pattern=''
    local CHECK_ONLY=false REQUIRE_RUNNING=false DEV_SERVER_PROFILE=false REINSTALL_ONE=false
    local DEV_BACKUP="" DEV_PACKAGE="" REDIS_DEV_BIND="" REDIS_DEV_CACHE="" UNINSTALL_PREVIEW=false
    local verify=false verify_host="" extra_install=false extra_flags=() extra_mode=--check extra_rc=0
    parse_args "$@"
    if [[ "$reset_pwd" == true ]]; then
        local arg
        for arg in "$@"; do
            case "$arg" in
                --apps|--dev-server|--server|--base-dir|--install-parent|--reset-pwd|--reset-pwd=*|--yes|--dry-run) ;;
                --*|-h) echo "改密不能和其他操作组合" >&2; return 2 ;;
            esac
        done
        [[ "$CHECK_ONLY" == false && "$UNINSTALL_MODE" == false && "$AUTO_INSTALL" == false ]] || return 2
        [[ "$pwd_pattern" != *$'\n'* && "$pwd_pattern" != *$'\r'* ]] || return 2
        local -a reset_args=(--reset-pwd "$INSTALL_PARENT_DIR" "$APPS_LIST" "$UNINSTALL_PREVIEW" "$pwd_yes")
        if [[ "$pwd_pattern" == - ]]; then
            manage_java_credentials "${reset_args[@]}" stdin
        else
            manage_java_credentials "${reset_args[@]}" pattern 3<<< "$pwd_pattern"
        fi
        return $?
    fi
    [[ "$pwd_yes" == false ]] || { echo "--yes 仅用于 --reset-pwd" >&2; return 2; }
    if [[ "$DEV_SERVER_PROFILE" == true && ( "$ENV_TYPE" != server || "$UNINSTALL_MODE" == true || "$UNINSTALL_ALL" == true ) ]]; then
        echo "--dev-server 不与开发机或卸载操作组合" >&2; return 2
    fi
    if [[ "$DEV_SERVER_PROFILE" == true && -z "$APPS_LIST" ]]; then
        APPS_LIST="JDK,Arthas,MySQL,Redis,Nacos,Jenkins"
    fi
    if [[ "$ENV_TYPE" == dev && -z "$APPS_LIST" && "$UNINSTALL_MODE" == false && ( "$AUTO_INSTALL" == true || "$CHECK_ONLY" == true ) ]]; then
        APPS_LIST="JDK,Git,Maven,Arthas"
        if [[ -f build.gradle || -f build.gradle.kts ]] && [[ ! -f pom.xml ]]; then
            APPS_LIST="JDK,Git,Gradle,Arthas"
        fi
    fi
    if [[ -n "$verify_host" && "$verify" != true ]]; then echo "--host 需要 --verify" >&2; return 2; fi
    if [[ "$extra_install" == true || "$verify" == true || ${#extra_flags[@]} -gt 0 ]]; then
        if [[ "$UNINSTALL_MODE" == true || "$REINSTALL_ONE" == true || "$UNINSTALL_PREVIEW" == true ||
              -n "$DEV_BACKUP$DEV_PACKAGE$REDIS_DEV_BIND$REDIS_DEV_CACHE" || "$AUTO_INSTALL" == true ||
              "$AUTO_START" == true || ( "$extra_install" == true && ( "$CHECK_ONLY" == true || -n "$ENV_TYPE$APPS_LIST" ) ) ]]; then
            echo "附加巡检/安装不与其他变更操作组合" >&2; return 2
        fi
        if [[ "$extra_install" == true ]]; then
            [[ ${#extra_flags[@]} -gt 0 && " ${extra_flags[*]} " != *" --maintenance "* ]] || return 2
            extra_mode=--install-extras
        elif [[ "$verify" == true ]]; then extra_mode=--verify
        elif [[ "$REQUIRE_RUNNING" == true ]]; then extra_mode=--status; fi
        if [[ "$DEV_SERVER_PROFILE" == true && "$ENV_TYPE" != server ]]; then return 2; fi
        if [[ -n "$verify_host" && -n "$ENV_TYPE" ]]; then
            echo "--host 是远端探测，请用 --apps 选择远程服务，不要指定本机环境" >&2; return 2
        fi
        if [[ -n "$ENV_TYPE$APPS_LIST" && -z "$verify_host" ]]; then
            if check_environment; then :; else extra_rc=$?; fi
            [[ "$extra_rc" != 2 ]] || return 2
        fi
        if bash "$SCRIPT_DIR/dev-tools.sh" "$extra_mode" --parent "$INSTALL_PARENT_DIR" --apps "$APPS_LIST" --host "${verify_host:-127.0.0.1}" "${extra_flags[@]}"; then
            return "$extra_rc"
        else return $?; fi
    fi
    if [ "$DEV_SERVER_PROFILE" = true ] && [ "$ENV_TYPE" != server ]; then
        echo "--dev-server 不能与 --dev 同时使用" >&2
        return 2
    fi
    if [ "$DEV_SERVER_PROFILE" = true ] && [[ "$UNINSTALL_MODE" = true || "$UNINSTALL_ALL" = true ]]; then
        echo "--dev-server 不能用于卸载，请明确指定组件。" >&2
        return 2
    fi
    local one_app
    one_app="$(printf %s "$APPS_LIST" | tr '[:upper:]' '[:lower:]')"
    if [ "$REINSTALL_ONE" = true ]; then
        if [[ "$one_app" != nacos || -z "$DEV_PACKAGE" || -n "$DEV_BACKUP$REDIS_DEV_BIND$REDIS_DEV_CACHE" ||
              "$UNINSTALL_MODE" = true || "$CHECK_ONLY" = true || "$AUTO_START" = true ||
              "$UNINSTALL_ALL" = true || "$DEV_SERVER_PROFILE" = true ]]; then
            echo "仅支持 --apps Nacos --reinstall --package 本机压缩包 [--dry-run|--auto]；不与其他操作组合" >&2
            return 2
        fi
        reinstall_nacos
        return
    fi
    if [ "$UNINSTALL_PREVIEW" = true ] && [ "$UNINSTALL_MODE" != true ]; then
        echo "--dry-run 仅支持 --uninstall --apps 组件" >&2; return 2
    fi
    if [ -n "$DEV_BACKUP$DEV_PACKAGE$REDIS_DEV_BIND$REDIS_DEV_CACHE" ]; then
        [[ "$UNINSTALL_MODE" != true && "$CHECK_ONLY" != true ]] || { echo "恢复和绑定参数只能用于安装" >&2; return 2; }
        case "$one_app" in
            redis) [[ "$DEV_SERVER_PROFILE" = true && -z "$DEV_PACKAGE" ]] || { echo "Redis 用户安装请指定 --dev-server --apps Redis" >&2; return 2; } ;;
            nacos) [[ -n "$DEV_BACKUP" && -n "$DEV_PACKAGE" && -z "$REDIS_DEV_BIND$REDIS_DEV_CACHE" ]] ||
                { echo "Nacos 恢复必须同时提供 --restore-from 和 --package" >&2; return 2; } ;;
            *) echo "恢复参数一次只允许选择 Redis 或 Nacos" >&2; return 2 ;;
        esac
    fi
    if [ "$CHECK_ONLY" = true ]; then
        if [[ "$UNINSTALL_MODE" = true || "$UNINSTALL_ALL" = true ]]; then
            echo "巡检不与卸载组合" >&2; return 2
        fi
        check_environment
        return
    fi

    local only_local_redis=false
    if [[ ( "$DEV_SERVER_PROFILE" = true && "$one_app" = redis ) || ( "$one_app" = nacos && -n "$DEV_BACKUP" ) ]]; then
        only_local_redis=true
    fi
    if [[ "$UNINSTALL_MODE" != true && "$UNINSTALL_ALL" != true && "$only_local_redis" != true ]]; then
        prepare_environment_tools
    fi

    # 卸载模式: 跳过环境变量配置，避免把即将卸载的路径重新写入
    [ "$UNINSTALL_MODE" == "true" ] || [ "$only_local_redis" = true ] || configure_java_tool_envs

    # 如果没有指定环境类型，且没有指定APPS_LIST，交互式选择
    # --uninstall-all 模式下自动合并所有 apps，无需选择环境类型
    if [ -z "$ENV_TYPE" ] && [ -z "$APPS_LIST" ] && [ "$UNINSTALL_ALL" != "true" ]; then
        echo -e "${YELLOW}请选择环境类型:${NC}"
        echo "  1) Java开发环境"
        echo "  2) Java服务器环境"
        echo "  q) 退出"
        echo ""

        while true; do
            read -p "请输入选择 (1-2/q): " env_choice
            case $env_choice in
                1)
                    ENV_TYPE="dev"
                    break
                    ;;
                2)
                    ENV_TYPE="server"
                    break
                    ;;
                q|Q)
                    echo -e "${YELLOW}已退出${NC}"
                    exit 0
                    ;;
                *)
                    echo -e "${RED}无效选择，请重新输入${NC}"
                    ;;
            esac
        done
        echo ""
    fi

    # 显示环境类型
    if [ "$ENV_TYPE" == "dev" ]; then
        echo -e "${GREEN}环境类型: Java开发环境${NC}"
        apps=("${DEV_APPS[@]}")

        # 检测是否有图形桌面，如果有则添加IDE推荐
        if has_graphical_desktop; then
            echo -e "${CYAN}检测到图形桌面环境${NC}"
            apps=("${apps[@]}" "${IDE_APPS[@]}")
        fi
    elif [ "$ENV_TYPE" == "server" ]; then
        echo -e "${GREEN}环境类型: Java服务器环境${NC}"
        apps=("${SERVER_APPS[@]}")
    elif [ "$UNINSTALL_ALL" == "true" ]; then
        echo -e "${GREEN}批量卸载模式: 合并所有软件列表${NC}"
        local seen_names=","
        apps=()
        for app in "${DEV_APPS[@]}" "${SERVER_APPS[@]}" "${IDE_APPS[@]}"; do
            IFS=':' read -r name script desc priority <<< "$app"
            if [[ "$seen_names" != *",$name,"* ]]; then
                seen_names="$seen_names$name,"
                apps+=("$app")
            fi
        done
    else
        echo -e "${GREEN}环境类型: 自定义环境${NC}"
        # 合并所有可用的app，去重
        local seen_names=","
        apps=()
        for app in "${DEV_APPS[@]}" "${SERVER_APPS[@]}" "${IDE_APPS[@]}"; do
            IFS=':' read -r name script desc priority <<< "$app"
            if [[ "$seen_names" != *",$name,"* ]]; then
                seen_names="$seen_names$name,"
                apps+=("$app")
            fi
        done
    fi
    echo ""

    # 如果不是自动安装模式，让用户选择（select_apps内部会显示软件列表）
    if [ -n "$APPS_LIST" ]; then
        echo -e "${BLUE}通过参数指定操作以下软件: $APPS_LIST${NC}"
        IFS=',' read -r -a specified_apps <<< "$APPS_LIST"

        # 先清空所有的默认选择
        for i in "${!apps[@]}"; do
            SELECTED_APPS[$i]=0
        done

        # 匹配指定的软件名称
        for target in "${specified_apps[@]}"; do
            # 移除前后空格
            target="$(echo "$target" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            local matched=false
            for i in "${!apps[@]}"; do
                IFS=':' read -r name script desc priority <<< "${apps[$i]}"
                # 不区分大小写匹配
                if [ "$(echo "$name" | tr '[:upper:]' '[:lower:]')" == "$(echo "$target" | tr '[:upper:]' '[:lower:]')" ]; then
                    SELECTED_APPS[$i]=1
                    matched=true
                    break
                fi
            done
            if [ "$matched" == "false" ]; then
                echo "未找到指定的软件: $target" >&2; return 2
            fi
        done
    elif [ "$UNINSTALL_ALL" == "true" ]; then
        # 批量卸载模式: 合并所有 apps，自动选中已安装的
        echo -e "${YELLOW}批量卸载模式: 自动检测已安装软件${NC}"
        for i in "${!apps[@]}"; do
            SELECTED_APPS[$i]=0
        done
        for i in "${!apps[@]}"; do
            IFS=':' read -r name script desc priority <<< "${apps[$i]}"
            if check_installed "$name" "$script"; then
                SELECTED_APPS[$i]=1
            fi
        done
    elif [ "$AUTO_INSTALL" == false ]; then
        select_apps "${apps[@]}"
    else
        # 自动安装模式，先显示软件列表，然后自动选择
        show_app_selection "first" "${apps[@]}"
        echo -e "${YELLOW}自动安装模式: 将安装所有推荐软件${NC}"
        echo ""

        # 自动选择所有未安装的软件
        for i in "${!apps[@]}"; do
            IFS=':' read -r name script desc priority <<< "${apps[$i]}"
            if ! check_installed "$name" "$script"; then
                if [ "$priority" == "必需" ] || [ "$priority" == "推荐" ]; then
                    SELECTED_APPS[$i]=1
                fi
            fi
        done
    fi

    if [ "$UNINSTALL_MODE" != true ]; then
        apply_app_dependencies "${apps[@]}"
    fi

    # 显示确认信息
    if [ "$UNINSTALL_MODE" == "true" ]; then
        echo -e "${YELLOW}即将卸载以下软件${NC}"
    else
        echo -e "${YELLOW}即将安装以下软件${NC}"
    fi

    # 按数组顺序显示（已按优先级定义）
    for i in "${!apps[@]}"; do
        if [ "${SELECTED_APPS[$i]}" == "1" ]; then
            IFS=':' read -r name script desc priority <<< "${apps[$i]}"
            echo "  - $name ($desc)"
        fi
    done
    echo ""

    # 如果没有选择任何软件
    local has_selected=false
    for i in "${!apps[@]}"; do
        if [ "${SELECTED_APPS[$i]}" == "1" ]; then
            has_selected=true
            break
        fi
    done

    if [ "$has_selected" == "false" ]; then
        if [ "$UNINSTALL_MODE" == "true" ]; then
            echo -e "${YELLOW}没有选择任何软件，已取消卸载${NC}"
        else
            echo -e "${YELLOW}没有选择任何软件，已取消安装${NC}"
        fi
        exit 0
    fi

    echo ""

    if [ "$UNINSTALL_MODE" == "true" ]; then
        # 执行卸载
        uninstall_apps "${apps[@]}" || return 1

        # 各组件仅清理自己的设置。禁止卸载一个组件后重写整个 Shell 的环境。
        return 0
    else
        # 执行安装
        install_apps "${apps[@]}" || return 1

        # 已安装但未加载到 PATH 的工具也在这里统一补齐。
        [ "$only_local_redis" = true ] || configure_java_tool_envs
        [ "$only_local_redis" = true ] || configure_ssh_paths || return 1

        # 显示配置建议
        show_post_install_suggestions
    fi

    echo -e "${GREEN}操作完成！${NC}"
}

# 执行主函数
main "$@"
