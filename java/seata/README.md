# Seata

Apache Seata 分布式事务服务端的安装与管理脚本。

## 唯一安装入口

```bash
bash java/seata/bin/install-seata.sh [选项]
```

`java/java-env-setup.sh` 的「Seata」菜单项也指向该脚本。历史上根目录还有一个同名的
`install-seata.sh`（2.0.0、运行时自生成 docker-compose 配置），两套实现长期重复，现已合并删除——
目录中只保留 `bin/install-seata.sh` 这一套实现。

## 主要参数

| 参数 | 说明 | 默认值 |
|---|---|---|
| `-d, --dir PATH` | 安装目录 | `~/seata` |
| `-w, --download-dir PATH` | 安装包下载目录 | `~/Downloads` |
| `-v, --version VERSION` | Seata 版本 | `2.5.0` |
| `-u, --uninstall` | 卸载 Seata | — |
| `-s, --service` | 安装 systemd 自启动服务（Linux） | false |
| `-n, --naming-server` | 同时启动 seata-namingserver | false |
| `-f` | 强制覆盖已存在的安装目录 | false |
| `-ct, --config-type TYPE` | 配置中心：`file,nacos,consul,apollo,etcd3,zookeeper` | `file` |
| `-rt, --registry-type TYPE` | 注册中心：`file,nacos,eureka,redis,zk,consul,etcd3,sofa` | `file` |
| `-st, --store-type TYPE` | 存储方式：`file,db,redis` | `file` |
| `--db-host / --db-port / --db-user / --db-password / --db-database` | `db` 存储时的数据库连接信息 | — |
| `-x, --debug` | 调试模式（关闭 `set -e`，输出详细过程） | false |
| `-h, --help` | 显示完整帮助 | — |

## 安装内容

安装器从 Apache 镜像 / 官方 Release 下载二进制包，解压到 `$INSTALL_DIR`，再把本目录的模板同步过去
（`rsync --ignore-existing`，不覆盖已存在的服务端文件）：

| 文件 | 作用 |
|---|---|
| `docker-compose.yml` | `seata-server` + `mysql-server` 的 Compose 编排（镜像 `seataio/seata-server:2.5.0`） |
| `.env` | `SEATA_PORT`、`STORE_MODE`、`MYSQL_*`、`REGISTRY_TYPE`、`CONFIG_TYPE` 等变量；安装时会按 `-st/-ct/-rt/--db-*` 参数回写 |
| `bin/common.sh` | 公共函数库（日志、颜色、Docker Compose 命令探测等） |
| `bin/start.sh` | 启动脚本，支持 `auto`/`docker`/`host` 运行模式与 `--with-namingserver` |
| `bin/stop.sh` | 停止脚本，支持 `-f` 强制 |

安装完成后会自动调用 `$INSTALL_DIR/bin/start.sh` 启动服务（`main()` 中 `START_SCRIPT_PATH` 指向它）。
修改仓库内的模板即可影响后续安装。

## 常用示例

```bash
# 默认安装（官方二进制包 + 模板）
bash java/seata/bin/install-seata.sh

# 指定目录与版本，强制覆盖
bash java/seata/bin/install-seata.sh -d /opt/seata -v 2.5.0 -f

# Nacos 作为配置/注册中心，数据库存储
bash java/seata/bin/install-seata.sh -ct nacos -rt nacos -st db \
    --db-host 127.0.0.1 --db-user root --db-password xxx

# 安装并注册 systemd 服务
bash java/seata/bin/install-seata.sh -s

# 卸载（停止服务并删除安装目录）
bash java/seata/bin/install-seata.sh --uninstall -d /opt/seata
```

## 合并后的迁移说明

原根目录 `install-seata.sh` 的能力由本脚本 + 仓库内 `docker-compose.yml` / `.env` 模板承接：

- **端口**：改 `.env` 的 `SEATA_PORT`（原脚本的 `--port` 参数不再提供）。
- **控制台 / MySQL / Redis**：改 `docker-compose.yml` 与 `.env`。原脚本运行时生成的 compose 含 redis 服务，
  仓库模板未包含；需要时手动在模板里补一个 service。
- **试运行**：原 `--dry-run` 不再提供；`-x --debug` 可输出详细过程，但不会跳过实际安装。
- **非交互**：stdin 不是终端时（例如 `java-env-setup.sh` 批量安装），若安装目录已存在会默认继续而不阻塞；
  需要覆盖请显式传 `-f`。
- **卸载**：`--uninstall` 会停止服务、移除 systemd 单元并删除安装目录；菜单的卸载逻辑也走这个参数。
