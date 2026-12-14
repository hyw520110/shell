# Skills 配置目录

本目录保存可复用的 AI Agent Skills。`ai-hub.sh` 会扫描这里的 JSON 配置，并根据每个 Skill 自己声明的 `scenarios`、`tags` 和依赖关系进行批量配置。

## 新增 Skill

复制模板：

```bash
cp _template.json <skill-id>.json
```

必须填写：

| 字段 | 说明 |
|------|------|
| `id` | Skill 唯一标识，建议与文件名一致 |
| `name` | 显示名称 |
| `description` | Skill 能力、适用场景和预期输出 |
| `category` | 分类 |
| `scenarios` | 所属场景，必须来自 `../../global.json.scenarios` |
| `tags` | 标签数组，用于按标签批量配置 |
| `homepage` 或 `repository` | 官方主页或 GitHub 仓库链接 |
| `dependencies` | 依赖的 MCP、系统命令或外部服务 |

依赖 MCP 示例：

```json
{
  "dependencies": {
    "mcp_servers": ["codegraph"],
    "system_commands": ["node", "npm"]
  }
}
```

`ai-hub.sh` 执行批量配置时会自动把 `dependencies.mcp_servers` 合并到目标工具的 MCP 配置中，避免只安装 Skill 但漏配 MCP。若依赖的 MCP 声明了 `requires_env` 且当前环境缺失，脚本会跳过该 MCP 并提示，避免目标 Agent 启动后出现 `Disconnected`。

## 原生技能包

需要编译工具或由官方安装器注册多项技能的包，通过 `native_installer` 声明相对 `ai/` 的脚本和支持的客户端：

```json
{"native_installer": {"script": "gstack/gstack.sh", "hosts": ["codex", "opencode"]}}
```

AI Hub 会调用该脚本的 `install/status --host <客户端> [--skills-dir <目录>]`，不渲染占位 `SKILL.md`，也不自动写入其他客户端。原生包不会随无 ID 的 `--sync-skills` 全量说明同步安装；需显式选择。

### gstack

交互入口：启动 `./ai/ai-hub.sh`，按 `s` 进入 Skills，找到 **Agent平台 → gstack**，空格勾选、回车，再选择 Codex 或 OpenCode。已安装后也可再次选择，为另一个客户端安装。

```bash
./ai/ai-hub.sh -s -i gstack codex opencode --dry-run
./ai/ai-hub.sh -s -i gstack codex opencode
bash ai/gstack/gstack.sh status --host codex
bash ai/gstack/gstack.sh update --host opencode
```

源码默认在官方示例使用的 `~/gstack`，可用 `GSTACK_INSTALL_DIR` 指定其他独立目录。首次下载优先调用仓库中的 `git/giter.sh clone`，复用代理探测、浅克隆和网络超时；缺失时尝试 PATH 中的 giter，最后回退 git clone。官方 setup 注册到客户端原生技能目录；Codex 独立 profile 使用对应的 `CODEX_HOME`，OpenCode 使用 `~/.config/opencode/skills`。默认 Core 技能、`gstack-` 前缀，不预下载浏览器，首次使用浏览器技能时由上游按需安装。Git 和 Bun 为运行依赖；Bun 缺失时由官方 setup 校验后安装。

在待处理项目目录启动客户端，再用 Codex 的 `$gstack-review` 或 OpenCode 的 `/gstack-review`。无需向各项目复制官方源码。Codex 为官方完整支持，OpenCode 为实验性支持；安装和更新均可能修改目标客户端的技能及 hooks，发布、推送和外部访问仍需遵循当前授权。卸载请使用该源码目录的官方 `bin/gstack-uninstall`，先阅读其提示和影响范围，避免误以为只卸载单个客户端。

安装/更新前至少保留 2 GiB 可用空间，避免依赖与本地工具编译中途耗尽磁盘。此阈值是 AI Hub 的预检查，并非官方最低系统要求。`status` 和 `--dry-run` 不受该阈值限制。

官方依据：[安装说明](https://github.com/garrytan/gstack#install)、[客户端适配](https://github.com/garrytan/gstack/blob/main/docs/hosts.md)。

### Understand Anything

`understand-anything.json` 通过 `native_installer` 调用 `ai/understand-anything/understand-anything.sh`，安装 Egonex-AI 官方技能。交互入口是 AI Hub 主菜单按 `s` → **研发/代码 → Understand Anything** → 勾选、回车 → 选择 Codex / OpenCode。

```bash
# 从运维仓库根目录执行；可先加 --dry-run 查看计划
./ai/ai-hub.sh -s -i understand-anything codex
./ai/ai-hub.sh -s -i understand-anything opencode

# 独立安装、状态、更新、卸载
bash ai/understand-anything/understand-anything.sh install --host codex
bash ai/understand-anything/understand-anything.sh status --host codex
bash ai/understand-anything/understand-anything.sh update --host codex
bash ai/understand-anything/understand-anything.sh uninstall --host codex

# 构建工具；需要 Node.js >=18.12 和 pnpm（或 corepack）
bash ai/understand-anything/understand-anything.sh build

# 分析明确指定的项目或子目录；调用模型并生成项目图谱
bash ai/understand-anything/understand-anything.sh analyze --host codex --project /path/to/project --language zh
bash ai/understand-anything/understand-anything.sh analyze --host opencode --project /path/to/project --exclude 'images/**,dist/**' --dry-run

# 可视化已有图谱；前台服务，仅监听本机，Ctrl+C 停止
bash ai/understand-anything/understand-anything.sh dashboard --project /path/to/project --port 5173
```

源码使用官方默认目录 `~/.understand-anything/repo`，`UA_DIR` 可指定其他独立绝对目录；优先通过 `giter clone` 浅克隆，更新采用 fast-forward，本地修改或非官方 origin 会阻止覆盖。注册方式沿用上游技能目录及运行链接，改用客户端独立目录：Codex 的 `${CODEX_HOME:-~/.codex}/skills`、OpenCode 的 `~/.config/opencode/skills`，避免官方默认共享 `~/.agents/skills` 时安装一个客户端同时影响其他客户端。`--skills-dir` 可显式指定目标；Codex 的 AI Hub profile 目录会映射到对应原生 `skills` 根目录。已有真实文件或其他来源链接会阻止安装，不强制覆盖。

安装只注册原生技能，不执行全库分析、不安装 Git 自动更新钩子或常驻 MCP；它不会把整个项目转换为运行时自动化系统。卸载只移除当前目标中指向本插件的链接，保留源码、共享运行链接、项目图谱及其他客户端。客户端中可使用 Codex 的 `$understand`、`$understand-dashboard` 等技能；OpenCode 也可直接要求“使用 understand 技能分析当前项目”。

`analyze` 默认中文、增量分析，追加排除 `target/node_modules/logs/.git`，`--full` 明确触发全量分析。脚本先构建 core，再调用已登录的客户端；首次分析可能消耗较多 Token，代码内容会交由所选客户端/模型处理。图谱写在指定项目 `.ua/`，已有 `.understand-anything/` 时沿用；不会把子目录或 worktree 的输出自动转移到父仓库。遵守项目 AGENTS.md；禁止把客户端退出成功当作语义分析全部正确，脚本仅检查 JSON 的 nodes/edges 结构，并提示增量无变化。未经分析的项目不能直接启动仪表盘。

`build/analyze/dashboard` 至少需要 2 GiB 空间用于依赖和编译；仅注册技能需 512 MiB。这些是 AI Hub 的预检查阈值。依赖按上游锁文件安装，不修改业务项目依赖；不自动全局安装 Node/pnpm。仪表盘使用上游 Vite 服务和访问令牌机制，端口冲突直接失败，不结束占用进程。

官方依据：[仓库与功能说明](https://github.com/Egonex-AI/Understand-Anything)、[安装脚本](https://github.com/Egonex-AI/Understand-Anything/blob/main/install.sh)。

## 场景规则

不要在 `global.json` 里维护某个场景包含哪些 Skills。新增 Skill 时在自己的配置里声明：

```json
{
  "scenarios": ["coding", "productivity"]
}
```

这样新增能力只需要维护一个配置文件。

## 可选和实验项

默认批量配置会跳过：

- `optional=true`
- `experimental=true`

适合用于需要 API Key、外部服务、手工安装或当前稳定性不足的 Skill。

## 验证

`ai-hub.sh` 的批量配置会内置验证：

- JSON 格式是否合法。
- 是否缺少 `id/name/description/category/tags/scenarios`。
- `tags` 是否存在大小写/别名不规范；常用英文缩写统一写为 `PRD`、`UI`、`UX`、`API`、`PDF`、`MCP`、`GitHub`、`SSH`、`OCR`。
- `scenarios` 是否引用了未注册场景。
- `dependencies.mcp_servers` 是否引用了不存在的 MCP 配置。
- 是否缺少 `homepage`、`repository` 或 GitHub 链接。
