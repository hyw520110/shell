# Mattermost

Docker Compose 部署 Mattermost 团队沟通平台（Postgres + Mattermost）。

## 依赖

- Docker（daemon 可用）
- `docker compose` 或 `docker-compose`

## 用法

```bash
bash mattermost.sh install      # 生成编排并启动（默认）
bash mattermost.sh status       # 查看状态
bash mattermost.sh --check      # 只读检查
bash mattermost.sh stop         # 停止
bash mattermost.sh --uninstall --yes
MM_PORT=8066 MM_DATA_DIR=/opt/mattermost bash mattermost.sh install
```

首次安装会随机生成 Postgres 密码并写入数据目录的 `.env`（权限 600）。
访问地址：`http://127.0.0.1:${MM_PORT}`。

## 验证

```bash
docker ps --filter name=mattermost
curl -I http://127.0.0.1:8065
```

## 卸载

```bash
bash mattermost.sh --uninstall --yes
```

默认保留 `${MM_DATA_DIR}`；如需彻底清理手动删除该目录。
