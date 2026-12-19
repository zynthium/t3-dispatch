---
name: t3-dispatch
description: T3 Code top-level orchestrator ONLY (drives `dispatch_plan`, `delegate_task`, `dispatch_verify`, Quota Snooze rerouting, and role/prompt customization). Never load inside a delegated worker thread.
---

# T3 Dispatch Thin Trigger Skill (`2026-12-19 08:22Z`)

All model routing, orchestrator/worker role guardrails, `~/.t3/userdata/settings.json` custom-model discovery, Quota Snooze, personalized prompts, and Stage-1 verification run inside **`t3-dispatch-mcp`**—**do NOT read `~/.config/t3-dispatch/*` files in chat**.

1. **Direct-vs-Delegate & Weak-Orchestrator Stop**: Cold-scanning in a fresh child thread costs ~75K–125K uncached tokens. Finish localized 2–3 turn edits directly; delegate multi-file TDD, parallel scans, `>250K` mapping, deep RCA, and cross-family verification.
2. **Caller-gated `dispatch_plan` before `delegate_task`**:
   - Pass `orchestrator_capabilities` once in `sync_capabilities` on the first delegation in a thread.
   - Call `dispatch_plan(caller_model, goal, mode, domain, anchors, allow_globs, verify_cmds, parallel)` passing your exact active model ID in `caller_model`.
   - If `delegation_blocked: true` (lightweight/unchecked orchestrator or forbidden uphill write-dispatch), **do NOT call `delegate_task`**—finish small edits directly in-thread or suggest switching the top-level T3 chat to `recommended_orchestrators`. Otherwise pass `delegate_task_args` straight to `delegate_task`.
   - Never bypass T3 via external CLI subagents (e.g. `codex exec`, `claude -p`); keep parallel fan-out pure async `delegate_task` (don't mix native foreground subagents in the same turn) and don't change model/effort mid-thread.
3. **Deterministic gate & Quota Snooze decoupling**:
   - On subscription/quota limit stops, call `dispatch_verify(task_id, quota_exhausted=true, reset_in="5h")` to snooze with 0% win-rate penalty and dispatch `rerouted_plan.delegate_task_args`.
   - Otherwise call `dispatch_verify(task_id, repo_path)` (CLI fallback: `"~/.local/share/t3-dispatch/scripts/verify-diff.sh"`). Reject on `passed: false`; run `alt_review_delegate_task_args` when `needs_alt_review: true`, and prune parallel worktrees post-merge.
   - **Failure escalation**: if a `SCANNER` worker misses once, re-plan to `BUILDER`/`MAPPER`; after 2 stalls on the same root cause, `task_cancel` and escalate to a higher-tier worker or `role="DEEP_RCA"`.
4. **Live role matrix, Quota Snooze & prompts**:
   - Use `dispatch_customize` (`list_models | set_role_policy | set_global_policy | snooze_quota | clear_snooze | set_subscription | set_prompt | set_channel | weekly_digest`) or `t3-dispatch ui`. Never mutate `~/.t3/userdata/settings.json`.
   - For "save for weekly review" pricing/community notes, write concise takeaways to `~/.config/t3-dispatch/inbox/YYYY-MM-DD-<topic>.md` (`[URGENT]` on line 1 if urgent).
