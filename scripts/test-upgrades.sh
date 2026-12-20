#!/usr/bin/env bash
# Regression test suite for P0 + P1 + P2 upgrades (Suite 13)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
unset XDG_CONFIG_HOME CODEX_HOME CLAUDE_CONFIG_DIR

echo "==> [1/2] Running baseline 12-suite test-suite.sh..."
bash "$SCRIPT_DIR/test-suite.sh"

echo ""
echo "==> [2/2] Running Suite 13: P0 + P1 + P2 Upgrade Verification..."
TMP_UP="$(mktemp -d "${TMPDIR:-/tmp}/t3-dispatch-suite13.XXXXXX")"
trap 'rm -rf "$TMP_UP"' EXIT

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
PYEOF

echo "  [PASS] Suite 13: All P0 + P1 + P2 upgrades verified!"
