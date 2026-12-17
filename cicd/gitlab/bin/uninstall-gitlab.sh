#!/usr/bin/env bash
# 卸载当前 GitLab 实例，默认保留配置和数据。
set -euo pipefail
INSTALL_DIR="${GITLAB_INSTALL_DIR:-$HOME/gitlab}" MODE=auto PURGE=false KEEP=false FORCE=false DRY_RUN=false REMOVE_IMAGES=false
error() { printf '[ERROR]  %s\n' "$*" >&2; }
help() {
    cat <<'EOF'
用法: uninstall-gitlab.sh [选项]
  -d, --dir DIR       Docker 实例目录（默认 ~/gitlab）
  --mode MODE         auto|docker|host
  --keep-data         保留配置和数据（默认）
  --purge             同时删除当前实例的配置和数据
  --remove-images     删除当前 Compose 配置使用的镜像；不强制删除共享镜像
  -f, --force         不询问卸载确认，不隐含 --purge
  --dry-run           只读预览，不停止服务、不删除文件
  -h, --help          显示帮助
Docker 操作仅限指定 Compose 项目；host 模式针对本机 Omnibus，需要 root。
EOF
}
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) help; exit 0 ;;
        -d|--dir|--mode)
            [[ $# -ge 2 && -n "$2" ]] || { error "参数缺少值: $1"; exit 2; }
            if [[ "$1" == --mode ]]; then MODE="$2"; else INSTALL_DIR="$2"; fi
            shift 2 ;;
        --purge) PURGE=true; shift ;;
        --keep-data) KEEP=true; shift ;;
        -f|--force) FORCE=true; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        --remove-images) REMOVE_IMAGES=true; shift ;;
        *) error "未知选项: $1"; exit 2 ;;
    esac
done
[[ "$MODE" == auto || "$MODE" == docker || "$MODE" == host ]] || { error '无效模式'; exit 2; }
[[ "$PURGE" != true || "$KEEP" != true ]] || { error '--purge 与 --keep-data 不能同时使用'; exit 2; }
real_path() {
    local p="$1" parent leaf
    p="${p/#\~/$HOME}"; [[ "$p" == /* ]] || p="$PWD/$p"
    if [[ -d "$p" ]]; then (cd -- "$p" && pwd -P); return; fi
    [[ ! -e "$p" && ! -L "$p" ]] || { error '目标不是可解析的目录'; return 1; }
    parent=$(real_path "$(dirname -- "$p")") || return
    leaf=$(basename -- "$p")
    case "$leaf" in .) printf '%s\n' "$parent" ;; ..) dirname -- "$parent" ;; *) printf '%s/%s\n' "${parent%/}" "$leaf" ;; esac
}
INSTALL_DIR=$(real_path "$INSTALL_DIR")
[[ "$INSTALL_DIR" != / && "$INSTALL_DIR" != "$(cd "$HOME" && pwd -P)" ]] || { error '拒绝使用根目录或主目录'; exit 2; }
probe="$INSTALL_DIR"
while [[ "$probe" != / ]]; do
    [[ ! -f "$probe/AGENTS.md" || ! -f "$probe/ai/ai-hub.sh" ]] || { error '拒绝对运维源码目录执行卸载'; exit 2; }
    probe=$(dirname -- "$probe")
done
# 不能让目标目录包含当前安装器源码，否则 purge 会连源码一并删除。
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
case "$SCRIPT_DIR/" in "$INSTALL_DIR/"*) error '目标目录包含运维脚本源码'; exit 2 ;; esac
COMPOSE_FILE=""
for name in compose.yaml compose.yml docker-compose.yml docker-compose.yaml; do
    [[ ! -f "$INSTALL_DIR/$name" ]] || { COMPOSE_FILE="$INSTALL_DIR/$name"; break; }
done
if [[ "$MODE" == auto ]]; then
    if [[ -n "$COMPOSE_FILE" ]]; then MODE=docker
    elif [[ -f /etc/gitlab/gitlab.rb ]] || command -v gitlab-ctl >/dev/null; then MODE=host
    else error '未检测到 GitLab 实例，请指定 --dir 或 --mode'; exit 1; fi
fi
if "$DRY_RUN"; then
    printf '预览: 卸载 GitLab，模式 %s，目录 %s，删除数据 %s，删除当前项目镜像 %s\n' "$MODE" "$INSTALL_DIR" "$PURGE" "$REMOVE_IMAGES"
    exit 0
fi
if ! "$FORCE"; then
    [[ -t 0 ]] || { error '非交互卸载需要 --force；删除数据仍需 --purge'; exit 2; }
    read -r -p "卸载 GitLab（删除数据: $PURGE）? [y/N]: " answer
    [[ "$answer" =~ ^[Yy]$ ]] || exit 0
fi
if [[ "$MODE" == docker ]]; then
    [[ -n "$COMPOSE_FILE" ]] || { error '指定目录没有 Compose 配置，拒绝按全局容器名卸载'; exit 1; }
    command -v docker >/dev/null || { error '需要 Docker'; exit 1; }
    if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null; then COMPOSE=(docker-compose)
    else error '需要 Compose'; exit 1; fi
    COMPOSE+=(-f "$COMPOSE_FILE" --project-directory "$INSTALL_DIR")
    services=$("${COMPOSE[@]}" config --services) || exit 1
    printf '%s\n' "$services" | grep -qx gitlab || { error '配置没有 gitlab 服务，拒绝卸载'; exit 1; }
    images=""
    if "$REMOVE_IMAGES"; then images=$("${COMPOSE[@]}" config --images | sort -u) || exit 1; fi
    args=(down); if "$PURGE"; then args+=(--volumes); fi
    "${COMPOSE[@]}" "${args[@]}"
    if "$REMOVE_IMAGES"; then
        while IFS= read -r image; do
            [[ -z "$image" ]] || docker image rm -- "$image"
        done <<< "$images"
    fi
    if "$PURGE"; then rm -rf -- "$INSTALL_DIR"; fi
else
    [[ "$(uname -s)" == Linux && "${EUID:-$(id -u)}" -eq 0 ]] || { error 'host 卸载仅支持 Linux/root'; exit 1; }
    [[ -f /etc/gitlab/gitlab.rb ]] || command -v gitlab-ctl >/dev/null || { error '未检测到 Omnibus 安装'; exit 1; }
    if command -v gitlab-ctl >/dev/null; then gitlab-ctl stop; fi
    if command -v systemctl >/dev/null && systemctl is-active --quiet gitlab-runsvdir; then
        systemctl stop gitlab-runsvdir
        systemctl disable gitlab-runsvdir
    fi
    if command -v dpkg-query >/dev/null && dpkg-query -W gitlab-ce >/dev/null 2>&1; then
        if "$PURGE"; then apt-get purge -y gitlab-ce; else apt-get remove -y gitlab-ce; fi
    elif command -v rpm >/dev/null && rpm -q gitlab-ce >/dev/null 2>&1; then
        if command -v dnf >/dev/null; then dnf remove -y gitlab-ce; else yum remove -y gitlab-ce; fi
    else error '未检测到受支持的 gitlab-ce 包，保留现有文件'; exit 1; fi
    if "$PURGE"; then rm -rf -- /etc/gitlab /var/opt/gitlab /var/log/gitlab /opt/gitlab; fi
fi
if "$PURGE"; then printf '[OK]  卸载完成，已删除当前实例数据。\n'
else printf '[OK]  卸载完成，配置和数据已保留。\n'; fi
