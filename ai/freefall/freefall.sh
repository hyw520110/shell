#!/bin/bash

# Freefall 一键安装脚本 (walidboulanouar/freefall)
# 开源语音+屏幕自动化 agent, macOS 14+ Apple Silicon

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

APP_NAME="Freefall"
REPO="walidboulanouar/freefall"
DMG_NAME="Freefall-macOS.dmg"
APP_BUNDLE="Freefall.app"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
SHA256_URL="https://github.com/${REPO}/releases/latest/download/SHA256SUMS"

log_info()  { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# 二选一检测: open-skydive 已安装时提示
check_conflict() {
    if [[ -d "/Applications/OpenSkydive.app" ]] || [[ -d "${INSTALL_DIR}/OpenSkydive.app" ]]; then
        log_warn "检测到 OpenSkydive 已安装！两者功能高度重叠（语音+屏幕 agent），建议二选一。"
        log_warn "如需继续安装 Freefall，请确认已不需要 OpenSkydive。"
        read -r -p "继续安装? [y/N] " resp
        [[ "$resp" =~ ^[Yy]$ ]] || { log_info "已取消"; exit 0; }
    fi
}

# 检测系统要求
check_requirements() {
    local macos_ver=$(sw_vers -productVersion 2>/dev/null | cut -d. -f1)
    if [[ "$macos_ver" -lt 14 ]]; then
        log_error "需要 macOS 14 或更高版本 (当前: $(sw_vers -productVersion 2>/dev/null))"
        exit 1
    fi
    local arch=$(uname -m)
    if [[ "$arch" != "arm64" ]]; then
        log_warn "推荐 Apple Silicon (arm64)，Intel Mac 不受支持"
        exit 1
    fi
}

# 下载 DMG
download_dmg() {
    local url="https://github.com/${REPO}/releases/latest/download/${DMG_NAME}"
    local dest="${DOWNLOAD_DIR}/${DMG_NAME}"
    log_info "下载 ${APP_NAME} DMG..."
    if command -v adl >/dev/null 2>&1; then
        adl "$url" "$(dirname "$dest")" "$(basename "$dest")"
    else
        curl -fsSL --retry 3 -o "$dest" "$url"
    fi
    # 校验非 HTML
    if head -c 100 "$dest" 2>/dev/null | grep -qi '<!DOCTYPE\|<html'; then
        log_error "下载文件不是有效 DMG（可能是错误页面）"
        rm -f "$dest"
        exit 1
    fi
    # 体积校验
    local size
    size=$(stat -f%z "$dest" 2>/dev/null || stat -c%s "$dest" 2>/dev/null || echo 0)
    if [[ "$size" -lt 10485760 ]]; then
        log_error "DMG 体积异常 (${size} bytes < 10MB)，可能下载不完整"
        rm -f "$dest"
        exit 1
    fi
    echo "$dest"
}

# 校验 SHA-256
verify_sha256() {
    local dmg="$1"
    local expected
    expected=$(curl -fsSL "$SHA256_URL" 2>/dev/null | grep "$DMG_NAME" | awk '{print $1}')
    if [[ -z "$expected" ]]; then
        log_warn "无法获取 SHA256SUMS，跳过校验"
        return 0
    fi
    local actual
    if command -v shasum >/dev/null 2>&1; then
        actual=$(shasum -a 256 "$dmg" | awk '{print $1}')
    else
        actual=$(sha256sum "$dmg" | awk '{print $1}')
    fi
    if [[ "$actual" != "$expected" ]]; then
        log_error "SHA-256 校验失败!"
        log_error "  期望: $expected"
        log_error "  实际: $actual"
        exit 1
    fi
    log_info "SHA-256 校验通过"
}

# 挂载并安装
install_from_dmg() {
    local dmg="$1"
    local mount_point
    mount_point=$(hdiutil attach "$dmg" -nobrowse -quiet 2>/dev/null | sed 's/.*\///')
    if [[ -z "$mount_point" || ! -d "/Volumes/$mount_point" ]]; then
        log_error "无法挂载 DMG"
        exit 1
    fi
    log_info "挂载到 /Volumes/$mount_point"
    
    local src="/Volumes/$mount_point/$APP_BUNDLE"
    if [[ ! -d "$src" ]]; then
        log_error "DMG 中未找到 ${APP_BUNDLE}"
        hdiutil detach "/Volumes/$mount_point" -quiet 2>/dev/null || true
        exit 1
    fi
    
    # 退出旧版本
    osascript -e 'quit app "Freefall"' 2>/dev/null || true
    sleep 1
    
    # 原子替换
    local tmp="${INSTALL_DIR}/.tmp-${APP_BUNDLE}"
    if [[ -d "$tmp" ]]; then rm -rf "$tmp"; fi
    cp -R "$src" "$tmp" || { log_error "复制失败"; hdiutil detach "/Volumes/$mount_point" -quiet; exit 1; }
    if [[ -d "${INSTALL_DIR}/${APP_BUNDLE}" ]]; then
        rm -rf "${INSTALL_DIR}/${APP_BUNDLE}"
    fi
    mv "$tmp" "${INSTALL_DIR}/${APP_BUNDLE}"
    
    hdiutil detach "/Volumes/$mount_point" -quiet 2>/dev/null || true
    rm -f "$dmg"
    log_info "已安装到 ${INSTALL_DIR}/${APP_BUNDLE}"
}

# 清除隔离标记 (未公证应用)
remove_quarantine() {
    xattr -dr com.apple.quarantine "${INSTALL_DIR}/${APP_BUNDLE}" 2>/dev/null || true
    log_info "已清除隔离标记"
}

main() {
    check_requirements
    check_conflict
    local dmg=$(download_dmg)
    verify_sha256 "$dmg"
    install_from_dmg "$dmg"
    remove_quarantine
    log_info "${APP_NAME} 安装完成！"
    log_info "首次打开: open ${INSTALL_DIR}/${APP_BUNDLE}"
    log_info "需在系统设置中授予屏幕录制、辅助功能、输入监控、麦克风权限"
}

main "$@"
