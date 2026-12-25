# Qdrant 部署脚本

## 用途

使用 Docker 部署 Qdrant 向量数据库（单容器 standalone 模式），提供安装、启动、停止、状态检查与卸载能力。

- 镜像：`qdrant/qdrant:v1.12.4`（可通过 `QDRANT_VERSION` 覆盖）
- 容器名：`qdrant`
- 端口：`6333`（HTTP）、`6334`（gRPC），可通过 `QDRANT_HTTP_PORT` / `QDRANT_GRPC_PORT` 覆盖
- 数据卷：`qdrant_storage`（挂载至 `/qdrant/storage`）
- 重启策略：`--restart=always`

## 依赖

- Docker（daemon 已运行，当前用户有权限访问）
- `curl`（安装后健康检查使用）；可选 `jq`（用于解析 collections 数量，缺失时降级为文本统计）

## 用法

在仓库根目录执行：

```bash
bash database/qdrant/qdrant.sh                 # 安装并启动（默认动作）
bash database/qdrant/qdrant.sh install         # 同上
bash database/qdrant/qdrant.sh start           # 启动已存在的容器
bash database/qdrant/qdrant.sh stop            # 停止容器
bash database/qdrant/qdrant.sh status          # 查看状态与 collections 数量
bash database/qdrant/qdrant.sh --check         # 只读状态检查
bash database/qdrant/qdrant.sh --uninstall     # 显示卷删除风险提示（不会执行）
bash database/qdrant/qdrant.sh --uninstall --yes  # 删除容器与数据卷（数据丢失）
```

自定义版本与端口：

```bash
QDRANT_VERSION=v1.12.4 QDRANT_HTTP_PORT=16333 QDRANT_GRPC_PORT=16334 \
    bash database/qdrant/qdrant.sh install
```

幂等说明：容器已存在时按当前状态输出或启动，不会重建容器，也不会删除已有数据卷。

## 验证方式

```bash
bash -n database/qdrant/qdrant.sh
bash database/qdrant/qdrant.sh --help
bash database/qdrant/qdrant.sh --check
```

安装后脚本会轮询 `http://127.0.0.1:<http_port>/healthz`（30 秒超时）。也可手工验证：

```bash
curl -fsS http://127.0.0.1:6333/healthz
curl -fsS http://127.0.0.1:6333/collections
```

`status` / `--check` 会输出 `health`、`collections_count`，以及已安装镜像与脚本锁定版本（不一致时提示"版本漂移"）。

## 卸载方式

```bash
bash database/qdrant/qdrant.sh --uninstall --yes
```

该操作会删除容器 `qdrant` 与数据卷 `qdrant_storage`，向量数据将永久丢失；请先自行备份。仅停止服务可使用 `bash database/qdrant/qdrant.sh stop`。
