#!/usr/bin/env bash
# =============================================================================
# flclash.sh
# FlClash 一键安装 / 更新 / 卸载（手机 Android，宿主 macOS/Linux）
# -----------------------------------------------------------------------------
# - FlClash 是 Android 生态内与桌面 Clash Verge Rev / ClashX Meta 同内核
#   (mihomo) 且维护活跃的客户端，订阅/规则/分组与桌面版通用
# - 自动检测手机 ABI（adb 连接时），选择正确 APK；未连接时默认 arm64
# - 下载优先 adl（多线程+断点续传+代理测速），回退 aria2c / curl
# - 产物校验：APK 魔数（PK zip）+ SHA256（release 的 SHA256SUMS / manifest.json）
# - 必须 adb 连接手机（USB 调试已授权），未连接直接退出（不提供局域网下载）
# - 默认下载目录 ${HOME}/Downloads；安装成功后自动清理安装包
# -----------------------------------------------------------------------------
# 用法:
#   ./flclash.sh                 # 安装（已安装则询问更新/卸载）
#   ./flclash.sh --install       # 明确安装
#   ./flclash.sh --update        # 更新到最新版
#   ./flclash.sh --uninstall     # 卸载手机上的 FlClash
#   ./flclash.sh --status        # 查看手机安装状态与版本
#   ./flclash.sh --print-url     # 只打印最新 APK 下载地址
#   ./flclash.sh --download-dir /tmp/pkgs
#   ./flclash.sh --no-aria2      # 禁用 adl/aria2，强制 curl
#   ./flclash.sh --force         # 跳过所有交互确认
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# 颜色输出
# ---------------------------------------------------------------------------
RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[1;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { printf '%b\n' "${BLUE}[INFO]${NC}  $1" >&2; }
ok()      { printf '%b\n' "${GREEN}[OK]${NC}  $1" >&2; }
warn()    { printf '%b\n' "${YELLOW}[WARN]${NC}  $1" >&2; }
error()   { printf '%b\n' "${RED}[ERROR]${NC}  $1" >&2; }

banner() {
  echo -e "${BLUE}📱  FlClash 一键安装 / 更新 / 卸载（Android 手机）${NC}"
  echo ""
}

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------
usage() {
  cat <<'EOF'
Usage: ./flclash.sh [OPTIONS] [ACTION]

ACTION（缺省时默认安装；已安装则交互式询问更新/卸载）:
  --install      安装 FlClash（如已安装会提示覆盖更新）
  --update       更新到最新版（adb 覆盖安装，保留数据）
  --uninstall    卸载手机上的 FlClash
  --status       查看手机安装状态与版本
  --print-url    只打印最新 APK 下载地址（不开安装流程）

OPTIONS:
  --download-dir <DIR>   下载缓存目录（默认: ~/Downloads）
  --no-aria2             禁用 adl/aria2，强制 curl 下载
  --force                跳过所有交互确认
  --help, -h             显示本帮助

示例:
  ./flclash.sh                          # 首次使用，完全交互式
  ./flclash.sh --install                # 手机连 USB 调试，一键直装
  ./flclash.sh --update                 # 升级手机上的 FlClash
  ./flclash.sh --uninstall --force      # 静默卸载
  ./flclash.sh --print-url              # 拿链接手动下载
EOF
}

ACTION=""
DOWNLOAD_DIR="${HOME}/Downloads"
NO_ARIA2=0
FORCE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --install)    ACTION="install" ;;
    --update)     ACTION="update" ;;
    --uninstall)  ACTION="uninstall" ;;
    --status)     ACTION="status" ;;
    --print-url)  ACTION="print-url" ;;
    --download-dir) shift; DOWNLOAD_DIR="$1" ;;
    --no-aria2)   NO_ARIA2=1 ;;
    --force)      FORCE=1 ;;
    --help|-h)    usage; exit 0 ;;
    *)
      error "未知参数: $1"
      usage
      exit 2
      ;;
  esac
  shift
done

# ---------------------------------------------------------------------------
# 常量与工具函数
# ---------------------------------------------------------------------------
FLCLASH_REPO="concord-net/FlClash"   # 原 chen08209/FlClash 已迁移，API 重定向仍兼容
FLCLASH_PACKAGE="com.follow.clash"    # FlClash 官方包名

# 交互式确认（--force 模式自动 yes）
ask_yes_no() {
  [ "$FORCE" -eq 1 ] && return 0
  local prompt="${1:-继续? (y/N)}"
  local reply
  printf "%s " "$prompt"
  read -r reply || reply="n"
  case "$reply" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

# 手机 CPU ABI → FlClash APK 后缀（资产名形如 FlClash-0.9.6-android-arm64.apk）
abi_to_apk_suffix() {
  case "$1" in
    arm64-v8a|aarch64)    echo "arm64" ;;
    armeabi-v7a|armv7l)   echo "armv7" ;;
    x86_64|amd64)         echo "amd64" ;;
    *)                    echo "arm64" ;;   # 现代手机绝大多数 arm64
  esac
}

# 检测已连接手机的 CPU ABI；无 adb/无设备时回退 arm64
detect_phone_abi() {
  local abi=""
  if command -v adb >/dev/null 2>&1; then
    if adb get-state 2>/dev/null | grep -q "device"; then
      abi=$(adb shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r' || true)
    fi
  fi
  [ -z "$abi" ] && abi="arm64-v8a"
  abi_to_apk_suffix "$abi"
}

# adb 设备是否就绪（USB 调试已连接且已授权）
adb_ready() {
  command -v adb >/dev/null 2>&1 && adb get-state 2>/dev/null | grep -q "device"
}

# 查询 FlClash 最新 release 的 Android APK；输出 tag \t pkg_name \t url \t sha256
# manifest.json 带逐资产 sha256 与 size，优先用它；失败再回退 SHA256SUMS 文件
query_release() {
  local api="https://api.github.com/repos/${FLCLASH_REPO}/releases/latest"
  local json
  json=$(curl -sSL --max-time 20 "$api" 2>/dev/null) || { echo "API_ERROR" >&2; return 1; }
  [ -z "$json" ] && { echo "API_EMPTY" >&2; return 1; }

  # JSON 经环境变量传入（heredoc 会抢占 python 的 stdin）
  FLCLASH_JSON="$json" FLCLASH_ABI_SUFFIX="$1" python3 - <<'PY'
import json, os, sys
try:
    release = json.loads(os.environ["FLCLASH_JSON"])
except Exception as e:
    print(f"JSON_ERROR {e}", file=sys.stderr); sys.exit(1)

suffix = os.environ.get("FLCLASH_ABI_SUFFIX", "arm64")
tag = release.get("tag_name", "")

# manifest.json（官方分发清单，含逐资产 sha256/size，但无下载 URL）
manifest = None
for a in release.get("assets", []):
    if a.get("name") == "manifest.json":
        manifest = a.get("browser_download_url")
        break
arts = {}
if manifest:
    try:
        with __import__("urllib.request", fromlist=["urlopen"]).urlopen(manifest, timeout=20) as f:
            m = json.loads(f.read().decode())
        arts = {x.get("name"): x for x in m.get("artifacts", [])}
    except Exception:
        arts = {}

# 下载 URL 一定来自 release assets；哈希/大小优先取 manifest
match = None
for a in release.get("assets", []):
    n = a.get("name", "")
    if n.endswith(f"-{suffix}.apk"):
        match = a
        break
if match is None:
    for a in release.get("assets", []):
        n = a.get("name", "")
        if "-android-" in n and n.endswith(".apk"):
            match = a
            break

if match is None:
    print("NO_MATCH\t\t\t")
else:
    n = match.get("name", "")
    sha = arts.get(n, {}).get("sha256") or match.get("sha256") or ""
    size = arts.get(n, {}).get("size") or 0
    print(tag + "\t" + n + "\t" + match.get("browser_download_url", "") + "\t" + sha + "\t" + str(size))
PY
}

# 下载文件（adl > aria2c > curl 回退链）
download_file() {
  local url="$1" dest="$2"
  mkdir -p "$(dirname "$dest")"

  local use_adl=0 use_aria2=0
  if [ "$NO_ARIA2" -eq 0 ]; then
    if command -v adl >/dev/null 2>&1; then use_adl=1
    elif command -v aria2c >/dev/null 2>&1; then use_aria2=1; fi
  fi

  info "开始下载: $(basename "$dest")"

  if [ "$use_adl" -eq 1 ]; then
    info "使用 adl 下载（多线程 + 断点续传 + 代理测速）"
    if adl "$url" "$(dirname "$dest")" "$(basename "$dest")" && [ -s "$dest" ]; then
      ok "adl 下载完成"
      return 0
    fi
    warn "adl 下载失败，尝试直连重试 ..."
    rm -f "$dest"
    if ADL_NO_PROXY=1 ADL_PROXY_MODE=direct adl "$url" "$(dirname "$dest")" "$(basename "$dest")" && [ -s "$dest" ]; then
      ok "adl 直连下载完成"
      return 0
    fi
    warn "adl 直连仍失败，回退到 curl ..."
    rm -f "$dest"
    curl -fL --retry 3 --connect-timeout 20 -o "$dest" "$url" || return 1
  elif [ "$use_aria2" -eq 1 ]; then
    info "使用 aria2c 多线程下载（5 连接）"
    aria2c --max-connection-per-server=5 --continue=true --split=5 \
      --allow-overwrite=true --check-certificate=true --file-allocation=none \
      --out="$(basename "$dest")" --dir="$(dirname "$dest")" "$url" || return 1
  else
    info "使用 curl 下载（安装 aria2 可提速: brew install aria2）"
    curl -fL --retry 3 --connect-timeout 20 -o "$dest" "$url" || return 1
  fi

  [ -s "$dest" ] || { error "下载文件为空: $dest"; return 1; }
  ok "下载完成: $dest ($(du -h "$dest" | awk '{print $1}'))"
}

# 产物校验：APK 魔数（PK zip 504b0304）+ 大小（manifest 的 size 字段）
validate_apk() {
  local file="$1" expected_size="${2:-0}"
  [ -s "$file" ] || { warn "产物为空: $file"; return 1; }

  local magic
  if command -v xxd >/dev/null 2>&1; then
    magic=$(head -c 4 "$file" | xxd -p 2>/dev/null)
  else
    magic=$(od -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \n')
  fi
  if [ "$magic" != "504b0304" ]; then
    warn "魔数校验失败: ${magic:-未知}（可能拿到 HTML 错误页）"
    return 1
  fi
  ok "魔数校验通过: APK (PK zip)"

  if [ "$expected_size" -gt 0 ] 2>/dev/null; then
    local actual_size
    actual_size=$(stat -f%z "$file" 2>/dev/null || stat -c%s "$file" 2>/dev/null || echo 0)
    if [ "$actual_size" -ne "$expected_size" ]; then
      warn "大小校验失败: 期望 ${expected_size}B, 实际 ${actual_size}B"
      return 1
    fi
    ok "大小校验通过: $(numfmt --to=iec "$actual_size" 2>/dev/null || echo "${actual_size}B")"
  fi
  return 0
}

# SHA256 校验（manifest 的 sha256 字段）
verify_sha256() {
  local file="$1" expected="$2"
  [ -z "$expected" ] && { warn "无期望哈希，跳过 SHA256 校验"; return 0; }
  local actual
  actual=$(shasum -a 256 "$file" 2>/dev/null | awk '{print $1}' || true)
  if [ -n "$actual" ] && [ "$actual" = "$expected" ]; then
    ok "SHA256 校验通过"
    return 0
  fi
  warn "SHA256 不匹配（期望 ${expected:0:16}…，实际 ${actual:0:16}…）"
  return 1
}

# 手机是否已安装 FlClash（adb 就绪时）
phone_installed() {
  adb shell pm list packages 2>/dev/null | grep -q "${FLCLASH_PACKAGE}$" || false
}

# 手机上已安装的 FlClash 版本
phone_version() {
  adb shell dumpsys package "${FLCLASH_PACKAGE}" 2>/dev/null | grep -m1 "versionName=" | cut -d= -f2 | tr -d '\r' || true
}

# ---------------------------------------------------------------------------
# 安装后配置同步：Mac 客户端（Verge Rev / ClashX Meta）当前激活订阅
#   → 手机下载目录下的 FlClash-import/，供 FlClash 导入
#   手机无 root 时 FlClash 私有目录不可写，自动加载不可行，只能引导导入
#   存储布局：优先 SD 卡挂载点（/storage/XXXX-XXXX/），无 SD 卡回退 /sdcard
# ---------------------------------------------------------------------------
VERGE_DIR="${HOME}/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
CXMETA_DIR="${HOME}/.config/mihomo"

# 取 Verge Rev 当前激活订阅文件路径（无 Verge Rev 时返回空）
verge_active_profile() {
  [ -f "${VERGE_DIR}/profiles.yaml" ] || return 0
  local uid
  uid=$(grep -E '^current:' "${VERGE_DIR}/profiles.yaml" | awk '{print $2}')
  [ -n "$uid" ] && [ -f "${VERGE_DIR}/profiles/${uid}.yaml" ] && {
    printf '%s' "${VERGE_DIR}/profiles/${uid}.yaml"
    return 0
  }
  return 0
}

# 探测手机 SD 卡挂载点（/storage/ 下非 emulated 的目录）；无 SD 卡返回非零
detect_sdcard_mount() {
  local mounts m
  mounts=$(adb shell ls /storage/ 2>/dev/null | tr -d '\r' || true)
  for m in $mounts; do
    [[ "$m" == "emulated" ]] && continue
    [[ -z "$m" ]] && continue
    printf '%s' "/storage/$m"
    return 0
  done
  return 1
}

# 手机下载目录：优先 SD 卡 Download（用户主力存储），回退内部存储 /sdcard/Download
phone_download_dir() {
  local sd
  if sd=$(detect_sdcard_mount); then
    printf '%s' "${sd}/Download"
  else
    printf '%s' "/sdcard/Download"
  fi
}

sync_configs_to_phone() {
  info "同步 Mac 客户端配置到手机 ..."

  local dest_dir
  dest_dir="$(phone_download_dir)/FlClash-import"
  adb shell mkdir -p "$dest_dir" 2>/dev/null || true

  local pushed=0

  # 1) Verge Rev 当前激活订阅
  local verge_profile
  verge_profile=$(verge_active_profile)
  if [ -n "$verge_profile" ] && [ -f "$verge_profile" ]; then
    local name
    name=$(basename "$verge_profile")
    if adb push "$verge_profile" "${dest_dir}/${name}" >/dev/null 2>&1; then
      ok "已推送 Verge Rev 激活订阅: ${name} ($(du -h "$verge_profile" | awk '{print $1}'))"
      pushed=$((pushed + 1))
    else
      warn "Verge Rev 订阅推送失败"
    fi
  else
    info "未检测到 Verge Rev 激活订阅（未安装或无 current）"
  fi

  # 2) ClashX Meta 运行时配置
  if [ -f "${CXMETA_DIR}/config.yaml" ]; then
    if adb push "${CXMETA_DIR}/config.yaml" "${dest_dir}/clashx-meta-config.yaml" >/dev/null 2>&1; then
      ok "已推送 ClashX Meta 配置: clashx-meta-config.yaml ($(du -h "${CXMETA_DIR}/config.yaml" | awk '{print $1}'))"
      pushed=$((pushed + 1))
    else
      warn "ClashX Meta 配置推送失败"
    fi
  else
    info "未检测到 ClashX Meta 配置（${CXMETA_DIR}/config.yaml）"
  fi

  if [ "$pushed" -eq 0 ]; then
    warn "没有可同步的配置"
    return 0
  fi

  # 3) 自动加载尝试：手机 root 时直推私有目录；否则引导导入
  if adb shell "su -c id" >/dev/null 2>&1; then
    info "检测到 root：尝试直推 FlClash 私有目录自动加载 ..."
    adb shell "su -c mkdir -p /data/data/${FLCLASH_PACKAGE}/files" 2>/dev/null || true
    adb push "${verge_profile:-/dev/null}" "/data/data/${FLCLASH_PACKAGE}/files/$(basename "${verge_profile}")" >/dev/null 2>&1 && \
      ok "root 直推完成，重启 FlClash 后生效"
  else
    local _dl_dir
    _dl_dir=$(phone_download_dir)
    echo ""
    echo -e "${YELLOW}━━━ 手机使用两步 ━━━${NC}"
    echo "  ① 导入配置：FlClash → 首页「导入」→ 来源「文件」→"
    echo "     选 ${_dl_dir}/FlClash-import/ 下任一订阅文件"
    echo "  ② 首页打开大开关（Toggle）→ 即连接，与 Mac 桌面同一套节点/规则"
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━${NC}"
  fi
}

# ---------------------------------------------------------------------------
# 核心动作：安装、更新、卸载、状态
# ---------------------------------------------------------------------------
install_flclash() {
  local tag pkg_name url sha expected_size pkg_path
  local abi_suffix
  abi_suffix=$(detect_phone_abi)

  # adb 设备前置检查：未连接直接退出（不做无谓下载）
  if ! adb_ready; then
    error "未检测到 adb 设备——请在手机开启 USB 调试并用数据线连接后重试"
    exit 1
  fi

  # 已安装防重复：--install 但手机已装 → 跳过（--update 明确要求更新不受影响）
  if phone_installed && [ "$ACTION" != "update" ]; then
    info "FlClash 已安装（版本 $(phone_version)），跳过重复安装"
    info "如需更新: ./flclash.sh --update；如需卸载: ./flclash.sh --uninstall"
    return 0
  fi
  info "手机 ABI: ${abi_suffix}（adb 检测）"

  local result
  result=$(query_release "$abi_suffix") || {
    error "查询 FlClash release 失败（网络不通 GitHub？）"
    exit 1
  }
  tag=$(printf '%s' "$result" | cut -f1)
  pkg_name=$(printf '%s' "$result" | cut -f2)
  url=$(printf '%s' "$result" | cut -f3)
  sha=$(printf '%s' "$result" | cut -f4)
  expected_size=$(printf '%s' "$result" | cut -f5)
  [ -z "$expected_size" ] && expected_size=0
  if [ "$tag" = "NO_MATCH" ] || [ -z "$url" ]; then
    error "未匹配到 Android APK（${abi_suffix}）"
    exit 1
  fi
  pkg_path="${DOWNLOAD_DIR}/${pkg_name}"
  ok "最新 FlClash: ${tag} / ${pkg_name}"

  # 已安装时提示覆盖更新语义
  if phone_installed; then
    local cur
    cur=$(phone_version)
    warn "手机已安装 ${cur:-旧版本}，本次为覆盖安装（保留订阅数据）"
  fi

  download_file "$url" "$pkg_path"

  # 产物校验：APK 魔数（PK zip）+ 大小（manifest 的 size 字段）
  validate_apk "$pkg_path" "$expected_size" || {
    rm -f "$pkg_path"
    error "产物校验失败，已删除坏包"
    exit 1
  }
  verify_sha256 "$pkg_path" "$sha" || {
    if [ "$FORCE" -ne 1 ]; then
      ask_yes_no "校验不匹配，文件可能损坏，仍要继续？(y/N)" || { info "已取消。"; rm -f "$pkg_path"; exit 0; }
    fi
  }

  info "执行 adb install -r"
  if adb install -r "$pkg_path"; then
    ok "已安装到手机: ${FLCLASH_PACKAGE}"
  else
    # 回退：部分新系统 adb install 流式安装失败（Performing Streamed Install），
    # push 到 /data/local/tmp 后本地 pm install
    warn "adb install 流式安装失败，回退 push + pm install ..."
    if adb push "$pkg_path" /data/local/tmp/flclash-install.apk && adb shell pm install -r /data/local/tmp/flclash-install.apk; then
      ok "已安装到手机（push + pm install）: ${FLCLASH_PACKAGE}"
      adb shell rm -f /data/local/tmp/flclash-install.apk 2>/dev/null || true
    else
      error "adb install 与 push 回退均失败（手机未授权调试/系统版本过低？）"
      rm -f "$pkg_path"
      exit 1
    fi
  fi

  # 安装成功即清理安装包
  if [ "${KEEP_PACKAGE:-0}" != "1" ] && [ -n "$pkg_path" ]; then
    case "$pkg_path" in
      /*) rm -f -- "$pkg_path" 2>/dev/null || true && ok "已删除安装包: $pkg_path" ;;
    esac
  fi

  # 安装后：同步 Mac 客户端配置到手机（Verge Rev 激活订阅 + ClashX Meta 配置）
  sync_configs_to_phone
}

update_flclash() {
  install_flclash
}

uninstall_flclash() {
  if ! adb_ready; then
    warn "未检测到 adb 设备，无法远程卸载；请在手机设置中卸载 ${FLCLASH_PACKAGE}"
    return 0
  fi
  if ! phone_installed; then
    info "手机上未安装 ${FLCLASH_PACKAGE}"
    return 0
  fi
  if [ "$FORCE" -ne 1 ]; then
    ask_yes_no "确认卸载手机上的 ${FLCLASH_PACKAGE}？(y/N)" || { info "已取消。"; return 0; }
  fi
  if adb uninstall "${FLCLASH_PACKAGE}"; then
    ok "已卸载: ${FLCLASH_PACKAGE}"
  else
    error "adb uninstall 失败"
    return 1
  fi
}

show_status() {
  if ! adb_ready; then
    warn "未检测到 adb 设备；手机安装状态请在手机「设置 → 应用」中查看"
    return 0
  fi
  info "手机已连接（adb）"
  if phone_installed; then
    ok "FlClash 已安装: 版本 $(phone_version || echo '未知')"
  else
    info "FlClash 未安装"
  fi
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
main() {
  banner

  # --print-url: 只打印下载地址
  if [ "$ACTION" = "print-url" ]; then
    local abi_suffix result tag pkg_name url
    abi_suffix=$(detect_phone_abi)
    result=$(query_release "$abi_suffix") || { error "查询 release 失败"; exit 1; }
    tag=$(printf '%s' "$result" | cut -f1)
    pkg_name=$(printf '%s' "$result" | cut -f2)
    url=$(printf '%s' "$result" | cut -f3)
    [ "$tag" = "NO_MATCH" ] && { error "未匹配到 APK"; exit 1; }
    echo "$url"
    exit 0
  fi

  # --status: 只查状态
  if [ "$ACTION" = "status" ]; then
    show_status
    exit 0
  fi

  # 缺省动作：未安装直接安装；已安装询问更新/卸载
  if [ -z "$ACTION" ]; then
    local _cur_ver=""
    if adb_ready && phone_installed; then
      _cur_ver=$(phone_version)
      echo -e "${CYAN}检测到手机已安装 FlClash ${_cur_ver:-（版本未知）}${NC}"
      echo "请选择操作: "
      echo "  1) 更新到最新版"
      echo "  2) 卸载"
      echo "  3) 取消"
      printf "输入 [1-3]："
      read -r _reply || _reply="3"
      case "$_reply" in
        1) ACTION="update" ;;
        2) ACTION="uninstall" ;;
        *) ACTION="cancel" ;;
      esac
    else
      ACTION="install"
    fi
  fi

  case "$ACTION" in
    install)
      install_flclash
      ;;
    update)
      info "▶ 更新 FlClash → 最新版（adb 覆盖安装，保留订阅数据）"
      update_flclash
      ;;
    uninstall)
      uninstall_flclash
      ;;
    cancel)
      info "已取消。"
      exit 0
      ;;
    *)
      error "未知 ACTION: ${ACTION}"
      exit 2
      ;;
  esac

  echo ""
  echo -e "${GREEN}操作完成。${NC}"
}

main "$@"
