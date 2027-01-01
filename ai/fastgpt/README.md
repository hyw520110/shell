# fastgpt

FastGPT 知识库平台部署脚本（docker compose 最小组合：mongo + pgvector + minio + fastgpt）。

## 用途

- 一键生成 compose 并启动 FastGPT，默认只监听 `127.0.0.1`
- 支持 `start` / `stop` / `status` / `--check` / `--uninstall`
- 幂等：compose 内容一致不重写；容器已运行则 `start` 只提示

## 依赖

- Docker 与 Docker Compose v2
- `curl`（健康检查，可选）

## 用法

```bash
bash ai/fastgpt/fastgpt.sh                 # 安装并启动
bash ai/fastgpt/fastgpt.sh --check         # 只读检查
bash ai/fastgpt/fastgpt.sh status
bash ai/fastgpt/fastgpt.sh stop
bash ai/fastgpt/fastgpt.sh --uninstall --yes
bash ai/fastgpt/fastgpt.sh --uninstall --yes --purge-data
```

## 环境变量

- `FASTGPT_VERSION`：镜像版本，默认 `v4.9.0`
- `FASTGPT_PORT`：Web 端口，默认 `3000`
- `FASTGPT_DATA_DIR`：数据目录，默认 `${HOME}/.fastgpt`

## 验证方式

```bash
bash -n ai/fastgpt/fastgpt.sh
bash ai/fastgpt/fastgpt.sh --help
bash ai/fastgpt/fastgpt.sh --check
curl -I http://127.0.0.1:3000
```

## 卸载方式

```bash
bash ai/fastgpt/fastgpt.sh --uninstall --yes
```

默认保留 `${FASTGPT_DATA_DIR}`；加 `--purge-data` 才会删除数据。

## 注意事项

- 部署前提供 `FASTGPT_ADMIN_PASSWORD`、`FASTGPT_MINIO_PASSWORD`、`FASTGPT_PG_PASSWORD`，分别用于管理、对象存储和数据库。
- 数据库/minio 口令为初始化默认值，生产使用请修改后再启动
- 仅监听 `127.0.0.1`，需要外网访问请自行加反向代理与鉴权
