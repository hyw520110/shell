#!/usr/bin/env bash
# Ventoy 版本检测与更新脚本
#
# 用法:
#   ./ventoy.sh info              检测当前 U 盘上的 Ventoy 版本
#   ./ventoy.sh check             检测当前版本并与最新版对比
#   ./ventoy.sh update            下载最新版并升级（需 sudo）
#   ./ventoy.sh update --dry-run  只显示升级计划，不执行
#   ./ventoy.sh version           只查 GitHub 最新版
#
# 特性:
#   - 通过 EFI 分区 ventoy.json 读取当前版本
#   - 通过 GitHub API 获取最新版本
#   - 升级不格式化 U 盘，保留所有 ISO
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
SUDO_REEXEC=0

# ─── 日志 ───────────────────────────────────────────────
log()  { printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2"; }
info() { log INFO "$1"; }
ok()   { log OK  "$1"; }
warn() { log WARN "$1"; }
err()  { log ERROR "$1" >&2; }

# ─── 查找磁盘上的 EFI 分区 ──────────────────────────────
# GPT: 分区类型显示 "EFI"
# MBR: 分区类型显示 "0xEF"
# diskutil list 输出格式:  行号: 类型 名称 大小 标识符
# 取最后一列（标识符）作为分区设备节点
find_efi_partition() {
    local disk="$1"
    local efi
    # GPT: "EFI" 在 TYPE 列
    efi=$(diskutil list "$disk" 2>/dev/null | grep 'EFI' | head -1 | awk '{print $NF}')
    [[ -n "$efi" ]] && { printf '%s' "$efi"; return 0; }
    # MBR: "0xEF" 在 TYPE 列
    efi=$(diskutil list "$disk" 2>/dev/null | grep '0xEF' | head -1 | awk '{print $NF}')
    [[ -n "$efi" ]] && { printf '%s' "$efi"; return 0; }
    return 1
}

# ─── 查找磁盘上的数据分区 ──────────────────────────────
# GPT: "Microsoft Basic Data"
# MBR: "Windows_NTFS" 或 ExFAT
find_data_partition() {
    local disk="$1"
    local data
    # GPT
    data=$(diskutil list "$disk" 2>/dev/null | grep 'Microsoft Basic Data' | head -1 | awk '{print $NF}')
    [[ -n "$data" ]] && { printf '%s' "$data"; return 0; }
    # MBR
    data=$(diskutil list "$disk" 2>/dev/null | grep -E 'Windows_NTFS|ExFAT' | head -1 | awk '{print $NF}')
    [[ -n "$data" ]] && { printf '%s' "$data"; return 0; }
    return 1
}

# ─── 查找 Ventoy U 盘 ───────────────────────────────────
find_ventoy_disk() {
    # 方法1: 检查 /Volumes 下 ventoy.json（Ventoy 1.0.99+ 数据分区根目录）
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

    # 方法2: 扫描所有磁盘，找 EFI + Data 组合（GPT 或 MBR）
    local disk
    for disk in $(diskutil list 2>/dev/null | grep '^/dev/' | awk '{print $1}'); do
        # 跳过内置磁盘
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

# ─── 挂载 EFI 分区并读取版本 ────────────────────────────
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

    # 数据分区没有 ventoy.json，尝试挂载 EFI 分区读取
    if [[ -z "$EFI_PART" ]]; then
        find_ventoy_disk || return 1
    fi
    if [[ -z "$EFI_PART" ]]; then
        err "未找到 EFI 分区"
        return 1
    fi

    local efi_mount="/tmp/ventoy_efi_$$"
    mkdir -p "$efi_mount"

    # 用 sudo 挂载 EFI 分区
    if ! sudo mount -t msdos "$EFI_PART" "$efi_mount" 2>/dev/null; then
        # 如果不是 root，自动用 sudo 重新执行
        if [[ "$SUDO_REEXEC" -eq 0 && "$(id -u)" -ne 0 ]]; then
            info "需要 sudo 权限读取 EFI 分区，自动提升..."
            SUDO_REEXEC=1
            exec sudo bash "$0" "$MODE" "${@:2}"
        fi
        err "无法挂载 EFI 分区: $EFI_PART"
        rmdir "$efi_mount" 2>/dev/null || true
        return 1
    fi

    local json_file=""
    if [[ -f "$efi_mount/ventoy/ventoy.json" ]]; then
        json_file="$efi_mount/ventoy/ventoy.json"
    elif [[ -f "$efi_mount/ventoy.json" ]]; then
        json_file="$efi_mount/ventoy.json"
    fi

    if [[ -n "$json_file" ]]; then
        CURRENT_VERSION=$(python3 -c "
import json, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
    print(d.get('version', 'unknown'))
except:
    print('unknown')
" "$json_file" 2>/dev/null || echo "unknown")
    else
        # 从 Ventoy2Disk.sh 提取版本号（macOS grep -oP 不可用，用 sed）
        local v2d=""
        if [[ -f "$efi_mount/ventoy/Ventoy2Disk.sh" ]]; then
            v2d="$efi_mount/ventoy/Ventoy2Disk.sh"
        elif [[ -f "$efi_mount/Ventoy2Disk.sh" ]]; then
            v2d="$efi_mount/Ventoy2Disk.sh"
        fi
        if [[ -n "$v2d" ]]; then
            CURRENT_VERSION=$(sed -n 's/.*VENTOY_VERSION="\([^"]*\)".*/\1/p' "$v2d" 2>/dev/null | head -1)
            [[ -z "$CURRENT_VERSION" ]] && CURRENT_VERSION=$(sed -n 's/.*VERSION="\([^"]*\)".*/\1/p' "$v2d" 2>/dev/null | head -1)
        fi
        [[ -z "$CURRENT_VERSION" ]] && CURRENT_VERSION="unknown"
    fi

    sudo umount "$efi_mount" 2>/dev/null || true
    rmdir "$efi_mount" 2>/dev/null || true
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

# ─── 下载 Ventoy ───────────────────────────────────────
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

    # 获取 SHA256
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

    # 找到 Ventoy2Disk.sh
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

# ─── 执行升级 ───────────────────────────────────────────
do_update() {
    if [[ "${2:-}" == "--dry-run" ]]; then
        info "=== 升级计划 (dry-run) ==="
        info "当前版本: $CURRENT_VERSION"
        info "最新版本: $LATEST_TAG"
        info "目标设备: $VENTOY_DEVICE"
        info "EFI 分区: $EFI_PART"
        info "数据分区: $DATA_PART"
        info "下载包: ventoy-${LATEST_TAG}-linux.tar.gz"
        info "升级命令: sudo $VENTOY2DISK -i $VENTOY_DEVICE"
        info "ISO 数据不会被删除"
        return 0
    fi

    if [[ "$CURRENT_VERSION" == "$LATEST_TAG" ]]; then
        ok "已是最新版本 $LATEST_TAG，无需升级"
        return 0
    fi

    if version_gt "$CURRENT_VERSION" "$LATEST_TAG"; then
        warn "当前版本 $CURRENT_VERSION 高于已知最新版 $LATEST_TAG（可能是测试版）"
    fi

    info "准备升级: $CURRENT_VERSION → $LATEST_TAG"
    info "设备: $VENTOY_DEVICE"
    info ""

    # 确认
    printf '即将升级 Ventoy (ISO 数据不会删除)。确认继续? [y/N] '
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
    info "执行升级..."
    info "命令: sudo $VENTOY2DISK -i $VENTOY_DEVICE"
    info ""

    # 备份当前 ventoy.json
    if [[ -n "$DATA_PART" && -f "$DATA_PART/ventoy.json" ]]; then
        cp "$DATA_PART/ventoy.json" "$DATA_PART/ventoy.json.bak.$(date +%Y%m%d%H%M%S)"
        ok "已备份 ventoy.json"
    fi

    # 执行升级
    sudo bash "$VENTOY2DISK" -i "$VENTOY_DEVICE" || {
        err "升级失败!"
        return 1
    }

    ok "升级完成!"
    info "请重新插拔 U 盘以生效"
    info "验证: ./ventoy.sh info"

    # 清理
    rm -rf "$EXTRACT_DIR" 2>/dev/null || true
    rm -f "/tmp/ventoy-${LATEST_TAG}-linux.tar.gz" 2>/dev/null || true
}

# ─── 主入口 ─────────────────────────────────────────────
case "$MODE" in
    info)
        info "检测 Ventoy 版本..."
        if read_ventoy_version; then
            ok "当前版本: $CURRENT_VERSION"
            [[ -n "$VENTOY_DEVICE" ]] && info "设备: $VENTOY_DEVICE"
            [[ -n "$EFI_PART" ]] && info "EFI: $EFI_PART"
            [[ -n "$DATA_PART" ]] && info "数据: $DATA_PART"
        else
            err "未检测到 Ventoy U 盘"
            err "提示: 如果 EFI 分区需要挂载，请用 sudo 运行: sudo $0 info"
            exit 1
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
            info "运行 './ventoy.sh update' 升级"
        fi
        ;;
    update)
        info "检测 Ventoy 版本..."
        read_ventoy_version || exit 1
        get_latest_version || exit 1
        do_update "$MODE" "${2:-}"
        ;;
    version)
        get_latest_version || exit 1
        ;;
    *)
        echo "用法: $0 {info|check|update|version}"
        echo ""
        echo "  info      检测当前 U 盘上的 Ventoy 版本"
        echo "  check     检测当前版本并与最新版对比"
        echo "  update    下载最新版并升级（需 sudo）"
        echo "  update --dry-run  只显示升级计划"
        echo "  version   只查 GitHub 最新版"
        exit 1
        ;;
esac
