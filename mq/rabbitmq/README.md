# RabbitMQ 一键部署脚本

使用 Docker 部署 [RabbitMQ](https://www.rabbitmq.com/)（带 management 管理插件）。

## 为什么选择 Docker 部署

RabbitMQ 依赖 Erlang，且版本耦合严格。使用官方 `rabbitmq:<version>-management` 镜像可以：

- 锁定 RabbitMQ 与 Erlang 版本组合，避免系统包依赖冲突
- 安装/启停/卸载流程简单且幂等，便于回滚
- 与本仓库其他二进制安装脚本区分开，适合作为快速交付的部署形态

## 功能

- `install`（默认）：创建并启动容器；容器已存在则复用/启动，不重复创建
- `start` / `stop` / `status`：容器生命周期管理
- `--check`：只读检查 Docker 就绪状态、容器状态与管理台可达性
- `--uninstall --yes`：停止并删除容器与数据卷（数据会丢失）

## 依赖

- Linux / macOS（需支持 Bash 3.2+）
- 已安装并运行的 Docker Engine / Docker Desktop
- 当前用户具备访问 Docker daemon 的权限
- 可选：`curl`（用于管理台 HTTP 健康探测）；`openssl` 或 `python3`（用于生成随机密码）

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `RABBITMQ_VERSION` | `3.13` | RabbitMQ 镜像版本，实际使用 `rabbitmq:<version>-management` |
| `RABBITMQ_PORT` | `5672` | AMQP 端口 |
| `RABBITMQ_MANAGE_PORT` | `15672` | 管理台端口 |
| `RABBITMQ_DEFAULT_USER` | `admin` | 管理员用户名 |
| `RABBITMQ_DEFAULT_PASS` | （空） | 管理员密码；未设置时首次安装随机生成并打印一次，不写入任何文件 |

## 用法

```bash
# 安装（默认）
bash mq/rabbitmq/rabbitmq.sh
bash mq/rabbitmq/rabbitmq.sh install

# 指定版本/端口/账号密码
RABBITMQ_VERSION=3.13 RABBITMQ_DEFAULT_USER=admin RABBITMQ_DEFAULT_PASS="${RABBITMQ_DEFAULT_PASS:?请设置密码}" \
  bash mq/rabbitmq/rabbitmq.sh install

# 启停与状态
bash mq/rabbitmq/rabbitmq.sh start
bash mq/rabbitmq/rabbitmq.sh stop
bash mq/rabbitmq/rabbitmq.sh status

# 只读检查（不做任何修改）
bash mq/rabbitmq/rabbitmq.sh --check

# 卸载（会删除容器与数据卷，数据丢失）
bash mq/rabbitmq/rabbitmq.sh --uninstall --yes
```

## 部署细节

- 镜像：`rabbitmq:<RABBITMQ_VERSION>-management`
- 容器名：`rabbitmq`
- 数据卷：`rabbitmq_data`（挂载到容器 `/var/lib/rabbitmq`）
- 端口映射：`5672`（AMQP）、`15672`（管理台）
- 重启策略：`--restart=always`
- 健康检查：安装后等待容器 `healthy`（或 running）并探测 `http://127.0.0.1:15672`，最长 30 秒

## 验证方式

```bash
# 脚本状态检查
bash mq/rabbitmq/rabbitmq.sh --check

# Docker 侧确认
docker ps --filter name=rabbitmq
docker volume ls --filter name=rabbitmq_data

# 管理台
# http://127.0.0.1:15672
```

## 卸载方式

```bash
bash mq/rabbitmq/rabbitmq.sh --uninstall --yes
```

卸载会删除容器 `rabbitmq` 和数据卷 `rabbitmq_data`，队列、消息、用户与配置数据将一并丢失，执行前请确认已备份。
