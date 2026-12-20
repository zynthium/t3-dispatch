---
name: t3-dispatch
description: Use before any delegate_task or subagent fan-out in T3 Code (delegate, parallelize, hand off to another model, cross-review). Routes model and effort, locks scope, verifies the diff. Top-level orchestrator only; never inside a delegated worker.
---

# T3 Dispatch Thin Trigger Skill (`2026-12-20 04:57Z`)

Routing, role guardrails, custom-model discovery, Quota Snooze, personalized prompts and Stage-1 verification run inside **`t3-dispatch-mcp`**. **Do NOT read `~/.config/t3-dispatch/*` in chat.**

1. **Direct vs delegate**: a fresh child thread costs ~75K–125K uncached tokens. Finish localized 2–3 turn edits yourself; delegate multi-file TDD, parallel scans, `>250K` mapping, deep RCA and cross-family verification.
2. **`dispatch_plan` before every `delegate_task`**:
   - Call `dispatch_plan(caller_model, goal, mode, domain, anchors, allow_globs, verify_cmds, parallel, repo_path)` with your exact active model ID and the absolute repo root. If it returns `capabilities_stale: true`, re-run it once with `orchestrator_capabilities` output in `sync_capabilities`.
   - On `delegation_blocked: true` (weak orchestrator or uphill write), **do NOT call `delegate_task`**: do small edits in-thread or suggest switching the top-level chat to `recommended_orchestrators`. Otherwise pass `delegate_task_args` to `delegate_task` unchanged.
   - Planned tasks always use async `delegate_task`, never external CLIs (`codex exec`, `claude -p`); native subagents only for unplanned read-only lookups. Don't change model/effort mid-thread.
3. **Verify, review, escalate**:
   - Quota/usage-limit stop: `dispatch_verify(task_id, quota_exhausted=true, reset_in="5h")` (0% win-rate penalty), then dispatch `rerouted_plan.delegate_task_args`.
   - Otherwise `dispatch_verify(task_id, repo_path)` (CLI fallback: `"~/.local/share/t3-dispatch/scripts/verify-diff.sh"`). On `passed: false` follow `escalation_plan`: pass `next_plan_args` to `dispatch_plan`; `ask_user` means stop. After an RCA, use `resume_plan_args`.
   - On `needs_alt_review: true`, run `alt_review_delegate_task_args`, then record `dispatch_verify(task_id, review_verdict="approve"|"reject", review_notes)`; a reject also returns `escalation_plan`. Prune parallel worktrees post-merge.
4. **Customization**: `dispatch_customize` (`list_models | set_role_policy | set_global_policy | snooze_quota | clear_snooze | set_subscription | set_prompt | set_channel | weekly_digest`) or `t3-dispatch ui`. Never mutate `~/.t3/userdata/settings.json`. Save pricing/community notes for the weekly audit to `~/.config/t3-dispatch/inbox/YYYY-MM-DD-<topic>.md` (`[URGENT]` on line 1 if urgent).
