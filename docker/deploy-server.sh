#!/bin/bash
# 部署测试服务器 — 自动检测可用镜像，启动容器并配置 SSH 免密登录
#
# 用法:
#   ./deploy-server.sh              # 自动检测镜像，启动/配置容器
#   ./deploy-server.sh <镜像名>     # 指定镜像
#   ./deploy-server.sh --authorized-key /path/to/key.pub  # 追加已有公钥
#   ./deploy-server.sh --recreate   # 重建运行入口，保留旧容器供回退
#   ./deploy-server.sh --trust-host # 将已核实的本机测试端口指纹加入标准 known_hosts
#   ./deploy-server.sh stop         # 停止容器，保留配置
#   ./deploy-server.sh uninstall    # 删除本脚本使用的容器
#   ./deploy-server.sh status       # 查看状态
#   DEPLOY_TEST_APK_USE_HTTP=1 ./deploy-server.sh  # TLS 受限环境，仍校验 APK 签名

set -euo pipefail

CONTAINER_NAME="${DEPLOY_TEST_CONTAINER:-deploy-server}"
SSH_PORT="${DEPLOY_TEST_SSH_PORT:-2222}"
APP_PORT="${DEPLOY_TEST_APP_PORT:-18080}"
SSH_KEY_DIR="${DEPLOY_TEST_SSH_DIR:-${HOME}/.deploy-server-ssh}"
RECREATE=false
TRUST_HOST=false
PREVIOUS_CONTAINER=""
CREATED_CONTAINER=false
PUBLIC_KEY_FILES=()
IMAGE=""
ACTION=setup
APK_USE_HTTP="${DEPLOY_TEST_APK_USE_HTTP:-0}"
APK_MIRROR="${DEPLOY_TEST_APK_MIRROR:-}"
[[ "$APK_USE_HTTP" == 0 || "$APK_USE_HTTP" == 1 ]] || { echo 'DEPLOY_TEST_APK_USE_HTTP 只能为 0 或 1' >&2; exit 1; }
[[ -z "$APK_MIRROR" || "$APK_MIRROR" =~ ^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]+)?$ ]] || { echo 'APK 镜像源地址无效' >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --authorized-key)
            [[ $# -ge 2 && -f "$2" ]] || { echo '--authorized-key 需要已有公钥文件' >&2; exit 1; }
            PUBLIC_KEY_FILES+=("$2"); shift 2 ;;
        --recreate) RECREATE=true; shift ;;
        --trust-host) TRUST_HOST=true; shift ;;
        status|stop|uninstall) ACTION="$1"; shift ;;
        -h|--help)
            printf '用法: %s [镜像] [--authorized-key FILE] [--recreate] [--trust-host] | status | stop | uninstall\n' "$0"
            exit 0 ;;
        -*) echo "未知选项: $1" >&2; exit 1 ;;
        *) [[ -z "$IMAGE" ]] || { echo '只能指定一个镜像' >&2; exit 1; }; IMAGE="$1"; shift ;;
    esac
done
[[ "$CONTAINER_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { echo '容器名无效' >&2; exit 1; }
for port in "$SSH_PORT" "$APP_PORT"; do
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$port <= 65535 )) || { echo '端口必须为 1-65535' >&2; exit 1; }
done
command -v docker >/dev/null 2>&1 || { echo '未找到 Docker 命令' >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo 'Docker 引擎不可用' >&2; exit 1; }

# === 颜色 ===
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
NC=$'\033[0m'
info()    { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
success() { echo -e "${GREEN}[SUCCESS]${NC} $*" >&2; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# === 自动检测镜像 ===
detect_image() {
    local images
    images=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v '<none>' | sort -u || true)
    local count
    count=$(printf '%s\n' "$images" | awk 'NF { n++ } END { print n+0 }')
    if [ "$count" -eq 0 ]; then
        error "没有可用镜像，请先下载: ./kiri.sh images"
        exit 1
    elif [ "$count" -eq 1 ]; then
        echo "$images" | head -1
        return 0
    fi
    [[ -t 0 ]] || { error '检测到多个镜像，请显式指定包含 Java 的基础镜像'; exit 1; }
    # 多个镜像时列出选择
    echo "可用镜像:" >&2
    local i=1
    while IFS= read -r img; do
        echo "  $i) $img" >&2
        i=$((i + 1))
    done <<< "$images"
    local choice=""
    read -r -p "  选择编号: " choice
    [[ "$choice" =~ ^[0-9]+$ ]] || { error "无效选择"; exit 1; }
    (( 10#$choice >= 1 && 10#$choice <= count )) || { error '编号超出范围'; exit 1; }
    echo "$images" | sed -n "$((10#$choice))p"
}

# === 确保容器运行 ===
ensure_container() {
    local image="$1"
    docker image inspect "$image" >/dev/null 2>&1 || { error "镜像不存在，请先下载: $image"; return 1; }
    if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
        local command
        command=$(docker inspect --format '{{json .Config.Cmd}}' "$CONTAINER_NAME")
        if [[ "$command" != *deploy-test.conf* ]]; then
            [[ "$RECREATE" == true ]] || { error '旧容器运行入口会自动退出，请使用 --recreate 安全重建'; return 1; }
        fi
        if [[ "$RECREATE" == true ]]; then
            PREVIOUS_CONTAINER="${CONTAINER_NAME}-previous-$(date +%Y%m%d%H%M%S)-$$"
            docker stop "$CONTAINER_NAME" >/dev/null
            docker rename "$CONTAINER_NAME" "$PREVIOUS_CONTAINER"
        fi
    fi
    # 容器不存在则创建
    if ! docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
        info "创建容器 ${CONTAINER_NAME} (镜像: ${image})..."
        CREATED_CONTAINER=true
        docker run -d \
            --name "$CONTAINER_NAME" \
            --label ops.deploy-test=true \
            --restart unless-stopped \
            -p "127.0.0.1:${SSH_PORT}:22" \
            -p "127.0.0.1:${APP_PORT}:8080" \
            "$image" \
            sh -c 'while [ ! -f /etc/ssh/deploy-test.ready ]; do sleep 1; done; exec /usr/sbin/sshd -D -e -f /etc/ssh/deploy-test.conf'
    fi
    # 容器存在但未运行则启动
    if [[ "$(docker inspect --format '{{.State.Running}}' "$CONTAINER_NAME")" != true ]]; then
        info "启动容器 ${CONTAINER_NAME}..."
        docker start "$CONTAINER_NAME" >/dev/null
    fi
    success "容器 ${CONTAINER_NAME} 已运行"
}

# === 配置 SSH ===
configure_ssh() {

    # 1. 密钥目录
    mkdir -p "$SSH_KEY_DIR"
    chmod 700 "$SSH_KEY_DIR"

    # 2. 生成密钥（如不存在）
    if [ ! -f "$SSH_KEY_DIR/id_rsa" ]; then
        info "生成 SSH 密钥..."
        ssh-keygen -t rsa -b 4096 -f "$SSH_KEY_DIR/id_rsa" -N "" -C "deploy-server" >/dev/null 2>&1
    fi

    # 3. 配齐远程执行与进程管理工具，保留系统软件源配置。
    if ! docker exec "$CONTAINER_NAME" sh -c 'for cmd in bash ssh sshd rsync curl tar lsof; do command -v "$cmd" >/dev/null || exit 1; done; ps -p 1 -o command= -o stat= >/dev/null' >/dev/null 2>&1; then
        info "安装 SSH、rsync、Bash 及进程管理工具..."
        docker exec -e DEPLOY_TEST_APK_USE_HTTP="$APK_USE_HTTP" -e DEPLOY_TEST_APK_MIRROR="$APK_MIRROR" "$CONTAINER_NAME" sh -c '
set -eu
if command -v apk >/dev/null 2>&1; then
    if [ "$DEPLOY_TEST_APK_USE_HTTP" != 1 ] && apk --timeout 10 add --no-cache bash openssh rsync procps-ng coreutils findutils tar curl lsof ca-certificates; then
        :
    else
        echo "临时使用同源 HTTP；继续执行 APK 签名校验" >&2
        repositories=$(mktemp)
        trap '\''rm -f "$repositories"'\'' EXIT
        sed -e "s|^https://dl-cdn.alpinelinux.org/alpine/|http://dl-cdn.alpinelinux.org/alpine/|" -e "s|^https://mirrors.aliyun.com/alpine/|http://mirrors.aliyun.com/alpine/|" /etc/apk/repositories > "$repositories"
        if [ -n "$DEPLOY_TEST_APK_MIRROR" ]; then
            sed "s|http://dl-cdn.alpinelinux.org/alpine|${DEPLOY_TEST_APK_MIRROR%/}|; s|http://mirrors.aliyun.com/alpine|${DEPLOY_TEST_APK_MIRROR%/}|" "$repositories" > "$repositories.next"
            mv "$repositories.next" "$repositories"
        fi
        apk --timeout 15 --repositories-file "$repositories" add --no-cache bash openssh rsync procps-ng coreutils findutils tar curl lsof ca-certificates
    fi
elif command -v apt-get >/dev/null 2>&1; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends bash openssh-server openssh-client rsync procps coreutils findutils tar curl lsof ca-certificates
else
    echo "不支持的软件包管理器" >&2; exit 1
fi
'
    fi

    # 4. 配置 sshd
    info "配置 sshd..."
    docker exec "$CONTAINER_NAME" sh -c '
set -eu
mkdir -p /root/.ssh /var/run/sshd /etc/ssh
# 生成 host keys（如不存在）
[ -f /etc/ssh/ssh_host_rsa_key ] || ssh-keygen -t rsa -f /etc/ssh/ssh_host_rsa_key -N "" >/dev/null 2>&1
[ -f /etc/ssh/ssh_host_ecdsa_key ] || ssh-keygen -t ecdsa -f /etc/ssh/ssh_host_ecdsa_key -N "" >/dev/null 2>&1
[ -f /etc/ssh/ssh_host_ed25519_key ] || ssh-keygen -t ed25519 -f /etc/ssh/ssh_host_ed25519_key -N "" >/dev/null 2>&1
'
    docker exec -i "$CONTAINER_NAME" sh -c 'cat > /etc/ssh/deploy-test.conf' <<'SSHD_CONFIG'
Port 22
HostKey /etc/ssh/ssh_host_ed25519_key
HostKey /etc/ssh/ssh_host_rsa_key
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
StrictModes yes
AuthorizedKeysFile .ssh/authorized_keys
Subsystem sftp internal-sftp
PidFile /run/sshd.pid
SSHD_CONFIG
    docker exec "$CONTAINER_NAME" sh -c '
set -eu
[ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ] || { echo "镜像需要提供 JAVA_HOME 和 Java 运行环境" >&2; exit 1; }
case "$JAVA_HOME" in *[!A-Za-z0-9_./-]*) echo "JAVA_HOME 路径无效" >&2; exit 1 ;; esac
printf "SetEnv JAVA_HOME=%s\nSetEnv PATH=%s\n" "$JAVA_HOME" "$JAVA_HOME/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" >> /etc/ssh/deploy-test.conf
for target in /usr/local/bin/java /usr/bin/java; do
    if [ ! -e "$target" ] && [ ! -L "$target" ]; then ln -s "$JAVA_HOME/bin/java" "$target"; fi
done
'

    # 5. 写入公钥
    local temporary public_key
    temporary=$(mktemp "$SSH_KEY_DIR/.authorized.XXXXXX")
    if [[ -f "$SSH_KEY_DIR/authorized_keys" ]]; then cat "$SSH_KEY_DIR/authorized_keys" > "$temporary"; fi
    for public_key in "$SSH_KEY_DIR/id_rsa.pub" ${PUBLIC_KEY_FILES[@]+"${PUBLIC_KEY_FILES[@]}"}; do
        ssh-keygen -lf "$public_key" >/dev/null || { rm -f "$temporary"; error '公钥文件无效'; return 1; }
        cat "$public_key" >> "$temporary"
        printf '\n' >> "$temporary"
    done
    awk 'NF >= 2 && $1 ~ /^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp[0-9]+)$/ { key=$1" "$2; if (!seen[key]++) print }' "$temporary" > "$SSH_KEY_DIR/authorized_keys"
    rm -f "$temporary"
    [[ -s "$SSH_KEY_DIR/authorized_keys" ]] || { error '缺少有效公钥'; return 1; }
    chmod 600 "$SSH_KEY_DIR/authorized_keys"
    docker cp "$SSH_KEY_DIR/authorized_keys" "$CONTAINER_NAME:/root/.ssh/authorized_keys" >/dev/null
    docker exec "$CONTAINER_NAME" sh -c 'set -eu; chmod 700 /root/.ssh; chmod 600 /root/.ssh/authorized_keys; chown -R root:root /root/.ssh; /usr/sbin/sshd -t -f /etc/ssh/deploy-test.conf; touch /etc/ssh/deploy-test.ready; if [ -s /run/sshd.pid ]; then pid=$(cat /run/sshd.pid); case "$pid" in *[!0-9]*) exit 1 ;; esac; [ "$pid" -gt 0 ] && kill -HUP "$pid"; fi'

    # 6. 启动 sshd（如未运行）
    if ! docker exec "$CONTAINER_NAME" pgrep sshd >/dev/null 2>&1; then
        info "启动 sshd..."
        sleep 1
    fi

    # 7. 等待就绪
    for i in $(seq 1 10); do
        if docker exec "$CONTAINER_NAME" pgrep sshd >/dev/null 2>&1; then
            success "SSH 服务就绪"
            break
        fi
        if [ "$i" = "10" ]; then
            error "SSH 服务启动失败"
            docker logs "$CONTAINER_NAME" 2>&1 | tail -10
            exit 1
        fi
        sleep 1
    done

    # 8. 通过本地容器接口读取主机公钥，避免重新创建后的旧指纹冲突。
    docker exec "$CONTAINER_NAME" cat /etc/ssh/ssh_host_ed25519_key.pub | awk -v port="$SSH_PORT" '{ print "[127.0.0.1]:"port",[localhost]:"port" "$1" "$2 }' > "$SSH_KEY_DIR/known_hosts"
    chmod 600 "$SSH_KEY_DIR/known_hosts"
    if [[ "$TRUST_HOST" == true ]]; then
        local global_known="$HOME/.ssh/known_hosts" host_keys pending key backup
        mkdir -p "$HOME/.ssh"
        host_keys=$(mktemp "$SSH_KEY_DIR/.hostkeys.XXXXXX")
        pending=$(mktemp "$SSH_KEY_DIR/.pending.XXXXXX")
        docker exec "$CONTAINER_NAME" cat /etc/ssh/ssh_host_ed25519_key.pub /etc/ssh/ssh_host_ecdsa_key.pub /etc/ssh/ssh_host_rsa_key.pub | awk -v port="$SSH_PORT" '{ print "[127.0.0.1]:"port",[localhost]:"port" "$1" "$2 }' > "$host_keys"
        ssh-keygen -lf "$host_keys" >/dev/null
        while IFS= read -r key; do
            if [[ ! -f "$global_known" ]] || ! grep -qxF "$key" "$global_known"; then printf '%s\n' "$key" >> "$pending"; fi
        done < "$host_keys"
        if [[ -s "$pending" ]]; then
            if [[ -f "$global_known" ]]; then
                backup="$SSH_KEY_DIR/known_hosts.backup.$(date +%Y%m%d%H%M%S)"
                cp -p "$global_known" "$backup"
                info "原 known_hosts 已备份: $backup"
            fi
            printf '\n' >> "$global_known"
            cat "$pending" >> "$global_known"
            chmod 600 "$global_known"
            info "已加入 localhost:${SSH_PORT} 和 127.0.0.1:${SSH_PORT} 的已核实主机公钥"
        fi
        rm -f "$host_keys" "$pending"
    fi

    # 9. 测试连接
    info "测试 SSH 连接..."
    local probe_output attempt
    probe_output=$(mktemp "$SSH_KEY_DIR/.probe.XXXXXX")
    for ((attempt=1; attempt<=15; attempt++)); do
        if ssh -i "$SSH_KEY_DIR/id_rsa" -p "$SSH_PORT" \
            -o UserKnownHostsFile="$SSH_KEY_DIR/known_hosts" \
            -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=yes \
            root@127.0.0.1 'set -e; command -v bash rsync curl; ps -p 1 -o command= -o stat=; java -version' >"$probe_output" 2>&1; then
            rm -f "$probe_output"
            success "SSH 免密登录及 Java 验证通过"
            return 0
        fi
        sleep 1
    done
    error "SSH 连接测试失败"
    cat "$probe_output" >&2
    rm -f "$probe_output"
    docker logs --tail 20 "$CONTAINER_NAME" >&2
    return 1
}

# === 停止 ===
stop_container() {
    if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
        docker stop "$CONTAINER_NAME" >/dev/null
        if [[ "$ACTION" == uninstall ]]; then
            docker rm "$CONTAINER_NAME" >/dev/null
            success "容器已删除，SSH 授权保留在 $SSH_KEY_DIR"
        else
            success "容器已停止，配置保留"
        fi
    else
        info "容器 ${CONTAINER_NAME} 不存在"
    fi
}

# === 状态 ===
show_status() {
    local running ready=true
    running=$(docker ps --format '{{.Names}}' 2>/dev/null | awk -v name="$CONTAINER_NAME" '$0 == name { n++ } END { print n+0 }')
    if [ "$running" -gt 0 ]; then
        success "容器: ${CONTAINER_NAME} 运行中"
        if ssh -i "$SSH_KEY_DIR/id_rsa" -p "$SSH_PORT" -o "UserKnownHostsFile=$SSH_KEY_DIR/known_hosts" -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=5 root@127.0.0.1 true >/dev/null 2>&1; then
            success "SSH: localhost:${SSH_PORT} 认证通过"
        else warn 'SSH: 连接或认证未通过'; ready=false; fi
        if docker exec "$CONTAINER_NAME" sh -c 'for cmd in bash ssh rsync curl; do command -v "$cmd" >/dev/null || exit 1; done; ps -p 1 -o command= -o stat= >/dev/null' >/dev/null 2>&1; then
            success '部署依赖已配齐'
        else warn '部署依赖未配齐，需要重新执行配置'; ready=false; fi
    else
        warn "容器: ${CONTAINER_NAME} 未运行"
        ready=false
    fi
    echo "SSH 密钥: ${SSH_KEY_DIR}/id_rsa"
    echo "known_hosts: ${SSH_KEY_DIR}/known_hosts"
    [[ "$ready" == true ]]
}

# === 主流程 ===
rollback_setup() {
    local status=$?
    if [[ "$status" -ne 0 && -n "$PREVIOUS_CONTAINER" ]]; then
        warn '配置失败，恢复旧容器'
        if [[ "$CREATED_CONTAINER" == true ]] && docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
            local failed_container="${CONTAINER_NAME}-failed-$(date +%Y%m%d%H%M%S)-$$"
            docker stop "$CONTAINER_NAME" >/dev/null 2>&1 || true
            docker rename "$CONTAINER_NAME" "$failed_container" || true
            warn "失败容器保留用于排查: $failed_container"
        fi
        docker rename "$PREVIOUS_CONTAINER" "$CONTAINER_NAME" && docker start "$CONTAINER_NAME" >/dev/null || error '旧容器恢复失败'
        docker exec "$CONTAINER_NAME" sh -c 'test -f /etc/ssh/deploy-test.ready || /usr/sbin/sshd' >/dev/null 2>&1 || true
    fi
}
trap rollback_setup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "$ACTION" in
    stop|uninstall)
        stop_container
        ;;
    status)
        show_status
        ;;
    setup)
        command -v ssh >/dev/null 2>&1 && command -v ssh-keygen >/dev/null 2>&1 || { error '本机需要 OpenSSH 客户端'; exit 1; }
        image="$IMAGE"
        if [ -z "$image" ]; then
            if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
                image=$(docker inspect --format '{{.Config.Image}}' "$CONTAINER_NAME")
            else image=$(detect_image); fi
            info "自动选择镜像: ${image}"
        fi
        ensure_container "$image"
        configure_ssh
        echo ""
        echo "=== 部署测试服务器就绪 ==="
        echo "容器:    ${CONTAINER_NAME}"
        echo "SSH:     localhost:${SSH_PORT} (root)"
        echo "密钥:    ${SSH_KEY_DIR}/id_rsa"
        echo "known:   ${SSH_KEY_DIR}/known_hosts"
        echo ""
        echo "应用端口: http://127.0.0.1:${APP_PORT} -> 8080"
        [[ -z "$PREVIOUS_CONTAINER" ]] || echo "回退容器: $PREVIOUS_CONTAINER (已停止)"
        ;;
esac
