# AI CLI 配置文件 V2

## 目录结构

```
conf/
├── global.json              # 全局配置（代理、镜像、场景注册表、路径等）
├── tools/                   # 工具元数据（一级目录 = 一个分类）
│   ├── _template.json       # 新工具模板
│   ├── README.md
│   ├── 01-agent-AI客户端/           # 二级同样采用 NN-key-中文名称
│   │   ├── 01-cli-终端/
│   │   ├── 02-app-桌面应用/
│   │   └── 03-autonomous-自主智能体/
│   ├── 02-workbench-分析工作台/
│   ├── 03-builder-应用开发平台/
│   ├── 04-gateway-API网关/
│   ├── 05-runtime-推理引擎/
│   ├── 06-optimizer-上下文优化/
│   ├── 07-quality-质量与安全/
│   └── 08-utility-工具组件/
├── mcp/                     # 公共 MCP 服务器配置
│   ├── _template.json
│   ├── filesystem.json
│   └── ...
└── skills/                  # 公共 Skills 配置
    ├── _template.json
    ├── git.json
    └── ...
```

## 分类规则

`tools/` 的一级分类与客户端二级分类统一命名为 **两位编号-英文标识-中文分类名**，例如 `01-agent-AI客户端/01-cli-终端/`。两级菜单均按编号排序，显示“英文 中文”，不显示编号：

| 组成 | 作用 | 示例 |
|------|------|------|
| 两位编号 | 菜单显示顺序 | `01`、`08` |
| 英文标识 | 稳定的分类键，JSON 与代码中用于匹配 | `agent`、`utility` |
| 中文名称 | 与英文标识组合显示 | `agent AI客户端`、`cli 终端` |

分类、分类标题和客户端形态都由目录结构推导，**不再维护 `category` 字段或分类映射表**：

```text
conf/tools/01-agent-AI客户端/01-cli-终端/codex.json
  -> category=agent, cat_title=AI客户端, form=cli
conf/tools/08-utility-工具组件/httpx.json
  -> category=utility, cat_title=工具组件, form=""
```

- CLI、桌面应用和自主智能体统一归入 `01-agent-AI客户端`。二级目录 `01-cli-终端/`、`02-app-桌面应用/`、`03-autonomous-自主智能体/` 生成可聚焦的二级分类，默认选中第一个“cli 终端”。不显示“类型”或“all 全部”，列表不加类型徽章；分类上用左右键选择、向下或回车进入列表，Tab 可轮换二级分类，无需增加配置字段。
- `07-quality` 收纳测试、审查与安全工具；`06-optimizer` 收纳上下文 / Token 优化工具。
- 插件型资源不新增 `plugins/` 目录：上游为 Claude Code / Codex 插件时，按职责归入 `tools/`（安装管理）或 `skills/`（能力/提示词），用 `tags` 中的 `plugin` 标注即可。
- 加载器只扫描一级目录（`agent` 额外读取三个形态子目录），跳过 `_` 开头的模板，不递归扫描程序资源目录。

## 工具配置结构

每个工具配置文件包含：

| 字段 | 说明 |
|------|------|
| `id` | 默认由文件名推导；显式填写时作为全局唯一 ID，可与文件名不同（同名客户端配置通过 ID 区分） |
| `name` | 工具显示名称，省略时使用 ID |
| `description` | 工具描述 |
| `tags` | 标签数组 |
| `install` | 安装配置（支持多安装方式） |
| `update` | 更新配置 |
| `config` | 配置文件管理（view/edit/reset） |
| `commands` | 常用命令（start/version/login 等） |
| `status_check` | 状态检查命令列表 |
| `mcp_servers` | 该工具专属的 MCP 服务器定义 |
| `skills` | 该工具专属的 Skills 定义 |
| `recommended_extension_commands` | Skill 推荐扩展命令（如 draw.io CLI），只在安装 Skill/Bundle 时提示可选安装，不进入主菜单 |
| `references` | 引用公共 MCP/Skills |
| `notes` | 使用说明和注意事项 |

### OpenCode v2 配置约定

`tools/01-agent-AI客户端/01-cli-终端/opencode.json` 的 `config.path` 指向 `~/.config/opencode/opencode.json`（V2 路径）。脚本识别该路径后会把 MCP 写成 V2 的 `mcp.servers` 格式（`type: local` + 数组 `command` + `environment`），而不是旧版 `mcpServers`；Skills 写入 `~/.config/opencode/skills`，由 OpenCode 自动发现。ai-hub 不改动用户自己的 `opencode.jsonc`（可能含注释），OpenCode 会合并加载两个文件。

批量安装示例：

```bash
./ai/ai-hub.sh --batch-apply opencode --tags '浏览器' --dry-run   # 先看差异
./ai/ai-hub.sh --batch-apply opencode --tags '浏览器'             # 实际安装
```

## 场景配置机制

`global.json.scenarios` 只注册合法场景和展示策略，不再维护 MCP/Skills 显式清单。具体某个 MCP 或 Skill 属于哪些场景，由它自己的 `scenarios` 字段声明。

新增 MCP/Skill 时只需要维护对应配置文件：

- `mcp/<id>.json`
- `skills/<id>.json`

批量配置时，`ai-hub.sh` 会：

1. 扫描所有 MCP/Skill 配置。
2. 选择 `scenarios` 包含目标场景的条目。
3. 自动合并 Skill 的 `dependencies.mcp_servers`。
4. 跳过 `optional=true` 或 `experimental=true` 的默认启用项。
5. 先做结构校验；环境变量只在本次选中的 MCP 即将写入时检查。

如果某个 MCP 声明了 `requires_env` 但当前环境未设置，批量配置会跳过该 MCP，避免写入后在 AI Agent 中显示 `Disconnected`。可以通过“检查 MCP / Skills 配置”菜单主动查看全量环境变量警告。

## 公共 MCP 配置模板

复制模板：

```bash
cp mcp/_template.json mcp/<id>.json
```

必填字段：

| 字段 | 说明 |
|------|------|
| `id` | MCP 唯一标识，必须与文件名一致 |
| `name` | 显示名称 |
| `description` | 能力说明 |
| `category` | 业务分类（MCP/Skills 保留此字段，用于展示分组） |
| `scenarios` | 所属场景，必须来自 `global.json.scenarios` |
| `tags` | 标签数组，用于按标签配置 |
| `homepage` 或 `repository` | 官方主页或 GitHub 仓库链接 |
| `config.command` | MCP 启动命令 |

需要密钥的 MCP 应设置：

```json
{
  "optional": true,
  "requires_env": ["BRAVE_API_KEY"]
}
```

实验性或不稳定 MCP 应设置：

```json
{
  "experimental": true,
  "default_enabled": false
}
```

## 公共 Skill 配置模板

复制模板：

```bash
cp skills/_template.json skills/<id>.json
```

必填字段：

| 字段 | 说明 |
|------|------|
| `id` | Skill 唯一标识，必须与文件名一致 |
| `name` | 显示名称 |
| `description` | 使用场景和目标输出 |
| `category` | 业务分类 |
| `scenarios` | 所属场景，必须来自 `global.json.scenarios` |
| `tags` | 标签数组 |
| `homepage` 或 `repository` | 官方主页或 GitHub 仓库链接 |
| `dependencies` | 依赖的 MCP、系统命令或外部服务 |

如果 Skill 依赖已配置的 MCP：

```json
{
  "dependencies": {
    "mcp_servers": ["codegraph"]
  }
}
```

批量配置会自动把这些 MCP 合并到目标 AI Agent 配置中。若依赖的 MCP 声明了 `requires_env` 且当前环境缺失，脚本会提示并跳过该 MCP，本次仍会继续安装/配置 Skill。

## 添加新工具

1. 复制模板：`cp tools/_template.json tools/<NN-key-中文名>/new-tool.json`
2. 选择正确分类目录：`01-agent-AI客户端` / `02-workbench-分析工作台` / ... / `08-utility-工具组件`
3. 编辑配置文件，**不要写 `category`**；客户端放入 `01-agent-AI客户端/NN-key-中文名称/`，如 `01-cli-终端/`
4. 脚本实现放到 `ai/<id>/<id>.sh`，不添加 `tool-` / `mcp-` 前缀；省略安装/更新/卸载命令时加载器按该路径推导默认入口。同项目 CLI/MCP 共用脚本时，通过显式命令指定组件，例如 `bash ai/rtk/rtk.sh install mcp`
5. 验证格式：`jq '.' tools/<分类目录>/new-tool.json`
6. 运行 `./ai-hub.sh --validate` 校验 `id`、脚本引用与目录命名

## 变量替换

配置中使用 `{{variable}}` 语法：

| 变量 | 说明 |
|------|------|
| `{{npm_registry}}` | 从 global.json 读取 |
| `{{chrome_path}}` | 自动检测 Chrome 路径 |
| `{{github_token}}` | 用户输入 |
| `{{env.HOME}}` | 环境变量 |

## 加载逻辑

```
加载 global.json
  ├─ 解析全局配置
  ├─ 加载 scenarios 场景注册表
  ├─ 扫描 conf/tools/*/ 推导分类与菜单
  ├─ 加载 tools/ 下所有工具配置
  ├─ 加载 mcp/ 下所有公共 MCP
  └─ 加载 skills/ 下所有公共 Skills
```

## 元数据与实现分离

- `conf/` 只负责配置、策略与模板，不放 Bash 入口。
- JSON 调用的 Bash 实现统一放在 `ai/<工具名>/<工具名>.sh`，加载器按 `ai/<id>/<id>.sh` 推导默认入口，不保留 `scripts/` 兼容层：
  - 同一项目的工具与 MCP 合并为一个实现，通过组件参数区分。
  - 组件选择通过参数表达，例如 RTK 使用 `ai/rtk/rtk.sh <动作> cli|mcp|all`，默认只操作 CLI。
  - 多工具共用：`ai/python-mcp/python-mcp.sh`
- 带 Python 模块、模板等相对路径资源的完整程序保留目录结构（如 `ai/gateway/sub2api/`），Bash 入口直接放在同名工具目录。Ollama 的 Bash 管理代码统一在 `ai/ollama/ollama.sh`，`ai/ollama/` 同时保留文档和 Compose 资源。
