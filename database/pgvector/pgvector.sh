#!/usr/bin/env bash
#
# 脚本名称: pgvector.sh
# 功能说明: 为已有 PostgreSQL 安装 pgvector 向量扩展，或启动 pgvector/pgvector Docker 镜像
# 作者: AI Assistant
# 日期: 2026-04-16
# 版本: 1.0.0
#
# 用法:
#   bash pgvector.sh [--docker] install    安装（默认，不带 --docker 为本机扩展安装）
#   bash pgvector.sh --check               仅检查状态（只读）
#   bash pgvector.sh --uninstall --yes     卸载（--docker 删除容器与卷；本机仅打印步骤）
#
# 环境变量:
#   PGVECTOR_VERSION      Docker 镜像标签（默认 pg16）
#   PGVECTOR_PORT         Docker 映射端口（默认 5432）
#   PGVECTOR_PASSWORD     Docker 模式 postgres 用户密码（未设置则随机生成并打印一次）
#   PGVECTOR_CONFIRM      本机模式非交互确认开关（设为 1 时等价于已完成人工确认）
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PGVECTOR_VERSION="${PGVECTOR_VERSION:-pg16}"
PGVECTOR_PORT="${PGVECTOR_PORT:-5432}"
PGVECTOR_PASSWORD="${PGVECTOR_PASSWORD:-}"
CONTAINER_NAME="pgvector"
VOLUME_NAME="pgvector_data"
IMAGE_NAME="pgvector/pgvector:${PGVECTOR_VERSION}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [[ "${DEBUG:-0}" == "1" ]] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR

TMP_DIR=""
cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    TMP_DIR=""
}
trap 'cleanup; error_exit "脚本执行失败，行号: $LINENO"' ERR
trap cleanup EXIT

show_usage() {
    cat <<'EOF'
pgvector 安装与管理脚本（为已有 PostgreSQL 安装扩展 / Docker 模式）

用法:
  bash pgvector.sh [选项] [命令] [选项]

命令:
  install               安装（默认；本机模式安装扩展，--docker 模式启动容器）
  --check               仅检查 PostgreSQL 版本、vector 扩展与容器状态（只读）
  --uninstall           卸载（--docker 删除容器与卷；本机仅打印手动卸载步骤）
  -h, --help            显示帮助

选项:
  --docker              使用 Docker 模式（pgvector/pgvector 镜像）
  --yes                 确认执行安装或破坏性操作（需配合显式确认）
  PGVECTOR_CONFIRM=1    非交互场景下替代人工确认（仅本机模式安装）

环境变量:
  PGVECTOR_VERSION      Docker 镜像标签（默认 pg16）
  PGVECTOR_PORT         Docker 映射端口（默认 5432）
  PGVECTOR_PASSWORD     Docker 模式 postgres 用户密码（未设置则随机生成并仅打印一次）

示例:
  bash pgvector.sh --check
  bash pgvector.sh
  bash pgvector.sh --docker install
  PGVECTOR_PASSWORD='你的强密码' bash pgvector.sh --docker install
  bash pgvector.sh --docker --check
  bash pgvector.sh --docker --uninstall --yes
EOF
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

check_root() {
    [[ ${EUID} -eq 0 ]] || error_exit "此操作需要 root 权限，请使用 sudo 运行"
}

check_os() {
    if [[ "$(uname -s)" == "Darwin" ]]; then
        OS="macos"
        return 0
    fi
    OS="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    case "$OS" in
        centos|rhel|rocky|almalinux|ubuntu|debian) ;;
        *) error_exit "不支持的操作系统: ${OS:-未知}" ;;
    esac
}

check_docker() {
    if ! command_exists docker; then
        log_error "未检测到 docker 命令。请先安装 Docker（https://docs.docker.com/get-docker/）后重试。"
        return 1
    fi
    if ! docker info >/dev/null 2>&1; then
        log_error "Docker daemon 未运行或当前用户无权限访问 Docker。请启动 Docker 服务并确认当前用户在 docker 组中。"
        return 1
    fi
    return 0
}

check_port() {
    local port="$1"
    if [[ -z "$port" ]]; then
        return 0
    fi
    if command_exists ss; then
        if ss -tln 2>/dev/null | grep -q ":${port} "; then
            error_exit "端口 ${port} 已被占用，请检查后重试"
        fi
    elif command_exists netstat; then
        if netstat -tln 2>/dev/null | grep -q ":${port} "; then
            error_exit "端口 ${port} 已被占用，请检查后重试"
        fi
    fi
    return 0
}

container_exists() {
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq "$CONTAINER_NAME"
}

container_running() {
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "$CONTAINER_NAME"
}

volume_exists() {
    docker volume ls --format '{{.Name}}' 2>/dev/null | grep -Fxq "$VOLUME_NAME"
}

# 查询 PostgreSQL 版本号（主版本）
get_pg_major() {
    if command_exists pg_config; then
        pg_config --version 2>/dev/null | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p'
        return 0
    fi
    if command_exists psql; then
        psql --version 2>/dev/null | sed -n 's/^psql (PostgreSQL) \([0-9][0-9]*\).*/\1/p'
        return 0
    fi
    return 1
}

# 查询本机 PostgreSQL 版本文本
get_local_pg_version() {
    if command_exists psql; then
        local ver
        ver="$(psql --version 2>/dev/null || true)"
        if [[ -n "$ver" ]]; then
            printf '%s' "$ver"
            return 0
        fi
    fi
    if command_exists pg_config; then
        local ver
        ver="$(pg_config --version 2>/dev/null || true)"
        if [[ -n "$ver" ]]; then
            printf '%s' "$ver"
            return 0
        fi
    fi
    return 1
}

# 查询 vector 扩展版本；返回 0=已安装，1=未安装或无法查询
query_vector_extversion() {
    local sql="SELECT extversion FROM pg_extension WHERE extname='vector';"
    local db="${1:-postgres}"
    local result
    if command_exists psql; then
        result="$(psql -d "$db" -tAc "$sql" 2>/dev/null || true)"
        if [[ -n "$result" ]]; then
            printf '%s' "$result"
            return 0
        fi
    fi
    return 1
}

# 生成一次性随机密码（不落盘）
generate_password() {
    local pwd_value=""
    if command_exists openssl; then
        pwd_value="$(openssl rand -hex 16 2>/dev/null || true)"
    fi
    if [[ -z "$pwd_value" ]]; then
        pwd_value="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 24 || true)"
    fi
    if [[ -z "$pwd_value" ]]; then
        error_exit "无法生成随机密码，请通过 PGVECTOR_PASSWORD 环境变量指定"
    fi
    printf '%s' "$pwd_value"
}

print_local_hints() {
    local pg_major="${1:-16}"
    cat <<EOF >&2
本机安装 pgvector 的三种方式（按系统选择其一）：

1) 源码编译（通用，需 pg_config 与编译工具）:
   git clone --branch v0.8.0 https://github.com/pgvector/pgvector.git
   cd pgvector
   make
   sudo make install          # macOS 若报错可尝试 make OPTFLAGS=""

2) Ubuntu / Debian 包安装:
   sudo apt update
   sudo apt install -y postgresql-${pg_major}-pgvector

3) CentOS / RHEL / Rocky / AlmaLinux 包安装:
   sudo dnf install -y pgvector_${pg_major}    # 或 sudo yum install -y pgvector_${pg_major}

4) macOS (Homebrew) 包安装:
   brew install pgvector

安装完成后在目标数据库中启用扩展:
   CREATE EXTENSION IF NOT EXISTS vector;
EOF
}

do_check() {
    local pg_version="未检测到"
    local ext_version="未安装"
    local local_pg_version="" ext_result=""
    local docker_ready="no"
    local container_state="not_found"
    local volume_state="not_found"
    local image_state="unknown"
    local docker_pg_version="未检测到"
    local docker_ext_version="未安装"

    # 本机 PostgreSQL 版本与扩展
    if ! command_exists psql; then
        log_warn "未检测到 psql，无法查询 pgvector 扩展是否安装；请安装 PostgreSQL 客户端后重试。"
    fi
    if local_pg_version="$(get_local_pg_version)"; then
        pg_version="$local_pg_version"
    fi
    if ext_result="$(query_vector_extversion)"; then
        ext_version="$ext_result"
    fi

    # Docker 模式状态（只读）
    if command_exists docker && docker info >/dev/null 2>&1; then
        docker_ready="yes"
        if container_exists; then
            container_state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
            image_state="$(docker inspect -f '{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
            if [[ "$container_state" == "running" ]]; then
                docker_pg_version="$(docker exec "$CONTAINER_NAME" psql -U postgres -tAc 'SELECT version();' 2>/dev/null || echo "未检测到")"
                docker_ext_version="$(docker exec "$CONTAINER_NAME" psql -U postgres -d postgres -tAc "SELECT extversion FROM pg_extension WHERE extname='vector';" 2>/dev/null || true)"
                [[ -n "$docker_ext_version" ]] || docker_ext_version="未安装（需执行 CREATE EXTENSION vector;）"
            fi
        fi
        if volume_exists; then
            volume_state="exists"
        fi
    else
        if ! command_exists docker; then
            log_warn "docker 命令不存在，无法检查 Docker 模式容器状态"
        else
            log_warn "Docker daemon 未就绪，无法检查 Docker 模式容器状态"
        fi
    fi

    log_info "检查结果："
    printf '  local_postgresql=%s\n' "$pg_version" >&2
    printf '  local_vector_extension=%s\n' "$ext_version" >&2
    printf '  docker_ready=%s\n' "$docker_ready" >&2
    printf '  container=%s state=%s\n' "$CONTAINER_NAME" "$container_state" >&2
    printf '  volume=%s state=%s\n' "$VOLUME_NAME" "$volume_state" >&2
    printf '  image=%s (actual=%s)\n' "$IMAGE_NAME" "$image_state" >&2
    printf '  docker_port=%s\n' "$PGVECTOR_PORT" >&2
    if [[ "$container_state" == "running" ]]; then
        printf '  docker_postgresql=%s\n' "$docker_pg_version" >&2
        printf '  docker_vector_extension=%s\n' "$docker_ext_version" >&2
    fi

    if [[ "$image_state" != "unknown" && "$image_state" != "not_found" && "$image_state" != "$IMAGE_NAME" ]]; then
        log_warn "版本漂移：当前容器镜像 ${image_state}，脚本锁定版本 ${IMAGE_NAME}"
    fi

    if [[ "$docker_ready" == "yes" && "$container_state" == "running" ]]; then
        log_info "Docker 连接地址: postgresql://127.0.0.1:${PGVECTOR_PORT}/postgres"
    fi

    return 0
}

do_docker_install() {
    local confirm_yes="$1"
    check_docker || exit 1

    if container_running; then
        log_info "pgvector Docker 容器已安装且正在运行（容器: ${CONTAINER_NAME}），无需重复安装。"
        log_info "连接地址: postgresql://127.0.0.1:${PGVECTOR_PORT}/postgres"
        do_check
        return 0
    fi

    if container_exists; then
        log_info "检测到已存在的 pgvector 容器（未运行），按现有状态启动，不重建..."
        docker start "$CONTAINER_NAME" >/dev/null
        do_check
        return 0
    fi

    check_port "$PGVECTOR_PORT"

    local password="$PGVECTOR_PASSWORD"
    if [[ -z "$password" ]]; then
        password="$(generate_password)"
        log_warn "未设置 PGVECTOR_PASSWORD，已生成随机密码（仅显示一次，不落盘）: ${password}"
    fi

    TMP_DIR="$(mktemp -d)"
    local env_file="${TMP_DIR}/pgvector.env"
    umask 077
    printf 'POSTGRES_PASSWORD=%s\n' "$password" > "$env_file"
    chmod 600 "$env_file"

    log_info "开始部署 pgvector Docker 镜像（镜像: ${IMAGE_NAME}，数据卷: ${VOLUME_NAME}）..."
    docker run -d \
        --name "$CONTAINER_NAME" \
        --restart=always \
        -p "${PGVECTOR_PORT}:5432" \
        -v "${VOLUME_NAME}:/var/lib/postgresql/data" \
        --env-file "$env_file" \
        "$IMAGE_NAME" >/dev/null

    # 等待数据库就绪
    local timeout_seconds=30 elapsed=0
    log_info "等待 PostgreSQL 就绪（最多 ${timeout_seconds}s）..."
    while [[ "$elapsed" -lt "$timeout_seconds" ]]; do
        if docker exec "$CONTAINER_NAME" pg_isready -U postgres >/dev/null 2>&1; then
            break
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    if ! docker exec "$CONTAINER_NAME" pg_isready -U postgres >/dev/null 2>&1; then
        log_error "PostgreSQL 在 ${timeout_seconds}s 内未就绪，请执行: docker logs ${CONTAINER_NAME}"
        return 1
    fi

    log_info "pgvector Docker 部署完成。"
    log_info "连接地址: postgresql://postgres@127.0.0.1:${PGVECTOR_PORT}/postgres"
    log_info "启用扩展: docker exec -it ${CONTAINER_NAME} psql -U postgres -d postgres -c 'CREATE EXTENSION IF NOT EXISTS vector;'"
}

do_local_install() {
    local confirm_yes="$1"
    local pg_major="" pg_version="" ext_result="" answer=""

    if command_exists pg_config; then
        pg_version="$(pg_config --version 2>/dev/null || true)"
        pg_major="$(get_pg_major || true)"
    elif command_exists psql; then
        pg_version="$(psql --version 2>/dev/null || true)"
        pg_major="$(get_pg_major || true)"
    else
        log_warn "未检测到 pg_config / psql，请先安装 PostgreSQL 及其开发包（libpq-dev / postgresql-devel / postgresql@16）。"
    fi

    log_info "本机 PostgreSQL 版本: ${pg_version:-未检测到}"
    log_info "pg_config 路径: $(command -v pg_config 2>/dev/null || echo '未找到')"

    if ext_result="$(query_vector_extversion)"; then
        log_info "pgvector 扩展已安装（版本: ${ext_result}），无需重复安装。"
        return 0
    fi

    if ! command_exists pg_config; then
        log_error "缺少 pg_config，无法编译安装 pgvector 扩展。请先安装 PostgreSQL 开发包。"
        print_local_hints "${pg_major:-16}"
        exit 1
    fi

    local confirmed="no"
    if [[ "$confirm_yes" == "yes" ]]; then
        if [[ "${PGVECTOR_CONFIRM:-0}" == "1" ]]; then
            confirmed="yes"
        elif [[ -t 0 ]]; then
            printf '即将修改本机 PostgreSQL 环境，确认继续? [y/N] ' >&2
            read -r answer || answer=""
            if [[ "$answer" == "y" || "$answer" == "Y" || "$answer" == "yes" || "$answer" == "YES" ]]; then
                confirmed="yes"
            fi
        else
            log_warn "非交互环境需要显式确认：请设置 PGVECTOR_CONFIRM=1 后配合 --yes 执行。"
        fi
    fi

    if [[ "$confirmed" != "yes" ]]; then
        log_info "仅展示安装方式，未执行任何安装操作。确认环境后可使用 --yes 执行包安装。"
        print_local_hints "${pg_major:-16}"
        return 0
    fi

    # 真正执行安装（需 root 或 brew）
    check_os
    local sudo_cmd=""
    if [[ ${EUID} -ne 0 ]]; then
        sudo_cmd="sudo"
    fi

    case "$OS" in
        macos)
            if ! command_exists brew; then
                error_exit "未检测到 brew，请先安装 Homebrew，或按源码方式 make && make install"
            fi
            log_info "使用 Homebrew 安装 pgvector..."
            brew install pgvector
            ;;
        ubuntu|debian)
            check_root
            log_info "使用 apt 安装 postgresql-${pg_major}-pgvector..."
            ${sudo_cmd} apt-get update
            ${sudo_cmd} apt-get install -y "postgresql-${pg_major}-pgvector"
            ;;
        centos|rhel|rocky|almalinux)
            check_root
            log_info "使用 dnf/yum 安装 pgvector_${pg_major}..."
            if command_exists dnf; then
                ${sudo_cmd} dnf install -y "pgvector_${pg_major}"
            else
                ${sudo_cmd} yum install -y "pgvector_${pg_major}"
            fi
            ;;
    esac

    log_info "pgvector 安装完成。请在目标数据库执行: CREATE EXTENSION IF NOT EXISTS vector;"
    do_check
}

do_uninstall() {
    local mode="$1"
    local confirm_yes="$2"

    if [[ "$confirm_yes" != "yes" ]]; then
        log_error "卸载属于破坏性操作。如确认执行，请重新运行并附加 --yes。"
        exit 2
    fi

    if [[ "$mode" != "docker" ]]; then
        log_info "本机模式不自动删除系统文件，请按以下步骤手动卸载 pgvector："
        cat <<'EOF' >&2
  1) 在数据库中删除扩展: DROP EXTENSION IF EXISTS vector;
  2) Ubuntu / Debian: sudo apt remove -y postgresql-<版本>-pgvector
  3) CentOS / RHEL / Rocky / AlmaLinux: sudo dnf remove pgvector_<版本>
  4) macOS (Homebrew): brew uninstall pgvector
  5) 源码编译安装的，进入 pgvector 源码目录执行: sudo make uninstall
EOF
        return 0
    fi

    check_docker || exit 1

    if container_exists; then
        log_info "正在停止并删除容器 ${CONTAINER_NAME}..."
        docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    else
        log_info "容器 ${CONTAINER_NAME} 不存在，跳过容器删除。"
    fi

    if volume_exists; then
        log_info "正在删除数据卷 ${VOLUME_NAME}（数据将丢失）..."
        docker volume rm "$VOLUME_NAME" >/dev/null
        log_info "数据卷已删除。"
    else
        log_info "数据卷 ${VOLUME_NAME} 不存在，跳过。"
    fi

    log_info "pgvector Docker 卸载完成。"
}

main() {
    local mode="local"
    local action="install"
    local confirm_yes="no"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --docker)
                mode="docker"
                shift
                ;;
            install)
                action="install"
                shift
                ;;
            --check)
                action="check"
                shift
                ;;
            --uninstall)
                action="uninstall"
                shift
                ;;
            --yes)
                confirm_yes="yes"
                shift
                ;;
            -h|--help)
                show_usage
                exit 0
                ;;
            *)
                log_error "未知参数: $1"
                show_usage >&2
                exit 2
                ;;
        esac
    done

    case "$action" in
        check)
            do_check
            ;;
        install)
            if [[ "$mode" == "docker" ]]; then
                do_docker_install "$confirm_yes"
            else
                do_local_install "$confirm_yes"
            fi
            ;;
        uninstall)
            do_uninstall "$mode" "$confirm_yes"
            ;;
        *)
            error_exit "不支持的操作: ${action}"
            ;;
    esac
}

main "$@"
