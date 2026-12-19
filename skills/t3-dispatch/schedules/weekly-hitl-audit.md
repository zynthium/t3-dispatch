# T3 Code Weekly Empirical Routing & Guardrail Audit (2-Phase HITL)

> For on-demand new-model evaluations or major routing overhauls in chat, invoke the companion **`t3-dispatch-audit`** skill directly (e.g. "用 `t3-dispatch-audit` 调研刚发布的 `<模型>`").

Bind in T3 Code via `schedule_task` (and also trigger ad-hoc in a fresh T3 chat whenever a major new model launches):
- **Name**: `weekly-routing-audit`
- **Cron**: `0 10 * * 1` (Monday 10:00 local time, fresh standalone thread; do NOT register a daily `schedule_task`—daily checks piggyback lazily on `verify-diff.sh` with zero thread clutter).
- **Visibility**: If `t3_thread_organize` is exposed, pin this Phase-1 thread until Phase 2 completes, then unpin/archive.

## Phase 1: 1st-Party Telemetry Digest, Capability Research & Conflict Analysis (Read-Only)
1. **Collect 7-day telemetry, catalog deltas, expiring TTLs & current personal state**:
   ```bash
   ~/.local/share/t3-dispatch/scripts/collect-diff.sh --weekly \
     --out ~/.config/t3-dispatch/proposals/$(date +%F)-weekly-digest.md
   ```
   Read the generated digest plus current `~/.config/t3-dispatch/{routing.toml,channels.toml,quirks.toml,model-prompts.toml}` (and `quota-state.json` if present), and call `orchestrator_capabilities` once to compare against local availability.
2. **Noise-Filtered Community Verification & Baseline Capability Radar**:
   - Run the targeted queries synthesized in Section 5 of the digest (`"<model_id>"` + coding harness + specific failure signature or domain) whenever present.
   - **Baseline External Capability Survey (always run weekly or for any target new model)**: scan the last 14 days of Artificial Analysis Coding/Agent, Terminal-Bench, FrontierCode, and HN/Reddit discussions for the model families actually enabled in the user's `routing.toml` / `orchestrator_capabilities` (plus any newly launched competitors) to catch new releases, coding strength/weakness shifts, TTFT/context-window decay, or silent regressions.
   - **Noise Filter**: drop any post lacking **exact snapshot/effort condition**, **observable mechanism**, and **channel-vs-model isolation**.
3. **Conflict Check, 4-Lever Triage & Proposal Pause**:
   - **Conflict Check vs. User Overrides**: compare external capability findings against existing personal cost overrides in `routing.toml` (e.g., cost-saving primary/fallback swaps), `quota-state.json` subscription tiers, cross-family `[reviewers]` pairing, `T1/T2/T3` orchestrator eligibility (`capability_tier` / `disqualified_from_review`), and existing `quirks.toml` + `model-prompts.toml` rules (identify rules to retire, migrate, or add). Explicitly flag every trade-off or conflict—user-supplied private pricing, quotas, and preferences always take precedence over public benchmarks.
   - Route validated findings to 0-token levers first:
     - **Lever 1 (`channels.toml`)**: Relay discounts, 429s, silent effort downgrades (`cooldown_until`).
     - **Lever 2 (`routing.toml`)**: `t3_provider` bindings, domain strengths, effort bans, `capability_tier`, primary/fallback ordering, cross-family reviewer swaps.
     - **Lever 3 (`quirks.toml` `lever="gate"`)**: Deterministic banned diff regexes for `verify-diff.sh`.
     - **Lever 4 (`quirks.toml` `lever="brief"` / `model-prompts.toml`, `<=25w`, `status="trial"`, `ttl_days=14`)**: Only in-flight trajectory habits (`<=4` rules and `<=120` words/model across edit & review).
   - Write full research notes, conflict analysis, model capability recommendations, and proposed TOML diffs to `~/.config/t3-dispatch/proposals/$(date +%F)-routing-proposal.md`. Post a concise digest covering (A) local telemetry & external benchmark/community takeaways, (B) conflict analysis & recommended routing/guardrail changes, and (C) 3 confirmation questions (private provider/channel pricing & quota shifts, field intuition/personal preference overrides, and apply/partial/skip decision), pin via `t3_thread_organize` if available, and **stop waiting for user confirmation**. Never touch `~/.t3/userdata/settings.json`.

## Phase 2: Apply, Recompile & Archive (After User Confirms)
1. On `skip`: leave config files untouched, unpin thread, and confirm skipped.
2. On approval:
   - Back up modified `~/.config/t3-dispatch/*.toml` files into `~/.config/t3-dispatch/backups/`.
   - Apply approved edits to `channels.toml`, `routing.toml`, `quirks.toml`, and/or `model-prompts.toml` (user's stated private costs/preferences strictly override public benchmarks).
   - Run `~/.local/share/t3-dispatch/scripts/compile.sh` as the mandatory validation gate (cross-family rules, banned efforts, and `<=4` rules / `<=120w` budgets) to regenerate `SKILL.md`.
   - Move digested `inbox/*.md` notes into `inbox/processed/`, run `~/.local/share/t3-dispatch/scripts/collect-diff.sh --ack-snapshot`, and unpin/archive thread via `t3_thread_organize`.
