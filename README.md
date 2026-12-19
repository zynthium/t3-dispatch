# t3-dispatch

**Thin Trigger Skill (`t3-dispatch`) + Model Research & Evolution Skill (`t3-dispatch-audit`) + Zero-Dependency `stdio` MCP Server (`t3-dispatch-mcp`) + Local Web Dashboard (`t3-dispatch ui`) built exclusively for T3 Code.**

[English](./README.md) | [简体中文](./README.zh-CN.md)

## 3-Minute Quick Start

Requires only system `bash`, `git`, and Python 3.8+ standard library (zero `pip` / `npm` dependencies):

```bash
# 1. Install runtime, CLI (~/.local/bin/t3-dispatch) & companion skill symlinks
./scripts/install.sh
# Or restrict top-level orchestrator skills to specific providers (100% physical isolation for workers):
# ./scripts/install.sh --orchestrator-providers gemini,codex

# 2. Register stdio MCP server once in T3 Code (Settings -> Tools -> + Add server -> Command):
#    Name:    t3-dispatch
#    Command: ~/.local/bin/t3-dispatch-mcp

# 3. Verify installation, symlinks & MCP JSON-RPC handshake
~/.local/bin/t3-dispatch doctor
```

**First-Time Setup (Zero Hand-Editing)**: Right after installation, open a T3 Code chat and say:
> `Use t3-dispatch-audit to bootstrap routing for my local T3 models`

It automatically reads your enabled models from `~/.t3/userdata/settings.json` and `orchestrator_capabilities` (whether you use Gemini, Codex, Claude, DeepSeek, Qwen, or OpenCode), reuses matching objective notes from the reference baseline, asks whether you prefer performance-first or cost-conserving routing, and generates + validates your `~/.config/t3-dispatch/` configs on confirmation.

## Low-Cognitive-Load Workflow (Best Practices)

**Treat `~/.config/t3-dispatch/` as internal app state—you never need to hand-edit TOML files day to day. Just remember 3 entrypoints:**

| What you want to do | Easiest way | What happens automatically |
| :--- | :--- | :--- |
| **Everyday coding & task delegation** | Just chat normally in T3 Code | Thin `t3-dispatch` skill + MCP picks the right model, blocks weak orchestrators & uphill write-dispatch, assembles subagent briefs, verifies diffs against shortcuts, and reroutes on quota stops |
| **Quick tweaks** (rate-limit snooze, subscription tier, orchestrator toggle, single prompt) | Click in `~/.local/bin/t3-dispatch ui`, or say it in chat (e.g. `"snooze codex for 5h"`) | Live-updates `role-policy.json` / `quota-state.json` / `model-prompts.toml`, syncs provider skill symlinks, and keeps 7-day win-rates unpolluted |
| **New model launch / major overhaul / weekly review** | Open a fresh T3 chat and say: `Use t3-dispatch-audit to evaluate <new-model>` | Combines 7-day local telemetry + 14-day external benchmarks/community traces, **proactively delivers a clear recommendation**, splits "Objective Capability Updates" vs. "Personal Cost/Preference Conflicts", and applies + validates via `compile.sh` only after you confirm |

- **Optional Weekly Schedule**: Bind `~/.local/share/t3-dispatch/schedules/weekly-hitl-audit.md` in T3 Code via `schedule_task` as `weekly-routing-audit` (e.g. `0 10 * * 1`). Every Monday it posts a concise proposal and pauses—reply `apply`, specify tweaks, or `skip`.
- **Safe Upgrades & Override Protection**: Re-running `./scripts/install.sh` after `git pull` never overwrites your `~/.config/t3-dispatch/*` state; personal cost/slot overrides tagged `# [USER-OVERRIDE]` are preserved across audits unless you explicitly lift them.
- **Zero-Friction Inbox Capture**: Tell your orchestrator to save pricing shifts or community tips "for weekly review" into `~/.config/t3-dispatch/inbox/` (prefix `[URGENT]` on line 1 for immediate daily-pulse surfacing).

## Core Architecture

1. **Dual-Skill Separation (Ultra-Thin Daily Trigger + On-Demand Audit)**:
   - `t3-dispatch` (`< 3KB` thin trigger): Handles everyday delegation; symlinked only to enabled orchestrator providers so worker-only providers pay zero skill tokens.
   - `t3-dispatch-audit` (loaded only on demand, 0 body tokens during normal coding): Handles local bootstrap, new-model capability research, routing overhauls, and 2-Phase HITL audits while strictly separating **objective model findings** (`routing.toml` `[[models]]` + `quirks.toml`) from **personal costs & preferences** (`channels.toml`, `quota-state.json`, `role-policy.json`, `model-prompts.toml`, and `# [USER-OVERRIDE]` blocks).
2. **Dual-Source Read-Only T3 Model Discovery**:
   - Reads `providerInstances`, `config.customModels`, and `providerModelPreferences.hiddenModels` from `~/.t3/userdata/settings.json` **strictly read-only**, merging them with live `orchestrator_capabilities` snapshots and 7-day `outcomes.jsonl` win-rates.
3. **Orchestrator/Worker Dual-Role Matrix & Anti-Uphill Guardrail (`role-policy.json`)**:
   - Lightweight `T1` models default to `can_orchestrate = false`; `dispatch_plan` enforces `caller_model` eligibility and `worker_tier <= caller_tier` on write tasks (while permitting `T2 -> T3` read-only `DEEP_RCA` / cross-family reviews), and dynamically syncs provider skill symlinks when checkboxes change.
4. **Quota Exhaustion vs. Quality Failure Decoupling (`quota-state.json`)**:
   - **Quota Snooze** (`5h` rolling window or exact ISO-8601 `reset_at`) reroutes immediately, auto-recovers on schedule, and logs `UNAVAILABLE_QUOTA` with **0% win-rate penalty**; subscription tiers (`premium | standard | minimal | metered`) conserve scarce instances on routine bulk work.
5. **Deterministic Verification Gate & Local Web UI (`verify-diff.sh` + `t3-dispatch ui`)**:
   - Enforces file allowlists, bans `.skip()` / `@ts-ignore` / `# noqa` / assertion erosion, triggers cross-family review bundles, and serves a CSRF-protected dashboard at `127.0.0.1:7331`.

## CLI Quick Reference (Optional)

```bash
~/.local/bin/t3-dispatch ui                                      # Launch localhost Web UI
~/.local/bin/t3-dispatch models                                  # List models, tiers, [O/W] roles, quota & 7d win-rates
~/.local/bin/t3-dispatch sub <instance_id> minimal               # Set subscription tier (premium|standard|minimal|metered)
~/.local/bin/t3-dispatch snooze <instance_or_model> 5h "reason"  # Park quota (0% win-rate penalty, auto-recovers)
~/.local/bin/t3-dispatch unsnooze [scope|all]                    # Clear Quota Snooze immediately
~/.local/bin/t3-dispatch role <target> --orch off --worker on --tier 1
~/.local/bin/t3-dispatch policy --forbid-uphill on --t2-readonly-t3 on
~/.local/bin/t3-dispatch weekly                                  # Generate 7-day telemetry & catalog digest
~/.local/bin/t3-dispatch doctor                                  # Full health, symlink & MCP handshake check
```

## License

MIT
