#!/usr/bin/env bash
# Capy（Scrapybara, Inc.）桌面版 App 安装生命周期脚本
# 参考 ai/trae/trae.sh 的可靠安装路径：
#   - 从官方端点 https://capy.ai/download/mac/<arch> 动态解析当前稳定版 DMG 与版本号；
#   - 下载后校验 DMG（大小 / 文件类型 / hdiutil verify）；
#   - ditto 到 staging → 退出旧实例 → 原子替换，避免 cp -R 合并符号链接造成半新半旧的包；
#   - 安装成功后清理安装包，并注册 LaunchServices，使 open -a Capy 可用。
# 设计边界：
#   - 仅 macOS；商业 SaaS 桌面 App，不托管账号、Token 或订阅状态。
#   - status 做完整性校验（Info.plist / 可执行文件 / 资源），不再"目录存在即算已安装"。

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

VERSION_FILE="${CAPY_VERSION_FILE:-$HOME/.config/ai-hub/capy-version}"
DOWNLOAD_DIR="${CAPY_DOWNLOAD_DIR:-$HOME/Downloads}"
APP_BUNDLE="${CAPY_APP_NAME:-Capy}.app"
APP_EXECUTABLE="${CAPY_APP_NAME:-Capy}"
OFFICIAL_ENDPOINT_BASE="${CAPY_DOWNLOAD_ENDPOINT:-https://capy.ai/download/mac}"

# 运行时解析后填充
DOWNLOAD_URL=""
EXPECTED_VERSION=""
DOWNLOADED_PKG=""
DOWNLOADED_IS_LOCAL=false
INSTALL_DIR=""

mkdir -p "$(dirname "$VERSION_FILE")" 2>/dev/null || true

usage() {
  cat <<EOF
Capy 桌面版 App 安装管理（capy.ai）

用法: $(basename "$0") <命令> [选项]

命令:
  install        下载并安装 capy.ai 桌面版 App（幂等；版本一致时跳过）
                 --force 强制重装
  update         版本不一致时重新安装
  status         查看安装状态、版本与订阅档位
  uninstall      卸载 App（需确认；--yes 跳过确认）

环境变量:
  CAPY_DOWNLOAD_URL      安装包地址或本地文件路径（默认官方端点动态解析）
  CAPY_DOWNLOAD_ENDPOINT 官方下载端点，默认 https://capy.ai/download/mac
  CAPY_DOWNLOAD_DIR      下载目录，默认 \$HOME/Downloads
  CAPY_APP_NAME          App 名称，默认 Capy.app
  CAPY_APP_DIR           安装目录（默认 /Applications，不可写时回退 ~/Applications）
  CAPY_VERIFY_DMG        设为 0 跳过下载后的 DMG 校验和检查，默认 1
  CAPY_VERSION_FILE      版本记录文件，默认 ~/.config/ai-hub/capy-version
EOF
}

detect_arch() {
  case "$(uname -m)" in
    x86_64)       printf 'x64' ;;
    arm64|aarch64) printf 'arm64' ;;
    *) die "不支持的 CPU 架构: $(uname -m)" ;;
  esac
}

# 从 Capy-<version>-<arch>.dmg 提取版本号
version_from_url() {
  local name="${1##*/}"
  printf '%s' "$name" | sed -nE 's/^[Cc]apy-([0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.+-]*)-.*\.dmg$/\1/p'
}

# 版本号比较：$1 >= $2 时返回 0
version_ge() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

host_os_version() { sw_vers -productVersion 2>/dev/null || printf ''; }

app_min_os() {
  local app="$1"
  [ -f "$app/Contents/Info.plist" ] || return 0
  plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist" 2>/dev/null || true
}

# 检查 App 的 LSMinimumSystemVersion 与当前 macOS 是否兼容（不兼容时启动器/访达不显示且无法启动）
check_app_compat() {
  local app="$1" min_os host_os
  min_os="$(app_min_os "$app")"
  [ -n "$min_os" ] || return 0
  host_os="$(host_os_version)"
  [ -n "$host_os" ] || return 0
  if ! version_ge "$host_os" "$min_os"; then
    warn "应用要求 macOS >= ${min_os}，当前系统 ${host_os} 不兼容（启动器/访达应用程序中不会显示且无法启动）"
    return 1
  fi
  return 0
}

# 官方端点会 302 到版本化 DMG；用 HEAD + -L 只取重定向链，不下载 180MB 安装包
resolve_download() {
  local override="${CAPY_DOWNLOAD_URL:-}" arch endpoint final=""
  if [ -n "$override" ]; then
    DOWNLOAD_URL="$override"
    EXPECTED_VERSION="$(version_from_url "$override" || true)"
    ok "使用指定安装包地址: $DOWNLOAD_URL"
    return 0
  fi
  arch="$(detect_arch)"
  endpoint="$OFFICIAL_ENDPOINT_BASE/$arch"
  ok "解析官方下载地址: $endpoint"
  final="$(curl -sSIL -o /dev/null -w '%{url_effective}' --retry 2 --connect-timeout 15 --max-time 60 "$endpoint" 2>/dev/null || true)"
  [ -n "$final" ] || die "无法解析官方下载地址（$endpoint）；可设 CAPY_DOWNLOAD_URL 指向本地或指定 DMG"
  DOWNLOAD_URL="$final"
  EXPECTED_VERSION="$(version_from_url "$final" || true)"
  [ -n "$EXPECTED_VERSION" ] || die "无法从官方地址解析版本号: $final"
  ok "官方稳定版: ${EXPECTED_VERSION} (${arch})"
}

# 完整性校验：目录存在不算安装，必须能读出版本且可执行、资源齐备
app_version() {
  local app="$1"
  [ -d "$app" ] || return 1
  [ -f "$app/Contents/Info.plist" ] || return 1
  [ -x "$app/Contents/MacOS/$APP_EXECUTABLE" ] || return 1
  [ -f "$app/Contents/Resources/app.asar" ] || [ -d "$app/Contents/_CodeSignature" ] || return 1
  plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist" 2>/dev/null
}

# 依次检查显式指定目录、系统级、用户级，只返回有效安装
find_installed_app() {
  local c
  for c in "${CAPY_APP_DIR:-}" "/Applications/$APP_BUNDLE" "$HOME/Applications/$APP_BUNDLE"; do
    [ -n "$c" ] || continue
    if app_version "$c" >/dev/null 2>&1; then
      printf '%s' "$c"
      return 0
    fi
  done
  return 1
}

resolve_install_dir() {
  if [ -n "${CAPY_APP_DIR:-}" ]; then
    INSTALL_DIR="$CAPY_APP_DIR"
    return 0
  fi
  local existing=""
  existing="$(find_installed_app || true)"
  if [ -n "$existing" ]; then
    INSTALL_DIR="$existing"
  elif [ -w /Applications ]; then
    INSTALL_DIR="/Applications/$APP_BUNDLE"
  else
    INSTALL_DIR="$HOME/Applications/$APP_BUNDLE"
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

validate_dmg() {
  local file="$1" size
  [ -f "$file" ] || die "下载文件不存在: $file"
  size="$(stat_size "$file")"
  [ "$size" -ge 10485760 ] || die "安装包过小 ($size 字节)，可能是 404/错误页: $file"
  if file "$file" | grep -Eiq 'HTML|text|JSON|XML'; then
    die "下载结果不是 DMG 镜像: $(file "$file")"
  fi
  has hdiutil || die "缺少 hdiutil，无法校验 dmg 安装包"
  # hdiutil imageinfo 在部分 macOS 环境会长时间挂起，改用 verify 做校验和检查；
  # hdiutil attach 本身也会拒绝损坏的镜像，可用 CAPY_VERIFY_DMG=0 跳过这一步。
  if [ "${CAPY_VERIFY_DMG:-1}" = "1" ]; then
    hdiutil verify "$file" >/dev/null 2>&1 || die "DMG 校验和不匹配: $file"
  fi
}

# 下载安装包：adl 优先（仅传 URL 与下载目录，文件名取 URL 末段），不建临时目录/随机文件
do_download() {
  local pkg_path="" pkg_name
  if [ -f "$DOWNLOAD_URL" ]; then
    DOWNLOADED_PKG="$DOWNLOAD_URL"
    DOWNLOADED_IS_LOCAL=true
    ok "使用本地安装包: $DOWNLOAD_URL"
    validate_dmg "$DOWNLOADED_PKG"
    return 0
  fi
  pkg_name="${DOWNLOAD_URL##*/}"
  [[ "$pkg_name" == *.* && "$pkg_name" != *"/"* ]] || die "无法从链接推导安装包文件名: $DOWNLOAD_URL"
  mkdir -p "$DOWNLOAD_DIR" || die "无法创建下载目录: $DOWNLOAD_DIR"
  pkg_path="$DOWNLOAD_DIR/$pkg_name"

  ok "开始下载 ..."
  if has adl; then
    if (unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; export no_proxy='*'; ADL_QUIET=1 adl "$DOWNLOAD_URL" "$DOWNLOAD_DIR" "$pkg_name") \
        || ADL_QUIET=1 adl "$DOWNLOAD_URL" "$DOWNLOAD_DIR" "$pkg_name"; then
      ok "已通过 adl 下载"
    else
      die "下载失败: $DOWNLOAD_URL（网络或代理异常，可设 CAPY_DOWNLOAD_URL 指向本地安装包）"
    fi
  elif curl -fsSL --retry 3 --connect-timeout 30 --max-time 3600 --noproxy '*' -o "$pkg_path" "$DOWNLOAD_URL" 2>/dev/null; then
    ok "已通过 curl 下载"
  else
    die "下载失败: $DOWNLOAD_URL（网络不可达或链接错误，可设 CAPY_DOWNLOAD_URL 指向本地安装包）"
  fi
  DOWNLOADED_PKG="$pkg_path"
  DOWNLOADED_IS_LOCAL=false
  validate_dmg "$DOWNLOADED_PKG"
}

# 参考 trae.sh 的 install_app_bundle：完整复制到 staging，退出旧实例后原子替换
install_app_bundle() {
  local src="$1" bundle staging dest backup
  [ -d "$src" ] || die "应用目录不存在: $src"
  bundle="$(basename "$src")"
  dest="$INSTALL_DIR"
  staging="$(dirname "$dest")/.$bundle.staging.$$"
  backup="$(dirname "$dest")/.$bundle.backup.$$"

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    # 按安装路径精确结束旧实例；不用 osascript 按应用名退出（未注册时会弹窗挂起）
    pkill -f "$dest/Contents/MacOS/" >/dev/null 2>&1 || true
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
  # 让系统按名称识别应用（open -a Capy），否则只认绝对路径
  local lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  [ -x "$lsregister" ] && "$lsregister" -f "$dest" >/dev/null 2>&1 || true
}

do_install() {
  local force=false
  for f in "$@"; do case "$f" in --force) force=true;; esac; done

  resolve_download
  resolve_install_dir

  # 幂等预检：已安装且版本一致则跳过（先确认系统兼容性，避免误报成功）
  local installed_ver=""
  [ -d "$INSTALL_DIR" ] && installed_ver="$(app_version "$INSTALL_DIR" 2>/dev/null || true)"
  if [ "$force" != true ] && [ -n "$installed_ver" ] && [ "$installed_ver" = "$EXPECTED_VERSION" ]; then
    check_app_compat "$INSTALL_DIR" || return 1
    ok "已安装 ($EXPECTED_VERSION)，跳过"
    echo "安装目录: $INSTALL_DIR"
    echo "版本: $installed_ver"
    return 0
  fi
  if [ -n "$installed_ver" ]; then
    ok "当前版本 ${installed_ver}，目标版本 ${EXPECTED_VERSION}，开始更新"
  else
    echo "正在安装 capy.ai 桌面版 App ($EXPECTED_VERSION) ..."
  fi
  echo "  链接: $DOWNLOAD_URL"
  echo "  目录: $INSTALL_DIR"
  echo

  do_download
  has hdiutil || die "缺少 hdiutil，无法挂载 dmg 安装包"
  ok "挂载安装包 ..."
  local attach_out mount_vol=""
  attach_out="$(hdiutil attach -nobrowse -readonly "$DOWNLOADED_PKG" 2>&1)" || die "挂载失败: $DOWNLOADED_PKG ($attach_out)"
  mount_vol="$(printf '%s\n' "$attach_out" | awk -F'\t' '$1 ~ /^\/dev\/disk/ && $2 ~ /Apple_HFS/ {print $NF; exit}')"
  [ -n "$mount_vol" ] && [ -d "$mount_vol" ] || { die "挂载结构异常: 未找到可用卷 ($attach_out)"; }
  ok "已挂载卷: $mount_vol"

  local app_src="$mount_vol/$APP_BUNDLE"
  if [ ! -d "$app_src" ]; then
    app_src="$(find "$mount_vol" -maxdepth 2 -name "$APP_BUNDLE" -type d 2>/dev/null | head -1)"
  fi
  if [ -z "$app_src" ] || [ ! -d "$app_src" ]; then
    hdiutil detach "$mount_vol" -quiet 2>/dev/null || true
    die "安装包结构异常: $APP_BUNDLE 不存在"
  fi
  if ! check_app_compat "$app_src"; then
    hdiutil detach "$mount_vol" -quiet 2>/dev/null || true
    return 1
  fi

  install_app_bundle "$app_src"
  hdiutil detach "$mount_vol" -quiet 2>/dev/null || true

  local final_ver=""
  final_ver="$(app_version "$INSTALL_DIR" 2>/dev/null || true)"
  [ -n "$final_ver" ] || die "安装校验失败: $INSTALL_DIR 不是完整的 Capy.app"
  write_version_file "$final_ver"

  if [ "$DOWNLOADED_IS_LOCAL" != true ]; then
    rm -f -- "$DOWNLOADED_PKG" 2>/dev/null || warn "安装包清理失败: $DOWNLOADED_PKG"
  fi
  ok "安装完成"
  echo "安装目录: $INSTALL_DIR"
  echo "版本: $final_ver"
  echo "版本记录: $VERSION_FILE"
  echo
}

do_update() {
  local app ver=""
  app="$(find_installed_app || true)"
  [ -n "$app" ] && ver="$(app_version "$app" 2>/dev/null || true)"
  if [ -z "$ver" ]; then
    warn "尚未安装，请先执行 install"
    return 1
  fi
  resolve_download
  if [ "$ver" = "$EXPECTED_VERSION" ]; then
    check_app_compat "$app" || return 1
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
    warn "Capy 未安装"
    echo "安装目录: (无)"
    return 0
  fi
  ver="$(app_version "$app")"
  check_app_compat "$app" || true
  ok "Capy 已安装"
  echo "安装目录: $app"
  echo "版本: $ver"
  echo "版本记录: $VERSION_FILE"
  if [ -f "$VERSION_FILE" ]; then
    echo "  记录版本: $(cut -f1 "$VERSION_FILE")"
    echo "  记录时间: $(cut -f2 "$VERSION_FILE" 2>/dev/null || true)"
  fi
  ok "订阅档位: 商业 SaaS（Captain / Review / Automations / Slack / GitHub / Linear / Vercel / MCP）"
  ok "免费额度: 自有电脑 agents + 4 个免费模型 + 100 review credits/月"
  ok "付费档位: Lite \$20/月 · Pro \$100/月 · Max \$200/月 · Enterprise 定制"
  echo
}

do_uninstall() {
  local app=""
  app="$(find_installed_app || true)"
  if [ -z "$app" ]; then
    warn "Capy 未安装，无需卸载"
    return 0
  fi
  local yes=false
  for f in "$@"; do case "$f" in --yes|-y) yes=true;; esac; done
  if [ "$yes" != true ]; then
    warn "将删除 $app 和 $VERSION_FILE"
    printf '确认卸载 capy.ai？会删除已安装的 App。\n' >&2
    local answer=""
    read -r answer < <(printf 'y/n: '); case "$answer" in y|Y|yes|YES) ;; *) warn "已取消"; return 0;; esac
  fi
  rm -rf "$app" 2>/dev/null || die "卸载失败: $app"
  rm -f "$VERSION_FILE" 2>/dev/null || true
  ok "Capy 已卸载"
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
    *) die "未知命令: $cmd" ;;
  esac
}

main "$@"
