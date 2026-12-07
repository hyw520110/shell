# Jenkins

本目录维护 Jenkins 安装器、通用流水线及配套工具。复制到项目后独立运行，运行时不依赖运维仓库。

## 实例管理

`jenkins.sh` 支持安装、升级、启停、状态、备份和卸载。默认安装到用户目录；使用 `--dir`、`--download-dir` 覆盖，拒绝安装到源码仓库。Docker 模式同时分发 `docker-compose.template.yml`，默认不挂载 Docker socket。

```bash
bash cicd/jenkins/jenkins.sh --help
bash cicd/jenkins/jenkins.sh --mode docker --dry-run
bash cicd/jenkins/jenkins.sh --status
```

普通卸载保留数据；`--purge` 才清理对应安装目录和 Compose 卷。升级前备份，失败尝试恢复旧程序；数据已迁移时需另行恢复备份。

## 项目流水线

将 `Jenkinsfile`、`helpers.groovy`、`feishu.groovy`、`jacoco-cn.groovy`、`ci/` 复制到项目 `jenkins/`。质量独立任务按需分发 `sonarqube/`、`owasp/`。OWASP 默认豁免文件为空，业务豁免由项目复核。项目已有文件先比较合并，保留业务入口。

Agent 需要项目适配的 JDK、Maven/mvnd、Python 3、Git、rsync。Jenkins 需要 Pipeline、Git、Git Parameter、Active Choices、AnsiColor、Build User Vars、Pipeline Utility Steps；扫描、报告和通知按需配置对应插件及凭据。

默认仅手动触发，发布动作为 `deploy`；必须主动勾选目标服务器。只验证构建时选择 `build_only`。参数页支持：

- Git 分支选择和环境选择。
- 构建工具选择：默认 `mvnd`，可切换 `mvn`；通过项目 `package.sh --builder=...` 执行。工具缺失时明确失败，不运行版本探测或静默切换工具。
- 动态模块复选框：不勾选时由项目 `package.sh` 自动检测变更；勾选时构建所选模块及依赖。模块清单取当前任务检出的项目，每次检出后刷新，首次初始化前可能为空。
- 部署目标复选框：候选由任务默认值 `pipelineDefaults.deployTargets` 提供，只有主机部署动作生效，不默认勾选。目标可以是 SSH 别名或 `user@host`；实际发布前验证当前选择，生产环境还需白名单及审批。
- 测试、质量检查和通知策略。通知默认仅失败时发送，未配置凭据则跳过。
- 自动触发开关：默认关闭，开启后使用 Generic Webhook Trigger；令牌来自 Secret Text 凭据，不写入源码。

项目路径、工具路径、构建附加参数、凭据 ID、部署目录和生产白名单属于任务配置，不显示在构建页面。通过 Jenkinsfile 的 `pipelineDefaults` 及其 `settings` 设置；密钥内容仍保存在 Jenkins 凭据库中。迁移前遗留的技术参数不会覆盖这些设置。

SCM 模式保持 `sourceDirectory` 为空，使用任务 SCM 或 `settings.git_url` 与凭据 ID。本地项目模式通过任务配置的 `sourceDirectory` 指定项目；`WORKTREE` 复制当前修改，其他分支选项使用已提交内容。构建及制品清理在任务工作区执行；Jenkins 配套取当前项目版本。此模式需要 Python 3.12+，不会切换或修改原项目分支。

任务配置中的 `buildArgs` 一行一个参数，不执行 Shell 表达式。显式模块构建不更新项目全量增量快照；源码变化、依赖展开、制品复用仍由项目 `package.sh` 负责。构建失败保留原退出码和错误日志。

构建实时输出到 Jenkins 控制台，Maven 使用 `-e` 显示异常原因链；脚本仅使用退出即删除的临时输出，不累积项目构建日志。当前制品在发布和报告完成后清理，控制台及归档按任务保留策略管理。

主机发布要求项目 `deploy.sh` 支持通用 Java 发布接口及四列模块 TSV。生成器工具自身等特殊入口可仅构建，未适配接口时拒绝发布。主机发布归档当前服务包及 SHA256 后调用 `--skip-build`；SSH 主机指纹、私钥凭据和目标目录需事先配置。Docker、Helm 发布需项目自身 Dockerfile、Chart、仓库与集群凭据。蓝绿编排留在运维仓库维护。

设置 `pipelineDefaults.settings.ssh_credentials_id` 时，从 Jenkins 凭据库临时绑定 SSH 私钥供 `deploy.sh` 使用；未设置则使用执行节点已有的 SSH 配置。两种认证方式共用相同的 rsync、校验和回滚流程，无需额外的文件传输插件。

`build-validation.Jenkinsfile` 是单独的最小验收模板，仅复制本地工作树、构建和核对指定 JAR，支持 SHA256 比较，不提供完整发布参数。

## 工具与凭据

`ci/` 包含当前服务制品归档、SQL 规则检查、敏感配置检查、飞书签名通知、NVD 缓存及 SBOM 上传工具。扫描只代表对应规则的检查结果，不能代替业务测试。Webhook、NVD API Key、镜像仓库和集群凭据通过环境或 Jenkins 凭据绑定传入，不放在命令参数或日志中。

`install_jenkins_plugins.sh` 默认只读状态；`--install --plugins ...` 显式安装，不自动重启。离线下载使用已安装的官方插件管理器，要求新输出目录和实例 WAR。

依据：[Pipeline 语法](https://www.jenkins.io/doc/book/pipeline/syntax/)、[Active Choices](https://plugins.jenkins.io/uno-choice/)、[Git Parameter](https://plugins.jenkins.io/git-parameter/)、[插件管理](https://www.jenkins.io/doc/book/managing/plugins/)。
