#!/usr/bin/env bash
# Regression test suite for P0 + P1 + P2 upgrades (Suite 13)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
unset XDG_CONFIG_HOME XDG_DATA_HOME CODEX_HOME CLAUDE_CONFIG_DIR T3_DISPATCH_HOME T3_DISPATCH_STATE_DIR T3_DISPATCH_BIN_DIR T3_SETTINGS_PATH

echo "==> [1/2] Running baseline 12-suite test-suite.sh..."
bash "$SCRIPT_DIR/test-suite.sh"

echo ""
echo "==> [2/2] Running Suite 13: P0 + P1 + P2 Upgrade Verification..."
TMP_UP="$(mktemp -d "${TMPDIR:-/tmp}/t3-dispatch-suite13.XXXXXX")"
trap 'rm -rf "$TMP_UP" "${S14_ROOT:-}"' EXIT

H13="$TMP_UP/home"
mkdir -p "$H13/.t3/userdata" "$TMP_UP/repo"
git -C "$TMP_UP/repo" init -q
git -C "$TMP_UP/repo" config user.email "t3@example.com"
git -C "$TMP_UP/repo" config user.name "T3"
echo "export const x = 1;" > "$TMP_UP/repo/a.test.ts"
echo '{"rules":{}}' > "$TMP_UP/repo/.eslintrc.json"
git -C "$TMP_UP/repo" add -A && git -C "$TMP_UP/repo" commit -q -m init

cat <<'EOF' > "$H13/.t3/userdata/settings.json"
{
  "providerInstances": {
    "antigravity": { "driver": "antigravity", "enabled": true }
  },
  "mcpServers": { "t3-dispatch": { "command": "t3-dispatch-mcp" } }
}
EOF

HOME="$H13" T3_DISPATCH_HOME="$H13/.local/share/t3-dispatch" \
  T3_DISPATCH_STATE_DIR="$H13/.config/t3-dispatch" \
  T3_DISPATCH_BIN_DIR="$H13/.local/bin" \
  "$SCRIPT_DIR/install.sh" >/dev/null

# 1. Doctor should warn when BUILDER (codex) has no local T3 instance in antigravity-only settings.json
doc_warn="$(HOME="$H13" T3_DISPATCH_HOME="$H13/.local/share/t3-dispatch" \
  T3_DISPATCH_STATE_DIR="$H13/.config/t3-dispatch" \
  T3_DISPATCH_BIN_DIR="$H13/.local/bin" \
  AGY_CLI_AUTO_COMPACT_OVERRIDE=300K \
  "$H13/.local/bin/t3-dispatch" doctor)"
echo "$doc_warn" | grep -q "Role slot(s) \[BUILDER\] have no active local T3 instance" || {
  echo "FAIL: doctor missed unbacked BUILDER slot warning: $doc_warn" >&2; exit 1;
}

HOME="$H13" T3_DISPATCH_HOME="$H13/.local/share/t3-dispatch" \
  T3_DISPATCH_STATE_DIR="$H13/.config/t3-dispatch" \
  T3_DISPATCH_BIN_DIR="$H13/.local/bin" \
  python3 - "$REPO_ROOT/lib" "$H13" "$TMP_UP/repo" <<'PYEOF'
import concurrent.futures, json, os, sys, time
sys.path.insert(0, sys.argv[1])
import t3_dispatch_core as core

h13, repo = sys.argv[2], sys.argv[3]
sdir = f"{h13}/.config/t3-dispatch"
rdir = f"{h13}/.local/share/t3-dispatch"
t3s = f"{h13}/.t3/userdata/settings.json"

policy = core.set_global_role_policy({"max_critics": 2, "allow_native_readonly_scouts": False}, state_dir=sdir, runtime_dir=rdir)
assert policy["global"]["max_critics"] == 2 and policy["global"]["allow_native_readonly_scouts"] is False
try:
    core.set_global_role_policy({"max_critics": True}, state_dir=sdir, runtime_dir=rdir)
    raise AssertionError("bool max_critics should be rejected")
except ValueError:
    pass

policy = core.set_global_role_policy({"allow_native_readonly_scouts": True}, state_dir=sdir, runtime_dir=rdir)
scout_plan = core.plan_and_lock_task(goal="Implement a bounded feature", caller_model="antigravity:gemini-4-carbon", mode="edit", role="BUILDER", repo_path=repo, state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s)
brief = scout_plan["delegate_task_args"]["task"]
assert "at most 3 native read-only" in brief and "all file edits and verification in this current thread" in brief, brief

rca_plan = core.plan_and_lock_task(goal="Diagnose race condition", caller_model="antigravity:gemini-4-carbon", mode="read_only", role="DEEP_RCA", repo_path=repo, state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s)
assert "at most 3 native read-only" in rca_plan["delegate_task_args"]["task"], rca_plan["delegate_task_args"]["task"]

for strict_role, strict_mode in (("SCANNER", "read_only"), ("MAPPER", "read_only"), ("VISUAL_DATA", "read_only")):
    sp = core.plan_and_lock_task(goal=f"Run {strict_role}", caller_model="antigravity:gemini-4-carbon", mode=strict_mode, role=strict_role, repo_path=repo, state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s)
    sb = sp["delegate_task_args"]["task"]
    assert "do not spawn subagents" in sb and "at most 3 native read-only" not in sb, (strict_role, sb)

core.set_global_role_policy({"allow_native_readonly_scouts": False}, state_dir=sdir, runtime_dir=rdir)
for dis_role, dis_mode in (("BUILDER", "edit"), ("DEEP_RCA", "read_only")):
    dp = core.plan_and_lock_task(goal=f"Disabled scout {dis_role}", caller_model="antigravity:gemini-4-carbon", mode=dis_mode, role=dis_role, repo_path=repo, state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s)
    db = dp["delegate_task_args"]["task"]
    assert "do not spawn subagents" in db and "at most 3 native read-only" not in db, (dis_role, db)
core.set_global_role_policy({"allow_native_readonly_scouts": True}, state_dir=sdir, runtime_dir=rdir)

# Stage-2 risk-tiered Multi-Critic selection matrix (single ordinary risk, 3-family, max_critics=1, 2-family dedup fallback, 1-model degradation)
import shutil, subprocess, tempfile
mc_root = tempfile.mkdtemp(prefix="t3d-mc-")
try:
    mc_repo = os.path.join(mc_root, "repo")
    mc_sdir = os.path.join(mc_root, "state")
    mc_t3s = os.path.join(mc_root, "settings.json")
    os.makedirs(mc_repo, exist_ok=True)
    os.makedirs(mc_sdir, exist_ok=True)
    subprocess.run(["git", "-C", mc_repo, "init", "-q"], check=True)
    subprocess.run(["git", "-C", mc_repo, "config", "user.email", "t3@example.com"], check=True)
    subprocess.run(["git", "-C", mc_repo, "config", "user.name", "T3"], check=True)
    with open(os.path.join(mc_repo, "helper.py"), "w", encoding="utf-8") as f:
        f.write("def base():\n    return 0\n")
    subprocess.run(["git", "-C", mc_repo, "add", "-A"], check=True)
    subprocess.run(["git", "-C", mc_repo, "commit", "-q", "-m", "init"], check=True)

    def _write_mc_settings(providers):
        with open(mc_t3s, "w", encoding="utf-8") as f:
            json.dump({"providerInstances": providers}, f)

    def _seed_mc_caps(providers_payload):
        core.save_capabilities_snapshot({"providers": providers_payload}, state_dir=mc_sdir, t3_settings_path=mc_t3s)

    def _make_mc_ticket(tid, author_model="gpt-6.3-astra", author_inst="codex", author_fam="openai"):
        base_sha = subprocess.check_output(["git", "-C", mc_repo, "rev-parse", "HEAD"], text=True).strip()
        t = {
            "task_id": tid, "root_task_id": tid, "created_at": "2026-12-20T12:00:00Z",
            "caller_model": "codex:gpt-6.3-astra", "goal": "Verify multi-critic selection",
            "mode": "edit", "role": "BUILDER", "domain": "backend",
            "instance_id": author_inst, "t3_provider": "codex", "model_id": author_model,
            "family": author_fam, "effort": "high", "channel": "t3-subscriptions",
            "allow_globs": [], "deny_globs": [], "frozen_globs": [],
            "acceptance_criteria": ["Keep invariants intact"], "non_goals": [], "verify_cmds": [],
            "repo_root": mc_repo, "base_sha": base_sha, "pre_dirty": {}, "attempt": 1,
        }
        core.save_ticket(mc_sdir, t)
        return t

    # 3-family environment: openai author + gemini (neon & carbon) + anthropic (haiku T1 & sonnet T2) + deepseek
    _write_mc_settings({
        "codex": {"driver": "codex", "enabled": True},
        "antigravity": {"driver": "antigravity", "enabled": True},
        "claude": {"driver": "claude", "enabled": True},
        "claudex": {"driver": "claude", "enabled": True, "customModels": ["deepseek-r1"]},
    })
    _seed_mc_caps([
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["medium", "high"]}]}]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [
             {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["low", "medium"]}]},
             {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["medium", "high"]}]},
         ]},
        {"providerInstanceId": "claude", "driverKind": "claude", "canRunChildTask": True,
         "models": [
             {"id": "claude-haiku-4-5", "options": [{"id": "effort", "values": ["medium", "high"]}]},
             {"id": "claude-sonnet-4-5", "options": [{"id": "effort", "values": ["medium", "high"]}]},
         ]},
        {"providerInstanceId": "claudex", "driverKind": "claude", "canRunChildTask": True,
         "models": [{"id": "deepseek-r1", "options": [{"id": "effort", "values": ["medium", "high"]}]}]},
    ])
    core.set_global_role_policy({"max_critics": 3}, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)

    # Case A: Single ordinary risk (untested_code_churn only: 30 lines in helper.py) -> critic_mode="single", 1 critic
    _make_mc_ticket("mc-single-ord")
    with open(os.path.join(mc_repo, "helper.py"), "a", encoding="utf-8") as f:
        f.write("\n".join(f"def fn_{i}(): return {i}" for i in range(30)) + "\n")
    v_ord = core.verify_locked_task("mc-single-ord", repo_path=mc_repo, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)
    assert v_ord["passed"] and v_ord["needs_alt_review"], v_ord
    assert v_ord["critic_mode"] == "single" and len(v_ord["alt_review_critics"]) == 1, v_ord
    assert v_ord["alt_reviewer"]["key"] == v_ord["alt_review_critics"][0]["reviewer"]["key"], v_ord
    assert v_ord["alt_review_delegate_task_args"]["clientRequestId"] == "mc-single-ord-review-0", v_ord

    # Case B: High risk (sensitive_domain_path: auth_lock.py) with 3 families -> critic_mode="multi", 3 distinct families & lenses & independent effort
    subprocess.run(["git", "-C", mc_repo, "checkout", "--", "helper.py"], check=True)
    _make_mc_ticket("mc-multi-3fam")
    with open(os.path.join(mc_repo, "auth_lock.py"), "w", encoding="utf-8") as f:
        f.write("def acquire_lock(token):\n    return bool(token)\n")
    v_3f = core.verify_locked_task("mc-multi-3fam", repo_path=mc_repo, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)
    assert v_3f["passed"] and v_3f["needs_alt_review"] and v_3f["critic_mode"] == "multi", v_3f
    assert len(v_3f["alt_review_critics"]) == 3, v_3f
    fams_3f = [c["reviewer"]["family"] for c in v_3f["alt_review_critics"]]
    assert len(set(fams_3f)) == 3 and "openai" not in fams_3f, fams_3f
    assert [c["lens"] for c in v_3f["alt_review_critics"]] == ["spec_and_edges", "concurrency_and_security", "architecture_and_contracts"], v_3f
    assert [c["delegate_task_args"]["clientRequestId"] for c in v_3f["alt_review_critics"]] == [
        "mc-multi-3fam-review-0", "mc-multi-3fam-review-1", "mc-multi-3fam-review-2"
    ], v_3f
    # Critic 0 (gemini-4-neon, max effort=medium) clamped to medium, while Critic 1/2 (e.g. deepseek-r1 / claude-sonnet-4-5) MUST keep high!
    assert v_3f["alt_review_critics"][0]["reviewer"]["model"] == "gemini-4-neon"
    assert v_3f["alt_review_critics"][0]["reviewer"]["reasoning_effort"] == "medium"
    assert all(c["reviewer"]["reasoning_effort"] == "high" for c in v_3f["alt_review_critics"][1:]), v_3f["alt_reviewers"]
    assert "claude-haiku-4-5" not in [c["reviewer"]["model"] for c in v_3f["alt_review_critics"]], v_3f["alt_reviewers"]

    # Case C: max_critics=1 caps high risk to 1 critic
    core.set_global_role_policy({"max_critics": 1}, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)
    _make_mc_ticket("mc-cap-1")
    v_cap1 = core.verify_locked_task("mc-cap-1", repo_path=mc_repo, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)
    assert v_cap1["critic_mode"] == "single" and len(v_cap1["alt_review_critics"]) == 1, v_cap1

    # Case D: 2-family fallback (openai author + claude disabled + 2 gemini instances exposing duplicate gemini-4-neon + 1 gemini-4-carbon) -> 2 DISTINCT model_ids!
    core.set_global_role_policy({"max_critics": 3}, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)
    _write_mc_settings({
        "codex": {"driver": "codex", "enabled": True},
        "claude": {"driver": "claude", "enabled": False},
        "antigravity": {"driver": "antigravity", "enabled": True},
        "antigravity_2": {"driver": "antigravity", "enabled": True},
    })
    _seed_mc_caps([
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]}]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [
             {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]},
             {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["high"]}]},
         ]},
        {"providerInstanceId": "antigravity_2", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]}]},
    ])
    _make_mc_ticket("mc-2fam-dedup")
    v_2f = core.verify_locked_task("mc-2fam-dedup", repo_path=mc_repo, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)
    assert v_2f["critic_mode"] == "multi" and len(v_2f["alt_review_critics"]) == 2, v_2f
    mids_2f = [c["reviewer"]["model"] for c in v_2f["alt_review_critics"]]
    assert len(set(mids_2f)) == 2 and set(mids_2f) == {"gemini-4-neon", "gemini-4-carbon"}, mids_2f
    assert [c["lens"] for c in v_2f["alt_review_critics"]] == ["spec_and_edges", "concurrency_and_security"], v_2f

    # Case E: 1-model degradation (only 1 eligible cross-family model across instances; carbon disabled as worker) -> critic_mode="single"
    core.set_model_role_policy("antigravity:gemini-4-carbon", can_delegate=False, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)
    _seed_mc_caps([
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]}]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]}]},
        {"providerInstanceId": "antigravity_2", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]}]},
    ])
    _make_mc_ticket("mc-1model-deg")
    v_1m = core.verify_locked_task("mc-1model-deg", repo_path=mc_repo, state_dir=mc_sdir, runtime_dir=rdir, t3_settings_path=mc_t3s)
    assert v_1m["critic_mode"] == "single" and len(v_1m["alt_review_critics"]) == 1, v_1m
finally:
    shutil.rmtree(mc_root, ignore_errors=True)

fake = {"task_id": "batch-critic", "root_task_id": "batch-critic", "goal": "Fix the sample issue", "attempt": 1, "role": "BUILDER", "mode": "edit", "model_id": "gemini-4-carbon", "instance_id": "antigravity", "domain": "general", "alt_reviewer": "r1", "alt_review_critics": [{"key": "r1", "lens": "spec_and_edges"}, {"key": "r2", "lens": "concurrency_and_security"}]}
core.save_ticket(sdir, fake)
rv = core.verify_locked_task("batch-critic", repo_path=repo, critic_verdicts=[{"reviewer": "r1", "verdict": "reject", "notes": "a.py:1 bad"}, {"reviewer": "r2", "verdict": "reject", "notes": "b.py:2 bad"}], state_dir=sdir, runtime_dir=rdir)
assert rv["verdict"] == "reject" and rv["consensus"] == "unanimous" and rv["vote_summary"] == "2/2 reject", rv
assert "a.py:1" in rv["escalation_plan"]["next_plan_args"]["goal"] and "b.py:2" in rv["escalation_plan"]["next_plan_args"]["goal"], rv
split = core.verify_locked_task("batch-critic", repo_path=repo, critic_verdicts=[{"reviewer": "r1", "verdict": "approve"}, {"reviewer": "r2", "verdict": "reject", "notes": "x"}], state_dir=sdir, runtime_dir=rdir)
assert split["verdict"] == "reject" and split["consensus"] == "split", split
ok_batch = core.verify_locked_task("batch-critic", repo_path=repo, critic_verdicts=[{"reviewer": "r1", "verdict": "approve"}, {"reviewer": "r2", "verdict": "approve"}], state_dir=sdir, runtime_dir=rdir)
assert ok_batch["verdict"] == "approve" and ok_batch["consensus"] == "unanimous" and "escalation_plan" not in ok_batch, ok_batch
long = "x.py:1 " + "detail " * 200
large = core.verify_locked_task("batch-critic", repo_path=repo, critic_verdicts=[{"reviewer": "r1", "verdict": "reject", "notes": long}, {"reviewer": "r2", "verdict": "reject", "notes": long}], state_dir=sdir, runtime_dir=rdir)
assert large.get("critic_report_path", "").endswith("/critic-batch-critic.md") and os.path.isfile(large["critic_report_path"]), large
# Final attempt (ask_user, no next_plan_args) + non-git repo fallback must NOT crash or silently drop evidence!
fake_final = dict(fake, task_id="batch-critic-final", attempt=3)
core.save_ticket(sdir, fake_final)
final_rv = core.verify_locked_task("batch-critic-final", repo_path="/tmp", critic_verdicts=[{"reviewer": "r1", "verdict": "reject", "notes": long}], state_dir=sdir, runtime_dir=rdir)
assert final_rv["escalation_plan"]["action"] == "ask_user" and "critic_report_path" not in final_rv and "detail" in final_rv["escalation_plan"]["message"] and "Combined critic evidence is in ." not in final_rv["escalation_plan"]["message"], final_rv
try:
    core.verify_locked_task("batch-critic", repo_path=repo, critic_verdicts=[{"reviewer": 123, "verdict": "approve"}], state_dir=sdir, runtime_dir=rdir)
    raise AssertionError("Non-string reviewer should raise ValueError")
except ValueError:
    pass
model = core.summarize_telemetry(state_dir=sdir)["models"]["gemini-4-carbon"]
assert model["review_rejects"] == 4 and model["review_approves"] == 1, model

# 2. UTF-8 Chinese + regex backslash preservation in TOML loader & comment-preserving writers
p_path = os.path.join(sdir, "model-prompts.toml")
with open(p_path, "w", encoding="utf-8") as f:
    f.write('# 顶部自定义中文注释\n\n# 针对 Neon 的专属块注释\n[[prompts]]\nid = "neon-cn"\ntarget = "antigravity:gemini-4-neon"\nstatus = "active"\nedit_prompt = "保持中文注释与正则 \\\\bFIXME\\\\b 不损坏"\n')
loaded = core.load_toml_file(p_path)
assert "保持中文注释" in loaded["prompts"][0]["edit_prompt"], loaded
core.upsert_model_prompt({"target": "antigravity:gemini-helium", "status": "trial", "edit_prompt": "Scoped atomic edits only."}, state_dir=sdir, runtime_dir=rdir)
rewritten = open(p_path, "r", encoding="utf-8").read()
assert "# 顶部自定义中文注释" in rewritten and "# 针对 Neon 的专属块注释" in rewritten, rewritten

# 3. Concurrent state_lock RMW test (8 threads snoozing distinct scopes simultaneously)
def _worker_snooze(i):
    core.set_quota_snooze(f"inst-{i}", reset_in="2h", reason=f"rate-limit-{i}", state_dir=sdir)
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    list(ex.map(_worker_snooze, range(8)))
qs = core.load_quota_state(state_dir=sdir)
assert len(qs["snoozes"]) == 8, f"Expected all 8 concurrent snoozes preserved, got {list(qs['snoozes'])}"
core.clear_quota_snooze("all", state_dir=sdir)

# 4. Explicit invalid repo_path must fail fast; omitted repo_path in dispatch_verify falls back to ticket.repo_root
try:
    core.plan_and_lock_task(goal="x", caller_model="antigravity:gemini-4-carbon", repo_path="/nonexistent/not-a-repo", state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s)
    raise AssertionError("Expected ValueError on invalid explicit repo_path")
except ValueError as exc:
    assert "Invalid repo_path" in str(exc), exc

# 5. gate_exemptions pass-through: modify protected .eslintrc.json without explicit --allow and pass!
plan_gex = core.plan_and_lock_task(
    goal="Update eslint config",
    caller_model="antigravity:gemini-4-carbon",
    mode="edit",
    role="SCANNER",
    repo_path=repo,
    gate_exemptions={"allow_protected_configs": True},
    state_dir=sdir,
    runtime_dir=rdir,
    t3_settings_path=t3s,
)
with open(os.path.join(repo, ".eslintrc.json"), "w", encoding="utf-8") as f:
    f.write('{"rules":{"semi":"error"}}\n')

orig_cwd = os.getcwd()
os.chdir("/tmp")  # Prove verify_locked_task falls back to ticket["repo_root"] when repo_path is omitted!
try:
    ver_gex = core.verify_locked_task(task_id=plan_gex["task_id"], state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s)
finally:
    os.chdir(orig_cwd)
assert ver_gex["passed"] is True, ver_gex

# 6. Recent tickets feed & state GC
feed = core.list_recent_tickets(state_dir=sdir, limit=10)
assert any(t["task_id"] == plan_gex["task_id"] and t["stage1_status"] == "PASS" for t in feed["tickets"]), feed

old_ticket = os.path.join(sdir, "tickets", "t3d-20200101000000-deadbe.json")
with open(old_ticket, "w", encoding="utf-8") as f:
    json.dump({"task_id": "t3d-20200101000000-deadbe", "created_at": "2020-01-01T00:00:00Z"}, f)
os.utime(old_ticket, (time.time() - 40 * 86400, time.time() - 40 * 86400))
gc_res = core.prune_stale_state(state_dir=sdir, keep_days=30)
assert gc_res["tickets"] == 1 and not os.path.exists(old_ticket), gc_res

# 7. Subagent Context Lifecycle: Warm Reuse, Health/TTL/Noise/Fork/Cache Guards, Same-Root-Cause Circuit-Breaker & Anti-Drift Brief
import datetime
import mcp_server

lc_root = tempfile.mkdtemp(prefix="t3d-lifecycle-")
try:
    lc_repo = os.path.join(lc_root, "repo")
    lc_sdir = os.path.join(lc_root, "state")
    lc_t3s = os.path.join(lc_root, "settings.json")
    os.makedirs(lc_repo, exist_ok=True)
    os.makedirs(lc_sdir, exist_ok=True)
    subprocess.run(["git", "-C", lc_repo, "init", "-q"], check=True)
    subprocess.run(["git", "-C", lc_repo, "config", "user.email", "t3@example.com"], check=True)
    subprocess.run(["git", "-C", lc_repo, "config", "user.name", "T3"], check=True)
    with open(os.path.join(lc_repo, "app.py"), "w", encoding="utf-8") as f:
        f.write("VAL = 1\n")
    subprocess.run(["git", "-C", lc_repo, "add", "-A"], check=True)
    subprocess.run(["git", "-C", lc_repo, "commit", "-q", "-m", "init"], check=True)
    with open(lc_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "antigravity": {"driver": "antigravity", "enabled": True},
                "codex": {"driver": "codex", "enabled": True},
            }
        }, f)
    core.save_capabilities_snapshot({
        "providers": [
            {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
             "models": [{"id": "gemini-4-carbon", "contextWindow": 1000, "options": [{"id": "thought_level", "values": ["high"]}]}]},
            {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
             "models": [{"id": "gpt-6.3-astra", "contextWindow": 200, "options": [{"id": "reasoningEffort", "values": ["medium", "high"]}]}]},
        ]
    }, state_dir=lc_sdir, t3_settings_path=lc_t3s)

    t0 = datetime.datetime(2026, 12, 23, 10, 0, 0, tzinfo=datetime.timezone.utc)
    # 7a. Warm reuse happy path + normal dev iteration (distinct failure fingerprint) + warm round cap
    check_script = (
        "python3 -c 'import pathlib, sys; txt = pathlib.Path(\"app.py\").read_text(); "
        "sys.exit(0) if \"OK\" in txt else (print(txt.strip()), sys.exit(1))'"
    )
    pl = core.plan_and_lock_task(
        goal="Fix app.py value",
        caller_model="antigravity:gemini-4-carbon",
        mode="edit",
        role="BUILDER",
        allow_globs=["app.py"],
        frozen_globs=["README.md"],
        non_goals=["Do not touch unrelated configs"],
        verify_cmds=[check_script],
        parent_thread_id="parent-orig",
        repo_path=lc_repo,
        state_dir=lc_sdir,
        runtime_dir=rdir,
        t3_settings_path=lc_t3s,
        now_dt=t0,
    )
    with open(os.path.join(lc_repo, "app.py"), "w", encoding="utf-8") as f:
        f.write("ERR_SYNTAX_A\n")
    v_w1 = core.verify_locked_task(
        pl["task_id"], repo_path=lc_repo, child_thread_id="child-th-1", ctx_k=40, idle_s=45,
        parent_thread_id="parent-orig", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    e_w1 = v_w1["escalation_plan"]
    assert e_w1["action"] == "warm_followup" and e_w1["warm_round"] == 1 and e_w1["reuse_eligible"] is True, e_w1
    assert e_w1["t3_thread_send_args"]["threadId"] == "child-th-1" and e_w1["t3_thread_send_args"]["mode"] == "auto", e_w1
    assert "fallback_plan_args" in e_w1 and e_w1["remaining_ttl_s"] == 255 and e_w1["cache_expires_at"] == "2026-12-23T10:04:15Z", e_w1
    assert any("fork" in g.lower() for g in e_w1["warm_reuse_guards"]), e_w1

    # Warm round 1 fixes ERR_SYNTAX_A and hits a NEW distinct error ERR_EDGE_B -> normal iteration allowed (warm round 2)!
    with open(os.path.join(lc_repo, "app.py"), "w", encoding="utf-8") as f:
        f.write("ERR_EDGE_B\n")
    v_w2 = core.verify_locked_task(
        pl["task_id"], repo_path=lc_repo, ctx_k=60, idle_s=60, parent_thread_id="parent-orig",
        state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0 + datetime.timedelta(seconds=60),
    )
    e_w2 = v_w2["escalation_plan"]
    assert v_w2.get("warm_rounds") == 1 and v_w2.get("same_root_cause_streak") == 1, v_w2
    assert e_w2["action"] == "warm_followup" and e_w2["warm_round"] == 2, e_w2

    # Warm round 2 hits a 3rd distinct error ERR_EDGE_C -> warm_round_cap_reached forces cold restart (retry)
    with open(os.path.join(lc_repo, "app.py"), "w", encoding="utf-8") as f:
        f.write("ERR_EDGE_C\n")
    v_w3 = core.verify_locked_task(
        pl["task_id"], repo_path=lc_repo, ctx_k=70, idle_s=60, parent_thread_id="parent-orig",
        state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0 + datetime.timedelta(seconds=120),
    )
    e_w3 = v_w3["escalation_plan"]
    assert e_w3["action"] == "retry" and e_w3.get("cold_restart_reason") == "warm_round_cap_reached", e_w3

    # 7b. Cold-Restart Anti-Drift Brief & non-bloating original_goal via MCP dispatch_plan
    cold_args = dict(e_w3["next_plan_args"])
    cold_args["verified_facts"] = ["app.py is read by check_script"]
    cold_args["disproven_approaches"] = ["Setting raw ERR_SYNTAX_A string fails check"]
    p_cold = core.plan_and_lock_task(
        state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0 + datetime.timedelta(seconds=150),
        **cold_args,
    )
    assert p_cold.get("anti_drift_handoff") is True and p_cold.get("handoff_items") == 5, p_cold
    task_txt = p_cold["delegate_task_args"]["task"]
    assert "## Cold-Restart Handoff (Anti-Drift Brief)" in task_txt, task_txt
    assert "app.py is read by check_script" in task_txt and "Setting raw ERR_SYNTAX_A string fails check" in task_txt, task_txt
    assert "ERR_EDGE_C" in task_txt and "README.md" in task_txt, task_txt
    t_cold = core.load_ticket(lc_sdir, p_cold["task_id"])
    assert t_cold["original_goal"] == "Fix app.py value", t_cold
    assert t_cold["goal"].count("Previous attempt failed") == 1, t_cold["goal"]

    # 7c. Same-root-cause x2 circuit-breaker on warm follow-up (trips cancel_and_rca even at attempt == 1!)
    pl_cb = core.plan_and_lock_task(
        goal="Fix circuit breaker target", caller_model="antigravity:gemini-4-carbon", mode="edit", role="BUILDER",
        allow_globs=["app.py"], verify_cmds=[check_script], parent_thread_id="parent-cb",
        repo_path=lc_repo, state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    with open(os.path.join(lc_repo, "app.py"), "w", encoding="utf-8") as f:
        f.write("SAME_ROOT_ERR\n")
    v_cb1 = core.verify_locked_task(
        pl_cb["task_id"], repo_path=lc_repo, child_thread_id="child-cb", ctx_k=30, idle_s=20,
        parent_thread_id="parent-cb", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert v_cb1["escalation_plan"]["action"] == "warm_followup", v_cb1
    v_cb2 = core.verify_locked_task(
        pl_cb["task_id"], repo_path=lc_repo, child_thread_id="child-cb", ctx_k=35, idle_s=25,
        parent_thread_id="parent-cb", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0 + datetime.timedelta(seconds=30),
    )
    e_cb2 = v_cb2["escalation_plan"]
    assert e_cb2["action"] == "cancel_and_rca" and e_cb2.get("doom_loop_detected") is True, e_cb2
    assert e_cb2.get("cold_restart_reason") == "same_root_cause_circuit_breaker" and e_cb2.get("cancel_child_recommended") is True, e_cb2
    assert e_cb2.get("same_root_cause_streak") == 2 and e_cb2["next_plan_args"]["role"] == "DEEP_RCA", e_cb2

    # 7d. Health / TTL / Noise / Cross-Fork / Empty-Diff / Role-Upgrade Cache Guards
    _guard_seq = [0]
    def _fresh_builder(content=None):
        p = core.plan_and_lock_task(
            goal="Guard test", caller_model="antigravity:gemini-4-carbon", mode="edit", role="BUILDER",
            allow_globs=["app.py"], verify_cmds=[check_script], parent_thread_id="parent-guard",
            repo_path=lc_repo, state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
        )
        if content is not None:
            _guard_seq[0] += 1
            with open(os.path.join(lc_repo, "app.py"), "w", encoding="utf-8") as f:
                f.write(f"{content}_{_guard_seq[0]}\n")
        return p

    # Empty-diff stall forces cold restart even with child_thread_id
    pg_empty = _fresh_builder(content=None)
    vg_empty = core.verify_locked_task(
        pg_empty["task_id"], repo_path=lc_repo, child_thread_id="ch-empty", ctx_k=20, idle_s=10,
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert vg_empty["stage1_status"] == "FAIL_EMPTY_DIFF" and vg_empty["escalation_plan"]["cold_restart_reason"] == "empty_diff_stall", vg_empty

    # Context budget exceeded (gpt-6.3-astra has 200K window -> 50% healthy cap = 100K; ctx_k=105 exceeds cap)
    pg_ctx = _fresh_builder("ERR_CTX")
    vg_ctx = core.verify_locked_task(
        pg_ctx["task_id"], repo_path=lc_repo, child_thread_id="ch-ctx", ctx_k=105, idle_s=20,
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert vg_ctx["escalation_plan"]["action"] == "retry" and vg_ctx["escalation_plan"]["cold_restart_reason"] == "context_budget_exceeded", vg_ctx
    assert vg_ctx["escalation_plan"]["healthy_ctx_cap_k"] == 100 and vg_ctx["escalation_plan"].get("cancel_child_recommended") is True, vg_ctx

    # Prefix cache cold (idle_s=360 > 300s)
    pg_ttl = _fresh_builder("ERR_TTL")
    vg_ttl = core.verify_locked_task(
        pg_ttl["task_id"], repo_path=lc_repo, child_thread_id="ch-ttl", ctx_k=40, idle_s=360,
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert vg_ttl["escalation_plan"]["action"] == "retry" and vg_ttl["escalation_plan"]["cold_restart_reason"] == "prefix_cache_cold", vg_ttl

    # Context noisy rot
    pg_noise = _fresh_builder("ERR_NOISE")
    vg_noise = core.verify_locked_task(
        pg_noise["task_id"], repo_path=lc_repo, child_thread_id="ch-noise", ctx_k=40, idle_s=20, context_noisy=True,
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert vg_noise["escalation_plan"]["action"] == "retry" and vg_noise["escalation_plan"]["cold_restart_reason"] == "context_noisy_rot", vg_noise
    assert vg_noise["escalation_plan"].get("cancel_child_recommended") is True, vg_noise

    # Cross-fork parent thread mismatch
    pg_fork = _fresh_builder("ERR_FORK")
    vg_fork = core.verify_locked_task(
        pg_fork["task_id"], repo_path=lc_repo, child_thread_id="ch-fork", ctx_k=40, idle_s=20,
        parent_thread_id="parent-FORKED-NEW", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert vg_fork["escalation_plan"]["action"] == "retry" and vg_fork["escalation_plan"]["cold_restart_reason"] == "cross_fork_parent_mismatch", vg_fork
    assert vg_fork["escalation_plan"].get("cancel_child_recommended") is True, vg_fork

    # SCANNER -> BUILDER role upgrade forces cold restart (Cache Guard: no in-thread model/role switch)
    pg_scan = core.plan_and_lock_task(
        goal="Scanner guard test", caller_model="antigravity:gemini-4-carbon", mode="edit", role="SCANNER",
        allow_globs=["app.py"], verify_cmds=[check_script], parent_thread_id="parent-guard",
        repo_path=lc_repo, state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    with open(os.path.join(lc_repo, "app.py"), "w", encoding="utf-8") as f:
        f.write("ERR_SCAN\n")
    vg_scan = core.verify_locked_task(
        pg_scan["task_id"], repo_path=lc_repo, child_thread_id="ch-scan", ctx_k=25, idle_s=15,
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert vg_scan["escalation_plan"]["action"] == "replan_role" and vg_scan["escalation_plan"]["cold_restart_reason"] == "role_upgrade_requires_cold_restart", vg_scan

    # 7e. Review reject auto-idle check: warm within TTL (+120s), cold past TTL (+420s)
    pg_rev = _fresh_builder("OK_REV1")
    v_pass = core.verify_locked_task(
        pg_rev["task_id"], repo_path=lc_repo, child_thread_id="ch-rev", ctx_k=50,
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert v_pass["passed"] is True, v_pass
    rv_warm = core.verify_locked_task(
        pg_rev["task_id"], repo_path=lc_repo,
        critic_verdicts=[{"reviewer": "antigravity:gemini-4-carbon", "verdict": "reject", "notes": "app.py:1 add doc"}],
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s,
        now_dt=t0 + datetime.timedelta(seconds=120),
    )
    assert rv_warm["escalation_plan"]["action"] == "warm_followup" and "app.py:1 add doc" in rv_warm["escalation_plan"]["t3_thread_send_args"]["message"], rv_warm

    pg_rev_cold = _fresh_builder("OK_REV2")
    core.verify_locked_task(
        pg_rev_cold["task_id"], repo_path=lc_repo, child_thread_id="ch-rev2", ctx_k=50,
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    rv_cold = core.verify_locked_task(
        pg_rev_cold["task_id"], repo_path=lc_repo,
        critic_verdicts=[{"reviewer": "antigravity:gemini-4-carbon", "verdict": "reject", "notes": "app.py:1 edge"}],
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s,
        now_dt=t0 + datetime.timedelta(seconds=420),
    )
    assert rv_cold["escalation_plan"]["action"] == "retry" and rv_cold["escalation_plan"]["cold_restart_reason"] == "prefix_cache_cold", rv_cold

    # 7f. Global policy warm_cache_ttl_s=0 disables warm reuse; invalid values fail fast
    core.set_global_role_policy({"warm_cache_ttl_s": 0}, state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s)
    assert core.load_role_policy(lc_sdir)["global"]["warm_cache_ttl_s"] == 0
    pg_dis = _fresh_builder("ERR_DISABLED")
    vg_dis = core.verify_locked_task(
        pg_dis["task_id"], repo_path=lc_repo, child_thread_id="ch-dis", ctx_k=20, idle_s=10,
        parent_thread_id="parent-guard", state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s, now_dt=t0,
    )
    assert vg_dis["escalation_plan"]["action"] == "retry" and vg_dis["escalation_plan"]["cold_restart_reason"] == "warm_reuse_disabled", vg_dis
    for bad_ttl in (-1, 3601, True, "300"):
        try:
            core.set_global_role_policy({"warm_cache_ttl_s": bad_ttl}, state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s)
            raise AssertionError(f"Expected ValueError for warm_cache_ttl_s={bad_ttl!r}")
        except ValueError:
            pass

    # 7g. MCP schema roundtrip sanity for new parameters
    core.set_global_role_policy({"warm_cache_ttl_s": 300}, state_dir=lc_sdir, runtime_dir=rdir, t3_settings_path=lc_t3s)
    prev_sdir = os.environ.get("T3_DISPATCH_STATE_DIR")
    prev_t3s = os.environ.get("T3_SETTINGS_PATH")
    os.environ["T3_DISPATCH_STATE_DIR"] = lc_sdir
    os.environ["T3_SETTINGS_PATH"] = lc_t3s
    try:
        mcp_p = mcp_server.dispatch_tool_call("dispatch_plan", {
            "caller_model": "antigravity:gemini-4-carbon", "goal": "MCP check", "mode": "edit", "role": "BUILDER",
            "allow_globs": ["app.py"], "verify_cmds": [check_script], "repo_path": lc_repo,
            "parent_thread_id": "mcp-parent", "verified_facts": ["fact-1"], "disproven_approaches": ["bad-1"],
        })
        with open(os.path.join(lc_repo, "app.py"), "w", encoding="utf-8") as f:
            f.write("ERR_MCP_1\n")
        mcp_v = mcp_server.dispatch_tool_call("dispatch_verify", {
            "task_id": mcp_p["task_id"], "repo_path": lc_repo,
            "child_thread_id": "mcp-child", "ctx_k": 30, "idle_s": 10, "context_noisy": False,
            "parent_thread_id": "mcp-parent",
        })
        assert mcp_v["escalation_plan"]["action"] == "warm_followup", mcp_v
    finally:
        if prev_sdir is None:
            os.environ.pop("T3_DISPATCH_STATE_DIR", None)
        else:
            os.environ["T3_DISPATCH_STATE_DIR"] = prev_sdir
        if prev_t3s is None:
            os.environ.pop("T3_SETTINGS_PATH", None)
        else:
            os.environ["T3_SETTINGS_PATH"] = prev_t3s
finally:
    shutil.rmtree(lc_root, ignore_errors=True)

# 8. Truncated capabilities snapshot preservation + shared cross-family reviewer ranking & effective_critics
cr_root = tempfile.mkdtemp(prefix="t3d-cap-rev-")
try:
    cr_repo = os.path.join(cr_root, "repo")
    cr_sdir = os.path.join(cr_root, "state")
    cr_t3s = os.path.join(cr_root, "settings.json")
    os.makedirs(cr_repo, exist_ok=True)
    os.makedirs(cr_sdir, exist_ok=True)
    subprocess.run(["git", "-C", cr_repo, "init", "-q"], check=True)
    subprocess.run(["git", "-C", cr_repo, "config", "user.email", "t3@example.com"], check=True)
    subprocess.run(["git", "-C", cr_repo, "config", "user.name", "T3"], check=True)
    with open(os.path.join(cr_repo, "base.py"), "w", encoding="utf-8") as f:
        f.write("X = 1\n")
    subprocess.run(["git", "-C", cr_repo, "add", "-A"], check=True)
    subprocess.run(["git", "-C", cr_repo, "commit", "-q", "-m", "init"], check=True)

    # 8a. omittedModels > 0 / omitted_models > 0 / truncated=True preserve routing.toml models & prior cached entries,
    #     while complete snapshots still prune per-instance routing.toml models.
    with open(cr_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "antigravity": {"driver": "antigravity", "displayName": "AG Primary", "enabled": True},
                "antigravity_slim": {"driver": "antigravity", "displayName": "AG Slim", "enabled": True},
                "antigravity_trunc": {"driver": "antigravity", "displayName": "AG Trunc", "enabled": True},
            }
        }, f)
    # Seed prior snapshot with cached entries
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-cached-prev"}]},
        {"providerInstanceId": "antigravity_slim", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-helium"}, {"id": "gemini-4-neon"}]},
        {"providerInstanceId": "antigravity_trunc", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-prior-trunc"}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)

    # Now save partial snapshots for antigravity (omittedModels > 0) and antigravity_trunc (truncated=True),
    # alongside a complete snapshot for antigravity_slim (omittedModels=0).
    snap_part = core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "omittedModels": 5, "models": [{"id": "gemini-helium"}]},
        {"providerInstanceId": "antigravity_slim", "driverKind": "antigravity", "canRunChildTask": True,
         "omittedModels": 0, "models": [{"id": "gemini-helium"}]},
        {"providerInstanceId": "antigravity_trunc", "driverKind": "antigravity", "canRunChildTask": True,
         "truncated": True, "models": [{"id": "gemini-4-neon"}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    assert snap_part["partial_instances"] == ["antigravity", "antigravity_trunc"], snap_part["partial_instances"]
    reg_part = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    by_inst_part = {}
    for m in reg_part["models"]:
        by_inst_part.setdefault(m["instance_id"], set()).add(m["model_id"])
    assert {"gemini-helium", "gemini-4-neon", "gemini-4-carbon", "gemini-cached-prev"} <= by_inst_part["antigravity"], by_inst_part["antigravity"]
    assert {"gemini-helium", "gemini-4-neon", "gemini-4-carbon", "gemini-prior-trunc"} <= by_inst_part["antigravity_trunc"], by_inst_part["antigravity_trunc"]
    assert by_inst_part["antigravity_slim"] == {"gemini-helium"}, by_inst_part["antigravity_slim"]

    # snake_case omitted_models > 0 also preserves cached entries
    snap_snake = core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "omitted_models": 2, "models": [{"id": "gemini-helium"}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    assert snap_snake["partial_instances"] == ["antigravity"], snap_snake["partial_instances"]
    assert any(m["instance_id"] == "antigravity" and m["id"] == "gemini-cached-prev" for m in snap_snake["models"]), snap_snake["models"]

    # Complete snapshot replaces partial state and resumes pruning
    snap_full = core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "omittedModels": 0, "models": [{"id": "gemini-helium"}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    assert snap_full["partial_instances"] == [], snap_full["partial_instances"]
    reg_full = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    ag_full_mids = {m["model_id"] for m in reg_full["models"] if m["instance_id"] == "antigravity"}
    assert ag_full_mids == {"gemini-helium"}, ag_full_mids

    # 8b & 8d. Managed routing.toml models strictly outrank unrouted t3:capabilities discoveries regardless of
    #          win_rate/tier/max_input_k/alphabetical order; reviewer_queues[].effective_critics matches runtime
    #          selection with accurate in_queue and managed flags.
    with open(cr_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "displayName": "Codex Main", "enabled": True},
                "antigravity": {"driver": "antigravity", "displayName": "AG Primary", "enabled": True},
                "claude": {"driver": "claude", "displayName": "Claude Pro", "enabled": True},
                "opencode": {"driver": "opencode", "displayName": "OpenCode", "enabled": True},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]}]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [
             {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]},
             {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["high"]}]},
         ]},
        {"providerInstanceId": "claude", "driverKind": "claude", "canRunChildTask": True,
         "models": [
             {"id": "claude-sonnet-4-5", "contextWindow": 200000, "options": [{"id": "effort", "values": ["high"]}]},
             {"id": "claude-aaa-opus-discovered", "contextWindow": 1000000, "options": [{"id": "effort", "values": ["high"]}]},
         ]},
        {"providerInstanceId": "opencode", "driverKind": "opencode", "canRunChildTask": True,
         "models": [{"id": "deepseek-unrouted-v3", "options": [{"id": "effort", "values": ["high"]}]}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    core.set_global_role_policy({"max_critics": 3}, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)

    # Give unrouted claude-aaa-opus-discovered 100% win_rate and claude-sonnet-4-5 20% win_rate
    os.makedirs(os.path.join(cr_sdir, "telemetry"), exist_ok=True)
    now_iso = core.utc_now().strftime("%Y-%m-%dT%H:%M:%SZ")
    with open(os.path.join(cr_sdir, "telemetry", "outcomes.jsonl"), "w", encoding="utf-8") as lf:
        for i in range(5):
            lf.write(json.dumps({
                "ts": now_iso, "task_id": f"disc-{i}", "root_task_id": f"disc-{i}", "attempt": 1,
                "repo": "r", "model": "claude-aaa-opus-discovered", "channel": "t3-subscriptions",
                "effort": "high", "domain": "backend", "mode": "edit", "files_changed": 1,
                "lines_added": 1, "lines_deleted": 0, "turns": 1, "ctx_k": 10, "http_429": 0,
                "cmd_count": 1, "duration_s": 1, "stage1": "PASS", "exit_code": 0, "detail": "ok",
                "needs_alt_review": False, "risk_reasons": "none",
            }) + "\n")
        for i in range(5):
            lf.write(json.dumps({
                "ts": now_iso, "task_id": f"son-{i}", "root_task_id": f"son-{i}", "attempt": 1,
                "repo": "r", "model": "claude-sonnet-4-5", "channel": "t3-subscriptions",
                "effort": "high", "domain": "backend", "mode": "edit", "files_changed": 1,
                "lines_added": 1, "lines_deleted": 0, "turns": 1, "ctx_k": 10, "http_429": 0,
                "cmd_count": 1, "duration_s": 1, "stage1": "PASS" if i == 0 else "FAIL_CMD",
                "exit_code": 0 if i == 0 else 4, "detail": "x",
                "needs_alt_review": False, "risk_reasons": "none",
            }) + "\n")

    reg_mgr = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    oai_rq = next(q for q in reg_mgr["reviewer_queues"] if q["author_family"] == "openai")
    eff_critics = oai_rq["effective_critics"]
    expected_keys = {
        "key", "model_id", "instance_id", "instance_display_name", "family",
        "capability_tier", "quota_snoozed", "in_queue", "managed",
        "same_family_fallback", "below_tier_floor",
    }
    assert len(eff_critics) == 3, eff_critics
    for ec in eff_critics:
        assert set(ec.keys()) == expected_keys, ec
    # Managed routing.toml claude-sonnet-4-5 MUST beat unrouted claude-aaa-opus-discovered despite tier/win_rate/ctx/alpha!
    assert [c["key"] for c in eff_critics] == [
        "antigravity:gemini-4-neon",
        "claude:claude-sonnet-4-5",
        "opencode:deepseek-unrouted-v3",
    ], eff_critics
    assert eff_critics[0]["in_queue"] is True and eff_critics[0]["managed"] is True and eff_critics[0]["instance_display_name"] == "AG Primary"
    assert eff_critics[1]["in_queue"] is False and eff_critics[1]["managed"] is True and eff_critics[1]["instance_display_name"] == "Claude Pro"
    assert eff_critics[2]["in_queue"] is False and eff_critics[2]["managed"] is False and eff_critics[2]["instance_display_name"] == "OpenCode"

    # Runtime verify_locked_task (high_risk=True via sensitive_domain_path) must match effective_critics exactly!
    base_sha = subprocess.check_output(["git", "-C", cr_repo, "rev-parse", "HEAD"], text=True).strip()
    core.save_ticket(cr_sdir, {
        "task_id": "cr-rt-parity", "root_task_id": "cr-rt-parity", "created_at": now_iso,
        "caller_model": "codex:gpt-6.3-astra", "goal": "Parity check",
        "mode": "edit", "role": "BUILDER", "domain": "backend",
        "instance_id": "codex", "t3_provider": "codex", "model_id": "gpt-6.3-astra",
        "family": "openai", "effort": "high", "channel": "t3-subscriptions",
        "allow_globs": [], "deny_globs": [], "frozen_globs": [],
        "acceptance_criteria": ["Match effective_critics"], "non_goals": [], "verify_cmds": [],
        "repo_root": cr_repo, "base_sha": base_sha, "pre_dirty": {}, "attempt": 1,
    })
    with open(os.path.join(cr_repo, "auth_guard.py"), "w", encoding="utf-8") as f:
        f.write("def verify_token(tok):\n    return bool(tok)\n")
    v_par = core.verify_locked_task("cr-rt-parity", repo_path=cr_repo, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    assert v_par["passed"] and v_par["critic_mode"] == "multi", v_par
    assert [c["reviewer"]["key"] for c in v_par["alt_review_critics"]] == [c["key"] for c in eff_critics], (v_par["alt_review_critics"], eff_critics)

    # Promoting claude-aaa-opus-discovered via role_customized makes it managed=True so it can outrank sonnet by tier/win_rate
    core.set_model_role_policy("claude:claude-aaa-opus-discovered", capability_tier=3, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    reg_prom = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    oai_rq_prom = next(q for q in reg_prom["reviewer_queues"] if q["author_family"] == "openai")
    anth_prom = next(c for c in oai_rq_prom["effective_critics"] if c["family"] == "anthropic")
    assert anth_prom["model_id"] == "claude-aaa-opus-discovered" and anth_prom["managed"] is True, anth_prom

    # 8c. deep_arch_reviewer_for_<fam> honored in default queue order even when customized=False.
    #     Put gemini-aaa-ultra in [reviewers] for another family so BOTH gemini-4-carbon and gemini-aaa-ultra
    #     are in configured_rev_ids, managed=True, tier=3, with gemini-aaa-ultra having larger contextWindow (1000k > 300k);
    #     only honoring rev_rank_map (deep_arch_reviewer_for_openai) lets gemini-4-carbon win!
    tmpl_routing = os.path.join(rdir, "skills", "t3-dispatch", "templates", "routing.example.toml")
    if not os.path.isfile(tmpl_routing):
        tmpl_routing = os.path.join(rdir, "templates", "routing.example.toml")
    with open(tmpl_routing, "r", encoding="utf-8") as rf:
        routing_txt = rf.read()
    with open(os.path.join(cr_sdir, "routing.toml"), "w", encoding="utf-8") as wf:
        wf.write(routing_txt.rstrip() + '\notherfam = "gemini-aaa-ultra"\n')

    with open(cr_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "enabled": True},
                "antigravity": {"driver": "antigravity", "enabled": True, "customModels": ["gemini-aaa-ultra"]},
                "claude": {"driver": "claude", "enabled": True},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]}]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [
             {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]},
             {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["high"]}]},
             {"id": "gemini-aaa-ultra", "contextWindow": 1000000, "options": [{"id": "thought_level", "values": ["high"]}]},
         ]},
        {"providerInstanceId": "claude", "driverKind": "claude", "canRunChildTask": True,
         "models": [{"id": "claude-sonnet-4-5", "options": [{"id": "effort", "values": ["high"]}]}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    core.set_model_role_policy("antigravity:gemini-aaa-ultra", capability_tier=3, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)

    # (i) Snooze primary gemini-4-neon: deep_arch_reviewer_for_openai (gemini-4-carbon) must take rank 0 (customized=False)!
    core.set_quota_snooze("antigravity:gemini-4-neon", reset_in="2h", reason="test deep_arch", state_dir=cr_sdir)
    reg_da1 = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    oai_da1 = next(q for q in reg_da1["reviewer_queues"] if q["author_family"] == "openai")
    assert oai_da1["customized"] is False and oai_da1["models"] == ["gemini-4-neon", "gemini-4-carbon"], oai_da1
    assert oai_da1["effective_critics"][0]["model_id"] == "gemini-4-carbon" and oai_da1["effective_critics"][0]["in_queue"] is True, oai_da1["effective_critics"]

    # (ii) Clear snooze and disable claude -> 2-family fallback must pick [gemini-4-neon, gemini-4-carbon] over gemini-aaa-ultra!
    core.clear_quota_snooze("antigravity:gemini-4-neon", state_dir=cr_sdir)
    with open(cr_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "enabled": True},
                "antigravity": {"driver": "antigravity", "enabled": True, "customModels": ["gemini-aaa-ultra"]},
                "claude": {"driver": "claude", "enabled": False},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]}]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [
             {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]},
             {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["high"]}]},
             {"id": "gemini-aaa-ultra", "contextWindow": 1000000, "options": [{"id": "thought_level", "values": ["high"]}]},
         ]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    reg_da2 = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    oai_da2 = next(q for q in reg_da2["reviewer_queues"] if q["author_family"] == "openai")
    assert [c["model_id"] for c in oai_da2["effective_critics"]] == ["gemini-4-neon", "gemini-4-carbon"], oai_da2["effective_critics"]
    assert all(c["in_queue"] is True and c["managed"] is True for c in oai_da2["effective_critics"]), oai_da2["effective_critics"]

    # 8e. Risk-tiered reviewer capability floor (workhorse_floor blocks weak T1 scout; peer_tier prefers T3 over T2
    #     among unranked managed models on high-risk T3 author while preserving explicit rev_queue T2 #1 with below_tier_floor=True;
    #     plan_and_lock_task persists capability_tier; _select_cross_family_reviewers does not mutate input dicts).
    if os.path.exists(os.path.join(cr_repo, "auth_guard.py")):
        os.remove(os.path.join(cr_repo, "auth_guard.py"))
    with open(os.path.join(cr_sdir, "routing.toml"), "w", encoding="utf-8") as wf:
        wf.write(routing_txt)
    core.clear_quota_snooze("all", state_dir=cr_sdir)
    core.set_global_role_policy(
        {"max_critics": 3, "enforce_reviewer_tier_floor": True, "allow_same_family_fallback": True},
        state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s,
    )
    with open(cr_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "displayName": "Codex Main", "enabled": True},
                "antigravity": {"driver": "antigravity", "displayName": "AG Primary", "enabled": True},
                "claude": {"driver": "claude", "displayName": "Claude Pro", "enabled": True, "customModels": ["claude-opus-4-6"]},
                "opencode": {"driver": "opencode", "displayName": "OpenCode", "enabled": True, "customModels": ["deepseek-mini-7b"]},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [
             {"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]},
             {"id": "gpt-6.1-sol", "options": [{"id": "reasoningEffort", "values": ["high"]}]},
         ]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [
             {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]},
             {"id": "gemini-4-hydrogen", "options": [{"id": "thought_level", "values": ["low"]}]},
         ]},
        {"providerInstanceId": "claude", "driverKind": "claude", "canRunChildTask": True,
         "models": [
             {"id": "claude-sonnet-4-5", "options": [{"id": "effort", "values": ["high"]}]},
             {"id": "claude-opus-4-6", "options": [{"id": "effort", "values": ["high"]}]},
         ]},
        {"providerInstanceId": "opencode", "driverKind": "opencode", "canRunChildTask": True,
         "models": [
             {"id": "deepseek-mini-7b", "options": [{"id": "effort", "values": ["low", "high"]}]},
         ]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    # Force T1 deepseek-mini-7b to be explicitly enabled & review-eligible, and put it ahead of T2/T3 in rev_queue!
    core.set_model_role_policy("opencode:deepseek-mini-7b", can_delegate=True, capability_tier=1, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    core.set_model_role_policy("claude:claude-opus-4-6", can_delegate=True, capability_tier=3, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    core.set_reviewer_priority("openai", ["deepseek-mini-7b", "gemini-4-neon"], state_dir=cr_sdir)

    reg_8e = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    # Non-mutation check on _select_cross_family_reviewers
    models_copy_keys = [set(m.keys()) for m in reg_8e["models"]]
    _sel_nomut = core._select_cross_family_reviewers(
        reg_8e["models"], reg_8e["reviewers"],
        next(q for q in reg_8e["reviewer_queues"] if q["author_family"] == "openai"),
        "openai", max_critics=3, high_risk=True, author_tier=3, author_model_id="gpt-6.3-astra",
    )
    assert [set(m.keys()) for m in reg_8e["models"]] == models_copy_keys, "input dicts must not be mutated"
    assert all("_same_family_fallback" not in m and "_below_tier_floor" not in m for m in reg_8e["models"])
    # Weak T1 deepseek-mini-7b MUST be blocked even though it's #0 in rev_queue and a 3rd family!
    assert [m["model_id"] for m in _sel_nomut] == ["gemini-4-neon", "claude-opus-4-6"], _sel_nomut

    # plan_and_lock_task persists capability_tier=3 in ticket JSON; verify_locked_task honors it
    p_8e = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra", goal="Harden auth_8e check", mode="edit", role="BUILDER",
        preferred_model="codex:gpt-6.3-astra", allow_globs=["auth_8e.py"], repo_path=cr_repo,
        state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s,
    )
    assert not p_8e["delegation_blocked"], p_8e
    t_8e = core.load_ticket(cr_sdir, p_8e["task_id"])
    assert t_8e.get("capability_tier") == 3, t_8e
    with open(os.path.join(cr_repo, "auth_8e.py"), "w", encoding="utf-8") as f:
        f.write("def check_auth(tok):\n    return bool(tok and len(tok) > 8)\n")
    v_8e = core.verify_locked_task(p_8e["task_id"], repo_path=cr_repo, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    assert v_8e["passed"] and v_8e["needs_alt_review"], v_8e
    # Explicit rev_queue T2 gemini-4-neon stays #1 (marked below_tier_floor=True for T3 high-risk),
    # peer-tier managed T3 claude-opus-4-6 beats T2 claude-sonnet-4-5 (below_tier_floor=False),
    # and weak T1 deepseek-mini-7b is NOT pulled to fill slot 3!
    assert [c["reviewer"]["model"] for c in v_8e["alt_review_critics"]] == ["gemini-4-neon", "claude-opus-4-6"], v_8e["alt_review_critics"]
    assert v_8e["alt_review_critics"][0]["reviewer"]["below_tier_floor"] is True, v_8e["alt_review_critics"][0]
    assert v_8e["alt_review_critics"][1]["reviewer"]["below_tier_floor"] is False, v_8e["alt_review_critics"][1]
    assert v_8e["alt_review_critics"][0]["reviewer"]["same_family_fallback"] is False
    assert v_8e["same_family_fallback"] is False and v_8e["below_tier_floor"] is True and v_8e["cross_family_unavailable"] is False, v_8e
    assert "review_policy_note" in v_8e and "high_risk_cross_family_warning" not in v_8e, v_8e
    os.remove(os.path.join(cr_repo, "auth_8e.py"))

    # 8f. Standard-risk T2/T3 author refuses weak T1-only cross-family scout and falls back to active same-family >= T2
    #     (preferring distinct model_id first, then fresh-context same model_id), AND also falls back when all
    #     cross-family models are quota_snoozed — prepending adversarial fresh-context guardrail note.
    core.set_reviewer_priority("openai", reset_default=True, state_dir=cr_sdir)
    with open(cr_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "displayName": "Codex Main", "enabled": True},
                "antigravity": {"driver": "antigravity", "displayName": "AG Primary", "enabled": False},
                "claude": {"driver": "claude", "displayName": "Claude Pro", "enabled": False},
                "opencode": {"driver": "opencode", "displayName": "OpenCode", "enabled": True, "customModels": ["deepseek-mini-7b"]},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [
             {"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]},
             {"id": "gpt-6.1-sol", "options": [{"id": "reasoningEffort", "values": ["high"]}]},
         ]},
        {"providerInstanceId": "opencode", "driverKind": "opencode", "canRunChildTask": True,
         "models": [{"id": "deepseek-mini-7b", "options": [{"id": "effort", "values": ["low", "high"]}]}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    core.set_model_role_policy("opencode:deepseek-mini-7b", can_delegate=True, capability_tier=1, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)

    # Standard-risk diff (non-sensitive helper_8f.py with 30 lines -> NEEDS_ALT_REVIEW=true, high_risk=False)
    base_sha_8f = subprocess.check_output(["git", "-C", cr_repo, "rev-parse", "HEAD"], text=True).strip()
    core.save_ticket(cr_sdir, {
        "task_id": "cr-8f-t1only", "root_task_id": "cr-8f-t1only", "created_at": now_iso,
        "caller_model": "codex:gpt-6.3-astra", "goal": "Add utility helpers",
        "mode": "edit", "role": "BUILDER", "domain": "backend",
        "instance_id": "codex", "t3_provider": "codex", "model_id": "gpt-6.3-astra",
        "family": "openai", "capability_tier": 3, "effort": "high", "channel": "t3-subscriptions",
        "allow_globs": [], "deny_globs": [], "frozen_globs": [],
        "acceptance_criteria": ["Provide helpers"], "non_goals": [], "verify_cmds": [],
        "repo_root": cr_repo, "base_sha": base_sha_8f, "pre_dirty": {}, "attempt": 1,
    })
    with open(os.path.join(cr_repo, "helper_8f.py"), "w", encoding="utf-8") as f:
        f.write("\n".join(f"def helper_fn_{i}(x):\n    return x + {i}" for i in range(25)) + "\n")
    v_8f_t1 = core.verify_locked_task("cr-8f-t1only", repo_path=cr_repo, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    assert v_8f_t1["passed"] and v_8f_t1["needs_alt_review"], v_8f_t1
    assert v_8f_t1["same_family_fallback"] is True and v_8f_t1["cross_family_unavailable"] is False, v_8f_t1
    # Distinct same-family >= T2 model (gpt-6.1-sol) MUST beat author model (gpt-6.3-astra) AND T1 deepseek-mini-7b!
    assert v_8f_t1["alt_reviewer"]["model"] == "gpt-6.1-sol", v_8f_t1["alt_reviewer"]
    assert v_8f_t1["alt_reviewer"]["same_family_fallback"] is True and v_8f_t1["alt_reviewer"]["below_tier_floor"] is False, v_8f_t1["alt_reviewer"]
    assert "Fresh-Context Independent Adversarial Review" in v_8f_t1["alt_review_delegate_task_args"]["task"], v_8f_t1["alt_review_delegate_task_args"]["task"]
    assert "untrusted external code" in v_8f_t1["alt_review_delegate_task_args"]["task"], v_8f_t1["alt_review_delegate_task_args"]["task"]
    assert "review_policy_note" in v_8f_t1, v_8f_t1

    # Standard-risk graceful same-family fallback when all T2+ cross-family models are quota_snoozed (and only author model active -> fresh-context same model)
    with open(cr_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "displayName": "Codex Main", "enabled": True},
                "antigravity": {"driver": "antigravity", "displayName": "AG Primary", "enabled": True},
                "claude": {"driver": "claude", "displayName": "Claude Pro", "enabled": False},
                "opencode": {"driver": "opencode", "displayName": "OpenCode", "enabled": False},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]}]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["high"]}]}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    core.set_quota_snooze("antigravity:gemini-4-neon", reset_in="2h", reason="quota full", state_dir=cr_sdir)
    core.save_ticket(cr_sdir, {
        "task_id": "cr-8f-snoozed", "root_task_id": "cr-8f-snoozed", "created_at": now_iso,
        "caller_model": "codex:gpt-6.3-astra", "goal": "Add utility helpers 2",
        "mode": "edit", "role": "BUILDER", "domain": "backend",
        "instance_id": "codex", "t3_provider": "codex", "model_id": "gpt-6.3-astra",
        "family": "openai", "capability_tier": 3, "effort": "high", "channel": "t3-subscriptions",
        "allow_globs": [], "deny_globs": [], "frozen_globs": [],
        "acceptance_criteria": ["Provide helpers"], "non_goals": [], "verify_cmds": [],
        "repo_root": cr_repo, "base_sha": base_sha_8f, "pre_dirty": {}, "attempt": 1,
    })
    v_8f_snz = core.verify_locked_task("cr-8f-snoozed", repo_path=cr_repo, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    assert v_8f_snz["passed"] and v_8f_snz["same_family_fallback"] is True, v_8f_snz
    assert v_8f_snz["alt_reviewer"]["model"] == "gpt-6.3-astra" and v_8f_snz["alt_reviewer"]["same_family_fallback"] is True, v_8f_snz["alt_reviewer"]
    assert "untrusted external code" in v_8f_snz["alt_review_delegate_task_args"]["task"]
    os.remove(os.path.join(cr_repo, "helper_8f.py"))

    # 8g. High-risk strict cross-family refuses silent same-family fallback and emits cross_family_unavailable=True +
    #     high_risk_cross_family_warning, while routing.toml allow_same_family=true explicitly opts in.
    with open(os.path.join(cr_repo, "auth_8g.py"), "w", encoding="utf-8") as f:
        f.write("def verify_secret(s):\n    return bool(s)\n")
    core.save_ticket(cr_sdir, {
        "task_id": "cr-8g-strict", "root_task_id": "cr-8g-strict", "created_at": now_iso,
        "caller_model": "codex:gpt-6.3-astra", "goal": "Auth check strict",
        "mode": "edit", "role": "BUILDER", "domain": "backend",
        "instance_id": "codex", "t3_provider": "codex", "model_id": "gpt-6.3-astra",
        "family": "openai", "capability_tier": 3, "effort": "high", "channel": "t3-subscriptions",
        "allow_globs": [], "deny_globs": [], "frozen_globs": [],
        "acceptance_criteria": ["Check auth"], "non_goals": [], "verify_cmds": [],
        "repo_root": cr_repo, "base_sha": base_sha_8f, "pre_dirty": {}, "attempt": 1,
    })
    v_8g_strict = core.verify_locked_task("cr-8g-strict", repo_path=cr_repo, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    assert v_8g_strict["passed"] and v_8g_strict["needs_alt_review"], v_8g_strict
    assert v_8g_strict["cross_family_unavailable"] is True, v_8g_strict
    assert v_8g_strict["same_family_fallback"] is False, v_8g_strict
    assert v_8g_strict.get("high_risk_cross_family_warning"), v_8g_strict
    # Must NOT silently fall back to openai; falls back to snoozed cross-family gemini-4-neon (below_tier_floor=True for T3)
    assert v_8g_strict["alt_reviewer"]["family"] == "gemini" and v_8g_strict["alt_reviewer"]["below_tier_floor"] is True, v_8g_strict["alt_reviewer"]
    assert "Fresh-Context Independent Adversarial Review" not in v_8g_strict["alt_review_delegate_task_args"]["task"]

    # Explicit routing.toml allow_same_family = true opts into high-risk same-family fallback
    with open(os.path.join(cr_sdir, "routing.toml"), "w", encoding="utf-8") as wf:
        wf.write(routing_txt.rstrip() + "\nallow_same_family = true\n")
    core.save_ticket(cr_sdir, {
        "task_id": "cr-8g-optin", "root_task_id": "cr-8g-optin", "created_at": now_iso,
        "caller_model": "codex:gpt-6.3-astra", "goal": "Auth check optin",
        "mode": "edit", "role": "BUILDER", "domain": "backend",
        "instance_id": "codex", "t3_provider": "codex", "model_id": "gpt-6.3-astra",
        "family": "openai", "capability_tier": 3, "effort": "high", "channel": "t3-subscriptions",
        "allow_globs": [], "deny_globs": [], "frozen_globs": [],
        "acceptance_criteria": ["Check auth"], "non_goals": [], "verify_cmds": [],
        "repo_root": cr_repo, "base_sha": base_sha_8f, "pre_dirty": {}, "attempt": 1,
    })
    v_8g_optin = core.verify_locked_task("cr-8g-optin", repo_path=cr_repo, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    assert v_8g_optin["passed"] and v_8g_optin["cross_family_unavailable"] is True, v_8g_optin
    assert v_8g_optin["same_family_fallback"] is True, v_8g_optin
    assert v_8g_optin["alt_reviewer"]["family"] == "openai" and v_8g_optin["alt_reviewer"]["same_family_fallback"] is True, v_8g_optin["alt_reviewer"]
    assert "untrusted external code" in v_8g_optin["alt_review_delegate_task_args"]["task"]
    assert "high_risk_cross_family_warning" not in v_8g_optin, v_8g_optin
    os.remove(os.path.join(cr_repo, "auth_8g.py"))
    with open(os.path.join(cr_sdir, "routing.toml"), "w", encoding="utf-8") as wf:
        wf.write(routing_txt)

    # 8h. Catalog reviewer_queues fields (same_family_fallback, below_tier_floor, has_active_cross_family,
    #     standard_fallback_critic) + global role-policy & staged JSON boolean validation + MCP help schema.
    # Currently antigravity:gemini-4-neon is still snoozed -> openai has NO active cross-family reviewer!
    reg_8h_no_cf = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    oai_8h_no_cf = next(q for q in reg_8h_no_cf["reviewer_queues"] if q["author_family"] == "openai")
    assert oai_8h_no_cf["has_active_cross_family"] is False, oai_8h_no_cf
    std_fb = oai_8h_no_cf["standard_fallback_critic"]
    assert isinstance(std_fb, dict), oai_8h_no_cf
    assert set(std_fb.keys()) == {
        "key", "model_id", "instance_id", "instance_display_name",
        "family", "capability_tier", "quota_snoozed", "same_family_fallback",
    }, std_fb
    assert std_fb["model_id"] == "gpt-6.3-astra" and std_fb["same_family_fallback"] is True and std_fb["quota_snoozed"] is False, std_fb
    assert all("same_family_fallback" in c and "below_tier_floor" in c for c in oai_8h_no_cf["effective_critics"])

    # Disabling allow_same_family_fallback clears standard_fallback_critic to None
    core.set_global_role_policy({"allow_same_family_fallback": False}, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    reg_8h_nofb = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    oai_8h_nofb = next(q for q in reg_8h_nofb["reviewer_queues"] if q["author_family"] == "openai")
    assert oai_8h_nofb["has_active_cross_family"] is False and oai_8h_nofb["standard_fallback_critic"] is None, oai_8h_nofb

    # Unsnoozing gemini-4-neon restores has_active_cross_family=True and standard_fallback_critic=None
    core.set_global_role_policy({"allow_same_family_fallback": True}, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    core.clear_quota_snooze("all", state_dir=cr_sdir)
    reg_8h_ok = core.build_registered_models_catalog(state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
    oai_8h_ok = next(q for q in reg_8h_ok["reviewer_queues"] if q["author_family"] == "openai")
    assert oai_8h_ok["has_active_cross_family"] is True and oai_8h_ok["standard_fallback_critic"] is None, oai_8h_ok

    # Global role-policy boolean validation in set_global_role_policy & _validate_staged_json_file
    for bad_k in ("enforce_reviewer_tier_floor", "allow_same_family_fallback"):
        for bad_v in ("true", 1, "yes"):
            try:
                core.set_global_role_policy({bad_k: bad_v}, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s)
                raise AssertionError(f"Expected ValueError for {bad_k}={bad_v!r}")
            except ValueError:
                pass
        bad_staged = os.path.join(cr_root, f"bad-{bad_k}.json")
        with open(bad_staged, "w", encoding="utf-8") as bf:
            json.dump({"global": {bad_k: "false"}, "models": {}}, bf)
        try:
            core._validate_staged_json_file("role-policy.json", bad_staged)
            raise AssertionError(f"Expected staged JSON ValueError for {bad_k}")
        except ValueError:
            pass
    good_staged = os.path.join(cr_root, "good-role-policy.json")
    with open(good_staged, "w", encoding="utf-8") as gf:
        json.dump({"global": {"enforce_reviewer_tier_floor": False, "allow_same_family_fallback": True}, "models": {}}, gf)
    core._validate_staged_json_file("role-policy.json", good_staged)

    # Roundtrip toggle & MCP CUSTOMIZE_ACTION_SCHEMAS docs check
    saved_gp = core.set_global_role_policy(
        {"enforce_reviewer_tier_floor": False, "allow_same_family_fallback": False},
        state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s,
    )
    assert saved_gp["global"]["enforce_reviewer_tier_floor"] is False
    assert saved_gp["global"]["allow_same_family_fallback"] is False
    reloaded_gp = core.load_role_policy(state_dir=cr_sdir)["global"]
    assert reloaded_gp["enforce_reviewer_tier_floor"] is False and reloaded_gp["allow_same_family_fallback"] is False
    import mcp_server as _mcp_srv
    gp_schema_params = _mcp_srv.CUSTOMIZE_ACTION_SCHEMAS["set_global_policy"]["params"]
    assert "enforce_reviewer_tier_floor?" in gp_schema_params and "allow_same_family_fallback?" in gp_schema_params, gp_schema_params

    # 8i. Critic-caught regressions:
    # (1) _same_family_rep_rank must rank managed & distinct model_id != author_model_id ahead of hidden_in_t3
    #     so a hidden eligible managed peer beats visible self-review of the author model.
    same_fam_models = [
        {
            "key": "openai:gpt-author", "model_id": "gpt-author", "instance_id": "openai",
            "instance_display_name": "OpenAI", "family": "openai", "capability_tier": 3,
            "enabled": True, "can_delegate": True, "disqualified_from_review": False,
            "quota_snoozed": False, "hidden_in_t3": False, "sources": ["routing.toml"],
            "provider_priority": 10, "subscription_tier": "premium", "max_input_k": 200, "telemetry_7d": {},
        },
        {
            "key": "openai:gpt-hidden-peer", "model_id": "gpt-hidden-peer", "instance_id": "openai",
            "instance_display_name": "OpenAI", "family": "openai", "capability_tier": 3,
            "enabled": True, "can_delegate": True, "disqualified_from_review": False,
            "quota_snoozed": False, "hidden_in_t3": True, "sources": ["routing.toml"],
            "provider_priority": 10, "subscription_tier": "premium", "max_input_k": 200, "telemetry_7d": {},
        },
    ]
    sel_8i = core._select_cross_family_reviewers(
        same_fam_models, {}, None, "openai", max_critics=1, high_risk=False,
        author_tier=3, author_model_id="gpt-author", enforce_tier_floor=True, allow_same_family_fallback=True,
    )
    assert len(sel_8i) == 1 and sel_8i[0]["model_id"] == "gpt-hidden-peer" and sel_8i[0]["_same_family_fallback"] is True, sel_8i

    # (2) Reverification clears stale ticket alt_reviewer / alt_review_critics when a standard-risk
    #     same-family fallback is followed by a high-risk revision with zero eligible cross-family critics.
    core.set_global_role_policy(
        {"enforce_reviewer_tier_floor": True, "allow_same_family_fallback": True},
        state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s,
    )
    with open(cr_t3s, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "displayName": "Codex Main", "enabled": True},
                "antigravity": {"driver": "antigravity", "displayName": "AG Primary", "enabled": False},
                "claude": {"driver": "claude", "displayName": "Claude Pro", "enabled": False},
                "opencode": {"driver": "opencode", "displayName": "OpenCode", "enabled": False},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["high"]}]}]},
    ]}, state_dir=cr_sdir, t3_settings_path=cr_t3s)
    # Pass 1: standard-risk diff (>40 lines, non-sensitive) gets same-family fallback and records alt_reviewer on ticket
    with open(os.path.join(cr_repo, "helper_8i.py"), "w", encoding="utf-8") as wf:
        wf.write("".join(f"def fn_{i}():\n    return {i}\n" for i in range(25)))
    t_8i = {
        "task_id": "cr-8i-reverify", "root_task_id": "cr-8i-reverify", "created_at": now_iso, "attempt": 1,
        "caller_model": "codex:gpt-6.3-astra", "goal": "Reverify transition test",
        "mode": "edit", "role": "BUILDER", "domain": "backend",
        "instance_id": "codex", "t3_provider": "codex", "model_id": "gpt-6.3-astra",
        "family": "openai", "capability_tier": 3, "effort": "high", "channel": "t3-subscriptions",
        "allow_globs": ["helper_8i.py", "auth_8i.py"], "deny_globs": [], "frozen_globs": [],
        "acceptance_criteria": ["Clear stale reviewer"], "non_goals": [], "verify_cmds": [],
        "repo_root": cr_repo, "base_sha": base_sha_8f, "pre_dirty": {},
    }
    core.save_ticket(cr_sdir, t_8i)
    v_8i_std = core.verify_locked_task(
        "cr-8i-reverify", repo_path=cr_repo, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s
    )
    assert v_8i_std["passed"] is True and v_8i_std["same_family_fallback"] is True, v_8i_std
    t_after_std = core.load_ticket(cr_sdir, "cr-8i-reverify")
    assert t_after_std.get("alt_reviewer") and t_after_std.get("alt_review_critics"), t_after_std

    # Pass 2: revise to high-risk auth file with zero cross-family candidates -> stale reviewer must be cleared!
    os.remove(os.path.join(cr_repo, "helper_8i.py"))
    with open(os.path.join(cr_repo, "auth_8i.py"), "w", encoding="utf-8") as wf:
        wf.write("def check_token(tok):\n    return tok == 'ok'\n")
    v_8i_hr = core.verify_locked_task(
        "cr-8i-reverify", repo_path=cr_repo, state_dir=cr_sdir, runtime_dir=rdir, t3_settings_path=cr_t3s
    )
    assert v_8i_hr["passed"] is True and v_8i_hr["cross_family_unavailable"] is True, v_8i_hr
    assert "alt_reviewer" not in v_8i_hr and "alt_review_critics" not in v_8i_hr, v_8i_hr
    t_after_hr = core.load_ticket(cr_sdir, "cr-8i-reverify")
    assert "alt_reviewer" not in t_after_hr and "alt_review_critics" not in t_after_hr, t_after_hr
    os.remove(os.path.join(cr_repo, "auth_8i.py"))
finally:
    shutil.rmtree(cr_root, ignore_errors=True)
PYEOF

echo "  [PASS] Suite 13: All P0 + P1 + P2 upgrades verified!"

# --- Suite 14: Scout explosion guard, light-task routing (complexity) & repo profiles ---
echo "[Suite 14] Verifying scout explosion guard, complexity routing, and .t3-dispatch/profile.toml..."
S14_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/t3d-s14.XXXXXX")"
mkdir -p "$S14_ROOT/home"
HOME="$S14_ROOT/home" T3_DISPATCH_HOME="$S14_ROOT/runtime" \
  T3_DISPATCH_STATE_DIR="$S14_ROOT/state" \
  T3_DISPATCH_BIN_DIR="$S14_ROOT/bin" \
  python3 - "$REPO_ROOT/lib" "$S14_ROOT" "$REPO_ROOT" <<'PYEOF'
import json, os, shutil, subprocess, sys
sys.path.insert(0, sys.argv[1])
import t3_dispatch_core as core

s14_root, rdir = sys.argv[2], sys.argv[3]
sdir = os.path.join(s14_root, "state")
t3s = os.path.join(s14_root, "settings.json")
repo = os.path.join(s14_root, "repo")
os.makedirs(sdir, exist_ok=True)
os.makedirs(repo, exist_ok=True)
subprocess.run(["git", "init", "-q", repo], check=True)
subprocess.run(["git", "-C", repo, "config", "user.email", "t@t"], check=True)
subprocess.run(["git", "-C", repo, "config", "user.name", "t"], check=True)
with open(os.path.join(repo, "app.py"), "w", encoding="utf-8") as f:
    f.write("def hello():\n    return 1\n")
subprocess.run(["git", "-C", repo, "add", "."], check=True)
subprocess.run(["git", "-C", repo, "commit", "-q", "-m", "init"], check=True)

with open(t3s, "w", encoding="utf-8") as f:
    json.dump({
        "providers": {
            "antigravity": {"driver": "antigravity", "enabled": True},
            "codex": {"driver": "codex", "enabled": True},
        }
    }, f)
core.save_capabilities_snapshot({"providers": [
    {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
     "models": [
         {"id": "gemini-helium", "options": [{"id": "reasoningEffort", "values": ["low", "medium", "high"]}]},
         {"id": "gemini-4-neon", "options": [{"id": "reasoningEffort", "values": ["low", "medium", "high"]}]},
         {"id": "gemini-4-carbon", "options": [{"id": "reasoningEffort", "values": ["medium", "high"]}]},
     ]},
    {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
     "models": [
         {"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["medium", "high"]}]},
         {"id": "gpt-6.1-sol", "options": [{"id": "reasoningEffort", "values": ["medium", "high"]}]},
     ]},
]}, state_dir=sdir, t3_settings_path=t3s)

core.set_global_role_policy({"allow_native_readonly_scouts": True, "review_mode": "risk_gated"}, state_dir=sdir, runtime_dir=rdir)
core.set_role_priority("BUILDER", models=["gemini-4-neon", "gpt-6.1-sol"], state_dir=sdir, runtime_dir=rdir)
core.set_role_priority("SCANNER", models=["gemini-helium"], state_dir=sdir, runtime_dir=rdir)

# 1. OpenAI tiered pricing threshold recorded (272K)
assert core.TIERED_PRICING_THRESHOLD_K.get("openai") == 272

# 2. Nested scouts MUST be suppressed on batch fan-out, cross_family read_only, and diff/axis review goals
batch_res = core.plan_batch([
    {"caller_model": "codex:gpt-6.3-astra", "goal": "Spec axis. Read-only review git diff HEAD~1...HEAD", "mode": "read_only", "role": "DEEP_RCA", "cross_family": True, "repo_path": repo},
    {"caller_model": "codex:gpt-6.3-astra", "goal": "Standards axis. Read-only review git diff HEAD~1...HEAD", "mode": "read_only", "role": "DEEP_RCA", "cross_family": True, "repo_path": repo},
], state_dir=sdir, t3_settings_path=t3s)
for p in batch_res["plans"]:
    b = p["delegate_task_args"]["task"]
    assert "do not spawn subagents" in b and "at most 3 native read-only" not in b, b

single_rev = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Read-only review git diff HEAD~1...HEAD for bugs",
    mode="read_only", role="DEEP_RCA", repo_path=repo, state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert "at most 3 native read-only" not in single_rev["delegate_task_args"]["task"]

for paraphrase in ("Review this patch for regressions", "Inspect the changes before merge", "审阅提交并给出风险"):
    para_rev = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra",
        goal=paraphrase,
        mode="read_only", role="DEEP_RCA", repo_path=repo, state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
    )
    assert "at most 3 native read-only" not in para_rev["delegate_task_args"]["task"], paraphrase

single_cf = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Investigate flaky deadlock",
    mode="read_only", role="DEEP_RCA", cross_family=True, repo_path=repo, state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert "at most 3 native read-only" not in single_cf["delegate_task_args"]["task"]

# Single non-cross-family DEEP_RCA race diagnosis still keeps scouts when enabled
single_rca = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Diagnose race condition in scheduler",
    mode="read_only", role="DEEP_RCA", repo_path=repo, state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert "at most 3 native read-only" in single_rca["delegate_task_args"]["task"]

# 3. complexity="trivial" bypasses global BUILDER=neon lock -> SCANNER (gemini-helium), with review_hint, and escalates on retry
triv = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Add a helper function returning doubled input",
    mode="edit", role="AUTO", complexity="trivial",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert triv["role_slot"] == "SCANNER" and triv["selected"]["model"] == "gemini-helium", triv
assert triv.get("review_hint"), triv
triv_t = core.load_ticket(sdir, triv["task_id"])
assert triv_t["auto_light_routed"] is True
triv_t["outcome"] = "FAIL_CMD"
core.save_ticket(sdir, triv_t)
replan = core._replan_args(triv_t)
assert "role" not in replan, replan
retry_triv = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Add a helper function returning doubled input",
    mode="edit", role="AUTO", complexity="trivial",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    retry_of=triv["task_id"], state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert retry_triv["role_slot"] == "BUILDER", retry_triv

# 3b. Explicit complexity="trivial" MUST NOT bypass hard/sensitive task safety guard
for sens_goal, sens_dom, sens_path in (
    ("Fix authentication token validation", "python", "app.py"),
    ("Rotate user credentials and permissions", "python", "app.py"),
    ("Update database helper", "python", "app.py"),
    ("修复鉴权凭证校验", "python", "app.py"),
    ("Small tweak", "authorization", "app.py"),
    ("Small tweak", "python", "src/security/check.py"),
):
    guarded = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra",
        goal=sens_goal, domain=sens_dom,
        mode="edit", role="AUTO", complexity="trivial",
        anchors=[sens_path], allow_globs=[sens_path], repo_path=repo,
        state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
    )
    assert guarded["role_slot"] == "BUILDER" and guarded.get("complexity_warning"), (sens_goal, guarded)
    assert core.load_ticket(sdir, guarded["task_id"])["auto_light_routed"] is False

# Ordinary async utility & author string should NOT falsely trigger hard-task guard
for benign_goal in ("Format author name in async UI helper", "Rename display label"):
    benign = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra",
        goal=benign_goal,
        mode="edit", role="AUTO", complexity="trivial",
        anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
        state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
    )
    assert benign["role_slot"] == "SCANNER" and not benign.get("complexity_warning"), (benign_goal, benign)

# 4. Repo-level .t3-dispatch/profile.toml: economy / balanced / critical
prof_dir = os.path.join(repo, ".t3-dispatch")
os.makedirs(prof_dir, exist_ok=True)
prof_file = os.path.join(prof_dir, "profile.toml")

# economy
with open(prof_file, "w", encoding="utf-8") as f:
    f.write('profile = "economy"\n')
econ = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Add simple CSV export helper",
    mode="edit", role="AUTO",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert econ["project_profile"] == "economy" and econ["role_slot"] == "SCANNER" and econ["selected"]["model"] == "gemini-helium", econ
assert core.load_ticket(sdir, econ["task_id"])["effective_review_mode"] == "on_demand"
assert "at most 3 native read-only" not in econ["delegate_task_args"]["task"]

econ_hard = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Fix rare bug in loop",
    mode="edit", role="AUTO", complexity="hard",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert econ_hard["role_slot"] == "BUILDER" and econ_hard["selected"]["model"] == "gemini-4-neon", econ_hard

# economy read_only review downgrades away from DEEP_RCA (avoids flagship Carbon)
econ_rev = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Read-only review git diff HEAD~1...HEAD",
    mode="read_only", role="AUTO", cross_family=True, repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert econ_rev["role_slot"] in ("MAPPER", "SCANNER") and econ_rev["selected"]["model"] != "gemini-4-carbon", econ_rev

# balanced: localized non-sensitive edit -> SCANNER, sensitive edit -> BUILDER
with open(prof_file, "w", encoding="utf-8") as f:
    f.write('profile = "balanced"\n')
bal_light = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Add formatting helper",
    mode="edit", role="AUTO",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert bal_light["role_slot"] == "SCANNER", bal_light
bal_sens = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Update auth token validation",
    mode="edit", role="AUTO",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert bal_sens["role_slot"] == "BUILDER" and bal_sens["selected"]["model"] == "gemini-4-neon", bal_sens

# critical: stays on BUILDER, honors explicit max_critics override
with open(prof_file, "w", encoding="utf-8") as f:
    f.write('profile = "critical"\nmax_critics = 2\n')
crit = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Add helper function",
    mode="edit", role="AUTO",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert crit["role_slot"] == "BUILDER" and crit["selected"]["model"] == "gemini-4-neon", crit
crit_t = core.load_ticket(sdir, crit["task_id"])
assert crit_t["effective_review_mode"] == "risk_gated" and crit_t["effective_max_critics"] == 2, crit_t

# 5. Quota reroute preserves profile, complexity, AND auto_light_routed + retry escalation
os.remove(prof_file)
q_plan = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Add small utility",
    mode="edit", role="AUTO", complexity="trivial", profile="balanced",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
q_ver = core.verify_locked_task(
    q_plan["task_id"], repo_path=repo, quota_exhausted=True, reset_in="1h",
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert q_ver["quota_snoozed"] is True
rr_t = core.load_ticket(sdir, q_ver["rerouted_plan"]["task_id"])
assert rr_t["complexity"] == "trivial" and rr_t["profile"] == "balanced", rr_t
assert rr_t["role"] == "SCANNER" and rr_t["auto_light_routed"] is True, rr_t
rr_t["outcome"] = "FAIL_CMD"
core.save_ticket(sdir, rr_t)
rr_replan = core._replan_args(rr_t)
assert "role" not in rr_replan, rr_replan
rr_retry = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal=rr_replan["goal"], mode=rr_replan["mode"], role="AUTO",
    complexity=rr_replan["complexity"], profile=rr_replan["profile"],
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    retry_of=rr_t["task_id"], state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert rr_retry["role_slot"] == "BUILDER", rr_retry

# 6. Profile isolation (nested git repo & non-git subdir), warning diagnostics, and global review_mode preservation
with open(prof_file, "w", encoding="utf-8") as f:
    f.write('profile = "economy"\n')
nested_git = os.path.join(repo, "nested_repo")
os.makedirs(os.path.join(nested_git, ".git"), exist_ok=True)
assert core.load_repo_profile(nested_git) == {}
deep_sub = os.path.join(repo, *([f"d{i}" for i in range(15)]))
os.makedirs(deep_sub, exist_ok=True)
assert core.load_repo_profile(deep_sub).get("profile") == "economy"
nongit_parent = os.path.join(s14_root, "nongit_parent")
nongit_child = os.path.join(nongit_parent, "child")
os.makedirs(os.path.join(nongit_parent, ".t3-dispatch"), exist_ok=True)
os.makedirs(nongit_child, exist_ok=True)
with open(os.path.join(nongit_parent, ".t3-dispatch", "profile.toml"), "w", encoding="utf-8") as f:
    f.write('profile = "economy"\n')
assert core.load_repo_profile(nongit_parent).get("profile") == "economy"
assert core.load_repo_profile(nongit_child) == {}

# Malformed/invalid keys surface profile_warnings without crashing
with open(prof_file, "w", encoding="utf-8") as f:
    f.write('profile = "invalid_tier"\nmax_critics = 99\n')
warn_plan = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Add helper", mode="edit", role="AUTO",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert len(warn_plan.get("profile_warnings") or []) == 2, warn_plan

# Global review_mode is respected on balanced/profile-less projects (no ticket override)
with open(prof_file, "w", encoding="utf-8") as f:
    f.write('profile = "balanced"\n')
core.set_global_role_policy({"review_mode": "on_demand"}, state_dir=sdir, runtime_dir=rdir)
bal_rm = core.plan_and_lock_task(
    caller_model="codex:gpt-6.3-astra",
    goal="Update formatting", mode="edit", role="AUTO",
    anchors=["app.py"], allow_globs=["app.py"], repo_path=repo,
    state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3s,
)
assert "effective_review_mode" not in core.load_ticket(sdir, bal_rm["task_id"])
os.remove(prof_file)

shutil.rmtree(s14_root, ignore_errors=True)
PYEOF
echo "  [PASS] Suite 14: Scout guard, complexity routing, and repo profiles verified!"
