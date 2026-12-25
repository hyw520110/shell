# Portainer CE 一键部署脚本

使用 Docker 部署 [Portainer CE](https://www.portainer.io/) 容器管理面板。

## 功能

- `install`（默认）：部署 Portainer CE 容器
- `--check`：只读检查 Docker 就绪状态、容器状态与访问地址
- `--uninstall --yes`：停止并删除容器与数据卷（数据会丢失）

脚本为幂等设计：容器已运行时再次安装会直接返回；容器存在但已停止时会自动启动。

## 依赖

- Linux / macOS（需支持 Bash 3.2+）
- 已安装并运行的 Docker Engine / Docker Desktop
- 当前用户具备访问 Docker daemon 的权限

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `PORTAINER_VERSION` | `lts` | Portainer CE 镜像标签 |
| `PORTAINER_PORT` | `9443` | HTTPS 访问端口（映射到容器 9443） |
| `PORTAINER_HTTP_PORT` | `9000` | HTTP 访问端口（映射到容器 9000，设为空字符串可不映射） |

## 用法

```bash
# 安装（默认）
bash docker/portainer/portainer.sh
bash docker/portainer/portainer.sh install

# 指定版本/端口
PORTAINER_VERSION=lts PORTAINER_PORT=19443 bash docker/portainer/portainer.sh install

# 只检查状态（不做任何修改）
bash docker/portainer/portainer.sh --check

# 卸载（会删除容器与数据卷，数据丢失）
bash docker/portainer/portainer.sh --uninstall --yes
```

## 部署细节

- 镜像：`portainer/portainer-ce:<PORTAINER_VERSION>`
- 容器名：`portainer`
- 数据卷：`portainer_data`（挂载到容器 `/data`）
- Docker Socket：`/var/run/docker.sock:/var/run/docker.sock`
- 重启策略：`--restart=always`
- 端口映射：`9443`（HTTPS，必映射）、`9000`（HTTP，可选）

## 验证方式

```bash
# 脚本状态检查
bash docker/portainer/portainer.sh --check

# Docker 侧确认
docker ps --filter name=portainer
docker volume ls --filter name=portainer_data

# 浏览器访问
# https://127.0.0.1:9443
```

首次访问需在浏览器中完成管理员账号初始化。

## 卸载方式

```bash
bash docker/portainer/portainer.sh --uninstall --yes
```

卸载会删除容器 `portainer` 和数据卷 `portainer_data`，Portainer 的用户、环境配置与历史数据将一并丢失，执行前请确认已备份。
