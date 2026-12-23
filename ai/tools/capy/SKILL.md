# Capy 团队编排 Skill

## Overview

`Capy`（capy.ai，Scrapybara, Inc.，YC）是面向团队的 SaaS Agent Swarm 平台：Captain 编排、Review 提交 PR、Automations 定时/webhook 触发工作流，通过 Integrations（Slack / GitHub / Linear / Vercel / MCP）接入日常协作。订阅 Free（自有电脑 agents + 4 免费模型 + 100 review credits/月）即可起步；Lite/Pro/Max/Enterprise 各档月费递增。

## When to use

- 代码仓库 Review / PR 推荐 / 拉齐摘要 → Review
- backlog 多线程任务编排（Captain 模式）→ team-orchestration
- 定时触发自动化或 webhook 触发工作流 → automations
- 把当前 OpenCode 会话接入 Capy（MCP / Integrations）→ integrations-setup

## Key facts

- 商业 SaaS，无公开 CLI；状态管理委托 `capy-install.sh`（install / update / status / uninstall）。
- 下载源：`https://downloads.capy.ai/stable/Capy-0.13.2-x64.dmg`（官方 S3；Intel macOS 182MB）。
- 安装位置：`$HOME/Applications/Capy.app`；版本记录 `$HOME/.config/ai-hub/capy-version`。
- 复制记录里可能出现中文注释但脚本本身只做基本验证；**注意：运行含双引号内变量 `$VAR` 的 bash 脚本，需避免环境执行中产生 UTF-8 转换 bug，最稳妥写法为纯 ASCII 变量名 + 英文注释**（详见脚本上下文异常记录）。

## Safety defaults

- 推荐 Review（100 credits/月，Free 已含）而非 Captain（Cloud Minutes 按量计费），避免消耗 Capy credits。
- Captain 默认只建议 Low 影响任务；大规模并行（如 >50 threads）前必须 Human-in-the-loop 审批。
- Config MCP 时按官方 Integrations 文档最小配置；不自动暴露敏感路径或内部服务到 MCP。
- LLM 输出保留完整上下文到 Capy 历史；不要转发不含业务上下文的 prompt 到订阅额度之外。
- 仅服务个人/团队日常 coding 协作，不替代安全审计或法律合规评估。

## Capability summary

- Captain 编排多线程 Agent Swarms
- Review 提交结构化 PR 评论（LGTM / Minor / Major 分类）
- Automations 定时/webhook 触发 Pipeline
- Slack / GitHub / Linear / Vercel / MCP 集成配置

## Reference

- homepage: https://capy.ai
- plan/credits 页面: https://capy.ai/pricing
- docs: https://docs.capy.ai/welcome
- 为本 skill 维护的包装脚本: `ai/tools/capy/capy-install.sh`