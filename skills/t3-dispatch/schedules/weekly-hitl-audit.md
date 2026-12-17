# T3 Code Weekly Empirical Routing & Guardrail Audit (2-Phase HITL)

Bind in T3 Code via `schedule_task`:
- **Name**: `weekly-routing-audit`
- **Cron**: `0 10 * * 1` (Monday 10:00 local time, fresh standalone thread; do NOT register a daily `schedule_task`—daily checks piggyback lazily on `verify-diff.sh` with zero thread clutter).
- **Visibility**: If `t3_thread_organize` is exposed, pin this Phase-1 thread until Phase 2 completes, then unpin/archive.

## Phase 1: 1st-Party Telemetry Digest & Noise-Filtered Research (Read-Only)
1. **Collect 7-day telemetry, catalog deltas, expiring TTLs & inbox notes**:
   ```bash
   ~/.local/share/t3-dispatch/scripts/collect-diff.sh --weekly \
     --out ~/.config/t3-dispatch/proposals/$(date +%F)-weekly-digest.md
   ```
   Read the generated digest and call `orchestrator_capabilities` once to compare against `~/.config/t3-dispatch/routing.toml`.
2. **Noise-Filtered Community Verification**:
   - Run ONLY the targeted queries synthesized in Section 5 of the digest (`"<model_id>"` + coding harness + specific failure signature or domain).
   - Drop any post lacking **exact snapshot/effort condition**, **observable mechanism**, and **channel-vs-model isolation**.
3. **4-Lever Triage & Proposal Pause**:
   Route validated findings to 0-token levers first:
   - **Lever 1 (`channels.toml`)**: Relay discounts, 429s, silent effort downgrades (`cooldown_until`).
   - **Lever 2 (`routing.toml`)**: `t3_provider` bindings, domain strengths, effort bans, reviewer swaps.
   - **Lever 3 (`quirks.toml` `lever="gate"`)**: Deterministic banned diff regexes for `verify-diff.sh`.
   - **Lever 4 (`quirks.toml` `lever="brief"`, `<=25w`, `status="trial"`, `ttl_days=14`)**: Only in-flight trajectory habits (`<=4` rules and `<=120` words/model).
   Write proposed TOML diffs to `~/.config/t3-dispatch/proposals/$(date +%F)-routing-proposal.md`, post a concise review + 2 confirmation questions (channel pricing shifts & field intuition), pin via `t3_thread_organize` if available, and **stop waiting for user confirmation**. Never touch `~/.t3/userdata/settings.json`.

## Phase 2: Apply, Recompile & Archive (After User Confirms)
1. On `skip`: leave config files untouched, unpin thread, and confirm skipped.
2. On approval:
   - Back up modified `~/.config/t3-dispatch/*.toml` files into `~/.config/t3-dispatch/backups/`.
   - Apply approved edits to `channels.toml`, `routing.toml`, and `quirks.toml`.
   - Run `~/.local/share/t3-dispatch/scripts/compile.sh` to validate cross-family/budget invariants and regenerate `SKILL.md`.
   - Move digested `inbox/*.md` notes into `inbox/processed/`, run `~/.local/share/t3-dispatch/scripts/collect-diff.sh --ack-snapshot`, and unpin/archive thread via `t3_thread_organize`.
