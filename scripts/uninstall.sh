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
  local link target
  for link in \
    "$HOME/.agents/skills/t3-dispatch" "$HOME/.agents/skills/t3-dispatch-audit" \
    "$HOME/.gemini/config/skills/t3-dispatch" "$HOME/.gemini/config/skills/t3-dispatch-audit" \
    "$HOME/.claude/skills/t3-dispatch" "$HOME/.claude/skills/t3-dispatch-audit"; do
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
