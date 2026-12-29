# Java 应用脚本副本备份

本目录是应用服务脚本的副本备份。项目是功能演进来源；更新时先逐项比较项目脚本、Java 配套脚本和 Jenkins 编排，整合功能与修复，再同步独立可用的完整配套到项目验证，最后保持本目录副本一致。不按文件名、目录名或修改时间判断功能重复，也不把运维仓库当作唯一上游。

`package.sh` 保留实际项目中的 Maven/mvnd 构建、公共模块安装、本地运行模式和进度日志能力。`deploy.sh` 统一委托它构建，负责分发、发布、健康检查和回滚。运行时由 `start.sh`、`stop.sh`、`status.sh` 及 SkyWalking 辅助脚本组成。项目文件保持独立，不依赖本运维仓库的绝对路径或软链接，也不在运行时自动同步。

## 构建与打包

CI 使用 `--list-modules --format=tsv` 时，stdout 只输出四列模块数据；INFO、WARN、DEBUG 和 ERROR 诊断统一写入 stderr。调用方应检查退出码并严格校验清单，不从日志中筛选模块行。

构建入口只随项目分发 `package.sh`，纯 Bash 实现，无 Python 依赖。自动检测构建系统：项目根存在 `build.gradle` / `settings.gradle` / `gradlew` 走 Gradle（`bootJar` 产出可执行 jar，`-x test` 对应跳过测试，`--max-workers` 对应并行），否则走 Maven。Gradle 项目的 `-m` 映射到子项目任务 `:path:bootJar`，Maven 专属参数（`--builder`、`--settings`、profile）不适用并明确报错。服务顺序由 Bash 静态排序：排除 `dependencyManagement`、插件依赖与 `test`/`provided` scope，识别 `${service}-api` 和同坐标服务 jar，依赖传递展开交给 Maven `-am` 处理；依赖环会明确报错中止。`--package-format` 通过解析根 POM 的 profile 声明激活，未声明时告警并回退默认格式。

公共 POM 和公共库保留 Maven `install`；部署应用模块可在 POM 设置 `maven.install.skip=true`，分发归档的 Assembly 设置 `attach=false`，避免把应用包和大型 ZIP/tar.gz 重复安装进本地仓库。

构建与部署配套包含 `package.sh`、`deploy.sh`、`start.sh`、`stop.sh`、`status.sh`、`skywalking-agent.sh`。普通 Java 服务项目建议整套放在项目根目录；已有专用启停入口的项目保留业务入口，将通用运行配套放在 `scripts/java-app/`，避免同名覆盖。蓝绿编排仅保留在运维仓库。打包后采用 `bin/`、`lib/`、`conf/` 布局；`conf/` 支持 properties、yml、yaml，已有 `config/` 运行目录仍可读取。

所有项目路径从入口位置或显式参数解析；部署目录、服务根目录、工具、SSH 用户和后端地址由参数、环境变量或 SSH 配置提供。配套复制后不查找运维仓库，也不写入其绝对路径。标准用户缓存和默认部署目录可以覆盖，不作为项目绑定。

保留已有自定义服务主机名，包括 `xxl-admin`、`xxl-job-admin`、`nacos-server`、`redis-server`、`mysql-server`；它们默认加入 JVM 代理绕过列表，`NON_PROXY_HOSTS` 可显式覆盖。目录路径通用化不删除这些服务别名。

```bash
bash ./package.sh -P prod --with-tests
bash ./package.sh --module user-service --force-build
bash ./package.sh --local-run --install
bash ./package.sh --settings /path/to/settings.xml
bash ./package.sh --list-modules --format=tsv
bash ./package.sh --update-snapshots
bash ./package.sh --package-format=all
```

`MAVEN_COMMAND=mvn`、`MAVEN_COMMAND=mvnd` 或工具绝对路径可显式选择构建器。未指定或设为 `auto` 时，依次查找项目本地、PATH、`MVND_HOME` 中可执行的 mvnd，找到即使用，不执行版本探测；没有 mvnd 时使用 Maven。实际构建失败返回原失败码，不换工具重试。仅显式设置 `USE_MVND=true` 且存在安装入口时才尝试安装。

构建失败时保留原退出码并显示完整输出，Maven 使用 `-e` 显示异常原因链。`--verbose` 实时输出；安静模式定期显示进度，失败时完整回放。临时输出在退出时删除，不在项目 `logs/` 中累积构建日志。

默认不强制 Maven 更新远程依赖；需要刷新依赖时显式使用 `--update-snapshots`，该选项会执行 Maven 而不会复用无变更快照，不能与 `--offline` 同用。Spring Boot 及编译版本由项目 POM 决定；Bash 解析本地 POM（含显式 profile 属性）中的最低 JDK 要求并校验当前 JDK，复杂动态激活及远程父 POM 仍由 Maven 最终校验。

`--package-format` 可选 `default`、`fatjar`、`zip`、`tar.gz`、`all`。默认沿用项目构建配置；显式选择分别激活项目根 POM 的 `package-fatjar`、`package-zip`、`package-tar-gz`、`package-all` profile，未声明时明确失败。fat JAR 由项目的 Spring Boot repackage 或其他对应插件生成；分发包使用项目 Assembly 配置，保留其依赖、静态资源和目录布局。

构建计划比较各模块源文件与 POM 的内容指纹，并展开变更模块的下游依赖者；全部模块变更时回退全量构建。成功快照位于 `~/.cache/java-build-snapshot-<项目哈希>.txt`，不在源码仓库中。失败不更新快照。没有快照时保守地执行全量构建。显式模块构建不更新全量快照。`--change-base COMMIT` 可额外检查本地 Git 变更；不自动拉取远程引用。

构建模块顺序交给 Maven reactor。服务启停顺序由 POM 中的实际 compile/runtime 依赖生成，保留已有的 `*-api` 服务映射约定，不把 dependencyManagement 或测试依赖当成运行时依赖。Bash 静态排序遇到依赖环会中止构建，不降级掩盖错误。

### 服务启动顺序文件

`package.sh` 把顺序写入项目根目录 `.service-order.conf`（`start.sh` 正序启动、`stop.sh` 反序停止）。顺序只由 POM 决定，与 Maven 是否并行（`-T`/mvnd）、是否增量（`-m`/`-pl`）以及构建日志行序无关；命中成功快照或复用 `target/` 而跳过 Maven 时也会校验并刷新。文件头记录项目结构指纹（全部 POM 内容、模块目录清单，以及排序算法版本和 `package.sh` 内容），结构或脚本未变则跳过重写，文件被删、模块增删或升级脚本后会重新生成。可部署服务收敛到 0/1 个时会删除旧文件，避免 `start.sh --all` 遍历到已不存在的服务名。排序失败（依赖环、POM 无法解析）会明确报错并保留现有文件，不会静默当作「0 个服务」。

静态分析的边界：只能识别 POM 里声明的编译/运行依赖。服务间通过 HTTP、网关或注册中心发生的运行时调用不会出现在 POM 中，此时顺序会退回模块声明顺序。需要人工固定时，在项目根目录创建 `.service-order.override`，格式与生成文件一致：

```bash
readonly SERVICE_DEPENDENCY_ORDER=("base-service" "order-service" "api-gateway")
readonly SERVICE_MODULE_PATHS=("base" "order" "gateway")
```

存在覆盖文件时优先采用（优先于结构指纹判断，新增或修改后无需 `--gen-deps` 也会生效），并在生成的 `.service-order.conf` 头部注明来源；`.service-order.conf` 本身由脚本生成，请勿手动编辑。采用前会校验：服务名必须是当前可部署服务、不能重复、`SERVICE_MODULE_PATHS` 数量需与服务数一致且目录存在；未知服务或重复项直接报错并保留原文件，漏写服务或路径异常只告警。覆盖内容未变化时不会重写文件。两个文件名都会被自动加入 `.gitignore`。

显式选择模块时展开聚合模块的声明子模块，只打包所选范围内的服务。JAR 优先使用 Maven 生成的 `target/maven-archiver/pom.properties` 坐标确定；自定义文件名可通过 JAR 内的坐标元数据确认，多候选无法确认时返回失败。发布包同样按构建坐标筛选，不根据版本字符串或修改时间猜测。运行脚本、配置或 JAR 变化会重新打包；输入相同时复用压缩包，每个压缩包有 `.inputs.sha256` 回执。没有实际产出时会说明原因（模块由 Maven assembly 打包，或输入未变化复用现有包），不会只剩一行「跳过 Maven 构建」而无后续输出。发布固定版本时使用只含目标制品的 `--package-dir`。

## 发布

从项目目录使用该项目自己的入口；使用本目录副本构建项目时必须明确项目目录：

```bash
bash java/java-app/deploy.sh --project-dir /path/to/project --services user-service --profile dev

# 发布已有压缩包；服务目录名称由 --services 或项目 .service-order.conf 提供
bash java/java-app/deploy.sh --package-dir ~/packages --services user-service --deploy-dir ~/webapps --profile prod --rollback

# 单 JAR 转为 lib/bin/conf 服务布局，启停复用同目录配套脚本
bash java/java-app/deploy.sh --jar ~/packages/user-service.jar --services user-service --deploy-dir ~/webapps --profile prod --rollback --health-url http://127.0.0.1:8080/actuator/health --health-timeout 60

# 在部署目标服务器上手动恢复该服务的最新备份
bash java/java-app/deploy.sh --rollback-only --services user-service --deploy-dir ~/webapps
```

JAR 文件名支持字母、数字、下划线、点和连字符，必须指定一个服务名。端口与应用参数可通过应用配置或 JVM 参数设置。HTTP 健康检查使用有超时的请求；失败会使本次发布失败，配置 `--rollback` 时尝试恢复备份并重新检查。`--dry-run` 预览整个发布，不构建或传输；`--dry-run-cleanup` 仅预览备份清理。

远程发布支持 SSH 别名或 `user@host`，使用 SSH 配置和主机指纹验证；`DEPLOY_SSH_KEY` 指定私钥，`DEPLOY_KNOWN_HOSTS` 指定主机指纹文件。临时分发目录按项目和本次任务隔离。CI 制品目录中的 `SHA256SUMS` 在发布前检查，远程分发另行生成校验清单并在停止服务前校验。

### 首次远程部署前先检查环境

```bash
# win-wsl 是自己配置的 SSH 别名。第一条不连接，第二条才连接。
./deploy.sh --check-remote --dry-run -r win-wsl
./deploy.sh --check-remote -r win-wsl
# 若没有配置别名，换成实际用户、主机及 Linux SSH 端口。
DEPLOY_SSH_PORT=2222 ./deploy.sh --check-remote -r deploy@host
```

Windows 10 的远程桌面、Windows OpenSSH 和 WSL 内的 SSH 是不同入口。请选择能直接执行 Linux 命令的 SSH 账号，推荐使用 WSL 内的 sshd。端口以实际配置为准，不要把 Windows 登录端口当作 WSL 的端口。部署目录建议放在 WSL 用户主目录下，不用 Windows 盘符。

检查使用发布时的 SSH 参数，核对非交互 Bash、启动 Java 的版本、进程查询、校验工具、临时目录和部署目录的写入条件。另用 SSH 直接执行 `rsync --version`，防止只有进入 Bash 后才找到 rsync。可用 `-d`、`--deploy-tmp-dir`、`--backup-dir` 指定目录；不存在的目录检查最近的已有上级目录。多节点用逗号分隔，任意一台失败则整次检查返回非零。

这条命令不执行构建、不传部署包、不创建测试目录、不启停服务。它不尝试写文件，不验证端口是否可用或应用能否启动，Java 版本需与项目要求核对。

远端部署目录和备份目录由目标机解析、校验，保留 `/home/...` 等目标系统路径；客户端用户主目录前缀按远端 `$HOME` 解释。目录校验通过后才写入环境配置。发布前检查压缩包是否可读取；停止命令及强制停止均失败时中止替换，保留当前服务。`GRACEFUL_TIMEOUT`、`FORCE_TIMEOUT` 等停止参数可通过应用或全局 `.env` 配置。

运行脚本支持应用根目录和 `bin/` 两种位置，`--base-dir` 可明确应用目录。进程发现兼容多种 pid 文件约定（`<应用名>.pid`、`logs/<应用名>.pid`、`logs/java.pid`、`logs/*.pid`），并兜底扫描命令行引用项目目录的构建包装进程（spring-boot:run / bootJar），同时排除调用方终端自身，避免调试命令误匹配。辅助端口进程（Appium、前端 dev server 等）由项目 `.env` 的 `APP_PORTS`（空格分隔端口）声明停止，脚本不硬编码任何项目端口。
停止后还会二次收敛残留的应用家族进程（TERM 发送到包装 shell 不会传播到 fork 出的 java 子进程，如 maven spring-boot:run / gradle bootJar 包装器），最多 3 轮扫描。

脚本约定：在 UTF-8 locale（zh_CN.UTF-8）下，`$var` 紧跟全角标点或汉字会被 bash 解析为变量名的一部分（如 `$pid，一并停止` 展开为未绑定的「pid，一并停止」），`set -u` 下直接报错。因此变量后紧跟中文时必须写成 `${var}` 定界。停止前核对 PID 对应的 Java 命令和目录；批量停止使用反向依赖顺序。优雅停止默认使用 `nacos-server:8848` 预摘流；可通过 `NACOS_SERVER` 覆盖地址，`NACOS_DRAIN_ENABLED=false` 关闭预摘流，登录凭据只从 `NACOS_USERNAME`、`NACOS_PASSWORD` 读取。`SKYWALKING_ENABLED=false` 明确关闭 Agent；启用时优先使用显式后端地址。

部署与备份目标拒绝根目录、用户主目录、运维仓库及其祖先目录；目录解析包含已有软链接，脚本独立分发后也会识别位于目标路径中的运维仓库。

每个部署目录的服务使用 `.deploy-locks/<服务名>/` 原子目录锁。正常退出会释放本次锁；已有锁会阻止并发发布。异常中断留下锁时，先确认对应发布任务已经结束，再清理该服务的锁目录。

成功发布后才按服务写入部署目录中的 `.deploy.manifest`，同时记录制品和部署配置摘要；失败的包下次仍会重试。制品、配套和配置均未变化且服务健康时才跳过更新；进程未运行时使用现有目录启动。JVM 参数、Nacos 分组、注册 IP、部署颜色、Agent 设置或环境文件变化会触发重新部署。旧格式缺少配置摘要时会重新校验并部署一次。容错模式继续处理后续服务，最终仍以非零状态报告失败。手动回滚后清除对应服务的成功快照。

发布时指定的 JVM 参数与 Agent 选项会安全引用后写入服务 `.env`，供独立启动及 `status.sh restart` 复用。未指定新的 JVM 参数时保留已有应用配置；`.env` 权限为 600。

## 配套与同步

前端项目（SPA / uni-app）通用脚本：`build.sh`（从 tshop/web 提炼的通用版，可复制到任意 Vite SPA 或 uni-app 项目根目录）。一个脚本覆盖三个职责：`--mode build`（默认）执行生产构建并校验产物；`--mode dev` / `--mode preview` 以 exec 前台直跑开发/预览服务器（输出流式、可直接 Ctrl+C）；`--deploy <本地目录或 user@host:/绝对路径>` 构建后部署（rsync+SSH，支持 --delete-deploy 与备份），`--docker` 构建镜像，`--cloud-pack` 走 HBuilderX 云打包。包管理器（npm/yarn/pnpm/bun）与项目类型（Vite/uni-app）自动检测，Node 主版本下限可用 MIN_NODE_MAJOR 覆盖。部署参数全部显式传入，脚本不硬编码任何项目目标。lhp/web、cmp-platform/web 已替换为该通用版（cmp-platform 原自动 rsync 到 /opt/nginx/html 的行为改为显式 `--deploy /opt/nginx/html`，无 CI 依赖）。注：`--output` 只覆盖产物目录的解析/校验/部署源位置，不改变构建工具自身的写盘位置（vite outDir 由其配置决定）。

前后端集成项目（如 generator/web：SPA 与 Java 同模块）的编排顺序与交付目标是项目自己的知识，不进通用脚本，直接按序执行即可：`cd web && ./build.sh` 构建到 dist，`cp -R dist/. src/main/resources/static/` 交付，再回到项目根 `./package.sh` 完成 Java 打包。


构建系统迁移用独立工具 `build-convert.sh`（不与 package.sh 混在一起）：`--to gradle` / `--to maven` 转换单模块与一级多模块项目，覆盖坐标、依赖 scope 映射（compile→implementation、provided→compileOnly、test→testImplementation 等）、Spring Boot 插件、编译版本与属性。默认 dry-run 预览，--apply 写入并将源 pom.xml/settings.gradle 留档到 `.build-convert-backup/`。profiles、assembly、flatten、BOM、version catalog、Kotlin DSL 等不支持项明确列入"需人工核对"清单，不静默丢弃。

分发部署入口时同时分发 `start.sh`、`stop.sh`、`status.sh` 和需要的 Agent 辅助脚本，保持同一项目版本的参数约定。CI 使用已构建产物和 `--package-dir`，应用顺序通过 `.service-order.conf` 提供，不在通用脚本中固化项目名称。

同步前逐项比较已有功能、参数与配套调用，只合并需要的改动，保留独立业务入口和本地修改。构建与运行配套建议放在源码根目录；已有专用入口时，可放在独立子目录，通过相对路径调用。

容器发布单独使用 `container.sh`，通用副本位于 `docker/container.sh`；Java 主机发布使用 `deploy.sh`。两者不互相推断参数。`container.sh` 支持单容器及 Compose、健康检查、失败恢复旧容器；普通停止保留卷，`--purge` 才删除当前 Compose 项目的卷。可用 `bash docker/container.sh run --image example.invalid/app:ci --dry-run` 检查参数；实际发布需要可用 Docker 引擎。

从项目根目录执行 `./deploy.sh`，普通发布不依赖蓝绿脚本。蓝绿策略 `blue-green.sh` 只在运维仓库维护，不复制到各项目。使用蓝绿时，通过 `DEPLOY_STRATEGY_DIR` 指定受信任的策略目录；未指定时只检查入口同目录，不搜索其他仓库。找不到策略或不支持的发布方式会直接报错，不会改为普通部署。

```bash
# 在包含项目 deploy.sh 的目录运行；路径按实际运维仓库位置设置。
export DEPLOY_STRATEGY_DIR="$HOME/workspace/shell/java/java-app"
./deploy.sh blue-green --help
./deploy.sh blue-green --dry-run prepare
./deploy.sh blue-green --dry-run status
./deploy.sh blue-green --dry-run deploy green --package-dir ./web-service/target/package --services web-service
./deploy.sh blue-green --dry-run switch green
```

配置、状态、部署和切流命令必须显式提供 `BLUE_REMOTE`、`GREEN_REMOTE`、`BLUE_IP`、`GREEN_IP`；切流还需 `LB_REMOTE` 和 Nginx 路径配置。可用 `REMOTE_DEPLOY_DIR`、`DEPLOY_PROFILE`、`GATEWAY_PORT` 覆盖环境。先执行 `./deploy.sh blue-green --dry-run prepare` 或 `./deploy.sh blue-green --dry-run switch blue` 检查计划，不预设项目 IP、账号或 Nginx 安装目录。

普通选项仍由当前项目的 `deploy.sh` 处理。蓝绿的 `prepare` 写入节点配置，`status` 检查端口和当前颜色，`deploy green` 只选绿节点并交给当前项目的发布流程，`switch green` 才切流。策略不调用发布脚本。删除旧调用中的 `DEPLOY_SCRIPT`，将 `blue-green.sh deploy green` 改成 `./deploy.sh blue-green deploy green`。使用 `DEPLOY_PROFILE` 和 `REMOTE_DEPLOY_DIR` 设置环境和目录，不要用额外参数覆盖目标节点、颜色、分组或目录。灰度发布尚未开放。

`REMOTE_DEPLOY_DIR` 默认是 `webapps`。`prepare` 和 `deploy` 都按目标节点登录账号的主目录解释相对路径和 `~/`；绝对路径保持不变。不要用双引号让本机提前展开 `$HOME`。预览不会连接节点查询主目录。远程部署仍由 `deploy.sh` 自动选择整包或按文件发送，`deploy green -f` 强制整包重发并重启绿色节点，不切流。

`status` 的 UP/DOWN 只表示端口是否可连。执行 `switch green` 时，先检查绿色节点端口，再从负载均衡机直接访问绿色节点的就绪地址。默认要求 HTTP 200，且响应 JSON 顶层的 `status` 为 `UP`。负载均衡机需要 `curl` 和 `jq`。非 Actuator 服务可使用专用就绪接口，只有就绪才返回 200 时才选择 `http` 模式：

```bash
GATEWAY_HEALTH_PATH=/ready GATEWAY_HEALTH_MODE=http GATEWAY_HEALTH_TIMEOUT=5 \
  ./deploy.sh blue-green --dry-run switch green
```

去掉 `--dry-run` 才实际切流。切流期间使用独占目录锁。替换上游配置后执行 `nginx -t` 和重载，再检查目标应用；全部通过后才更新颜色。应用复查失败或重载失败会恢复原配置并尝试重载旧版本。若恢复时重载也失败，必须人工确认实际流量，不能只看颜色文件。检查针对目标节点，不代表外部入口已完成切换。

```bash
bash ./package.sh --dry-run --change-base HEAD~1
bash ./package.sh --module user-service --with-tests
./deploy.sh blue-green --dry-run deploy green --package-dir /path/to/packages --services user-service
```

## 验证

在实际项目中检查对应配套的语法，再指定该项目要求的 JDK 和 Maven 验证构建及预览：

```bash
for script in package.sh deploy.sh start.sh stop.sh status.sh skywalking-agent.sh; do
    bash -n "$script" || exit 1
done
bash ./package.sh --dry-run
bash ./deploy.sh --dry-run --services user-service
```

失败重试、按模块打包、产物选择、配置更新及回滚分支在系统临时目录中用模拟命令验证。项目已有的测试由项目维护；真实构建、SSH 发布和 Jenkins 任务在各自环境验证，源码副本不作为服务安装目录。
