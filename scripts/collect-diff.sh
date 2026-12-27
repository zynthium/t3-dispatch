#!/usr/bin/env bash
# t3-dispatch (T3 Code Exclusive) — Dual-Cadence Signal Collector & Empirical Telemetry Aggregator
# Supports:
#   --daily           Zero-noise 24h channel price/catalog delta, promo expiry & anomaly pulse
#   --weekly          7-day outcomes.jsonl win-rate matrix, TTL quirk audit, inbox digest & search queries
#   --ack-snapshot    Promote latest fetched catalog snapshots to acknowledged baseline after review
#
# Dependencies: bash (3.2+), python3 (3.8+ stdlib only, zero pip packages), optional curl for HTTP catalogs.
#
# Exit Codes:
#   0   Success (in --daily mode without --exit-code-on-delta, prints "NO_DELTA" when quiet)
#   10  Actionable delta/alert detected (only when --exit-code-on-delta is passed)
#   1   Invalid arguments or runtime error

set -euo pipefail

MODE="daily"
ACK_SNAPSHOT=0
EXIT_CODE_ON_DELTA=0
BOOTSTRAP_DIFF=0
QUIET=0

STATE_DIR="${T3_DISPATCH_STATE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/t3-dispatch}"
LEDGER_PATH=""
CHANNELS_FILE=""
QUIRKS_PATH=""
PROMPTS_FILE=""
INBOX_DIR=""
CACHE_DIR=""
OUT_FILE=""
NOW_ISO=""
WINDOW_HOURS=""

PRICE_THRESHOLD_PCT="5.0"
FAIL_THRESHOLD_PCT="25.0"
THROTTLE_THRESHOLD_PCT="20.0"
WARN_EXPIRY_HOURS=""
EXTRA_CATALOGS=()

usage() {
  cat <<'EOF'
Usage: collect-diff.sh [mode] [options]

Modes:
  --daily                         Run 24h zero-noise pulse (default; prints NO_DELTA if quiet)
  --weekly                        Run 7-day empirical win-rate, TTL quirk & inbox audit
  --ack-snapshot                  Advance baseline catalog snapshots to latest fetched state

Paths & Overrides:
  --state-dir <dir>               Base config/state dir (default: ~/.config/t3-dispatch)
  --ledger <path>                 Custom outcomes.jsonl path
  --channels <path>               Custom channels.toml path
  --quirks <path>                 Custom quirks.toml file or quirks/ directory
  --prompts <path>                Custom model-prompts.toml file
  --inbox <dir>                   Custom inbox/ directory
  --catalog <id>=<url_or_file>    Ad-hoc catalog source override (repeatable; supports https:// or file://)
  --out <path>                    Write rendered Markdown digest to file in addition to stdout

Thresholds & Testing:
  --window-hours <hours>          Override lookback window (default: 24 for --daily, 168 for --weekly)
  --warn-expiry-hours <hours>     TTL expiry warning horizon (default: 24 for --daily, 168 for --weekly)
  --price-threshold <pct>         Minimum % price shift to report (default: 5.0)
  --fail-threshold <pct>          Failure-rate % threshold for anomaly alert (default: 25.0)
  --throttle-threshold <pct>      HTTP 429 rate % threshold for throttle alert (default: 20.0)
  --diff-on-bootstrap             Emit full catalog listing on first snapshot instead of silent seed
  --exit-code-on-delta            Exit with code 10 whenever actionable delta/alert is present
  --now <ISO-8601-UTC>            Pin reference clock (e.g. 2026-12-16T06:00:00Z) for deterministic tests
  --quiet                         Suppress "NO_DELTA" stdout line when quiet
  -h, --help                      Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --daily) MODE="daily"; shift ;;
    --weekly) MODE="weekly"; shift ;;
    --ack-snapshot) ACK_SNAPSHOT=1; shift ;;
    --state-dir) STATE_DIR="${2:?Missing value for --state-dir}"; shift 2 ;;
    --ledger) LEDGER_PATH="${2:?Missing value for --ledger}"; shift 2 ;;
    --channels) CHANNELS_FILE="${2:?Missing value for --channels}"; shift 2 ;;
    --quirks) QUIRKS_PATH="${2:?Missing value for --quirks}"; shift 2 ;;
    --prompts) PROMPTS_FILE="${2:?Missing value for --prompts}"; shift 2 ;;
    --inbox) INBOX_DIR="${2:?Missing value for --inbox}"; shift 2 ;;
    --catalog) EXTRA_CATALOGS+=("${2:?Missing id=url for --catalog}"); shift 2 ;;
    --out) OUT_FILE="${2:?Missing value for --out}"; shift 2 ;;
    --window-hours) WINDOW_HOURS="${2:?Missing hours}"; shift 2 ;;
    --warn-expiry-hours) WARN_EXPIRY_HOURS="${2:?Missing hours}"; shift 2 ;;
    --price-threshold) PRICE_THRESHOLD_PCT="${2:?Missing pct}"; shift 2 ;;
    --fail-threshold) FAIL_THRESHOLD_PCT="${2:?Missing pct}"; shift 2 ;;
    --throttle-threshold) THROTTLE_THRESHOLD_PCT="${2:?Missing pct}"; shift 2 ;;
    --diff-on-bootstrap) BOOTSTRAP_DIFF=1; shift ;;
    --exit-code-on-delta) EXIT_CODE_ON_DELTA=1; shift ;;
    --now) NOW_ISO="${2:?Missing ISO timestamp}"; shift 2 ;;
    --quiet) QUIET=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: python3 (stdlib) is required by collect-diff.sh." >&2
  exit 1
fi

LEDGER_PATH="${LEDGER_PATH:-$STATE_DIR/telemetry/outcomes.jsonl}"
CHANNELS_FILE="${CHANNELS_FILE:-$STATE_DIR/channels.toml}"
if [[ -z "$QUIRKS_PATH" ]]; then
  if [[ -d "$STATE_DIR/quirks" ]]; then
    QUIRKS_PATH="$STATE_DIR/quirks"
  else
    QUIRKS_PATH="$STATE_DIR/quirks.toml"
  fi
fi
PROMPTS_FILE="${PROMPTS_FILE:-$STATE_DIR/model-prompts.toml}"
INBOX_DIR="${INBOX_DIR:-$STATE_DIR/inbox}"
CACHE_DIR="$STATE_DIR/cache"

if [[ -z "$WINDOW_HOURS" ]]; then
  if [[ "$MODE" == "weekly" ]]; then
    WINDOW_HOURS="168"
  else
    WINDOW_HOURS="24"
  fi
fi

if [[ -z "$WARN_EXPIRY_HOURS" ]]; then
  if [[ "$MODE" == "weekly" ]]; then
    WARN_EXPIRY_HOURS="168"
  else
    WARN_EXPIRY_HOURS="24"
  fi
fi

mkdir -p "$CACHE_DIR"

EXTRA_CATALOGS_JOINED=""
if [[ "${#EXTRA_CATALOGS[@]}" -gt 0 ]]; then
  EXTRA_CATALOGS_JOINED="$(printf '%s\n' "${EXTRA_CATALOGS[@]}")"
fi

export CD_MODE="$MODE"
export CD_ACK_SNAPSHOT="$ACK_SNAPSHOT"
export CD_EXIT_ON_DELTA="$EXIT_CODE_ON_DELTA"
export CD_BOOTSTRAP_DIFF="$BOOTSTRAP_DIFF"
export CD_QUIET="$QUIET"
export CD_STATE_DIR="$STATE_DIR"
export CD_LEDGER_PATH="$LEDGER_PATH"
export CD_CHANNELS_FILE="$CHANNELS_FILE"
export CD_QUIRKS_PATH="$QUIRKS_PATH"
export CD_PROMPTS_FILE="$PROMPTS_FILE"
export CD_INBOX_DIR="$INBOX_DIR"
export CD_CACHE_DIR="$CACHE_DIR"
export CD_OUT_FILE="$OUT_FILE"
export CD_NOW_ISO="$NOW_ISO"
export CD_WINDOW_HOURS="$WINDOW_HOURS"
export CD_WARN_EXPIRY_HOURS="$WARN_EXPIRY_HOURS"
export CD_PRICE_PCT="$PRICE_THRESHOLD_PCT"
export CD_FAIL_PCT="$FAIL_THRESHOLD_PCT"
export CD_THROTTLE_PCT="$THROTTLE_THRESHOLD_PCT"
export CD_EXTRA_CATALOGS="$EXTRA_CATALOGS_JOINED"

python3 - <<'PYEOF'
import datetime
import fnmatch
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.request
from collections import defaultdict

# ---------------------------------------------------------------------------
# 1. Minimal Zero-Dependency TOML Parser (uses Python 3.11+ tomllib if present,
#    falls back to built-in parser supporting top-level keys, [table], [[aot]])
# ---------------------------------------------------------------------------
try:
    import tomllib  # Python 3.11+

    def load_toml_file(path):
        with open(path, "rb") as f:
            return tomllib.load(f)
except ImportError:
    def _strip_toml_comment(line):
        in_str = False
        quote_ch = ""
        escaped = False
        for i, ch in enumerate(line):
            if in_str:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == quote_ch:
                    in_str = False
            else:
                if ch in ('"', "'"):
                    in_str = True
                    quote_ch = ch
                elif ch == "#":
                    return line[:i]
        return line

    def _parse_toml_val(raw):
        s = raw.strip()
        if not s:
            return ""
        if (s.startswith('"') and s.endswith('"')) or (s.startswith("'") and s.endswith("'")):
            if s.startswith("'"):
                return s[1:-1]
            return re.sub(
                r'\\(u[0-9a-fA-F]{4}|U[0-9a-fA-F]{8}|[btnfr"\\])',
                lambda m: (
                    chr(int(m.group(1)[1:], 16))
                    if m.group(1)[0] in ("u", "U")
                    else {"b": "\b", "t": "\t", "n": "\n", "f": "\f", "r": "\r", '"': '"', "\\": "\\"}[m.group(1)]
                ),
                s[1:-1],
            )
        if s.lower() == "true":
            return True
        if s.lower() == "false":
            return False
        if s.startswith("[") and s.endswith("]"):
            inner = s[1:-1].strip()
            if not inner:
                return []
            parts, cur, in_q, q_ch = [], [], False, ""
            for ch in inner:
                if in_q:
                    cur.append(ch)
                    if ch == q_ch:
                        in_q = False
                else:
                    if ch in ('"', "'"):
                        in_q = True
                        q_ch = ch
                        cur.append(ch)
                    elif ch == ",":
                        parts.append("".join(cur).strip())
                        cur = []
                    else:
                        cur.append(ch)
            if cur:
                parts.append("".join(cur).strip())
            return [_parse_toml_val(p) for p in parts if p]
        if re.match(r"^[+-]?\d+$", s):
            return int(s)
        if re.match(r"^[+-]?(\d+\.\d*|\.\d+)([eE][+-]?\d+)?$", s):
            return float(s)
        return s

    def load_toml_file(path):
        root = {}
        target = root
        with open(path, "r", encoding="utf-8") as f:
            lines = f.readlines()
        i = 0
        while i < len(lines):
            line = _strip_toml_comment(lines[i]).strip()
            i += 1
            if not line:
                continue
            if line.startswith("[[") and line.endswith("]]"):
                key = line[2:-2].strip()
                arr = root.setdefault(key, [])
                obj = {}
                arr.append(obj)
                target = obj
                continue
            if line.startswith("[") and line.endswith("]"):
                key = line[1:-1].strip()
                target = root.setdefault(key, {})
                continue
            if "=" in line:
                k, v = line.split("=", 1)
                k = k.strip()
                v = v.strip()
                while v.startswith("[") and not v.endswith("]") and i < len(lines):
                    nxt = _strip_toml_comment(lines[i]).strip()
                    i += 1
                    v += " " + nxt
                target[k] = _parse_toml_val(v)
        return root


# ---------------------------------------------------------------------------
# 2. Time & Environment Helpers
# ---------------------------------------------------------------------------
def parse_iso_utc(s):
    if not s or not isinstance(s, str):
        return None
    txt = s.strip()
    if not txt:
        return None
    try:
        if re.match(r"^\d{4}-\d{2}-\d{2}$", txt):
            dt = datetime.datetime.strptime(txt, "%Y-%m-%d")
            return dt.replace(tzinfo=datetime.timezone.utc)
        if txt.endswith("Z"):
            txt = txt[:-1] + "+00:00"
        dt = datetime.datetime.fromisoformat(txt)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        return dt.astimezone(datetime.timezone.utc)
    except ValueError:
        return None


MODE = os.environ["CD_MODE"]
ACK_SNAPSHOT = os.environ["CD_ACK_SNAPSHOT"] == "1"
EXIT_ON_DELTA = os.environ["CD_EXIT_ON_DELTA"] == "1"
BOOTSTRAP_DIFF = os.environ["CD_BOOTSTRAP_DIFF"] == "1"
QUIET = os.environ["CD_QUIET"] == "1"

CACHE_DIR = os.environ["CD_CACHE_DIR"]
LEDGER_PATH = os.environ["CD_LEDGER_PATH"]
CHANNELS_FILE = os.environ["CD_CHANNELS_FILE"]
QUIRKS_PATH = os.environ["CD_QUIRKS_PATH"]
PROMPTS_FILE = os.environ.get("CD_PROMPTS_FILE", "")
STATE_DIR = os.environ.get("CD_STATE_DIR", "")
INBOX_DIR = os.environ["CD_INBOX_DIR"]
OUT_FILE = os.environ["CD_OUT_FILE"]

WINDOW_HOURS = float(os.environ["CD_WINDOW_HOURS"])
WARN_EXPIRY_HOURS = float(os.environ["CD_WARN_EXPIRY_HOURS"])
PRICE_PCT_THRESH = float(os.environ["CD_PRICE_PCT"])
FAIL_PCT_THRESH = float(os.environ["CD_FAIL_PCT"])
THROTTLE_PCT_THRESH = float(os.environ["CD_THROTTLE_PCT"])

now_override = os.environ.get("CD_NOW_ISO", "").strip()
if now_override:
    NOW = parse_iso_utc(now_override)
    if NOW is None:
        sys.stderr.write(f"ERROR: Invalid --now timestamp '{now_override}'\n")
        sys.exit(1)
else:
    NOW = datetime.datetime.now(datetime.timezone.utc)

WINDOW_START = NOW - datetime.timedelta(hours=WINDOW_HOURS)
EXPIRY_HORIZON = NOW + datetime.timedelta(hours=WARN_EXPIRY_HOURS)

# Handle --ack-snapshot immediately
if ACK_SNAPSHOT:
    promoted = 0
    for latest_path in sorted(glob.glob(os.path.join(CACHE_DIR, "latest_*.json"))):
        base_name = os.path.basename(latest_path).replace("latest_", "baseline_", 1)
        dst = os.path.join(CACHE_DIR, base_name)
        shutil.copyfile(latest_path, dst)
        promoted += 1
    print(f"[COLLECT-DIFF] Acknowledged {promoted} catalog snapshot(s) in {CACHE_DIR}")
    sys.exit(0)

# ---------------------------------------------------------------------------
# 3. Load Channels & Quirks Configuration
# ---------------------------------------------------------------------------
DEFAULT_WATCH_REGEX = r"(gemini-(?:[345]|helium)|gpt-[567]|o[345]|codex|claude-(?:sonnet|opus|haiku|fable|[345])|deepseek|qwen|glm|kimi|minimax|grok|neon|carbon|helium|hydrogen|astra|sol|terra)"
watch_pattern = DEFAULT_WATCH_REGEX
channels_cfg = []

if os.path.isfile(CHANNELS_FILE):
    try:
        raw_ch = load_toml_file(CHANNELS_FILE)
        if isinstance(raw_ch.get("watch_pattern"), str) and raw_ch["watch_pattern"].strip():
            watch_pattern = raw_ch["watch_pattern"].strip()
        if isinstance(raw_ch.get("channels"), list):
            channels_cfg.extend(raw_ch["channels"])
    except Exception as exc:
        sys.stderr.write(f"WARN: Failed parsing {CHANNELS_FILE}: {exc}\n")

extra_raw = os.environ.get("CD_EXTRA_CATALOGS", "").strip()
if extra_raw:
    for line in extra_raw.splitlines():
        if "=" not in line:
            sys.stderr.write(f"ERROR: --catalog expects id=url_or_file, got '{line}'\n")
            sys.exit(1)
        cid, curl_val = line.split("=", 1)
        replaced = False
        for c in channels_cfg:
            if c.get("id") == cid.strip():
                c["catalog_url"] = curl_val.strip()
                replaced = True
                break
        if not replaced:
            channels_cfg.append({"id": cid.strip(), "catalog_url": curl_val.strip(), "status": "healthy"})

watch_re = re.compile(watch_pattern, re.IGNORECASE)

quirks_list = []
if os.path.isdir(QUIRKS_PATH):
    q_files = sorted(glob.glob(os.path.join(QUIRKS_PATH, "*.toml")))
elif os.path.isfile(QUIRKS_PATH):
    q_files = [QUIRKS_PATH]
else:
    q_files = []

for qf in q_files:
    try:
        qdata = load_toml_file(qf)
        items = qdata.get("quirks", [])
        if isinstance(items, list):
            for item in items:
                item["_source_file"] = os.path.basename(qf)
                quirks_list.append(item)
    except Exception as exc:
        sys.stderr.write(f"WARN: Failed parsing quirk file {qf}: {exc}\n")

prompts_list = []
if PROMPTS_FILE and os.path.isfile(PROMPTS_FILE):
    try:
        pdata = load_toml_file(PROMPTS_FILE)
        pitems = pdata.get("prompts", [])
        if isinstance(pitems, list):
            for pitem in pitems:
                pitem["_source_file"] = os.path.basename(PROMPTS_FILE)
                prompts_list.append(pitem)
    except Exception as exc:
        sys.stderr.write(f"WARN: Failed parsing prompts file {PROMPTS_FILE}: {exc}\n")


# ---------------------------------------------------------------------------
# 4. Catalog Fetch, Filter (1.5MB -> <2KB) & Structural Diff
# ---------------------------------------------------------------------------
def to_per_million(val):
    if val is None or val == "":
        return None
    try:
        f = float(val)
    except (ValueError, TypeError):
        return None
    if f < 0:
        return None
    # OpenRouter / LiteLLM report per-token (e.g. 0.0000025 -> $2.50/1M); some APIs report per-1M directly
    if 0 < f < 0.01:
        return round(f * 1_000_000, 4)
    return round(f, 4)


def fetch_raw_json(url_or_path, auth_env=""):
    if url_or_path.startswith("file://"):
        local_p = url_or_path[7:]
        with open(local_p, "r", encoding="utf-8") as f:
            return json.load(f)
    if os.path.isfile(url_or_path):
        with open(url_or_path, "r", encoding="utf-8") as f:
            return json.load(f)

    token = os.environ.get(auth_env, "").strip() if auth_env else ""
    if shutil.which("curl"):
        cmd = ["curl", "-fsSL", "--connect-timeout", "5", "--max-time", "15"]
        if token:
            cmd.extend(["-H", f"Authorization: Bearer {token}"])
        cmd.append(url_or_path)
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            raise RuntimeError(f"curl exit {proc.returncode}: {proc.stderr.strip()[:140]}")
        return json.loads(proc.stdout)
    else:
        headers = {"User-Agent": "t3-dispatch-collector/2.0"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(url_or_path, headers=headers)
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read().decode("utf-8"))


def normalize_catalog(payload, ch_watch_re):
    items = []
    if isinstance(payload, dict):
        if isinstance(payload.get("data"), list):
            items = payload["data"]
        elif isinstance(payload.get("models"), list):
            items = payload["models"]
    elif isinstance(payload, list):
        items = payload

    filtered = {}
    for entry in items:
        if not isinstance(entry, dict):
            continue
        mid = str(entry.get("id") or entry.get("name") or "").strip()
        if not mid or mid.lower().endswith(":batch") or not ch_watch_re.search(mid):
            continue
        ctx = entry.get("context_length") or entry.get("context_window") or entry.get("max_input_tokens") or 0
        try:
            ctx = int(ctx)
        except (ValueError, TypeError):
            ctx = 0

        pricing = entry.get("pricing") if isinstance(entry.get("pricing"), dict) else {}
        in_price = to_per_million(
            pricing.get("prompt")
            if "prompt" in pricing
            else (pricing.get("input") if "input" in pricing else entry.get("input_cost_per_token"))
        )
        out_price = to_per_million(
            pricing.get("completion")
            if "completion" in pricing
            else (pricing.get("output") if "output" in pricing else entry.get("output_cost_per_token"))
        )
        cache_price = to_per_million(pricing.get("input_cache_read"))
        ratio = entry.get("model_ratio")
        if in_price is None and ratio is not None:
            try:
                in_price = round(float(ratio) * 2.0, 4)
            except (ValueError, TypeError):
                pass

        filtered[mid] = {
            "context_length": ctx,
            "input_per_1m": in_price,
            "output_per_1m": out_price,
            "cache_per_1m": cache_price,
        }
    return filtered


catalog_deltas = []
catalog_warnings = []
bootstrapped_channels = []

for ch in channels_cfg:
    cid = str(ch.get("id") or "unnamed").strip()
    status = str(ch.get("status") or "healthy").strip().lower()
    cat_url = str(ch.get("catalog_url") or "").strip()
    if not cat_url or status == "disabled":
        continue

    ch_re = re.compile(ch["watch_pattern"], re.IGNORECASE) if ch.get("watch_pattern") else watch_re
    auth_env = str(ch.get("auth_env") or "").strip()
    try:
        raw_payload = fetch_raw_json(cat_url, auth_env=auth_env)
        norm = normalize_catalog(raw_payload, ch_re)
    except Exception as exc:
        catalog_warnings.append(f"`{cid}` fetch failed ({exc})")
        continue

    safe_cid = re.sub(r"[^a-zA-Z0-9_.-]", "_", cid)
    latest_file = os.path.join(CACHE_DIR, f"latest_{safe_cid}.json")
    baseline_file = os.path.join(CACHE_DIR, f"baseline_{safe_cid}.json")

    with open(latest_file, "w", encoding="utf-8") as f:
        json.dump(norm, f, indent=2, sort_keys=True)

    if not os.path.isfile(baseline_file):
        shutil.copyfile(latest_file, baseline_file)
        bootstrapped_channels.append((cid, len(norm)))
        if BOOTSTRAP_DIFF:
            for mid, spec in sorted(norm.items()):
                catalog_deltas.append(
                    f"[BOOTSTRAP `{cid}`] `{mid}` ctx={spec['context_length']} in=${spec['input_per_1m']}/1M out=${spec['output_per_1m']}/1M"
                )
        continue

    with open(baseline_file, "r", encoding="utf-8") as f:
        old_norm = {k: v for k, v in json.load(f).items() if not str(k).lower().endswith(":batch")}

    all_ids = sorted(set(old_norm.keys()) | set(norm.keys()))
    for mid in all_ids:
        if mid not in old_norm:
            s = norm[mid]
            p_str = f"in=${s['input_per_1m']}/1M out=${s['output_per_1m']}/1M" if s["input_per_1m"] is not None else "price=n/a"
            catalog_deltas.append(f"[NEW_MODEL `{cid}`] `{mid}` (ctx={s['context_length']}, {p_str})")
        elif mid not in norm:
            catalog_deltas.append(f"[REMOVED_MODEL `{cid}`] `{mid}` disappeared from catalog")
        else:
            o = old_norm[mid]
            n = norm[mid]
            if o.get("context_length", 0) != n.get("context_length", 0) and (o.get("context_length") or n.get("context_length")):
                catalog_deltas.append(
                    f"[CONTEXT_SHIFT `{cid}`] `{mid}` context_length `{o.get('context_length')} -> {n.get('context_length')}`"
                )
            for field, label in (("input_per_1m", "input"), ("output_per_1m", "output"), ("cache_per_1m", "cache_read")):
                ov, nv = o.get(field), n.get(field)
                if ov is not None and nv is not None and ov != nv:
                    if ov == 0:
                        pct = 100.0
                    else:
                        pct = ((nv - ov) / ov) * 100.0
                    if abs(pct) >= PRICE_PCT_THRESH:
                        sign = "+" if pct > 0 else ""
                        catalog_deltas.append(
                            f"[PRICE_SHIFT `{cid}`] `{mid}` {label} `${ov} -> ${nv}/1M` ({sign}{pct:.1f}%)"
                        )


# ---------------------------------------------------------------------------
# 5. Channel Promo / Cooldown & Quirk TTL Lifecycle Audit
# ---------------------------------------------------------------------------
channel_expiry_alerts = []
for ch in channels_cfg:
    cid = str(ch.get("id") or "unnamed").strip()
    mult = ch.get("cost_multiplier", 1.0)
    for field, tag in (("expires_at", "PROMO_EXPIRY"), ("cooldown_until", "COOLDOWN_END")):
        dt = parse_iso_utc(str(ch.get(field) or ""))
        if dt is None:
            continue
        rem_h = (dt - NOW).total_seconds() / 3600.0
        if rem_h <= 0:
            channel_expiry_alerts.append(
                f"[{tag}_EXPIRED] channel=`{cid}` (multiplier={mult}) expired {-rem_h:.1f}h ago ({ch.get(field)})"
            )
        elif dt <= EXPIRY_HORIZON:
            channel_expiry_alerts.append(
                f"[{tag}_SOON] channel=`{cid}` (multiplier={mult}) expires in {rem_h:.1f}h ({ch.get(field)})"
            )

quirk_ttl_alerts = []
brief_quirks_by_model = defaultdict(list)

for q in quirks_list:
    qid = str(q.get("id") or "unnamed-quirk")
    qmodel = str(q.get("model") or "unknown")
    qstatus = str(q.get("status") or "trial").lower()
    qlever = str(q.get("lever") or "brief").lower()
    qrule = str(q.get("rule") or "").strip()

    if qstatus in ("expired", "rejected", "disabled"):
        continue

    if qlever == "brief" and qrule:
        brief_quirks_by_model[qmodel].append((qid, qrule))

    exp_dt = parse_iso_utc(str(q.get("expires_at") or ""))
    if exp_dt is None and q.get("created_at") and q.get("ttl_days"):
        c_dt = parse_iso_utc(str(q.get("created_at")))
        if c_dt is not None:
            exp_dt = c_dt + datetime.timedelta(days=float(q["ttl_days"]))

    if exp_dt is not None:
        rem_h = (exp_dt - NOW).total_seconds() / 3600.0
        if rem_h <= 0:
            quirk_ttl_alerts.append(("quirk", qid, qmodel, qstatus, qlever, f"EXPIRED {-rem_h:.1f}h ago"))
        elif exp_dt <= EXPIRY_HORIZON:
            quirk_ttl_alerts.append(("quirk", qid, qmodel, qstatus, qlever, f"EXPIRES in {rem_h:.1f}h"))

active_prompt_rules = []
for p in prompts_list:
    pid = str(p.get("id") or p.get("target") or "unnamed-prompt")
    ptarget = str(p.get("target") or "unknown")
    pstatus = str(p.get("status") or "active").lower()
    if pstatus in ("expired", "rejected", "disabled"):
        continue
    ep = str(p.get("edit_prompt") or "").strip()
    if ep:
        active_prompt_rules.append((pid, ptarget, ep))
    exp_dt = parse_iso_utc(str(p.get("expires_at") or ""))
    if exp_dt is None and p.get("created_at") and p.get("ttl_days"):
        c_dt = parse_iso_utc(str(p.get("created_at")))
        if c_dt is not None:
            exp_dt = c_dt + datetime.timedelta(days=float(p["ttl_days"]))
    if exp_dt is not None:
        rem_h = (exp_dt - NOW).total_seconds() / 3600.0
        if rem_h <= 0:
            quirk_ttl_alerts.append(("prompt", pid, ptarget, pstatus, "brief", f"EXPIRED {-rem_h:.1f}h ago"))
        elif exp_dt <= EXPIRY_HORIZON:
            quirk_ttl_alerts.append(("prompt", pid, ptarget, pstatus, "brief", f"EXPIRES in {rem_h:.1f}h"))

def _prompt_matches_model(target, model_id):
    t = str(target or "").strip()
    m = str(model_id or "").strip()
    if not t or not m or ":" not in t:
        return False
    _prov, pat = t.split(":", 1)
    if pat == "*":
        return False
    return fnmatch.fnmatchcase(m, pat) or fnmatch.fnmatchcase(m.split("/")[-1], pat)

quirk_budget_alerts = []
for qmodel, entries in sorted(brief_quirks_by_model.items()):
    merged_entries = list(entries)
    for pid, ptarget, ep in active_prompt_rules:
        if _prompt_matches_model(ptarget, qmodel):
            merged_entries.append((f"prompt:{pid}", ep))
    rule_count = len(merged_entries)
    word_count = sum(len(r.split()) for _, r in merged_entries)
    if rule_count > 4 or word_count > 120:
        quirk_budget_alerts.append(
            f"`{qmodel}` brief guardrail budget exceeded: {rule_count}/4 rules, {word_count}/120 words"
        )


# ---------------------------------------------------------------------------
# 6. Parse & Aggregate Local 1st-Party Ledger (outcomes.jsonl)
# ---------------------------------------------------------------------------
records_in_window = []
corrupt_lines = 0

if os.path.isfile(LEDGER_PATH):
    with open(LEDGER_PATH, "r", encoding="utf-8") as f:
        for raw_line in f:
            line = raw_line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                corrupt_lines += 1
                continue
            ts_dt = parse_iso_utc(obj.get("ts", ""))
            if ts_dt is None:
                continue
            if WINDOW_START <= ts_dt <= NOW + datetime.timedelta(minutes=5):
                obj["_dt"] = ts_dt
                records_in_window.append(obj)

records_in_window.sort(key=lambda r: r["_dt"])

# Group by (model, channel) for channel reliability & downgrade isolation
mc_stats = defaultdict(lambda: {
    "runs": 0, "passes": 0, "fails": 0, "429_runs": 0, "429_total": 0,
    "consec_shortcut_or_scope": 0, "max_consec_bad": 0, "reasons": defaultdict(int),
    "dur_sum": 0, "worker_elapsed_sum": 0, "worker_elapsed_cnt": 0,
    "first_pass_runs": 0, "first_pass_passes": 0,
})

# Group by (model, domain, effort) for weekly empirical win-rate matrix
mde_stats = defaultdict(lambda: {
    "runs": 0, "passes": 0, "scope_fails": 0, "shortcut_fails": 0,
    "cmd_fails": 0, "empty_fails": 0, "turns_sum": 0, "alt_rev": 0,
    "first_pass_runs": 0, "first_pass_passes": 0,
    "worker_elapsed_sum": 0, "worker_elapsed_cnt": 0,
    "shortcut_cats": defaultdict(int)
})

# P1 #8: Full-stack Unhobbling & weekly orchestration-tax counters
SEMANTIC_HIGH_RISK_TRIGGERS = ("sensitive_domain_path", "high_risk_primitive_in_diff")
me_stats = defaultdict(lambda: {
    "runs": 0, "passes": 0, "first_pass_runs": 0, "first_pass_passes": 0,
    "worker_elapsed_sum": 0, "worker_elapsed_cnt": 0,
})
model_mode_stats = defaultdict(lambda: {
    "edit_runs": 0, "edit_passes": 0, "edit_shortcut": 0, "edit_scope": 0, "edit_cmd": 0,
    "ro_runs": 0, "ro_passes": 0, "ro_scope": 0,
})
ro_scope_events = []  # (ts_dt, detail_key, model) to spot concurrent dirty-worktree collisions

def _find_completed_audit_dt(state_dir):
    if not state_dir:
        return None
    pdir = os.path.join(state_dir, "proposals")
    if not os.path.isdir(pdir):
        return None
    in_window_dts = []
    for p in glob.glob(os.path.join(pdir, "*.md")):
        bname = os.path.basename(p)
        m = re.match(r"(\d{4}-\d{2}-\d{2})-", bname)
        if not m:
            continue
        is_completed = bname.endswith("-weekly-healthy.md")
        if not is_completed and bname.endswith("-proposal.md"):
            try:
                with open(p, "r", encoding="utf-8", errors="replace") as pf:
                    is_completed = "\n## Applied " in pf.read()
            except OSError:
                is_completed = False
        if not is_completed:
            continue
        dt = parse_iso_utc(m.group(1))
        if dt is not None and WINDOW_START < dt < NOW:
            in_window_dts.append(dt)
    return max(in_window_dts) if in_window_dts else None

last_audit_dt = _find_completed_audit_dt(STATE_DIR)
has_in_window_audit = bool(last_audit_dt and WINDOW_START < last_audit_dt < NOW)
pre_post_stats = defaultdict(lambda: {"pre": [0, 0, 0], "post": [0, 0, 0]})  # [runs, passes, shortcuts]

weekly_tax = {
    "edit_runs": 0, "edit_passes": 0, "edit_alt_rev": 0, "edit_high_risk": 0,
    "edit_cmd0": 0, "token_runs": 0, "cost_runs": 0, "input_tokens": 0, "output_tokens": 0, "cost_usd": 0.0,
}

# Per-model chain unit economics (root_task_id -> attempts/passed)
model_chains = defaultdict(dict)
model_overall_pass_rate = {}
model_channel_rates = defaultdict(dict)

for rec in records_in_window:
    model = str(rec.get("model") or "unknown")
    channel = str(rec.get("channel") or "default")
    effort = str(rec.get("effort") or "unspecified")
    domain = str(rec.get("domain") or "general")
    stage1 = str(rec.get("stage1") or "UNKNOWN")
    detail = str(rec.get("detail") or "")
    h429 = int(rec.get("http_429") or 0)
    turns = int(rec.get("turns") or 0)
    dur = int(rec.get("duration_s") or 0)
    w_elapsed = int(rec.get("worker_elapsed_s") or 0)
    attempt = int(rec.get("attempt") or 1)
    root_id = str(rec.get("root_task_id") or rec.get("task_id") or "")

    mc = mc_stats[(model, channel)]
    if stage1 == "UNAVAILABLE_QUOTA":
        mc["quota_events"] = mc.get("quota_events", 0) + 1
        continue
    mc["runs"] += 1
    mc["dur_sum"] += dur
    if w_elapsed > 0:
        mc["worker_elapsed_sum"] += w_elapsed
        mc["worker_elapsed_cnt"] += 1
    if attempt == 1:
        mc["first_pass_runs"] += 1
        if stage1 == "PASS":
            mc["first_pass_passes"] += 1
    if root_id:
        ch_rec = model_chains[model].setdefault(root_id, {"attempts": 0, "passed": False})
        ch_rec["attempts"] += 1
        if stage1 == "PASS":
            ch_rec["passed"] = True
    if h429 > 0:
        mc["429_runs"] += 1
        mc["429_total"] += h429
    if stage1 == "PASS":
        mc["passes"] += 1
        mc["consec_shortcut_or_scope"] = 0
    else:
        mc["fails"] += 1
        mc["reasons"][stage1] += 1
        if stage1 in ("FAIL_SHORTCUT", "FAIL_SCOPE"):
            mc["consec_shortcut_or_scope"] += 1
            if mc["consec_shortcut_or_scope"] > mc["max_consec_bad"]:
                mc["max_consec_bad"] = mc["consec_shortcut_or_scope"]
        else:
            mc["consec_shortcut_or_scope"] = 0

    # Usage telemetry (optional, P0 #4)
    _in_tok = rec.get("input_tokens")
    _out_tok = rec.get("output_tokens")
    _cost_usd = rec.get("cost_usd_est") if rec.get("cost_usd_est") is not None else rec.get("cost_usd")
    if isinstance(_in_tok, (int, float)) or isinstance(_out_tok, (int, float)):
        weekly_tax["token_runs"] += 1
        if isinstance(_in_tok, (int, float)):
            weekly_tax["input_tokens"] += int(_in_tok)
        if isinstance(_out_tok, (int, float)):
            weekly_tax["output_tokens"] += int(_out_tok)
    if isinstance(_cost_usd, (int, float)):
        weekly_tax["cost_runs"] += 1
        weekly_tax["cost_usd"] += float(_cost_usd)

    # Edit vs read_only split + engineering win-rate matrix
    rec_mode = str(rec.get("mode") or "edit").lower()
    mms = model_mode_stats[model]
    if rec_mode == "edit":
        mms["edit_runs"] += 1
        if stage1 == "PASS":
            mms["edit_passes"] += 1
        elif stage1 == "FAIL_SHORTCUT":
            mms["edit_shortcut"] += 1
        elif stage1 == "FAIL_SCOPE":
            mms["edit_scope"] += 1
        elif stage1 == "FAIL_CMD":
            mms["edit_cmd"] += 1
        if has_in_window_audit:
            bucket = "post" if rec["_dt"] >= last_audit_dt else "pre"
            pre_post_stats[model][bucket][0] += 1
            if stage1 == "PASS":
                pre_post_stats[model][bucket][1] += 1
            elif stage1 == "FAIL_SHORTCUT":
                pre_post_stats[model][bucket][2] += 1

        weekly_tax["edit_runs"] += 1
        if stage1 == "PASS":
            weekly_tax["edit_passes"] += 1
            if rec.get("needs_alt_review"):
                weekly_tax["edit_alt_rev"] += 1
            rr_set = {x.strip() for x in str(rec.get("risk_reasons") or "").split(",") if x.strip() and x.strip() != "none"}
            if rec.get("high_risk") is True or bool(rr_set & set(SEMANTIC_HIGH_RISK_TRIGGERS)):
                weekly_tax["edit_high_risk"] += 1
        if int(rec.get("cmd_count") or 0) == 0:
            weekly_tax["edit_cmd0"] += 1

        me = me_stats[(model, effort)]
        me["runs"] += 1
        if stage1 == "PASS":
            me["passes"] += 1
        if w_elapsed > 0:
            me["worker_elapsed_sum"] += w_elapsed
            me["worker_elapsed_cnt"] += 1
        if attempt == 1:
            me["first_pass_runs"] += 1
            if stage1 == "PASS":
                me["first_pass_passes"] += 1

        st = mde_stats[(model, domain, effort)]
        st["runs"] += 1
        st["turns_sum"] += turns
        if w_elapsed > 0:
            st["worker_elapsed_sum"] += w_elapsed
            st["worker_elapsed_cnt"] += 1
        if attempt == 1:
            st["first_pass_runs"] += 1
            if stage1 == "PASS":
                st["first_pass_passes"] += 1
        if rec.get("needs_alt_review"):
            st["alt_rev"] += 1
        if stage1 == "PASS":
            st["passes"] += 1
        elif stage1 == "FAIL_SCOPE":
            st["scope_fails"] += 1
        elif stage1 == "FAIL_SHORTCUT":
            st["shortcut_fails"] += 1
            for cat in re.findall(r"([a-z_]+)@", detail):
                st["shortcut_cats"][cat] += 1
        elif stage1 == "FAIL_CMD":
            st["cmd_fails"] += 1
        elif stage1 == "FAIL_EMPTY_DIFF":
            st["empty_fails"] += 1
    else:
        mms["ro_runs"] += 1
        if stage1 == "PASS":
            mms["ro_passes"] += 1
        elif stage1 == "FAIL_SCOPE":
            mms["ro_scope"] += 1
            if "read_only_violation" in detail:
                ro_scope_events.append((rec["_dt"], detail[:160], model))

for (model, channel), st in mc_stats.items():
    if st["runs"] > 0:
        model_channel_rates[model][channel] = (st["passes"] / st["runs"]) * 100.0

telemetry_anomalies = []
for (model, channel), st in sorted(mc_stats.items()):
    runs = st["runs"]
    if runs == 0:
        continue
    fail_pct = (st["fails"] / runs) * 100.0
    t429_pct = (st["429_runs"] / runs) * 100.0

    if (runs >= 2 and t429_pct >= THROTTLE_PCT_THRESH) or st["429_total"] >= 3:
        telemetry_anomalies.append(
            f"[THROTTLE_SPIKE] `{model}@{channel}` hit 429 in {st['429_runs']}/{runs} runs ({t429_pct:.0f}%, total_429={st['429_total']})"
        )

    if (st["fails"] >= 2 and fail_pct >= FAIL_PCT_THRESH) or st["max_consec_bad"] >= 2:
        # Cross-channel isolation check: is another channel healthy for the same model?
        peer_healthy = [
            f"{peer_ch}={rate:.0f}%"
            for peer_ch, rate in model_channel_rates[model].items()
            if peer_ch != channel and mc_stats[(model, peer_ch)]["runs"] >= 2 and rate >= 80.0
        ]
        reason_str = ",".join(f"{k}:{v}" for k, v in sorted(st["reasons"].items()))
        if peer_healthy:
            telemetry_anomalies.append(
                f"[SUSPECTED_CHANNEL_DEGRADATION] `{model}@{channel}` failed {st['fails']}/{runs} ({fail_pct:.0f}%, {reason_str}) while healthy on {', '.join(peer_healthy)} -> recommend channel cooldown"
            )
        else:
            telemetry_anomalies.append(
                f"[MODEL_FAILURE_SPIKE] `{model}@{channel}` failed {st['fails']}/{runs} ({fail_pct:.0f}%, {reason_str}, max_consec_shortcut_or_scope={st['max_consec_bad']})"
            )


# ---------------------------------------------------------------------------
# 7. Scan Inbox Notes (inbox/*.md, excluding README.md and processed/)
# ---------------------------------------------------------------------------
inbox_notes = []
urgent_inbox_notes = []

if os.path.isdir(INBOX_DIR):
    for p in sorted(glob.glob(os.path.join(INBOX_DIR, "*.md"))):
        bname = os.path.basename(p)
        if bname.lower() == "readme.md":
            continue
        with open(p, "r", encoding="utf-8", errors="replace") as f:
            raw_lines = [ln.strip() for ln in f.readlines() if ln.strip()]
        preview = " / ".join(raw_lines[:3])[:220]
        is_urgent = any(
            re.search(r"(\[URGENT\]|priority:\s*(urgent|immediate)|\[IMMEDIATE\])", ln, re.IGNORECASE)
            for ln in raw_lines[:6]
        )
        entry = {"file": bname, "preview": preview, "urgent": is_urgent}
        inbox_notes.append(entry)
        if is_urgent:
            urgent_inbox_notes.append(entry)


# ---------------------------------------------------------------------------
# 8. Render Mode-Specific Output & Enforce Zero-Noise Daily Exit Contract
# ---------------------------------------------------------------------------
def _run_opportunistic_gc():
    if ACK_SNAPSHOT:
        return
    try:
        _lib_candidate = os.path.abspath(os.path.join(os.path.dirname(os.environ.get("CD_CHANNELS_FILE", "")), "..", "..", ".local", "share", "t3-dispatch", "lib"))
        for _lp in (os.path.join(os.getcwd(), "lib"), _lib_candidate):
            if os.path.isfile(os.path.join(_lp, "t3_dispatch_core.py")):
                if _lp not in sys.path:
                    sys.path.insert(0, _lp)
                import t3_dispatch_core as _core
                _core.prune_stale_state(
                    state_dir=os.environ.get("CD_STATE_DIR") or None,
                    now_dt=_core.utc_now(os.environ.get("CD_NOW_ISO", "").strip()),
                )
                break
    except Exception:
        pass


def emit_output(text, has_actionable_delta):
    _run_opportunistic_gc()
    if OUT_FILE:
        os.makedirs(os.path.dirname(os.path.abspath(OUT_FILE)), exist_ok=True)
        with open(OUT_FILE, "w", encoding="utf-8") as f:
            f.write(text + "\n")
    if text == "NO_DELTA" and QUIET:
        pass
    else:
        print(text)
    if EXIT_ON_DELTA and has_actionable_delta:
        sys.exit(10)
    sys.exit(0)


if MODE == "daily":
    has_daily_signal = bool(
        catalog_deltas
        or channel_expiry_alerts
        or telemetry_anomalies
        or urgent_inbox_notes
    )
    if not has_daily_signal:
        emit_output("NO_DELTA", False)

    out = []
    out.append(f"# Daily Dispatch Pulse ({NOW.strftime('%Y-%m-%d %H:%M UTC')}, window={int(WINDOW_HOURS)}h)")
    if catalog_deltas:
        out.append("\n## 1. Channel Catalog & Pricing Deltas")
        for d in catalog_deltas[:15]:
            out.append(f"- {d}")
    if channel_expiry_alerts:
        out.append("\n## 2. Promo Discount & Cooldown Expiries")
        for a in channel_expiry_alerts:
            out.append(f"- {a}")
    if telemetry_anomalies:
        out.append("\n## 3. Local 24h Telemetry Anomalies")
        for t in telemetry_anomalies:
            out.append(f"- {t}")
    if urgent_inbox_notes:
        out.append("\n## 4. Urgent Inbox Notes")
        for n in urgent_inbox_notes:
            out.append(f"- `{n['file']}`: {n['preview']}")
    if catalog_warnings:
        out.append("\n## Fetch Warnings")
        for w in catalog_warnings:
            out.append(f"- {w}")
    out.append(
        "\n> Action: Update `channels.toml` -> run `scripts/compile.sh` -> run `scripts/collect-diff.sh --ack-snapshot`."
    )
    emit_output("\n".join(out), True)

else:
    # WEEKLY EMPIRICAL AUDIT DIGEST
    has_weekly_delta = bool(
        catalog_deltas
        or channel_expiry_alerts
        or quirk_ttl_alerts
        or quirk_budget_alerts
        or telemetry_anomalies
        or inbox_notes
    )
    out = []
    out.append(f"# Weekly Empirical Routing & Guardrail Digest ({NOW.strftime('%Y-%m-%d')}, window={int(WINDOW_HOURS)}h)")
    out.append(
        f"Window: `{WINDOW_START.strftime('%Y-%m-%d %H:%MZ')}` -> `{NOW.strftime('%Y-%m-%d %H:%MZ')}` | "
        f"Recorded runs: `{len(records_in_window)}` (corrupt lines skipped: `{corrupt_lines}`)"
    )

    # Section 1: Channel Health & Catalog Diffs
    out.append("\n## 1. Channel Reliability & Price/Catalog Deltas")
    if mc_stats:
        out.append("| Model @ Channel | Runs | Stage-1 Pass | 429 Runs | Avg Dur | Status Note |")
        out.append("| :--- | ---: | ---: | ---: | ---: | :--- |")
        for (model, ch_id), st in sorted(mc_stats.items()):
            runs = st["runs"]
            q_ev = st.get("quota_events", 0)
            pr = (st["passes"] / runs) * 100.0 if runs else 0.0
            pr_str = f"{pr:.0f}%" if runs else "-"
            avg_d = st["dur_sum"] / runs if runs else 0.0
            peers = [
                p_ch for p_ch, p_rate in model_channel_rates[model].items()
                if runs > 0 and p_ch != ch_id and mc_stats[(model, p_ch)]["runs"] >= 2 and (p_rate - pr) >= 25.0
            ]
            note = f"DEGRADED vs {','.join(peers)}" if peers else ("THROTTLED" if st["429_runs"] >= 2 else "OK")
            if q_ev:
                note = f"{note} (quota_rerouted={q_ev})" if runs else f"quota_rerouted={q_ev} (0% win-rate penalty)"
            out.append(f"| `{model}@{ch_id}` | {runs} | {pr_str} | {st['429_runs']} ({st['429_total']}) | {avg_d:.1f}s | {note} |")
    else:
        out.append("- No execution records in `outcomes.jsonl` for this window.")

    if catalog_deltas:
        out.append("\n**Catalog / Price Shifts vs Baseline:**")
        for d in catalog_deltas[:25]:
            out.append(f"- {d}")
    else:
        out.append("- Catalog & watched pricing: `0` deltas vs acknowledged baseline.")

    if channel_expiry_alerts:
        for a in channel_expiry_alerts:
            out.append(f"- {a}")

    # Section 2: Model Summary (Edit vs Read-Only, Effort, Pre/Post Audit) & Top Domain Hotspots
    out.append("\n## 2. Model × Mode / Effort Summary & Domain Hotspots (Edit Tasks)")
    if model_mode_stats:
        dirty_ro_collisions = 0
        for idx_a in range(len(ro_scope_events)):
            t_a, det_a, _m_a = ro_scope_events[idx_a]
            for idx_b in range(idx_a + 1, len(ro_scope_events)):
                t_b, det_b, _m_b = ro_scope_events[idx_b]
                if (t_b - t_a).total_seconds() > 120:
                    break
                if det_a == det_b:
                    dirty_ro_collisions += 1
                    break
        out.append("| Model | Edit Pass | Read-Only Pass | Edit Shortcuts/Scope/Cmd | Pre → Post Last Audit (Edit) |")
        out.append("| :--- | :--- | :--- | :--- | :--- |")
        for m, mms in sorted(model_mode_stats.items()):
            ed_s = f"{mms['edit_passes']}/{mms['edit_runs']} ({round(100.0 * mms['edit_passes'] / mms['edit_runs'])}%)" if mms["edit_runs"] else "-"
            ro_s = f"{mms['ro_passes']}/{mms['ro_runs']} ({round(100.0 * mms['ro_passes'] / mms['ro_runs'])}%)" if mms["ro_runs"] else "-"
            if mms["ro_scope"]:
                ro_s += f" [{mms['ro_scope']} scope]"
            err_s = f"{mms['edit_shortcut']} / {mms['edit_scope']} / {mms['edit_cmd']}" if mms["edit_runs"] else "-"
            pp_s = "-"
            if has_in_window_audit and m in pre_post_stats:
                pre_r, pre_p, pre_sh = pre_post_stats[m]["pre"]
                post_r, post_p, post_sh = pre_post_stats[m]["post"]
                if pre_r and post_r:
                    pp_s = f"{round(100*pre_p/pre_r)}%({pre_sh}sh/{pre_r}) → {round(100*post_p/post_r)}%({post_sh}sh/{post_r})"
            out.append(f"| `{m}` | {ed_s} | {ro_s} | {err_s} | {pp_s} |")
        if dirty_ro_collisions:
            out.append(f"- Note: `{dirty_ro_collisions}` read-only `FAIL_SCOPE` event(s) matched identical dirty file sets within 120s (likely shared-worktree concurrent edits, not model drift).")

    if me_stats:
        out.append("\n**Model × Effort Breakdown (Edit Tasks):**")
        out.append("| Model | Effort | Runs | Win% | 1st-Pass% | Avg Wall |")
        out.append("| :--- | :--- | ---: | ---: | ---: | ---: |")
        for (model, effort), mest in sorted(me_stats.items()):
            r_cnt = mest["runs"]
            w_pct = f"{(mest['passes'] / r_cnt) * 100.0:.0f}%" if r_cnt else "-"
            fp_pct = f"{(mest['first_pass_passes'] / mest['first_pass_runs']) * 100.0:.0f}%" if mest["first_pass_runs"] else "-"
            wl_s = f"{mest['worker_elapsed_sum'] / mest['worker_elapsed_cnt']:.0f}s" if mest["worker_elapsed_cnt"] else "-"
            out.append(f"| `{model}` | `{effort}` | {r_cnt} | {w_pct} | {fp_pct} | {wl_s} |")

    if mde_stats:
        MAX_DOMAIN_ROWS = 30
        sorted_mde = sorted(
            mde_stats.items(),
            key=lambda kv: (0 if (kv[1]["runs"] - kv[1]["passes"]) > 0 else 1, -kv[1]["runs"], kv[0]),
        )
        shown_mde = sorted_mde[:MAX_DOMAIN_ROWS]
        omitted_mde = len(sorted_mde) - len(shown_mde)
        out.append("\n**Top Domain Hotspots (Edit Tasks):**")
        out.append("| Model | Domain | Effort | Runs | Win% | 1st-Pass% | Scope / Shortcut / Cmd / Empty | Avg Turns | Avg Wall | Top Shortcut Signatures |")
        out.append("| :--- | :--- | :--- | ---: | ---: | ---: | :--- | ---: | ---: | :--- |")
        for (model, domain, effort), st in shown_mde:
            runs = st["runs"]
            win_pct = (st["passes"] / runs) * 100.0 if runs else 0.0
            fp_str = f"{(st['first_pass_passes'] / st['first_pass_runs']) * 100.0:.0f}%" if st["first_pass_runs"] else "-"
            avg_t = st["turns_sum"] / runs if runs else 0.0
            wall_str = f"{st['worker_elapsed_sum'] / st['worker_elapsed_cnt']:.0f}s" if st["worker_elapsed_cnt"] else "-"
            brk = f"{st['scope_fails']} / {st['shortcut_fails']} / {st['cmd_fails']} / {st['empty_fails']}"
            top_sc = ", ".join(f"{k}({v})" for k, v in sorted(st["shortcut_cats"].items(), key=lambda x: -x[1])[:3]) or "-"
            out.append(f"| `{model}` | `{domain}` | `{effort}` | {runs} | {win_pct:.0f}% | {fp_str} | {brk} | {avg_t:.1f} | {wall_str} | {top_sc} |")
        if omitted_mde > 0:
            out.append(f"- *(Omitted `{omitted_mde}` additional lower-signal domain rows; top `{MAX_DOMAIN_ROWS}` failures & high-volume domains shown above.)*")
        econ_parts = []
        for m, chains in sorted(model_chains.items()):
            succ = [c["attempts"] for c in chains.values() if c["passed"]]
            if succ:
                econ_parts.append(f"`{m}` {sum(succ) / len(succ):.2f} attempts/pass ({len(succ)}/{len(chains)} chains)")
        if econ_parts:
            out.append("\n**Chain Unit Economics (Attempts per Successful Chain):** " + ", ".join(econ_parts))
    else:
        out.append("- No edit-mode runs recorded in this window.")

    # Stage-2 cross-family reviewer verdicts (separate ledger; never counted in Stage-1 win-rates)
    rev_counts = defaultdict(lambda: [0, 0])
    rev_path = os.path.join(os.path.dirname(os.path.abspath(LEDGER_PATH)), "reviews.jsonl")
    if os.path.isfile(rev_path):
        with open(rev_path, "r", encoding="utf-8") as rf:
            for raw_line in rf:
                try:
                    rv = json.loads(raw_line)
                except json.JSONDecodeError:
                    continue
                rv_dt = parse_iso_utc(rv.get("ts", ""))
                if rv_dt is None or not (WINDOW_START <= rv_dt <= NOW + datetime.timedelta(minutes=5)):
                    continue
                rev_counts[str(rv.get("model") or "unknown")][0 if rv.get("verdict") == "approve" else 1] += 1
    if rev_counts:
        out.append("\n**Stage-2 cross-family review verdicts (author model: approve / reject):** " + ", ".join(
            f"`{m}` {a}/{r}" for m, (a, r) in sorted(rev_counts.items())
        ))
    if weekly_tax["edit_runs"] > 0:
        er = weekly_tax["edit_runs"]
        ep = max(1, weekly_tax["edit_passes"])
        tax_bits = [
            f"alt-review {round((weekly_tax['edit_alt_rev'] / ep) * 100.0)}% ({weekly_tax['edit_alt_rev']}/{weekly_tax['edit_passes']} pass)",
            f"high-risk {round((weekly_tax['edit_high_risk'] / ep) * 100.0)}% ({weekly_tax['edit_high_risk']}/{weekly_tax['edit_passes']} pass)",
            f"cmd0 {round((weekly_tax['edit_cmd0'] / er) * 100.0)}% ({weekly_tax['edit_cmd0']}/{er})",
        ]
        if weekly_tax["token_runs"] > 0:
            tax_bits.append(
                f"tokens({weekly_tax['token_runs']} runs) in={weekly_tax['input_tokens']} out={weekly_tax['output_tokens']}"
            )
        if weekly_tax["cost_runs"] > 0:
            tax_bits.append(
                f"cost({weekly_tax['cost_runs']} runs)=${weekly_tax['cost_usd']:.4f}"
            )
        out.append("\n**Orchestration Tax Summary:** " + " | ".join(tax_bits))

    # Section 3: Quirk TTL Promotion/Expiration, Full-Stack Unhobbling & 120-Word Budget Check
    out.append("\n## 3. Quirk Lifecycle (Trial -> Active -> Expire), Full-Stack Unhobbling & Guardrail Budget")
    model_fail_counts = defaultdict(int)
    model_run_counts = defaultdict(int)
    model_sc_scope_fails = defaultdict(int)
    for (m, _ch), st in mc_stats.items():
        model_fail_counts[m] += st["fails"]
        model_run_counts[m] += st["runs"]
        model_sc_scope_fails[m] += st["reasons"].get("FAIL_SHORTCUT", 0) + st["reasons"].get("FAIL_SCOPE", 0)

    if quirk_ttl_alerts:
        for qkind, qid, qmodel, qstatus, qlever, ttl_msg in quirk_ttl_alerts:
            m_runs = model_run_counts.get(qmodel, 0)
            m_fails = model_fail_counts.get(qmodel, 0)
            if m_runs >= 3 and m_fails == 0:
                rec = f"0/{m_runs} local failures -> retire if upstream fixed, or keep active if rule prevented regression"
            elif m_fails > 0:
                rec = f"{m_fails}/{m_runs} local failures persist -> harden into `verify-diff.sh` / routing ban or renew"
            else:
                rec = f"insufficient local runs ({m_runs}) -> extend trial +14d or retire"
            out.append(f"- **[{ttl_msg}]** {qkind} `{qid}` (target=`{qmodel}`, status=`{qstatus}`, lever=`{qlever}`) — {rec}")
    else:
        out.append("- Zero quirks or prompts expired or expiring within horizon.")

    subtract_lines = []
    for q in quirks_list:
        if str(q.get("status") or "").lower() != "active" or str(q.get("lever") or "brief").lower() != "brief":
            continue
        qm = str(q.get("model") or "")
        mr = model_run_counts.get(qm, 0)
        mf = model_fail_counts.get(qm, 0)
        if mr >= 5 and ((mr - mf) / mr) >= 0.90 and model_sc_scope_fails.get(qm, 0) == 0:
            pct = round(((mr - mf) / mr) * 100.0)
            subtract_lines.append(
                f"- **[SUBTRACT_CANDIDATE]** `{str(q.get('id') or 'unnamed')}` on `{qm}` ({pct}% pass across {mr} runs, 0 scope/shortcut fails)"
            )

    # Full-stack Unhobbling signals (P1 #8): routine review tax, effort overkill, turn caps
    rev_approves_total = sum(a for a, _r in rev_counts.values())
    rev_rejects_total = sum(r for _a, r in rev_counts.values())
    rev_total = rev_approves_total + rev_rejects_total
    routine_alt_rev = max(0, weekly_tax["edit_alt_rev"] - weekly_tax["edit_high_risk"])
    if weekly_tax["edit_passes"] >= 5 and (routine_alt_rev / weekly_tax["edit_passes"]) >= 0.60:
        alt_pct = round((routine_alt_rev / weekly_tax["edit_passes"]) * 100.0)
        if rev_total >= 5 and (rev_approves_total / rev_total) >= 0.90:
            app_pct = round((rev_approves_total / rev_total) * 100.0)
            subtract_lines.append(
                f"- **[SUBTRACT_REVIEW_TAX]** routine (non-high-risk) alt-review ran on {routine_alt_rev}/{weekly_tax['edit_passes']} ({alt_pct}%) passed edits "
                f"with {rev_approves_total}/{rev_total} ({app_pct}%) Stage-2 approvals -> trial `review_mode=\"sampled\"` or raise risk thresholds"
            )
        elif weekly_tax["edit_passes"] >= 10 and (routine_alt_rev / weekly_tax["edit_passes"]) >= 0.80:
            subtract_lines.append(
                f"- **[SUBTRACT_REVIEW_TAX]** routine (non-high-risk) alt-review over-triggered on {routine_alt_rev}/{weekly_tax['edit_passes']} ({alt_pct}%) passed edits "
                f"-> verify `review_mode=\"risk_gated\"` and split `reviewer_effort_standard=\"medium\"`"
            )

    global_low_med_runs = sum(st["runs"] for (_m, ef), st in me_stats.items() if ef in ("low", "medium"))
    global_low_med_passes = sum(st["passes"] for (_m, ef), st in me_stats.items() if ef in ("low", "medium"))
    global_low_med_rate = (global_low_med_passes / global_low_med_runs) if global_low_med_runs >= 3 else None

    for (me_model, me_eff), mest in sorted(me_stats.items()):
        if me_eff in ("high", "xhigh") and mest["first_pass_runs"] >= 5:
            fp_ratio = mest["first_pass_passes"] / mest["first_pass_runs"]
            m_total_edits = model_mode_stats[me_model]["edit_runs"]
            high_share = (mest["runs"] / m_total_edits) if m_total_edits else 0.0
            m_eff_rate = mest["passes"] / max(1, mest["runs"])
            m_lm_runs = sum(st["runs"] for (mm, ef), st in me_stats.items() if mm == me_model and ef in ("low", "medium"))
            m_lm_passes = sum(st["passes"] for (mm, ef), st in me_stats.items() if mm == me_model and ef in ("low", "medium"))
            ref_lm_rate = (m_lm_passes / m_lm_runs) if m_lm_runs >= 3 else global_low_med_rate
            if fp_ratio >= 0.90:
                subtract_lines.append(
                    f"- **[SUBTRACT_EFFORT_OVERKILL]** `{me_model}` at `{me_eff}` hit {round(fp_ratio * 100.0)}% 1st-pass "
                    f"({mest['first_pass_passes']}/{mest['first_pass_runs']}) -> trial stepping `initial_effort` down to `medium` or `auto`"
                )
            elif high_share >= 0.70 and ref_lm_rate is not None and ref_lm_rate >= m_eff_rate:
                subtract_lines.append(
                    f"- **[SUBTRACT_EFFORT_OVERKILL]** `{me_model}` ran `{me_eff}` on {mest['runs']}/{m_total_edits} ({round(high_share * 100.0)}%) edits "
                    f"at {round(m_eff_rate * 100.0)}% win vs {round(ref_lm_rate * 100.0)}% on low/medium -> check prompt `default_effort` lock and enable `medium -> high` laddering"
                )

    for tm_model, mr in sorted(model_run_counts.items()):
        mf = model_fail_counts.get(tm_model, 0)
        if mr >= 8 and ((mr - mf) / mr) >= 0.90 and model_sc_scope_fails.get(tm_model, 0) == 0:
            pct = round(((mr - mf) / mr) * 100.0)
            subtract_lines.append(
                f"- **[SUBTRACT_TURN_CAP]** `{tm_model}` ({pct}% pass across {mr} runs, 0 scope/shortcut fails) "
                f"-> trial `strict_turn_budgets=false` to shed advisory round caps"
            )

    if subtract_lines:
        has_weekly_delta = True
        out.append("\n**Full-Stack Unhobbling / Harness Subtraction Candidates (trial-relax to shed dead scaffolding):**")
        out.extend(subtract_lines)

    if quirk_budget_alerts:
        for ba in quirk_budget_alerts:
            out.append(f"- **[BUDGET_OVERFLOW]** {ba} (merge rules or push checks down to `verify-diff.sh`)")

    # Section 4: Unprocessed Inbox Notes
    out.append(f"\n## 4. Unprocessed Inbox Notes ({len(inbox_notes)})")
    if inbox_notes:
        for n in inbox_notes:
            urg = " **[URGENT]**" if n["urgent"] else ""
            out.append(f"- `{n['file']}`{urg}: {n['preview']}")
    else:
        out.append("- Inbox is empty.")

    # Section 5: Auto-Synthesized Noise-Filtered Community Search Queries
    out.append("\n## 5. Targeted High-SNR Community Search Queries (Zero-Fluff Syntax)")
    queries = []
    seen_q = set()
    for (model, domain, _eff), st in sorted(mde_stats.items(), key=lambda x: (x[1]["passes"] / max(1, x[1]["runs"]))):
        fails = st["runs"] - st["passes"]
        if fails <= 0:
            continue
        if st["shortcut_cats"]:
            top_sig = sorted(st["shortcut_cats"].items(), key=lambda x: -x[1])[0][0]
            sig_terms = {
                "type_suppress": '"ts-ignore" OR "as any" OR "type: ignore"',
                "assertion_erosion": '"delete test" OR "assertion" OR "weaken test"',
                "test_skip": '"skip test" OR "pytest.mark.skip" OR ".skip("',
                "lint_suppress": '"eslint-disable" OR "noqa" OR "allow(dead_code)"',
                "test_env_backdoor": '"NODE_ENV" OR "reward hacking" OR "fake test"',
            }.get(top_sig, f'"{top_sig}"')
            q = f'"{model}" ("codex" OR "claude code" OR "t3" OR "aider") ({sig_terms})'
        else:
            dom_clean = domain.replace("-", " ")
            q = f'"{model}" ("{dom_clean}") ("regression" OR "tool loop" OR "blind spot" OR "effort")'
        if q not in seen_q:
            seen_q.add(q)
            queries.append(q)

    for d in catalog_deltas:
        m = re.search(r"\[NEW_MODEL [^\]]+\] `([^`]+)`", d)
        if m:
            new_mid = m.group(1).split("/")[-1]
            q = f'"{new_mid}" ("codex" OR "claude code" OR "terminal-bench" OR "aider") ("ttft" OR "blind spot" OR "outperforms")'
            if q not in seen_q:
                seen_q.add(q)
                queries.append(q)

    if queries:
        for q in queries[:6]:
            out.append(f"- `{q}`")
    else:
        out.append("- No local failure spikes or newly launched watched models requiring external search this week.")

    if catalog_warnings:
        out.append("\n## Fetch Warnings")
        for w in catalog_warnings:
            out.append(f"- {w}")

    emit_output("\n".join(out), has_weekly_delta)
PYEOF