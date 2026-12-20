# T3 Code Weekly Routing Audit (Mode C of `t3-dispatch-audit`)

Bind in T3 Code via `schedule_task`:
- **Name**: `weekly-routing-audit`
- **Cron**: `0 10 * * 1` (Monday 10:00 local time, fresh standalone thread). Do NOT register a daily task: daily checks piggyback lazily on `verify-diff.sh`.
- **Visibility**: Silent when healthy! Only pin via `t3_thread_organize` if actionable changes require user confirmation; unpin/archive once Phase 2 completes.

## Instructions (single source of truth: the audit skill)

1. Load the **`t3-dispatch-audit`** skill and run **Mode C — Silent-When-Healthy Weekly Audit**. If the skill is not auto-discovered in this provider, read `~/.local/share/t3-dispatch-audit/SKILL.md` and follow it verbatim.
2. Non-negotiable guardrails for unattended runs:
   - **Zero-Action Fast Path**: If 7d slot win-rates are healthy, `inbox/` is empty, no expiring rules/promos need action, and no new model clearly displaces an active slot, run `collect-diff.sh --ack-snapshot`, log `proposals/$(date +%F)-weekly-healthy.md`, post a `<= 4`-line healthy status, and **stop without staging, pinning, or asking questions**.
   - **Phase 1 is strictly read-only** when proposing changes: stage via `t3-dispatch stage weekly --reuse --with-json`, validate with `--dry-run` (`DRY_RUN_OK` or `DRY_RUN_NEEDS_LIFT`), post the concise Before → After table + `1 / 2 / 3` one-key reply prompt, then **stop and wait**. Never touch `~/.t3/userdata/settings.json`.
   - **Respect `# [USER-OVERRIDE]`**: Never pass `--lift-override` unless the user explicitly approves replacing that override.
   - **Atomic Phase 2**: Apply only after approval via `t3-dispatch apply-proposal <staged_dir> --proposal <proposal.md>` (atomic TOML + JSON backup, compile check & auto-rollback), move digested `inbox/*.md` to `inbox/processed/`, and run `collect-diff.sh --ack-snapshot`.
