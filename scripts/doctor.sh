#!/usr/bin/env bash
# T3 Code Exclusive Workbench & MCP Handshake Doctor for t3-dispatch (Strictly Read-Only on ~/.t3)

set -euo pipefail

RUNTIME_DIR="${T3_DISPATCH_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/t3-dispatch}"
STATE_DIR="${T3_DISPATCH_STATE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/t3-dispatch}"
BIN_DIR="${T3_DISPATCH_BIN_DIR:-$HOME/.local/bin}"
CHECK_REPO=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -C|--repo) CHECK_REPO="${2:?Missing repo path}"; shift 2 ;;
    *) echo "Usage: doctor.sh [--repo <git-dir>]" >&2; exit 1 ;;
  esac
done

PASS=0
WARN=0
FAIL=0

ok()   { echo "[PASS] $*"; PASS=$((PASS + 1)); }
warn() { echo "[WARN] $*"; WARN=$((WARN + 1)); }
fail() { echo "[FAIL] $*"; FAIL=$((FAIL + 1)); }

ENABLE_AGENTS=1
ENABLE_CODEX=1
ENABLE_OPENCODE=1
ENABLE_GEMINI=1
ENABLE_CLAUDE=1
CODEX_EXPLICIT=0
OPENCODE_EXPLICIT=0
GEMINI_EXPLICIT=0
CLAUDE_EXPLICIT=0
INJECT_GLOBAL_RULES=1
if [[ -f "$STATE_DIR/.install-meta.env" ]]; then
  # shellcheck disable=SC1090
  source "$STATE_DIR/.install-meta.env"
fi
OPENCODE_HOME="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
CODEX_HOME_DIR="${CODEX_HOME:-$HOME/.codex}"
CLAUDE_HOME_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"

echo "==> t3-dispatch doctor (Thin Skill + stdio MCP + Local UI)"
echo "    Runtime dir : $RUNTIME_DIR"
echo "    State dir   : $STATE_DIR"
echo "    Bin dir     : $BIN_DIR"
echo ""

# 1. Core runtime files & executables
for rel in \
  SKILL.md src/SKILL.md.tmpl schedules/weekly-hitl-audit.md \
  lib/t3_dispatch_core.py lib/mcp_server.py lib/web_ui.py \
  lib/ui/index.html lib/ui/styles.css lib/ui/api.js lib/ui/dnd.js lib/ui/app.js \
  lib/ui/views/models.js lib/ui/views/providers.js lib/ui/views/ops.js lib/ui/views/modals.js; do
  if [[ -s "$RUNTIME_DIR/$rel" ]]; then
    ok "Runtime file present: $rel"
  else
    fail "Missing or empty runtime file: $RUNTIME_DIR/$rel"
  fi
done

for exec_rel in bin/t3-dispatch bin/t3-dispatch-mcp scripts/compile.sh scripts/verify-diff.sh scripts/collect-diff.sh; do
  if [[ -x "$RUNTIME_DIR/$exec_rel" ]]; then
    ok "Executable ready: $exec_rel"
  else
    fail "Missing or non-executable: $RUNTIME_DIR/$exec_rel"
  fi
done

BIN_DIR_NORM="${BIN_DIR%/}"
if [[ -x "$BIN_DIR_NORM/t3-dispatch" ]]; then
  case ":${PATH:-}:" in
    *":$BIN_DIR_NORM:"*|*":$BIN_DIR_NORM/:"*)
      ok "Bare CLI ready in PATH: $BIN_DIR_NORM/t3-dispatch"
      ;;
    *)
      PATH_HINT="$BIN_DIR_NORM"
      [[ "$BIN_DIR_NORM" == "$HOME/.local/bin" ]] && PATH_HINT='$HOME/.local/bin'
      echo "[INFO] $BIN_DIR_NORM is not in PATH — add 'export PATH=\"$PATH_HINT:\$PATH\"' to ~/.zshrc or ~/.bashrc to use bare 't3-dispatch' commands"
      ;;
  esac
fi

# 2. Live MCP stdio JSON-RPC 2.0 Handshake & 3-Tool Manifest Verification!
MCP_BIN="$RUNTIME_DIR/bin/t3-dispatch-mcp"
if [[ -x "$MCP_BIN" ]]; then
  mcp_probe="$(printf '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"doctor","version":"1.0"}}}\n{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}\n' | "$MCP_BIN" 2>/dev/null || true)"
  if echo "$mcp_probe" | grep -q '"t3-dispatch-mcp"' && echo "$mcp_probe" | grep -q '"dispatch_plan"' && echo "$mcp_probe" | grep -q '"dispatch_verify"' && echo "$mcp_probe" | grep -q '"dispatch_customize"'; then
    ok "MCP stdio JSON-RPC handshake & 3-tool manifest (dispatch_plan/verify/customize) healthy"
  else
    fail "MCP stdio handshake failed on $MCP_BIN"
  fi
fi

# 3. Thin SKILL.md frontmatter & zero-placeholder check
SKILL_MD="$RUNTIME_DIR/SKILL.md"
if [[ -f "$SKILL_MD" ]]; then
  first_line="$(head -n 1 "$SKILL_MD")"
  if [[ "$first_line" == "---" ]] && grep -q '^name: t3-dispatch$' "$SKILL_MD"; then
    ok "Thin SKILL.md frontmatter valid (name: t3-dispatch, $(wc -c < "$SKILL_MD" | tr -d ' ') bytes)"
  else
    fail "Thin SKILL.md frontmatter invalid"
  fi
  if grep -Eq '\{\{[A-Z0-9_]+\}\}' "$SKILL_MD"; then
    fail "Thin SKILL.md contains unresolved placeholders"
  else
    ok "Thin SKILL.md has zero unresolved placeholders"
  fi
fi

# 4. Shadow duplicate & legacy 'agent-dispatch' collision check
for scan_root in "$HOME/.agents/skills" "$HOME/.gemini/config/skills" "$CLAUDE_HOME_DIR/skills" "$OPENCODE_HOME/skills"; do
  [[ -d "$scan_root" ]] || continue
  dup_count=0
  for candidate in "$scan_root"/*/SKILL.md; do
    [[ -f "$candidate" ]] || continue
    grep -q '^name: t3-dispatch$' "$candidate" 2>/dev/null && dup_count=$((dup_count + 1))
    if grep -q '^name: agent-dispatch$' "$candidate" 2>/dev/null; then
      warn "Legacy 'agent-dispatch' skill still active in $scan_root (re-run install.sh)"
    fi
  done
  if [[ "$dup_count" -gt 1 ]]; then
    fail "Shadow duplicate 'name: t3-dispatch' skills in $scan_root"
  else
    ok "Zero shadow skill collisions in $scan_root"
  fi
done

# 5. Mutable user state & static budget/pairing validation
for rel in channels.toml routing.toml model-prompts.toml quirks.toml inbox/README.md; do
  if [[ -s "$STATE_DIR/$rel" ]]; then
    ok "User state present: $STATE_DIR/$rel"
  else
    fail "Missing user state: $STATE_DIR/$rel (run scripts/install.sh)"
  fi
done

if [[ -x "$RUNTIME_DIR/scripts/compile.sh" ]]; then
  if compile_msg="$("$RUNTIME_DIR/scripts/compile.sh" --skill-dir "$RUNTIME_DIR" --state-dir "$STATE_DIR" --check 2>&1)"; then
    ok "Schemas, cross-family rules & <=120w prompt budgets valid: $(echo "$compile_msg" | tail -n 1)"
  else
    fail "Compile invariant check failed: $compile_msg"
  fi
fi

# 6. Physical Orchestrator-Provider Symlink & Worker Isolation Verification
verify_provider_exposure() {
  local label="$1"
  local path="$2"
  local enabled="$3"
  local optional="${4:-0}"
  if [[ "$enabled" -eq 0 ]]; then
    if [[ -e "$path" || -L "$path" ]]; then
      fail "$label excluded from orchestrators but still exposed at: $path"
    else
      ok "$label physically isolated on disk"
    fi
    return 0
  fi
  if [[ -L "$path" ]]; then
    if [[ -e "$path/SKILL.md" ]]; then
      ok "$label orchestrator symlink valid -> $(readlink "$path")"
    else
      fail "$label orchestrator symlink dangling: $path"
    fi
  elif [[ -e "$path" ]]; then
    warn "$label exists as non-symlink directory: $path"
  else
    if [[ "$optional" -eq 1 ]]; then
      echo "[INFO] $label orchestrator dir not configured (optional)"
    else
      warn "$label orchestrator symlink missing: $path"
    fi
  fi
}

verify_provider_rule_block() {
  local label="$1"
  local rule_path="$2"
  local prov_home="$3"
  local enabled="$4"
  local explicit="${5:-0}"
  [[ "$INJECT_GLOBAL_RULES" -eq 1 ]] || return 0
  if [[ "$enabled" -eq 0 ]]; then
    if [[ -f "$rule_path" ]] && grep -q '<!-- T3_DISPATCH_START -->' "$rule_path" 2>/dev/null; then
      fail "$label excluded from orchestrators but rule block still present in: $rule_path"
    elif [[ -d "$prov_home" || -f "$rule_path" ]]; then
      ok "$label global rule isolated ($rule_path)"
    fi
    return 0
  fi
  if [[ -f "$rule_path" ]] && grep -q '<!-- T3_DISPATCH_START -->' "$rule_path" 2>/dev/null; then
    ok "$label global routing rule active: $rule_path"
  elif [[ -d "$prov_home" || "$explicit" -eq 1 ]]; then
    warn "$label global routing rule missing in $rule_path (re-run install.sh or t3-dispatch policy --sync-links)"
  fi
}

EFF_AGENTS="$ENABLE_AGENTS"
EFF_CODEX="${ENABLE_CODEX:-$ENABLE_AGENTS}"
EFF_OPENCODE="${ENABLE_OPENCODE:-$ENABLE_AGENTS}"
EFF_GEMINI="$ENABLE_GEMINI"
EFF_CLAUDE="$ENABLE_CLAUDE"
if [[ -s "$STATE_DIR/role-policy.json" ]]; then
  if dyn_flags="$(T3_SETTINGS_PATH="${T3_SETTINGS_PATH:-$HOME/.t3/userdata/settings.json}" python3 - "$RUNTIME_DIR/lib" "$STATE_DIR" "$RUNTIME_DIR" <<'INNERPY'
import os, sys
sys.path.insert(0, sys.argv[1])
import t3_dispatch_core as core
rp = core.load_role_policy(sys.argv[2])
if not rp["global"].get("auto_sync_provider_symlinks", True):
    sys.exit(1)
reg = core.build_registered_models_catalog(state_dir=sys.argv[2], runtime_dir=sys.argv[3], t3_settings_path=os.environ.get("T3_SETTINGS_PATH"))
provs = {m["t3_provider"] for m in reg["models"] if m["enabled"] and m["can_orchestrate"]}
print(f"{1 if (provs & {'codex', 'opencode'}) else 0}|{1 if 'antigravity' in provs else 0}|{1 if 'claude' in provs else 0}|{1 if 'codex' in provs else 0}|{1 if 'opencode' in provs else 0}")
INNERPY
  2>/dev/null)"; then
    IFS='|' read -r EFF_AGENTS EFF_GEMINI EFF_CLAUDE EFF_CODEX EFF_OPENCODE <<< "$dyn_flags"
  fi
fi

verify_provider_exposure "T3 Codex/OpenCode (~/.agents)" "$HOME/.agents/skills/t3-dispatch" "$EFF_AGENTS" 0
verify_provider_exposure "T3 Antigravity (~/.gemini)" "$HOME/.gemini/config/skills/t3-dispatch" "$EFF_GEMINI" 0
opencode_opt=1
[[ "$OPENCODE_EXPLICIT" -eq 1 || ( "$EFF_OPENCODE" -eq 1 && "${ENABLE_OPENCODE:-0}" -eq 0 && -d "$OPENCODE_HOME" ) ]] && opencode_opt=0
[[ -d "$OPENCODE_HOME" || -L "$OPENCODE_HOME/skills/t3-dispatch" || "$OPENCODE_EXPLICIT" -eq 1 ]] && \
  verify_provider_exposure "T3 OpenCode (~/.config/opencode)" "$OPENCODE_HOME/skills/t3-dispatch" "$EFF_OPENCODE" "$opencode_opt"
claude_opt=1
[[ "$CLAUDE_EXPLICIT" -eq 1 || ( "$EFF_CLAUDE" -eq 1 && "$ENABLE_CLAUDE" -eq 0 ) ]] && claude_opt=0
verify_provider_exposure "T3 Claude (~/.claude)" "$CLAUDE_HOME_DIR/skills/t3-dispatch" "$EFF_CLAUDE" "$claude_opt"

verify_provider_rule_block "T3 Antigravity" "$HOME/.gemini/GEMINI.md" "$HOME/.gemini" "$EFF_GEMINI" "$GEMINI_EXPLICIT"
verify_provider_rule_block "T3 Codex" "$CODEX_HOME_DIR/AGENTS.md" "$CODEX_HOME_DIR" "$EFF_CODEX" "$CODEX_EXPLICIT"
verify_provider_rule_block "T3 OpenCode" "$OPENCODE_HOME/AGENTS.md" "$OPENCODE_HOME" "$EFF_OPENCODE" "$OPENCODE_EXPLICIT"
verify_provider_rule_block "T3 Claude" "$CLAUDE_HOME_DIR/CLAUDE.md" "$CLAUDE_HOME_DIR" "$EFF_CLAUDE" "$CLAUDE_EXPLICIT"

# 7. T3 Code Read-Only Workbench Checks (~/.t3/userdata/settings.json, agy, orphan worktrees)
T3_SETTINGS="${T3_SETTINGS_PATH:-$HOME/.t3/userdata/settings.json}"
if [[ -f "$T3_SETTINGS" ]]; then
  if t3_summary="$(python3 - "$RUNTIME_DIR/lib" "$T3_SETTINGS" "$STATE_DIR" "$RUNTIME_DIR" <<'PYEOF'
import json, sys
sys.path.insert(0, sys.argv[1])
import t3_dispatch_core as core
info = core.inspect_t3_settings_readonly(sys.argv[2])
if not info["valid_json"]:
    sys.exit(1)
custom_cnt = sum(len(v.get("custom_models", [])) for v in info["instances"].values())
align = core.check_routing_inventory_alignment(state_dir=sys.argv[3], runtime_dir=sys.argv[4], t3_settings_path=sys.argv[2])
unbacked = ",".join(x["slot"] for x in align.get("unbacked_slots", []))
print(f"instances={len(info['instances'])} customModels={custom_cnt}|{unbacked}")
PYEOF
  2>/dev/null)"; then
    unbacked_slots="${t3_summary#*|}"
    ok "T3 settings.json read-only discovery OK (${t3_summary%%|*})"
    if [[ -n "$unbacked_slots" ]]; then
      warn "Role slot(s) [$unbacked_slots] have no active local T3 instance in settings.json/capabilities — run t3-dispatch-audit bootstrap in T3 chat"
    else
      ok "Required role slots (SCANNER/MAPPER/BUILDER/DEEP_RCA) aligned with local T3 instances"
    fi
  else
    warn "T3 settings.json at $T3_SETTINGS failed JSON parse (do NOT edit programmatically)"
  fi
else
  echo "[INFO] $T3_SETTINGS not found in current HOME (skipping T3 userdata discovery check)"
fi

# 7b. MCP registration: T3 keeps agent MCP servers in its own registry (Settings -> Tools), not settings.json.
mcp_reg="$(python3 - "$RUNTIME_DIR/lib" "$T3_SETTINGS" <<'PYEOF'
import sys
sys.path.insert(0, sys.argv[1])
import t3_dispatch_core as core
st = core.mcp_registration_status(sys.argv[2])
print(f"{st['registered']}|{st['source']}")
PYEOF
)" || mcp_reg="None|error"
MCP_FIX="register it in T3 Settings -> Tools -> + Add server (name t3-dispatch, command $BIN_DIR/t3-dispatch-mcp), or ask a T3 agent to call t3_mcp_server_update; never edit settings.json"
case "${mcp_reg%%|*}" in
  True)  ok "t3-dispatch-mcp registered for T3 agents (mcpRegistered=True via ${mcp_reg#*|})" ;;
  False) warn "t3-dispatch-mcp NOT registered (mcpRegistered=False via ${mcp_reg#*|}): $MCP_FIX" ;;
  *)     warn "t3-dispatch-mcp registration unverified (${mcp_reg#*|}; needs a T3 ACP session such as an Antigravity terminal): if T3 agents lack dispatch_plan, $MCP_FIX" ;;
esac

if command -v agy >/dev/null 2>&1; then
  agy_ver="$(agy --version 2>/dev/null || echo 'unknown')"
  ok "Antigravity CLI detected: $agy_ver"
  if [[ -n "${AGY_CLI_AUTO_COMPACT_OVERRIDE:-}" ]]; then
    num_k="$(printf '%s' "$AGY_CLI_AUTO_COMPACT_OVERRIDE" | tr -dc '0-9')"
    if [[ -n "$num_k" && "$num_k" -gt 400 ]]; then
      warn "AGY_CLI_AUTO_COMPACT_OVERRIDE=$AGY_CLI_AUTO_COMPACT_OVERRIDE exceeds 400K safe ceiling (recommend 300K)"
    else
      ok "AGY_CLI_AUTO_COMPACT_OVERRIDE=${AGY_CLI_AUTO_COMPACT_OVERRIDE}"
    fi
  else
    warn "AGY_CLI_AUTO_COMPACT_OVERRIDE is unset (recommend 300K for T3 Antigravity safety)"
  fi
else
  echo "[INFO] 'agy' binary not in PATH (skipping Antigravity CLI checks)"
fi

TARGET_GIT_DIR="${CHECK_REPO:-$(pwd)}"
if git -C "$TARGET_GIT_DIR" rev-parse --show-toplevel >/dev/null 2>&1; then
  prunable_wt="$(git -C "$TARGET_GIT_DIR" worktree list --porcelain 2>/dev/null | grep -c '^prunable ' || true)"
  if [[ "$prunable_wt" -gt 0 ]]; then
    warn "Detected $prunable_wt stale/prunable git worktree(s) in $TARGET_GIT_DIR (run: git worktree prune)"
  else
    ok "Git worktree hygiene clean in $TARGET_GIT_DIR (0 leaked T3 worktrees)"
  fi
fi

echo ""
echo "Summary: PASS=$PASS WARN=$WARN FAIL=$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
