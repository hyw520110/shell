#!/usr/bin/env bash
# AVD（Android 模拟器）一键管理：install / update / uninstall / status
# 面向低配 Mac 的最小配置：2048MB 内存 + 1024MB 数据分区，x86_64 镜像（Intel）。
# 环境变量可覆盖：ANDROID_SDK_ROOT / AVD_NAME / AVD_API / AVD_IMAGE / AVD_RAM / AVD_PARTITION / MIN_FREE_MB
# AVD_IMAGE: google_apis（含 Google 服务，镜像大）或 default（更小，自动化够用）
# 依赖：adl（Aria2 并行下载）用于下载 SDK 包。
set -euo pipefail

AVD_NAME="${AVD_NAME:-javaapptest}"
API_LEVEL="${AVD_API:-30}"
IMAGE_TYPE="${AVD_IMAGE:-google_apis}"
IMAGE="system-images;android-${API_LEVEL};${IMAGE_TYPE};x86_64"
AVD_RAM="${AVD_RAM:-2048}"
AVD_PARTITION="${AVD_PARTITION:-1024}"
MIN_FREE_MB="${MIN_FREE_MB:-4096}"
CMDLINETOOLS_URL="https://dl.google.com/android/repository/commandlinetools-mac-9862592_latest.zip"

log() { printf '[avd] %s\n' "$*"; }
die() { printf '[avd] ERROR: %s\n' "$*" >&2; exit 1; }

# SDK 根自动探测：环境变量优先，其次常见安装位置（含 sdk 子目录），不硬编码单一路径。
detect_sdk_root() {
  if [ -n "${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}" ] && [ -d "${ANDROID_SDK_ROOT:-${ANDROID_HOME}}" ]; then
    printf '%s' "${ANDROID_SDK_ROOT:-${ANDROID_HOME}}"
    return 0
  fi
  local candidate
  for candidate in \
    "$HOME/Library/Android/sdk" \
    /usr/local/Caskroom/android-sdk/4333796 \
    /usr/local/share/android-sdk \
    "$HOME/sdk"/* ; do
    if [ -d "$candidate" ] && { [ -d "$candidate/platform-tools" ] || [ -d "$candidate/build-tools" ] || [ -x "$candidate/cmdline-tools/latest/bin/sdkmanager" ]; }; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

SDK="$(detect_sdk_root)" || die "未找到 Android SDK（设置 ANDROID_SDK_ROOT，或安装到 ~/Library/Android/sdk）"
SDKMANAGER="$SDK/cmdline-tools/latest/bin/sdkmanager"
AVDMANAGER="$SDK/cmdline-tools/latest/bin/avdmanager"
EMULATOR_BIN="$SDK/emulator/emulator"
AVD_INI="$HOME/.android/avd/${AVD_NAME}.ini"
AVD_DIR="$(awk -F= '$1=="path" {print $2}' "$AVD_INI" 2>/dev/null || true)"

require_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1（ brew install aria2 之类按 adl 说明安装）"; }

check_disk() {
  local free_mb
  free_mb=$(df -m / | awk 'NR==2 {print $4}')
  [ "$free_mb" -ge "$MIN_FREE_MB" ] || die "磁盘可用 ${free_mb}MB < ${MIN_FREE_MB}MB（镜像+模拟器约 2.5GB），清理后再执行"
  log "SDK=$SDK"
  log "磁盘可用 ${free_mb}MB"
}

accept_licenses() {
  yes | "$SDKMANAGER" --licenses >/dev/null 2>&1 || true
}

install_packages() {
  log "安装 platforms;android-${API_LEVEL} / emulator / ${IMAGE}（约 2.5GB 下载，adl 加速）"
  "$SDKMANAGER" "platforms;android-${API_LEVEL}" "emulator" "$IMAGE"
}

ensure_cmdline_tools() {
  [ -x "$SDKMANAGER" ] && return 0
  require_cmd adl
  local tmp="${TMPDIR:-/tmp}/avd_cmdline_tools"
  mkdir -p "$tmp"
  log "下载 cmdline-tools（旧 tools/bin/sdkmanager 与现代 JDK 不兼容）"
  adl "$CMDLINETOOLS_URL" "$tmp" commandlinetools-mac.zip || die "cmdline-tools 下载失败（检查网络或手动放置到 $SDK/cmdline-tools/latest）"
  mkdir -p "$SDK/cmdline-tools"
  unzip -q "$tmp/commandlinetools-mac.zip" -d "$SDK/cmdline-tools" || die "cmdline-tools 解压失败"
  mv "$SDK/cmdline-tools/cmdline-tools" "$SDK/cmdline-tools/latest"
  rm -rf "$tmp"
}

cmd_install() {
  check_disk
  [ ! -e "$AVD_INI" ] || die "已有 AVD: $AVD_NAME，请使用其他 AVD_NAME，避免覆盖设备数据"
  ensure_cmdline_tools
  accept_licenses
  install_packages
  if [ -f "$AVD_INI" ]; then
    log "删除已有 AVD: $AVD_NAME"
    "$AVDMANAGER" delete avd -n "$AVD_NAME" >/dev/null 2>&1 || rm -f "$AVD_INI"
    [ -n "$AVD_DIR" ] && rm -rf "$AVD_DIR"
  fi
  log "创建 AVD: $AVD_NAME（设备画像 pixel，API ${API_LEVEL}）"
  echo n | "$AVDMANAGER" create avd -n "$AVD_NAME" -k "$IMAGE" --device "pixel" --force >/dev/null
  local avd_path config
  avd_path=$(awk -F= '$1=="path" {print substr($0, index($0, "=") + 1); exit}' "$AVD_INI")
  [ -n "$avd_path" ] || die "AVD 路径为空: $AVD_INI"
  config="$avd_path/config.ini"
  [ -f "$config" ] || die "AVD 配置文件不存在: $config"
  # 低配 Mac 最小配置：压低内存与数据分区
  sed -i '' -E "s/^hw.ramSize=.*/hw.ramSize=${AVD_RAM}/; s/^disk.dataPartition.size=.*/disk.dataPartition.size=${AVD_PARTITION}M/" "$config"
  grep -q '^hw.ramSize=' "$config" || printf '\nhw.ramSize=%s\n' "$AVD_RAM" >> "$config"
  grep -q '^disk.dataPartition.size=' "$config" || printf '\ndisk.dataPartition.size=%sM\n' "$AVD_PARTITION" >> "$config"
  log "AVD 就绪:"
  "$EMULATOR_BIN" -list-avds
  log "启动: $EMULATOR_BIN -avd $AVD_NAME -no-snapshot -gpu swiftshader_indirect"
  log "安装 App 后禁用动画: adb shell settings put global window_animation_scale 0（同 put 关 transition/animator）"
}

cmd_update() {
  ensure_cmdline_tools
  log "更新 SDK 包清单"
  "$SDKMANAGER" --update >/dev/null 2>&1 || true
  install_packages
  log "包已更新（AVD 数据保留；镜像升级后如需重建: ./bin/avd.sh install 会重建）"
}

cmd_uninstall() {
  if [ -f "$AVD_INI" ]; then
    log "删除 AVD: $AVD_NAME"
    "$AVDMANAGER" delete avd -n "$AVD_NAME" >/dev/null 2>&1 || rm -f "$AVD_INI"
    [ -n "$AVD_DIR" ] && rm -rf "$AVD_DIR"
  else
    log "AVD $AVD_NAME 不存在"
  fi
  if [ "${AVD_UNINSTALL_PACKAGES:-false}" = "true" ]; then
    ensure_cmdline_tools
    log "卸载 emulator 与镜像包（AVD_UNINSTALL_PACKAGES=true）"
    "$SDKMANAGER" --uninstall "emulator" "$IMAGE" >/dev/null 2>&1 || true
  else
    log "保留 emulator/镜像包（AVD_UNINSTALL_PACKAGES=true 可一并卸载）"
  fi
}

cmd_status() {
  if [ -x "$EMULATOR_BIN" ]; then
    log "AVD 列表: $("$EMULATOR_BIN" -list-avds 2>/dev/null | paste -sd, - || echo 无)"
  else
    log "emulator 包未安装（运行 ./bin/avd.sh install）"
  fi
  log "磁盘可用: $(df -m / | awk 'NR==2 {print $4}')MB"
}

case "${1:-}" in
  install)   cmd_install ;;
  update)    cmd_update ;;
  uninstall) cmd_uninstall ;;
  status)    cmd_status ;;
  *) die "用法: $0 {install|update|uninstall|status}" ;;
esac
