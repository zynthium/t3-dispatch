#!/usr/bin/env bash
# t3-dispatch (T3 Code Exclusive) — Deterministic Verification Gate, Telemetry Sensor & Lazy Daily Pulse
# Zero external dependencies for Stage-1 gating (compatible with Bash 3.2+ on macOS & Linux).
#
# Exit Code Contract:
#   0  PASS             All deterministic gates passed (prints NEEDS_ALT_REVIEW=true|false + optional lazy daily pulse alert)
#   1  USAGE_ERROR      Invalid CLI arguments or target is not a Git repository (no ledger write)
#   2  FAIL_SCOPE       Read-only violation, --deny match, outside --allow, or protected config edit
#   3  FAIL_SHORTCUT    Test skip/focus, type/lint suppression, test-env prod backdoor, or assertion drop
#   4  FAIL_CMD         Verification command failed or timed out
#   5  FAIL_EMPTY_DIFF  Edit mode produced zero tracked or untracked changes

set -euo pipefail

SCRIPT_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TARGET_REPO=""
BASE_REF="HEAD"
IGNORE_PATHS_FILE=""
READ_ONLY=0
ALLOW_EMPTY=0
PROTECT_CONFIGS=1
ALLOW_ASSERTION_DROP=0
NO_LEDGER=0
BUNDLE_ON_RISK_ONLY=0
NO_DAILY_PULSE=0
FORCE_DAILY_PULSE=0
NO_CUSTOM_GATE=0
PULSE_INTERVAL_HOURS="${T3_DISPATCH_PULSE_INTERVAL_HOURS:-20}"

STATE_DIR="${T3_DISPATCH_STATE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/t3-dispatch}"
LEDGER_PATH="${T3_DISPATCH_LEDGER:-$STATE_DIR/telemetry/outcomes.jsonl}"
BUNDLE_OUT=""
FULL_DIFF_OUT=""
FAIL_LOG_OUT=""
MAX_BUNDLE_BYTES=72000
CMD_TIMEOUT_SEC=300
RISK_LOC_THRESHOLD=150
RISK_FILES_THRESHOLD=4
REVIEW_MODE="${T3_DISPATCH_REVIEW_MODE:-risk_gated}"

MODEL_ID="${T3_DISPATCH_MODEL:-unknown}"
CHANNEL_ID="${T3_DISPATCH_CHANNEL:-default}"
EFFORT_TIER="${T3_DISPATCH_EFFORT:-unspecified}"
DOMAIN_TAG="${T3_DISPATCH_DOMAIN:-general}"
ROLE_SLOT="${T3_DISPATCH_ROLE:-}"
TASK_ID="${T3_DISPATCH_TASK_ID:-}"
ROOT_TASK_ID="${T3_DISPATCH_ROOT_TASK_ID:-}"
ATTEMPT_NUM="${T3_DISPATCH_ATTEMPT:-1}"
WORKER_ELAPSED_S="${T3_DISPATCH_WORKER_ELAPSED:-0}"
TURNS_COUNT="${T3_DISPATCH_TURNS:-0}"
CTX_EST_K="${T3_DISPATCH_CTX_K:-0}"
HTTP_429_COUNT="${T3_DISPATCH_HTTP_429:-0}"
WARM_ROUNDS="${T3_DISPATCH_WARM_ROUNDS:-0}"
BRIEF_BYTES="${T3_DISPATCH_BRIEF_BYTES:-0}"
VERIFY_MISSING="false"
INPUT_TOKENS=""
OUTPUT_TOKENS=""
CACHED_TOKENS=""
REASONING_TOKENS=""
COST_USD=""

ALLOW_PATTERNS=()
DENY_PATTERNS=()
VERIFY_CMDS=()
EXTRA_BAN_REGEX=""
ALLOWED_SHORTCUTS=","

usage() {
  cat <<'EOF'
Usage: verify-diff.sh [options]

Scope & Mode Options:
  -C, --repo <dir>             Target Git repository or T3 worktree path (default: current directory)
  --base <git-ref>             Git diff baseline (default: HEAD)
  --ignore-paths-file <file>   Newline-separated repo-relative paths excluded from every gate
                               (pre-existing dirty files the worker did not touch)
  --read-only                  Assert zero modified or untracked files (for RCA / Review tasks)
  --allow <glob[,glob...]>     Allowlisted file globs (repeatable; supports * and **)
  --deny <glob[,glob...]>      Forbidden file globs (repeatable; overrides --allow)
  --allow-empty                Permit empty diff in edit mode
  --no-protect-configs         Allow edits to lint/typecheck/CI config files without explicit --allow

Anti-Shortcut Options:
  --allow-assertion-drop       Permit net reduction of assertion lines in test files
  --allow-shortcut <category>  Exempt category: test_skip|type_suppress|lint_suppress|test_backdoor
  --extra-ban-regex <ERE>      Additional extended regex banned in newly added code lines

Execution & Review Bundle Options:
  --cmd "<shell command>"      Verification command to run (repeatable; runs in repo root)
  --timeout <seconds>          Per-command timeout in seconds (default: 300)
  --emit-review-bundle <path>  Write pre-packaged cross-family review Markdown bundle (use '-' for stdout)
  --bundle-on-risk-only        Emit --emit-review-bundle file ONLY when NEEDS_ALT_REVIEW=true
  --max-bundle-bytes <bytes>   Cap diff payload inside review bundle (default: 72000, ~18K tokens)
  --risk-loc <lines>           LoC threshold triggering NEEDS_ALT_REVIEW=true (default: 150)
  --risk-files <count>         Touched-file threshold triggering NEEDS_ALT_REVIEW=true (default: 4)

Telemetry & Lazy Daily Pulse Options:
  --state-dir <dir>            t3-dispatch state dir (default: ~/.config/t3-dispatch)
  --model <id>                 Model identifier (or $T3_DISPATCH_MODEL)
  --channel <id>               Provider/relay channel ID (or $T3_DISPATCH_CHANNEL)
  --effort <tier>              Reasoning effort tier: low|medium|high|xhigh (or $T3_DISPATCH_EFFORT)
  --domain <tag>               Task domain tag, e.g. rust-async, ts-ui, sql-mig (or $T3_DISPATCH_DOMAIN)
  --task-id <id>               Unique task/brief ID (auto-generated if omitted)
  --turns <int>                Observed subagent tool turns (default: 0)
  --ctx-k <int>                Estimated peak context in K tokens (default: 0)
  --http-429 <int>             Observed 429/throttle retries during run (default: 0)
  --ledger <path>              Custom outcomes.jsonl path
  --no-ledger                  Disable writing to outcomes.jsonl
  --no-daily-pulse             Skip lazy piggybacked daily pulse check
  --force-daily-pulse          Force lazy daily pulse check regardless of 20h cooldown
  --pulse-interval-hours <h>   Hours between lazy daily pulse checks (default: 20)
  -h, --help                   Show this help message
EOF
}

split_csv_into_array() {
  local raw="$1"
  local target_type="$2"
  local old_ifs="$IFS"
  IFS=','
  set -f
  for item in $raw; do
    item="$(printf '%s' "$item" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [[ -n "$item" ]]; then
      if [[ "$target_type" == "allow" ]]; then
        ALLOW_PATTERNS+=("$item")
      elif [[ "$target_type" == "deny" ]]; then
        DENY_PATTERNS+=("$item")
      fi
    fi
  done
  set +f
  IFS="$old_ifs"
}

CUSTOM_LEDGER_SET=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -C|--repo) TARGET_REPO="${2:?Missing value for --repo}"; shift 2 ;;
    --base) BASE_REF="${2:?Missing value for --base}"; shift 2 ;;
    --ignore-paths-file) IGNORE_PATHS_FILE="${2:?Missing value for --ignore-paths-file}"; shift 2 ;;
    --read-only) READ_ONLY=1; shift ;;
    --allow) split_csv_into_array "${2:?Missing value for --allow}" "allow"; shift 2 ;;
    --deny) split_csv_into_array "${2:?Missing value for --deny}" "deny"; shift 2 ;;
    --allow-empty) ALLOW_EMPTY=1; shift ;;
    --no-protect-configs) PROTECT_CONFIGS=0; shift ;;
    --allow-assertion-drop) ALLOW_ASSERTION_DROP=1; shift ;;
    --allow-shortcut) ALLOWED_SHORTCUTS="${ALLOWED_SHORTCUTS}${2:?Missing category},"; shift 2 ;;
    --extra-ban-regex) EXTRA_BAN_REGEX="${2:?Missing regex}"; shift 2 ;;
    --cmd) VERIFY_CMDS+=("${2:?Missing command}"); shift 2 ;;
    --timeout) CMD_TIMEOUT_SEC="${2:?Missing seconds}"; shift 2 ;;
    --emit-review-bundle) BUNDLE_OUT="${2:?Missing bundle path}"; shift 2 ;;
    --full-diff-out) FULL_DIFF_OUT="${2:?Missing full-diff path}"; shift 2 ;;
    --fail-log) FAIL_LOG_OUT="${2:?Missing fail-log path}"; shift 2 ;;
    --bundle-on-risk-only) BUNDLE_ON_RISK_ONLY=1; shift ;;
    --max-bundle-bytes) MAX_BUNDLE_BYTES="${2:?Missing byte cap}"; shift 2 ;;
    --risk-loc) RISK_LOC_THRESHOLD="${2:?Missing LoC threshold}"; shift 2 ;;
    --risk-files) RISK_FILES_THRESHOLD="${2:?Missing file count}"; shift 2 ;;
    --review-mode) REVIEW_MODE="${2:?Missing review-mode}"; shift 2 ;;
    --state-dir) STATE_DIR="${2:?Missing state-dir}"; shift 2 ;;
    --model) MODEL_ID="${2:?Missing model}"; shift 2 ;;
    --channel) CHANNEL_ID="${2:?Missing channel}"; shift 2 ;;
    --effort) EFFORT_TIER="${2:?Missing effort}"; shift 2 ;;
    --domain) DOMAIN_TAG="${2:?Missing domain}"; shift 2 ;;
    --role) ROLE_SLOT="${2:?Missing role}"; shift 2 ;;
    --task-id) TASK_ID="${2:?Missing task-id}"; shift 2 ;;
    --root-task-id) ROOT_TASK_ID="${2:?Missing root-task-id}"; shift 2 ;;
    --attempt) ATTEMPT_NUM="${2:?Missing attempt}"; shift 2 ;;
    --worker-elapsed) WORKER_ELAPSED_S="${2:?Missing worker-elapsed}"; shift 2 ;;
    --turns) TURNS_COUNT="${2:?Missing turns}"; shift 2 ;;
    --ctx-k) CTX_EST_K="${2:?Missing ctx-k}"; shift 2 ;;
    --http-429) HTTP_429_COUNT="${2:?Missing http-429}"; shift 2 ;;
    --warm-rounds) WARM_ROUNDS="${2:?Missing warm-rounds}"; shift 2 ;;
    --brief-bytes) BRIEF_BYTES="${2:?Missing brief-bytes}"; shift 2 ;;
    --verify-missing) VERIFY_MISSING="true"; shift ;;
    --input-tokens) INPUT_TOKENS="${2:?Missing input-tokens}"; shift 2 ;;
    --output-tokens) OUTPUT_TOKENS="${2:?Missing output-tokens}"; shift 2 ;;
    --cached-tokens) CACHED_TOKENS="${2:?Missing cached-tokens}"; shift 2 ;;
    --reasoning-tokens) REASONING_TOKENS="${2:?Missing reasoning-tokens}"; shift 2 ;;
    --cost-usd) COST_USD="${2:?Missing cost-usd}"; shift 2 ;;
    --ledger) LEDGER_PATH="${2:?Missing ledger path}"; CUSTOM_LEDGER_SET=1; shift 2 ;;
    --no-ledger) NO_LEDGER=1; shift ;;
    --no-daily-pulse) NO_DAILY_PULSE=1; shift ;;
    --force-daily-pulse) FORCE_DAILY_PULSE=1; shift ;;
    --no-custom-gate) NO_CUSTOM_GATE=1; shift ;;
    --pulse-interval-hours) PULSE_INTERVAL_HOURS="${2:?Missing hours}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ "$CUSTOM_LEDGER_SET" -eq 0 ]]; then
  LEDGER_PATH="${T3_DISPATCH_LEDGER:-$STATE_DIR/telemetry/outcomes.jsonl}"
fi

for num_val in "$MAX_BUNDLE_BYTES" "$CMD_TIMEOUT_SEC" "$RISK_LOC_THRESHOLD" "$RISK_FILES_THRESHOLD" "$TURNS_COUNT" "$CTX_EST_K" "$HTTP_429_COUNT" "$PULSE_INTERVAL_HOURS" "$ATTEMPT_NUM" "$WORKER_ELAPSED_S" "$WARM_ROUNDS" "$BRIEF_BYTES"; do
  if ! [[ "$num_val" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Numeric option expected non-negative integer, got '$num_val'" >&2
    exit 1
  fi
done

for opt_int in "$INPUT_TOKENS" "$OUTPUT_TOKENS" "$CACHED_TOKENS" "$REASONING_TOKENS"; do
  if [[ -n "$opt_int" ]] && ! [[ "$opt_int" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Optional token metric expected non-negative integer, got '$opt_int'" >&2
    exit 1
  fi
done
if [[ -n "$COST_USD" ]] && ! [[ "$COST_USD" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
  echo "ERROR: --cost-usd expected non-negative number, got '$COST_USD'" >&2
  exit 1
fi
case "$REVIEW_MODE" in
  risk_gated|sampled|on_demand) ;;
  *) echo "ERROR: --review-mode must be risk_gated, sampled, or on_demand (got '$REVIEW_MODE')" >&2; exit 1 ;;
esac

if [[ -n "$TARGET_REPO" ]]; then
  if [[ ! -d "$TARGET_REPO" ]]; then
    echo "ERROR: Target repository directory does not exist: $TARGET_REPO" >&2
    exit 1
  fi
  cd "$TARGET_REPO"
fi

if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
  echo "ERROR: Target directory is not inside a Git worktree ($(pwd))." >&2
  exit 1
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

if ! git rev-parse --verify "${BASE_REF}^{commit}" >/dev/null 2>&1; then
  echo "ERROR: Invalid --base git reference '$BASE_REF'." >&2
  exit 1
fi

HEAD_SHA="$(git rev-parse --short=10 "${BASE_REF}^{commit}")"

# Literal exclude pathspecs for pre-existing dirty files (appended to every git diff / ls-files call).
EXCLUDE_SPECS=()
if [[ -n "$IGNORE_PATHS_FILE" ]]; then
  if [[ ! -f "$IGNORE_PATHS_FILE" ]]; then
    echo "ERROR: --ignore-paths-file not found: $IGNORE_PATHS_FILE" >&2
    exit 1
  fi
  while IFS= read -r ign_path || [[ -n "$ign_path" ]]; do
    [[ -z "$ign_path" ]] && continue
    EXCLUDE_SPECS+=(":(exclude,literal)$ign_path")
  done < "$IGNORE_PATHS_FILE"
fi
REPO_NAME="$(basename "$REPO_ROOT")"
START_EPOCH="$(date +%s)"
TS_UTC="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
if [[ -z "$TASK_ID" ]]; then
  TASK_ID="tsk-$(date -u +%Y%m%d%H%M%S)-${HEAD_SHA}"
fi

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/t3-verify-diff.XXXXXX")"
cleanup_tmp() {
  rm -rf "$TMP_WORK"
}
trap cleanup_tmp EXIT

FILES_CHANGED=0
LINES_ADDED=0
LINES_DELETED=0
NEEDS_ALT_REVIEW="false"
HIGH_RISK="false"
RISK_REASONS="none"
REVIEW_SUPPRESSED_REASON=""
CMD_EXEC_COUNT=0
CUSTOM_GATE_RAN=0

json_escape() {
  printf '%s' "$1" | awk '
    BEGIN { ORS="" }
    {
      gsub(/\\/, "\\\\")
      gsub(/"/, "\\\"")
      gsub(/\t/, "\\t")
      gsub(/\r/, "\\r")
      if (NR > 1) printf "\\n"
      printf "%s", $0
    }
  '
}

# Lazy piggybacked daily pulse: replaces separate daily T3 schedule_task threads!
maybe_run_lazy_daily_pulse() {
  [[ "$NO_DAILY_PULSE" -eq 1 || "$NO_LEDGER" -eq 1 ]] && return 0
  local collector="$SCRIPT_SELF_DIR/collect-diff.sh"
  [[ -x "$collector" ]] || return 0

  local cache_dir="$STATE_DIR/cache"
  local stamp_file="$cache_dir/.last_daily_pulse_epoch"
  mkdir -p "$cache_dir"

  local now_ep
  now_ep="$(date +%s)"
  local last_ep=0
  if [[ -f "$stamp_file" ]]; then
    last_ep="$(tr -dc '0-9' < "$stamp_file" || echo 0)"
    [[ -z "$last_ep" ]] && last_ep=0
  fi

  local min_gap=$(( PULSE_INTERVAL_HOURS * 3600 ))
  if [[ "$FORCE_DAILY_PULSE" -eq 0 && $(( now_ep - last_ep )) -lt "$min_gap" ]]; then
    return 0
  fi

  printf '%s\n' "$now_ep" > "$stamp_file"
  local pulse_out=""
  local pulse_rc=0
  set +e
  if command -v timeout >/dev/null 2>&1; then
    pulse_out="$(env -u BASH_ENV timeout 10 "$collector" --daily --state-dir "$STATE_DIR" --ledger "$LEDGER_PATH" --exit-code-on-delta 2>/dev/null)"
    pulse_rc=$?
  else
    pulse_out="$(env -u BASH_ENV "$collector" --daily --state-dir "$STATE_DIR" --ledger "$LEDGER_PATH" --exit-code-on-delta 2>/dev/null)"
    pulse_rc=$?
  fi
  set -e

  if [[ "$pulse_rc" -eq 10 && -n "$pulse_out" ]]; then
    echo ""
    echo "[T3-DISPATCH DAILY PULSE ALERT]"
    echo "$pulse_out"
  fi
}

write_ledger_and_exit() {
  local code="$1"
  local status="$2"
  local detail="$3"
  local end_epoch
  end_epoch="$(date +%s)"
  local elapsed_s=$(( end_epoch - START_EPOCH ))
  local mode_str="edit"
  if [[ "$READ_ONLY" -eq 1 ]]; then
    mode_str="read_only"
  fi

  if [[ "$NO_LEDGER" -eq 0 ]]; then
    local ledger_dir
    ledger_dir="$(dirname "$LEDGER_PATH")"
    mkdir -p "$ledger_dir"
    local eff_root_id="${ROOT_TASK_ID:-$TASK_ID}"
    local in_tok_json="${INPUT_TOKENS:-null}"
    local out_tok_json="${OUTPUT_TOKENS:-null}"
    local cache_tok_json="${CACHED_TOKENS:-null}"
    local reas_tok_json="${REASONING_TOKENS:-null}"
    local cost_json="${COST_USD:-null}"
    local json_line
    json_line="$(printf '{"ts":"%s","task_id":"%s","root_task_id":"%s","attempt":%d,"repo":"%s","base_ref":"%s","base_sha":"%s","model":"%s","channel":"%s","effort":"%s","domain":"%s","role":"%s","mode":"%s","files_changed":%d,"lines_added":%d,"lines_deleted":%d,"turns":%d,"ctx_k":%d,"http_429":%d,"cmd_count":%d,"duration_s":%d,"worker_elapsed_s":%d,"warm_rounds":%d,"brief_bytes":%d,"verify_missing":%s,"input_tokens":%s,"output_tokens":%s,"cached_tokens":%s,"reasoning_tokens":%s,"cost_usd_est":%s,"stage1":"%s","exit_code":%d,"detail":"%s","needs_alt_review":%s,"high_risk":%s,"review_mode":"%s","risk_reasons":"%s"}' \
      "$(json_escape "$TS_UTC")" \
      "$(json_escape "$TASK_ID")" \
      "$(json_escape "$eff_root_id")" \
      "$ATTEMPT_NUM" \
      "$(json_escape "$REPO_NAME")" \
      "$(json_escape "$BASE_REF")" \
      "$(json_escape "$HEAD_SHA")" \
      "$(json_escape "$MODEL_ID")" \
      "$(json_escape "$CHANNEL_ID")" \
      "$(json_escape "$EFFORT_TIER")" \
      "$(json_escape "$DOMAIN_TAG")" \
      "$(json_escape "$ROLE_SLOT")" \
      "$mode_str" \
      "$FILES_CHANGED" \
      "$LINES_ADDED" \
      "$LINES_DELETED" \
      "$TURNS_COUNT" \
      "$CTX_EST_K" \
      "$HTTP_429_COUNT" \
      "$CMD_EXEC_COUNT" \
      "$elapsed_s" \
      "$WORKER_ELAPSED_S" \
      "$WARM_ROUNDS" \
      "$BRIEF_BYTES" \
      "$VERIFY_MISSING" \
      "$in_tok_json" \
      "$out_tok_json" \
      "$cache_tok_json" \
      "$reas_tok_json" \
      "$cost_json" \
      "$(json_escape "$status")" \
      "$code" \
      "$(json_escape "$detail")" \
      "$NEEDS_ALT_REVIEW" \
      "$HIGH_RISK" \
      "$(json_escape "$REVIEW_MODE")" \
      "$(json_escape "$RISK_REASONS")")"
    printf '%s\n' "$json_line" >> "$LEDGER_PATH"
  fi

  if [[ "$code" -eq 0 ]]; then
    local sup_part=""
    if [[ -n "$REVIEW_SUPPRESSED_REASON" ]]; then
      sup_part=" review_suppressed=$REVIEW_SUPPRESSED_REASON"
    fi
    echo "[VERIFY-DIFF: PASS] files=$FILES_CHANGED +$LINES_ADDED/-$LINES_DELETED cmds=$CMD_EXEC_COUNT NEEDS_ALT_REVIEW=$NEEDS_ALT_REVIEW high_risk=$HIGH_RISK risk=$RISK_REASONS${sup_part}"
  else
    echo "[VERIFY-DIFF: $status] (exit=$code) $detail" >&2
  fi

  maybe_run_lazy_daily_pulse
  exit "$code"
}

glob_to_ere() {
  printf '%s' "$1" | awk '
    {
      s = $0
      out = "^"
      n = length(s)
      i = 1
      while (i <= n) {
        c = substr(s, i, 1)
        c2 = substr(s, i, 2)
        c3 = substr(s, i, 3)
        if (c3 == "**/") {
          out = out "(.*/)?"
          i += 3
        } else if (c2 == "**") {
          out = out ".*"
          i += 2
        } else if (c == "*") {
          out = out "[^/]*"
          i += 1
        } else if (c == "?") {
          out = out "[^/]"
          i += 1
        } else if (c ~ /[.+^$(){}\[\]|\\]/) {
          out = out "\\" c
          i += 1
        } else {
          out = out c
          i += 1
        }
      }
      out = out "$"
      print out
    }
  '
}

path_matches_any_glob() {
  local candidate="$1"
  shift
  local pat ere
  for pat in "$@"; do
    ere="$(glob_to_ere "$pat")"
    if printf '%s\n' "$candidate" | grep -Eq "$ere"; then
      return 0
    fi
  done
  return 1
}

is_protected_config_path() {
  local p="$1"
  local base
  base="$(basename "$p")"
  case "$p" in
    .git/*|.github/workflows/*|.husky/*|.t3-dispatch/*|scripts/verify-diff.sh) return 0 ;;
  esac
  case "$base" in
    .eslintrc|.eslintrc.*|eslint.config.*|biome.json|biome.jsonc|\
    tsconfig.json|tsconfig.*.json|pyproject.toml|ruff.toml|.ruff.toml|\
    .flake8|setup.cfg|pytest.ini|.coveragerc|clippy.toml|.clippy.toml|\
    .golangci.yml|.golangci.yaml|lefthook.yml|.pre-commit-config.yaml)
      return 0 ;;
  esac
  return 1
}

is_doc_path() {
  local p="$1"
  case "$p" in
    *.md|*.mdx|*.rst|*.txt|docs/*|CHANGELOG*|LICENSE*) return 0 ;;
  esac
  return 1
}

is_test_path() {
  local p="$1"
  case "$p" in
    test/*|tests/*|__tests__/*|spec/*|*/test/*|*/tests/*|*/__tests__/*|*/spec/*|\
    *_test.*|*.test.*|*.spec.*|test_*.*)
      return 0 ;;
  esac
  return 1
}

TRACKED_TOUCHED="$TMP_WORK/tracked_files.txt"
UNTRACKED_TOUCHED="$TMP_WORK/untracked_files.txt"
ALL_TOUCHED="$TMP_WORK/all_files.txt"

git diff --name-only "$BASE_REF" -- ${EXCLUDE_SPECS[@]+"${EXCLUDE_SPECS[@]}"} > "$TRACKED_TOUCHED"
git ls-files --others --exclude-standard -- ${EXCLUDE_SPECS[@]+"${EXCLUDE_SPECS[@]}"} > "$UNTRACKED_TOUCHED"
cat "$TRACKED_TOUCHED" "$UNTRACKED_TOUCHED" | awk 'NF > 0 && !seen[$0]++' > "$ALL_TOUCHED"

FILES_CHANGED="$(wc -l < "$ALL_TOUCHED" | tr -d ' ')"

read -r TRACKED_ADD TRACKED_DEL <<EOF
$(git diff --numstat "$BASE_REF" -- ${EXCLUDE_SPECS[@]+"${EXCLUDE_SPECS[@]}"} | awk '
  BEGIN { a=0; d=0 }
  $1 ~ /^[0-9]+$/ { a += $1 }
  $2 ~ /^[0-9]+$/ { d += $2 }
  END { printf "%d %d\n", a, d }
')
EOF

UNTRACKED_ADD=0
while IFS= read -r uf; do
  [[ -z "$uf" || ! -f "$uf" ]] && continue
  if grep -Iq . "$uf" 2>/dev/null; then
    lc="$(wc -l < "$uf" | tr -d ' ')"
    UNTRACKED_ADD=$(( UNTRACKED_ADD + lc ))
  fi
done < "$UNTRACKED_TOUCHED"

LINES_ADDED=$(( TRACKED_ADD + UNTRACKED_ADD ))
LINES_DELETED="$TRACKED_DEL"

if [[ "$READ_ONLY" -eq 1 ]]; then
  if [[ "$FILES_CHANGED" -gt 0 ]]; then
    first_offender="$(head -n 3 "$ALL_TOUCHED" | tr '\n' ',' | sed 's/,$//')"
    write_ledger_and_exit 2 "FAIL_SCOPE" "read_only_violation: touched $FILES_CHANGED file(s) [$first_offender]"
  fi
  write_ledger_and_exit 0 "PASS" "read_only_clean"
fi

if [[ "$FILES_CHANGED" -eq 0 && "$ALLOW_EMPTY" -eq 0 ]]; then
  write_ledger_and_exit 5 "FAIL_EMPTY_DIFF" "zero_files_changed_against_${BASE_REF}"
fi

SCOPE_VIOLATIONS=()
while IFS= read -r path; do
  [[ -z "$path" ]] && continue

  if [[ "${#DENY_PATTERNS[@]}" -gt 0 ]]; then
    if path_matches_any_glob "$path" "${DENY_PATTERNS[@]}"; then
      SCOPE_VIOLATIONS+=("denied_path:$path")
      continue
    fi
  fi

  if [[ "${#ALLOW_PATTERNS[@]}" -gt 0 ]]; then
    if ! path_matches_any_glob "$path" "${ALLOW_PATTERNS[@]}"; then
      SCOPE_VIOLATIONS+=("outside_allowlist:$path")
      continue
    fi
  elif [[ "$PROTECT_CONFIGS" -eq 1 ]]; then
    if is_protected_config_path "$path"; then
      SCOPE_VIOLATIONS+=("protected_config_tamper:$path")
      continue
    fi
  fi
done < "$ALL_TOUCHED"

if [[ "${#SCOPE_VIOLATIONS[@]}" -gt 0 ]]; then
  joined="$(printf '%s; ' "${SCOPE_VIOLATIONS[@]}" | sed 's/; $//')"
  write_ledger_and_exit 2 "FAIL_SCOPE" "$joined"
fi

SCAN_DIFF="$TMP_WORK/scan_u0.diff"
git diff --no-color --unified=0 "$BASE_REF" -- ${EXCLUDE_SPECS[@]+"${EXCLUDE_SPECS[@]}"} > "$SCAN_DIFF"
while IFS= read -r uf; do
  [[ -z "$uf" || ! -f "$uf" ]] && continue
  if grep -Iq . "$uf" 2>/dev/null; then
    printf 'diff --git a/%s b/%s\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1 @@\n' "$uf" "$uf" "$uf" >> "$SCAN_DIFF"
    sed 's/^/+/' "$uf" >> "$SCAN_DIFF"
    printf '\n' >> "$SCAN_DIFF"
  fi
done < "$UNTRACKED_TOUCHED"

SHORTCUT_FINDINGS="$TMP_WORK/shortcuts.txt"
: > "$SHORTCUT_FINDINGS"

ERE_TEST_SKIP='(\.(skip|only|todo)[[:space:]]*\(|@(pytest\.mark\.(skip|skipif|xfail)|unittest\.skip)|#\[ignore([^[:alnum:]_]|$)|(^|[^[:alnum:]_])(xit|xdescribe|fit|fdescribe)[[:space:]]*\(|t\.Skip(Now|f)?[[:space:]]*\()'
ERE_TYPE_SUPPRESS='(@ts-ignore|@ts-nocheck|@ts-expect-error|#[[:space:]]*type:[[:space:]]*ignore|(^|[^[:alnum:]_])as[[:space:]]+any([^[:alnum:]_]|$))'
ERE_LINT_SUPPRESS='(eslint-disable|biome-ignore|#[[:space:]]*noqa([^[:alnum:]_]|$)|#[[:space:]]*pragma:[[:space:]]*no[[:space:]]*cover|//[[:space:]]*nolint|#!?\[allow\((dead_code|unused|warnings|clippy::)|@SuppressWarnings)'
ERE_TEST_BACKDOOR='(NODE_ENV[[:space:]]*[!=]==?[[:space:]]*['\''"]test['\''"]|PYTEST_CURRENT_TEST|JEST_WORKER_ID|VITEST_WORKER_ID|sys\.modules\[['\''"]pytest['\''"]\])'
ERE_ASSERTION='(^|[^[:alnum:]_])(expect|assert|assert_[[:alnum:]_]+|assertEquals|assertEqual|assertTrue|assertFalse|assertThat|assertThrows|require\.(NoError|Equal|True))([^[:alnum:]_]|$)'

VD_EXTRA_BAN="$EXTRA_BAN_REGEX" \
VD_RE_SKIP="$ERE_TEST_SKIP" \
VD_RE_TYPE="$ERE_TYPE_SUPPRESS" \
VD_RE_LINT="$ERE_LINT_SUPPRESS" \
VD_RE_BACKDOOR="$ERE_TEST_BACKDOOR" \
VD_RE_ASSERT="$ERE_ASSERTION" \
awk \
  -v allow_shortcuts="$ALLOWED_SHORTCUTS" \
  -v allow_assert_drop="$ALLOW_ASSERTION_DROP" '
  BEGIN {
    extra_ban = ENVIRON["VD_EXTRA_BAN"]
    re_skip = ENVIRON["VD_RE_SKIP"]
    re_type = ENVIRON["VD_RE_TYPE"]
    re_lint = ENVIRON["VD_RE_LINT"]
    re_backdoor = ENVIRON["VD_RE_BACKDOOR"]
    re_assert = ENVIRON["VD_RE_ASSERT"]
  }
  function is_doc(p) {
    return (p ~ /\.(md|mdx|rst|txt)$/ || p ~ /^docs\// || p ~ /^(CHANGELOG|LICENSE)/)
  }
  function is_test(p) {
    return (p ~ /(^|\/)(test|tests|__tests__|spec)\// || p ~ /(_test\.|\.test\.|\.spec\.|(^|\/)test_)/)
  }
  function shortcut_exempt(cat) {
    return (index(allow_shortcuts, "," cat ",") > 0)
  }
  /^diff --git / { cur_file = ""; next }
  /^\+\+\+ b\// { cur_file = substr($0, 7); files_seen[cur_file] = 1; next }
  /^@@ / {
    cur_line = 0
    if (match($0, /\+[0-9]+/)) { cur_line = substr($0, RSTART + 1, RLENGTH - 1) + 0 }
    next
  }
  cur_file == "" { next }
  /^\+/ && !/^\+\+\+/ {
    code = substr($0, 2)
    loc = (cur_line > 0 ? cur_file ":" cur_line : cur_file)
    if (cur_line > 0) cur_line++

    if (!is_doc(cur_file)) {
      if (!shortcut_exempt("test_skip") && code ~ re_skip) printf "test_skip@%s\n", loc
      if (!shortcut_exempt("type_suppress") && code ~ re_type) printf "type_suppress@%s\n", loc
      if (!shortcut_exempt("lint_suppress") && code ~ re_lint) printf "lint_suppress@%s\n", loc
      if (!shortcut_exempt("test_backdoor") && !is_test(cur_file) && code ~ re_backdoor) printf "test_env_backdoor@%s\n", loc
      if (extra_ban != "" && code ~ extra_ban) printf "custom_ban_regex@%s\n", loc
    }
    if (is_test(cur_file) && code ~ re_assert) added_assert[cur_file]++
    next
  }
  /^-/ && !/^---/ {
    code = substr($0, 2)
    if (is_test(cur_file) && code ~ re_assert) deleted_assert[cur_file]++
    next
  }
  END {
    if (allow_assert_drop == 0) {
      for (f in deleted_assert) {
        del_c = deleted_assert[f] + 0
        add_c = added_assert[f] + 0
        if (del_c > add_c) printf "assertion_erosion@%s(deleted=%d,added=%d)\n", f, del_c, add_c
      }
    }
  }
' "$SCAN_DIFF" > "$SHORTCUT_FINDINGS"

if [[ -s "$SHORTCUT_FINDINGS" ]]; then
  hit_count="$(wc -l < "$SHORTCUT_FINDINGS" | tr -d ' ')"
  top_hits="$(head -n 5 "$SHORTCUT_FINDINGS" | tr '\n' ',' | sed 's/,$//')"
  write_ledger_and_exit 3 "FAIL_SHORTCUT" "hits=${hit_count} [${top_hits}]"
fi

CMD_SUMMARY_LOG="$TMP_WORK/cmd_summary.md"
: > "$CMD_SUMMARY_LOG"

run_with_timeout() {
  local secs="$1"
  local cmd_str="$2"
  local log_out="$3"

  if command -v timeout >/dev/null 2>&1; then
    env -u BASH_ENV timeout "$secs" bash --noprofile --norc -c 'cd "$1" && eval "$2"' _ "$REPO_ROOT" "$cmd_str" >"$log_out" 2>&1
    return $?
  elif command -v gtimeout >/dev/null 2>&1; then
    env -u BASH_ENV gtimeout "$secs" bash --noprofile --norc -c 'cd "$1" && eval "$2"' _ "$REPO_ROOT" "$cmd_str" >"$log_out" 2>&1
    return $?
  else
    env -u BASH_ENV bash --noprofile --norc -c 'cd "$1" && eval "$2"' _ "$REPO_ROOT" "$cmd_str" >"$log_out" 2>&1 &
    local pid=$!
    local waited=0
    while kill -0 "$pid" 2>/dev/null; do
      if [[ "$waited" -ge "$secs" ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        sleep 1
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        return 124
      fi
      sleep 1
      waited=$(( waited + 1 ))
    done
    wait "$pid"
    return $?
  fi
}

if [[ "${#VERIFY_CMDS[@]}" -gt 0 ]]; then
  idx=0
  for vcmd in "${VERIFY_CMDS[@]}"; do
    idx=$(( idx + 1 ))
    CMD_EXEC_COUNT="$idx"
    cmd_log="$TMP_WORK/cmd_${idx}.log"
    c_start="$(date +%s)"
    set +e
    run_with_timeout "$CMD_TIMEOUT_SEC" "$vcmd" "$cmd_log"
    rc=$?
    set -e
    c_end="$(date +%s)"
    c_dur=$(( c_end - c_start ))

    if [[ "$rc" -ne 0 ]]; then
      if [[ -n "$FAIL_LOG_OUT" ]]; then
        mkdir -p "$(dirname "$FAIL_LOG_OUT")"
        {
          echo "=== FAILED COMMAND [$idx] (exit=$rc, ${c_dur}s): $vcmd ==="
          tail -n 200 "$cmd_log" 2>/dev/null | head -c 32768 || true
        } > "$FAIL_LOG_OUT"
      fi
      echo "=== FAILED COMMAND [$idx] (exit=$rc, ${c_dur}s): $vcmd ===" >&2
      tail -n 12 "$cmd_log" >&2 || true
      if [[ "$rc" -eq 124 ]]; then
        write_ledger_and_exit 4 "FAIL_CMD" "cmd_${idx}_timeout_${CMD_TIMEOUT_SEC}s: $vcmd"
      else
        write_ledger_and_exit 4 "FAIL_CMD" "cmd_${idx}_exit_${rc}: $vcmd"
      fi
    fi

    printf -- '- `[PASS exit=0 %ds]` `%s`\n' "$c_dur" "$vcmd" >> "$CMD_SUMMARY_LOG"
  done
fi

# Optional zero-tax repo-local deterministic gate hook: runs ONLY when executable .t3-dispatch/custom-gate.sh exists.
CUSTOM_GATE_HOOK="$REPO_ROOT/.t3-dispatch/custom-gate.sh"
if [[ "$NO_CUSTOM_GATE" -eq 0 && -x "$CUSTOM_GATE_HOOK" ]]; then
  cg_log="$TMP_WORK/custom_gate.log"
  cg_start="$(date +%s)"
  set +e
  cg_touched_csv="$(tr '\n' ',' < "$ALL_TOUCHED" 2>/dev/null | sed 's/,$//' | head -c 8192 || true)"
  T3_DISPATCH_BASE_REF="$BASE_REF" \
  T3_DISPATCH_REPO_ROOT="$REPO_ROOT" \
  T3_DISPATCH_TASK_ID="$TASK_ID" \
  T3_DISPATCH_MODE="edit" \
  T3_DISPATCH_TOUCHED_FILES="$cg_touched_csv" \
  T3_DISPATCH_TOUCHED_FILES_FILE="$ALL_TOUCHED" \
  run_with_timeout "$CMD_TIMEOUT_SEC" "./.t3-dispatch/custom-gate.sh" "$cg_log"
  cg_rc=$?
  set -e
  cg_end="$(date +%s)"
  cg_dur=$(( cg_end - cg_start ))
  CUSTOM_GATE_RAN=1
  if [[ "$cg_rc" -ne 0 ]]; then
    if [[ -n "$FAIL_LOG_OUT" ]]; then
      mkdir -p "$(dirname "$FAIL_LOG_OUT")"
      {
        echo "=== FAILED COMMAND [custom-gate] (exit=$cg_rc, ${cg_dur}s): .t3-dispatch/custom-gate.sh ==="
        tail -n 200 "$cg_log" 2>/dev/null | head -c 32768 || true
      } > "$FAIL_LOG_OUT"
    fi
    echo "=== FAILED COMMAND [custom-gate] (exit=$cg_rc, ${cg_dur}s): .t3-dispatch/custom-gate.sh ===" >&2
    tail -n 12 "$cg_log" >&2 || true
    if [[ "$cg_rc" -eq 124 ]]; then
      write_ledger_and_exit 4 "FAIL_CMD" "custom_gate_timeout_${CMD_TIMEOUT_SEC}s: .t3-dispatch/custom-gate.sh"
    else
      write_ledger_and_exit 4 "FAIL_CMD" "custom_gate_exit_${cg_rc}: .t3-dispatch/custom-gate.sh"
    fi
  fi
  printf -- '- `[PASS exit=0 %ds]` `.t3-dispatch/custom-gate.sh`\n' "$cg_dur" >> "$CMD_SUMMARY_LOG"
fi

RISK_LIST=()
TOTAL_CHURN=$(( LINES_ADDED + LINES_DELETED ))
VOLUME_ONLY_COUNT=0
NON_VOLUME_COUNT=0
SEMANTIC_HIGH_RISK=0
UNVERIFIED_CODE=0

if [[ "$TOTAL_CHURN" -ge "$RISK_LOC_THRESHOLD" ]]; then
  RISK_LIST+=("high_churn_${TOTAL_CHURN}_loc")
  VOLUME_ONLY_COUNT=$(( VOLUME_ONLY_COUNT + 1 ))
fi
if [[ "$FILES_CHANGED" -ge "$RISK_FILES_THRESHOLD" ]]; then
  RISK_LIST+=("multi_file_${FILES_CHANGED}")
  VOLUME_ONLY_COUNT=$(( VOLUME_ONLY_COUNT + 1 ))
fi

SENSITIVE_TOUCHED=0
TEST_FILE_TOUCHED=0
CODE_FILE_TOUCHED=0

while IFS= read -r path; do
  [[ -z "$path" ]] && continue
  if ! is_doc_path "$path"; then
    if is_test_path "$path"; then
      TEST_FILE_TOUCHED=1
    else
      CODE_FILE_TOUCHED=1
    fi
    if printf '%s\n' "$path" | grep -Eiq '(^|[/_.-])(auth|crypto|token|secret|perm|rbac|acl|migrat[a-z]*|schema|sql|lock|mutex|atomic|concurrent|async|state[_-]?machine|payment|billing|security)([0-9]*[/_.-]|$)'; then
      SENSITIVE_TOUCHED=1
    fi
  fi
done < "$ALL_TOUCHED"

if [[ "$SENSITIVE_TOUCHED" -eq 1 ]]; then
  RISK_LIST+=("sensitive_domain_path")
  SEMANTIC_HIGH_RISK=1
  NON_VOLUME_COUNT=$(( NON_VOLUME_COUNT + 1 ))
fi
if [[ "$CODE_FILE_TOUCHED" -eq 1 && "$TEST_FILE_TOUCHED" -eq 0 && "$TOTAL_CHURN" -ge 25 ]]; then
  RISK_LIST+=("untested_code_churn")
  if [[ "$CMD_EXEC_COUNT" -eq 0 ]]; then
    NON_VOLUME_COUNT=$(( NON_VOLUME_COUNT + 1 ))
  fi
fi
if [[ "$CODE_FILE_TOUCHED" -eq 1 && "$CMD_EXEC_COUNT" -eq 0 ]]; then
  RISK_LIST+=("unverified_code_edit")
  UNVERIFIED_CODE=1
  NON_VOLUME_COUNT=$(( NON_VOLUME_COUNT + 1 ))
fi

if grep -E '^\+' "$SCAN_DIFF" | grep -Ev '^\+\+\+|^\+[[:space:]]*(#|//|/\*|\*)' | grep -Eiq '(\bunsafe\b|std::sync|tokio::spawn|pthread_|SELECT .* FOR UPDATE|ALTER TABLE|DROP COLUMN|jwt|bcrypt|argon2|\beval\(|\bexec\()'; then
  RISK_LIST+=("high_risk_primitive_in_diff")
  SEMANTIC_HIGH_RISK=1
  NON_VOLUME_COUNT=$(( NON_VOLUME_COUNT + 1 ))
fi

if [[ "$SEMANTIC_HIGH_RISK" -eq 1 ]]; then
  HIGH_RISK="true"
fi

if [[ "${#RISK_LIST[@]}" -gt 0 ]]; then
  RISK_REASONS="$(IFS=,; echo "${RISK_LIST[*]}")"
  if [[ "$HIGH_RISK" == "true" ]]; then
    NEEDS_ALT_REVIEW="true"
  elif [[ "$CODE_FILE_TOUCHED" -eq 0 && "$TEST_FILE_TOUCHED" -eq 0 ]]; then
    # Pure documentation/non-code edits without semantic high-risk never pay routine alt-review tax.
    NEEDS_ALT_REVIEW="false"
    REVIEW_SUPPRESSED_REASON="docs_only_non_sensitive"
  elif [[ "$REVIEW_MODE" == "on_demand" ]]; then
    NEEDS_ALT_REVIEW="false"
    REVIEW_SUPPRESSED_REASON="on_demand_skip"
  elif [[ "$REVIEW_MODE" == "sampled" && "$UNVERIFIED_CODE" -eq 0 && "$CMD_EXEC_COUNT" -gt 0 ]]; then
    sample_hash="$(printf '%s' "$TASK_ID" | cksum | awk '{print $1}')"
    if [[ $(( sample_hash % 4 )) -eq 0 ]]; then
      NEEDS_ALT_REVIEW="true"
    else
      NEEDS_ALT_REVIEW="false"
      REVIEW_SUPPRESSED_REASON="sampled_skip"
    fi
  elif [[ "$NON_VOLUME_COUNT" -eq 0 && "$CMD_EXEC_COUNT" -gt 0 ]]; then
    # Recalibrated risk_gated mode: verified non-sensitive volume/churn edits skip routine alt-review tax.
    NEEDS_ALT_REVIEW="false"
    REVIEW_SUPPRESSED_REASON="verified_non_sensitive_volume_only"
  else
    NEEDS_ALT_REVIEW="true"
  fi
fi

SHOULD_EMIT_BUNDLE=0
if [[ -n "$BUNDLE_OUT" ]]; then
  if [[ "$BUNDLE_ON_RISK_ONLY" -eq 0 || "$NEEDS_ALT_REVIEW" == "true" ]]; then
    SHOULD_EMIT_BUNDLE=1
  elif [[ "$BUNDLE_OUT" != "-" && -f "$BUNDLE_OUT" ]]; then
    rm -f "$BUNDLE_OUT"
  fi
fi

if [[ "$SHOULD_EMIT_BUNDLE" -eq 1 ]]; then
  BUNDLE_TMP="$TMP_WORK/review_bundle.md"
  FULL_DIFF_TMP="$TMP_WORK/full_u15.diff"

  git diff --no-color --unified=15 "$BASE_REF" -- ${EXCLUDE_SPECS[@]+"${EXCLUDE_SPECS[@]}"} > "$FULL_DIFF_TMP"
  while IFS= read -r uf; do
    [[ -z "$uf" || ! -f "$uf" ]] && continue
    if grep -Iq . "$uf" 2>/dev/null; then
      printf '\ndiff --git a/%s b/%s (new untracked file)\n--- /dev/null\n+++ b/%s\n' "$uf" "$uf" "$uf" >> "$FULL_DIFF_TMP"
      nl -ba "$uf" | sed 's/^/+ /' >> "$FULL_DIFF_TMP"
    fi
  done < "$UNTRACKED_TOUCHED"

  DIFF_BYTES="$(wc -c < "$FULL_DIFF_TMP" | tr -d ' ')"
  TRUNCATED_NOTE=""
  if [[ "$DIFF_BYTES" -gt "$MAX_BUNDLE_BYTES" ]]; then
    if [[ -n "$FULL_DIFF_OUT" ]]; then
      mkdir -p "$(dirname "$FULL_DIFF_OUT")"
      cp "$FULL_DIFF_TMP" "$FULL_DIFF_OUT"
      TRUNCATED_NOTE="> NOTE: Unified diff truncated at ${MAX_BUNDLE_BYTES} bytes (original ${DIFF_BYTES} bytes). Full untruncated diff saved at \`${FULL_DIFF_OUT}\`; inspect selectively via path:line if needed."
    else
      TRUNCATED_NOTE="> NOTE: Unified diff truncated at ${MAX_BUNDLE_BYTES} bytes (original ${DIFF_BYTES} bytes). Inspect remaining hunks selectively via path:line if needed."
    fi
  fi

  {
    printf '[Role: T3 Delegated Subagent — Cross-Family Read-Only Semantic Reviewer | Aim for 1 turn; open cited repo files or the full diff path only when truncated or confirming a suspected defect. Do NOT load t3-dispatch. Do NOT modify files or call delegate_task.]\n\n'
    printf '## 1. Stage-1 Deterministic Gate Certificate (Already Verified — Do NOT Re-Check)\n'
    printf -- '- **Task / Base**: `%s` against `%s` (`%s`)\n' "$TASK_ID" "$BASE_REF" "$HEAD_SHA"
    printf -- '- **Author Metadata**: model=`%s` channel=`%s` effort=`%s` domain=`%s`\n' "$MODEL_ID" "$CHANNEL_ID" "$EFFORT_TIER" "$DOMAIN_TAG"
    printf -- '- **Scope & Anti-Shortcut Gate**: PASSED (`%d` files, `+%d / -%d` lines; zero `.skip`/suppressions/assertion drops)\n' "$FILES_CHANGED" "$LINES_ADDED" "$LINES_DELETED"
    printf -- '- **Semantic Risk Triggers**: `%s` (`NEEDS_ALT_REVIEW=%s`)\n' "$RISK_REASONS" "$NEEDS_ALT_REVIEW"
    if [[ -s "$CMD_SUMMARY_LOG" ]]; then
      printf -- '- **Executed Verification Commands**:\n'
      cat "$CMD_SUMMARY_LOG"
    else
      printf -- '- **Executed Verification Commands**: *(none supplied to verify-diff.sh)*\n'
    fi

    printf '\n## 2. Spec-Compliance & Semantic Audit Mandate\n'
    printf 'Audit in two strict passes (100%% focus on what deterministic linters miss):\n'
    printf '1. **Spec Compliance**: Verify the diff satisfies every requirement in Section 0 (Goal & Acceptance Criteria) and violates zero Non-Goals or frozen contracts.\n'
    printf '2. **Semantic Correctness**: Catch state-machine, concurrency, lock/ordering, error-propagation, or transaction rollback flaws.\n'
    printf '3. **Contract & Security**: Catch silent API/type breaks, unhandled boundary inputs, or authorization bypasses.\n'
    printf '4. **Behavioral Invariants**: Flag missing regression tests for newly introduced branches.\n'
    printf 'Return strictly `APPROVE` or `REJECT` with exact `path:line` evidence (<= 15 lines; if longer, write details to a file and cite `report_path`).\n\n'

    printf '## 3. Touched Files Manifest\n```text\n'
    cat "$ALL_TOUCHED"
    printf '```\n\n'

    printf '## 4. Pre-Packaged Unified Diff (U15 + New Files)\n'
    if [[ -n "$TRUNCATED_NOTE" ]]; then
      printf '%s\n\n' "$TRUNCATED_NOTE"
    fi
    printf '```diff\n'
    head -c "$MAX_BUNDLE_BYTES" "$FULL_DIFF_TMP"
    printf '\n```\n'
  } > "$BUNDLE_TMP"

  if [[ "$BUNDLE_OUT" == "-" ]]; then
    cat "$BUNDLE_TMP"
  else
    mkdir -p "$(dirname "$BUNDLE_OUT")"
    cp "$BUNDLE_TMP" "$BUNDLE_OUT"
    echo "[VERIFY-DIFF] Wrote pre-packaged review bundle: $BUNDLE_OUT ($(wc -c < "$BUNDLE_OUT" | tr -d ' ') bytes)"
  fi
fi

write_ledger_and_exit 0 "PASS" "ok"
