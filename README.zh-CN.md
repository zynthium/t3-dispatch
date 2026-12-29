# t3-dispatch

**专为 T3 Code 打造的多模型调度、配额管理与代码验收门禁工具（Skill + 本地 `stdio` MCP + 本地 Web 控制台）。**

[English](./README.md) | [简体中文](./README.zh-CN.md)

## 安装

### 一句话安装（推荐）

在 T3 Code 新开对话，按需粘贴一句：

```text
按照 https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md 帮我安装并配置 t3-dispatch。
按照 https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md 帮我更新 t3-dispatch。
按照 https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md 帮我卸载 t3-dispatch。
```

> 智能体会处理 CLI、MCP 注册、`doctor` 检查与路由初始化（或清理）。具体步骤见 [llms-install.md](./llms-install.md)。

### 手动安装

仅依赖系统自带的 `bash`、`git` 与 Python 3.8+（零 `pip` / `npm` 依赖）：

```bash
# 1. 安装 CLI、MCP 与 Skill
./scripts/install.sh

# 2. 在 T3 Code 的 Settings -> Tools -> + Add server (Command) 添加一次：
#    名称: t3-dispatch
#    命令: ~/.local/bin/t3-dispatch-mcp

# 3. 检查环境是否就绪
~/.local/bin/t3-dispatch doctor
```

> 若只想让特定 Provider 作为顶层主控（其余纯执行器不注入 Skill），安装时加 `--orchestrator-providers gemini,codex`。

## 日常使用

- **首次初始化**：在 T3 对话里直接说“帮我按本机可用模型初始化一下 t3-dispatch 路由配置”，确认偏好后自动生成并校验配置。
- **平时写代码**：正常在 T3 聊天即可，自动按任务选模型、派发子代理、验收代码并在限流时绕行。
- **临时调整**：运行 `~/.local/bin/t3-dispatch ui` 打开本地控制台（`127.0.0.1:7331`）勾选主控/子模型、调整订阅档位、一键挂起 `5h` 或编辑提示词；也可以直接在聊天里口头让主控调整。
- **新模型发布或分工大改**：新开一条 T3 对话直接说“调研一下刚发布的 `<新模型>`，看看怎么调整分工”，系统会自动结合本机近期数据与外部评测给出建议并核对与现有偏好的冲突，确认后自动更新。
- **每周例行审校（可选）**：在 T3 Code 用 `schedule_task` 绑定 `~/.local/share/t3-dispatch/schedules/weekly-hitl-audit.md`（例如 `0 10 * * 1`），每周自动汇总提案，回复 `应用` 或 `跳过` 即可。

## 主要特性

- **双 Skill 分工**：`t3-dispatch`（`< 3KB` 薄触发器）负责日常派单，仅挂载给启用的主控 Provider；`t3-dispatch-audit` 按需触发，负责首次初始化、新模型调研、冲突分析与周审，严格区分客观模型能力与个人成本/偏好覆写。
- **只读同步 T3 模型**：只读解析 `~/.t3/userdata/settings.json` 中的实例、自定义模型与隐藏列表（绝不改写 `settings.json`），自动合并运行时能力与近 7 天真实胜率。
- **主控准入与防越级**：轻量 `T1` 模型默认关闭主控权限；写任务禁止弱主控越级呼叫旗舰模型（只读 `DEEP_RCA` 与跨家族终验除外）；勾选变化自动同步 Provider 软链与全局路由规则块。这些拦截只约束主控自己的选择：**用户**在对话里点名的模型/强度/worktree 通过 `user_directive` 传入，覆盖全部路由拦截（重试时保留；配额耗尽时询问用户而不是静默换模型）。
- **模型列表每个对话至多同步一次**：快照按 `settings.json` 指纹判定过期（上限 7 天）。在 ACP 类驱动（如 Antigravity）下 `dispatch_plan` 会通过 T3 的 `acp-mcp-call` 自行刷新；其他驱动下过期仅作提示，不会要求重新规划。并行派单用 `tasks: [...]` 一次规划。
- **配额挂起与胜率解耦**：遇到限流或 5h 窗口耗尽时支持按实例/单模型定时挂起，自动绕行且到点恢复，不污染模型质量胜率；支持按订阅档位（`premium | standard | minimal | metered`）惜售低额账号。
- **确定性验收门禁**：自动校验改动范围白名单，拦截 `.skip()` / `@ts-ignore` / `# noqa` / 断言削弱等走捷径行为，并按风险阈值触发跨家族只读终验。

## 常用命令

```bash
~/.local/bin/t3-dispatch ui [start|status|stop]             # 打开/管理本地 Web 控制台
~/.local/bin/t3-dispatch models                                # 查看模型列表、权限、配额与胜率
~/.local/bin/t3-dispatch snooze <实例或实例:模型> 5h "原因"      # 挂起限流账号（到点自动恢复）
~/.local/bin/t3-dispatch sub <实例ID> minimal                   # 设置订阅档位
~/.local/bin/t3-dispatch doctor                                # 运行环境与 MCP 体检
~/.local/bin/t3-dispatch update [--check]                      # 拉取更新并重装，沿用上次的主控选择
~/.local/bin/t3-dispatch uninstall [--purge] [--dry-run]       # 卸载运行时、链接与 Skill（默认保留配置）
~/.local/bin/t3-dispatch audit-snapshot                        # 精简查看路由状态、USER-OVERRIDE 与即将过期的规则
~/.local/bin/t3-dispatch stage <主题>                           # 把配置复制到 proposals/staged-*/ 供修改
~/.local/bin/t3-dispatch apply-proposal <目录> [--dry-run]      # 校验、备份、应用，失败自动回滚
```

> 个人配置保存在 `~/.config/t3-dispatch/`，升级与普通卸载都会保留；`uninstall --purge` 会先打 tar.gz 备份再删除。

## 开源协议

MIT
