#!/usr/bin/env bash
# freecode 桌面版 App 安装生命周期脚本
#
# freecode（freecode.sh）是一个免费 AI 编码代理：从第一行代码到"做完所有事"。
# 桌面版下载地址为 SPA 路由（/download/darwin-arm64 等），脚本会通过页面解析拿到真实下载链接。
# macOS 仅 Apple Silicon（M1+）；Intel Mac 与 Windows/Linux 各有独立安装路径，按平台分支处理。
# 设计边界：
#   - 仅 macOS / Linux（Windows 安装器为 NSIS exe，本脚本暂以 macOS/Linux 为主，Windows 用 curl 兜底下载）
#   - 商业 SaaS 桌面 App，不托管账号、Token 或订阅状态；免费额度有限（约 3 次/天，看 sponsor）
#   - 安装与卸载只处理 App 包本身，不处理登录、models 配置等账户状态。

set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
while [ -L "$SCRIPT_PATH" ]; do
  SCRIPT_PATH="$(readlink "$SCRIPT_PATH")"
done
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"

die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
ok()   { printf '[INFO]   %s\n' "$*"; }
warn() { printf '[WARN]   %s\n' "$*" >&2; }
has()  { command -v "$1" >/dev/null 2>&1; }

VERSION_FILE="${FREECODE_VERSION_FILE:-$HOME/.config/ai-hub/freecode-version}"
DOWNLOAD_DIR="${FREECODE_DOWNLOAD_DIR:-$HOME/Downloads}"
APP_NAME="${FREECODE_APP_NAME:-freecode}.app"
APP_DIR="${FREECODE_APP_DIR:-/Applications/$APP_NAME}"

# 下载源：
#   - macOS / Windows: SPA 路由，由页面解析拿到真实下载 URL
#   - Linux .deb: https://releases.freecode.sh/native/desktop-linux/
OFFICIAL_BASE="${FREECODE_OFFICIAL_BASE:-https://freecode.sh}"
RELEASES_BASE="${FREECODE_RELEASES_BASE:-https://releases.freecode.sh}"

# 运行时解析后填充
DOWNLOAD_URL=""
EXPECTED_VERSION=""
DOWNLOADED_PKG=""
DOWNLOADED_IS_LOCAL=false

mkdir -p "$(dirname "$VERSION_FILE")" 2>/dev/null || true

usage() {
  cat <<EOF
freecode 桌面版 App 安装管理（freecode.sh）

用法: $(basename "$0") <命令> [选项]

命令:
  install        下载并安装 freecode 桌面版 App（幂等；版本一致时跳过）
                 --force 强制重装
  update         版本不一致时重新安装
  status         查看安装状态、版本与使用说明
  uninstall      卸载 App（需确认；--yes 跳过确认）

环境变量:
  FREECODE_DOWNLOAD_URL      安装包地址或本地文件路径（默认官方端点动态解析）
  FREECODE_OFFICIAL_BASE     官方下载基址，默认 https://freecode.sh
  FREECODE_RELEASES_BASE     releases 域名基址（Linux .deb），默认 https://releases.freecode.sh
  FREECODE_DOWNLOAD_DIR      下载目录，默认 \$HOME/Downloads
  FREECODE_APP_NAME          App 名称，默认 freecode.app
  FREECODE_APP_DIR           安装目录，默认 /Applications
  FREECODE_VERIFY_DMG        设为 0 跳过 DMG 校验和检查，默认 1
  FREECODE_VERSION_FILE      版本记录文件，默认 ~/.config/ai-hub/freecode-version
EOF
}

detect_os() {
  case "$(uname -s)" in
    Darwin)    printf 'darwin' ;;
    Linux)     printf 'linux' ;;
    MINGW*|MSYS*|CYGWIN*) printf 'windows' ;;
    *)         die "不支持的平台: $(uname -s)" ;;
  esac
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  printf 'x64' ;;
    arm64|aarch64) printf 'arm64' ;;
    *)             die "不支持的 CPU 架构: $(uname -m)" ;;
  esac
}

detect_platform() {
  OS="$(detect_os)"
  ARCH="$(detect_arch)"
}

# 从下载 URL 提取版本号
version_from_url() {
  local name="${1##*/}"
  printf '%s' "$name" | sed -nE 's/^[^_-]+-freecode-desktop-?([0-9]+\.[0-9]+\.[0-9]+).*$/\1/p'
}

# 从 SPA 下载页解析真实下载 URL（HTML 里 embed 的真实链接）
resolve_download_url() {
  local override="${FREECODE_DOWNLOAD_URL:-}"
  if [ -n "$override" ]; then
    DOWNLOAD_URL="$override"
    EXPECTED_VERSION="$(version_from_url "$override" || true)"
    ok "使用指定安装包地址: $DOWNLOAD_URL"
    return 0
  fi
  detect_platform
  local endpoint=""
  if [ "$OS" = "linux" ]; then
    endpoint="${RELEASES_BASE}/native/desktop-linux/freecode-desktop-${ARCH}.deb"
  else
    endpoint="${OFFICIAL_BASE}/download/${OS}-${ARCH}"
  fi
  ok "解析官方下载地址: $endpoint"
  # curl 获取页面头部（不下载整个文件）
  local head
  head="$(curl -sSIL --retry 2 --connect-timeout 15 --max-time 30 "${endpoint}" 2>/dev/null || true)"
  [ -n "$head" ] || die "无法解析官方下载地址（$endpoint）；可设 FREECODE_DOWNLOAD_URL 指向本地或指定安装包"
  # 尝试从页面 body 提取真实下载链接（data-url / href / download）
  local body
  body="$(curl -sL --retry 2 --connect-timeout 15 --max-time 60 "${endpoint}" 2>/dev/null || true)"
  if [ -n "$body" ]; then
    local real=""
    real="$(printf '%s' "$body" | grep -oiE '(https?://[^"''\s<>]+freecode[^"''\s<>]*\.(dmg|deb|exe|AppImage))' | head -1 || true)"
    if [ -n "$real" ]; then
      DOWNLOAD_URL="$real"
      EXPECTED_VERSION="$(version_from_url "$real" || true)"
      ok "已解析下载链接: $DOWNLOAD_URL"
      return 0
    fi
    # 次选：路径形似 releases.freecode.sh/.../freecode-desktop-<ver>.dmg
    real="$(printf '%s' "$body" | grep -oiE 'releases\.freecode\.sh/[^"''\s<>]*freecode-desktop-[0-9][^"''\s<>]*\.(dmg|deb)' | head -1 || true)"
    if [ -n "$real" ]; then
      DOWNLOAD_URL="$real"
      EXPECTED_VERSION="$(version_from_url "$real" || true)"
      ok "已解析下载链接: $DOWNLOAD_URL"
      return 0
    fi
  fi
  # 兜底：按已知路径拼（Chrome/Edge 可能携带下载链接到 referer）
  if [ "$OS" = "linux" ]; then
    DOWNLOAD_URL="${RELEASES_BASE}/native/desktop-linux/freecode-desktop-${ARCH}.deb"
  else
    DOWNLOAD_URL="${OFFICIAL_BASE}/download/${OS}-${ARCH}"
  fi
  EXPECTED_VERSION="$(version_from_url "$DOWNLOAD_URL" || true)"
  [ -n "$EXPECTED_VERSION" ] || die "无法从官方地址解析版本号: $DOWNLOAD_URL"
  ok "官方稳定版: ${EXPECTED_VERSION} (${OS}-${ARCH})"
}

# 完整性校验：目录存在不算安装，必须能读出版本且可执行、资源齐备
app_version() {
  local app="$1"
  [ -d "$app" ] || return 1
  [ -f "$app/Contents/Info.plist" ] || return 1
  [ -x "$app/Contents/MacOS/${APP_NAME#.}" ] || return 1
  [ -f "$app/Contents/Resources/app.asar" ] || [ -d "$app/Contents/_CodeSignature" ] || return 1
  plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist" 2>/dev/null
}

find_installed_app() {
  local c
  for c in "$APP_DIR" "$HOME/Applications/$APP_NAME"; do
    [ -n "$c" ] || continue
    if app_version "$c" >/dev/null 2>&1; then
      printf '%s' "$c"
      return 0
    fi
  done
  return 1
}

resolve_install_dir() {
  if [ -n "${FREECODE_APP_DIR:-}" ]; then
    APP_DIR="$FREECODE_APP_DIR"
    return 0
  fi
  local existing=""
  existing="$(find_installed_app || true)"
  if [ -n "$existing" ]; then
    APP_DIR="$existing"
  elif [ -w /Applications ]; then
    APP_DIR="/Applications/$APP_NAME"
  else
    APP_DIR="$HOME/Applications/$APP_NAME"
  fi
}

write_version_file() {
  local ver="$1"
  printf '%s\t%s\n' "$ver" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$VERSION_FILE"
  chmod 600 "$VERSION_FILE" 2>/dev/null || true
}

stat_size() {
  stat -f %z "$1" 2>/dev/null || stat -c %s "$1" 2>/dev/null || printf '0'
}

validate_package() {
  local file="$1" ext="$2"
  [ -f "$file" ] || die "下载文件不存在: $file"
  local size
  size="$(stat_size "$file")"
  [ "$size" -ge 10485760 ] || die "安装包过小 ($size 字节)，可能是 404/错误页: $file"
  case "$ext" in
    dmg)
      has hdiutil || die "缺少 hdiutil，无法校验 dmg 安装包"
      if [ "${FREECODE_VERIFY_DMG:-1}" = "1" ]; then
        hdiutil verify "$file" >/dev/null 2>&1 || die "DMG 校验和不匹配: $file"
      fi
      ;;
    deb)
      has dpkg >/dev/null 2>&1 || has rpm >/dev/null 2>&1 || true
      ;;
    exe)
      ;;
    AppImage)
      has unzip >/dev/null 2>&1 || true
      ;;
  esac
}

# 下载安装包：adl 优先（仅传 URL 与下载目录，文件名取 URL 末段），不建临时目录/随机文件
do_download() {
  local pkg_path="" pkg_name
  if [ -f "$DOWNLOAD_URL" ]; then
    DOWNLOADED_PKG="$DOWNLOAD_URL"
    DOWNLOADED_IS_LOCAL=true
    ok "使用本地安装包: $DOWNLOAD_URL"
    validate_package "$DOWNLOADED_PKG" "$(echo "${DOWNLOADED_PKG##*/}" | sed -nE 's/.*\.(dmg|deb|exe|AppImage)$/\1/p')"
    return 0
  fi
  pkg_name="${DOWNLOAD_URL##*/}"
  [[ "$pkg_name" == *.* && "$pkg_name" != *"/"* ]] || die "无法从链接推导安装包文件名: $DOWNLOAD_URL"
  mkdir -p "$DOWNLOAD_DIR" || die "无法创建下载目录: $DOWNLOAD_DIR"
  pkg_path="$DOWNLOAD_DIR/$pkg_name"

  ok "开始下载 ..."
  local url_norm="${DOWNLOAD_URL/#$OFFICIAL_BASE/$OFFICIAL_BASE}"
  url_norm="${url_norm/#$RELEASES_BASE/$RELEASES_BASE}"
  if has adl; then
    if (unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; export no_proxy='*'; ADL_QUIET=1 adl "$DOWNLOAD_URL" "$DOWNLOAD_DIR" "$pkg_name") \
       || ADL_QUIET=1 adl "$DOWNLOAD_URL" "$DOWNLOAD_DIR" "$pkg_name"; then
      ok "已通过 adl 下载"
    else
      die "下载失败: $DOWNLOAD_URL（网络或代理异常，可设 FREECODE_DOWNLOAD_URL 指向本地安装包）"
    fi
  elif curl -fsSL --retry 3 --connect-timeout 30 --max-time 3600 --noproxy '*' -o "$pkg_path" "$DOWNLOAD_URL" 2>/dev/null; then
    ok "已通过 curl 下载"
  else
    die "下载失败: $DOWNLOAD_URL（网络不可达或链接错误，可设 FREECODE_DOWNLOAD_URL 指向本地安装包）"
  fi
  DOWNLOADED_PKG="$pkg_path"
  DOWNLOADED_IS_LOCAL=false
  validate_package "$DOWNLOADED_PKG" "$(echo "${DOWNLOADED_PKG##*/}" | sed -nE 's/.*\.(dmg|deb|exe|AppImage)$/\1/p')"
}

do_install() {
  local force=false
  for f in "$@"; do case "$f" in --force) force=true;; esac; done

  resolve_download_url
  resolve_install_dir

  # 幂等预检：已安装且版本一致则跳过
  local installed_ver=""
  [ -d "$APP_DIR" ] && installed_ver="$(app_version "$APP_DIR" 2>/dev/null || true)"
  if [ "$force" != true ] && [ -n "$installed_ver" ] && [ "$installed_ver" = "$EXPECTED_VERSION" ]; then
    ok "已安装 ($EXPECTED_VERSION)，跳过"
    echo "安装目录: $APP_DIR"
    echo "版本: $installed_ver"
    return 0
  fi
  if [ -n "$installed_ver" ]; then
    ok "当前版本 ${installed_ver}，目标版本 ${EXPECTED_VERSION}，开始更新"
  else
    echo "正在安装 freecode 桌面版 App ($EXPECTED_VERSION) ..."
  fi
  echo "  链接: $DOWNLOAD_URL"
  echo "  目录: $APP_DIR"
  echo

  do_download

  case "$(echo "${DOWNLOADED_PKG##*/}" | sed -nE 's/.*\.(dmg|deb|exe|AppImage)$/\1/p')" in
    dmg|pkg)
      has hdiutil || die "缺少 hdiutil，无法挂载 dmg/pkg 安装包"
      ok "挂载安装包 ..."
      local attach_out mount_vol=""
      attach_out="$(hdiutil attach -nobrowse -readonly "$DOWNLOADED_PKG" 2>&1)" || die "挂载失败: $DOWNLOADED_PKG ($attach_out)"
      mount_vol="$(printf '%s\n' "$attach_out" | awk -F'\t' '$1 ~ /^\/dev\/disk/ && $2 ~ /Apple_HFS|Apple_partition_scheme/ {print $NF; exit}')"
      [ -n "$mount_vol" ] && [ -d "$mount_vol" ] || { die "挂载结构异常: 未找到可用卷 ($attach_out)"; }
      ok "已挂载卷: $mount_vol"
      local app_src=""
      app_src="$mount_vol/$APP_NAME"
      [ -d "$app_src" ] || app_src="$(find "$mount_vol" -maxdepth 2 -name "$APP_NAME" -type d 2>/dev/null | head -1)"
      [ -n "$app_src" ] || { hdiutil detach "$mount_vol" -quiet 2>/dev/null || true; die "安装包结构异常: $APP_NAME 不存在"; }
      install_app_bundle "$app_src"
      hdiutil detach "$mount_vol" -quiet 2>/dev/null || true
      ;;
    deb)
      ok "安装 .deb ..."
      (dpkg -i "$DOWNLOADED_PKG" 2>&1 || apt-get install -f -y 2>&1) || die "dpkg 安装失败"
      ;;
    AppImage)
      ok "解压 AppImage ..."
      if ! chmod +x "$DOWNLOADED_PKG" 2>/dev/null; then
        die "AppImage 权限设置失败"
      fi
      local dest_dir=""
      dest_dir="$(dirname "$APP_DIR")/.$APP_NAME.staging.$$"
      rm -rf "$dest_dir" 2>/dev/null || true
      (cd "$DOWNLOAD_DIR" && unzip -o -q "$DOWNLOADED_PKG" -d "$dest_dir" 2>/dev/null || tar -xf "$DOWNLOADED_PKG" -C "$dest_dir" 2>/dev/null) || { hdiutil detach "$dest_dir" -quiet 2>/dev/null || true; die "解压失败: $DOWNLOADED_PKG"; }
      APP_DIR="$dest_dir"
      ;;
    *)
      die "暂不支持的安装包类型: $(echo "${DOWNLOADED_PKG##*/}" | sed -nE 's/.*\.(dmg|deb|exe|AppImage)$/\1/p')"
      ;;
  esac

  local final_ver=""
  final_ver="$(app_version "$APP_DIR" 2>/dev/null || true)"
  [ -n "$final_ver" ] || die "安装校验失败: $APP_DIR 不是完整的 freecode.app"
  write_version_file "$final_ver"

  if [ "$DOWNLOADED_IS_LOCAL" != true ]; then
    rm -f -- "$DOWNLOADED_PKG" 2>/dev/null || warn "安装包清理失败: $DOWNLOADED_PKG"
  fi
  ok "安装完成"
  echo "安装目录: $APP_DIR"
  echo "版本: $final_ver"
  echo "版本记录: $VERSION_FILE"
  echo
}

install_app_bundle() {
  local src="$1" bundle staging dest backup
  [ -d "$src" ] || die "应用目录不存在: $src"
  bundle="$(basename "$src")"
  dest="$APP_DIR"
  staging="$(dirname "$dest")/.$bundle.staging.$$"
  backup="$(dirname "$dest")/.$bundle.backup.$$"

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    pkill -f "$dest/$bundle" >/dev/null 2>&1 || true
    sleep 1
  fi
  rm -rf "$staging" "$backup" 2>/dev/null || die "无法清理 $(dirname "$dest") 下的临时目录"
  if has ditto; then
    ditto "$src" "$staging" || { rm -rf "$staging"; die "复制 $bundle 失败（检查目录写入权限）"; }
  else
    cp -R "$src" "$staging" || { rm -rf "$staging"; die "复制 $bundle 失败（检查目录写入权限）"; }
  fi
  [ -f "$staging/Contents/Info.plist" ] || { rm -rf "$staging"; die "复制结果不完整，缺少 Contents/Info.plist"; }

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    mv "$dest" "$backup" || { rm -rf "$staging"; die "无法移除旧版本: $dest"; }
  fi
  if ! mv "$staging" "$dest"; then
    [ -e "$backup" ] && mv "$backup" "$dest"
    rm -rf "$staging"
    die "无法安装到 ${dest}，已回滚"
  fi
  rm -rf "$backup" 2>/dev/null || true
  local lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  [ -x "$lsregister" ] && "$lsregister" -f "$dest" >/dev/null 2>&1 || true
}

do_update() {
  local app ver=""
  app="$(find_installed_app || true)"
  [ -n "$app" ] && ver="$(app_version "$app" 2>/dev/null || true)"
  if [ -z "$ver" ]; then
    warn "尚未安装，请先执行 install"
    return 1
  fi
  resolve_download_url
  if [ "$ver" = "$EXPECTED_VERSION" ]; then
    ok "已是最新版本 $EXPECTED_VERSION，无需更新"
    echo "安装目录: $app"
    return 0
  fi
  ok "当前版本: $ver，官方稳定版: $EXPECTED_VERSION"
  do_install "$@"
}

do_status() {
  local app ver=""
  app="$(find_installed_app || true)"
  if [ -z "$app" ]; then
    warn "freecode 未安装"
    echo "安装目录: (无)"
    return 0
  fi
  ver="$(app_version "$app")"
  ok "freecode 已安装"
  echo "安装目录: $app"
  echo "版本: $ver"
  echo "版本记录: $VERSION_FILE"
  if [ -f "$VERSION_FILE" ]; then
    echo "  记录版本: $(cut -f1 "$VERSION_FILE")"
    echo "  记录时间: $(cut -f2 "$VERSION_FILE" 2>/dev/null || true)"
  fi
  ok "使用说明: 登录 https://freecode.sh，在新项目里新建 local project 选择文件夹即可开始使用"
  ok "免费额度: 约 3 次/天（共享 guest allowance）；首次登录即扣减"
  ok "付费档位: sponsorship 模式赞助可永久无限使用"
  echo
}

do_uninstall() {
  local app=""
  app="$(find_installed_app || true)"
  if [ -z "$app" ]; then
    warn "freecode 未安装，无需卸载"
    return 0
  fi
  local yes=false
  for f in "$@"; do case "$f" in --yes|-y) yes=true;; esac; done
  if [ "$yes" != true ]; then
    warn "将删除 $app"
    printf '确认卸载 freecode？\n' >&2
    local answer=""
    read -r answer < <(printf 'y/n: '); case "$answer" in y|Y|yes|YES) ;; *) warn "已取消"; return 0;; esac
  fi
  pkill -f "$app/$APP_NAME" >/dev/null 2>&1 || true
  rm -rf "$app" 2>/dev/null || die "卸载失败: $app"
  rm -f "$VERSION_FILE" 2>/dev/null || true
  ok "freecode 已卸载"
  echo "安装目录: (已删除)"
  echo "版本记录: (已删除)"
}

main() {
  local cmd="${1:-}"
  [ -z "$cmd" ] && usage && exit 0
  [ "$cmd" = "-h" ] || [ "$cmd" = "--help" ] && usage && exit 0
  case "$cmd" in
    install)  do_install "$@" ;;
    update)   do_update "$@" ;;
    status)   do_status ;;
    uninstall) do_uninstall "$@" ;;
    *)        die "未知命令: $cmd" ;;
  esac
}

main "$@"