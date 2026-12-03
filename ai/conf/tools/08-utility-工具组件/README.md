# 08-utility-工具组件

浏览器自动化、代码图谱、HTTP 探测、文档与 Skill 构建等辅助工具，不属于 AI 客户端本身。

目录约定：

- 一级目录名必须符合 `两位编号-英文标识-中文分类名`，本目录的分类键是 `utility`。
- JSON 不再声明 `category`，分类由所在目录推导；`ai-hub.sh --validate` 会检查目录命名、`id` 与文件名一致、脚本引用存在。
- 工具入口统一放在 `ai/scripts/tool-<id>.sh`，JSON 中用 `bash scripts/tool-<id>.sh ...` 调用。
- 测试、审查与安全工具请放到 `07-quality-质量与安全/`；上下文 / Token 优化工具请放到 `06-optimizer-上下文优化/`。
