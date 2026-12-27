# YApi

Docker Compose 部署 YApi 接口管理平台（MongoDB + YApi）。

## 依赖

- Docker（daemon 可用）
- `docker compose` 或 `docker-compose`

## 用法

```bash
bash yapi.sh install           # 生成编排并启动（默认）
bash yapi.sh status            # 查看状态
bash yapi.sh --check           # 只读检查
bash yapi.sh stop              # 停止
bash yapi.sh --uninstall --yes
YAPI_PORT=3001 bash yapi.sh install
```

首次安装会随机生成管理员密码并写入数据目录的 `.env`（权限 600），默认账号 `admin@admin.com`。
镜像版本默认锁定 `YAPI_VERSION=3.0.6`（mongo 固定 `6-alpine`），可用 `YAPI_VERSION=x.y.z bash yapi.sh install` 覆盖。
访问地址：`http://127.0.0.1:${YAPI_PORT}`。

## 验证

```bash
docker ps --filter name=yapi
curl -I http://127.0.0.1:3000
```

## 卸载

```bash
bash yapi.sh --uninstall --yes
```

默认保留 `${YAPI_DATA_DIR}`；如需彻底清理手动删除该目录。
