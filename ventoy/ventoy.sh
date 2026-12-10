#!/usr/bin/env bash
# Ventoy 版本检测与安装/升级脚本
#
# 用法:
#   ./ventoy.sh info              检测当前 U 盘上的 Ventoy 版本
#   ./ventoy.sh check             检测当前版本并与最新版对比
#   ./ventoy.sh install           安装/升级 Ventoy（不删 ISO，需 sudo）
#   ./ventoy.sh install --dry-run 只显示安装计划
#   ./ventoy.sh update            检测到有更新时升级（需 sudo）
#   ./ventoy.sh version           只查 GitHub 最新版
#
# 特性:
#   - 用 sudo grep 直接搜索 EFI 分区原始设备（找到即停，快速）
#   - 支持 GPT/MBR 分区自动检测
#   - 安装/升级不格式化 U 盘，保留所有 ISO
#   - 升级前自动备份 ventoy.json
#   - 下载后 SHA256 校验

set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
VENTOY_API="https://api.github.com/repos/ventoy/Ventoy/releases/latest"
VENTOY_DOWNLOAD_BASE="https://github.com/ventoy/Ventoy/releases/download"
LATEST_TAG=""
CURRENT_VERSION=""
VENTOY_DEVICE=""
EFI_PART=""
DATA_PART=""
MODE="${1:-info}"

# ─── 日志 ───────────────────────────────────────────────
log()  { printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2"; }
info() { log INFO "$1"; }
ok()   { log OK  "$1"; }
warn() { log WARN "$1"; }
err()  { log ERROR "$1" >&2; }

# ─── 查找磁盘上的 EFI 分区 ──────────────────────────────
# GPT: 分区类型显示 "EFI"
# MBR: 分区类型显示 "0xEF"
find_efi_partition() {
    local disk="$1"
    local efi
    efi=$(diskutil list "$disk" 2>/dev/null | grep 'EFI' | head -1 | awk '{print $NF}')
    [[ -n "$efi" ]] && { printf '%s' "$efi"; return 0; }
    efi=$(diskutil list "$disk" 2>/dev/null | grep '0xEF' | head -1 | awk '{print $NF}')
    [[ -n "$efi" ]] && { printf '%s' "$efi"; return 0; }
    return 1
}

# ─── 查找磁盘上的数据分区 ──────────────────────────────
find_data_partition() {
    local disk="$1"
    local data
    data=$(diskutil list "$disk" 2>/dev/null | grep 'Microsoft Basic Data' | head -1 | awk '{print $NF}')
    [[ -n "$data" ]] && { printf '%s' "$data"; return 0; }
    data=$(diskutil list "$disk" 2>/dev/null | grep -E 'Windows_NTFS|ExFAT' | head -1 | awk '{print $NF}')
    [[ -n "$data" ]] && { printf '%s' "$data"; return 0; }
    return 1
}

# ─── 查找 Ventoy U 盘 ───────────────────────────────────
find_ventoy_disk() {
    # 方法1: 检查 /Volumes 下 ventoy.json
    local vol
    for vol in /Volumes/*; do
        [[ -d "$vol" ]] || continue
        if [[ -f "$vol/ventoy.json" ]]; then
            local dev
            dev=$(diskutil info "$vol" 2>/dev/null | grep 'Device Node' | awk '{print $3}')
            [[ -n "$dev" ]] || continue
            VENTOY_DEVICE="$dev"
            DATA_PART="$vol"
            EFI_PART=$(find_efi_partition "$dev") || true
            return 0
        fi
    done

    # 方法2: 扫描所有外置磁盘，找 EFI + Data 组合
    local disk
    for disk in $(diskutil list 2>/dev/null | grep '^/dev/' | awk '{print $1}'); do
        diskutil info "$disk" 2>/dev/null | grep -q 'internal, physical' && continue
        local efi_part data_part
        efi_part=$(find_efi_partition "$disk") || true
        data_part=$(find_data_partition "$disk") || true
        if [[ -n "$efi_part" && -n "$data_part" ]]; then
            VENTOY_DEVICE="$disk"
            EFI_PART="$efi_part"
            DATA_PART="$data_part"
            return 0
        fi
    done

    return 1
}

# ─── 读取 Ventoy 版本 ───────────────────────────────────
# EFI 分区中版本格式: set VENTOY_VERSION="1.1.05"
read_ventoy_version() {
    if [[ -z "$VENTOY_DEVICE" ]]; then
        find_ventoy_disk || return 1
    fi

    # 优先从数据分区根目录读 ventoy.json（不需要 sudo）
    if [[ -n "${DATA_PART:-}" && -f "$DATA_PART/ventoy.json" ]]; then
        CURRENT_VERSION=$(python3 -c "
import json, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
    print(d.get('version', 'unknown'))
except:
    print('unknown')
" "$DATA_PART/ventoy.json" 2>/dev/null || echo "unknown")
        return 0
    fi

    # 从 EFI 分区原始设备搜索（sudo grep 找到即停，避免读全部分区）
    if [[ -z "$EFI_PART" ]]; then
        find_ventoy_disk || return 1
    fi
    if [[ -z "$EFI_PART" ]]; then
        err "未找到 EFI 分区"
        return 1
    fi

    local efi_dev="/dev/$EFI_PART"

    # 方式1: sudo grep -m 1 直接搜原始设备，找到即停（最快，无 null 字节问题）
    CURRENT_VERSION=$(sudo grep -m 1 -aoE 'VENTOY_VERSION="[^"]*"' "$efi_dev" 2>/dev/null | head -1 | sed 's/VENTOY_VERSION="//;s/"//')

    # 方式2: fallback dd + strings（处理 grep 无法识别的编码）
    if [[ -z "$CURRENT_VERSION" || "$CURRENT_VERSION" == "unknown" ]]; then
        local efi_data
        efi_data=$(sudo dd if="$efi_dev" bs=1M count=33 2>/dev/null | strings)
        CURRENT_VERSION=$(echo "$efi_data" | grep -oE 'VENTOY_VERSION="[^"]*"' | head -1 | sed 's/VENTOY_VERSION="//;s/"//')
    fi

    # 方式3: 匹配任意 VERSION="x.x.xx" 格式
    if [[ -z "$CURRENT_VERSION" || "$CURRENT_VERSION" == "unknown" ]]; then
        CURRENT_VERSION=$(sudo grep -m 1 -aoE 'VERSION="[^"]*"' "$efi_dev" 2>/dev/null | head -1 | sed 's/VERSION="//;s/"//')
    fi

    [[ -z "$CURRENT_VERSION" ]] && CURRENT_VERSION="unknown"
    return 0
}

# ─── 获取 GitHub 最新版 ─────────────────────────────────
get_latest_version() {
    info "正在查询 GitHub 最新版本..."
    local resp
    resp=$(curl -sL --max-time 15 "$VENTOY_API" 2>/dev/null) || true
    if [[ -z "$resp" ]]; then
        err "无法访问 GitHub API"
        return 1
    fi
    LATEST_TAG=$(python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(d.get('tag_name', ''))
except:
    print('')
" <<< "$resp" 2>/dev/null || echo "")
    if [[ -z "$LATEST_TAG" ]]; then
        err "解析 GitHub API 响应失败"
        return 1
    fi
    LATEST_TAG="${LATEST_TAG#v}"
    ok "最新 Ventoy 版本: $LATEST_TAG"
    return 0
}

# ─── 版本比较 ───────────────────────────────────────────
version_gt() {
    local a="$1" b="$2"
    local IFS='.'
    local -a va=($a) vb=($b)
    local i
    for ((i=0; i<${#va[@]} || i<${#vb[@]}; i++)); do
        local na="${va[i]:-0}" nb="${vb[i]:-0}"
        if (( na > nb )); then return 0; fi
        if (( na < nb )); then return 1; fi
    done
    return 1
}

# ─── 下载 Ventoy 安装包 ─────────────────────────────────
download_ventoy() {
    local url="${VENTOY_DOWNLOAD_BASE}/v${LATEST_TAG}/ventoy-${LATEST_TAG}-linux.tar.gz"
    local archive="/tmp/ventoy-${LATEST_TAG}-linux.tar.gz"

    info "下载 Ventoy $LATEST_TAG..."
    info "URL: $url"

    if command -v adl >/dev/null 2>&1; then
        adl --progress "$url" /tmp "ventoy-${LATEST_TAG}-linux.tar.gz" || {
            err "adl 下载失败"
            return 1
        }
    else
        curl -L --progress-bar -o "$archive" "$url" || {
            err "curl 下载失败"
            return 1
        }
    fi

    # SHA256 校验
    local sha_url="${VENTOY_DOWNLOAD_BASE}/v${LATEST_TAG}/sha256.txt"
    local sha_resp
    sha_resp=$(curl -sL --max-time 10 "$sha_url" 2>/dev/null) || true
    local expected_sha=""
    if [[ -n "$sha_resp" ]]; then
        expected_sha=$(grep "linux.tar.gz" <<< "$sha_resp" | awk '{print $1}')
    fi

    if [[ -n "$expected_sha" ]]; then
        local actual_sha
        actual_sha=$(shasum -a 256 "$archive" | awk '{print $1}')
        if [[ "$actual_sha" != "$expected_sha" ]]; then
            err "SHA256 校验失败!"
            err "期望: $expected_sha"
            err "实际: $actual_sha"
            return 1
        fi
        ok "SHA256 校验通过"
    else
        warn "无法获取 SHA256 校验值，跳过校验"
    fi

    # 解压
    info "解压..."
    local extract_dir="/tmp/ventoy-extract-$$"
    mkdir -p "$extract_dir"
    tar xzf "$archive" -C "$extract_dir" 2>/dev/null || {
        err "解压失败"
        rm -rf "$extract_dir"
        return 1
    }

    local v2d=""
    v2d=$(find "$extract_dir" -name "Ventoy2Disk.sh" -type f 2>/dev/null | head -1)
    if [[ -z "$v2d" ]]; then
        err "未找到 Ventoy2Disk.sh"
        rm -rf "$extract_dir"
        return 1
    fi

    VENTOY2DISK="$v2d"
    EXTRACT_DIR="$extract_dir"
    ok "Ventoy2Disk.sh: $v2d"
    return 0
}

# ─── 执行安装/升级 ──────────────────────────────────────
# Ventoy2Disk.sh -i 会自动检测已有安装并保留数据
do_install() {
    if [[ "${2:-}" == "--dry-run" ]]; then
        info "=== 安装计划 (dry-run) ==="
        info "目标设备: $VENTOY_DEVICE"
        info "EFI 分区: $EFI_PART"
        info "数据分区: $DATA_PART"
        info "当前版本: ${CURRENT_VERSION:-未知}"
        info "最新版本: $LATEST_TAG"
        info "下载包: ventoy-${LATEST_TAG}-linux.tar.gz"
        info "安装命令: sudo $VENTOY2DISK -i $VENTOY_DEVICE"
        info "ISO 数据不会被删除"
        return 0
    fi

    if [[ -z "$VENTOY_DEVICE" ]]; then
        err "未检测到 U 盘设备"
        return 1
    fi

    info "准备安装 Ventoy $LATEST_TAG"
    info "设备: $VENTOY_DEVICE"
    info "当前版本: ${CURRENT_VERSION:-未知} → $LATEST_TAG"
    info ""

    # 确认
    printf '即将安装 Ventoy（已有 Ventoy 时为升级，ISO 数据不会删除）。确认继续? [y/N] '
    local confirm
    read -r confirm || true
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        info "已取消"
        return 0
    fi

    # 下载
    if ! download_ventoy; then
        err "下载失败"
        return 1
    fi

    info ""
    info "执行安装/升级..."
    info "命令: sudo $VENTOY2DISK -i $VENTOY_DEVICE"
    info ""

    # 备份当前 ventoy.json
    if [[ -n "$DATA_PART" && -f "$DATA_PART/ventoy.json" ]]; then
        cp "$DATA_PART/ventoy.json" "$DATA_PART/ventoy.json.bak.$(date +%Y%m%d%H%M%S)"
        ok "已备份 ventoy.json"
    fi

    # 执行安装（-i 保留数据）
    sudo bash "$VENTOY2DISK" -i "$VENTOY_DEVICE" || {
        err "安装失败!"
        return 1
    }

    ok "安装完成!"
    info "请重新插拔 U 盘以生效"
    info "验证: ./ventoy.sh info"

    rm -rf "$EXTRACT_DIR" 2>/dev/null || true
    rm -f "/tmp/ventoy-${LATEST_TAG}-linux.tar.gz" 2>/dev/null || true
}

# ─── 主入口 ─────────────────────────────────────────────
case "$MODE" in
    info)
        info "检测 Ventoy 版本..."
        if ! read_ventoy_version; then
            err "未检测到 Ventoy U 盘"
            exit 1
        fi

        # 分区方案（MBR / GPT）
        if [[ -n "$VENTOY_DEVICE" ]]; then
            scheme=            scheme="未知"
            diskutil info "$VENTOY_DEVICE" 2>/dev/null | grep -q 'FDisk' && scheme="MBR"
            diskutil info "$VENTOY_DEVICE" 2>/dev/null | grep -q 'GUID_partition' && scheme="GPT"
            info "分区方案: $scheme"
        fi

        # 磁盘总容量
        if [[ -n "$VENTOY_DEVICE" ]]; then
            disk_total=            disk_total=$(diskutil info "$VENTOY_DEVICE" 2>/dev/null | grep 'Disk Size' | awk '{print $3, $4}')
            info "磁盘容量: $disk_total"
        fi

        # 基本信息
        ok "当前版本: $CURRENT_VERSION"
        [[ -n "$VENTOY_DEVICE" ]] && info "设备: $VENTOY_DEVICE"
        [[ -n "$EFI_PART" ]] && info "EFI 分区: $EFI_PART"
        [[ -n "$DATA_PART" ]] && info "数据分区: $DATA_PART"

        # EFI 分区大小
        if [[ -n "$EFI_PART" ]]; then
            efi_size=            efi_size=$(diskutil info "/dev/$EFI_PART" 2>/dev/null | grep 'Disk Size' | awk '{print $3, $4}')
            info "EFI 分区大小: $efi_size"
        fi

        # 数据分区空间
        if [[ -n "$DATA_PART" ]]; then
            disk_info=            disk_info=$(df -h "$DATA_PART" 2>/dev/null | tail -1)
            info "数据分区: $(echo $disk_info | awk '{print $2}') 总容量, $(echo $disk_info | awk '{print $4}') 可用"
        fi

        # ISO 数量统计
        if [[ -n "$DATA_PART" ]]; then
            iso_count=            iso_count=$(find "$DATA_PART" -maxdepth 1 -name '*.iso' -type f 2>/dev/null | wc -l | tr -d ' ')
            iso_size=$(du -sh "$DATA_PART" 2>/dev/null | awk '{print $1}')
            info "ISO 文件: $iso_count 个（约 $iso_size）"
        fi

        # 版本对比（查 GitHub）
        info ""
        info "正在查询 GitHub 最新版本..."
        if get_latest_version; then
            info ""
            if [[ "$CURRENT_VERSION" == "$LATEST_TAG" ]]; then
                ok "已是最新版本 $LATEST_TAG"
            elif version_gt "$CURRENT_VERSION" "$LATEST_TAG"; then
                warn "当前版本 $CURRENT_VERSION 高于已知最新版 $LATEST_TAG"
            else
                warn "有更新可用: $CURRENT_VERSION → $LATEST_TAG"
                info "运行 './ventoy.sh install' 升级（ISO 数据保留）"
            fi
        fi
        ;;
    check)
        info "检测 Ventoy 版本..."
        read_ventoy_version || exit 1
        ok "当前版本: $CURRENT_VERSION"
        get_latest_version || exit 1
        if [[ "$CURRENT_VERSION" == "$LATEST_TAG" ]]; then
            ok "已是最新版本"
        elif version_gt "$CURRENT_VERSION" "$LATEST_TAG"; then
            warn "当前版本高于已知最新版"
        else
            warn "有更新可用: $CURRENT_VERSION → $LATEST_TAG"
            info "运行 './ventoy.sh install' 升级"
        fi
        ;;
    install)
        info "检测 Ventoy U 盘..."
        find_ventoy_disk || { err "未检测到 Ventoy U 盘"; exit 1; }
        ok "设备: $VENTOY_DEVICE"
        get_latest_version || exit 1
        read_ventoy_version || true
        do_install "$MODE" "${2:-}"
        ;;
    update)
        info "检测 Ventoy 版本..."
        read_ventoy_version || exit 1
        get_latest_version || exit 1
        if [[ "$CURRENT_VERSION" == "$LATEST_TAG" ]]; then
            ok "已是最新版本 $LATEST_TAG，无需升级"
            exit 0
        fi
        do_install "$MODE" "${2:-}"
        ;;
    version)
        get_latest_version || exit 1
        ;;
    *)
        echo "用法: $0 {info|check|install|update|version}"
        echo ""
        echo "  info      检测当前 U 盘上的 Ventoy 版本"
        echo "  check     检测当前版本并与最新版对比"
        echo "  install   安装/升级 Ventoy（ISO 数据保留，需 sudo）"
        echo "  install --dry-run  只显示安装计划"
        echo "  update    检测到有更新时升级（需 sudo）"
        echo "  version   只查 GitHub 最新版"
        exit 1
        ;;
esac
