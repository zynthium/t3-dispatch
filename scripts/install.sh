#!/usr/bin/env bash
# Zero-dependency installer for t3-dispatch (Thin Skill + t3-dispatch-mcp + t3-dispatch ui):
# - Installs canonical runtime (bin/, lib/, scripts/, compiled thin SKILL.md) to ~/.local/share/t3-dispatch
# - Links CLI & MCP executables to ~/.local/bin/{t3-dispatch,t3-dispatch-mcp}
# - Exposes thin SKILL.md ONLY to selected --orchestrator-providers (physical disk isolation for workers)
# - Seamlessly migrates legacy agent-dispatch state & prints T3 Settings -> Tools MCP snippet

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC_SKILL="$REPO_ROOT/skills/t3-dispatch"
SRC_AUDIT_SKILL="$REPO_ROOT/skills/t3-dispatch-audit"

RUNTIME_DIR="${T3_DISPATCH_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/t3-dispatch}"
AUDIT_RUNTIME_DIR="${RUNTIME_DIR}-audit"
STATE_DIR="${T3_DISPATCH_STATE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/t3-dispatch}"
BIN_DIR="${T3_DISPATCH_BIN_DIR:-$HOME/.local/bin}"
TS="$(date +%Y%m%d-%H%M%S)"

LINK_MODE=0
SYNC_ONLY=0
DRY_RUN=0
KEEP_LEGACY_SKILL=0
ORCH_PROVIDERS_RAW=""

usage() {
  cat <<'EOF'
Usage: ./scripts/install.sh [options]
  --orchestrator-providers <csv>  T3 providers used as top-level orchestrators: all | agents,gemini,claude
                                  (default: previous install's choice, else all; worker-only providers
                                  omitted here get 100% physical skill isolation!)
  --sync                          Validate TOML configs & recompile thin SKILL.md only
  --link                          Symlink runtime dir to this repo (dev mode) instead of copying
  --keep-legacy-skill             Do not archive/remove legacy 'agent-dispatch' symlinks
  --dry-run                       Print planned actions without writing files
  -h, --help                      Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --orchestrator-providers) ORCH_PROVIDERS_RAW="${2:?Missing provider list}"; shift 2 ;;
    --sync) SYNC_ONLY=1; shift ;;
    --link) LINK_MODE=1; shift ;;
    --keep-legacy-skill) KEEP_LEGACY_SKILL=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

ENABLE_AGENTS=0
ENABLE_GEMINI=0
ENABLE_CLAUDE=0
CLAUDE_EXPLICIT=0

parse_providers() {
  local raw="$1"
  if [[ "$raw" == "all" ]]; then
    ENABLE_AGENTS=1; ENABLE_GEMINI=1; ENABLE_CLAUDE=1
    return 0
  fi
  local old_ifs="$IFS"
  IFS=','
  for p in $raw; do
    p="$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    case "$p" in
      agents|codex|opencode) ENABLE_AGENTS=1 ;;
      gemini|antigravity|agy) ENABLE_GEMINI=1 ;;
      claude) ENABLE_CLAUDE=1; CLAUDE_EXPLICIT=1 ;;
      "") ;;
      *) echo "ERROR: Unknown T3 orchestrator provider '$p'" >&2; exit 1 ;;
    esac
  done
  IFS="$old_ifs"
}

# Re-runs (upgrades) keep the previous orchestrator selection unless overridden explicitly.
META_FILE="$STATE_DIR/.install-meta.env"
if [[ -z "$ORCH_PROVIDERS_RAW" ]]; then
  if [[ -f "$META_FILE" ]]; then
    ORCH_PROVIDERS_RAW="$(sed -n 's/^ORCH_PROVIDERS_RAW=//p' "$META_FILE" | tail -n 1)"
    [[ -n "$ORCH_PROVIDERS_RAW" ]] && echo "==> Reusing previous --orchestrator-providers: $ORCH_PROVIDERS_RAW"
  fi
  ORCH_PROVIDERS_RAW="${ORCH_PROVIDERS_RAW:-all}"
fi

parse_providers "$ORCH_PROVIDERS_RAW"

run() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

BACKUP_ROOT="$STATE_DIR/backups"

safe_link_outside_scan_root() {
  local label="$1"
  local src="$2"
  local dst="$3"
  local parent
  parent="$(dirname "$dst")"
  run mkdir -p "$parent" "$BACKUP_ROOT"
  if [[ -e "$dst" && ! -L "$dst" ]]; then
    local btarget="$BACKUP_ROOT/${label}-${TS}"
    echo "Archiving existing non-symlink directory outside scan root: $dst -> $btarget"
    run mv "$dst" "$btarget"
  fi
  run ln -sfn "$src" "$dst"
}

remove_provider_exposure() {
  local label="$1"
  local dst="$2"
  if [[ -L "$dst" ]]; then
    echo "Removing worker-only provider symlink (physical isolation): $dst"
    run rm -f "$dst"
  elif [[ -e "$dst" ]]; then
    local btarget="$BACKUP_ROOT/${label}-isolated-${TS}"
    echo "Archiving worker-only provider skill dir outside scan root: $dst -> $btarget"
    run mv "$dst" "$btarget"
  fi
}

seed_if_missing() {
  local src="$1"
  local dst="$2"
  if [[ -f "$dst" ]]; then
    echo "Preserving existing state file: $dst"
  else
    echo "Seeding state file: $dst"
    run cp "$src" "$dst"
  fi
}

if [[ "$SYNC_ONLY" -eq 1 ]]; then
  COMPILER="$RUNTIME_DIR/scripts/compile.sh"
  [[ ! -x "$COMPILER" ]] && COMPILER="$SCRIPT_DIR/compile.sh"
  echo "==> Validating configs & recompiling thin SKILL.md"
  run "$COMPILER" --skill-dir "$RUNTIME_DIR" --state-dir "$STATE_DIR"
  exit 0
fi

echo "==> Initializing mutable user state structure at: $STATE_DIR"
run mkdir -p "$STATE_DIR/inbox/processed" "$STATE_DIR/proposals" "$STATE_DIR/telemetry" "$STATE_DIR/cache" "$STATE_DIR/tickets" "$BACKUP_ROOT"

# 1. Migrate legacy agent-dispatch configs, notes & telemetry
LEGACY_STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/agent-dispatch"
for legacy_src in "$LEGACY_STATE_DIR" "$HOME/.agents/skills/agent-dispatch"; do
  [[ -d "$legacy_src" ]] || continue
  for cfg_item in channels.toml routing.toml quirks.toml model-prompts.toml; do
    if [[ -f "$legacy_src/$cfg_item" && ! -f "$STATE_DIR/$cfg_item" ]]; then
      echo "Migrating '$cfg_item' from $legacy_src -> $STATE_DIR/$cfg_item"
      run cp "$legacy_src/$cfg_item" "$STATE_DIR/$cfg_item"
    fi
  done
  if [[ -f "$legacy_src/telemetry/outcomes.jsonl" && ! -f "$STATE_DIR/telemetry/outcomes.jsonl" ]]; then
    echo "Migrating telemetry ledger outcomes.jsonl -> $STATE_DIR/telemetry/outcomes.jsonl"
    run cp "$legacy_src/telemetry/outcomes.jsonl" "$STATE_DIR/telemetry/outcomes.jsonl"
  fi
  if [[ -d "$legacy_src/inbox" ]]; then
    for note in "$legacy_src/inbox/"*.md; do
      [[ -e "$note" ]] || continue
      bname="$(basename "$note")"
      if [[ "$bname" != "README.md" && ! -f "$STATE_DIR/inbox/$bname" ]]; then
        echo "Migrating inbox note '$bname' -> $STATE_DIR/inbox/$bname"
        run cp "$note" "$STATE_DIR/inbox/$bname"
      fi
    done
  fi
done

if [[ "$DRY_RUN" -eq 0 && -f "$STATE_DIR/routing.toml" ]] && ! grep -q 't3_provider' "$STATE_DIR/routing.toml"; then
  python3 - "$STATE_DIR/routing.toml" <<'PYEOF'
import re, sys
p = sys.argv[1]
txt = open(p, "r", encoding="utf-8").read()
def add_prov(m):
    block = m.group(0)
    if "t3_provider" in block:
        return block
    fam_m = re.search(r'family\s*=\s*"([^"]+)"', block)
    fam = (fam_m.group(1).lower() if fam_m else "openai")
    prov = {"gemini": "antigravity", "openai": "codex", "anthropic": "claude"}.get(fam, "opencode")
    return block.replace("[[models]]\n", f'[[models]]\nt3_provider = "{prov}"\n', 1)
open(p, "w", encoding="utf-8").write(re.sub(r'\[\[models\]\][\s\S]*?(?=\n\[\[|\n\[|\Z)', add_prov, txt))
PYEOF
fi

# 2. Clean shadow *.bak.* dirs & retire legacy agent-dispatch symlinks
for scan_root in "$HOME/.agents/skills" "$HOME/.gemini/config/skills" "$HOME/.claude/skills"; do
  [[ -d "$scan_root" ]] || continue
  root_tag="$(basename "$(dirname "$scan_root")")-$(basename "$scan_root")"
  for shadow in "$scan_root"/*.bak.*; do
    [[ -e "$shadow" ]] || continue
    run mv "$shadow" "$BACKUP_ROOT/$(basename "$shadow")-$root_tag"
  done
  if [[ "$KEEP_LEGACY_SKILL" -eq 0 ]]; then
    legacy_skill="$scan_root/agent-dispatch"
    if [[ -L "$legacy_skill" ]]; then
      run rm -f "$legacy_skill"
    elif [[ -d "$legacy_skill" ]]; then
      run mv "$legacy_skill" "$BACKUP_ROOT/legacy-agent-dispatch-${root_tag}-${TS}"
    fi
  fi
done

# 3. Install canonical runtime (skill + scripts + lib + bin) to $RUNTIME_DIR
echo "==> Installing t3-dispatch runtime (MCP + Web UI + Thin Skill) to: $RUNTIME_DIR"
run mkdir -p "$(dirname "$RUNTIME_DIR")"

if [[ "$LINK_MODE" -eq 1 ]]; then
  run mkdir -p "$SRC_SKILL/scripts" "$SRC_SKILL/lib" "$SRC_SKILL/bin"
  for s in compile.sh verify-diff.sh collect-diff.sh doctor.sh install.sh uninstall.sh; do
    [[ -f "$SCRIPT_DIR/$s" ]] && run ln -sfn "$SCRIPT_DIR/$s" "$SRC_SKILL/scripts/$s"
  done
  for lf in t3_dispatch_core.py mcp_server.py web_ui.py ui_index.html; do
    [[ -f "$REPO_ROOT/lib/$lf" ]] && run ln -sfn "$REPO_ROOT/lib/$lf" "$SRC_SKILL/lib/$lf"
  done
  for bf in t3-dispatch t3-dispatch-mcp; do
    [[ -f "$REPO_ROOT/bin/$bf" ]] && run ln -sfn "$REPO_ROOT/bin/$bf" "$SRC_SKILL/bin/$bf"
  done
  safe_link_outside_scan_root "runtime-root" "$SRC_SKILL" "$RUNTIME_DIR"
else
  if [[ -L "$RUNTIME_DIR" ]]; then
    run rm -f "$RUNTIME_DIR"
  elif [[ -d "$RUNTIME_DIR" ]]; then
    run rm -rf "$RUNTIME_DIR"
  fi
  run cp -R "$SRC_SKILL" "$RUNTIME_DIR"
  run mkdir -p "$RUNTIME_DIR/scripts" "$RUNTIME_DIR/lib" "$RUNTIME_DIR/bin"
  for s in compile.sh verify-diff.sh collect-diff.sh doctor.sh install.sh uninstall.sh; do
    if [[ -f "$SCRIPT_DIR/$s" ]]; then
      run cp "$SCRIPT_DIR/$s" "$RUNTIME_DIR/scripts/$s"
      run chmod +x "$RUNTIME_DIR/scripts/$s"
    fi
  done
  for lf in t3_dispatch_core.py mcp_server.py web_ui.py ui_index.html; do
    run cp "$REPO_ROOT/lib/$lf" "$RUNTIME_DIR/lib/$lf"
  done
  for bf in t3-dispatch t3-dispatch-mcp; do
    run cp "$REPO_ROOT/bin/$bf" "$RUNTIME_DIR/bin/$bf"
    run chmod +x "$RUNTIME_DIR/bin/$bf"
  done
fi

if [[ -d "$SRC_AUDIT_SKILL" ]]; then
  if [[ "$LINK_MODE" -eq 1 ]]; then
    safe_link_outside_scan_root "audit-runtime-root" "$SRC_AUDIT_SKILL" "$AUDIT_RUNTIME_DIR"
  else
    if [[ -L "$AUDIT_RUNTIME_DIR" ]]; then
      run rm -f "$AUDIT_RUNTIME_DIR"
    elif [[ -d "$AUDIT_RUNTIME_DIR" ]]; then
      run rm -rf "$AUDIT_RUNTIME_DIR"
    fi
    run cp -R "$SRC_AUDIT_SKILL" "$AUDIT_RUNTIME_DIR"
  fi
fi

# 4. Link CLI & MCP executables into $BIN_DIR (~/.local/bin)
run mkdir -p "$BIN_DIR"
run ln -sfn "$RUNTIME_DIR/bin/t3-dispatch" "$BIN_DIR/t3-dispatch"
run ln -sfn "$RUNTIME_DIR/bin/t3-dispatch-mcp" "$BIN_DIR/t3-dispatch-mcp"

seed_if_missing "$SRC_SKILL/templates/channels.example.toml" "$STATE_DIR/channels.toml"
seed_if_missing "$SRC_SKILL/templates/routing.example.toml" "$STATE_DIR/routing.toml"
seed_if_missing "$SRC_SKILL/templates/model-prompts.example.toml" "$STATE_DIR/model-prompts.toml"
seed_if_missing "$SRC_SKILL/templates/quirks.example.toml" "$STATE_DIR/quirks.toml"
seed_if_missing "$SRC_SKILL/templates/inbox-readme.md" "$STATE_DIR/inbox/README.md"

echo "==> Compiling thin trigger SKILL.md & validating budgets"
run "$RUNTIME_DIR/scripts/compile.sh" --skill-dir "$RUNTIME_DIR" --state-dir "$STATE_DIR"

# 5. Selective Orchestrator-Provider Symlinking
if [[ "$ENABLE_AGENTS" -eq 1 ]]; then
  safe_link_outside_scan_root "agents-skill" "$RUNTIME_DIR" "$HOME/.agents/skills/t3-dispatch"
  [[ -d "$SRC_AUDIT_SKILL" ]] && safe_link_outside_scan_root "agents-audit-skill" "$AUDIT_RUNTIME_DIR" "$HOME/.agents/skills/t3-dispatch-audit"
else
  remove_provider_exposure "agents-skill" "$HOME/.agents/skills/t3-dispatch"
  remove_provider_exposure "agents-audit-skill" "$HOME/.agents/skills/t3-dispatch-audit"
fi

if [[ "$ENABLE_GEMINI" -eq 1 ]]; then
  safe_link_outside_scan_root "gemini-skill" "$RUNTIME_DIR" "$HOME/.gemini/config/skills/t3-dispatch"
  [[ -d "$SRC_AUDIT_SKILL" ]] && safe_link_outside_scan_root "gemini-audit-skill" "$AUDIT_RUNTIME_DIR" "$HOME/.gemini/config/skills/t3-dispatch-audit"
else
  remove_provider_exposure "gemini-skill" "$HOME/.gemini/config/skills/t3-dispatch"
  remove_provider_exposure "gemini-audit-skill" "$HOME/.gemini/config/skills/t3-dispatch-audit"
fi

CLAUDE_LINKED=0
if [[ "$ENABLE_CLAUDE" -eq 1 ]] && [[ "$CLAUDE_EXPLICIT" -eq 1 || -d "$HOME/.claude" ]]; then
  safe_link_outside_scan_root "claude-skill" "$RUNTIME_DIR" "$HOME/.claude/skills/t3-dispatch"
  [[ -d "$SRC_AUDIT_SKILL" ]] && safe_link_outside_scan_root "claude-audit-skill" "$AUDIT_RUNTIME_DIR" "$HOME/.claude/skills/t3-dispatch-audit"
  CLAUDE_LINKED=1
elif [[ "$ENABLE_CLAUDE" -eq 0 ]]; then
  remove_provider_exposure "claude-skill" "$HOME/.claude/skills/t3-dispatch"
  remove_provider_exposure "claude-audit-skill" "$HOME/.claude/skills/t3-dispatch-audit"
fi

SOURCE_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [[ "$DRY_RUN" -eq 0 ]]; then
  cat <<EOF > "$META_FILE"
ORCH_PROVIDERS_RAW=$ORCH_PROVIDERS_RAW
ENABLE_AGENTS=$ENABLE_AGENTS
ENABLE_GEMINI=$ENABLE_GEMINI
ENABLE_CLAUDE=$ENABLE_CLAUDE
CLAUDE_EXPLICIT=$CLAUDE_EXPLICIT
CLAUDE_LINKED=$CLAUDE_LINKED
RUNTIME_DIR=$RUNTIME_DIR
AUDIT_RUNTIME_DIR=$AUDIT_RUNTIME_DIR
BIN_DIR=$BIN_DIR
SOURCE_DIR=$REPO_ROOT
SOURCE_COMMIT=$SOURCE_COMMIT
LINK_MODE=$LINK_MODE
INSTALLED_AT=$TS
EOF
fi

echo ""
echo "Done! Next steps:"
echo "  1. Register t3-dispatch-mcp for ALL T3 agents (once per machine):"
echo "       T3 Code -> Settings -> Tools -> + Add server -> Name: t3-dispatch, Command: $BIN_DIR/t3-dispatch-mcp"
echo "     Or ask any T3 agent: \"call t3_mcp_server_update name=t3-dispatch command=$BIN_DIR/t3-dispatch-mcp\"."
echo "     Do NOT hand-edit settings.json: T3 writes mcpServers itself with its own transport schema."
echo "  2. Launch the visual model-prompt & win-rate UI anytime:"
echo "       $BIN_DIR/t3-dispatch ui"
echo "  3. Run health & MCP handshake check:"
echo "       $BIN_DIR/t3-dispatch doctor"
echo "  4. Later: '$BIN_DIR/t3-dispatch update' to upgrade, '$BIN_DIR/t3-dispatch uninstall' to remove."
