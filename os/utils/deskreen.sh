#!/usr/bin/env bash
# Deskreen 一键安装/更新/卸载（Linux）
# 用法:
#   sudo ./deskreen.sh install [version]
#   sudo ./deskreen.sh update  [version]
#   sudo ./deskreen.sh uninstall
#   ./deskreen.sh status

set -euo pipefail

APP_NAME="deskreen"
INSTALL_DIR="/opt/Deskreen"
BIN_LINK="/usr/local/bin/deskreen"
DESKTOP_FILE="/usr/share/applications/deskreen.desktop"
REPO="pavlobu/deskreen"
DEFAULT_VERSION="" # 空=自动获取最新

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info(){ echo -e "${BLUE}[INFO]${NC} $*"; }
ok(){ echo -e "${GREEN}[OK]${NC} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $*"; }
err(){ echo -e "${RED}[ERR]${NC} $*" >&2; }

need_root(){
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    err "需要 root 权限，请使用: sudo $0 $*"
    exit 1
  fi
}

detect_arch(){
  local m; m=$(uname -m)
  case "$m" in
    x86_64|amd64) echo "x86_64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) err "不支持的架构: $m"; exit 1 ;;
  esac
}

have_cmd(){ command -v "$1" >/dev/null 2>&1; }

fetch_latest_version(){
  # 从 GitHub API 获取最新 tag（无需鉴权；失败则返回空）
  local api="https://api.github.com/repos/${REPO}/releases/latest"
  local v=""
  if have_cmd curl; then
    v=$(curl -fsSL "$api" 2>/dev/null | grep -oE '"tag_name"\s*:\s*"v?[^"]+"' | head -1 | sed -E 's/.*"v?([^"]+)".*/\1/') || true
  elif have_cmd wget; then
    v=$(wget -qO- "$api" 2>/dev/null | grep -oE '"tag_name"\s*:\s*"v?[^"]+"' | head -1 | sed -E 's/.*"v?([^"]+)".*/\1/') || true
  fi
  echo "$v"
}

download(){
  local url="$1" out="$2"
  info "下载: $url"
  if have_cmd curl; then
    curl -fL --connect-timeout 10 --max-time 300 --retry 2 -o "$out" "$url"
  elif have_cmd wget; then
    wget --timeout=30 --tries=3 -O "$out" "$url"
  else
    err "缺少 curl/wget"; exit 1
  fi
}

installed_version(){
  # 优先从 package.json / app.asar 名称无法可靠取版本；用 dpkg 或目录时间/记录文件
  if [[ -f "$INSTALL_DIR/.deskreen-version" ]]; then
    cat "$INSTALL_DIR/.deskreen-version"
    return
  fi
  if dpkg -l 2>/dev/null | awk '$1=="ii" && $2=="deskreen"{print $3}' | grep -q .; then
    dpkg -l 2>/dev/null | awk '$1=="ii" && $2=="deskreen"{print $3; exit}'
    return
  fi
  echo "unknown"
}

resolve_version(){
  local v="${1:-$DEFAULT_VERSION}"
  if [[ -z "$v" ]]; then
    v=$(fetch_latest_version)
  fi
  if [[ -z "$v" ]]; then
    # 回退到一个已知可用版本（pavlobu/deskreen 常见发布）
    v="2.0.4"
    warn "无法自动获取最新版本，回退到 v${v}（可手动指定版本）" >&2
  fi
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)+([._+-][A-Za-z0-9.-]+)?$ ]] || { err '版本号格式无效'; return 1; }
  echo "$v"
}

# Deskreen 发布资产命名不完全稳定：尝试几种模式
candidate_urls(){
  local v="$1" arch="$2"
  local base="https://github.com/${REPO}/releases/download/v${v}"
  local base2="https://github.com/${REPO}/releases/download/${v}"
  # 常见命名
  echo "${base}/Deskreen-${v}-linux-${arch}.AppImage"
  echo "${base2}/Deskreen-${v}-linux-${arch}.AppImage"
  if [[ "$arch" == x86_64 ]]; then
    echo "${base}/Deskreen-${v}.AppImage"
    echo "${base}/Deskreen-${v}-x86_64.AppImage"
    echo "${base}/deskreen_${v}_amd64.deb"
    echo "${base2}/Deskreen-${v}.AppImage"
    echo "${base2}/deskreen_${v}_amd64.deb"
  else
    echo "${base}/deskreen_${v}_arm64.deb"
    echo "${base2}/deskreen_${v}_arm64.deb"
  fi
}

pick_url(){
  local v="$1" arch="$2" url
  while IFS= read -r url; do
    [[ -z "$url" ]] && continue
    # 用 HEAD 探测
    if have_cmd curl; then
      if curl -fsI -L --connect-timeout 5 --max-time 15 "$url" >/dev/null 2>&1; then echo "$url"; return 0; fi
    else
      if wget --spider -q --timeout=15 --tries=1 "$url" >/dev/null 2>&1; then echo "$url"; return 0; fi
    fi
  done < <(candidate_urls "$v" "$arch")
  return 1
}

install_from_deb(){
  local deb="$1"
  info "使用 dpkg 安装 deb 包..."
  dpkg -i "$deb" || apt-get -f install -y
}

install_from_appimage(){
  local img="$1" v="$2"
  mkdir -p "$INSTALL_DIR"
  # 清理旧 AppImage/文件（保留目录本身）
  find "$INSTALL_DIR" -maxdepth 1 -type f -name '*.AppImage' -delete 2>/dev/null || true
  local target="$INSTALL_DIR/Deskreen-${v}.AppImage"
  cp "$img" "$target"
  chmod +x "$target"
  ln -sfn "$target" "$INSTALL_DIR/Deskreen.AppImage"
  ln -sfn "$INSTALL_DIR/Deskreen.AppImage" "$BIN_LINK"
  cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Name=Deskreen
Exec=$INSTALL_DIR/Deskreen.AppImage --no-sandbox %U
Terminal=false
Type=Application
Icon=deskreen
Categories=Utility;Network;
Comment=Turn any device into a secondary screen
EOF
  echo "$v" > "$INSTALL_DIR/.deskreen-version"
  ok "已安装 Deskreen v${v} -> $INSTALL_DIR"
}

install_portable_tarball_fallback(){
  # 当 release 资产不可用时，提示用户手动提供包；同时支持本地文件路径作为第2参数
  local src="${1:-}"
  if [[ -n "$src" && -f "$src" ]]; then
    local v="${2:-manual}"
    mkdir -p "$INSTALL_DIR"
    case "$src" in
      *.AppImage)
        find "$INSTALL_DIR" -maxdepth 1 -type f -name '*.AppImage' -delete 2>/dev/null || true
        cp "$src" "$INSTALL_DIR/$(basename "$src")"
        chmod +x "$INSTALL_DIR/$(basename "$src")"
        ln -sfn "$INSTALL_DIR/$(basename "$src")" "$INSTALL_DIR/Deskreen.AppImage"
        ln -sfn "$INSTALL_DIR/Deskreen.AppImage" "$BIN_LINK"
        echo "$v" > "$INSTALL_DIR/.deskreen-version"
        ok "已从本地 AppImage 安装: $src"
        return 0
        ;;
      *.deb)
        dpkg -i "$src" || apt-get -f install -y
        ok "已从本地 deb 安装: $src"
        return 0
        ;;
      *.tar.gz|*.tgz)
        rm -rf "$INSTALL_DIR"
        mkdir -p "$INSTALL_DIR"
        tar -xzf "$src" -C "$INSTALL_DIR" --strip-components=1 || tar -xzf "$src" -C "$INSTALL_DIR"
        chmod +x "$INSTALL_DIR/deskreen" 2>/dev/null || true
        ln -sfn "$INSTALL_DIR/deskreen" "$BIN_LINK"
        echo "$v" > "$INSTALL_DIR/.deskreen-version"
        ok "已从本地 tarball 安装: $src"
        return 0
        ;;
      *) err "不支持的安装包格式: $src"; return 1 ;;
    esac
  fi
  return 1
}

do_install(){
  need_root install "$@"
  local ver_arg="${1:-}"
  local local_file="${2:-}"
  if [[ -n "$local_file" || ( -n "$ver_arg" && -f "$ver_arg" ) ]]; then
    # 支持: install /path/to/file  或 install version /path/to/file
    local src="$ver_arg" ver="manual"
    if [[ -n "$local_file" ]]; then src="$local_file"; ver="$ver_arg"; fi
    install_portable_tarball_fallback "$src" "$ver"
    return
  fi
  local arch version url tmp
  arch=$(detect_arch)
  version=$(resolve_version "$ver_arg")
  info "目标版本: $version  架构: $arch"

  if url=$(pick_url "$version" "$arch"); then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' RETURN
    local fname; fname=$(basename "$url")
    download "$url" "$tmp/$fname"
    case "$fname" in
      *.deb) install_from_deb "$tmp/$fname"; echo "$version" > "$INSTALL_DIR/.deskreen-version" 2>/dev/null || true ;;
      *.AppImage) install_from_appimage "$tmp/$fname" "$version" ;;
      *) err "未知包类型: $fname"; exit 1 ;;
    esac
  else
    err "未找到可用的 Deskreen v${version} 发布资产。"
    err "可手动指定本地包: sudo $0 install /path/to/Deskreen.AppImage|.deb|.tar.gz"
    err "或检查网络/版本号: https://github.com/${REPO}/releases"
    exit 1
  fi
}

do_update(){
  need_root update "$@"
  local ver="${1:-}"
  local cur; cur=$(installed_version)
  info "当前版本: $cur"
  do_install "$ver"
}

do_uninstall(){
  local removed=0
  # 仅在需要时提权
  local need=0
  if dpkg -l 2>/dev/null | awk '$1=="ii" && $2=="deskreen"{found=1} END{exit !found}'; then need=1; fi
  if [[ -d "$INSTALL_DIR" || -e "$BIN_LINK" || -e "$DESKTOP_FILE" ]]; then
    if [[ -d "$INSTALL_DIR" && ! -w "$INSTALL_DIR" ]] || [[ -e "$BIN_LINK" && ! -w "$(dirname "$BIN_LINK")" ]] || [[ -e "$DESKTOP_FILE" && ! -w "$(dirname "$DESKTOP_FILE")" ]]; then
      need=1
    fi
  fi
  if [[ $need -eq 1 ]]; then need_root uninstall; fi

  # dpkg 安装的情况
  if dpkg -l 2>/dev/null | awk '$1=="ii" && $2=="deskreen"{found=1} END{exit !found}'; then
    info "检测到 dpkg 安装的 deskreen，使用 apt 卸载..."
    apt-get remove -y deskreen || dpkg -r deskreen || true
    removed=1
  fi

  # 便携/手工安装
  if [[ -d "$INSTALL_DIR" ]]; then
    info "删除 $INSTALL_DIR ..."
    rm -rf "$INSTALL_DIR"
    removed=1
  fi

  if [[ -L "$BIN_LINK" || -f "$BIN_LINK" ]]; then
    rm -f "$BIN_LINK"
    info "已移除 $BIN_LINK"
    removed=1
  fi
  if [[ -f "$DESKTOP_FILE" ]]; then
    rm -f "$DESKTOP_FILE"
    info "已移除 $DESKTOP_FILE"
    removed=1
  fi

  # 用户残留（仅提示，不自动删 home 数据）
  local user_dirs=("$HOME/.config/Deskreen" "$HOME/.config/deskreen")
  for d in "${user_dirs[@]}"; do
    [[ -e "$d" ]] && warn "残留用户数据(未删除): $d"
  done

  if [[ $removed -eq 1 ]]; then
    ok "Deskreen 已卸载"
  else
    warn "未发现 Deskreen 安装"
  fi
}

do_status(){
  echo "Deskreen 状态:"
  echo "  安装目录: $INSTALL_DIR $([[ -d $INSTALL_DIR ]] && echo '[存在]' || echo '[不存在]')"
  echo "  版本: $(installed_version)"
  echo "  二进制链接: $BIN_LINK $([[ -e $BIN_LINK ]] && echo '-> '$(readlink -f "$BIN_LINK" 2>/dev/null || true) || echo '[不存在]')"
  echo "  dpkg: $(dpkg -l 2>/dev/null | awk '$1=="ii" && $2=="deskreen"{print $3; found=1} END{if(!found) print "未安装"}')"
  if pgrep -fa deskreen >/dev/null 2>&1; then
    echo "  进程: 运行中"
    pgrep -fa deskreen | sed 's/^/    /'
  else
    echo "  进程: 未运行"
  fi
}

usage(){
  cat <<EOF
用法: $0 <install|update|uninstall|status> [version] [local-package]
  install [version]            安装指定版本(默认自动获取最新)
  install /path/to/pkg         从本地 .AppImage/.deb/.tar.gz 安装
  update  [version]            更新到指定/最新版本
  uninstall                    卸载 Deskreen(保留用户配置数据)
  status                       查看状态
EOF
}

main(){
  local cmd="${1:-status}"; shift || true
  case "$cmd" in
    install) do_install "$@" ;;
    update) do_update "$@" ;;
    uninstall|remove) do_uninstall "$@" ;;
    status) do_status "$@" ;;
    -h|--help|help) usage ;;
    *) err "未知命令: $cmd"; usage; exit 1 ;;
  esac
}
main "$@"
