# Java 环境管理脚本

> Java 开发和服务器环境的自动化安装和管理工具集合

## 开发服务器巡检

在仓库根目录执行。只读检测不初始化下载工具、不改配置、不启动服务，也不使用旧的安装记录。

```bash
bash java/java-env-setup.sh --check --dev-server
bash java/java-env-setup.sh --check --apps JDK,Maven,MySQL,Redis
bash java/java-env-setup.sh --server --check --install-parent "$HOME"
bash database/mysql/bin/install.sh --check "$HOME/mysql"
```

交互菜单和 `--check` 调用相同的组件检测入口。工具显示“无需常驻”，服务显示“已启动”“未启动”或“无法确认”。未检测到安装不等于主机上绝对不存在：自定义路径请加 `--install-parent`，其他用户或容器中的服务需另行确认。
只读检测只检查安装文件、进程或本机容器，除 Nacos 本机数据库外，不验证数据库登录、端口可用性或业务健康。主机进程检测不区分多实例。

Nacos 额外使用本机 MySQL 客户端，以现有应用账号只读核对安装包 SQL 中的表。登录失败、库不存在或缺表会显示“配置待修复”，不会覆盖安装；外部数据库默认不主动连接。Nacos 返回 4 代表配置异常；外部数据库或缺少本机客户端返回 3。入口会将两种情况汇总为巡检失败。MySQL 和 Redis 优先核对当前目录中二进制文件对应的进程。只有 Compose 文件且未发现本机容器，不算已安装。

已有 Nacos 可执行 `bash java/nacos/nacos.sh --repair-db -d "$HOME/nacos"` 校验。需要更换账号时通过受保护的进程环境同时传入 `MYSQL_USER`、`MYSQL_PASSWORD`。该模式不重装或启动服务；仅不存在的库或空库会初始化，非空库缺表时停止。修复前做好数据库备份，应用不要长期使用 root。Nacos 3.x 还需单独核实 7848、9848、9849 的实际监听范围，不能只看控制台地址。

退出码：0 表示所选组件都检测到安装（允许未启动），1 表示有缺失或无法确认安装，2 表示组件名称等参数有误。

确认范围后执行 `bash java/java-env-setup.sh --dev-server --jdk-version 21`。该组合只补缺，不重装已有组件，遇到残留目录提示手工核实。已有 Nacos 未启动时，先确认数据库账号和库表，再启动。不要用 `--server --auto` 代替，它会选择更多推荐组件。

在 Deepin 上只补装 Redis：`bash java/java-env-setup.sh --dev-server --apps Redis --auto`。通过 APT 下载并解包到用户目录，不需要 sudo。仅监听 127.0.0.1，配置保存在 `~/redis/conf/redis.conf`（600），不注册开机自启。重启后可用 `(cd "$HOME/redis" && ./bin/redis-server ./conf/redis.conf)` 启动。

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
- **推荐**：Maven、Arthas、Nacos、Sentinel、Seata、RocketMQ、Redis、MySQL、Prometheus、Grafana、SkyWalking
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
