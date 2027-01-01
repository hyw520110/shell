# Java 环境管理脚本

> Java 开发和服务器环境的自动化安装和管理工具集合

## 开发机和开发服务器

分开安装，避免开发机重复部署公共服务。开发机运行检查时从项目根目录调用；同时存在两种构建文件时优先 Maven。服务器的 Seata、构建工具等仍可通过 `--apps` 点选，改变默认组合不会卸载旧软件。

```bash
bash java/java-env-setup.sh --dev --check
bash java/java-env-setup.sh --dev-server --status
bash java/java-env-setup.sh --remote tailscale --status
bash java/java-env-setup.sh --frontend --containers --check
bash java/java-env-setup.sh --maintenance --check
bash java/java-env-setup.sh --verify --apps MySQL,Redis,Nacos
# 在开发机检查指定的已授权服务器，不使用本机服务状态代替远程检查
bash java/java-env-setup.sh --verify --host dev1 --apps MySQL,Redis,Nacos
```

- `--remote tailscale` 检查客户端，配合 `--status` 进一步检查 SSH 和 VPN 自启、联网、当前用户的 X11 桌面共享条件。SSH 别名未必可被 MySQL 等客户端解析；远端验证应填可解析的主机名或地址。
- `--verify` 执行只读查询和健康请求。可用 VERIFY_MYSQL_CNF 指向本人拥有、权限为 600 的现有客户端配置，Redis 用受保护的 REDISCLI_AUTH 环境变量。不要在命令行写口令。发送远程认证信息前核对主机和传输安全，并显式指定与 --host 相同的 VERIFY_TRUSTED_HOST；优先使用本机 SSH 隧道。
- `--maintenance` 检查时间、磁盘、日志轮转、防火墙、备份与恢复验证记录（BACKUP_FILE、RESTORE_RECORD）。只确认记录是否存在，不替代实际恢复演练。
- 单独使用 `--install-extras` 才会安装所选附加组件。例如 `bash java/java-env-setup.sh --frontend --install-extras` 要求 NODE_VERSION 为项目指定的三段版本，JS_PM 可选 npm、pnpm。Docker 仅在显式选择容器时安装，先确认系统和现有引擎；VPN 不自动授权。远端初次安装参见 [Tailscale](../network/tailscale/README.md)。

## 开发服务器巡检

在仓库根目录执行。只读检测不初始化下载工具、不改配置、不启动服务，也不使用旧的安装记录。

```bash
bash java/java-env-setup.sh --check --dev-server
bash java/java-env-setup.sh --status --apps MySQL,Redis,Nacos
bash java/java-env-setup.sh --check --status --dev-server
bash java/java-env-setup.sh --check --apps JDK,Maven,MySQL,Redis
bash java/java-env-setup.sh --server --check --install-parent "$HOME"
bash database/mysql/bin/install.sh --check "$HOME/mysql"
```

交互菜单和 `--check` 调用相同的组件检测入口。工具显示“无需常驻”，服务显示“已启动”“未启动”或“无法确认”。未检测到安装不等于主机上绝对不存在：自定义路径请加 `--install-parent`，其他用户或容器中的服务需另行确认。
只读检测只检查安装文件、进程或本机容器，除 Nacos 本机数据库外，不验证数据库登录、端口可用性或业务健康。主机进程检测不区分多实例。

Nacos 额外使用本机 MySQL 客户端，以现有应用账号只读核对安装包 SQL 中的表。登录失败、库不存在或缺表会显示“配置待修复”，不会覆盖安装；外部数据库默认不主动连接。Nacos 返回 4 代表配置异常；外部数据库或缺少本机客户端返回 3。入口会将两种情况汇总为巡检失败。MySQL 和 Redis 优先核对当前目录中二进制文件对应的进程。只有 Compose 文件且未发现本机容器，不算已安装。

已有 Nacos 可执行 `bash java/nacos/nacos.sh --repair-db -d "$HOME/nacos"` 校验。需要更换账号时通过受保护的进程环境同时传入 `MYSQL_USER`、`MYSQL_PASSWORD`。该模式不重装或启动服务；仅不存在的库或空库会初始化，非空库缺表时停止。修复前做好数据库备份，应用不要长期使用 root。Nacos 3.x 还需单独核实 7848、9848、9849 的实际监听范围，不能只看控制台地址。

退出码：0 表示所选组件都检测到安装（允许未启动），1 表示有缺失或无法确认安装，2 表示组件名称等参数有误。

`--status` 可单独使用，也可与 `--check` 联用，顺序不限。两种用法均为只读，服务未启动、部分启动或状态不明时返回失败。旧参数 `--require-running` 仍兼容。进程存在不代表其他电脑可以连接，需另外从开发网段验证。

### 保留配置重装 Nacos

仅适用于用户目录下已停止、数据库检查通过的实例。先备份数据库，使用来源可信、与当前服务端 JAR 内容一致的本机安装包。

```bash
bash java/java-env-setup.sh --apps Nacos --reinstall --package "$HOME/Downloads/nacos-server-3.0.2.tar.gz" --dry-run
```

预演通过后将 `--dry-run` 换成 `--auto`。脚本移走原目录、确认检测为缺失，再恢复配置与数据并复查，不自动启动。若恢复失败且目标路径仍为空，脚本尝试还原原目录；若路径已被占用，按提示核对备份，不要直接覆盖。备份含凭据，验收前请妥善保管。

### 弱口令巡检和改密

巡检和改密共用口令规则。默认读取 `~/.local/share/java-env/weak-passwords.txt`，可用 `JAVA_WEAK_PWD_FILE` 指定其他文件，每行一项，不区分大小写。词典缺失、不可读或为空时仅检查结构并提示，不自动下载。没有命中不等于密码安全。

可选下载 SecLists 的常用口令词典到用户目录（不要提交到仓库）。请仅在本机离线匹配，不上传待查密码。先下载到临时文件，成功后再替换：

```bash
(
  set -eu
  umask 077
  dir="$HOME/.local/share/java-env"
  mkdir -p "$dir"
  tmp=$(mktemp "$dir/wordlist.XXXXXXXX")
  trap 'rm -f "$tmp"' EXIT
  curl -q -fsSL --proto '=https' --retry 2 --max-time 60 -o "$tmp" \
    'https://raw.githubusercontent.com/danielmiessler/SecLists/master/Passwords/Common-Credentials/10k-most-common.txt'
  [[ $(wc -l < "$tmp") -ge 9000 ]] && ! grep -qi '<html' "$tmp" || exit 1
  mv "$tmp" "$dir/weak-passwords.txt"
)
```

```bash
bash java/java-env-setup.sh --dev-server --check
bash java/java-env-setup.sh --apps Redis --reset-pwd --dry-run
bash java/java-env-setup.sh --apps Nacos --reset-pwd - --dry-run
```

不传模板随机生成 8 位；完整输入满 6 位须通过规则，短输入向右补齐。首尾的 `*` 表示随机补位，每个至少一位，默认补至 8 位。推荐用 `-` 隐藏输入，避免把密码写入命令历史。仅支持本机单实例 Redis 默认用户或 Nacos 专用的本机 MySQL 账号，不重置数据库管理员或 Nacos 控制台密码。实际改密前确认没有其他客户端共用，非交互时需显式 `--yes`。改密后按提示核实业务并安全清理受保护的配置备份。

### 允许开发网段访问 Nacos

先在本机完成管理员初始化，确认开发网段防火墙规则已生效，再停止实例。将 `addr` 设为服务器开发网卡的 IPv4 地址，不能填客户端地址。

```bash
bash java/nacos/nacos.sh --bind-dev "$HOME/nacos" "$addr" --dry-run
```

确认后去掉 `--dry-run` 写入配置，随后单独启动并检查。开发网段可访问控制台、HTTP 和客户端 RPC 端口；单机部署的内部通信端口不对外开放。

开发服务器执行 `bash java/java-env-setup.sh --dev-server --auto`，默认检查 JDK、Arthas、MySQL、Redis、Nacos、Jenkins。已安装实例不重装，服务缺失时注册，已启用且运行的服务不重启。Nacos 先检查数据库，不自动修表。非空残留目录需人工核实。不要用 `--server --auto` 代替，它会安装更多推荐组件。

Linux 用户目录安装使用 systemd 用户服务，`systemctl --user is-enabled mysql redis nacos jenkins` 检查自启。用 `loginctl show-user "$USER" -p Linger` 确认是否支持无人登录启动。Jenkins 主机模式默认监听本机 8081，避开 Nacos 控制台 8080；首次安装可指定 `JENKINS_HTTP_PORT`。从开发机通过 SSH 端口转发访问，不要公开初始化页面。使用 `--dev-server --status` 检查运行状态，`--verify --apps Jenkins,Nacos` 验证登录页和健康接口。

只补装 Redis：`bash java/java-env-setup.sh --dev-server --apps Redis --auto`。通过 APT 下载并解包到用户目录，不需要 sudo。仅监听 127.0.0.1，配置保存在 `~/redis/conf/redis.conf`（600）。环境脚本会调用 Redis 安装脚本补齐自启。

## 📋 目录说明

| 目录/文件 | 说明 | 状态 |
|----------|------|------|
| `java-env-setup.sh` | Java环境一键安装配置脚本 | ✅ |
| `jdk/` | JDK 安装和管理工具 | ✅ |
| `arthas/` | Arthas Java 诊断工具 | ✅ |
| `build-tools/` | Java 构建工具集合 | ✅ |
| `java-app/` | Java 应用生命周期管理脚本 | ✅ |

## 🚀 快速开始

开发和服务器安装均会先准备 envs、adl、ip.sh。优先复用 PATH 中的 adl；缺失时仅在仓库内查找唯一可执行的 adl，并配置用户命令链接。工具移动后重跑可修复失效链接。缺少 aria2c 时尝试 adl --install。安装子脚本继承 PATH，无需重新登录。卸载不初始化下载依赖。

验证：新终端执行 `command -v envs adl ip.sh aria2c` 和 `adl --help`。

### 一键安装 Java 开发环境

```bash
cd java
./java-env-setup.sh --dev
```

### 一键安装 Java 服务器环境

```bash
cd java
./java-env-setup.sh --server
```

### 自动安装推荐软件

```bash
./java-env-setup.sh --auto
```

## 📜 脚本列表

### 主脚本

| 脚本文件 | 说明 | 版本检测 | 帮助函数 |
|---------|------|---------|---------|
| `java-env-setup.sh` | Java环境一键安装配置脚本 | ✅ | ✅ |

### JDK 安装

| 脚本文件 | 说明 | 版本检测 | 帮助函数 |
|---------|------|---------|---------|
| `jdk/jdk.sh` | JDK安装/更新/检测/卸载脚本 | ✅ | ✅ |
| `jdk/import_cert.sh` | SSL证书导入工具 | ❌ | ❌ |

### 诊断工具

| 脚本文件 | 说明 | 版本检测 | 帮助函数 |
|---------|------|---------|---------|
| `arthas/arthas.sh` | Arthas安装/启动配置脚本（安装后可用 `as.sh`/`as` 启动） | ✅ | ✅ |

### 构建工具

#### Maven

| 脚本文件 | 说明 | 版本检测 | 帮助函数 |
|---------|------|---------|---------|
| `build-tools/maven/maven.sh` | Maven安装脚本 | ✅ | ✅ |
| `build-tools/maven/clean-maven.sh` | Maven清理脚本 | ❌ | ❌ |
| `build-tools/maven/deploy-maven.bat` | Maven部署脚本（Windows） | ❌ | ❌ |

#### Gradle

| 脚本文件 | 说明 | 版本检测 | 帮助函数 |
|---------|------|---------|---------|
| `build-tools/gradle/gradle.sh` | Gradle安装脚本 | ✅ | ✅ |

#### Maven Daemon

| 脚本文件 | 说明 | 版本检测 | 帮助函数 |
|---------|------|---------|---------|
| `build-tools/mvnd/mvnd.sh` | mvnd安装脚本 | ✅ | ✅ |

`build-tools/mvnd/mvnd.sh` 同时支持安装管理与构建透传：已安装 mvnd 时可执行 `bash java/build-tools/mvnd/mvnd.sh run clean package`，常见构建目标也可直接写 `bash java/build-tools/mvnd/mvnd.sh clean package`。以 `-D`、`-pl` 等参数开头时使用 `run` 或 `--`，避免与安装器选项冲突；参数逐个透传，不加载 shell rc。找不到 mvnd 时提示先安装，不静默修改环境。

### 应用管理

| 脚本文件 | 说明 | 版本检测 | 帮助函数 |
|---------|------|---------|---------|
| `java-app/deploy.sh` | 应用部署脚本（支持增量部署、备份、回滚） | ❌ | ✅ |
| `java-app/package.sh` | Maven构建脚本（支持依赖分析） | ❌ | ✅ |
| `java-app/start.sh` | 应用启动脚本（支持监控和端口检测） | ❌ | ✅ |
| `java-app/status.sh` | 应用状态检查和批量管理 | ❌ | ✅ |
| `java-app/stop.sh` | 应用停止脚本（支持优雅停止和强制停止） | ❌ | ✅ |

## 🔧 详细说明

### java-env-setup.sh - Java环境一键安装

**功能**：根据用户选择的环境类型（开发环境/服务器环境），推荐并自动安装所需的软件

**用法**：
```bash
./java-env-setup.sh [选项]

选项:
    --dev          安装Java开发环境（推荐JDK、Git、Maven、Gradle、Arthas、IDE等）
    --server       安装Java服务器环境（推荐JDK、Maven、Arthas、中间件、数据库等）
    --auto         自动安装推荐软件（跳过选择确认）
    -h, --help     显示帮助信息
```

**开发环境推荐软件**：
- **必需**：JDK、Git
- **推荐**：Maven、Gradle、Arthas
- **可选**：mvnd、IntelliJ IDEA、Eclipse、VS Code

**服务器环境推荐软件**：
- **必需**：JDK
- **推荐**：Maven、Arthas、Nacos、Sentinel、Seata、RocketMQ、Redis、MySQL、Prometheus、Grafana、Jenkins、SkyWalking
- **可选**：ZooKeeper

### JDK 安装

**安装JDK**：
```bash
./jdk/jdk.sh
```

**指定版本安装**：
```bash
./jdk/jdk.sh -v 17
```

**检测已装版本与最新构建差距**：
```bash
./jdk/jdk.sh check
```

**更新到最新构建**（成功后自动清理旧构建）：
```bash
./jdk/jdk.sh update
./jdk/jdk.sh update -v 21   # 仅更新指定主版本
```

**卸载JDK**：
```bash
./jdk/jdk.sh uninstall          # 卸载安装目录下所有已安装版本
./jdk/jdk.sh uninstall -v 17     # 仅卸载指定主版本
```

**查看版本**：
```bash
./jdk/jdk.sh check
java -version
```

### Arthas 诊断工具

**安装Arthas**：
```bash
./arthas/arthas.sh
```

**查看版本**：
```bash
./arthas/arthas.sh --version
```

**启动Arthas**（安装完成后）：
```bash
as [pid]
# 或直接运行安装目录下生成的启动脚本
~/arthas/as.sh [pid]
```

### 构建工具

#### Maven
```bash
./build-tools/maven/maven.sh
./build-tools/maven/maven.sh --version
./build-tools/maven/maven.sh --mirror tencent
./build-tools/maven/maven.sh --repo ~/maven-repo
```

#### Gradle
```bash
./build-tools/gradle/gradle.sh
./build-tools/gradle/gradle.sh --version
```

#### Maven Daemon（mvnd）
```bash
./build-tools/mvnd/mvnd.sh
./build-tools/mvnd/mvnd.sh --version 1.0-m4
```

### Java 应用管理

**部署应用**：

本仓库保存从实际项目同步的运维副本，具体能力、配套关系和同步规则见 [应用运维说明](java-app/README.md)。

```bash
bash java-app/deploy.sh --project-dir /path/to/project --services user-service,order-service
```

**构建应用**：
```bash
cd java-app
./package.sh --module user-service
```

**启动应用**：
```bash
cd java-app
./start.sh -j "-Xms512m -Xmx1024m"
```

**查看状态**：
```bash
cd java-app
./status.sh --sort-by status --filter running
```

**停止应用**：
```bash
cd java-app
./stop.sh --force
```

## ⚙️ 配置说明

### 环境变量

脚本支持以下环境变量：

| 变量名 | 说明 | 默认值 |
|--------|------|--------|
| `JAVA_HOME` | Java安装目录 | 自动检测 |
| `MAVEN_OPTS` | Maven JVM选项 | `-Xmx2048m` |
| `GRADLE_OPTS` | Gradle JVM选项 | `-Xmx2048m` |

### 配置文件

| 配置文件 | 说明 |
|---------|------|
| `~/.m2/settings.xml` | Maven配置文件 |
| `~/.gradle/gradle.properties` | Gradle配置文件 |
| `~/.arthas/` | Arthas配置目录 |

## 📊 Java开发环境分析

| 类别 | 工具 | 状态 | 脚本路径 |
|------|------|------|----------|
| **运行环境** | JDK | ✅ | jdk/jdk.sh |
| | JRE | ✅ (JDK包含) | - |
| | GraalVM | ❌ | - |
| **构建工具** | Maven | ✅ | build-tools/maven/maven.sh |
| | Gradle | ✅ | build-tools/gradle/gradle.sh |
| | mvnd | ✅ | build-tools/mvnd/mvnd.sh |
| | Ant | ❌ | - |
| **应用服务器** | Tomcat | ❌ | - |
| | Jetty | ❌ | - |
| | WildFly | ❌ | - |
| **代码质量** | Checkstyle | ❌ | - |
| | PMD | ❌ | - |
| | SpotBugs | ❌ | - |
| | SonarQube Scanner | ⚠️ | - |
| **诊断工具** | Arthas | ✅ | arthas/arthas.sh |
| | VisualVM | ❌ | - |
| | JProfiler | ❌ | - |
| **测试框架** | JUnit | ❌ | - |
| | TestNG | ❌ | - |
| | Mockito | ❌ | - |
| | Cucumber | ❌ | - |
| **性能测试** | JMeter | ⚠️ | - |
| | Gatling | ❌ | - |
| | Locust | ✅ | ../locust/ (支持Java测试) |
| **框架脚手架** | Spring Boot | ⚠️ | java-app/ (只有部署脚本) |
| | Spring Initializr | ❌ | - |
| | Maven Archetype | ❌ | - |
| **容器化** | Docker | ⚠️ | ../docker/ (通用，非Java专用) |
| | Docker Compose | ⚠️ | ../docker/ (通用，非Java专用) |
| | Kubernetes | ⚠️ | ../docker/ (通用，非Java专用) |
| **配置管理** | Nacos | ⚠️ | - |
| | Consul | ❌ | - |
| | ZooKeeper | ⚠️ | - |
| **服务注册** | Eureka | ❌ | - |
| | Consul | ❌ | - |
| **分布式追踪** | SkyWalking | ✅ | ../apm/skywalking/bin/install.sh |
| | Zipkin | ❌ | - |
| | Jaeger | ❌ | - |
| **日志系统** | ELK Stack | ❌ | - |
| | Logback | ❌ | - |
| | Log4j2 | ❌ | - |
| **消息中间件** | RocketMQ | ✅ | ../mq/rocketmq/bin/install.sh |
| | Kafka | ⚠️ | ../mq/kafka/ |
| | RabbitMQ | ⚠️ | ../mq/activemq/ |
| **API文档** | Swagger/OpenAPI | ❌ | - |
| | Javadoc | ❌ | - |
| **缓存** | Redis | ✅ | ../database/redis/bin/install.sh |
| | Caffeine | ❌ | - |
| | Ehcache | ❌ | - |
| **连接池** | HikariCP | ❌ | - |
| | Druid | ⚠️ | ../druid/druid_encrypt_pwd.sh |
| **数据库** | MySQL | ✅ | ../database/mysql/bin/install.sh |
| | PostgreSQL | ⚠️ | ../database/postgresql/ |
| | MongoDB | ⚠️ | ../database/mongodb/ |
| | Redis | ✅ | ../database/redis/bin/install.sh |
| **CI/CD** | Jenkins | ⚠️ | ../cicd/jenkins/ |
| | GitLab CI | ⚠️ | - |
| **IDE** | IntelliJ IDEA | ✅ | ../ide/intellij-idea.sh |
| | Eclipse | ✅ | ../ide/eclipse.sh |
| | VS Code | ✅ | ../ide/vscode.sh |
| | NetBeans | ❌ | - |

## ❓ 常见问题

### Q: 如何切换多个JDK版本？

**A**: 脚本默认安装到 `/opt/java/` 目录，可以通过以下方式切换：

```bash
# 临时切换
export JAVA_HOME=/opt/java/jdk-17
export PATH=$JAVA_HOME/bin:$PATH

# 永久切换（添加到 ~/.bashrc 或 ~/.zshrc）
echo 'export JAVA_HOME=/opt/java/jdk-17' >> ~/.bashrc
echo 'export PATH=$JAVA_HOME/bin:$PATH' >> ~/.bashrc
```

### Q: 如何优化Maven构建速度？

**A**: 推荐使用 mvnd（Maven Daemon）：

```bash
# 安装 mvnd
./build-tools/mvnd/mvnd.sh

# 使用 mvnd 构建
mvnd clean package
```

### Q: 如何配置Maven镜像源？

**A**: 脚本会自动配置阿里云镜像源，如需自定义：

```bash
# 支持 aliyun、tencent、huawei、official
./build-tools/maven/maven.sh --mirror huawei
./build-tools/maven/maven.sh --mirror official
```

### Q: 如何使用Arthas诊断线上问题？

**A**: Arthas 提供了强大的诊断功能：

```bash
# 安装/配置 Arthas（首次）
./arthas/arthas.sh

# 启动 Arthas（安装后）
as [pid]
# 或
~/arthas/as.sh [pid]

# 查看Java进程（用于选择 PID）
jps -l
```

常用命令：`dashboard`、`thread`、`jvm`、`sc`、`sm`、`watch`、`trace`、`stack`。

### Q: 如何配置SkyWalking Agent？

**A**: java-app/start.sh 脚本会自动检测并配置SkyWalking Agent：

```bash
# 脚本会自动：
# 1. 检测SkyWalking安装路径
# 2. 复制Agent配置到应用目录
# 3. 配置服务名称和后端地址
# 4. 添加JVM参数启动应用
```

### Q: 如何回滚应用部署？

**A**: deploy.sh 脚本支持自动回滚：

```bash
# 使用回滚参数部署
./deploy.sh --rollback

# 或者手动选择备份版本
./deploy.sh --services user-service --backup-dir /path/to/backups
```

## 🔗 相关链接

- [Java 官方网站](https://www.java.com/)
- [Maven 官方网站](https://maven.apache.org/)
- [Gradle 官方网站](https://gradle.org/)
- [Arthas 官方文档](https://arthas.aliyun.com/)
- [SkyWalking 官方网站](https://skywalking.apache.org/)

## 📝 注意事项

1. **权限要求**：大部分安装脚本需要 root 权限，请使用 `sudo` 执行
2. **网络要求**：在线安装需要稳定的网络连接
3. **版本兼容性**：请确保安装的JDK版本与应用要求兼容
4. **备份重要**：在卸载或升级前请备份重要配置
5. **测试环境**：建议先在测试环境验证后再用于生产环境

## 🚧 TODO

- [ ] 添加 Tomcat 安装脚本
- [ ] 添加 Jetty 安装脚本
- [ ] 添加代码质量工具（Checkstyle、PMD、SpotBugs）
- [ ] 完善 IDE 集成脚本
- [ ] 添加性能测试工具（JMeter、Gatling）
- [ ] 添加 Spring Boot 项目脚手架
- [ ] 添加 Dockerfile 模板
- [ ] 添加日志系统配置模板

## 🤝 贡献

欢迎提交 Issue 和 Pull Request！

## 📄 许可证

本仓库采用 MIT 许可证，详见根目录 LICENSE 文件。
