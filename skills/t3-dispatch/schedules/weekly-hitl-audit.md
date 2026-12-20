# T3 Code Weekly Routing Audit (Mode C of `t3-dispatch-audit`)

Bind in T3 Code via `schedule_task`:
- **Name**: `weekly-routing-audit`
- **Cron**: `0 10 * * 1` (Monday 10:00 local time, fresh standalone thread). Do NOT register a daily task: daily checks piggyback lazily on `verify-diff.sh`.
- **Visibility**: If `t3_thread_organize` is exposed, pin this thread until Phase 2 completes, then unpin/archive.

## Instructions (single source of truth: the audit skill)

1. Load the **`t3-dispatch-audit`** skill and run it in **Mode C — Weekly Empirical Audit**, end to end. If the skill is not auto-discovered in this provider, read `~/.local/share/t3-dispatch-audit/SKILL.md` and follow it verbatim. Do not follow any older procedure copied elsewhere.
2. Non-negotiable guardrails (restated here because this run is unattended; the skill is authoritative for everything else):
   - **Phase 1 is read-only.** Write only under `~/.config/t3-dispatch/proposals/` (digest, proposal, `t3-dispatch stage` copies), post the A/B/C/D summary, then **stop and wait** for the user's reply. Never touch `~/.t3/userdata/settings.json`.
   - **Split objective findings from personal overrides**: objective capability facts go to `routing.toml` `[[models]]` / `quirks.toml`; costs, quotas, role eligibility and personal prompts go to `channels.toml`, `t3-dispatch sub|role`, `model-prompts.toml`.
   - **Never overwrite or remove a `# [USER-OVERRIDE]` block** in `routing.toml` unless the user explicitly says to lift or change it (only then pass `--lift-override <SLOT>`). User-stated private pricing and preferences beat public benchmarks.
   - **Phase 2 only after explicit approval**, and only via `t3-dispatch apply-proposal <staged_dir>` (backup, apply, `compile.sh`, automatic rollback). Never hand-edit live TOML files. Then `collect-diff.sh --ack-snapshot`.
