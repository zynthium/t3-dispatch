# t3-dispatch

**专为 T3 Code 打造的“超薄触发 Skill + 零依赖本地 `stdio` MCP 服务（`t3-dispatch-mcp`）+ 本地可视化控制台（`t3-dispatch ui`）”多模型主控准入、配额水位与质量门禁系统。**

[English](./README.md) | [简体中文](./README.zh-CN.md)

## 核心架构

针对 T3 Code 桌面端、Web 端与手机远程控制全场景设计，仅依赖系统自带的 `bash`、`git` 与 Python 3.8+ 标准库（零 `pip` / `npm` 依赖）：

1. **双源只读同步 T3 已注册模型列表**：
   - **只读解析** `~/.t3/userdata/settings.json` 中的多账号/第三方中转实例 `providerInstances`、自定义模型 `config.customModels` 与隐藏列表 `providerModelPreferences.hiddenModels`（绝不改写 `settings.json`），自动合并运行时 `orchestrator_capabilities` 快照与近 7 天 `outcomes.jsonl` 真实一次胜率。
2. **主控 / 子模型双勾选准入与能力水位防倒挂硬护栏（`role-policy.json`）**：
   - **弱模型默认禁派单**：`T1` 轻量/专职模型（如 `hydrogen`、`terra`、`*mini*`、`*haiku*`）默认关闭「允许做主控」，仅保留本线程轻量直改或作为低成本子代理执行快扫，杜绝弱主控拆单失真浪费高阶配额。
   - **MCP 代码级防越级锁（`caller_model` 强校验）**：`dispatch_plan` 强制校验当前顶层模型 `caller_model` 是否勾选主控权限，且默认开启**写任务防越级（`子模型水位 ≤ 主控水位`）**——仅在只读 `DEEP_RCA` 根因会诊或跨家族终验时允许 `T2 主力` 单向呼叫 `T3 旗舰`。
   - **磁盘 Skill 软链自动联动**：在 `t3-dispatch ui` 或命令行修改主控勾选后，自动挂载或卸载对应 Provider 的薄 `SKILL.md` 软链；名下无主控候选的纯执行器 Provider 连 ~650 tokens 的触发提示词也零注入。
3. **“额度耗尽 ≠ 模型能力失败”无损解耦与订阅水位感知（`quota-state.json`）**：
   - **一键 Quota Snooze（配额挂起与定时自愈）**：支持按 T3 实例级或单模型级设置 `5h` 滚动窗口或精确 ISO-8601 `reset_at` 重置时间，自动顺延健康实例、到点无感恢复，并以 `UNAVAILABLE_QUOTA` 独立记账（**零污染 `outcomes.jsonl` 质量胜率**）。
   - **实例订阅水位保护（`premium | standard | minimal | metered`）**：`minimal` 低额订阅实例在常规批量任务中自动降权惜售。
4. **按“实例 : 模型”三级定制个性化提示（`model-prompts.toml`）**：
   - 支持 `<驱动>:*`、`*:<模型通配>`、`<实例ID>:<模型ID>` 三级精确匹配，区分写代码提示（`edit_prompt`）与终验提示（`review_prompt`），内置 `trial` 试用期自动过期与单模型 `<= 4` 条 / `<= 120` 词硬上限。
5. **零依赖本地可视化控制台（`t3-dispatch ui`）**：
   - 在 `127.0.0.1:7331` 启动带 CSRF 保护的可视化管理页，一站式勾选每个模型的**「允许做主控」**与**「允许做子模型」**、调整 `T3 / T2 / T1` 能力水位、切换订阅档位、一键 `挂起 5h` 并编辑个性化提示。

## 快速开始

```bash
# 1. 安装运行时与命令行工具（~/.local/bin/t3-dispatch），按需指定初始主控 Provider
./scripts/install.sh --orchestrator-providers gemini,codex

# 2. 在 T3 Code 的 Settings -> Tools 添加一个本地 Command 类型 MCP 服务：
#    名称: t3-dispatch
#    命令: ~/.local/bin/t3-dispatch-mcp

# 3. 启动本地可视化控制台，或通过 CLI 管理主控/子模型角色、订阅水位与配额挂起
~/.local/bin/t3-dispatch ui
~/.local/bin/t3-dispatch role antigravity:gemini-4-hydrogen --orch off --worker on --tier 1
~/.local/bin/t3-dispatch policy --forbid-uphill on --t2-readonly-t3 on
~/.local/bin/t3-dispatch sub codex minimal
~/.local/bin/t3-dispatch snooze codex 5h "5h 订阅窗口耗尽"
~/.local/bin/t3-dispatch models
~/.local/bin/t3-dispatch doctor
```

## 开源协议

MIT
