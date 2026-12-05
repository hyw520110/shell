# FreeLLMAPI 运维入口

程序安装目录默认 `~/freellmapi`，可用 `install.sh --dir DIR` 修改。仓库只保存安装和服务操作入口；安装器及服务入口均拒绝把运维仓库、其祖先目录、根目录或用户主目录本身作为部署目录。

```bash
bash ai/freellmapi/service.sh start --dir ~/freellmapi --dry-run
bash ai/freellmapi/service.sh stop --dir ~/freellmapi
bash ai/freellmapi/service.sh status
```

`start.sh`、`stop.sh` 保留为 `service.sh` 的软链接，分别默认启动和停止。支持旧的 `start.sh DIR`、`stop.sh DIR`，也支持统一的 `service.sh ACTION --dir DIR`。`--dry-run` 不调用 Docker 或 Git，不创建目录。

Compose 优先使用 `docker compose`，否则使用 `docker-compose`。服务命令要求目标目录已安装并包含 Compose 配置；不会自动在当前仓库生成 `.env` 或启动容器。update 在指定安装目录执行 Git 更新并重建服务。
