# Jenkins

此目录保存 Jenkins 安装器及应用编排的可复用副本。应用功能先与项目中的构建、运行、发布脚本整合，再复制到项目验证，项目运行不依赖运维仓库。

`jenkins.sh` 管理 Jenkins 实例，可独立复制；Docker 模式需同时复制同目录的 `docker-compose.template.yml`。运行目录默认在用户主目录下，可用 `--dir`、`--download-dir` 覆盖，拒绝安装到运维源码仓库。不依赖运维仓库中的辅助脚本或绝对路径。

```bash
bash cicd/jenkins/jenkins.sh --help
bash cicd/jenkins/jenkins.sh --mode docker --dry-run
bash cicd/jenkins/jenkins.sh --status
```

普通卸载保留 Jenkins 配置和数据；显式 `--purge` 删除该安装目录及对应 Compose 卷。升级前备份，Docker 数据卷导出为备份目录的 `home.tar`。备份失败中止后续操作。主机服务操作按安装目录识别实例；容器状态和端口通过当前 Compose 项目的服务 ID 查询。主机升级的替换、脚本更新、启动命令或健康检查失败时均尝试恢复旧程序和管理脚本；旧版本启动失败会明确报告。容器升级失败恢复 Compose 配置，已迁移的数据需从备份另行恢复。

`mng/Jenkinsfile` 是 Java 项目流水线模板：检出、构建、归档、可选发布。项目需要提供 `package.sh`、`deploy.sh` 和配套运行脚本；CI 使用 `--skip-build` 发布已归档制品。Profile、服务、远程目标和凭据 ID 由任务参数提供。远程目标留空时只构建归档。

增量构建与公共库依赖展开由项目 `package.sh` 管理，成功后保存构建快照；普通发布与批量启停分别使用 `deploy.sh`、`status.sh`。蓝绿编排只保留在运维仓库，不复制到项目。流水线不另行维护构建缓存、固定服务名单或远程目录。

Agent 需预先配置符合项目要求的 JDK、Maven/mvnd、Git、rsync，以及 SSH 主机指纹。配置 `ssh_credentials_id` 时通过 Jenkins 私钥凭据绑定传递；不要将私钥或密码写入脚本。源码地址留空使用任务 SCM，此时分支以任务 SCM 配置为准。

制品按构建号隔离，只归档本次选择的服务，附服务清单与 SHA256 校验清单。保留构建日志及失败码，不输出完整环境变量。钉钉通知为可选项，需要已有插件和机器人配置；失败不覆盖原构建结果。Docker socket 默认不挂载，需要时显式设置 `JENKINS_MOUNT_DOCKER_SOCKET=true`。

离线测试覆盖嵌入 Shell 语法、制品归档、卸载保留数据及备份失败中止。模板仍需在实际 Jenkins 上校验插件、凭据和 SCM 配置，测试未连接 Jenkins 服务。

## 完整项目流水线配套

`Jenkinsfile` 提供构建、报告、可选主机发布、Docker 推送及 Helm 发布/回滚；默认 `build_only`，不自动发布。普通参数代替控制节点上的跨 Job 缓存搜索，服务选择通过项目模块接口完成。Webhook 使用 Jenkins Secret Text 凭据 ID，不在源码写入触发令牌。

复制到项目时，以项目 `jenkins/` 为配套目录，包含主 Jenkinsfile、三个 Groovy 文件、`ci/`、`sonarqube/`、`owasp/`；插件维护工具按需复制。项目已有文件先比较合并，不能直接覆盖业务构建、启停与容器发布入口。实例安装器和 Compose 服务配置留在运维仓库。

- `helpers.groovy`：模块 TSV 校验、保持依赖顺序的选择、Shell 参数引用、触发信息和 Helm 编排。Helm 自动回滚仅处理本次已完成的 release，失败的当前 Helm 操作由 `--atomic` 处理。
- `feishu.groovy` 与 `ci/feishu.py`：共享通知策略、签名与响应确认，凭据从 Jenkins 绑定，超时明确，不重复发送，不打印消息内容或 Webhook。
- `jacoco-cn.groovy`：可选中文覆盖率报告；需要 HTML Publisher，指标来自流水线已读取的 JaCoCo 数据。
- `ci/archive_services.py`：按所选服务和 Maven 当前版本准备制品，拒绝多候选及混入旧制品，附 SHA256 清单。
- `ci/check_sensitive_leaks.sh`：仅打印文件、行号和规则名，检查失败不静默通过；这是有限本地规则，不能替代专门的凭据检测工具。
- `ci/check_sql_ci.py`：轻量 SQL 规则，忽略注释和字符串中的伪关键字，保留行号；不是完整 SQL 解析器。
- `ci/preload_nvd_data.sh`：默认增量更新缓存；`--scan` 聚合检查，`--purge` 才清空。NVD API Key 通过环境变量名交给插件，失败返回原退出码。

构建工具、Profile、SCM、镜像仓库、Chart、release 前缀、质量服务和凭据 ID 均通过参数或 Agent 环境提供。`build_extra_args` 一行一个参数，例如 generator 使用 `--tool-runtime=boot2`；参数经过引用，不执行 Shell 表达式。实际运行版本由项目确认，不能用构建成功代替启动验证。

旧构建入口没有四列 TSV 接口时，可以在 `build_only` 模式继续构建；主机、镜像和 Helm 发布会明确拒绝缺少服务清单的入口，不能靠猜测发布。主机模式要求项目 `deploy.sh` 支持公共 Java 发布参数；项目自身为容器发布入口时应使用相应容器流程。

## 独立质量任务与 OWASP 配置

`sonarqube/Jenkinsfile` 通过 Jenkins SonarQube 服务配置取凭据，等待质量门禁；任务需配置 SonarQube 回调。`owasp/Jenkinsfile` 统一使用共享通知和 CI 工具，保留 SBOM 生成；上传 Dependency-Track 必须显式开启并提供目标、项目及凭据。`ci/upload_sbom.py` 限制上传大小和超时，拒绝重定向，凭据不放入命令参数，响应处理令牌不写日志；提交成功不代表分析完成。

OWASP 目录只分发独立任务与空的 `dependency-check-suppressions.xml`。项目漏洞豁免由对应项目人工复核，不作为公共默认。新增规则应限定组件和版本，写明证据、复核时间及失效日期。

## 插件维护

```bash
bash jenkins/install_jenkins_plugins.sh --dry-run
bash jenkins/install_jenkins_plugins.sh --status
# 显式提交安装请求，不代表插件已加载，也不自动重启
bash jenkins/install_jenkins_plugins.sh --install --plugins git,workflow-aggregator
```

默认只读状态；API 不可用时安装失败，不转为隐式修改插件目录。需要离线下载时，`--download --output-dir NEW_DIR` 使用已安装的官方插件管理器解析依赖，要求新输出目录和实例 WAR，不自行下载执行工具。认证写入权限受限的临时 curl 配置，退出后清理；插件加载、版本兼容和重启仍需管理员确认。

依据：[Jenkins 插件维护](https://www.jenkins.io/doc/book/managing/plugins/)、[插件安装管理器](https://github.com/jenkinsci/plugin-installation-manager-tool)、[Webhook 凭据配置](https://plugins.jenkins.io/generic-webhook-trigger/)、[飞书机器人签名](https://open.feishu.cn/document/client-docs/bot-v3/add-custom-bot)、[Dependency-Check 配置](https://dependency-check.github.io/DependencyCheck/dependency-check-maven/aggregate-mojo.html)。

## 验证范围

`build-validation.Jenkinsfile` 用于手动构建验收：从 Agent 上指定的项目目录复制当前工作树到任务自己的稳定工作区，调用项目根目录 `package.sh`，核对精确 JAR、Maven 坐标和 SHA256 后归档。源码目录、逐行构建参数、制品模块、文件名及 JDK 目录通过任务默认值或参数提供，运行时不依赖运维仓库。此模式包含尚未提交的源码，不等同于 SCM 检出构建；不配置自动触发，不发布或启动应用。

工作区保留自身的 `target`，不复制源项目的构建输出和运行日志；增量判断仍由项目脚本负责。每次构建归档日志、源码 HEAD 信息、制品和结果 JSON，记录是否跳过 Maven、是否与上次成功制品一致。默认保存最近五次记录；只有显式传入 `--with-tests` 才代表请求执行项目测试。

2026-12-06 已在 javaAppTest 与 generator 复制配套并逐文件核对。javaAppTest 使用现有根目录入口完成 apps 及依赖模块的离线构建；generator 移除父 POM 的 SLF4J 固定版本，Boot2/Boot3 分别采用 BOM 管理的 1.7.36/2.0.16，构建、日志绑定回归及本地健康接口检查均通过。

离线检查包括 11 项辅助工具测试、Groovy 编译、模块选择与已完成 release 回滚测试，以及 27 段内嵌 Shell 语法检查。四份 Jenkinsfile 已通过本机 Jenkins 2.580.3 的 Declarative 校验；隔离任务实际执行共享脚本 CPS 和应用发布检查成功，修复了带闭包的 unique 调用。

通用应用脚本的 15 项本地检查通过，包括发布、免重启、升级、手动及失败自动回滚、批量重启、停止和 PID 保护。用仅监听回环高端口的临时 SSH 实例完成真实 SSH/rsync 发布、升级、健康检查、失败回滚和停止，未更改用户或系统 SSH 配置。测试服务、临时 SSH 实例及临时私钥已清理；Jenkins 测试任务仅可手动运行，保留两次构建记录。

已使用现有 Kiri 0.3.0 与 Java 21 Alpine 镜像补齐 macOS→Linux 的真实 SSH/rsync 验证：单 JAR/压缩包发布、免重启、升级、备份目录、手动及启动/HTTP 失败回滚、JVM 参数重启、目录保护、失败停机保护与损坏制品拒绝均通过。测试使用非 root 用户，限制为 1 CPU/512 MB，端口仅绑定回环地址；保留已有镜像及其他容器。跨系统修复已同步至两项目配套，本机原有 15 项生命周期回归亦通过。

未执行插件安装、消息通知、NVD 扫描、SBOM 上传、镜像仓库推送或 Helm/Nginx 生产切流。以容器作为 SSH 目标验证 Java 服务，不将此结果等同于容器发布入口或全部 Linux 发行版已通过。generator 的业务模板全量测试结果另行记录，不将脚本验收等同于业务模板全部通过。
