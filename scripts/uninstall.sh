#!/usr/bin/env bash
# Uninstaller for t3-dispatch. Removes only what install.sh created:
# - provider skill symlinks that point at the t3-dispatch runtime (user-owned dirs are never touched)
# - ~/.local/bin/{t3-dispatch,t3-dispatch-mcp} symlinks into the runtime
# - runtime dirs (~/.local/share/t3-dispatch{,-audit}); in --link mode only the symlinks, never the repo
# Personal state (~/.config/t3-dispatch) is kept unless --purge (tar backup first unless --no-backup).
# T3-side registrations (MCP server, scheduled weekly audit) must be removed through T3 itself.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: t3-dispatch uninstall [options]   (or ./scripts/uninstall.sh)
  --purge        Also delete personal state (~/.config/t3-dispatch: routing, prompts, telemetry)
  --no-backup    With --purge, skip the tar.gz backup of the state dir
  --dry-run      Print planned actions without removing anything
  -y, --yes      Do not ask for confirmation
  -h, --help     Show this help
EOF
}

main() {
  local PURGE=0 BACKUP=1 DRY_RUN=0 ASSUME_YES=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --purge) PURGE=1; shift ;;
      --no-backup) BACKUP=0; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      -y|--yes) ASSUME_YES=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
  done

  local STATE_DIR="${T3_DISPATCH_STATE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/t3-dispatch}"
  local META_FILE="$STATE_DIR/.install-meta.env"
  meta() { [[ -f "$META_FILE" ]] && sed -n "s/^$1=//p" "$META_FILE" | tail -n 1 || true; }

  local RUNTIME_DIR="${T3_DISPATCH_HOME:-$(meta RUNTIME_DIR)}"
  RUNTIME_DIR="${RUNTIME_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/t3-dispatch}"
  local AUDIT_RUNTIME_DIR
  AUDIT_RUNTIME_DIR="$(meta AUDIT_RUNTIME_DIR)"
  AUDIT_RUNTIME_DIR="${AUDIT_RUNTIME_DIR:-${RUNTIME_DIR}-audit}"
  local BIN_DIR="${T3_DISPATCH_BIN_DIR:-$(meta BIN_DIR)}"
  BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
  local SOURCE_DIR
  SOURCE_DIR="$(meta SOURCE_DIR)"

  for d in "$RUNTIME_DIR" "$AUDIT_RUNTIME_DIR" "$STATE_DIR"; do
    case "$d" in
      ""|"/"|"$HOME"|"$HOME/") echo "ERROR: refusing to operate on unsafe path '$d'" >&2; exit 1 ;;
    esac
  done

  run() {
    if [[ "$DRY_RUN" -eq 1 ]]; then echo "[dry-run] $*"; else "$@"; fi
  }

  echo "==> t3-dispatch uninstall plan"
  echo "    runtime:  $RUNTIME_DIR"
  echo "    audit:    $AUDIT_RUNTIME_DIR"
  echo "    bin:      $BIN_DIR/{t3-dispatch,t3-dispatch-mcp}"
  if [[ "$PURGE" -eq 1 ]]; then
    echo "    state:    $STATE_DIR (PURGE$([[ "$BACKUP" -eq 1 ]] && echo ', backup first'))"
  else
    echo "    state:    $STATE_DIR (kept; use --purge to delete)"
  fi

  if [[ "$DRY_RUN" -eq 0 && "$ASSUME_YES" -eq 0 ]]; then
    if [[ -t 0 ]]; then
      local ans
      read -r -p "Proceed? [y/N] " ans
      [[ "$ans" =~ ^[Yy] ]] || { echo "Aborted."; exit 1; }
    else
      echo "ERROR: non-interactive shell; re-run with --yes (or --dry-run to preview)." >&2
      exit 1
    fi
  fi

  # 1. Stop the local Web UI if running
  if [[ -x "$RUNTIME_DIR/bin/t3-dispatch" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      echo "[dry-run] t3-dispatch ui stop"
    else
      "$RUNTIME_DIR/bin/t3-dispatch" ui stop >/dev/null 2>&1 || true
    fi
  fi

  # 2. Provider skill symlinks: remove only links that point at our runtime dirs
  local opencode_home="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
  local claude_home="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  local link target
  for link in \
    "$HOME/.agents/skills/t3-dispatch" "$HOME/.agents/skills/t3-dispatch-audit" \
    "$opencode_home/skills/t3-dispatch" "$opencode_home/skills/t3-dispatch-audit" \
    "$HOME/.gemini/config/skills/t3-dispatch" "$HOME/.gemini/config/skills/t3-dispatch-audit" \
    "$claude_home/skills/t3-dispatch" "$claude_home/skills/t3-dispatch-audit"; do
    if [[ -L "$link" ]]; then
      target="$(readlink "$link")"
      if [[ "$target" == "$RUNTIME_DIR" || "$target" == "$AUDIT_RUNTIME_DIR" ]]; then
        echo "Removing skill link: $link"
        run rm -f "$link"
      else
        echo "Skipping $link (points to $target, not t3-dispatch runtime)"
      fi
    elif [[ -e "$link" ]]; then
      echo "Skipping $link (not a symlink; not created by install.sh)"
    fi
  done

  # 2b. Strip managed <!-- T3_DISPATCH_START --> ... <!-- T3_DISPATCH_END --> blocks from global rule files
  python3 - "$DRY_RUN" <<'PYEOF'
import os, re, stat, sys, tempfile

dry_run = sys.argv[1] == "1"
hdir = os.path.expanduser("~")
xdg_cfg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(hdir, ".config")
codex_home = os.environ.get("CODEX_HOME") or os.path.join(hdir, ".codex")
claude_home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(hdir, ".claude")
pat = re.compile(r"<!-- T3_DISPATCH_START -->[\s\S]*?<!-- T3_DISPATCH_END -->")

for rpath in (
    os.path.join(hdir, ".gemini", "GEMINI.md"),
    os.path.join(codex_home, "AGENTS.md"),
    os.path.join(xdg_cfg, "opencode", "AGENTS.md"),
    os.path.join(claude_home, "CLAUDE.md"),
):
    if not os.path.exists(rpath):
        continue
    is_sym = os.path.islink(rpath)
    wp = os.path.realpath(rpath) if is_sym else rpath
    if not os.path.isfile(wp):
        continue
    txt = open(wp, "r", encoding="utf-8").read()
    if "<!-- T3_DISPATCH_START -->" not in txt:
        continue
    cleaned = re.sub(r"\n{3,}", "\n\n", pat.sub("", txt)).strip()
    if dry_run:
        act = "remove empty rule file" if (not cleaned and not is_sym) else "strip T3_DISPATCH block from"
        print(f"[dry-run] {act} {rpath}")
        continue
    if not cleaned and not is_sym:
        print(f"Removing managed-only rule file: {rpath}")
        os.unlink(wp)
    else:
        print(f"Stripping T3_DISPATCH rule block from: {rpath}")
        prev_mode = stat.S_IMODE(os.stat(wp).st_mode)
        fd, tmp_p = tempfile.mkstemp(prefix=".t3d-", dir=os.path.dirname(os.path.abspath(wp)))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write((cleaned + "\n") if cleaned else "")
            os.chmod(tmp_p, prev_mode)
            os.replace(tmp_p, wp)
        finally:
            if os.path.exists(tmp_p):
                os.unlink(tmp_p)
PYEOF

  # 3. CLI / MCP executables
  local bf
  for bf in t3-dispatch t3-dispatch-mcp; do
    link="$BIN_DIR/$bf"
    if [[ -L "$link" ]]; then
      target="$(readlink "$link")"
      if [[ "$target" == "$RUNTIME_DIR/bin/$bf" ]]; then
        echo "Removing executable link: $link"
        run rm -f "$link"
      else
        echo "Skipping $link (points to $target)"
      fi
    fi
  done

  # 4. Runtime dirs (symlink in --link mode: unlink only, never touch the repo)
  for d in "$RUNTIME_DIR" "$AUDIT_RUNTIME_DIR"; do
    if [[ -L "$d" ]]; then
      echo "Removing runtime link: $d"
      run rm -f "$d"
    elif [[ -d "$d" ]]; then
      if [[ -f "$d/SKILL.md" ]]; then
        echo "Removing runtime dir: $d"
        run rm -rf "$d"
      else
        echo "Skipping $d (no SKILL.md; does not look like a t3-dispatch runtime)"
      fi
    fi
  done

  # 5. Personal state
  if [[ "$PURGE" -eq 1 && -d "$STATE_DIR" ]]; then
    if [[ "$BACKUP" -eq 1 ]]; then
      local archive
      archive="$HOME/t3-dispatch-state-$(date +%Y%m%d-%H%M%S).tar.gz"
      echo "Backing up state: $archive"
      run tar -czf "$archive" -C "$(dirname "$STATE_DIR")" "$(basename "$STATE_DIR")"
    fi
    echo "Removing state dir: $STATE_DIR"
    run rm -rf "$STATE_DIR"
  fi

  echo ""
  echo "Done. Remaining manual steps inside T3 Code (this script never edits T3 settings):"
  echo "  1. Remove the 't3-dispatch' MCP server: ask a T3 agent to call t3_mcp_server_update"
  echo "     with name=t3-dispatch server=null, or T3 Code -> Settings -> Tools -> delete 't3-dispatch'."
  echo "  2. Delete any scheduled weekly audit task bound to weekly-hitl-audit.md"
  echo "     (T3 agent: list_scheduled_tasks -> delete_scheduled_task)."
  if [[ -n "$SOURCE_DIR" && -d "$SOURCE_DIR" ]]; then
    echo "  3. Source checkout left untouched: $SOURCE_DIR (delete it yourself if no longer needed)."
  fi
  if [[ "$PURGE" -eq 0 ]]; then
    echo "Personal config kept at $STATE_DIR; reinstalling will reuse it."
  fi
}

main "$@"
