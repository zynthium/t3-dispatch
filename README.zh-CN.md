<div align="center">

# t3-dispatch

**专为 [T3 Code](https://github.com/pingdotgg/t3code) 打造的智能编排自动驾驶层：按你的体感路由 Claude、Codex 与 Gemini——支持模型/渠道/成本实时微调、5h 限流绕行、防偷懒 Diff 门禁与跨模型终验。**

*`< 3 KB` 薄触发 Skill · 零依赖 `stdio` MCP 服务 · 实时生效本地 Web 控制台*

[![License: MIT](https://img.shields.io/github/license/zynthium/t3-dispatch)](./LICENSE)
[![Python 3.8+](https://img.shields.io/badge/python-3.8%2B-3776AB?logo=python&logoColor=white)](https://www.python.org/)
[![Zero Dependencies](https://img.shields.io/badge/dependencies-zero-brightgreen)](#手动安装)
[![MCP: stdio](https://img.shields.io/badge/MCP-stdio-6E56CF)](#mcp-工具)
[![Platform: macOS | Linux](https://img.shields.io/badge/platform-macOS%20%7C%20Linux-lightgrey)](#手动安装)

[English](./README.md) · [简体中文](./README.zh-CN.md) · [AI 智能体安装指南](./llms-install.md)

</div>

---

## 为什么需要 t3-dispatch？

在 T3 Code 中同时使用多个 AI 编程 Provider（Codex、Claude、Gemini / Antigravity、OpenCode）威力巨大，但纯靠人工切换与派单很快会遇到瓶颈：

- **模型错配与额度浪费**：把昂贵的旗舰模型消耗在样板代码上，或让轻量模型在多文件重构里反复打转。
- **黑盒路由或不灵活的死规则**：写死的 `AGENTS.md` 表格或黑盒路由器无法随你的真实体感微调——当某个模型近期变钝、中转渠道调价，或你想临时切到省钱模式时无从下手。
- **限流打断工作流**：撞上 5 小时窗口或 429 限流时只能手动切模型，还会连带污染模型真实胜率。
- **子代理静默走捷径**：委派的子代理越界修改文件、删减测试断言，或偷塞 `.skip()` / `@ts-ignore` / `# noqa`。
- **提示词缓存膨胀**：冗长的编排指令每轮吞噬上下文，还污染不需要主控能力的纯执行器 Provider。

**t3-dispatch** 为 T3 Code 原生 `delegate_task` 补齐了一套轻量、确定性的控制面——**零 `pip`/`npm` 依赖**、**纯本地运行**、**严格只读发现 T3 模型**。

---

## 工作原理

```mermaid
flowchart LR
    U["用户对话"] --> O["顶层主控<br/>(&lt;3 KB 薄 Skill)"]
    O -->|"1. dispatch_plan"| M["t3-dispatch MCP<br/>(路由 · 配额 · 准入)"]
    M -->|"target · effort · worktree"| W["T3 delegate_task<br/>(子代理 / 隔离 Worktree)"]
    W -->|"2. dispatch_verify"| G["Stage-1 验收门禁<br/>(范围 · 反捷径 · 校验命令)"]
    G -->|"通过且低风险"| Done["放行并记录遥测"]
    G -->|"高风险变更"| R["跨家族终验<br/>(独立审查模型)"]
    G -->|"失败 / 触达限流"| M
```

1. **原生优先分流**：简单问答、方案讨论、1–2 文件小改与同 Provider 轻量查询直接留在原生会话，零编排税。
2. **智能规划派单（`dispatch_plan`）**：跨模块测绘、`>=3` 文件开发/TDD、并行 Worktree 扇出（`tasks: [...]`）、疑难根因排查与跨家族审查自动匹配槽位、模型档位与推理强度。
3. **确定性验收与自愈（`dispatch_verify`）**：所有改动必须通过文件白名单、受保护配置拦截、反走捷径正则与校验命令；高风险 diff 自动触发跨家族独立审查，限流时自动挂起并绕行。

---

## 快速开始

### 方式一：一句话让 AI 自动安装（推荐）

在 T3 Code 新开对话，粘贴下面任意一句，智能体会自动完成克隆、主控筛选、MCP 注册、`doctor` 体检与首次路由初始化：

```text
按照 https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md 帮我安装并配置 t3-dispatch。
```

更新或卸载同样一句话完成：

```text
按照 https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md 帮我更新 t3-dispatch。
按照 https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md 帮我卸载 t3-dispatch。
```

> 完整的智能体操作步骤见 [llms-install.md](./llms-install.md)。

### 方式二：手动安装

**环境要求**：系统自带 `bash`、`git` 与 Python `3.8+`（零 `pip` / `npm` 依赖，支持 macOS 与 Linux）。

```bash
# 1. 克隆仓库并安装 CLI、MCP 服务与 Skill
git clone https://github.com/zynthium/t3-dispatch.git ~/.local/src/t3-dispatch
~/.local/src/t3-dispatch/scripts/install.sh

# 可选：仅让指定 Provider 作为顶层主控
# （未勾选的纯执行器 Provider 100% 物理隔离，零 Skill 与全局规则注入）
# ~/.local/src/t3-dispatch/scripts/install.sh --orchestrator-providers gemini,codex

# 2. 在 T3 Code 中注册一次本地 stdio MCP：
#    Settings -> Tools -> + Add server -> Command
#    名称: t3-dispatch
#    命令: ~/.local/bin/t3-dispatch-mcp   （请展开为绝对路径）

# 3. 运行环境与 MCP 握手体检
t3-dispatch doctor
```

> 请确保 `~/.local/bin` 在你的 `PATH` 中（多数 Linux 默认已包含；macOS 可在 `~/.zshrc` 中添加 `export PATH="$HOME/.local/bin:$PATH"`）。

### 首次路由初始化

安装完成后**新开一条** T3 Code 对话（加载新注册的 MCP 工具与 Skill），直接说：

```text
帮我按本机可用模型初始化一下 t3-dispatch 路由配置。
```

`t3-dispatch-audit` 会扫描本机可用模型、给出角色与审查配对提案、先跑 `--dry-run` 校验，确认后原子化落地配置。

---

## 本地可视化控制台（`t3-dispatch ui`）

无需死记命令行参数或手改 TOML——几乎所有路由顺位、配额挂起、渠道倍率与提示词调整，都可以在浏览器里可视化点选完成，**无需重启、实时生效**：

```bash
t3-dispatch ui                       # 前台启动并自动打开浏览器 http://127.0.0.1:7331
t3-dispatch ui start                 # 后台常驻启动（守护模式）
t3-dispatch ui status                # 查看运行状态、PID 与访问地址（支持 --json）
t3-dispatch ui stop                  # 停止后台控制台
# 可选参数：--port <端口>（默认 7331） | --no-open（不自动弹出浏览器）
```

零外部依赖（原生 ES 模块，支持亮/暗主题，仅监听 `127.0.0.1` 并启用 CSRF 校验），分为三个核心视图：

![t3-dispatch 本地控制台 — 模型路由与跨家族终验队列](./docs/assets/ui-routing.png)
*模型路由视图：支持能力槽位拖拽排序、推理档位切换、近 7 天真实胜率与跨家族终验评委优先级。*

![t3-dispatch 本地控制台 — 供应商优先级、订阅档位与 5h 配额挂起](./docs/assets/ui-providers.png)
*供应商与配额视图：支持实例优先级拖拽、订阅惜售档位（`premium` / `standard` / `minimal` / `metered`）与一键 5h 配额挂起/恢复。*

| 视图标签 | 可视化操作能力 |
| :--- | :--- |
| **模型路由** | 拖拽排序各能力槽位（`SCANNER` / `MAPPER` / `BUILDER` / `DEEP_RCA` / `VISUAL_DATA`）与跨家族终验评委的优先级队列；切换各槽位推理档位（`auto` / `low` / `medium` / `high` / `xhigh`）；展开**护栏设置**调整终验模式、评委能力下限、轮次预算与暖复用缓存 TTL；点击任意模型直接编辑专属提示词、弱点规则（`quirks.toml`）与单模型供应商顺位 |
| **供应商与配额** | 拖拽调整供应商实例全局优先级；通过 `1h` / `5h` / `24h` / `7d` 快捷按钮一键**配额挂起**限流账号或单模型；切换订阅档位（`premium \| standard \| minimal \| metered`）；弹窗编辑渠道倍率与状态 |
| **监控与高级** | 查看**派单流水**与近 7 天真实胜率；在**模型目录**一键勾选主控/执行器（`O/W`）权限（自动同步 Provider 软链与全局规则）；集中管理提示词、弱点规则与 `inbox/` 笔记；一键触发**运行日度脉冲**或**生成周度胜率报告** |

---

## 核心特性

### 能力角色槽位

任务按五类可组合槽位（或 `AUTO` 自动分流）编排，每个槽位均支持主/备模型、推理强度阶梯与默认 Worktree 策略：

| 槽位 | 默认 Worktree | 典型适用场景 |
| :--- | :---: | :--- |
| `SCANNER` | 否 | 高频并行样板生成、格式化、日志/文档扫描、限定范围机械修改 |
| `MAPPER` | 否 | 长上下文（`>250K`）仓库测绘、架构/PDF 规范解析、为构建器预切片 |
| `BUILDER` | 是 | `>=3` 文件生产实现、TDD 测试闭环、并行 Worktree 扇出（`tasks: [...]`） |
| `DEEP_RCA` | 否 | 疑难/偶现/并发/性能 Bug 排查、安全与架构审计、超过 3 轮卡壳升级 |
| `VISUAL_DATA` | 否 | UI 截图验收、桌面自动化、隔离的数据分析与绘图脚本 |

### 按你的体感实时定制（个人偏好永远优先）

区别于黑盒路由器，**t3-dispatch** 把你的实操体感与真实渠道成本作为最高优先级——所有调整**无需重启，下一次派单立即生效**：

| 你想调整什么 | 如何实时修改 | 即时效果 |
| :--- | :--- | :--- |
| **按体感修正模型编排与提示** | 在本地控制台（`127.0.0.1:7331`）或聊天中（`dispatch_customize`）调整槽位顺位、推理档位、模型提示词与 `quirks.toml` | 立刻生效，决定下次由谁执行以及附带哪些护栏规则 |
| **临时切省钱 / 严谨模式** | 指定 `profile="economy" \| "balanced" \| "critical"` 或在仓库放置 `.t3-dispatch/profile.toml` | 动态调节推理档位、终验严格度与成本水位 |
| **更改供应商渠道或惜售档位** | 编辑渠道倍率与状态（`channels.toml`）或执行 `t3-dispatch sub <实例> minimal` | 优先保护稀缺订阅额度，绕开降级或高倍率渠道 |
| **对话内临时点名模型** | 直接在聊天里点名模型、强度或 Worktree（`user_directive`） | 覆盖所有路由拦截，且重试期间保持锁定不静默换模型 |
| **演进时不冲掉个人习惯** | 为偏好驱动的配置加上 `# [USER-OVERRIDE]` 标记 | 周审与新模型调研自动标出冲突并征询确认，绝不擅自覆盖 |

### 编排治理、配额与门禁

- **双 Skill 分离与缓存友好**：日常派单使用字节稳定的 `< 3 KB` 薄触发器（`t3-dispatch`），仅挂载给启用的主控 Provider；模型调研、冲突分析与周审收拢在按需触发的 `t3-dispatch-audit` 中。
- **主控准入与防越级护栏**：轻量 `T1` 模型默认关闭主控权限；写任务禁止弱主控越级调用更强档位模型（仅允许 `T2 -> T3` 用于只读 `DEEP_RCA` 与跨家族终验）。**用户**在对话里明确点名的模型、强度或 Worktree 通过 `user_directive` 传入并覆盖全部路由拦截（重试时保留；配额耗尽时询问用户而非静默换模型）。
- **推理阶梯、暖复用 TTL 与项目级 Profile**：常规任务从轻档推理（`auto` / `initial_effort`）起步，失败才升级；按模型家族缓存窗口（`warm_cache_ttl_by_family`）治理同线程暖追问；内置 `critical | balanced | economy` 预设，并支持零开销仓库级 `.t3-dispatch/profile.toml`。
- **配额挂起与胜率解耦**：遇到限流或 5h 窗口耗尽时支持按实例或单模型定时挂起（`5h` 或到 `reset_at`），自动绕行且到点恢复，不污染近 7 天质量胜率；支持按订阅档位（`premium | standard | minimal | metered`）惜售低额账号。
- **确定性验收门禁与跨家族终验**：自动校验 `--allow` / `--deny` 文件白名单，保护 lint/CI/类型配置，拦截 `.skip()` / `@ts-ignore` / `# noqa` / 测试环境后门与断言削弱，并按风险阈值触发独立模型家族只读终验。
- **每对话至多同步一次目录**：能力快照按 `settings.json` 指纹判定过期（上限 7 天）。在 ACP 类驱动（如 Antigravity）下 `dispatch_plan` 会通过 `acp-mcp-call` 自行刷新；其他驱动下过期仅作提示，不会强制重规划。

---

## 日常使用场景

- **平时写代码**：正常在 T3 Code 聊天即可，自动按任务选模型、派发子代理、验收代码并在限流时绕行。
- **可视化随时微调（推荐）**：运行 `t3-dispatch ui`（或 `t3-dispatch ui start` 后台常驻）在浏览器里拖拽顺位、一键挂起限流配额、修改渠道档位与提示词；也可以直接在聊天里口头让主控通过 `dispatch_customize` 调整。
- **新模型发布或分工大改**：新开一条 T3 对话，直接说「调研一下刚发布的 `<新模型>`，看看怎么调整分工」。系统会结合本机近 7 天胜率与外部评测给出建议、标出与 `# [USER-OVERRIDE]` 的冲突，确认后带备份与自动回滚原子落地。
- **每周例行审校（可选）**：通过 T3 Code 的 `schedule_task` 绑定 `~/.local/share/t3-dispatch/schedules/weekly-hitl-audit.md`（例如 `0 10 * * 1`）。状态健康时静默放行，出现胜率波动、规则临期或更优模型时生成提案，回复确认即可。

---

## CLI 与 MCP 参考

### 常用 CLI 命令

> 偏好终端或脚本自动化？`t3-dispatch ui` 里的操作同样可以通过 CLI 完成：

```bash
# 控制台与状态查看
t3-dispatch ui [start|status|stop]                 # 管理本地 Web 控制台（127.0.0.1:7331）
t3-dispatch models                                 # 查看模型列表、主控/执行权限、配额与 7 天胜率
t3-dispatch doctor                                 # 体检运行时、MCP 握手与模板编译

# 配额与订阅管理
t3-dispatch snooze <实例或实例:模型> 5h "原因"      # 挂起限流账号或单模型（到点自动恢复）
t3-dispatch unsnooze <实例或实例:模型>              # 提前解除挂起
t3-dispatch sub <实例ID> minimal                   # 设置订阅档位：premium|standard|minimal|metered

# 审计与事务化配置提案
t3-dispatch audit-snapshot                         # 精简查看路由状态、USER-OVERRIDE 与临期规则
t3-dispatch stage <主题>                           # 复制配置到 proposals/staged-*/ 供审阅编辑
t3-dispatch apply-proposal <目录> [--dry-run]      # 校验、备份、原子应用，失败自动回滚

# 维护与卸载
t3-dispatch update [--check]                       # 拉取更新并重装，沿用上次的主控选择
t3-dispatch uninstall [--purge] [--dry-run]        # 卸载运行时与 Skill（默认保留个人配置）
```

### MCP 工具

由 `~/.local/bin/t3-dispatch-mcp` 通过 `stdio` 暴露：

| 工具 | 职责 |
| :--- | :--- |
| `dispatch_plan` | 主控准入校验、选型/推理档位/Worktree 决策、范围冲突检测、签发工单并返回 `delegate_task_args`（支持 `tasks: [...]` 批量扇出） |
| `dispatch_verify` | 执行 Stage-1 diff 与命令门禁、决策暖追问或冷重试/RCA、汇总跨家族审查裁决，或在配额耗尽时挂起并重路由 |
| `dispatch_customize` | 在对话内直接查看或修改角色权限、订阅档位、优先级、挂起状态、规则怪癖、模型提示词与 `inbox/` 笔记 |

---

## 安全与隐私保证

- **零外部依赖**：仅使用 Python 3.8+ 标准库、POSIX/Bash 与原生 ES 模块，不从 PyPI 或 npm 拉取第三方包。
- **100% 本地与只读集成**：绝不改写 `~/.t3/userdata/settings.json`；Web 控制台仅监听 `127.0.0.1` 并启用 CSRF 校验。
- **个人配置持久保留**：可变配置与遥测保存在 `~/.config/t3-dispatch/`，升级与普通卸载均完整保留；`uninstall --purge` 删除前会自动打包 `~/t3-dispatch-state-*.tar.gz` 备份。
- **尊重人工覆写**：`routing.toml` 中的 `# [USER-OVERRIDE]` 区块默认受保护；提案应用任一步骤校验失败都会自动回滚全部已改 TOML/JSON 文件。

---

## 开发与贡献

欢迎提交 Issue、PR 或模型路由改进建议。

```bash
# 以软链模式安装当前仓库，便于本地实时调试
./scripts/install.sh --link

# 校验模板并检查薄 SKILL.md 编译结果字节稳定（< 3 KB）
bash scripts/compile.sh --use-templates --check

# 运行完整回归与升级测试套件（自动隔离宿主机 $HOME）
bash scripts/test-suite.sh
bash scripts/test-upgrades.sh
```

更多目录结构与工程不变量见 [AGENTS.md](./AGENTS.md)。

## 开源协议

[MIT](./LICENSE) © 2026 t3-dispatch contributors
