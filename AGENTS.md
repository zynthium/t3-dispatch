# t3-dispatch — Agent Guidelines

Multi-model orchestration, quota management, and deterministic diff verification gates for T3 Code (thin Skill + zero-dependency `stdio` MCP + local Web UI).

## Commands & Verification

- Install / sync runtime: `./scripts/install.sh [--orchestrator-providers all|agents,gemini,codex,opencode,claude] [--no-inject-rules] [--link]`
- Health check: `~/.local/bin/t3-dispatch doctor` (checks runtime, MCP handshake, provider isolation, and `compile.sh --check`)
- Validate templates & compile thin skill: `bash scripts/compile.sh --use-templates --check` (omit `--check` to regenerate `skills/t3-dispatch/SKILL.md` after editing `SKILL.md.tmpl`)
- Regression tests: `bash scripts/test-suite.sh` and `bash scripts/test-upgrades.sh`
- Local Web UI: `~/.local/bin/t3-dispatch ui [start|status|stop]` (`127.0.0.1:7331`)

## Tech Stack

- Zero external dependencies (`pip` / `npm` free): Python 3.8+ stdlib, POSIX/Bash scripts, vanilla ES modules for Web UI (`lib/ui/`).

## Layout & Invariants

- `lib/t3_dispatch_core.py` — routing, role policy, quota snooze, batch planning, telemetry, proposal staging/apply.
- `lib/mcp_server.py` — stdio JSON-RPC MCP server exposing `dispatch_plan`, `dispatch_verify`, `dispatch_customize`.
- `lib/web_ui.py` + `lib/ui/` — localhost-only console (static assets + API).
- `bin/t3-dispatch`, `bin/t3-dispatch-mcp` — CLI and MCP entrypoints.
- `scripts/` — `install.sh`, `uninstall.sh`, `doctor.sh`, `compile.sh`, `verify-diff.sh`, `collect-diff.sh`, `test-suite.sh`, `test-upgrades.sh`.
- `skills/t3-dispatch/` — thin trigger (`src/SKILL.md.tmpl` is source of truth; keep compiled `SKILL.md` `< 3KB` and byte-stable for Prompt Cache), `templates/*.example.toml`, `schedules/weekly-hitl-audit.md`.
- `skills/t3-dispatch-audit/` — on-demand audit/bootstrap skill and dated `references/model-baseline.md`.
- **Hard invariants**:
  - Never modify `~/.t3/userdata/settings.json` (read-only discovery only).
  - User mutable config/telemetry lives in `~/.config/t3-dispatch/` and must survive upgrades and plain uninstalls.
  - Respect `# [USER-OVERRIDE]` blocks in `routing.toml`; `apply-proposal` validates via `compile.sh --check` and never rewrites runtime `SKILL.md`.
  - Keep `docs/local/` for gitignored private notes/audits; do not commit private local state.

## Current State (2026-12-30)

- `main` (`fb2278a`): P0/P1 orchestration tax reductions, effort laddering (`auto`/`omit`), warm-reuse TTL governance, `complexity` / `.t3-dispatch/profile.toml` / `cross_family` routing, and `apply-proposal` / `SKILL.md` decoupling are landed and passing `test-suite.sh` + `test-upgrades.sh`.
- User-facing guides: [README.md](README.md), [README.zh-CN.md](README.zh-CN.md), [llms-install.md](llms-install.md).
