#!/usr/bin/env bash
#===============================================================================
# 电池/适配器诊断脚本 (双环境版)
#
# macOS 侧:
#   ioreg 采集 AppleSmartBattery + 适配器 ID 识别证据，判定电池/适配器/
#   充电链路问题。换电池后电池通信恢复(SMC 重置后)但适配器 ID 始终
#   0x0000 不充电时，用 --watch 高频采样(插着适配器轻晃接头)观察 ID
#   是否跳动 → 接触不良 vs 芯片死。
#
# Linux Live 侧:
#   向 SMBus 总线发事务，探测电池 BMS (地址 0x0B) 是否有应答。
#   兼容 Deepin / UOS / Ubuntu / Linux Mint / Fedora / Arch 等 Live ISO。
#
# 用法: bash smbus.sh              # 自动按系统分流
#       bash smbus.sh --watch 60   # macOS: 高频采样(仅变化时输出)
#       bash smbus.sh --logs       # macOS: 追加最近 30 分钟内核日志线索
#
# macOS 只读、无需 root; Linux 需要 root(自动 sudo)。
# Linux 下脚本可放 Ventoy U 盘任意位置，自动定位自身。
#===============================================================================

set -o pipefail

# 颜色输出
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { printf '%b\n' "${CYAN}[INFO]${NC}  $1" >&2; }
ok()    { printf '%b\n' "${GREEN}[OK]${NC}  $1" >&2; }
warn()  { printf '%b\n' "${YELLOW}[WARN]${NC}  $1" >&2; }
fail()  { printf '%b\n' "${RED}[ERROR]${NC}  $1" >&2; }

#===============================================================================
# 参数解析 (macOS 侧参数; Linux 侧忽略)
#===============================================================================
WATCH_SECONDS=0
SHOW_LOGS=0
while [ $# -gt 0 ]; do
    case "$1" in
        --watch) WATCH_SECONDS="${2:-0}"; shift 2 ;;
        --logs)  SHOW_LOGS=1; shift ;;
        -h|--help)
            sed -n '2,20p' "$0" | sed 's/^# \?//'; exit 0 ;;
        *) info "忽略未知参数: $1" ; shift ;;
    esac
done

#===============================================================================
# macOS 分支: ioreg 采集诊断 (只读, 无需 root)
#===============================================================================
if [ "$(uname -s)" = "Darwin" ]; then

    WATCH_SECONDS="$WATCH_SECONDS" SHOW_LOGS="$SHOW_LOGS" python3 - <<'PY'
import os, re, subprocess, sys, time

def ioreg(*args):
    try:
        return subprocess.run(['ioreg'] + list(args),
                              capture_output=True, text=True, timeout=15).stdout
    except Exception:
        return ''

def standalone(text, key):
    # 独立键格式: "Key" = 值 (等号两侧有空格)；dict 内是 "Key"=值
    m = re.search(r'"%s" = (.+)$' % key, text, re.M)
    return m.group(1).strip().strip('"') if m else None

def dict_kv(line, key):
    # dict 行: {"Key"=123,...}
    m = re.search(r'"%s"=([0-9]+)' % key, line)
    return m.group(1) if m else None

print('=' * 60)
print('  1. 电池状态 (AppleSmartBattery)')
print('=' * 60)

bat = ioreg('-c', 'AppleSmartBattery', '-r')
m = re.search(r'"Serial"="([^"]+)"', bat)
serial = m.group(1) if m else ''
m = re.search(r'"StateOfCharge"=([0-9]+)', bat)
soc = m.group(1) if m else '?'
m = re.search(r'^\s*"CycleCount" = ([0-9]+)', bat, re.M)
cycles = m.group(1) if m else '?'
m = re.search(r'^\s*"DesignCapacity" = ([0-9]+)', bat, re.M)
design = m.group(1) if m else '?'
m = re.search(r'^\s*"MaxCapacity" = ([0-9]+)', bat, re.M)
maxcap = m.group(1) if m else '?'

if serial and serial != '0':
    print('[OK]  电池已识别: 序列号 %s | 设计容量 %smAh / 实际 %smAh | 循环 %s 次 | 电量 %s%%'
          % (serial, design, maxcap, cycles, soc))
    print('[INFO]  电池侧正常 —— 问题不在电池。')
else:
    print('[ERROR]  电池无应答 —— 先重置 SMC (关机后 Shift+Ctrl+Option+电源 10s) 再排查。')

print('')
print('=' * 60)
print('  2. 适配器识别 (AdapterDetails / AppleRawAdapterDetails)')
print('=' * 60)

all_ireg = ioreg('-l', '-w0')
raw_line = ''
for ln in all_ireg.splitlines():
    if 'AppleRawAdapterDetails' in ln:
        raw_line = ln
        break

if raw_line:
    a_id = dict_kv(raw_line, 'AdapterID')
    a_family = dict_kv(raw_line, 'FamilyCode')
    a_sn = dict_kv(raw_line, 'SerialNumber')
    a_rev = dict_kv(raw_line, 'AdapterRevision')
    print('  AdapterID=%s  FamilyCode=%s  SerialNumber=%s  Revision=%s'
          % (a_id or '缺失', a_family or '缺失', a_sn or '缺失', a_rev or '缺失'))
else:
    print('[ERROR]  ioreg 中未找到适配器条目 —— 系统完全没感知到适配器。')
    a_id = a_family = '0'

ext = standalone(all_ireg, 'ExternalConnected')
ampa = standalone(all_ireg, 'Amperage')
volt = standalone(all_ireg, 'Voltage')
print('[INFO]  ExternalConnected=%s | Amperage=%smA | 系统电压=%smV'
      % (ext or '?', ampa or '?', volt or '?'))

print('')
print('=' * 60)
print('  3. 判定')
print('=' * 60)

if ext == 'Yes':
    if a_id == '0' and a_family == '0':
        print('[ERROR]  适配器已连接但 ID 芯片无应答 (全 0)。')
        print('[INFO]  结论: 砖体内 ID 芯片死 / 线材中心导体断 / 主机口中心脚坏。')
        print('[INFO]  软件无法进一步区分 —— 需万用表三测:')
        print('[INFO]  1) Mac 口中心脚对地直流偏置 (存在=主机电路正常)')
        print('[INFO]  2) 线材中心导体通断 (砖体端-公头中心脚, 约0欧=线好)')
        print('[INFO]  3) 插着轻晃接头看 ID 是否跳动 (跳动=接触不良)')
    elif a_id != '0':
        print('[WARN]  适配器 ID 已应答 (ID=%s, Family=%s) 但 Amperage=%s。' % (a_id, a_family, ampa or '0'))
        print('[INFO]  结论: 识别正常但不充电 —— SMC 充电策略问题。')
        print('[INFO]  处理: 重置 SMC (关机后 Shift+Ctrl+Option+电源 10s) / 重置 NVRAM。')
else:
    print('[ERROR]  适配器已插但 ExternalConnected=No —— 检测脚/口座问题。')
    print('[INFO]  处理: 清理 MagSafe 口异物、检查口内针脚。')

# --watch 模式: 高频轮询 (类级 ioreg 20ms/次, 间隔 5ms → 约 25ms 分辨率)
# 晃动瞬间的短暂接触事件只有低频轮询会漏掉; 变化才输出, 全程静默。
watch = int(os.environ.get('WATCH_SECONDS', '0') or '0')
if watch > 0:
    print('')
    print('=' * 60)
    print('  4. 持续采样 %ds —— 插着适配器轻晃接头(仅变化时输出)' % watch)
    print('=' * 60)
    print('[INFO]  高频轮询; ID 短暂跳动 = 接触不良; 全程静默 = 芯片死。')

    def read_adapter():
        # 类级查询(20ms)而非全树(515ms) —— AppleRawAdapterDetails
        # 就在 AppleSmartBattery 服务上
        bat = ioreg('-c', 'AppleSmartBattery', '-r')
        line = ''
        for ln in bat.splitlines():
            if 'AppleRawAdapterDetails' in ln:
                line = ln
                break
        return (dict_kv(line, 'AdapterID') or '缺失',
                dict_kv(line, 'FamilyCode') or '缺失')

    start_t = time.time()
    prev = read_adapter()
    samples = 1
    changes = 0
    values = {prev[0]}
    print('  [%.1fs] AdapterID=%s FamilyCode=%s  <-- 基线'
          % (0.0, prev[0], prev[1]))

    try:
        while time.time() - start_t < watch:
            cur = read_adapter()
            samples += 1
            if cur != prev:
                changes += 1
                values.add(cur[0])
                print('  [%.1fs] AdapterID=%s FamilyCode=%s  <-- 变化'
                      % (time.time() - start_t, cur[0], cur[1]))
                prev = cur
            time.sleep(0.005)
    except KeyboardInterrupt:
        print('[INFO]  手动中断')

    print('[INFO]  采样 %d 次(约 25ms/次), 变化 %d 次, AdapterID 取值: %s'
          % (samples, changes, sorted(values) if values else '无'))
PY

    # 可选: 内核日志线索
    if [ "$SHOW_LOGS" = "1" ] && command -v log >/dev/null 2>&1; then
        echo ""
        echo "============================================================"
        echo "  5. 内核日志线索 (最近 30 分钟)"
        echo "============================================================"
        log show --last 30m --style compact 2>/dev/null \
            | grep -iE 'adapter|charg|battery|smc|1wire|i2c' | head -15 \
            || info "无相关日志或 log 权限不足。"
    fi

    echo ""
    echo "============================================================"
    echo "  排查完成 - $(date '+%Y-%m-%d %H:%M:%S')"
    echo "============================================================"
    exit 0
fi

#===============================================================================
# Linux Live 分支: SMBus 协议层主动探测 (需要 root)
#===============================================================================

# 定位脚本自身路径 (Ventoy U 盘可能挂载在任意位置)
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
[ -f "$SCRIPT_PATH" ] || SCRIPT_PATH="$0"

if [ "$(id -u)" -ne 0 ]; then
    exec sudo bash "$SCRIPT_PATH" "$@"
fi

#-------------------------------------------------------------------------------
# 1. 检测发行版并安装 i2c-tools
#-------------------------------------------------------------------------------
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

#-------------------------------------------------------------------------------
# 2. 加载 i2c-dev 内核模块 + 检查设备节点
#-------------------------------------------------------------------------------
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

#-------------------------------------------------------------------------------
# 3. 扫描总线 + 向电池地址 0x0B 发 SMBus 事务
#-------------------------------------------------------------------------------
BATTERY_RESPOND=false
BATTERY_DATA=""

if [ "$I2C_AVAILABLE" = true ]; then
    i2cdetect -y "$I2C_BUS_NUM" 2>/dev/null || warn "i2cdetect 执行失败"

    for desc in "0x01:字节:电池状态" "0x01:w:电池状态word" "0x20:ManufacturerName" "0x21:DeviceName" "0x22:SerialNumber" "0x1B:ManufactureDate" "0x1C:FirmwareVersion"; do
        cmd="${desc%%:*}"; rest="${desc#*:}"; label="${rest#*:}"; mode="${rest%%:*}"
        [ "$mode" = "字节" ] && mode="" || mode="w"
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
    print("[ERROR]  python3-smbus 不可用且无网络安装")
    sys.exit(1)
bus = smbus.SMBus(0)
try:
    data = bus.read_byte_data(0x0b, 0x20)
    print(f"[OK]  地址 0x0B 有应答! ManufacturerName: {data}")
except Exception as e:
    print(f"[ERROR]  地址 0x0B 无应答: {e}")
PYEOF
        [ $? -eq 0 ] && BATTERY_RESPOND=true
    else
        warn "python3 不可用，无法使用备选方案"
    fi
fi

#-------------------------------------------------------------------------------
# 4. 复位/唤醒尝试
#-------------------------------------------------------------------------------
if [ "$I2C_AVAILABLE" = true ]; then
    i2cset -y "$I2C_BUS_NUM" 0x0c 0x01 2>/dev/null || info "Alert 0x0C 无应答"
    i2cset -y "$I2C_BUS_NUM" 0x0b 0x02 0x00 2>/dev/null || info "复位命令无应答"
    i2cset -y "$I2C_BUS_NUM" 0x0b 0x04 0x00 2>/dev/null || info "唤醒命令无应答"
    sleep 2
    result=$(i2cget -y "$I2C_BUS_NUM" 0x0b 0x01 w 2>&1)
    [ $? -eq 0 ] && { ok "重试成功! 电池状态: $result"; BATTERY_RESPOND=true; } \
                || fail "重试仍无应答"
fi

#-------------------------------------------------------------------------------
# 5. 全地址扫描
#-------------------------------------------------------------------------------
FOUND_DEVS=""
if [ "$I2C_AVAILABLE" = true ]; then
    for addr in $(seq 4 255); do
        hex_addr=$(printf "0x%02x" "$addr")
        result=$(i2cget -y "$I2C_BUS_NUM" "$hex_addr" 0x01 w 2>/dev/null)
        [ $? -eq 0 ] && { FOUND_DEVS="$FOUND_DEVS $hex_addr"; ok "应答: $hex_addr → $result"; }
    done
fi

[ -z "$FOUND_DEVS" ] && fail "总线上无任何设备应答"

#-------------------------------------------------------------------------------
# 6. 总结
#-------------------------------------------------------------------------------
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
