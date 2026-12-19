---
name: t3-dispatch-audit
description: On-demand & weekly model capability research, first-time local-model bootstrap, comprehensive routing recommendations, conflict analysis against personal cost/quota overrides, and 2-Phase HITL config updates for t3-dispatch. Use when initializing routing for a user's local T3 models, evaluating a newly released model, overhauling role assignments/reviewers, or running weekly routing audits. NOT for routine coding delegation; never load inside a delegated worker thread.
---

# T3 Dispatch Audit & Model Evolution Skill (2-Phase HITL)

> **Hard Boundaries**: Never load inside a delegated subagent. Never touch `~/.t3/userdata/settings.json`. Never modify `~/.config/t3-dispatch/*.toml` or `role-policy.json` in Phase 1 before receiving explicit user confirmation. Never mutate the source repo's `references/model-baseline.md` unless the user explicitly asks to update the shared open-source baseline.

## Trigger Modes (Auto-Detect)
- **Mode 0 — First-Time Bootstrap / Local Inventory Alignment** (e.g. `"用 t3-dispatch-audit 按我本机可用模型初始化路由配置"`): Inspect the user's real enabled models from T3 `settings.json` & `orchestrator_capabilities`, reuse matching objective profiles from `references/model-baseline.md` as dated starting hints, research any uncataloged local models, ask whether the user prefers performance-first vs. cost-conserving routing, and generate a tailored `~/.config/t3-dispatch/` proposal (using `--allow-same-family` if the user only has one model family).
- **Mode A — New Model Evaluation & Comprehensive Recommendation** (e.g. `"用 t3-dispatch-audit 调研一下刚发布的 <新模型>"`): Deeply research the target model vs. incumbent models in the same/adjacent role slots, analyze conflicts with current user overrides, and **proactively deliver a clear, opinionated Comprehensive Recommendation** (Adopt & Replace / Parallel Trial / Fallback Only / Defer) plus exact config Diff preview.
- **Mode B — Routing & Guardrail Overhaul** (e.g. reshuffling primary/fallback builders, reviewers, or capability tiers): Audit ripple effects across `routing.toml`, cross-family `[reviewers]`, anti-uphill tiers (`T1/T2/T3`), and `<=4 rules / <=120w` budgets.
- **Mode C — Weekly Empirical Audit** (`schedule_task` `weekly-routing-audit`, Monday `0 10 * * 1`): Run 7-day telemetry digest + baseline external radar + `inbox/` triage.

---

## Phase 1: Telemetry, External Research, Conflict Analysis & Recommendation (Read-Only)

### 1. Inspect Local Baseline & Real Availability
- Run `~/.local/share/t3-dispatch/scripts/collect-diff.sh --weekly --out ~/.config/t3-dispatch/proposals/$(date +%F)-weekly-digest.md` (for Mode 0/A/B when a quick check suffices, still read it for 7-day win-rate & catalog context).
- Read current mutable state in `~/.config/t3-dispatch/`:
  - `routing.toml`, `channels.toml`, `quirks.toml`, `model-prompts.toml`
  - `quota-state.json` and `role-policy.json` (if present)
  - Unprocessed notes in `inbox/*.md` (ignore `README.md` and `processed/`)
- Call `orchestrator_capabilities` once (if available in session) and check `~/.local/bin/t3-dispatch models` to inspect the user's real enabled providers and models.
- Optionally consult this skill's `references/model-baseline.md` as a dated empirical reference for any matching models in the user's inventory (never treat it as mandatory or up-to-date without live verification).

### 2. Noise-Filtered External Capability Research
- **Target / Baseline Survey**:
  - Check public catalog metadata (e.g. `https://openrouter.ai/api/v1/models`) for pricing, context window, and release slugs.
  - Search official release notes + the last 14 days of **Artificial Analysis Coding/Agent**, **Terminal-Bench**, **FrontierCode**, and **HN/Reddit** engineering threads:
    - **Mode 0**: Research any local models not covered by `references/model-baseline.md` and verify whether baseline notes for matched models are still current.
    - **Mode A**: Focus deeply on the target model's coding accuracy, agentic tool-use stability, TTFT/latency, context-window sweet spot & decay, pricing, and direct head-to-head comparisons against the incumbent slot model(s).
    - **Mode C**: Run all Section 5 targeted queries from the weekly digest **plus** a baseline 14-day scan across **the model families actually enabled in the user's `routing.toml` / `orchestrator_capabilities`** (plus notable new coding-model competitors—never limit scans to a hardcoded vendor subset).
- **3-Gate Noise Filter**: Drop anecdotes lacking **(1) exact snapshot/effort condition**, **(2) observable mechanism**, and **(3) channel-vs-model isolation**.
- **Fresh-Launch Honesty**: If a model was just released and independent benchmarks/community traces are still sparse, state what is verified vs. unverified explicitly and prefer a **low-risk staged rollout** (e.g. `fallback` / 14-day `trial` prompt) over aggressive full replacement.

### 3. Conflict Check vs. Personal Overrides & 4-Lever Triage
Before recommending changes, cross-check external findings against the user's current setup and **explicitly list every conflict or trade-off**:
- **Personal Cost & Quota Overrides**: Does the recommendation conflict with existing cost-saving primary/fallback choices in `routing.toml` (e.g. cheaper workhorse preferred over flagship) or `quota-state.json` subscription tiers (`premium | standard | minimal | metered`)?
- **Cross-Family Symmetry & Anti-Uphill Tiers**: Does promoting/replacing a model break `[reviewers]` cross-family pairing, or introduce an unrecognized model name that `infer_default_role_policy` would misclassify as `T2` instead of `T1`/`T3` (requiring explicit `capability_tier`, `disqualified_from_review`, or `t3-dispatch role`)?
- **Guardrail Hygiene**: Which existing `quirks.toml` / `model-prompts.toml` rules should be retired, migrated to the new model, or newly added?

Route validated recommendations to **0-token levers first**:
1. **Lever 1 (`channels.toml`)**: Relay discounts, `cost_multiplier`, `expires_at`, 429 `cooldown_until`.
2. **Lever 2 (`routing.toml`)**: `[[models]]` inventory, `capability_tier`, `t3_provider`, `allowed_efforts`/`banned_efforts`, `disqualified_from_review`, `[[roles]]` `primary`/`fallback`, cross-family `[reviewers]`.
3. **Lever 3 (`quirks.toml` `lever="gate"`)**: Deterministic banned diff regexes for `verify-diff.sh`.
4. **Lever 4 (`quirks.toml` `lever="brief"` / `model-prompts.toml`)**: In-flight trajectory habits only (`<=25w`, `status="trial"`, `ttl_days=14`, strict budget `<=4` rules and `<=120` words/model across both edit & review).

### 4. Write Proposal, Deliver Comprehensive Recommendation & Pause
- Save the full research notes, conflict analysis, and proposed TOML diffs to:
  `~/.config/t3-dispatch/proposals/$(date +%F)-<topic>-proposal.md`
- Pin the thread via `t3_thread_organize` if available (especially in Mode C).
- **Reply concisely in chat and STOP waiting for user confirmation** with 4 clear sections:
  - **A. 核心调研结论与本机状态**：新模型/近期榜单与社区实测要点（标明已验证事实 vs 早期信息）+ 本机当前是否已接入该模型 + 近 7 天相关遥测摘要。
  - **B. 综合建议与分层改动清单（给出明确观点）**：明确结论（建议直接替换 / 灰度试跑 / 仅作备选 / 暂不引入），并把拟修改项拆成两栏展示：
    - **① 客观模型能力更新**（写入 `routing.toml` `[[models]]` 与 `quirks.toml`）：新模型入库、上下文上限、客观档位禁区、实测避坑护栏及旧规则退役。
    - **② 个人偏好 / 成本覆写变更**（写入 `channels.toml` / `model-prompts.toml` / `t3-dispatch sub|role` / `routing.toml` 带 `# [USER-OVERRIDE]` 的 `[[roles]]`）：槽位主备调整、主控/终验权限、渠道定价与订阅水位。
  - **C. 与现有规则的冲突分析**：逐条列出外部能力建议与当前个人成本覆写（特别是现有 `# [USER-OVERRIDE]` 块）、订阅水位、跨家族终验配对之间的冲突与权衡。
  - **D. 请你确认的 3 个问题（口头回复即可）**：
    1. **私有价格与额度**：该模型/相关渠道在你本机的实际订阅余量、中转价格或限流情况如何？（用户实际成本严格优先于公开定价）
    2. **个人偏好与体感补充**：是否有主观偏好、额外避坑经验或想保留/调整的规则？
    3. **落盘指令**：回复 `应用` / `按我补充调整后应用` / `暂不改动`（也可自然语言指定只改哪几条）。

---

## Phase 2: Apply, Validate (`compile.sh`) & Archive (After User Confirms)

1. **On `skip` / `暂不改动`**: Leave all config files untouched, unpin thread if pinned, and confirm skipped.
2. **On approval**:
   - Back up every `~/.config/t3-dispatch/*.toml` file being modified into `~/.config/t3-dispatch/backups/<file>.bak.<YYYYMMDD-HHMMSS>`.
   - **Strict Write-Destination Split (Objective Findings vs. Personal Overrides)**:
     - **Objective model capability findings** (context caps, domain strengths, objective effort bans, verified model quirks) → write ONLY to `~/.config/t3-dispatch/routing.toml` (`[[models]]`) and `~/.config/t3-dispatch/quirks.toml` (with factual `evidence`), archiving full notes in `~/.config/t3-dispatch/proposals/`. **Never edit the repo's `references/model-baseline.md`** unless the user explicitly asks to update the shared baseline.
     - **User personal costs & preferences** → write relay/channel pricing to `channels.toml`, subscription tiers via `~/.local/bin/t3-dispatch sub ...` (`quota-state.json`), orchestrator/worker eligibility via `~/.local/bin/t3-dispatch role ...` (`role-policy.json`), and personalized instructions to `model-prompts.toml`.
     - **`# [USER-OVERRIDE]` protection**: Tag any cost/preference-driven `[[roles]]` override in `routing.toml` with `# [USER-OVERRIDE: <reason>]`. Never silently overwrite or remove an existing `# [USER-OVERRIDE]` block unless the user explicitly instructs to lift or change it.
   - **Mandatory Deterministic Gate**: Run `~/.local/share/t3-dispatch/scripts/compile.sh` to validate schemas, cross-family reviewer rules, banned efforts, and `<=4` rules / `<=120w` budgets, and regenerate thin `SKILL.md`. Fix any validation failure before reporting done.
   - If Mode C (weekly), move digested `~/.config/t3-dispatch/inbox/*.md` notes into `inbox/processed/` and run `~/.local/share/t3-dispatch/scripts/collect-diff.sh --ack-snapshot`.
   - Append the applied change summary to the proposal file, unpin/archive if Mode C, and report a concise Diff summary (modified files + key changes + `compile.sh` PASS output).
