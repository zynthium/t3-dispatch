# t3-dispatch

**Multi-model orchestration, quota management, and code verification gates for T3 Code (Skills + local `stdio` MCP + local Web UI).**

[English](./README.md) | [简体中文](./README.zh-CN.md)

## Install

### One-prompt install (recommended)

Paste one line into a new T3 Code chat:

```text
Follow https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md to install and set up t3-dispatch for me.
Follow https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md to update t3-dispatch.
Follow https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md to uninstall t3-dispatch.
```

> The agent handles the CLI, MCP registration, `doctor` and routing setup (or cleanup). Steps live in [llms-install.md](./llms-install.md).

### Manual install

Requires only system `bash`, `git`, and Python 3.8+ (zero `pip` / `npm` dependencies):

```bash
# 1. Install CLI, MCP server & skills
./scripts/install.sh

# 2. Register the MCP server once in T3 Code (Settings -> Tools -> + Add server -> Command):
#    Name:    t3-dispatch
#    Command: ~/.local/bin/t3-dispatch-mcp

# 3. Verify setup
~/.local/bin/t3-dispatch doctor
```

> To restrict top-level orchestrator skills to specific providers (leaving worker-only providers with zero skill injection), pass `--orchestrator-providers gemini,codex`.

## Usage

- **First-time setup**: In a T3 Code chat, say `"bootstrap t3-dispatch routing for my local models"`, confirm your preferences, and it generates + validates your config automatically.
- **Everyday coding**: Chat normally in T3 Code—model selection, subagent delegation, diff verification, and quota rerouting happen automatically.
- **Quick adjustments**: Run `~/.local/bin/t3-dispatch ui` (`127.0.0.1:7331`) to toggle orchestrator/worker roles, set subscription tiers, park a rate-limited instance for `5h`, or edit prompts—or just ask in chat.
- **New model launches or routing overhauls**: Open a fresh T3 chat and say `"evaluate the newly released <model> and suggest routing updates"`. It combines local telemetry with external benchmarks, highlights conflicts with your existing overrides, and updates configs only after you confirm.
- **Weekly audit (optional)**: Bind `~/.local/share/t3-dispatch/schedules/weekly-hitl-audit.md` in T3 Code via `schedule_task` (e.g. `0 10 * * 1`), then reply `apply` or `skip` each week.

## Key Features

- **Dual-Skill Separation**: Thin `t3-dispatch` (`< 3KB`) handles daily delegation for enabled orchestrators only; on-demand `t3-dispatch-audit` handles local bootstrap, model surveys, conflict analysis, and weekly audits while separating objective model findings from personal cost/preference overrides.
- **Read-Only T3 Model Discovery**: Reads instances, custom models, and hidden models from `~/.t3/userdata/settings.json` strictly read-only, merging them with live runtime capabilities and 7-day win-rates.
- **Role Admission & Anti-Uphill Guardrails**: Lightweight `T1` models default to non-orchestrator; write tasks block uphill delegation to stronger tiers (allowing `T2 -> T3` only for read-only `DEEP_RCA` and cross-family reviews), with automatic provider skill symlink & global rule block sync. These gates only constrain the orchestrator's own choices: a model, effort or worktree the **user** names in chat goes in `user_directive` and overrides every routing gate (kept across retries; a quota stop asks the user instead of silently rerouting).
- **One catalog sync per thread, at most**: the capabilities snapshot is keyed to a `settings.json` fingerprint (7-day ceiling). Under ACP drivers (e.g. Antigravity) `dispatch_plan` refreshes it itself through T3's `acp-mcp-call`; elsewhere a stale snapshot is advisory and never forces a re-plan. Fan-outs plan in one call via `tasks: [...]`.
- **Quota Snooze Without Win-Rate Pollution**: Park rate-limited instances or models for `5h` or until `reset_at` with automatic rerouting, scheduled recovery, zero penalty to quality win-rates, and subscription headroom tiers (`premium | standard | minimal | metered`).
- **Deterministic Diff Gate**: Enforces file allowlists, catches `.skip()` / `@ts-ignore` / `# noqa` / assertion drops, and triggers independent cross-family reviews on higher-risk diffs.

## Common Commands

```bash
~/.local/bin/t3-dispatch ui [start|status|stop]             # Open/manage local Web UI
~/.local/bin/t3-dispatch models                                  # List models, roles, quota & 7d win-rates
~/.local/bin/t3-dispatch snooze <instance_or_model> 5h "reason"  # Park rate-limited quota (auto-recovers)
~/.local/bin/t3-dispatch sub <instance_id> minimal               # Set subscription tier
~/.local/bin/t3-dispatch doctor                                  # Check installation & MCP handshake
~/.local/bin/t3-dispatch update [--check]                        # Pull & reinstall, keeping your provider choice
~/.local/bin/t3-dispatch uninstall [--purge] [--dry-run]         # Remove runtime, links & skills (config kept unless --purge)
~/.local/bin/t3-dispatch audit-snapshot                          # Compact routing state, USER-OVERRIDEs & expiring rules
~/.local/bin/t3-dispatch stage <topic>                           # Copy config into proposals/staged-*/ for editing
~/.local/bin/t3-dispatch apply-proposal <dir> [--dry-run]        # Validate, back up, apply, auto-rollback on failure
```

> Personal configs live in `~/.config/t3-dispatch/` and survive upgrades and plain uninstalls; `uninstall --purge` removes them (after a tar.gz backup).

## License

MIT
