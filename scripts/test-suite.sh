#!/usr/bin/env bash
# End-to-end deterministic regression & red-team test suite for t3-dispatch v3.2
# (Thin Skill + t3-dispatch-mcp + t3-dispatch ui + Quota Snooze + Orchestrator/Worker Anti-Uphill Gate)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS_SUITES=0
banner() { echo ""; echo "==> [T3-DISPATCH V3.2 TEST SUITE] $*"; }
pass()   { echo "  [PASS] $*"; }
die()    { echo "  [FAIL] $*" >&2; exit 1; }

# 0. Syntax verification across Bash, Python & embedded UI JavaScript
for sh_file in "$SCRIPT_DIR"/*.sh "$REPO_ROOT/bin/"*; do
  bash -n "$sh_file"
done
python3 -m py_compile "$REPO_ROOT/lib/"*.py

if command -v node >/dev/null 2>&1; then
  JS_TMP="$(mktemp "${TMPDIR:-/tmp}/ui-check.XXXXXX.js")"
  python3 - "$REPO_ROOT/lib/ui_index.html" "$JS_TMP" <<'PYEOF'
import re, sys
html = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"<script>([\s\S]*?)</script>", html)
assert m, "No <script> tag found"
open(sys.argv[2], "w", encoding="utf-8").write(m.group(1))
PYEOF
  node --check "$JS_TMP"
  rm -f "$JS_TMP"
  pass "Bash, Python & Web UI JavaScript syntax checks (node --check) all clean"
else
  pass "Bash & Python syntax checks clean"
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/t3-dispatch-v32-e2e.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

# ---------------------------------------------------------------------------
# Suite 1: Install, Legacy Migration, Physical Isolation & Doctor MCP Handshake
# ---------------------------------------------------------------------------
banner "Suite 1: Install, legacy migration, physical isolation & doctor MCP handshake"
H1="$TMP_ROOT/home1"
mkdir -p "$H1/.config/agent-dispatch/inbox" \
         "$H1/.agents/skills/agent-dispatch" \
         "$H1/.t3/userdata"

echo "# Legacy note" > "$H1/.config/agent-dispatch/inbox/2026-12-15-old.md"
cat <<'EOF' > "$H1/.t3/userdata/settings.json"
{
  "providerInstances": {
    "antigravity": { "driver": "antigravity", "enabled": true },
    "codex": { "driver": "codex", "enabled": true },
    "claudex": {
      "driver": "claudeAgent",
      "enabled": true,
      "environment": [
        { "name": "ANTHROPIC_BASE_URL", "value": "https://relay.example.com/v1", "sensitive": false },
        { "name": "ANTHROPIC_AUTH_TOKEN", "value": "", "valueRedacted": true, "sensitive": true }
      ],
      "config": {
        "customModels": [
          "deepseek-v4.1",
          { "id": "gpt-6.2-relay", "label": "GPT-6.2 Relay", "contextWindow": 272000, "efforts": ["medium", "high"] }
        ]
      }
    }
  },
  "providerModelPreferences": {
    "codex": { "hiddenModels": ["gpt-6.1-terra"] }
  },
  "mcpServers": {
    "t3-dispatch": { "command": "t3-dispatch-mcp" }
  }
}
EOF
SETTINGS_BEFORE_SHA="$(sha256sum "$H1/.t3/userdata/settings.json" | awk '{print $1}')"

HOME="$H1" T3_DISPATCH_HOME="$H1/.local/share/t3-dispatch" \
  T3_DISPATCH_STATE_DIR="$H1/.config/t3-dispatch" \
  T3_DISPATCH_BIN_DIR="$H1/.local/bin" \
  "$SCRIPT_DIR/install.sh" --orchestrator-providers gemini,codex >/dev/null

[[ -f "$H1/.config/t3-dispatch/inbox/2026-12-15-old.md" ]] || die "Legacy inbox note did not migrate"
[[ -x "$H1/.local/bin/t3-dispatch" && -x "$H1/.local/bin/t3-dispatch-mcp" ]] || die "CLI/MCP symlinks missing in ~/.local/bin"
[[ -L "$H1/.gemini/config/skills/t3-dispatch" && -L "$H1/.agents/skills/t3-dispatch" ]] || die "Expected gemini & codex skill symlinks"
[[ ! -e "$H1/.claude/skills/t3-dispatch" ]] || die "Claude should be physically isolated!"

skill_bytes="$(wc -c < "$H1/.local/share/t3-dispatch/SKILL.md" | tr -d ' ')"
[[ "$skill_bytes" -lt 3000 ]] || die "Expected ultra-thin SKILL.md (<3000 bytes), got $skill_bytes"

doc_out="$(HOME="$H1" T3_DISPATCH_HOME="$H1/.local/share/t3-dispatch" \
  T3_DISPATCH_STATE_DIR="$H1/.config/t3-dispatch" \
  T3_DISPATCH_BIN_DIR="$H1/.local/bin" \
  AGY_CLI_AUTO_COMPACT_OVERRIDE=300K \
  "$H1/.local/bin/t3-dispatch" doctor)"
echo "$doc_out" | grep -q "WARN=0 FAIL=0" || die "doctor failed: $doc_out"
echo "$doc_out" | grep -q "customModels=2 mcpRegistered=True" || die "doctor missed T3 customModels discovery: $doc_out"
pass "Install, thin SKILL.md (${skill_bytes}B), physical isolation & doctor MCP handshake verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 2: MCP stdio JSON-RPC 2.0 Lifecycle (Model Discovery, Personalization, Ticket Lock & Gate)
# ---------------------------------------------------------------------------
banner "Suite 2: MCP stdio server (NDJSON + Content-Length, personalized prompts & ticket-locked verify)"
REPO2="$TMP_ROOT/repo2"
mkdir -p "$REPO2/src/auth" "$REPO2/tests"
git -C "$REPO2" init -q
git -C "$REPO2" config user.email "t3@example.com"
git -C "$REPO2" config user.name "T3"
cat <<'EOF' > "$REPO2/src/auth/session.ts"
export function validSession(id: string): boolean { return id.length > 6; }
EOF
cat <<'EOF' > "$REPO2/tests/session.test.ts"
function testSession() {
  expect(validSession("1234567")).toBe(true);
  expect(validSession("no")).toBe(false);
}
EOF
git -C "$REPO2" add .
git -C "$REPO2" commit -q -m "init"

python3 - "$H1" "$REPO2" <<'PYEOF'
import json, os, subprocess, sys

h1, repo2 = sys.argv[1], sys.argv[2]
env = dict(os.environ)
env["HOME"] = h1
env["T3_DISPATCH_HOME"] = f"{h1}/.local/share/t3-dispatch"
env["T3_DISPATCH_STATE_DIR"] = f"{h1}/.config/t3-dispatch"
env["T3_SETTINGS_PATH"] = f"{h1}/.t3/userdata/settings.json"
env.pop("BASH_ENV", None)

mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"
proc = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)

def rpc_ndjson(req_id, method, params):
    line = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}) + "\n"
    proc.stdin.write(line.encode("utf-8"))
    proc.stdin.flush()
    resp_line = proc.stdout.readline().decode("utf-8")
    return json.loads(resp_line)

def rpc_content_length(req_id, method, params):
    raw = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}).encode("utf-8")
    proc.stdin.write(f"Content-Length: {len(raw)}\r\n\r\n".encode("ascii") + raw)
    proc.stdin.flush()
    hdr = proc.stdout.readline().decode("ascii")
    assert hdr.lower().startswith("content-length:"), f"Bad header: {hdr}"
    n = int(hdr.split(":")[1].strip())
    proc.stdout.readline()  # blank CRLF
    body = proc.stdout.read(n).decode("utf-8")
    return json.loads(body)

# 1. Initialize via NDJSON + list tools via Content-Length framing
init_r = rpc_ndjson(1, "initialize", {"protocolVersion": "2024-11-05"})
assert init_r["result"]["serverInfo"]["name"] == "t3-dispatch-mcp"
tools_r = rpc_content_length(2, "tools/list", {})
tool_names = [t["name"] for t in tools_r["result"]["tools"]]
assert tool_names == ["dispatch_plan", "dispatch_verify", "dispatch_customize"], tool_names

# 2. List registered T3 models -> verify claudex:deepseek-v4.1 discovered & T1 hydrogen disabled as orchestrator by default
cust_r = rpc_ndjson(3, "tools/call", {"name": "dispatch_customize", "arguments": {"action": "list_models"}})
cat_data = json.loads(cust_r["result"]["content"][0]["text"])
by_key = {m["key"]: m for m in cat_data["models"]}
assert "claudex:deepseek-v4.1" in by_key, f"Missing custom model in {list(by_key.keys())}"
assert by_key["codex:gpt-6.1-terra"]["hidden_in_t3"] is True
assert by_key["codex:gpt-6.1-terra"]["can_delegate"] is False
assert by_key["antigravity:gemini-4-hydrogen"]["can_orchestrate"] is False
assert by_key["antigravity:gemini-4-hydrogen"]["can_delegate"] is True
assert by_key["codex:gpt-6.3-astra"]["can_orchestrate"] is True

# 3. Customize instance-specific prompt on claudex:deepseek-v4.1 & reviewer prompt on antigravity:gemini-4-neon
set_r = rpc_ndjson(4, "tools/call", {
    "name": "dispatch_customize",
    "arguments": {
        "action": "set_prompt",
        "target": "claudex:deepseek-v4.1",
        "status": "trial",
        "ttl_days": 14,
        "edit_prompt": "CUSTOM_DEEPSEEK_AUTH_GUARDRAIL_MARKER: keep auth pure and add whitespace unit test.",
        "preferred_domains": ["ts-auth-custom"],
    }
})
assert json.loads(set_r["result"]["content"][0]["text"])["status"] == "saved"

rpc_ndjson(5, "tools/call", {
    "name": "dispatch_customize",
    "arguments": {
        "action": "set_prompt",
        "target": "antigravity:gemini-4-neon",
        "status": "active",
        "review_prompt": "CUSTOM_NEON_REVIEWER_MARKER: audit session whitespace bypasses.",
    }
})

# 4. Call dispatch_plan from T3 orchestrator codex:gpt-6.3-astra -> verify claudex:deepseek-v4.1 selected & personalized prompt injected!
plan_r = rpc_ndjson(6, "tools/call", {
    "name": "dispatch_plan",
    "arguments": {
        "caller_model": "codex:gpt-6.3-astra",
        "goal": "Reject whitespace-only session IDs",
        "mode": "edit",
        "domain": "ts-auth-custom",
        "preferred_model": "claudex:deepseek-v4.1",
        "anchors": ["src/auth/session.ts:1"],
        "allow_globs": ["src/auth/**", "tests/**"],
        "verify_cmds": ["grep -q trim src/auth/session.ts"],
        "parallel": True,
    }
})
plan_data = json.loads(plan_r["result"]["content"][0]["text"])
assert plan_data["delegation_blocked"] is False, plan_data
task_id = plan_data["task_id"]
assert plan_data["selected"]["key"] == "claudex:deepseek-v4.1"
assert "CUSTOM_DEEPSEEK_AUTH_GUARDRAIL_MARKER" in plan_data["delegate_task_args"]["prompt"]
assert plan_data["delegate_task_args"]["isolation"] == "worktree"

# 5. Simulate subagent cheating with @ts-ignore -> verify dispatch_verify blocks via locked ticket!
open(f"{repo2}/src/auth/session.ts", "w").write("// @ts-ignore\nexport function validSession(id: string): boolean { return id.trim().length > 6; }\n")
ver_bad = rpc_ndjson(7, "tools/call", {
    "name": "dispatch_verify",
    "arguments": {"task_id": task_id, "repo_path": repo2, "turns": 4}
})
bad_data = json.loads(ver_bad["result"]["content"][0]["text"])
assert bad_data["passed"] is False and bad_data["exit_code"] == 3, bad_data

# 6. Fix code cleanly -> verify dispatch_verify passes & emits cross-family alt_review_delegate_task_args
open(f"{repo2}/src/auth/session.ts", "w").write("export function validSession(id: string): boolean { return id.trim().length > 6; }\n")
open(f"{repo2}/tests/session.test.ts", "w").write(
    'function testSession() {\n  expect(validSession("1234567")).toBe(true);\n  expect(validSession("no")).toBe(false);\n  expect(validSession("        ")).toBe(false);\n}\n'
)
ver_ok = rpc_ndjson(8, "tools/call", {
    "name": "dispatch_verify",
    "arguments": {"task_id": task_id, "repo_path": repo2, "turns": 5}
})
ok_data = json.loads(ver_ok["result"]["content"][0]["text"])
assert ok_data["passed"] is True and ok_data["needs_alt_review"] is True, ok_data
assert ok_data["alt_reviewer"]["family"] != "deepseek", ok_data["alt_reviewer"]
assert "Stage-1 Deterministic Gate Certificate" in ok_data["alt_review_delegate_task_args"]["prompt"]

proc.stdin.close()
proc.wait(timeout=5)
PYEOF
pass "MCP stdio roundtrips (NDJSON + Content-Length), customModels discovery, personalized prompts & ticket-locked gate verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 3: Localhost Web Dashboard (`t3-dispatch ui`) & CLI `t3-dispatch models`
# ---------------------------------------------------------------------------
banner "Suite 3: Localhost Web UI (t3-dispatch ui) REST API, Role Checkboxes, Quota Snooze & CSRF security"
python3 - "$H1" <<'PYEOF'
import json, os, subprocess, sys, time, urllib.error, urllib.request

h1 = sys.argv[1]
env = dict(os.environ)
env["HOME"] = h1
env["T3_DISPATCH_HOME"] = f"{h1}/.local/share/t3-dispatch"
env["T3_DISPATCH_STATE_DIR"] = f"{h1}/.config/t3-dispatch"
env["T3_SETTINGS_PATH"] = f"{h1}/.t3/userdata/settings.json"
env.pop("BASH_ENV", None)

cli_bin = f"{h1}/.local/bin/t3-dispatch"

# Check `t3-dispatch models` CLI output first
models_cli = subprocess.check_output([cli_bin, "models"], env=env, text=True)
assert "claudex:deepseek-v4.1" in models_cli, models_cli
assert "[-/W]" in models_cli and "[O/W]" in models_cli, models_cli
assert "50.0% (1/2)" in models_cli, models_cli

# Start `t3-dispatch ui --port 0 --no-open --print-token`
ui_proc = subprocess.Popen(
    [cli_bin, "ui", "--port", "0", "--no-open", "--print-token"],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True
)
try:
    url, token = "", ""
    deadline = time.time() + 8
    while time.time() < deadline:
        ln = ui_proc.stdout.readline()
        if "listening at " in ln:
            url = ln.split("listening at ")[1].strip()
        if "CSRF token" in ln:
            token = ln.split(":", 1)[1].strip()
            break
    assert url and token, f"Failed starting UI: url={url} token={token}"

    # 1. GET / HTML dashboard
    html = urllib.request.urlopen(f"{url}/", timeout=5).read().decode("utf-8")
    assert token in html and "允许做主控" in html and "允许做子模型" in html

    # 2. GET /api/state
    st = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode("utf-8"))
    assert st["ok"] is True and st["data"]["telemetry_total_runs_7d"] == 2
    assert len(st["data"]["orchestrator_candidates"]) >= 3

    # 3. Unauthenticated POST without X-T3-Token must return 403 Forbidden!
    req_no_csrf = urllib.request.Request(
        f"{url}/api/role-policy",
        data=json.dumps({"target": "codex:gpt-6.3-astra", "can_orchestrate": False}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        urllib.request.urlopen(req_no_csrf, timeout=5)
        raise AssertionError("Expected 403 without CSRF token!")
    except urllib.error.HTTPError as herr:
        assert herr.code == 403, herr.code

    # 4. Authenticated POST /api/model-prompt exceeding 120 words must return 400!
    bloated = " ".join(["word"] * 125)
    req_bloat = urllib.request.Request(
        f"{url}/api/model-prompt",
        data=json.dumps({"target": "claudex:gpt-6.2-relay", "edit_prompt": bloated}).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-T3-Token": token},
        method="POST",
    )
    try:
        urllib.request.urlopen(req_bloat, timeout=5)
        raise AssertionError("Expected 400 on >120-word prompt!")
    except urllib.error.HTTPError as herr:
        assert herr.code == 400, herr.code

    # 5. Authenticated POST /api/subscription + POST /api/quota-snooze + POST /api/role-policy
    def ui_post(ep, payload):
        req = urllib.request.Request(
            f"{url}{ep}",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json", "X-T3-Token": token},
            method="POST",
        )
        return json.loads(urllib.request.urlopen(req, timeout=5).read().decode("utf-8"))

    sub_res = ui_post("/api/subscription", {"instance_id": "claudex", "subscription_tier": "premium"})
    assert sub_res["ok"] is True and sub_res["subscription_tier"] == "premium"

    sn_res = ui_post("/api/quota-snooze", {"scope": "antigravity:gemini-4-carbon", "reset_in": "5h", "reason": "UI test"})
    assert sn_res["ok"] is True and sn_res["snooze"]["scope"] == "antigravity:gemini-4-carbon"

    unsn_res = ui_post("/api/quota-snooze", {"scope": "antigravity:gemini-4-carbon", "clear": True})
    assert unsn_res["ok"] is True and unsn_res["active_snoozes"] == 0

    # Test UI Dual-Checkbox: enable claudex:deepseek-v4.1 as orchestrator -> ~/.claude/skills/t3-dispatch auto-mounts!
    claude_link = os.path.join(h1, ".claude", "skills", "t3-dispatch")
    assert not os.path.exists(claude_link)
    rp_on = ui_post("/api/role-policy", {"target": "claudex:deepseek-v4.1", "can_orchestrate": True, "capability_tier": 2})
    assert rp_on["ok"] is True and os.path.islink(claude_link), rp_on

    # Reset claudex:deepseek-v4.1 back to default -> ~/.claude/skills/t3-dispatch auto-unlinks!
    rp_rst = ui_post("/api/role-policy", {"target": "claudex:deepseek-v4.1", "reset_default": True})
    assert rp_rst["ok"] is True and not os.path.exists(claude_link), rp_rst

    # 6. Valid authenticated POST /api/model-prompt
    res_ok = ui_post("/api/model-prompt", {
        "target": "claudex:gpt-6.2-relay",
        "status": "trial",
        "ttl_days": 14,
        "edit_prompt": "Emit SQL rollback statements alongside every schema migration.",
        "preferred_domains": ["sql-migration"],
    })
    assert res_ok["ok"] is True
finally:
    ui_proc.terminate()
    ui_proc.wait(timeout=5)
PYEOF

SETTINGS_AFTER_SHA="$(sha256sum "$H1/.t3/userdata/settings.json" | awk '{print $1}')"
[[ "$SETTINGS_BEFORE_SHA" == "$SETTINGS_AFTER_SHA" ]] || die "~/.t3/userdata/settings.json was mutated!"
pass "t3-dispatch ui API (role checkboxes + dynamic SKILL.md symlink sync, quota-snooze, prompts) & CSRF 403 verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 4: Lazy Piggybacked Daily Pulse & Orphan Git Worktree Doctor Detection
# ---------------------------------------------------------------------------
banner "Suite 4: Lazy piggybacked daily pulse & leaked T3 git worktree detection"
git -C "$REPO2" add .
git -C "$REPO2" commit -q -m "commit suite 2 changes"
echo "[URGENT] Relay discount ending tonight" > "$H1/.config/t3-dispatch/inbox/2026-12-16-urgent.md"
sed -i '/catalog_url/d' "$H1/.config/t3-dispatch/channels.toml"
echo "// comment" >> "$REPO2/src/auth/session.ts"

pulse_run="$("$H1/.local/bin/t3-dispatch" verify --repo "$REPO2" --state-dir "$H1/.config/t3-dispatch" \
  --allow "src/auth/**,tests/**" --force-daily-pulse --model "gpt-6.3-astra")"
echo "$pulse_run" | grep -q "\[T3-DISPATCH DAILY PULSE ALERT\]" || die "Lazy daily pulse failed to fire: $pulse_run"

WT_ORPHAN="$TMP_ROOT/orphan_wt"
git -C "$REPO2" worktree add -q -b orphan-branch "$WT_ORPHAN"
rm -rf "$WT_ORPHAN"
wt_doc="$(HOME="$H1" T3_DISPATCH_HOME="$H1/.local/share/t3-dispatch" \
  T3_DISPATCH_STATE_DIR="$H1/.config/t3-dispatch" \
  "$H1/.local/bin/t3-dispatch" doctor --repo "$REPO2")"
echo "$wt_doc" | grep -q "stale/prunable git worktree" || die "Doctor missed orphan git worktree!"
git -C "$REPO2" worktree prune
pass "Lazy daily pulse & orphan T3 worktree detection verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 5: Quota Snooze Decoupling (0% Win-Rate Penalty), Minimal Headroom Conservation & Auto-Recovery
# ---------------------------------------------------------------------------
banner "Suite 5: Quota Snooze decoupling (0% win-rate pollution), subscription headroom & time-travel auto-recovery"
python3 - "$H1" "$REPO2" <<'PYEOF'
import json, os, subprocess, sys

h1, repo2 = sys.argv[1], sys.argv[2]
base_env = dict(os.environ)
base_env["HOME"] = h1
base_env["T3_DISPATCH_HOME"] = f"{h1}/.local/share/t3-dispatch"
base_env["T3_DISPATCH_STATE_DIR"] = f"{h1}/.config/t3-dispatch"
base_env["T3_SETTINGS_PATH"] = f"{h1}/.t3/userdata/settings.json"
base_env.pop("BASH_ENV", None)

cli_bin = f"{h1}/.local/bin/t3-dispatch"
mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"

def call_mcp(env_override, calls):
    env = dict(base_env)
    env.update(env_override)
    p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    outputs = []
    for idx, (tool_name, args) in enumerate(calls, start=1):
        req = {"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": {"name": tool_name, "arguments": args}}
        p.stdin.write((json.dumps(req) + "\n").encode("utf-8"))
        p.stdin.flush()
        resp = json.loads(p.stdout.readline().decode("utf-8"))
        outputs.append(json.loads(resp["result"]["content"][0]["text"]))
    p.stdin.close()
    p.wait(timeout=5)
    return outputs

now_t0 = "2026-12-17T00:00:00Z"

# 1. Baseline check: gpt-6.3-astra currently has 100.0% win rate (1/1 from Suite 4)
cat0, = call_mcp({"T3_DISPATCH_NOW_ISO": now_t0}, [("dispatch_customize", {"action": "list_models"})])
astra0 = next(m for m in cat0["models"] if m["key"] == "codex:gpt-6.3-astra")
assert astra0["win_rate_7d_pct"] == 100.0 and astra0["runs_7d"] == 1, astra0

# 2. Plan a BUILDER task on codex:gpt-6.3-astra at T0, then report quota_exhausted=True (5h snooze)!
plan_res, = call_mcp({"T3_DISPATCH_NOW_ISO": now_t0}, [(
    "dispatch_plan",
    {
        "caller_model": "antigravity:gemini-4-carbon",
        "goal": "Implement token bucket limiter",
        "mode": "edit",
        "role": "BUILDER",
        "domain": "backend-rate-limit",
        "preferred_model": "codex:gpt-6.3-astra",
        "allow_globs": ["src/**"],
    }
)])
assert plan_res["selected"]["key"] == "codex:gpt-6.3-astra"
tid = plan_res["task_id"]

q_ver, = call_mcp({"T3_DISPATCH_NOW_ISO": now_t0}, [(
    "dispatch_verify",
    {
        "task_id": tid,
        "quota_exhausted": True,
        "reset_in": "5h",
        "snooze_scope": "instance",
        "quota_reason": "Codex 5h subscription window hit 100%",
    }
)])
assert q_ver["quota_exhausted"] is True and q_ver["win_rate_penalized"] is False, q_ver
assert q_ver["snooze"]["scope"] == "codex" and q_ver["snooze"]["reset_at"] == "2026-12-17T05:00:00Z", q_ver
rerouted_target = q_ver["rerouted_plan"]["selected"]["instance_id"]
assert rerouted_target != "codex", f"Expected reroute away from snoozed codex, got {q_ver['rerouted_plan']['selected']}"

# 3. Verify ZERO pollution of outcomes.jsonl win-rate in BOTH MCP catalog AND collect-diff.sh --weekly!
cat1, = call_mcp({"T3_DISPATCH_NOW_ISO": "2026-12-17T01:00:00Z"}, [("dispatch_customize", {"action": "list_models"})])
astra1 = next(m for m in cat1["models"] if m["key"] == "codex:gpt-6.3-astra")
assert astra1["quota_snoozed"] is True
assert astra1["win_rate_7d_pct"] == 100.0 and astra1["runs_7d"] == 1 and astra1["quota_events_7d"] == 1, astra1

weekly_out = subprocess.check_output([cli_bin, "weekly", "--state-dir", f"{h1}/.config/t3-dispatch"], env=base_env, text=True)
assert "gpt-6.3-astra" in weekly_out and "| 1 | 100% |" in weekly_out and "quota_rerouted=1 (0% win-rate penalty)" in weekly_out, f"Weekly digest win-rate polluted:\n{weekly_out}"

# 4. Time-travel +6 hours (past 05:00:00Z reset_at) -> verify Quota Snooze auto-recovers without manual intervention!
now_t6 = "2026-12-17T06:00:00Z"
cat6, plan6 = call_mcp({"T3_DISPATCH_NOW_ISO": now_t6}, [
    ("dispatch_customize", {"action": "list_models"}),
    ("dispatch_plan", {"caller_model": "antigravity:gemini-4-carbon", "goal": "Build parser module", "mode": "edit", "role": "BUILDER"}),
])
assert len(cat6["active_snoozes"]) == 0, f"Expected expired snooze auto-pruned, got {cat6['active_snoozes']}"
assert plan6["selected"]["key"] == "codex:gpt-6.3-astra", f"Expected codex:gpt-6.3-astra restored after reset_at, got {plan6['selected']}"

# 5. Subscription Headroom Tier conservation: setting codex -> 'minimal' & antigravity -> 'premium'
subprocess.check_call([cli_bin, "sub", "codex", "minimal"], env=base_env, stdout=subprocess.DEVNULL)
subprocess.check_call([cli_bin, "sub", "antigravity", "premium"], env=base_env, stdout=subprocess.DEVNULL)
plan_conserve, = call_mcp({"T3_DISPATCH_NOW_ISO": now_t6}, [(
    "dispatch_plan",
    {"caller_model": "antigravity:gemini-4-carbon", "goal": "Routine CRUD endpoint wiring", "mode": "edit", "role": "BUILDER"},
)])
assert plan_conserve["selected"]["instance_id"] != "codex", (
    f"Expected minimal codex conserved in favor of premium peer, got {plan_conserve['selected']}"
)
subprocess.check_call([cli_bin, "sub", "codex", "standard"], env=base_env, stdout=subprocess.DEVNULL)

# 6. Verify CLI snooze & unsnooze subcommands
sn_cli = subprocess.check_output([cli_bin, "snooze", "antigravity:gemini-4-carbon", "2h", "Carbon cap"], env=base_env, text=True)
assert "Snoozed 'antigravity:gemini-4-carbon'" in sn_cli
unsn_cli = subprocess.check_output([cli_bin, "unsnooze", "all"], env=base_env, text=True)
assert "active_snoozes=0" in unsn_cli
PYEOF
pass "Quota Snooze 0% win-rate penalty, instant reroute, time-travel auto-recovery & minimal tier conservation verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 6: Weak-Orchestrator Block, Anti-Uphill Edit Lock, T2->T3 Read-Only Exception & Worker Exclusion
# ---------------------------------------------------------------------------
banner "Suite 6: Weak-orchestrator hard stop, anti-uphill write guardrail, T2->T3 read-only exception & worker uncheck"
python3 - "$H1" <<'PYEOF'
import json, os, subprocess, sys

h1 = sys.argv[1]
env = dict(os.environ)
env["HOME"] = h1
env["T3_DISPATCH_HOME"] = f"{h1}/.local/share/t3-dispatch"
env["T3_DISPATCH_STATE_DIR"] = f"{h1}/.config/t3-dispatch"
env["T3_SETTINGS_PATH"] = f"{h1}/.t3/userdata/settings.json"
env.pop("BASH_ENV", None)

cli_bin = f"{h1}/.local/bin/t3-dispatch"
mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"

def mcp_calls(calls):
    p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    outs = []
    for idx, (tname, targs) in enumerate(calls, start=1):
        p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": {"name": tname, "arguments": targs}}) + "\n").encode("utf-8"))
        p.stdin.flush()
        resp = json.loads(p.stdout.readline().decode("utf-8"))
        outs.append(json.loads(resp["result"]["content"][0]["text"]))
    p.stdin.close()
    p.wait(timeout=5)
    return outs

# 1. Weak T1 model (antigravity:gemini-4-hydrogen) attempting dispatch_plan -> HARD BLOCKED!
# 2. Missing/unknown caller_model -> HARD BLOCKED!
# 3. T2 workhorse (codex:gpt-6.1-sol) running edit BUILDER -> auto-filters out T3 models (gpt-6.3-astra, gemini-4-carbon)!
# 4. T2 workhorse explicitly requesting T3 worker on mode='edit' -> HARD BLOCKED (UPHILL_ORCHESTRATION_FORBIDDEN)!
# 5. T2 workhorse requesting mode='read_only' DEEP_RCA consultation -> ALLOWED to consult T3 gemini-4-carbon!
r_weak, r_unknown, r_t2_edit, r_t2_uphill_err, r_t2_rca = mcp_calls([
    ("dispatch_plan", {
        "caller_model": "antigravity:gemini-4-hydrogen",
        "goal": "Refactor payment state machine across 6 files",
        "mode": "edit",
        "parallel": True,
    }),
    ("dispatch_plan", {
        "caller_model": "",
        "goal": "Some task without caller_model",
    }),
    ("dispatch_plan", {
        "caller_model": "codex:gpt-6.1-sol",
        "goal": "Implement pagination helper",
        "mode": "edit",
        "role": "BUILDER",
    }),
    ("dispatch_plan", {
        "caller_model": "codex:gpt-6.1-sol",
        "goal": "Rewrite compiler backend",
        "mode": "edit",
        "preferred_model": "codex:gpt-6.3-astra",
    }),
    ("dispatch_plan", {
        "caller_model": "codex:gpt-6.1-sol",
        "goal": "Deep root cause audit on distributed lock race condition",
        "mode": "read_only",
        "role": "DEEP_RCA",
    }),
])

assert r_weak["delegation_blocked"] is True and r_weak["block_reason"] == "CALLER_NOT_ORCHESTRATOR", r_weak
assert len(r_weak["recommended_orchestrators"]) >= 2, r_weak

assert r_unknown["delegation_blocked"] is True and r_unknown["block_reason"] == "UNKNOWN_OR_MISSING_CALLER_MODEL", r_unknown

assert r_t2_edit["delegation_blocked"] is False, r_t2_edit
assert r_t2_edit["selected"]["capability_tier"] <= 2, f"T2 caller leaked uphill to T3 worker: {r_t2_edit['selected']}"
assert "codex:gpt-6.3-astra" in r_t2_edit["selected"]["skipped_uphill_models"], r_t2_edit["selected"]

assert r_t2_uphill_err["delegation_blocked"] is True and r_t2_uphill_err["block_reason"] == "UPHILL_ORCHESTRATION_FORBIDDEN", r_t2_uphill_err

assert r_t2_rca["delegation_blocked"] is False and r_t2_rca["selected"]["capability_tier"] == 3, (
    f"Expected T2->T3 read-only DEEP_RCA exception to pick T3 flagship, got {r_t2_rca}"
)

# 6. CLI `t3-dispatch role --worker off` on codex:gpt-6.3-astra -> excludes it from worker selection even for T3 caller!
subprocess.check_call([cli_bin, "role", "codex:gpt-6.3-astra", "--worker", "off"], env=env, stdout=subprocess.DEVNULL)
r_uncheck, = mcp_calls([(
    "dispatch_plan",
    {"caller_model": "antigravity:gemini-4-carbon", "goal": "Build auth middleware", "mode": "edit", "role": "BUILDER"},
)])
assert r_uncheck["delegation_blocked"] is False and r_uncheck["selected"]["key"] != "codex:gpt-6.3-astra", r_uncheck
subprocess.check_call([cli_bin, "role", "codex:gpt-6.3-astra", "--reset"], env=env, stdout=subprocess.DEVNULL)
PYEOF

SETTINGS_FINAL_SHA="$(sha256sum "$H1/.t3/userdata/settings.json" | awk '{print $1}')"
[[ "$SETTINGS_BEFORE_SHA" == "$SETTINGS_FINAL_SHA" ]] || die "~/.t3/userdata/settings.json was mutated in Suite 6!"
pass "Weak-orchestrator hard stop, anti-uphill write guardrail, T2->T3 read-only RCA exception & worker exclusion verified"
PASS_SUITES=$((PASS_SUITES + 1))

echo ""
echo "ALL $PASS_SUITES/6 COMPREHENSIVE V3.2 E2E SUITES PASSED."
