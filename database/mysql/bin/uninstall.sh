#!/bin/bash
# MySQL卸载脚本，支持多实例选择
# 支持数据目录删除前二次确认、无权限时自动 sudo 提权、仅清理指定实例

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

# 显示帮助
show_help() {
    cat << EOF
用法: $0 [选项] [安装目录]

选项:
  -h, --help     显示此帮助信息
  安装目录       可选，指定要卸载的MySQL安装目录
  --check        只读检查指定安装目录和权限
  --brew         卸载 Homebrew 安装的 MySQL

说明:
  数据目录删除前会单独询问确认，默认不删除（选择保留时会移动到安装目录外）；
  删除目录无权限时自动尝试 sudo 提权，失败时停止，不清理外部日志或外部数据。

示例:
  $0                    # 自动查找并列出所有安装供选择
  $0 $HOME/mysql   # 卸载指定目录
  $0 --brew             # 卸载 Homebrew 安装的 MySQL
EOF
    exit 0
}

# 检查是否请求帮助
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    show_help
fi

# 执行 sudo：先做一次认证，失败后本次运行不再重复弹密码（避免连续多次 Password 提示）
SUDO_AUTH_FAILED=false
SUDO_AUTH_CHECKED=false
ensure_sudo() {
    if [ "$SUDO_AUTH_FAILED" = "true" ]; then
        return 1
    fi
    [ "$SUDO_AUTH_CHECKED" = "true" ] && return 0
    SUDO_AUTH_CHECKED=true
    local rc=0
    if [ -t 0 ]; then
        echo "提示: 提权时需要输入 当前登录账户 (${USER}) 的系统开机密码，不是 MySQL 安装时设置的数据库密码。"
        sudo -v || rc=$?
    else
        sudo -n -v || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        SUDO_AUTH_FAILED=true
        echo "sudo 认证失败：请确认输入的是 系统登录密码，且当前账户具备管理员权限（可先执行 sudo -k 重置认证缓存）。"
        echo "若无 sudo 权限，请联系系统管理员处理属主为 _mysql 的目录，或手动迁移安装目录到用户目录后重装。"
    fi
    return "$rc"
}

run_sudo() {
    ensure_sudo || return 1
    if [ -t 0 ]; then
        sudo "$@"
    else
        sudo -n "$@"
    fi
}

# 查找所有MySQL安装
find_all_mysql_installs() {
    local found_dirs=()
    
    # 常见安装目录
    local possible_dirs=(
      "$HOME"
      "/home/$USER"
      "/usr/local/mysql"
      "/usr/local"
      "/opt/mysql"
      "/opt"
    )
    
    for dir in "${possible_dirs[@]}"; do
        [ ! -d "$dir" ] && continue
        local found=$(find "$dir" -maxdepth 3 -type f -name mysqld 2>/dev/null | awk -F'/bin/mysqld' '{print $1}' | sort -u)
        if [ -n "$found" ]; then
            for f in $found; do
                # 规范化路径
                local normalized=$(cd "$f" 2>/dev/null && pwd)
                if [ -n "$normalized" ] && [[ ! " ${found_dirs[*]:-} " =~ " ${normalized} " ]]; then
                    found_dirs+=("$normalized")
                fi
            done
        fi
    done
    
    # 输出结果
    for dir in "${found_dirs[@]:-}"; do
        echo "$dir"
    done
}

# 选择安装目录
select_install_dir() {
    local installs=("$@")
    
    # 先过滤掉 Homebrew 路径
    local filtered_installs=()
    for dir in "${installs[@]:-}"; do
        # 跳过空值和 Homebrew 安装的 MySQL
        [ -z "$dir" ] && continue
        if [[ "$dir" == *"homebrew"* ]] || [[ "$dir" == *"Cellar"* ]] || [[ "$dir" == *"/opt/homebrew"* ]] || [[ "$dir" == *"/usr/local/Cellar"* ]]; then
            continue
        fi
        filtered_installs+=("$dir")
    done
    
    if [ ${#filtered_installs[@]} -eq 0 ]; then
        # 检查是否通过 Homebrew 安装
        local brew_packages=($(find_installed_brew_mysql_packages))
        if [ ${#brew_packages[@]} -gt 0 ]; then
            uninstall_brew_mysql
            exit 0
        fi
        echo "未找到MySQL安装"
        exit 1
    fi
    
    if [ ${#filtered_installs[@]} -eq 1 ]; then
        INSTALL_DIR="${filtered_installs[0]}"
        return
    fi
    
    echo "找到以下MySQL安装:"
    echo ""
    local i=1
    for dir in "${filtered_installs[@]}"; do
        echo "  $i) $dir"
        ((i++))
    done
    echo ""
    read -p "请选择要卸载的MySQL [1-${#filtered_installs[@]}]: " choice || true
    choice=${choice:-1}
    
    if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le ${#filtered_installs[@]} ]; then
        INSTALL_DIR="${filtered_installs[$((choice-1))]}"
    else
        echo "无效选择。"
        exit 1
    fi
}

# 查找所有已安装的 Homebrew MySQL 包
find_installed_brew_mysql_packages() {
    local packages=()
    
    # 检查所有可能的 MySQL 包
    for pkg in mysql mysql@5.7 mysql@8.0 mysql@8.4 mysql@9.0 mysql@9.1 mysql@9.2 mysql@9.3 mysql@9.4 mysql@9.5 mysql@9.6; do
        if brew list "$pkg" &>/dev/null 2>/dev/null; then
            packages+=("$pkg")
        fi
    done
    
    echo "${packages[@]}"
}

# 卸载 Homebrew 安装的 MySQL
uninstall_brew_mysql() {
    echo "检测到 Homebrew 安装的 MySQL"
    echo ""
    
    # 查找所有已安装的 MySQL 包
    local installed_packages=($(find_installed_brew_mysql_packages))
    
    if [ ${#installed_packages[@]} -eq 0 ]; then
        echo "未找到 Homebrew 安装的 MySQL"
        exit 1
    fi
    
    # 显示信息
    echo "已安装的 MySQL 包:"
    for pkg in "${installed_packages[@]}"; do
        local version=$(brew list "$pkg" 2>/dev/null && mysql --version 2>/dev/null | head -1 || echo "未知")
        echo "  - $pkg: $version"
    done
    echo ""
    echo "数据目录: $(brew --prefix)/var/mysql"
    echo "配置文件: $(brew --prefix)/etc/my.cnf"
    echo ""
    
    # 检查运行中的进程
    local running_pids=$(pgrep -f "mysqld" 2>/dev/null || echo "")
    if [ -n "$running_pids" ]; then
        echo "警告: 检测到运行中的MySQL进程:"
        ps -p $running_pids -o pid,comm 2>/dev/null || echo "  PID: $running_pids"
        echo ""
    fi
    
    # 确认卸载
    read -p "是否继续卸载 Homebrew MySQL? [Y/n] " confirm || true
    confirm=${confirm:-Y}
    if [ "$confirm" = "n" ] || [ "$confirm" = "N" ]; then
        echo "取消卸载。"
        exit 0
    fi
    
    echo ""
    echo "执行卸载..."
    
    # 停止所有 MySQL 服务
    echo "停止 MySQL 服务..."
    for pkg in "${installed_packages[@]}"; do
        brew services stop "$pkg" 2>/dev/null || true
    done
    sleep 2
    
    # 不强杀其他实例。包管理器卸载无法可靠区分共享目录，存在进程时保守退出。
    if pgrep -x mysqld >/dev/null; then
        echo "仍有 mysqld 运行，取消包卸载，请先核实实例。" >&2
        exit 1
    else
        [ "$?" -eq 1 ] || exit 1
    fi

    # 卸载所有 MySQL 包
    echo "卸载 MySQL..."
    for pkg in "${installed_packages[@]}"; do
        echo "  卸载 $pkg..."
        brew uninstall "$pkg" 2>/dev/null || true
    done
    
    echo ""
    echo "MySQL 已卸载"
    
    # 询问是否删除数据目录
    local data_dir="$(brew --prefix)/var/mysql"
    if [ -d "$data_dir" ]; then
        echo ""
        echo "数据目录仍存在: $data_dir"
        ls -la "$data_dir" 2>/dev/null | head -5
        echo ""
        read -p "是否删除数据目录? [y/N] (默认不删除) " delete_data || true
        if [ "$delete_data" = "y" ] || [ "$delete_data" = "Y" ]; then
            if rm -rf "$data_dir" 2>/dev/null || run_sudo rm -rf "$data_dir" 2>/dev/null; then
                echo "数据目录已删除"
            else
                echo "数据目录删除失败（可手动删除）: $data_dir"
            fi
        else
            echo "数据目录保留: $data_dir"
        fi
    fi
    
    # 询问是否删除配置文件
    local cnf_file="$(brew --prefix)/etc/my.cnf"
    if [ -f "$cnf_file" ]; then
        echo ""
        echo "配置文件仍存在: $cnf_file"
        read -p "是否删除配置文件? [y/N] (默认不删除) " delete_cnf || true
        if [ "$delete_cnf" = "y" ] || [ "$delete_cnf" = "Y" ]; then
            rm -f "$cnf_file"
            # 同时删除备份文件
            rm -f "${cnf_file}.bak" 2>/dev/null || true
            echo "配置文件已删除"
        else
            echo "配置文件保留: $cnf_file"
        fi
    fi
    
    echo ""
    echo "卸载完成！"
}

# 主逻辑
check_instance_stopped() {
    local root="$1" data="$2" pids pid args exe other rc
    if ! command -v pgrep >/dev/null || ! command -v ps >/dev/null; then
        echo "无法检查实例，缺少 pgrep 或 ps" >&2
        return 1
    fi
    pids=$(pgrep -x mysqld) || { rc=$?; [ "$rc" -eq 1 ] && return 0; return 1; }
    for pid in $pids; do
        args=$(ps -ww -p "$pid" -o command=) || return 1
        exe="${args%% *}"
        other="${args#* --datadir=}"
        other="${other%% *}"
        if [[ "$args" != *"$root/"* && "$exe" == /*/mysqld && "$args" == *" --datadir=/"* &&
              -f "$exe" && ! "$exe" -ef "$root/bin/mysqld" && -d "$other" && ! "$other" -ef "$data" ]]; then
            continue
        fi
        echo "实例仍在运行或无法排除关联（PID $pid），请核实后手动停止目标实例。" >&2
        return 1
    done
    return 0
}

main() {
    local check=false
    if [ "${1:-}" = --check ]; then
        check=true
        shift
        [ "$#" -eq 1 ] && [ "$1" != --brew ] || { echo "--check 需要指定安装目录" >&2; exit 2; }
    fi
    [ "$#" -le 1 ] || exit 2
    if [ "${1:-}" = "--brew" ]; then
        local brew_packages=($(find_installed_brew_mysql_packages))
        if [ ${#brew_packages[@]} -gt 0 ]; then
            uninstall_brew_mysql
            exit 0
        else
            echo "未检测到 Homebrew 安装的 MySQL"
            exit 1
        fi
    fi
    
    # 如果传入了参数，先验证是否为有效安装目录
    if [ -n "${1:-}" ]; then
        if [ -d "$1" ] && [ -f "$1/bin/mysqld" ]; then
            INSTALL_DIR=$(cd -P -- "$1" && pwd -P)
        else
            echo "指定的目录不是有效的MySQL安装: $1"
            exit 1
        fi
    else
        # 自动查找所有安装（兼容旧版bash）
        all_installs=()
        while IFS= read -r line; do
            [ -n "$line" ] && all_installs+=("$line")
        done < <(find_all_mysql_installs)
        select_install_dir "${all_installs[@]:-}"
        
        # 检查 INSTALL_DIR 是否有效
        if [ -z "$INSTALL_DIR" ] || [ ! -d "$INSTALL_DIR" ]; then
            echo "无效的安装目录"
            exit 1
        fi
    fi
    
    INSTALL_DIR=$(cd -P -- "$INSTALL_DIR" && pwd -P)
    BIN_DIR="$INSTALL_DIR/bin"
    case "$INSTALL_DIR" in
        /|/opt|/usr|/usr/local|/opt/homebrew|"$HOME"|*/Cellar/*|*/homebrew/*)
            echo "拒绝卸载公共目录或包管理器目录: $INSTALL_DIR" >&2; exit 1 ;;
    esac
    local cnf="$INSTALL_DIR/conf/my.cnf" data_dir="$INSTALL_DIR/data"
    if [ ! -f "$BIN_DIR/mysqld" ] || [ -L "$BIN_DIR" ] || [ -L "$BIN_DIR/mysqld" ] || [ ! -r "$cnf" ]; then
        echo "无法确认独立安装，请检查 mysqld 和 conf/my.cnf" >&2
        exit 1
    fi
    local configured
    configured=$(awk '/^[[:space:]]*datadir[[:space:]]*=/ {sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print}' "$cnf")
    if [ "${configured%/}" != "$data_dir" ] || [ -L "$data_dir" ]; then
        echo "非标准数据目录，请先核实配置并手动备份，停止卸载。" >&2
        exit 1
    fi
    echo "安装目录: $INSTALL_DIR"
    echo "数据目录: ${data_dir}（默认保留）"
    local privileged=false
    if [ ! -w "$(dirname "$INSTALL_DIR")" ] || ! find "$INSTALL_DIR" -type d -exec sh -c 'for d do test -w "$d" && test -x "$d" || exit 1; done' sh {} + 2>/dev/null; then
        privileged=true
        echo "卸载需要 sudo 权限"
    fi
    if [ "$check" = true ]; then
        echo "只读检查结束，未停止服务或删除文件。"
        return 0
    fi
    # 确认是否继续卸载
    read -r -p "是否继续卸载? [y/N] " confirm || confirm=N
    if [ "$confirm" != y ] && [ "$confirm" != Y ]; then
        echo "取消卸载。"
        exit 0
    fi
    
    echo ""
    echo "执行卸载脚本..."
    
    # 先验证权限，防止认证失败时只删除了部分文件。
    if [ "$privileged" = true ]; then
        ensure_sudo || exit 1
    fi
    # 只放行明确属于其他安装且显式使用其他数据目录的实例。
    check_instance_stopped "$INSTALL_DIR" "$data_dir"

    # 数据目录确认（默认不删除，避免误删数据）
    local delete_data="N"
    local data_dir_in_install="false"
    local keep_data_dir=""
    if [ -d "$data_dir" ] || { [ "$privileged" = true ] && run_sudo test -d "$data_dir"; }; then
        case "$data_dir/" in
            "$INSTALL_DIR/"*) data_dir_in_install="true" ;;
        esac
        echo ""
        echo "检测到数据目录: $data_dir"
        ls -la "$data_dir" 2>/dev/null | head -5 || true
        read -r -p "是否删除数据目录? [y/N] (默认不删除) " delete_data || delete_data=N
        if [ "$delete_data" = "y" ] || [ "$delete_data" = "Y" ]; then
            delete_data="Y"
        else
            delete_data="N"
            if [ "$data_dir_in_install" = "true" ]; then
                keep_data_dir="$(dirname "$INSTALL_DIR")/mysql-data-kept-$(date +%Y%m%d_%H%M%S)"
                echo "将先保留数据目录到: $keep_data_dir"
            else
                echo "数据目录不在安装目录内，将保留: $data_dir"
            fi
        fi
    else
        echo "无法确认数据目录，停止卸载: $data_dir" >&2
        exit 1
    fi

    echo ""
    echo "准备删除安装目录: $INSTALL_DIR"
    if [ -n "$keep_data_dir" ]; then
        if [ -e "$keep_data_dir" ] || [ -L "$keep_data_dir" ]; then
            echo "保留路径已存在，取消卸载: $keep_data_dir" >&2
            exit 1
        fi
        if [ "$privileged" = true ]; then
            run_sudo mv -- "$data_dir" "$keep_data_dir"
        else
            mv -- "$data_dir" "$keep_data_dir"
        fi
        echo "数据目录已保留: $keep_data_dir"
    fi

    check_instance_stopped "$INSTALL_DIR" "$data_dir"
    if [ "$privileged" = true ]; then
        run_sudo rm -rf -- "$INSTALL_DIR"
    else
        rm -rf -- "$INSTALL_DIR"
    fi
    echo "安装目录以外的日志未清理。"
    echo "MySQL已卸载: $INSTALL_DIR"
}

main "$@"
