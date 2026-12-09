#!/usr/bin/env bash
#===============================================================================
# SMBus 协议层主动探测脚本 (Linux Live USB 通用版)
#
# 兼容: Deepin / UOS / Ubuntu / Linux Mint / Fedora / Arch 等 Live ISO
# 用途: 向 SMBus 总线发事务，探测电池 BMS (地址 0x0B) 是否有应答
#
# 用法: bash smbus_probe_linux.sh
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

echo ""
echo "============================================================"
echo "  SMBus 协议层主动探测 - MacBookPro12,1"
echo "  $(date '+%Y-%m-%d %H:%M:%S')"
echo "============================================================"
echo ""

#===============================================================================
# 0. 定位脚本自身路径 (Ventoy U 盘可能挂载在任意位置)
#===============================================================================
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
if [ ! -f "$SCRIPT_PATH" ]; then
    SCRIPT_PATH="$0"
fi
info "脚本路径: $SCRIPT_PATH"

#===============================================================================
# 1. 检查 root 权限
#===============================================================================
if [ "$(id -u)" -ne 0 ]; then
    warn "需要 root 权限，自动 sudo..."
    exec sudo bash "$SCRIPT_PATH" "$@"
fi

#===============================================================================
# 2. 检测发行版并安装 i2c-tools
#===============================================================================
echo ""
echo "=== 1. 检测系统环境 ==="

# 检测发行版
DISTRO="unknown"
if [ -f /etc/os-release ]; then
    . /etc/os-release
    DISTRO=$ID
    info "发行版: $ID $VERSION_ID"
elif [ -f /etc/deepin-version ]; then
    DISTRO="deepin"
    info "发行版: Deepin"
elif [ -f /etc/uos-version ]; then
    DISTRO="uos"
    info "发行版: UOS"
fi

# 检查 i2c-tools 是否已安装
I2C_AVAILABLE=false
if command -v i2cdetect &>/dev/null && command -v i2cget &>/dev/null; then
    I2C_AVAILABLE=true
    ok "i2c-tools 已安装"
else
    info "i2c-tools 未安装，尝试安装..."
    
    INSTALLED=false
    # apt 系 (Debian/Ubuntu/Deepin/UOS/Linux Mint)
    if command -v apt-get &>/dev/null; then
        if apt-get update -qq 2>/dev/null && apt-get install -y -qq i2c-tools 2>/dev/null; then
            INSTALLED=true
        fi
    fi
    
    # dnf/yum 系 (Fedora/RHEL/CentOS)
    if [ "$INSTALLED" = false ] && command -v dnf &>/dev/null; then
        if dnf install -y -q i2c-tools 2>/dev/null; then
            INSTALLED=true
        fi
    fi
    
    # pacman 系 (Arch/Manjaro)
    if [ "$INSTALLED" = false ] && command -v pacman &>/dev/null; then
        if pacman -Sy --noconfirm i2c-tools 2>/dev/null; then
            INSTALLED=true
        fi
    fi
    
    # zypper 系 (openSUSE)
    if [ "$INSTALLED" = false ] && command -v zypper &>/dev/null; then
        if zypper install -y -q i2c-tools 2>/dev/null; then
            INSTALLED=true
        fi
    fi
    
    if [ "$INSTALLED" = true ]; then
        ok "i2c-tools 安装成功"
        I2C_AVAILABLE=true
    else
        warn "i2c-tools 安装失败 (可能无网络)"
        info "尝试备选方案: python3 smbus 库..."
    fi
fi

#===============================================================================
# 3. 加载 i2c-dev 内核模块
#===============================================================================
echo ""
echo "=== 2. 加载 SMBus 内核模块 ==="

# 加载 i2c-dev (用户空间 SMBus 接口)
modprobe i2c-dev 2>/dev/null && ok "i2c-dev 模块已加载" || warn "i2c-dev 模块加载失败 (可能已加载)"

# 加载 i2c-i801 (Intel SMBus 控制器驱动, MacBookPro12,1 用的是 Intel PCH)
modprobe i2c-i801 2>/dev/null && ok "i2c-i801 模块已加载" || warn "i2c-i801 模块加载失败"

# 加载 i2c-ismt (Intel SMBus 另一种驱动)
modprobe i2c-ismt 2>/dev/null || true

# 检查 i2c 设备节点
I2C_BUSES=""
for dev in /dev/i2c-*; do
    if [ -e "$dev" ]; then
        I2C_BUSES="$I2C_BUSES $dev"
        ok "发现 $dev"
    fi
done

if [ -z "$I2C_BUSES" ]; then
    fail "未找到任何 /dev/i2c-* 设备节点"
    info "可能需要手动加载: sudo modprobe i2c-dev"
    info "或检查 dmesg | grep i2c 查看内核日志"
    exit 1
fi

# 选择第一个总线 (通常是 SMBus)
I2C_BUS=$(echo $I2C_BUSES | awk '{print $1}')
I2C_BUS_NUM=${I2C_BUS#/dev/i2c-}
info "使用总线: $I2C_BUS"

#===============================================================================
# 4. 扫描总线上的设备
#===============================================================================
echo ""
echo "=== 3. 扫描 SMBus 总线设备 ==="

if [ "$I2C_AVAILABLE" = true ]; then
    # i2cdetect 扫描
    i2cdetect -y "$I2C_BUS_NUM" 2>/dev/null || warn "i2cdetect 执行失败"
    
    echo ""
    echo "  关键地址:"
    echo "    0x0B = 电池 BMS (Smart Battery) 默认地址 ★"
    echo "    0x0A = 电池充电器地址"
    echo "    0x0C = SMBus Alert"
    echo "    0x08 = EEPROM/VRM"
    echo "    0x18 = 主板温度传感器"
    echo "    0x4C = EEPROM"
else
    warn "i2c-tools 不可用，跳过 i2cdetect"
fi

#===============================================================================
# 5. 向电池地址 0x0B 发 SMBus 事务
#===============================================================================
echo ""
echo "=== 4. 向地址 0x0B (电池 BMS) 发送 SMBus 事务 ==="

BATTERY_RESPOND=false
BATTERY_DATA=""

if [ "$I2C_AVAILABLE" = true ]; then
    # 5.1 读字节 (命令 0x01)
    echo "  --- 读字节: 命令 0x01 (电池状态) ---"
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x01 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "地址 0x0B 有应答! 读字节结果: $result"
        BATTERY_RESPOND=true
        BATTERY_DATA="$BATTERY_DATA 字节=0x$hex_result"
    else
        fail "地址 0x0B 无应答 (rc=$rc): $result"
    fi
    
    # 5.2 读字 (命令 0x01, word)
    echo ""
    echo "  --- 读字: 命令 0x01 (电池状态 word) ---"
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x01 w 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "地址 0x0B 读字成功! 结果: $result"
        BATTERY_RESPOND=true
    else
        fail "地址 0x0B 读字失败 (rc=$rc): $result"
    fi
    
    # 5.3 读取 ManufacturerName (命令 0x20)
    echo ""
    echo "  --- 读 ManufacturerName (命令 0x20) ---"
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x20 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "ManufacturerName: $result"
        BATTERY_RESPOND=true
    else
        fail "ManufacturerName 无应答"
    fi
    
    # 5.4 读取 DeviceName (命令 0x21)
    echo ""
    echo "  --- 读 DeviceName (命令 0x21) ---"
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x21 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "DeviceName: $result"
        BATTERY_RESPOND=true
    else
        fail "DeviceName 无应答"
    fi
    
    # 5.5 读取 SerialNumber (命令 0x22)
    echo ""
    echo "  --- 读 SerialNumber (命令 0x22) ---"
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x22 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "SerialNumber: $result"
        BATTERY_RESPOND=true
    else
        fail "SerialNumber 无应答"
    fi
    
    # 5.6 读取 ManufactureDate (命令 0x1B)
    echo ""
    echo "  --- 读 ManufactureDate (命令 0x1B) ---"
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x1b 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "ManufactureDate: $result"
        BATTERY_RESPOND=true
    else
        fail "ManufactureDate 无应答"
    fi
    
    # 5.7 读取 FirmwareVersion (命令 0x1C)
    echo ""
    echo "  --- 读 FirmwareVersion (命令 0x1C) ---"
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x1c 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "FirmwareVersion: $result"
        BATTERY_RESPOND=true
    else
        fail "FirmwareVersion 无应答"
    fi

else
    # i2c-tools 不可用，用 Python smbus 备选
    info "i2c-tools 不可用，尝试 Python smbus 备选方案..."
    
    # 检查 python3
    if command -v python3 &>/dev/null; then
        info "使用 python3 + smbus 库..."
        python3 << 'PYEOF'
import subprocess, sys

try:
    import smbus
except ImportError:
    # 尝试安装
    subprocess.run(['apt-get', 'install', '-y', '-qq', 'python3-smbus'], 
                    capture_output=True)
    try:
        import smbus
    except ImportError:
        print("[FAIL] python3-smbus 不可用且无网络安装")
        sys.exit(1)

bus = smbus.SMBus(0)  # 默认总线 0
battery_addr = 0x0b

# 尝试读取 ManufacturerName (命令 0x20)
try:
    data = bus.read_byte_data(battery_addr, 0x20)
    print(f"[OK] 地址 0x0B 有应答! ManufacturerName byte: {data}")
except Exception as e:
    print(f"[FAIL] 地址 0x0B 无应答: {e}")

# 尝试读取电池状态 (命令 0x01)
try:
    data = bus.read_word_data(battery_addr, 0x01)
    print(f"[OK] 电池状态 word: {data}")
except Exception as e:
    print(f"[FAIL] 电池状态读取失败: {e}")
PYEOF
        rc=$?
        if [ $rc -eq 0 ]; then
            BATTERY_RESPOND=true
        fi
    else
        warn "python3 不可用，无法使用备选方案"
    fi
fi

#===============================================================================
# 6. 复位/唤醒尝试
#===============================================================================
echo ""
echo "=== 5. 复位/唤醒尝试 ==="

if [ "$I2C_AVAILABLE" = true ]; then
    # SMBus Alert (地址 0x0C)
    echo "  --- SMBus Alert (地址 0x0C) ---"
    i2cset -y "$I2C_BUS_NUM" 0x0c 0x01 2>&1 || info "Alert 地址 0x0C 无应答"
    
    # 复位命令 (地址 0x0B, 命令 0x02, 值 0x00)
    echo ""
    echo "  --- 复位命令 (0x0B, 命令 0x02, 值 0x00) ---"
    i2cset -y "$I2C_BUS_NUM" 0x0b 0x02 0x00 2>&1 || info "复位命令无应答"
    
    # 唤醒命令 (地址 0x0B, 命令 0x04)
    echo ""
    echo "  --- 唤醒命令 (0x0B, 命令 0x04) ---"
    i2cset -y "$I2C_BUS_NUM" 0x0b 0x04 0x00 2>&1 || info "唤醒命令无应答"
    
    # 延迟后重试读取
    echo ""
    info "等待 2 秒后重试读取电池状态..."
    sleep 2
    echo "  --- 重试读字 (命令 0x01) ---"
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x01 w 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "重试成功! 电池状态: $result"
        BATTERY_RESPOND=true
    else
        fail "重试仍无应答"
    fi
fi

#===============================================================================
# 7. 全地址扫描
#===============================================================================
echo ""
echo "=== 6. 全地址扫描 (逐个探测应答) ==="

FOUND_DEVS=""
if [ "$I2C_AVAILABLE" = true ]; then
    for addr in $(seq 4 255); do
        hex_addr=$(printf "0x%02x" "$addr")
        result=$(i2cget -y "$I2C_BUS_NUM" "$hex_addr" 0x01 w 2>/dev/null)
        rc=$?
        if [ $rc -eq 0 ]; then
            FOUND_DEVS="$FOUND_DEVS $hex_addr"
            ok "应答: $hex_addr → $result"
        fi
    done
fi

if [ -z "$FOUND_DEVS" ]; then
    fail "总线上无任何设备应答"
else
    ok "总线上发现设备: $FOUND_DEVS"
fi

#===============================================================================
# 8. 总结
#===============================================================================
echo ""
echo "============================================================"
echo "  探测总结"
echo "============================================================"
echo ""
echo "  SMBus 物理地址: $I2C_BUS"
echo "  电池 BMS 地址:  0x0B"
echo ""

if [ "$BATTERY_RESPOND" = true ]; then
    ok "电池 BMS (0x0B) 有应答!"
    echo ""
    echo "  结论: 电池芯片正常，问题可能在 macOS 驱动/SMC 层面"
    echo "  建议: 回到 macOS 后重置 SMC / 重装系统 / 更新 macOS"
    echo ""
elif [ -n "$FOUND_DEVS" ]; then
    warn "电池 BMS (0x0B) 未应答，但总线上有其他设备应答: $FOUND_DEVS"
    echo ""
    echo "  结论: 总线本身通，但电池数据线可能单独断"
    echo "  建议: 万用表排查 SDA/SCL 走线通断"
else
    fail "总线上无任何设备应答"
    echo ""
    echo "  结论: SMBus 物理总线完全无活动设备"
    echo "        即使从 Linux 协议层主动发事务，也无设备 ACK"
    echo ""
    echo "  可能原因:"
    echo "    1. SDA/SCL 数据线断路 (最常见)"
    echo "    2. 电池连接器接触不良/氧化"
    echo "    3. BMS 芯片本身损坏"
    echo "    4. 电池完全没电 (BMS 不上电)"
    echo ""
    echo "  建议: 万用表排查供电电压 (10~12.6V)"
    echo "        → 有电压但无应答 = 数据线断"
    echo "        → 无电压 = 电池没电或供电断"
fi

echo ""
echo "============================================================"
echo "  探测完成 - $(date '+%Y-%m-%d %H:%M:%S')"
echo "============================================================"
