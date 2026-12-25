# Swagger UI 部署脚本

## 用途

使用 Docker 部署 Swagger UI，用于本地查看和调试 OpenAPI/Swagger 文档。支持安装、启停、状态检查与卸载。

## 依赖

- Docker（`docker` 命令可用且 daemon 已启动）
- 可选：`curl` 或 `wget`（用于安装后的 HTTP 健康检查）
- 可选：`ss` / `netstat` / `lsof`（用于端口占用检测）

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `SWAGGER_UI_VERSION` | `v5.17.14` | `swaggerapi/swagger-ui` 镜像版本标签 |
| `SWAGGER_UI_PORT` | `8080` | 宿主机映射端口（容器内为 8080） |
| `SWAGGER_UI_SPEC_URL` | `https://petstore.swagger.io/v2/swagger.json` | 默认加载的 OpenAPI 文档地址（通过 `SWAGGER_JSON_URL` 传入容器） |

## 用法

```bash
# 安装并启动（默认动作）
bash web-server/swagger-ui/swagger-ui.sh install

# 指定端口与 OpenAPI 文档地址
SWAGGER_UI_PORT=18080 \
SWAGGER_UI_SPEC_URL=https://example.com/openapi.json \
bash web-server/swagger-ui/swagger-ui.sh install

# 启动已存在的容器
bash web-server/swagger-ui/swagger-ui.sh start

# 停止容器
bash web-server/swagger-ui/swagger-ui.sh stop

# 查看状态
bash web-server/swagger-ui/swagger-ui.sh status

# 仅检查（只读，不做任何变更）
bash web-server/swagger-ui/swagger-ui.sh --check

# 卸载（需明确确认）
bash web-server/swagger-ui/swagger-ui.sh --uninstall --yes
```

## 验证方式

```bash
# 脚本语法检查
bash -n web-server/swagger-ui/swagger-ui.sh

# 查看帮助
bash web-server/swagger-ui/swagger-ui.sh --help

# 只读检查（不安装、不启动）
bash web-server/swagger-ui/swagger-ui.sh --check
```

安装后可进一步验证：

```bash
docker ps --filter name=swagger-ui
curl -I http://127.0.0.1:8080
```

浏览器访问：`http://127.0.0.1:8080`（或你设置的 `SWAGGER_UI_PORT`）。

## 卸载方式

```bash
bash web-server/swagger-ui/swagger-ui.sh --uninstall --yes
```

卸载会停止并删除 `swagger-ui` 容器，不会删除 Docker 镜像；如需清理镜像可手动执行 `docker rmi swaggerapi/swagger-ui:<版本>`。

## 说明

- 安装后脚本会最多等待 30 秒轮询 HTTP 就绪状态；若超时仅给出提示，不会回滚已创建的容器。
- 当 Docker 未安装或 daemon 未运行时，`--check` 会优雅提示并返回非 0（便于脚本化判断），不会崩溃。
- 脚本为运维环境搭建用途，不包含任何渗透/漏洞扫描能力。
