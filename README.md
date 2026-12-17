# t3-dispatch

**Thin Trigger Skill + Zero-Dependency `stdio` MCP Server (`t3-dispatch-mcp`) + Local Web Dashboard (`t3-dispatch ui`) built exclusively for T3 Code.**

[English](./README.md) | [简体中文](./README.zh-CN.md)

## Architecture: Thin Skill + Local `stdio` MCP + Role & Quota Visual Console

`t3-dispatch` pairs an ultra-thin ~25-line trigger `SKILL.md` (exposed only to providers with enabled orchestrators) with a zero-dependency local `stdio` MCP server (`t3-dispatch-mcp`) and a localhost visual dashboard (`t3-dispatch ui`):

1. **Dual-Source T3 Registered Model Discovery (Strictly Read-Only on `~/.t3`)**:
   - Reads `providerInstances` (including multiple relay instances like `claudex`), `config.customModels`, and `providerModelPreferences.hiddenModels` from `~/.t3/userdata/settings.json` **read-only**, merging them with T3's live `orchestrator_capabilities` snapshot and 7-day `outcomes.jsonl` empirical win-rates.
2. **Orchestrator vs. Worker Dual-Role Matrix & Anti-Uphill Guardrail (`role-policy.json`)**:
   - **Weak Models Don't Dispatch by Default**: Lightweight/fast `T1` models (`hydrogen`, `terra`, `*mini*`, `*haiku*`) default to `can_orchestrate = false` so they finish micro-edits in-thread without wasting high-tier subagent quota.
   - **No-Uphill Write Delegation (`worker_tier <= caller_tier`)**: `dispatch_plan` verifies `caller_model` in code—blocking unchecked/unknown callers and preventing `T2` workhorses from dispatching `T3` flagships on `edit` tasks (while permitting `T2 -> T3` read-only `DEEP_RCA` / cross-family audit consultations).
   - **Dynamic Provider `SKILL.md` Symlink Sync**: Toggling orchestrator checkboxes in `t3-dispatch ui` or `t3-dispatch role` automatically mounts or removes provider skill symlinks so worker-only providers pay zero skill-token overhead.
3. **Quota Exhaustion vs. Quality Failure Decoupling & Subscription Headroom (`quota-state.json`)**:
   - **Quota Snooze (`5h` rolling window or exact ISO-8601 `reset_at`)**: Park any T3 instance or `instance:model` when subscription quota runs dry—auto-recovers at `reset_at` and logs `UNAVAILABLE_QUOTA` with **0% penalty** to `outcomes.jsonl` quality win-rates.
   - **Subscription Headroom Tiers (`premium | standard | minimal | metered`)**: Conserves `minimal` instances on routine bulk `SCANNER`/`MAPPER`/`BUILDER` tasks.
4. **3-Tier Personalized Per-Instance & Per-Model Prompts (`model-prompts.toml`)**:
   - Bind custom `edit_prompt`, `review_prompt`, `preferred_domains`, and `banned_efforts` at `<driver>:*`, `*:<model_glob>`, or `<instance_id>:<model_id>` granularity (`<= 4` rules / `<= 120` words cap + `trial` TTL auto-expiry).
5. **Zero-Dependency Local Web UI (`t3-dispatch ui`)**:
   - Launches a CSRF-protected `127.0.0.1:7331` dashboard to configure `[✓ Orchestrator]` & `[✓ Worker]` checkboxes, capability tiers (`T3 | T2 | T1`), subscription headroom, 1-click `5h` Quota Snoozes, and personalized prompts.

## Quick Start

```bash
# 1. Install runtime, CLI (~/.local/bin/t3-dispatch) & selective orchestrator symlinks
./scripts/install.sh --orchestrator-providers gemini,codex

# 2. Register stdio MCP server once in T3 Code (Settings -> Tools -> + Add server -> Command):
#    Command: ~/.local/bin/t3-dispatch-mcp

# 3. Open local visual console or manage roles, Quota Snooze & subscription tiers via CLI
~/.local/bin/t3-dispatch ui
~/.local/bin/t3-dispatch role antigravity:gemini-4-hydrogen --orch off --worker on --tier 1
~/.local/bin/t3-dispatch sub codex minimal
~/.local/bin/t3-dispatch snooze codex 5h "5h subscription window reached"
~/.local/bin/t3-dispatch models
~/.local/bin/t3-dispatch doctor
```

## License

MIT
