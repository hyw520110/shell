# Java 应用运维副本

本目录的脚本从实际项目中同步。项目是功能演进来源，运维仓库保存可复用副本；同步前应阅读差异、配套脚本和调用接口，按实际功能及修复情况选择版本，不按文件名或修改时间直接覆盖。

当前 `deploy.sh` 以 `/Users/mac/workspace/lhp/deploy.sh` 的完整功能版本为基础。它支持多模块构建、依赖排序、增量发布、远程分发、备份回滚与 SkyWalking；本目录还集成单 JAR 发布、部署后 HTTP 健康检查及未变更服务的进程恢复。项目文件保持独立，不依赖本运维仓库的绝对路径或软链接，也不在运行时自动同步。

## 发布

从项目目录使用该项目自己的入口；使用本目录副本构建项目时必须明确项目目录：

```bash
bash java/java-app/deploy.sh --project-dir /path/to/project --services user-service --profile dev

# 发布已有压缩包；服务目录名称由 --services 或项目 .service-order.conf 提供
bash java/java-app/deploy.sh --skip-build --src-dir ~/packages --services user-service --deploy-dir ~/webapps --profile prod --rollback

# 单 JAR 转为 lib/bin/conf 服务布局，启停复用同目录配套脚本
bash java/java-app/deploy.sh --jar ~/packages/user-service.jar --services user-service --deploy-dir ~/webapps --profile prod --rollback --health-url http://127.0.0.1:8080/actuator/health --health-timeout 60

# 在部署目标服务器上手动恢复该服务的最新备份
bash java/java-app/deploy.sh --rollback-only --services user-service --deploy-dir ~/webapps
```

JAR 文件名支持字母、数字、下划线、点和连字符，必须指定一个服务名。端口与应用参数可通过应用配置或 JVM 参数设置。HTTP 健康检查使用有超时的请求；失败会使本次发布失败，配置 `--rollback` 时尝试恢复备份并重新检查。备份清理预览 `--dry-run-cleanup` 仅控制备份清理，不是整个部署的预览。

部署与备份目标拒绝根目录、用户主目录、运维仓库及其祖先目录；目录解析包含已有软链接，脚本独立分发后也会识别位于目标路径中的运维仓库。

成功发布的包才按服务写入部署目录中的 `.deploy.manifest`；失败的包下次仍会重试。包未变化且服务仍运行时跳过更新；进程未运行时使用现有目录启动，不重新覆盖服务文件。容错模式继续处理后续服务，最终仍以非零状态报告失败。手动回滚后清除对应服务的成功快照；无法关联服务的两列快照也会失效，使下次发布重新校验。

## 配套与同步

分发部署入口时同时分发 `start.sh`、`stop.sh`、`status.sh` 和需要的 Agent 辅助脚本，保持同一项目版本的参数约定。CI 使用已构建产物和 `--skip-build`，应用顺序通过 `.service-order.conf` 提供，不在通用脚本中固化项目名称。

后续从项目同步时，先对比本目录已经集成的能力和验证结果，再更新副本及相应文档；生成器模板属于生成器项目，由该项目按版本维护。此目录不反向自动覆盖项目或生成产物。
