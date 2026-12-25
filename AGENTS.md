# 仓库协作规范

本文件是本仓库唯一的协作约定，人和 AI Agent 都必须遵守。新增脚本、修改脚本、提交代码前先读本文件。

## 0. 仓库边界（最高优先级）

本仓库只做**环境搭建与运维自动化**。安全测试类脚本由独立仓库 `~/workspace/security` 维护，**两边不重复、不交叉**：

| 内容 | 归属 |
| --- | --- |
| 漏扫 / 渗透 / 信息收集 / 漏洞验证（nuclei、nmap、nikto、zap、sqlmap、burp、ffuf、katana…） | `~/workspace/security` |
| 入侵防护与主机加固（fail2ban、clamav、waf、ossec、rkhunter、aide、lynis） | `~/workspace/security` |
| 代码/依赖安全（bandit、safety、semgrep、codeql、pip-audit、dependency-check） | `~/workspace/security` |
| 密钥与凭据管理（vault 等） | `~/workspace/security` |
| 环境安装、中间件部署、监控、备份、磁盘、CI/CD、AI 工具链 | 本仓库 |

执行规则：

1. **新增脚本前必须跨仓库查重**：`rg -l "<工具名>" ~/workspace/shell ~/workspace/security`。命中即不重复实现——要么在 security 仓库增强现有脚本，要么在本仓库只做"环境依赖安装"这一层并注明引用。
2. **本仓库 `os/security/`、`os/init/` 只保留既有系统初始化与加固脚本，冻结新增**。需要新的安全工具，去 security 仓库加。
3. **规范不跨仓库生效**：在 `~/workspace/security` 工作必须遵守它的 `AGENTS.md`（授权边界、Gate 门槛、扫描执行规范），本文件的安全类约束不替代它；反之亦然。
4. 两边共用的脚本（如 `adl` 下载器）按 PATH 查找，不复制副本、不互相引用相对路径。
5. 若历史原因出现重复（同一工具两个仓库都有），以 security 仓库为安全类唯一入口，本仓库删除重复实现，不反向合并。

## 1. 仓库定位与总原则

- 本仓库是面向运维工程师和开发人员的 Bash 自动化脚本集合：环境搭建、中间件部署、监控告警、安全加固、CI/CD、AI 工具链管理。
- 文档、脚本注释、日志文案、提交信息一律使用中文。
- 目标平台：Linux（CentOS / RHEL / Rocky / AlmaLinux / Ubuntu / Debian）与 macOS，必要时兼容 Windows WSL。
- 脚本必须兼容 **Bash 3.2+**（macOS 自带版本）：不使用 `declare -A`、`mapfile`、`${var^^}` 等 Bash 4 特性；确需关联数组时按 `ai/lib/assoc.sh` 的方式在 `_USE_ASSOC_ARRAY` 下降级。
- 不引入 Python / Node / 第三方二进制作为脚本运行前提；脚本内部可以调用 `jq`、`curl` 等常见命令行工具，但要在开头做存在性检查。
- 一个脚本只做一件事；宁可多个小脚本，也不要写一个"什么都能干"的巨型脚本。

## 2. 目录与文件命名

### 2.1 一级目录

按领域划分，目录名小写、短横线分隔（kebab-case），已存在的保持不变：

| 目录 | 职责 |
| --- | --- |
| `os/` | 系统初始化、磁盘、监控、安全、备份 |
| `network/` | 网络工具、代理、VPN、远程访问 |
| `web-server/` | Nginx / Apache / Caddy / OpenResty / HAProxy / Tengine |
| `middleware` 相关（`mq/`、`database/`、`bigdata/`、`apm/`、`monitor/`） | 中间件、数据库、大数据、监控 |
| `docker/`、`cicd/`、`java/`、`go/`、`node/`、`python/`、`rust/`、`php/` | 各语言与构建、容器、流水线 |
| `ai/` | AI 工具链（`ai/ai-hub.sh` 统一入口） |
| `ide/`、`editors/`、`git/`、`certs/`、`tts/`、`docs/` | IDE、编辑器、版本控制、证书、语音、文档 |

新增一级目录前先说明理由：能归入现有领域的，不新建目录。

### 2.2 工具子目录

- 一个工具一个目录：`<领域>/<工具名>/`，工具名用小写 kebab-case（如 `web-server/nginx/`、`ai/open-webui/`）。
- 同类工具可再分一层形态目录，如 `java/build-tools/maven/`、`os/disk/`、`os/init/`。
- 需要多个脚本协作（安装 + 启停 + 备份）时，把可执行脚本放在 `bin/` 下，目录根只留 `README.md` 与入口脚本，如 `sonarqube/bin/`、`git/gitea/bin/`。
- **每个工具目录必须有 `README.md`**，写清用途、依赖、用法、验证方式、卸载方式。
- 配置模板放 `conf/`，容器相关放 `docker/`（`Dockerfile`、`docker-compose.yml`），运行数据不入库。

### 2.3 脚本文件命名

| 动作 | 命名 | 示例 |
| --- | --- | --- |
| 安装 | `install-<工具名>.sh` | `install-nexus.sh` |
| 卸载 | `uninstall-<工具名>.sh` | `uninstall-gitlab.sh` |
| 配置 | `config-<工具名>.sh` | `config-nginx.sh` |
| 启动 / 停止 / 重启 | `start-<工具名>.sh`、`stop-<工具名>.sh`、`restart-<工具名>.sh` | `startup.sh`（同目录已有约定时沿用） |
| 状态 / 健康检查 | `status-<工具名>.sh`、`health-<工具名>.sh` | `health-redis.sh` |
| 备份 / 恢复 / 升级 | `backup-<工具名>.sh`、`restore-<工具名>.sh`、`upgrade-<工具名>.sh` | `backup-redis.sh` |
| 监控 | `monitor-<工具名>.sh` | `monitor-mysql.sh` |

例外规则（优先与同目录现有风格保持一致）：

1. **单脚本工具目录**：目录里只有一个脚本时用 `<工具名>.sh`，如 `sqlfluff/sqlfluff.sh`、`playwright/playwright-cli.sh`、`ai/<工具名>/<工具名>.sh`。
2. **动词名目录**：安装脚本用 `install.sh`，如 `database/tidb/install.sh`、`database/postgresql/install.sh`。
3. **部署类目录**：安装器与 `startup.sh` / `stop.sh` 并列时，保留 `install-<工具名>.sh` 前缀，因为"安装"和"运行"是两层，如 `docker/harbor/bin/harbor.sh`、`java/xxl-job/xxl-job.sh`。
4. 不新增无前缀的 `xxx.sh` 作为动词脚本（除上面三种情况），避免同一目录出现两种风格。

## 3. 脚本编写规范

### 3.1 标准骨架

```bash
#!/usr/bin/env bash
#
# 脚本名称: install-<工具名>.sh
# 功能说明: 一句话说明做什么、装到哪里、有哪些副作用
# 作者: <name>
# 日期: 2024-01-01
# 版本: 1.0.0
#
# 用法:
#   bash install-<工具名>.sh             安装
#   bash install-<工具名>.sh --check     仅检查状态
#   bash install-<工具名>.sh --uninstall 卸载
#
# 环境变量:
#   INSTALL_DIR  安装目录（默认 /usr/local/<工具名>）
#   VERSION      指定版本（默认脚本内锁定版本）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="${VERSION:-1.0.0}"

log_info()  { printf '[INFO]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log_warn()  { printf '[WARN]  %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_error() { printf '[ERROR] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
log_debug() { [[ "${DEBUG:-0}" == "1" ]] && printf '[DEBUG] %s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

error_exit() { log_error "$1"; exit 1; }
trap 'error_exit "脚本执行失败，行号: $LINENO"' ERR
```

### 3.2 必须遵守

1. **错误处理**：`set -euo pipefail` + `error_exit` + `trap ... ERR`；预期内的失败用 `|| true` 显式忽略并记日志。
2. **路径解析**：用 `BASH_SOURCE` 推导脚本自身目录，不假设 `pwd`，不写死 `/Users/<昵称>` 一类绝对路径；用户目录统一用 `${HOME}` 或 `~`。
3. **幂等性**：重复执行不产生副作用；已安装时应输出"已安装"并直接返回，而不是重复下载或覆盖配置。
4. **参数解析**：支持 `--help` / `-h`；破坏性操作（删除、覆盖、卸载）支持 `--yes` 跳过确认；支持 `--check` 只读检查。
5. **系统检查**：需要 root 的脚本调用 `check_root`；用 `check_os` 区分 RedHat 系 / Debian 系 / macOS；占用端口时用 `check_port` 提前报错。
6. **版本锁定与漂移提示**：下载类安装固定版本号并允许环境变量覆盖，不做"永远取最新"的隐式升级；`--check` 必须把已安装版本与脚本锁定版本**分别打印**，两者不一致时明确提示"版本漂移"，不得静默当作正常。
7. **可回滚**：安装中途失败必须清理已写入的文件或提示恢复方式；覆盖文件前先备份。
8. **健康检查**：安装结束后执行一次验证（`--version`、端口探测、HTTP 健康接口），失败要给出明确失败原因。
9. **临时文件**：`mktemp -d` 创建，`trap 'rm -rf "$TMP_DIR"' EXIT` 清理。
10. **敏感信息**：不硬编码密码、Token、密钥；从环境变量读取并在缺失时提示输入；生成的配置文件 `chmod 600`。
11. **下载容错**：优先 `curl -fL`（带 `--retry`），失败可回退 `wget`；下载后校验 HTTP 状态或文件大小，空文件视为失败。
12. **输出规范**：诊断和日志写 `stderr`，需要被 `jq`/脚本消费的结果写 `stdout`；支持机器读取时提供 `--json`（单行 JSON，stdout 只有 JSON）。
13. **非交互兼容**：被 `ai-hub.sh`、CI、其他脚本调用时不得等待键盘输入；检测到非 TTY 时自动采用默认值。
14. **退出码**：成功 0，参数错误 2，执行失败 1；不要用 `exit` 返回自定义大数字。

### 3.3 通用函数（按需复制，不强行抽公共库）

```bash
check_root() { [[ ${EUID} -eq 0 ]] || error_exit "此脚本需要 root 权限，请使用 sudo 运行"; }

check_os() {
    if [[ "$(uname -s)" == "Darwin" ]]; then OS="macos"; return 0; fi
    OS="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    case "$OS" in
        centos|rhel|rocky|almalinux|ubuntu|debian) ;;
        *) error_exit "不支持的操作系统: ${OS:-未知}" ;;
    esac
}

check_port() {
    local port="$1"
    (command -v ss >/dev/null 2>&1 && ss -tln | grep -q ":${port} ") && error_exit "端口 ${port} 已被占用"
    return 0
}

command_exists() { command -v "$1" >/dev/null 2>&1; }
```

注意：根目录下多个独立脚本各自维护日志函数是既定风格，不要在工具目录里再引用其他领域的脚本；只有 `ai/` 子系统有统一公共库 `ai/lib/`。

### 3.4 支持的安装模式

`binary`（下载二进制）、`package`（包管理器）、`source`（源码编译）、`docker`、`docker-compose`、`k8s`、`helm`、`standalone`。脚本开头注释要写明采用哪种模式。

## 4. 新增脚本的完整步骤

1. **先查边界与重复**：按第 0 节在 `~/workspace/shell` 与 `~/workspace/security` 两个仓库检索工具名，确认归本仓库且无现成实现。
2. 在 `docs/环境说明.md` 中确认该工具属于哪一类、优先级（P0 必须 / P1 推荐 / P2 可选）。
3. 选目录：沿用第 2 节的领域划分，优先放入已有目录。
4. 写脚本：按 3.1 骨架 + 3.2 规范，命名按 2.3。
5. 写 `README.md`：用途、依赖、用法示例、验证方式、卸载方式。
6. 自测：
   ```bash
   bash -n <脚本路径>          # 语法
   bash <脚本路径> --help      # 帮助
   bash <脚本路径> --check     # 只读状态检查
   ```
   有条件时在 Docker 容器里跑一次真实安装；**没有用户授权不得在本机真实安装或改系统配置**。
7. 更新根 `readme.md` 对应分类的表格行（目录、名称、说明、状态）。
8. 涉及 AI 工具的，同时补齐 `ai/conf/tools/<编号-分类>/<形态>/<工具>.json` 和 `ai/<工具>/<工具>.sh`（见第 5 节）。
9. 提交：`feat: 新增 <工具名> 安装脚本`。

## 5. AI 子系统（`ai/`）额外规范

- `ai/` 根目录只允许两个脚本：`ai-hub.sh`（统一入口）和 `setup-ai-provider.sh`。其他脚本必须放进 `ai/<工具名>/`。
- 双层结构：
  - 控制面 `ai/conf/`：纯数据。工具元数据 `conf/tools/<编号-分类>/<形态>/<工具>.json`，MCP 配置 `conf/mcp/`，Skill 配置 `conf/skills/`，根配置 `conf/global.json`。
  - 实现面 `ai/<工具名>/<工具名>.sh`：真正执行安装/更新/卸载的脚本。
- 工具 JSON 关键字段：`id`、`name`、`category`、`install.type`、`install.methods[]`（`command` / `check` / `uninstall`）、`update`、`config.operations`、`status_check`。
- 新增模块要注册到 `ai/lib/loader.sh`，加载顺序不可乱改（`utils.sh` 必须最先）。
- 复用 `ai/lib/utils.sh` 的日志与执行封装（`info_log`、`warn_log`、`error_log`、`success_msg`、`run_with_timeout`、`command_exists`、`expand_path`、`cleanup`），不要重复实现。
- 只读校验：`cd ai && make check`。

## 6. 文档规范

- `docs/` 用中文文件名，如 `docs/环境说明.md`、`docs/AI短视频.md`。
- 环境文档改动后，同步更新根 `readme.md` 的文档表格。
- 文档中的命令要可直接复制执行；示例路径用变量或相对路径，不写某台机器的绝对路径。
- 不新建 `README` 之外的说明性 Markdown 散落在各目录；统一放 `docs/` 或用目录内 `README.md`。

## 7. 验证与提交

- 语法检查：`bash -n <脚本>`；有 shellcheck 时再跑 `shellcheck <脚本>`（严重级别为 error 必须修）。
- 行为验证：至少验证 `--help`、`--check`，涉及安装的验证"重复执行只输出已安装"。
- 不提交：临时文件、下载缓存、`*.log`、本地绝对路径、个人密钥。
- 提交信息用 Conventional Commits 前缀 + 中文主题：
  `feat:`、`fix:`、`docs:`、`style:`、`refactor:`、`test:`、`chore:`
- 提交前确认 `git status` 只包含本次相关文件；推送需经用户确认。

## 8. 多 Agent 并行协作约定（Orca / 多 worktree）

**派活前**

- 先确认运行时就绪：`orca status`；再确认客户端可用与额度：`opencode --version` / `codex --version`。`codex` 有 usage limit，额度用尽会直接在终端报错失败（实测：提示恢复时间），必须准备备用客户端并当场切换。
- 规范先落 main 再建 worktree：`AGENTS.md` / `CLAUDE.md` 必须先提交，禁止"复制一份规范到 worktree"这种注入方式（复制品未提交，Agent 一旦 `git add -A` 就会把规范改动带进分支）。
- worktree 基于 `main` 而非 `origin/main`，避免拿不到本地规范与近期脚本。

**执行中**

- 一个任务一个 worktree，命名 `feat-*` / `fix-*` / `exp-*` / `review-*`，一次并行不超过 3 个。
- **文件归属**：每个 Agent 只改自己负责的工具目录（`<领域>/<工具名>/`）。共享文件（根 `readme.md`、`AGENTS.md`、`CLAUDE.md`、`docs/`、`ai/conf/global.json`、`ai/lib/*`）由集成方统一修改。
- 派活指令里必须写明：允许新建的路径、禁止修改的共享文件、禁止 `git push`、禁止真实安装/改系统、验收命令。
- 同一文件最多 2 个 Agent 并行；超过就串行排队。

**合并与收尾**

- 合并前工作区必须干净：`git status` 无暂存改动。index 里有暂存内容时 `git merge` 会直接失败（实测报"本地修改将被覆盖"），要先提交或撤回。
- 合并前独立复验：`bash -n`、`--help`、`--check`，不采信 Agent 自述"已完成"。
- 合并使用 `git merge --no-ff`（worktree 常基于 `origin/main`，`--ff-only` 会失败）。
- 合并后由集成方补 `readme.md` 索引行，并再跑一次全量语法检查。
- 立即 `orca worktree rm --force`，避免左侧工作区堆积。

## 9. 工具与 MCP / Skill 路由

### 9.1 代码结构分析（code-review-graph）

本仓库有代码知识图谱。先用图谱缩小范围，再读源码；图谱只是索引，源码才是事实。

- 探索代码：`semantic_search_nodes_tool`、`query_graph_tool`，不要一上来全仓库 grep。
- 影响面分析：`get_impact_radius_tool`、`get_affected_flows_tool`。
- 代码审查：`detect_changes_tool` + `get_review_context_tool`，不必通读整个文件。
- 关系查询：`query_graph_tool` 的 `callers_of` / `callees_of` / `imports_of` / `tests_for`。
- 架构问题：`get_architecture_overview_tool`、`list_communities_tool`。
- 重构辅助：`refactor_tool`（重命名、死代码）。
- 图谱自动跟随文件变更更新；图谱与源码冲突时以源码为准；图谱无结果只代表"未索引或不可静态分析"，不代表"不存在"。
- 改行为、数据库、迁移、重试、回退、兼容逻辑前，必须同时读实现脚本与该目录 `README.md` 的验证说明。

### 9.2 路由规则

- 文本搜索优先 `rg`；不要为搜索调用浏览器、OCR、Appium 或安全扫描 MCP。
- 代码结构分析工具只选一个并用到底：`code-review-graph`、`codegraph`、`gitnexus`、`graphify` 不重复调用。
- 上下文优化工具只选一个：`context-mode`、`headroom`、`token-savior`、`context-curator` 不叠加。
- 浏览器任务只选一个入口：`playwright`、`chrome-devtools`、`browser-use`；普通代码任务不用浏览器 MCP。
- `pentest-mcp`、`tscanplus`、`security-auditor` 及安全类 Skill，只有在用户明确授权目标与范围后才可调用。
- `appium` 仅用于移动端测试；`umi-ocr` 仅用于图像/PDF 文字识别；`next-ai-drawio` 仅用于图表交付。
- 涉及外部网络、文件上传、表单提交、数据修改或账号操作时，先说明目标、范围和副作用并请求确认。

## 10. 禁止事项

- 禁止在本仓库新增安全测试 / 漏扫 / 渗透 / 密钥管理类脚本（归 `~/workspace/security`，见第 0 节）。
- 禁止把密码、Token、私钥写进脚本或示例。
- 禁止 `rm -rf` 作用在未校验的变量上（先判空、再判不是 `/`）。
- 禁止未经确认执行 `git push --force`、`git reset --hard`、删除分支等破坏性操作。
- 禁止为通过检查而删除或弱化已有测试。
- 禁止把某个人的机器路径、内网 IP、私有仓库地址写死进脚本。
