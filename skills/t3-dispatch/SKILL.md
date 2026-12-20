---
name: t3-dispatch
description: Use before any delegate_task or subagent fan-out in T3 Code (delegate, parallelize, hand off to another model, cross-review). Routes model and effort, locks scope, verifies the diff. Top-level orchestrator only; never inside a delegated worker.
---

# T3 Dispatch Thin Trigger Skill (`2026-12-20 14:24Z`)

Routing, guardrails, Quota Snooze, prompts and Stage-1 verification run inside **`t3-dispatch-mcp`**. **Do NOT read `~/.config/t3-dispatch/*` in chat.**

**Precedence**: explicit user instruction > scope lock + verify > config > defaults. Put only what the user asked (model, effort, worktree) in `user_directive`; it bypasses every routing gate. Never edit `delegate_task_args` by hand; user asks for native subagents win.

1. **Direct vs delegate**: a child thread costs ~75K–125K tokens. Do 2–3 turn edits yourself; delegate multi-file TDD, parallel scans, `>250K` mapping, deep RCA, cross-family checks.
2. **`dispatch_plan` per dispatch** (`caller_model` = your exact model ID, `goal`, `mode`, `domain`, `anchors`, `allow_globs`, `frozen_globs`, `acceptance_criteria`, `non_goals`, `verify_cmds`, `repo_path`); fan-out: one call with `tasks:[…]`. Resolve any `scope_conflicts` or `worktree_warning` before spawning.
   - `orchestrator_capabilities`: at most once per thread, never re-plan for it. Pass it as `sync_capabilities` only if already in context and a plan said `capabilities_stale`, or `delegate_task` rejected the model (`supersedes=<task_id>`).
   - `delegation_blocked`: no `delegate_task`; edit in-thread or suggest `recommended_orchestrators`. If `direct_edit_recommended`, prefer editing in-thread unless isolating context. Else pass `delegate_task_args` unchanged; async only, no external CLIs.
3. **Verify, review, escalate**:
   - Quota stop: `dispatch_verify(task_id, quota_exhausted=true, reset_in="5h")`, then `rerouted_plan.delegate_task_args`; `action: ask_user` means stop.
   - Else `dispatch_verify(task_id, repo_path)` (CLI: `"/opt/t3-dispatch/skills/t3-dispatch/scripts/verify-diff.sh"`). `passed: false`: `escalation_plan.next_plan_args` → `dispatch_plan` (inspect `fail_log_path` / `doom_loop_detected`); `ask_user` = stop; after RCA use `resume_plan_args` (auto-links `artifact_path`).
   - `needs_alt_review`: run `alt_review_delegate_task_args` (checks spec compliance + semantics), then `dispatch_verify(task_id, review_verdict, review_notes)`. Merge worktrees sequentially (`merge_guidance`) and prune post-merge.
4. **Customize**: `dispatch_customize(action, target?, params?)` (`list_models | set_role_policy | set_global_policy | snooze_quota | clear_snooze | set_subscription | set_prompt | remove_prompt | set_channel | add_inbox_note | sync_capabilities | weekly_digest | help`) or `t3-dispatch ui`. Never mutate `~/.t3/userdata/settings.json`. Audit notes: `add_inbox_note` or `~/.config/t3-dispatch/inbox/YYYY-MM-DD-<topic>.md` (`[URGENT]` line 1).
