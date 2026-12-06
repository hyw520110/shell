# Jenkins

此目录保存 Jenkins 安装器及应用编排的可复用副本。应用功能先与项目中的构建、运行、发布脚本整合，再复制到项目验证，项目运行不依赖运维仓库。

`install.sh` 管理 Jenkins 实例，可独立复制；Docker 模式需同时复制同目录的 `docker-compose.template.yml`。运行目录默认在用户主目录下，可用 `--dir`、`--download-dir` 覆盖，拒绝安装到运维源码仓库。不依赖运维仓库中的辅助脚本或绝对路径。

```bash
bash cicd/jenkins/install.sh --help
bash cicd/jenkins/install.sh --mode docker --dry-run
bash cicd/jenkins/install.sh --status
```

普通卸载保留 Jenkins 配置和数据；显式 `--purge` 删除该安装目录及对应 Compose 卷。升级前备份，Docker 数据卷导出为备份目录的 `home.tar`。备份失败中止后续操作。主机服务操作按安装目录识别实例；容器状态和端口通过当前 Compose 项目的服务 ID 查询。主机升级的替换、脚本更新、启动命令或健康检查失败时均尝试恢复旧程序和管理脚本；旧版本启动失败会明确报告。容器升级失败恢复 Compose 配置，已迁移的数据需从备份另行恢复。

`mng/Jenkinsfile` 是 Java 项目流水线模板：检出、构建、归档、可选发布。项目需要提供 `package.sh`、`deploy.sh` 和配套运行脚本；CI 使用 `--skip-build` 发布已归档制品。Profile、服务、远程目标和凭据 ID 由任务参数提供。远程目标留空时只构建归档。

增量构建与公共库依赖展开由项目 `package.sh` 管理，成功后保存构建快照；普通发布与批量启停分别使用 `deploy.sh`、`status.sh`。双节点项目使用 `blue-green.sh` 编排指定颜色的部署与切流。流水线不另行维护构建缓存、固定服务名单或远程目录。

Agent 需预先配置符合项目要求的 JDK、Maven/mvnd、Git、rsync，以及 SSH 主机指纹。配置 `ssh_credentials_id` 时通过 Jenkins 私钥凭据绑定传递；不要将私钥或密码写入脚本。源码地址留空使用任务 SCM，此时分支以任务 SCM 配置为准。

制品按构建号隔离，只归档本次选择的服务，附服务清单与 SHA256 校验清单。保留构建日志及失败码，不输出完整环境变量。钉钉通知为可选项，需要已有插件和机器人配置；失败不覆盖原构建结果。Docker socket 默认不挂载，需要时显式设置 `JENKINS_MOUNT_DOCKER_SOCKET=true`。

离线测试覆盖嵌入 Shell 语法、制品归档、卸载保留数据及备份失败中止。模板仍需在实际 Jenkins 上校验插件、凭据和 SCM 配置，测试未连接 Jenkins 服务。
