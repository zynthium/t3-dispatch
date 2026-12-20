---
name: t3-dispatch
description: Use in top-level T3 threads BEFORE >=3 web/doc searches, multi-module/PDF mapping, >=3-file builds/TDD, hard/flaky/race/perf/security RCA, UI/screenshot/CSV checks, PR/diff reviews, or ANY subagent fan-out (replaces raw invoke_subagent/spawn_agent/Agent). Routes model/effort, locks scope, verifies diff. Never in a delegated worker.
---

# T3 Dispatch Thin Trigger Skill (`2026-12-20 17:38Z`)

Routing, gates, Quota Snooze, prompts & Stage-1 checks run in **`t3-dispatch-mcp`**. **Do NOT read `~/.config/t3-dispatch/*` in chat.**

**Precedence**: user ask > scope+verify > config > defaults. Put explicit user asks (model, effort, worktree) in `user_directive` (bypasses gates). Pass `delegate_task_args` verbatim; user asks for native subagents win.

1. **Triage**: keep Q&A, planning, 1–2 quick lookups & 1–2 file edits (`<=3` rounds) in-thread. Delegate: `SCANNER` (`>=3` web/doc searches, repo scans, `>=3`-file mechanical edits), `MAPPER` (multi-module/PDF/spec mapping), `BUILDER` (`>=3`-file features, TDD, parallel `tasks:[…]`), `DEEP_RCA` (hard/flaky/race/perf/security RCA, or fixes failing/exceeding 3 rounds), `VISUAL_DATA` (screenshots/GUI/CSV), PR/diff reviews & skill subagents.
2. **`dispatch_plan`** (`caller_model` = your model ID, `goal`, `mode`, `role`, `domain`, `anchors`, `allow_globs`, `frozen_globs`, `acceptance_criteria`, `non_goals`, `verify_cmds`, `repo_path`); batch: `tasks:[…]`. Fix `scope_conflicts` / `worktree_warning` first.
   - `orchestrator_capabilities`: `<=1`/thread, never re-plan for it. Pass `sync_capabilities` only if in context on `capabilities_stale` or rejected model (`supersedes=<task_id>`).
   - `delegation_blocked`: edit in-thread or suggest `recommended_orchestrators`. `direct_edit_recommended`: prefer in-thread unless isolating noise. Async `delegate_task` only; no external CLIs.
3. **Verify, review, escalate**:
   - Quota stop: `dispatch_verify(task_id, quota_exhausted=true, reset_in="5h")` → `rerouted_plan.delegate_task_args`; `ask_user` = stop.
   - Else `dispatch_verify(task_id, repo_path)` (CLI: `"~/.local/share/t3-dispatch/scripts/verify-diff.sh"`). `passed: false`: `escalation_plan.next_plan_args` → `dispatch_plan` (`fail_log_path` / `doom_loop_detected`); `ask_user` = stop; post-RCA use `resume_plan_args`.
   - `needs_alt_review`: run `alt_review_critics[].delegate_task_args` by lens; submit `critic_verdicts:[{reviewer,verdict,notes},...]`. Legacy single: `alt_review_delegate_task_args`, `review_verdict`, `review_notes`. Any reject vetoes. Merge worktrees via `merge_guidance` and prune.
4. **Customize**: `dispatch_customize(action, target?, params?)` (`action="help"` lists schemas) or `t3-dispatch ui`. Never edit `~/.t3/userdata/settings.json`. Notes: `add_inbox_note` (`urgent=true` adds `[URGENT]`).
