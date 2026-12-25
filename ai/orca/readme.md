# Orca 实战手册（ADE 多 Agent 协同）

## 1. Orca 是什么

Orca（stablyai，MIT）是一个 **ADE（Agent Development Environment）**：
把「仓库 / 隔离工作区 / 终端 / diff 审阅 / 可编排句柄」放在一起，用来跑多个 AI CLI Agent。

它**不是**"更好的终端"，也不是"Agent 之间自动对话"的工具。它的价值是：

- 让多个 Agent 在**互不干扰的目录**里并行干活
- 让"人"或"另一个 Agent"能通过 `orca` CLI **给指定终端派活、读结果**
- 把产物收敛成可比较的 diff，人工择优

> 本文以本仓库 `shell` 为示例（仓库名、分支名、`os/disk/disk-clean.sh` 都是例子）。换到别的仓库时，只需把示例里的仓库名与文件替换成实际值，命令本身不变。

## 2. 三个核心概念

```
仓库 repo: shell（唯一，= $REPO，分支 main）
│
├── worktree: main        → $REPO                （原目录）
├── worktree: ade-a       → $WS/shell/ade-a      （分支 <you>/ade-a）
└── worktree: ade-b       → $WS/shell/ade-b      （分支 <you>/ade-b）

每个 worktree 下可以开多个终端（terminal handle: term_xxx），
终端是 CLI 编排的最小单位：terminal send / read / wait / stop。
```

`REPO` / `WS` 在 §3 统一定义，仓库克隆到任何位置都适用。

要点：

- **worktree 不是新仓库**，是同一仓库的另一份检出，共享 git 历史、文件各自独立
- 左侧列表里"很多目录"= 很多 worktree，收尾要删
- 新建 worktree 的弹窗只有「仓库 / 名称 / Issue / 备注 / Create」，**没有 Agent 选择器**；Agent 是在工作区终端里手动启动的

```mermaid
graph TD
    R["仓库 repo: shell<br/>分支 main"] --> W1["worktree: main<br/>$REPO"]
    R --> W2["worktree: ade-a<br/>$WS/shell/ade-a"]
    R --> W3["worktree: ade-b<br/>$WS/shell/ade-b"]
    W1 --> T1["terminal<br/>term_xxx"]
    W2 --> T2["terminal<br/>term_yyy"]
    W3 --> T3["terminal<br/>term_zzz"]
    T1 --> A1["opencode / codex / agy / hermes"]
    T2 --> A2["Agent 进程"]
    T3 --> A3["Agent 进程"]
    CLI["orca CLI<br/>/usr/local/bin/orca"] -. "terminal send / read" .-> T1
    CLI -. "terminal send / read" .-> T2
    CLI -. "terminal send / read" .-> T3
```

## 3. 安装与一次性配置

```bash
bash ai/orca/orca.sh                 # 安装/升级（macOS <13.4 自动选 1.0.98）
bash ai/orca/orca.sh --check         # 只看状态
```

配置只在第一次需要：

```bash
# 在仓库根目录执行（下文所有命令都复用这两个变量，克隆到任意位置都适用）
REPO="$(git rev-parse --show-toplevel)"                       # 仓库根
WS="${ORCA_WORKSPACE:-$HOME/workspace/orca-worktrees}"        # worktree 存放根，与 Orca 设置一致
```

1. **注册 CLI**：设置 → General → Orca CLI → 打开 `Shell command`
   成功后得到 `/usr/local/bin/orca`，这是所有编排能力的入口
2. **工作区目录**：同一页 `Workspace Directory` 建议设为 `$WS`
   （默认 `~/orca/workspaces` 也行；**不要**设成仓库的上级目录，否则 worktree 会落进项目里污染 git）
3. **加仓库**：`orca repo add --path "$REPO"` 或左侧 Add Repo

```bash
orca status            # 运行时是否就绪
orca repo list         # 已注册仓库
orca worktree list     # 当前所有工作区
orca terminal list     # 当前所有终端（含 handle）
```

## 4. 六个典型场景

### 可用的 Agent 客户端

| 客户端 | 启动命令 | 非交互写法 | 凭证来源 | 注意 |
|---|---|---|---|---|
| opencode | `opencode` | `opencode run --auto "…"` | `~/.local/share/opencode/` 登录态或环境变量 Key | `opencode models` 可查可用模型 |
| codex | `codex` | `codex exec -s workspace-write "…"` | ChatGPT 登录（`~/.codex/auth.json`） | 有 usage limit，用尽会直接报错 |
| hermes | `hermes` | 交互式为主 | `~/.hermes/` 或环境变量（如 `DASHSCOPE_API_KEY`） | 依赖 shell 环境，GUI 启动可能读不到 |
| agy | `agy` | `agy`（交互） | 首次需 `agy login`（浏览器授权） | 未登录不会出现在可用列表 |

选哪个客户端不影响 Orca 的编排方式；优先选**当前额度可用**的那个。多 Agent 对照时建议不同客户端，避免同一额度互相挤占。

### 场景 0：只想看看状态（零风险）

```bash
orca status && orca worktree ps && orca terminal list
```

### 场景 1：单 Agent 改一处（大多数任务）

直接在 main 目录的终端里跑，不建 worktree：

```bash
cd "$REPO"
opencode            # 或 codex / agy / hermes
```

适合：小改、单人、改完自己看 diff。

### 场景 2：一个任务要隔离（防污染）

```bash
orca worktree create --repo name:shell --name feat-json
# 在左侧点开 feat-json → 终端里启动 Agent → 干完看 git diff
orca worktree rm --worktree path:$WS/shell/feat-json --force
```

适合：改动面较大、不想弄脏 main 的工作区。

### 场景 3：两个方案并行竞速

```bash
orca worktree create --repo name:shell --name plan-a
orca worktree create --repo name:shell --name plan-b
# 两边各启动不同客户端（如 plan-a 用 codex、plan-b 用 opencode），贴同一段需求
git -C $WS/shell/plan-a diff --stat
git -C $WS/shell/plan-b diff --stat
```

取舍原则：**同一文件最多 2 份并行**；同文件 10 份并行没有意义，只会互相覆盖。

### 场景 4：串行接力 A 改 B 审（质量要求高时）

推荐不同客户端：例如 **A = opencode**（实现）、**B = hermes 或 codex**（评审），这样评审视角不重叠。

```mermaid
sequenceDiagram
    autonumber
    participant H as 你 / orca CLI
    participant A as Agent A<br/>(worktree 实现)
    participant G as git diff
    participant B as Agent B<br/>(只读评审)
    participant M as main 分支
    H->>A: opencode run "实现 --json"
    A-->>G: 产出改动（diff --shortstat = 133+/4-）
    H->>B: 只读审查，禁止改文件
    B-->>H: 问题清单（口径/skip/fail/多编号）
    Note over B,G: 评审期间 diff 不变 = 确实只读
    H->>A: 按意见最小修复
    A-->>G: 修复后 183+/24-
    H->>G: 独立复验（bash -n / JSON / 非 JSON）
    H->>M: git merge --no-ff + 复验
    H->>H: worktree rm，菜单恢复干净
```

实测命令序列（本次真实跑过）：

```bash
# 1. A 实现（在 worktree 的 Orca 终端里）
orca terminal send --terminal <A的handle> --text 'opencode run --auto "$(cat /tmp/task.md)"' --enter

# 2. 把产物交给 B 只读评审（同一目录，新会话，明确禁止改文件）
orca terminal send --terminal <A的handle> --text \
  'opencode run "只读审查 git diff，禁止修改文件，只输出按严重度排序的问题清单"' --enter

# 3. A 按意见修复
orca terminal send --terminal <A的handle> --text 'opencode run --auto "按评审意见最小修复…"' --enter

# 4. 独立复验（不信任 Agent 自述）
bash -n os/disk/disk-clean.sh
./os/disk/disk-clean.sh --dry-run --run 1,15 --json | python3 -m json.tool
```

评审是否真的"只读"，看一个证据就够：

```bash
git -C <worktree> diff --shortstat    # 评审期间这个数字不变 = 没动文件
```

### 场景 5：远程编排（人不动，给 Agent 派活）

```bash
orca terminal list                                  # 拿 handle
orca terminal send --terminal <h> --text "跑测试" --enter
orca terminal read --terminal <h>                   # 读输出
orca terminal wait --terminal <h> --for exit --timeout-ms 600000
```

Agent 自己也能调用 `orca`（已在 PATH），因此"A 让 B 干活"是可行的，但需要你在需求里显式要求，Orca 不会自动交接。

### 场景 6：收尾（合并 + 清理）

```bash
# 1. 在 worktree 分支上提交
git -C <worktree> add <file> && git -C <worktree> commit -m "feat: …"

# 2. 合回 main（worktree 常基于 origin/main，ff 会失败，用 --no-ff）
cd "$REPO"
git stash push -m wip -- <有本地改动的文件>
git merge --no-ff <branch> -m "merge: …"
git stash pop

# 3. 双保险复验
bash -n <file> && <跑一次功能验证>

# 4. 删工作区（菜单恢复干净）
orca worktree rm --worktree path:$WS/shell/<name> --force
```

## 5. 一次完整实测（可直接对照）

任务：给 `os/disk/disk-clean.sh` 增加 `--json` 单行摘要输出，且不改变原有行为。

| 阶段 | 执行者 | 结果 | 证据 |
|---|---|---|---|
| 实现 | A（worktree `ade-a` + opencode） | 133 行新增 | `--run 28 --json` 解析出 `28 True` |
| 评审 | B（独立会话，只读） | 列出 4 类问题：释放量口径、skip 误计 fail、多编号 items 缺失、stdout 污染 | 期间 `diff --shortstat` 不变 |
| 修复 | A | 183+/24-，新增 `freed_human_from_kb`、`count_item_statuses` | `--run 1,28 --json` items 长度=2 |
| 合并 | 我（人工命令） | `--no-ff` 合入，零冲突 | `366b752 merge: …` |
| 复验 | 我 | 语法 + JSON + 非 JSON 输出 | 三条命令全过 |
| 收尾 | 我 | 删除 `ade-a`/`ade-b`，推送 | `366b752` 已 push |

## 6. 命名与清理规范

| 规则 | 说明 |
|---|---|
| 前缀即用途 | `feat-* / fix-* / exp-* / review-*`，左侧 Search 可筛 |
| 一任务一工作区 | 别在同一个 worktree 里混多个无关任务 |
| 同文件≤2 并行 | 再多就串行排队，避免无意义覆盖 |
| 合并即删除 | 已合回 main 的 worktree 立即 `worktree rm` |
| 定期巡检 | `orca worktree ps` 看全局，左侧 `All/PR/Status/Repo` 过滤 |

## 7. 命令速查

```bash
# 运行时
orca status / repo list / worktree ps / terminal list

# 工作区
orca worktree create --repo name:shell --name <n> [--base-branch main]
orca worktree show --worktree <sel>
orca worktree rm --worktree path:<abs> --force

# 终端编排
orca terminal send --terminal <h> --text "<cmd>" --enter
orca terminal read --terminal <h>
orca terminal wait --terminal <h> --for exit --timeout-ms <ms>

# 语音节点提示（本仓库）
./tts/tts-notify.sh info --text "开始第二阶段：评审"
./tts/tts-notify.sh complete --tool opencode
TTS_VERBOSE=true TTS_ASYNC=false ./tts/tts-notify.sh info --text "排查"
```

## 8. 选型决策图

```mermaid
flowchart TD
    S["要做一件事"] --> Q1{"改动大 或 不想弄脏 main？"}
    Q1 -- 否 --> M["main 目录直接跑 Agent"]
    Q1 -- 是 --> Q2{"有两个以上候选方案？"}
    Q2 -- 否 --> W["1 个 worktree"]
    Q2 -- 是 --> P["2 个 worktree 并行竞速"]
    W --> Q3{"需要质量把关？"}
    P --> Q3
    Q3 -- 是 --> RV["A 改 → B 只读审 → A 修"]
    Q3 -- 否 --> V["自己看 diff"]
    RV --> V
    V --> MG["合并 main（--no-ff）→ 删除 worktree"]
    M --> MG2["直接提交"]
```

## 9. 一句话结论

- **单任务**：直接 main，别折腾
- **要隔离**：开 1 个 worktree，干完就删
- **要对比**：开 2 个，比 diff 择优
- **要质量**：A 改 → B 只读审 → A 修 → 你复验
- **协同的本质**：隔离 + 可编排句柄 + 人工裁决，不是 Agent 自动互聊
