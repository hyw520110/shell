#!/usr/bin/env bash
# Capy（Scrapybara, Inc.）桌面版 App 安装生命周期脚本
# 设计边界：
#   - 仅 macOS；商业 SaaS 桌面 App，无公开 CLI；从官方 CDN 下载安装包。
#   - 不托管账号、Token 或订阅状态；status 仅检查 App 存在与版本记录。
#   - 默认安装到 ~/Applications/Capy.app，版本记录存于 ~/.config/ai-hub。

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

INSTALL_DIR="${CAPY_APP_DIR:-$HOME/Applications/Capy.app}"
VERSION_FILE="${CAPY_VERSION_FILE:-$HOME/.config/ai-hub/capy-version}"
DOWNLOAD_URL="${CAPY_DOWNLOAD_URL:-https://downloads.capy.ai/stable/Capy-0.13.2-x64.dmg}"
DOWNLOAD_DIR="${CAPY_DOWNLOAD_DIR:-$HOME/Downloads}"
EXPECTED_VERSION="0.13.2"
APP_BUNDLE="${CAPY_APP_NAME:-Capy}.app"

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
  CAPY_DOWNLOAD_URL   安装包地址或本地文件路径（默认官方最新版）
  CAPY_DOWNLOAD_DIR   下载目录（默认 \$HOME/Downloads）
  CAPY_APP_NAME       App 名称，默认 Capy.app
  CAPY_APP_DIR        安装目录，默认 \$HOME/Applications/Capy.app
  CAPY_VERSION_FILE   版本记录文件，默认 ~/.config/ai-hub/capy-version
EOF
}

# 函数须在任何 case/if 分支调用前定义（GNU bash 5.3 使用提前绑定）。

extract_version_from_app() {
  local app_path="$1"
  if [ -f "$app_path/Contents/Info.plist" ]; then
    plutil -extract CFBundleShortVersionString raw "$app_path/Contents/Info.plist" 2>/dev/null
  else
    grep -E 'CFBundleShortVersionString' "$app_path/Contents/Info.plist" 2>/dev/null \
      | head -1 | grep -oE '<string>[^<]+</string>' | sed -E 's/<[^>]+>//g' | head -1
  fi
}

write_version_file() {
  local ver="$1"
  printf '%s\t%s\n' "$ver" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$VERSION_FILE"
  chmod 600 "$VERSION_FILE" 2>/dev/null || true
}

# 下载安装包：adl 优先（仅传 URL 与下载目录，文件名取 URL 末段），不建临时目录/随机文件
# 结果写入全局变量 DOWNLOADED_PKG
do_download() {
  local pkg_path=""
  if [ -f "$DOWNLOAD_URL" ]; then
    pkg_path="$DOWNLOAD_URL"
    ok "使用本地安装包: $pkg_path"
  else
    local pkg_name="${DOWNLOAD_URL##*/}"
    [[ "$pkg_name" == *.* && "$pkg_name" != *"/"* ]] || die "无法从链接推导安装包文件名: $DOWNLOAD_URL"
    pkg_path="$DOWNLOAD_DIR/$pkg_name"

    ok "开始下载 ..."
    if has adl; then
      # ADL_QUIET=1 收敛内部日志；先直连绕过失效的系统代理，失败再按默认策略重试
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
  fi

  [ -f "$pkg_path" ] || die "安装包不存在: $pkg_path"
  local pkg_size
  pkg_size=$(stat -f %z "$pkg_path" 2>/dev/null || stat -c %s "$pkg_path" 2>/dev/null || echo 0)
  [ "$pkg_size" -ge 1000000 ] || die "安装包过小 ($pkg_size 字节，可能损坏或未下载完整): $pkg_path"
  DOWNLOADED_PKG="$pkg_path"
}

do_install() {
  local force=false
  for f in "$@"; do case "$f" in --force) force=true;; esac; done

  # 幂等预检：已安装且版本一致则跳过
  local installed_ver=""
  if [ -d "$INSTALL_DIR" ] && [[ "$INSTALL_DIR" == */"$APP_BUNDLE" ]]; then
    installed_ver=$(extract_version_from_app "$INSTALL_DIR")
  fi
  if [ "$force" != "true" ] && [ -n "$installed_ver" ] && [ "$installed_ver" = "$EXPECTED_VERSION" ]; then
    ok "已安装 ($EXPECTED_VERSION)，跳过"
    echo "安装目录: $INSTALL_DIR"
    echo "版本: $installed_ver"
    return 0
  fi
  if [ -d "$INSTALL_DIR" ] && [ -n "$installed_ver" ]; then
    warn "已安装但版本不符 ($installed_ver != $EXPECTED_VERSION)，需 --force 重装"
  fi

  echo "正在安装 capy.ai 桌面版 App ($EXPECTED_VERSION) ..."
  echo "  链接: $DOWNLOAD_URL"
  echo "  目录: $INSTALL_DIR"
  echo

  local pkg_path=""
  do_download
  pkg_path="$DOWNLOADED_PKG"

  has hdiutil || die "缺少 hdiutil，无法挂载 dmg 安装包"
  ok "挂载安装包 ..."
  local attach_out mount_vol=""
  attach_out="$(hdiutil attach -nobrowse "$pkg_path" 2>&1)" || { die "挂载失败: $pkg_path"; }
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

  # 移除旧安装
  if [ -d "$INSTALL_DIR" ]; then
    warn "正在移除旧安装 ..."
    rm -rf "$INSTALL_DIR" 2>/dev/null || true
  fi

  ok "正在安装到 $INSTALL_DIR ..."
  if ! cp -R "$app_src" "$INSTALL_DIR" 2>/dev/null; then
    hdiutil detach "$mount_vol" -quiet 2>/dev/null || true
    die "拷贝失败: $app_src -> $INSTALL_DIR"
  fi
  hdiutil detach "$mount_vol" -quiet 2>/dev/null || true

  [ -f "$INSTALL_DIR/Contents/Info.plist" ] || die "安装校验失败: $INSTALL_DIR/Contents/Info.plist 不存在"
  write_version_file "$EXPECTED_VERSION"
  ok "安装完成"
  echo "安装目录: $INSTALL_DIR"
  echo "版本记录: $VERSION_FILE"
  echo
}

do_update() {
  local installed_ver=""
  if [ -d "$INSTALL_DIR" ] && [[ "$INSTALL_DIR" == */"$APP_BUNDLE" ]]; then
    installed_ver=$(extract_version_from_app "$INSTALL_DIR")
  fi
  if [ -z "$installed_ver" ]; then
    warn "尚未安装，请先执行 install"
    return 1
  fi
  if [ "$installed_ver" = "$EXPECTED_VERSION" ]; then
    ok "已是最新版本 $EXPECTED_VERSION，无需更新"
    echo "安装目录: $INSTALL_DIR"
    return 0
  fi
  warn "当前版本: $installed_ver，目标版本: $EXPECTED_VERSION"
  echo "正在重新安装 ..."
  do_install "$@"
}

do_status() {
  local app_path="" ver=""
  if [ -d "$INSTALL_DIR" ] && [[ "$INSTALL_DIR" == */"$APP_BUNDLE" ]]; then
    app_path="$INSTALL_DIR"
    ver=$(extract_version_from_app "$INSTALL_DIR")
  fi
  if [ -z "$app_path" ] || [ ! -d "$INSTALL_DIR" ]; then
    warn "Capy 未安装"
    echo "安装目录: (无)"
    return 0
  fi
  ok "Capy 已安装"
  echo "安装目录: $INSTALL_DIR"
  echo "版本: $ver"
  echo "版本记录: $VERSION_FILE"
  if [ -f "$VERSION_FILE" ]; then
    echo "  记录版本: $(cut -f1 "$VERSION_FILE")"
    echo "  记录时间: $(cut -f2 "$VERSION_FILE" 2>/dev/null || true)"
  fi
  if [[ "$(uname -s)" == "Darwin" ]]; then
    ok "订阅档位: 商业 SaaS（Captain / Review / Automations / Slack / GitHub / Linear / Vercel / MCP）"
    ok "免费额度: 自有电脑 agents + 4 个免费模型 + 100 review credits/月"
    ok "付费档位: Lite \$20/月 · Pro \$100/月 · Max \$200/月 · Enterprise 定制"
  fi
  echo
}

do_uninstall() {
  if [ ! -d "$INSTALL_DIR" ] || [[ "$INSTALL_DIR" != */"$APP_BUNDLE" ]]; then
    warn "Capy 未安装，无需卸载"
    return 0
  fi
  warn "将删除 $INSTALL_DIR 和 $VERSION_FILE"
  printf '确认卸载 capy.ai？会删除已安装的 App。\n' >&2
  local answer=""
  read -r answer < <(printf 'y/n: '); case "$answer" in y|Y|yes|YES) ;; *) warn "已取消"; return 0;; esac
  rm -rf "$INSTALL_DIR" 2>/dev/null || true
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
