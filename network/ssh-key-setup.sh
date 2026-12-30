#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 公共变量定义
TARGET_IP=""
TARGET_USER="root"
TARGET_PORT="22"
INTERACTIVE=true
KEY_TYPE="ed25519"  # 使用更安全的密钥类型
DEBUG_MODE=false
NO_CONNECT=false    # 设置密钥后不自动连接
TARGET_PASSWORD=""  # 目标主机密码（用于非交互式）
USER_EXPLICIT=false   # 用户是否显式指定了用户名
PORT_EXPLICIT=false  # 用户是否显式指定了端口
PORT_AUTO_DETECTED=false
SHOW_PUB=false       # 仅生成并输出公钥，不连接/不推送（用于手动追加到目标服务器 authorized_keys）
SSH_ALIAS=""         # 可选：写入 ~/.ssh/config 的 Host 别名（同一 IP 多端口时区分 Windows 与 WSL2）

# 检查是否有nc命令（用于连接测试）
if command -v nc >/dev/null 2>&1; then
    HAS_NC=true
else
    HAS_NC=false
fi

# 配置文件路径（使用系统已有的SSH配置文件）
SSH_CONFIG_FILE="$HOME/.ssh/config"
KNOWN_HOSTS_FILE="$HOME/.ssh/known_hosts"

# 帮助函数
usage() {
    echo "用法: $0 [选项] <主机IP或主机名> [用户名] [端口]"
    echo "  -h, --host <目标主机>     目标主机的IP或主机名 (必填)"
    echo "  -u, --user <用户名>       目标主机的用户名 (可选，默认为$TARGET_USER)"
    echo "  -p, --port <端口>         目标主机的SSH端口 (可选，默认为$TARGET_PORT)"
    echo "  -t, --key-type <类型>     SSH密钥类型 (ed25519, rsa, ecdsa) (可选，默认为$KEY_TYPE)"
    echo "  -P, --password <密码>     目标主机的SSH密码 (用于非交互式设置)"
    echo "  --no-connect              设置密钥后不自动连接SSH"
    echo "  --alias <别名>            写入 ~/.ssh/config 的 Host 别名（默认用目标 IP/主机名；同一 IP 多端口时建议区分）"
    echo "                           输入 IP 且连接验证通过后，会自动获取远端主机名并配置为 ssh <主机名>"
    echo "  --show-pub                仅生成并输出本机公钥，不连接/不推送（用于手动追加到目标服务器 authorized_keys）"
    echo "  -d, --debug               启用调试模式"
    echo "  -i, --interactive         使用交互式输入模式"
    echo "  --help                    显示此帮助信息"
    echo ""
    echo "示例:"
    echo "  $0 -h example.com -u myuser -p 2222"
    echo "  $0 example.com myuser 2222"
    echo "  $0 -h 192.168.1.40 -u Administrator --alias win10"
    echo "  $0 -h 192.168.1.40 -u ubuntu -p 2222 --alias win10-wsl"
    echo "  $0 -h example.com --no-connect"
    echo "  $0 -i"
    exit 1
}

# 日志函数
# 注意：普通日志一律写 stderr，避免被 $( ) 命令替换捕获后污染函数返回值
log_info() {
    echo "[INFO]  $1" >&2
}

log_debug() {
    if [ "$DEBUG_MODE" = true ]; then
        echo "[调试] $1" >&2
    fi
}

log_warn() {
    echo "[WARN]  $1" >&2
}

log_error() {
    echo "[ERROR]  $1" >&2
}

# 验证端口号
validate_port() {
    local port="$1"
    if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        log_error "端口号必须是1-65535之间的数字: $port"
        return 1
    fi
    return 0
}

# 验证IP地址或主机名格式
validate_host() {
    local host="$1"
    
    # 检查是否为有效的IP地址
    if [[ $host =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        # 验证每个IP段
        IFS='.' read -ra ADDR <<< "$host"
        for i in "${ADDR[@]}"; do
            if [ "$i" -gt 255 ] 2>/dev/null; then
                return 1
            fi
        done
        return 0
    fi
    
    # 检查是否为有效的主机名格式
    if [[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9-]{1,61}[a-zA-Z0-9](\.[a-zA-Z0-9][a-zA-Z0-9-]{1,61}[a-zA-Z0-9])*$ ]]; then
        return 0
    fi
    
    # 如果不是IP地址也不是主机名格式，则验证是否为单个域名
    if [[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9-]{1,61}[a-zA-Z0-9]$ ]]; then
        return 0
    fi
    
    return 1
}

# 测试SSH端口连通性
test_ssh_connectivity() {
    local host="$1"
    local port="$2"
    
    log_info "测试SSH连接到 $host:$port..."
    
    if [ "$HAS_NC" = true ]; then
        if nc -z -w5 "$host" "$port" 2>/dev/null; then
            log_info "SSH端口 $port 在主机 $host 上是开放的"
            return 0
        else
            log_error "错误: SSH端口 $port 在主机 $host 上不可达"
            return 1
        fi
    else
        # 如果没有nc命令，使用SSH的连接测试功能
        log_debug "没有找到nc命令，使用SSH测试连接..."
        ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=no -p "$port" "root@$host" exit 2>/dev/null
        local result=$?
        if [ $result -eq 0 ] || [ $result -eq 255 ]; then
            # 0 = 成功连接, 255 = 连接但认证失败（端口开放）
            log_info "SSH端口 $port 在主机 $host 上可达"
            return 0
        else
            log_error "错误: SSH端口 $port 在主机 $host 上不可达"
            return 1
        fi
    fi
}

# 仅检查 TCP 端口，不输出错误信息，供自动探测流程使用
check_tcp_port() {
    local host="$1"
    local port="$2"

    if [ "$HAS_NC" = true ]; then
        nc -z -w5 "$host" "$port" >/dev/null 2>&1
        return $?
    fi

    # 没有 nc 时，用 SSH 建立连接测试；255 可能是认证失败，但说明 TCP 端口已响应。
    ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=no \
        -p "$port" "root@$host" exit >/dev/null 2>&1
    local result=$?
    [ "$result" -eq 0 ] || [ "$result" -eq 255 ]
}

# 检测主机是否在线。macOS 与 Linux 的 ping 超时参数不同。
host_is_online() {
    local host="$1"
    if ! command -v ping >/dev/null 2>&1; then
        return 1
    fi

    if [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
        # macOS 的 -W 单位是毫秒；-t 是 TTL，不能用作超时参数。
        ping -c 1 -W 1000 "$host" >/dev/null 2>&1
    else
        ping -c 1 -W 1 "$host" >/dev/null 2>&1
    fi
}

# 自动选择 SSH 端口：22 -> 主机在线检查 -> 2222。
# 两个候选端口都不可用但主机在线时，留给交互模式提示用户输入端口。
auto_detect_ssh_port() {
    local host="$1"
    PORT_AUTO_DETECTED=false

    if check_tcp_port "$host" 22; then
        target_port="22"
        PORT_AUTO_DETECTED=true
        log_info "检测到 $host 的 SSH 服务运行在 22 端口。"
        return 0
    fi

    log_info "$host 的 22 端口不可用，正在检查主机是否在线..."
    if ! host_is_online "$host"; then
        log_error "$host 不可达，请检查主机是否开机及网络连接。"
        return 1
    fi

    log_info "主机在线，正在检测备用 SSH 端口 2222..."
    if check_tcp_port "$host" 2222; then
        target_port="2222"
        PORT_AUTO_DETECTED=true
        log_info "检测到 $host 的 SSH 服务运行在 2222 端口。"
        return 0
    fi

    target_port=""
    log_info "主机在线，但 22 和 2222 端口均不可用。"
    return 0
}

# 检查目标主机是否在known_hosts中 (兼容带端口/无端口两种记录格式)
check_known_hosts() {
    local host="$1"
    local port="$2"
    
    if [ -f "$KNOWN_HOSTS_FILE" ]; then
        if ssh-keygen -F "$host" -f "$KNOWN_HOSTS_FILE" >/dev/null 2>&1 \
           || ssh-keygen -F "[$host]:$port" -f "$KNOWN_HOSTS_FILE" >/dev/null 2>&1; then
            log_debug "主机 $host:$port 已在known_hosts中"
            return 0
        fi
    fi
    return 1
}

# 检测 known_hosts 中记录的主机密钥是否与目标机当前密钥不一致
# (目标机重装系统 / 重新生成 SSH 密钥时会发生，导致 StrictHostKeyChecking 拒绝连接)
# 原理: 以严格模式做一次 BatchMode 连接探测, 若报 HOST IDENTIFICATION HAS CHANGED 说明密钥已变更
# 返回 0 = 密钥已变更 (需要清理旧记录); 1 = 无记录或未变更
host_key_changed() {
    local host="$1" port="$2"
    local err
    # 无 known_hosts 记录 → 首次连接，不算变更
    if ! check_known_hosts "$host" "$port"; then
        return 1
    fi
    err="$(ssh -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=5 \
        -o UserKnownHostsFile="$KNOWN_HOSTS_FILE" -p "$port" "root@$host" exit 2>&1)"
    case "$err" in
        *"REMOTE HOST IDENTIFICATION HAS CHANGED"*|*"Host key verification failed"*)
            log_debug "主机 $host:$port 的密钥已变更（known_hosts 中为旧记录）"
            return 0 ;;
    esac
    return 1
}

# 清理 known_hosts 中的旧主机密钥记录 (兼容带端口/无端口两种格式)
remove_stale_host_key() {
    local host="$1" port="$2"
    if [ -f "$KNOWN_HOSTS_FILE" ]; then
        ssh-keygen -R "$host" -f "$KNOWN_HOSTS_FILE" >/dev/null 2>&1
        ssh-keygen -R "[$host]:$port" -f "$KNOWN_HOSTS_FILE" >/dev/null 2>&1
        log_info "已移除 known_hosts 中 $host:$port 的旧密钥记录"
    fi
}

# 修复本地 ~/.ssh 目录及所有文件权限
fix_local_ssh_permissions() {
    local ssh_dir="$HOME/.ssh"
    [ ! -d "$ssh_dir" ] && return 0
    
    chmod 700 "$ssh_dir"
    # 私钥文件必须 600
    find "$ssh_dir" -maxdepth 1 -type f ! -name "*.pub" ! -name "known_hosts" -exec chmod 600 {} \; 2>/dev/null
    # 公钥文件 644
    find "$ssh_dir" -maxdepth 1 -name "*.pub" -exec chmod 644 {} \; 2>/dev/null
    # known_hosts 644
    [ -f "$ssh_dir/known_hosts" ] && chmod 644 "$ssh_dir/known_hosts"
    # config 必须 600
    [ -f "$ssh_dir/config" ] && chmod 600 "$ssh_dir/config"
    # authorized_keys 必须 600
    [ -f "$ssh_dir/authorized_keys" ] && chmod 600 "$ssh_dir/authorized_keys"
    
    log_debug "本地 .ssh 权限已修复"
}

# 添加主机到SSH配置（host 为别名时通过 hostname 参数写入 HostName 指向真实 IP）
add_to_ssh_config() {
    local host="$1"
    local user="$2"
    local port="$3"
    local hostname="${4:-}"

    # 创建SSH配置文件（如果不存在）
    mkdir -p "$(dirname "$SSH_CONFIG_FILE")"

    local hostname_line=""
    if [ -n "$hostname" ] && [ "$hostname" != "$host" ]; then
        hostname_line="    HostName $hostname"
    fi

    if [ ! -f "$SSH_CONFIG_FILE" ]; then
        {
            echo "Host $host"
            [ -n "$hostname_line" ] && echo "$hostname_line"
            echo "    User $user"
            echo "    Port $port"
            echo "    StrictHostKeyChecking no"
        } > "$SSH_CONFIG_FILE"
        log_info "已将主机 $host 添加到SSH配置文件"
    elif grep -Eq "^[[:space:]]*Host[[:space:]]+([^#]*[[:space:]])?$host([[:space:]]|$)" "$SSH_CONFIG_FILE" 2>/dev/null; then
        # OpenSSH 对同一 Host 块采用“先出现的值优先”，不能简单在文件末尾追加覆盖块。
        # 因此更新已有块中的 User/Port/HostName，并保留其它配置。
        local tmp backup
        tmp=$(mktemp)
        backup="${SSH_CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
        if awk -v target="$host" -v new_user="$user" -v new_port="$port" -v new_hostname="$hostname" '
            function flush_target() {
                if (in_target) {
                    if (new_hostname != "" && new_hostname != target && !hostname_seen)
                        print "    HostName " new_hostname
                    if (!user_seen) print "    User " new_user
                    if (!port_seen) print "    Port " new_port
                }
            }
            /^[[:space:]]*[Hh][Oo][Ss][Tt][[:space:]]/ {
                flush_target()
                in_target = 0
                user_seen = 0
                port_seen = 0
                hostname_seen = 0
                for (i = 2; i <= NF; i++) {
                    if ($i == target) in_target = 1
                }
                print
                next
            }
            in_target && tolower($1) == "hostname" {
                if (new_hostname != "" && new_hostname != target) {
                    print "    HostName " new_hostname
                    hostname_seen = 1
                } else {
                    print
                    hostname_seen = 1
                }
                next
            }
            in_target && tolower($1) == "user" {
                print "    User " new_user
                user_seen = 1
                next
            }
            in_target && tolower($1) == "port" {
                print "    Port " new_port
                port_seen = 1
                next
            }
            { print }
            END { flush_target() }
        ' "$SSH_CONFIG_FILE" > "$tmp"; then
            cp "$SSH_CONFIG_FILE" "$backup"
            mv "$tmp" "$SSH_CONFIG_FILE"
            log_info "已更新主机 $host 的 SSH 配置：用户 ${user}，端口 $port"
            log_debug "原 SSH 配置备份: $backup"
        else
            rm -f "$tmp"
            log_error "更新 SSH 配置失败，原配置未修改"
            return 1
        fi
    else
        {
            echo ""
            echo "Host $host"
            [ -n "$hostname_line" ] && echo "$hostname_line"
            echo "    User $user"
            echo "    Port $port"
            echo "    StrictHostKeyChecking no"
        } >> "$SSH_CONFIG_FILE"
        log_info "已将主机 $host 添加到SSH配置文件"
    fi

    # 确保 config 文件权限正确
    chmod 600 "$SSH_CONFIG_FILE" 2>/dev/null
}

# 输入为 IP 且连接有效时，自动获取远端主机名并写入 ~/.ssh/config 支持 ssh <主机名>
setup_hostname_alias() {
    local ip="$1" user="$2" port="$3" existing_alias="${4:-}"
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 0

    local remote_name=""
    remote_name="$(ssh -p "$port" -o BatchMode=yes -o ConnectTimeout=8 "$user@$ip" \
        'hostname -f 2>/dev/null || hostname' 2>/dev/null | awk 'NR==1 { gsub(/\r/, ""); print $1; exit }' || true)"
    if [ -z "$remote_name" ]; then
        log_debug "未获取到远程主机名，跳过主机名别名配置"
        return 0
    fi
    if ! [[ "$remote_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
        || [ "$remote_name" = "$ip" ] || [ "$remote_name" = "$existing_alias" ]; then
        log_debug "远程主机名不适合作为别名或已存在: $remote_name"
        return 0
    fi

    add_to_ssh_config "$remote_name" "$user" "$port" "$ip"
    log_info "已自动配置主机名连接: ssh $remote_name"
}

# 修复目标机器上的 .ssh 权限（解决 symlink home、StrictModes 等问题）
fix_remote_ssh_permissions() {
    local host="$1"
    local user="$2"
    local port="$3"
    
    log_info "正在检查和修复目标机器 $user@$host 的 SSH 权限..."
    
    # 使用免密登录验证并修复权限（此时密钥应已写入但可能因权限问题失败）
    ssh -p "$port" -o ConnectTimeout=5 -o BatchMode=yes "$user@$host" "
        # 确保 .ssh 目录存在且权限正确
        if [ -d \"\$HOME/.ssh\" ]; then
            chmod 700 \"\$HOME/.ssh\"
            [ -f \"\$HOME/.ssh/authorized_keys\" ] && chmod 600 \"\$HOME/.ssh/authorized_keys\"
            [ -f \"\$HOME/.ssh/config\" ] && chmod 600 \"\$HOME/.ssh/config\"
        fi
        
        # 修复 home 目录遍历路径：逐级检查父目录权限
        target_path=\"\$HOME\"
        while [ \"\$target_path\" != \"/\" ] && [ \"\$target_path\" != \"\" ]; do
            perms=\$(stat -c '%a' \"\$target_path\" 2>/dev/null)
            # 如果父目录不可被所属用户遍历（如 700 但属主不是当前用户），尝试修复
            owner=\$(stat -c '%U' \"\$target_path\" 2>/dev/null)
            if [ \"\$owner\" = \"\$(whoami)\" ] && [ -n \"\$perms\" ]; then
                # 确保用户可遍历自己的目录路径
                user_perm=\$(( perms / 100 % 10 ))
                if [ \"\$user_perm\" -lt 5 ]; then
                    chmod u+rx \"\$target_path\" 2>/dev/null
                fi
            elif [ \"\$owner\" != \"\$(whoami)\" ]; then
                # 路径中存在非当前用户拥有的父目录（如 mount point），确保 other 可执行
                other_perm=\$(( perms % 10 ))
                if [ \"\$other_perm\" -lt 1 ]; then
                    # 需要 root 权限修复，尝试 sudo
                    sudo chmod o+x \"\$target_path\" 2>/dev/null || true
                fi
            fi
            target_path=\$(dirname \"\$target_path\")
        done
        
        echo 'PERMISSIONS_FIXED'
    " 2>/dev/null || {
        log_info "免密登录尚不可用，尝试通过密码方式修复目标权限..."
        log_info "请在提示时输入 $user@$host 的密码"
        ssh -p "$port" -o ConnectTimeout=10 "$user@$host" "
            chmod 700 \"\$HOME/.ssh\" 2>/dev/null
            chmod 600 \"\$HOME/.ssh/authorized_keys\" 2>/dev/null
            chmod 600 \"\$HOME/.ssh/config\" 2>/dev/null
            # 修复 home 遍历路径权限
            target_path=\"\$HOME\"
            while [ \"\$target_path\" != \"/\" ] && [ \"\$target_path\" != \"\" ]; do
                perms=\$(stat -c '%a' \"\$target_path\" 2>/dev/null)
                owner=\$(stat -c '%U' \"\$target_path\" 2>/dev/null)
                if [ \"\$owner\" != \"\$(whoami)\" ]; then
                    other_perm=\$(( perms % 10 ))
                    if [ \"\$other_perm\" -lt 1 ]; then
                        sudo chmod o+x \"\$target_path\" 2>/dev/null || true
                    fi
                fi
                target_path=\$(dirname \"\$target_path\")
            done
            echo 'PERMISSIONS_FIXED'
        " || {
            log_error "无法修复目标机器的 SSH 权限，请手动执行:"
            log_error "  chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys"
            log_error "  # 如果 home 目录是软链接，确保父目录可被遍历:"
            log_error "  ls -lad /data /home/\$(whoami)  # 检查路径权限链"
        }
    }
}

# 尝试通过 PowerShell 为 Windows OpenSSH 安装公钥（一次连接完成系统识别 + 安装 + ACL 修复，避免多次输入密码）
# 管理员账号必须使用 ProgramData 下的 administrators_authorized_keys，并通过 icacls 去掉继承权限。
# 返回 0 = Windows 安装成功；1 = Windows 但安装失败（应终止）；2 = 非 Windows（继续 Linux 流程）
try_windows_pubkey() {
    local host="$1" user="$2" port="$3" pub_key_path="$4"
    local installer="${SCRIPT_DIR}/../os/windows/remote-access/install-ssh-key.ps1"
    local pub_line payload out rc=0 remote_cmd
    [[ -f "$installer" ]] || { log_debug "未找到 Windows 公钥安装脚本: ${installer}"; return 2; }
    # 仅保留可打印 ASCII 并转义单引号：Windows PowerShell 5.1 通过 stdin 读取时按控制台代码页解码，
    # 使用单引号字符串可避免公钥注释中的 $ 等字符被 PowerShell 插值。
    pub_line="$(LC_ALL=C tr -cd ' -~' < "$pub_key_path" | sed "s/'/''/g")"
    payload="$(mktemp)"
    {
        printf "\$pub = '%s'\n" "$pub_line"
        cat "$installer"
        # Windows PowerShell 5.1 通过 "-Command -" 从 stdin 逐行解析时，
        # 末尾的 try{}catch{} 块若无空行/新语句收尾，读到 EOF 会被静默丢弃（退出码仍为 0）。
        printf '\n'
    } > "$payload"
    remote_cmd='powershell -NoProfile -ExecutionPolicy Bypass -Command -'

    if [ -n "$TARGET_PASSWORD" ]; then
        if ! command -v expect >/dev/null 2>&1; then
            rm -f "$payload"
            log_error "未找到 expect 命令，无法使用 -P 非交互密码模式，请先安装 expect 或改用交互式输入。"
            exit 1
        fi
        local expect_script
        expect_script="$(mktemp)"
        cat > "$expect_script" << EOF
set timeout 30
spawn sh -c "cat '$payload' | ssh -p $port -o StrictHostKeyChecking=accept-new $user@$host '$remote_cmd'"
expect {
    "*(yes/no*)?" { send "yes\r"; exp_continue }
    "*assword:" { send "$TARGET_PASSWORD\r"; exp_continue }
    eof
}
catch wait result
exit [lindex \$result 3]
EOF
        out="$(expect "$expect_script" 2>&1)" || rc=$?
        rm -f "$expect_script"
    else
        out="$(ssh -p "$port" -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new \
            "$user@$host" "$remote_cmd" < "$payload" 2>&1)" || rc=$?
    fi
    rm -f "$payload"

    WINDOWS_INSTALL_OUT="$out"
    case "$out" in
        *WIN_POWERSHELL_OK*)
            if [ "$rc" -eq 0 ]; then
                log_info "Windows OpenSSH 公钥已安装并修复 ACL。"
                log_debug "远端 PowerShell 输出:"
                [ "$DEBUG_MODE" = true ] && printf '%s\n' "$out" | sed 's/^/  /' >&2
                return 0
            fi
            log_error "Windows 公钥安装失败（PowerShell 已执行但报错）:"
            printf '%s\n' "$out" | tail -20 >&2
            return 1 ;;
        *"Permission denied"*|*"Authentication failed"*|*"Authentication error"*)
            log_error "SSH 认证失败，请确认用户名与密码（Windows 建议使用管理员账户）。"
            return 1 ;;
        *)
            log_debug "目标非 Windows OpenSSH 或 powershell 不可用，改用标准 ssh-copy-id 流程。"
            return 2 ;;
    esac
}

# 生成SSH密钥对
generate_ssh_key() {
    local key_type="$1"
    local key_path="$HOME/.ssh/id_$key_type"
    local pub_path="$HOME/.ssh/id_${key_type}.pub"

    # 创建.ssh目录（如果不存在）
    if [ ! -d "$HOME/.ssh" ]; then
        mkdir -p "$HOME/.ssh"
        chmod 700 "$HOME/.ssh"  # 确保.ssh目录权限正确
        log_debug ".ssh目录已创建"
    fi

    if [ ! -f "$pub_path" ]; then
        if [ -f "$key_path" ]; then
            # 私钥已存在但公钥缺失：从私钥派生公钥，避免覆盖现有身份
            log_info "检测到已有私钥 $key_path 但缺少公钥，正在从私钥派生公钥..."
            if ssh-keygen -y -f "$key_path" > "$pub_path" </dev/null 2>/dev/null && [ -s "$pub_path" ]; then
                chmod 644 "$pub_path" 2>/dev/null || true
                log_debug "已从现有私钥派生公钥: $pub_path"
            else
                rm -f "$pub_path"
                log_error "从现有私钥派生公钥失败（私钥可能带口令，需先解锁）: $key_path"
                exit 1
            fi
        else
            log_info "生成 $key_type 类型的SSH密钥对..."
            if ssh-keygen -t "$key_type" -N "" -f "$key_path" -C "ssh_setup@$(date +%Y%m%d)" </dev/null >/dev/null 2>&1; then
                log_debug "成功生成新的 $key_type 密钥对"
            else
                log_error "密钥生成失败（目标路径已存在或权限不足）: $key_path"
                exit 1
            fi
        fi
    else
        log_debug "使用现有的 $key_type 密钥: $pub_path"
    fi

    # 设置正确的权限
    chmod 600 "$key_path" 2>/dev/null || true
    chmod 644 "$pub_path" 2>/dev/null || true

    # 验证公钥文件是否存在
    if [ ! -f "$pub_path" ]; then
        log_error "公钥文件不存在: $pub_path"
        exit 1
    fi

    # 只输出公钥路径，确保没有其他信息混入
    printf '%s\n' "$pub_path"
}

# 交互式获取目标主机、用户名和端口
get_target_ip() {
    while true; do
        read -p "请输入目标主机的IP或主机名: " target_ip
        if [ -z "$target_ip" ]; then
            log_error "目标主机的IP或主机名不能为空。"
        elif ! validate_host "$target_ip"; then
            log_error "无效的主机格式: $target_ip"
        elif ! auto_detect_ssh_port "$target_ip"; then
            :
        else
            break
        fi
    done
}

get_target_user() {
    read -t 8 -p "请输入目标主机的用户名 (默认为$TARGET_USER): " target_user
    target_user="${target_user:-$TARGET_USER}"
}

get_target_port() {
    if [ "$PORT_AUTO_DETECTED" = true ]; then
        return 0
    fi

    while true; do
        read -t 8 -p "请输入目标主机的SSH端口（例如 2222）: " target_port
        if ! validate_port "$target_port"; then
            log_error "无效的端口号: ${target_port:-空}"
            continue
        fi
        if check_tcp_port "$target_ip" "$target_port"; then
            log_info "检测到 SSH 端口 $target_port 可用。"
            return 0
        fi
        log_error "$target_ip:$target_port 不可用，请重新输入。"
    done
}

get_key_type() {
    read -t 8 -p "请选择SSH密钥类型 (ed25519/rsa/ecdsa, 默认为$KEY_TYPE): " key_type_input
    key_type_input="${key_type_input:-$KEY_TYPE}"
    
    # 验证密钥类型是否支持
    case "$key_type_input" in
        "ed25519"|"rsa"|"ecdsa") 
            KEY_TYPE="$key_type_input"
            ;;
        *) 
            log_error "不支持的密钥类型: ${key_type_input}，使用默认值 $KEY_TYPE"
            KEY_TYPE="$KEY_TYPE"
            ;;
    esac
}

# 解析命令行参数
while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--host)
            if [ -n "$2" ]; then
                if ! validate_host "$2"; then
                    log_error "无效的主机格式: $2"
                    exit 1
                fi
                TARGET_IP="$2"
                INTERACTIVE=false
                shift 2
            else
                log_error "错误: -h 选项需要指定主机IP或主机名"
                usage
            fi
            ;;
        -u|--user)
            TARGET_USER="$2"
            USER_EXPLICIT=true
            shift 2
            ;;
        -p|--port)
            if validate_port "$2"; then
                TARGET_PORT="$2"
                PORT_EXPLICIT=true
                shift 2
            else
                log_error "无效的端口号: $2"
                exit 1
            fi
            ;;
        -t|--key-type)
            case "$2" in
                "ed25519"|"rsa"|"ecdsa")
                    KEY_TYPE="$2"
                    shift 2
                    ;;
                *)
                    log_error "不支持的密钥类型: $2 (支持: ed25519, rsa, ecdsa)"
                    exit 1
                    ;;
            esac
            ;;
        -P|--password)
            TARGET_PASSWORD="$2"
            shift 2
            ;;
        --no-connect)
            NO_CONNECT=true
            shift
            ;;
        --alias)
            if [ -n "${2:-}" ] && [[ "$2" =~ ^[A-Za-z0-9._-]+$ ]]; then
                SSH_ALIAS="$2"
                shift 2
            else
                log_error "错误: --alias 需要合法的 Host 别名（字母/数字/点/短横线/下划线）"
                usage
            fi
            ;;
        --show-pub|--show-public-key)
            SHOW_PUB=true
            shift
            ;;
        -d|--debug)
            DEBUG_MODE=true
            shift
            ;;
        -i|--interactive)
            INTERACTIVE=true
            shift
            ;;
        --help)
            usage
            ;;
        -*)
            log_error "未知选项: $1"
            usage
            ;;
        *)
            # 位置参数
            if [[ -z "$TARGET_IP" ]]; then
                if ! validate_host "$1"; then
                    log_error "无效的主机格式: $1"
                    exit 1
                fi
                TARGET_IP="$1"
                INTERACTIVE=false
            elif [ "$USER_EXPLICIT" = false ]; then
                TARGET_USER="$1"
                USER_EXPLICIT=true
            elif [ "$PORT_EXPLICIT" = false ]; then
                if validate_port "$1"; then
                    TARGET_PORT="$1"
                    PORT_EXPLICIT=true
                else
                    log_error "无效的端口号: $1"
                    exit 1
                fi
            else
                log_error "过多的参数: $1"
                usage
            fi
            shift
            ;;
    esac
done

# 如果没有提供目标IP且不在交互模式，则显示用法（--show-pub 模式除外）
if [ -z "$TARGET_IP" ] && [ "$INTERACTIVE" = false ] && [ "$SHOW_PUB" = false ]; then
    log_error "必须指定目标主机IP或主机名"
    usage
fi

# 根据参数决定是否使用交互式输入（--show-pub 模式不进入交互，直接用默认密钥类型）
if [ "$INTERACTIVE" = true ] && [ "$SHOW_PUB" = false ]; then
    log_info "交互式模式启动..."
    get_target_ip
    get_target_user
    get_target_port
    get_key_type
elif [ "$SHOW_PUB" = true ]; then
    # --show-pub 模式：只生成并输出公钥，无需目标主机
    target_ip="${TARGET_IP:-}"
    target_user="$TARGET_USER"
    target_port="$TARGET_PORT"
else
    # 使用命令行参数
    target_ip="$TARGET_IP"
    target_user="$TARGET_USER"
    target_port="$TARGET_PORT"
fi

# 执行基本验证（--show-pub 模式跳过主机/端口验证）
if [ "$SHOW_PUB" = false ]; then
    if ! validate_port "$target_port"; then
        log_error "无效的端口号: $target_port"
        exit 1
    fi

    if ! validate_host "$target_ip"; then
        log_error "无效的主机格式: $target_ip"
        exit 1
    fi

    # 未显式指定端口时，非交互模式也自动尝试 22 和 2222。
    if [ "$INTERACTIVE" = false ] && [ "$PORT_EXPLICIT" = false ]; then
        if ! auto_detect_ssh_port "$target_ip"; then
            exit 1
        fi
    fi

    if [ -z "$target_port" ]; then
        log_error "22 和 2222 端口均不可用；请使用 -p/--port 指定自定义 SSH 端口。"
        exit 1
    fi

    # 测试SSH连通性
    if ! test_ssh_connectivity "$target_ip" "$target_port"; then
        log_error "无法连接到 $target_ip:$target_port"
        exit 1
    fi
fi

# 检查目标主机是否在known_hosts中（--show-pub 模式跳过）
if [ "$SHOW_PUB" = false ]; then
if ! check_known_hosts "$target_ip" "$target_port"; then
    log_info "主机 $target_ip:$target_port 不在known_hosts中，连接时可能需要确认主机密钥"
else
    # 在 known_hosts 中但密钥已变更（重装系统等）：自动清理旧记录，避免 StrictHostKeyChecking 拒绝
    if host_key_changed "$target_ip" "$target_port"; then
        log_info "检测到 $target_ip:$target_port 的主机密钥已变更（可能重装过系统）"
        remove_stale_host_key "$target_ip" "$target_port"
        log_info "已准备重新接受新密钥，请继续。"
    fi
fi
fi

# 生成SSH密钥对
log_info "使用密钥类型: $KEY_TYPE"
pub_key_path=$(generate_ssh_key "$KEY_TYPE")

# 验证公钥文件是否存在
if [ ! -f "$pub_key_path" ]; then
    log_error "公钥文件不存在: $pub_key_path"
    exit 1
fi

log_debug "使用的公钥文件: $pub_key_path"

# --show-pub 模式：输出公钥内容供手动追加到目标服务器，不连接/不推送
if [ "$SHOW_PUB" = true ]; then
    echo ""
    echo " 本机 SSH 公钥（追加到目标服务器 ~/.ssh/authorized_keys）"
    cat "$pub_key_path"
    echo "公钥类型: $KEY_TYPE"
    echo "公钥文件: $pub_key_path"
    echo ""
    log_info "请将上面的公钥内容追加到目标服务器的 ~/.ssh/authorized_keys 后，即可免密登录。"
    log_info "追加命令（在目标服务器执行）: echo \"$(cat "$pub_key_path")\" >> ~/.ssh/authorized_keys"
    exit 0
fi

# 本地权限修复（防止 config 等文件权限过宽）
fix_local_ssh_permissions

# 尝试进行SSH公钥复制，使用指定端口
log_info "正在设置 $target_user@$target_ip:$target_port 的免密登录..."
setup_success=false
is_windows_target=false
WINDOWS_INSTALL_OUT=""

if ssh -p "$target_port" -o BatchMode=yes -o ConnectTimeout=8 "$target_user@$target_ip" echo OK >/dev/null 2>&1; then
    log_info "已可免密登录，跳过公钥推送。"
    setup_success=true
else
    # 交互式模式（未提供 -P）：只询问一次密码，后续系统检测与公钥推送全部复用，
    # 避免 "Windows 检测 ssh + ssh-copy-id" 两个环节各弹一次密码
    if [ -z "$TARGET_PASSWORD" ] && [ -t 0 ]; then
        log_info "需要 SSH 密码: $target_user@$target_ip:${target_port}（仅本次运行使用，直接回车可跳过，回退到逐个交互输入）"
        read -rs TARGET_PASSWORD
        echo
        pw_read_interactively=true
    fi

    # 先尝试 Windows PowerShell 通道：一次连接即可识别系统并安装公钥/修复 ACL，避免多次密码输入
    log_info "正在检测目标系统并推送公钥..."
    try_windows_pubkey "$target_ip" "$target_user" "$target_port" "$pub_key_path"
    win_rc=$?
    if [ "$win_rc" -eq 0 ]; then
        is_windows_target=true
        if ssh -p "$target_port" -o BatchMode=yes -o ConnectTimeout=8 "$target_user@$target_ip" echo OK >/dev/null 2>&1; then
            setup_success=true
        else
            log_error "Windows 公钥已写入但免密验证失败，请检查 C:\\ProgramData\\ssh\\sshd_config 与 sshd 日志。"
            if [ -n "${WINDOWS_INSTALL_OUT:-}" ]; then
                log_error "远端 PowerShell 安装输出（含 icacls）:"
                printf '%s\n' "$WINDOWS_INSTALL_OUT" | tail -30 >&2
            fi
        fi
    elif [ "$win_rc" -eq 2 ]; then
        # 非 Windows：回到标准 Linux/macOS ssh-copy-id 流程
        if [ -n "$TARGET_PASSWORD" ]; then
            log_info "使用提供的密码进行非交互式免密配置..."
            if command -v expect >/dev/null 2>&1; then
                # 生成一个临时的 expect 脚本避免转义问题
                expect_script=$(mktemp)
                cat > "$expect_script" << EOF
spawn ssh-copy-id -i $pub_key_path -p $target_port -o StrictHostKeyChecking=no $target_user@$target_ip
expect {
    "*(yes/no*)?" {
        send "yes\r"
        exp_continue
    }
    "*assword:" {
        send "$TARGET_PASSWORD\r"
        exp_continue
    }
    eof
}
catch wait result
exit [lindex \$result 3]
EOF
                expect "$expect_script"
                result=$?
                rm -f "$expect_script"

                if [ $result -eq 0 ]; then
                    setup_success=true
                else
                    log_error "无法设置免密登录 (expect 执行失败，可能是密码错误)。"
                fi
            else
                log_error "未找到 expect 命令，无法使用非交互式模式，请先安装 expect 或者移除 -P 参数。"
                exit 1
            fi
        else
            # 交互式复制 (accept-new: 首次连接自动接受新主机密钥, 已清理过旧记录时无需人工确认)
            if ssh-copy-id -i "$pub_key_path" -p "$target_port" -o StrictHostKeyChecking=accept-new "$target_user@$target_ip"; then
                setup_success=true
            else
                log_error "无法设置 $target_ip:$target_port 的免密登录。"
            fi
        fi
    fi
fi

# 清理交互式读取的密码，避免在后续自动连接等步骤中残留
if [ "${pw_read_interactively:-false}" = "true" ]; then
    unset TARGET_PASSWORD
fi

if [ "$setup_success" = true ]; then
    log_info "成功设置 $target_ip:$target_port 的免密登录。"

    # 修复目标机器 SSH 权限（symlink home / StrictModes / 路径遍历等问题；Windows 已在 PowerShell 脚本中处理 ACL）
    if [ "$is_windows_target" = false ]; then
        remote_os="$(ssh -p "$target_port" -o BatchMode=yes -o ConnectTimeout=8 "$target_user@$target_ip" \
            'cmd /c ver 2>nul || uname -s' 2>/dev/null || true)"
        if printf '%s' "$remote_os" | grep -qi 'Windows'; then
            log_debug "目标为 Windows OpenSSH，跳过 Linux 权限修复。"
        else
            fix_remote_ssh_permissions "$target_ip" "$target_user" "$target_port"
        fi
    fi

    # 添加主机到SSH配置文件（使用别名可区分同一 IP 上的 Windows 与 WSL2）
    ssh_host="${SSH_ALIAS:-$target_ip}"
    add_to_ssh_config "$ssh_host" "$target_user" "$target_port" "$target_ip"

    # 同一 IP 上有多个 SSH 服务时，提示裸 IP 的旧配置可能导致连错端口
    if [ -n "$SSH_ALIAS" ] && [ -f "$SSH_CONFIG_FILE" ]; then
        bare_port="$(awk -v target="$target_ip" '
            /^[[:space:]]*[Hh][Oo][Ss][Tt][[:space:]]/ {
                in_target = 0
                for (i = 2; i <= NF; i++) if ($i == target) in_target = 1
                next
            }
            in_target && tolower($1) == "port" { print $2; exit }
        ' "$SSH_CONFIG_FILE")"
        if [ -n "$bare_port" ] && [ "$bare_port" != "$target_port" ]; then
            log_warn "~/.ssh/config 中 Host $target_ip 的端口为 ${bare_port}，与本次 $target_port 不同。"
            log_warn "直接 ssh <用户>@$target_ip 会走 ${bare_port}；请使用别名 ssh ${ssh_host}，或调整该 Host 块。"
        fi
    fi

    # 输入为 IP 且免密连接有效时，自动用远端主机名配置 ~/.ssh/config
    setup_hostname_alias "$target_ip" "$target_user" "$target_port" "$ssh_host"

    # 如果不需要自动连接，则退出
    if [ "$NO_CONNECT" = true ]; then
        log_info "密钥设置完成，不自动连接（可用别名: ssh ${ssh_host}）。"
        exit 0
    fi

    # SSH连接到目标主机
    log_info "连接到 $target_user@$target_ip:$target_port..."
    ssh -p "$target_port" "$target_user@$target_ip"
else
    exit 1
fi
