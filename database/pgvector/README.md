# pgvector 安装脚本

## 用途

为**已有 PostgreSQL** 安装 pgvector 向量扩展；或通过 Docker 运行 `pgvector/pgvector:pg16` 一体化镜像。

本脚本不负责安装 PostgreSQL 本体（Docker 模式除外）。

## 前置依赖

- 本机模式：已安装 PostgreSQL 与开发头文件（`pg_config`），建议有 `psql` 以便检查扩展；另需编译工具（`make`、C 编译器）或对应的系统包管理器（apt / dnf / yum / brew）。安装系统包通常需要 root 权限。
- Docker 模式：Docker（daemon 已运行，当前用户有权限访问）。
- 健康检查：`--check` 为只读操作，无需 root。

## 用法

在仓库根目录执行：

```bash
# 只读检查（本机 PostgreSQL 版本、vector 扩展状态、Docker 模式容器状态）
bash database/pgvector/pgvector.sh --check

# 本机模式：检测 pg_config，打印编译与包管理安装方式（默认不执行安装）
bash database/pgvector/pgvector.sh

# 本机模式：确认后执行对应系统包安装（非交互环境需同时设 PGVECTOR_CONFIRM=1）
bash database/pgvector/pgvector.sh --yes
PGVECTOR_CONFIRM=1 bash database/pgvector/pgvector.sh --yes

# Docker 模式：启动 pgvector/pgvector:pg16 容器
bash database/pgvector/pgvector.sh --docker install

# 指定端口与密码（密码不落盘；未指定时随机生成并仅打印一次）
PGVECTOR_PORT=15432 PGVECTOR_PASSWORD='你的强密码' \
    bash database/pgvector/pgvector.sh --docker install

# 卸载
bash database/pgvector/pgvector.sh --docker --uninstall --yes
bash database/pgvector/pgvector.sh --uninstall --yes   # 本机模式仅打印手动步骤
```

环境变量：

| 变量 | 说明 | 默认值 |
| --- | --- | --- |
| `PGVECTOR_VERSION` | Docker 镜像标签 | `pg16` |
| `PGVECTOR_PORT` | Docker 映射宿主机端口 | `5432` |
| `PGVECTOR_PASSWORD` | Docker 模式 `postgres` 用户密码 | 未设置则随机生成并打印一次（不落盘） |
| `PGVECTOR_CONFIRM` | 本机模式非交互确认开关（`1` 表示已人工确认） | 未设置 |

Docker 模式信息：
- 容器名：`pgvector`，数据卷：`pgvector_data`（挂载至 `/var/lib/postgresql/data`），重启策略 `--restart=always`
- 密码通过临时 `--env-file`（`chmod 600`）传入，命令结束后即清理，不落盘
- 启用扩展：`docker exec -it pgvector psql -U postgres -d postgres -c 'CREATE EXTENSION IF NOT EXISTS vector;'`

本机模式说明：脚本会打印源码编译（`make && make install`）以及 Ubuntu/Debian、CentOS/RHEL/Rocky/AlmaLinux、macOS(Homebrew) 三种包管理命令；只有附加 `--yes` 且经过显式确认后，才会执行对应系统的包安装，并随后执行只读检查。

## 验证方式

```bash
bash -n database/pgvector/pgvector.sh
bash database/pgvector/pgvector.sh --help
bash database/pgvector/pgvector.sh --check
bash database/pgvector/pgvector.sh --docker --check
```

`--check` 输出本机 PostgreSQL 版本、`SELECT extversion FROM pg_extension WHERE extname='vector'` 的结果；未安装 `psql` 时会给出提示。Docker 模式下还会输出容器状态、卷状态与容器内的版本信息；容器实际镜像与脚本锁定版本不一致时提示"版本漂移"。

## 卸载方式

- Docker 模式：`bash database/pgvector/pgvector.sh --docker --uninstall --yes` 会删除容器 `pgvector` 与数据卷 `pgvector_data`，数据将丢失，请先备份。
- 本机模式：`bash database/pgvector/pgvector.sh --uninstall --yes` 仅打印 `DROP EXTENSION` 与各包管理器/源文件卸载步骤，不自动修改系统。
