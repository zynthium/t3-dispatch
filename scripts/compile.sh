#!/usr/bin/env bash
# t3-dispatch v3 — Thin Trigger SKILL.md Compiler & Config Invariant Validator
# Validates routing.toml, channels.toml, model-prompts.toml & quirks.toml (t3_provider,
# cross-family pairings, banned efforts, and <=4 rules / <=120w budgets) and renders thin SKILL.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/../skills/t3-dispatch/src/SKILL.md.tmpl" ]]; then
  DEFAULT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
  DEFAULT_SKILL_DIR="$DEFAULT_ROOT/skills/t3-dispatch"
elif [[ -f "$SCRIPT_DIR/../src/SKILL.md.tmpl" ]]; then
  DEFAULT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
  DEFAULT_SKILL_DIR="$DEFAULT_ROOT"
else
  DEFAULT_ROOT="${T3_DISPATCH_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/t3-dispatch}"
  DEFAULT_SKILL_DIR="$DEFAULT_ROOT"
fi

SKILL_DIR="${T3_DISPATCH_SKILL_DIR:-$DEFAULT_SKILL_DIR}"
RUNTIME_SKILL_DIR=""
STATE_DIR="${T3_DISPATCH_STATE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/t3-dispatch}"
OUT_PATH=""
CHECK_ONLY=0
USE_TEMPLATES=0
ALLOW_SAME_FAMILY=0
NOW_ISO=""

usage() {
  cat <<'EOF'
Usage: compile.sh [options]
  --skill-dir <dir>         Skill root containing src/SKILL.md.tmpl
  --runtime-skill-dir <dir> Runtime script root embedded in SKILL.md
  --state-dir <dir>         User mutable state dir (default: ~/.config/t3-dispatch)
  --out <path>              Output SKILL.md path (default: <skill-dir>/SKILL.md)
  --use-templates           Validate & compile against templates/*.example.toml
  --allow-same-family       Permit same-family reviewer pairing
  --check                   Validate T3 configs & <=120w prompt budgets without writing
  --now <ISO-8601-UTC>      Pin reference clock
  -h, --help                Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skill-dir) SKILL_DIR="${2:?Missing --skill-dir}"; shift 2 ;;
    --runtime-skill-dir) RUNTIME_SKILL_DIR="${2:?Missing --runtime-skill-dir}"; shift 2 ;;
    --state-dir) STATE_DIR="${2:?Missing --state-dir}"; shift 2 ;;
    --out) OUT_PATH="${2:?Missing --out}"; shift 2 ;;
    --use-templates) USE_TEMPLATES=1; shift ;;
    --allow-same-family) ALLOW_SAME_FAMILY=1; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --now) NOW_ISO="${2:?Missing --now}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

OUT_PATH="${OUT_PATH:-$SKILL_DIR/SKILL.md}"
if [[ -z "$RUNTIME_SKILL_DIR" ]]; then
  if [[ "$USE_TEMPLATES" -eq 1 ]]; then
    RUNTIME_SKILL_DIR="~/.local/share/t3-dispatch"
  else
    RUNTIME_SKILL_DIR="$SKILL_DIR"
  fi
fi

# Locate lib/t3_dispatch_core.py
if [[ -f "$SCRIPT_DIR/../lib/t3_dispatch_core.py" ]]; then
  LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"
elif [[ -f "$SKILL_DIR/lib/t3_dispatch_core.py" ]]; then
  LIB_DIR="$SKILL_DIR/lib"
else
  echo "ERROR: Cannot locate lib/t3_dispatch_core.py" >&2
  exit 1
fi

export CMP_LIB_DIR="$LIB_DIR"
export CMP_SKILL_DIR="$SKILL_DIR"
export CMP_RUNTIME_SKILL_DIR="$RUNTIME_SKILL_DIR"
export CMP_STATE_DIR="$STATE_DIR"
export CMP_OUT_PATH="$OUT_PATH"
export CMP_CHECK_ONLY="$CHECK_ONLY"
export CMP_USE_TEMPLATES="$USE_TEMPLATES"
export CMP_ALLOW_SAME_FAMILY="$ALLOW_SAME_FAMILY"
export CMP_NOW_ISO="$NOW_ISO"

python3 - <<'PYEOF'
import os
import re
import sys

sys.path.insert(0, os.environ["CMP_LIB_DIR"])
import t3_dispatch_core as core  # noqa: E402

SKILL_DIR = os.path.abspath(os.environ["CMP_SKILL_DIR"])
RUNTIME_SKILL_DIR = os.environ["CMP_RUNTIME_SKILL_DIR"].rstrip("/")
STATE_DIR = os.path.abspath(os.environ["CMP_STATE_DIR"])
OUT_PATH = os.path.abspath(os.environ["CMP_OUT_PATH"])
CHECK_ONLY = os.environ["CMP_CHECK_ONLY"] == "1"
USE_TEMPLATES = os.environ["CMP_USE_TEMPLATES"] == "1"
ALLOW_SAME_FAM = os.environ["CMP_ALLOW_SAME_FAMILY"] == "1"
NOW = core.utc_now(os.environ.get("CMP_NOW_ISO", "").strip())

tmpl_path = os.path.join(SKILL_DIR, "src", "SKILL.md.tmpl")
if not os.path.isfile(tmpl_path):
    sys.stderr.write(f"ERROR: Missing SKILL.md.tmpl at {tmpl_path}\n")
    sys.exit(1)

if USE_TEMPLATES:
    tdir = os.path.join(SKILL_DIR, "templates")
    channels_data = core.load_toml_file(os.path.join(tdir, "channels.example.toml"))
    routing_data = core.load_toml_file(os.path.join(tdir, "routing.example.toml"))
    prompts_data = core.load_toml_file(os.path.join(tdir, "model-prompts.example.toml"))
    quirks_list = core.load_toml_file(os.path.join(tdir, "quirks.example.toml")).get("quirks", [])
else:
    for req in ("channels.toml", "routing.toml"):
        if not os.path.isfile(os.path.join(STATE_DIR, req)):
            sys.stderr.write(f"ERROR: Missing required state file: {os.path.join(STATE_DIR, req)}\n")
            sys.exit(1)
    cfgs = core.load_state_configs(state_dir=STATE_DIR, runtime_dir=SKILL_DIR)
    channels_data = cfgs["channels_doc"]
    routing_data = cfgs["routing_doc"]
    prompts_data = cfgs["prompts_doc"]
    quirks_list = cfgs["quirks"]

errors = []
warnings = []
VALID_T3_PROVIDERS = {"antigravity", "codex", "claude", "opencode"}

models_by_id = {}
for m in routing_data.get("models", []):
    mid = str(m.get("id") or "").strip()
    fam = str(m.get("family") or "").strip().lower()
    t3p = str(m.get("t3_provider") or "").strip().lower()
    if not mid or not fam or not t3p:
        errors.append(f"Model '{mid or 'unnamed'}' requires non-empty id, family, and t3_provider.")
        continue
    if t3p not in VALID_T3_PROVIDERS:
        errors.append(f"Model '{mid}' has invalid t3_provider '{t3p}'.")
    if m.get("capability_tier") is None:
        warnings.append(f"Model '{mid}' omits explicit capability_tier (falling back to regex heuristic).")
    models_by_id[mid] = m

REQUIRED_SLOTS = ("SCANNER", "MAPPER", "BUILDER", "DEEP_RCA")
roles_seen = set()
for r in routing_data.get("roles", []):
    slot = str(r.get("slot") or "").strip()
    prim = str(r.get("primary") or "").strip()
    effs_to_check = [
        str(r.get(ek) or "").strip().lower()
        for ek in ("default_effort", "initial_effort", "escalation_effort")
        if str(r.get(ek) or "").strip()
    ]
    roles_seen.add(slot)
    if prim not in models_by_id:
        errors.append(f"Role '{slot}' references undefined primary model '{prim}'.")
    else:
        banned = [str(x).lower() for x in models_by_id[prim].get("banned_efforts", [])]
        for eff in effs_to_check:
            if eff in ("auto", "omit"):
                continue
            if eff in banned:
                errors.append(f"Role '{slot}' assigns banned effort '{eff}' to '{prim}'.")

for req_s in REQUIRED_SLOTS:
    if req_s not in roles_seen:
        errors.append(f"Missing required role slot '{req_s}'.")

rev_cfg = routing_data.get("reviewers", {})
effective_allow_same_fam = ALLOW_SAME_FAM or bool(rev_cfg.get("allow_same_family", False))
for k, v in sorted(rev_cfg.items()):
    if k in ("reviewer_effort", "reviewer_effort_standard", "reviewer_effort_high_risk", "allow_same_family"):
        continue
    rev_mid = str(v).strip()
    if rev_mid not in models_by_id:
        errors.append(f"[reviewers] '{k}' references undefined model '{rev_mid}'.")
        continue
    rm = models_by_id[rev_mid]
    if rm.get("disqualified_from_review"):
        errors.append(f"[reviewers] '{k}' assigns disqualified reviewer '{rev_mid}'.")
    src_fam = k.replace("deep_arch_reviewer_for_", "", 1).lower()
    if not effective_allow_same_fam and str(rm.get("family", "")).lower() == src_fam:
        errors.append(f"Cross-family violation: '{k}' maps '{src_fam}' to same-family '{rev_mid}'.")

prompts_list = prompts_data.get("prompts", [])
for mid, m in sorted(models_by_id.items()):
    t3p = str(m.get("t3_provider") or "codex").lower()
    fam = str(m.get("family") or "openai").lower()
    prof = core.resolve_personalized_profile(t3p, t3p, fam, mid, m, prompts_list, quirks_list, now_dt=NOW)
    if not prof["budget_ok"]:
        errors.append(
            f"[BUDGET_OVERFLOW] '{mid}' exceeds <=4 rules or <=120 words "
            f"(edit={len(prof['edit_rules'])}r/{prof['edit_word_count']}w, review={len(prof['review_rules'])}r/{prof['review_word_count']}w)."
        )

if warnings:
    for w in warnings:
        sys.stderr.write(f"  [WARN] {w}\n")

if errors:
    sys.stderr.write("COMPILE FAILED — Static validation errors:\n")
    for e in errors:
        sys.stderr.write(f"  [FAIL] {e}\n")
    sys.exit(2)

with open(tmpl_path, "r", encoding="utf-8") as f:
    rendered = f.read()

# Keep SKILL.md byte-stable across config edits/audits to preserve Prompt Cache prefixes;
# volatile fields (like timestamps) are intentionally NOT substituted.
rendered = rendered.replace("{{VERIFY_SCRIPT_PATH}}", f"{RUNTIME_SKILL_DIR}/scripts/verify-diff.sh")

leftover = re.findall(r"\{\{[A-Z0-9_]+\}\}", rendered)
if leftover:
    sys.stderr.write(f"ERROR: Unresolved placeholders: {leftover}\n")
    sys.exit(1)

byte_len = len(rendered.encode("utf-8"))
est_tokens = byte_len // 4

if CHECK_ONLY:
    print(f"[COMPILE-CHECK: PASS] models={len(models_by_id)} prompts={len(prompts_list)} thin_skill={byte_len}B (~{est_tokens} tokens)")
    sys.exit(0)

if os.path.isfile(OUT_PATH):
    try:
        with open(OUT_PATH, "r", encoding="utf-8") as f:
            if f.read() == rendered:
                print(f"[COMPILE: OK] Thin trigger unchanged {OUT_PATH} ({byte_len} bytes, ~{est_tokens} tokens)")
                sys.exit(0)
    except OSError:
        pass

core.atomic_write_text(OUT_PATH, rendered)
print(f"[COMPILE: OK] Wrote thin trigger {OUT_PATH} ({byte_len} bytes, ~{est_tokens} tokens)")
PYEOF
