# Jenkins

本目录维护 Jenkins 安装器、通用流水线及配套工具。复制到项目后独立运行，运行时不依赖运维仓库。

## 实例管理

`jenkins.sh` 支持安装、升级、启停、状态、备份和卸载。默认安装到用户目录；使用 `--dir`、`--download-dir` 覆盖，拒绝安装到源码仓库。Docker 模式同时分发 `docker-compose.template.yml`，默认不挂载 Docker socket。

`mng/Jenkinsfile` 提供精简的主机发布流程：默认构建后发布，通过 `deploy_nodes` 选择 Jenkins 节点并传送制品；`deploy_remote` 单独用于 SSH 地址。失败策略复用 `rollback_on_failure`，默认失败继续，最终仍如实标记失败；也可选择中止或回滚。发布阶段释放构建执行器，临时发布工作区在结束后清理。

```bash
bash cicd/jenkins/jenkins.sh --help
bash cicd/jenkins/jenkins.sh --mode docker --dry-run
bash cicd/jenkins/jenkins.sh --status
```

普通卸载保留数据；`--purge` 才清理对应安装目录和 Compose 卷。升级前备份，失败尝试恢复旧程序；数据已迁移时需另行恢复备份。

## 项目流水线

将 `Jenkinsfile`、`helpers.groovy`、`feishu.groovy`、`jacoco-cn.groovy`、`ci/` 复制到项目 `jenkins/`。质量独立任务按需分发 `sonarqube/`、`owasp/`。OWASP 默认豁免文件为空，业务豁免由项目复核。项目已有文件先比较合并，保留业务入口。

构建 Agent 需要项目适配的 JDK、Maven/mvnd、Python 3、Git、rsync。部署节点标记 `deploy-app`，只需运行环境及部署脚本要求的 Bash、SSH、rsync、tar 等命令，无需 Git 或 Maven。Jenkins 需要 Pipeline、Git、Git Parameter、Active Choices、AnsiColor、Build User Vars、Pipeline Utility Steps；扫描、报告和通知按需配置对应插件及凭据。

默认仅手动触发，发布动作为 `deploy`；必须主动勾选目标服务器。只验证构建时选择 `build_only`。参数页支持：

- Git 分支选择和环境选择。
- 构建工具选择：默认 `mvnd`，可切换 `mvn`；通过项目 `package.sh --builder=...` 执行。工具缺失时明确失败，不运行版本探测或静默切换工具。
- 动态模块复选框：不勾选时由项目 `package.sh` 自动检测变更；勾选时构建所选模块及依赖。模块清单取当前任务检出的项目，每次检出后刷新，首次初始化前可能为空。
- 部署目标复选框：动态列出带 `deploy-app` 标签的在线节点，只有主机部署动作生效，不默认勾选；没有符合条件的节点时保持为空。节点发现脚本需管理员批准对应完整脚本，不放宽全局方法权限。构建开始时通过 `nodesByLabel` 再次校验节点状态，生产环境还需白名单及审批。
- 失败处理沿用 `rollback_on_failure` 参数：`continue` 默认失败继续，继续处理其余服务和节点，最后汇总并将任务标记为失败；`abort` 在首个失败时中止；`rollback` 按部署脚本的环境策略尝试回滚并中止，Helm 自动恢复已完成的 release。交互式程序和启动失败均如实计为部署失败。
- 测试、质量检查和通知策略。通知默认仅失败时发送，未配置凭据则跳过。
- 自动触发开关：默认关闭，开启后使用 Generic Webhook Trigger；令牌来自 Secret Text 凭据，不写入源码。

项目路径、工具路径、构建附加参数、凭据 ID、部署目录和生产白名单属于任务配置，不显示在构建页面。通过 Jenkinsfile 的 `pipelineDefaults` 及其 `settings` 设置；密钥内容仍保存在 Jenkins 凭据库中。迁移前遗留的技术参数不会覆盖这些设置。

SCM 模式保持 `sourceDirectory` 为空，默认在不带 `deploy-app` 标签的 Agent 构建，可通过 `settings.build_node_label` 指定构建节点标签表达式。在代码拉取阶段显式检出所选分支；可沿用任务 SCM 或配置 `settings.git_url` 与凭据 ID。`ci/find_build_root.sh` 自动定位包含 `pom.xml` 和 `package.sh` 的唯一构建入口，兼容源码根目录及子目录布局；没有入口或存在多个独立入口时明确失败。构建、扫描、制品和报告使用同一目录，不需要额外的项目路径参数。

本地源码模式可通过任务配置的 `sourceDirectory` 指定目录；`WORKTREE` 复制当前修改，其他分支选项使用已提交内容。构建及制品清理在任务工作区执行；Jenkins 配套取当前源码版本。本地源码复制需要 Python 3.12+，不会切换或修改原项目分支。独立运行 `package.sh` 时，缺少 Python 或元数据脚本仍可通过 Bash 降级构建；Jenkins 的其他 Python 配套需按任务依赖安装。

任务配置中的 `buildArgs` 一行一个参数，不执行 Shell 表达式。显式模块构建不更新项目全量增量快照；源码变化、依赖展开、制品复用仍由项目 `package.sh` 负责。构建失败保留原退出码和错误日志。

构建实时输出到 Jenkins 控制台，Maven 使用 `-e` 显示异常原因链；脚本仅使用退出即删除的临时输出，不累积项目构建日志。控制台及 Jenkins 归档按任务保留策略管理；工作区的 target 是否清理由本次构建选项决定。

任务结束时清理本次工作区中的 `.ci-artifacts/BUILD_NUMBER` 临时制品；已归档制品按 Jenkins 保留策略管理，部署目录独立保留。

主机发布要求 `deploy.sh` 支持通用 Java 发布接口，`package.sh` 支持四列模块 TSV；未适配接口时仅使用构建流程。构建节点归档当前服务包及 SHA256，通过 Jenkins 的 `stash/unstash` 将制品和配套脚本传送到所选部署节点，在独立工作区调用 `deploy.sh --skip-build` 执行该节点的本机部署。逐台执行，失败按所选策略继续或中止；临时工作区自动清理，运行目录独立保留。Docker 主机发布（docker_deploy）使用 `docker/Dockerfile`（`--build-arg MODULE` 按 TSV 模块构建）推送镜像后，将 `docker_deploy.sh` 与 `docker/docker-compose.yml` 传送到所选节点，`docker compose pull` 后由 `docker_deploy.sh compose up` 启动容器并等待健康检查；镜像引用由 `DOCKER_REGISTRY`/`IMAGE_TAG` 渲染。docker_push 仅构建推送镜像，k8s_deploy 走 Helm，rollback 支持 Helm 回滚。Docker、Helm 发布需对应的 Dockerfile、Chart、仓库与集群凭据。蓝绿编排留在运维仓库维护。

Jenkins 复用部署节点已有的连接方式、SSH 端口与凭据，流水线无需再次配置免密 SSH。独立执行 `deploy.sh` 仍支持直接 SSH/rsync 分发及私钥参数；与 Jenkins 节点部署共用相同的校验和回滚流程。

`build-validation.Jenkinsfile` 是单独的最小验收模板，仅复制本地工作树、构建和核对指定 JAR，支持 SHA256 比较，不提供完整发布参数。

## 工具与凭据

`ci/` 包含当前服务制品归档、SQL 规则检查、敏感配置检查、飞书签名通知、NVD 缓存及 SBOM 上传工具。扫描只代表对应规则的检查结果，不能代替业务测试。Webhook、NVD API Key、镜像仓库和集群凭据通过环境或 Jenkins 凭据绑定传入，不放在命令参数或日志中。

`install_jenkins_plugins.sh` 默认只读状态；`--install --plugins ...` 显式安装，不自动重启。离线下载使用已安装的官方插件管理器，要求新输出目录和实例 WAR。

依据：[Pipeline 语法](https://www.jenkins.io/doc/book/pipeline/syntax/)、[Active Choices](https://plugins.jenkins.io/uno-choice/)、[Git Parameter](https://plugins.jenkins.io/git-parameter/)、[插件管理](https://www.jenkins.io/doc/book/managing/plugins/)。
