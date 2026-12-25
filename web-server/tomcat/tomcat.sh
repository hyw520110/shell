#!/usr/bin/env bash
#
# 脚本名称: tomcat.sh
# 功能说明: 安装/启停/检查 Apache Tomcat（tar.gz 二进制部署），支持版本锁定与幂等安装
# 作者: 运维脚本集
# 日期: 2026-03-17
# 版本: 1.0.0
#
# 用法:
#   bash tomcat.sh install             安装（默认）
#   bash tomcat.sh start               启动
#   bash tomcat.sh stop                停止
#   bash tomcat.sh status              查看状态
#   bash tomcat.sh --check             仅检查状态（只读）
#   bash tomcat.sh --uninstall --yes   卸载（需 --yes 确认）
#   bash tomcat.sh --help              显示帮助
#
# 环境变量:
#   TOMCAT_VERSION   指定版本（默认 9.0.89）
#   TOMCAT_HOME      安装目录（默认 /usr/local/tomcat，无权限退 ${HOME}/.local/tomcat）
#   JAVA_HOME        Java 安装目录（写入 setenv.sh 时使用；已存在 setenv.sh 不覆盖）
#
# 安装模式: binary（下载官方 tar.gz）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOMCAT_VERSION="${TOMCAT_VERSION:-9.0.89}"
DEFAULT_INSTALL_DIR="/usr/local/tomcat"
FALLBACK_INSTALL_DIR="${HOME}/.local/tomcat"
TOMCAT_USER="tomcat"
TOMCAT_GROUP="tomcat"
HTTP_PORT="8080"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [[ "${DEBUG:-0}" == "1" ]] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2 || true; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

command_exists() { command -v "$1" >/dev/null 2>&1; }

show_help() {
    cat <<'EOF'
Tomcat 部署脚本（tar.gz 二进制安装）

用法:
  bash tomcat.sh [命令] [选项]

命令:
  install              安装 Tomcat（默认）
  start                启动 Tomcat
  stop                 停止 Tomcat
  status               查看运行状态

选项:
  --check              仅检查状态（只读）
  --uninstall          卸载 Tomcat（需配合 --yes）
  --yes                确认执行破坏性操作
  --help, -h           显示帮助

环境变量:
  TOMCAT_VERSION       指定版本（默认 9.0.89）
  TOMCAT_HOME          安装目录（默认 /usr/local/tomcat，无权限退 ~/.local/tomcat）
  JAVA_HOME            Java 安装目录（用于写入 setenv.sh）

示例:
  bash tomcat.sh install
  TOMCAT_VERSION=9.0.89 bash tomcat.sh install
  bash tomcat.sh start
  bash tomcat.sh --check
  bash tomcat.sh --uninstall --yes
EOF
}

resolve_install_dir() {
    if [[ -n "${TOMCAT_HOME:-}" ]]; then
        printf '%s\n' "$TOMCAT_HOME"
        return 0
    fi
    if [[ -d "$DEFAULT_INSTALL_DIR" ]]; then
        printf '%s\n' "$DEFAULT_INSTALL_DIR"
        return 0
    fi
    local parent
    parent="$(dirname "$DEFAULT_INSTALL_DIR")"
    if [[ -w "$parent" ]] || [[ -d "$DEFAULT_INSTALL_DIR" && -w "$DEFAULT_INSTALL_DIR" ]]; then
        printf '%s\n' "$DEFAULT_INSTALL_DIR"
    else
        printf '%s\n' "$FALLBACK_INSTALL_DIR"
    fi
}

INSTALL_DIR="$(resolve_install_dir)"
PID_FILE="${INSTALL_DIR}/temp/tomcat.pid"
SETENV_FILE="${INSTALL_DIR}/bin/setenv.sh"

check_java() {
    if ! command_exists java; then
        error_exit "未检测到 java，请先安装 JDK（并确保 java 在 PATH 中，或设置 JAVA_HOME）"
    fi
}

detect_os() {
    case "$(uname -s)" in
        Darwin) OS="macos" ;;
        Linux)
            OS="linux"
            if [[ -f /etc/os-release ]]; then
                # shellcheck disable=SC1091
                . /etc/os-release
                OS_ID="${ID:-linux}"
            else
                OS_ID="linux"
            fi
            ;;
        *) error_exit "不支持的操作系统: $(uname -s)" ;;
    esac
}

get_installed_version() {
    local version_script="${INSTALL_DIR}/bin/version.sh"
    if [[ -x "$version_script" ]]; then
        local out
        out="$("$version_script" 2>/dev/null || true)"
        printf '%s\n' "$out" | sed -n 's/.*Server number:[[:space:]]*\([0-9.]*\).*/\1/p' | head -1
        return 0
    fi
    if [[ -f "${INSTALL_DIR}/RELEASE-NOTES" ]]; then
        sed -n 's/.*Apache Tomcat Version \([0-9.]*\).*/\1/p' "${INSTALL_DIR}/RELEASE-NOTES" | head -1
        return 0
    fi
    printf ''
}

is_running() {
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    # 回退：按进程关键字检测
    if pgrep -f "catalina.base=${INSTALL_DIR}" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

get_pid() {
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            printf '%s\n' "$pid"
            return 0
        fi
    fi
    pgrep -f "catalina.base=${INSTALL_DIR}" 2>/dev/null | head -1 || true
}

http_reachable() {
    local url="http://127.0.0.1:${HTTP_PORT}/"
    if command_exists curl; then
        curl -fsS --max-time 3 "$url" >/dev/null 2>&1
        return $?
    fi
    if command_exists wget; then
        wget -q -T 3 -O /dev/null "$url" >/dev/null 2>&1
        return $?
    fi
    # 无 curl/wget 时用 bash /dev/tcp 探测端口
    (echo > "/dev/tcp/127.0.0.1/${HTTP_PORT}") >/dev/null 2>&1
}

ensure_user() {
    detect_os
    if [[ "$OS" != "linux" ]]; then
        log_info "macOS 环境跳过系统用户创建（使用当前用户运行）"
        return 0
    fi
    if [[ "${EUID}" -ne 0 ]]; then
        log_warn "非 root 运行，跳过创建 ${TOMCAT_USER} 系统用户；请确保对安装目录有写权限"
        return 0
    fi
    if id "$TOMCAT_USER" >/dev/null 2>&1; then
        log_info "系统用户 ${TOMCAT_USER} 已存在"
        return 0
    fi
    log_info "创建系统用户 ${TOMCAT_USER}"
    if command_exists useradd; then
        useradd --system --no-create-home --shell /usr/sbin/nologin --user-group "$TOMCAT_USER" 2>/dev/null \
            || useradd --system --no-create-home --shell /sbin/nologin --user-group "$TOMCAT_USER" 2>/dev/null \
            || useradd --system --no-create-home --shell /bin/false "$TOMCAT_USER"
    else
        log_warn "未找到 useradd，跳过创建用户 ${TOMCAT_USER}"
    fi
}

download_file() {
    local url="$1"
    local dest="$2"
    log_info "下载: $url"
    if command_exists curl; then
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$dest" "$url"
    elif command_exists wget; then
        wget --tries=3 --timeout=15 -O "$dest" "$url"
    else
        error_exit "未找到 curl 或 wget，无法下载"
    fi
    if [[ ! -s "$dest" ]]; then
        error_exit "下载文件为空: $dest"
    fi
}

write_setenv() {
    if [[ -f "$SETENV_FILE" ]]; then
        log_info "检测到已存在 setenv.sh，保留不覆盖: $SETENV_FILE"
        return 0
    fi
    local java_home_val="${JAVA_HOME:-}"
    if [[ -z "$java_home_val" ]]; then
        # 尝试从 java 命令推导
        local java_bin
        java_bin="$(command -v java 2>/dev/null || true)"
        if [[ -n "$java_bin" ]]; then
            # macOS java_home
            if [[ "$(uname -s)" == "Darwin" ]] && command_exists /usr/libexec/java_home; then
                java_home_val="$(/usr/libexec/java_home 2>/dev/null || true)"
            else
                local resolved
                resolved="$(readlink -f "$java_bin" 2>/dev/null || realpath "$java_bin" 2>/dev/null || printf '%s' "$java_bin")"
                java_home_val="$(cd "$(dirname "$resolved")/.." && pwd)"
            fi
        fi
    fi
    if [[ -z "$java_home_val" ]]; then
        log_warn "未能确定 JAVA_HOME，跳过生成 setenv.sh（Tomcat 将使用系统默认 Java）"
        return 0
    fi
    log_info "生成 setenv.sh（JAVA_HOME=${java_home_val}）"
    cat > "$SETENV_FILE" <<EOF
#!/usr/bin/env bash
# 由 tomcat.sh 生成；存在时不会被覆盖
export JAVA_HOME="${java_home_val}"
export CATALINA_PID="${PID_FILE}"
EOF
    chmod 755 "$SETENV_FILE"
}

action_install() {
    check_java
    detect_os

    local installed
    installed="$(get_installed_version)"
    if [[ -n "$installed" && "$installed" == "$TOMCAT_VERSION" && -x "${INSTALL_DIR}/bin/catalina.sh" ]]; then
        log_info "Tomcat ${installed} 已安装于 ${INSTALL_DIR}，跳过重复安装"
        return 0
    fi
    if [[ -n "$installed" && "$installed" != "$TOMCAT_VERSION" ]]; then
        log_warn "检测到已安装版本 ${installed}，与目标版本 ${TOMCAT_VERSION} 不一致；将继续安装到 ${INSTALL_DIR}（请先备份后再执行）"
    fi

    local major
    major="$(printf '%s' "$TOMCAT_VERSION" | cut -d. -f1)"
    local pkg_name="apache-tomcat-${TOMCAT_VERSION}"
    local tar_name="${pkg_name}.tar.gz"
    local url="https://archive.apache.org/dist/tomcat/tomcat-${major}/v${TOMCAT_VERSION}/bin/${tar_name}"

    local tmp_dir
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "${tmp_dir:-}"' EXIT

    download_file "$url" "${tmp_dir}/${tar_name}"

    log_info "解压 ${tar_name}"
    tar -xzf "${tmp_dir}/${tar_name}" -C "$tmp_dir"

    local src_dir="${tmp_dir}/${pkg_name}"
    [[ -d "$src_dir" ]] || error_exit "解压后未找到目录: $src_dir"

    local parent_dir
    parent_dir="$(dirname "$INSTALL_DIR")"
    if [[ ! -d "$parent_dir" ]]; then
        if mkdir -p "$parent_dir" 2>/dev/null; then
            :
        else
            error_exit "无法创建目录 ${parent_dir}，请使用 sudo 或设置 TOMCAT_HOME=${HOME}/.local/tomcat"
        fi
    fi

    if [[ -d "$INSTALL_DIR" ]]; then
        log_info "更新现有安装目录: ${INSTALL_DIR}"
        # 保留 conf/logs/webapps/work/temp 之外的核心文件替换？为简单安全，先备份后替换核心目录
        local backup_dir="${INSTALL_DIR}.bak.$(date +%Y%m%d%H%M%S)"
        log_info "备份现有安装到 ${backup_dir}"
        mv "$INSTALL_DIR" "$backup_dir"
    fi

    log_info "安装到 ${INSTALL_DIR}"
    mv "$src_dir" "$INSTALL_DIR"

    ensure_user
    write_setenv

    mkdir -p "${INSTALL_DIR}/temp"
    chmod +x "${INSTALL_DIR}/bin/"*.sh

    # 若为 root 且创建了 tomcat 用户，调整属主
    if [[ "$(uname -s)" == "Linux" && "${EUID}" -eq 0 ]] && id "$TOMCAT_USER" >/dev/null 2>&1; then
        chown -R "${TOMCAT_USER}:${TOMCAT_GROUP}" "$INSTALL_DIR" || chown -R "${TOMCAT_USER}" "$INSTALL_DIR" || true
        log_info "已将 ${INSTALL_DIR} 属主设置为 ${TOMCAT_USER}"
    fi

    log_info "验证安装..."
    local new_ver
    new_ver="$(get_installed_version)"
    if [[ -z "$new_ver" ]]; then
        error_exit "安装后未能识别 Tomcat 版本，请检查 ${INSTALL_DIR}/bin/version.sh"
    fi
    log_info "Tomcat 安装完成: 版本=${new_ver} 路径=${INSTALL_DIR}"
    log_info "启动命令: bash ${SCRIPT_DIR}/tomcat.sh start"
}

action_start() {
    check_java
    if [[ ! -x "${INSTALL_DIR}/bin/catalina.sh" ]]; then
        error_exit "未找到 Tomcat 安装（${INSTALL_DIR}/bin/catalina.sh 不存在），请先执行 install"
    fi
    if is_running; then
        log_info "Tomcat 已在运行（PID: $(get_pid)）"
        return 0
    fi
    mkdir -p "${INSTALL_DIR}/temp"
    export CATALINA_PID="$PID_FILE"
    # 若存在 setenv.sh，catalina.sh 会自动读取；这里也确保 CATALINA_PID 生效
    if [[ -f "$SETENV_FILE" ]]; then
        # shellcheck disable=SC1090
        . "$SETENV_FILE"
        export CATALINA_PID="$PID_FILE"
    fi
    log_info "启动 Tomcat（CATALINA_HOME=${INSTALL_DIR}）"
    "${INSTALL_DIR}/bin/catalina.sh" start >/dev/null
    sleep 2
    if is_running; then
        log_info "Tomcat 启动成功（PID: $(get_pid)）"
    else
        error_exit "Tomcat 启动失败，请查看日志: ${INSTALL_DIR}/logs/catalina.out"
    fi
}

action_stop() {
    if [[ ! -x "${INSTALL_DIR}/bin/catalina.sh" ]]; then
        error_exit "未找到 Tomcat 安装（${INSTALL_DIR}/bin/catalina.sh 不存在）"
    fi
    if ! is_running; then
        log_info "Tomcat 未在运行"
        return 0
    fi
    export CATALINA_PID="$PID_FILE"
    if [[ -f "$SETENV_FILE" ]]; then
        # shellcheck disable=SC1090
        . "$SETENV_FILE"
        export CATALINA_PID="$PID_FILE"
    fi
    log_info "停止 Tomcat（PID: $(get_pid)）"
    "${INSTALL_DIR}/bin/catalina.sh" stop -force >/dev/null 2>&1 || "${INSTALL_DIR}/bin/catalina.sh" stop >/dev/null 2>&1 || true
    sleep 2
    if is_running; then
        local pid
        pid="$(get_pid)"
        log_warn "优雅停止未生效，发送 SIGKILL 到 PID ${pid}"
        kill -9 "$pid" 2>/dev/null || true
    fi
    log_info "Tomcat 已停止"
}

action_status() {
    local installed
    installed="$(get_installed_version)"
    printf '安装路径: %s\n' "$INSTALL_DIR"
    printf '锁定版本: %s\n' "$TOMCAT_VERSION"
    printf '已装版本: %s\n' "${installed:-未安装}"
    if is_running; then
        printf '进程状态: 运行中 (PID: %s)\n' "$(get_pid)"
    else
        printf '进程状态: 未运行\n'
    fi
    if http_reachable; then
        printf 'HTTP检查: http://127.0.0.1:%s/ 可达\n' "$HTTP_PORT"
    else
        printf 'HTTP检查: http://127.0.0.1:%s/ 不可达\n' "$HTTP_PORT"
    fi
}

action_check() {
    action_status
    local installed
    installed="$(get_installed_version)"
    if [[ -n "$installed" && "$installed" != "$TOMCAT_VERSION" ]]; then
        log_warn "版本漂移: 已安装=${installed}，脚本锁定=${TOMCAT_VERSION}"
    fi
    if [[ -z "$installed" ]]; then
        log_warn "Tomcat 未安装"
    fi
    return 0
}

action_uninstall() {
    local confirm="$1"
    if [[ "$confirm" != "yes" ]]; then
        error_exit "卸载为破坏性操作，请使用 --uninstall --yes 确认"
    fi
    if is_running; then
        log_info "检测到 Tomcat 正在运行，先停止"
        action_stop
    fi
    if [[ -z "$INSTALL_DIR" || "$INSTALL_DIR" == "/" ]]; then
        error_exit "安装目录不安全，拒绝删除: ${INSTALL_DIR}"
    fi
    if [[ -d "$INSTALL_DIR" ]]; then
        log_info "删除安装目录: ${INSTALL_DIR}"
        rm -rf "$INSTALL_DIR"
        log_info "Tomcat 已卸载"
    else
        log_info "安装目录不存在，无需卸载: ${INSTALL_DIR}"
    fi
}

main() {
    local command="install"
    local do_check=0
    local do_uninstall=0
    local confirmed=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            install|start|stop|status)
                command="$1"
                shift
                ;;
            --check)
                do_check=1
                shift
                ;;
            --uninstall)
                do_uninstall=1
                shift
                ;;
            --yes)
                confirmed=1
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                log_error "未知参数: $1"
                show_help
                exit 2
                ;;
        esac
    done

    if [[ "$do_check" -eq 1 ]]; then
        action_check
        exit 0
    fi
    if [[ "$do_uninstall" -eq 1 ]]; then
        if [[ "$confirmed" -eq 1 ]]; then
            action_uninstall "yes"
        else
            action_uninstall "no"
        fi
        exit 0
    fi

    case "$command" in
        install) action_install ;;
        start) action_start ;;
        stop) action_stop ;;
        status) action_status ;;
        *) log_error "未知命令: $command"; exit 2 ;;
    esac
}

main "$@"
