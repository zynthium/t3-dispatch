<div align="center">

# t3-dispatch

**The autopilot layer for [T3 Code](https://github.com/pingdotgg/t3code): route Claude, Codex & Gemini your way—live model/channel/cost tuning, 5h limit failover, anti-shortcut diff gates & cross-model review.**

*Thin `< 3 KB` Skills · Zero-Dependency `stdio` MCP Server · Live Local Web Console*

[![License: MIT](https://img.shields.io/github/license/zynthium/t3-dispatch)](./LICENSE)
[![Python 3.8+](https://img.shields.io/badge/python-3.8%2B-3776AB?logo=python&logoColor=white)](https://www.python.org/)
[![Zero Dependencies](https://img.shields.io/badge/dependencies-zero-brightgreen)](#manual-install)
[![MCP: stdio](https://img.shields.io/badge/MCP-stdio-6E56CF)](#mcp-tools)
[![Platform: macOS | Linux](https://img.shields.io/badge/platform-macOS%20%7C%20Linux-lightgrey)](#manual-install)

[English](./README.md) · [简体中文](./README.zh-CN.md) · [AI Agent Install Guide](./llms-install.md)

</div>

---

## Why t3-dispatch?

Running multiple AI coding providers in T3 Code (Codex, Claude, Gemini / Antigravity, OpenCode) unlocks serious capability—but managing them by hand quickly breaks down:

- **Misallocated models & wasted quota**: Flagship models get burned on boilerplate, while weak models silently stall on multi-file refactors.
- **Black-box or brittle routing**: Static `AGENTS.md` tables and rigid routers can't adapt when a model's real-world feel shifts, a relay channel changes pricing, or you want a cheaper mode mid-sprint.
- **Rate-limit disruption**: Hitting a 5-hour window or 429 stalls your session or unfairly drags down a model's perceived reliability.
- **Silent worker shortcuts**: Delegated subagents touch files outside scope, drop test assertions, or sneak in `.skip()` / `@ts-ignore` / `# noqa`.
- **Prompt-cache bloat**: Heavy monolithic orchestration prompts eat context on every turn and leak into worker-only providers.

**t3-dispatch** adds a lightweight, deterministic control plane around T3 Code's native `delegate_task`—with **zero `pip`/`npm` dependencies**, **100% local execution**, and **read-only T3 discovery**.

---

## How It Works

```mermaid
flowchart LR
    U["User Chat"] --> O["Top-Level Orchestrator<br/>(Thin &lt;3 KB Skill)"]
    O -->|"1. dispatch_plan"| M["t3-dispatch MCP<br/>(Routing · Quota · Gates)"]
    M -->|"target · effort · worktree"| W["T3 delegate_task<br/>(Worker / Isolated Worktree)"]
    W -->|"2. dispatch_verify"| G["Stage-1 Diff Gate<br/>(Scope · Anti-Shortcut · Cmds)"]
    G -->|"Pass + Low Risk"| Done["Accept &amp; Log Telemetry"]
    G -->|"High Risk"| R["Cross-Family Review<br/>(Independent Critic)"]
    G -->|"Fail / Quota Hit"| M
```

1. **Native-first triage**: Simple Q&A, planning, 1–2 file edits, and same-provider lookups stay native with zero orchestration tax.
2. **Smart dispatch (`dispatch_plan`)**: Multi-module mapping, `>=3`-file builds/TDD, parallel worktrees (`tasks: [...]`), deep RCA, and cross-family reviews are routed to the right slot, model tier, and reasoning effort.
3. **Deterministic verification (`dispatch_verify`)**: Every delegated change passes scope allowlists, protected-config checks, anti-shortcut regexes, and verification commands before merging—automatically escalating high-risk diffs to an independent cross-family reviewer or rerouting on quota exhaustion.

---

## Quick Start

### Option 1: One-Prompt AI Install (Recommended)

Paste one line into a new T3 Code chat—your agent handles cloning, provider selection, MCP registration, `doctor` verification, and initial routing bootstrap:

```text
Follow https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md to install and set up t3-dispatch for me.
```

Update or uninstall the same way:

```text
Follow https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md to update t3-dispatch.
Follow https://raw.githubusercontent.com/zynthium/t3-dispatch/main/llms-install.md to uninstall t3-dispatch.
```

> Full step-by-step agent instructions live in [llms-install.md](./llms-install.md).

### Option 2: Manual Install

**Prerequisites**: `bash`, `git`, and Python `3.8+` (zero `pip` or `npm` packages required; macOS & Linux).

```bash
# 1. Clone and install CLI, MCP server & skills
git clone https://github.com/zynthium/t3-dispatch.git ~/.local/src/t3-dispatch
~/.local/src/t3-dispatch/scripts/install.sh

# Optional: restrict top-level orchestrator skills & rule hooks to specific providers
# (worker-only providers stay 100% isolated with zero injected skills or rules)
# ~/.local/src/t3-dispatch/scripts/install.sh --orchestrator-providers gemini,codex

# 2. Register the stdio MCP server once in T3 Code:
#    Settings -> Tools -> + Add server -> Command
#    Name:    t3-dispatch
#    Command: ~/.local/bin/t3-dispatch-mcp   (expand $HOME to an absolute path)

# 3. Verify installation, MCP handshake & compiled templates
t3-dispatch doctor
```

> Make sure `~/.local/bin` is in your `PATH` (default on most Linux distros; on macOS, add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc`).

### First-Time Bootstrap

Start a **new** T3 Code chat (so newly installed MCP tools and skills load) and say:

```text
Bootstrap t3-dispatch routing for my local models.
```

`t3-dispatch-audit` inspects your local T3 models, proposes a tailored role & reviewer mapping, validates it via `--dry-run`, and applies it atomically only after you confirm.

---

## Local Web Console (`t3-dispatch ui`)

No need to memorize CLI flags or hand-edit TOML files—almost every routing, quota, and prompt adjustment can be done visually in your browser with **instant effect (no restart)**:

```bash
t3-dispatch ui                       # Launch in foreground and auto-open http://127.0.0.1:7331
t3-dispatch ui start                 # Run silently in the background (daemon mode)
t3-dispatch ui status                # Show running status, PID & URL (supports --json)
t3-dispatch ui stop                  # Stop the background console
# Optional flags: --port <port> (default 7331) | --no-open
```

Built with zero external dependencies (vanilla ES modules, light/dark theme, strictly bound to `127.0.0.1` with CSRF protection) across three tabs:

![t3-dispatch Web Console — Model Routing & Cross-Family Reviewers](./docs/assets/ui-routing.png)
*Model Routing tab: drag-and-drop role slot priorities, per-slot effort tiers, live 7-day win-rates, and cross-family reviewer queues.*

![t3-dispatch Web Console — Providers, Subscription Tiers & 5h Quota Snooze](./docs/assets/ui-providers.png)
*Providers & Quotas tab: drag-and-drop instance priority, subscription headroom tiers (`premium` / `standard` / `minimal` / `metered`), and one-click 5h quota snooze.*

| Tab | What You Can Do Visually |
| :--- | :--- |
| **Model Routing** | Drag-and-drop model priority queues for each role slot (`SCANNER` / `MAPPER` / `BUILDER` / `DEEP_RCA` / `VISUAL_DATA`) and cross-family reviewers; pick per-slot reasoning effort (`auto` / `low` / `medium` / `high` / `xhigh`); expand **Guardrail Settings** (review mode, reviewer tier floor, strict turn budgets, warm-reuse cache TTL); click any model to edit custom prompts, quirks, or per-model provider overrides |
| **Providers & Quotas** | Drag-and-drop provider instance priority order; click **Quota Snooze** with `1h` / `5h` / `24h` / `7d` presets to park rate-limited accounts or models; switch subscription tiers (`premium \| standard \| minimal \| metered`); edit channel cost multipliers and status |
| **Monitoring & Advanced** | Inspect the **Dispatch Ticket Ledger** and 7-day win-rates; toggle orchestrator/worker (`O/W`) permissions in the **Model Catalog** (auto-syncs provider symlinks & global rules); manage prompts, quirks, and `inbox/` notes; trigger **Daily Pulse** or **Weekly Win-Rate Report** in one click |

---

## Key Features

### Capability Role Slots

Tasks map to five composable slots (or `AUTO` triage), each with primary/fallback models, effort ladders, and worktree defaults:

| Slot | Default Worktree | Typical Use Cases |
| :--- | :---: | :--- |
| `SCANNER` | No | Parallel boilerplate, formatting, log/doc scans, scoped mechanical edits |
| `MAPPER` | No | Long-context (`>250K`) repo mapping, architecture/PDF specs, pre-slicing context |
| `BUILDER` | Yes | `>=3`-file production builds, TDD loops, parallel worktree fan-outs (`tasks: [...]`) |
| `DEEP_RCA` | No | Hard/flaky/race/perf bugs, security & architecture audits, `>3`-round stalls |
| `VISUAL_DATA` | No | UI screenshot checks, desktop automation, CSV/plotting & data scripts |

### Tailor It Live (Your Rules Always Win)

Unlike black-box model routers, **t3-dispatch** treats your hands-on intuition and real costs as first-class policy—every change takes effect on the very next dispatch with **zero restarts**:

| What you want to adjust | How to do it live | Effect |
| :--- | :--- | :--- |
| **Override a model's feel / priority** | Reorder slot priorities, effort tiers, custom prompts, or `quirks.toml` in Web UI (`127.0.0.1:7331`) or chat (`dispatch_customize`) | Immediately changes which model runs and how it's prompted/gated |
| **Switch to cheaper / stricter mode** | Pass `profile="economy" \| "balanced" \| "critical"` or set `.t3-dispatch/profile.toml` per repo | Adjusts effort, review strictness, and cost posture on the fly |
| **Change provider channels or tiers** | Edit channel multipliers/status (`channels.toml`) or run `t3-dispatch sub <instance> minimal` | Preserves scarce subscriptions and routes around degraded or pricier channels |
| **Pin a one-off model in chat** | Simply name the model, effort, or worktree in your prompt (`user_directive`) | Overrides every routing gate for that task and stays sticky across retries |
| **Protect personal habits across audits** | Mark preference-driven slots with `# [USER-OVERRIDE]` | Weekly audits & new-model evaluations flag conflicts instead of overwriting your taste |

### Orchestration, Quota & Governance

- **Dual-Skill Separation & Cache Stability**: Daily routing uses a byte-stable `< 3 KB` trigger (`t3-dispatch`) mounted only on enabled orchestrator providers. Heavy model surveys, conflict analysis, and weekly audits live in on-demand `t3-dispatch-audit`.
- **Role Admission & Anti-Uphill Guardrails**: Lightweight `T1` models default to worker-only; write tasks block weak orchestrators from delegating uphill to stronger tiers (allowing `T2 -> T3` only for read-only `DEEP_RCA` and cross-family reviews). Explicit user requests in chat pass through `user_directive` and override every routing gate (preserved across retries; quota stops ask the user rather than silently switching models).
- **Effort Laddering, Warm-Reuse TTL & Profiles**: Starts bounded tasks at lighter reasoning effort (`auto` / `initial_effort`) and escalates only on failure; governs same-thread warm follow-ups by family cache TTL (`warm_cache_ttl_by_family`); supports `critical | balanced | economy` presets and optional zero-tax per-repo `.t3-dispatch/profile.toml`.
- **Quota Snooze Without Win-Rate Pollution**: Park rate-limited instances or models for `5h` or until `reset_at` with automatic rerouting, scheduled recovery, zero penalty to 7-day quality win-rates, and subscription headroom tiers (`premium | standard | minimal | metered`).
- **Deterministic Diff Gate & Cross-Family Review**: Enforces file `--allow` / `--deny` globs, protects lint/CI/typecheck configs, blocks `.skip()` / `@ts-ignore` / `# noqa` / test-env backdoors / assertion drops, and escalates higher-risk diffs to an independent model family critic.
- **Single Catalog Sync per Thread**: Capabilities snapshots track a `settings.json` fingerprint (7-day ceiling). Under ACP drivers (e.g., Antigravity) `dispatch_plan` refreshes automatically via `acp-mcp-call`; elsewhere stale snapshots remain advisory and never force a re-plan.

---

## Everyday Workflows

- **Daily coding**: Chat normally in T3 Code—model selection, subagent delegation, diff verification, and quota rerouting happen automatically.
- **Visual tuning (recommended)**: Run `t3-dispatch ui` (or `t3-dispatch ui start` in the background) to drag-and-drop priorities, snooze rate-limited quotas, adjust channels/tiers, or edit prompts in the browser—or just ask in chat (`dispatch_customize`).
- **New model launches or routing overhauls**: Open a fresh T3 chat and say `"Evaluate the newly released <model> and suggest routing updates"`. It combines 7-day local telemetry with external benchmarks, highlights conflicts with `# [USER-OVERRIDE]` blocks, and applies changes atomically with backup & auto-rollback only after confirmation.
- **Optional weekly HITL audit**: Schedule `~/.local/share/t3-dispatch/schedules/weekly-hitl-audit.md` via T3 Code's `schedule_task` (e.g. `0 10 * * 1`). Silent when healthy; proposes staged diffs when win-rates dip, rules expire, or better models land.

---

## CLI & MCP Reference

### Common CLI Commands

> Prefer the terminal or scripting? Every adjustment from `t3-dispatch ui` is also available via CLI:

```bash
# Console & inspection
t3-dispatch ui [start|status|stop]                 # Manage localhost Web UI (127.0.0.1:7331)
t3-dispatch models                                 # List models, O/W roles, quota & 7d win-rates
t3-dispatch doctor                                 # Verify runtime, MCP handshake & templates

# Quota & subscription controls
t3-dispatch snooze <instance_or_model> 5h "reason" # Park rate-limited quota (auto-recovers)
t3-dispatch unsnooze <instance_or_model>           # Resume a snoozed model/instance early
t3-dispatch sub <instance_id> minimal              # Set tier: premium|standard|minimal|metered

# Audit & transactional config proposals
t3-dispatch audit-snapshot                         # Compact state, USER-OVERRIDEs & expiring rules
t3-dispatch stage <topic>                          # Copy config into proposals/staged-*/ for review
t3-dispatch apply-proposal <dir> [--dry-run]       # Validate, back up, apply & auto-rollback on error

# Maintenance
t3-dispatch update [--check]                       # Pull & reinstall, keeping provider selection
t3-dispatch uninstall [--purge] [--dry-run]        # Remove runtime & skills (keeps config unless --purge)
```

### MCP Tools

Exposed over `stdio` by `~/.local/bin/t3-dispatch-mcp`:

| Tool | Purpose |
| :--- | :--- |
| `dispatch_plan` | Gate caller/tier, select model/effort/worktree, detect scope conflicts, lock ticket, return `delegate_task_args` (supports `tasks: [...]` batch fan-out) |
| `dispatch_verify` | Run Stage-1 diff & command gates, decide warm follow-up vs. cold retry/RCA, coordinate cross-family critic verdicts, or snooze & reroute on quota exhaustion |
| `dispatch_customize` | Inspect or update roles, tiers, priorities, snoozes, quirks, prompts, and `inbox/` notes directly from chat |

---

## Safety & Privacy Guarantees

- **Zero external dependencies**: Pure Python 3.8+ stdlib, POSIX/Bash, and vanilla ES modules—nothing installed from PyPI or npm.
- **100% local & read-only T3 integration**: Never modifies `~/.t3/userdata/settings.json`; Web UI binds strictly to `127.0.0.1` with CSRF protection.
- **Persistent user state**: Mutable configs and telemetry live in `~/.config/t3-dispatch/`, surviving updates and plain uninstalls (`uninstall --purge` creates a `~/t3-dispatch-state-*.tar.gz` backup first).
- **Respects manual overrides**: `# [USER-OVERRIDE]` blocks in `routing.toml` are protected by default during automated proposals; failed applies roll back every changed TOML/JSON file automatically.

---

## Development & Contributing

Contributions, bug reports, and model-routing improvements are welcome.

```bash
# Link your local checkout directly into ~/.local/share/t3-dispatch for live editing
./scripts/install.sh --link

# Validate templates & verify compiled thin SKILL.md stays byte-stable (< 3 KB)
bash scripts/compile.sh --use-templates --check

# Run full regression & upgrade test suites (isolated from host $HOME)
bash scripts/test-suite.sh
bash scripts/test-upgrades.sh
```

See [AGENTS.md](./AGENTS.md) for architecture layout and repository invariants.

## License

[MIT](./LICENSE) © 2026 t3-dispatch contributors
