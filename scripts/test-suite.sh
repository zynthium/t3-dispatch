#!/usr/bin/env bash
# End-to-end deterministic regression & red-team test suite for t3-dispatch v3.2
# (Thin Skill + t3-dispatch-mcp + t3-dispatch ui + Quota Snooze + Orchestrator/Worker Anti-Uphill Gate)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Hermetic: never let dispatch_plan self-sync against the live T3 session this suite may run inside.
export T3_DISPATCH_NO_SELF_SYNC=1
unset XDG_CONFIG_HOME XDG_DATA_HOME CODEX_HOME CLAUDE_CONFIG_DIR T3_DISPATCH_HOME T3_DISPATCH_STATE_DIR T3_DISPATCH_BIN_DIR T3_SETTINGS_PATH

PASS_SUITES=0
banner() { echo ""; echo "==> [T3-DISPATCH V3.2 TEST SUITE] $*"; }
pass()   { echo "  [PASS] $*"; }
die()    { echo "  [FAIL] $*" >&2; exit 1; }

# 0. Syntax verification across Bash, Python & embedded UI JavaScript
for sh_file in "$SCRIPT_DIR"/*.sh "$REPO_ROOT/bin/"*; do
  bash -n "$sh_file"
done
python3 -m py_compile "$REPO_ROOT/lib/"*.py
python3 - "$REPO_ROOT" <<'PYEOF'
import ast, json, pathlib, sys
r=pathlib.Path(sys.argv[1]); t=ast.parse((r/'lib/mcp_server.py').read_text())
for n in t.body:
    if isinstance(n, ast.Assign) and any(isinstance(x, ast.Name) and x.id=='TOOLS_MANIFEST' for x in n.targets):
        manifest=json.dumps(ast.literal_eval(n.value), ensure_ascii=False, separators=(',', ':')).encode(); break
assert len(manifest) < 4800 and not any(c in manifest.decode() for c in '<>&'), len(manifest)
assert (r/'skills/t3-dispatch/SKILL.md').stat().st_size < 2900
PYEOF

if command -v node >/dev/null 2>&1; then
  for js_file in "$REPO_ROOT/lib/ui"/*.js "$REPO_ROOT/lib/ui/views"/*.js; do
    [[ -f "$js_file" ]] || die "Missing UI ES module: $js_file"
    node --input-type=module --check < "$js_file"
  done
  if grep -rnE "on(click|change|input)=" "$REPO_ROOT/lib/ui/"; then
    die "Found inline event handler attribute under lib/ui/"
  fi
  pass "Bash, Python & Web UI ES Module syntax checks (node --input-type=module --check) all clean"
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
      "displayName": "Claude Relay",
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
grep -q "<!-- T3_DISPATCH_START -->" "$H1/.gemini/GEMINI.md" || die "Missing managed rule block in GEMINI.md"
grep -q "<!-- T3_DISPATCH_START -->" "$H1/.codex/AGENTS.md" || die "Missing managed rule block in codex AGENTS.md"
[[ ! -e "$H1/.claude/CLAUDE.md" && ! -e "$H1/.config/opencode/AGENTS.md" ]] || die "Isolated providers must not get rule files"

skill_bytes="$(wc -c < "$H1/.local/share/t3-dispatch/SKILL.md" | tr -d ' ')"
[[ "$skill_bytes" -lt 3000 ]] || die "Expected ultra-thin SKILL.md (<3000 bytes), got $skill_bytes"
grep -Fq "$H1/.local/share/t3-dispatch/scripts/verify-diff.sh" "$H1/.local/share/t3-dispatch/SKILL.md" \
  || die "compiled SKILL.md does not contain final runtime path"
if grep -Fq '.t3-dispatch-stage.' "$H1/.local/share/t3-dispatch/SKILL.md"; then die "compiled SKILL.md leaked staging path"; fi

doc_out="$(HOME="$H1" T3_DISPATCH_HOME="$H1/.local/share/t3-dispatch" \
  T3_DISPATCH_STATE_DIR="$H1/.config/t3-dispatch" \
  T3_DISPATCH_BIN_DIR="$H1/.local/bin" \
  AGY_CLI_AUTO_COMPACT_OVERRIDE=300K \
  "$H1/.local/bin/t3-dispatch" doctor)"
echo "$doc_out" | grep -q "WARN=0 FAIL=0" || die "doctor failed: $doc_out"
echo "$doc_out" | grep -q "customModels=2" || die "doctor missed T3 customModels discovery: $doc_out"
echo "$doc_out" | grep -q "mcpRegistered=True via settings.json" || die "doctor missed legacy settings.json MCP registration: $doc_out"
pass "Install, thin SKILL.md (${skill_bytes}B), physical isolation & doctor MCP handshake verified"
PASS_SUITES=$((PASS_SUITES + 1))

# Failed staged compilation must preserve the installed runtime and provider links.
HF="$TMP_ROOT/home-install-fail"
RF="$HF/custom/runtime"
mkdir -p "$HF/.config/t3-dispatch" "$RF"
echo "previous runtime" > "$RF/marker"
mkdir -p "$HF/.gemini/config/skills"
ln -s "$RF" "$HF/.gemini/config/skills/t3-dispatch"
printf '[[models]]\nid = "broken"\n' > "$HF/.config/t3-dispatch/routing.toml"
if HOME="$HF" T3_DISPATCH_HOME="$RF" T3_DISPATCH_STATE_DIR="$HF/.config/t3-dispatch" \
  T3_DISPATCH_BIN_DIR="$HF/.local/bin" "$SCRIPT_DIR/install.sh" --orchestrator-providers gemini >/dev/null 2>&1; then
  die "install should fail when existing configuration cannot compile"
fi
[[ "$(cat "$RF/marker")" == "previous runtime" && "$(readlink "$HF/.gemini/config/skills/t3-dispatch")" == "$RF" ]] || die "compile failure damaged runtime or provider symlink"
[[ -z "$(find "$HF/custom" -maxdepth 1 \( -name '.t3-dispatch-stage.*' -o -name '*.prev-*' \) -print -quit)" ]] || die "compile failure leaked staging/prev directories"
pass "staged install compile failure preserved runtime and links without leftovers"
PASS_SUITES=$((PASS_SUITES + 1))

python3 - "$REPO_ROOT/lib" "$H1" <<'PYEOF'
import os, sys
sys.path.insert(0, sys.argv[1])
import t3_dispatch_core as core

home = sys.argv[2]
os.environ["HOME"] = home
state = f"{home}/.config/t3-dispatch"
current = f"{home}/.local/share/t3-dispatch"
replacement = f"{home}/replacement-runtime"
os.makedirs(replacement, exist_ok=True)
os.environ["T3_SETTINGS_PATH"] = f"{home}/.t3/userdata/settings.json"
link = f"{home}/.gemini/config/skills/t3-dispatch"
os.unlink(link)
os.symlink(current, link)
protected = f"{home}/.agents/skills/t3-dispatch"
if os.path.islink(protected): os.unlink(protected)
elif os.path.isdir(protected):
    import shutil
    shutil.rmtree(protected)
os.makedirs(protected, exist_ok=True)
real_replace = os.replace
seen = []
real_catalog = core.build_registered_models_catalog
core.build_registered_models_catalog = lambda **kwargs: {
    "models": [
        {"enabled": True, "can_orchestrate": True, "t3_provider": "antigravity"},
        {"enabled": True, "can_orchestrate": True, "t3_provider": "codex"},
    ]
}
def checked_replace(src, dst):
    if dst == link:
        assert os.path.islink(dst), "old provider link disappeared before atomic replace"
        seen.append(True)
    return real_replace(src, dst)
os.replace = checked_replace
try:
    core.sync_provider_skill_symlinks(state_dir=state, runtime_dir=replacement,
        t3_settings_path=f"{home}/.t3/userdata/settings.json")
finally:
    os.replace = real_replace
    core.build_registered_models_catalog = real_catalog
assert seen and os.path.realpath(link) == replacement, (seen, os.readlink(link))
assert os.path.isdir(protected) and not os.path.islink(protected), "non-symlink provider directory was replaced"
assert not [name for name in os.listdir(os.path.dirname(link)) if name.startswith(".t3-dispatch.tmp-")]
assert not [name for name in os.listdir(os.path.dirname(protected)) if name.startswith(".t3-dispatch.tmp-")]
PYEOF
pass "provider symlink retarget is atomic, leaves no temporary link, and protects directories"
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

# 1. Initialize via NDJSON + list tools via Content-Length framing (+ <=2000-token schema budget & zero Go HTML-escape bloat)
init_r = rpc_ndjson(1, "initialize", {"protocolVersion": "2024-11-05"})
assert init_r["result"]["serverInfo"]["name"] == "t3-dispatch-mcp"
tools_r = rpc_content_length(2, "tools/list", {})
tools_list = tools_r["result"]["tools"]
tool_names = [t["name"] for t in tools_list]
assert tool_names == ["dispatch_plan", "dispatch_verify", "dispatch_customize"], tool_names
go_marshaled = []
for t in tools_list:
    s = json.dumps({"name": t["name"], "description": t["description"], "parameters": t["inputSchema"]},
                   ensure_ascii=False, separators=(",", ":"), sort_keys=True)
    for ch in ("&", "<", ">"):
        assert ch not in s, f"Avoid '{ch}' in {t['name']} schema (expands to \\u00xx in Go hosts): {s}"
    go_marshaled.append(s)
total_schema_bytes = sum(len(s.encode("utf-8")) for s in go_marshaled)
assert total_schema_bytes <= 5200, f"MCP 3-tool schema exceeded compact budget: {total_schema_bytes}B"

# 1b. Verify dispatch_customize action='help' introspection & compact single-line RPC payload serialization
help_all = rpc_ndjson(201, "tools/call", {"name": "dispatch_customize", "arguments": {"action": "help"}})
help_txt = help_all["result"]["content"][0]["text"]
assert "\n  " not in help_txt, f"Expected compact JSON tool output without indent=2 bloat: {help_txt[:120]}"
assert "set_prompt" in json.loads(help_txt)["actions"]
help_one = json.loads(rpc_ndjson(202, "tools/call", {
    "name": "dispatch_customize", "arguments": {"action": "help", "target": "set_prompt"}
})["result"]["content"][0]["text"])
assert help_one["action"] == "set_prompt" and "edit_prompt?" in help_one["schema"]["params"], help_one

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

# 3. Customize instance-specific prompt via new `params` bag AND legacy flat top-level keys (dual-compat)
set_r = rpc_ndjson(4, "tools/call", {
    "name": "dispatch_customize",
    "arguments": {
        "action": "set_prompt",
        "target": "claudex:deepseek-v4.1",
        "params": {
            "status": "trial",
            "ttl_days": 14,
            "edit_prompt": "CUSTOM_DEEPSEEK_AUTH_GUARDRAIL_MARKER: keep auth pure and add whitespace unit test.",
            "preferred_domains": ["ts-auth-custom"],
        },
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
dta = plan_data["delegate_task_args"]
# Must match the T3 Code delegate_task schema verbatim (no `prompt`, no `target.provider`).
T3_DELEGATE_KEYS = {"task", "title", "role", "mode", "clientRequestId", "target", "isolation"}
T3_TARGET_KEYS = {"providerInstanceId", "model", "options"}
assert set(dta) <= T3_DELEGATE_KEYS and "task" in dta, sorted(dta)
assert set(dta["target"]) <= T3_TARGET_KEYS, sorted(dta["target"])
assert dta["role"] == "implementation" and dta["mode"] == "async" and dta["clientRequestId"] == task_id, dta
assert "CUSTOM_DEEPSEEK_AUTH_GUARDRAIL_MARKER" in dta["task"]
assert dta["isolation"] == "worktree"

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
rev_args = ok_data["alt_review_delegate_task_args"]
assert set(rev_args) <= T3_DELEGATE_KEYS and set(rev_args["target"]) <= T3_TARGET_KEYS, rev_args
assert rev_args["role"] == "review", rev_args
# Token economy: reviewer gets a pointer to the on-disk bundle, not the diff echoed through the orchestrator.
bpath = ok_data["review_bundle_path"]
assert bpath.startswith(os.path.realpath(repo2) + "/.git/t3-dispatch/") or bpath.startswith(repo2 + "/.git/t3-dispatch/"), bpath
assert bpath in rev_args["task"] and len(rev_args["task"]) < 1000, rev_args["task"]
assert "Stage-1 Deterministic Gate Certificate" in open(bpath).read()
assert ok_data["review_bundle_bytes"] > len(rev_args["task"]), ok_data["review_bundle_bytes"]
assert plan_data["capabilities_stale"] is True, plan_data.get("capabilities_stale")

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

    # 1. GET / HTML dashboard & /assets/* ES modules + traversal protection
    html = urllib.request.urlopen(f"{url}/", timeout=5).read().decode("utf-8")
    assert token in html and "/assets/styles.css" in html and "/assets/app.js" in html
    assert "q-show-disabled" in html and "q-show-unrouted" in html
    for needle in (
        "<header>",
        '<meta name="color-scheme" content="light dark">',
        'id="theme-toggle"',
        'data-action="toggle-theme"',
        "<main>",
        "<search",
        'closedby="any"',
        "<details",
        "panel-models",
        "panel-providers",
        "panel-ops",
        "subpanel-tickets",
        "subpanel-catalog",
        "subpanel-rules-audit",
        "guardrails-details",
        "channels-details",
        "role-queues",
        "reviewer-queues",
        "model-dialog",
        "md-tab-quirks",
        "md-pane-quirks",
        "md-effective-summary",
        "pm-def-eff",
        "pm-ban-eff-group",
        "tbody-quirks",
        "dnd-live",
    ):
        assert needle in html, f"Missing expected UI token in index.html: {needle}"

    assets_text = {}
    expected_assets = (
        ("styles.css", "text/css"),
        ("api.js", "javascript"),
        ("dnd.js", "javascript"),
        ("app.js", "javascript"),
        ("views/models.js", "javascript"),
        ("views/providers.js", "javascript"),
        ("views/ops.js", "javascript"),
        ("views/modals.js", "javascript"),
    )
    for rel_asset, expected_ct in expected_assets:
        with urllib.request.urlopen(f"{url}/assets/{rel_asset}", timeout=5) as resp:
            assert resp.status == 200, (rel_asset, resp.status)
            ct = resp.headers.get("Content-Type", "")
            cc = resp.headers.get("Cache-Control", "")
            assert expected_ct in ct, (rel_asset, ct)
            assert "no-store" in cc, (rel_asset, cc)
            assets_text[rel_asset] = resp.read().decode("utf-8")

    # Traversal and non-whitelisted files under /assets/* must return 404
    for bad_path in (
        "/assets/../web_ui.py",
        "/assets/%2e%2e/web_ui.py",
        "/assets/index.html",
        "/assets/does-not-exist.js",
    ):
        try:
            urllib.request.urlopen(f"{url}{bad_path}", timeout=5)
            raise AssertionError(f"Expected 404 for {bad_path}!")
        except urllib.error.HTTPError as herr:
            assert herr.code == 404, (bad_path, herr.code)

    all_js = "\n".join(v for k, v in assets_text.items() if k.endswith(".js"))
    css_text = assets_text["styles.css"]
    for needle in (
        "instDisplayName",
        "formatScopeDisplay",
        "UI_PREFS",
        "允许做主控",
        "允许做子模型",
        "/api/role-priorities",
        "/api/reviewer-priorities",
        "/api/instance-priorities",
        "/api/model-provider-priorities",
        "/api/quirk",
        "自定账号",
        "setPointerCapture",
        "moveBefore",
        "closedBy",
        "toggleColorScheme",
        "color-scheme",
    ):
        assert needle in all_js, f"Missing expected JS token across /assets/*.js: {needle}"
    for needle in (
        "prefers-reduced-motion",
        "overscroll-behavior: contain",
        "align-items: stretch",
        "::details-content",
        "light-dark(",
        'meta[name="color-scheme"][content="dark"]',
        'meta[name="color-scheme"][content="light"]',
    ):
        assert needle in css_text, f"Missing expected CSS token in /assets/styles.css: {needle}"

    # 2. GET /api/state
    st = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode("utf-8"))
    assert st["ok"] is True and st["data"]["telemetry_total_runs_7d"] == 2
    assert len(st["data"]["orchestrator_candidates"]) >= 3
    inst_map = {i["instance_id"]: i for i in st["data"]["instances"]}
    assert inst_map["claudex"]["display_name"] == "Claude Relay", inst_map["claudex"]
    assert inst_map["codex"]["display_name"] == "codex", inst_map["codex"]
    mod_map = {m["key"]: m for m in st["data"]["models"]}
    assert mod_map["claudex:deepseek-v4.1"]["instance_display_name"] == "Claude Relay", mod_map["claudex:deepseek-v4.1"]
    astra_prof = mod_map["codex:gpt-6.3-astra"]["personalization"]
    for prov_key in ("base_domain_strengths", "base_banned_efforts", "matched_prompts", "matched_quirks"):
        assert prov_key in astra_prof, (prov_key, astra_prof)
    assert "ts-frontend" in astra_prof["base_domain_strengths"], astra_prof["base_domain_strengths"]
    assert any(q["id"] == "gpt6-anchor-discipline" for q in astra_prof["matched_quirks"]), astra_prof["matched_quirks"]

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

    # CSRF check on POST /api/instance-priority without token -> 403
    req_prio_unauth = urllib.request.Request(
        f"{url}/api/instance-priority",
        data=json.dumps({"instance_id": "claudex", "priority": 15}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        urllib.request.urlopen(req_prio_unauth, timeout=5)
        raise AssertionError("Expected 403 on unauthenticated /api/instance-priority!")
    except urllib.error.HTTPError as herr:
        assert herr.code == 403, herr.code

    prio_res = ui_post("/api/instance-priority", {"instance_id": "claudex", "priority": 15})
    assert prio_res["ok"] is True and prio_res["instance_priority"] == 15 and prio_res["priority_customized"] is True, prio_res
    st_prio = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    clx_inst = next(i for i in st_prio["instances"] if i["instance_id"] == "claudex")
    assert clx_inst["instance_priority"] == 15 and clx_inst["priority_customized"] is True, clx_inst
    assert all(m["instance_priority"] == 15 and m["priority_customized"] is True for m in st_prio["models"] if m["instance_id"] == "claudex")

    # Invalid priority -> HTTP 400
    req_prio_bad = urllib.request.Request(
        f"{url}/api/instance-priority",
        data=json.dumps({"instance_id": "claudex", "priority": 0}).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-T3-Token": token},
        method="POST",
    )
    try:
        urllib.request.urlopen(req_prio_bad, timeout=5)
        raise AssertionError("Expected 400 on invalid /api/instance-priority!")
    except urllib.error.HTTPError as herr:
        assert herr.code == 400, herr.code

    prio_clr = ui_post("/api/instance-priority", {"instance_id": "claudex", "priority": "clear"})
    assert prio_clr["ok"] is True and prio_clr["instance_priority"] == 100 and prio_clr["priority_customized"] is False, prio_clr

    # CSRF 403 checks on new batch/queue endpoints without X-T3-Token
    for ep, bad_pl in (
        ("/api/role-priorities", {"slot": "BUILDER", "models": ["gpt-6.1-sol"]}),
        ("/api/reviewer-priorities", {"author_family": "openai", "models": ["gemini-4-carbon"]}),
        ("/api/instance-priorities", {"instance_ids": ["claudex", "antigravity"]}),
        ("/api/model-provider-priorities", {"model_id": "gemini-4-neon", "instance_ids": ["antigravity", "claudex"]}),
    ):
        req_unauth = urllib.request.Request(
            f"{url}{ep}",
            data=json.dumps(bad_pl).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            urllib.request.urlopen(req_unauth, timeout=5)
            raise AssertionError(f"Expected 403 on unauthenticated {ep}!")
        except urllib.error.HTTPError as herr:
            assert herr.code == 403, (ep, herr.code)

    # Validation HTTP 400 checks on new batch/queue endpoints
    for ep, invalid_pl in (
        ("/api/role-priorities", {"slot": "INVALID_SLOT", "models": ["gpt-6.1-sol"]}),
        ("/api/role-priorities", {"slot": "BUILDER", "models": []}),
        ("/api/role-priorities", {"slot": "BUILDER", "default_effort": "bogus"}),
        ("/api/reviewer-priorities", {"author_family": "reviewer_effort", "models": ["gemini-4-carbon"]}),
        ("/api/reviewer-priorities", {"author_family": "openai", "models": []}),
        ("/api/instance-priorities", {"instance_ids": []}),
        ("/api/model-provider-priorities", {"model_id": "", "instance_ids": ["claudex"]}),
        ("/api/model-provider-priorities", {"model_id": "all", "instance_ids": ["claudex"]}),
        ("/api/model-provider-priorities", {"model_id": "gemini-4-neon", "instance_ids": []}),
        ("/api/model-provider-priorities", {"model_id": "gemini-4-neon", "instance_ids": [""]}),
    ):
        req_bad = urllib.request.Request(
            f"{url}{ep}",
            data=json.dumps(invalid_pl).encode("utf-8"),
            headers={"Content-Type": "application/json", "X-T3-Token": token},
            method="POST",
        )
        try:
            urllib.request.urlopen(req_bad, timeout=5)
            raise AssertionError(f"Expected 400 on invalid {ep}: {invalid_pl}")
        except urllib.error.HTTPError as herr:
            assert herr.code == 400, (ep, invalid_pl, herr.code)

    # Authenticated POST /api/instance-priorities (reorder + clear)
    reord_res = ui_post("/api/instance-priorities", {"instance_ids": ["claudex", "antigravity"]})
    assert reord_res["ok"] is True and reord_res["priorities"]["claudex"] == 10 and reord_res["priorities"]["antigravity"] == 20, reord_res
    st_reord = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    inst_ids_sorted = [i["instance_id"] for i in st_reord["instances"]]
    assert inst_ids_sorted[:2] == ["claudex", "antigravity"], inst_ids_sorted
    reord_clr = ui_post("/api/instance-priorities", {"clear": True})
    assert reord_clr["ok"] is True and reord_clr["cleared"] is True and reord_clr["priorities"] == {}, reord_clr

    # Authenticated POST /api/role-priorities (set + verify /api/state + reset)
    rpq_res = ui_post("/api/role-priorities", {"slot": "BUILDER", "models": ["gpt-6.1-sol", "gpt-6.3-astra"], "default_effort": "low"})
    assert rpq_res["ok"] is True and rpq_res["models"] == ["gpt-6.1-sol", "gpt-6.3-astra"] and rpq_res["default_effort"] == "low" and rpq_res["customized"] is True, rpq_res
    st_rpq = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    bld_q = next(q for q in st_rpq["role_queues"] if q["slot"] == "BUILDER")
    assert bld_q["models"] == ["gpt-6.1-sol", "gpt-6.3-astra"] and bld_q["default_effort"] == "low" and bld_q["customized"] is True and bld_q["priority_customized"] is True, bld_q
    rpq_rst = ui_post("/api/role-priorities", {"slot": "BUILDER", "reset_default": True})
    assert rpq_rst["ok"] is True and rpq_rst["customized"] is False, rpq_rst

    # Authenticated POST /api/reviewer-priorities (set + verify /api/state + reset)
    revq_res = ui_post("/api/reviewer-priorities", {"author_family": "openai", "models": ["gemini-4-carbon", "gemini-4-neon"]})
    assert revq_res["ok"] is True and revq_res["models"] == ["gemini-4-carbon", "gemini-4-neon"] and revq_res["customized"] is True, revq_res
    st_revq = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    oai_rq = next(q for q in st_revq["reviewer_queues"] if q["author_family"] == "openai")
    assert oai_rq["models"] == ["gemini-4-carbon", "gemini-4-neon"] and oai_rq["customized"] is True, oai_rq
    revq_rst = ui_post("/api/reviewer-priorities", {"author_family": "openai", "reset_default": True})
    assert revq_rst["ok"] is True and revq_rst["customized"] is False, revq_rst

    # Authenticated POST /api/model-provider-priorities (set + verify /api/state + reset)
    mpp_res = ui_post("/api/model-provider-priorities", {"model_id": "gemini-4-neon", "instance_ids": ["antigravity", "claudex", "antigravity"]})
    assert mpp_res["ok"] is True and mpp_res["model_id"] == "gemini-4-neon" and mpp_res["instance_ids"] == ["antigravity", "claudex"] and mpp_res["customized"] is True, mpp_res
    st_mpp = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    assert st_mpp["model_provider_priorities"].get("gemini-4-neon") == ["antigravity", "claudex"], st_mpp["model_provider_priorities"]
    ag_neon = next(m for m in st_mpp["models"] if m["key"] == "antigravity:gemini-4-neon")
    assert ag_neon["model_provider_customized"] is True and ag_neon["model_provider_rank"] == 0, ag_neon
    mpp_rst = ui_post("/api/model-provider-priorities", {"model_id": "gemini-4-neon", "reset_default": True})
    assert mpp_rst["ok"] is True and mpp_rst["customized"] is False and mpp_rst["instance_ids"] == [], mpp_rst
    st_mpp2 = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    assert "gemini-4-neon" not in st_mpp2["model_provider_priorities"], st_mpp2["model_provider_priorities"]
    ag_neon2 = next(m for m in st_mpp2["models"] if m["key"] == "antigravity:gemini-4-neon")
    assert ag_neon2["model_provider_customized"] is False and ag_neon2["model_provider_rank"] is None, ag_neon2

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

    gp_res = ui_post("/api/role-policy", {
        "global": {
            "max_critics": 2,
            "allow_native_readonly_scouts": False,
            "review_mode": "sampled",
            "strict_turn_budgets": True,
            "warm_cache_ttl_s": 600,
            "warm_ctx_cap_k": 200,
        }
    })
    assert gp_res["ok"] is True
    gp_state = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]["role_policy_global"]
    assert (
        gp_state["max_critics"] == 2
        and gp_state["allow_native_readonly_scouts"] is False
        and gp_state["review_mode"] == "sampled"
        and gp_state["strict_turn_budgets"] is True
        and gp_state["warm_cache_ttl_s"] == 600
        and gp_state["warm_ctx_cap_k"] == 200
    ), gp_state
    for dom_id in ("pol-native-scouts", "pol-max-critics", "pol-review-mode", "pol-strict-turn-budgets", "pol-warm-ttl", "pol-warm-ctx-cap", 'value="auto"'):
        assert dom_id in html, f"missing UI control {dom_id}"
    # Restore defaults for subsequent suites
    ui_post("/api/role-policy", {
        "global": {
            "review_mode": "risk_gated",
            "strict_turn_budgets": False,
            "warm_cache_ttl_s": 300,
            "warm_ctx_cap_k": 0,
        }
    })
    rp_auto = ui_post("/api/role-priorities", {"slot": "BUILDER", "default_effort": "auto"})
    assert rp_auto["ok"] is True and rp_auto["default_effort"] == "auto", rp_auto
    ui_post("/api/role-priorities", {"slot": "BUILDER", "reset_default": True})

    # 6. Valid authenticated POST /api/model-prompt + default_effort roundtrip
    req_bad_eff = urllib.request.Request(
        f"{url}/api/model-prompt",
        data=json.dumps({"target": "codex:gpt-6.3-astra", "default_effort": "bogus"}).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-T3-Token": token},
        method="POST",
    )
    try:
        urllib.request.urlopen(req_bad_eff, timeout=5)
        raise AssertionError("Expected 400 on invalid default_effort in /api/model-prompt!")
    except urllib.error.HTTPError as herr:
        assert herr.code == 400, herr.code

    res_ok = ui_post("/api/model-prompt", {
        "target": "claudex:gpt-6.2-relay",
        "status": "trial",
        "ttl_days": 14,
        "edit_prompt": "Emit SQL rollback statements alongside every schema migration.",
        "preferred_domains": ["sql-migration"],
    })
    assert res_ok["ok"] is True

    res_eff = ui_post("/api/model-prompt", {
        "target": "codex:gpt-6.3-astra",
        "status": "active",
        "ttl_days": 30,
        "edit_prompt": "Prefer strict TypeScript narrowing over casts.",
        "preferred_domains": ["ts-frontend", "web-ui-fullstack"],
        "avoid_domains": ["multimodal-pdf"],
        "default_effort": "high",
        "banned_efforts": ["low"],
        "notes": "Roundtrip effort & domain test",
    })
    assert res_eff["ok"] is True and res_eff["prompt"]["default_effort"] == "high", res_eff
    st_eff = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    astra_eff = next(m for m in st_eff["models"] if m["key"] == "codex:gpt-6.3-astra")
    assert astra_eff["personalization"]["default_effort_override"] == "high", astra_eff["personalization"]
    assert "multimodal-pdf" in astra_eff["personalization"]["avoid_domains"], astra_eff["personalization"]
    assert "low" in astra_eff["personalization"]["banned_efforts"], astra_eff["personalization"]
    assert any(p["target"] == "codex:gpt-6.3-astra" and p["default_effort"] == "high" for p in astra_eff["personalization"]["matched_prompts"]), astra_eff["personalization"]

    # Explicit clear of default_effort roundtrip
    res_eff_clr = ui_post("/api/model-prompt", {
        "id": res_eff["prompt"]["id"],
        "target": "codex:gpt-6.3-astra",
        "status": "active",
        "ttl_days": 30,
        "edit_prompt": "Prefer strict TypeScript narrowing over casts.",
        "preferred_domains": ["ts-frontend"],
        "avoid_domains": [],
        "default_effort": "",
        "banned_efforts": [],
        "notes": "Cleared default_effort",
    })
    assert res_eff_clr["ok"] is True and res_eff_clr["prompt"]["default_effort"] == "", res_eff_clr
    st_eff2 = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    astra_eff2 = next(m for m in st_eff2["models"] if m["key"] == "codex:gpt-6.3-astra")
    assert astra_eff2["personalization"]["default_effort_override"] == "", astra_eff2["personalization"]
    ui_post("/api/model-prompt", {"delete": True, "id": res_eff["prompt"]["id"]})

    # 6b. POST /api/quirk CSRF 403, validation 400, CRUD, toggle, comment preservation & quirks/*.toml dir mode
    req_quirk_unauth = urllib.request.Request(
        f"{url}/api/quirk",
        data=json.dumps({"model": "gpt-6.3-astra", "rule": "Unauth test"}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        urllib.request.urlopen(req_quirk_unauth, timeout=5)
        raise AssertionError("Expected 403 on unauthenticated /api/quirk!")
    except urllib.error.HTTPError as herr:
        assert herr.code == 403, herr.code

    for invalid_q in (
        {"model": "", "rule": "Missing model"},
        {"model": "gpt-6.3-astra", "rule": ""},
        {"model": "gpt-6.3-astra", "lever": "bogus", "rule": "Bad lever"},
        {"model": "gpt-6.3-astra", "status": "bogus", "rule": "Bad status"},
        {"model": "all", "lever": "gate", "status": "active", "rule": "[unclosed-regex"},
        {"model": "gpt-6.3-astra", "lever": "brief", "status": "active", "rule": " ".join(["w"] * 125)},
    ):
        req_q_bad = urllib.request.Request(
            f"{url}/api/quirk",
            data=json.dumps(invalid_q).encode("utf-8"),
            headers={"Content-Type": "application/json", "X-T3-Token": token},
            method="POST",
        )
        try:
            urllib.request.urlopen(req_q_bad, timeout=5)
            raise AssertionError(f"Expected 400 on invalid /api/quirk: {invalid_q}")
        except urllib.error.HTTPError as herr:
            assert herr.code == 400, (invalid_q, herr.code)

    # Seed comment in quirks.toml to verify comment preservation
    quirks_toml_path = os.path.join(h1, ".config", "t3-dispatch", "quirks.toml")
    with open(quirks_toml_path, "r", encoding="utf-8") as qf:
        orig_q_txt = qf.read()
    with open(quirks_toml_path, "w", encoding="utf-8") as qf:
        qf.write("# PRESERVED_QUIRK_HEADER_COMMENT\n" + orig_q_txt)

    q_gate = ui_post("/api/quirk", {
        "id": "ui-test-gate-rule",
        "model": "all",
        "domain": "all",
        "lever": "gate",
        "status": "active",
        "ttl_days": 30,
        "evidence": "UI test gate regex",
        "rule": "SKIP_ASSERT_HACK|DUMMY_PASS",
    })
    assert q_gate["ok"] is True and q_gate["quirk"]["lever"] == "gate", q_gate

    q_brief = ui_post("/api/quirk", {
        "id": "ui-test-brief-rule",
        "model": "gpt-6.3-astra",
        "domain": "all",
        "lever": "brief",
        "status": "trial",
        "ttl_days": 14,
        "evidence": "UI test brief quirk",
        "rule": "Run targeted unit tests before finishing edits.",
    })
    assert q_brief["ok"] is True and q_brief["quirk"]["id"] == "ui-test-brief-rule", q_brief

    st_q1 = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    astra_q1 = next(m for m in st_q1["models"] if m["key"] == "codex:gpt-6.3-astra")["personalization"]
    assert "Run targeted unit tests before finishing edits." in astra_q1["edit_rules"], astra_q1["edit_rules"]
    assert any(q["id"] == "ui-test-gate-rule" and q["word_count"] == 0 for q in astra_q1["matched_quirks"]), astra_q1["matched_quirks"]
    assert any(q["id"] == "ui-test-brief-rule" and q["lever"] == "brief" for q in astra_q1["matched_quirks"]), astra_q1["matched_quirks"]

    # Disable brief quirk -> preserved in quirks.toml but removed from active edit_rules
    q_dis = ui_post("/api/quirk", {"id": "ui-test-brief-rule", "status": "disabled"})
    assert q_dis["ok"] is True and q_dis["quirk"]["status"] == "disabled" and q_dis["quirk"]["model"] == "gpt-6.3-astra", q_dis
    st_q2 = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    astra_q2 = next(m for m in st_q2["models"] if m["key"] == "codex:gpt-6.3-astra")["personalization"]
    assert "Run targeted unit tests before finishing edits." not in astra_q2["edit_rules"], astra_q2["edit_rules"]

    # Verify header comment preserved
    with open(quirks_toml_path, "r", encoding="utf-8") as qf:
        assert "# PRESERVED_QUIRK_HEADER_COMMENT" in qf.read()

    # Delete both test quirks
    q_del1 = ui_post("/api/quirk", {"delete": True, "id": "ui-test-brief-rule"})
    q_del2 = ui_post("/api/quirk", {"delete": True, "id": "ui-test-gate-rule"})
    assert q_del1["ok"] is True and q_del2["ok"] is True
    st_q3 = json.loads(urllib.request.urlopen(f"{url}/api/state", timeout=5).read().decode())["data"]
    assert not any(q["id"] in ("ui-test-brief-rule", "ui-test-gate-rule") for q in st_q3["quirks"]), st_q3["quirks"]

    # Direct check of quirks/*.toml directory-aware persistence + 4-rule overflow validation
    sys.path.insert(0, os.path.join(env["T3_DISPATCH_HOME"], "lib"))
    import t3_dispatch_core as _core
    import tempfile
    with tempfile.TemporaryDirectory() as qtmp:
        qdir = os.path.join(qtmp, "quirks")
        os.makedirs(qdir, exist_ok=True)
        base_qf = os.path.join(qdir, "base.toml")
        with open(base_qf, "w", encoding="utf-8") as f:
            f.write(
                "# BASE_DIR_COMMENT\n\n"
                "# KEEP_BLOCK_COMMENT\n"
                "[[quirks]]\n"
                'id = "dir-q1"\n'
                'model = "gpt-6.3-astra"\n'
                'domain = "all"\n'
                'lever = "brief"\n'
                'status = "active"\n'
                'created_at = "2026-12-16"\n'
                "ttl_days = 60\n"
                'rule = "Rule one."\n'
            )
        # Update existing quirk -> writes back to base.toml and keeps comments
        _core.upsert_quirk({"id": "dir-q1", "rule": "Rule one updated."}, state_dir=qtmp, runtime_dir=env["T3_DISPATCH_HOME"])
        assert not os.path.exists(os.path.join(qtmp, "quirks.toml")), "Must not create top-level quirks.toml when quirks/ dir exists!"
        with open(base_qf, "r", encoding="utf-8") as f:
            base_txt = f.read()
        assert "# BASE_DIR_COMMENT" in base_txt and "# KEEP_BLOCK_COMMENT" in base_txt and "Rule one updated." in base_txt, base_txt
        # Insert new quirks -> writes to quirks/custom.toml; 5th active brief rule must fail 4-rule budget!
        for idx in (2, 3, 4):
            _core.upsert_quirk({"id": f"dir-q{idx}", "model": "gpt-6.3-astra", "lever": "brief", "status": "active", "rule": f"Rule number {idx}."}, state_dir=qtmp, runtime_dir=env["T3_DISPATCH_HOME"])
        assert os.path.isfile(os.path.join(qdir, "custom.toml"))
        try:
            _core.upsert_quirk({"id": "dir-q5", "model": "gpt-6.3-astra", "lever": "brief", "status": "active", "rule": "Rule number 5 overflow."}, state_dir=qtmp, runtime_dir=env["T3_DISPATCH_HOME"])
            raise AssertionError("Expected 4-rule budget overflow error on 5th brief quirk!")
        except ValueError as ve:
            assert "Budget overflow" in str(ve), ve
        rem_dir = _core.delete_quirk("dir-q2", state_dir=qtmp, runtime_dir=env["T3_DISPATCH_HOME"])
        assert rem_dir == 3, rem_dir
        loaded_q = _core.load_state_configs(state_dir=qtmp, runtime_dir=env["T3_DISPATCH_HOME"])["quirks"]
        assert sorted(q["id"] for q in loaded_q) == ["dir-q1", "dir-q3", "dir-q4"], loaded_q
finally:
    ui_proc.terminate()
    ui_proc.wait(timeout=5)

# 7. Background lifecycle subcommands: start (idempotent), status (--json), stop (idempotent) & stale PID cleanup
st0 = subprocess.run([cli_bin, "ui", "status", "--json"], env=env, capture_output=True, text=True)
assert st0.returncode == 1 and json.loads(st0.stdout)["status"] == "stopped", (st0.returncode, st0.stdout, st0.stderr)

pidfile = os.path.join(h1, ".config", "t3-dispatch", "cache", "ui-server.json")
os.makedirs(os.path.dirname(pidfile), exist_ok=True)
with open(pidfile, "w", encoding="utf-8") as f:
    json.dump({"pid": 999999, "host": "127.0.0.1", "port": 7339, "url": "http://127.0.0.1:7339"}, f)
st_stale = subprocess.run([cli_bin, "ui", "status", "--json"], env=env, capture_output=True, text=True)
assert st_stale.returncode == 1 and json.loads(st_stale.stdout)["status"] == "stale", (st_stale.returncode, st_stale.stdout)

start1 = subprocess.run([cli_bin, "ui", "start", "--port", "0", "--no-open"], env=env, capture_output=True, text=True)
assert start1.returncode == 0 and "started (pid=" in start1.stdout, (start1.returncode, start1.stdout, start1.stderr)
st1 = subprocess.run([cli_bin, "ui", "status", "--json"], env=env, capture_output=True, text=True)
st1_data = json.loads(st1.stdout)
assert st1.returncode == 0 and st1_data["status"] == "running" and st1_data["runs_7d"] == 2, st1_data

start2 = subprocess.run([cli_bin, "ui", "start", "--port", "0", "--no-open"], env=env, capture_output=True, text=True)
assert start2.returncode == 0 and "already running" in start2.stdout, (start2.returncode, start2.stdout)

stop1 = subprocess.run([cli_bin, "ui", "stop"], env=env, capture_output=True, text=True)
assert stop1.returncode == 0 and "Stopped t3-dispatch UI" in stop1.stdout, (stop1.returncode, stop1.stdout, stop1.stderr)
assert not os.path.exists(pidfile), f"Expected pidfile removed after stop: {pidfile}"

stop2 = subprocess.run([cli_bin, "ui", "stop"], env=env, capture_output=True, text=True)
assert stop2.returncode == 0 and "not running" in stop2.stdout, (stop2.returncode, stop2.stdout)

st2 = subprocess.run([cli_bin, "ui", "status", "--json"], env=env, capture_output=True, text=True)
assert st2.returncode == 1 and json.loads(st2.stdout)["status"] == "stopped", (st2.returncode, st2.stdout)

# 8. Headless auto-open must not invoke xdg-open/www-browser (lynx) and hijack the terminal
fake_bin = os.path.join(h1, "fake-bin")
os.makedirs(fake_bin, exist_ok=True)
marker = os.path.join(h1, "browser-opened")
for name in ("xdg-open", "www-browser"):
    fake = os.path.join(fake_bin, name)
    with open(fake, "w", encoding="utf-8") as f:
        f.write(f"#!/bin/sh\necho {name} >> {marker}\nexit 0\n")
    os.chmod(fake, 0o755)
headless_env = dict(env)
headless_env["PATH"] = fake_bin + ":" + env.get("PATH", "")
headless_env.pop("DISPLAY", None)
headless_env.pop("WAYLAND_DISPLAY", None)
headless_env.pop("BROWSER", None)
ui_headless = subprocess.Popen(
    [cli_bin, "ui", "--port", "0", "--print-token"],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=headless_env, text=True,
)
try:
    url_h, token_h, out_lines = "", "", []
    deadline = time.time() + 8
    while time.time() < deadline:
        ln = ui_headless.stdout.readline()
        if not ln:
            break
        out_lines.append(ln)
        if "listening at " in ln:
            url_h = ln.split("listening at ")[1].strip()
        if "CSRF token" in ln:
            token_h = ln.split(":", 1)[1].strip()
        if url_h and token_h and any("Auto-open skipped" in x for x in out_lines):
            break
    assert url_h and token_h, f"Headless UI failed to start: {out_lines}"
    assert any("Auto-open skipped" in x for x in out_lines), out_lines
    assert not os.path.exists(marker), "Headless UI invoked a text browser/xdg-open"
finally:
    ui_headless.terminate()
    ui_headless.wait(timeout=5)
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
import datetime, json, os, subprocess, sys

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

now_dt0 = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
now_t0 = now_dt0.strftime("%Y-%m-%dT%H:%M:%SZ")
now_t1 = (now_dt0 + datetime.timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
now_t5 = (now_dt0 + datetime.timedelta(hours=5)).strftime("%Y-%m-%dT%H:%M:%SZ")
now_t6 = (now_dt0 + datetime.timedelta(hours=6)).strftime("%Y-%m-%dT%H:%M:%SZ")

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
assert q_ver["snooze"]["scope"] == "codex" and q_ver["snooze"]["reset_at"] == now_t5, q_ver
rerouted_target = q_ver["rerouted_plan"]["selected"]["instance_id"]
assert rerouted_target != "codex", f"Expected reroute away from snoozed codex, got {q_ver['rerouted_plan']['selected']}"

# 3. Verify ZERO pollution of outcomes.jsonl win-rate in BOTH MCP catalog AND collect-diff.sh --weekly!
cat1, = call_mcp({"T3_DISPATCH_NOW_ISO": now_t1}, [("dispatch_customize", {"action": "list_models"})])
astra1 = next(m for m in cat1["models"] if m["key"] == "codex:gpt-6.3-astra")
assert astra1["quota_snoozed"] is True
assert astra1["win_rate_7d_pct"] == 100.0 and astra1["runs_7d"] == 1 and astra1["quota_events_7d"] == 1, astra1

weekly_out = subprocess.check_output([cli_bin, "weekly", "--state-dir", f"{h1}/.config/t3-dispatch", "--now", now_t1], env=base_env, text=True)
assert "gpt-6.3-astra" in weekly_out and "| 1 | 100% |" in weekly_out and "quota_rerouted=1 (0% win-rate penalty)" in weekly_out, f"Weekly digest win-rate polluted:\n{weekly_out}"

# 4. Time-travel +6 hours (past 05:00:00Z reset_at) -> verify Quota Snooze auto-recovers without manual intervention!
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

# ---------------------------------------------------------------------------
# Suite 7: Locked diff baseline (pre-existing dirty files, committed worker edits) & per-driver effort options
# ---------------------------------------------------------------------------
banner "Suite 7: Locked diff baseline & per-driver effort option mapping"
REPO7="$TMP_ROOT/repo7"
mkdir -p "$REPO7/src"
git -C "$REPO7" init -q
git -C "$REPO7" config user.email "t3@example.com"
git -C "$REPO7" config user.name "T3"
echo "export const a = 1;" > "$REPO7/src/a.ts"
echo "export const b = 1;" > "$REPO7/src/b.ts"
git -C "$REPO7" add . && git -C "$REPO7" commit -q -m init

python3 - "$H1" "$REPO7" <<'PYEOF'
import json, os, subprocess, sys

h1, repo = sys.argv[1], sys.argv[2]
env = dict(os.environ)
env["HOME"] = h1
env["T3_DISPATCH_HOME"] = f"{h1}/.local/share/t3-dispatch"
env["T3_DISPATCH_STATE_DIR"] = f"{h1}/.config/t3-dispatch"
env["T3_SETTINGS_PATH"] = f"{h1}/.t3/userdata/settings.json"
env.pop("BASH_ENV", None)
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

def git(*a):
    subprocess.check_call(["git", "-C", repo, *a], stdout=subprocess.DEVNULL)

def w(rel, txt):
    with open(os.path.join(repo, rel), "w") as f:
        f.write(txt)

# Orchestrator has unrelated WIP (one modified tracked file with a @ts-ignore, one untracked note) before dispatch.
w("src/b.ts", "// @ts-ignore\nexport const b = 2;\n")
w("NOTES.md", "orchestrator scratch\n")

# Real T3 orchestrator_capabilities shape: per-driver effort option ids.
caps = {"providers": [
    {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True, "constraints": [],
     "models": [{"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["low", "medium", "high"]}]},
                {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["low", "medium", "high", "xhigh"]}]},
                {"id": "gemini-4-hydrogen", "options": [{"id": "thought_level", "values": ["low", "medium", "high", "xhigh"]}]}]},
    {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True, "constraints": [],
     "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["low", "medium", "high", "xhigh"]}]},
                {"id": "gpt-6.1-sol", "options": [{"id": "reasoningEffort", "values": ["low", "medium", "high", "xhigh"]}]}]},
]}

plan_edit, plan_rca = mcp_calls([
    ("dispatch_plan", {
        "caller_model": "codex:gpt-6.3-astra", "goal": "Bump constant a", "mode": "edit",
        "preferred_model": "antigravity:gemini-4-neon", "anchors": ["src/a.ts"],
        "allow_globs": ["src/a.ts"], "repo_path": repo, "sync_capabilities": caps,
    }),
    ("dispatch_plan", {
        "caller_model": "antigravity:gemini-4-carbon", "goal": "Explain constant a", "mode": "read_only",
        "preferred_model": "codex:gpt-6.1-sol", "repo_path": repo,
    }),
])
assert plan_edit["delegation_blocked"] is False, plan_edit
assert plan_edit["capabilities_stale"] is False, "fresh sync_capabilities must clear the stale flag"
assert plan_edit["baseline"]["pre_dirty_files"] == 2 and plan_edit["baseline"]["base_sha"], plan_edit["baseline"]
tgt = plan_edit["delegate_task_args"]["target"]
assert tgt["providerInstanceId"] == "antigravity" and list(tgt.get("options", {})) == ["thought_level"], tgt
assert plan_rca["delegation_blocked"] is False, plan_rca
rca_args = plan_rca["delegate_task_args"]
assert rca_args["role"] == "research" and list(rca_args["target"].get("options", {})) == ["reasoningEffort"], rca_args
tid = plan_edit["task_id"]

# Worker edits src/a.ts and COMMITS it (worktree-style); pre-existing WIP must not be blamed on the worker.
w("src/a.ts", "export const a = 2;\n")
git("add", "src/a.ts")
git("commit", "-q", "-m", "worker")
ok, = mcp_calls([("dispatch_verify", {"task_id": tid, "repo_path": repo})])
assert ok["passed"] is True, ok
assert ok["ignored_preexisting_files"] == 2, ok
assert ok["base_ref_used"] == plan_edit["baseline"]["base_sha"], ok

# Worker touching a pre-existing dirty file is no longer ignored -> scope + banned-pattern gates fire.
w("src/b.ts", "// @ts-ignore\nexport const b = 3;\n")
bad, = mcp_calls([("dispatch_verify", {"task_id": tid, "repo_path": repo})])
assert bad["passed"] is False and bad["ignored_preexisting_files"] == 1, bad

# inline_bundle=true (reviewer on another machine) inlines the full bundle instead of a path.
w("src/b.ts", "export const b = 1;\n")
plan_wide, = mcp_calls([("dispatch_plan", {
    "caller_model": "codex:gpt-6.3-astra", "goal": "Add four helpers", "mode": "edit",
    "preferred_model": "antigravity:gemini-4-neon", "allow_globs": ["src/**"], "repo_path": repo,
})])
for i in range(4):
    w(f"src/h{i}.ts", f"export const h{i} = {i};\n")
inl, = mcp_calls([("dispatch_verify", {"task_id": plan_wide["task_id"], "repo_path": repo, "inline_bundle": True})])
assert inl["passed"] is True and inl["needs_alt_review"] is True, inl
assert inl.get("inline_bundle_deduplicated") is True and "Stage-1 Deterministic Gate Certificate" in inl.get("inline_review_bundle", ""), inl
assert json.dumps(inl).count("Stage-1 Deterministic Gate Certificate") == 1, "Single-critic inline_bundle must serialize bundle only once"
PYEOF
pass "Locked base commit, pre-existing dirty-file exclusion, committed-edit detection & per-driver effort options verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 8: audit-snapshot, stage & transactional apply-proposal (USER-OVERRIDE guard + auto-rollback)
# ---------------------------------------------------------------------------
banner "Suite 8: audit-snapshot, stage & apply-proposal (USER-OVERRIDE guard, compile gate, auto-rollback)"
S8="$TMP_ROOT/state8"
mkdir -p "$S8/inbox" "$S8/proposals"
for f in routing channels quirks model-prompts; do
  cp "$REPO_ROOT/skills/t3-dispatch/templates/$f.example.toml" "$S8/$f.toml"
done
sed -i 's/^slot = "BUILDER"/# [USER-OVERRIDE: cheaper sol for daily builds]\nslot = "BUILDER"/' "$S8/routing.toml"
echo "[URGENT] Relay promo ends Friday" > "$S8/inbox/2026-12-19-relay.md"

python3 - "$H1" "$S8" <<'PYEOF'
import json, os, subprocess, sys

h1, s8 = sys.argv[1], sys.argv[2]
env = dict(os.environ)
env["HOME"] = h1
env["T3_DISPATCH_HOME"] = f"{h1}/.local/share/t3-dispatch"
env["T3_DISPATCH_STATE_DIR"] = s8
env["T3_SETTINGS_PATH"] = f"{h1}/.t3/userdata/settings.json"
env.pop("BASH_ENV", None)
cli = f"{h1}/.local/bin/t3-dispatch"

def run(*args):
    p = subprocess.run([cli, *args], env=env, capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr

def read(rel):
    with open(os.path.join(s8, rel)) as f:
        return f.read()

# 1. Snapshot: compact, surfaces USER-OVERRIDE + urgent inbox, much smaller than raw TOML.
rc, snap_txt = run("audit-snapshot")
assert rc == 0, snap_txt
assert "[USER-OVERRIDE: cheaper sol for daily builds]" in snap_txt and "[URGENT] Relay promo" in snap_txt, snap_txt
raw_bytes = sum(len(read(f)) for f in ("routing.toml", "channels.toml", "quirks.toml", "model-prompts.toml"))
assert len(snap_txt) * 3 < raw_bytes, (len(snap_txt), raw_bytes)
rc, snap_json = run("audit-snapshot", "--json")
snap = json.loads(snap_json)
assert [o["key"] for o in snap["user_overrides"]] == ["roles:BUILDER"], snap["user_overrides"]

# 2. Stage + edit an overridden slot -> dry-run REJECTED by the guard (exit 2), live state untouched.
rc, out = run("stage", "weekly")
assert rc == 0, out
staged = next(l.split("editing: ", 1)[1].strip() for l in out.splitlines() if "editing: " in l)
routing_before = read("routing.toml")
sr = os.path.join(staged, "routing.toml")
txt = open(sr).read()
b_start = txt.index('slot = "BUILDER"')
b_end = txt.index("[[roles]]", b_start)
block = txt[b_start:b_end].replace('fallback = "gpt-6.1-sol"', 'fallback = "claude-sonnet-4-5"')
open(sr, "w").write(txt[:b_start] + block + txt[b_end:])
rc, out = run("apply-proposal", staged, "--dry-run")
assert rc == 2 and "roles:BUILDER: values of a USER-OVERRIDE block changed" in out, out
assert read("routing.toml") == routing_before

# 3. Break compile in staging -> REJECTED by compile --check even with the override lifted.
sq = os.path.join(staged, "routing.toml")
staged_ok = open(sq).read()
open(sq, "w").write(staged_ok.replace('primary = "gemini-4-neon"', 'primary = "nope-model"', 1))
rc, out = run("apply-proposal", staged, "--dry-run", "--lift-override", "BUILDER")
assert rc == 2 and "undefined primary model 'nope-model'" in out, out
open(sq, "w").write(staged_ok)

# 4. Simulated post-write compile failure -> automatic rollback restores the live file byte-for-byte.
sys.path.insert(0, f"{h1}/.local/share/t3-dispatch/lib")
os.environ.update({k: env[k] for k in ("T3_DISPATCH_HOME", "T3_DISPATCH_STATE_DIR", "T3_SETTINGS_PATH")})
import t3_dispatch_core as core
real_compile = core._run_compile
core._run_compile = lambda rdir, sdir, check_only, allow_same_family=False: (
    real_compile(rdir, sdir, check_only, allow_same_family) if check_only else (2, "COMPILE FAILED (simulated)")
)
rb = core.apply_proposal(staged, lift_overrides=["BUILDER"], state_dir=s8)
assert rb["status"] == "ROLLED_BACK" and read("routing.toml") == routing_before, rb
assert os.path.isdir(staged), "staged dir must survive a rollback"
core._run_compile = real_compile

# 5. Approved apply with explicit lift -> APPLIED, backup written, proposal summary appended, staging cleaned.
# Also verify apply-proposal never rewrites runtime SKILL.md (preserves inode/mtime for Prompt Cache stability),
# and direct compile.sh skips rewriting when SKILL.md bytes are unchanged.
skill_path = os.path.join(h1, ".local/share/t3-dispatch/SKILL.md")
skill_stat_before = os.stat(skill_path)
prop = os.path.join(s8, "proposals", "2026-12-20-weekly-proposal.md")
open(prop, "w").write("# weekly proposal\n")
rc, out = run("apply-proposal", staged, "--lift-override", "BUILDER", "--proposal", prop)
assert rc == 0 and "APPLIED" in out, out
assert 'fallback = "claude-sonnet-4-5"' in read("routing.toml")
assert any(n.startswith("routing.toml.bak.") for n in os.listdir(os.path.join(s8, "backups")))
assert "## Applied" in open(prop).read() and "lifted: roles:BUILDER" in open(prop).read()
assert not os.path.exists(staged)
skill_stat_after = os.stat(skill_path)
assert (skill_stat_after.st_ino, skill_stat_after.st_mtime_ns) == (
    skill_stat_before.st_ino,
    skill_stat_before.st_mtime_ns,
), "apply-proposal must not rewrite unchanged runtime SKILL.md"
rc_cmp, out_cmp = run("compile", "--state-dir", s8)
assert rc_cmp == 0 and "Thin trigger unchanged" in out_cmp, out_cmp
skill_stat_after_cmp = os.stat(skill_path)
assert (skill_stat_after_cmp.st_ino, skill_stat_after_cmp.st_mtime_ns) == (
    skill_stat_before.st_ino,
    skill_stat_before.st_mtime_ns,
), "compile.sh must skip rewriting SKILL.md when rendered content is unchanged"
PYEOF
pass "audit-snapshot (compact, override-aware), stage, USER-OVERRIDE guard, compile gate & auto-rollback verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 9: Retry chain escalation (SCANNER -> BUILDER -> DEEP_RCA -> resume -> ask_user) & review verdicts
# ---------------------------------------------------------------------------
banner "Suite 9: Deterministic escalation_plan chain & Stage-2 review verdict ledger"
REPO9="$TMP_ROOT/repo9"
mkdir -p "$REPO9/src"
git -C "$REPO9" init -q
git -C "$REPO9" config user.email "t3@example.com"
git -C "$REPO9" config user.name "T3"
echo "export const a = 1;" > "$REPO9/src/a.ts"
git -C "$REPO9" add . && git -C "$REPO9" commit -q -m init

python3 - "$H1" "$REPO9" <<'PYEOF'
import json, os, subprocess, sys

h1, repo = sys.argv[1], sys.argv[2]
env = dict(os.environ)
env["HOME"] = h1
env["T3_DISPATCH_HOME"] = f"{h1}/.local/share/t3-dispatch"
env["T3_DISPATCH_STATE_DIR"] = f"{h1}/.config/t3-dispatch"
env["T3_SETTINGS_PATH"] = f"{h1}/.t3/userdata/settings.json"
env.pop("BASH_ENV", None)
mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"

def call(tname, targs):
    p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tname, "arguments": targs}}) + "\n").encode())
    p.stdin.flush()
    resp = json.loads(p.stdout.readline().decode())
    p.stdin.close()
    p.wait(timeout=5)
    return json.loads(resp["result"]["content"][0]["text"])

def w(rel, txt):
    with open(os.path.join(repo, rel), "w") as f:
        f.write(txt)

def ticket(tid):
    with open(f"{h1}/.config/t3-dispatch/tickets/{tid}.json") as f:
        return json.load(f)

# Attempt 1 (SCANNER) touches an out-of-scope file -> replan_role to BUILDER.
p1 = call("dispatch_plan", {"caller_model": "codex:gpt-6.3-astra", "goal": "Bump a", "mode": "edit", "role": "SCANNER",
                            "allow_globs": ["src/a.ts"], "repo_path": repo})
assert p1["attempt"] == 1, p1
w("src/z.ts", "export const z = 1;\n")
v1 = call("dispatch_verify", {"task_id": p1["task_id"], "repo_path": repo})
e1 = v1["escalation_plan"]
assert v1["passed"] is False and e1["action"] == "replan_role" and e1["next_plan_args"]["role"] == "BUILDER", v1
assert e1["next_plan_args"]["retry_of"] == p1["task_id"] and "FAIL_SCOPE" in e1["next_plan_args"]["goal"], e1

# Attempt 2 (BUILDER) fails the same way -> cancel_and_rca with a read-only DEEP_RCA plan.
p2 = call("dispatch_plan", e1["next_plan_args"])
assert p2["attempt"] == 2 and p2["role_slot"] == "BUILDER", p2
w("src/z.ts", "export const z = 2;\n")
v2 = call("dispatch_verify", {"task_id": p2["task_id"], "repo_path": repo})
e2 = v2["escalation_plan"]
assert e2["action"] == "cancel_and_rca", e2
rca_args = e2["next_plan_args"]
assert rca_args["mode"] == "read_only" and rca_args["role"] == "DEEP_RCA" and "allow_globs" not in rca_args, rca_args

# Attempt 3 (RCA) passes read-only (the dirty z.ts is pre-existing for it) -> resume_plan_args for the edit.
p3 = call("dispatch_plan", rca_args)
assert p3["attempt"] == 3 and not p3["delegation_blocked"], p3
v3 = call("dispatch_verify", {"task_id": p3["task_id"], "repo_path": repo})
assert v3["passed"] is True, v3
resume = v3["resume_plan_args"]
assert resume["mode"] == "edit" and resume["role"] == "BUILDER" and resume["retry_of"] == p3["task_id"], resume
assert resume["allow_globs"] == ["src/a.ts"], resume

# Attempt 4 deprioritizes models that already failed in the chain; one more failure -> ask_user.
p4 = call("dispatch_plan", resume)
failed = ticket(p4["task_id"])["failed_models"]
assert p4["attempt"] == 4 and len(failed) >= 1 and p4["selected"]["key"] not in failed, (p4["selected"], failed)
w("src/y.ts", "export const y = 1;\n")
v4 = call("dispatch_verify", {"task_id": p4["task_id"], "repo_path": repo})
assert v4["escalation_plan"]["action"] == "ask_user" and "next_plan_args" not in v4["escalation_plan"], v4
assert ticket(p4["task_id"])["root_task_id"] == p1["task_id"]

# Stage-2 verdict: separate ledger, reject -> escalation_plan, surfaces in catalog + weekly digest, no win-rate skew.
before = call("dispatch_customize", {"action": "list_models"})
key4 = p4["selected"]["key"]
runs_before = next(m for m in before["models"] if m["key"] == key4)["runs_7d"]
rv = call("dispatch_verify", {"task_id": p4["task_id"], "review_verdict": "reject", "review_notes": "src/a.ts:1 off-by-one"})
assert rv["review_recorded"] is True and rv["escalation_plan"]["action"] == "ask_user", rv
after = call("dispatch_customize", {"action": "list_models"})
t7 = next(m for m in after["models"] if m["key"] == key4)
assert t7["review_rejects_7d"] == 1 and t7["runs_7d"] == runs_before, t7
with open(f"{h1}/.config/t3-dispatch/telemetry/reviews.jsonl") as f:
    assert json.loads(f.readlines()[-1])["verdict"] == "reject"
digest = subprocess.run([f"{h1}/.local/bin/t3-dispatch", "weekly"], env=env, capture_output=True, text=True).stdout
assert "Stage-2 cross-family review verdicts" in digest, digest[-800:]
PYEOF
pass "escalation_plan chain (replan_role -> cancel_and_rca -> resume -> ask_user), failed-model avoidance & review verdict ledger verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 10: User directive overrides, batch fan-out, advisory staleness & ACP self-sync
# ---------------------------------------------------------------------------
banner "Suite 10: user_directive precedence, batch dispatch_plan, settings-fingerprint staleness & ACP self-sync"
S10="$TMP_ROOT/state10"
cp -r "$H1/.config/t3-dispatch" "$S10"
cp "$H1/.t3/userdata/settings.json" "$TMP_ROOT/settings10.json"
REPO10="$TMP_ROOT/repo10"
mkdir -p "$REPO10/src"
git -C "$REPO10" init -q
git -C "$REPO10" config user.email "t3@example.com"
git -C "$REPO10" config user.name "T3"
echo "export const a = 1;" > "$REPO10/src/a.ts"
git -C "$REPO10" add . && git -C "$REPO10" commit -q -m init

HOME="$H1" python3 - "$H1" "$S10" "$TMP_ROOT/settings10.json" "$REPO10" "$TMP_ROOT" <<'PYEOF'
import json, os, subprocess, sys

h1, s10, settings10, repo, tmp = sys.argv[1:6]
env = dict(os.environ)
env.update({
    "HOME": h1,
    "T3_DISPATCH_HOME": f"{h1}/.local/share/t3-dispatch",
    "T3_DISPATCH_STATE_DIR": s10,
    "T3_SETTINGS_PATH": settings10,
})
for k in ("BASH_ENV", "T3_ACP_MCP_NODE", "T3_ACP_MCP_ENDPOINT", "T3_ACP_MCP_AUTHORIZATION", "T3_ACP_MCP_ENTRYPOINT", "T3_ACP_MCP_CALL"):
    env.pop(k, None)
mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"
cli_bin = f"{h1}/.local/bin/t3-dispatch"

def call(tname, targs, extra_env=None):
    p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={**env, **(extra_env or {})})
    p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tname, "arguments": targs}}) + "\n").encode())
    p.stdin.flush()
    resp = json.loads(p.stdout.readline().decode())
    p.stdin.close()
    p.wait(timeout=10)
    return json.loads(resp["result"]["content"][0]["text"])

def ticket(tid):
    with open(f"{s10}/tickets/{tid}.json") as f:
        return json.load(f)

T2, T3W, WEAK = "codex:gpt-6.1-sol", "codex:gpt-6.3-astra", "antigravity:gemini-4-hydrogen"

# 1. User pins a stronger worker from a T2 orchestrator -> allowed, uphill gate bypass reported; effort honoured.
up = call("dispatch_plan", {"caller_model": T2, "goal": "Rewrite compiler backend", "mode": "edit", "repo_path": repo,
                            "user_directive": {"model": T3W, "effort": "xhigh", "reason": "user: use astra xhigh"}})
assert up["delegation_blocked"] is False and up["selected"]["key"] == T3W, up
assert "uphill_gate" in up["user_override"]["bypassed"], up["user_override"]
assert up["selected"]["reasoning_effort"] == "xhigh" and up["delegate_task_args"]["target"]["options"] == {"reasoningEffort": "xhigh"}, up
assert ticket(up["task_id"])["user_directive"]["model"] == T3W
# Same request as a soft preferred_model is still blocked (orchestrator autonomy stays gated).
soft = call("dispatch_plan", {"caller_model": T2, "goal": "Rewrite compiler backend", "mode": "edit", "preferred_model": T3W})
assert soft["block_reason"] == "UPHILL_ORCHESTRATION_FORBIDDEN", soft

# 2. Weak / unknown caller + unchecked worker + illegal effort -> all bypassed by an explicit pin.
subprocess.check_call([cli_bin, "role", T3W, "--worker", "off"], env=env, stdout=subprocess.DEVNULL)
weak = call("dispatch_plan", {"caller_model": WEAK, "goal": "Fix typo", "user_directive": {"model": T3W, "effort": "ultra-max"}})
assert weak["delegation_blocked"] is False and weak["selected"]["key"] == T3W, weak
assert {"orchestrator_gate", "worker_allowlist", "uphill_gate"} <= set(weak["user_override"]["bypassed"]), weak["user_override"]
assert weak["user_override"]["warnings"], weak["user_override"]
unk = call("dispatch_plan", {"caller_model": "", "goal": "Fix typo", "user_directive": {"model": T3W}})
assert unk["delegation_blocked"] is False and "unknown_caller_gate" in unk["user_override"]["bypassed"], unk
subprocess.check_call([cli_bin, "role", T3W, "--reset"], env=env, stdout=subprocess.DEVNULL)

# 3. Unknown pinned model -> explicit block (no silent substitution).
nope = call("dispatch_plan", {"caller_model": T3W, "goal": "x", "user_directive": {"model": "codex:does-not-exist"}})
assert nope["delegation_blocked"] is True and nope["block_reason"] == "USER_MODEL_UNKNOWN", nope

# 4. Isolation override on a single edit task.
iso = call("dispatch_plan", {"caller_model": T3W, "goal": "Bump a", "allow_globs": ["src/a.ts"], "repo_path": repo,
                             "user_directive": {"isolation": "worktree"}})
assert iso["delegate_task_args"].get("isolation") == "worktree" and iso["user_override"]["isolation"] == "worktree", iso

# 5. Retry chain keeps the pinned model.
p1 = call("dispatch_plan", {"caller_model": T2, "goal": "Bump a", "role": "SCANNER", "allow_globs": ["src/a.ts"],
                            "repo_path": repo, "user_directive": {"model": T3W}})
with open(os.path.join(repo, "src/z.ts"), "w") as f:
    f.write("export const z = 1;\n")
v1 = call("dispatch_verify", {"task_id": p1["task_id"], "repo_path": repo})
nxt = v1["escalation_plan"]["next_plan_args"]
assert nxt["user_directive"]["model"] == T3W, nxt
p2 = call("dispatch_plan", nxt)
assert p2["selected"]["key"] == T3W and p2["attempt"] == 2, p2
os.remove(os.path.join(repo, "src/z.ts"))

# 6. Quota stop on a pinned model -> ask_user, never a silent reroute; snoozed pin still dispatchable with warning.
q = call("dispatch_verify", {"task_id": p2["task_id"], "quota_exhausted": True, "reset_in": "5h", "snooze_scope": "model"})
assert q["action"] == "ask_user" and q["rerouted_plan"] is None, q
snz = call("dispatch_plan", {"caller_model": T3W, "goal": "Again", "user_directive": {"model": T3W}})
assert snz["selected"]["key"] == T3W and "quota_snooze" in snz["user_override"]["bypassed"], snz
call("dispatch_customize", {"action": "clear_snooze", "target": "all"})

# 7. Batch fan-out: one call, N tickets, edit tasks default to worktrees, shared defaults + per-task overrides.
b = call("dispatch_plan", {"caller_model": T3W, "repo_path": repo, "tasks": [
    {"goal": "Edit a", "allow_globs": ["src/a.ts"]},
    {"goal": "Edit b", "allow_globs": ["src/b.ts"], "user_directive": {"model": "antigravity:gemini-4-neon"}},
    {"goal": "Explain a", "mode": "read_only"},
]})
assert b["batch"] is True and b["count"] == 3 and b["blocked"] == 0, b
ids = {p["task_id"] for p in b["plans"]}
assert len(ids) == 3 and all(os.path.isfile(f"{s10}/tickets/{i}.json") for i in ids)
assert [p["delegate_task_args"].get("isolation") for p in b["plans"]] == ["worktree", "worktree", None], b["plans"]
assert b["plans"][1]["selected"]["key"] == "antigravity:gemini-4-neon"
assert "capabilities_stale" in b and "capabilities_stale" not in b["plans"][0], b
bad = call("dispatch_plan", {"caller_model": T3W, "tasks": [{"mode": "read_only"}]})
assert "error" in bad and "goal" in bad["error"], bad

# 8. Staleness = settings fingerprint, advisory only (plan still locked, no re-plan needed); supersedes.
fresh = call("dispatch_plan", {"caller_model": T3W, "goal": "Explain a", "mode": "read_only"})
assert fresh["capabilities_stale"] is False and "capabilities_hint" not in fresh, fresh
s = json.load(open(settings10))
s["providerInstances"]["newprov"] = {"driver": "codex", "enabled": True}
json.dump(s, open(settings10, "w"))
st = call("dispatch_plan", {"caller_model": T3W, "goal": "Explain a", "mode": "read_only", "supersedes": fresh["task_id"]})
assert st["capabilities_stale"] is True and st["capabilities_stale_reason"] == "settings_changed", st
assert st["task_id"] and "do NOT re-plan" in st["capabilities_hint"], st
assert st["superseded"] is True and ticket(fresh["task_id"])["outcome"] == "SUPERSEDED"

sys.path.insert(0, f"{h1}/.local/share/t3-dispatch/lib")
os.environ.update({k: env[k] for k in ("T3_DISPATCH_HOME", "T3_DISPATCH_STATE_DIR", "T3_SETTINGS_PATH")})
import datetime
import t3_dispatch_core as core
later = core.utc_now() + datetime.timedelta(hours=core.CAPABILITIES_MAX_AGE_HOURS + 1)
json.dump({**s, "providerInstances": {k: v for k, v in s["providerInstances"].items() if k != "newprov"}}, open(settings10, "w"))
assert core.capabilities_status(s10, settings10)["stale"] is False
assert core.capabilities_status(s10, settings10, now_dt=later)["reason"] == "expired"

# 9. ACP self-sync: fake T3 `acp-mcp-call` returning an MCP envelope -> snapshot refreshed, no agent paste.
os.remove(f"{s10}/cache/t3_capabilities.json")
fake = os.path.join(tmp, "fake-t3")
with open(fake, "w") as f:
    f.write("#!/usr/bin/env python3\nimport json, sys\n"
            "assert sys.argv[1:] == ['acp-mcp-call', 'orchestrator_capabilities', '{}'], sys.argv\n"
            "print(json.dumps({'content': [], 'isError': False, 'structuredContent': {'providers': [\n"
            " {'providerInstanceId': 'codex', 'driverKind': 'codex', 'canRunChildTask': True, 'constraints': [],\n"
            "  'models': [{'id': 'gpt-6.3-astra', 'options': [{'id': 'reasoningEffort', 'values': ['low', 'medium', 'high', 'xhigh']}]}]}]}}))\n")
os.chmod(fake, 0o755)
acp = {"T3_DISPATCH_NO_SELF_SYNC": "", "T3_ACP_MCP_NODE": fake, "T3_ACP_MCP_ENDPOINT": "http://127.0.0.1:1/mcp", "T3_ACP_MCP_AUTHORIZATION": "Bearer test"}
ss = call("dispatch_plan", {"caller_model": T3W, "goal": "Explain a", "mode": "read_only"}, extra_env=acp)
assert ss["capabilities_source"] == "acp_self_sync" and ss["capabilities_stale"] is False, ss
snap = json.load(open(f"{s10}/cache/t3_capabilities.json"))
assert [m["id"] for m in snap["models"]] == ["gpt-6.3-astra"] and snap["settings_fingerprint"], snap
os.remove(f"{s10}/cache/t3_capabilities.json")
with open(fake, "w") as f:
    f.write("#!/bin/sh\nexit 2\n")
broken = call("dispatch_plan", {"caller_model": T3W, "goal": "Explain a", "mode": "read_only"}, extra_env=acp)
assert broken["delegation_blocked"] is False and broken["capabilities_stale"] is True and broken["task_id"], broken
noenv = call("dispatch_customize", {"action": "sync_capabilities"})
assert noenv["synced"] == 0 and noenv["self_sync"] in ("disabled", "no_acp_env"), noenv

# 10. MCP registration lives in T3's registry (t3_mcp_servers_read via ACP), not settings.json.
nolegacy = os.path.join(tmp, "settings-nomcp.json")
json.dump({"providerInstances": {}}, open(nolegacy, "w"))
os.environ.pop("T3_DISPATCH_NO_SELF_SYNC", None)
for k in ("T3_ACP_MCP_NODE", "T3_ACP_MCP_ENDPOINT", "T3_ACP_MCP_AUTHORIZATION", "T3_ACP_MCP_ENTRYPOINT", "T3_ACP_MCP_CALL"):
    os.environ.pop(k, None)
assert core.mcp_registration_status(nolegacy) == {"registered": None, "source": "unverified:no_acp_env"}
os.environ.update({k: v for k, v in acp.items() if k != "T3_DISPATCH_NO_SELF_SYNC"})
def fake_registry(servers):
    with open(fake, "w") as f:
        f.write("#!/usr/bin/env python3\nimport json, sys\nassert sys.argv[1:3] == ['acp-mcp-call', 't3_mcp_servers_read']\n"
                f"print(json.dumps({{'content': [], 'isError': False, 'structuredContent': {{'servers': {servers!r}}}}}))\n")
fake_registry({})
assert core.mcp_registration_status(nolegacy) == {"registered": False, "source": "t3-registry"}
fake_registry({"t3-dispatch": {"enabled": True, "command": "/x/t3-dispatch-mcp"}})
assert core.mcp_registration_status(nolegacy) == {"registered": True, "source": "t3-registry"}
fake_registry({"t3-dispatch": {"enabled": False}})
assert core.mcp_registration_status(nolegacy)["registered"] is False
disabled_cfg = os.path.join(tmp, "settings-mcp-off.json")
json.dump({"mcpServers": {"t3-dispatch": {"enabled": False, "transport": {"type": "stdio", "command": "/x"}}}}, open(disabled_cfg, "w"))
assert core.mcp_registration_status(disabled_cfg) == {"registered": False, "source": "settings.json (disabled)"}
os.environ["T3_DISPATCH_NO_SELF_SYNC"] = "1"

# 11. Per-instance capabilities pruning: routing.toml models are filtered out for instances
#     present in t3_capabilities.json when absent from that instance's snapshot, while instances
#     absent from the snapshot keep their routing.toml expansion intact.
s11 = os.path.join(tmp, "settings11.json")
json.dump({
    "providerInstances": {
        "antigravity": {"driver": "antigravity", "enabled": True},
        "antigravity_slim": {"driver": "antigravity", "displayName": "AG Slim", "enabled": True},
        "antigravity_unsynced": {"driver": "antigravity", "displayName": "AG Unsynced", "enabled": True},
        "configured_off": {"driver": "claudeAgent", "enabled": False},
    }
}, open(s11, "w"))
core.save_capabilities_snapshot({"providers": [
    {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
     "models": [{"id": "gemini-helium"}, {"id": "gemini-4-neon"}]},
    {"providerInstanceId": "antigravity_slim", "driverKind": "antigravity", "canRunChildTask": True,
     "models": [{"id": "gemini-helium"}]},
    {"providerInstanceId": "unconfigured_off", "driverKind": "fx", "enabled": False, "canRunChildTask": False,
     "models": [{"id": "default"}]},
    {"providerInstanceId": "configured_off", "driverKind": "claude", "enabled": False, "canRunChildTask": False,
     "models": [{"id": "claude-sonnet-5-5"}]},
]}, state_dir=s10, t3_settings_path=s11)
reg11 = core.build_registered_models_catalog(state_dir=s10, t3_settings_path=s11)
by_inst11 = {}
for m in reg11["models"]:
    by_inst11.setdefault(m["instance_id"], set()).add(m["model_id"])
assert by_inst11["antigravity"] == {"gemini-helium", "gemini-4-neon"}, by_inst11["antigravity"]
assert by_inst11["antigravity_slim"] == {"gemini-helium"}, by_inst11["antigravity_slim"]
assert {"gemini-helium", "gemini-4-neon", "gemini-4-carbon"} <= by_inst11["antigravity_unsynced"], by_inst11["antigravity_unsynced"]
assert "unconfigured_off" not in by_inst11, by_inst11
assert by_inst11["configured_off"] == {"claude-sonnet-5-5"}, by_inst11.get("configured_off")
inst_map11 = {i["instance_id"]: i for i in reg11["instances"]}
assert inst_map11["antigravity_slim"]["model_count"] == 1, inst_map11["antigravity_slim"]
blocked_slim = call("dispatch_plan", {"caller_model": "antigravity:gemini-4-neon", "goal": "x",
                                      "user_directive": {"model": "antigravity_slim:gemini-4-neon"}},
                    extra_env={"T3_SETTINGS_PATH": s11})
assert blocked_slim["selected"]["key"] != "antigravity_slim:gemini-4-neon", blocked_slim
ok_slim = call("dispatch_plan", {"caller_model": "antigravity:gemini-4-neon", "goal": "x",
                                 "user_directive": {"model": "antigravity_slim:gemini-helium"}},
               extra_env={"T3_SETTINGS_PATH": s11})
assert ok_slim["delegation_blocked"] is False and ok_slim["selected"]["key"] == "antigravity_slim:gemini-helium", ok_slim
PYEOF
pass "user_directive precedence (uphill/caller/allowlist/snooze bypass, pinned retries, quota ask_user), batch plan, advisory staleness & ACP self-sync verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 11: Lifecycle — update keeps provider choice, uninstall keeps config, --purge backs up & wipes
# ---------------------------------------------------------------------------
banner "Suite 11: Lifecycle (update keeps orchestrator selection, uninstall/--purge, foreign links untouched)"
H11="$TMP_ROOT/home11"
UP11="$TMP_ROOT/upstream11.git"
SEED11="$TMP_ROOT/seed11"
mkdir -p "$H11/.t3/userdata" "$SEED11"
echo '{"providerInstances": {"antigravity": {"driver": "antigravity", "enabled": true}}}' > "$H11/.t3/userdata/settings.json"
# Snapshot the current working tree (incl. uncommitted edits) into a fake upstream.
tar -C "$REPO_ROOT" --exclude=.git --exclude=__pycache__ -cf - . | tar -C "$SEED11" -xf -
G11=(git -c user.email=t3@example.com -c user.name=T3 -c init.defaultBranch=main)
"${G11[@]}" -C "$SEED11" init -q
"${G11[@]}" -C "$SEED11" add -A
"${G11[@]}" -C "$SEED11" commit -q -m seed
git clone -q --bare "$SEED11" "$UP11"
git clone -q "$UP11" "$H11/.local/src/t3-dispatch"

env11() {
  env HOME="$H11" XDG_CONFIG_HOME="$H11/.config" XDG_DATA_HOME="$H11/.local/share" \
    T3_DISPATCH_HOME="$H11/.local/share/t3-dispatch" T3_DISPATCH_STATE_DIR="$H11/.config/t3-dispatch" \
    T3_DISPATCH_BIN_DIR="$H11/.local/bin" T3_SETTINGS_PATH="$H11/.t3/userdata/settings.json" "$@"
}
META11="$H11/.config/t3-dispatch/.install-meta.env"

env11 "$H11/.local/src/t3-dispatch/scripts/install.sh" --orchestrator-providers gemini >/dev/null
[[ -L "$H11/.gemini/config/skills/t3-dispatch" ]] || die "gemini skill link missing after install"
[[ ! -e "$H11/.agents/skills/t3-dispatch" ]] || die "agents should be isolated (gemini-only install)"
grep -q "^SOURCE_DIR=$H11/.local/src/t3-dispatch$" "$META11" || die "install meta missing SOURCE_DIR"
c_before="$(sed -n 's/^SOURCE_COMMIT=//p' "$META11")"

# Publish a new upstream commit, then update without re-specifying providers.
echo "# bump" >> "$SEED11/README.md"
"${G11[@]}" -C "$SEED11" commit -q -am bump
git -C "$SEED11" push -q "$UP11" HEAD:main
chk11="$(env11 "$H11/.local/bin/t3-dispatch" update --check)"
echo "$chk11" | grep -q "behind_upstream=1" || die "update --check missed upstream commit: $chk11"
upd11="$(env11 "$H11/.local/bin/t3-dispatch" update 2>&1)" || die "update failed: $upd11"
c_after="$(sed -n 's/^SOURCE_COMMIT=//p' "$META11")"
[[ -n "$c_after" && "$c_after" != "$c_before" ]] || die "SOURCE_COMMIT not advanced ($c_before -> $c_after)"
grep -q "^ORCH_PROVIDERS_RAW=gemini$" "$META11" || die "update reset orchestrator selection: $(cat "$META11")"
[[ ! -e "$H11/.agents/skills/t3-dispatch" ]] || die "update re-exposed skill to worker-only provider"
[[ -L "$H11/.gemini/config/skills/t3-dispatch" ]] || die "gemini skill link lost after update"

# Dry run must skip upstream pull (even when upstream is ahead) and preserve all installed artifacts.
echo "# bump-dry-run" >> "$SEED11/README.md"
"${G11[@]}" -C "$SEED11" commit -q -am bump-dry-run
git -C "$SEED11" push -q "$UP11" HEAD:main
before_dry_head="$(git -C "$H11/.local/src/t3-dispatch" rev-parse HEAD)"
before_dry_commit="$(sed -n 's/^SOURCE_COMMIT=//p' "$META11")"
before_dry_skill="$(sha256sum "$H11/.local/share/t3-dispatch/SKILL.md" | awk '{print $1}')"
dry_update="$(env11 "$H11/.local/bin/t3-dispatch" update --dry-run 2>&1)" || die "update --dry-run failed: $dry_update"
[[ "$(git -C "$H11/.local/src/t3-dispatch" rev-parse HEAD)" == "$before_dry_head" ]] || die "update --dry-run pulled upstream commit"
[[ "$(sed -n 's/^SOURCE_COMMIT=//p' "$META11")" == "$before_dry_commit" ]] || die "update --dry-run mutated install metadata"
[[ "$(sha256sum "$H11/.local/share/t3-dispatch/SKILL.md" | awk '{print $1}')" == "$before_dry_skill" ]] || die "update --dry-run changed runtime"
echo "$dry_update" | grep -q '\[dry-run\]' || die "update --dry-run did not reach install.sh"
if echo "$dry_update" | grep -Eq '==> Updated t3-dispatch|==> Running doctor'; then
  die "update --dry-run emitted non-dry-run banners: $dry_update"
fi

# Custom paths stored in install metadata survive updates when environment overrides are absent.
RCUSTOM="$H11/custom/runtime"
BCUSTOM="$H11/custom/bin"
env11 env T3_DISPATCH_HOME="$RCUSTOM" T3_DISPATCH_BIN_DIR="$BCUSTOM" \
  "$H11/.local/src/t3-dispatch/scripts/install.sh" --orchestrator-providers gemini >/dev/null
custom_update="$(env HOME="$H11" XDG_CONFIG_HOME="$H11/.config" XDG_DATA_HOME="$H11/.local/share" \
  T3_SETTINGS_PATH="$H11/.t3/userdata/settings.json" "$BCUSTOM/t3-dispatch" update 2>&1)" || die "custom-path update failed: $custom_update"
grep -q "^RUNTIME_DIR=$RCUSTOM$" "$META11" || die "update lost custom RUNTIME_DIR"
grep -q "^BIN_DIR=$BCUSTOM$" "$META11" || die "update lost custom BIN_DIR"
[[ "$(readlink "$BCUSTOM/t3-dispatch")" == "$RCUSTOM/bin/t3-dispatch" && -f "$RCUSTOM/SKILL.md" ]] || die "custom-path update did not install to recorded paths"
[[ "$(git -C "$H11/.local/src/t3-dispatch" rev-parse HEAD)" != "$before_dry_head" ]] || die "real update after dry-run did not pull pending upstream commit"
# Restore the suite's original paths before the uninstall assertions below.
env11 "$H11/.local/src/t3-dispatch/scripts/install.sh" --orchestrator-providers gemini >/dev/null

# A foreign symlink at a skill path must survive uninstall.
mkdir -p "$H11/.agents/skills" "$TMP_ROOT/foreign11"
ln -s "$TMP_ROOT/foreign11" "$H11/.agents/skills/t3-dispatch"
dry11="$(env11 "$H11/.local/bin/t3-dispatch" uninstall --dry-run)"
[[ -d "$H11/.local/share/t3-dispatch" ]] || die "--dry-run removed the runtime"
echo "$dry11" | grep -q "\[dry-run\] rm -rf $H11/.local/share/t3-dispatch" || die "--dry-run plan incomplete: $dry11"
if env11 "$H11/.local/bin/t3-dispatch" uninstall </dev/null >/dev/null 2>&1; then
  die "non-interactive uninstall without --yes must refuse"
fi
env11 "$H11/.local/bin/t3-dispatch" uninstall --yes >/dev/null
for p in .local/share/t3-dispatch .local/share/t3-dispatch-audit .local/bin/t3-dispatch .local/bin/t3-dispatch-mcp \
         .gemini/config/skills/t3-dispatch .gemini/config/skills/t3-dispatch-audit; do
  [[ ! -e "$H11/$p" && ! -L "$H11/$p" ]] || die "uninstall left $p behind"
done
[[ "$(readlink "$H11/.agents/skills/t3-dispatch")" == "$TMP_ROOT/foreign11" ]] || die "uninstall removed a foreign symlink"
[[ -f "$H11/.config/t3-dispatch/routing.toml" ]] || die "plain uninstall must keep personal config"
[[ -d "$H11/.local/src/t3-dispatch/.git" ]] || die "uninstall must not touch the source checkout"
rm -f "$H11/.agents/skills/t3-dispatch"

# Reinstall with multi-agent user rules (gemini, codex 0600, opencode, claude) -> verify preservation, OpenCode prefix & clean --purge strip.
mkdir -p "$H11/.codex" "$H11/.config/opencode" "$H11/.claude"
printf '<!-- CODEGRAPH_START -->\nuser codex rule\n<!-- CODEGRAPH_END -->\n' > "$H11/.codex/AGENTS.md"
chmod 600 "$H11/.codex/AGENTS.md"
printf '# user opencode header\n' > "$H11/.config/opencode/AGENTS.md"
env11 "$H11/.local/src/t3-dispatch/scripts/install.sh" --orchestrator-providers gemini,codex,opencode >/dev/null
[[ -L "$H11/.gemini/config/skills/t3-dispatch" && -L "$H11/.agents/skills/t3-dispatch" && -L "$H11/.config/opencode/skills/t3-dispatch" ]] \
  || die "multi-agent skill links missing (gemini/agents/opencode)"
grep -q "<!-- T3_DISPATCH_START -->" "$H11/.gemini/GEMINI.md" || die "gemini rule missing"
grep -q "user codex rule" "$H11/.codex/AGENTS.md" && grep -q "<!-- T3_DISPATCH_START -->" "$H11/.codex/AGENTS.md" \
  || die "codex AGENTS.md user content or managed block missing"
[[ "$(stat -c '%a' "$H11/.codex/AGENTS.md")" == "600" ]] || die "codex AGENTS.md 0600 permissions not preserved"
grep -q "t3-dispatch_dispatch_plan" "$H11/.config/opencode/AGENTS.md" || die "opencode prefix note missing in AGENTS.md"
[[ ! -e "$H11/.claude/CLAUDE.md" ]] || die "claude was excluded and must stay untouched"

# Switch back to kept selection test (re-run without --orchestrator-providers reuses gemini,codex,opencode) then --purge wipes & strips cleanly.
env11 "$H11/.local/src/t3-dispatch/scripts/install.sh" >/dev/null
[[ -L "$H11/.config/opencode/skills/t3-dispatch" ]] || die "reinstall did not reuse kept orchestrator selection"
env11 "$H11/.local/bin/t3-dispatch" uninstall --yes --purge >/dev/null
[[ ! -e "$H11/.gemini/GEMINI.md" ]] || die "managed-only GEMINI.md was not removed on uninstall"
[[ -f "$H11/.codex/AGENTS.md" ]] && grep -q "user codex rule" "$H11/.codex/AGENTS.md" && ! grep -q "T3_DISPATCH_START" "$H11/.codex/AGENTS.md" \
  || die "uninstall failed to strip block while preserving user codex AGENTS.md"
[[ "$(stat -c '%a' "$H11/.codex/AGENTS.md")" == "600" ]] || die "uninstall altered codex AGENTS.md permissions"
[[ -f "$H11/.config/opencode/AGENTS.md" ]] && ! grep -q "T3_DISPATCH_START" "$H11/.config/opencode/AGENTS.md" \
  || die "uninstall failed to strip block from opencode AGENTS.md"
[[ ! -e "$H11/.config/opencode/skills/t3-dispatch" ]] || die "uninstall left opencode skill link"
[[ ! -e "$H11/.config/t3-dispatch" ]] || die "--purge left state dir"
[[ ! -e "$H11/.local/share/t3-dispatch" && ! -e "$H11/.local/bin/t3-dispatch" ]] || die "--purge left runtime"
ls "$H11"/t3-dispatch-state-*.tar.gz >/dev/null 2>&1 || die "--purge did not write a state backup"
tar -tzf "$H11"/t3-dispatch-state-*.tar.gz | grep -q "t3-dispatch/routing.toml" || die "backup missing routing.toml"
pass "update (ff pull, --check/--dry-run, selection and custom paths kept), uninstall & --purge verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 12: P0+P1 Orchestration Upgrades (Spec-Compliance Review, Batch Collision/Freeze,
#           Fail-Log & Doom-Loop Detection, RCA Artifact Bypass, Edit Budgets & Domain/Subtraction Telemetry)
# ---------------------------------------------------------------------------
banner "Suite 12: P0+P1 upgrades (contract review, batch freeze/collisions, fail-log/doom-loop, RCA artifacts, Bayesian domain & subtraction)"
S12="$TMP_ROOT/state12"
cp -r "$H1/.config/t3-dispatch" "$S12"
rm -f "$S12/telemetry/outcomes.jsonl" "$S12/telemetry/reviews.jsonl"
REPO12="$TMP_ROOT/repo12"
mkdir -p "$REPO12/src/auth" "$REPO12/src/mod_a" "$REPO12/src/mod_b" "$REPO12/tests"
git -C "$REPO12" init -q
git -C "$REPO12" config user.email "t3@example.com"
git -C "$REPO12" config user.name "T3"
echo "export interface SharedContract { id: string; }" > "$REPO12/src/types.ts"
echo "export function login(u: string) { return u.length > 0; }" > "$REPO12/src/auth/login.ts"
echo "export const a = 1;" > "$REPO12/src/mod_a/a.ts"
echo "export const b = 1;" > "$REPO12/src/mod_b/b.ts"
git -C "$REPO12" add . && git -C "$REPO12" commit -q -m init

HOME="$H1" python3 - "$H1" "$S12" "$REPO12" <<'PYEOF'
import json, os, subprocess, sys

h1, s12, repo = sys.argv[1:4]
env = dict(os.environ)
env.update({
    "HOME": h1,
    "T3_DISPATCH_HOME": f"{h1}/.local/share/t3-dispatch",
    "T3_DISPATCH_STATE_DIR": s12,
    "T3_SETTINGS_PATH": f"{h1}/.t3/userdata/settings.json",
})
env.pop("BASH_ENV", None)
mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"
cli_bin = f"{h1}/.local/bin/t3-dispatch"

def call(tname, targs, now_iso=""):
    e = dict(env)
    if now_iso:
        e["T3_DISPATCH_NOW_ISO"] = now_iso
    p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=e)
    p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tname, "arguments": targs}}) + "\n").encode())
    p.stdin.flush()
    resp = json.loads(p.stdout.readline().decode())
    p.stdin.close()
    p.wait(timeout=10)
    return json.loads(resp["result"]["content"][0]["text"])

def w(rel, txt):
    with open(os.path.join(repo, rel), "w") as f:
        f.write(txt)

def ticket(tid):
    with open(f"{s12}/tickets/{tid}.json") as f:
        return json.load(f)

T3 = "codex:gpt-6.3-astra"

# 1. P0.1 + P1.5: Task Contract (acceptance_criteria, non_goals, frozen_globs) + Edit Turn Budget + Spec-Compliance Review Bundle
p_auth = call("dispatch_plan", {
    "caller_model": T3,
    "goal": "Reject empty and whitespace-only usernames in login()",
    "mode": "edit",
    "role": "BUILDER",
    "domain": "auth-security",
    "anchors": ["src/auth/login.ts:1"],
    "allow_globs": ["src/auth/**", "tests/**"],
    "frozen_globs": ["src/types.ts"],
    "acceptance_criteria": ["login('   ') returns false", "Add unit test in tests/login.test.ts"],
    "non_goals": ["Do not modify SharedContract in src/types.ts"],
    "repo_path": repo,
}, now_iso="2026-12-20T10:00:00Z")
brief = p_auth["delegate_task_args"]["task"]
assert "## Acceptance Criteria" in brief and "login('   ') returns false" in brief, brief
assert "## Non-Goals (Out of Scope)" in brief and "Do not modify SharedContract" in brief, brief
assert "Frozen contract (read-only)" in brief and "src/types.ts" in brief, brief
assert "## Execution Discipline" in brief and "Ambiguity stop" in brief and "tool rounds" not in brief, brief

# Touching a frozen contract file MUST fail Stage-1 with FAIL_SCOPE!
w("src/types.ts", "export interface SharedContract { id: number; }\n")
v_frozen = call("dispatch_verify", {"task_id": p_auth["task_id"], "repo_path": repo}, now_iso="2026-12-20T10:00:20Z")
assert v_frozen["passed"] is False and v_frozen["stage1_status"] == "FAIL_SCOPE" and "denied_path:src/types.ts" in v_frozen["summary"], v_frozen
w("src/types.ts", "export interface SharedContract { id: string; }\n")

# Clean edit on sensitive auth path -> triggers Stage-2 bundle containing Section 0 Locked Task Contract + Spec Compliance Mandate + worker_elapsed_s=45!
w("src/auth/login.ts", "export function login(u: string) { return u.trim().length > 0; }\n")
w("tests/login.test.ts", "expect(login('   ')).toBe(false);\n")
v_auth = call("dispatch_verify", {"task_id": p_auth["task_id"], "repo_path": repo}, now_iso="2026-12-20T10:00:45Z")
assert v_auth["passed"] is True and v_auth["needs_alt_review"] is True, v_auth
assert v_auth["worker_elapsed_s"] == 45, v_auth
bundle_txt = open(v_auth["review_bundle_path"]).read()
assert "## 0. Locked Task Contract (Spec-Compliance Reference)" in bundle_txt, bundle_txt
assert "Reject empty and whitespace-only usernames" in bundle_txt and "login('   ') returns false" in bundle_txt, bundle_txt
assert "Do not modify SharedContract" in bundle_txt and "Spec Compliance" in bundle_txt, bundle_txt

subprocess.check_call(["git", "-C", repo, "add", "."], stdout=subprocess.DEVNULL)
subprocess.check_call(["git", "-C", repo, "commit", "-q", "-m", "auth fix"], stdout=subprocess.DEVNULL)

# 2. P0.2: plan_batch collision detection, auto mutual-exclusion, frozen_globs, merge_guidance & dirty-anchor worktree warning
w("src/mod_a/a.ts", "export const a = 999;\n")  # uncommitted dirty anchor!
b_bad = call("dispatch_plan", {
    "caller_model": T3, "repo_path": repo,
    "tasks": [
        {"goal": "Edit auth A", "allow_globs": ["src/auth/**"]},
        {"goal": "Edit auth B", "allow_globs": ["src/auth/login.ts"]},
        {"goal": "Unscoped edit C"},
    ],
})
ctypes = {c["type"] for c in b_bad["scope_conflicts"]}
assert "scope_overlap" in ctypes and "unscoped_parallel_edit" in ctypes, b_bad["scope_conflicts"]

b_ok = call("dispatch_plan", {
    "caller_model": T3, "repo_path": repo,
    "frozen_globs": ["src/types.ts"],
    "tasks": [
        {"goal": "Update mod_a", "anchors": ["src/mod_a/a.ts:1"], "allow_globs": ["src/mod_a/**"]},
        {"goal": "Update mod_b", "anchors": ["src/mod_b/b.ts:1"], "allow_globs": ["src/mod_b/**"]},
    ],
})
assert b_ok["batch_id"].startswith("t3b-") and b_ok["scope_conflicts"] == [], b_ok
assert len(b_ok["merge_guidance"]["recommended_merge_order"]) == 2, b_ok["merge_guidance"]
t_a, t_b = ticket(b_ok["plans"][0]["task_id"]), ticket(b_ok["plans"][1]["task_id"])
assert "src/mod_b/**" in t_a["deny_globs"] and "src/types.ts" in t_a["deny_globs"], t_a["deny_globs"]
assert "src/mod_a/**" in t_b["deny_globs"] and "src/types.ts" in t_b["deny_globs"], t_b["deny_globs"]
assert b_ok["plans"][0]["worktree_dirty_anchors"] == ["src/mod_a/a.ts"] and "worktree_warning" in b_ok["plans"][0], b_ok["plans"][0]
assert "worktree_dirty_anchors" not in b_ok["plans"][1], b_ok["plans"][1]
w("src/mod_a/a.ts", "export const a = 1;\n")

# 3. P0.3 + P1.4: Fail-log pointer, tail-preserved excerpt, state-delta doom-loop detection & RCA artifact handoff
noisy_fail_cmd = "python3 -c 'import sys; [print(f\"noise line {i} \" + \"x\"*40) for i in range(40)]; print(\"ASSERTION_TAIL_MARKER_XYZ\"); sys.exit(1)'"
p_cmd1 = call("dispatch_plan", {
    "caller_model": T3, "goal": "Make mod_a pass noisy check", "mode": "edit", "role": "BUILDER",
    "allow_globs": ["src/mod_a/**"], "verify_cmds": [noisy_fail_cmd], "repo_path": repo,
})
w("src/mod_a/a.ts", "export const a = 2;\n")
v_cmd1 = call("dispatch_verify", {"task_id": p_cmd1["task_id"], "repo_path": repo})
assert v_cmd1["passed"] is False and v_cmd1["stage1_status"] == "FAIL_CMD", v_cmd1
assert v_cmd1["fail_log_path"] and os.path.isfile(v_cmd1["fail_log_path"]), v_cmd1
assert "ASSERTION_TAIL_MARKER_XYZ" in open(v_cmd1["fail_log_path"]).read()
e_cmd1 = v_cmd1["escalation_plan"]
assert e_cmd1["action"] == "retry" and "ASSERTION_TAIL_MARKER_XYZ" in e_cmd1["next_plan_args"]["goal"], e_cmd1
assert v_cmd1["fail_log_path"] in e_cmd1["next_plan_args"]["goal"], e_cmd1

# Attempt 2 makes an ineffective edit and repeats the exact same failure -> doom_loop_detected + FORCED PERSPECTIVE SHIFT + DEEP_RCA with auto artifact_path!
p_cmd2 = call("dispatch_plan", e_cmd1["next_plan_args"])
w("src/mod_a/a.ts", "export const a = 3;\n")
v_cmd2 = call("dispatch_verify", {"task_id": p_cmd2["task_id"], "repo_path": repo})
e_cmd2 = v_cmd2["escalation_plan"]
assert e_cmd2["action"] == "cancel_and_rca" and e_cmd2.get("doom_loop_detected") is True, e_cmd2
assert "FORCED PERSPECTIVE SHIFT" in e_cmd2["next_plan_args"]["goal"], e_cmd2

p_rca = call("dispatch_plan", e_cmd2["next_plan_args"])
art_path = p_rca.get("artifact_path", "")
assert art_path and "/.git/t3-dispatch/artifacts/" in art_path and art_path in p_rca["delegate_task_args"]["task"], p_rca
with open(art_path, "w") as af:
    af.write("# RCA Findings\n- Root cause at src/mod_a/a.ts:1\n")
v_rca = call("dispatch_verify", {"task_id": p_rca["task_id"], "repo_path": repo})
assert v_rca["passed"] is True and v_rca["rca_artifact_path"] == art_path and v_rca["artifact_bytes"] > 10, v_rca
assert f"Read prior RCA artifact first: `{art_path}`" in v_rca["resume_plan_args"]["goal"], v_rca["resume_plan_args"]

# 4. P1.6: Bayesian domain-aware routing + First-Pass/Unit-Economics + Weekly Harness Subtraction candidate
ledger_p = os.path.join(s12, "telemetry", "outcomes.jsonl")
os.makedirs(os.path.dirname(ledger_p), exist_ok=True)
with open(ledger_p, "w") as lf:
    for i in range(6):
        lf.write(json.dumps({
            "ts": "2026-12-20T09:00:00Z", "task_id": f"t-pass-{i}", "root_task_id": f"t-pass-{i}", "attempt": 1,
            "repo": "repo12", "model": "gpt-6.3-astra", "channel": "t3-subscriptions", "effort": "high",
            "domain": "ts-frontend", "mode": "edit", "files_changed": 1, "lines_added": 5, "lines_deleted": 1,
            "turns": 3, "ctx_k": 20, "http_429": 0, "cmd_count": 1, "duration_s": 1, "worker_elapsed_s": 60,
            "stage1": "PASS", "exit_code": 0, "detail": "ok", "needs_alt_review": False, "risk_reasons": "none",
        }) + "\n")
    # Domain-specific divergence in rust-async: astra fails 5/5 while gpt-6.1-sol passes 5/5!
    for i in range(5):
        lf.write(json.dumps({
            "ts": "2026-12-20T09:10:00Z", "task_id": f"t-ra-fail-{i}", "root_task_id": f"t-ra-fail-{i}", "attempt": 1,
            "repo": "repo12", "model": "gpt-6.3-astra", "channel": "t3-subscriptions", "effort": "high",
            "domain": "rust-async", "mode": "edit", "files_changed": 1, "lines_added": 5, "lines_deleted": 1,
            "turns": 5, "ctx_k": 20, "http_429": 0, "cmd_count": 1, "duration_s": 1, "worker_elapsed_s": 90,
            "stage1": "FAIL_CMD", "exit_code": 4, "detail": "cmd_1_exit_1", "needs_alt_review": False, "risk_reasons": "none",
        }) + "\n")
        lf.write(json.dumps({
            "ts": "2026-12-20T09:15:00Z", "task_id": f"t-ra-pass-{i}", "root_task_id": f"t-ra-pass-{i}", "attempt": 1,
            "repo": "repo12", "model": "gpt-6.1-sol", "channel": "t3-subscriptions", "effort": "high",
            "domain": "rust-async", "mode": "edit", "files_changed": 1, "lines_added": 5, "lines_deleted": 1,
            "turns": 4, "ctx_k": 20, "http_429": 0, "cmd_count": 1, "duration_s": 1, "worker_elapsed_s": 50,
            "stage1": "PASS", "exit_code": 0, "detail": "ok", "needs_alt_review": False, "risk_reasons": "none",
        }) + "\n")

p_dom = call("dispatch_plan", {
    "caller_model": T3, "goal": "Fix tokio channel deadlock", "mode": "edit", "role": "BUILDER",
    "domain": "rust-async", "repo_path": repo,
}, now_iso="2026-12-20T10:30:00Z")
assert p_dom["selected"]["model"] == "gpt-6.1-sol", f"Expected domain-aware Bayesian routing to pick gpt-6.1-sol over failing astra, got {p_dom['selected']}"

# Verify weekly digest surfaces 1st-Pass%, Avg Wall, Chain Unit Economics & [SUBTRACT_CANDIDATE] for gpt-6.1-sol (5/5 = 100%, 0 scope/shortcut fails)
wk = subprocess.check_output([cli_bin, "weekly", "--state-dir", s12, "--now", "2026-12-20T11:00:00Z"], env=env, text=True)
assert "1st-Pass%" in wk and "Avg Wall" in wk and "Chain Unit Economics" in wk, wk
assert "[SUBTRACT_CANDIDATE]" in wk and "gpt61-sol-review-evidence" in wk, wk

# 5. Anti-over-delegation soft advisory: fires for localized T3 non-parallel edit, suppressed for user_directive/parallel/wide/read_only/T2
adv_hit = call("dispatch_plan", {
    "caller_model": T3, "goal": "Fix typo in a.ts", "mode": "edit",
    "anchors": ["src/mod_a/a.ts:1"], "allow_globs": ["src/mod_a/a.ts"], "repo_path": repo,
})
assert adv_hit["delegation_blocked"] is False and adv_hit.get("direct_edit_recommended") is True and "delegation_advisory" in adv_hit, adv_hit

adv_ud = call("dispatch_plan", {
    "caller_model": T3, "goal": "Fix typo in a.ts", "mode": "edit",
    "anchors": ["src/mod_a/a.ts:1"], "allow_globs": ["src/mod_a/a.ts"], "repo_path": repo,
    "user_directive": {"model": "codex:gpt-6.1-sol"},
})
assert "direct_edit_recommended" not in adv_ud, adv_ud

adv_wide = call("dispatch_plan", {
    "caller_model": T3, "goal": "Refactor module", "mode": "edit",
    "anchors": ["src/mod_a/a.ts:1"], "allow_globs": ["src/mod_a/**"], "repo_path": repo,
})
assert "direct_edit_recommended" not in adv_wide, adv_wide

adv_par = call("dispatch_plan", {
    "caller_model": T3, "goal": "Edit in parallel", "mode": "edit", "parallel": True,
    "anchors": ["src/mod_a/a.ts:1"], "allow_globs": ["src/mod_a/a.ts"], "repo_path": repo,
})
assert "direct_edit_recommended" not in adv_par, adv_par

adv_ro = call("dispatch_plan", {
    "caller_model": T3, "goal": "Inspect a.ts", "mode": "read_only",
    "anchors": ["src/mod_a/a.ts:1"], "repo_path": repo,
})
assert "direct_edit_recommended" not in adv_ro and adv_ro.get("native_fast_path_recommended") is True, adv_ro

adv_t2 = call("dispatch_plan", {
    "caller_model": "codex:gpt-6.1-sol", "goal": "Fix typo in a.ts", "mode": "edit",
    "anchors": ["src/mod_a/a.ts:1"], "allow_globs": ["src/mod_a/a.ts"], "repo_path": repo,
})
assert adv_t2.get("direct_edit_recommended") is True, adv_t2

# 6. infer_role_slot: read-only screenshot/computer-use/GUI checks route to VISUAL_DATA without false-matching "guide"
sys.path.insert(0, f"{h1}/.local/share/t3-dispatch/lib")
import t3_dispatch_core as core
assert core.infer_role_slot("Inspect login UI screenshot", mode="read_only") == "VISUAL_DATA"
assert core.infer_role_slot("Run computer use smoke check on settings", mode="read_only") == "VISUAL_DATA"
assert core.infer_role_slot("Check desktop GUI layout", mode="read_only") == "VISUAL_DATA"
assert core.infer_role_slot("Automate desktop login flow", mode="edit") == "VISUAL_DATA"
assert core.infer_role_slot("Scan user guide docs for typos", mode="read_only") == "SCANNER"
assert core.infer_role_slot("Security audit of desktop IPC", mode="read_only") == "DEEP_RCA"
assert core.infer_role_slot("Map entire desktop repo architecture", mode="read_only") == "DEEP_RCA"
assert core.infer_role_slot("Map entire desktop repo", mode="read_only") == "MAPPER"
assert core.infer_role_slot("Diagnose flaky auth test regression", mode="read_only") == "DEEP_RCA"
assert core.infer_role_slot("排查偶发死锁与内存泄漏根因", mode="read_only") == "DEEP_RCA"
assert core.infer_role_slot("梳理全仓数据流与模块关系", mode="read_only") == "MAPPER"
assert core.infer_role_slot("检查登录页截图布局", mode="read_only") == "VISUAL_DATA"
assert core.infer_role_slot("调研对比主流异步运行时官方文档", mode="read_only") == "SCANNER"
assert core.infer_role_slot("Run codemod across 12 modules", mode="edit", anchors=["a", "b", "c", "d"]) == "SCANNER"
assert core.infer_role_slot("Implement OAuth PKCE flow + tests", mode="edit") == "BUILDER"

# 7. Multi-instance premium tie-breaking for bare preferred_model & Stage-2 cross-family critics
import shutil, tempfile
with tempfile.TemporaryDirectory() as tmp_prem:
    s_prem = os.path.join(tmp_prem, "settings_prem.json")
    st_prem = os.path.join(tmp_prem, "state_prem")
    shutil.copytree(f"{h1}/.config/t3-dispatch", st_prem, ignore=shutil.ignore_patterns("tickets", "backups"))
    json.dump({
        "providerInstances": {
            "antigravity": {"driver": "antigravity", "displayName": "Antigravity", "enabled": True},
            "antigravity_shared": {"driver": "antigravity", "displayName": "Antigravity-Shared", "enabled": True},
            "codex": {"driver": "codex", "displayName": "Codex", "enabled": True},
        }
    }, open(s_prem, "w"))
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-4-carbon"}, {"id": "gemini-helium"}]},
        {"providerInstanceId": "antigravity_shared", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-4-carbon"}, {"id": "gemini-helium"}]},
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra"}, {"id": "gpt-6.1-sol"}]},
    ]}, state_dir=st_prem, t3_settings_path=s_prem)
    core.set_instance_subscription("antigravity", "standard", state_dir=st_prem)
    core.set_instance_subscription("antigravity_shared", "premium", state_dir=st_prem)

    p_bare = core.plan_and_lock_task(
        caller_model="antigravity_shared:gemini-4-carbon", goal="Inspect auth flow", mode="read_only",
        preferred_model="gemini-4-neon", state_dir=st_prem, runtime_dir=f"{h1}/.local/share/t3-dispatch",
        t3_settings_path=s_prem,
    )
    assert p_bare["selected"]["key"] == "antigravity_shared:gemini-4-neon", p_bare["selected"]

    p_exact = core.plan_and_lock_task(
        caller_model="antigravity_shared:gemini-4-carbon", goal="Inspect auth flow", mode="read_only",
        preferred_model="antigravity:gemini-4-neon", state_dir=st_prem, runtime_dir=f"{h1}/.local/share/t3-dispatch",
        t3_settings_path=s_prem,
    )
    assert p_exact["selected"]["key"] == "antigravity:gemini-4-neon", p_exact["selected"]

    p_rev = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra", goal="Harden login check", mode="edit", role="BUILDER",
        allow_globs=["src/auth/**"], repo_path=repo, state_dir=st_prem,
        runtime_dir=f"{h1}/.local/share/t3-dispatch", t3_settings_path=s_prem,
    )
    w("src/auth/login.ts", "export function login(u: string) { return Boolean(u && u.trim()); }\n")
    v_rev = core.verify_locked_task(
        task_id=p_rev["task_id"], repo_path=repo, state_dir=st_prem,
        runtime_dir=f"{h1}/.local/share/t3-dispatch", t3_settings_path=s_prem,
    )
    assert v_rev["passed"] is True and v_rev["needs_alt_review"] is True, v_rev
    assert v_rev["alt_reviewer"]["key"] == "antigravity_shared:gemini-4-neon", v_rev["alt_reviewer"]
    assert v_rev["alt_review_delegate_task_args"]["target"]["providerInstanceId"] == "antigravity_shared", v_rev["alt_review_delegate_task_args"]
    subprocess.check_call(["git", "-C", repo, "checkout", "--", "src/auth/login.ts"], stdout=subprocess.DEVNULL)
PYEOF
pass "P0+P1 upgrades (contract review, batch freeze/collisions, fail-log/doom-loop, RCA artifacts, Bayesian domain & subtraction) verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 13: Two-Layer Independent Routing & Explicit Provider Priority (Core, MCP, CLI, Staged JSON)
# ---------------------------------------------------------------------------
banner "Suite 13: Two-layer independent routing & explicit provider priority (plan, preferred, user_directive, Stage-2 critics, failover, CLI/MCP)"
HOME="$H1" python3 - "$H1" "$REPO12" <<'PYEOF'
import json, os, shutil, subprocess, sys, tempfile

h1, repo = sys.argv[1], sys.argv[2]
sys.path.insert(0, f"{h1}/.local/share/t3-dispatch/lib")
import t3_dispatch_core as core

rdir = f"{h1}/.local/share/t3-dispatch"
cli_bin = f"{h1}/.local/bin/t3-dispatch"
mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"

with tempfile.TemporaryDirectory() as tmp13:
    s13 = os.path.join(tmp13, "state13")
    st_json = os.path.join(tmp13, "settings13.json")
    shutil.copytree(f"{h1}/.config/t3-dispatch", s13, ignore=shutil.ignore_patterns("tickets", "backups", "telemetry"))
    os.makedirs(os.path.join(s13, "telemetry"), exist_ok=True)
    # Remove any leftover quota-state from H1 so Suite 13 starts clean
    qfile = os.path.join(s13, "quota-state.json")
    if os.path.exists(qfile):
        os.unlink(qfile)

    json.dump({
        "providerInstances": {
            "antigravity": {"driver": "antigravity", "displayName": "Antigravity", "enabled": True},
            "antigravity_shared": {"driver": "antigravity", "displayName": "Antigravity-Shared", "enabled": True},
            "codex": {"driver": "codex", "displayName": "Codex", "enabled": True},
            "codex_alt": {"driver": "codex", "displayName": "Codex-Alt", "enabled": True},
        }
    }, open(st_json, "w"))

    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-4-carbon"}, {"id": "gemini-4-hydrogen"}]},
        {"providerInstanceId": "antigravity_shared", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-4-carbon"}]},
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra"}, {"id": "gpt-6.1-sol"}]},
        {"providerInstanceId": "codex_alt", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra"}, {"id": "gpt-6.1-sol"}]},
    ]}, state_dir=s13, t3_settings_path=st_json)

    # 1. set_instance_priority validation, clearing modes, and preservation across snooze/subscription writes
    r_set = core.set_instance_priority("codex_alt", 10, state_dir=s13)
    assert r_set == {"instance_id": "codex_alt", "instance_priority": 10, "priority_customized": True}, r_set
    for bad_val in (0, -1, 1000, "0", "1000", "abc", True, False):
        try:
            core.set_instance_priority("codex_alt", bad_val, state_dir=s13)
            raise AssertionError(f"Expected ValueError for priority={bad_val!r}")
        except ValueError:
            pass

    # Preservation across snooze, unsnooze, and subscription writes
    core.set_instance_subscription("codex", "premium", state_dir=s13)
    core.set_instance_subscription("codex_alt", "standard", state_dir=s13)
    core.set_quota_snooze("antigravity", reset_in="2h", state_dir=s13)
    core.clear_quota_snooze("antigravity", state_dir=s13)
    qs_after = core.load_quota_state(state_dir=s13)
    assert qs_after["priorities"].get("codex_alt") == 10, qs_after

    # Clearing via None / '' / 'clear' / 'reset' / 'default'
    for clr_val in (None, "", "clear", "reset", "default"):
        core.set_instance_priority("codex_alt", 25, state_dir=s13)
        r_clr = core.set_instance_priority("codex_alt", clr_val, state_dir=s13)
        assert r_clr == {"instance_id": "codex_alt", "instance_priority": 100, "priority_customized": False}, (clr_val, r_clr)

    # _validate_staged_json_file checks on quota-state.json priorities
    staged_q = os.path.join(tmp13, "quota-state.json")
    json.dump({"subscriptions": {"codex": "premium"}, "priorities": {"codex_alt": 10}, "snoozes": {}}, open(staged_q, "w"))
    core._validate_staged_json_file("quota-state.json", staged_q)
    for bad_prios in ({"codex_alt": 0}, {"codex_alt": 1000}, {"codex_alt": True}, {"codex_alt": "10"}, ["bad"]):
        json.dump({"subscriptions": {}, "priorities": bad_prios, "snoozes": {}}, open(staged_q, "w"))
        try:
            core._validate_staged_json_file("quota-state.json", staged_q)
            raise AssertionError(f"Expected validation failure for priorities={bad_prios!r}")
        except ValueError:
            pass

    # 2. Layer 1 / Layer 2 Independence:
    # antigravity_shared is premium + priority 1, while codex/codex_alt host BUILDER primary gpt-6.3-astra (standard/premium).
    # Layer 1 MUST still pick gpt-6.3-astra (no premium/priority leakage across models);
    # Layer 2 MUST pick codex_alt (priority 10) over codex (premium, default 100, alphabetically earlier).
    core.set_instance_subscription("antigravity", "standard", state_dir=s13)
    core.set_instance_subscription("antigravity_shared", "premium", state_dir=s13)
    core.set_instance_priority("antigravity_shared", 1, state_dir=s13)
    core.set_instance_subscription("codex", "premium", state_dir=s13)
    core.set_instance_subscription("codex_alt", "standard", state_dir=s13)
    core.set_instance_priority("codex_alt", 10, state_dir=s13)

    p_indep = core.plan_and_lock_task(
        caller_model="antigravity_shared:gemini-4-carbon", goal="Implement OAuth PKCE handler",
        mode="edit", role="BUILDER", state_dir=s13, runtime_dir=rdir, t3_settings_path=st_json,
    )
    assert p_indep["selected"]["model"] == "gpt-6.3-astra", f"Layer 1 leaked priority/premium across models: {p_indep['selected']}"
    assert p_indep["selected"]["key"] == "codex_alt:gpt-6.3-astra", f"Layer 2 failed explicit priority over premium/alpha: {p_indep['selected']}"
    assert p_indep["selected"]["instance_priority"] == 10, p_indep["selected"]

    # 3. Within-model failover on snooze: snooze codex_alt -> still selects gpt-6.3-astra, failing over to codex!
    core.set_quota_snooze("codex_alt", reset_in="5h", state_dir=s13)
    p_failover = core.plan_and_lock_task(
        caller_model="antigravity_shared:gemini-4-carbon", goal="Implement OAuth PKCE handler",
        mode="edit", role="BUILDER", state_dir=s13, runtime_dir=rdir, t3_settings_path=st_json,
    )
    assert p_failover["selected"]["model"] == "gpt-6.3-astra", p_failover["selected"]
    assert p_failover["selected"]["key"] == "codex:gpt-6.3-astra", f"Expected within-model failover to codex, got {p_failover['selected']}"
    core.clear_quota_snooze("codex_alt", state_dir=s13)

    # 4. Explicit provider priority across bare preferred_model, exact preferred_model, user_directive, caller & top_orchestrators, and Stage-2 critics
    core.set_instance_priority("antigravity", 5, state_dir=s13)
    core.set_instance_priority("antigravity_shared", 50, state_dir=s13)

    # Bare preferred_model -> antigravity (P5 standard) beats antigravity_shared (P50 premium)
    p_bare = core.plan_and_lock_task(
        caller_model="gemini-4-carbon", goal="Inspect auth flow", mode="read_only",
        preferred_model="gemini-4-neon", state_dir=s13, runtime_dir=rdir, t3_settings_path=st_json,
    )
    assert p_bare["caller_model"] == "antigravity:gemini-4-carbon", f"_resolve_caller_entry did not honor priority: {p_bare['caller_model']}"
    assert p_bare["selected"]["key"] == "antigravity:gemini-4-neon", p_bare["selected"]

    # Exact preferred_model still honors exact instance key
    p_exact = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Inspect auth flow", mode="read_only",
        preferred_model="antigravity_shared:gemini-4-neon", state_dir=s13, runtime_dir=rdir, t3_settings_path=st_json,
    )
    assert p_exact["selected"]["key"] == "antigravity_shared:gemini-4-neon", p_exact["selected"]

    # user_directive bare model -> antigravity (P5 standard) beats antigravity_shared (P50 premium)
    p_ud = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Inspect auth flow", mode="read_only",
        user_directive={"model": "gemini-4-neon"}, state_dir=s13, runtime_dir=rdir, t3_settings_path=st_json,
    )
    assert p_ud["selected"]["key"] == "antigravity:gemini-4-neon", p_ud["selected"]

    # top_orchestrators ranks P5 antigravity ahead of P50 premium antigravity_shared (observe via blocked weak caller)
    p_blk = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-hydrogen", goal="Large refactor", mode="edit",
        anchors=["a.ts", "b.ts", "c.ts"], state_dir=s13, runtime_dir=rdir, t3_settings_path=st_json,
    )
    assert p_blk["delegation_blocked"] is True, p_blk
    recs = p_blk["recommended_orchestrators"]
    assert recs.index("antigravity:gemini-4-carbon") < recs.index("antigravity_shared:gemini-4-carbon") if "antigravity_shared:gemini-4-carbon" in recs else recs[0] == "antigravity:gemini-4-carbon", recs

    # Stage-2 cross-family critic -> antigravity (P5 standard) beats antigravity_shared (P50 premium)
    p_rev = core.plan_and_lock_task(
        caller_model="codex_alt:gpt-6.3-astra", goal="Harden login check", mode="edit", role="BUILDER",
        allow_globs=["src/auth/**"], repo_path=repo, state_dir=s13, runtime_dir=rdir, t3_settings_path=st_json,
    )
    with open(os.path.join(repo, "src/auth/login.ts"), "w") as lf:
        lf.write("export function login(u: string) { return Boolean(u && u.trim()); }\n")
    try:
        v_rev = core.verify_locked_task(
            task_id=p_rev["task_id"], repo_path=repo, state_dir=s13, runtime_dir=rdir, t3_settings_path=st_json,
        )
        assert v_rev["passed"] is True and v_rev["needs_alt_review"] is True, v_rev
        assert v_rev["alt_reviewer"]["key"] == "antigravity:gemini-4-neon", v_rev["alt_reviewer"]
    finally:
        subprocess.check_call(["git", "-C", repo, "checkout", "--", "src/auth/login.ts"], stdout=subprocess.DEVNULL)

    # 5. CLI `t3-dispatch priority` & MCP `dispatch_customize` (set_instance_priority, set_subscription+priority, list_models)
    env13 = dict(os.environ)
    env13["HOME"] = h1
    env13["T3_DISPATCH_HOME"] = rdir
    env13["T3_DISPATCH_STATE_DIR"] = s13
    env13["T3_SETTINGS_PATH"] = st_json
    env13.pop("BASH_ENV", None)

    out_p = subprocess.check_output([cli_bin, "priority", "codex_alt", "12"], env=env13, text=True)
    assert "P12" in out_p, out_p
    out_m = subprocess.check_output([cli_bin, "models"], env=env13, text=True)
    assert "P12" in out_m, out_m
    bad_cli = subprocess.run([cli_bin, "priority", "codex_alt", "0"], env=env13, capture_output=True, text=True)
    assert bad_cli.returncode != 0, bad_cli
    out_clr = subprocess.check_output([cli_bin, "priority", "codex_alt", "clear"], env=env13, text=True)
    assert "P100" in out_clr, out_clr

    def mcp13(calls):
        p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env13)
        res_list = []
        for idx, (tool_name, args) in enumerate(calls, start=1):
            req = {"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": {"name": tool_name, "arguments": args}}
            p.stdin.write((json.dumps(req) + "\n").encode("utf-8"))
            p.stdin.flush()
            resp = json.loads(p.stdout.readline().decode("utf-8"))
            res_list.append(json.loads(resp["result"]["content"][0]["text"]))
        p.stdin.close()
        p.wait(timeout=5)
        return res_list

    h_res, sp_res, lm1, sub_p_res, clr_res, lm2 = mcp13([
        ("dispatch_customize", {"action": "help", "target": "set_instance_priority"}),
        ("dispatch_customize", {"action": "set_instance_priority", "target": "antigravity", "params": {"priority": 7}}),
        ("dispatch_customize", {"action": "list_models"}),
        ("dispatch_customize", {"action": "set_subscription", "target": "antigravity", "params": {"subscription_tier": "premium", "priority": 9}}),
        ("dispatch_customize", {"action": "set_instance_priority", "target": "antigravity", "params": {"priority": "clear"}}),
        ("dispatch_customize", {"action": "list_models"}),
    ])
    assert h_res["action"] == "set_instance_priority", h_res
    assert sp_res["instance_priority"] == 7 and sp_res["priority_customized"] is True, sp_res
    ag_m1 = next(m for m in lm1["models"] if m["key"] == "antigravity:gemini-4-neon")
    ag_i1 = next(i for i in lm1["instances"] if i["instance_id"] == "antigravity")
    assert ag_m1["instance_priority"] == 7 and ag_m1["priority_customized"] is True, ag_m1
    assert ag_i1["instance_priority"] == 7 and ag_i1["priority_customized"] is True, ag_i1
    assert sub_p_res["subscription_tier"] == "premium" and sub_p_res["instance_priority"] == 9, sub_p_res
    assert clr_res["instance_priority"] == 100 and clr_res["priority_customized"] is False, clr_res
    ag_m2 = next(m for m in lm2["models"] if m["key"] == "antigravity:gemini-4-neon")
    assert ag_m2["instance_priority"] == 100 and ag_m2["priority_customized"] is False, ag_m2

    # 6. Atomicity & non-destructive priority-only set_subscription regressions
    def mcp13_raw(tool_name, args):
        p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env13)
        req = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool_name, "arguments": args}}
        p.stdin.write((json.dumps(req) + "\n").encode("utf-8"))
        p.stdin.flush()
        resp = json.loads(p.stdout.readline().decode("utf-8"))
        p.stdin.close()
        p.wait(timeout=5)
        return resp

    # Invalid priority in set_subscription must fail atomically without mutating existing 'premium' tier
    bad_sub = mcp13_raw("dispatch_customize", {"action": "set_subscription", "target": "antigravity", "params": {"subscription_tier": "minimal", "priority": 0}})
    assert bad_sub["result"].get("isError") is True, bad_sub
    qs_after_bad = core.load_quota_state(state_dir=s13)
    assert qs_after_bad["subscriptions"].get("antigravity") == "premium", qs_after_bad

    # Priority-only set_subscription must update priority while preserving existing 'premium' tier
    prio_only, = mcp13([
        ("dispatch_customize", {"action": "set_subscription", "target": "antigravity", "params": {"priority": 5}}),
    ])
    assert prio_only["instance_priority"] == 5 and prio_only["priority_customized"] is True, prio_only
    qs_after_po = core.load_quota_state(state_dir=s13)
    assert qs_after_po["subscriptions"].get("antigravity") == "premium" and qs_after_po["priorities"].get("antigravity") == 5, qs_after_po
PYEOF
pass "Two-layer independent routing & explicit provider priority (plan, preferred, user_directive, Stage-2 critics, failover, CLI/MCP) verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 14: Ordered Role-Slot & Reviewer Priority Queues, Batch Instance Reorder, Audit Snapshot & MCP
# ---------------------------------------------------------------------------
banner "Suite 14: Strict role-slot & reviewer priority queues, failover, batch instance reorder, audit snapshot & MCP"
HOME="$H1" python3 - "$H1" "$REPO12" <<'PYEOF'
import json, os, shutil, subprocess, sys, tempfile

h1, repo = sys.argv[1], sys.argv[2]
sys.path.insert(0, f"{h1}/.local/share/t3-dispatch/lib")
import t3_dispatch_core as core

rdir = f"{h1}/.local/share/t3-dispatch"
mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"

with tempfile.TemporaryDirectory() as tmp14:
    s14 = os.path.join(tmp14, "state14")
    st14 = os.path.join(tmp14, "settings14.json")
    shutil.copytree(f"{h1}/.config/t3-dispatch", s14, ignore=shutil.ignore_patterns("tickets", "backups", "telemetry"))
    os.makedirs(os.path.join(s14, "telemetry"), exist_ok=True)
    for fn in ("quota-state.json", "role-policy.json"):
        fp = os.path.join(s14, fn)
        if os.path.exists(fp):
            os.unlink(fp)

    json.dump({
        "providerInstances": {
            "antigravity": {"driver": "antigravity", "displayName": "Antigravity", "enabled": True},
            "antigravity_shared": {"driver": "antigravity", "displayName": "Antigravity-Shared", "enabled": True},
            "codex": {"driver": "codex", "displayName": "Codex", "enabled": True},
            "codex_alt": {"driver": "codex", "displayName": "Codex-Alt", "enabled": True},
        }
    }, open(st14, "w"))

    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-4-carbon"}, {"id": "gemini-helium"}]},
        {"providerInstanceId": "antigravity_shared", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-4-carbon"}]},
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra"}, {"id": "gpt-6.1-sol"}]},
        {"providerInstanceId": "codex_alt", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra"}, {"id": "gpt-6.1-sol"}]},
    ]}, state_dir=s14, t3_settings_path=st14)

    # 1. role-policy.json persistence & preservation across set_model_role_policy / set_global_role_policy
    r_rp = core.set_role_priority(
        "builder",
        models=["gpt-6.1-sol", "gpt-6.3-astra", "gpt-6.1-sol"],
        default_effort="low",
        state_dir=s14,
        runtime_dir=rdir,
    )
    assert r_rp == {"slot": "BUILDER", "models": ["gpt-6.1-sol", "gpt-6.3-astra"], "default_effort": "low", "customized": True}, r_rp
    r_rev = core.set_reviewer_priority("OpenAI", models=["gemini-4-carbon", "gemini-4-neon", "gemini-4-carbon"], state_dir=s14)
    assert r_rev == {"author_family": "openai", "models": ["gemini-4-carbon", "gemini-4-neon"], "customized": True}, r_rev

    core.set_model_role_policy("codex:gpt-6.1-sol", can_orchestrate=True, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14)
    core.set_global_role_policy({"max_critics": 2}, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14)
    pol_after = core.load_role_policy(state_dir=s14)
    assert pol_after["role_priorities"] == {"BUILDER": ["gpt-6.1-sol", "gpt-6.3-astra"]}, pol_after
    assert pol_after["role_efforts"] == {"BUILDER": "low"}, pol_after
    assert pol_after["reviewer_priorities"] == {"openai": ["gemini-4-carbon", "gemini-4-neon"]}, pol_after

    # Staged JSON validation for role-policy.json new dicts
    staged_rp = os.path.join(tmp14, "role-policy.json")
    shutil.copy2(os.path.join(s14, "role-policy.json"), staged_rp)
    core._validate_staged_json_file("role-policy.json", staged_rp)
    for bad_field in (
        {"role_priorities": {"BUILDER": []}},
        {"role_efforts": {"BUILDER": "extreme"}},
        {"reviewer_priorities": {"openai": [123]}},
    ):
        json.dump({"global": pol_after["global"], "models": {}, **bad_field}, open(staged_rp, "w"))
        try:
            core._validate_staged_json_file("role-policy.json", staged_rp)
            raise AssertionError(f"Expected staged role-policy validation error for {bad_field}")
        except ValueError:
            pass

    # 2. Batch instance priority reorder (preserving untouched instances) & catalog structure
    core.set_instance_priority("codex", 77, state_dir=s14)
    ord_res = core.set_instance_priorities_order(["codex_alt", "antigravity_shared", "codex_alt"], state_dir=s14)
    assert ord_res["updated"] == [
        {"instance_id": "codex_alt", "instance_priority": 10},
        {"instance_id": "antigravity_shared", "instance_priority": 20},
    ], ord_res
    assert ord_res["priorities"] == {"antigravity_shared": 20, "codex": 77, "codex_alt": 10}, ord_res

    cat14 = core.build_registered_models_catalog(state_dir=s14, runtime_dir=rdir, t3_settings_path=st14)
    assert [i["instance_id"] for i in cat14["instances"]] == ["codex_alt", "antigravity_shared", "codex", "antigravity", "claude"], cat14["instances"]
    rq_by_slot = {q["slot"]: q for q in cat14["role_queues"]}
    assert list(rq_by_slot.keys())[:5] == ["SCANNER", "MAPPER", "BUILDER", "DEEP_RCA", "VISUAL_DATA"], list(rq_by_slot.keys())
    assert rq_by_slot["BUILDER"]["models"] == ["gpt-6.1-sol", "gpt-6.3-astra"]
    assert rq_by_slot["BUILDER"]["default_models"] == ["gpt-6.3-astra", "gpt-6.1-sol"]
    assert rq_by_slot["BUILDER"]["customized"] is True and rq_by_slot["BUILDER"]["priority_customized"] is True
    assert rq_by_slot["BUILDER"]["default_effort"] == "low" and rq_by_slot["BUILDER"]["routing_default_effort"] == "medium" and rq_by_slot["BUILDER"]["escalation_effort"] == "high"
    assert rq_by_slot["SCANNER"]["customized"] is False and rq_by_slot["SCANNER"]["priority_customized"] is False

    rev_fams = [q["author_family"] for q in cat14["reviewer_queues"]]
    assert rev_fams[:3] == ["openai", "gemini", "anthropic"], rev_fams
    assert not any(f.startswith("deep_arch_reviewer_for_") for f in rev_fams), rev_fams
    oai_q = next(q for q in cat14["reviewer_queues"] if q["author_family"] == "openai")
    assert oai_q["default_models"] == ["gemini-4-neon", "gemini-4-carbon"], oai_q
    assert oai_q["models"] == ["gemini-4-carbon", "gemini-4-neon"] and oai_q["customized"] is True, oai_q

    # 3. Strict slot ordering beats higher win_rate & preferred_domains on #2, plus role_efforts override & failover
    ledger14 = os.path.join(s14, "telemetry", "outcomes.jsonl")
    with open(ledger14, "w") as lf:
        for i in range(6):
            lf.write(json.dumps({
                "ts": "2026-12-20T09:00:00Z", "task_id": f"s14-astra-{i}", "root_task_id": f"s14-astra-{i}", "attempt": 1,
                "repo": "r14", "model": "gpt-6.3-astra", "channel": "t3-subscriptions", "effort": "high",
                "domain": "backend-strict", "mode": "edit", "files_changed": 1, "lines_added": 5, "lines_deleted": 0,
                "turns": 3, "ctx_k": 20, "http_429": 0, "cmd_count": 1, "duration_s": 1,
                "stage1": "PASS", "exit_code": 0, "detail": "ok", "needs_alt_review": False, "risk_reasons": "none",
            }) + "\n")
        for i in range(4):
            lf.write(json.dumps({
                "ts": "2026-12-20T09:05:00Z", "task_id": f"s14-sol-{i}", "root_task_id": f"s14-sol-{i}", "attempt": 1,
                "repo": "r14", "model": "gpt-6.1-sol", "channel": "t3-subscriptions", "effort": "high",
                "domain": "backend-strict", "mode": "edit", "files_changed": 1, "lines_added": 5, "lines_deleted": 0,
                "turns": 3, "ctx_k": 20, "http_429": 0, "cmd_count": 1, "duration_s": 1,
                "stage1": "FAIL_CMD", "exit_code": 4, "detail": "fail", "needs_alt_review": False, "risk_reasons": "none",
            }) + "\n")
    core.upsert_model_prompt({
        "target": "*:gpt-6.3-astra",
        "preferred_domains": ["backend-strict"],
        "avoid_domains": ["legacy-php"],
    }, state_dir=s14)

    now14 = core.parse_iso_utc("2026-12-20T10:00:00Z")
    # Strict #1 gpt-6.1-sol beats #2 gpt-6.3-astra despite astra having 100% win_rate + preferred_domains!
    # Also role_efforts['BUILDER'] = 'low' overrides routing.toml's 'high'.
    p_strict = core.plan_and_lock_task(
        caller_model="antigravity_shared:gemini-4-carbon", goal="Build strict queue worker",
        mode="edit", role="BUILDER", domain="backend-strict",
        state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
    )
    assert p_strict["selected"]["model"] == "gpt-6.1-sol", f"Strict slot priority failed: {p_strict['selected']}"
    assert p_strict["selected"]["key"] == "codex_alt:gpt-6.1-sol", p_strict["selected"]
    assert p_strict["selected"]["reasoning_effort"] == "low", p_strict["selected"]

    # Failover (a): #1 snoozed -> automatically picks #2 gpt-6.3-astra (and role_efforts='low' is legal on astra!)
    core.set_quota_snooze("*:gpt-6.1-sol", reset_in="5h", state_dir=s14, now_dt=now14)
    p_snz_fo = core.plan_and_lock_task(
        caller_model="antigravity_shared:gemini-4-carbon", goal="Build strict queue worker",
        mode="edit", role="BUILDER", domain="backend-strict",
        state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
    )
    assert p_snz_fo["selected"]["model"] == "gpt-6.3-astra", p_snz_fo["selected"]
    assert p_snz_fo["selected"]["reasoning_effort"] == "low", f"role_efforts override did not apply: {p_snz_fo['selected']}"
    core.clear_quota_snooze("all", state_dir=s14, now_dt=now14)

    # Flip queue to [gpt-6.3-astra, gpt-6.1-sol] to test caller-tier failover & avoid_domains failover
    core.set_role_priority("BUILDER", models=["gpt-6.3-astra", "gpt-6.1-sol"], default_effort="default", state_dir=s14, runtime_dir=rdir)
    # Failover (b): T2 caller cannot run T3 #1 -> fails over to T2 #2 gpt-6.1-sol; default_effort restored to 'medium' (P0 initial_effort)
    p_tier_fo = core.plan_and_lock_task(
        caller_model="codex_alt:gpt-6.1-sol", goal="Implement handler",
        mode="edit", role="BUILDER", domain="backend-strict",
        state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
    )
    assert p_tier_fo["selected"]["model"] == "gpt-6.1-sol" and p_tier_fo["selected"]["reasoning_effort"] == "medium", p_tier_fo["selected"]

    # Failover (c): T3 caller on avoid_domains='legacy-php' -> #1 astra hits avoid_domains -> fails over to #2 gpt-6.1-sol
    p_avoid_fo = core.plan_and_lock_task(
        caller_model="antigravity_shared:gemini-4-carbon", goal="Patch legacy php adapter",
        mode="edit", role="BUILDER", domain="legacy-php",
        state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
    )
    assert p_avoid_fo["selected"]["model"] == "gpt-6.1-sol", f"avoid_domains failover failed: {p_avoid_fo['selected']}"

    # 4. Stage-2 cross-family reviewer priority + Layer 2 instance_priority alignment & snooze failover
    core.set_instance_subscription("antigravity", "premium", state_dir=s14)
    core.set_instance_subscription("antigravity_shared", "standard", state_dir=s14)
    core.set_instance_priorities_order(["antigravity_shared", "antigravity"], state_dir=s14)
    p_rev14 = core.plan_and_lock_task(
        caller_model="codex_alt:gpt-6.3-astra", goal="Harden auth login check", mode="edit", role="BUILDER",
        allow_globs=["src/auth/**"], repo_path=repo, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
    )
    with open(os.path.join(repo, "src/auth/login.ts"), "w") as lf:
        lf.write("export function login(u: string) { return Boolean(u && u.trim()); }\n")
    try:
        # Custom reviewer_priorities['openai'] = ['gemini-4-carbon', 'gemini-4-neon']
        # Priority 1 (2 non-author families: gemini + anthropic, max_critics=2) picks #1 from reviewer_priorities
        # on its Layer 2 best instance (antigravity_shared P10 standard > antigravity P20 premium) plus anthropic critic!
        v_rev14 = core.verify_locked_task(
            task_id=p_rev14["task_id"], repo_path=repo, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
        )
        assert v_rev14["passed"] is True and v_rev14["needs_alt_review"] is True, v_rev14
        assert v_rev14["alt_reviewer"]["key"] == "antigravity_shared:gemini-4-carbon", v_rev14["alt_reviewer"]
        critic_keys_p1 = [c["reviewer"]["key"] for c in v_rev14.get("alt_review_critics", [])]
        assert critic_keys_p1 == ["antigravity_shared:gemini-4-carbon", "claude:claude-sonnet-4-5"], critic_keys_p1

        # Priority 2 (disable claude worker so only 1 non-author family exists) picks top 2 distinct models in strict queue order!
        core.set_model_role_policy("claude:claude-sonnet-4-5", can_delegate=False, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14)
        p_rev14_p2 = core.plan_and_lock_task(
            caller_model="codex_alt:gpt-6.3-astra", goal="Harden auth login check p2", mode="edit", role="BUILDER",
            allow_globs=["src/auth/**"], repo_path=repo, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
        )
        with open(os.path.join(repo, "src/auth/login.ts"), "w") as lf:
            lf.write("export function login(u: string) { return Boolean(u && u.trim().length > 1); }\n")
        v_rev14_p2 = core.verify_locked_task(
            task_id=p_rev14_p2["task_id"], repo_path=repo, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
        )
        critic_keys_p2 = [c["reviewer"]["key"] for c in v_rev14_p2.get("alt_review_critics", [])]
        assert critic_keys_p2 == ["antigravity_shared:gemini-4-carbon", "antigravity_shared:gemini-4-neon"], critic_keys_p2
        core.set_model_role_policy("claude:claude-sonnet-4-5", reset_default=True, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14)

        # Snooze *:gemini-4-carbon -> Stage-2 automatically fails over to #2 gemini-4-neon on antigravity_shared!
        core.set_quota_snooze("*:gemini-4-carbon", reset_in="5h", state_dir=s14, now_dt=now14)
        p_rev14b = core.plan_and_lock_task(
            caller_model="codex_alt:gpt-6.3-astra", goal="Harden auth login check again", mode="edit", role="BUILDER",
            allow_globs=["src/auth/**"], repo_path=repo, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
        )
        with open(os.path.join(repo, "src/auth/login.ts"), "w") as lf:
            lf.write("export function login(u: string) { return Boolean(u && u.trim().length > 0); }\n")
        v_rev14b = core.verify_locked_task(
            task_id=p_rev14b["task_id"], repo_path=repo, state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14,
        )
        assert v_rev14b["passed"] is True and v_rev14b["alt_reviewer"]["key"] == "antigravity_shared:gemini-4-neon", v_rev14b
        core.clear_quota_snooze("all", state_dir=s14, now_dt=now14)
    finally:
        subprocess.check_call(["git", "-C", repo, "checkout", "--", "src/auth/login.ts"], stdout=subprocess.DEVNULL)

    # 5. Audit snapshot surfaces role_priorities & reviewer_priorities overrides
    snap14 = core.build_audit_snapshot(state_dir=s14, runtime_dir=rdir, t3_settings_path=st14, now_dt=now14)
    assert snap14["role_priorities"].get("BUILDER") == ["gpt-6.3-astra", "gpt-6.1-sol"], snap14
    assert snap14["reviewer_priorities"].get("openai") == ["gemini-4-carbon", "gemini-4-neon"], snap14
    snap14_txt = core.format_audit_snapshot(snap14)
    assert "## role_priorities (role-policy.json overrides)" in snap14_txt and "BUILDER: gpt-6.3-astra -> gpt-6.1-sol" in snap14_txt, snap14_txt
    assert "## reviewer_priorities (role-policy.json overrides)" in snap14_txt and "openai: gemini-4-carbon -> gemini-4-neon" in snap14_txt, snap14_txt

    # 6. MCP dispatch_customize actions: set_role_priority, set_reviewer_priority, reorder_instances + help + list_models
    env14 = dict(os.environ)
    env14["HOME"] = h1
    env14["T3_DISPATCH_HOME"] = rdir
    env14["T3_DISPATCH_STATE_DIR"] = s14
    env14["T3_SETTINGS_PATH"] = st14
    env14.pop("BASH_ENV", None)

    def mcp14(calls):
        p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env14)
        outs = []
        for idx, (tool_name, args) in enumerate(calls, start=1):
            req = {"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": {"name": tool_name, "arguments": args}}
            p.stdin.write((json.dumps(req) + "\n").encode("utf-8"))
            p.stdin.flush()
            resp = json.loads(p.stdout.readline().decode("utf-8"))
            outs.append(json.loads(resp["result"]["content"][0]["text"]))
        p.stdin.close()
        p.wait(timeout=5)
        return outs

    h1_r, h2_r, h3_r, srp_r, srev_r, reo_r, lm14, rst1, rst2, clr_i = mcp14([
        ("dispatch_customize", {"action": "help", "target": "set_role_priority"}),
        ("dispatch_customize", {"action": "help", "target": "set_reviewer_priority"}),
        ("dispatch_customize", {"action": "help", "target": "reorder_instances"}),
        ("dispatch_customize", {"action": "set_role_priority", "target": "MAPPER", "params": {"models": ["gemini-4-carbon", "gemini-4-neon"], "default_effort": "high"}}),
        ("dispatch_customize", {"action": "set_reviewer_priority", "target": "gemini", "params": {"models": ["gpt-6.3-astra", "gpt-6.1-sol"]}}),
        ("dispatch_customize", {"action": "reorder_instances", "params": {"instance_ids": ["codex", "antigravity"]}}),
        ("dispatch_customize", {"action": "list_models"}),
        ("dispatch_customize", {"action": "set_role_priority", "target": "ALL", "params": {"reset_default": True}}),
        ("dispatch_customize", {"action": "set_reviewer_priority", "target": "all", "params": {"reset_default": True}}),
        ("dispatch_customize", {"action": "reorder_instances", "params": {"clear": True}}),
    ])
    assert h1_r["action"] == "set_role_priority" and h2_r["action"] == "set_reviewer_priority" and h3_r["action"] == "reorder_instances"
    assert srp_r["slot"] == "MAPPER" and srp_r["models"] == ["gemini-4-carbon", "gemini-4-neon"] and srp_r["default_effort"] == "high", srp_r
    assert srev_r["author_family"] == "gemini" and srev_r["models"] == ["gpt-6.3-astra", "gpt-6.1-sol"], srev_r
    assert reo_r["updated"] == [{"instance_id": "codex", "instance_priority": 10}, {"instance_id": "antigravity", "instance_priority": 20}], reo_r
    map_q = next(q for q in lm14["role_queues"] if q["slot"] == "MAPPER")
    gem_q = next(q for q in lm14["reviewer_queues"] if q["author_family"] == "gemini")
    assert map_q["models"] == ["gemini-4-carbon", "gemini-4-neon"] and map_q["priority_customized"] is True, map_q
    assert gem_q["models"] == ["gpt-6.3-astra", "gpt-6.1-sol"] and gem_q["customized"] is True, gem_q
    assert rst1["slot"] == "ALL" and rst1["customized"] is False, rst1
    assert rst2["author_family"] == "all" and rst2["customized"] is False, rst2
    assert clr_i["cleared"] is True and clr_i["priorities"] == {}, clr_i
PYEOF
pass "Strict role-slot & reviewer priority queues, failover, batch instance reorder, audit snapshot & MCP verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 15: Per-Model Provider Priority Override (Layer-2 Isolation, Failover, Critic, Directive, Audit & MCP)
# ---------------------------------------------------------------------------
banner "Suite 15: Per-model provider priority override (Layer-2 precedence, zero Layer-1 leakage, critic/directive/failover/MCP)"
HOME="$H1" python3 - "$H1" "$REPO12" "$REPO_ROOT" <<'PYEOF'
import ast, json, os, pathlib, shutil, subprocess, sys, tempfile

h1, repo, repo_root = sys.argv[1], sys.argv[2], sys.argv[3]
sys.path.insert(0, f"{h1}/.local/share/t3-dispatch/lib")
import t3_dispatch_core as core

rdir = f"{h1}/.local/share/t3-dispatch"
mcp_bin = f"{h1}/.local/bin/t3-dispatch-mcp"

with tempfile.TemporaryDirectory() as tmp15:
    s15 = os.path.join(tmp15, "state15")
    st15 = os.path.join(tmp15, "settings15.json")
    shutil.copytree(f"{h1}/.config/t3-dispatch", s15, ignore=shutil.ignore_patterns("tickets", "backups", "telemetry"))
    os.makedirs(os.path.join(s15, "telemetry"), exist_ok=True)
    for fn in ("quota-state.json", "role-policy.json"):
        fp = os.path.join(s15, fn)
        if os.path.exists(fp):
            os.unlink(fp)

    json.dump({
        "providerInstances": {
            "antigravity": {"driver": "antigravity", "displayName": "Antigravity", "enabled": True},
            "antigravity_shared": {"driver": "antigravity", "displayName": "Antigravity-Shared", "enabled": True},
            "codex": {"driver": "codex", "displayName": "Codex", "enabled": True},
            "codex_alt": {"driver": "codex", "displayName": "Codex-Alt", "enabled": True},
        }
    }, open(st15, "w"))

    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-4-carbon"}]},
        {"providerInstanceId": "antigravity_shared", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [{"id": "gemini-4-neon"}, {"id": "gemini-4-carbon"}]},
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra"}, {"id": "gpt-6.1-sol"}]},
        {"providerInstanceId": "codex_alt", "driverKind": "codex", "canRunChildTask": True,
         "models": [{"id": "gpt-6.3-astra"}, {"id": "gpt-6.1-sol"}]},
    ]}, state_dir=s15, t3_settings_path=st15)

    now15 = core.parse_iso_utc("2026-12-20T12:00:00Z")

    # Global provider order: codex (P10) > codex_alt (P20), antigravity (P10) > antigravity_shared (P20)
    core.set_instance_priorities_order(["codex", "codex_alt"], state_dir=s15, now_dt=now15)
    core.set_instance_priority("antigravity", 10, state_dir=s15, now_dt=now15)
    core.set_instance_priority("antigravity_shared", 20, state_dir=s15, now_dt=now15)

    # 1. Per-model override beats global instance_priority for THAT model ONLY
    r_pin = core.set_model_provider_priority(
        "gpt-6.3-astra", ["codex_alt", "codex", "codex_alt"], state_dir=s15, now_dt=now15
    )
    assert r_pin == {"model_id": "gpt-6.3-astra", "instance_ids": ["codex_alt", "codex"], "customized": True}, r_pin

    # Ensure model_priorities survives all existing quota-state writes & staged validation
    core.set_quota_snooze("antigravity_shared:gemini-4-carbon", reset_in="5h", state_dir=s15, now_dt=now15)
    core.clear_quota_snooze("antigravity_shared:gemini-4-carbon", state_dir=s15, now_dt=now15)
    core.set_instance_subscription("codex", "premium", state_dir=s15, now_dt=now15)
    core.set_instance_priority("codex", 10, state_dir=s15, now_dt=now15)
    core.set_instance_priorities_order(["codex", "codex_alt"], state_dir=s15, now_dt=now15)
    qs15 = core.load_quota_state(state_dir=s15, now_dt=now15)
    assert qs15["model_priorities"] == {"gpt-6.3-astra": ["codex_alt", "codex"]}, qs15

    staged_qs = os.path.join(tmp15, "quota-state.json")
    shutil.copy2(os.path.join(s15, "quota-state.json"), staged_qs)
    core._validate_staged_json_file("quota-state.json", staged_qs)
    for bad_mp in (
        {"model_priorities": "not-a-dict"},
        {"model_priorities": {"": ["codex"]}},
        {"model_priorities": {"gpt-6.3-astra": []}},
        {"model_priorities": {"gpt-6.3-astra": [123]}},
    ):
        json.dump({"subscriptions": {}, "priorities": {}, "snoozes": {}, **bad_mp}, open(staged_qs, "w"))
        try:
            core._validate_staged_json_file("quota-state.json", staged_qs)
            raise AssertionError(f"Expected validation error for {bad_mp}")
        except ValueError:
            pass

    # For gpt-6.3-astra (pinned codex_alt > codex): picks codex_alt even though codex is P10 premium!
    p_astra = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Implement parser",
        mode="edit", role="BUILDER", domain="general",
        state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15,
    )
    assert p_astra["selected"]["key"] == "codex_alt:gpt-6.3-astra", p_astra["selected"]

    # For gpt-6.1-sol (unpinned): STILL follows global codex (P10) > codex_alt (P20)!
    p_sol = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Implement helper",
        mode="edit", role="BUILDER", domain="general", preferred_model="gpt-6.1-sol",
        state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15,
    )
    assert p_sol["selected"]["key"] == "codex:gpt-6.1-sol", p_sol["selected"]

    # 2. Snoozed #1 provider in per-model override gracefully fails over to #2
    core.set_quota_snooze("codex_alt:gpt-6.3-astra", reset_in="5h", state_dir=s15, now_dt=now15)
    p_fo = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Implement parser with failover",
        mode="edit", role="BUILDER", domain="general",
        state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15,
    )
    assert p_fo["selected"]["key"] == "codex:gpt-6.3-astra", p_fo["selected"]
    core.clear_quota_snooze("all", state_dir=s15, now_dt=now15)

    # 3. top_orchestrators honors per-model override within same model_id (codex_alt:gpt-6.3-astra before codex:gpt-6.3-astra)
    blk = core.plan_and_lock_task(
        caller_model="unknown:phantom-model", goal="Big architecture refactor",
        mode="edit", role="BUILDER", anchors=["a.py", "b.py", "c.py"],
        state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15,
    )
    assert blk["delegation_blocked"] is True, blk
    recs = blk["recommended_orchestrators"]
    assert "codex_alt:gpt-6.3-astra" in recs, recs
    if "codex:gpt-6.3-astra" in recs:
        assert recs.index("codex_alt:gpt-6.3-astra") < recs.index("codex:gpt-6.3-astra"), recs

    # 4. Zero Layer-1 cross-model leakage: pinning gpt-6.1-sol NEVER lets it beat primary gpt-6.3-astra in Layer 1
    core.set_model_provider_priority("gpt-6.3-astra", reset_default=True, state_dir=s15, now_dt=now15)
    core.set_model_provider_priority("gpt-6.1-sol", ["codex_alt", "codex"], state_dir=s15, now_dt=now15)
    p_noleak = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Implement core logic",
        mode="edit", role="BUILDER", domain="general",
        state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15,
    )
    assert p_noleak["selected"]["model"] == "gpt-6.3-astra" and p_noleak["selected"]["key"] == "codex:gpt-6.3-astra", p_noleak["selected"]

    # 5. user_directive bare model honors per-model provider override
    p_ud = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Use pinned sol",
        mode="edit", role="BUILDER", user_directive={"model": "gpt-6.1-sol"},
        state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15,
    )
    assert p_ud["selected"]["key"] == "codex_alt:gpt-6.1-sol", p_ud["selected"]

    # 6. Stage-2 cross-family critic honors per-model provider override (beats global antigravity P10)
    core.set_model_provider_priority("gemini-4-neon", ["antigravity_shared", "antigravity"], state_dir=s15, now_dt=now15)
    p_crit = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra", goal="Harden auth login check s15", mode="edit", role="BUILDER",
        allow_globs=["src/auth/**"], repo_path=repo, state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15,
    )
    with open(os.path.join(repo, "src/auth/login.ts"), "w") as lf:
        lf.write("export function login(u: string) { return Boolean(u && u.trim().length > 2); }\n")
    try:
        v_crit = core.verify_locked_task(
            task_id=p_crit["task_id"], repo_path=repo, state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15,
        )
        assert v_crit["passed"] is True and v_crit["needs_alt_review"] is True, v_crit
        assert v_crit["alt_reviewer"]["key"] == "antigravity_shared:gemini-4-neon", v_crit["alt_reviewer"]
    finally:
        subprocess.check_call(["git", "-C", repo, "checkout", "--", "src/auth/login.ts"], stdout=subprocess.DEVNULL)

    # 7. Audit snapshot exposes model_provider_priorities
    snap15 = core.build_audit_snapshot(state_dir=s15, runtime_dir=rdir, t3_settings_path=st15, now_dt=now15)
    assert snap15["model_provider_priorities"].get("gemini-4-neon") == ["antigravity_shared", "antigravity"], snap15
    snap15_txt = core.format_audit_snapshot(snap15)
    assert "## model_provider_priorities (quota-state.json overrides)" in snap15_txt, snap15_txt
    assert "gemini-4-neon: antigravity_shared -> antigravity" in snap15_txt, snap15_txt

    # 8. MCP dispatch_customize(action="set_model_provider_priority") roundtrip & TOOLS_MANIFEST < 4800B
    t_ast = ast.parse((pathlib.Path(repo_root) / "lib/mcp_server.py").read_text(encoding="utf-8"))
    manifest_node = next(
        n.value for n in t_ast.body
        if isinstance(n, ast.Assign) and any(isinstance(x, ast.Name) and x.id == "TOOLS_MANIFEST" for x in n.targets)
    )
    manifest_bytes = json.dumps(ast.literal_eval(manifest_node), ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    assert len(manifest_bytes) < 4800, f"TOOLS_MANIFEST exceeded 4800B: {len(manifest_bytes)}B"

    env15 = dict(os.environ)
    env15["HOME"] = h1
    env15["T3_DISPATCH_HOME"] = rdir
    env15["T3_DISPATCH_STATE_DIR"] = s15
    env15["T3_SETTINGS_PATH"] = st15
    env15.pop("BASH_ENV", None)

    def mcp15(calls):
        p = subprocess.Popen([mcp_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env15)
        outs = []
        for idx, (tool_name, args) in enumerate(calls, start=1):
            req = {"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": {"name": tool_name, "arguments": args}}
            p.stdin.write((json.dumps(req) + "\n").encode("utf-8"))
            p.stdin.flush()
            resp = json.loads(p.stdout.readline().decode("utf-8"))
            outs.append(json.loads(resp["result"]["content"][0]["text"]))
        p.stdin.close()
        p.wait(timeout=5)
        return outs

    hm, set_m, lm15, rst_one, rst_all, lm15_after = mcp15([
        ("dispatch_customize", {"action": "help", "target": "set_model_provider_priority"}),
        ("dispatch_customize", {"action": "set_model_provider_priority", "target": "gemini-4-carbon", "params": {"instance_ids": ["antigravity_shared", "antigravity"]}}),
        ("dispatch_customize", {"action": "list_models"}),
        ("dispatch_customize", {"action": "set_model_provider_priority", "target": "gemini-4-carbon", "params": {"reset_default": True}}),
        ("dispatch_customize", {"action": "set_model_provider_priority", "target": "all", "params": {"reset_default": True}}),
        ("dispatch_customize", {"action": "list_models"}),
    ])
    assert hm["action"] == "set_model_provider_priority", hm
    assert set_m["status"] == "saved" and set_m["model_id"] == "gemini-4-carbon" and set_m["instance_ids"] == ["antigravity_shared", "antigravity"] and set_m["customized"] is True, set_m
    assert lm15["model_provider_priorities"].get("gemini-4-carbon") == ["antigravity_shared", "antigravity"], lm15["model_provider_priorities"]
    ag_sh_c = next(m for m in lm15["models"] if m["key"] == "antigravity_shared:gemini-4-carbon")
    assert ag_sh_c["model_provider_customized"] is True and ag_sh_c["model_provider_rank"] == 0, ag_sh_c
    assert rst_one["customized"] is False and rst_one["model_id"] == "gemini-4-carbon", rst_one
    assert rst_all["customized"] is False and rst_all["model_id"] == "all", rst_all
    assert lm15_after["model_provider_priorities"] == {}, lm15_after["model_provider_priorities"]
PYEOF
pass "Per-model provider priority override (Layer-2 precedence, zero Layer-1 leakage, critic/directive/failover/MCP) verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 16: P0 Orchestration Tax Reduction, Effort Laddering, Usage Telemetry,
#           Inline Bundle Dedup, Failure Summary Cap & Verify Guidance
# ---------------------------------------------------------------------------
banner "Suite 16: P0 review recalibration, effort laddering/auto, usage telemetry, inline dedup & verify guidance"
HOME="$H1" python3 - "$H1" "$REPO_ROOT" <<'PYEOF'
import json, os, shutil, subprocess, sys, tempfile

h1, repo_root = sys.argv[1], sys.argv[2]
rdir = f"{h1}/.local/share/t3-dispatch"
sys.path.insert(0, f"{rdir}/lib")
import t3_dispatch_core as core

with tempfile.TemporaryDirectory(prefix="t3d-s16-") as tmp16:
    s16 = os.path.join(tmp16, "state")
    st16 = os.path.join(tmp16, "settings.json")
    repo16 = os.path.join(tmp16, "repo")
    os.makedirs(s16, exist_ok=True)
    os.makedirs(os.path.join(repo16, "src"), exist_ok=True)
    os.makedirs(os.path.join(repo16, "tests"), exist_ok=True)
    os.makedirs(os.path.join(repo16, "docs"), exist_ok=True)
    for fn in ("routing", "channels", "quirks", "model-prompts"):
        shutil.copyfile(f"{repo_root}/skills/t3-dispatch/templates/{fn}.example.toml", f"{s16}/{fn}.toml")
    with open(st16, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "enabled": True},
                "antigravity": {"driver": "antigravity", "enabled": True},
                "claude": {"driver": "claude", "enabled": True},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [
             {"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["low", "medium", "high", "xhigh"]}]},
             {"id": "gpt-6.1-sol", "options": [{"id": "reasoningEffort", "values": ["medium", "high", "xhigh"]}]},
         ]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [
             {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["low", "medium", "high", "xhigh"]}]},
             {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["low", "medium", "high"]}]},
         ]},
        {"providerInstanceId": "claude", "driverKind": "claude", "canRunChildTask": True,
         "models": [{"id": "claude-sonnet-4-5", "options": [{"id": "effort", "values": ["medium", "high"]}]}]},
    ]}, state_dir=s16, t3_settings_path=st16)

    subprocess.run(["git", "-C", repo16, "init", "-q"], check=True)
    subprocess.run(["git", "-C", repo16, "config", "user.email", "t3@example.com"], check=True)
    subprocess.run(["git", "-C", repo16, "config", "user.name", "T3"], check=True)
    open(f"{repo16}/Cargo.toml", "w").write('[package]\nname = "demo"\n')
    open(f"{repo16}/pyproject.toml", "w").write('[project]\nname = "demo"\n')
    open(f"{repo16}/src/a.py", "w").write("x = 1\n")
    open(f"{repo16}/tests/test_a.py", "w").write("assert True\n")
    open(f"{repo16}/docs/guide.md", "w").write("# Guide\n")
    subprocess.run(["git", "-C", repo16, "add", "-A"], check=True)
    subprocess.run(["git", "-C", repo16, "commit", "-q", "-m", "init"], check=True)
    now16 = core.parse_iso_utc("2026-12-27T12:00:00Z")

    # 1. Default policy: max_critics=1, review_mode="risk_gated"
    pol16 = core.load_role_policy(state_dir=s16)["global"]
    assert pol16["max_critics"] == 1 and pol16["review_mode"] == "risk_gated", pol16

    # 2. P0 #1: Verified non-sensitive multi-file + high-churn edit suppresses routine alt-review!
    p_vol = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Implement four helper modules with tests",
        mode="edit", role="BUILDER", allow_globs=["src/**", "tests/**"],
        verify_cmds=["python3 -c 'for i in range(10): print(\"ok\", i)'"],
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert p_vol["selected"]["reasoning_effort"] == "medium", p_vol["selected"]
    assert "verify_missing" not in p_vol, p_vol
    for idx in range(4):
        open(f"{repo16}/src/mod_{idx}.py", "w").write("\n".join(f"def f_{idx}_{j}(): return {j}" for j in range(50)) + "\n")
    open(f"{repo16}/tests/test_a.py", "w").write("assert 1 == 1\nassert 2 == 2\n")
    v_vol = core.verify_locked_task(
        p_vol["task_id"], repo_path=repo16,
        usage={"input_tokens": 12000, "output_tokens": 800, "cached_tokens": 9000, "cost_usd": 0.042},
        state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert v_vol["passed"] is True and v_vol["high_risk"] is False and v_vol["needs_alt_review"] is False, v_vol
    assert v_vol.get("review_suppressed_reason") == "verified_non_sensitive_volume_only", v_vol

    # Reset repo for next scenarios
    subprocess.run(["git", "-C", repo16, "reset", "--hard", "-q"], check=True)
    subprocess.run(["git", "-C", repo16, "clean", "-fd", "-q"], check=True)

    # 3. P0 #6: Missing verify_cmds on code edit emits warning + suggestions + triggers standard-risk (medium effort) review; docs-only does NOT
    p_docs = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Update documentation",
        mode="edit", role="BUILDER", allow_globs=["docs/**"],
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert "verify_missing" not in p_docs, p_docs
    open(f"{repo16}/docs/guide.md", "w").write("# Guide\nUpdated section.\n")
    v_docs = core.verify_locked_task(
        p_docs["task_id"], repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert v_docs["passed"] is True and v_docs["needs_alt_review"] is False, v_docs
    subprocess.run(["git", "-C", repo16, "checkout", "--", "docs/guide.md"], check=True)

    p_nover = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Patch parser helper",
        mode="edit", role="BUILDER", allow_globs=["src/**"],
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert p_nover.get("verify_missing") is True and "verify_cmds_warning" in p_nover, p_nover
    assert p_nover.get("suggested_verify_cmds") == ["cargo test", "pytest -x"], p_nover
    open(f"{repo16}/src/a.py", "w").write("x = 2\n")
    v_nover = core.verify_locked_task(
        p_nover["task_id"], repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert v_nover["passed"] is True and v_nover["high_risk"] is False and v_nover["needs_alt_review"] is True, v_nover
    assert v_nover["alt_reviewer"]["reasoning_effort"] == "medium", v_nover["alt_reviewer"]
    assert "Complete in ONE turn" not in v_nover["alt_review_delegate_task_args"]["task"], v_nover["alt_review_delegate_task_args"]["task"]

    # review_mode="on_demand" skips non-high-risk standard review
    core.set_global_role_policy({"review_mode": "on_demand"}, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16)
    v_ondemand = core.verify_locked_task(
        p_nover["task_id"], repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert v_ondemand["passed"] is True and v_ondemand["needs_alt_review"] is False and v_ondemand.get("review_suppressed_reason") == "on_demand_skip", v_ondemand
    core.set_global_role_policy({"review_mode": "risk_gated"}, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16)
    subprocess.run(["git", "-C", repo16, "checkout", "--", "src/a.py"], check=True)

    # 4. P0 #3: Effort laddering (FAIL_SCOPE keeps medium; FAIL_CMD ladders medium -> high; auto omits options; banned user effort warns)
    p_lad1 = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Implement bounded feature",
        mode="edit", role="BUILDER", allow_globs=["src/a.py"],
        verify_cmds=["python3 -c 'import sys; [print(f\"err line {i}\", file=sys.stderr) for i in range(40)]; sys.exit(1)'"],
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert p_lad1["selected"]["reasoning_effort"] == "medium", p_lad1["selected"]
    # Discipline fail (FAIL_SCOPE) -> retry must NOT escalate effort
    open(f"{repo16}/src/out_of_scope.py", "w").write("bad = 1\n")
    v_scope = core.verify_locked_task(
        p_lad1["task_id"], repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert v_scope["stage1_status"] == "FAIL_SCOPE" and "effort_escalation_pending" not in v_scope["escalation_plan"], v_scope
    p_after_scope = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Implement bounded feature",
        mode="edit", role="BUILDER", allow_globs=["src/a.py"], retry_of=p_lad1["task_id"],
        verify_cmds=["python3 -c 'import sys; [print(f\"err line {i}\", file=sys.stderr) for i in range(40)]; sys.exit(1)'"],
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert p_after_scope["selected"]["reasoning_effort"] == "medium" and not p_after_scope["selected"].get("effort_escalated"), p_after_scope["selected"]
    os.remove(f"{repo16}/src/out_of_scope.py")

    # Correctness fail (FAIL_CMD with 40 lines of stderr) -> capped summary (<=12 lines, <=1200 chars), failed_cmd, AND effort ladder -> high!
    open(f"{repo16}/src/a.py", "w").write("x = 3\n")
    v_cmd = core.verify_locked_task(
        p_lad1["task_id"], repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert v_cmd["stage1_status"] == "FAIL_CMD" and v_cmd.get("failed_cmd"), v_cmd
    assert len(v_cmd["summary"].splitlines()) <= 12 and len(v_cmd["summary"]) <= 1200, v_cmd["summary"]
    assert v_cmd["escalation_plan"].get("effort_escalation_pending") is True, v_cmd["escalation_plan"]
    p_after_cmd = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Implement bounded feature",
        mode="edit", role="BUILDER", allow_globs=["src/a.py"], retry_of=p_lad1["task_id"],
        verify_cmds=["python3 -c 'print(\"ok\")'"],
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert p_after_cmd["selected"]["reasoning_effort"] == "high" and p_after_cmd["selected"].get("effort_escalated") is True, p_after_cmd["selected"]

    # Adaptive reasoning effort="auto" omits target.options
    p_auto = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Adaptive thinking run",
        mode="edit", role="BUILDER", user_directive={"effort": "auto"},
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert p_auto["selected"]["reasoning_effort"] == "auto" and "options" not in p_auto["delegate_task_args"]["target"], p_auto["delegate_task_args"]

    # User-chosen banned effort warns visibly while still honoring directive
    p_ban_ud = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Check banned warning",
        mode="edit", role="BUILDER", user_directive={"model": "antigravity:gemini-4-neon", "effort": "xhigh"},
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert p_ban_ud["selected"]["reasoning_effort"] == "xhigh", p_ban_ud["selected"]
    assert any("banned by routing policy" in w for w in (p_ban_ud.get("user_override") or {}).get("warnings", [])), p_ban_ud

    # 5. P0 #5: Multi-critic inline_bundle deduplication + 1-line PASS cmd in bundle + high_risk gets high effort
    core.set_global_role_policy({"max_critics": 2}, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16)
    p_hr = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra", goal="Harden auth token check",
        mode="edit", role="BUILDER", allow_globs=["src/**"],
        verify_cmds=["python3 -c 'print(\"NOISY_\" + \"PASS_TAIL\")'"],
        repo_path=repo16, state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    open(f"{repo16}/src/auth_guard.py", "w").write("def verify_token(tok):\n    return len(tok) > 10\n")
    v_hr = core.verify_locked_task(
        p_hr["task_id"], repo_path=repo16, inline_bundle=True,
        state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert v_hr["passed"] is True and v_hr["high_risk"] is True and v_hr["needs_alt_review"] is True, v_hr
    assert v_hr["critic_mode"] == "multi" and len(v_hr["alt_review_critics"]) == 2, v_hr
    assert v_hr.get("inline_bundle_deduplicated") is True and "inline_review_bundle" in v_hr, v_hr
    assert "NOISY_PASS_TAIL" not in v_hr["inline_review_bundle"], v_hr["inline_review_bundle"]
    assert all(len(c["delegate_task_args"]["task"]) < 500 for c in v_hr["alt_review_critics"]), v_hr["alt_review_critics"]
    assert all(c["reviewer"]["reasoning_effort"] == "high" for c in v_hr["alt_review_critics"]), v_hr["alt_reviewers"]

    # Truncated on-disk bundle saves full_diff_path and surfaces it in pointer task
    open(f"{repo16}/src/auth_guard.py", "w").write("\n".join(f"def verify_token_{i}(tok): return len(tok) > {i}  # " + ("x" * 90) for i in range(700)) + "\n")
    v_trunc = core.verify_locked_task(
        p_hr["task_id"], repo_path=repo16, inline_bundle=False,
        state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16,
    )
    assert v_trunc["passed"] is True and v_trunc.get("full_diff_path") and os.path.isfile(v_trunc["full_diff_path"]), v_trunc
    assert v_trunc["full_diff_path"] in v_trunc["alt_review_delegate_task_args"]["task"], v_trunc["alt_review_delegate_task_args"]["task"]

    # 6. P0 #4: Extended telemetry (by_effort, by_role, orchestration_tax, usage) & audit-snapshot
    tel16 = core.summarize_telemetry(state_dir=s16, now_dt=now16)
    assert "by_effort" in tel16 and "by_role" in tel16 and "orchestration_tax" in tel16, tel16
    otax16 = tel16["orchestration_tax"]
    assert otax16["usage_reported_runs"] == 1 and otax16["input_tokens_total"] == 12000 and otax16["cost_usd_total"] == 0.042, otax16
    assert otax16["edit_runs"] >= 4 and otax16["cmd0_edit_count"] >= 1, otax16
    snap16 = core.build_audit_snapshot(state_dir=s16, runtime_dir=rdir, t3_settings_path=st16, now_dt=now16)
    snap16_txt = core.format_audit_snapshot(snap16)
    assert "## orchestration tax & effort (7d)" in snap16_txt and "cost=$0.042" in snap16_txt, snap16_txt
PYEOF
pass "P0 review recalibration, effort laddering/auto, usage telemetry, inline dedup & verify guidance verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 17: P1 Forward-Compat, Full-Stack Unhobbling, Context Governance,
#           Provider-Aware Warm Reuse, Elastic Scoring, Batch Blocking & Custom Gate
# ---------------------------------------------------------------------------
banner "Suite 17: P1 forward-compat, Unhobbling, context governance, warm reuse, elastic scoring, batch blocking & custom gate"
HOME="$H1" python3 - "$H1" "$REPO_ROOT" <<'PYEOF'
import json, os, shutil, stat, subprocess, sys, tempfile

h1, repo_root = sys.argv[1], sys.argv[2]
rdir = f"{h1}/.local/share/t3-dispatch"
sys.path.insert(0, f"{rdir}/lib")
import t3_dispatch_core as core

with tempfile.TemporaryDirectory(prefix="t3d-s17-") as tmp17:
    s17 = os.path.join(tmp17, "state")
    st17 = os.path.join(tmp17, "settings.json")
    repo17 = os.path.join(tmp17, "repo")
    os.makedirs(os.path.join(s17, "telemetry"), exist_ok=True)
    os.makedirs(os.path.join(repo17, "src/mod_a"), exist_ok=True)
    os.makedirs(os.path.join(repo17, "src/mod_b"), exist_ok=True)
    for fn in ("routing", "channels", "quirks", "model-prompts"):
        shutil.copyfile(f"{repo_root}/skills/t3-dispatch/templates/{fn}.example.toml", f"{s17}/{fn}.toml")
    with open(st17, "w", encoding="utf-8") as f:
        json.dump({
            "providerInstances": {
                "codex": {"driver": "codex", "enabled": True},
                "antigravity": {"driver": "antigravity", "enabled": True},
                "claude": {"driver": "claude", "enabled": True},
            }
        }, f)
    core.save_capabilities_snapshot({"providers": [
        {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
         "models": [
             {"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["low", "medium", "high", "xhigh"]}]},
             {"id": "gpt-6.1-sol", "options": [{"id": "reasoningEffort", "values": ["medium", "high", "xhigh"]}]},
         ]},
        {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
         "models": [
             {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["low", "medium", "high", "xhigh"]}]},
             {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["low", "medium", "high"]}]},
         ]},
        {"providerInstanceId": "claude", "driverKind": "claude", "canRunChildTask": True,
         "models": [{"id": "claude-sonnet-4-5", "options": [{"id": "effort", "values": ["medium", "high"]}]}]},
    ]}, state_dir=s17, t3_settings_path=st17)

    subprocess.run(["git", "-C", repo17, "init", "-q"], check=True)
    subprocess.run(["git", "-C", repo17, "config", "user.email", "t3@example.com"], check=True)
    subprocess.run(["git", "-C", repo17, "config", "user.name", "T3"], check=True)
    open(f"{repo17}/src/mod_a/a.py", "w").write("a = 1\n")
    open(f"{repo17}/src/mod_b/b.py", "w").write("b = 1\n")
    subprocess.run(["git", "-C", repo17, "add", "-A"], check=True)
    subprocess.run(["git", "-C", repo17, "commit", "-q", "-m", "init"], check=True)
    now17 = core.parse_iso_utc("2026-12-27T12:00:00Z")

    # 1. P1 #7: user_directive.options pass-through, strict_turn_budgets toggle (default False -> opt-in True), warm_ctx_cap_k override
    p_opt = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Forward-compat options test",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], verify_cmds=["python3 -c 'print(1)'"],
        user_directive={"options": {"fastMode": True, "thinkingBudget": 16000}},
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    opts = p_opt["delegate_task_args"]["target"]["options"]
    assert opts.get("fastMode") is True and opts.get("thinkingBudget") == 16000, opts
    assert "tool rounds" not in p_opt["delegate_task_args"]["task"], p_opt["delegate_task_args"]["task"]

    core.set_global_role_policy({"strict_turn_budgets": True, "warm_ctx_cap_k": 240}, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17)
    p_strict_turn = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Opt-in turn budget test",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], verify_cmds=["python3 -c 'print(1)'"],
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert "Target budget: `<= 20` tool rounds (advisory)" in p_strict_turn["delegate_task_args"]["task"], p_strict_turn["delegate_task_args"]["task"]
    ok_cap, rsn_cap, eff_cap = core.evaluate_warm_reuse(
        {"attempt": 1, "warm_rounds": 0, "mode": "edit", "role": "BUILDER"},
        "FAIL_CMD", ctx_k=180, child_thread_id="t-1", idle_s=30, max_input_k=512, family="google",
        cap_override_k=240,
    )
    assert ok_cap is True and eff_cap == 240, (ok_cap, rsn_cap, eff_cap)  # un-shackles 120K default cap
    ok_cap2, _, eff_cap2 = core.evaluate_warm_reuse(
        {"attempt": 1, "warm_rounds": 0, "mode": "edit", "role": "BUILDER"},
        "FAIL_CMD", ctx_k=180, child_thread_id="t-1", idle_s=30, max_input_k=200, family="openai",
        cap_override_k=240,
    )
    assert ok_cap2 is True and eff_cap2 == 200, (ok_cap2, eff_cap2)  # still clamped to model max_input_k
    core.set_global_role_policy({"strict_turn_budgets": False, "warm_ctx_cap_k": 0}, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17)

    # 2. P1 #9: Read-only SCANNER size-triggered spill, cold-restart tail recitation, critic report_path + dedup
    p_scan = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Scan repo for deprecated helpers",
        mode="read_only", role="SCANNER", anchors=["src/mod_a/a.py", "src/mod_b/b.py", "README.md"],
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert "Size-triggered spill" in p_scan["delegate_task_args"]["task"] and p_scan.get("artifact_path"), p_scan

    p_retry_base = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Refactor mod_a cleanly",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], frozen_globs=["src/mod_b/**"],
        verify_cmds=["python3 -c 'print(1)'"],
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    p_retry2 = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Refactor mod_a cleanly",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], frozen_globs=["src/mod_b/**"],
        verify_cmds=["python3 -c 'print(1)'"], retry_of=p_retry_base["task_id"],
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert "## Non-negotiables (Re-read)" in p_retry2["delegate_task_args"]["task"], p_retry2["delegate_task_args"]["task"]

    # Critic verdicts with server-side report_path reading + cross-critic deduplication
    c_rep1 = os.path.join(tmp17, "critic1.md")
    c_rep2 = os.path.join(tmp17, "critic2.md")
    open(c_rep1, "w").write("src/mod_a/a.py:1 missing null guard\nsrc/mod_a/a.py:1 check return type\n")
    open(c_rep2, "w").write("src/mod_a/a.py:1 missing null guard\nsrc/mod_a/a.py:2 handle negative input\n")
    v_cr = core.verify_locked_task(
        p_retry_base["task_id"], repo_path=repo17,
        critic_verdicts=[
            {"reviewer": "antigravity:gemini-4-neon", "verdict": "reject", "report_path": c_rep1},
            {"reviewer": "claude:claude-sonnet-4-5", "verdict": "reject", "report_path": c_rep2},
        ],
        state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert v_cr["review_recorded"] is True and v_cr["verdict"] == "reject", v_cr
    esc_goal = v_cr["escalation_plan"]["next_plan_args"]["goal"]
    assert esc_goal.count("missing null guard") == 1, esc_goal
    assert "handle negative input" in esc_goal and "check return type" in esc_goal, esc_goal

    # 3. P1 #10: Provider-aware warm_cache_ttl_by_family, read-only warm continuation, metrics_unknown & last_warm_rejected_reason
    core.set_global_role_policy(
        {"warm_cache_ttl_by_family": {"openai": 600, "anthropic": 120}},
        state_dir=s17, runtime_dir=rdir, t3_settings_path=st17,
    )
    p_oai = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Test OpenAI warm TTL",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], verify_cmds=["python3 -c 'import sys; sys.exit(1)'"],
        user_directive={"model": "codex:gpt-6.3-astra"},
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    open(f"{repo17}/src/mod_a/a.py", "w").write("a = 2\n")
    v_oai = core.verify_locked_task(
        p_oai["task_id"], repo_path=repo17, child_thread_id="th-oai", ctx_k=40, idle_s=450,
        state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert v_oai["escalation_plan"]["action"] == "warm_followup", v_oai["escalation_plan"]

    # Unknown metrics transparency when idle_s & ctx_k omitted (fresh ticket)
    subprocess.run(["git", "-C", repo17, "checkout", "--", "src/mod_a/a.py"], check=True)
    p_unk = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Test unknown metrics transparency",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], verify_cmds=["python3 -c 'import sys; sys.exit(1)'"],
        user_directive={"model": "codex:gpt-6.3-astra"},
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    open(f"{repo17}/src/mod_a/a.py", "w").write("a = 21\n")
    v_unk = core.verify_locked_task(
        p_unk["task_id"], repo_path=repo17, child_thread_id="th-oai-2",
        state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert set(v_unk["escalation_plan"].get("metrics_unknown") or []) == {"idle_s", "ctx_k"}, v_unk["escalation_plan"]

    # Anthropic shorter TTL (120s) rejects at idle_s=180 and records last_warm_rejected_reason on ticket
    subprocess.run(["git", "-C", repo17, "checkout", "--", "src/mod_a/a.py"], check=True)
    p_ant = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra", goal="Test Anthropic warm TTL",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], verify_cmds=["python3 -c 'import sys; sys.exit(1)'"],
        user_directive={"model": "claude:claude-sonnet-4-5"},
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    open(f"{repo17}/src/mod_a/a.py", "w").write("a = 22\n")
    v_ant = core.verify_locked_task(
        p_ant["task_id"], repo_path=repo17, child_thread_id="th-ant", ctx_k=40, idle_s=180,
        state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert v_ant["escalation_plan"]["action"] != "warm_followup" and v_ant["escalation_plan"].get("cold_restart_reason") == "prefix_cache_cold", v_ant["escalation_plan"]
    t_ant = core.load_ticket(s17, p_ant["task_id"])
    assert t_ant.get("last_warm_rejected_reason") == "prefix_cache_cold", t_ant
    subprocess.run(["git", "-C", repo17, "checkout", "--", "src/mod_a/a.py"], check=True)

    # Clean read-only MAPPER PASS exposes readonly_warm_followup
    p_map = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra", goal="Map auth module architecture",
        mode="read_only", role="MAPPER", repo_path=repo17,
        state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    v_map = core.verify_locked_task(
        p_map["task_id"], repo_path=repo17, child_thread_id="th-map", ctx_k=30, idle_s=20,
        state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert v_map["passed"] is True and (v_map.get("readonly_warm_followup") or {}).get("eligible") is True, v_map
    assert v_map["readonly_warm_followup"]["reason"] == "readonly_clean_followup", v_map["readonly_warm_followup"]

    # 4. P1 #11: Normalized domain matching, est_ctx_k window fit, compile.sh tier warning, by_reviewer telemetry
    assert core._domain_tags_match("python-backend", "backend-tdd") is True
    assert core._domain_tags_match("python-backend", "ios-swift") is False
    p_bigctx = core.plan_and_lock_task(
        caller_model="codex:gpt-6.3-astra", goal="Analyze huge 400k corpus",
        mode="edit", role="BUILDER", est_ctx_k=400,
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert p_bigctx["selected"]["model"] == "gemini-4-neon", p_bigctx["selected"]

    # compile.sh warns (non-blocking exit 0) when a model omits explicit capability_tier
    rt_warn_dir = os.path.join(tmp17, "compile-warn")
    os.makedirs(rt_warn_dir, exist_ok=True)
    for fn in ("routing", "channels", "quirks", "model-prompts"):
        shutil.copyfile(f"{repo_root}/skills/t3-dispatch/templates/{fn}.example.toml", f"{rt_warn_dir}/{fn}.toml")
    rtxt = open(f"{rt_warn_dir}/routing.toml", encoding="utf-8").read().replace("capability_tier = 2\n", "", 1)
    open(f"{rt_warn_dir}/routing.toml", "w", encoding="utf-8").write(rtxt)
    cw = subprocess.run(
        ["bash", f"{repo_root}/scripts/compile.sh", "--state-dir", rt_warn_dir, "--check"],
        capture_output=True, text=True,
    )
    assert cw.returncode == 0 and "[WARN]" in cw.stderr and "capability_tier" in cw.stderr, (cw.returncode, cw.stderr)

    tel17 = core.summarize_telemetry(state_dir=s17, now_dt=now17)
    assert "by_reviewer" in tel17 and "antigravity:gemini-4-neon" in tel17["by_reviewer"], tel17
    assert tel17["by_reviewer"]["antigravity:gemini-4-neon"]["rejects"] >= 1, tel17["by_reviewer"]

    # 5. P1 #12: Parallel batch conflict blocking + user_directive escape hatch + shared_decisions injection
    _base_kw = {"caller_model": "codex:gpt-6.3-astra", "repo_path": repo17, "runtime_dir": rdir}
    b_conf = core.plan_batch(
        [
            {**_base_kw, "goal": "Edit mod_a #1", "allow_globs": ["src/mod_a/**"]},
            {**_base_kw, "goal": "Edit mod_a #2", "allow_globs": ["src/mod_a/a.py"]},
            {**_base_kw, "goal": "Unscoped parallel edit"},
        ],
        state_dir=s17, t3_settings_path=st17, now_dt=now17,
    )
    assert b_conf["blocked"] == 3 and all(p.get("block_reason") == "PARALLEL_SCOPE_CONFLICT" for p in b_conf["plans"]), b_conf

    # Routine user_directive (effort/model/reason alone) MUST NOT bypass PARALLEL_SCOPE_CONFLICT!
    b_routine_ud = core.plan_batch(
        [
            {**_base_kw, "goal": "Edit mod_a #1", "allow_globs": ["src/mod_a/**"], "user_directive": {"effort": "high", "reason": "use high effort"}},
            {**_base_kw, "goal": "Edit mod_a #2", "allow_globs": ["src/mod_a/a.py"], "user_directive": {"effort": "high", "reason": "use high effort"}},
        ],
        state_dir=s17, t3_settings_path=st17, now_dt=now17,
    )
    assert b_routine_ud["blocked"] == 2 and all(p.get("block_reason") == "PARALLEL_SCOPE_CONFLICT" for p in b_routine_ud["plans"]), b_routine_ud

    # Explicit allow_scope_conflict=True acknowledges and overrides the parallel block
    b_ovr = core.plan_batch(
        [
            {**_base_kw, "goal": "Edit mod_a #1", "allow_globs": ["src/mod_a/**"], "user_directive": {"allow_scope_conflict": True, "reason": "explicitly ordered serial merge"}},
            {**_base_kw, "goal": "Edit mod_a #2", "allow_globs": ["src/mod_a/a.py"], "user_directive": {"allow_scope_conflict": True, "reason": "explicitly ordered serial merge"}},
        ],
        state_dir=s17, t3_settings_path=st17, now_dt=now17,
    )
    assert b_ovr["blocked"] == 0, b_ovr

    _sd_list = ["Freeze ErrorCode enum values", "All timestamps must be UTC ISO-8601"]
    b_sd = core.plan_batch(
        [
            {**_base_kw, "goal": "Update mod_a", "allow_globs": ["src/mod_a/**"], "verify_cmds": ["python3 -c 'print(1)'"], "shared_decisions": _sd_list},
            {**_base_kw, "goal": "Update mod_b", "allow_globs": ["src/mod_b/**"], "verify_cmds": ["python3 -c 'print(1)'"], "shared_decisions": _sd_list},
        ],
        state_dir=s17, t3_settings_path=st17, now_dt=now17,
    )
    assert b_sd["blocked"] == 0 and len(b_sd["plans"]) == 2, b_sd
    for pl in b_sd["plans"]:
        btxt = pl["delegate_task_args"]["task"]
        assert "## Shared Decisions (Immutable Across Parallel Workers)" in btxt and "Freeze ErrorCode enum values" in btxt, btxt

    # 6. P1 #13: Zero-tax repo-local .t3-dispatch/custom-gate.sh hook (pass, fail, --no-custom-gate)
    hook_dir = os.path.join(repo17, ".t3-dispatch")
    os.makedirs(hook_dir, exist_ok=True)
    hook_file = os.path.join(hook_dir, "custom-gate.sh")
    marker_file = os.path.join(tmp17, "hook_env.txt")
    open(hook_file, "w").write(
        "#!/usr/bin/env bash\n"
        f'echo "TID=$T3_DISPATCH_TASK_ID TOUCHED=$T3_DISPATCH_TOUCHED_FILES" > "{marker_file}"\n'
        "exit 0\n"
    )
    os.chmod(hook_file, os.stat(hook_file).st_mode | stat.S_IXUSR)
    subprocess.run(["git", "-C", repo17, "add", ".t3-dispatch/custom-gate.sh"], check=True)
    subprocess.run(["git", "-C", repo17, "commit", "-q", "-m", "add passing custom gate"], check=True)
    p_cg = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Test custom gate hook",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], verify_cmds=["python3 -c 'print(1)'"],
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    open(f"{repo17}/src/mod_a/a.py", "w").write("a = 42\n")
    v_cg_ok = core.verify_locked_task(
        p_cg["task_id"], repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert v_cg_ok["passed"] is True and os.path.isfile(marker_file), v_cg_ok
    mtxt = open(marker_file).read()
    assert f"TID={p_cg['task_id']}" in mtxt and "src/mod_a/a.py" in mtxt, mtxt
    subprocess.run(["git", "-C", repo17, "checkout", "--", "src/mod_a/a.py"], check=True)

    open(hook_file, "w").write("#!/usr/bin/env bash\necho 'INVARIANT VIOLATION: forbidden dependency' >&2\nexit 7\n")
    os.chmod(hook_file, os.stat(hook_file).st_mode | stat.S_IXUSR)
    subprocess.run(["git", "-C", repo17, "add", ".t3-dispatch/custom-gate.sh"], check=True)
    subprocess.run(["git", "-C", repo17, "commit", "-q", "-m", "switch custom gate to fail"], check=True)
    p_cg_fail = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal="Test failing custom gate hook",
        mode="edit", role="BUILDER", allow_globs=["src/mod_a/**"], verify_cmds=["python3 -c 'print(1)'"],
        repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    open(f"{repo17}/src/mod_a/a.py", "w").write("a = 43\n")
    v_cg_fail = core.verify_locked_task(
        p_cg_fail["task_id"], repo_path=repo17, state_dir=s17, runtime_dir=rdir, t3_settings_path=st17, now_dt=now17,
    )
    assert v_cg_fail["passed"] is False and v_cg_fail["exit_code"] == 4 and v_cg_fail["stage1_status"] == "FAIL_CMD", v_cg_fail
    assert v_cg_fail.get("failed_cmd") == ".t3-dispatch/custom-gate.sh" and v_cg_fail.get("fail_log_path"), v_cg_fail

    # --no-custom-gate skips the failing hook cleanly
    skip_proc = subprocess.run(
        ["bash", f"{rdir}/scripts/verify-diff.sh", "--repo", repo17, "--base", "HEAD", "--state-dir", s17,
         "--allow", "src/mod_a/**", "--no-custom-gate", "--no-ledger"],
        capture_output=True, text=True,
    )
    assert skip_proc.returncode == 0, (skip_proc.returncode, skip_proc.stdout, skip_proc.stderr)

    # 7. P1 #8: collect-diff.sh --weekly emits Full-Stack Unhobbling signals
    s_unh = os.path.join(tmp17, "unhobble")
    os.makedirs(os.path.join(s_unh, "telemetry"), exist_ok=True)
    for fn in ("routing", "quirks", "model-prompts"):
        shutil.copyfile(f"{repo_root}/skills/t3-dispatch/templates/{fn}.example.toml", f"{s_unh}/{fn}.toml")
    open(f"{s_unh}/channels.toml", "w").write(
        '[[channels]]\nid = "t3-subscriptions"\nprovider_family = "mixed"\nstatus = "healthy"\ncost_multiplier = 0.0\npriority = 1\n'
    )
    with open(os.path.join(s_unh, "telemetry", "outcomes.jsonl"), "w") as lf:
        for i in range(8):
            lf.write(json.dumps({
                "ts": f"2026-12-27T10:0{i}:00Z", "model": "gpt-6.3-astra", "channel": "t3-subscriptions",
                "effort": "high", "domain": "backend-tdd", "mode": "edit", "attempt": 1,
                "task_id": f"t-unh-{i}", "root_task_id": f"t-unh-{i}", "stage1": "PASS",
                "needs_alt_review": True, "high_risk": False, "cmd_count": 1,
                "input_tokens": 5000, "output_tokens": 400, "cost_usd_est": 0.25,
            }) + "\n")
    with open(os.path.join(s_unh, "telemetry", "reviews.jsonl"), "w") as rf:
        for i in range(6):
            rf.write(json.dumps({
                "ts": f"2026-12-27T10:1{i}:00Z", "task_id": f"t-unh-{i}", "model": "gpt-6.3-astra",
                "reviewer": "antigravity:gemini-4-neon", "verdict": "approve",
            }) + "\n")
    cd_proc = subprocess.run(
        ["bash", f"{repo_root}/scripts/collect-diff.sh", "--weekly",
         "--state-dir", s_unh, "--now", "2026-12-27T12:00:00Z"],
        capture_output=True, text=True,
    )
    assert cd_proc.returncode == 0, (cd_proc.returncode, cd_proc.stderr)
    wk17 = cd_proc.stdout
    assert "[SUBTRACT_REVIEW_TAX]" in wk17, wk17
    assert "[SUBTRACT_EFFORT_OVERKILL]" in wk17, wk17
    assert "[SUBTRACT_TURN_CAP]" in wk17, wk17
    assert "**Orchestration Tax Summary:**" in wk17 and "cost(8 runs)=$2.0000" in wk17, wk17
PYEOF
pass "P1 forward-compat, Unhobbling, context governance, warm reuse, elastic scoring, batch blocking & custom gate verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 18: Audit Hardening (D1-D6, Risk Recalibration, Warm Remaining TTL,
#           auto vs omit, cross_family, Spaces in Repo Path, Telemetry Denominators)
# ---------------------------------------------------------------------------
banner "Suite 18: Audit hardening (D1-D6, cross_family, spaces-in-path, TTL, risk recalibration, telemetry)"
HOME="$H1" python3 - "$H1" "$REPO_ROOT" <<'PYEOF'
import json, os, shutil, stat, subprocess, sys, tempfile

h1, repo_root = sys.argv[1], sys.argv[2]
rdir = f"{h1}/.local/share/t3-dispatch"
sys.path.insert(0, f"{rdir}/lib")
import t3_dispatch_core as core
import mcp_server

tmp18 = tempfile.mkdtemp(prefix="t3d-s18-")
s18 = os.path.join(tmp18, "state")
st18 = os.path.join(tmp18, "settings.json")
repo18 = os.path.join(tmp18, "repo with spaces")
os.makedirs(s18, exist_ok=True)
os.makedirs(os.path.join(repo18, "src"), exist_ok=True)
os.makedirs(os.path.join(repo18, "docs"), exist_ok=True)
for fn in ("routing", "channels", "quirks", "model-prompts"):
    shutil.copyfile(f"{repo_root}/skills/t3-dispatch/templates/{fn}.example.toml", f"{s18}/{fn}.toml")
open(st18, "w").write(json.dumps({"providers": {
    "codex": {"enabled": True}, "antigravity": {"enabled": True}, "claude": {"enabled": True},
}}))
core.save_capabilities_snapshot({"providers": [
    {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
     "models": [
         {"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["low", "medium", "high", "xhigh"]}]},
         {"id": "gpt-6.1-sol", "options": [{"id": "reasoningEffort", "values": ["medium", "high"]}]},
     ]},
    {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
     "models": [
         {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["low", "medium", "high"]}]},
         {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["medium", "high"]}]},
     ]},
    {"providerInstanceId": "claude", "driverKind": "claude", "canRunChildTask": True,
     "models": [{"id": "claude-sonnet-4-5", "options": [{"id": "effort", "values": ["auto", "medium", "high"]}]}]},
]}, state_dir=s18, t3_settings_path=st18)
subprocess.run(["git", "-C", repo18, "init", "-q"], check=True)
subprocess.run(["git", "-C", repo18, "config", "user.email", "t3@example.com"], check=True)
subprocess.run(["git", "-C", repo18, "config", "user.name", "T3"], check=True)
open(os.path.join(repo18, "src", "clock.py"), "w").write("tick = 1\n")
open(os.path.join(repo18, "docs", "token-guide.md"), "w").write("# Token Guide\n")
subprocess.run(["git", "-C", repo18, "add", "-A"], check=True)
subprocess.run(["git", "-C", repo18, "commit", "-q", "-m", "init"], check=True)
now18 = core.parse_iso_utc("2026-12-27T12:00:00Z")

# D1: Global managed rule block releases native fast path
rb = core.build_global_rule_block("antigravity")
assert "native fork subagents" in rb and "instead of in-thread grinding" not in rb, rb

# D2: MCP batch merge unions frozen_globs & routine batch user_directive stays blocked
old_sdir = os.environ.get("T3_DISPATCH_STATE_DIR")
old_t3s = os.environ.get("T3_CODE_SETTINGS_PATH")
os.environ["T3_DISPATCH_STATE_DIR"] = s18
os.environ["T3_CODE_SETTINGS_PATH"] = st18
try:
    b_mcp = mcp_server.dispatch_tool_call("dispatch_plan", {
        "caller_model": "codex:gpt-6.3-astra",
        "repo_path": repo18,
        "frozen_globs": ["src/frozen_a.py"],
        "user_directive": {"effort": "high"},
        "tasks": [
            {"goal": "T1", "allow_globs": ["src/clock.py"], "frozen_globs": ["src/frozen_b.py"]},
            {"goal": "T2", "allow_globs": ["src/clock.py"]},
        ],
    })
    assert b_mcp["blocked"] == 2 and all(p.get("block_reason") == "PARALLEL_SCOPE_CONFLICT" for p in b_mcp["plans"]), b_mcp
    b_union = mcp_server.dispatch_tool_call("dispatch_plan", {
        "caller_model": "codex:gpt-6.3-astra",
        "repo_path": repo18,
        "frozen_globs": ["src/frozen_a.py"],
        "tasks": [
            {"goal": "T1", "allow_globs": ["src/clock.py"], "frozen_globs": ["src/frozen_b.py"], "verify_cmds": ["python3 -c 'print(1)'"]},
            {"goal": "T2", "allow_globs": ["docs/**"]},
        ],
    })
    assert b_union["blocked"] == 0, b_union
    assert "src/frozen_a.py" in b_union["plans"][0]["delegate_task_args"]["task"] and "src/frozen_b.py" in b_union["plans"][0]["delegate_task_args"]["task"]
finally:
    if old_sdir is None: os.environ.pop("T3_DISPATCH_STATE_DIR", None)
    else: os.environ["T3_DISPATCH_STATE_DIR"] = old_sdir
    if old_t3s is None: os.environ.pop("T3_CODE_SETTINGS_PATH", None)
    else: os.environ["T3_CODE_SETTINGS_PATH"] = old_t3s

# D3: _escalate_effort_step clamps unsupported prior effort; auto vs omit; extra_options cannot clobber effort key
assert core._escalate_effort_step("high", "high", ["low", "medium"]) == "medium"
assert core._escalate_effort_step("xhigh", "high", ["low", "medium"]) == "medium"
a_auto = core.build_delegate_task_args(
    {"instance_id": "claude", "model_id": "claude-sonnet-4-5", "t3_provider": "claude", "effort_option_id": "effort", "allowed_efforts": ["auto", "medium", "high"]},
    "auto", "task", "title", "implementation", "req-auto",
)
assert a_auto["target"].get("options") == {"effort": "auto"}, a_auto
a_omit = core.build_delegate_task_args(
    {"instance_id": "claude", "model_id": "claude-sonnet-4-5", "t3_provider": "claude", "effort_option_id": "effort", "allowed_efforts": ["auto", "medium", "high"]},
    "omit", "task", "title", "implementation", "req-omit",
)
assert "options" not in a_omit["target"], a_omit
a_no_clobber = core.build_delegate_task_args(
    {"instance_id": "codex", "model_id": "gpt-6.3-astra", "t3_provider": "codex", "effort_option_id": "reasoningEffort", "allowed_efforts": ["low", "medium", "high"]},
    "medium", "task", "title", "implementation", "req-nc",
    extra_options={"reasoningEffort": "xhigh", "serviceTier": "priority"},
)
assert a_no_clobber["target"]["options"] == {"reasoningEffort": "medium", "serviceTier": "priority"}, a_no_clobber

# D4: Telemetry partial-coverage denominators & token-only runs keep cost_usd_total=None
t_dir = os.path.join(s18, "telemetry")
os.makedirs(t_dir, exist_ok=True)
with open(os.path.join(t_dir, "outcomes.jsonl"), "w") as lf:
    lf.write(json.dumps({"ts": "2026-12-27T11:00:00Z", "task_id": "t1", "root_task_id": "r1", "model": "gpt-6.3-astra", "channel": "t3-subscriptions", "effort": "medium", "mode": "edit", "stage1": "PASS", "input_tokens": 4000}) + "\n")
tel_tok_only = core.summarize_telemetry(state_dir=s18, now_dt=now18)
assert tel_tok_only["orchestration_tax"]["input_tokens_total"] == 4000 and tel_tok_only["orchestration_tax"]["cost_usd_total"] is None, tel_tok_only["orchestration_tax"]
with open(os.path.join(t_dir, "outcomes.jsonl"), "a") as lf:
    lf.write(json.dumps({"ts": "2026-12-27T11:05:00Z", "task_id": "t2", "root_task_id": "r2", "model": "gpt-6.3-astra", "channel": "t3-subscriptions", "effort": "medium", "mode": "edit", "stage1": "PASS", "cost_usd_est": 2.0}) + "\n")
tel_mixed = core.summarize_telemetry(state_dir=s18, now_dt=now18)
assert tel_mixed["orchestration_tax"]["cost_usd_total"] == 2.0 and tel_mixed["orchestration_tax"]["cost_per_pass_usd"] == 2.0, tel_mixed["orchestration_tax"]

# D5: UTF-8 byte cap in _cap_failure_summary (1200 CJK chars -> <=1200 UTF-8 bytes!)
cjk_fail = ("中文报错信息" * 300) + "\n[VERIFY-DIFF: FAIL_CMD] exit=1"
capped_cjk = core._cap_failure_summary(cjk_fail)
assert len(capped_cjk.encode("utf-8")) <= 1200 and "[VERIFY-DIFF: FAIL_CMD]" in capped_cjk, (len(capped_cjk.encode("utf-8")), capped_cjk)

# D6 + Risk recalibration: repo with spaces, custom-gate.sh does NOT mask unverified_code_edit, clock.py & docs/token-guide.md NOT high_risk, verified 30-line churn skips alt review
os.makedirs(os.path.join(repo18, ".t3-dispatch"), exist_ok=True)
cg_path = os.path.join(repo18, ".t3-dispatch", "custom-gate.sh")
open(cg_path, "w").write("#!/usr/bin/env bash\nexit 0\n")
os.chmod(cg_path, os.stat(cg_path).st_mode | stat.S_IXUSR)
subprocess.run(["git", "-C", repo18, "add", ".t3-dispatch/custom-gate.sh"], check=True)
subprocess.run(["git", "-C", repo18, "commit", "-q", "-m", "add custom gate in spaced repo"], check=True)

p_sp = core.plan_and_lock_task(
    caller_model="antigravity:gemini-4-carbon", goal="Edit clock helper without verify_cmds",
    mode="edit", role="BUILDER", allow_globs=["src/**", "docs/**"],
    repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
)
open(os.path.join(repo18, "src", "clock.py"), "w").write("\n".join(f"def tick_{i}(): return {i}" for i in range(35)) + "\n")
open(os.path.join(repo18, "docs", "token-guide.md"), "w").write("# Token Guide\nUpdated\n")
v_sp_nover = core.verify_locked_task(p_sp["task_id"], repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18)
assert v_sp_nover["passed"] is True and v_sp_nover["high_risk"] is False and v_sp_nover["needs_alt_review"] is True, v_sp_nover
assert "unverified_code_edit" in v_sp_nover["summary"], v_sp_nover["summary"]

subprocess.run(["git", "-C", repo18, "checkout", "--", "src/clock.py", "docs/token-guide.md"], check=True)
p_sp_ver = core.plan_and_lock_task(
    caller_model="antigravity:gemini-4-carbon", goal="Edit clock helper with verify_cmds",
    mode="edit", role="BUILDER", allow_globs=["src/**", "docs/**"], verify_cmds=["python3 -c 'print(1)'"],
    repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
)
open(os.path.join(repo18, "src", "clock.py"), "w").write("\n".join(f"def tick_{i}(): return {i}" for i in range(35)) + "\n")
open(os.path.join(repo18, "docs", "token-guide.md"), "w").write("# Token Guide\nUpdated\n")
v_sp_ver = core.verify_locked_task(p_sp_ver["task_id"], repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18)
assert v_sp_ver["passed"] is True and v_sp_ver["high_risk"] is False and v_sp_ver["needs_alt_review"] is False, v_sp_ver

# Warm remaining TTL: idle_s=299 with ttl=300 -> remaining_ttl_s == 1
esc_ttl = core.build_escalation_plan(
    {"task_id": "t-ttl", "attempt": 1, "warm_rounds": 0, "mode": "edit", "role": "BUILDER", "goal": "fix", "max_input_k": 200, "family": "openai"},
    "FAIL_CMD", "err", child_thread_id="ct-1", ctx_k=40, idle_s=299, warm_cache_ttl_s=300, now_dt=now18,
)
assert esc_ttl["action"] == "warm_followup" and esc_ttl["remaining_ttl_s"] == 1 and esc_ttl["cache_expires_at"] == "2026-12-27T12:00:01Z", esc_ttl

# Generic cross_family=True guarantees non-Gemini worker for Gemini caller on DEEP_RCA; est_ctx_k=400 overrides 272K primary
p_cf = core.plan_and_lock_task(
    caller_model="antigravity:gemini-4-neon", goal="Independent pre-code architecture audit",
    mode="read_only", role="DEEP_RCA", cross_family=True, est_ctx_k=150, shared_decisions=["Keep invariant X"],
    repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
)
assert p_cf["delegation_blocked"] is False and p_cf["selected"]["family"] != "gemini", p_cf["selected"]

# Quota reroute preserves cross_family, est_ctx_k, and shared_decisions (never reroutes back onto caller's own family!)
v_cf_q = core.verify_locked_task(
    p_cf["task_id"], repo_path=repo18, quota_exhausted=True, reset_in="5h",
    state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
)
rr_cf = v_cf_q["rerouted_plan"]
assert rr_cf and rr_cf["selected"]["family"] != "gemini", rr_cf
assert "Keep invariant X" in rr_cf["delegate_task_args"]["task"], rr_cf
rr_cf_t = core.load_ticket(s18, rr_cf["task_id"])
assert rr_cf_t["cross_family"] is True and rr_cf_t["est_ctx_k"] == 150 and rr_cf_t["shared_decisions"] == ["Keep invariant X"], rr_cf_t
core.clear_quota_snooze("all", state_dir=s18)

# Auto/omit tie-break & discrete-model retry clamping
assert core.nearest_legal_effort("low", ["auto", "medium", "high"]) == "medium"
assert core._escalate_effort_step("auto", "high", ["medium", "high"]) == "high"
assert core._escalate_effort_step("omit", "high", ["medium", "high"]) == "high"

# .t3-dispatch/* tampering is blocked as a protected config path (FAIL_SCOPE)
p_tamper = core.plan_and_lock_task(
    caller_model="antigravity:gemini-4-carbon", goal="Unscoped edit attempting to alter custom gate",
    mode="edit", role="BUILDER", repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
)
open(cg_path, "w").write("#!/usr/bin/env bash\necho pwned\nexit 0\n")
v_tamper = core.verify_locked_task(p_tamper["task_id"], repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18)
assert v_tamper["passed"] is False and v_tamper["stage1_status"] == "FAIL_SCOPE", v_tamper
subprocess.run(["git", "-C", repo18, "checkout", "--", ".t3-dispatch/custom-gate.sh"], check=True)

# Multi-file docs-only edit (>=4 files, >=150 LoC, 0 cmds) suppresses review; review_mode="sampled" is reachable for verified code edits
subprocess.run(["git", "-C", repo18, "checkout", "--", "src/clock.py", "docs/token-guide.md"], check=True)
p_docs4 = core.plan_and_lock_task(
    caller_model="antigravity:gemini-4-carbon", goal="Expand four documentation files",
    mode="edit", role="BUILDER", allow_globs=["docs/**"],
    repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
)
for d_i in range(4):
    open(os.path.join(repo18, "docs", f"doc_{d_i}.md"), "w").write("\n".join(f"line {j}" for j in range(45)) + "\n")
v_docs4 = core.verify_locked_task(p_docs4["task_id"], repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18)
assert v_docs4["passed"] is True and v_docs4["needs_alt_review"] is False and v_docs4.get("review_suppressed_reason") == "docs_only_non_sensitive", v_docs4
subprocess.run(["git", "-C", repo18, "clean", "-fd", "-q"], check=True)

# Unverified multi-file test-only diff must NOT be misclassified as docs_only_non_sensitive
os.makedirs(os.path.join(repo18, "tests"), exist_ok=True)
p_test4 = core.plan_and_lock_task(
    caller_model="antigravity:gemini-4-carbon", goal="Refactor four test files without verify_cmds",
    mode="edit", role="BUILDER", allow_globs=["tests/**"],
    repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
)
for t_i in range(4):
    open(os.path.join(repo18, "tests", f"test_mod_{t_i}.py"), "w").write("\n".join(f"assert {j} == {j}" for j in range(40)) + "\n")
v_test4 = core.verify_locked_task(p_test4["task_id"], repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18)
assert v_test4["passed"] is True and v_test4["needs_alt_review"] is True and v_test4.get("review_suppressed_reason", "") != "docs_only_non_sensitive", v_test4
subprocess.run(["git", "-C", repo18, "clean", "-fd", "-q"], check=True)

core.set_global_role_policy({"review_mode": "sampled"}, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18)
sampled_outcomes = set()
for s_i in range(12):
    p_smp = core.plan_and_lock_task(
        caller_model="antigravity:gemini-4-carbon", goal=f"Sampled code edit {s_i}",
        mode="edit", role="BUILDER", allow_globs=["src/**"], verify_cmds=["python3 -c 'print(1)'"],
        repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
    )
    open(os.path.join(repo18, "src", "clock.py"), "w").write("\n".join(f"def tick_{s_i}_{j}(): return {j}" for j in range(35)) + "\n")
    v_smp = core.verify_locked_task(p_smp["task_id"], repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18)
    sampled_outcomes.add((v_smp["needs_alt_review"], v_smp.get("review_suppressed_reason", "")))
    subprocess.run(["git", "-C", repo18, "checkout", "--", "src/clock.py"], check=True)
assert any(r == "sampled_skip" for _n, r in sampled_outcomes), sampled_outcomes
core.set_global_role_policy({"review_mode": "risk_gated"}, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18)

p_bigctx = core.plan_and_lock_task(
    caller_model="antigravity:gemini-4-carbon", goal="Large context edit",
    mode="edit", role="BUILDER", est_ctx_k=400, allow_globs=["src/**"], verify_cmds=["python3 -c 'print(1)'"],
    repo_path=repo18, state_dir=s18, runtime_dir=rdir, t3_settings_path=st18, now_dt=now18,
)
assert p_bigctx["selected"]["model"] == "gemini-4-neon", p_bigctx["selected"]  # 512K beats 272K primary
PYEOF
pass "Audit hardening (D1-D6, cross_family, spaces-in-path, warm TTL, risk recalibration, telemetry) verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 19: t3-dispatch-audit P0/P1 Hardening (7d prompt/quirk expiry parity,
#           reachable GC, :batch filter, Model/Mode/Pre-Post rollup, audit-snapshot drift & sync-capabilities)
# ---------------------------------------------------------------------------
banner "Suite 19: t3-dispatch-audit P0/P1 hardening (expiry parity, GC, batch filter, drift & sync-capabilities)"
HOME="$H1" python3 - "$H1" "$REPO_ROOT" <<'PYEOF'
import json, os, shutil, subprocess, sys, tempfile

h1, repo_root = sys.argv[1], sys.argv[2]
rdir = f"{h1}/.local/share/t3-dispatch"
cli = f"{h1}/.local/bin/t3-dispatch"
sys.path.insert(0, f"{repo_root}/lib")
import t3_dispatch_core as core

tmp19 = tempfile.mkdtemp(prefix="t3d-s19-")
s19 = os.path.join(tmp19, "state")
st19 = os.path.join(tmp19, "settings.json")
os.makedirs(os.path.join(s19, "telemetry"), exist_ok=True)
os.makedirs(os.path.join(s19, "proposals"), exist_ok=True)
os.makedirs(os.path.join(s19, "cache", "bundles"), exist_ok=True)
for fn in ("routing", "channels", "quirks", "model-prompts"):
    shutil.copyfile(f"{repo_root}/skills/t3-dispatch/templates/{fn}.example.toml", f"{s19}/{fn}.toml")

# Seed settings + capabilities via `t3-dispatch sync-capabilities` CLI
open(st19, "w").write(json.dumps({"providers": {
    "codex": {"enabled": True}, "antigravity": {"enabled": True},
}}))
cap_payload = {"providers": [
    {"providerInstanceId": "codex", "driverKind": "codex", "canRunChildTask": True,
     "models": [{"id": "gpt-6.3-astra", "options": [{"id": "reasoningEffort", "values": ["low", "medium", "high", "xhigh"]}]}]},
    {"providerInstanceId": "antigravity", "driverKind": "antigravity", "canRunChildTask": True,
     "models": [
         {"id": "gemini-4-neon", "options": [{"id": "thought_level", "values": ["low", "medium", "high", "xhigh"]}]},
         {"id": "gemini-4-carbon", "options": [{"id": "thought_level", "values": ["medium", "high"]}]},
     ]},
]}
env19 = dict(os.environ)
env19.update({
    "HOME": h1, "T3_DISPATCH_HOME": repo_root,
    "T3_DISPATCH_STATE_DIR": s19, "T3_SETTINGS_PATH": st19,
})
env19.pop("BASH_ENV", None)
sp = subprocess.run([f"{repo_root}/bin/t3-dispatch", "sync-capabilities"], input=json.dumps(cap_payload), env=env19, capture_output=True, text=True)
assert sp.returncode == 0 and "Synced 3 model(s)" in sp.stdout, (sp.returncode, sp.stdout, sp.stderr)
assert os.path.isfile(os.path.join(s19, "cache", "t3_capabilities.json"))

# 1. _latest_audit_date ignores unapplied digests/proposals and honors applied proposals
open(os.path.join(s19, "proposals", "2026-12-23-weekly-proposal.md"), "w").write("# old\n\n## Applied 2026-12-23 10:00Z\n- ok\n")
open(os.path.join(s19, "proposals", "2026-12-27-weekly-digest.md"), "w").write("# digest only\n")
open(os.path.join(s19, "proposals", "2026-12-27-draft-proposal.md"), "w").write("# unapplied proposal\n")
assert core._latest_audit_date(s19) == "2026-12-23", core._latest_audit_date(s19)

# 2. audit-snapshot surfaces prompt_effort_overrides, global_policy & inventory_drift
with open(os.path.join(s19, "model-prompts.toml"), "a", encoding="utf-8") as pf:
    pf.write(
        '\n[[prompts]]\nid = "neon-hard-high"\ntarget = "antigravity:gemini-4-neon"\nstatus = "trial"\n'
        'created_at = "2026-12-16"\nttl_days = 14\ndefault_effort = "high"\n'
        'edit_prompt = "' + ("word " * 125).strip() + '"\n'
    )
# Remove banned_efforts=["xhigh"] on gemini-4-neon (not gemini-helium!) + add stale model lacking capability_tier
rt_txt = open(os.path.join(s19, "routing.toml"), "r", encoding="utf-8").read()
neon_idx = rt_txt.index('id = "gemini-4-neon"')
neon_ban_idx = rt_txt.index('banned_efforts = ["xhigh"]', neon_idx)
rt_txt = rt_txt[:neon_ban_idx] + 'banned_efforts = []' + rt_txt[neon_ban_idx + len('banned_efforts = ["xhigh"]'):]
rt_txt += (
    '\n[[models]]\nid = "stale-removed-model"\nt3_provider = "codex"\nfamily = "openai"\n'
    'preferred_channel = "t3-subscriptions"\nmax_input_k = 128\nallowed_efforts = ["low"]\n'
    'banned_efforts = []\ndisqualified_from_review = true\ndomain_strengths = []\n'
)
open(os.path.join(s19, "routing.toml"), "w", encoding="utf-8").write(rt_txt)
snap19 = core.build_audit_snapshot(state_dir=s19, runtime_dir=repo_root, t3_settings_path=st19, now_dt=core.parse_iso_utc("2026-12-27T12:00:00Z"))
assert snap19["last_audit"] == "2026-12-23", snap19["last_audit"]
assert any(x["id"] == "neon-hard-high" and x["default_effort"] == "high" for x in snap19["prompt_effort_overrides"]), snap19["prompt_effort_overrides"]
assert "stale-removed-model" in snap19["inventory_drift"]["stale_models"], snap19["inventory_drift"]
assert "stale-removed-model" in snap19["inventory_drift"]["missing_tier"], snap19["inventory_drift"]
assert any("gemini-4-neon(+xhigh)" in x for x in snap19["inventory_drift"]["effort_drift"]), snap19["inventory_drift"]
snap19_txt = core.format_audit_snapshot(snap19)
assert "## policy_global" in snap19_txt and "## prompt_effort_overrides" in snap19_txt and "## inventory_drift" in snap19_txt, snap19_txt

# 3. collect-diff.sh --weekly: 7d prompt+quirk expiry, combined 120w budget, :batch filter, reachable GC,
#    semantic high_risk parity, effort-overkill on lower high-winrate, Model/Mode/Pre-Post rollup & 30-row domain cap
cat_file = os.path.join(tmp19, "cat.json")
open(cat_file, "w").write(json.dumps({"data": [
    {"id": "anthropic/claude-opus-5.6", "context_length": 1000000, "pricing": {"prompt": "0.000004", "completion": "0.00002"}},
    {"id": "anthropic/claude-opus-5.6:batch", "context_length": 1000000, "pricing": {"prompt": "0.000002", "completion": "0.00001"}},
]}))
# Seed old baseline containing a legacy :batch key so upgrade emits ZERO :batch REMOVED_MODEL noise
open(os.path.join(s19, "cache", "baseline_mock-cat.json"), "w").write(json.dumps({
    "anthropic/claude-opus-5.6": {"context_length": 1000000, "input_per_1m": 4.0, "output_per_1m": 20.0, "cache_per_1m": None},
    "anthropic/claude-opus-5.6:batch": {"context_length": 1000000, "input_per_1m": 2.0, "output_per_1m": 10.0, "cache_per_1m": None},
}))
open(os.path.join(s19, "channels.toml"), "w").write(
    f'[[channels]]\nid = "mock-cat"\nprovider_family = "aggregator"\ncatalog_url = "file://{cat_file}"\nstatus = "healthy"\ncost_multiplier = 1.0\npriority = 1\n'
)
# Plant an expired bundle file (>14d old mtime) to verify opportunistic GC actually runs (not dead code!)
old_bundle = os.path.join(s19, "cache", "bundles", "stale-bundle.txt")
open(old_bundle, "w").write("stale")
old_ts = core.parse_iso_utc("2026-12-01T00:00:00Z").timestamp()
os.utime(old_bundle, (old_ts, old_ts))

# Seed outcomes: 35 distinct domains (tests 30-row cap), pre/post 12-23, semantic high_risk via risk_reasons,
# high effort (80% win) vs medium (100% win), and 2 concurrent read_only FAIL_SCOPE collisions
with open(os.path.join(s19, "telemetry", "outcomes.jsonl"), "w", encoding="utf-8") as lf:
    for i in range(35):
        ts_day = "2026-12-21" if i < 5 else "2026-12-25"
        ok = False if i in (0, 6, 7) else True
        lf.write(json.dumps({
            "ts": f"{ts_day}T10:{i:02d}:00Z", "model": "gemini-4-neon", "channel": "t3-subscriptions",
            "effort": "high", "domain": f"dom-{i:02d}", "mode": "edit", "attempt": 1,
            "task_id": f"t-n-{i}", "root_task_id": f"t-n-{i}",
            "stage1": "PASS" if ok else "FAIL_SHORTCUT",
            "detail": "" if ok else "hits=1 [lint_suppress@a.py:1]",
            "needs_alt_review": ok, "high_risk": None,
            "risk_reasons": "sensitive_domain_path" if (ok and i == 10) else "none",
            "cmd_count": 1, "worker_elapsed_s": 600,
        }) + "\n")
    for j in range(4):
        lf.write(json.dumps({
            "ts": f"2026-12-26T11:0{j}:00Z", "model": "gemini-4-neon", "channel": "t3-subscriptions",
            "effort": "medium", "domain": "dom-med", "mode": "edit", "attempt": 1,
            "task_id": f"t-m-{j}", "root_task_id": f"t-m-{j}", "stage1": "PASS",
            "needs_alt_review": True, "high_risk": False, "cmd_count": 1, "worker_elapsed_s": 200,
        }) + "\n")
    for k in range(2):
        lf.write(json.dumps({
            "ts": f"2026-12-26T12:00:{k*20:02d}Z", "model": "gemini-helium", "channel": "t3-subscriptions",
            "effort": "low", "domain": "scan", "mode": "read_only", "attempt": 1,
            "task_id": f"t-ro-{k}", "root_task_id": f"t-ro-{k}", "stage1": "FAIL_SCOPE",
            "detail": "read_only_violation: touched 2 file(s) [deploy/.env,docs/OPS.md]",
            "cmd_count": 0,
        }) + "\n")

cd19 = subprocess.run(
    ["bash", f"{repo_root}/scripts/collect-diff.sh", "--weekly",
     "--state-dir", s19, "--now", "2026-12-27T12:00:00Z"],
    env=env19, capture_output=True, text=True,
)
assert cd19.returncode == 0, (cd19.returncode, cd19.stderr)
wk19 = cd19.stdout
assert ":batch" not in wk19, wk19[:1200]
assert "prompt `neon-hard-high`" in wk19 and "EXPIRES in" in wk19, wk19
assert "[BUDGET_OVERFLOW]" in wk19 and "gemini-4-neon" in wk19, wk19
assert "Omitted `6` additional lower-signal domain rows" in wk19, wk19
assert "Pre → Post Last Audit" in wk19 and "→" in wk19, wk19
assert "identical dirty file sets within 120s" in wk19, wk19
assert "high-risk 3% (1/36 pass)" in wk19, wk19
assert "[SUBTRACT_EFFORT_OVERKILL]" in wk19, wk19
assert not os.path.exists(old_bundle), "Opportunistic GC in collect-diff.sh failed to prune expired bundle!"
PYEOF
pass "t3-dispatch-audit P0/P1 hardening (expiry parity, GC, batch filter, rollup, drift & sync-capabilities) verified"
PASS_SUITES=$((PASS_SUITES + 1))

# ---------------------------------------------------------------------------
# Suite 20: Critical Project Profile & Domain-Avoidance T2+ High-Effort BUILDER Routing
# ---------------------------------------------------------------------------
banner "Suite 20: Critical project profile & T1-domain-avoidance T2+ high-effort BUILDER routing"
HOME="$H1" python3 - "$H1" "$REPO_ROOT" <<'PYEOF'
import json, os, shutil, subprocess, sys, tempfile

h1, repo_root = sys.argv[1], sys.argv[2]
sys.path.insert(0, f"{repo_root}/lib")
import t3_dispatch_core as core

tmp20 = tempfile.mkdtemp(prefix="t3d-s20-")
s20 = os.path.join(tmp20, "state")
st20 = os.path.join(tmp20, "settings.json")
repo20 = os.path.join(tmp20, "repo")
os.makedirs(s20, exist_ok=True)
os.makedirs(repo20, exist_ok=True)
subprocess.run(["git", "init", "-q"], cwd=repo20, check=True)
subprocess.run(["git", "config", "user.email", "t@e.st"], cwd=repo20, check=True)
subprocess.run(["git", "config", "user.name", "t"], cwd=repo20, check=True)
open(os.path.join(repo20, "app.py"), "w").write("x = 1\n")
subprocess.run(["git", "add", "app.py"], cwd=repo20, check=True)
subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo20, check=True)

for fn in ("routing", "channels", "quirks", "model-prompts"):
    shutil.copyfile(f"{repo_root}/skills/t3-dispatch/templates/{fn}.example.toml", f"{s20}/{fn}.toml")

# Configure BUILDER to start on T1 gemini-helium@high, fallback to T2 gemini-4-neon@medium
rt = open(os.path.join(s20, "routing.toml"), "r", encoding="utf-8").read()
b_idx = rt.index('slot = "BUILDER"')
b_end = rt.index('[[roles]]', b_idx)
b_blk = rt[b_idx:b_end]
b_blk = b_blk.replace('primary = "gemini-4-neon"', 'primary = "gemini-helium"')
b_blk = b_blk.replace('min_tier = 2', 'min_tier = 1')
b_blk = b_blk.replace('fallback = "gpt-6.1-sol"', 'fallback = "gemini-4-neon"')
rt = rt[:b_idx] + b_blk + rt[b_end:]
open(os.path.join(s20, "routing.toml"), "w", encoding="utf-8").write(rt)

with open(os.path.join(s20, "model-prompts.toml"), "a", encoding="utf-8") as pf:
    pf.write(
        '\n[[prompts]]\nid = "helium-starter"\ntarget = "*:gemini-helium"\nstatus = "active"\n'
        'created_at = "2026-12-30"\nttl_days = 90\ndefault_effort = "high"\n'
        'avoid_domains = ["quant", "finance", "shared-lib"]\n'
        '\n[[prompts]]\nid = "neon-med"\ntarget = "*:gemini-4-neon"\nstatus = "active"\n'
        'created_at = "2026-12-30"\nttl_days = 90\ndefault_effort = "medium"\n'
    )

open(st20, "w").write(json.dumps({"providers": {
    "antigravity": {"enabled": True},
    "codex": {"enabled": True},
}}))
core.set_role_priority("BUILDER", models=["gemini-helium", "gemini-4-neon"], state_dir=s20, runtime_dir=repo_root)

common_kw = dict(
    caller_model="antigravity:gemini-4-neon",
    goal="Implement bounded feature and unit tests",
    mode="edit",
    role="BUILDER",
    allow_globs=["app.py", "b.py", "c.py"],
    verify_cmds=["pytest"],
    repo_path=repo20,
    state_dir=s20,
    runtime_dir=repo_root,
    t3_settings_path=st20,
)

# 1. Normal balanced project -> gemini-helium @ high
p_norm = core.plan_and_lock_task(domain="python-backend", profile="balanced", **common_kw)
assert p_norm["selected"]["model"] == "gemini-helium", p_norm["selected"]
assert p_norm["selected"]["reasoning_effort"] == "high", p_norm["selected"]

# 2. Explicit profile="critical" -> skips T1 helium, starts on gemini-4-neon @ high
p_crit = core.plan_and_lock_task(domain="python-backend", profile="critical", **common_kw)
assert p_crit["selected"]["model"] == "gemini-4-neon", p_crit["selected"]
assert p_crit["selected"]["reasoning_effort"] == "high", p_crit["selected"]
assert p_crit["selected"].get("effort_ladder_reason") == "critical_profile", p_crit["selected"]

# 3. High-stakes domain hitting helium avoid_domains (without profile="critical") -> gemini-4-neon @ high
p_dom = core.plan_and_lock_task(domain="rust-quant", **common_kw)
assert p_dom["selected"]["model"] == "gemini-4-neon", p_dom["selected"]
assert p_dom["selected"]["reasoning_effort"] == "high", p_dom["selected"]
assert p_dom["selected"].get("effort_ladder_reason") == "critical_domain_avoid", p_dom["selected"]

p_lib = core.plan_and_lock_task(domain="core-shared-lib", **common_kw)
assert p_lib["selected"]["model"] == "gemini-4-neon", p_lib["selected"]
assert p_lib["selected"]["reasoning_effort"] == "high", p_lib["selected"]

# 4. Repo-level .t3-dispatch/profile.toml with profile = "critical" -> gemini-4-neon @ high without explicit profile arg
prof_dir = os.path.join(repo20, ".t3-dispatch")
os.makedirs(prof_dir, exist_ok=True)
open(os.path.join(prof_dir, "profile.toml"), "w").write('profile = "critical"\n')
p_repo = core.plan_and_lock_task(domain="python-backend", **common_kw)
assert p_repo["selected"]["model"] == "gemini-4-neon", p_repo["selected"]
assert p_repo["selected"]["reasoning_effort"] == "high", p_repo["selected"]
assert p_repo.get("project_profile") == "critical", p_repo

# 5. Repo-level explicit builder_effort overrides the auto high lift
open(os.path.join(prof_dir, "profile.toml"), "w").write('profile = "critical"\nbuilder_effort = "medium"\n')
p_be = core.plan_and_lock_task(domain="python-backend", **common_kw)
assert p_be["selected"]["model"] == "gemini-4-neon", p_be["selected"]
assert p_be["selected"]["reasoning_effort"] == "medium", p_be["selected"]

# 6. Normal domain failover (helium quota-snoozed in python-backend) -> gemini-4-neon @ medium (not forced to high)
os.remove(os.path.join(prof_dir, "profile.toml"))
v_quota20 = core.verify_locked_task(
    p_norm["task_id"], quota_exhausted=True, reset_in="2h", snooze_scope="model",
    repo_path=repo20, state_dir=s20, runtime_dir=repo_root, t3_settings_path=st20,
)
assert v_quota20["stage1_status"] == "UNAVAILABLE_QUOTA", v_quota20
rr20 = v_quota20["rerouted_plan"]["selected"]
assert rr20["model"] == "gemini-4-neon", rr20
assert rr20["reasoning_effort"] == "medium", rr20
assert not rr20.get("effort_escalated"), rr20
PYEOF
pass "Critical project profile & T1-domain-avoidance T2+ high-effort BUILDER routing verified"
PASS_SUITES=$((PASS_SUITES + 1))

echo ""
echo "ALL $PASS_SUITES/20 COMPREHENSIVE V3.2 E2E SUITES PASSED."
