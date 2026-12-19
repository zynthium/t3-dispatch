# t3-dispatch

**专为 T3 Code 打造的“超薄触发 Skill（`t3-dispatch`）+ 调研演进 Skill（`t3-dispatch-audit`）+ 零依赖本地 `stdio` MCP 服务（`t3-dispatch-mcp`）+ 本地可视化控制台（`t3-dispatch ui`）”多模型调度、配额水位与质量门禁系统。**

[English](./README.md) | [简体中文](./README.zh-CN.md)

## 3 分钟快速上手

仅依赖系统自带的 `bash`、`git` 与 Python 3.8+ 标准库（零 `pip` / `npm` 依赖）：

```bash
# 1. 安装运行时、CLI (~/.local/bin/t3-dispatch) 与双 Skill 软链
./scripts/install.sh
# 若只想允许特定 Provider 作为顶层主控（其余纯执行器物理零注入）：
# ./scripts/install.sh --orchestrator-providers gemini,codex

# 2. 在 T3 Code 的 Settings -> Tools -> + Add server (Command) 注册一次 MCP：
#    名称: t3-dispatch
#    命令: ~/.local/bin/t3-dispatch-mcp

# 3. 体检确认安装与 MCP 握手正常
~/.local/bin/t3-dispatch doctor
```

**首次使用（零手写配置）**：装完后在 T3 Code 里直接说一句：
> `用 t3-dispatch-audit 按我本机可用模型初始化路由配置`

它会自动盘点你 `~/.t3/userdata/settings.json` 与本机已启用的所有模型（无论你用 Gemini、Codex、Claude 还是 DeepSeek/Qwen/OpenCode），复用客观参考基线、询问你是性能优先还是成本优先，确认后一键生成你的专属配置并通过校验。

## 最佳使用方式（极简心智模型）

**把 `~/.config/t3-dispatch/` 当成软件内部状态目录——平时完全不需要手改任何 TOML 文件，只需记住 3 个场景：**

| 你想做什么 | 最省心的操作方式 | 背后自动发生什么 |
| :--- | :--- | :--- |
| **日常写代码 / 拆任务** | 什么都不用管，像平时一样在 T3 聊天即可 | `t3-dispatch` 薄触发 Skill + MCP 自动选型、防弱主控误派单、防写任务越级、生成子代理 Brief、验 Diff 防偷懒，遇限流自动挂起绕行 |
| **临时微调**（某账号限流、调订阅档位、开关主控、改单条提示词） | 打开 `~/.local/bin/t3-dispatch ui` 点按钮，或在对话里说人话（如“把某实例挂起 5 小时”） | 实时更新 `role-policy.json` / `quota-state.json` / `model-prompts.toml`，自动同步 Provider 磁盘软链，零污染 7 天质量胜率 |
| **新模型发布 / 分工大改 / 周度复盘** | 新开一条 T3 对话喊一句：`用 t3-dispatch-audit 调研一下刚发布的 <新模型>` | 自动结合本机 7 天遥测与近 14 天外部榜单/社区调研，**主动给出综合建议**、分栏列出「客观能力更新 vs 个人成本/偏好冲突」，等你口头确认后再批量落盘并跑 `compile.sh` 硬校验 |

- **可选定时周审**：在 T3 Code 中通过 `schedule_task` 将 `~/.local/share/t3-dispatch/schedules/weekly-hitl-audit.md` 绑定为 `weekly-routing-audit`（如 `0 10 * * 1`）。周一自动出提案并暂停，你只需回复 `应用` / `按我补充调整` / `跳过`。
- **升级零丢失**：后续 `git pull` 重跑 `./scripts/install.sh` 绝不会覆盖 `~/.config/t3-dispatch/` 里的任何个人配置；带有 `# [USER-OVERRIDE]` 标记的个人成本/槽位覆写也会在审计更新中被自动保护，不被静默冲掉。
- **随时记笔记**：平时在聊天里看到渠道调价或社区避坑经验，想“留待周一统一评估”时直接告诉主控写入 `~/.config/t3-dispatch/inbox/` 即可（紧急事项首行加 `[URGENT]`）。

## 核心架构

1. **双 Skill 职责解耦（日常极薄，审计按需）**：
   - `t3-dispatch`（`< 3KB` 薄触发器）：专注日常写码派单，只软链给启用的主控 Provider；纯执行器连触发提示词也物理零注入。
   - `t3-dispatch-audit`（按需加载，平时 0 正文 token）：专注首次本机初始化、新模型专项调研、路由大改与 2-Phase HITL 审计，严格区分**客观模型能力结论**（`routing.toml` `[[models]]` + `quirks.toml`）与**用户私人成本/偏好**（`channels.toml` / `quota-state.json` / `role-policy.json` / `model-prompts.toml` / `# [USER-OVERRIDE]`）。
2. **双源只读同步 T3 已注册模型列表**：
   - **只读解析** `~/.t3/userdata/settings.json` 中的 `providerInstances`、`config.customModels` 与 `providerModelPreferences.hiddenModels`（绝不改写 `settings.json`），自动合并运行时 `orchestrator_capabilities` 快照与近 7 天 `outcomes.jsonl` 真实一次胜率。
3. **主控 / 子模型双勾选准入与能力水位防倒挂（`role-policy.json`）**：
   - `T1` 轻量模型默认关闭「允许做主控」；MCP 层强制校验 `caller_model`，默认开启写任务防越级（`子模型水位 ≤ 主控水位`），仅在只读 `DEEP_RCA` 或跨家族终验时允许 `T2` 单向呼叫 `T3`；修改主控勾选时自动联动挂载/卸载 Provider Skill 软链。
4. **“额度耗尽 ≠ 模型能力失败”无损解耦（`quota-state.json`）**：
   - 支持按实例或单模型设置 `5h` 或 ISO-8601 `reset_at` 的 **Quota Snooze**，自动绕行并在到点自愈，以 `UNAVAILABLE_QUOTA` 独立记账（**0% 污染质量胜率**）；支持 `premium | standard | minimal | metered` 订阅水位保护，常规批量任务自动惜售低额账号。
5. **确定性门禁与本地可视化控制台（`verify-diff.sh` + `t3-dispatch ui`）**：
   - 写码后自动校验白名单范围、防 `.skip()` / `@ts-ignore` / `# noqa` / 断言削弱等走捷径行为与跨家族异构终验；`127.0.0.1:7331` 提供带 CSRF 保护的本地控制台一站式管理角色、配额与模型提示词。

## 常用 CLI 速查（按需使用）

```bash
~/.local/bin/t3-dispatch ui                                    # 启动本地可视化控制台
~/.local/bin/t3-dispatch models                                # 查看已识别模型、层级、权限、配额与 7 天胜率
~/.local/bin/t3-dispatch sub <实例ID> minimal                   # 调整实例订阅档位 (premium|standard|minimal|metered)
~/.local/bin/t3-dispatch snooze <实例或实例:模型> 5h "原因"      # 配额挂起（自动绕行，到点自愈）
~/.local/bin/t3-dispatch unsnooze [目标|all]                    # 立即解除挂起
~/.local/bin/t3-dispatch role <目标> --orch off --worker on --tier 1
~/.local/bin/t3-dispatch policy --forbid-uphill on --t2-readonly-t3 on
~/.local/bin/t3-dispatch weekly                                # 生成近 7 天遥测与目录变动周报
~/.local/bin/t3-dispatch doctor                                # 全量环境、软链与 MCP 握手体检
```

## 开源协议

MIT
