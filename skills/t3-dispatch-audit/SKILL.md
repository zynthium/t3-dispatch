---
name: t3-dispatch-audit
description: Routing audit for t3-dispatch. Bootstrap config for local models, evaluate a new model, overhaul roles/reviewers, or run the weekly audit, with a low-friction confirm-then-apply flow. Not for routine delegation; never inside a delegated worker.
---

# T3 Dispatch Audit & Model Evolution Skill (Low-Friction HITL)

> **Hard Boundaries**: Never load inside a delegated subagent. Never touch `~/.t3/userdata/settings.json`. Before explicit user confirmation, write only under `~/.config/t3-dispatch/proposals/` (digest, proposal, `staged-*` copies); never modify live `~/.config/t3-dispatch/*.toml` or `*.json` directly. Never mutate the source repo's `references/model-baseline.md` unless the user explicitly asks to update the shared baseline.

## Mode-Adaptive Depth (Pick the Lightest Path Matching User Intent)

- **Default Routing on Bare Invocation** (e.g. `$t3-dispatch-audit` with no extra instructions):
  - Run `~/.local/bin/t3-dispatch audit-snapshot` first. If live `routing.toml` is missing or unaligned with local T3 models → **Mode 0**. Otherwise run `collect-diff.sh --weekly` and check health: if zero actionable signals (active edit pass rates `>= 80%`, `0` inbox notes, `0` expiring 7d rules/promos, no Unhobbling tax spikes or inventory drift) → **Mode C healthy fast path**; otherwise enter **Phase 1**.
- **Mode 0 — Zero-Friction First-Time Bootstrap** (e.g. `"帮我按本机可用模型初始化 t3-dispatch 路由配置"`):
  - **Fast & In-Thread (No Subagent Deadlock)**: Do **not** call `dispatch_plan` / `delegate_task` during bootstrap (live routing is not aligned to local models yet). Inspect `~/.local/bin/t3-dispatch audit-snapshot`, call `orchestrator_capabilities` once if available (and persist via `t3-dispatch sync-capabilities` if stale/missing), and match against `references/model-baseline.md`. Only run `<= 3` quick in-thread web lookups if the user has uncataloged local models.
  - **Single-Family Persistence**: If the user only has one model family enabled, set `allow_same_family = true` under `[reviewers]` in staged `routing.toml` so future `doctor` / `sync` checks pass persistently without extra flags.
  - **1-Question Onboarding**: Stage the tailored config (`t3-dispatch stage bootstrap --reuse --with-json`), validate with `--dry-run`, show **one compact table** (`角色槽位 | 拟绑定主/备模型 | 用途`), and ask **only 1 single-choice question**:
    - 回复 **`1` 旗舰性能优先**（默认推荐） / **`2` 主力省额度优先**（自动将稀缺实例设为 `minimal` 惜售保额） / **`3` 暂不改动**。
- **Mode C — Silent-When-Healthy Weekly Audit** (`schedule_task` `weekly-routing-audit`, Monday `0 10 * * 1`):
  - **Zero-Action Fast Path (Anti-Alert-Fatigue)**: Run `audit-snapshot` + `collect-diff.sh --weekly --out ~/.config/t3-dispatch/proposals/$(date +%F)-weekly-digest.md` + a quick scan on active model families. If **(a)** active slot 7d pass rates are healthy (`>= 80%`, no recurring shortcut/scope spikes), **(b)** `inbox/` has 0 pending notes, **(c)** 0 expiring rules/promos require action, and **(d)** no newly launched model clearly displaces an active slot:
    - **Do NOT create a `staged-*` dir, do NOT pin the thread, and do NOT ask confirmation questions.**
    - Run `~/.local/share/t3-dispatch/scripts/collect-diff.sh --ack-snapshot`, save a short `proposals/$(date +%F)-weekly-healthy.md` record, post a `<= 4`-line `"✅ 本周路由与胜率健康，无需改动"` summary, and finish immediately.
  - Enter Phase 1 staging & confirmation **only** when there is at least one high-SNR actionable change.
- **Mode A — New Model Evaluation** (e.g. `"调研一下刚发布的 <新模型>，看看怎么调整分工"`) & **Mode B — Routing Overhaul**:
  - Run full Phase 1 research, conflict check, unified staging, and deliver a decisive opinionated recommendation (`直接替换` / `灰度试跑 14d` / `仅作备选` / `暂不引入`).

---

## Phase 1: Snapshot, Research, Unified Staging & Concise Proposal (Read-Only)

### 1. Inspect Local Baseline
- Run `~/.local/bin/t3-dispatch audit-snapshot` first (prints models, tiers, O/W, 7d win-rates, brief budgets, role slots, reviewers, `policy_global`, `prompt_effort_overrides`, `inventory_drift`, `# [USER-OVERRIDE]` blocks, 7d expiring entries, channels, pending `inbox/` notes, and `research_window`). **Do not read raw `~/.config/t3-dispatch/*.toml` files** unless inspecting a specific block to edit.
- Call `orchestrator_capabilities` once (if available in session) to confirm real enabled instances/models; if `capabilities_age_h` is `missing` or `> 24`, persist the JSON via `~/.local/bin/t3-dispatch sync-capabilities` so future `audit-snapshot` & drift checks stay fresh.

### 2. Noise-Filtered External Research (Modes A / B, or Mode C with Actionable Signals)
- **Delegate the web survey when live routing is healthy**: call `dispatch_plan(caller_model, mode="read_only", role="SCANNER", domain="model-research", goal=<brief>)` → `delegate_task` → `dispatch_verify(task_id)`. Request a concise JSON array (`<= 15` items, placed under `Completed`): `{model, claim, condition, mechanism, channel_isolated, source_url, date, verified}`. Confirm the 1–3 routing-changing sources yourself. If delegation is blocked/unavailable, returns `native_fast_path_recommended`, or hits `UNAVAILABLE_QUOTA`, fall back directly to in-thread web search (`<= 8` sources) without burning extra reroute cycles.
- Check public catalog metadata (`https://openrouter.ai/api/v1/models`), official release notes, and the last `research_window` days (max 14) of **Artificial Analysis Coding/Agent**, **Terminal-Bench**, **FrontierCode**, and **HN/Reddit** engineering threads.
- **3-Gate Noise Filter**: Drop anecdotes lacking **(1) exact snapshot/effort condition**, **(2) observable mechanism**, and **(3) channel-vs-model isolation**. Prefer `fallback` or 14-day `trial` rollout when independent traces on a brand-new model are still sparse.
- **4-Lever Triage (0-Token First)** & **Full-Stack Unhobbling (Harness Subtraction)**:
  1. `channels.toml` (cost multipliers, promos, cooldowns) → 2. `routing.toml` + `role-policy.json` + `quota-state.json` (inventory, `capability_tier`, effort ladders/`auto`, `review_mode`, `strict_turn_budgets`, `warm_cache_ttl_by_family`, slots, cross-family `[reviewers]`, subscription tiers) → 3. `quirks.toml` `lever="gate"` (deterministic banned diff regexes) → 4. `quirks.toml` `lever="brief"` / `model-prompts.toml` (`<= 25w`, `status="trial"`, `ttl_days=14`, hard cap `<= 4` rules & `<= 120w`/model). Proactively act on all subtraction signals in weekly digests: trial-disable `[SUBTRACT_CANDIDATE]` brief rules on `>= 90%`-win models, relax `[SUBTRACT_REVIEW_TAX]` via `review_mode="sampled"`, step down `[SUBTRACT_EFFORT_OVERKILL]` (`initial_effort` or `"auto"`), and unset `[SUBTRACT_TURN_CAP]` (`strict_turn_budgets=false`) on consistently strong frontier models.

### 3. Unified Atomic Staging (`TOML + JSON`) & User-Centric Summary
- Run `~/.local/bin/t3-dispatch stage <topic> --reuse --with-json` and use the exact `staged_dir` path it prints. Edit **only** the staged copies inside that directory (`routing.toml`, `channels.toml`, `quirks.toml`, `model-prompts.toml`, plus `role-policy.json` / `quota-state.json` if roles or subscription tiers change).
- Run `~/.local/bin/t3-dispatch apply-proposal <staged_dir> --dry-run`:
  - Fix any syntax, schema, or budget errors until it reports either **`DRY_RUN_OK`** or **`DRY_RUN_NEEDS_LIFT`** (`compile_ok=True`, meaning the config compiles cleanly and only awaits explicit user approval to update `# [USER-OVERRIDE]` blocks—**never delete valid recommendations just to avoid `DRY_RUN_NEEDS_LIFT`**).
- Save full research notes and the dry-run diff to `~/.config/t3-dispatch/proposals/$(date +%F)-<topic>-proposal.md`. Pin thread via `t3_thread_organize` only when pausing for confirmation in Mode C.
- **Present a low-cognitive-load summary in chat and STOP for user reply** (keep file-split internals out of user-facing prose):
  - **1. 结论与核心依据**：一句话明确观点（直接替换 / 灰度试跑 / 仅作备选 / 暂不引入）+ 已验证实测要点与本机 7 天胜率对比。
  - **2. 拟变更总览表（Before → After）**：一张紧凑表格列出 `调整项 | 当前配置 → 建议配置 | 预期效果`（涵盖槽位、档位禁区、护栏增删、订阅水位/角色变化，无需强迫用户区分底层 6 个配置文件）。
  - **3. 个人偏好冲突提醒（仅存在冲突时展示）**：若触及现有 `# [USER-OVERRIDE]`、惜售水位或跨家族配对，单列说明权衡；无冲突则省略本段。
  - **4. 一键确认（按需追问，拒绝重复盘问）**：
    - *仅当引入了 `audit-snapshot` 中尚未配置过水位/倍率的新实例或新中转渠道时*，顺带问一句其实际额度或折扣；已配置过的老实例绝不重复追问。
    - 给出极简回复选项：**回复 `1` 全部应用**（若有冲突则同步更新对应覆写） / **`2` 仅应用无冲突项**（保留现有 `# [USER-OVERRIDE]`） / **`3` 暂不改动**（或直接自然语言微调）。

---

## Phase 2: Atomic Apply, Auto-Rollback Protection & Archive (After User Confirms)

1. **On `3` / `skip` / `暂不改动`**: Leave live state untouched, delete the `staged-*` dir, unpin thread if pinned, and confirm skipped.
2. **On approval (`1`, `2`, or custom tweaks)**:
   - Adjust the staged files to reflect the user's reply (if `2`, restore any `# [USER-OVERRIDE]` block in staged `routing.toml` while keeping non-conflicting updates; user-stated private costs/preferences strictly override public benchmarks).
   - **Internal Storage Hygiene (Agent Responsibility — Invisible to User)**:
     - Objective model capabilities & verified quirks → `routing.toml` (`[[models]]`) and `quirks.toml` (with factual `evidence`).
     - User personal costs, headroom, roles & custom habits → `channels.toml`, `quota-state.json`, `role-policy.json`, `model-prompts.toml`, and `# [USER-OVERRIDE: <reason>]` on preference-driven `[[roles]]` or `[[models]]` blocks in `routing.toml`.
   - **Single Transactional Apply**: Run `~/.local/bin/t3-dispatch apply-proposal <staged_dir> --proposal <proposal.md>` (adding `--lift-override <SLOT|models:ID>` **only** for overrides the user explicitly approved changing, e.g. option `1`). This single command validates, backs up all changed TOML + JSON files to `backups/`, writes atomically, verifies invariants via `compile.sh --check` (leaving runtime `SKILL.md` untouched), syncs provider symlinks & global routing rule blocks if `role-policy.json` changed, and **rolls back every TOML + JSON file automatically** on any validation failure (`ROLLED_BACK`, exit 3).
   - Move any digested `inbox/*.md` notes to `inbox/processed/`, run `~/.local/share/t3-dispatch/scripts/collect-diff.sh --ack-snapshot`, and unpin thread if pinned. Report a 3–5 line **verified-landed summary** (including the `verified:` slots/`expiring_7d` line and backup paths from `apply-proposal`).
