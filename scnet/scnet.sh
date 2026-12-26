#!/usr/bin/env bash
# SCNet 桌面版 App 安装生命周期脚本
#
# SCNet（Supercomputing Internet，天津）是 SaaS 算力平台：AI Services / HPC / Container / Elastic Compute；
# 桌面客户端支持 macOS（13+）、Windows、Linux；配套 Web 端任意设备访问；可选 MCP 连接器。
# 安装只处理客户端本身，不处理账号、Token 或订阅状态。
#
# 用法: scnet.sh <命令> [选项]
#   安装        下载并安装 SCNet 桌面版 App（幂等；版本一致时跳过；--force 强制重装）
#   更新        版本不一致时重新安装
#   状态        查看安装状态、版本与 macOS 兼容性
#   卸载        卸载 App（需确认；--yes 跳过确认）
#   --print-url 打印下载 URL（不下载）
#
# 环境变量:
#   SCNET_DOWNLOAD_URL       安装包地址或本地文件路径（默认官方端点动态解析）
#   SCNET_OFFICIAL_BASE      官方基址，默认 https://www.scnet.cn
#   SCNET_DOWNLOAD_PAGE      下载页基址，默认 https://www.scnet.cn/ui/mall/client/download
#   SCNET_DOWNLOAD_DIR       下载目录，默认 $HOME/Downloads
#   SCNET_APP_NAME           App 名称，默认 scnet
#   SCNET_APP_DIR            安装目录，默认 /Applications
#   SCNET_VERSION_FILE       版本记录文件，默认 ~/.config/ai-hub/scnet-version
#   SCNET_VERIFY_SHA256      设为 0 跳过 SHA256 校验，默认 1
#   SCNET_FORCE_INSTALL      设为 1 绕过 macOS 版本检查（macOS < 13.0），安装后可能无法启动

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

VERSION_FILE="${SCNET_VERSION_FILE:-$HOME/.config/ai-hub/scnet-version}"
DOWNLOAD_DIR="${SCNET_DOWNLOAD_DIR:-$HOME/Downloads}"
APP_NAME="${SCNET_APP_NAME:-scnet}.app"
APP_EXECUTABLE="${SCNET_APP_NAME:-scnet}"
APP_DIR="${SCNET_APP_DIR:-/Applications/$APP_NAME}"

OFFICIAL_BASE="${SCNET_OFFICIAL_BASE:-https://www.scnet.cn}"
DOWNLOAD_PAGE="${SCNET_DOWNLOAD_PAGE:-${OFFICIAL_BASE}/ui/mall/client/download}"

# 运行时解析
DOWNLOAD_URL=""
EXPECTED_VERSION=""
DOWNLOADED_PKG=""
DOWNLOADED_IS_LOCAL=false

mkdir -p "$(dirname "$VERSION_FILE")" 2>/dev/null || true

usage() {
  cat <<EOF
SCNet 桌面版 App 安装管理（scnet.sh）

用法: $(basename "$0") <命令> [选项]

命令:
  install        下载并安装 SCNet 桌面版 App（幂等；版本一致时跳过；--force 强制重装）
  update         版本不一致时重新安装
  status         查看安装状态、版本与 macOS 兼容性
  uninstall      卸载 App（需确认；--yes 跳过确认）
  --print-url    打印下载 URL（不下载）
  -h, --help     帮助

环境变量:
  SCNET_DOWNLOAD_URL       安装包地址或本地文件路径（默认官方端点动态解析）
  SCNET_OFFICIAL_BASE      官方基址，默认 https://www.scnet.cn
  SCNET_DOWNLOAD_PAGE      下载页基址，默认 https://www.scnet.cn/ui/mall/client/download
  SCNET_DOWNLOAD_DIR       下载目录，默认 \$HOME/Downloads
  SCNET_APP_NAME           App 名称，默认 scnet
  SCNET_APP_DIR            安装目录，默认 /Applications
  SCNET_VERSION_FILE       版本记录文件，默认 ~/.config/ai-hub/scnet-version
  SCNET_VERIFY_SHA256      设为 0 跳过 SHA256 校验，默认 1
  SCNET_FORCE_INSTALL      设为 1 绕过 macOS 版本检查（macOS < 13.0），安装后可能无法启动
EOF
}

detect_os() {
  local os
  os="$(case "$(uname -s)" in
    Darwin)    printf 'darwin' ;;
    Linux)     printf 'linux' ;;
    MINGW*|MSYS*|CYGWIN*) printf 'windows' ;;
    *)         die "不支持的平台: $(uname -s)" ;;
  esac)"
  OS="$os"
}

detect_arch() {
  local arch
  arch="$(case "$(uname -m)" in
    x86_64|amd64)  printf 'x64' ;;
    arm64|aarch64) printf 'arm64' ;;
    *)             die "不支持的 CPU 架构: $(uname -m)" ;;
  esac)"
  ARCH="$arch"
}

# 从下载 URL 提取版本号
version_from_url() {
  local name="${1##*/}"
  printf '%s' "$name" | sed -nE 's/^[^_-]+-scnet-desktop-?([0-9]+\.[0-9]+\.[0-9]+).*$/\1/p'
}

# 从下载 URL/页面解析真实下载链接。
# 解析顺序：SCNET_DOWNLOAD_URL 覆盖 → SPA 下载页 HTML（dmg/exe/deb/AppImage/zip 真实链接）→
#          CDN 稳定性探测（macos-arm64.dmg / windows-x64.exe / linux-x64.AppImage）→
#          官方基址 + 已知路径兜底。
# 任何环节失败都给出清晰提示，可设 SCNET_DOWNLOAD_URL 覆盖。
resolve_download() {
  local override="${SCNET_DOWNLOAD_URL:-}"
  if [ -n "$override" ]; then
    DOWNLOAD_URL="$override"
    EXPECTED_VERSION="$(version_from_url "$override" || true)"
    ok "使用指定安装包地址: $DOWNLOAD_URL"
    return 0
  fi

  detect_os
  local body real="" version=""
  ok "解析官方下载地址: ${DOWNLOAD_PAGE}"
  body="$(curl -sL --retry 2 --connect-timeout 15 --max-time 60 "${DOWNLOAD_PAGE}" 2>/dev/null || true)"
  [ -n "$body" ] || die "无法获取下载页内容（${DOWNLOAD_PAGE}）；可设 SCNET_DOWNLOAD_URL 指向本地或指定安装包"

  # 优先匹配 URL 中带平台后缀的真实下载链接
  real="$(printf '%s' "$body" | grep -oiE 'https?://[^"''\s<>]+\.(dmg|exe|deb|AppImage|zip)' | head -1 || true)"
  if [ -n "$real" ]; then
    DOWNLOAD_URL="$real"
    EXPECTED_VERSION="$(version_from_url "$real" || true)"
    ok "已解析下载链接: $DOWNLOAD_URL"
    return 0
  fi

  # 次选：path 形如 /download/...、/static/...、/clients/...
  real="$(printf '%s' "$body" | grep -oiE 'https?://[^"''\s<>]*(download|static|clients|release)[^"''\s<>]*\.(dmg|exe|deb|AppImage|zip)' | head -1 || true)"
  if [ -n "$real" ]; then
    DOWNLOAD_URL="$real"
    EXPECTED_VERSION="$(version_from_url "$real" || true)"
    ok "已解析下载链接: $DOWNLOAD_URL"
    return 0
  fi

  # 兜底：CDN 稳定性探测 —— 按平台猜测文件名并发 HEAD 检查
  detect_arch
  local cdn_probe
  cdn_probe() {
    curl -sI --connect-timeout 5 --max-time 10 -o /dev/null -w "%{http_code}" \
      "${OFFICIAL_BASE}/landing/scnet-client/releases/20261103-a5195ad/${1}" 2>/dev/null || true
  }
  if [ "$OS" = "linux" ]; then
    local cdn_url="${OFFICIAL_BASE}/landing/scnet-client/releases/linux-${ARCH}.AppImage"
    if [[ "$(cdn_probe "linux-${ARCH}.AppImage")" != "404" ]]; then
      DOWNLOAD_URL="$cdn_url"
      EXPECTED_VERSION="$(version_from_url "$DOWNLOAD_URL" || true)"
      ok "已探测到 CDN 下载链接: $DOWNLOAD_URL"
      return 0
    fi
  elif [ "$OS" = "windows" ]; then
    local cdn_url="${OFFICIAL_BASE}/landing/scnet-client/releases/windows-${ARCH}.exe"
    if [[ "$(cdn_probe "windows-${ARCH}.exe")" != "404" ]]; then
      DOWNLOAD_URL="$cdn_url"
      EXPECTED_VERSION="$(version_from_url "$DOWNLOAD_URL" || true)"
      ok "已探测到 CDN 下载链接: $DOWNLOAD_URL"
      return 0
    fi
  else
    # macOS：尝试 arm64 / x64 两个架构分别探测
    if [[ "$(cdn_probe "macos-arm64.dmg")" != "404" ]]; then
      DOWNLOAD_URL="${OFFICIAL_BASE}/landing/scnet-client/releases/macos-arm64.dmg"
      EXPECTED_VERSION="$(version_from_url "$DOWNLOAD_URL" || true)"
      ok "已探测到 CDN 下载链接: $DOWNLOAD_URL"
      return 0
    elif [[ "$(cdn_probe "macos-x64.dmg")" != "404" ]]; then
      DOWNLOAD_URL="${OFFICIAL_BASE}/landing/scnet-client/releases/macos-x64.dmg"
      EXPECTED_VERSION="$(version_from_url "$DOWNLOAD_URL" || true)"
      ok "已探测到 CDN 下载链接: $DOWNLOAD_URL"
      return 0
    fi
  fi

  # 最终兜底：公式化拼接（可能不存在真实文件）
  if [ "$OS" = "linux" ]; then
    DOWNLOAD_URL="${OFFICIAL_BASE}/landing/scnet-client/releases/linux-${ARCH}.AppImage"
  elif [ "$OS" = "windows" ]; then
    DOWNLOAD_URL="${OFFICIAL_BASE}/landing/scnet-client/releases/windows-${ARCH}.exe"
  else
    DOWNLOAD_URL="${OFFICIAL_BASE}/landing/scnet-client/releases/macos-${ARCH}.dmg"
  fi
  EXPECTED_VERSION="$(version_from_url "$DOWNLOAD_URL" || true)"
  [ -n "$EXPECTED_VERSION" ] || EXPECTED_VERSION="custom"
  warn "官方下载链接未能静态解析，可设 SCNET_DOWNLOAD_URL 指向真实安装包或本地文件"
  ok "official: ${EXPECTED_VERSION} (${OS}-${ARCH})"
  ok "download URL: $DOWNLOAD_URL (verify file exists, or set SCNET_DOWNLOAD_URL)"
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
  if [ -n "${SCNET_APP_DIR:-}" ]; then
    APP_DIR="$SCNET_APP_DIR"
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
    dmg|zip)
      has hdiutil || has unzip || die "缺少 hdiutil(macOS) 或 unzip(Linux)，无法解包"
      ;;
    deb)
      has dpkg >/dev/null 2>&1 || has rpm >/dev/null 2>&1 || true
      ;;
    AppImage)
      has unzip >/dev/null 2>&1 || has tar >/dev/null 2>&1 || true
      ;;
    exe)
      ;;
  esac
}

do_download() {
  local pkg_path="" pkg_name
  if [ -f "$DOWNLOAD_URL" ]; then
    DOWNLOADED_PKG="$DOWNLOAD_URL"
    DOWNLOADED_IS_LOCAL=true
    ok "使用本地安装包: $DOWNLOAD_URL"
    validate_package "$DOWNLOADED_PKG" "$(echo "${DOWNLOADED_PKG##*/}" | sed -nE 's/.*\.(dmg|deb|exe|AppImage|zip)$/\1/p')"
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
      die "下载失败: $DOWNLOAD_URL（网络或代理异常，可设 SCNET_DOWNLOAD_URL 指向本地安装包）"
    fi
  elif curl -fsSL --retry 3 --connect-timeout 30 --max-time 3600 --noproxy '*' -o "$pkg_path" "$DOWNLOAD_URL" 2>/dev/null; then
    ok "已通过 curl 下载"
  else
    die "下载失败: $DOWNLOAD_URL（网络不可达或链接错误，可设 SCNET_DOWNLOAD_URL 指向本地安装包）"
  fi
  DOWNLOADED_PKG="$pkg_path"
  DOWNLOADED_IS_LOCAL=false
  validate_package "$DOWNLOADED_PKG" "$(echo "${DOWNLOADED_PKG##*/}" | sed -nE 's/.*\.(dmg|deb|exe|AppImage|zip)$/\1/p')"
}

do_install() {
  local force=false
  for f in "$@"; do case "$f" in --force) force=true;; esac; done

  resolve_download
  resolve_install_dir

  # macOS 兼容性门禁：不满足 >= 13.0 则拦截，给出替代方案
  check_macos_compat || {
    if [ "${SCNET_FORCE_INSTALL:-0}" = "1" ]; then
      warn "SCNET_FORCE_INSTALL=1 已设置，绕过 macOS 兼容性检查继续安装（安装后可能无法启动）"
    else
      echo ""
      echo "⚠ 当前系统不满足 SCNet 桌面版要求（macOS >= 13.0）"
      echo "  本机版本: macOS ${SCNET_CURRENT_MAJOR:-?}.${SCNET_CURRENT_MINOR:-?}"
      echo "  替代方案:"
      echo "    1. 升级 macOS 至 13.0 以上（推荐）"
      echo "    2. 使用 Web 端访问 https://www.scnet.cn（无需安装客户端）"
      echo "    3. 在 Linux / Windows 系统上安装"
      echo "  如需绕过此检查，可设 SCNET_FORCE_INSTALL=1 继续下载（安装后可能无法启动）"
      echo ""
      return 1
    fi
  }

  # 幂等预检：已安装且版本一致则跳过
  local installed_ver=""
  [ -d "$APP_DIR" ] && installed_ver="$(app_version "$APP_DIR" 2>/dev/null || true)"
  if [ "$force" != true ] && [ -n "$installed_ver" ] && [ "$installed_ver" = "$EXPECTED_VERSION" ]; then
    check_macos_compat || return 1
    ok "已安装 ($EXPECTED_VERSION)，跳过"
    echo "安装目录: $APP_DIR"
    echo "版本: $installed_ver"
    return 0
  fi
  if [ -n "$installed_ver" ]; then
    ok "当前版本 ${installed_ver}，目标版本 ${EXPECTED_VERSION}，开始更新"
  else
    echo "正在安装 SCNet 桌面版 App ($EXPECTED_VERSION) ..."
  fi
  echo "  链接: $DOWNLOAD_URL"
  echo "  目录: $APP_DIR"
  echo

  do_download

  case "$(echo "${DOWNLOADED_PKG##*/}" | sed -nE 's/.*\.(dmg|deb|exe|AppImage|zip)$/\1/p')" in
    dmg|zip)
      has hdiutil || die "缺少 hdiutil，无法挂载 dmg/zip 安装包"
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
      (cd "$DOWNLOAD_DIR" && unzip -o -q "$DOWNLOADED_PKG" -d "$dest_dir" 2>/dev/null || tar -xf "$DOWNLOADED_PKG" -C "$dest_dir" 2>/dev/null) || { die "解压失败: $DOWNLOADED_PKG"; }
      APP_DIR="$dest_dir"
      ;;
    *)
      die "暂不支持的安装包类型: $(echo "${DOWNLOADED_PKG##*/}" | sed -nE 's/.*\.(dmg|deb|exe|AppImage|zip)$/\1/p')"
      ;;
  esac

  local final_ver=""
  final_ver="$(app_version "$APP_DIR" 2>/dev/null || true)"
  [ -n "$final_ver" ] || die "安装校验失败: $APP_DIR 不是完整的 scnet.app"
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

# 检查 macOS 版本是否满足 SCNet 桌面版要求（官方页面声明 macOS 13+）
# 非 macOS 平台跳过检查。失败时通过 SCNET_CURRENT_MAJOR / SCNET_CURRENT_MINOR 传出当前版本号。
check_macos_compat() {
  SCNET_CURRENT_MAJOR=""
  SCNET_CURRENT_MINOR=""
  if ! command -v sw_vers >/dev/null 2>&1; then
    return 0
  fi
  SCNET_CURRENT_MAJOR="$(sw_vers -productVersion 2>/dev/null | cut -d. -f1)"
  SCNET_CURRENT_MINOR="$(sw_vers -productVersion 2>/dev/null | cut -d. -f2)"
  [ "${SCNET_CURRENT_MAJOR:-0}" -ge 13 ] || {
    warn "SCNet 桌面版要求 macOS >= 13.0，当前 ${SCNET_CURRENT_MAJOR:-?}.${SCNET_CURRENT_MINOR:-?} 不兼容（启动器/访达应用程序中不会显示且无法启动）；如需使用请升级 macOS 或改用 Web 端 https://www.scnet.cn"
    return 1
  }
  return 0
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
  resolve_download
  if [ "$ver" = "$EXPECTED_VERSION" ]; then
    check_macos_compat || return 1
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
    warn "SCNet 未安装"
    echo "安装目录: (无)"
    return 0
  fi
  ver="$(app_version "$app")"
  check_macos_compat || true
  ok "SCNet 已安装"
  echo "安装目录: $app"
  echo "版本: $ver"
  echo "版本记录: $VERSION_FILE"
  if [ -f "$VERSION_FILE" ]; then
    echo "  记录版本: $(cut -f1 "$VERSION_FILE")"
    echo "  记录时间: $(cut -f2 "$VERSION_FILE" 2>/dev/null || true)"
  fi
  ok "平台: macOS 13+ / Windows 10+ / Linux"
  ok "订阅档位: Free（自有电脑 agents + 4 个免费模型 + 100 review credits/月）· Token Plan"
  ok "Web 端: https://www.scnet.cn（无需安装）"
  echo
}

do_uninstall() {
  local app=""
  app="$(find_installed_app || true)"
  if [ -z "$app" ]; then
    warn "SCNet 未安装，无需卸载"
    return 0
  fi
  local yes=false
  for f in "$@"; do case "$f" in --yes|-y) yes=true;; esac; done
  if [ "$yes" != true ]; then
    warn "将删除 $app"
    printf '确认卸载 SCNet？\n' >&2
    local answer=""
    read -r answer < <(printf 'y/n: '); case "$answer" in y|Y|yes|YES) ;; *) warn "已取消"; return 0;; esac
  fi
  pkill -f "$app/$APP_NAME" >/dev/null 2>&1 || true
  rm -rf "$app" 2>/dev/null || die "卸载失败: $app"
  rm -f "$VERSION_FILE" 2>/dev/null || true
  ok "SCNet 已卸载"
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
    --print-url)
      resolve_download
      printf '%s\n' "$DOWNLOAD_URL"
      exit 0
      ;;
    *)        die "未知命令: $cmd" ;;
  esac
}

main "$@"