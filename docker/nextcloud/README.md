# Nextcloud

Docker Compose 部署 Nextcloud 私有云盘（单容器，SQLite）。

## 依赖

- Docker（daemon 可用）
- `docker compose` 或 `docker-compose`

## 用法

```bash
bash nextcloud.sh install       # 生成编排并启动（默认）
bash nextcloud.sh status        # 查看状态
bash nextcloud.sh --check       # 只读检查
bash nextcloud.sh stop          # 停止
bash nextcloud.sh --uninstall --yes
NC_PORT=8082 bash nextcloud.sh install
```

访问地址：`http://127.0.0.1:${NC_PORT}`，首次访问时设置管理员密码。

## 验证

```bash
docker ps --filter name=nextcloud
curl -I http://127.0.0.1:8081
```

## 卸载

```bash
bash nextcloud.sh --uninstall --yes
```

默认保留 `${NC_DATA_DIR}`；如需彻底清理手动删除该目录。
