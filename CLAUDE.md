# CLAUDE.md

本文件只保留最必要的入口信息，完整协作规范以 [AGENTS.md](AGENTS.md) 为准；两份文件冲突时以 AGENTS.md 为准。

## 仓库是什么

面向运维与开发的 Bash 自动化脚本集合：系统初始化、中间件部署、监控告警、安全加固、CI/CD、AI 工具链管理。所有脚本按领域分目录（`os/`、`network/`、`web-server/`、`mq/`、`database/`、`docker/`、`java/`、`ai/` 等）。

必须同时兼容 Linux（CentOS / Ubuntu / Debian / Rocky / Alma / RHEL）与 macOS，并兼容 Bash 3.2+（macOS 自带版本）。文档、注释、日志、提交信息统一使用中文。

## 常用命令

```bash
bash <领域>/<工具>/<脚本>.sh          # 直接运行，无构建系统
bash java/jdk/jdk.sh                 # 示例：安装 JDK
bash ai/ai-hub.sh                    # AI 工具链统一入口
cd ai && make check                  # AI 配置离线静态检查
shellcheck <脚本>                     # 可选静态检查（brew/apt 安装）
```

没有统一测试框架，验证方式：`bash -n` 语法检查 + `--help` / `--check` 实跑。

## 写脚本前必读

AGENTS.md 的第 2、3、4 节定义了目录结构、脚本命名（`install-<工具>.sh` / `<工具>.sh` / `install.sh` 的取舍）、脚本骨架、必须遵守的 14 条规则，以及新增脚本的完整步骤。不要凭记忆写，先读一遍。

要点摘要：

- 一个工具一个目录，目录内必须有 `README.md`
- 脚本必须 `set -euo pipefail` + `error_exit` + `trap`，日志函数写时间戳
- 路径用 `BASH_SOURCE` 推导，不写死个人绝对路径，不硬编码密码
- 安装类要幂等、锁版本、装完自检，支持 `--check` 与 `--yes`
- 改动行为前先读实现与该目录 `README.md`

## AI 子系统

`ai/ai-hub.sh` 是唯一入口，`ai/conf/` 是控制面（工具/MCP/Skill 的 JSON），`ai/<工具名>/<工具名>.sh` 是实现面，公共库在 `ai/lib/`（新增模块需注册到 `loader.sh`）。细节见 AGENTS.md 第 5 节。
