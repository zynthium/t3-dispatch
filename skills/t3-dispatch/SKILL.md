---
name: t3-dispatch
description: Use in top-level T3 threads BEFORE >=3 web/doc searches, multi-module/PDF mapping, >=3-file builds/TDD, hard/flaky/race/perf/security RCA, UI/screenshot/CSV checks, PR/diff reviews, or ANY subagent fan-out (replaces raw invoke_subagent/spawn_agent/Agent). Routes model/effort, locks scope, verifies diff. Never in a delegated worker.
---

# T3 Dispatch Thin Trigger Skill (`2026-12-22 18:26Z`)

Routing, gates, Quota Snooze, prompts & Stage-1 run in **`t3-dispatch-mcp`**. **Do NOT read `~/.config/t3-dispatch/*`.**

**Precedence**: user ask > scope+verify > config > defaults. Explicit user asks (model/effort/worktree) go in `user_directive` (bypasses gates). Pass `delegate_task_args` verbatim; user native-subagent asks win.

1. **Triage**: keep Q&A, planning, 1–2 lookups & 1–2 file edits (`<=3` rounds) in-thread. Delegate: `SCANNER` (`>=3` searches/scans/mech edits), `MAPPER` (multi-module/PDF/spec), `BUILDER` (`>=3`-file/TDD/parallel `tasks`), `DEEP_RCA` (hard/flaky/race/perf/sec RCA or >3-round stall), `VISUAL_DATA` (UI/GUI/CSV), reviews & skill subagents.
2. **`dispatch_plan`** (`caller_model`, `goal`, `mode`, `role`, `domain`, `anchors`, `allow_globs`, `frozen_globs`, `acceptance_criteria`, `non_goals`, `verify_cmds`, `repo_path`, `parent_thread_id?`); batch: `tasks:[…]`. Fix `scope_conflicts`/`worktree_warning` first.
   - `orchestrator_capabilities`: `<=1`/thread; never re-plan. Pass `sync_capabilities` only on `capabilities_stale` or rejected model (`supersedes=<task_id>`).
   - `delegation_blocked`: edit in-thread or suggest `recommended_orchestrators`. `direct_edit_recommended`: prefer in-thread unless isolating noise. Async `delegate_task` only; no external CLIs.
3. **Verify, review, escalate**:
   - Quota stop: `dispatch_verify(task_id, quota_exhausted=true, reset_in="5h")` → `rerouted_plan.delegate_task_args`; `ask_user` = stop.
   - Else `dispatch_verify(task_id, repo_path, child_thread_id?, ctx_k?, idle_s?, parent_thread_id?)` (`"~/.local/share/t3-dispatch/scripts/verify-diff.sh"`). `warm_followup`: `t3_thread_send_args` ONLY in same non-forked parent, before `cache_expires_at`, clean context, locked model/effort; else `fallback_plan_args`. Cold retry/RCA: `task_cancel` on `cancel_child_recommended`/`doom_loop_detected`, then `dispatch_plan` `next_plan_args` (+ `verified_facts`/`disproven_approaches`); `ask_user` = stop; post-RCA: `resume_plan_args`.
   - `needs_alt_review`: run `alt_review_critics[].delegate_task_args`; submit `critic_verdicts` (legacy: `review_verdict`/`review_notes`). Any reject vetoes. Merge worktrees via `merge_guidance` & prune.
4. **Customize**: `dispatch_customize(action, target?, params?)` (`action="help"`) or `t3-dispatch ui`. Never edit `~/.t3/userdata/settings.json`. Notes: `add_inbox_note` (`urgent=true` → `[URGENT]`).
