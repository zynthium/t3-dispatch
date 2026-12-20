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

# 2. UTF-8 Chinese + regex backslash preservation in TOML loader & comment-preserving writers
p_path = os.path.join(sdir, "model-prompts.toml")
with open(p_path, "w", encoding="utf-8") as f:
    f.write('# 顶部自定义中文注释\n\n# 针对 Neon 的专属块注释\n[[prompts]]\nid = "neon-cn"\ntarget = "antigravity:gemini-4-neon"\nstatus = "active"\nedit_prompt = "保持中文注释与正则 \\bFIXME\\b 不损坏"\n')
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
