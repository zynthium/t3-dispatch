---
name: t3-dispatch
description: Use in top-level T3 threads BEFORE multi-module/PDF mapping, >=3-file builds/TDD, parallel worktrees, hard/flaky/race/perf/sec RCA, UI/CSV checks, cross-family reviews, or quota-safe cross-provider routing. Keep same-provider lookups & native fork subagents native. Never in a worker.
---

# T3 Dispatch Thin Trigger

Routing, gates, Quota Snooze & Stage-1 run in **`t3-dispatch-mcp`**. **Do NOT read `~/.config/t3-dispatch/*`.**
**Precedence**: user ask > scope+verify > config > defaults. Explicit asks (model/effort/worktree/options) go in `user_directive`. Preserve `delegate_task_args` `target`/`isolation`/`task`; user native-subagent asks win.

1. **Triage (Native First)**: keep Q&A, planning, 1–2 file edits (`<=3` rounds), and same-provider lookups/native fork subagents (`Agent`/`spawn_agent`/`invoke_subagent`) native. Use `t3-dispatch` for cross-provider/cross-family routing, worktrees, quota safety, or diff gates: `SCANNER` (cross-provider bulk), `MAPPER`, `BUILDER` (`>=3`-file/TDD/parallel `tasks`), `DEEP_RCA` (hard/flaky/race/perf/sec/pre-code audits or >3-round stall), `VISUAL_DATA`, cross-family reviews.
2. **`dispatch_plan`** (`caller_model`, `goal`, `mode`, `role`, `domain`, `anchors`, `allow_globs`, `frozen_globs`, `acceptance_criteria`, `non_goals`, `verify_cmds`, `repo_path`, `cross_family?`, `parent_thread_id?`); batch `tasks:[…]`. Fix `scope_conflicts`/`worktree_warning` first.
   - `orchestrator_capabilities`: `<=1`/thread; never re-plan. Pass `sync_capabilities` only on `capabilities_stale` or rejected model (`supersedes`).
   - `delegation_blocked`: edit in-thread or suggest `recommended_orchestrators`. `direct_edit_recommended`/`native_fast_path_recommended`: stay native unless isolating noise/crossing families. No external CLIs.
3. **Verify, review, escalate**:
   - Quota stop: `dispatch_verify(task_id, quota_exhausted=true, reset_in="5h")` → `rerouted_plan.delegate_task_args`; `ask_user` = stop.
   - Else `dispatch_verify(task_id, repo_path, child_thread_id?, ctx_k?, idle_s?, parent_thread_id?, usage?)` (`"~/.local/share/t3-dispatch/scripts/verify-diff.sh"`). `warm_followup`: `t3_thread_send_args` ONLY in same non-forked parent before `cache_expires_at`, clean ctx, locked model/effort; else `fallback_plan_args`. Cold retry/RCA: `task_cancel` on `cancel_child_recommended`/`doom_loop_detected`, then `dispatch_plan` `next_plan_args` (+ `verified_facts`/`disproven_approaches`); `ask_user` = stop; post-RCA: `resume_plan_args`.
   - `needs_alt_review`: run `alt_review_critics[].delegate_task_args` (prepend `inline_review_bundle` if deduplicated); submit `critic_verdicts`. Any reject vetoes. Merge worktrees via `merge_guidance` & prune.
4. **Customize**: `dispatch_customize(action, target?, params?)` (`action="help"`) or `t3-dispatch ui`. Never edit `settings.json`. Notes: `add_inbox_note`.
