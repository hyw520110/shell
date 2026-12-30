#!/bin/bash

# JDK Install/Update Script - Simplified with Apple Silicon Support
# 支持: 安装指定版本 / check 检测已装版本与最新构建 / update 更新到最新构建
# update 成功后自动清理同主版本的旧构建 (不影响其他主版本)


# 只读探测必须先于依赖初始化、下载、提权和交互。
if [ "${1:-}" = --check ]; then
    root="${2:-$HOME/jdk}"
    state="工具，无需常驻"
    for marker in "$root"/bin/javac "$root"/current/bin/javac "$root"/jdk-*/bin/javac; do
        if [ -f "$marker" ] && [ -x "$marker" ]; then
            printf '已安装：%s | %s\n' "$marker" "$state"
            exit 0
        fi
    done
    if marker=$(type -P javac) && { [ "$marker" != /usr/bin/javac ] || [ "$(uname -s)" != Darwin ] || /usr/libexec/java_home >/dev/null 2>&1; }; then
        printf '已安装（PATH）：%s | %s\n' "$marker" "$state"
        exit 0
    fi
    printf '未检测到安装：%s | %s\n' "$root" "$state"
    exit 1
fi
set -e

# 获取脚本所在目录
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

# 共享工具函数

# 下载目录
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"

find_adl() {
    if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
        command -v adl
        return 0
    fi
    return 1
}

# ADL下载函数 - 优先使用adl工具
download_with_adl() {
    local url="$1"
    local output="$2"
    local filename="$(basename "$output")"
    local output_dir="$(dirname "$output")"

    # 确保输出目录存在
    mkdir -p "$output_dir"

    local adl_path
    if adl_path=$(find_adl); then
        "$adl_path" "$url" "$output_dir" "$filename"
    elif command -v curl >/dev/null 2>&1; then
        curl -L --fail -o "$output" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$output" "$url"
    else
        echo "错误: 未找到可用下载工具，请安装 adl、curl 或 wget"
        return 1
    fi
}

# 检查文件完整性（基本大小检查）
check_file_valid() {
    local file="$1"
    local min_size="${2:-1000}"  # default 1KB
    [[ -f "$file" ]] && [[ -s "$file" ]] && [[ $(stat -f%z "$file" 2>/dev/null || stat -c%s "$file" 2>/dev/null) -gt $min_size ]]
}

# 自动特权提升 (携带完整参数重新执行)
REEXEC_ARGS=()
require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "需要root权限，正在提权..."
        exec sudo "$0" "${REEXEC_ARGS[@]}"
    fi
}

# 安装配置

# Default Installation Directory
DEFAULT_INSTALL_DIR="$HOME/jdk"
INSTALL_DIR="$DEFAULT_INSTALL_DIR"

# Default Version
DEFAULT_VERSION="21"

# Log function
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2
}

# Detect architecture
is_arm64() {
    [[ "$(uname -m)" == "arm64" ]] || [[ "$(uname -m)" == "aarch64" ]]
}

# Get macOS URL with architecture support
get_mac_url() {
    local version="$1"
    local arch="x64"
    if is_arm64; then
        arch="aarch64"
    fi

    case "$version" in
        8) echo "https://cdn.azul.com/zulu/bin/zulu8.84.0.15-ca-jdk8.0.442-macosx_$arch.tar.gz" ;;
        11) echo "https://cdn.azul.com/zulu/bin/zulu11.74.15-ca-jdk11.0.24-macosx_$arch.tar.gz" ;;
        17) echo "https://cdn.azul.com/zulu/bin/zulu17.52.17-ca-jdk17.0.12-macosx_$arch.tar.gz" ;;
        21) echo "https://cdn.azul.com/zulu/bin/zulu21.38.21-ca-jdk21.0.5-macosx_$arch.tar.gz" ;;
        *) echo "" ;;
    esac
}

# Get Linux URL
get_linux_url() {
    local version="$1"
    local arch="x64"
    if is_arm64; then
        arch="aarch64"
    fi

    case "$version" in
        8) echo "https://cdn.azul.com/zulu/bin/zulu8.84.0.15-ca-jdk8.0.442-linux_$arch.tar.gz" ;;
        11) echo "https://cdn.azul.com/zulu/bin/zulu11.74.15-ca-jdk11.0.24-linux_$arch.tar.gz" ;;
        17) echo "https://cdn.azul.com/zulu/bin/zulu17.52.17-ca-jdk17.0.12-linux_$arch.tar.gz" ;;
        21) echo "https://cdn.azul.com/zulu/bin/zulu21.38.21-ca-jdk21.0.5-linux_$arch.tar.gz" ;;
        *) echo "" ;;
    esac
}

# Detect OS
is_mac() {
    [[ "$(uname -s)" == "Darwin" ]]
}

normalize_install_dir() {
    local input="${1:-$DEFAULT_INSTALL_DIR}"
    input="${input/#\~/$HOME}"
    input="${input%/}"
    if [ "$(basename "$input")" = "jdk" ]; then
        echo "$input"
    else
        echo "$input/jdk"
    fi
}

# Get download URL
get_download_url() {
    local version="$1"
    if is_mac; then
        get_mac_url "$version"
    else
        get_linux_url "$version"
    fi
}

# 从固定 URL 解析构建号: zulu21.38.21-ca-jdk21.0.5-macosx_x64.tar.gz → 21.0.5
# JDK 8 归一化为 1.8.0_xxx 格式, 与 java -version 输出一致
parse_pinned_build() {
    local url="$1" build
    build="$(basename "$url")"
    build="${build#*jdk}"
    build="${build%%-*}"
    if [[ "$build" =~ ^8\. ]]; then
        build="1.8.0.${build#8.0.}"
    fi
    echo "$build"
}

# 版本比较: version_gt A B → A>B 返回0; 下划线归一化为点 (JDK 8 的 1.8.0_482)
version_gt() {
    local a="${1//_/.}" b="${2//_/.}"
    local IFS='.'
    local -a va=($a) vb=($b)
    local i x y
    for i in 0 1 2 3 4; do
        x="${va[i]:-0}"
        y="${vb[i]:-0}"
        if [[ "$x" =~ ^[0-9]+$ ]] && [[ "$y" =~ ^[0-9]+$ ]]; then
            if [[ "$x" -gt "$y" ]]; then return 0; fi
            if [[ "$x" -lt "$y" ]]; then return 1; fi
        fi
    done
    return 1
}

# 获取真实 JAVA_HOME (macOS 指向 Contents/Home)
get_real_java_home() {
    local jdk_dir="$1"
    if is_mac && [ -d "$jdk_dir/Contents/Home" ]; then
        echo "$jdk_dir/Contents/Home"
    else
        echo "$jdk_dir"
    fi
}

# ---------------------------------------------------------------------------
# Azul 元数据 API: 获取最新 GA 构建 (check/update 的数据源)
# 一次拉全量, 客户端按主版本过滤; API 不可用时回退固定 URL 表
# ---------------------------------------------------------------------------

AZUL_JSON=""

fetch_latest_packages() {
    local os="linux" arch="x64"
    if is_mac; then os="macosx"; fi
    if is_arm64; then arch="aarch64"; fi
    local url="https://api.azul.com/metadata/v1/zulu/packages/?os=$os&arch=$arch&java_package_type=jdk&release_status=ga&page=1&page-size=500"
    AZUL_JSON=$(curl -fsS -m 30 "$url" 2>/dev/null) || return 1
    [[ -n "$AZUL_JSON" ]] || return 1
}

# 从 AZUL_JSON 中选出主版本 $1 的最新构建 → "download_url|major.minor.patch" 或空
# 注意: 用 python3 -c (程序走参数), stdin 留给 JSON 数据; heredoc 会覆盖管道 stdin
# JDK 8 的 java_version 为 [1,8,0,x] (首位 1), 需特判
pick_latest_package() {
    local major="$1" out=""
    if ! command -v python3 >/dev/null 2>&1; then
        return 0  # 无 python3: 静默回退, 由调用方走固定表
    fi
    out=$(printf '%s' "$AZUL_JSON" | python3 -c '
import json, sys
major = int(sys.argv[1])
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
def match(p):
    jv = p.get("java_version", [])
    if major == 8:
        return len(jv) >= 2 and jv[0] == 1 and jv[1] == 8
    return jv and jv[0] == major
cand = [p for p in data
        if match(p)
        and str(p.get("name", "")).endswith(".tar.gz")
        and "fx" not in str(p.get("name", ""))
        and "crac" not in str(p.get("name", ""))]
if not cand:
    sys.exit(0)
cand.sort(key=lambda p: p["java_version"])
best = cand[-1]
print(best["download_url"] + "|" + ".".join(str(x) for x in best["java_version"]))
' "$major") || return 0
    printf '%s' "$out"
}

# 获取主版本 $1 的最新下载地址 → "url|build" 或空 (API 失败回退固定表)
get_latest_url() {
    local major="$1"
    if [[ -z "$AZUL_JSON" ]] && ! fetch_latest_packages; then
        log "警告: Azul 元数据 API 不可用，回退固定版本表"
    fi
    if [[ -n "$AZUL_JSON" ]]; then
        local pick
        if pick=$(pick_latest_package "$major"); then
            if [[ -n "$pick" ]]; then
                echo "$pick"
                return 0
            fi
        fi
    fi
    # 回退: 固定 URL 表
    local url
    url=$(get_download_url "$major")
    if [[ -z "$url" ]]; then
        return 1
    fi
    echo "$url|$(parse_pinned_build "$url")"
}

# ---------------------------------------------------------------------------
# 已安装版本检测
# ---------------------------------------------------------------------------

# 扫描安装目录 → "major|build|dir" 行 (同主版本去重, 兼容软链布局)
installed_versions() {
    local install_dir="$1"
    local dir name major real build line v already
    INST_MAJORS=""
    for dir in "$install_dir"/jdk-*; do
        [[ -e "$dir" ]] || [[ -L "$dir" ]] || continue
        name="$(basename "$dir")"
        [[ "$name" =~ ^jdk-([0-9]+) ]] || continue
        major="${BASH_REMATCH[1]}"
        already=0
        for v in ${INST_MAJORS}; do
            [[ "$v" = "$major" ]] && already=1
        done
        [[ "$already" -eq 1 ]] && continue
        real="$(get_real_java_home "$dir")"
        if [[ -x "$real/bin/java" ]]; then
            build="$("$real/bin/java" -version 2>&1 | head -1 | sed 's/.*"\([0-9][0-9._]*\)".*/\1/')"
            echo "$major|$build|$dir"
            INST_MAJORS="$INST_MAJORS $major"
        fi
    done
}

# 主版本 $1 当前安装的构建号 (未安装返回空)
current_build_of() {
    local major="$1" dir
    dir="$INSTALL_DIR/jdk-$major"
    if [[ -e "$dir" ]] || [[ -L "$dir" ]]; then
        local real
        real="$(get_real_java_home "$dir")"
        if [[ -x "$real/bin/java" ]]; then
            "$real/bin/java" -version 2>&1 | head -1 | sed 's/.*"\([0-9][0-9._]*\)".*/\1/'
            return 0
        fi
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 部署已解压的 JDK (安装与更新共用): 替换 jdk-XX → 软链 → 切换脚本 → 验证
# ---------------------------------------------------------------------------

deploy_jdk() {
    local version="$1" extract_dir="$2"
    local target_dir="$INSTALL_DIR/jdk-$version"

    if [[ ! -w "$(dirname "$INSTALL_DIR")" ]]; then
        require_root
    fi

    mkdir -p "$INSTALL_DIR"
    if [[ -e "$target_dir" || -L "$target_dir" ]]; then
        rm -rf "$target_dir"
    fi
    mv "$extract_dir" "$target_dir"

    # 安装成功后清理安装包
    local download_file="$DOWNLOAD_DIR/${CURRENT_DOWNLOAD_FILE:-}"
    [[ -n "$download_file" ]] && rm -f "$download_file" 2>/dev/null || true

    ln -sfn "$target_dir" "$INSTALL_DIR/current"

    # Configure environment via switch-java.sh (复用切换逻辑，保证配置一致性)
    local switch_script="$SCRIPT_DIR/switch-java.sh"
    if [[ -x "$switch_script" ]]; then
        log "调用 switch-java.sh 切换到 JDK $version"
        bash "$switch_script" -v "$version" -d "$INSTALL_DIR" || \
            log "警告: switch-java.sh 执行失败，请手动运行: $switch_script -v $version -d $INSTALL_DIR"
    else
        # 回退: 直接写 shell rc (兼容 switch-java.sh 不存在的情况)
        local java_home="$target_dir"
        if is_mac && [ -d "$java_home/Contents/Home" ]; then
            java_home="$java_home/Contents/Home"
        fi

        local shell_config="$HOME/.bashrc"
        if [ -n "$ZSH_VERSION" ] || [ -f "$HOME/.zshrc" ]; then
            shell_config="$HOME/.zshrc"
        fi

        sed -i.bak '/# Java Environment Variables/,+2d' "$shell_config" 2>/dev/null || true
        rm -f "$shell_config.bak" 2>/dev/null || true

        echo "" >> "$shell_config"
        echo "# Java Environment Variables" >> "$shell_config"
        echo "export JAVA_HOME=\"$java_home\"" >> "$shell_config"
        echo "export PATH=\"\$JAVA_HOME/bin:\$PATH\"" >> "$shell_config"
        log "环境变量已配置到: $shell_config"
    fi

    # Verify
    local verify_home
    if is_mac && [ -d "$target_dir/Contents/Home" ]; then
        verify_home="$target_dir/Contents/Home"
    else
        verify_home="$target_dir"
    fi
    if [[ -x "$verify_home/bin/java" ]]; then
        "$verify_home/bin/java" -version 2>&1 | head -1
    fi
}

# 下载并部署 (安装与更新共用入口)
install_jdk_from_url() {
    local version="$1" url="$2"
    local filename="${url##*/}"
    CURRENT_DOWNLOAD_FILE="$filename"
    local download_file="$DOWNLOAD_DIR/$filename"

    # 确保下载目录存在
    mkdir -p "$DOWNLOAD_DIR"

    # Download with integrity check
    download_jdk "$url" "$download_file"

    # Extract
    log "正在解压 ..."
    local temp_dir=$(mktemp -d)
    tar -xzf "$download_file" -C "$temp_dir"

    # Find extracted dir
    local extract_dir=$(find "$temp_dir" -mindepth 1 -maxdepth 1 -type d | head -1)
    if [ -z "$extract_dir" ]; then
        log "错误: 解压失败"
        exit 1
    fi

    deploy_jdk "$version" "$extract_dir"
    rm -rf "$temp_dir" 2>/dev/null || true

    # 自验证
    verify_state
}

# Download with integrity check
download_jdk() {
    local url="$1"
    local output_file="$2"
    local filename="$(basename "$output_file")"

    # 检查文件是否已存在且有效
    if check_file_valid "$output_file" 1000000; then  # 至少1MB
        log "文件已存在且有效: $output_file"
        return 0
    fi

    log "正在下载 JDK ..."
    download_with_adl "$url" "$output_file"

    # 验证下载的文件
    if ! check_file_valid "$output_file" 1000000; then
        log "错误: 下载的文件无效或太小"
        rm -f "$output_file"
        exit 1
    fi

    log "下载完成: $filename"
}

# ---------------------------------------------------------------------------
# 更新成功后清理旧构建: 仅清理同主版本的旧构建目录, 不影响其他主版本
# 兼容两种布局: jdk-21(目录) / jdk-21 → jdk-21.0.2.jdk(软链+版本化目录)
# ---------------------------------------------------------------------------

cleanup_old_builds() {
    local major="$1" new_build="$2"
    local d build
    local removed=0
    for d in "$INSTALL_DIR"/jdk-"$major".*; do
        [[ -e "$d" ]] || [[ -L "$d" ]] || continue
        [[ "$d" = "$INSTALL_DIR/jdk-$major" ]] && continue
        # 目录名解析构建号: jdk-21.0.2.jdk → 21.0.2 (%.* 最短匹配只剥 .jdk 后缀)
        build="${d##*$INSTALL_DIR/jdk-$major.}"
        build="${build%.*}"
        build="$major.$build"
        if [[ "$build" != "$new_build" ]]; then
            if rm -rf "$d" 2>/dev/null; then
                log "已清理旧版本: ${d##$INSTALL_DIR/} ($build)"
                removed=$((removed + 1))
            fi
        fi
    done
    [[ "$removed" -gt 0 ]] || log "无同主版本旧构建需要清理"
}

# 更新单个主版本到最新构建
update_jdk() {
    local version="$1" latest="$2"
    local url="${latest%%|*}" new_build="${latest##*|}"

    local cur_build=""
    cur_build=$(current_build_of "$version") || true

    if [[ -n "$cur_build" ]] && version_gt "$cur_build" "$new_build"; then
        log "JDK $version 已安装 $cur_build (高于最新 $new_build)，跳过"
        return 0
    fi

    log "开始更新 JDK $version: ${cur_build:-未知} → $new_build"
    install_jdk_from_url "$version" "$url"

    # 更新成功后清理旧构建
    cleanup_old_builds "$version" "$new_build"

    # 自验证 (含同主版本残留检查)
    verify_state "$version"
}

# ---------------------------------------------------------------------------
# check: 检测已安装版本与最新构建的差距 (只读, 无需 root)
# ---------------------------------------------------------------------------

cmd_check() {
    if ! command -v python3 >/dev/null 2>&1; then
        log "警告: 未安装 python3，元数据解析不可用，将使用固定版本表 (仅支持 8/11/17/21)"
    fi
    if ! fetch_latest_packages; then
        log "警告: Azul 元数据 API 不可用，仅显示已安装版本"
    fi

    local found=0 major build dir latest new_build status
    log "已安装的 JDK 版本 ($INSTALL_DIR):"
    while IFS='|' read -r major build dir; do
        found=1
        latest=""
        latest=$(get_latest_url "$major") || true
        if [[ -z "$latest" ]]; then
            status="[无法获取最新版本]"
        else
            new_build="${latest##*|}"
            if version_gt "$new_build" "$build"; then
                status="[可更新: $build → $new_build]"
            elif [[ "$new_build" = "$build" ]]; then
                status="[已是最新]"
            else
                status="[已高于最新 $new_build]"
            fi
        fi
        printf "  JDK %s  %s  %s\n" "$major" "$build" "$status"
    done < <(installed_versions "$INSTALL_DIR")

    if [[ "$found" -eq 0 ]]; then
        log "未检测到已安装的 JDK，目录: $INSTALL_DIR"
        log "请先运行: $0"
        return 1
    fi
    log "提示: 更新全部 → $0 update; 更新指定版本 → $0 update -v <版本>"
}

# ---------------------------------------------------------------------------
# update: 更新已安装版本到最新构建 (可指定版本; 成功后清理旧构建)
# ---------------------------------------------------------------------------

cmd_update() {
    if ! command -v python3 >/dev/null 2>&1; then
        log "警告: 未安装 python3，元数据解析不可用，将使用固定版本表 (仅支持 8/11/17/21)"
    fi
    if ! fetch_latest_packages; then
        log "警告: Azul 元数据 API 不可用，将使用固定版本表 (可能非最新)"
    fi

    local targets=() v
    if [[ -n "$USER_VERSION" ]]; then
        targets=("$USER_VERSION")
    else
        # 扫描已安装版本
        while IFS='|' read -r major build dir; do
            targets+=("$major")
        done < <(installed_versions "$INSTALL_DIR")
    fi

    if [[ ${#targets[@]} -eq 0 ]]; then
        log "未检测到已安装的 JDK，目录: $INSTALL_DIR"
        log "请先运行: $0"
        return 1
    fi

    local updated=0 failed=0 latest new_build cur_build ans
    for v in "${targets[@]}"; do
        latest=""
        latest=$(get_latest_url "$v") || true
        if [[ -z "$latest" ]]; then
            log "JDK $v 无法获取下载地址，跳过"
            failed=$((failed + 1))
            continue
        fi
        new_build="${latest##*|}"
        cur_build=$(current_build_of "$v") || true

        if [[ -n "$cur_build" ]] && ! version_gt "$new_build" "$cur_build"; then
            log "JDK $v 已是最新 ($cur_build)，跳过"
            continue
        fi

        # 交互确认 (TTY 且未指定 -y)
        if [[ "$YES" -ne 1 && -t 0 ]]; then
            read -p "更新 JDK $v: ${cur_build:-未知} → $new_build? [y/N] " ans
            if [[ ! "$ans" =~ ^[yY]$ ]]; then
                log "跳过 JDK $v"
                continue
            fi
        fi

        if update_jdk "$v" "$latest"; then
            updated=$((updated + 1))
        else
            log "JDK $v 更新失败，继续下一个"
            failed=$((failed + 1))
        fi
    done

    log "更新完成: 成功 $updated 个，失败 $failed 个"
    [[ "$failed" -eq 0 ]] || return 1
}

# ---------------------------------------------------------------------------
# uninstall: 卸载指定主版本 (删除软链 + 版本化目录, 清理 shell rc)
# ---------------------------------------------------------------------------

# 删除单个 JDK 路径 (目录或软链; 软链先解析再删两端)
remove_jdk_path() {
    local jdk_dir="$1"
    local real_dir=""

    if [[ -L "$jdk_dir" ]]; then
        real_dir="$(cd "$(dirname "$jdk_dir")" && readlink "$jdk_dir" 2>/dev/null || true)"
        # 解析相对软链
        [[ "$real_dir" != /* ]] && real_dir="$(dirname "$jdk_dir")/$real_dir"
        log "删除软链: $jdk_dir → $real_dir"
        rm -f "$jdk_dir" 2>/dev/null || { log "删除软链失败: $jdk_dir"; return 1; }
    fi

    if [[ -n "$real_dir" && -e "$real_dir" ]]; then
        rm -rf "$real_dir" 2>/dev/null || { log "删除目录失败: $real_dir"; return 1; }
        log "已删除: $real_dir"
    elif [[ -d "$jdk_dir" ]]; then
        rm -rf "$jdk_dir" 2>/dev/null || { log "删除目录失败: $jdk_dir"; return 1; }
        log "已删除: $jdk_dir"
    fi
    return 0
}

# 清理 shell rc 中指向已卸载版本的 JAVA_HOME / PATH
cleanup_shell_rc() {
    local removed_major="$1"
    local rc_file
    if [ -n "${ZSH_VERSION:-}" ] || [ -f "$HOME/.zshrc" ]; then
        rc_file="$HOME/.zshrc"
    else
        rc_file="$HOME/.bashrc"
    fi
    [ -f "$rc_file" ] || return 0

    # 如果 JAVA_HOME 指向被卸载的版本, 切到剩余版本或清除
    local new_home=""
    local remaining
    remaining=$(installed_versions "$INSTALL_DIR" | head -1 | cut -d'|' -f3)
    if [[ -n "$remaining" ]]; then
        new_home="$(get_real_java_home "$remaining")"
    fi

    if grep -q '^[[:space:]]*export[[:space:]]\{1,\}JAVA_HOME=' "$rc_file" 2>/dev/null; then
        if [[ -n "$new_home" ]]; then
            sed -i.bak "s|^[[:space:]]*export[[:space:]]\{1,\}JAVA_HOME=.*|export JAVA_HOME=\"$new_home\"|" "$rc_file"
            rm -f "${rc_file}.bak"
            log "已更新 JAVA_HOME → $new_home"
        else
            sed -i.bak '/^[[:space:]]*export[[:space:]]\{1,\}JAVA_HOME=/d' "$rc_file"
            rm -f "${rc_file}.bak"
            log "已清除 JAVA_HOME (无剩余版本)"
        fi
    fi

    # 替换 PATH 中写死的 jdk-XX/bin
    local count
    count=$(grep -c "$INSTALL_DIR/jdk-$removed_major/bin" "$rc_file" 2>/dev/null || true)
    count=${count:-0}
    if [[ "$count" -gt 0 ]] 2>/dev/null; then
        if [[ -n "$new_home" ]]; then
            local new_major
            new_major=$(basename "$remaining" | sed 's/jdk-//')
            sed -i.bak "s|$INSTALL_DIR/jdk-$removed_major/bin|$INSTALL_DIR/jdk-$new_major/bin|g" "$rc_file"
            rm -f "${rc_file}.bak"
            log "已替换 PATH 中 $count 处 jdk-$removed_major/bin"
        else
            sed -i.bak "/$INSTALL_DIR\/jdk-$removed_major\/bin/d" "$rc_file"
            rm -f "${rc_file}.bak"
            log "已清除 PATH 中 $count 处 jdk-$removed_major/bin"
        fi
    fi
}

# 卸载单个主版本: 软链 + 版本化目录 + current 清理 + shell rc + 自验证
uninstall_one_major() {
    local major="$1"
    local target_link="$INSTALL_DIR/jdk-$major"
    local found=0
    local d

    if [[ -e "$target_link" || -L "$target_link" ]]; then
        found=1
        remove_jdk_path "$target_link" || { log "卸载失败: $target_link"; return 1; }
    fi

    for d in "$INSTALL_DIR"/jdk-"$major".*; do
        [[ -e "$d" ]] || [[ -L "$d" ]] || continue
        [[ "$d" = "$target_link" ]] && continue
        found=1
        remove_jdk_path "$d" || { log "卸载失败: $d"; return 1; }
    done

    # 清理 current 软链 (若指向被卸载版本)
    if [[ -L "$INSTALL_DIR/current" ]]; then
        local cur_target
        cur_target="$(readlink "$INSTALL_DIR/current" 2>/dev/null || true)"
        if [[ "$cur_target" == "$target_link" ]] || [[ "$cur_target" == *"/jdk-$major"* ]]; then
            rm -f "$INSTALL_DIR/current"
            log "已删除 current 软链"
        fi
    fi

    if [[ "$found" -eq 0 ]]; then
        log "JDK $major 未安装在 $INSTALL_DIR"
        return 1
    fi

    # 清理 shell rc
    cleanup_shell_rc "$major"

    log "JDK $major 卸载完成"

    # 自验证
    verify_state "$major"

    if [[ -x "$SCRIPT_DIR/switch-java.sh" ]]; then
        log "提示: 运行 $SCRIPT_DIR/switch-java.sh -l 查看剩余版本"
    fi
    return 0
}

cmd_uninstall() {
    if [[ -z "$USER_VERSION" ]]; then
        # 未指定版本: 卸载安装目录下所有已安装主版本
        local found=0 major build dir
        while IFS='|' read -r major build dir; do
            found=1
            uninstall_one_major "$major" || true
        done < <(installed_versions "$INSTALL_DIR")
        if [[ "$found" -eq 0 ]]; then
            log "未检测到已安装的 JDK，目录: $INSTALL_DIR"
            return 1
        fi
        return 0
    fi
    uninstall_one_major "$USER_VERSION"
}

# ---------------------------------------------------------------------------
# 自验证: 脚本变更后自行验证关键状态并输出结论 (不依赖外部工具)
# ---------------------------------------------------------------------------

verify_state() {
    local remove_major="${1:-}"
    local found=0 major build dir jh ver rc_file jh_line
    echo ""
    echo "---- 验证 ----"
    # 1. 剩余已安装版本 java 可用
    while IFS='|' read -r major build dir; do
        found=1
        jh="$(get_real_java_home "$dir")"
        if [[ -x "$jh/bin/java" ]]; then
            ver="$("$jh/bin/java" -version 2>&1 | head -1)"
            echo "  [OK] JDK $major 可用: $ver"
        else
            echo "  [WARN] JDK $major 目录存在但 java 不可用: $dir"
        fi
    done < <(installed_versions "$INSTALL_DIR")
    [[ "$found" -eq 0 ]] && echo "  [WARN] 无已安装的 JDK"
    # 2. 指定主版本无残留 (uninstall/清理后); 排除 current 链接指向的目录 (新构建)
    if [[ -n "$remove_major" ]]; then
        local d leftover="" cur_target=""
        if [[ -L "$INSTALL_DIR/jdk-$remove_major" ]]; then
            cur_target="$(readlink "$INSTALL_DIR/jdk-$remove_major" 2>/dev/null || true)"
            [[ "$cur_target" != /* ]] && cur_target="$INSTALL_DIR/$cur_target"
        fi
        for d in "$INSTALL_DIR"/jdk-"$remove_major".*; do
            [[ -e "$d" ]] || [[ -L "$d" ]] || continue
            [[ "$d" = "$cur_target" ]] && continue
            leftover="$leftover $(basename "$d")"
        done
        if [[ -z "$leftover" ]]; then
            echo "  [OK] JDK $remove_major 无残留"
        else
            echo "  [WARN] JDK $remove_major 残留: $leftover"
        fi
    fi
    # 3. shell rc 中 JAVA_HOME 指向有效目录
    if [ -n "${ZSH_VERSION:-}" ] || [ -f "$HOME/.zshrc" ]; then
        rc_file="$HOME/.zshrc"
    else
        rc_file="$HOME/.bashrc"
    fi
    if [ -f "$rc_file" ]; then
        jh_line="$(grep -E '^[[:space:]]*export[[:space:]]{1,}JAVA_HOME=' "$rc_file" | head -1 || true)"
        if [[ -n "$jh_line" ]]; then
            jh="${jh_line#*JAVA_HOME=\"}"
            jh="${jh%%\"*}"
            if [ -d "$jh" ]; then
                echo "  [OK] JAVA_HOME 配置有效: $jh"
            else
                echo "  [WARN] JAVA_HOME 指向不存在目录: $jh (请手动修正或 source 后验证)"
            fi
        fi
    fi
}

# 帮助信息
show_help() {
    cat << EOF
JDK 安装/更新/卸载脚本

用法:
  $0                       交互式安装 (默认版本 $DEFAULT_VERSION)
  $0 -v VERSION             安装指定版本 (支持: 8 11 17 21)
  $0 check                  检测已安装版本与最新构建差距
  $0 update                 更新所有已安装版本到最新构建
  $0 update -v VERSION      更新指定主版本到最新构建
  $0 update -y              更新时不逐个确认
  $0 uninstall              卸载安装目录下所有已安装版本
  $0 uninstall -v VERSION    卸载指定主版本

选项:
  -v, --version VERSION     安装/更新/卸载的 JDK 主版本
  -d, --dir DIR             安装目录，默认: $DEFAULT_INSTALL_DIR
  -y, --yes                 更新时跳过交互确认
  -h, --help                显示此帮助信息

说明:
  check/update 通过 Azul 元数据 API 获取最新 GA 构建; API 不可用时
  回退固定版本表。update 成功后自动清理同主版本的旧构建目录
  (其他主版本不受影响)。uninstall 删除指定主版本的软链与版本化
  目录并清理 shell 配置。切换动作复用 switch-java.sh。
EOF
}

# Main
USER_VERSION=""
ACTION=""
YES=0
REEXEC_ARGS=("$@")

while [[ $# -gt 0 ]]; do
    case "$1" in
        check)
            ACTION="check"
            shift
            ;;
        update)
            ACTION="update"
            shift
            ;;
        uninstall)
            ACTION="uninstall"
            shift
            ;;
        -v|--version)
            USER_VERSION="$2"
            shift 2
            ;;
        -d|--dir)
            INSTALL_DIR="$(normalize_install_dir "$2")"
            shift 2
            ;;
        -y|--yes)
            YES=1
            shift
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        *)
            log "未知参数: $1"
            show_help >&2
            exit 1
            ;;
    esac
done

INSTALL_DIR="$(normalize_install_dir "${INSTALL_DIR:-$DEFAULT_INSTALL_DIR}")"

# 交互式安装提示 (保持原有行为)
if [[ -z "$ACTION" && -z "$USER_VERSION" ]]; then
    echo "请选择要安装的JDK版本 (支持: 8 11 17 21)"
    echo "默认: $DEFAULT_VERSION (30秒后自动选择)"
    read -t 30 -p "请输入版本号: " USER_VERSION

    if [[ -z "$USER_VERSION" ]]; then
        USER_VERSION="$DEFAULT_VERSION"
        echo ""
        log "超时，使用默认版本: $USER_VERSION"
    fi

    # Validate version
    test_url=$(get_download_url "$USER_VERSION")
    if [[ -z "$test_url" ]]; then
        log "警告: 不支持的版本 ${USER_VERSION}，使用默认版本 $DEFAULT_VERSION"
        USER_VERSION="$DEFAULT_VERSION"
    fi
fi

# 特权提升 (check 只读无需提权; 携带原始参数重新执行)
if [[ "$ACTION" != "check" ]] && [[ ! -w "$(dirname "$INSTALL_DIR")" ]]; then
    REEXEC_ARGS=()
    [[ "$ACTION" = "update" || "$ACTION" = "uninstall" ]] && REEXEC_ARGS+=("$ACTION")
    [[ -n "$USER_VERSION" ]] && REEXEC_ARGS+=("-v" "$USER_VERSION")
    REEXEC_ARGS+=("-d" "$INSTALL_DIR")
    [[ "$YES" -eq 1 ]] && REEXEC_ARGS+=("-y")
    if [[ "$ACTION" = "install" || -z "$ACTION" ]]; then
        REEXEC_ARGS=("-v" "$USER_VERSION" "-d" "$INSTALL_DIR")
    fi
    require_root
fi

case "$ACTION" in
    check) cmd_check ;;
    update) cmd_update ;;
    uninstall) cmd_uninstall ;;
    *)
        # 安装模式
        if [[ -z "$USER_VERSION" ]]; then
            USER_VERSION="$DEFAULT_VERSION"
        fi
        log "开始安装 Java $USER_VERSION"
        if is_arm64; then
            log "检测到 ARM64 架构"
        fi
        log "安装目录: $INSTALL_DIR"
        log "下载目录: $DOWNLOAD_DIR"

        local_url=$(get_download_url "$USER_VERSION")
        if [[ -z "$local_url" ]]; then
            log "错误: 不支持的版本 $USER_VERSION"
            exit 1
        fi
        install_jdk_from_url "$USER_VERSION" "$local_url"
        log "Java $USER_VERSION 安装完成"
        log "请执行: source ${HOME}/.zshrc"
        ;;
esac
