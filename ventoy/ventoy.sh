#!/usr/bin/env bash
# Ventoy 版本检测与安装/升级脚本
#
# 用法:
#   ./ventoy.sh info              检测当前 U 盘上的 Ventoy 版本
#   ./ventoy.sh check             检测当前版本并与最新版对比
#   ./ventoy.sh install           下载 Ventoy 桌面软件包到 U 盘
#   ./ventoy.sh install --dry-run 只显示安装计划
#   ./ventoy.sh upgrade           升级 U 盘上的 Ventoy（不删 ISO，需 sudo）
#   ./ventoy.sh upgrade --dry-run 只显示升级计划
#   ./ventoy.sh version           只查 GitHub 最新版
#
# 特性:
#   - 用 sudo grep 直接搜索 EFI 分区原始设备（找到即停，快速）
#   - 支持 GPT/MBR 分区自动检测
#   - install: 下载 Ventoy 桌面软件包（linux.tar.gz）到 U 盘
#   - upgrade: 用 Ventoy2Disk.sh -i 升级 U 盘上的 Ventoy（保留 ISO）
#   - 下载后 SHA256 校验，adl 输出过滤为简洁进度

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

# ─── adl 输出过滤 ───────────────────────────────────────
# 将 adl/aria2 的冗长输出过滤为简洁进度行
format_download_output() {
    LC_ALL=C awk '
        {
            sub(/\r$/, "")
            if ($0 ~ /^\[#/) {
                amount = $2
                percent = ""
                if (match(amount, /\([0-9.]+%\)/)) {
                    percent = substr(amount, RSTART + 1, RLENGTH - 2)
                    amount = substr(amount, 1, RSTART - 1)
                }
                speed = "未知"
                eta = "计算中"
                for (i = 3; i <= NF; i++) {
                    if ($i ~ /^DL:/) { speed = substr($i, 4); sub(/\]$/, "", speed) }
                    if ($i ~ /^ETA:/) { eta = substr($i, 5); sub(/\]$/, "", eta) }
                }
                if (percent == "") percent = "等待连接"
                printf "[进度] %s | %s | %s/s | 剩余 %s\n", percent, amount, speed, eta
                fflush()
                next
            }
            if ($0 ~ /^[[:space:]]*$/ ||
                $0 ~ /^[[:space:]]*\*\*\* Download Progress Summary/ ||
                $0 ~ /^=+$/ || $0 ~ /^-+$/ || $0 ~ /^FILE: /) next
            print
            fflush()
        }'
}

render_download_output() {
    local dynamic=0
    [[ -t 1 ]] && dynamic=1
    LC_ALL=C awk -v dynamic="$dynamic" '
        /^\[进度\]/ {
            if (dynamic) printf "\r\033[K%s", $0
            else print
            fflush()
            next
        }
        {
            if (dynamic) printf "\r\033[K"
            print
            fflush()
        }'
}

# ─── 查找磁盘上的 EFI 分区 ──────────────────────────────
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

    local disk
    for disk in $(diskutil list 2>/dev/null | grep '^/dev/' | awk '{print $1}'); do
        diskutil info "$disk" 2>/dev/null | grep -q 'internal, physical' && continue
        local efi_part data_part
        efi_part=$(find_efi_partition "$disk") || true
        data_part=$(find_data_partition "$disk") || true
        if [[ -n "$efi_part" && -n "$data_part" ]]; then
            VENTOY_DEVICE="$disk"
            EFI_PART="$efi_part"
            local mp
            mp=$(diskutil info "/dev/$data_part" 2>/dev/null | grep 'Mount Point' | sed 's/.*Mount Point:[[:space:]]*//' | xargs)
            [[ -n "$mp" && -d "$mp" ]] && DATA_PART="$mp" || DATA_PART="$data_part"
            return 0
        fi
    done

    return 1
}

# ─── 读取 Ventoy 版本 ───────────────────────────────────
read_ventoy_version() {
    if [[ -z "$VENTOY_DEVICE" ]]; then
        find_ventoy_disk || return 1
    fi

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

    if [[ -z "$EFI_PART" ]]; then
        find_ventoy_disk || return 1
    fi
    if [[ -z "$EFI_PART" ]]; then
        err "未找到 EFI 分区"
        return 1
    fi

    local efi_dev="/dev/$EFI_PART"

    CURRENT_VERSION=$(sudo grep -m 1 -aoE 'VENTOY_VERSION="[^"]*"' "$efi_dev" 2>/dev/null | head -1 | sed 's/VENTOY_VERSION="//;s/"//')

    if [[ -z "$CURRENT_VERSION" || "$CURRENT_VERSION" == "unknown" ]]; then
        local efi_data
        efi_data=$(sudo dd if="$efi_dev" bs=1M count=33 2>/dev/null | strings)
        CURRENT_VERSION=$(echo "$efi_data" | grep -oE 'VENTOY_VERSION="[^"]*"' | head -1 | sed 's/VENTOY_VERSION="//;s/"//')
    fi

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

# ─── 人类可读文件大小 ───────────────────────────────────
human_size() {
    local size="$1"
    if [[ "$size" -ge 1073741824 ]]; then
        awk -v s="$size" 'BEGIN { printf "%.1fG", s/1073741824 }'
    elif [[ "$size" -ge 1048576 ]]; then
        awk -v s="$size" 'BEGIN { printf "%.0fM", s/1048576 }'
    elif [[ "$size" -ge 1024 ]]; then
        awk -v s="$size" 'BEGIN { printf "%.0fK", s/1024 }'
    else
        printf '%sB' "$size"
    fi
}

# ─── 下载文件（带进度过滤）──────────────────────────────
download_file() {
    local url="$1"
    local dest_dir="$2"
    local filename="$3"

    if command -v adl >/dev/null 2>&1; then
        # ADL_AUTO_MIRROR=0 禁止自动添加镜像
        # ADL_PROXY_MODE=auto 让 adl 自行测速选择直连或代理
        ADL_AUTO_MIRROR=0 ADL_PROXY_MODE=auto adl --progress "$url" "$dest_dir" "$filename" 2>&1 | format_download_output | render_download_output || {
            err "adl 下载失败"
            return 1
        }
    else
        curl -L --progress-bar -o "$dest_dir/$filename" "$url" || {
            err "curl 下载失败"
            return 1
        }
    fi
    return 0
}

# ─── 下载 Ventoy 桌面软件包并解压启动 ──────────────────
# linux.tar.gz 包含 Ventoy2Disk.sh 等桌面工具
# 下载到 ~/Downloads，解压后启动 Ventoy2Disk.sh
download_desktop() {
    local url="${VENTOY_DOWNLOAD_BASE}/v${LATEST_TAG}/ventoy-${LATEST_TAG}-linux.tar.gz"
    local target_dir="${HOME}/Downloads"
    local target="$target_dir/ventoy-${LATEST_TAG}-linux.tar.gz"

    info "下载 Ventoy 桌面软件包 $LATEST_TAG 到 ~/Downloads..."

    # 获取 SHA256
    local sha_url="${VENTOY_DOWNLOAD_BASE}/v${LATEST_TAG}/sha256.txt"
    local sha_resp
    sha_resp=$(curl -sL --max-time 10 "$sha_url" 2>/dev/null) || true
    local expected_sha=""
    if [[ -n "$sha_resp" ]]; then
        expected_sha=$(grep "linux.tar.gz" <<< "$sha_resp" | awk '{print $1}')
    fi

    # 文件已存在时直接校验，不重复下载
    local archive="$target_dir/ventoy-${LATEST_TAG}-linux.tar.gz"
    local sha_verified=0
    if [[ -f "$archive" ]]; then
        info "文件已存在，直接校验: $archive"
        local actual_sha
        actual_sha=$(shasum -a 256 "$archive" | awk '{print $1}')
        if [[ "$actual_sha" == "$expected_sha" ]]; then
            ok "SHA256 校验通过，文件已就绪"
            sha_verified=1
        else
            warn "SHA256 不匹配，重新下载"
            rm -f "$archive"
            if ! download_file "$url" "$target_dir" "ventoy-${LATEST_TAG}-linux.tar.gz"; then
                return 1
            fi
        fi
    else
        # 下载
        if ! download_file "$url" "$target_dir" "ventoy-${LATEST_TAG}-linux.tar.gz"; then
            return 1
        fi
    fi

    # SHA256 校验（仅未通过时执行）
    if [[ "$sha_verified" -eq 0 && -n "$expected_sha" ]]; then
        local actual_sha
        actual_sha=$(shasum -a 256 "$target" | awk '{print $1}')
        if [[ "$actual_sha" != "$expected_sha" ]]; then
            err "SHA256 校验失败!"
            err "期望: $expected_sha"
            err "实际: $actual_sha"
            return 1
        fi
        ok "SHA256 校验通过"
    elif [[ "$sha_verified" -eq 0 ]]; then
        warn "无法获取 SHA256 校验值，跳过校验"
    fi

    # 解压到 ~/Downloads/（tar.gz 内部已含 ventoy-${LATEST_TAG}/ 目录）
    local extract_dir="$target_dir/ventoy-${LATEST_TAG}"
    info "解压到 $extract_dir ..."
    tar xzf "$target" -C "$target_dir" 2>/dev/null || {
        err "解压失败"
        return 1
    }

    # 修补 VentoyWeb.sh 的 macOS 兼容性（stat -c → stat -f）
    local vw="$extract_dir/VentoyWeb.sh"
    if [[ -f "$vw" ]]; then
        sed -i '' "s/stat -c .%s. \$LOGFILE/stat -f .%z. \$LOGFILE/g" "$vw" 2>/dev/null || true
        sed -i '' "s/\[ \$logsize -gt/\[ \"\$logsize\" -gt/g" "$vw" 2>/dev/null || true
        ok "已修补 macOS 兼容性"
    fi

    # 启动 VentoyWeb.sh（Web UI，端口 24680，需 sudo）
    local vw="$extract_dir/VentoyWeb.sh"
    if [[ -z "$vw" ]]; then
        err "未找到 VentoyWeb.sh"
        return 1
    fi

    ok "解压完成: $vw"

    info ""
    info "Ventoy 桌面版（VentoyWeb.sh/V2DServer）是 Linux 二进制，macOS 无法运行"
    info ""
    info "升级 Ventoy 的两种方式："
    info "  1. 用 Ventoy 引导 ventoy-1.1.19-livecd.iso（已在 U 盘上）"
    info "     → LiveCD 启动后运行 Ventoy2Disk.sh -i /dev/sdX 升级"
    info "  2. 在 Linux 上运行:"
    info "     tar xzf ventoy-${LATEST_TAG}-linux.tar.gz"
    info "     cd ventoy-${LATEST_TAG}"
    info "     sudo ./Ventoy2Disk.sh -i /dev/sdX"
    info ""
    info "解压目录: $extract_dir"
    return 0
}

# ─── 下载 Ventoy 安装包（用于升级 U 盘）────────────────
download_ventoy_tool() {
    local url="${VENTOY_DOWNLOAD_BASE}/v${LATEST_TAG}/ventoy-${LATEST_TAG}-linux.tar.gz"
    local archive="/tmp/ventoy-${LATEST_TAG}-linux.tar.gz"

    info "下载 Ventoy $LATEST_TAG 安装包..."

    if ! download_file "$url" /tmp "ventoy-${LATEST_TAG}-linux.tar.gz"; then
        return 1
    fi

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
            return 1
        fi
        ok "SHA256 校验通过"
    fi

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

# ─── 执行 install: 下载桌面软件包 ─────────────────────
do_install() {
    if [[ "${2:-}" == "--dry-run" ]]; then
        get_latest_version || return 1
        info "=== 安装计划 (dry-run) ==="
        info "下载: Ventoy 桌面软件包 $LATEST_TAG (linux.tar.gz)"
        info "目标: ~/Downloads/ventoy-${LATEST_TAG}-linux.tar.gz"
        info "解压: ~/Downloads/ventoy-${LATEST_TAG}/"
        info "启动: sudo VentoyWeb.sh（Web UI 端口 24680）"
        info "浏览器访问 http://127.0.0.1:24680 配置 Ventoy"
        return 0
    fi

    get_latest_version || return 1
    download_desktop
}

# ─── 执行 upgrade: 升级 U 盘上的 Ventoy ─────────────────
do_upgrade() {
    if [[ "${2:-}" == "--dry-run" ]]; then
        info "=== 升级计划 (dry-run) ==="
        info "目标设备: $VENTOY_DEVICE"
        info "当前版本: ${CURRENT_VERSION:-未知}"
        info "最新版本: $LATEST_TAG"
        info "下载包: ventoy-${LATEST_TAG}-linux.tar.gz"
        info "升级命令: sudo Ventoy2Disk.sh -i $VENTOY_DEVICE"
        info "ISO 数据不会被删除"
        return 0
    fi

    if [[ -z "$VENTOY_DEVICE" ]]; then
        err "未检测到 U 盘设备"
        return 1
    fi

    info "准备升级 Ventoy $LATEST_TAG"
    info "设备: $VENTOY_DEVICE"
    info "当前版本: ${CURRENT_VERSION:-未知} → $LATEST_TAG"
    info ""

    printf '即将升级 U 盘上的 Ventoy（ISO 数据不会删除）。确认继续? [y/N] '
    local confirm
    read -r confirm || true
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        info "已取消"
        return 0
    fi

    if ! download_ventoy_tool; then
        err "下载失败"
        return 1
    fi

    info ""
    info "执行升级..."
    info "命令: sudo $VENTOY2DISK -i $VENTOY_DEVICE"
    info ""

    if [[ -n "$DATA_PART" && -f "$DATA_PART/ventoy.json" ]]; then
        cp "$DATA_PART/ventoy.json" "$DATA_PART/ventoy.json.bak.$(date +%Y%m%d%H%M%S)"
        ok "已备份 ventoy.json"
    fi

    sudo bash "$VENTOY2DISK" -i "$VENTOY_DEVICE" || {
        err "升级失败!"
        return 1
    }

    ok "升级完成!"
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

        if [[ -n "$VENTOY_DEVICE" ]]; then
            scheme="未知"
            diskutil info "$VENTOY_DEVICE" 2>/dev/null | grep -q 'FDisk' && scheme="MBR"
            diskutil info "$VENTOY_DEVICE" 2>/dev/null | grep -q 'GUID_partition' && scheme="GPT"
            info "分区方案: $scheme"
        fi

        if [[ -n "$VENTOY_DEVICE" ]]; then
            disk_total=$(diskutil info "$VENTOY_DEVICE" 2>/dev/null | grep 'Disk Size' | awk '{print $3, $4}')
            info "磁盘容量: $disk_total"
        fi

        ok "当前版本: $CURRENT_VERSION"
        [[ -n "$VENTOY_DEVICE" ]] && info "设备: $VENTOY_DEVICE"
        [[ -n "$EFI_PART" ]] && info "EFI 分区: $EFI_PART"
        [[ -n "$DATA_PART" ]] && info "数据分区: $DATA_PART"

        if [[ -n "$EFI_PART" ]]; then
            efi_size=$(diskutil info "/dev/$EFI_PART" 2>/dev/null | grep 'Disk Size' | awk '{print $3, $4}')
            info "EFI 分区大小: $efi_size"
        fi

        if [[ -n "$DATA_PART" ]]; then
            disk_info=$(df -h "$DATA_PART" 2>/dev/null | tail -1)
            info "数据分区: $(echo $disk_info | awk '{print $2}') 总容量, $(echo $disk_info | awk '{print $4}') 可用"
        fi

        if [[ -n "$DATA_PART" ]]; then
            iso_count=$(find "$DATA_PART" -maxdepth 1 -name '*.iso' -type f 2>/dev/null | wc -l | tr -d ' ')
            iso_size=$(du -sh "$DATA_PART" 2>/dev/null | awk '{print $1}')
            info "ISO 文件: $iso_count 个（约 $iso_size）"
        fi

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
                info "运行 './ventoy.sh upgrade' 升级（ISO 数据保留）"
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
            info "运行 './ventoy.sh upgrade' 升级"
        fi
        ;;
    install)
        find_ventoy_disk || { err "未检测到 Ventoy U 盘"; exit 1; }
        do_install "$MODE" "${2:-}"
        ;;
    upgrade)
        info "检测 Ventoy 版本..."
        read_ventoy_version || exit 1
        get_latest_version || exit 1
        if [[ "$CURRENT_VERSION" == "$LATEST_TAG" ]]; then
            ok "已是最新版本 $LATEST_TAG，无需升级"
            exit 0
        fi
        do_upgrade "$MODE" "${2:-}"
        ;;
    version)
        get_latest_version || exit 1
        ;;
    *)
        echo "用法: $0 {info|check|install|upgrade|version}"
        echo ""
        echo "  info      检测当前 U 盘上的 Ventoy 版本"
        echo "  check     检测当前版本并与最新版对比"
        echo "  install   下载 Ventoy 桌面软件包到 U 盘"
        echo "  upgrade   升级 U 盘上的 Ventoy（ISO 数据保留，需 sudo）"
        echo "  version   只查 GitHub 最新版"
        exit 1
        ;;
esac
