# GitLab 运维

源码保存在本目录，安装、配置、数据和报表保存在仓库外。`bin/install-gitlab.sh` 负责安装，`bin/uninstall-gitlab.sh` 负责卸载，`bin/GitLabAPI.sh` 负责只读仓库统计。

## 安装

```bash
bash cicd/gitlab/bin/install-gitlab.sh --help
bash cicd/gitlab/bin/install-gitlab.sh --mode docker --dir ~/gitlab --dry-run
sudo bash cicd/gitlab/bin/install-gitlab.sh --mode docker --dir /data/gitlab --domain git.example.com --port 8080 --ssh-port 2222
```

Docker 安装使用本目录的 `docker-compose.yml` 模板，运行文件和 `.env` 写入指定安装目录；分发安装器时同时分发模板。密码不在终端显示，Docker 实例凭据保存在权限受限的 `.env` 中。主机模式使用 Linux Omnibus 包和系统配置目录。帮助与预演不提权，不安装依赖。

实际服务操作在安装目录进行：

```bash
cd /data/gitlab
docker compose up -d
docker compose ps
docker compose logs --tail 100 gitlab
```

模板同时定义 GitLab Runner。Runner 注册使用实例中创建的 Runner 认证信息；注册和备份恢复应根据实际 GitLab 版本操作。

## 卸载

```bash
bash cicd/gitlab/bin/uninstall-gitlab.sh --dir ~/gitlab --mode docker --dry-run
bash cicd/gitlab/bin/uninstall-gitlab.sh --dir ~/gitlab --mode docker
# 只有显式指定 --purge 才删除当前实例配置、数据和 Compose 数据卷
bash cicd/gitlab/bin/uninstall-gitlab.sh --dir ~/gitlab --mode docker --purge
```

默认保留配置与数据，`--keep-data` 可显式声明；`--force` 仅跳过确认。`--remove-images` 只处理当前 Compose 配置使用的镜像，不强制删除共享镜像，不全局匹配卷或容器。停止失败时不继续删除数据。主机模式需要 Linux/root，默认保留 Omnibus 配置与数据。

安装入口的 `--uninstall` 转发相同参数到卸载入口，使用同一套逻辑。卸载路径不能是根目录、用户主目录、运维源码目录或包含安装器源码的目录。

## 仓库统计

```bash
bash cicd/gitlab/bin/GitLabAPI.sh --url https://gitlab.example.com --dry-run
bash cicd/gitlab/bin/GitLabAPI.sh --url https://gitlab.example.com --token-file ~/.config/gitlab/report-token --output ~/reports/gitlab
```

需要 `curl` 和 `jq`；不自动安装依赖。Token 也可从 `GITLAB_TOKEN` 或 `PRIVATE_TOKEN` 读取，交互终端在缺少 Token 时隐藏输入。兼容位置参数 `URL [TOKEN]`，建议使用凭据文件或环境变量；Token 不写入报告或命令日志，凭据文件应仅允许当前用户读取。

仅调用项目和分支的 GET 接口，分页获取当前 Token 可见的全部项目和分支。单次请求默认超时 30 秒，自动重试一次；`--timeout`、`--max-pages` 可调整限制。分页超过上限、HTTP 错误或无效 JSON 均报错，不把无权限或请求失败误判为空仓库。

每次运行在输出父目录创建独立目录，包含：

- `projects.json`：项目元信息与完整分支列表。
- `summary.json`：生成时间、项目数、分支数及无分支项目数。
- `GitLab_result.html`：有分支的项目详情。
- `unoccupied_projects_lists.html`：无分支的项目。
- `report.zip`：安装了 zip 时生成；`--no-zip` 可关闭。

HTML 字段转义，不执行项目描述或分支名中的 HTML。失败会删除本次未完成报告，保留已有报告；默认输出到 `~/reports/gitlab`，拒绝输出到运维源码仓库。

参考：[项目 API](https://docs.gitlab.com/api/projects/)、[分支 API](https://docs.gitlab.com/api/branches/)、[REST 分页](https://docs.gitlab.com/api/rest/#pagination)。
