<!-- code-review-graph MCP tools -->
## MCP Tools: code-review-graph

**This project has a knowledge graph. Start with the code-review-graph
MCP tools to narrow scope, then read the source.** The graph is cheaper than scanning files and
gives you structural context (callers, dependents, test coverage) that file search cannot.

### When to use graph tools FIRST

- **Exploring code**: `semantic_search_nodes_tool` or `query_graph_tool` instead of Grep
- **Understanding impact**: `get_impact_radius_tool` instead of manually tracing imports
- **Code review**: `detect_changes_tool` + `get_review_context_tool` instead of reading entire files
- **Finding relationships**: `query_graph_tool` with callers_of/callees_of/imports_of/tests_for
- **Architecture questions**: `get_architecture_overview_tool` + `list_communities_tool`

### Verify in the source

- Narrow scope with the graph, then read the source. Do not change code from graph output alone.
- For any non-trivial change, read the implementation and the relevant tests before concluding.
- Verify the exact source when touching behavior, database logic, migrations, retries, fallbacks,
  recovery, or compatibility code.
- When the graph and the source disagree, the source wins. The graph may be stale or may not
  model that relationship.
- An empty graph result can mean "not indexed" or "not statically visible", not "does not exist".

### Key Tools

| Tool | Use when |
| ------ | ---------- |
| `detect_changes_tool` | Reviewing code changes — gives risk-scored analysis |
| `get_review_context_tool` | Need source snippets for review — token-efficient |
| `get_impact_radius_tool` | Understanding blast radius of a change |
| `get_affected_flows_tool` | Finding which execution paths are impacted |
| `query_graph_tool` | Tracing callers, callees, imports, tests, dependencies |
| `semantic_search_nodes_tool` | Finding functions/classes by name or keyword |
| `get_architecture_overview_tool` | Understanding high-level codebase structure |
| `refactor_tool` | Planning renames, finding dead code |

### Workflow

1. The graph auto-updates on file changes (via hooks).
2. Use `detect_changes_tool` for code review.
3. Use `get_affected_flows_tool` to understand impact.
4. Use `query_graph_tool` pattern="tests_for" to check coverage.
<!-- /code-review-graph MCP tools -->

## MCP 与 Skill 路由规则

- 普通代码搜索优先使用 `rg`；不要为文本搜索调用浏览器、OCR、Appium 或安全扫描 MCP。
- 代码结构分析优先选择一个主工具：`code-review-graph`、`codegraph`、`gitnexus`、`graphify` 不要在同一任务中重复调用。
- 上下文优化工具优先选择一个：`context-mode`、`headroom`、`token-savior`、`context-curator` 不要叠加接管上下文。
- 浏览器任务只选择一个入口：`playwright`、`chrome-devtools`、`browser-use`；普通代码任务不使用它们。
- `pentest-mcp`、`tscanplus`、`security-auditor`、安全审计 Skill 只有在用户明确授权安全测试、目标和范围后才能调用。
- `appium` 仅用于移动端测试；`umi-ocr` 仅用于图像/PDF 文字识别；`next-ai-drawio` 仅用于图表交付。
- 涉及外部网络、文件上传、表单提交、数据修改或账号操作时，先说明目标、范围和副作用并请求确认。
- 高风险 Skill 必须显式调用；不因关键词相似而隐式启用高风险工具。
