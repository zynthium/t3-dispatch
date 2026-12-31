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
        "description": "Top-level orchestrator ONLY. Gate caller/tier, pick worker, lock ticket, return delegate_task_args. user_directive overrides gates; tasks for batch.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "caller_model": {"type": "string", "description": "Active model or instance:model."},
                "goal": {"type": "string", "description": "Task goal (required unless tasks set)."},
                "mode": {"type": "string", "enum": ["edit", "read_only"], "default": "edit"},
                "role": {"type": "string", "enum": ["AUTO", "SCANNER", "MAPPER", "BUILDER", "DEEP_RCA", "VISUAL_DATA"], "default": "AUTO"},
                "domain": {"type": "string", "description": "e.g. ts-frontend."},
                "anchors": {"type": "array", "items": {"type": "string"}},
                "allow_globs": {"type": "array", "items": {"type": "string"}},
                "deny_globs": {"type": "array", "items": {"type": "string"}},
                "frozen_globs": {"type": "array", "items": {"type": "string"}, "description": "Read-only contract globs."},
                "acceptance_criteria": {"type": "array", "items": {"type": "string"}},
                "non_goals": {"type": "array", "items": {"type": "string"}},
                "artifact_out": {"type": "boolean", "description": "Handoff artifact (default true for MAPPER/DEEP_RCA)."},
                "verify_cmds": {"type": "array", "items": {"type": "string"}},
                "gate_exemptions": {
                    "type": "object",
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
                "parallel": {"type": "boolean"},
                "preferred_model": {"type": "string", "description": "Soft hint (user ask uses user_directive.model)."},
                "user_directive": {
                    "type": "object",
                    "description": "Explicit user asks ONLY.",
                    "properties": {
                        "model": {"type": "string"},
                        "effort": {"type": "string"},
                        "isolation": {"type": "string", "enum": ["worktree", "shared"]},
                        "reason": {"type": "string"},
                        "options": {"type": "object"},
                        "allow_scope_conflict": {"type": "boolean"},
                    },
                },
                "tasks": {"type": "array", "description": "Batch fan-out (max 20).", "items": {"type": "object"}},
                "shared_decisions": {"type": "array", "items": {"type": "string"}},
                "est_ctx_k": {"type": "integer"},
                "complexity": {"type": "string", "enum": ["auto", "trivial", "standard", "hard"]},
                "profile": {
                    "type": "string",
                    "enum": ["critical", "balanced", "economy"],
                    "description": "critical (finance/shared-lib: T2+ high BUILDER), balanced, economy.",
                },
                "cross_family": {"type": "boolean"},
                "supersedes": {"type": "string"},
                "repo_path": {"type": "string"},
                "retry_of": {"type": "string"},
                "verified_facts": {"type": "array", "items": {"type": "string"}},
                "disproven_approaches": {"type": "array", "items": {"type": "string"}},
                "parent_thread_id": {"type": "string"},
                "sync_capabilities": {"description": "Capabilities payload if stale/rejected."},
            },
            "required": ["caller_model"],
        },
    },
    {
        "name": "dispatch_verify",
        "description": "Top-level orchestrator ONLY. Verify diff, emit warm_followup or cold-restart/RCA, record verdicts, or snooze + reroute on quota_exhausted.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_id": {"type": "string"},
                "repo_path": {"type": "string"},
                "base_ref": {"type": "string"},
                "turns": {"type": "integer"},
                "ctx_k": {"type": "integer"},
                "http_429": {"type": "integer"},
                "quota_exhausted": {"type": "boolean"},
                "reset_in": {"type": "string", "default": "5h"},
                "reset_at": {"type": "string"},
                "snooze_scope": {"type": "string", "enum": ["instance", "model"], "default": "instance"},
                "quota_reason": {"type": "string"},
                "inline_bundle": {"type": "boolean"},
                "review_verdict": {"type": "string", "enum": ["approve", "reject"]},
                "review_notes": {"type": "string"},
                "critic_verdicts": {"type": "array", "items": {"type": "object", "properties": {"reviewer": {"type": "string"}, "verdict": {"type": "string", "enum": ["approve", "reject"]}, "notes": {"type": "string"}, "report_path": {"type": "string"}}, "required": ["reviewer", "verdict"]}},
                "child_thread_id": {"type": "string"},
                "idle_s": {"type": "integer"},
                "context_noisy": {"type": "boolean"},
                "parent_thread_id": {"type": "string"},
                "usage": {"type": "object"},
            },
            "required": ["task_id"],
        },
    },
    {
        "name": "dispatch_customize",
        "description": "Manage models, policy, quota, prompts, channels, inbox and digest. Use action=help for schemas.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": [
                        "list_models", "set_role_policy", "set_global_policy",
                        "set_role_priority", "set_reviewer_priority", "reorder_instances",
                        "set_model_provider_priority",
                        "snooze_quota", "clear_snooze", "set_subscription", "set_instance_priority",
                        "set_prompt", "remove_prompt", "set_channel",
                        "add_inbox_note", "sync_capabilities", "weekly_digest", "help"
                    ],
                },
                "target": {"type": "string", "description": "instance, instance:model, *:glob, all, topic, or help action."},
                "params": {"type": "object", "description": "Action values; help lists schemas."},
            },
            "required": ["action"],
        },
    },
]

CUSTOMIZE_ACTION_SCHEMAS = {
    "list_models": {"params": {"capabilities?": "object"}},
    "set_role_policy": {
        "target": "instance|instance:model|all",
        "params": {"can_orchestrate?": "bool", "can_delegate?": "bool", "capability_tier?": "1|2|3", "reset_default?": "bool"},
    },
    "set_global_policy": {
        "params": {
            "forbid_uphill_edit?": "bool",
            "allow_t2_readonly_t3?": "bool",
            "block_unknown_caller?": "bool",
            "max_critics?": "int 1..3 (default 1)",
            "review_mode?": "risk_gated|sampled|on_demand (default risk_gated)",
            "allow_native_readonly_scouts?": "bool",
            "strict_turn_budgets?": "bool (default false; true injects soft round caps)",
            "warm_cache_ttl_s?": "int 0..3600 (default 300; 0 disables)",
            "warm_cache_ttl_by_family?": "object {family: int 0..3600}",
            "warm_ctx_cap_k?": "int 0 (auto) or 32..1000",
            "enforce_reviewer_tier_floor?": "bool (default true)",
            "allow_same_family_fallback?": "bool (default true)",
        },
    },
    "set_role_priority": {
        "target": "SCANNER|MAPPER|BUILDER|DEEP_RCA|VISUAL_DATA|ALL",
        "params": {"models?": "str[]", "default_effort?": "low|medium|high|xhigh|auto|omit|default", "reset_default?": "bool"},
    },
    "set_reviewer_priority": {
        "target": "openai|gemini|anthropic|all",
        "params": {"models?": "str[]", "reset_default?": "bool"},
    },
    "reorder_instances": {
        "params": {"instance_ids?": "str[]", "clear?": "bool", "step?": "int (default 10)"},
    },
    "set_model_provider_priority": {
        "target": "model_id|all",
        "params": {"instance_ids?": "str[]", "reset_default?": "bool"},
    },
    "snooze_quota": {
        "target": "instance|instance:model",
        "params": {"reset_in?": "str (default 5h)", "reset_at?": "ISO-8601 UTC", "notes?": "str"},
    },
    "clear_snooze": {"target?": "instance|instance:model|all (default all)"},
    "set_subscription": {
        "target": "instance",
        "params": {"subscription_tier": "minimal|standard|premium|metered", "priority?": "int 1..999 | 'clear' (smaller=higher, default 100)"},
    },
    "set_instance_priority": {
        "target": "instance",
        "params": {"priority?": "int 1..999 | 'clear' (smaller=higher, default 100)"},
    },
    "set_prompt": {
        "target": "instance:model|*:model_glob",
        "params": {
            "edit_prompt?": "str", "review_prompt?": "str",
            "preferred_domains?": "str[]", "avoid_domains?": "str[]",
            "default_effort?": "str", "banned_efforts?": "str[]",
            "status?": "active|trial|disabled", "ttl_days?": "int", "notes?": "str",
        },
    },
    "remove_prompt": {"target": "instance:model|*:model_glob"},
    "set_channel": {
        "target?": "channel_id",
        "params": {
            "channel_id?": "str", "channel_status?": "healthy|throttled|cooldown|down|disabled",
            "cost_multiplier?": "number", "expires_at?": "ISO-8601", "cooldown_until?": "ISO-8601", "notes?": "str",
        },
    },
    "add_inbox_note": {"target?": "topic_slug", "params": {"notes": "str", "urgent?": "bool"}},
    "sync_capabilities": {"params": {"capabilities?": "object (omit for ACP self-sync)"}},
    "weekly_digest": {},
}


def _handle_customize(raw_args):
    nested = raw_args.get("params") if isinstance(raw_args.get("params"), dict) else {}
    args = dict(nested)
    for k, v in raw_args.items():
        if k == "params":
            continue
        if v is not None and not (k == "target" and v == "" and nested.get("target")):
            args[k] = v
    act = str(args.get("action") or "list_models")
    if act == "help":
        topic = str(args.get("target") or args.get("topic") or "").strip()
        if topic:
            if topic not in CUSTOMIZE_ACTION_SCHEMAS:
                raise ValueError(f"Unknown customize action '{topic}'. Valid: {', '.join(CUSTOMIZE_ACTION_SCHEMAS)}")
            return {"action": topic, "schema": CUSTOMIZE_ACTION_SCHEMAS[topic]}
        return {"actions": CUSTOMIZE_ACTION_SCHEMAS, "note": "Pass action-specific keys in `params` (top-level keys also accepted)."}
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

    if act == "set_role_priority":
        res = core.set_role_priority(
            slot=str(args.get("target") or args.get("slot") or ""),
            models=args.get("models") if "models" in args else None,
            default_effort=args.get("default_effort") if "default_effort" in args else None,
            reset_default=bool(args.get("reset_default", False)),
        )
        return {"status": "saved", **res}

    if act == "set_reviewer_priority":
        res = core.set_reviewer_priority(
            author_family=str(args.get("target") or args.get("author_family") or ""),
            models=args.get("models") if "models" in args else None,
            reset_default=bool(args.get("reset_default", False)),
        )
        return {"status": "saved", **res}

    if act == "reorder_instances":
        res = core.set_instance_priorities_order(
            instance_ids=args.get("instance_ids") if "instance_ids" in args else None,
            clear=bool(args.get("clear", False)),
            step=args.get("step", 10),
        )
        return {"status": "saved", **res}

    if act == "set_model_provider_priority":
        res = core.set_model_provider_priority(
            model_id=args.get("target") if args.get("target") not in (None, "") else (args.get("model_id") if "model_id" in args else ""),
            instance_ids=args.get("instance_ids") if "instance_ids" in args else None,
            reset_default=bool(args.get("reset_default", False)),
        )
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
        iid = str(args.get("target") or args.get("instance_id") or "")
        has_tier = "subscription_tier" in args and args.get("subscription_tier") is not None
        has_prio = "priority" in args or "instance_priority" in args
        pval = args.get("priority") if "priority" in args else args.get("instance_priority")
        if has_prio and not has_tier:
            res = core.set_instance_priority(instance_id=iid, priority=pval)
        else:
            tier_val = str(args.get("subscription_tier") or "standard")
            res = core.set_instance_subscription(
                instance_id=iid,
                tier=tier_val,
                **({"priority": pval} if has_prio else {}),
            )
        return {"status": "saved", **res}

    if act == "set_instance_priority":
        pval = args.get("priority") if "priority" in args else args.get("instance_priority")
        res = core.set_instance_priority(
            instance_id=str(args.get("target") or args.get("instance_id") or ""),
            priority=pval,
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
                "instance_priority": m["instance_priority"],
                "priority_customized": m["priority_customized"],
                "model_provider_customized": m["model_provider_customized"],
                "model_provider_rank": m["model_provider_rank"],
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
            "model_provider_priorities": reg["model_provider_priorities"],
            "role_queues": reg["role_queues"],
            "reviewer_queues": reg["reviewer_queues"],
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
        verified_facts=args.get("verified_facts") or [],
        disproven_approaches=args.get("disproven_approaches") or [],
        parent_thread_id=str(args.get("parent_thread_id") or ""),
        shared_decisions=args.get("shared_decisions") or [],
        est_ctx_k=int(args.get("est_ctx_k") or 0),
        complexity=str(args.get("complexity") or "auto"),
        profile=str(args.get("profile") or ""),
        cross_family=bool(args.get("cross_family", False)),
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
            # Union safety lists so child entries can never accidentally drop batch-level frozen/deny/shared constraints.
            for lkey in ("frozen_globs", "deny_globs", "shared_decisions"):
                s_list = shared.get(lkey) if isinstance(shared.get(lkey), list) else []
                c_list = t.get(lkey) if isinstance(t.get(lkey), list) else []
                if s_list or c_list:
                    seen_u = []
                    for item in list(s_list) + list(c_list):
                        if item not in seen_u:
                            seen_u.append(item)
                    merged[lkey] = seen_u
            # Merge user_directive dicts without letting routine shared preferences swallow child-specific keys.
            if isinstance(shared.get("user_directive"), dict) and isinstance(t.get("user_directive"), dict):
                merged["user_directive"] = {**shared["user_directive"], **t["user_directive"]}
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
            critic_verdicts=args.get("critic_verdicts"),
            child_thread_id=str(args.get("child_thread_id") or ""),
            idle_s=int(args["idle_s"]) if args.get("idle_s") is not None else None,
            context_noisy=bool(args.get("context_noisy", False)),
            parent_thread_id=str(args.get("parent_thread_id") or ""),
            usage=args.get("usage") if isinstance(args.get("usage"), dict) else None,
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
                    "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, separators=(",", ":"))}],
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
                    "content": [{"type": "text", "text": json.dumps({"error": str(exc)}, ensure_ascii=False, separators=(",", ":"))}],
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
