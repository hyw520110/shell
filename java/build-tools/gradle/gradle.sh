#!/bin/bash

# Gradle一键安装配置脚本
# 支持多版本安装、国内镜像源、环境变量自动配置


# 只读探测必须先于依赖初始化、下载、提权和交互。
if [ "${1:-}" = --check ]; then
    root="${2:-$HOME/gradle}"
    state="工具，无需常驻"
    for marker in "$root"/bin/gradle "$root"/current/bin/gradle "$root"/gradle-current/bin/gradle "$root"/gradle-*/bin/gradle; do
        if [ -f "$marker" ] && [ -x "$marker" ]; then
            printf '已安装：%s | %s\n' "$marker" "$state"
            exit 0
        fi
    done
    if marker=$(type -P gradle); then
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
        # adl 自带详细完成行（耗时/平均速度），不再重复打印
        "$adl_path" "$url" "$output_dir" "$filename"
    elif command -v curl >/dev/null 2>&1; then
        curl -L --fail -o "$output" "$url"
        info "下载完成: $filename"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$output" "$url"
        info "下载完成: $filename"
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

# 自动特权提升
require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "需要root权限，正在提权..."
        exec sudo "$0" "$@"
    fi
}

# 安装配置

# 颜色定义
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly CYAN='\033[0;36m'
readonly BOLD='\033[1m'
readonly NC='\033[0m' # 无颜色

# 常量定义
readonly DEFAULT_GRADLE_VERSION="8.10.2"
readonly GRADLE_RELEASE_URL="https://services.gradle.org/distributions/"
readonly DEFAULT_INSTALL_DIR="$HOME/gradle"
readonly DEFAULT_GRADLE_USER_HOME="$HOME/.gradle"
readonly ALIYUN_MIRROR="https://mirrors.aliyun.com/gradle/"
readonly HUAWEI_MIRROR="https://mirrors.huaweicloud.com/gradle/"
readonly TENCENT_MIRROR="https://mirrors.cloud.tencent.com/gradle/"
readonly OFFICIAL_MIRROR="https://services.gradle.org/distributions/"

# 全局变量
GRADLE_VERSION="$DEFAULT_GRADLE_VERSION"
INSTALL_DIR="$DEFAULT_INSTALL_DIR"
GRADLE_USER_HOME="$DEFAULT_GRADLE_USER_HOME"
USE_MIRROR="$HUAWEI_MIRROR"
DRY_RUN=false
UNINSTALL_MODE=false
SKIP_SHELL_CONFIG=false
FORCE_REINSTALL=false

normalize_install_dir() {
    local input="${1:-$DEFAULT_INSTALL_DIR}"
    input="${input/#\~/$HOME}"
    input="${input%/}"
    if [ "$(basename "$input")" = "gradle" ]; then
        echo "$input"
    else
        echo "$input/gradle"
    fi
}

# 工具函数
info() {
    echo -e "${BLUE}[INFO]  $*"
}

warn() {
    echo -e "${YELLOW}[WARN]  $*"
}

error() {
    echo -e "${RED}[ERROR]  $*" >&2
}

# 显示帮助信息
show_usage() {
    cat << 'EOF'
Gradle一键安装配置脚本

用法: ./gradle.sh [选项]

选项:
    -h, --help                  显示此帮助信息
    -v, --version VERSION       指定Gradle版本 (默认: 8.10.2)
    -d, --dir DIR               安装父目录或实际安装目录 (默认: ~/gradle)
    -m, --mirror MIRROR         Gradle镜像源 (aliyun|huawei|tencent|official)
    --dry-run                   试运行模式，显示将要执行的操作但不实际执行
    --uninstall                 卸载Gradle
    --skip-shell-config         跳过shell配置文件修改
    --force                     强制重新安装，即使已安装

镜像源说明:
    aliyun    - 阿里云镜像 (https://mirrors.aliyun.com/gradle/)
    huawei    - 华为云镜像 (https://mirrors.huaweicloud.com/gradle/)
    tencent   - 腾讯云镜像 (https://mirrors.cloud.tencent.com/gradle/)
    official  - 官方源 (https://services.gradle.org/distributions/)

示例:
    ./gradle.sh                           # 使用默认设置安装
    ./gradle.sh --version 8.5.0          # 安装特定版本
    ./gradle.sh --mirror aliyun          # 使用阿里云镜像
    ./gradle.sh --uninstall              # 卸载Gradle
    ./gradle.sh --dry-run                # 试运行模式

使用指南:
    1. 安装完成后，重启终端或执行: source ~/.zshrc (或 ~/.bashrc)
    2. 验证安装: gradle --version
    3. 创建项目: gradle init
    4. 构建项目: gradle build
    5. 运行测试: gradle test

更多信息: https://gradle.org/
EOF
}

# 检测操作系统
detect_os() {
    case "$(uname -s)" in
        Linux*)     echo "linux";;
        Darwin*)    echo "darwin";;
        CYGWIN*|MINGW*) echo "windows";;
        *)          echo "unknown";;
    esac
}

# 检测系统架构
detect_architecture() {
    case "$(uname -m)" in
        x86_64)     echo "amd64";;
        aarch64|arm64) echo "aarch64";;
        armv7l)     echo "arm";;
        *)          echo "unknown";;
    esac
}

# 获取shell配置文件
get_shell_config_file() {
    local shell_name
    shell_name="$(basename "$SHELL")"

    case "$shell_name" in
        zsh)
            if [ -f "$HOME/.zshrc" ]; then
                echo "$HOME/.zshrc"
            elif [ -f "$HOME/.zprofile" ]; then
                echo "$HOME/.zprofile"
            else
                echo "$HOME/.zshrc"
            fi
            ;;
        bash)
            if [ -f "$HOME/.bash_profile" ]; then
                echo "$HOME/.bash_profile"
            elif [ -f "$HOME/.bashrc" ]; then
                echo "$HOME/.bashrc"
            else
                echo "$HOME/.profile"
            fi
            ;;
        *)
            echo "$HOME/.profile"
            ;;
    esac
}

# 读取 rc 文件中变量的当前 export 值（不存在则输出空串）
rc_var_current_value() {
    local rc="$1" key="$2" line value
    line=$(grep -E "^export[[:space:]]+${key}=" "$rc" 2>/dev/null | head -1) || true
    [[ -z "$line" ]] && return 0
    value="${line#*=}"
    value="${value#\"}"
    value="${value%\"}"
    value="${value#\'}"
    value="${value%\'}"
    printf '%s' "$value"
}

# 编辑前备份一次：整轮运行共用一份备份；本脚本不管理备份文件的数量
backup_once() {
    local rc="$1"
    [[ -f "$rc" ]] || return 0
    local backup="${rc}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$rc" "$backup"
    info "已备份: $rc → $backup"
}

# 解析命令行参数
parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h|--help)
                show_usage
                exit 0
                ;;
            -v|--version)
                GRADLE_VERSION="$2"
                shift 2
                ;;
            -d|--dir)
                INSTALL_DIR="$(normalize_install_dir "$2")"
                shift 2
                ;;
            -m|--mirror)
                case "$2" in
                    aliyun)
                        USE_MIRROR="$ALIYUN_MIRROR"
                        ;;
                    huawei)
                        USE_MIRROR="$HUAWEI_MIRROR"
                        ;;
                    tencent)
                        USE_MIRROR="$TENCENT_MIRROR"
                        ;;
                    official)
                        USE_MIRROR="$OFFICIAL_MIRROR"
                        ;;
                    *)
                        error "不支持的镜像源: $2"
                        info "支持的镜像源: aliyun, huawei, tencent, official"
                        exit 1
                        ;;
                esac
                shift 2
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --uninstall)
                UNINSTALL_MODE=true
                shift
                ;;
            --skip-shell-config)
                SKIP_SHELL_CONFIG=true
                shift
                ;;
            --force)
                FORCE_REINSTALL=true
                shift
                ;;
            *)
                error "未知选项: $1"
                show_usage
                exit 1
                ;;
        esac
    done
}

# 检查依赖
check_dependencies() {
    local missing_deps=()

    for dep in curl tar unzip; do
        if ! command -v "$dep" &> /dev/null; then
            missing_deps+=("$dep")
        fi
    done

    if [ ${#missing_deps[@]} -gt 0 ]; then
        error "缺少依赖: ${missing_deps[*]}"
        info "请先安装缺少的依赖，然后重试"
        exit 1
    fi
}

# 获取Gradle版本URL
get_gradle_download_url() {
    local version="$1"

    # 格式化版本号（移除v前缀）
    version="${version#v}"

    # 构建下载URL - 使用bin版本
    local filename="gradle-${version}-bin.zip"
    echo "${USE_MIRROR}${filename}"
}

# 检查Gradle是否已安装
check_gradle_installed() {
    # 先检查命令是否在 PATH
    if command -v gradle &> /dev/null; then
        return 0
    fi
    # 再检查安装目录是否存在
    if [ -d "$INSTALL_DIR/gradle-current" ] && [ -f "$INSTALL_DIR/gradle-current/bin/gradle" ]; then
        return 0
    fi
    return 1
}

# 下载Gradle
download_gradle() {
    local download_url="$1"
    local archive_file="$2"
    local filename="$(basename "$archive_file")"

    # 检查文件是否已存在且有效
    if check_file_valid "$archive_file" 1000000; then  # 至少1MB
        info "文件已存在且有效: $archive_file"
        return 0
    fi

    # adl 路径自带详细完成行（耗时/速度），不再重复打印；
    # curl/wget 回退路径的完成行由 download_with_adl 统一输出
    download_with_adl "$download_url" "$archive_file"

    # 验证下载的文件
    if ! check_file_valid "$archive_file" 1000000; then
        error "下载的文件无效或太小"
        rm -f "$archive_file"
        exit 1
    fi

    # 检查压缩包是否有效
    if ! unzip -t "$archive_file" &> /dev/null; then
        error "下载的文件不是有效的zip文件"
        rm -f "$archive_file"
        exit 1
    fi
}

# 安装Gradle
install_gradle() {
    local download_url
    local archive_file

    download_url=$(get_gradle_download_url "$GRADLE_VERSION")
    local filename="gradle-${GRADLE_VERSION}-bin.zip"
    archive_file="$DOWNLOAD_DIR/$filename"

    info "准备安装 Gradle $GRADLE_VERSION (镜像: $USE_MIRROR)"

    if [ "$DRY_RUN" = true ]; then
        info "试运行模式: 将下载 $download_url"
        info "将下载到: $archive_file"
        info "将解压到 $INSTALL_DIR"
        return 0
    fi

    # 确保下载目录存在
    mkdir -p "$DOWNLOAD_DIR"

    # 下载Gradle
    download_gradle "$download_url" "$archive_file"

    # 删除旧的安装目录
    if [ -d "$INSTALL_DIR/gradle-$GRADLE_VERSION" ]; then
        warn "删除现有安装目录: $INSTALL_DIR/gradle-$GRADLE_VERSION"
        rm -rf "$INSTALL_DIR/gradle-$GRADLE_VERSION"
    fi

    # 创建安装目录
    mkdir -p "$INSTALL_DIR"

    # 解压Gradle
    if ! unzip -q "$archive_file" -d "$INSTALL_DIR"; then
        error "解压失败"
        rm -rf "$INSTALL_DIR/gradle-$GRADLE_VERSION"
        exit 1
    fi

    info "解压完成"

    # 创建符号链接
    if [ -L "$INSTALL_DIR/gradle-current" ]; then
        rm "$INSTALL_DIR/gradle-current"
    fi
    ln -sf "$INSTALL_DIR/gradle-$GRADLE_VERSION" "$INSTALL_DIR/gradle-current"
    info "创建符号链接: $INSTALL_DIR/gradle-current"

    # 配置Gradle镜像源
    configure_gradle_mirror

    # 清理下载文件
    rm -f "$archive_file"
}

# 配置Gradle镜像源
configure_gradle_mirror() {
    # 创建gradle配置目录
    local gradle_config_dir="$GRADLE_USER_HOME"
    mkdir -p "$gradle_config_dir"

    # 创建init.gradle文件
    local init_file="$gradle_config_dir/init.gradle"

    cat > "$init_file" << 'EOF'
allprojects {
    repositories {
        mavenLocal()
        maven { url 'https://maven.aliyun.com/repository/public/' }
        maven { url 'https://maven.aliyun.com/repository/spring/' }
        maven { url 'https://maven.aliyun.com/repository/spring-plugin/' }
        maven { url 'https://maven.aliyun.com/repository/gradle-plugin/' }
        maven { url 'https://maven.aliyun.com/repository/google/' }
        maven { url 'https://maven.aliyun.com/repository/apache-snapshots/' }
        maven { url 'https://maven.aliyun.com/repository/central/' }
        mavenCentral()
        google()
    }

    buildscript {
        repositories {
            maven { url 'https://maven.aliyun.com/repository/public/' }
            maven { url 'https://maven.aliyun.com/repository/spring/' }
            maven { url 'https://maven.aliyun.com/repository/gradle-plugin/' }
            maven { url 'https://maven.aliyun.com/repository/google/' }
            maven { url 'https://maven.aliyun.com/repository/central/' }
            mavenCentral()
            google()
        }
    }
}
EOF

    info "Gradle镜像源配置完成: $init_file"
}

# 配置shell环境（统一走 envs：变量更新 + PATH 合并进统一行，禁止追加独立 PATH 行）
configure_shell() {
    if [ "$SKIP_SHELL_CONFIG" = true ]; then
        info "跳过shell配置"
        return 0
    fi

    if [ "$DRY_RUN" = true ]; then
        info "试运行: 将配置shell环境变量"
        return 0
    fi

    local config_file
    config_file=$(get_shell_config_file)

    # envs 脚本（与本脚本同仓库: <repo>/os/envs；gradle.sh 位于 java/build-tools/gradle/）
    local envs_script="$SCRIPT_DIR/../../../os/envs"

    # 幂等预检: 变量与 PATH 均已是目标值 → 不修改、不备份 (重复执行脚本无副作用)
    local gradle_home_target="$INSTALL_DIR/gradle-current"
    local cur_home cur_gugh path_line
    cur_home=$(rc_var_current_value "$config_file" GRADLE_HOME)
    cur_gugh=$(rc_var_current_value "$config_file" GRADLE_USER_HOME)
    path_line=$(grep -E '^export[[:space:]]+PATH=' "$config_file" 2>/dev/null | head -1) || true
    if [ "$cur_home" = "$gradle_home_target" ] && [ "$cur_gugh" = "$GRADLE_USER_HOME" ] && printf '%s' "$path_line" | grep -qF '$GRADLE_HOME/bin'; then
        info "Gradle 环境变量已是目标配置，跳过 (无修改无备份)"
        return 0
    fi

    # 整轮只备份一份: 编辑前统一备份, 后续 envs 写盘点不再各自备份
    backup_once "$config_file"

    if [ -f "$envs_script" ]; then
        # envs add: 更新变量；GRADLE_HOME 还会自动把 \$GRADLE_HOME/bin 并入统一 PATH 行（去重）
        # ENVS_NO_BACKUP=1: 本轮已备份过, envs 内部写盘点跳过备份
        ENVS_NO_BACKUP=1 "$envs_script" add GRADLE_HOME="$gradle_home_target" "$config_file"
        ENVS_NO_BACKUP=1 "$envs_script" add GRADLE_USER_HOME="$GRADLE_USER_HOME" "$config_file"
        info "Gradle环境变量已配置 (PATH 已合并进统一行)"
    else
        warn "未找到 ${envs_script}，回退手动写入配置块"
        cat >> "$config_file" <<EOF

# Gradle环境配置
export GRADLE_HOME=$INSTALL_DIR/gradle-current
export PATH=\$GRADLE_HOME/bin:\$PATH
export GRADLE_USER_HOME=$GRADLE_USER_HOME
EOF
        info "Gradle环境变量已配置（legacy 回退模式）"
    fi
}

# 验证安装
verify_installation() {
    export PATH="$INSTALL_DIR/gradle-current/bin:$PATH"

    if ! command -v gradle &> /dev/null; then
        error "Gradle未正确安装或不在PATH中"
        info "请执行: source $(get_shell_config_file)"
        return 1
    fi

    local installed_version
    installed_version=$(gradle --version | grep "Gradle" | head -1)
    info "Gradle安装成功: $installed_version"
    return 0
}

# 卸载Gradle
uninstall_gradle() {
    if [ "$DRY_RUN" = true ]; then
        info "试运行: 将删除以下内容:"
        info "  安装目录: $INSTALL_DIR"
        info "  Gradle配置: $GRADLE_USER_HOME"
        return 0
    fi

    # 删除安装目录 (失败不中断: 仍要继续清理 shell 配置)
    if [ -d "$INSTALL_DIR" ]; then
        info "删除安装目录: $INSTALL_DIR"
        if ! rm -rf "$INSTALL_DIR" 2>/dev/null; then
            warn "删除安装目录失败 (权限或文件被占用): $INSTALL_DIR — 继续清理 shell 配置"
        fi
    else
        warn "安装目录不存在: $INSTALL_DIR"
    fi

    # 清理shell配置（envs 移除变量并同步清理 PATH 派生条目）
    local config_file envs_script
    config_file=$(get_shell_config_file)
    envs_script="$SCRIPT_DIR/../../../os/envs"
    local cur_home cur_gugh
    cur_home=$(rc_var_current_value "$config_file" GRADLE_HOME)
    cur_gugh=$(rc_var_current_value "$config_file" GRADLE_USER_HOME)
    if [[ -z "$cur_home" && -z "$cur_gugh" ]]; then
        # 幂等: rc 中已无 Gradle 变量 → 无需清理、不备份
        info "Shell配置中无 Gradle 变量，跳过清理"
    elif [ -f "$envs_script" ]; then
        # 整轮只备份一份, envs 内部写盘点不再各自备份
        backup_once "$config_file"
        ENVS_NO_BACKUP=1 "$envs_script" remove GRADLE_HOME "$config_file" 2>/dev/null || true
        ENVS_NO_BACKUP=1 "$envs_script" remove GRADLE_USER_HOME "$config_file" 2>/dev/null || true
        info "Shell配置已清理 (变量 + PATH 派生条目)"
    else
        # legacy: 删除旧配置块
        if [ -f "$config_file" ] && grep -q "Gradle环境配置" "$config_file" 2>/dev/null; then
            if [[ "$(uname)" == "Darwin" ]]; then
                sed -i '' '/# Gradle环境配置/,/^$/d' "$config_file"
            else
                sed -i '/# Gradle环境配置/,/^$/d' "$config_file"
            fi
            info "Shell配置已清理"
        fi
    fi

    info "Gradle卸载完成"
    info "请重启终端或执行: source $config_file"
}

# 主函数
main() {
    # 解析参数
    parse_arguments "$@"

    # 检查依赖
    check_dependencies

    # 卸载模式
    if [ "$UNINSTALL_MODE" = true ]; then
        uninstall_gradle
        return 0
    fi

    # 检查是否已安装
    if check_gradle_installed && [ "$FORCE_REINSTALL" = false ]; then
        info "Gradle已安装 ($(gradle --version 2>/dev/null | grep 'Gradle' | head -1))"
        info "使用 --force 强制重装"
        return 0
    fi

    # 安装Gradle
    install_gradle

    # 配置shell环境
    configure_shell

    # 验证安装
    verify_installation

    if [ "$SKIP_SHELL_CONFIG" = false ]; then
        info "执行 source $(get_shell_config_file) 使配置生效"
    fi
}

# 执行主函数
main "$@"
