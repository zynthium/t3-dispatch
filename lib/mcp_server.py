#!/usr/bin/env python3
"""Zero-dependency MCP (Model Context Protocol) stdio server for t3-dispatch (v3.2.0).

Exposes 3 ultra-compact tools:
  1. dispatch_plan      — Enforces caller_model orchestrator allowlist & anti-uphill tier lock, selects best non-snoozed worker, injects prompts & locks ticket
  2. dispatch_verify    — Runs verify-diff gate on locked ticket (or handles quota_exhausted snooze + instant reroute)
  3. dispatch_customize — Manages orchestrator/worker role checkboxes, capability tiers, Quota Snooze, subscription tiers & personalized prompts
"""

import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import t3_dispatch_core as core  # noqa: E402

SERVER_INFO = {"name": "t3-dispatch-mcp", "version": "3.2.0"}
DEFAULT_PROTOCOL_VERSION = "2024-11-05"

TOOLS_MANIFEST = [
    {
        "name": "dispatch_plan",
        "description": "Top-level T3 orchestrator ONLY. Verifies caller_model is an approved orchestrator, blocks uphill write-delegation to stronger models, picks best non-snoozed worker from the can_delegate pool, injects personalized prompts, locks scope ticket, and returns delegate_task args (or delegation_blocked=true). An explicit user instruction (user_directive) overrides every routing gate. Pass `tasks` to plan a parallel fan-out in ONE call. capabilities_stale is advisory: never re-plan just to sync.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "caller_model": {
                    "type": "string",
                    "description": "Active top-level orchestrator model ID or <instance>:<model> (e.g. 'codex:gpt-6.3-astra' or 'gemini-4-carbon'). Required for orchestrator eligibility & anti-uphill tier verification.",
                },
                "goal": {"type": "string", "description": "Task goal and acceptance criteria (required unless `tasks` is given)."},
                "mode": {"type": "string", "enum": ["edit", "read_only"], "default": "edit"},
                "role": {"type": "string", "enum": ["AUTO", "SCANNER", "MAPPER", "BUILDER", "DEEP_RCA", "VISUAL_DATA"], "default": "AUTO"},
                "domain": {"type": "string", "description": "Domain tag (e.g. ts-frontend, sql-migration, rust-async)."},
                "anchors": {"type": "array", "items": {"type": "string"}},
                "allow_globs": {"type": "array", "items": {"type": "string"}},
                "deny_globs": {"type": "array", "items": {"type": "string"}},
                "frozen_globs": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Shared interface/contract files kept read-only (added to anchors and deny_globs across parallel workers).",
                },
                "acceptance_criteria": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Concrete verifiable acceptance criteria locked on the ticket and checked by Stage-2 spec-compliance review.",
                },
                "non_goals": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Explicit out-of-scope items the worker must not modify or invent.",
                },
                "artifact_out": {
                    "type": "boolean",
                    "description": "Allocate a .git/t3-dispatch/artifacts/<task_id>.md file for read-only output handoff (default: true for MAPPER/DEEP_RCA).",
                },
                "verify_cmds": {"type": "array", "items": {"type": "string"}},
                "gate_exemptions": {
                    "type": "object",
                    "description": "Explicit Stage-1 verify-diff exemptions for legitimate refactors (e.g. deleting obsolete assertions, editing lint/TS configs, or allowing empty diff).",
                    "properties": {
                        "allow_empty_diff": {"type": "boolean"},
                        "allow_assertion_drop": {"type": "boolean"},
                        "allow_protected_configs": {"type": "boolean"},
                        "allow_shortcuts": {
                            "type": "array",
                            "items": {"type": "string", "enum": ["test_skip", "type_suppress", "lint_suppress", "test_backdoor"]},
                        },
                    },
                },
                "parallel": {"type": "boolean", "default": False},
                "preferred_model": {"type": "string", "description": "Orchestrator's own soft preference; still subject to every gate. For a model the USER named, use user_directive.model."},
                "user_directive": {
                    "type": "object",
                    "description": "ONLY what the user explicitly asked for in chat. model: pins the worker and bypasses caller/allowlist/uphill/snooze gates (kept on retries; quota stop asks the user instead of rerouting). effort: used as-is (nearest T3-legal value). isolation: worktree|shared.",
                    "properties": {
                        "model": {"type": "string", "description": "<instance>:<model> or bare model id."},
                        "effort": {"type": "string"},
                        "isolation": {"type": "string", "enum": ["worktree", "shared"]},
                        "reason": {"type": "string", "description": "Short quote of the user's instruction."},
                    },
                },
                "tasks": {
                    "type": "array",
                    "description": "Batch fan-out (<=20): each item takes per-task fields (goal, mode, role, domain, anchors, allow_globs, deny_globs, frozen_globs, acceptance_criteria, non_goals, artifact_out, verify_cmds, preferred_model, user_directive, parallel, repo_path); top-level fields are shared defaults. Edit batches with >1 edit task default to parallel worktrees with automatic collision checks & mutual exclusion.",
                    "items": {"type": "object"},
                },
                "supersedes": {"type": "string", "description": "task_id of an undispatched plan this one replaces (e.g. delegate_task rejected the model); marks it SUPERSEDED."},
                "repo_path": {"type": "string", "description": "Absolute repo path; locks base commit + pre-existing dirty files for dispatch_verify (default: server cwd)."},
                "retry_of": {"type": "string", "description": "task_id of the failed attempt this plan retries (set automatically in escalation_plan.next_plan_args)."},
                "sync_capabilities": {"description": "orchestrator_capabilities output (raw or MCP envelope). Send only when it is already in this thread's context AND a previous dispatch_plan returned capabilities_stale=true, or after delegate_task rejected a model."},
            },
            "required": ["caller_model"],
        },
    },
    {
        "name": "dispatch_verify",
        "description": "Top-level T3 orchestrator ONLY. Verifies completed subagent against locked ticket, OR if quota_exhausted=true, parks the instance via Quota Snooze (0% win-rate penalty) and returns an instant rerouted_plan.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_id": {"type": "string", "description": "Ticket ID returned by dispatch_plan."},
                "repo_path": {"type": "string", "description": "Git repository or child worktree path (defaults to repo_root locked at dispatch_plan)."},
                "base_ref": {"type": "string", "description": "Override diff base (default: base commit locked at dispatch_plan, else HEAD)."},
                "turns": {"type": "integer", "default": 0},
                "ctx_k": {"type": "integer", "default": 0},
                "http_429": {"type": "integer", "default": 0},
                "quota_exhausted": {"type": "boolean", "default": False, "description": "Set true if task stopped due to subscription/quota limit rather than code failure."},
                "reset_in": {"type": "string", "default": "5h", "description": "Quota snooze duration (e.g. '5h', '24h', '30m')."},
                "reset_at": {"type": "string", "description": "Optional explicit ISO-8601 UTC quota reset time."},
                "snooze_scope": {"type": "string", "enum": ["instance", "model"], "default": "instance"},
                "quota_reason": {"type": "string"},
                "inline_bundle": {"type": "boolean", "default": False, "description": "Inline the full review diff in alt_review_delegate_task_args (only for reviewers on another machine; default passes a file path)."},
                "review_verdict": {"type": "string", "enum": ["approve", "reject"], "description": "Record the alt reviewer's verdict for task_id (skips the gate; reject returns escalation_plan)."},
                "review_notes": {"type": "string", "description": "Short reviewer evidence (path:line) stored with the verdict."},
            },
            "required": ["task_id"],
        },
    },
    {
        "name": "dispatch_customize",
        "description": "List T3 models/roles/win-rates/snoozes, configure orchestrator/worker checkboxes & capability tiers ('set_role_policy'/'set_global_policy'), set Quota Snooze ('snooze_quota'/'clear_snooze'), set subscription tier ('set_subscription'), or edit personalized prompts/channels.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": [
                        "list_models", "set_role_policy", "set_global_policy",
                        "snooze_quota", "clear_snooze", "set_subscription",
                        "set_prompt", "remove_prompt", "set_channel",
                        "add_inbox_note", "sync_capabilities", "weekly_digest"
                    ],
                },
                "target": {"type": "string", "description": "Instance ID (e.g. 'codex'), <instance>:<model>, *:<model_glob>, or 'all'."},
                "can_orchestrate": {"type": "boolean", "description": "Allow model to act as top-level orchestrator (set_role_policy)."},
                "can_delegate": {"type": "boolean", "description": "Allow model to be dispatched as subagent/reviewer worker (set_role_policy)."},
                "capability_tier": {"type": "integer", "enum": [1, 2, 3], "description": "1=T1 lightweight, 2=T2 workhorse, 3=T3 flagship (set_role_policy)."},
                "reset_default": {"type": "boolean", "description": "Reset role policy override back to smart defaults (set_role_policy)."},
                "forbid_uphill_edit": {"type": "boolean", "description": "Block weaker orchestrators from dispatching stronger workers on edit tasks (set_global_policy)."},
                "allow_t2_readonly_t3": {"type": "boolean", "description": "Allow T2 orchestrators to consult T3 models on read-only DEEP_RCA/review (set_global_policy)."},
                "block_unknown_caller": {"type": "boolean", "description": "Block dispatch_plan when caller_model is missing or unknown (set_global_policy)."},
                "subscription_tier": {"type": "string", "enum": ["minimal", "standard", "premium", "metered"]},
                "reset_in": {"type": "string", "description": "Snooze duration (e.g. '5h', '24h') for snooze_quota."},
                "reset_at": {"type": "string", "description": "Explicit ISO-8601 UTC reset timestamp for snooze_quota."},
                "edit_prompt": {"type": "string"},
                "review_prompt": {"type": "string"},
                "preferred_domains": {"type": "array", "items": {"type": "string"}},
                "avoid_domains": {"type": "array", "items": {"type": "string"}},
                "default_effort": {"type": "string"},
                "banned_efforts": {"type": "array", "items": {"type": "string"}},
                "status": {"type": "string", "enum": ["active", "trial", "disabled"]},
                "ttl_days": {"type": "integer"},
                "notes": {"type": "string", "description": "Human notes, or note body when action='add_inbox_note'."},
                "urgent": {"type": "boolean", "description": "Prefix [URGENT] on line 1 when action='add_inbox_note'."},
                "channel_id": {"type": "string"},
                "cost_multiplier": {"type": "number"},
                "channel_status": {"type": "string", "enum": ["healthy", "throttled", "cooldown", "down", "disabled"]},
                "expires_at": {"type": "string"},
                "cooldown_until": {"type": "string"},
                "capabilities": {"description": "Raw orchestrator_capabilities payload."},
            },
            "required": ["action"],
        },
    },
]


def _handle_customize(args):
    act = str(args.get("action") or "list_models")
    if act == "sync_capabilities":
        payload = args.get("capabilities")
        source = "caller"
        if not payload:  # no payload: try T3's ACP fast path instead of making the agent paste it
            payload, why = core.fetch_capabilities_via_acp()
            if payload is None:
                return {"synced": 0, "self_sync": why, "hint": "Pass orchestrator_capabilities output in `capabilities`."}
            source = "acp_self_sync"
        snap = core.save_capabilities_snapshot(payload)
        return {"synced": len(snap["models"]), "synced_at": snap["synced_at"], "source": source}

    if act == "set_role_policy":
        res = core.set_model_role_policy(
            target=str(args.get("target") or ""),
            can_orchestrate=args.get("can_orchestrate") if "can_orchestrate" in args else None,
            can_delegate=args.get("can_delegate") if "can_delegate" in args else None,
            capability_tier=args.get("capability_tier") if "capability_tier" in args else None,
            reset_default=bool(args.get("reset_default", False)),
        )
        return {"status": "saved", **res}

    if act == "set_global_policy":
        res = core.set_global_role_policy(args)
        return {"status": "saved", **res}

    if act == "snooze_quota":
        entry = core.set_quota_snooze(
            scope=str(args.get("target") or ""),
            reset_in=str(args.get("reset_in") or "5h"),
            reset_at=str(args.get("reset_at") or ""),
            reason=str(args.get("notes") or "Subscription quota window exhausted"),
        )
        return {"status": "snoozed", "win_rate_penalized": False, "snooze": entry}

    if act == "clear_snooze":
        res = core.clear_quota_snooze(str(args.get("target") or "all"))
        return {"status": "cleared", **res}

    if act == "set_subscription":
        res = core.set_instance_subscription(
            instance_id=str(args.get("target") or ""),
            tier=str(args.get("subscription_tier") or "standard"),
        )
        return {"status": "saved", **res}

    if act == "list_models":
        if args.get("capabilities"):
            core.save_capabilities_snapshot(args["capabilities"])
        reg = core.build_registered_models_catalog()
        compact_models = []
        for m in reg["models"]:
            p = m["personalization"]
            t7 = m["telemetry_7d"]
            compact_models.append({
                "key": m["key"],
                "t3_provider": m["t3_provider"],
                "family": m["family"],
                "capability_tier": m["capability_tier"],
                "capability_tier_label": m["capability_tier_label"],
                "can_orchestrate": m["can_orchestrate"],
                "can_delegate": m["can_delegate"],
                "subscription_tier": m["subscription_tier"],
                "quota_snoozed": m["quota_snoozed"],
                "quota_snooze_info": m["quota_snooze_info"],
                "enabled": m["enabled"],
                "hidden_in_t3": m["hidden_in_t3"],
                "sources": m["sources"],
                "efforts": m["allowed_efforts"],
                "win_rate_7d_pct": t7["win_rate_pct"],
                "first_pass_rate_7d_pct": t7.get("first_pass_rate_pct"),
                "attempts_per_success_7d": t7.get("attempts_per_success"),
                "avg_worker_elapsed_s_7d": t7.get("avg_worker_elapsed_s"),
                "runs_7d": t7["runs"],
                "quality_runs_7d": t7["runs"],
                "quota_events_7d": t7["quota_events"],
                "review_rejects_7d": t7.get("review_rejects", 0),
                "review_approves_7d": t7.get("review_approves", 0),
                "edit_prompt_words": p["edit_word_count"],
                "edit_rules": p["edit_rules"],
                "review_rules": p["review_rules"],
                "preferred_domains": p["preferred_domains"],
            })
        return {
            "t3_settings": reg["t3_settings"],
            "capabilities_synced_at": reg["capabilities_synced_at"],
            "role_policy_global": reg["role_policy_global"],
            "orchestrator_candidates": reg["orchestrator_candidates"],
            "worker_candidates": reg["worker_candidates"],
            "instances": reg["instances"],
            "active_snoozes": reg["active_snoozes"],
            "models": compact_models,
            "channels": reg["channels"],
        }

    if act == "set_prompt":
        saved = core.upsert_model_prompt(args)
        return {"status": "saved", "prompt": saved}

    if act == "remove_prompt":
        rem = core.delete_model_prompt(str(args.get("target") or ""))
        return {"status": "removed", "remaining_prompts": rem}

    if act == "set_channel":
        ch_entry = {
            "id": args.get("channel_id") or args.get("target"),
            "status": args.get("channel_status"),
            "cost_multiplier": args.get("cost_multiplier"),
            "expires_at": args.get("expires_at"),
            "cooldown_until": args.get("cooldown_until"),
            "notes": args.get("notes"),
        }
        saved_ch = core.upsert_channel(ch_entry)
        return {"status": "saved", "channel": saved_ch}

    if act == "add_inbox_note":
        saved_note = core.add_inbox_note(
            text=str(args.get("notes") or args.get("edit_prompt") or ""),
            topic=str(args.get("target") or ""),
            urgent=bool(args.get("urgent", False)),
        )
        return {"status": "saved", **saved_note}

    if act == "weekly_digest":
        collector = os.path.join(core.get_runtime_dir(), "scripts", "collect-diff.sh")
        env_clean = dict(os.environ)
        env_clean.pop("BASH_ENV", None)
        proc = subprocess.run(
            ["bash", collector, "--weekly", "--state-dir", core.get_state_dir()],
            env=env_clean,
            capture_output=True,
            text=True,
        )
        return {"exit_code": proc.returncode, "digest_markdown": proc.stdout.strip() or proc.stderr.strip()}

    raise ValueError(f"Unsupported customize action: {act}")


def _plan_kwargs(args):
    return dict(
        goal=str(args.get("goal") or ""),
        caller_model=str(args.get("caller_model") or ""),
        mode=str(args.get("mode") or "edit"),
        role=str(args.get("role") or "AUTO"),
        domain=str(args.get("domain") or "general"),
        anchors=args.get("anchors") or [],
        allow_globs=args.get("allow_globs") or [],
        deny_globs=args.get("deny_globs") or [],
        frozen_globs=args.get("frozen_globs") or [],
        acceptance_criteria=args.get("acceptance_criteria") or [],
        non_goals=args.get("non_goals") or [],
        artifact_out=args.get("artifact_out") if "artifact_out" in args else None,
        verify_cmds=args.get("verify_cmds") or [],
        gate_exemptions=args.get("gate_exemptions") or None,
        parallel=bool(args.get("parallel", False)),
        preferred_model=str(args.get("preferred_model") or ""),
        repo_path=str(args.get("repo_path") or ""),
        retry_of=str(args.get("retry_of") or ""),
        user_directive=args.get("user_directive") or None,
    )


def _handle_plan(args):
    tasks = args.get("tasks")
    if tasks:
        if not isinstance(tasks, list) or not all(isinstance(t, dict) for t in tasks):
            raise ValueError("tasks must be a list of objects")
        shared = {k: v for k, v in args.items() if k not in ("tasks", "sync_capabilities", "supersedes", "retry_of")}
        edit_n = sum(1 for t in tasks if str(t.get("mode") or shared.get("mode") or "edit") == "edit")
        kw_list = []
        for t in tasks:
            merged = {**shared, **t}
            if not str(merged.get("goal") or "").strip():
                raise ValueError("every batch task needs a goal")
            if "parallel" not in t and "parallel" not in shared:
                merged["parallel"] = edit_n > 1
            kw_list.append(_plan_kwargs(merged))
        return core.plan_batch(kw_list, sync_capabilities=args.get("sync_capabilities"))
    if not str(args.get("goal") or "").strip():
        raise ValueError("dispatch_plan needs `goal` (or `tasks` for a batch)")
    return core.plan_and_lock_task(
        sync_capabilities=args.get("sync_capabilities"),
        supersedes=str(args.get("supersedes") or ""),
        **_plan_kwargs(args),
    )


def dispatch_tool_call(name, arguments):
    args = arguments if isinstance(arguments, dict) else {}
    if name == "dispatch_plan":
        return _handle_plan(args)
    if name == "dispatch_verify":
        return core.verify_locked_task(
            task_id=str(args["task_id"]),
            repo_path=str(args.get("repo_path") or ""),
            base_ref=str(args.get("base_ref") or ""),
            turns=int(args.get("turns") or 0),
            ctx_k=int(args.get("ctx_k") or 0),
            http_429=int(args.get("http_429") or 0),
            quota_exhausted=bool(args.get("quota_exhausted", False)),
            reset_in=str(args.get("reset_in") or "5h"),
            reset_at=str(args.get("reset_at") or ""),
            snooze_scope=str(args.get("snooze_scope") or "instance"),
            quota_reason=str(args.get("quota_reason") or ""),
            inline_bundle=bool(args.get("inline_bundle", False)),
            review_verdict=str(args.get("review_verdict") or ""),
            review_notes=str(args.get("review_notes") or ""),
        )
    if name == "dispatch_customize":
        return _handle_customize(args)
    raise KeyError(f"Unknown tool: {name}")


def handle_rpc_message(msg):
    method = msg.get("method", "")
    msg_id = msg.get("id", None)
    params = msg.get("params") if isinstance(msg.get("params"), dict) else {}

    if msg_id is None:
        return None

    if method == "initialize":
        client_ver = str(params.get("protocolVersion") or DEFAULT_PROTOCOL_VERSION)
        supported = client_ver if client_ver in ("2024-11-05", "2025-03-26", "2025-06-18") else DEFAULT_PROTOCOL_VERSION
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "result": {
                "protocolVersion": supported,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": SERVER_INFO,
            },
        }

    if method == "ping":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOLS_MANIFEST}}

    if method == "tools/call":
        tname = str(params.get("name") or "")
        targs = params.get("arguments") or {}
        try:
            payload = dispatch_tool_call(tname, targs)
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}],
                    "isError": False,
                },
            }
        except KeyError as kerr:
            return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": -32601, "message": str(kerr)}}
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps({"error": str(exc)}, ensure_ascii=False)}],
                    "isError": True,
                },
            }

    return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": -32601, "message": f"Method not found: {method}"}}


def serve_stdio():
    stdin_buf = sys.stdin.buffer
    stdout_buf = sys.stdout.buffer

    while True:
        first_line = stdin_buf.readline()
        if not first_line:
            break
        stripped = first_line.strip()
        if not stripped:
            continue

        if stripped.lower().startswith(b"content-length:"):
            try:
                length = int(stripped.split(b":", 1)[1].strip())
            except ValueError:
                continue
            while True:
                hdr = stdin_buf.readline()
                if not hdr or hdr in (b"\r\n", b"\n"):
                    break
            body = stdin_buf.read(length)
            if not body:
                break
            try:
                msg = json.loads(body.decode("utf-8"))
            except Exception:
                continue
            resp = handle_rpc_message(msg)
            if resp is not None:
                raw_out = json.dumps(resp, ensure_ascii=False).encode("utf-8")
                stdout_buf.write(f"Content-Length: {len(raw_out)}\r\n\r\n".encode("ascii") + raw_out)
                stdout_buf.flush()
        else:
            try:
                msg = json.loads(stripped.decode("utf-8"))
            except Exception:
                continue
            resp = handle_rpc_message(msg)
            if resp is not None:
                raw_out = (json.dumps(resp, ensure_ascii=False) + "\n").encode("utf-8")
                stdout_buf.write(raw_out)
                stdout_buf.flush()


if __name__ == "__main__":
    serve_stdio()
