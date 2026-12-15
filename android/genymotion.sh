#!/usr/bin/env bash
# Genymotion(genymobile) 一键安装/更新/卸载（Linux）
# 用法:
#   sudo ./genymobile.sh install [version] [--dir /opt/genymobile]
#   sudo ./genymobile.sh update  [version]
#   ./genymobile.sh uninstall [--dir /opt/genymobile]
#   ./genymobile.sh status

set -euo pipefail

APP_NAME="genymotion"
DEFAULT_INSTALL_DIR="/opt/genymobile"
INSTALL_DIR="$DEFAULT_INSTALL_DIR"
BIN_DIR="/usr/local/bin"
DESKTOP_FILE="/usr/share/applications/genymobile-genymotion.desktop"
USER_DESKTOP_FILE="$HOME/.local/share/applications/genymobile-genymotion.desktop"
DEFAULT_VERSION="3.8.0"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info(){ echo -e "${BLUE}[INFO]${NC} $*"; }
ok(){ echo -e "${GREEN}[OK]${NC} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $*"; }
err(){ echo -e "${RED}[ERR]${NC} $*" >&2; }

have_cmd(){ command -v "$1" >/dev/null 2>&1; }

need_root(){
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    err "需要 root 权限: sudo $0 $*"
    exit 1
  fi
}

detect_arch(){
  case "$(uname -m)" in
    x86_64|amd64) echo "x86_64" ;;
    aarch64|arm64) echo "aarch64" ;;
    *) err "不支持的架构: $(uname -m)"; exit 1 ;;
  esac
}

download(){
  local url="$1" out="$2"
  info "下载: $url"
  if have_cmd curl; then
    curl -fL --retry 3 -o "$out" "$url"
  elif have_cmd wget; then
    wget -O "$out" "$url"
  else
    err "缺少 curl/wget"; exit 1
  fi
}

# 自动发现安装目录（支持非默认位置）
discover_install_dirs(){
  local dirs=()
  [[ -d "$INSTALL_DIR" ]] && dirs+=("$INSTALL_DIR")
  [[ -d "$DEFAULT_INSTALL_DIR" && "$DEFAULT_INSTALL_DIR" != "$INSTALL_DIR" ]] && dirs+=("$DEFAULT_INSTALL_DIR")
  # 从可执行文件反推
  local bin
  for bin in genymotion genymotion-player genymotion-shell; do
    local p
    p=$(command -v "$bin" 2>/dev/null || true)
    if [[ -n "$p" && -e "$p" ]]; then
      local real; real=$(readlink -f "$p" 2>/dev/null || echo "$p")
      local d; d=$(dirname "$real")
      [[ -d "$d" ]] && dirs+=("$d")
    fi
    # 常见位置
    for p in "$BIN_DIR/$bin" "/usr/bin/$bin"; do
      if [[ -e "$p" ]]; then
        local real; real=$(readlink -f "$p" 2>/dev/null || echo "$p")
        local d; d=$(dirname "$real")
        [[ -d "$d" ]] && dirs+=("$d")
      fi
    done
  done
  # 去重
  local seen=" " d
  for d in "${dirs[@]:-}"; do
    [[ -z "$d" ]] && continue
    case "$seen" in *" $d "*) ;; *) echo "$d"; seen="$seen$d ";; esac
  done
}

installed_version(){
  local dir
  for dir in $(discover_install_dirs); do
    if [[ -f "$dir/.genymotion-version" ]]; then cat "$dir/.genymotion-version"; return; fi
    # 尝试从 binary 属性/字符串猜测
    if [[ -x "$dir/genymotion" ]]; then
      local v
      v=$("$dir/genymotion" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
      if [[ -n "$v" ]]; then echo "$v"; return; fi
    fi
  done
  # 从安装包文件名猜测
  local binfile
  for binfile in "$INSTALL_DIR"/genymotion-*-linux_*.bin "$DEFAULT_INSTALL_DIR"/genymotion-*-linux_*.bin; do
    if [[ -f "$binfile" ]]; then
      basename "$binfile" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
      return
    fi
  done
  echo "unknown"
}

resolve_version(){
  local v="${1:-$DEFAULT_VERSION}"
  echo "$v"
}

candidate_urls(){
  local v="$1" arch="$2"
  # 官方下载地址格式（可能随版本变动，提供多个候选）
  echo "https://dl.genymotion.com/releases/genymotion-${v}/genymotion-${v}-linux_${arch}.bin"
  echo "https://dl.genymotion.com/releases/genymotion-${v}/genymotion-${v}-linux_x64.bin"
}

pick_url(){
  local v="$1" arch="$2" url
  while IFS= read -r url; do
    [[ -z "$url" ]] && continue
    if have_cmd curl; then
      if curl -fsI -L "$url" >/dev/null 2>&1; then echo "$url"; return 0; fi
    else
      if wget --spider -q "$url" >/dev/null 2>&1; then echo "$url"; return 0; fi
    fi
  done < <(candidate_urls "$v" "$arch")
  return 1
}

do_install(){
  need_root install "$@"
  local ver_arg="${1:-}" local_file="${2:-}"
  local version arch url tmp installer

  if [[ -n "$ver_arg" && -f "$ver_arg" ]]; then
    installer="$ver_arg"
    version=$(basename "$installer" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    [[ -z "$version" ]] && version="manual"
  elif [[ -n "$local_file" && -f "$local_file" ]]; then
    installer="$local_file"
    version="$ver_arg"
  else
    arch=$(detect_arch)
    version=$(resolve_version "$ver_arg")
    info "目标版本: $version  架构: $arch"
    if url=$(pick_url "$version" "$arch"); then
      tmp=$(mktemp -d)
      trap 'rm -rf "${tmp:-}"' RETURN
      installer="$tmp/$(basename "$url")"
      download "$url" "$installer"
    else
      err "未找到 Genymotion v${version} 下载地址。"
      err "可手动指定本地安装包: sudo $0 install /path/to/genymotion-${version}-linux_x64.bin"
      err "官方下载页: https://www.genymotion.com/product-desktop/download/"
      exit 1
    fi
  fi

  chmod +x "$installer"
  mkdir -p "$INSTALL_DIR"
  info "安装到 $INSTALL_DIR ..."
  # Genymotion .bin 安装器支持 -d <dir> (非交互 yes)
  if "$installer" --help 2>&1 | grep -q -- '-d'; then
    # 常见：yes | ./genymotion.bin -d /opt/genymobile
    printf 'y\n' | "$installer" -d "$INSTALL_DIR" || yes | "$installer" -d "$INSTALL_DIR"
  else
    # 尝试静默安装
    yes | "$installer" -d "$INSTALL_DIR" 2>/dev/null || "$installer" -d "$INSTALL_DIR"
  fi

  # 有的安装器会在目标下再创建 genymotion 子目录
  local app_dir="$INSTALL_DIR"
  if [[ ! -x "$app_dir/genymotion" && -x "$app_dir/genymotion/genymotion" ]]; then
    app_dir="$app_dir/genymotion"
  fi

  # 建立软链接
  for bin in genymotion genymotion-player genymotion-shell gmtool; do
    if [[ -x "$app_dir/$bin" ]]; then
      ln -sfn "$app_dir/$bin" "$BIN_DIR/$bin"
      info "链接 $BIN_DIR/$bin -> $app_dir/$bin"
    fi
  done

  echo "$version" > "$app_dir/.genymotion-version"
  [[ "$app_dir" != "$INSTALL_DIR" ]] && echo "$version" > "$INSTALL_DIR/.genymotion-version"
  ok "Genymotion ${version} 安装完成 ($app_dir)"
}

do_update(){
  info "更新 Genymotion（将重新安装目标版本）..."
  do_install "$@"
}

remove_links_pointing_to(){
  local target_dir="$1"
  local bin
  for bin in genymotion genymotion-player genymotion-shell gmtool; do
    local p="$BIN_DIR/$bin"
    if [[ -L "$p" ]]; then
      local real; real=$(readlink -f "$p" 2>/dev/null || true)
      if [[ "$real" == "$target_dir"* ]]; then
        rm -f "$p"
        info "已移除链接 $p"
      fi
    elif [[ -f "$p" ]]; then
      # 非链接但属于该目录
      local real; real=$(readlink -f "$p" 2>/dev/null || true)
      if [[ "$real" == "$target_dir"* ]]; then
        rm -f "$p"
        info "已移除 $p"
      fi
    fi
  done
}

do_uninstall(){
  local removed=0
  local dir
  # 允许指定 --dir
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--dir) INSTALL_DIR="$2"; shift 2 ;;
      *) shift ;;
    esac
  done

  for dir in $(discover_install_dirs); do
    [[ -d "$dir" ]] || continue
    info "发现安装目录: $dir"
    remove_links_pointing_to "$dir"
    # 同时清理指向该目录的 /usr/local/bin 链接
    for bin in genymotion genymotion-player genymotion-shell gmtool; do
      local p="$BIN_DIR/$bin"
      if [[ -L "$p" ]]; then
        local real; real=$(readlink -f "$p" 2>/dev/null || true)
        if [[ "$real" == "$dir"* ]]; then rm -f "$p"; info "已移除链接 $p"; fi
      fi
    done

    if rm -rf "$dir" 2>/dev/null; then
      ok "已删除 $dir"
      removed=1
    elif [[ -w "$dir" ]]; then
      # 目录可写但父目录不可写：清空内容，尽量移除空目录
      find "$dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
      rmdir "$dir" 2>/dev/null && ok "已删除 $dir" || warn "已清空 $dir 内容，但无权限删除目录本身(父目录不可写)，可执行: sudo rmdir $dir"
      removed=1
    else
      if have_cmd sudo && sudo -n rm -rf "$dir" 2>/dev/null; then
        ok "已删除 $dir (sudo)"
        removed=1
      else
        err "无权限删除 $dir，请使用 sudo: sudo $0 uninstall --dir $dir"
      fi
    fi
  done

  # 清理遗留安装包（如 /opt/genymobile/genymotion-*.bin）
  local parent
  for parent in "$INSTALL_DIR" "$DEFAULT_INSTALL_DIR"; do
    if [[ -d "$parent" ]]; then
      # 若目录为空则删除
      rmdir "$parent" 2>/dev/null && info "已移除空目录 $parent" && removed=1 || true
    fi
  done

  # 桌面快捷方式
  for f in "$DESKTOP_FILE" "$USER_DESKTOP_FILE" "$HOME/.local/share/applications/genymotion.desktop" /usr/share/applications/genymotion.desktop; do
    if [[ -e "$f" ]]; then
      if [[ -w "$f" ]]; then rm -f "$f"; else sudo -n rm -f "$f" 2>/dev/null || true; fi
      [[ ! -e "$f" ]] && info "已移除 $f" && removed=1
    fi
  done

  # 用户数据提示（不自动删）
  for d in "$HOME/.Genymobile" "$HOME/.config/Genymobile"; do
    [[ -e "$d" ]] && warn "残留用户数据(未删除): $d"
  done

  if [[ $removed -eq 1 ]]; then ok "Genymotion 已卸载"; else warn "未发现 Genymotion 安装痕迹"; fi
}

do_status(){
  echo "Genymotion 状态:"
  echo "  版本: $(installed_version)"
  echo "  发现的安装目录:"
  local d found=0
  while IFS= read -r d; do
    [[ -z "$d" ]] && continue
    echo "    - $d"; found=1
  done < <(discover_install_dirs)
  [[ $found -eq 0 ]] && echo "    (无)"
  echo "  命令:"
  for bin in genymotion genymotion-player genymotion-shell; do
    local p; p=$(command -v "$bin" 2>/dev/null || true)
    if [[ -n "$p" ]]; then echo "    - $bin -> $(readlink -f "$p" 2>/dev/null || echo "$p")"; else echo "    - $bin: 未找到"; fi
  done
  if pgrep -fa genymotion >/dev/null 2>&1; then echo "  进程: 运行中"; else echo "  进程: 未运行"; fi
}

usage(){
  cat <<EOF
用法: $0 <install|update|uninstall|status> [args]
  install [version] [local.bin]   安装(默认 ${DEFAULT_VERSION})，可指定本地 .bin
  update  [version]               更新到指定版本
  uninstall [--dir DIR]           卸载(自动发现，支持 --dir)
  status                          查看状态

示例:
  sudo $0 install 3.8.0
  sudo $0 install /path/genymotion-3.8.0-linux_x64.bin
  $0 uninstall --dir /opt/genymobile
EOF
}

main(){
  local cmd="${1:-status}"; shift || true
  case "$cmd" in
    install) do_install "$@" ;;
    update)  do_update "$@" ;;
    uninstall|remove) do_uninstall "$@" ;;
    status) do_status "$@" ;;
    -h|--help|help) usage ;;
    *) err "未知命令: $cmd"; usage; exit 1 ;;
  esac
}
main "$@"
