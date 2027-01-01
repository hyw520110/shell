# os 目录

Linux 系统运维脚本集合，按功能分类管理。

## 日志与缓存统一入口

日志清理统一为 `disk/clean_logs.sh`，根目录及 `utils` 下的旧入口已迁移。旧 cron 不会自动修改，应核对后改为新路径：

```bash
bash os/disk/clean_logs.sh -d ~/logs -r 10 --dry-run
bash os/disk/clean_logs.sh -d ~/logs -r 10 --schedule --dry-run
```

缺失目录直接报错，不回退扫描 `/`；目标目录必须在运维仓库外。只处理过期 `.log/.log.gz`，跳过使用中的文件；实际清理需要 lsof 或 fuser。只有显式 `--schedule` 才登记每天 01:00 的任务，该操作先备份当前 crontab，且不立即清理；重复配置不重写。`--dry-run` 不改文件或 cron。旧位置参数目录仍可使用，但已有 cron 的脚本路径需要更新。

缓存操作统一为 `utils/cachemanager.sh`。手动清理先 sync；支持 `monitor memavailable [MB] [秒] [类型]`、`monitor zone [秒]`、`config [GB]` 和独立的 extra/min/swappiness 参数。GB 模式使用二进制换算，不隐式修改 swappiness；指定 kB 数值时使用 `--extra-kbytes/--min-kbytes`。`--dry-run` 可预览所有写操作；实际监控与内核修改仅支持 Linux/root。

Jenkins 清理使用 `disk/disk-clean.sh --jenkins`（菜单 23），需要同目录的 `jenkins-clean.py`、Python 3 和 Jenkins 管理员权限。通过 `JENKINS_AUTH_FILE` 指定权限 600 的 `user:token` 文件，或使用 `JENKINS_USER` 与 `JENKINS_API_TOKEN` 环境变量；认证信息不进入日志。

```bash
bash os/disk/disk-clean.sh --jenkins --jenkins-jobs my-job --dry-run
bash os/disk/disk-clean.sh --jenkins --jenkins-jobs my-job --jenkins-days 0 --jenkins-keep 2
```

必须明确指定任务全名；默认仅清理 7 天前且超出最近 2 条的构建，始终保留最近成功和永久保留记录。通过 Jenkins 原生 API 清理，跳过运行中、排队和工作区被占用的任务。`--jenkins-generated` 额外清理闲置 Jenkins 数据目录内的 Maven `target`；不删除源码、任务配置、凭据、外部工作区或部署目录。先预演再执行，历史记录及其制品删除后不可恢复。

Linux 启动器入口清理使用 `disk-clean.sh` 菜单 17（`--run 17`），需要 Python 3。只读预演列出具体候选；无法解析的文件提示后跳过。用户级重复/失效 `.desktop` 在确认后删除；系统级失效软链通过 `ensure_sudo` 提权，非交互模式不等待密码。

Linux Maven 清理使用菜单 18（`--run 18`），仅删除超过 `MAVEN_CLEAN_MIN_DAYS`（默认 60 天）的 `*.lastUpdated` 失败下载标记，保留所有版本的制品、POM、SNAPSHOT 和 `_remote.repositories`。可用 `MAVEN_REPO` 指定仓库；不依赖 Python，不根据简单 POM 扫描推断依赖是否仍被使用。先执行 `--run 18 --dry-run` 查看具体候选。

## 目录结构

```
os/
├── bin/              # 入口脚本和公共库
│   ├── setup.sh              # 主入口：整合安全加固 + 初始化
│   └── os_common.sh          # 公共函数库（版本检测、帮助、颜色等）
├── init/             # 系统初始化模块
│   ├── init_audit.sh         # 审计初始化
│   ├── init_kernel.sh        # 内核参数优化
│   ├── init_security.sh      # 安全初始化
│   ├── init_time.sh          # 时间同步配置
│   ├── init_user.sh          # 用户配置管理
│   └── init_yum.sh           # YUM 源配置
├── security/         # 安全相关
│   ├── chkrootkit.sh         # Rootkit 检测
│   ├── permission_manager.sh # 权限管理
│   ├── reset_password.sh     # 密码重置
│   └── centos7_auto_secure_audit.sh  # CentOS7 安全审计
├── monitor/          # 监控和性能
│   ├── cpu.sh                # CPU 信息查看
│   ├── ip.sh                 # 网络接口信息
│   ├── ping.sh               # 连通性测试
│   ├── listen_conn.sh        # 连接监听
│   ├── eatcpu.sh             # CPU 压测
│   ├── eatmemory.sh          # 内存压测
│   └── aliyunlog.sh          # 阿里云日志采集
├── network/          # 已整合到顶层 network/ 目录（SSH、hosts、VPN、唤醒等）
├── sshm              # SSH 连接管理器（交互式，原位于 network/ 下，现位于 os/ 根目录）
├── disk/             # 磁盘和文件管理
│   ├── disk-clean.sh         # 磁盘清理（交互/--auto/--safe/--all/--run/--dry-run/--quick/定时）
│   ├── clean_logs.sh         # 日志清理
│   ├── diskspeed.sh          # 磁盘测速
│   ├── delete_duplicates.sh  # 重复文件删除
│   ├── show_files.sh         # 文件展示
│   ├── rename_files.sh       # 批量重命名
│   └── setup_swap.sh         # Swap 配置
├── backup/           # 备份恢复
│   ├── backup_env_and_softs.sh  # 环境和软件备份
│   └── recovery.sh              # 恢复脚本
├── utils/            # 实用工具
│   ├── cachemanager.sh       # 缓存管理
│   ├── random-gen.sh         # 随机生成
│   ├── kernel-clean.sh       # 内核清理
│   ├── shengji.sh            # 系统升级
│   ├── use.sh                # 使用说明
│   ├── java-apps.sh          # Java 应用管理
│   ├── java-apps.conf        # Java 应用配置
│   ├── github.bat            # Windows GitHub 快捷批处理
│   ├── live-system(mv-linux).sh  # Live 系统迁移
│   └── ziti_install.sh       # Ziti 安装脚本
├── centos/           # CentOS 专用脚本
│   ├── centos-init.sh        # CentOS 初始化
│   └── centos-secure.sh      # CentOS 安全加固
├── envs              # 环境变量管理（公共脚本）
└── README.md         # 本文件
```

## 快速使用

### 系统初始化
```bash
# 一键初始化（安全加固 + 内核优化 + 时间同步 + 用户配置 + YUM）
bash bin/setup.sh

# 单独执行某个初始化模块
bash init/init_security.sh
bash init/init_kernel.sh
```

### SSH 管理

**在公司、在家都可以执行 `sshm dev1` 或 `sshm sky`。** 命令行先用现有账户和已信任的主机密钥免密核对公司地址及短主机名，连接超时设为 2 秒。内网不可达时改用对应的 `-remote` 别名，主机密钥仍按内网设备身份验证。主机名不符会停止。只有进入正式会话前才选路，断开不自动重登。

- `sshm dev1-remote`：强制走 VPN，不探测内网。需保持组网客户端在线。
- `SSHM_NO_AUTO_ROUTE=1 sshm dev1`：直接使用原内网配置，不自动切换。
- 不修改 SSH 配置，不影响普通 `ssh`、文件传输、其他别名和 IP 简写。


`sshm` 支持两台开发主机。命令行复用已有 SSH 配置；桌面连接共享已登录的 X11 会话，不创建第二套桌面。切换系统或注销后，原桌面会话不可用。

```bash
sshm sky
sshm dev1
# 图形入口：短别名自动选择公司内网或 VPN；-remote 固定 VPN。
# 图形入口与命令行入口分别探测，不改动系统 SSH 别名。
sshm --gui-check sky
sshm --gui-check dev1-remote  # 跨网时依次检查组网、SSH、桌面和两次 RFB 问候
sshm --gui sky-remote
sshm --gui sky
sshm --gui dev1
```

获公司批准后，在本机交互式终端依次执行 `sshm --vpn-setup sky` 和 `sshm --vpn-setup dev1`，按提示分别在终端授权 sudo、在浏览器授权设备。不要把授权链接、终端密码发到聊天中。命令会核对两端脚本摘要，只运行远端临时私有副本，保留 OpenSSH。VPN 地址确认后再绑定独立的 `-remote` 别名，不能复用原系统的设备地址。

```bash
# 交互式 SSH 连接管理器（位于 os/ 根目录；菜单键：↑↓/jk 移动 · hl/PgUp/PgDn 跳首尾
# · Enter 连接（可直接输入编号，按 / 后输入名称）· e 编辑 · a 添加 · q/ESC 退出
# · e 在菜单底部编辑地址、用户名和端口。直接输入替换当前值，退格逐字修改，Ctrl+U 清空输入。
#   ↑/↓ 切换字段，回车进入下一项，在端口处回车保存。Esc 放弃全部修改。共享别名的 Host 块不支持单独修改。
# · d 显示待删除的主机名，回车确认；Esc 或 ↑/↓ 只取消，选中行不变。命令行 sshm -d 仍用 [y/N] 确认。
# · a 在菜单内依次填写别名、地址、用户和端口，端口处回车保存，Esc 取消。默认使用当前用户名和 22 端口。
#   菜单只保存本地配置。如需指定密钥或复制公钥，请用 sshm -a 的完整向导。
#   删除成功后菜单原地更新，不重新探测主机。删完最后一条仍可按 a 添加或按 q 退出。
#   光标跟随选中项滚动；名称以 d/e/a 等快捷键开头时，先按 / 再输入，如 /dev1。
./sshm

# 终端显示错乱/乱码时（部分 VNC、远程或特殊配置终端不支持转义序列）：
SSHM_NO_TUI=1 ./sshm        # 退回「编号/名称输入」流程，任何终端都可用
SSHM_ALT_SCREEN=1 ./sshm    # 全屏备用屏幕模式（vim/htop 式，现代终端推荐）

# 列出所有服务器
./sshm -l

# 添加新服务器
./sshm -a

# 导入 INI 服务器配置（默认 ~/.ssh/servers.ini）
./sshm --import-ini
./sshm --import-ini /path/to/servers.ini

# 修复 SSH 文件权限
./sshm -R

# 删除单个服务器（交互确认）
./sshm -d 192.168.1.33

# 批量清理不可达 Host（交互列表默认并行探测，不可达主机整行红色标识）
./sshm clean --dry-run          # 预览：哪些不可达（默认仅直连 IP）
./sshm clean --all --dry-run   # 预览：含别名 Host
./sshm clean --all --yes       # 一次确认批量删除全部不可达
SSHM_NO_REACH=1 ./sshm         # 跳过可达性探测，加快列表显示

# 直连 IP；会自动探测 22/8022/2222 端口（含 Termux 8022）
./sshm sky@192.168.0.105

# IP 后两段简写，默认展开为 192.168.0.105
./sshm sky@0.105
SSHM_IP_PREFIX=192.168 ./sshm 0.105

# 内网 IP 直连：已信任主机密钥且能免密执行 hostname 时，自动登记并验证短主机名。
# 例如对端返回 dev1，之后可执行 sshm dev1、sshm test dev1 或 ssh dev1 hostname。
SSHM_AUTO_ALIAS=0 ./sshm sky@192.168.0.105  # 关闭本次自动登记

# 手机/设备重启后 IP 变化时，扫描局域网可达 SSH 端口
./sshm scan 8022
./sshm scan 8022 192.168.0.0/24
```

SSH 管理使用 `sshm`。交互列表支持输入编号或 Host 名称，直接执行 `sshm NAME` 按名称连接。直连 IPv4 会自动探测 `22/8022/2222`（可用 `SSHM_PROBE_PORTS` 覆盖）；若 `~/.ssh/config` 已为该 IP 配置了 `User`/`Port` 会优先复用。`scan` 用于设备（如 Termux 手机上）重启后 IP 变化的场景，可按端口/网段扫描并选择连接；用户名需明确指定（Termux 可用 `whoami` 查看）。INI 导入需要 Python 3，仅导入主机、用户、端口和密钥路径；同名 Host（忽略大小写）跳过，重复导入不重复写入。新增条目放在已有 Host/Match 块前、全局选项后，避免排在通配 Host 之后而丢失优先级。导入前自动备份 SSH config，原 INI 保留，密码字段不会导入或输出。`.pub` 路径仅在对应私钥存在时转换为私钥路径。Include 文件中的同名 Host 需自行核对。

### 网络脚本

```bash
# 网络工具位于顶层 network/ 目录
bash ../network/ssh_key_setup.sh       # 配置 SSH 免密登录
bash ../network/ssh-exec-remote.sh     # 远程命令执行
bash ../network/update-hosts.sh        # hosts 文件更新
bash ../network/vpn.sh                 # openconnect VPN 连接
bash ../network/wol.sh                 # 网络唤醒
```

### 环境变量
```bash
# 加载环境变量
source envs
```

## 脚本规范

- 所有脚本使用 `bash` 执行
- 公共函数在 `bin/os_common.sh` 中定义
- 颜色输出、帮助信息、版本检测等遵循统一规范
