#!/usr/bin/env bash
#===============================================================================
# SMBus 协议层主动探测脚本 (Linux Live USB 通用版)
#
# 兼容: Deepin / UOS / Ubuntu / Linux Mint / Fedora / Arch 等 Live ISO
# 用途: 向 SMBus 总线发事务，探测电池 BMS (地址 0x0B) 是否有应答
#
# 用法: bash smbus.sh
#       (脚本可放在 Ventoy U 盘任意位置，自动定位自身)
#
# 依赖: i2c-tools (自动安装) 或 python3-smbus (备选)
#===============================================================================

set -o pipefail

# 颜色输出
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $1"; }
ok()    { echo -e "${GREEN}[OK]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
fail()  { echo -e "${RED}[FAIL]${NC} $1"; }

#===============================================================================
# 0. 定位脚本自身路径 + 检查 root 权限 (合并，避免 sudo re-exec 重复输出)
#===============================================================================
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
[ -f "$SCRIPT_PATH" ] || SCRIPT_PATH="$0"

if [ "$(id -u)" -ne 0 ]; then
    exec sudo bash "$SCRIPT_PATH" "$@"
fi

# macOS 检测：SMBus 用户空间接口 (/dev/i2c-*) 仅 Linux 提供，macOS 无此设备节点
if [ "$(uname -s)" = "Darwin" ]; then
    echo ""
    echo "============================================================"
    echo "  SMBus 协议层主动探测"
    echo "  $(date '+%Y-%m-%d %H:%M:%S')"
    echo "============================================================"
    echo ""
    fail "此脚本需在 Linux Live USB 环境中运行"
    info "macOS 不提供 /dev/i2c-* 用户空间 SMBus 接口，无法探测"
    info "请从 Ventoy U 盘启动 Linux Live ISO 后再运行此脚本"
    exit 1
fi

# Linux 环境：输出头部（仅一次）
echo ""
echo "============================================================"
echo "  SMBus 协议层主动探测"
echo "  $(date '+%Y-%m-%d %H:%M:%S')"
echo "============================================================"
echo ""

#===============================================================================
# 1. 检测发行版并安装 i2c-tools
#===============================================================================
info "检测系统环境..."

DISTRO="unknown"
if [ -f /etc/os-release ]; then
    . /etc/os-release
    DISTRO=$ID
elif [ -f /etc/deepin-version ]; then
    DISTRO="deepin"
elif [ -f /etc/uos-version ]; then
    DISTRO="uos"
fi

I2C_AVAILABLE=false
if command -v i2cdetect &>/dev/null && command -v i2cget &>/dev/null; then
    I2C_AVAILABLE=true
    ok "i2c-tools 已安装"
else
    info "i2c-tools 未安装，尝试安装..."
    INSTALLED=false
    if command -v apt-get &>/dev/null; then
        apt-get update -qq 2>/dev/null && apt-get install -y -qq i2c-tools 2>/dev/null && INSTALLED=true
    fi
    if [ "$INSTALLED" = false ] && command -v dnf &>/dev/null; then
        dnf install -y -q i2c-tools 2>/dev/null && INSTALLED=true
    fi
    if [ "$INSTALLED" = false ] && command -v pacman &>/dev/null; then
        pacman -Sy --noconfirm i2c-tools 2>/dev/null && INSTALLED=true
    fi
    if [ "$INSTALLED" = false ] && command -v zypper &>/dev/null; then
        zypper install -y -q i2c-tools 2>/dev/null && INSTALLED=true
    fi
    if [ "$INSTALLED" = true ]; then
        ok "i2c-tools 安装成功"
        I2C_AVAILABLE=true
    else
        warn "i2c-tools 安装失败，尝试 python3-smbus 备选..."
    fi
fi

#===============================================================================
# 2. 加载 i2c-dev 内核模块 + 检查设备节点
#===============================================================================
modprobe i2c-dev 2>/dev/null || true
modprobe i2c-i801 2>/dev/null || true

I2C_BUSES=""
for dev in /dev/i2c-*; do
    [ -e "$dev" ] && I2C_BUSES="$I2C_BUSES $dev"
done

if [ -z "$I2C_BUSES" ]; then
    fail "未找到 /dev/i2c-* 设备节点"
    info "手动加载: sudo modprobe i2c-dev；检查: dmesg | grep i2c"
    exit 1
fi

I2C_BUS=$(echo $I2C_BUSES | awk '{print $1}')
I2C_BUS_NUM=${I2C_BUS#/dev/i2c-}
ok "使用总线: $I2C_BUS"

#===============================================================================
# 3. 扫描总线 + 向电池地址 0x0B 发 SMBus 事务
#===============================================================================
BATTERY_RESPOND=false
BATTERY_DATA=""

if [ "$I2C_AVAILABLE" = true ]; then
    i2cdetect -y "$I2C_BUS_NUM" 2>/dev/null || warn "i2cdetect 执行失败"

    # 向 0x0B 发事务（读字节/读字/ManufacturerName/DeviceName/SerialNumber/ManufactureDate/FirmwareVersion）
    for desc in "0x01:字节:电池状态" "0x01:w:电池状态word" "0x20:ManufacturerName" "0x21:DeviceName" "0x22:SerialNumber" "0x1B:ManufactureDate" "0x1C:FirmwareVersion"; do
        cmd="${desc%%:*}"; rest="${desc#*:}"; label="${rest#*:}"; mode="${rest%%:*}"
        [ "$mode" = "字节" ] && mode="" || { [ "$mode" = "w" ] && mode="w"; mode=""; }
        result=$(i2cget -y "$I2C_BUS_NUM" 0x0b "$cmd" ${mode} 2>&1)
        rc=$?
        if [ $rc -eq 0 ]; then
            ok "0x0B $label 有应答: $result"
            BATTERY_RESPOND=true
            BATTERY_DATA="$BATTERY_DATA $label=$result"
        else
            fail "0x0B $label 无应答 (rc=$rc)"
        fi
    done
else
    info "i2c-tools 不可用，尝试 python3-smbus 备选..."
    if command -v python3 &>/dev/null; then
        python3 << 'PYEOF'
import sys
try:
    import smbus
except ImportError:
    print("[FAIL] python3-smbus 不可用且无网络安装")
    sys.exit(1)
bus = smbus.SMBus(0)
try:
    data = bus.read_byte_data(0x0b, 0x20)
    print(f"[OK] 地址 0x0B 有应答! ManufacturerName: {data}")
except Exception as e:
    print(f"[FAIL] 地址 0x0B 无应答: {e}")
PYEOF
        [ $? -eq 0 ] && BATTERY_RESPOND=true
    else
        warn "python3 不可用，无法使用备选方案"
    fi
fi

#===============================================================================
# 4. 复位/唤醒尝试
#===============================================================================
if [ "$I2C_AVAILABLE" = true ]; then
    i2cset -y "$I2C_BUS_NUM" 0x0c 0x01 2>/dev/null || info "Alert 0x0C 无应答"
    i2cset -y "$I2C_BUS_NUM" 0x0b 0x02 0x00 2>/dev/null || info "复位命令无应答"
    i2cset -y "$I2C_BUS_NUM" 0x0b 0x04 0x00 2>/dev/null || info "唤醒命令无应答"
    sleep 2
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x01 w 2>&1)
    [ $? -eq 0 ] && { ok "重试成功! 电池状态: $result"; BATTERY_RESPOND=true; } \
                || fail "重试仍无应答"
fi

#===============================================================================
# 5. 全地址扫描
#===============================================================================
FOUND_DEVS=""
if [ "$I2C_AVAILABLE" = true ]; then
    for addr in $(seq 4 255); do
        hex_addr=$(printf "0x%02x" "$addr")
        result=$(i2cget -y "$I2C_BUS_NUM" "$hex_addr" 0x01 w 2>/dev/null)
        [ $? -eq 0 ] && { FOUND_DEVS="$FOUND_DEVS $hex_addr"; ok "应答: $hex_addr → $result"; }
    done
fi

[ -z "$FOUND_DEVS" ] && fail "总线上无任何设备应答"

#===============================================================================
# 6. 总结
#===============================================================================
echo ""
echo "============================================================"
echo "  探测总结"
echo "============================================================"
echo "  SMBus 总线: $I2C_BUS  |  电池 BMS: 0x0B"
echo ""

if [ "$BATTERY_RESPOND" = true ]; then
    ok "电池 BMS (0x0B) 有应答! 数据: $BATTERY_DATA"
    echo "  结论: 电池芯片正常，问题可能在 macOS 驱动/SMC 层面"
    echo "  建议: 回到 macOS 后重置 SMC / 重装系统 / 更新 macOS"
elif [ -n "$FOUND_DEVS" ]; then
    warn "电池 BMS (0x0B) 未应答，但总线上有其他设备: $FOUND_DEVS"
    echo "  结论: 总线通，但电池数据线可能单独断"
    echo "  建议: 万用表排查 SDA/SCL 走线通断"
else
    fail "总线上无任何设备应答"
    echo "  结论: SMBus 物理总线完全无活动设备"
    echo "  可能原因: SDA/SCL 断路 / 连接器接触不良 / BMS 损坏 / 电池没电"
    echo "  建议: 万用表排查供电电压 (10~12.6V)"
    echo "        有电压无应答 = 数据线断；无电压 = 电池没电或供电断"
fi

echo ""
echo "============================================================"
echo "  探测完成 - $(date '+%Y-%m-%d %H:%M:%S')"
echo "============================================================"
