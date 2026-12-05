# 容器发布

`container.sh` 可独立复制到项目或服务器，支持单容器及 Compose。

```bash
bash container.sh run --image registry.example/app:v1 --name app --port 8080:8080 --dry-run
bash container.sh run --image registry.example/app:v1 --name app --health-url http://127.0.0.1:8080/health --wait 60
bash container.sh compose --dir /path/to/project up
bash container.sh compose --dir /path/to/project down
```

单容器先拉取镜像，再停止并暂存旧容器；新容器就绪后移除旧容器，失败则恢复旧名称与运行状态。镜像内应配置 HEALTHCHECK，或提供 `--health-url`；两者均未配置时只能确认容器持续运行，不能证明业务可用。锁放在用户缓存中。

支持 `--env-file`、重复的 `--volume`、`--jvm` 和 `--profile`。Agent 可通过 `--agent-name`、`--agent-backend`、`--agent-jar` 设置；`CONTAINER_SKYWALKING_AGENT_JAR` 可覆盖镜像内默认路径。私有仓库优先使用已有 Docker 登录；可用环境变量 `REGISTRY_USER`、`REGISTRY_PASSWORD` 通过标准输入登录。凭据不写入脚本。

Compose 支持 build、up、down、restart、status、logs、cleanup；配置从指定目录发现。up 不先 down，restart 强制重建；down/cleanup 保留卷，显式 `--purge` 才删除当前项目的卷。不执行全局镜像或卷清理。Compose 更新没有自动恢复整个旧应用的保证，需配合项目备份策略。

兼容项目入口的 `SERVICE TAG NAME HOST_PORT CONTAINER_PORT JVM PROFILE AGENT BACKEND` 参数，以及直接 `up`、`down` 等 Compose 子命令。配置 Agent 参数时，镜像内必须提供相应 Agent 文件。
