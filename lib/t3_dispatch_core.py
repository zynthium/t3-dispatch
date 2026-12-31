#!/usr/bin/env python3
"""t3-dispatch core engine (Zero external pip dependencies; Python 3.8+ stdlib only).

Responsibilities:
1. Read-only discovery of T3 Code's registered providerInstances, customModels & hiddenModels
   from ~/.t3/userdata/settings.json, merged with live orchestrator_capabilities cache and routing.toml.
2. Quota Snooze & Subscription Headroom Profiles (minimal | standard | premium | metered):
   strictly decouples quota exhaustion (UNAVAILABLE_QUOTA) from quality failure (FAIL_*),
   auto-parks snoozed instances/models until reset_at, and seamlessly reroutes work.
3. 3-tier personalized prompt resolution (<driver>:*, *:<model_glob>, <instance>:<model>) + quirks.toml
   with automatic TTL expiry and <= 120-word / <= 4-rule budget enforcement.
4. Ticket-locked brief assembly (dispatch_plan) and deterministic verification wrapper (dispatch_verify).
"""

import contextlib
import datetime
import fnmatch
import glob
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import threading
import uuid
from collections import defaultdict

try:
    import fcntl
except ImportError:  # pragma: no cover - non-POSIX fallback
    fcntl = None

# ---------------------------------------------------------------------------
# 1. Zero-Dependency TOML Loader & Serializer
# ---------------------------------------------------------------------------
try:
    import tomllib  # Python 3.11+

    def load_toml_file(path):
        with open(path, "rb") as f:
            return tomllib.load(f)
except ImportError:
    def _strip_comment(line):
        in_s, q, esc = False, "", False
        for i, ch in enumerate(line):
            if in_s:
                if esc:
                    esc = False
                elif ch == "\\":
                    esc = True
                elif ch == q:
                    in_s = False
            else:
                if ch in ('"', "'"):
                    in_s, q = True, ch
                elif ch == "#":
                    return line[:i]
        return line

    def _parse_val(raw):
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
                        in_q, q_ch = True, ch
                        cur.append(ch)
                    elif ch == ",":
                        parts.append("".join(cur).strip())
                        cur = []
                    else:
                        cur.append(ch)
            if cur:
                parts.append("".join(cur).strip())
            return [_parse_val(p) for p in parts if p]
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
            line = _strip_comment(lines[i]).strip()
            i += 1
            if not line:
                continue
            if line.startswith("[[") and line.endswith("]]"):
                key = line[2:-2].strip()
                obj = {}
                root.setdefault(key, []).append(obj)
                target = obj
            elif line.startswith("[") and line.endswith("]"):
                target = root.setdefault(line[1:-1].strip(), {})
            elif "=" in line:
                k, v = line.split("=", 1)
                k, v = k.strip(), v.strip()
                while v.startswith("[") and not v.endswith("]") and i < len(lines):
                    v += " " + _strip_comment(lines[i]).strip()
                    i += 1
                target[k] = _parse_val(v)
        return root


def toml_quote(val):
    if isinstance(val, bool):
        return "true" if val else "false"
    if isinstance(val, int):
        return str(val)
    if isinstance(val, float):
        return f"{val:g}" if "." in f"{val:g}" or "e" in f"{val:g}" else f"{val:.1f}"
    if isinstance(val, list):
        return "[" + ", ".join(toml_quote(str(x)) for x in val) + "]"
    s = str(val if val is not None else "")
    s = s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "")
    return f'"{s}"'


def atomic_write_text(path, content):
    abs_p = os.path.abspath(path)
    parent = os.path.dirname(abs_p)
    os.makedirs(parent, exist_ok=True)
    prev_mode = None
    if os.path.exists(abs_p) and not os.path.islink(abs_p):
        try:
            prev_mode = stat.S_IMODE(os.stat(abs_p).st_mode)
        except OSError:
            prev_mode = None
    fd, tmp_p = tempfile.mkstemp(prefix=".t3d-", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.chmod(tmp_p, prev_mode if prev_mode is not None else 0o644)
        os.replace(tmp_p, abs_p)
    finally:
        if os.path.exists(tmp_p):
            os.unlink(tmp_p)


_STATE_LOCK_TLS = threading.local()


@contextlib.contextmanager
def state_lock(state_dir=None, name=".state.lock"):
    """Re-entrant cross-process exclusive file lock protecting Read-Modify-Write state transitions."""
    sdir = state_dir or get_state_dir()
    lock_path = os.path.realpath(os.path.join(sdir, name))
    held = getattr(_STATE_LOCK_TLS, "held", None)
    if held is None:
        held = set()
        _STATE_LOCK_TLS.held = held
    if lock_path in held or fcntl is None:
        yield
        return
    os.makedirs(os.path.dirname(lock_path), exist_ok=True)
    with open(lock_path, "a+", encoding="utf-8") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        held.add(lock_path)
        try:
            yield
        finally:
            held.discard(lock_path)
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


# ---------------------------------------------------------------------------
# 2. Paths, Time & Duration Utilities
# ---------------------------------------------------------------------------
def get_runtime_dir():
    env = os.environ.get("T3_DISPATCH_HOME", "").strip()
    if env:
        return os.path.abspath(env)
    here = os.path.dirname(os.path.abspath(__file__))
    repo_root = os.path.dirname(here)
    if os.path.isfile(os.path.join(repo_root, "scripts", "verify-diff.sh")):
        return repo_root
    xdg_data = os.environ.get("XDG_DATA_HOME", os.path.expanduser("~/.local/share"))
    return os.path.join(xdg_data, "t3-dispatch")


def get_state_dir():
    env = os.environ.get("T3_DISPATCH_STATE_DIR", "").strip()
    if env:
        return os.path.abspath(env)
    xdg_cfg = os.environ.get("XDG_CONFIG_HOME", os.path.expanduser("~/.config"))
    return os.path.join(xdg_cfg, "t3-dispatch")


def get_t3_settings_path():
    env = os.environ.get("T3_SETTINGS_PATH", "").strip()
    if env:
        return os.path.abspath(env)
    return os.path.expanduser("~/.t3/userdata/settings.json")


def utc_now(override_iso=""):
    if override_iso:
        dt = parse_iso_utc(override_iso)
        if dt:
            return dt
    env_now = os.environ.get("T3_DISPATCH_NOW_ISO", "").strip()
    if env_now:
        dt = parse_iso_utc(env_now)
        if dt:
            return dt
    return datetime.datetime.now(datetime.timezone.utc)


def parse_iso_utc(s):
    if not s or not isinstance(s, str) or not s.strip():
        return None
    txt = s.strip()
    try:
        if re.match(r"^\d{4}-\d{2}-\d{2}$", txt):
            return datetime.datetime.strptime(txt, "%Y-%m-%d").replace(tzinfo=datetime.timezone.utc)
        if txt.endswith("Z"):
            txt = txt[:-1] + "+00:00"
        dt = datetime.datetime.fromisoformat(txt)
        return dt.replace(tzinfo=datetime.timezone.utc) if dt.tzinfo is None else dt.astimezone(datetime.timezone.utc)
    except ValueError:
        return None


def resolve_reset_timestamp(reset_in="", reset_at="", now_dt=None):
    """Resolves either an explicit ISO-8601 reset_at timestamp or a relative duration
    like '30m', '5h', '24h', '7d' (defaults to '5h' rolling window) into a UTC datetime.
    """
    now_dt = now_dt or utc_now()
    if reset_at and str(reset_at).strip():
        dt = parse_iso_utc(str(reset_at).strip())
        if dt is None:
            raise ValueError(f"Invalid ISO-8601 reset_at timestamp: '{reset_at}'")
        if dt <= now_dt:
            raise ValueError(f"reset_at '{reset_at}' must be in the future (now={now_dt.strftime('%Y-%m-%dT%H:%M:%SZ')})")
        return dt

    spec = str(reset_in or "5h").strip().lower()
    # Allow passing an ISO timestamp directly inside reset_in too
    iso_try = parse_iso_utc(spec)
    if iso_try is not None:
        if iso_try <= now_dt:
            raise ValueError(f"Reset timestamp '{spec}' is already in the past.")
        return iso_try

    m = re.match(r"^(\d+(?:\.\d+)?)\s*(m|min|mins|h|hr|hrs|d|day|days)$", spec)
    if not m:
        raise ValueError(f"Invalid duration '{spec}' (use e.g. '30m', '5h', '24h', '7d', or ISO-8601 UTC timestamp)")
    val = float(m.group(1))
    unit = m.group(2)[0]
    if unit == "m":
        delta = datetime.timedelta(minutes=val)
    elif unit == "h":
        delta = datetime.timedelta(hours=val)
    else:
        delta = datetime.timedelta(days=val)
    return now_dt + delta


# ---------------------------------------------------------------------------
# 3. Quota Snooze & Subscription Headroom Manager (quota-state.json)
# ---------------------------------------------------------------------------
VALID_SUBSCRIPTION_TIERS = ("premium", "standard", "minimal", "metered")
SUBSCRIPTION_TIER_PRIORITY = {"premium": 3, "standard": 2, "metered": 1, "minimal": 0}
DEFAULT_INSTANCE_PRIORITY = 100
MIN_INSTANCE_PRIORITY = 1
MAX_INSTANCE_PRIORITY = 999


def _parse_instance_priority(val, allow_clear=False):
    if val is None:
        if allow_clear:
            return None
        raise ValueError(f"Priority must be an integer between {MIN_INSTANCE_PRIORITY} and {MAX_INSTANCE_PRIORITY}.")
    if isinstance(val, bool):
        raise ValueError(f"Priority must be an integer between {MIN_INSTANCE_PRIORITY} and {MAX_INSTANCE_PRIORITY}.")
    if isinstance(val, str):
        s = val.strip().lower()
        if allow_clear and s in ("", "clear", "reset", "default"):
            return None
        if not re.fullmatch(r"[+-]?\d+", s):
            suffix = ", or 'clear'/'reset'/'default'" if allow_clear else ""
            raise ValueError(
                f"Invalid priority '{val}' (must be integer {MIN_INSTANCE_PRIORITY}..{MAX_INSTANCE_PRIORITY}{suffix})."
            )
        num = int(s)
    elif isinstance(val, int):
        num = val
    elif isinstance(val, float) and val.is_integer():
        num = int(val)
    else:
        raise ValueError(f"Invalid priority '{val}' (must be integer {MIN_INSTANCE_PRIORITY}..{MAX_INSTANCE_PRIORITY}).")
    if num < MIN_INSTANCE_PRIORITY or num > MAX_INSTANCE_PRIORITY:
        raise ValueError(
            f"Priority {num} out of range (must be {MIN_INSTANCE_PRIORITY}..{MAX_INSTANCE_PRIORITY}, smaller = higher priority)."
        )
    return num


def _quota_state_path(state_dir=None):
    return os.path.join(state_dir or get_state_dir(), "quota-state.json")


def load_quota_state(state_dir=None, now_dt=None):
    """Loads active quota snoozes (auto-expiring any entry with reset_at <= now_dt),
    per-instance subscription headroom tiers (premium | standard | minimal | metered),
    optional per-instance routing priorities (1..999, smaller = higher priority),
    and optional per-model provider priority overrides (model_id -> ordered instance_ids).
    """
    now_dt = now_dt or utc_now()
    qpath = _quota_state_path(state_dir)

    def _read_and_prune():
        raw = {"subscriptions": {}, "priorities": {}, "model_priorities": {}, "snoozes": {}}
        if os.path.isfile(qpath):
            try:
                with open(qpath, "r", encoding="utf-8") as f:
                    loaded = json.load(f)
                if isinstance(loaded, dict):
                    raw["subscriptions"] = dict(loaded.get("subscriptions") or {})
                    raw["snoozes"] = dict(loaded.get("snoozes") or {})
                    if isinstance(loaded.get("priorities"), dict):
                        for k, v in loaded["priorities"].items():
                            iid = str(k or "").strip()
                            if not iid:
                                continue
                            try:
                                raw["priorities"][iid] = _parse_instance_priority(v, allow_clear=False)
                            except ValueError:
                                continue
                    if isinstance(loaded.get("model_priorities"), dict):
                        for k, v in loaded["model_priorities"].items():
                            mid = str(k or "").strip()
                            if not mid or not isinstance(v, list):
                                continue
                            deduped = []
                            seen = set()
                            for item in v:
                                if not isinstance(item, str):
                                    continue
                                iid = item.strip()
                                if iid and iid not in seen:
                                    seen.add(iid)
                                    deduped.append(iid)
                            if deduped:
                                raw["model_priorities"][mid] = deduped
            except Exception:
                pass

        active_snoozes = {}
        expired_removed = False
        for scope, info in raw["snoozes"].items():
            if not isinstance(info, dict):
                expired_removed = True
                continue
            r_dt = parse_iso_utc(str(info.get("reset_at") or ""))
            if r_dt is None or r_dt <= now_dt:
                expired_removed = True
                continue
            rem_min = max(1, int(round((r_dt - now_dt).total_seconds() / 60.0)))
            entry = dict(info)
            entry["scope"] = scope
            entry["remaining_minutes"] = rem_min
            active_snoozes[scope] = entry
        return raw, active_snoozes, expired_removed

    raw, active_snoozes, expired_removed = _read_and_prune()
    if expired_removed and os.path.isfile(qpath):
        with state_lock(state_dir):
            # Re-read under lock so concurrent subscription/priority writes are never lost.
            raw, active_snoozes, expired_removed = _read_and_prune()
            if expired_removed and os.path.isfile(qpath):
                _save_quota_state_raw(
                    qpath,
                    raw["subscriptions"],
                    active_snoozes,
                    raw["priorities"],
                    raw["model_priorities"],
                )

    return {
        "subscriptions": raw["subscriptions"],
        "priorities": raw["priorities"],
        "model_priorities": raw["model_priorities"],
        "snoozes": active_snoozes,
    }


def _save_quota_state_raw(qpath, subscriptions, snoozes, priorities=None, model_priorities=None):
    clean_snoozes = {}
    for scope, info in sorted(snoozes.items()):
        c = dict(info)
        c.pop("remaining_minutes", None)
        clean_snoozes[scope] = c
    clean_priorities = {str(k): int(v) for k, v in sorted((priorities or {}).items())}
    clean_model_priorities = {}
    for mk, mv in sorted((model_priorities or {}).items()):
        mid = str(mk or "").strip()
        if not mid or not isinstance(mv, list):
            continue
        deduped = []
        seen = set()
        for item in mv:
            if not isinstance(item, str):
                continue
            iid = item.strip()
            if iid and iid not in seen:
                seen.add(iid)
                deduped.append(iid)
        if deduped:
            clean_model_priorities[mid] = deduped
    doc = {
        "updated_at": utc_now().strftime("%Y-%m-%dT%H:%M:%SZ"),
        "subscriptions": dict(sorted(subscriptions.items())),
        "priorities": clean_priorities,
        "snoozes": clean_snoozes,
    }
    if clean_model_priorities:
        doc["model_priorities"] = clean_model_priorities
    atomic_write_text(qpath, json.dumps(doc, indent=2, ensure_ascii=False) + "\n")


def set_quota_snooze(scope, reset_in="5h", reset_at="", reason="", state_dir=None, now_dt=None):
    """Parks a T3 instance ('codex') or specific model ('antigravity:gemini-4-carbon')
    until reset_at without recording any quality failure.
    """
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    scope_clean = str(scope or "").strip()
    if not scope_clean:
        raise ValueError("Quota snooze 'scope' (e.g. 'codex' or 'antigravity:gemini-4-carbon') is required.")

    target_dt = resolve_reset_timestamp(reset_in=reset_in, reset_at=reset_at, now_dt=now_dt)
    with state_lock(sdir):
        qs = load_quota_state(state_dir=sdir, now_dt=now_dt)
        entry = {
            "scope": scope_clean,
            "snoozed_at": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "reset_at": target_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "reason": str(reason or "Subscription quota window exhausted").strip(),
        }
        qs["snoozes"][scope_clean] = entry
        _save_quota_state_raw(
            _quota_state_path(sdir),
            qs["subscriptions"],
            qs["snoozes"],
            qs["priorities"],
            qs["model_priorities"],
        )
    entry["remaining_minutes"] = max(1, int(round((target_dt - now_dt).total_seconds() / 60.0)))
    return entry


def clear_quota_snooze(scope, state_dir=None, now_dt=None):
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    scope_clean = str(scope or "").strip()
    with state_lock(sdir):
        qs = load_quota_state(state_dir=sdir, now_dt=now_dt)
        removed = []
        if scope_clean.lower() == "all":
            removed = list(qs["snoozes"].keys())
            qs["snoozes"] = {}
        else:
            for k in list(qs["snoozes"].keys()):
                if k == scope_clean or k.startswith(scope_clean + ":"):
                    removed.append(k)
                    qs["snoozes"].pop(k, None)
        _save_quota_state_raw(
            _quota_state_path(sdir),
            qs["subscriptions"],
            qs["snoozes"],
            qs["priorities"],
            qs["model_priorities"],
        )
    return {"cleared": removed, "active_snoozes": len(qs["snoozes"])}


_PRIORITY_UNSET = object()


def set_instance_subscription(instance_id, tier, priority=_PRIORITY_UNSET, state_dir=None, now_dt=None):
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    iid = str(instance_id or "").strip()
    if not iid:
        raise ValueError("'instance_id' is required.")
    tier_l = None
    if tier is not None:
        tier_l = str(tier).strip().lower()
        if tier_l not in VALID_SUBSCRIPTION_TIERS:
            raise ValueError(f"Invalid subscription tier '{tier}' (valid: {', '.join(VALID_SUBSCRIPTION_TIERS)})")
    has_prio = priority is not _PRIORITY_UNSET
    parsed_prio = _parse_instance_priority(priority, allow_clear=True) if has_prio else None
    if tier_l is None and not has_prio:
        raise ValueError("Either 'subscription_tier' or 'priority' is required.")
    with state_lock(sdir):
        qs = load_quota_state(state_dir=sdir, now_dt=now_dt)
        if tier_l is not None:
            qs["subscriptions"][iid] = tier_l
        if has_prio:
            if parsed_prio is None:
                qs["priorities"].pop(iid, None)
            else:
                qs["priorities"][iid] = parsed_prio
        _save_quota_state_raw(
            _quota_state_path(sdir),
            qs["subscriptions"],
            qs["snoozes"],
            qs["priorities"],
            qs["model_priorities"],
        )
    out = {"instance_id": iid}
    if tier_l is not None:
        out["subscription_tier"] = tier_l
    if has_prio:
        out["instance_priority"] = DEFAULT_INSTANCE_PRIORITY if parsed_prio is None else parsed_prio
        out["priority_customized"] = parsed_prio is not None
    return out


def set_instance_priority(instance_id, priority=None, state_dir=None, now_dt=None):
    """Sets an explicit provider instance routing priority (1..999, smaller = higher priority),
    or clears/resets to DEFAULT_INSTANCE_PRIORITY (100) via None/empty/'clear'/'reset'/'default'.
    """
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    iid = str(instance_id or "").strip()
    if not iid:
        raise ValueError("'instance_id' is required.")
    parsed = _parse_instance_priority(priority, allow_clear=True)
    with state_lock(sdir):
        qs = load_quota_state(state_dir=sdir, now_dt=now_dt)
        if parsed is None:
            qs["priorities"].pop(iid, None)
            effective = DEFAULT_INSTANCE_PRIORITY
            customized = False
        else:
            qs["priorities"][iid] = parsed
            effective = parsed
            customized = True
        _save_quota_state_raw(
            _quota_state_path(sdir),
            qs["subscriptions"],
            qs["snoozes"],
            qs["priorities"],
            qs["model_priorities"],
        )
    return {
        "instance_id": iid,
        "instance_priority": effective,
        "priority_customized": customized,
    }


def set_instance_priorities_order(instance_ids=None, clear=False, step=10, state_dir=None, now_dt=None):
    """Batch-assigns ascending routing priorities (smaller = higher priority) to an ordered list
    of instance IDs, or clears all explicit priorities when clear=True. Preserves untouched instances.
    """
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    if clear:
        with state_lock(sdir):
            qs = load_quota_state(state_dir=sdir, now_dt=now_dt)
            qs["priorities"] = {}
            _save_quota_state_raw(
                _quota_state_path(sdir),
                qs["subscriptions"],
                qs["snoozes"],
                qs["priorities"],
                qs["model_priorities"],
            )
        return {"cleared": True, "priorities": {}}

    if not isinstance(instance_ids, list) or not instance_ids:
        raise ValueError("'instance_ids' must be a non-empty list of non-empty strings.")
    deduped = []
    seen = set()
    for raw in instance_ids:
        if not isinstance(raw, str):
            raise ValueError("Every item in 'instance_ids' must be a non-empty string.")
        iid = raw.strip()
        if not iid:
            raise ValueError("Every item in 'instance_ids' must be a non-empty string.")
        if iid not in seen:
            seen.add(iid)
            deduped.append(iid)
    if not deduped:
        raise ValueError("'instance_ids' must be a non-empty list of non-empty strings.")
    if len(deduped) > MAX_INSTANCE_PRIORITY:
        raise ValueError(f"Too many instance IDs ({len(deduped)} > {MAX_INSTANCE_PRIORITY}).")
    if isinstance(step, bool) or not isinstance(step, int) or step < 1:
        raise ValueError("'step' must be a positive integer.")

    effective_step = step if len(deduped) * step <= MAX_INSTANCE_PRIORITY else 1
    updated = []
    with state_lock(sdir):
        qs = load_quota_state(state_dir=sdir, now_dt=now_dt)
        for idx, iid in enumerate(deduped):
            prio = (idx + 1) * effective_step
            qs["priorities"][iid] = prio
            updated.append({"instance_id": iid, "instance_priority": prio})
        _save_quota_state_raw(
            _quota_state_path(sdir),
            qs["subscriptions"],
            qs["snoozes"],
            qs["priorities"],
            qs["model_priorities"],
        )
        prios_out = dict(qs["priorities"])
    return {"priorities": prios_out, "updated": updated}


def set_model_provider_priority(model_id, instance_ids=None, reset_default=False, state_dir=None, now_dt=None):
    """Pins an ordered list of provider instance_ids for a specific model_id (overriding global
    instance_priority in Layer 2), or resets that model_id (or 'all') back to global priority.
    """
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    if not isinstance(model_id, str) or not model_id.strip():
        raise ValueError("'model_id' must be a non-empty string.")
    mid = model_id.strip()

    if reset_default:
        with state_lock(sdir):
            qs = load_quota_state(state_dir=sdir, now_dt=now_dt)
            if mid.lower() == "all":
                qs["model_priorities"] = {}
                mid = "all"
            else:
                qs["model_priorities"].pop(mid, None)
            _save_quota_state_raw(
                _quota_state_path(sdir),
                qs["subscriptions"],
                qs["snoozes"],
                qs["priorities"],
                qs["model_priorities"],
            )
        return {"model_id": mid, "instance_ids": [], "customized": False}

    if mid.lower() == "all":
        raise ValueError("'all' is only allowed when reset_default=True.")
    if not isinstance(instance_ids, list) or not instance_ids:
        raise ValueError("'instance_ids' must be a non-empty list of non-empty strings.")
    deduped = []
    seen = set()
    for raw in instance_ids:
        if not isinstance(raw, str) or not raw.strip():
            raise ValueError("Every item in 'instance_ids' must be a non-empty string.")
        iid = raw.strip()
        if iid not in seen:
            seen.add(iid)
            deduped.append(iid)
    if not deduped:
        raise ValueError("'instance_ids' must be a non-empty list of non-empty strings.")

    with state_lock(sdir):
        qs = load_quota_state(state_dir=sdir, now_dt=now_dt)
        qs["model_priorities"][mid] = deduped
        _save_quota_state_raw(
            _quota_state_path(sdir),
            qs["subscriptions"],
            qs["snoozes"],
            qs["priorities"],
            qs["model_priorities"],
        )
    return {"model_id": mid, "instance_ids": list(deduped), "customized": True}


def _effective_provider_order_key(m):
    """Layer 2 provider ordering key: per-model override rank (0, idx) beats global instance_priority (1, prio)."""
    rank = m.get("model_provider_rank")
    if rank is not None:
        return (0, int(rank))
    return (1, int(m.get("instance_priority", DEFAULT_INSTANCE_PRIORITY)))


def append_quota_unavailable_ledger(model_id, channel_id, effort, domain, task_id="", detail="quota_window_exhausted", state_dir=None, now_dt=None):
    """Logs UNAVAILABLE_QUOTA to outcomes.jsonl for quota-burn visibility while guaranteeing
    0% impact on model quality win_rate_pct or failure counts.
    """
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    ledger = os.environ.get("T3_DISPATCH_LEDGER") or os.path.join(sdir, "telemetry", "outcomes.jsonl")
    os.makedirs(os.path.dirname(os.path.abspath(ledger)), exist_ok=True)
    row = {
        "ts": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "task_id": task_id or f"quota-{now_dt.strftime('%Y%m%d%H%M%S')}",
        "repo": "-",
        "base_ref": "-",
        "base_sha": "-",
        "model": str(model_id or "unknown"),
        "channel": str(channel_id or "t3-subscriptions"),
        "effort": str(effort or "unspecified"),
        "domain": str(domain or "general"),
        "mode": "edit",
        "files_changed": 0,
        "lines_added": 0,
        "lines_deleted": 0,
        "turns": 0,
        "ctx_k": 0,
        "http_429": 1,
        "cmd_count": 0,
        "duration_s": 0,
        "stage1": "UNAVAILABLE_QUOTA",
        "exit_code": 0,
        "detail": str(detail),
        "needs_alt_review": False,
        "risk_reasons": "none",
    }
    with state_lock(sdir, ".ledger.lock"):
        with open(ledger, "a", encoding="utf-8") as f:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")
    return row


def resolve_snooze_for_model(snoozes_dict, instance_id, t3_provider, model_id):
    """Checks exact <instance>:<model>, instance-wide <instance>, provider-wide <provider>, or *:<model>."""
    for candidate_key in (f"{instance_id}:{model_id}", instance_id, t3_provider, f"*:{model_id}"):
        if candidate_key in snoozes_dict:
            return snoozes_dict[candidate_key]
    return None


# ---------------------------------------------------------------------------
# 3b. Orchestrator vs. Worker Eligibility Matrix & Capability Tier Governance
# ---------------------------------------------------------------------------
DEFAULT_ROLE_POLICY_GLOBAL = {
    "forbid_uphill_edit": True,
    "allow_t2_readonly_t3": True,
    "block_unknown_caller": True,
    "auto_sync_provider_symlinks": True,
    "max_critics": 1,
    "review_mode": "risk_gated",
    "allow_native_readonly_scouts": True,
    "strict_turn_budgets": False,
    "warm_cache_ttl_s": 300,
    "warm_cache_ttl_by_family": {},
    "warm_ctx_cap_k": 0,
    "enforce_reviewer_tier_floor": True,
    "allow_same_family_fallback": True,
}

TIER_LABELS = {1: "T1", 2: "T2", 3: "T3"}
VALID_ROLE_SLOTS = ("SCANNER", "MAPPER", "BUILDER", "DEEP_RCA", "VISUAL_DATA")
VALID_EFFORTS = ("low", "medium", "high", "xhigh")
AUTO_EFFORTS = ("auto", "omit")
VALID_ROLE_EFFORTS = VALID_EFFORTS + AUTO_EFFORTS
VALID_REVIEW_MODES = ("risk_gated", "sampled", "on_demand")
VALID_PROJECT_PROFILES = ("critical", "balanced", "economy")
VALID_COMPLEXITIES = ("auto", "trivial", "standard", "hard")
REVIEWER_META_KEYS = ("reviewer_effort", "reviewer_effort_standard", "reviewer_effort_high_risk", "allow_same_family")
SEMANTIC_HIGH_RISK_TRIGGERS = ("sensitive_domain_path", "high_risk_primitive_in_diff")
CORRECTNESS_FAILURE_CLASSES = ("FAIL_CMD", "REVIEW_REJECT")
INLINE_BUNDLE_MAX_BYTES = 28000


def _dedupe_nonempty_str_list(items):
    out = []
    seen = set()
    if not isinstance(items, list):
        return out
    for raw in items:
        if not isinstance(raw, str):
            continue
        s = raw.strip()
        if s and s not in seen:
            seen.add(s)
            out.append(s)
    return out


def _role_policy_path(state_dir=None):
    return os.path.join(state_dir or get_state_dir(), "role-policy.json")


def _read_install_meta(state_dir=None):
    mpath = os.path.join(state_dir or get_state_dir(), ".install-meta.env")
    meta = {}
    if not os.path.isfile(mpath):
        return meta
    try:
        with open(mpath, "r", encoding="utf-8") as f:
            for line in f:
                ln = line.strip()
                if not ln or ln.startswith("#") or "=" not in ln:
                    continue
                k, v = ln.split("=", 1)
                meta[k.strip()] = v.strip()
    except Exception:
        pass
    return meta


def infer_default_role_policy(model_id, t3_provider="", base_cfg=None, hidden_in_t3=False, enabled=True, cap_can_delegate=True, install_meta=None):
    """Infers capability_tier (1=T1 lightweight, 2=T2 workhorse, 3=T3 flagship),
    can_orchestrate (default OFF for T1 weak/specialized models and install-isolated providers),
    and can_delegate (default ON for enabled, non-hidden models).
    """
    base_cfg = base_cfg or {}
    install_meta = install_meta or {}
    mid_l = str(model_id or "").lower()
    disq = bool(base_cfg.get("disqualified_from_review", False))
    effs = [str(e).lower() for e in base_cfg.get("allowed_efforts", [])]

    explicit_tier = base_cfg.get("capability_tier")
    if explicit_tier is not None and str(explicit_tier).isdigit() and int(explicit_tier) in (1, 2, 3):
        tier = int(explicit_tier)
    elif (
        disq
        or effs == ["low"]
        or re.search(r"(?:^|[-_./])(helium|hydrogen|terra|mini|nano|lite|haiku|small|7b|8b)(?:$|[-_./])", mid_l)
    ):
        tier = 1
    elif (
        re.search(r"(?:^|[-_./])(astra|carbon|opus|ultra|r1)(?:$|[-_./])", mid_l)
        or any(k in mid_l for k in ("gpt-6.3", "o3-pro", "deepseek-r1"))
    ):
        tier = 3
    else:
        tier = 2

    prov_allowed_by_install = True
    if install_meta:
        if t3_provider == "antigravity" and install_meta.get("ENABLE_GEMINI") == "0":
            prov_allowed_by_install = False
        elif t3_provider in ("codex", "opencode") and install_meta.get("ENABLE_AGENTS") == "0":
            prov_allowed_by_install = False
        elif t3_provider == "claude" and install_meta.get("ENABLE_CLAUDE") == "0":
            prov_allowed_by_install = False

    can_orch = bool(enabled and not hidden_in_t3 and tier >= 2 and prov_allowed_by_install)
    can_del = bool(enabled and not hidden_in_t3 and cap_can_delegate)
    return {
        "capability_tier": tier,
        "can_orchestrate": can_orch,
        "can_delegate": can_del,
    }


def load_role_policy(state_dir=None):
    rpath = _role_policy_path(state_dir)
    glob_cfg = dict(DEFAULT_ROLE_POLICY_GLOBAL)
    models_cfg = {}
    role_priorities = {}
    role_efforts = {}
    reviewer_priorities = {}
    if os.path.isfile(rpath):
        try:
            with open(rpath, "r", encoding="utf-8") as f:
                loaded = json.load(f)
            if isinstance(loaded, dict):
                raw_g = loaded.get("global")
                if isinstance(raw_g, dict):
                    for k in DEFAULT_ROLE_POLICY_GLOBAL:
                        if k in raw_g:
                            if k == "max_critics":
                                value = raw_g[k]
                                if isinstance(value, int) and not isinstance(value, bool) and 1 <= value <= 3:
                                    glob_cfg[k] = value
                            elif k == "review_mode":
                                value = str(raw_g[k] or "").strip().lower()
                                if value in VALID_REVIEW_MODES:
                                    glob_cfg[k] = value
                            elif k in ("allow_native_readonly_scouts", "strict_turn_budgets", "enforce_reviewer_tier_floor", "allow_same_family_fallback"):
                                if isinstance(raw_g[k], bool):
                                    glob_cfg[k] = raw_g[k]
                            elif k == "warm_cache_ttl_s":
                                value = raw_g[k]
                                if isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= 3600:
                                    glob_cfg[k] = value
                            elif k == "warm_ctx_cap_k":
                                value = raw_g[k]
                                if isinstance(value, int) and not isinstance(value, bool) and (value == 0 or 32 <= value <= 1000):
                                    glob_cfg[k] = value
                            elif k == "warm_cache_ttl_by_family":
                                if isinstance(raw_g[k], dict):
                                    fam_ttls = {}
                                    for fk, fv in raw_g[k].items():
                                        fl = str(fk or "").strip().lower()
                                        if fl and isinstance(fv, int) and not isinstance(fv, bool) and 0 <= fv <= 3600:
                                            fam_ttls[fl] = fv
                                    glob_cfg[k] = fam_ttls
                            else:
                                glob_cfg[k] = bool(raw_g[k])
                raw_m = loaded.get("models")
                if isinstance(raw_m, dict):
                    for mk, mv in raw_m.items():
                        if isinstance(mv, dict):
                            models_cfg[str(mk)] = dict(mv)
                raw_rp = loaded.get("role_priorities")
                if isinstance(raw_rp, dict):
                    for sk, sv in raw_rp.items():
                        slot_u = str(sk or "").strip().upper()
                        cleaned = _dedupe_nonempty_str_list(sv)
                        if slot_u and cleaned:
                            role_priorities[slot_u] = cleaned
                raw_re = loaded.get("role_efforts")
                if isinstance(raw_re, dict):
                    for sk, sv in raw_re.items():
                        slot_u = str(sk or "").strip().upper()
                        eff_l = str(sv or "").strip().lower() if isinstance(sv, str) else ""
                        if slot_u and eff_l in VALID_ROLE_EFFORTS:
                            role_efforts[slot_u] = eff_l
                raw_revp = loaded.get("reviewer_priorities")
                if isinstance(raw_revp, dict):
                    for fk, fv in raw_revp.items():
                        fam_l = str(fk or "").strip().lower()
                        cleaned = _dedupe_nonempty_str_list(fv)
                        if fam_l and fam_l not in REVIEWER_META_KEYS and cleaned:
                            reviewer_priorities[fam_l] = cleaned
        except Exception:
            pass
    return {
        "global": glob_cfg,
        "models": models_cfg,
        "role_priorities": role_priorities,
        "role_efforts": role_efforts,
        "reviewer_priorities": reviewer_priorities,
    }


def _save_role_policy_raw(rpath, glob_cfg, models_cfg, role_priorities=None, role_efforts=None, reviewer_priorities=None):
    max_critics = glob_cfg.get("max_critics", DEFAULT_ROLE_POLICY_GLOBAL["max_critics"])
    if not isinstance(max_critics, int) or isinstance(max_critics, bool) or not 1 <= max_critics <= 3:
        raise ValueError("max_critics must be an integer from 1 to 3")
    review_mode = str(glob_cfg.get("review_mode", DEFAULT_ROLE_POLICY_GLOBAL["review_mode"]) or "").strip().lower()
    if review_mode not in VALID_REVIEW_MODES:
        raise ValueError(f"review_mode must be one of {', '.join(VALID_REVIEW_MODES)}")
    allow_scouts = glob_cfg.get("allow_native_readonly_scouts", True)
    if not isinstance(allow_scouts, bool):
        raise ValueError("allow_native_readonly_scouts must be a boolean")
    strict_turns = glob_cfg.get("strict_turn_budgets", False)
    if not isinstance(strict_turns, bool):
        raise ValueError("strict_turn_budgets must be a boolean")
    warm_ttl = glob_cfg.get("warm_cache_ttl_s", 300)
    if not isinstance(warm_ttl, int) or isinstance(warm_ttl, bool) or not 0 <= warm_ttl <= 3600:
        raise ValueError("warm_cache_ttl_s must be an integer from 0 to 3600")
    warm_ctx_cap = glob_cfg.get("warm_ctx_cap_k", 0)
    if not isinstance(warm_ctx_cap, int) or isinstance(warm_ctx_cap, bool) or not (warm_ctx_cap == 0 or 32 <= warm_ctx_cap <= 1000):
        raise ValueError("warm_ctx_cap_k must be 0 (auto) or an integer from 32 to 1000")
    raw_fam_ttls = glob_cfg.get("warm_cache_ttl_by_family") or {}
    if not isinstance(raw_fam_ttls, dict):
        raise ValueError("warm_cache_ttl_by_family must be an object mapping family -> TTL seconds (0..3600)")
    clean_fam_ttls = {}
    for fk, fv in sorted(raw_fam_ttls.items()):
        fl = str(fk or "").strip().lower()
        if not fl or isinstance(fv, bool) or not isinstance(fv, int) or not 0 <= fv <= 3600:
            raise ValueError(f"warm_cache_ttl_by_family['{fk}'] must be an integer from 0 to 3600")
        clean_fam_ttls[fl] = fv
    enforce_tier_floor = glob_cfg.get("enforce_reviewer_tier_floor", True)
    if not isinstance(enforce_tier_floor, bool):
        raise ValueError("enforce_reviewer_tier_floor must be a boolean")
    allow_same_fam_fb = glob_cfg.get("allow_same_family_fallback", True)
    if not isinstance(allow_same_fam_fb, bool):
        raise ValueError("allow_same_family_fallback must be a boolean")
    clean_models = {}
    for mk, mv in sorted(models_cfg.items()):
        if not isinstance(mv, dict) or not mv:
            continue
        item = {}
        if "can_orchestrate" in mv and mv["can_orchestrate"] is not None:
            item["can_orchestrate"] = bool(mv["can_orchestrate"])
        if "can_delegate" in mv and mv["can_delegate"] is not None:
            item["can_delegate"] = bool(mv["can_delegate"])
        if "capability_tier" in mv and mv["capability_tier"] is not None:
            tval = int(mv["capability_tier"])
            if tval not in (1, 2, 3):
                raise ValueError(f"Invalid capability_tier '{mv['capability_tier']}' (must be 1, 2, or 3)")
            item["capability_tier"] = tval
        if item:
            clean_models[mk] = item

    clean_rp = {}
    for sk, sv in sorted((role_priorities or {}).items()):
        slot_u = str(sk or "").strip().upper()
        cleaned = _dedupe_nonempty_str_list(sv)
        if slot_u and cleaned:
            clean_rp[slot_u] = cleaned

    clean_re = {}
    for sk, sv in sorted((role_efforts or {}).items()):
        slot_u = str(sk or "").strip().upper()
        eff_l = str(sv or "").strip().lower() if isinstance(sv, str) else ""
        if slot_u and eff_l:
            if eff_l not in VALID_ROLE_EFFORTS:
                raise ValueError(f"Invalid role effort '{sv}' for slot '{slot_u}' (valid: {', '.join(VALID_ROLE_EFFORTS)})")
            clean_re[slot_u] = eff_l

    clean_revp = {}
    for fk, fv in sorted((reviewer_priorities or {}).items()):
        fam_l = str(fk or "").strip().lower()
        cleaned = _dedupe_nonempty_str_list(fv)
        if fam_l and fam_l not in REVIEWER_META_KEYS and cleaned:
            clean_revp[fam_l] = cleaned

    global_out = {}
    for k in DEFAULT_ROLE_POLICY_GLOBAL:
        if k == "max_critics":
            global_out[k] = max_critics
        elif k == "review_mode":
            global_out[k] = review_mode
        elif k == "allow_native_readonly_scouts":
            global_out[k] = allow_scouts
        elif k == "strict_turn_budgets":
            global_out[k] = strict_turns
        elif k == "warm_cache_ttl_s":
            global_out[k] = warm_ttl
        elif k == "warm_cache_ttl_by_family":
            global_out[k] = clean_fam_ttls
        elif k == "warm_ctx_cap_k":
            global_out[k] = warm_ctx_cap
        elif k == "enforce_reviewer_tier_floor":
            global_out[k] = enforce_tier_floor
        elif k == "allow_same_family_fallback":
            global_out[k] = allow_same_fam_fb
        else:
            global_out[k] = bool(glob_cfg.get(k, DEFAULT_ROLE_POLICY_GLOBAL[k]))
    doc = {
        "updated_at": utc_now().strftime("%Y-%m-%dT%H:%M:%SZ"),
        "global": global_out,
        "models": clean_models,
    }
    if clean_rp:
        doc["role_priorities"] = clean_rp
    if clean_re:
        doc["role_efforts"] = clean_re
    if clean_revp:
        doc["reviewer_priorities"] = clean_revp
    atomic_write_text(rpath, json.dumps(doc, indent=2, ensure_ascii=False) + "\n")
    return doc


def resolve_role_policy_for_model(policy_models, key, model_id, defaults):
    eff = dict(defaults)
    customized = False
    for cand in (f"*:{model_id}", model_id, key):
        ov = policy_models.get(cand)
        if isinstance(ov, dict):
            customized = True
            if "capability_tier" in ov and ov["capability_tier"] in (1, 2, 3):
                eff["capability_tier"] = int(ov["capability_tier"])
            if "can_orchestrate" in ov and ov["can_orchestrate"] is not None:
                eff["can_orchestrate"] = bool(ov["can_orchestrate"])
            if "can_delegate" in ov and ov["can_delegate"] is not None:
                eff["can_delegate"] = bool(ov["can_delegate"])
    eff["capability_tier_label"] = TIER_LABELS.get(eff["capability_tier"], "T2")
    eff["role_customized"] = customized
    return eff


RULE_BLOCK_START = "<!-- T3_DISPATCH_START -->"
RULE_BLOCK_END = "<!-- T3_DISPATCH_END -->"
_RULE_BLOCK_RE = re.compile(re.escape(RULE_BLOCK_START) + r"[\s\S]*?" + re.escape(RULE_BLOCK_END))


def build_global_rule_block(provider=""):
    oc_note = (
        " (in OpenCode, MCP tools are prefixed as `t3-dispatch_dispatch_plan` / `t3-dispatch_dispatch_verify`)"
        if provider == "opencode"
        else ""
    )
    return (
        f"{RULE_BLOCK_START}\n"
        "## T3 Dispatch Pre-Flight Triage (Top-Level T3 Orchestrator Only)\n"
        "When T3 `delegate_task` is available and you are the top-level thread (NEVER inside a delegated subagent/worker): "
        "triage BEFORE delegating. Keep Q&A, planning, 1-2 file edits (<=3 rounds), and same-provider lightweight lookups "
        "or native fork subagents (`Agent`/`spawn_agent`/`invoke_subagent`) native. Load `t3-dispatch` "
        f"(`dispatch_plan` -> `delegate_task` -> `dispatch_verify`){oc_note} when needing cross-provider/cross-family routing, "
        "worktree isolation, quota safety, or Stage-1 diff gates:\n"
        "- **Delegate via `t3-dispatch`**: (1) `SCANNER`: cross-provider bulk web/doc/repo scans or >=3-file mechanical edits; "
        "(2) `MAPPER`: unfamiliar multi-module/architecture/PDF/spec mapping; "
        "(3) `BUILDER`: >=3-file or cross-layer builds/refactors, TDD loops, or >=2 parallel tasks (`tasks:[...]`); pass `profile=\"critical\"` for finance/shared-lib/low-fault-tolerance repos (skips T1 -> T2+ high effort); "
        "(4) `DEEP_RCA`: hard/flaky/race/perf bugs, security/arch/pre-code audits (`cross_family=true`), or >3-round stall; "
        "(5) `VISUAL_DATA`: UI/screenshot/GUI checks or CSV/plot scripts; "
        "(6) **Cross-Family Reviews**: PR/branch/diff reviews.\n"
        f"{RULE_BLOCK_END}"
    )


def provider_global_rule_targets(home_dir=None):
    """Canonical global rule files across Antigravity, Codex, OpenCode, and Claude Code."""
    hdir = home_dir or os.path.expanduser("~")
    xdg_cfg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(hdir, ".config")
    codex_home = os.environ.get("CODEX_HOME") or os.path.join(hdir, ".codex")
    claude_home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(hdir, ".claude")
    gemini_home = os.path.join(hdir, ".gemini")
    opencode_home = os.path.join(xdg_cfg, "opencode")
    return [
        ("antigravity", gemini_home, os.path.join(gemini_home, "GEMINI.md")),
        ("codex", codex_home, os.path.join(codex_home, "AGENTS.md")),
        ("opencode", opencode_home, os.path.join(opencode_home, "AGENTS.md")),
        ("claude", claude_home, os.path.join(claude_home, "CLAUDE.md")),
    ]


def upsert_managed_rule_block(file_path, provider="", dry_run=False):
    write_p = os.path.realpath(file_path) if (os.path.islink(file_path) and os.path.exists(file_path)) else file_path
    txt = ""
    if os.path.isfile(write_p):
        with open(write_p, "r", encoding="utf-8") as f:
            txt = f.read()
    block = build_global_rule_block(provider)
    if _RULE_BLOCK_RE.search(txt):
        new_txt = _RULE_BLOCK_RE.sub(lambda _m: block, txt, count=1)
    else:
        stripped = txt.rstrip()
        new_txt = f"{stripped}\n\n{block}\n" if stripped else f"{block}\n"
    if new_txt == txt:
        return {"changed": False, "present": True, "path": file_path}
    if not dry_run:
        atomic_write_text(write_p, new_txt)
    return {"changed": True, "present": True, "path": file_path}


def remove_managed_rule_block(file_path, dry_run=False):
    if not os.path.exists(file_path):
        return {"changed": False, "removed_file": False, "path": file_path}
    is_sym = os.path.islink(file_path)
    write_p = os.path.realpath(file_path) if is_sym else file_path
    if not os.path.isfile(write_p):
        return {"changed": False, "removed_file": False, "path": file_path}
    with open(write_p, "r", encoding="utf-8") as f:
        txt = f.read()
    if RULE_BLOCK_START not in txt:
        return {"changed": False, "removed_file": False, "path": file_path}
    cleaned = re.sub(r"\n{3,}", "\n\n", _RULE_BLOCK_RE.sub("", txt)).strip()
    if not cleaned:
        if not dry_run:
            if is_sym:
                atomic_write_text(write_p, "")
            else:
                os.unlink(write_p)
        return {"changed": True, "removed_file": not is_sym, "path": file_path}
    if not dry_run:
        atomic_write_text(write_p, cleaned + "\n")
    return {"changed": True, "removed_file": False, "path": file_path}


def sync_provider_global_rules(enabled_providers, explicit_providers=None, inject_enabled=True, home_dir=None, dry_run=False):
    """Injects or strips the managed T3 Dispatch routing block across multi-agent global rule files."""
    enabled_set = set(enabled_providers or ())
    explicit_set = set(explicit_providers or ())
    injected = []
    removed = []
    for prov, prov_home, rule_file in provider_global_rule_targets(home_dir):
        should_write = (
            bool(inject_enabled)
            and (prov in enabled_set)
            and ((prov in explicit_set) or os.path.isdir(prov_home) or os.path.isfile(rule_file))
        )
        if should_write:
            upsert_managed_rule_block(rule_file, provider=prov, dry_run=dry_run)
            injected.append(prov)
        else:
            r = remove_managed_rule_block(rule_file, dry_run=dry_run)
            if r["changed"]:
                removed.append(prov)
    return {"injected": injected, "removed": removed}


def sync_provider_skill_symlinks(state_dir=None, runtime_dir=None, t3_settings_path=None):
    """Synchronizes provider-level thin SKILL.md symlinks (~/.gemini, ~/.agents, ~/.config/opencode, ~/.claude)
    and managed global rule blocks (GEMINI.md / AGENTS.md / CLAUDE.md) with the currently checked
    `can_orchestrate` models. When a provider has 0 enabled orchestrator candidates, both its skill
    symlink and its global rule block are cleanly removed so worker-only providers pay zero overhead.
    """
    sdir = state_dir or get_state_dir()
    meta = _read_install_meta(sdir)
    if not meta:
        return {"synced": False, "reason": "not_installed_environment", "linked": [], "unlinked": []}

    rdir = runtime_dir or meta.get("RUNTIME_DIR") or get_runtime_dir()
    if not os.path.isdir(rdir):
        return {"synced": False, "reason": "runtime_dir_missing", "linked": [], "unlinked": []}

    reg = build_registered_models_catalog(state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3_settings_path)
    orch_provs = {
        m["t3_provider"]
        for m in reg["models"]
        if m["enabled"] and m["can_orchestrate"]
    }

    home_dir = os.path.expanduser("~")
    xdg_cfg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(home_dir, ".config")
    opencode_home = os.path.join(xdg_cfg, "opencode")
    claude_home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(home_dir, ".claude")
    audit_rdir = rdir + "-audit"
    has_audit = os.path.isdir(audit_rdir)
    opencode_present = os.path.isdir(opencode_home) or meta.get("OPENCODE_EXPLICIT") == "1"
    claude_present = os.path.isdir(claude_home) or meta.get("CLAUDE_EXPLICIT") == "1"

    targets = [
        ("antigravity" in orch_provs, os.path.join(home_dir, ".gemini", "config", "skills"), "gemini"),
        (bool(orch_provs & {"codex", "opencode"}), os.path.join(home_dir, ".agents", "skills"), "agents"),
        ("claude" in orch_provs, os.path.join(claude_home, "skills"), "claude"),
    ]
    if opencode_present or os.path.islink(os.path.join(opencode_home, "skills", "t3-dispatch")):
        targets.append((("opencode" in orch_provs) and opencode_present, os.path.join(opencode_home, "skills"), "opencode"))

    def _sync_one_link(src_dir, dst_path, enable_flag):
        if enable_flag:
            if os.path.exists(dst_path) and not os.path.islink(dst_path):
                return False
            os.makedirs(os.path.dirname(dst_path), exist_ok=True)
            if os.path.islink(dst_path):
                cur = os.readlink(dst_path)
                if os.path.abspath(cur) == os.path.abspath(src_dir):
                    return True
            tmp_path = os.path.join(os.path.dirname(dst_path), f".{os.path.basename(dst_path)}.tmp-{os.getpid()}-{threading.get_ident()}")
            try:
                os.symlink(src_dir, tmp_path)
                os.replace(tmp_path, dst_path)
            finally:
                if os.path.islink(tmp_path):
                    os.unlink(tmp_path)
            return True
        if os.path.islink(dst_path):
            os.unlink(dst_path)
            return True
        return False

    linked = []
    unlinked = []
    for should_enable, skills_root, label in targets:
        main_link = os.path.join(skills_root, "t3-dispatch")
        audit_link = os.path.join(skills_root, "t3-dispatch-audit")
        changed_or_present = _sync_one_link(rdir, main_link, should_enable)
        if has_audit or not should_enable:
            _sync_one_link(audit_rdir, audit_link, should_enable and has_audit)
        if should_enable and changed_or_present:
            linked.append(label)
        elif (not should_enable) and changed_or_present:
            unlinked.append(label)

    explicit_provs = set(orch_provs & {"antigravity", "codex", "claude"})
    if opencode_present and "opencode" in orch_provs:
        explicit_provs.add("opencode")
    for p, mkey in (("antigravity", "GEMINI_EXPLICIT"), ("codex", "CODEX_EXPLICIT"), ("opencode", "OPENCODE_EXPLICIT"), ("claude", "CLAUDE_EXPLICIT")):
        if meta.get(mkey) == "1":
            explicit_provs.add(p)
    rule_res = sync_provider_global_rules(
        enabled_providers=orch_provs,
        explicit_providers=explicit_provs,
        inject_enabled=(meta.get("INJECT_GLOBAL_RULES", "1") != "0"),
        home_dir=home_dir,
    )

    return {
        "synced": True,
        "active_orchestrator_providers": sorted(orch_provs),
        "linked": linked,
        "unlinked": unlinked,
        "rules_injected": rule_res["injected"],
        "rules_removed": rule_res["removed"],
    }


def set_model_role_policy(
    target,
    can_orchestrate=None,
    can_delegate=None,
    capability_tier=None,
    reset_default=False,
    state_dir=None,
    runtime_dir=None,
    t3_settings_path=None,
):
    sdir = state_dir or get_state_dir()
    tgt = str(target or "").strip()
    if not tgt:
        raise ValueError("'target' (e.g. 'codex:gpt-6.3-astra', 'antigravity:gemini-helium', or 'all') is required.")

    with state_lock(sdir):
        rp = load_role_policy(sdir)
        if reset_default:
            if tgt.lower() == "all":
                rp["models"] = {}
            else:
                rp["models"].pop(tgt, None)
        else:
            cur = dict(rp["models"].get(tgt) or {})
            if can_orchestrate is not None:
                cur["can_orchestrate"] = bool(can_orchestrate)
            if can_delegate is not None:
                cur["can_delegate"] = bool(can_delegate)
            if capability_tier is not None:
                t_int = int(capability_tier)
                if t_int not in (1, 2, 3):
                    raise ValueError(f"capability_tier must be 1 (T1), 2 (T2), or 3 (T3); got {capability_tier}")
                cur["capability_tier"] = t_int
            rp["models"][tgt] = cur

        doc = _save_role_policy_raw(
            _role_policy_path(sdir),
            rp["global"],
            rp["models"],
            role_priorities=rp["role_priorities"],
            role_efforts=rp["role_efforts"],
            reviewer_priorities=rp["reviewer_priorities"],
        )
        sync_res = (
            sync_provider_skill_symlinks(state_dir=sdir, runtime_dir=runtime_dir, t3_settings_path=t3_settings_path)
            if rp["global"].get("auto_sync_provider_symlinks", True)
            else {"synced": False}
        )
    return {"target": tgt, "policy": doc["models"].get(tgt), "symlink_sync": sync_res}


def set_global_role_policy(updates, state_dir=None, runtime_dir=None, t3_settings_path=None):
    sdir = state_dir or get_state_dir()
    with state_lock(sdir):
        rp = load_role_policy(sdir)
        for k in DEFAULT_ROLE_POLICY_GLOBAL:
            if k in updates and updates[k] is not None:
                if k == "max_critics":
                    value = updates[k]
                    if not isinstance(value, int) or isinstance(value, bool) or not 1 <= value <= 3:
                        raise ValueError("max_critics must be an integer from 1 to 3")
                    rp["global"][k] = value
                elif k == "review_mode":
                    value = str(updates[k] or "").strip().lower() if isinstance(updates[k], str) else ""
                    if value not in VALID_REVIEW_MODES:
                        raise ValueError(f"review_mode must be one of {', '.join(VALID_REVIEW_MODES)}")
                    rp["global"][k] = value
                elif k == "warm_cache_ttl_s":
                    value = updates[k]
                    if not isinstance(value, int) or isinstance(value, bool) or not 0 <= value <= 3600:
                        raise ValueError("warm_cache_ttl_s must be an integer from 0 to 3600")
                    rp["global"][k] = value
                elif k == "warm_ctx_cap_k":
                    value = updates[k]
                    if not isinstance(value, int) or isinstance(value, bool) or not (value == 0 or 32 <= value <= 1000):
                        raise ValueError("warm_ctx_cap_k must be 0 (auto) or an integer from 32 to 1000")
                    rp["global"][k] = value
                elif k == "warm_cache_ttl_by_family":
                    value = updates[k]
                    if not isinstance(value, dict):
                        raise ValueError("warm_cache_ttl_by_family must be an object mapping family -> TTL seconds (0..3600)")
                    clean_f = {}
                    for fk, fv in value.items():
                        fl = str(fk or "").strip().lower()
                        if not fl or isinstance(fv, bool) or not isinstance(fv, int) or not 0 <= fv <= 3600:
                            raise ValueError(f"warm_cache_ttl_by_family['{fk}'] must be an integer from 0 to 3600")
                        clean_f[fl] = fv
                    rp["global"][k] = clean_f
                else:
                    if not isinstance(updates[k], bool):
                        raise ValueError(f"{k} must be a boolean")
                    rp["global"][k] = updates[k]
        doc = _save_role_policy_raw(
            _role_policy_path(sdir),
            rp["global"],
            rp["models"],
            role_priorities=rp["role_priorities"],
            role_efforts=rp["role_efforts"],
            reviewer_priorities=rp["reviewer_priorities"],
        )
        sync_res = (
            sync_provider_skill_symlinks(state_dir=sdir, runtime_dir=runtime_dir, t3_settings_path=t3_settings_path)
            if rp["global"].get("auto_sync_provider_symlinks", True)
            else {"synced": False}
        )
    return {"global": doc["global"], "symlink_sync": sync_res}


def set_role_priority(slot, models=None, default_effort=None, reset_default=False, state_dir=None, runtime_dir=None):
    """Sets strict ordered model priority queue and/or default_effort override for a role slot,
    or resets slot (or 'ALL') back to routing.toml defaults.
    """
    sdir = state_dir or get_state_dir()
    slot_u = str(slot or "").strip().upper()
    if not slot_u:
        raise ValueError("'slot' is required (e.g. 'BUILDER', 'SCANNER', 'MAPPER', 'DEEP_RCA', 'VISUAL_DATA').")

    cfgs = load_state_configs(state_dir=sdir, runtime_dir=runtime_dir)
    configured_slots = {
        str(r.get("slot", "")).strip().upper()
        for r in cfgs["routing_doc"].get("roles", [])
        if str(r.get("slot", "")).strip()
    }
    valid_slots = set(VALID_ROLE_SLOTS) | configured_slots

    if reset_default:
        if slot_u != "ALL" and slot_u not in valid_slots:
            raise ValueError(f"Invalid role slot '{slot}' (valid: {', '.join(sorted(valid_slots))}, or 'ALL' when reset_default=True).")
        with state_lock(sdir):
            rp = load_role_policy(sdir)
            if slot_u == "ALL":
                rp["role_priorities"] = {}
                rp["role_efforts"] = {}
            else:
                rp["role_priorities"].pop(slot_u, None)
                rp["role_efforts"].pop(slot_u, None)
            _save_role_policy_raw(
                _role_policy_path(sdir),
                rp["global"],
                rp["models"],
                role_priorities=rp["role_priorities"],
                role_efforts=rp["role_efforts"],
                reviewer_priorities=rp["reviewer_priorities"],
            )
        return {
            "slot": slot_u,
            "models": None,
            "default_effort": None,
            "customized": False,
        }

    if slot_u == "ALL" or slot_u not in valid_slots:
        raise ValueError(f"Invalid role slot '{slot}' (valid: {', '.join(sorted(valid_slots))}).")
    if models is None and default_effort is None:
        raise ValueError("Either 'models' or 'default_effort' (or reset_default=True) is required.")

    cleaned_models = None
    if models is not None:
        if not isinstance(models, list) or not models:
            raise ValueError("'models' must be a non-empty list of non-empty model ID strings.")
        cleaned_models = []
        seen = set()
        for raw in models:
            if not isinstance(raw, str) or not raw.strip():
                raise ValueError("Every item in 'models' must be a non-empty string.")
            mid = raw.strip()
            if mid not in seen:
                seen.add(mid)
                cleaned_models.append(mid)

    has_effort = default_effort is not None
    clear_effort = False
    eff_val = None
    if has_effort:
        if not isinstance(default_effort, str):
            raise ValueError(f"Invalid default_effort '{default_effort}' (valid: {', '.join(VALID_ROLE_EFFORTS)}, or 'default'/'reset'/'clear').")
        eff_l = default_effort.strip().lower()
        if eff_l in ("", "default", "reset", "clear"):
            clear_effort = True
        elif eff_l in VALID_ROLE_EFFORTS:
            eff_val = eff_l
        else:
            raise ValueError(f"Invalid default_effort '{default_effort}' (valid: {', '.join(VALID_ROLE_EFFORTS)}, or 'default'/'reset'/'clear').")

    with state_lock(sdir):
        rp = load_role_policy(sdir)
        if cleaned_models is not None:
            rp["role_priorities"][slot_u] = cleaned_models
        if has_effort:
            if clear_effort:
                rp["role_efforts"].pop(slot_u, None)
            else:
                rp["role_efforts"][slot_u] = eff_val
        _save_role_policy_raw(
            _role_policy_path(sdir),
            rp["global"],
            rp["models"],
            role_priorities=rp["role_priorities"],
            role_efforts=rp["role_efforts"],
            reviewer_priorities=rp["reviewer_priorities"],
        )
        out_models = rp["role_priorities"].get(slot_u)
        out_eff = rp["role_efforts"].get(slot_u)
        customized = (slot_u in rp["role_priorities"]) or (slot_u in rp["role_efforts"])
    return {
        "slot": slot_u,
        "models": list(out_models) if out_models is not None else None,
        "default_effort": out_eff,
        "customized": customized,
    }


def set_reviewer_priority(author_family, models=None, reset_default=False, state_dir=None):
    """Sets strict ordered cross-family reviewer priority queue for an author family,
    or resets author_family (or 'all') back to routing.toml [reviewers] defaults.
    """
    sdir = state_dir or get_state_dir()
    fam = str(author_family or "").strip().lower()
    if not fam or fam in REVIEWER_META_KEYS or fam.startswith("deep_arch_reviewer_for_"):
        raise ValueError(f"Invalid author_family '{author_family}'.")

    if reset_default:
        with state_lock(sdir):
            rp = load_role_policy(sdir)
            if fam == "all":
                rp["reviewer_priorities"] = {}
            else:
                rp["reviewer_priorities"].pop(fam, None)
            _save_role_policy_raw(
                _role_policy_path(sdir),
                rp["global"],
                rp["models"],
                role_priorities=rp["role_priorities"],
                role_efforts=rp["role_efforts"],
                reviewer_priorities=rp["reviewer_priorities"],
            )
        return {
            "author_family": fam,
            "models": None,
            "customized": False,
        }

    if fam == "all":
        raise ValueError("'all' is only allowed when reset_default=True.")
    if not isinstance(models, list) or not models:
        raise ValueError("'models' must be a non-empty list of non-empty model ID strings.")
    cleaned_models = []
    seen = set()
    for raw in models:
        if not isinstance(raw, str) or not raw.strip():
            raise ValueError("Every item in 'models' must be a non-empty string.")
        mid = raw.strip()
        if mid not in seen:
            seen.add(mid)
            cleaned_models.append(mid)

    with state_lock(sdir):
        rp = load_role_policy(sdir)
        rp["reviewer_priorities"][fam] = cleaned_models
        _save_role_policy_raw(
            _role_policy_path(sdir),
            rp["global"],
            rp["models"],
            role_priorities=rp["role_priorities"],
            role_efforts=rp["role_efforts"],
            reviewer_priorities=rp["reviewer_priorities"],
        )
    return {
        "author_family": fam,
        "models": list(cleaned_models),
        "customized": True,
    }


DRIVER_TO_PROVIDER = {
    "antigravity": "antigravity",
    "gemini": "antigravity",
    "agy": "antigravity",
    "codex": "codex",
    "codexagent": "codex",
    "openai": "codex",
    "claude": "claude",
    "claudeagent": "claude",
    "claude-code": "claude",
    "anthropic": "claude",
    "opencode": "opencode",
}


def normalize_driver(raw_driver):
    key = re.sub(r"[^a-z0-9-]", "", str(raw_driver or "").lower())
    return DRIVER_TO_PROVIDER.get(key, str(raw_driver or "opencode").lower())


# Reasoning-effort option ids differ per T3 driver (see orchestrator_capabilities models[].options[].id).
EFFORT_OPTION_IDS = ("reasoningEffort", "thought_level", "effort", "reasoning_effort", "thinkingLevel")
# Fallback used only when no live capabilities snapshot describes the model.
DEFAULT_EFFORT_OPTION_BY_PROVIDER = {"codex": "reasoningEffort", "antigravity": "thought_level", "claude": "effort"}
EFFORT_ORDER = ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")
# T3 delegate_task `role` enum mapping for t3-dispatch ticket modes.
T3_TASK_ROLE_BY_MODE = {"edit": "implementation", "read_only": "research", "review": "review"}


def pick_effort_option(options):
    """Return (option_id, values) of the reasoning-effort option in a capabilities `options` payload."""
    if isinstance(options, list):
        for opt in options:
            if isinstance(opt, dict) and str(opt.get("id") or "") in EFFORT_OPTION_IDS:
                vals = [str(v) for v in (opt.get("values") or []) if isinstance(v, (str, int))]
                return str(opt["id"]), vals
    elif isinstance(options, dict):
        for oid in EFFORT_OPTION_IDS:
            if oid in options:
                raw = options[oid]
                return oid, [str(v) for v in raw] if isinstance(raw, list) else []
    return "", []


def nearest_legal_effort(want, legal):
    """Pick `want` if legal, else the closest legal discrete effort (ties resolve to the cheaper one).
    'auto' / 'omit' preserve adaptive-reasoning intent instead of forcing a discrete tier.
    """
    want = str(want or "medium").strip().lower()
    if want == "omit":
        return "omit"
    if want == "auto":
        return "auto"
    if want in legal or not legal:
        return want
    discrete_legal = [e for e in legal if str(e).strip().lower() not in AUTO_EFFORTS]
    pool = discrete_legal or legal

    def rank(e):
        return EFFORT_ORDER.index(e) if e in EFFORT_ORDER else EFFORT_ORDER.index("medium")

    w = rank(want)
    return min(pool, key=lambda e: (abs(rank(e) - w), rank(e)))


def _escalate_effort_step(cur_effort, target_effort, legal):
    """Step effort up one legal notch toward `target_effort` after a correctness failure.
    Both baseline and target are clamped to the destination model's `legal` efforts so a
    cross-model retry can never emit an unsupported or banned effort (including auto/omit).
    """
    cur_l = str(cur_effort or "medium").strip().lower()
    tgt_l = str(target_effort or "high").strip().lower()
    if not legal:
        return cur_l
    if cur_l in AUTO_EFFORTS:
        if cur_l in legal:
            return cur_l
        return nearest_legal_effort(tgt_l if tgt_l not in AUTO_EFFORTS else "medium", legal)
    if tgt_l in AUTO_EFFORTS:
        return nearest_legal_effort(cur_l, legal)

    def rank(e):
        return EFFORT_ORDER.index(e) if e in EFFORT_ORDER else EFFORT_ORDER.index("medium")

    cur_clamped = nearest_legal_effort(cur_l, legal)
    tgt = nearest_legal_effort(tgt_l, legal)
    cur_r = rank(cur_clamped)
    tgt_r = rank(tgt)
    if cur_r >= tgt_r:
        return cur_clamped
    higher = sorted((e for e in legal if str(e).strip().lower() not in AUTO_EFFORTS and cur_r < rank(e) <= tgt_r), key=rank)
    return higher[0] if higher else tgt


def build_delegate_task_args(
    entry, effort, task_text, title, task_role, client_request_id, isolation="", extra_options=None
):
    """Build arguments matching the T3 Code `delegate_task` schema while forward-passing unknown options."""
    target = {"providerInstanceId": entry["instance_id"], "model": entry["model_id"]}
    oid = entry.get("effort_option_id")
    if oid is None:  # not described by a live capabilities snapshot
        oid = DEFAULT_EFFORT_OPTION_BY_PROVIDER.get(str(entry.get("t3_provider") or ""), "")
    eff_l = str(effort or "").strip().lower()
    allowed_l = {str(e).strip().lower() for e in (entry.get("allowed_efforts") or [])}
    opts = {}
    if oid and eff_l:
        if eff_l == "omit":
            pass  # intentionally omit effort key
        elif eff_l == "auto":
            if "auto" in allowed_l:
                opts[oid] = "auto"  # driver explicitly exposes native 'auto' distinct from default
        else:
            opts[oid] = eff_l
    if isinstance(extra_options, dict):
        for ok, ov in extra_options.items():
            ok_s = str(ok or "").strip()
            if not ok_s or ov is None:
                continue
            # Reserve the model's effort key for policy-resolved `effort` so ticket & wire payload never drift.
            if oid and ok_s == oid:
                continue
            opts[ok_s] = ov
    if opts:
        target["options"] = opts
    args = {
        "task": task_text,
        "title": str(title or "").strip()[:80] or "t3-dispatch task",
        "role": task_role,
        "mode": "async",
        "clientRequestId": client_request_id,
        "target": target,
    }
    if isolation:
        args["isolation"] = isolation
    return args


# ---------------------------------------------------------------------------
# Repo baseline capture (locks base commit + pre-existing dirty files per ticket)
# ---------------------------------------------------------------------------
MAX_PRE_DIRTY_FILES = 2000


def _git(repo, *args, input_text=None):
    try:
        proc = subprocess.run(
            ["git", "-C", repo, *args], capture_output=True, text=True, input=input_text, timeout=30
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout if proc.returncode == 0 else None


def hash_worktree_paths(root, paths):
    """Map repo-relative paths to their current blob hash ('<deleted>' when absent)."""
    out = {}
    existing = []
    for p in paths:
        if os.path.isfile(os.path.join(root, p)):
            existing.append(p)
        else:
            out[p] = "<deleted>"
    if existing:
        res = _git(root, "hash-object", "--stdin-paths", input_text="\n".join(existing) + "\n")
        hashes = (res or "").split()
        if len(hashes) == len(existing):
            out.update(zip(existing, hashes))
        else:
            out.update({p: "<unknown>" for p in existing})
    return out


def capture_repo_baseline(repo_path, strict=False):
    """Record HEAD and pre-existing dirty files so dispatch_verify judges only the worker's diff."""
    raw_p = str(repo_path or "").strip()
    if strict and raw_p and not os.path.isdir(raw_p):
        raise ValueError(f"Invalid repo_path '{raw_p}': directory does not exist.")
    root = (_git(raw_p or ".", "rev-parse", "--show-toplevel") or "").strip()
    if not root:
        if strict and raw_p:
            raise ValueError(f"Invalid repo_path '{raw_p}': not a valid Git repository.")
        return {}
    base_sha = (_git(root, "rev-parse", "--verify", "HEAD^{commit}") or "").strip()
    fields = (_git(root, "status", "--porcelain=v1", "-z", "--untracked-files=all") or "").split("\0")
    paths = []
    i = 0
    while i < len(fields):
        rec = fields[i]
        i += 1
        if len(rec) < 4:
            continue
        code, path = rec[:2], rec[3:]
        paths.append(path)
        if "R" in code or "C" in code:  # -z rename/copy records carry the source path next
            if i < len(fields) and fields[i]:
                paths.append(fields[i])
            i += 1
    truncated = len(paths) > MAX_PRE_DIRTY_FILES
    paths = paths[:MAX_PRE_DIRTY_FILES]
    return {
        "repo_root": root,
        "base_sha": base_sha,
        "pre_dirty": hash_worktree_paths(root, paths),
        "pre_dirty_truncated": truncated,
    }


def resolve_verify_baseline(ticket, repo_path, base_ref=""):
    """Return (base_ref_used, ignore_paths) for verify-diff.sh from a locked ticket."""
    root = (_git(repo_path or ".", "rev-parse", "--show-toplevel") or "").strip()
    used = str(base_ref or "").strip()
    if not used:
        bsha = str(ticket.get("base_sha") or "")
        if bsha and root and _git(root, "cat-file", "-e", f"{bsha}^{{commit}}") is not None:
            used = bsha
        else:
            used = "HEAD"
    ignore = []
    pre = ticket.get("pre_dirty") or {}
    t_root = str(ticket.get("repo_root") or "")
    if pre and root and t_root and os.path.realpath(root) == os.path.realpath(t_root):
        now_h = hash_worktree_paths(root, list(pre.keys()))
        ignore = sorted(p for p, h in pre.items() if h != "<unknown>" and now_h.get(p) == h)
    return used, ignore


REVIEW_BUNDLE_KEEP_DAYS = 14


def _git_dispatch_dir(repo_path, subdir="", prune_glob=""):
    """Ensure <git-common-dir>/t3-dispatch[/subdir] exists and prune stale files."""
    git_dir = (_git(repo_path or ".", "rev-parse", "--path-format=absolute", "--git-common-dir") or "").strip()
    if not git_dir or not os.path.isdir(git_dir):
        return ""
    out_dir = os.path.join(git_dir, "t3-dispatch", subdir) if subdir else os.path.join(git_dir, "t3-dispatch")
    try:
        os.makedirs(out_dir, exist_ok=True)
        if prune_glob:
            cutoff = utc_now().timestamp() - REVIEW_BUNDLE_KEEP_DAYS * 86400
            for old in glob.glob(os.path.join(out_dir, prune_glob)):
                if os.path.getmtime(old) < cutoff:
                    os.unlink(old)
    except OSError:
        return ""
    return out_dir


def publish_review_bundle(repo_path, task_id, bundle_md):
    """Write the review bundle inside the repo's git dir so a sandboxed reviewer in the same checkout
    can read it. Returns the absolute path, or '' when the repo has no git dir (caller inlines)."""
    out_dir = _git_dispatch_dir(repo_path, prune_glob="review-*.md")
    if not out_dir:
        return ""
    try:
        path = os.path.join(out_dir, f"review-{task_id}.md")
        atomic_write_text(path, bundle_md)
    except OSError:
        return ""
    return path


def publish_failure_log(repo_path, task_id, log_text):
    """Write a failing verification command log inside .git/t3-dispatch/ so retries read it directly."""
    if not str(log_text or "").strip():
        return ""
    out_dir = _git_dispatch_dir(repo_path, prune_glob="fail-*.log")
    if not out_dir:
        return ""
    try:
        path = os.path.join(out_dir, f"fail-{task_id}.log")
        atomic_write_text(path, log_text)
    except OSError:
        return ""
    return path


def publish_critic_report(repo_path, task_id, report_text):
    """Write consolidated multi-critic rejection notes inside .git/t3-dispatch/."""
    if not str(report_text or "").strip():
        return ""
    out_dir = _git_dispatch_dir(repo_path, prune_glob="critic-*.md")
    if not out_dir:
        return ""
    try:
        path = os.path.join(out_dir, f"critic-{task_id}.md")
        atomic_write_text(path, report_text)
    except OSError:
        return ""
    return path


def allocate_artifact_path(repo_path, task_id):
    """Allocate a clean git-ignored output artifact path inside .git/t3-dispatch/artifacts/."""
    out_dir = _git_dispatch_dir(repo_path, subdir="artifacts", prune_glob="*.md")
    if not out_dir:
        return ""
    return os.path.join(out_dir, f"{task_id}.md")


def format_review_contract_section(ticket):
    """Render the locked task contract so Stage-2 cross-family reviewers check Spec Compliance first."""
    goal_txt = str(ticket.get("goal") or "").strip()
    if len(goal_txt) > 1200:
        goal_txt = goal_txt[:1200].rstrip() + "\n...(truncated)"
    lines = [
        "## 0. Locked Task Contract (Spec-Compliance Reference)",
        f"- **Goal**: {goal_txt or '(unspecified)'}",
    ]
    acc = [str(x).strip() for x in (ticket.get("acceptance_criteria") or []) if str(x).strip()]
    if acc:
        lines.append("- **Acceptance Criteria**:")
        for item in acc:
            lines.append(f"  - {item}")
    ng = [str(x).strip() for x in (ticket.get("non_goals") or []) if str(x).strip()]
    if ng:
        lines.append("- **Non-Goals (Out of Scope)**:")
        for item in ng:
            lines.append(f"  - {item}")
    fg = [str(x).strip() for x in (ticket.get("frozen_globs") or []) if str(x).strip()]
    if fg:
        lines.append(f"- **Frozen Contracts (Read-Only)**: `{', '.join(fg)}`")
    return "\n".join(lines) + "\n\n"


def allocate_full_diff_path(repo_path, task_id):
    """Allocate a git-ignored path for an untruncated diff when a review bundle truncates."""
    out_dir = _git_dispatch_dir(repo_path, prune_glob="full-diff-*.diff")
    if not out_dir:
        return ""
    return os.path.join(out_dir, f"full-diff-{task_id}.diff")


def build_review_pointer_task(bundle_path, full_diff_path=""):
    """Short delegate_task body that points the reviewer at the on-disk bundle."""
    extra = (
        f"\nIf the bundle diff is truncated, inspect the full diff selectively at `{full_diff_path}`."
        if full_diff_path else ""
    )
    return (
        "[Role: T3 Delegated Subagent — Cross-Family Read-Only Semantic Reviewer | Aim for 1 turn; open cited repo "
        "files or any full-diff path only when truncated or confirming a suspected defect. Do NOT load t3-dispatch. "
        "Do NOT modify files or call delegate_task.]\n\n"
        f"Read the review bundle first: `{bundle_path}`{extra}\n"
        "It contains the locked task contract (spec compliance), the Stage-1 gate certificate (already verified, "
        "do not re-run), the semantic audit mandate, any personalized reviewer guardrails, the touched-files "
        "manifest and the U15 diff. Follow its mandate.\n\n"
        "Return strictly `APPROVE` or `REJECT` with exact `path:line` evidence (<= 15 lines; if longer, write detailed notes to a file and cite `report_path`)."
    )


def infer_family(model_id, t3_provider=""):
    m = str(model_id or "").lower()
    if any(k in m for k in ("gemini", "neon", "carbon", "helium", "hydrogen", "argon")):
        return "gemini"
    if any(k in m for k in ("gpt-", "codex", "astra", "sol", "terra", "o3", "o4")):
        return "openai"
    if any(k in m for k in ("claude", "sonnet", "opus", "haiku", "fable")):
        return "anthropic"
    if "deepseek" in m:
        return "deepseek"
    if "qwen" in m:
        return "qwen"
    if "grok" in m:
        return "xai"
    return {"antigravity": "gemini", "codex": "openai", "claude": "anthropic"}.get(t3_provider, "other")


# ---------------------------------------------------------------------------
# 4. Read-Only T3 settings.json + Live Capabilities Model Registry Discovery
# ---------------------------------------------------------------------------
def inspect_t3_settings_readonly(settings_path=None):
    spath = settings_path or get_t3_settings_path()
    result = {
        "exists": False,
        "valid_json": False,
        "path": spath,
        "instances": {},
        "hidden_models": defaultdict(set),
        "model_order": defaultdict(list),
        "error": "",
    }
    if not os.path.isfile(spath):
        return result
    result["exists"] = True
    try:
        with open(spath, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception as exc:
        result["error"] = str(exc)
        return result

    if not isinstance(data, dict):
        result["error"] = "Root JSON value is not an object"
        return result

    result["valid_json"] = True

    prefs = data.get("providerModelPreferences")
    if isinstance(prefs, dict):
        for inst_id, p_obj in prefs.items():
            if isinstance(p_obj, dict):
                hm = p_obj.get("hiddenModels")
                if isinstance(hm, list):
                    result["hidden_models"][inst_id].update(str(x) for x in hm if x)
                mo = p_obj.get("modelOrder")
                if isinstance(mo, list):
                    result["model_order"][inst_id] = [str(x) for x in mo if x]

    legacy_provs = data.get("providers")
    if isinstance(legacy_provs, dict):
        for pid, pobj in legacy_provs.items():
            if not isinstance(pobj, dict):
                continue
            norm_p = normalize_driver(pobj.get("driver") or pid)
            result["instances"][pid] = {
                "instance_id": pid,
                "driver": str(pobj.get("driver") or pid),
                "t3_provider": norm_p,
                "display_name": str(pobj.get("displayName") or "").strip() or pid,
                "enabled": bool(pobj.get("enabled", True)),
                "base_url": "",
                "custom_models": _extract_custom_models(pobj),
            }

    p_instances = data.get("providerInstances")
    if isinstance(p_instances, dict):
        for inst_id, iobj in p_instances.items():
            if not isinstance(iobj, dict):
                continue
            raw_drv = str(iobj.get("driver") or inst_id)
            norm_p = normalize_driver(raw_drv)
            base_url = ""
            env_list = iobj.get("environment")
            if isinstance(env_list, list):
                for ev in env_list:
                    if isinstance(ev, dict) and not ev.get("sensitive") and not ev.get("valueRedacted"):
                        ename = str(ev.get("name") or "")
                        if "BASE_URL" in ename or "ENDPOINT" in ename:
                            base_url = str(ev.get("value") or "")
            result["instances"][inst_id] = {
                "instance_id": inst_id,
                "driver": raw_drv,
                "t3_provider": norm_p,
                "display_name": str(iobj.get("displayName") or "").strip() or inst_id,
                "enabled": bool(iobj.get("enabled", True)),
                "base_url": base_url,
                "custom_models": _extract_custom_models(iobj),
            }

    return result


def _extract_custom_models(inst_obj):
    out = []
    cfg = inst_obj.get("config") if isinstance(inst_obj.get("config"), dict) else {}
    raw_list = cfg.get("customModels")
    if not isinstance(raw_list, list):
        raw_list = inst_obj.get("customModels") if isinstance(inst_obj.get("customModels"), list) else []
    for item in raw_list:
        if isinstance(item, str) and item.strip():
            out.append({"id": item.strip(), "label": item.strip(), "max_input_k": 200, "efforts": ["low", "medium", "high"]})
        elif isinstance(item, dict):
            mid = str(item.get("id") or item.get("slug") or item.get("model") or "").strip()
            if not mid:
                continue
            ctx_raw = item.get("contextWindow") or item.get("contextLength") or item.get("max_input_k") or 200
            try:
                ctx_v = int(ctx_raw)
                if ctx_v > 2000:
                    ctx_v = ctx_v // 1000
            except (ValueError, TypeError):
                ctx_v = 200
            effs = item.get("efforts") or item.get("reasoningEfforts") or ["low", "medium", "high"]
            out.append({
                "id": mid,
                "label": str(item.get("label") or item.get("displayName") or mid),
                "max_input_k": ctx_v,
                "efforts": [str(e) for e in effs] if isinstance(effs, list) else ["low", "medium", "high"],
            })
    return out


def unwrap_capabilities_payload(payload):
    """Accept the raw tool output, an MCP envelope ({structuredContent|content[].text}) or a JSON string."""
    if isinstance(payload, str):
        try:
            payload = json.loads(payload)
        except ValueError:
            return {}
    if isinstance(payload, dict) and "providers" not in payload:
        if isinstance(payload.get("structuredContent"), dict):
            return payload["structuredContent"]
        for part in payload.get("content") or []:
            if isinstance(part, dict) and part.get("type") == "text":
                try:
                    inner = json.loads(part.get("text") or "")
                except ValueError:
                    continue
                if isinstance(inner, dict):
                    return inner
    return payload


def save_capabilities_snapshot(capabilities_payload, state_dir=None, t3_settings_path=None):
    sdir = state_dir or get_state_dir()
    capabilities_payload = unwrap_capabilities_payload(capabilities_payload)
    cache_path = os.path.join(sdir, "cache", "t3_capabilities.json")
    entries = []
    partial_instances = set()

    def _is_truncated_obj(obj):
        if not isinstance(obj, dict):
            return False
        if obj.get("truncated") is True:
            return True
        for k in ("omittedModels", "omitted_models"):
            v = obj.get(k)
            if isinstance(v, bool):
                if v:
                    return True
                continue
            try:
                if v is not None and int(v) > 0:
                    return True
            except (ValueError, TypeError):
                pass
        return False

    payload_truncated = _is_truncated_obj(capabilities_payload)

    raw_providers = []
    if isinstance(capabilities_payload, list):
        raw_providers = capabilities_payload
    elif isinstance(capabilities_payload, dict):
        for key in ("providers", "providerInstances", "instances", "models"):
            if isinstance(capabilities_payload.get(key), list):
                raw_providers = capabilities_payload[key]
                break
            elif isinstance(capabilities_payload.get(key), dict):
                for k_id, v_obj in capabilities_payload[key].items():
                    if isinstance(v_obj, dict):
                        copy_o = dict(v_obj)
                        copy_o.setdefault("instanceId", k_id)
                        raw_providers.append(copy_o)
                break

    for item in raw_providers:
        if not isinstance(item, dict):
            continue
        item_truncated = _is_truncated_obj(item) or payload_truncated
        if isinstance(item.get("models"), list):
            inst_id = str(
                item.get("providerInstanceId") or item.get("instanceId") or item.get("id")
                or item.get("provider") or "default"
            )
            if item_truncated:
                partial_instances.add(inst_id)
            t3p = normalize_driver(item.get("driverKind") or item.get("driver") or item.get("provider") or inst_id)
            constraints = item.get("constraints") if isinstance(item.get("constraints"), list) else []
            disabled_by_constraint = any("disabled" in str(c).lower() for c in constraints)
            enabled = bool(item.get("enabled", True)) and not disabled_by_constraint
            can_child = bool(
                item.get("canRunChildTask", item.get("canRunChildTasks", item.get("canDelegate", True)))
            )
            for m in item["models"]:
                if isinstance(m, str):
                    entries.append({
                        "instance_id": inst_id,
                        "t3_provider": t3p,
                        "id": m,
                        "enabled": enabled,
                        "can_delegate": can_child,
                        "efforts": ["low", "medium", "high"],
                    })
                elif isinstance(m, dict):
                    mid = str(m.get("id") or m.get("model") or m.get("slug") or "").strip()
                    if not mid:
                        continue
                    opt_id, opt_vals = pick_effort_option(m.get("options"))
                    effs = m.get("efforts") or m.get("reasoningEfforts") or opt_vals or ["low", "medium", "high"]
                    ctx_v = m.get("contextWindow") or m.get("max_input_k") or 0
                    try:
                        ctx_v = int(ctx_v)
                        if ctx_v > 2000:
                            ctx_v = ctx_v // 1000
                    except (ValueError, TypeError):
                        ctx_v = 0
                    entries.append({
                        "instance_id": inst_id,
                        "t3_provider": t3p,
                        "id": mid,
                        "label": str(m.get("label") or m.get("name") or mid),
                        "enabled": enabled and bool(m.get("enabled", True)),
                        "can_delegate": can_child and bool(m.get("canRunChildTasks", True)),
                        "efforts": [str(e) for e in effs] if isinstance(effs, list) else ["low", "medium", "high"],
                        "effort_option_id": opt_id,
                        "max_input_k": ctx_v,
                    })
        else:
            inst_id = str(
                item.get("providerInstanceId") or item.get("instanceId") or item.get("provider") or "default"
            )
            if item_truncated:
                partial_inst = str(
                    item.get("providerInstanceId") or item.get("instanceId")
                    or item.get("provider") or item.get("id") or "default"
                ).strip()
                if partial_inst:
                    partial_instances.add(partial_inst)
            mid = str(item.get("model") or item.get("id") or "").strip()
            if not mid:
                continue
            t3p = normalize_driver(item.get("driver") or item.get("provider") or inst_id)
            effs = item.get("efforts") or ["low", "medium", "high"]
            entries.append({
                "instance_id": inst_id,
                "t3_provider": t3p,
                "id": mid,
                "enabled": bool(item.get("enabled", True)),
                "can_delegate": bool(item.get("canRunChildTasks", True)),
                "efforts": [str(e) for e in effs] if isinstance(effs, list) else ["low", "medium", "high"],
            })

    with state_lock(sdir):
        if partial_instances and os.path.isfile(cache_path):
            prev_doc = {}
            try:
                with open(cache_path, "r", encoding="utf-8") as f:
                    loaded_prev = json.load(f)
                if isinstance(loaded_prev, dict):
                    prev_doc = loaded_prev
            except Exception:
                prev_doc = {}
            seen_keys = {
                (str(e.get("instance_id") or e.get("t3_provider") or "default"), str(e.get("id") or "").strip())
                for e in entries
            }
            for pm in prev_doc.get("models") or []:
                if not isinstance(pm, dict):
                    continue
                p_iid = str(pm.get("instance_id") or pm.get("t3_provider") or "default")
                p_mid = str(pm.get("id") or "").strip()
                if p_iid in partial_instances and p_mid and (p_iid, p_mid) not in seen_keys:
                    entries.append(dict(pm))
                    seen_keys.add((p_iid, p_mid))

        doc = {
            "synced_at": utc_now().strftime("%Y-%m-%dT%H:%M:%SZ"),
            "settings_fingerprint": t3_settings_fingerprint(t3_settings_path),
            "partial_instances": sorted(partial_instances),
            "models": entries,
        }
        atomic_write_text(cache_path, json.dumps(doc, indent=2) + "\n")
    return doc


# ---------------------------------------------------------------------------
# 5. Load User Configs, Prompts, Quirks & Outcomes Telemetry
# ---------------------------------------------------------------------------
def load_state_configs(state_dir=None, runtime_dir=None):
    sdir = state_dir or get_state_dir()
    rdir = runtime_dir or get_runtime_dir()
    tmpl_dir = os.path.join(rdir, "skills", "t3-dispatch", "templates")
    if not os.path.isdir(tmpl_dir):
        tmpl_dir = os.path.join(rdir, "templates")

    def _load_or_example(fname, ex_name):
        p = os.path.join(sdir, fname)
        if os.path.isfile(p):
            return load_toml_file(p)
        ex = os.path.join(tmpl_dir, ex_name)
        if os.path.isfile(ex):
            return load_toml_file(ex)
        return {}

    channels_doc = _load_or_example("channels.toml", "channels.example.toml")
    routing_doc = _load_or_example("routing.toml", "routing.example.toml")
    prompts_doc = _load_or_example("model-prompts.toml", "model-prompts.example.toml")

    quirks = []
    qdir = os.path.join(sdir, "quirks")
    if os.path.isdir(qdir):
        for qf in sorted(glob.glob(os.path.join(qdir, "*.toml"))):
            quirks.extend(load_toml_file(qf).get("quirks", []))
    elif os.path.isfile(os.path.join(sdir, "quirks.toml")):
        quirks.extend(load_toml_file(os.path.join(sdir, "quirks.toml")).get("quirks", []))
    elif os.path.isfile(os.path.join(tmpl_dir, "quirks.example.toml")):
        quirks.extend(load_toml_file(os.path.join(tmpl_dir, "quirks.example.toml")).get("quirks", []))

    cap_cache = {}
    cap_path = os.path.join(sdir, "cache", "t3_capabilities.json")
    if os.path.isfile(cap_path):
        try:
            with open(cap_path, "r", encoding="utf-8") as f:
                cap_cache = json.load(f)
        except Exception:
            cap_cache = {}

    return {
        "channels_doc": channels_doc,
        "routing_doc": routing_doc,
        "prompts_doc": prompts_doc,
        "quirks": quirks,
        "cap_cache": cap_cache,
    }


def summarize_telemetry(state_dir=None, now_dt=None, days=7):
    """Aggregates outcomes.jsonl while strictly excluding UNAVAILABLE_QUOTA events
    from quality win_rate_pct denominators and failure counts!
    """
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    cutoff = now_dt - datetime.timedelta(days=days)
    ledger = os.environ.get("T3_DISPATCH_LEDGER") or os.path.join(sdir, "telemetry", "outcomes.jsonl")

    by_model = defaultdict(lambda: {
        "runs": 0, "passes": 0, "shortcut_fails": 0, "scope_fails": 0,
        "cmd_fails": 0, "quota_events": 0, "429_total": 0, "turns_sum": 0,
        "first_pass_runs": 0, "first_pass_passes": 0,
        "worker_elapsed_sum": 0, "worker_elapsed_cnt": 0,
        "chains": {},
        "domains": defaultdict(lambda: [0, 0])
    })
    by_channel = defaultdict(lambda: {"runs": 0, "passes": 0, "429_total": 0, "quota_events": 0})
    by_effort = defaultdict(lambda: {
        "runs": 0, "passes": 0, "worker_elapsed_sum": 0, "worker_elapsed_cnt": 0,
        "tokens_total": 0, "cost_usd_total": 0.0, "token_runs": 0, "cost_runs": 0,
    })
    by_role = defaultdict(lambda: {"runs": 0, "passes": 0, "worker_elapsed_sum": 0, "worker_elapsed_cnt": 0})
    all_root_attempts = defaultdict(int)
    tax = {
        "edit_runs": 0, "edit_passes": 0, "alt_review_triggered": 0, "high_risk_count": 0,
        "cmd0_edit_count": 0, "verify_duration_sum": 0, "verify_duration_cnt": 0,
        "worker_elapsed_sum": 0, "worker_elapsed_cnt": 0, "warm_reused_runs": 0,
        "brief_bytes_sum": 0, "brief_bytes_cnt": 0,
        "usage_reported_runs": 0, "token_reported_runs": 0, "cost_reported_runs": 0, "cost_reported_passes": 0,
        "input_tokens_total": 0, "output_tokens_total": 0,
        "cached_tokens_total": 0, "reasoning_tokens_total": 0, "cost_usd_total": 0.0,
    }
    total_quality_runs = 0
    total_quota_events = 0

    if os.path.isfile(ledger):
        with open(ledger, "r", encoding="utf-8") as f:
            for raw in f:
                line = raw.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                except json.JSONDecodeError:
                    continue
                dt = parse_iso_utc(rec.get("ts", ""))
                if not dt or dt < cutoff:
                    continue
                mid = str(rec.get("model") or "unknown")
                cid = str(rec.get("channel") or "default")
                dom = str(rec.get("domain") or "general")
                eff_k = str(rec.get("effort") or "unspecified").lower()
                role_k = str(rec.get("role") or "unknown").upper()
                mode_k = str(rec.get("mode") or "edit").lower()
                st = str(rec.get("stage1") or "")
                h429 = int(rec.get("http_429") or 0)
                turns = int(rec.get("turns") or 0)
                attempt = int(rec.get("attempt") or 1)
                root_id = str(rec.get("root_task_id") or rec.get("task_id") or "")
                w_elapsed = int(rec.get("worker_elapsed_s") or 0)
                v_dur = int(rec.get("duration_s") or 0)
                cmd_cnt = int(rec.get("cmd_count") or 0)
                warm_r = int(rec.get("warm_rounds") or 0)
                b_bytes = int(rec.get("brief_bytes") or 0)

                bm = by_model[mid]
                bc = by_channel[cid]

                # Core decoupling: quota exhaustion is NOT a model quality failure!
                if st == "UNAVAILABLE_QUOTA":
                    total_quota_events += 1
                    bm["quota_events"] += 1
                    bc["quota_events"] += 1
                    continue

                total_quality_runs += 1
                bm["runs"] += 1
                bm["429_total"] += h429
                bm["turns_sum"] += turns
                if w_elapsed > 0:
                    bm["worker_elapsed_sum"] += w_elapsed
                    bm["worker_elapsed_cnt"] += 1
                    tax["worker_elapsed_sum"] += w_elapsed
                    tax["worker_elapsed_cnt"] += 1
                if v_dur >= 0:
                    tax["verify_duration_sum"] += v_dur
                    tax["verify_duration_cnt"] += 1
                if warm_r > 0:
                    tax["warm_reused_runs"] += 1
                if b_bytes > 0:
                    tax["brief_bytes_sum"] += b_bytes
                    tax["brief_bytes_cnt"] += 1

                be = by_effort[eff_k]
                be["runs"] += 1
                if w_elapsed > 0:
                    be["worker_elapsed_sum"] += w_elapsed
                    be["worker_elapsed_cnt"] += 1
                br = by_role[role_k]
                br["runs"] += 1
                if w_elapsed > 0:
                    br["worker_elapsed_sum"] += w_elapsed
                    br["worker_elapsed_cnt"] += 1

                in_tok = rec.get("input_tokens")
                out_tok = rec.get("output_tokens")
                cache_tok = rec.get("cached_tokens")
                reas_tok = rec.get("reasoning_tokens")
                cost_v = rec.get("cost_usd_est") if rec.get("cost_usd_est") is not None else rec.get("cost_usd")
                has_tokens = any(v is not None for v in (in_tok, out_tok, cache_tok, reas_tok))
                has_cost = cost_v is not None
                if has_tokens or has_cost:
                    tax["usage_reported_runs"] += 1
                if has_tokens:
                    tax["token_reported_runs"] += 1
                    be["token_runs"] += 1
                    it = int(in_tok or 0)
                    ot = int(out_tok or 0)
                    ct = int(cache_tok or 0)
                    rt = int(reas_tok or 0)
                    tax["input_tokens_total"] += it
                    tax["output_tokens_total"] += ot
                    tax["cached_tokens_total"] += ct
                    tax["reasoning_tokens_total"] += rt
                    be["tokens_total"] += it + ot
                if has_cost:
                    tax["cost_reported_runs"] += 1
                    be["cost_runs"] += 1
                    cv = float(cost_v)
                    tax["cost_usd_total"] += cv
                    be["cost_usd_total"] += cv
                    if st == "PASS":
                        tax["cost_reported_passes"] += 1
                if root_id:
                    all_root_attempts[root_id] += 1

                if mode_k == "edit":
                    tax["edit_runs"] += 1
                    if cmd_cnt == 0:
                        tax["cmd0_edit_count"] += 1
                    if st == "PASS":
                        tax["edit_passes"] += 1
                        if rec.get("needs_alt_review"):
                            tax["alt_review_triggered"] += 1
                        rr_set = {x.strip() for x in str(rec.get("risk_reasons") or "").split(",") if x.strip() and x.strip() != "none"}
                        if rec.get("high_risk") is True or bool(rr_set & set(SEMANTIC_HIGH_RISK_TRIGGERS)):
                            tax["high_risk_count"] += 1

                if attempt == 1:
                    bm["first_pass_runs"] += 1
                    if st == "PASS":
                        bm["first_pass_passes"] += 1
                if root_id:
                    ch_st = bm["chains"].setdefault(root_id, {"attempts": 0, "passed": False})
                    ch_st["attempts"] += 1
                    if st == "PASS":
                        ch_st["passed"] = True
                bm["domains"][dom][1] += 1
                if st == "PASS":
                    bm["passes"] += 1
                    bm["domains"][dom][0] += 1
                    be["passes"] += 1
                    br["passes"] += 1
                elif st == "FAIL_SHORTCUT":
                    bm["shortcut_fails"] += 1
                elif st == "FAIL_SCOPE":
                    bm["scope_fails"] += 1
                elif st == "FAIL_CMD":
                    bm["cmd_fails"] += 1

                bc["runs"] += 1
                bc["429_total"] += h429
                if st == "PASS":
                    bc["passes"] += 1

    model_summary = {}
    for mid, st in by_model.items():
        r = st["runs"]
        fpr = st["first_pass_runs"]
        succ_chains = [c["attempts"] for c in st["chains"].values() if c["passed"]]
        model_summary[mid] = {
            "runs": r,
            "passes": st["passes"],
            "win_rate_pct": round((st["passes"] / r) * 100.0, 1) if r else None,
            "first_pass_runs": fpr,
            "first_pass_rate_pct": round((st["first_pass_passes"] / fpr) * 100.0, 1) if fpr else None,
            "attempts_per_success": round(sum(succ_chains) / len(succ_chains), 2) if succ_chains else None,
            "avg_worker_elapsed_s": round(st["worker_elapsed_sum"] / st["worker_elapsed_cnt"], 1) if st["worker_elapsed_cnt"] else None,
            "shortcut_fails": st["shortcut_fails"],
            "scope_fails": st["scope_fails"],
            "cmd_fails": st["cmd_fails"],
            "quota_events": st["quota_events"],
            "http_429": st["429_total"],
            "avg_turns": round(st["turns_sum"] / r, 1) if r else 0.0,
            "domain_win": {d: {"passes": p, "runs": tot} for d, (p, tot) in st["domains"].items()},
        }

    # Stage-2 cross-family review verdicts live in a separate ledger so they never skew Stage-1 win-rates.
    passed_roots = set()
    for _m_st in by_model.values():
        for _rid, _cst in _m_st["chains"].items():
            if _cst.get("passed"):
                passed_roots.add(_rid)
    reviews_path = os.path.join(os.path.dirname(os.path.abspath(ledger)), "reviews.jsonl")
    review_batches = set()
    by_reviewer = defaultdict(lambda: {"reviews": 0, "approves": 0, "rejects": 0, "rejected_roots": set()})
    if os.path.isfile(reviews_path):
        with open(reviews_path, "r", encoding="utf-8") as f:
            for raw in f:
                try:
                    rec = json.loads(raw)
                except json.JSONDecodeError:
                    continue
                dt = parse_iso_utc(rec.get("ts", ""))
                if not dt or dt < cutoff:
                    continue
                ms = model_summary.setdefault(str(rec.get("model") or "unknown"), {
                    "runs": 0, "passes": 0, "win_rate_pct": None, "first_pass_runs": 0,
                    "first_pass_rate_pct": None, "attempts_per_success": None, "avg_worker_elapsed_s": None,
                    "shortcut_fails": 0, "scope_fails": 0, "cmd_fails": 0,
                    "quota_events": 0, "http_429": 0, "avg_turns": 0.0, "domain_win": {},
                })
                rev_key = str(rec.get("reviewer") or "unknown")
                indiv_verdict = str(rec.get("verdict") or rec.get("aggregate_verdict") or "").lower()
                br_st = by_reviewer[rev_key]
                br_st["reviews"] += 1
                if indiv_verdict == "reject":
                    br_st["rejects"] += 1
                    rid_r = str(rec.get("root_task_id") or rec.get("task_id") or "")
                    if rid_r:
                        br_st["rejected_roots"].add(rid_r)
                else:
                    br_st["approves"] += 1
                batch_key = (str(rec.get("task_id") or ""), str(rec.get("batch_review_id") or ""))
                if rec.get("batch_review_id") and batch_key in review_batches:
                    continue
                if rec.get("batch_review_id"):
                    review_batches.add(batch_key)
                verdict = rec.get("aggregate_verdict") or rec.get("verdict")
                key = "review_rejects" if verdict == "reject" else "review_approves"
                ms[key] = ms.get(key, 0) + 1
    for ms in model_summary.values():
        ms.setdefault("review_approves", 0)
        ms.setdefault("review_rejects", 0)
    reviewer_summary = {
        rk: {
            "reviews": rv["reviews"],
            "approves": rv["approves"],
            "rejects": rv["rejects"],
            "reject_rate_pct": round((rv["rejects"] / rv["reviews"]) * 100.0, 1) if rv["reviews"] else None,
            "post_reject_passes": sum(1 for rid in rv["rejected_roots"] if rid in passed_roots),
        }
        for rk, rv in sorted(by_reviewer.items())
    }

    total_rev_approves = sum(ms["review_approves"] for ms in model_summary.values())
    total_rev_rejects = sum(ms["review_rejects"] for ms in model_summary.values())
    total_reviews = total_rev_approves + total_rev_rejects
    total_passes = sum(ms["passes"] for ms in model_summary.values())
    effort_summary = {
        ek: {
            "runs": ev["runs"],
            "passes": ev["passes"],
            "win_rate_pct": round((ev["passes"] / ev["runs"]) * 100.0, 1) if ev["runs"] else None,
            "avg_worker_elapsed_s": round(ev["worker_elapsed_sum"] / ev["worker_elapsed_cnt"], 1) if ev["worker_elapsed_cnt"] else None,
            "tokens_total": ev["tokens_total"] if ev["token_runs"] else None,
            "cost_usd_total": round(ev["cost_usd_total"], 4) if ev["cost_runs"] else None,
        }
        for ek, ev in sorted(by_effort.items())
    }
    role_summary = {
        rk: {
            "runs": rv["runs"],
            "passes": rv["passes"],
            "win_rate_pct": round((rv["passes"] / rv["runs"]) * 100.0, 1) if rv["runs"] else None,
            "avg_worker_elapsed_s": round(rv["worker_elapsed_sum"] / rv["worker_elapsed_cnt"], 1) if rv["worker_elapsed_cnt"] else None,
        }
        for rk, rv in sorted(by_role.items())
    }
    ep = tax["edit_passes"]
    er = tax["edit_runs"]
    orch_tax = {
        "edit_runs": er,
        "edit_passes": ep,
        "alt_review_triggered": tax["alt_review_triggered"],
        "alt_review_rate_pct": round((tax["alt_review_triggered"] / ep) * 100.0, 1) if ep else None,
        "high_risk_count": tax["high_risk_count"],
        "high_risk_rate_pct": round((tax["high_risk_count"] / ep) * 100.0, 1) if ep else None,
        "cmd0_edit_count": tax["cmd0_edit_count"],
        "cmd0_edit_rate_pct": round((tax["cmd0_edit_count"] / er) * 100.0, 1) if er else None,
        "reviews_total": total_reviews,
        "reviews_per_edit_pass": round(total_reviews / ep, 2) if ep else None,
        "review_reject_rate_pct": round((total_rev_rejects / total_reviews) * 100.0, 1) if total_reviews else None,
        "avg_verify_duration_s": round(tax["verify_duration_sum"] / tax["verify_duration_cnt"], 1) if tax["verify_duration_cnt"] else None,
        "avg_worker_elapsed_s": round(tax["worker_elapsed_sum"] / tax["worker_elapsed_cnt"], 1) if tax["worker_elapsed_cnt"] else None,
        "warm_reused_runs": tax["warm_reused_runs"],
        "brief_bytes_avg": round(tax["brief_bytes_sum"] / tax["brief_bytes_cnt"], 1) if tax["brief_bytes_cnt"] else None,
        "usage_reported_runs": tax["usage_reported_runs"],
        "token_reported_runs": tax["token_reported_runs"],
        "cost_reported_runs": tax["cost_reported_runs"],
        "retry_amplification": round(sum(all_root_attempts.values()) / len(all_root_attempts), 2) if all_root_attempts else None,
        "input_tokens_total": tax["input_tokens_total"] if tax["token_reported_runs"] else None,
        "output_tokens_total": tax["output_tokens_total"] if tax["token_reported_runs"] else None,
        "cached_tokens_total": tax["cached_tokens_total"] if tax["token_reported_runs"] else None,
        "reasoning_tokens_total": tax["reasoning_tokens_total"] if tax["token_reported_runs"] else None,
        "cost_usd_total": round(tax["cost_usd_total"], 4) if tax["cost_reported_runs"] else None,
        "cost_per_pass_usd": round(tax["cost_usd_total"] / tax["cost_reported_passes"], 4) if tax["cost_reported_passes"] else None,
    }
    return {
        "total_runs": total_quality_runs,
        "total_quota_events": total_quota_events,
        "models": model_summary,
        "channels": dict(by_channel),
        "by_effort": effort_summary,
        "by_role": role_summary,
        "by_reviewer": reviewer_summary,
        "orchestration_tax": orch_tax,
    }


# ---------------------------------------------------------------------------
# 6. Unified Registered Model Catalog + 3-Tier Personalized Prompt Resolver
# ---------------------------------------------------------------------------
def is_entry_expired(entry, now_dt):
    exp_dt = parse_iso_utc(str(entry.get("expires_at") or ""))
    if exp_dt is None and entry.get("created_at") and entry.get("ttl_days"):
        c_dt = parse_iso_utc(str(entry.get("created_at")))
        if c_dt is not None:
            exp_dt = c_dt + datetime.timedelta(days=float(entry["ttl_days"]))
    if exp_dt is not None and exp_dt <= now_dt:
        return True, exp_dt
    return False, exp_dt


def _target_specificity_and_match(target_pat, instance_id, t3_provider, family, model_id):
    pat = str(target_pat or "").strip()
    if not pat or ":" not in pat:
        if pat in ("all", "*"):
            return 5
        return 20 if fnmatch.fnmatchcase(model_id.lower(), pat.lower()) else 0

    left, right = pat.split(":", 1)
    left_l, right_l = left.strip().lower(), right.strip().lower()
    inst_l, prov_l, fam_l, mod_l = instance_id.lower(), t3_provider.lower(), family.lower(), model_id.lower()

    if left_l == "family":
        return 10 if fnmatch.fnmatchcase(fam_l, right_l) else 0

    left_matches_inst = (left_l == inst_l)
    left_matches_prov = (left_l == prov_l)
    left_wild = (left_l == "*")

    if not (left_matches_inst or left_matches_prov or left_wild):
        return 0
    if not fnmatch.fnmatchcase(mod_l, right_l):
        return 0

    if left_wild:
        return 10 if right_l == "*" else 20
    if right_l == "*":
        return 12 if left_matches_inst else 10
    return 35 if (left_matches_inst and right_l == mod_l) else (30 if left_matches_inst else 25)


def resolve_personalized_profile(instance_id, t3_provider, family, model_id, base_model_cfg, prompts_list, quirks_list, now_dt=None):
    now_dt = now_dt or utc_now()
    matched = []
    for p in prompts_list:
        st = str(p.get("status") or "active").lower()
        if st in ("disabled", "expired", "rejected"):
            continue
        expired, exp_dt = is_entry_expired(p, now_dt)
        if expired:
            continue
        score = _target_specificity_and_match(p.get("target", ""), instance_id, t3_provider, family, model_id)
        if score > 0:
            matched.append((score, p, exp_dt))

    matched.sort(key=lambda x: x[0])

    edit_rules = []
    review_rules = []
    base_domain_strengths = [
        str(d).strip()
        for d in (base_model_cfg.get("domain_strengths", []) if isinstance(base_model_cfg.get("domain_strengths"), list) else [])
        if str(d).strip()
    ]
    base_banned_efforts = sorted({
        str(e).strip().lower()
        for e in (base_model_cfg.get("banned_efforts", []) if isinstance(base_model_cfg.get("banned_efforts"), list) else [])
        if str(e).strip()
    })
    pref_domains = list(base_domain_strengths)
    avoid_domains = []
    banned_efforts = set(base_banned_efforts)
    default_effort_override = ""
    matched_ids = []
    matched_prompts = []
    matched_quirks = []

    for q in quirks_list:
        qst = str(q.get("status") or "trial").lower()
        if qst in ("expired", "rejected", "disabled"):
            continue
        expired, _ = is_entry_expired(q, now_dt)
        if expired:
            continue
        qm = str(q.get("model") or "").strip()
        if qm == "all" or qm.lower() == model_id.lower():
            qlever = str(q.get("lever") or "brief").lower()
            qid = str(q.get("id") or "unnamed")
            rtxt = str(q.get("rule") or "").strip()
            in_brief = False
            if qlever == "brief" and rtxt and rtxt not in edit_rules:
                edit_rules.append(rtxt)
                matched_ids.append(f"quirk:{qid}")
                in_brief = True
            if (qlever == "brief" and rtxt) or qlever != "brief":
                matched_quirks.append({
                    "id": qid,
                    "model": qm,
                    "domain": str(q.get("domain") or "all"),
                    "lever": qlever,
                    "status": qst,
                    "rule": rtxt,
                    "in_brief": in_brief,
                    "word_count": len(rtxt.split()) if (qlever == "brief" and rtxt) else 0,
                    "evidence": str(q.get("evidence") or ""),
                })

    for score, p, _exp_dt in matched:
        pid = str(p.get("id") or p.get("target") or "prompt")
        matched_ids.append(pid)
        ep = str(p.get("edit_prompt") or "").strip()
        rp = str(p.get("review_prompt") or "").strip()
        if ep and ep not in edit_rules:
            edit_rules.append(ep)
        if rp and rp not in review_rules:
            review_rules.append(rp)
        p_pref = [
            str(d).strip()
            for d in (p.get("preferred_domains", []) if isinstance(p.get("preferred_domains"), list) else [])
            if str(d).strip()
        ]
        p_avoid = [
            str(d).strip()
            for d in (p.get("avoid_domains", []) if isinstance(p.get("avoid_domains"), list) else [])
            if str(d).strip()
        ]
        p_banned = [
            str(be).strip().lower()
            for be in (p.get("banned_efforts", []) if isinstance(p.get("banned_efforts"), list) else [])
            if str(be).strip()
        ]
        p_def_eff = str(p.get("default_effort") or "").strip().lower()
        for d in p_pref:
            if d not in pref_domains:
                pref_domains.append(d)
        for d in p_avoid:
            if d not in avoid_domains:
                avoid_domains.append(d)
        for be in p_banned:
            banned_efforts.add(be)
        if p_def_eff:
            default_effort_override = p_def_eff
        matched_prompts.append({
            "id": pid,
            "target": str(p.get("target") or ""),
            "status": str(p.get("status") or "active").lower(),
            "specificity": score,
            "edit_prompt": ep,
            "review_prompt": rp,
            "edit_word_count": len(ep.split()) if ep else 0,
            "review_word_count": len(rp.split()) if rp else 0,
            "preferred_domains": p_pref,
            "avoid_domains": p_avoid,
            "banned_efforts": p_banned,
            "default_effort": p_def_eff,
        })

    edit_words = sum(len(r.split()) for r in edit_rules)
    review_words = sum(len(r.split()) for r in review_rules)

    return {
        "matched_ids": matched_ids,
        "edit_rules": edit_rules,
        "review_rules": review_rules,
        "edit_word_count": edit_words,
        "review_word_count": review_words,
        "budget_ok": len(edit_rules) <= 4 and edit_words <= 120 and len(review_rules) <= 4 and review_words <= 120,
        "preferred_domains": pref_domains,
        "avoid_domains": avoid_domains,
        "banned_efforts": sorted(banned_efforts),
        "default_effort_override": default_effort_override,
        "base_domain_strengths": base_domain_strengths,
        "base_banned_efforts": base_banned_efforts,
        "matched_prompts": matched_prompts,
        "matched_quirks": matched_quirks,
    }


def _is_managed_model(m):
    if not isinstance(m, dict):
        return False
    sources = set(m.get("sources") or [])
    if "routing.toml" in sources or "t3:customModels" in sources:
        return True
    return bool(m.get("role_customized"))


def _active_acceptable_cross_family(models_list, author_fam, workhorse_floor=2, enforce_tier_floor=True):
    author_fam_l = str(author_fam or "").strip().lower()
    require_workhorse = bool(enforce_tier_floor and workhorse_floor >= 2)
    return [
        m for m in (models_list or [])
        if m.get("enabled") and m.get("can_delegate") and not m.get("disqualified_from_review")
        and str(m.get("family") or "").strip().lower() != author_fam_l
        and not m.get("quota_snoozed")
        and (int(m.get("capability_tier") or 2) >= workhorse_floor if require_workhorse else True)
    ]


def _select_cross_family_reviewers(
    models_list,
    rev_map,
    rev_queue_obj,
    author_fam,
    max_critics=3,
    high_risk=True,
    author_tier=None,
    author_model_id=None,
    enforce_tier_floor=True,
    allow_same_family_fallback=True,
):
    rev_map = rev_map or {}
    author_fam_l = str(author_fam or "").strip().lower()
    author_mid = str(author_model_id or "").strip()

    max_critics_i = int(max_critics) if max_critics is not None else 3
    target_count = min(max_critics_i, 3) if (high_risk and max_critics_i >= 2) else (1 if max_critics_i >= 1 else 0)
    if target_count <= 0:
        return []

    workhorse_floor = min(int(author_tier), 2) if author_tier is not None else 2
    peer_tier = int(author_tier) if (high_risk and author_tier is not None) else workhorse_floor
    require_workhorse = bool(enforce_tier_floor and workhorse_floor >= 2)

    def _extend_ids(dest, val):
        items = val if isinstance(val, list) else ([val] if isinstance(val, str) else [])
        for it in items:
            s = str(it or "").strip()
            if s and s not in dest:
                dest.append(s)

    configured_rev_ids = set()
    for k, v in rev_map.items():
        if str(k).strip().lower() in REVIEWER_META_KEYS:
            continue
        tmp_ids = []
        _extend_ids(tmp_ids, v)
        configured_rev_ids.update(tmp_ids)

    if rev_queue_obj and rev_queue_obj.get("models"):
        rev_queue = [str(x).strip() for x in rev_queue_obj["models"] if str(x).strip()]
    else:
        rev_queue = []
        _extend_ids(rev_queue, rev_map.get(author_fam_l))
        if author_fam != author_fam_l:
            _extend_ids(rev_queue, rev_map.get(author_fam))
        _extend_ids(rev_queue, rev_map.get(f"deep_arch_reviewer_for_{author_fam_l}"))
        if author_fam != author_fam_l:
            _extend_ids(rev_queue, rev_map.get(f"deep_arch_reviewer_for_{author_fam}"))
    rev_rank_map = {mid: idx for idx, mid in enumerate(rev_queue)}

    def _rev_instance_key(m):
        return (
            1 if m.get("quota_snoozed") else 0,
            _effective_provider_order_key(m),
            -SUBSCRIPTION_TIER_PRIORITY.get(m.get("subscription_tier", "standard"), 2),
            m["key"],
        )

    def _critic_rep_rank(m):
        tier = int(m.get("capability_tier") or 2)
        t7 = m.get("telemetry_7d") or {}
        wr = t7.get("win_rate_pct")
        first_key = rev_rank_map.get(m["model_id"], len(rev_queue) + 1000)
        return (
            0 if (not enforce_tier_floor or tier >= workhorse_floor) else 1,
            first_key,
            0 if m["model_id"] in configured_rev_ids else 1,
            1 if m.get("hidden_in_t3") else 0,
            0 if _is_managed_model(m) else 1,
            0 if (not enforce_tier_floor or tier >= peer_tier) else 1,
            -tier,
            -(float(wr) if wr is not None else 80.0),
            -int(m.get("max_input_k") or 0),
            m["model_id"],
        )

    def _same_family_rep_rank(m):
        tier = int(m.get("capability_tier") or 2)
        t7 = m.get("telemetry_7d") or {}
        wr = t7.get("win_rate_pct")
        same_as_author = 1 if (author_mid and m["model_id"] == author_mid) else 0
        return (
            0 if (not enforce_tier_floor or tier >= workhorse_floor) else 1,
            0 if _is_managed_model(m) else 1,
            same_as_author,
            1 if m.get("hidden_in_t3") else 0,
            0 if (not enforce_tier_floor or tier >= peer_tier) else 1,
            -tier,
            -(float(wr) if wr is not None else 80.0),
            -int(m.get("max_input_k") or 0),
            m["model_id"],
        )

    def _annotate(m, same_family_fb=False):
        tier = int(m.get("capability_tier") or 2)
        copy_m = dict(m)
        copy_m["_same_family_fallback"] = bool(same_family_fb)
        copy_m["_below_tier_floor"] = bool(enforce_tier_floor and tier < peer_tier)
        return copy_m

    def _pick_cross_from_pool(pool):
        by_model = defaultdict(list)
        for m in pool:
            by_model[m["model_id"]].append(m)
        model_reps = [min(grp, key=_rev_instance_key) for grp in by_model.values()]
        model_reps.sort(key=_critic_rep_rank)

        # Priority 1: 1 best eligible model per distinct non-author family (rev_queue ranked first).
        selected = []
        seen_fams = set()
        for m in model_reps:
            mfam = str(m.get("family") or "").strip().lower()
            if mfam not in seen_fams:
                seen_fams.add(mfam)
                selected.append(m)
                if len(selected) >= target_count:
                    break
        # Priority 2: If only 1 non-author family exists, pick up to 2 distinct model_ids in that family.
        if high_risk and len(selected) < target_count and len(seen_fams) == 1:
            seen_mids = {m["model_id"] for m in selected}
            for m in model_reps:
                if m["model_id"] not in seen_mids:
                    seen_mids.add(m["model_id"])
                    selected.append(m)
                    if len(selected) >= min(target_count, 2):
                        break
        return [_annotate(m, same_family_fb=False) for m in selected[:target_count]]

    # 1. Prefer active (non-snoozed) cross-family reviewers meeting the workhorse floor.
    active_acceptable_cross = _active_acceptable_cross_family(
        models_list, author_fam_l, workhorse_floor=workhorse_floor, enforce_tier_floor=enforce_tier_floor
    )
    if active_acceptable_cross:
        return _pick_cross_from_pool(active_acceptable_cross)

    # 2. Active acceptable cross-family pool is empty: attempt graceful same-family fresh-context fallback
    #    on standard-risk diffs (or on high-risk when routing.toml explicitly sets allow_same_family=true).
    if allow_same_family_fallback and (not high_risk or rev_map.get("allow_same_family") is True):
        same_fam_active = [
            m for m in (models_list or [])
            if m.get("enabled") and m.get("can_delegate") and not m.get("disqualified_from_review")
            and str(m.get("family") or "").strip().lower() == author_fam_l
            and not m.get("quota_snoozed")
        ]
        if same_fam_active:
            if require_workhorse:
                same_fam_acceptable = [m for m in same_fam_active if int(m.get("capability_tier") or 2) >= workhorse_floor]
                same_pool = same_fam_acceptable if same_fam_acceptable else same_fam_active
            else:
                same_pool = same_fam_active
            by_model_same = defaultdict(list)
            for m in same_pool:
                by_model_same[m["model_id"]].append(m)
            same_reps = [min(grp, key=_rev_instance_key) for grp in by_model_same.values()]
            same_reps.sort(key=_same_family_rep_rank)
            same_limit = min(target_count, 2) if high_risk else target_count
            return [_annotate(m, same_family_fb=True) for m in same_reps[:same_limit]]

    # 3. Strict cross-family (or no active same-family model): fall back to any remaining cross-family candidates.
    fallback_cross = [
        m for m in (models_list or [])
        if m.get("enabled") and m.get("can_delegate") and not m.get("disqualified_from_review")
        and str(m.get("family") or "").strip().lower() != author_fam_l
    ]
    if not fallback_cross:
        return []
    return _pick_cross_from_pool(fallback_cross)


def build_registered_models_catalog(state_dir=None, runtime_dir=None, t3_settings_path=None, now_dt=None):
    now_dt = now_dt or utc_now()
    sdir = state_dir or get_state_dir()
    cfgs = load_state_configs(state_dir=sdir, runtime_dir=runtime_dir)
    t3_info = inspect_t3_settings_readonly(t3_settings_path)
    telemetry = summarize_telemetry(state_dir=sdir, now_dt=now_dt, days=7)
    q_state = load_quota_state(state_dir=sdir, now_dt=now_dt)
    role_pol = load_role_policy(state_dir=sdir)
    install_meta = _read_install_meta(state_dir=sdir)

    routing_models = {str(m["id"]): m for m in cfgs["routing_doc"].get("models", []) if m.get("id")}
    prompts_list = cfgs["prompts_doc"].get("prompts", [])
    quirks_list = cfgs["quirks"]

    cap_models_by_inst = defaultdict(set)
    for cap_m in cfgs["cap_cache"].get("models", []):
        cap_iid = str(cap_m.get("instance_id") or cap_m.get("t3_provider") or "default")
        cap_mid = str(cap_m.get("id") or "").strip()
        if cap_mid:
            cap_models_by_inst[cap_iid].add(cap_mid)
    partial_cap_instances = {
        str(x).strip()
        for x in (cfgs["cap_cache"].get("partial_instances") or [])
        if str(x).strip()
    }

    catalog = {}
    inst_by_provider = defaultdict(list)
    for inst_id, iobj in t3_info["instances"].items():
        inst_by_provider[iobj["t3_provider"]].append(iobj)

    for mid, mcfg in routing_models.items():
        t3p = normalize_driver(mcfg.get("t3_provider") or "codex")
        fam = str(mcfg.get("family") or infer_family(mid, t3p)).lower()
        cand_instances = inst_by_provider.get(t3p) or [{"instance_id": t3p, "t3_provider": t3p, "display_name": t3p, "enabled": True, "base_url": ""}]
        for iobj in cand_instances:
            iid = iobj["instance_id"]
            if iid in cap_models_by_inst and iid not in partial_cap_instances and mid not in cap_models_by_inst[iid]:
                continue
            key = f"{iid}:{mid}"
            hidden = mid in t3_info["hidden_models"].get(iid, set())
            catalog[key] = {
                "key": key,
                "instance_id": iid,
                "instance_display_name": str(iobj.get("display_name") or iid),
                "t3_provider": t3p,
                "family": fam,
                "model_id": mid,
                "display": str(mcfg.get("display") or mid),
                "sources": ["routing.toml"] + (["t3:settings.json"] if iid in t3_info["instances"] else []),
                "enabled": bool(iobj.get("enabled", True)),
                "can_delegate": True,
                "hidden_in_t3": hidden,
                "base_url": iobj.get("base_url", ""),
                "max_input_k": int(mcfg.get("max_input_k") or 272),
                "allowed_efforts": [str(e) for e in mcfg.get("allowed_efforts", ["low", "medium", "high"])],
                "disqualified_from_review": bool(mcfg.get("disqualified_from_review", False)),
                "preferred_channel": str(mcfg.get("preferred_channel") or "t3-subscriptions"),
                "effort_option_id": None,
                "_base_cfg": mcfg,
            }

    for iid, iobj in t3_info["instances"].items():
        t3p = iobj["t3_provider"]
        for cm in iobj.get("custom_models", []):
            mid = cm["id"]
            key = f"{iid}:{mid}"
            base_cfg = routing_models.get(mid, {})
            fam = str(base_cfg.get("family") or infer_family(mid, t3p)).lower()
            hidden = mid in t3_info["hidden_models"].get(iid, set())
            if key in catalog:
                if "t3:customModels" not in catalog[key]["sources"]:
                    catalog[key]["sources"].append("t3:customModels")
                catalog[key]["hidden_in_t3"] = hidden
                catalog[key]["enabled"] = bool(iobj.get("enabled", True))
            else:
                catalog[key] = {
                    "key": key,
                    "instance_id": iid,
                    "instance_display_name": str(iobj.get("display_name") or iid),
                    "t3_provider": t3p,
                    "family": fam,
                    "model_id": mid,
                    "display": cm.get("label") or mid,
                    "sources": ["t3:customModels"],
                    "enabled": bool(iobj.get("enabled", True)),
                    "can_delegate": True,
                    "hidden_in_t3": hidden,
                    "base_url": iobj.get("base_url", ""),
                    "max_input_k": int(cm.get("max_input_k") or base_cfg.get("max_input_k") or 200),
                    "allowed_efforts": cm.get("efforts") or ["low", "medium", "high"],
                    "disqualified_from_review": bool(base_cfg.get("disqualified_from_review", False)),
                    "preferred_channel": str(base_cfg.get("preferred_channel") or "t3-subscriptions"),
                    "effort_option_id": None,
                    "_base_cfg": base_cfg,
                }

    for cap_m in cfgs["cap_cache"].get("models", []):
        iid = str(cap_m.get("instance_id") or cap_m.get("t3_provider") or "default")
        t3p = normalize_driver(cap_m.get("t3_provider") or iid)
        mid = str(cap_m.get("id") or "").strip()
        if not mid:
            continue
        key = f"{iid}:{mid}"
        if key not in catalog and iid not in t3_info["instances"] and not cap_m.get("enabled", True):
            continue
        base_cfg = routing_models.get(mid, {})
        fam = str(base_cfg.get("family") or infer_family(mid, t3p)).lower()
        hidden = mid in t3_info["hidden_models"].get(iid, set())
        if key in catalog:
            if "t3:capabilities" not in catalog[key]["sources"]:
                catalog[key]["sources"].append("t3:capabilities")
            catalog[key]["enabled"] = bool(cap_m.get("enabled", True))
            catalog[key]["can_delegate"] = bool(cap_m.get("can_delegate", True))
            if cap_m.get("efforts"):
                catalog[key]["allowed_efforts"] = [str(e) for e in cap_m["efforts"]]
            if cap_m.get("max_input_k"):
                catalog[key]["max_input_k"] = int(cap_m["max_input_k"])
            if "effort_option_id" in cap_m:
                catalog[key]["effort_option_id"] = str(cap_m.get("effort_option_id") or "")
        else:
            inst_display = str(t3_info["instances"].get(iid, {}).get("display_name") or iid)
            catalog[key] = {
                "key": key,
                "instance_id": iid,
                "instance_display_name": inst_display,
                "t3_provider": t3p,
                "family": fam,
                "model_id": mid,
                "display": str(cap_m.get("label") or mid),
                "sources": ["t3:capabilities"],
                "enabled": bool(cap_m.get("enabled", True)),
                "can_delegate": bool(cap_m.get("can_delegate", True)),
                "hidden_in_t3": hidden,
                "base_url": t3_info["instances"].get(iid, {}).get("base_url", ""),
                "max_input_k": int(cap_m.get("max_input_k") or base_cfg.get("max_input_k") or 200),
                "allowed_efforts": [str(e) for e in cap_m.get("efforts", ["low", "medium", "high"])],
                "disqualified_from_review": bool(base_cfg.get("disqualified_from_review", False)),
                "preferred_channel": str(base_cfg.get("preferred_channel") or "t3-subscriptions"),
                "effort_option_id": (
                    str(cap_m.get("effort_option_id") or "") if "effort_option_id" in cap_m else None
                ),
                "_base_cfg": base_cfg,
            }

    models_out = []
    seen_instances = {}

    for key in sorted(catalog.keys()):
        entry = catalog[key]
        iid = entry["instance_id"]
        t3p = entry["t3_provider"]
        sub_tier = q_state["subscriptions"].get(iid) or ("metered" if entry["base_url"] else "standard")
        prio_custom = iid in q_state["priorities"]
        inst_prio = int(q_state["priorities"].get(iid, DEFAULT_INSTANCE_PRIORITY))
        mid_prio_list = q_state["model_priorities"].get(entry["model_id"])
        model_prov_customized = mid_prio_list is not None
        model_prov_rank = mid_prio_list.index(iid) if (mid_prio_list is not None and iid in mid_prio_list) else None
        snooze_info = resolve_snooze_for_model(q_state["snoozes"], iid, t3p, entry["model_id"])

        base_cfg_obj = entry.pop("_base_cfg", {})
        cap_can_del = bool(entry.get("can_delegate", True))
        def_role = infer_default_role_policy(
            model_id=entry["model_id"],
            t3_provider=t3p,
            base_cfg=base_cfg_obj,
            hidden_in_t3=entry["hidden_in_t3"],
            enabled=entry["enabled"],
            cap_can_delegate=cap_can_del,
            install_meta=install_meta,
        )
        eff_role = resolve_role_policy_for_model(role_pol["models"], key, entry["model_id"], def_role)

        prof = resolve_personalized_profile(
            iid, t3p, entry["family"], entry["model_id"],
            base_cfg_obj, prompts_list, quirks_list, now_dt=now_dt,
        )
        t_stats = telemetry["models"].get(entry["model_id"], {
            "runs": 0, "passes": 0, "win_rate_pct": None, "first_pass_runs": 0,
            "first_pass_rate_pct": None, "attempts_per_success": None, "avg_worker_elapsed_s": None,
            "shortcut_fails": 0, "scope_fails": 0, "cmd_fails": 0, "quota_events": 0, "http_429": 0,
            "avg_turns": 0.0, "domain_win": {}, "review_approves": 0, "review_rejects": 0,
        })
        entry["capability_tier"] = eff_role["capability_tier"]
        entry["capability_tier_label"] = eff_role["capability_tier_label"]
        entry["can_orchestrate"] = bool(entry["enabled"] and eff_role["can_orchestrate"])
        entry["cap_can_run_child"] = cap_can_del
        entry["can_delegate"] = bool(entry["enabled"] and cap_can_del and eff_role["can_delegate"])
        entry["role_customized"] = eff_role["role_customized"]
        entry["subscription_tier"] = sub_tier
        entry["instance_priority"] = inst_prio
        entry["priority_customized"] = prio_custom
        entry["model_provider_customized"] = model_prov_customized
        entry["model_provider_rank"] = model_prov_rank
        entry["quota_snoozed"] = snooze_info is not None
        entry["quota_snooze_info"] = snooze_info
        entry["personalization"] = prof
        entry["telemetry_7d"] = t_stats
        models_out.append(entry)

        if iid not in seen_instances:
            inst_snooze = q_state["snoozes"].get(iid) or q_state["snoozes"].get(t3p)
            seen_instances[iid] = {
                "instance_id": iid,
                "display_name": str(entry.get("instance_display_name") or t3_info["instances"].get(iid, {}).get("display_name") or iid),
                "t3_provider": t3p,
                "enabled": entry["enabled"],
                "base_url": entry["base_url"],
                "subscription_tier": sub_tier,
                "instance_priority": inst_prio,
                "priority_customized": prio_custom,
                "quota_snoozed": inst_snooze is not None,
                "quota_snooze_info": inst_snooze,
                "model_count": 0,
            }
        seen_instances[iid]["model_count"] += 1

    sorted_instances = sorted(
        seen_instances.values(),
        key=lambda i: (int(i.get("instance_priority", DEFAULT_INSTANCE_PRIORITY)), str(i.get("instance_id", ""))),
    )

    routing_roles = cfgs["routing_doc"].get("roles", [])
    roles_by_slot = {}
    slot_order = []
    for r in routing_roles:
        sl = str(r.get("slot", "")).strip().upper()
        if sl and sl not in roles_by_slot:
            roles_by_slot[sl] = r
            slot_order.append(sl)
    for sl in VALID_ROLE_SLOTS:
        if sl not in slot_order:
            slot_order.append(sl)
    rp_role_prios = role_pol.get("role_priorities") or {}
    rp_role_effs = role_pol.get("role_efforts") or {}
    rp_rev_prios = role_pol.get("reviewer_priorities") or {}

    role_queues = []
    for sl in slot_order:
        rcfg = roles_by_slot.get(sl) or {}
        default_models = []
        for rk in ("primary", "fallback"):
            mv = str(rcfg.get(rk) or "").strip()
            if mv and mv not in default_models:
                default_models.append(mv)
        custom_models = rp_role_prios.get(sl)
        models_q = list(custom_models) if custom_models else list(default_models)
        routing_def_eff = str(rcfg.get("initial_effort") or rcfg.get("default_effort") or "medium").strip().lower()
        routing_esc_eff = str(rcfg.get("escalation_effort") or "high").strip().lower()
        eff_override = rp_role_effs.get(sl)
        eff_default = eff_override or routing_def_eff
        prio_custom = sl in rp_role_prios
        role_queues.append({
            "slot": sl,
            "purpose": str(rcfg.get("purpose") or ""),
            "worktree": bool(rcfg.get("worktree", False)),
            "models": models_q,
            "default_models": default_models,
            "customized": bool(prio_custom or (sl in rp_role_effs)),
            "priority_customized": prio_custom,
            "default_effort": eff_default,
            "routing_default_effort": routing_def_eff,
            "escalation_effort": routing_esc_eff,
        })

    rev_map = cfgs["routing_doc"].get("reviewers", {}) or {}
    rev_fams = ["openai", "gemini", "anthropic"]
    for raw_k in rev_map.keys():
        kl = str(raw_k or "").strip().lower()
        if not kl or kl in REVIEWER_META_KEYS:
            continue
        if kl.startswith("deep_arch_reviewer_for_"):
            suffix = kl[len("deep_arch_reviewer_for_"):].strip()
            if suffix and suffix not in rev_fams:
                rev_fams.append(suffix)
            continue
        if kl not in rev_fams:
            rev_fams.append(kl)
    for raw_k in rp_rev_prios.keys():
        kl = str(raw_k or "").strip().lower()
        if kl and kl not in REVIEWER_META_KEYS and kl not in rev_fams:
            rev_fams.append(kl)

    def _extend_rev_models(dest, val):
        items = val if isinstance(val, list) else ([val] if isinstance(val, str) else [])
        for it in items:
            s = str(it or "").strip()
            if s and s not in dest:
                dest.append(s)

    gp = role_pol.get("global") or {}
    max_critics_cfg = int(gp.get("max_critics", DEFAULT_ROLE_POLICY_GLOBAL["max_critics"]))
    enforce_tier_floor_cfg = bool(gp.get("enforce_reviewer_tier_floor", True))
    allow_same_family_fb_cfg = bool(gp.get("allow_same_family_fallback", True))
    reviewer_queues = []
    for fam in rev_fams:
        def_rev = []
        _extend_rev_models(def_rev, rev_map.get(fam))
        _extend_rev_models(def_rev, rev_map.get(f"deep_arch_reviewer_for_{fam}"))
        custom_rev = rp_rev_prios.get(fam)
        rq_models = list(custom_rev) if custom_rev else list(def_rev)
        rq_entry = {
            "author_family": fam,
            "models": rq_models,
            "default_models": def_rev,
            "customized": fam in rp_rev_prios,
        }
        has_active_cross = bool(
            _active_acceptable_cross_family(
                models_out, fam, workhorse_floor=2, enforce_tier_floor=enforce_tier_floor_cfg
            )
        )
        selected_critics = _select_cross_family_reviewers(
            models_out,
            rev_map,
            rq_entry,
            fam,
            max_critics=max_critics_cfg,
            high_risk=True,
            author_tier=None,
            enforce_tier_floor=enforce_tier_floor_cfg,
            allow_same_family_fallback=allow_same_family_fb_cfg,
        )
        rq_set = set(rq_models)
        rq_entry["has_active_cross_family"] = has_active_cross
        rq_entry["effective_critics"] = [
            {
                "key": cm["key"],
                "model_id": cm["model_id"],
                "instance_id": cm["instance_id"],
                "instance_display_name": cm["instance_display_name"],
                "family": cm["family"],
                "capability_tier": cm["capability_tier"],
                "quota_snoozed": bool(cm.get("quota_snoozed", False)),
                "in_queue": cm["model_id"] in rq_set,
                "managed": _is_managed_model(cm),
                "same_family_fallback": bool(cm.get("_same_family_fallback", False)),
                "below_tier_floor": bool(cm.get("_below_tier_floor", False)),
            }
            for cm in selected_critics
        ]
        std_fb_critic = None
        if not has_active_cross and allow_same_family_fb_cfg:
            std_sel = _select_cross_family_reviewers(
                models_out,
                rev_map,
                rq_entry,
                fam,
                max_critics=max_critics_cfg,
                high_risk=False,
                author_tier=None,
                enforce_tier_floor=enforce_tier_floor_cfg,
                allow_same_family_fallback=allow_same_family_fb_cfg,
            )
            if std_sel:
                sc = std_sel[0]
                std_fb_critic = {
                    "key": sc["key"],
                    "model_id": sc["model_id"],
                    "instance_id": sc["instance_id"],
                    "instance_display_name": sc["instance_display_name"],
                    "family": sc["family"],
                    "capability_tier": sc["capability_tier"],
                    "quota_snoozed": bool(sc.get("quota_snoozed", False)),
                    "same_family_fallback": bool(sc.get("_same_family_fallback", False)),
                }
        rq_entry["standard_fallback_critic"] = std_fb_critic
        reviewer_queues.append(rq_entry)

    return {
        "t3_settings": {
            "exists": t3_info["exists"],
            "valid_json": t3_info["valid_json"],
            "path": t3_info["path"],
            "instance_count": len(t3_info["instances"]),
            "error": t3_info["error"],
        },
        "capabilities_synced_at": cfgs["cap_cache"].get("synced_at", ""),
        "role_policy_global": role_pol["global"],
        "orchestrator_candidates": [m["key"] for m in models_out if m["enabled"] and m["can_orchestrate"]],
        "worker_candidates": [m["key"] for m in models_out if m["enabled"] and m["can_delegate"]],
        "instances": sorted_instances,
        "model_provider_priorities": {k: list(v) for k, v in sorted(q_state["model_priorities"].items())},
        "active_snoozes": list(q_state["snoozes"].values()),
        "models": models_out,
        "channels": _evaluate_channels(cfgs["channels_doc"].get("channels", []), telemetry["channels"], now_dt),
        "roles": routing_roles,
        "role_queues": role_queues,
        "reviewers": rev_map,
        "reviewer_queues": reviewer_queues,
        "raw_prompts": prompts_list,
        "quirks": quirks_list,
        "telemetry_total_runs_7d": telemetry["total_runs"],
        "telemetry_quota_events_7d": telemetry["total_quota_events"],
    }


def _evaluate_channels(channels_list, ch_telemetry, now_dt):
    out = []
    for ch in sorted(channels_list, key=lambda c: int(c.get("priority", 50))):
        cid = str(ch.get("id") or "default")
        st = str(ch.get("status") or "healthy").lower()
        mult = float(ch.get("cost_multiplier", 1.0))
        effective_st = st
        cd_dt = parse_iso_utc(str(ch.get("cooldown_until") or ""))
        if cd_dt is not None and cd_dt > now_dt:
            effective_st = "cooldown"
        exp_dt = parse_iso_utc(str(ch.get("expires_at") or ""))
        promo_expired = False
        if exp_dt is not None and exp_dt <= now_dt:
            mult = 1.0
            promo_expired = True
        t_st = ch_telemetry.get(cid, {"runs": 0, "passes": 0, "429_total": 0, "quota_events": 0})
        out.append({
            "id": cid,
            "provider_family": str(ch.get("provider_family") or "mixed"),
            "status": st,
            "effective_status": effective_st,
            "cost_multiplier": mult,
            "configured_multiplier": ch.get("cost_multiplier", 1.0),
            "promo_expired": promo_expired,
            "expires_at": str(ch.get("expires_at") or ""),
            "cooldown_until": str(ch.get("cooldown_until") or ""),
            "catalog_url": str(ch.get("catalog_url") or ""),
            "priority": int(ch.get("priority", 50)),
            "notes": str(ch.get("notes") or ""),
            "telemetry_7d": t_st,
        })
    return out


# ---------------------------------------------------------------------------
# 7. Dispatch Planner (Subscription-Aware + Snooze-Rerouting Ticket Locker)
# ---------------------------------------------------------------------------
_HARD_OR_SENSITIVE_TASK_RE = re.compile(
    r"(?:^|[/_.\-\s])(auth(?:n|z|entic[a-z]*|oriz[a-z]*)?|credential[a-z]*|crypto[a-z]*|"
    r"encrypt[a-z]*|decrypt[a-z]*|token[a-z]*|secret[a-z]*|perm(?:s|ission[a-z]*)?|rbac|acl|"
    r"migrat[a-z]*|schema|database|sql|lock|mutex|atomic|concurren[a-z]*|race|deadlock|"
    r"state[_-]?machine|payment[a-z]*|billing|security|unsafe|architecture|refactor[a-z]*)"
    r"(?:[0-9]*[/_.\-\s]|$)|"
    r"(并发|竞态|死锁|迁移|架构|重构|风控|权限|鉴权|认证|安全|事务|加密|凭证|密钥|密码|数据库|账务|支付)",
    re.I,
)
_REVIEW_GOAL_RE = re.compile(
    r"\b(?:spec|standards)\s+axis\b|\bgit\s+diff\b|\b(?:pr|code|diff|patch|commit)\s+review\b|"
    r"\breview\s+(?:this|the|my|our|recent|latest)?\s*(?:diff|patch|pr|pull\s+request|commit|changes?)\b|"
    r"\binspect\s+(?:the\s+)?(?:diff|patch|changes?)\b|"
    r"审查|复核|审阅|代码评审",
    re.I,
)


def load_repo_profile(repo_path):
    """Load optional zero-tax <repo>/.t3-dispatch/profile.toml without spawning git."""
    start = os.path.realpath(str(repo_path or "."))
    if os.path.isfile(start):
        start = os.path.dirname(start)
    cur = start
    profile_path = ""
    for _ in range(64):
        has_git = os.path.exists(os.path.join(cur, ".git"))
        cand = os.path.join(cur, ".t3-dispatch", "profile.toml")
        if os.path.isfile(cand) and (has_git or cur == start):
            profile_path = cand
            break
        if has_git:
            break
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    if not profile_path:
        return {}
    warnings = []
    try:
        raw = load_toml_file(profile_path)
    except Exception as exc:
        return {"_path": profile_path, "_warnings": [f"Failed to parse {profile_path}: {exc}"]}
    if not isinstance(raw, dict):
        return {"_path": profile_path, "_warnings": [f"Invalid TOML table in {profile_path}"]}
    out = {"_path": profile_path}
    if "profile" in raw:
        prof = str(raw.get("profile") or "").strip().lower()
        if prof in VALID_PROJECT_PROFILES:
            out["profile"] = prof
        elif prof:
            warnings.append(f"Ignoring invalid profile '{raw.get('profile')}' in {profile_path}")
    if "review_mode" in raw:
        rm = str(raw.get("review_mode") or "").strip().lower()
        if rm in VALID_REVIEW_MODES:
            out["review_mode"] = rm
        elif rm:
            warnings.append(f"Ignoring invalid review_mode '{raw.get('review_mode')}' in {profile_path}")
    if "max_critics" in raw:
        mc = raw.get("max_critics")
        if isinstance(mc, int) and not isinstance(mc, bool) and 1 <= mc <= 3:
            out["max_critics"] = mc
        else:
            warnings.append(f"Ignoring invalid max_critics '{mc}' in {profile_path} (expected 1..3)")
    if "allow_native_readonly_scouts" in raw:
        sc = raw.get("allow_native_readonly_scouts")
        if isinstance(sc, bool):
            out["allow_native_readonly_scouts"] = sc
        else:
            warnings.append(f"Ignoring non-boolean allow_native_readonly_scouts '{sc}' in {profile_path}")
    if "builder_effort" in raw:
        be = str(raw.get("builder_effort") or "").strip().lower()
        if be in VALID_ROLE_EFFORTS:
            out["builder_effort"] = be
        elif be:
            warnings.append(f"Ignoring invalid builder_effort '{raw.get('builder_effort')}' in {profile_path}")
    if warnings:
        out["_warnings"] = warnings
    return out


def is_trivial_edit_task(goal, domain="", anchors=None, allow_globs=None, frozen_globs=None, parallel=False):
    """Return True when a non-parallel edit is localized and free of sensitive/hard risk signals."""
    if parallel or (frozen_globs or []):
        return False
    txt = f"{goal} {domain}"
    if _HARD_OR_SENSITIVE_TASK_RE.search(txt):
        return False
    for p in list(anchors or []) + list(allow_globs or []):
        if _HARD_OR_SENSITIVE_TASK_RE.search(str(p)):
            return False
    non_frozen_anchors = [str(a).strip() for a in (anchors or []) if str(a).strip()]
    allows = [str(g).strip() for g in (allow_globs or []) if str(g).strip()]
    if len(non_frozen_anchors) > 2:
        return False
    if allows and (len(allows) > 2 or any("**" in g for g in allows)):
        return False
    return bool(non_frozen_anchors or allows)


def infer_role_slot(goal, mode="edit", domain="", anchors=None):
    txt = f"{goal} {domain}".lower()
    is_visual_cu = (
        any(k in txt for k in (
            "screenshot", "ui check", "visual", "computer use", "computer-use", "desktop",
            "截图", "视觉", "界面检查", "桌面", "计算机使用",
        ))
        or bool(re.search(r"\bgui\b", txt))
    )
    is_data = any(k in txt for k in ("csv", "dataset", "plot", "数据分析", "图表", "绘图"))
    if mode == "read_only":
        if any(k in txt for k in (
            "rca", "root cause", "race", "deadlock", "security", "audit", "architecture",
            "flaky", "memory leak", "regression", "diagnose",
            "根因", "死锁", "竞态", "内存泄漏", "偶发", "安全审计", "架构审计", "性能退化",
        )):
            return "DEEP_RCA"
        if any(k in txt for k in (
            "map", "250k", "entire repo", "pdf", "overview", "data flow", "call graph", "onboarding",
            "全仓", "全景", "代码库梳理", "架构梳理", "模块关系", "数据流", "规格文档",
        )) or re.search(r"\bspecs?\b", txt):
            return "MAPPER"
        if is_visual_cu or is_data:
            return "VISUAL_DATA"
        return "SCANNER"
    if is_visual_cu or is_data:
        return "VISUAL_DATA"
    if any(k in txt for k in ("codemod", "批量重命名", "批量格式化")):
        return "SCANNER"
    if any(k in txt for k in ("format", "typo", "rename", "boilerplate", "格式化", "错别字", "重命名", "样板代码")) and len(anchors or []) <= 2:
        return "SCANNER"
    return "BUILDER"


def _resolve_caller_entry(caller_raw, models_list):
    cr = str(caller_raw or "").strip().lower()
    if not cr:
        return None
    for m in models_list:
        if m["key"].lower() == cr:
            return m
    id_matches = [m for m in models_list if m["model_id"].lower() == cr]
    if not id_matches and ":" in cr:
        _, tail = cr.split(":", 1)
        id_matches = [m for m in models_list if m["model_id"].lower() == tail]
    if id_matches:
        id_matches.sort(
            key=lambda x: (
                x["enabled"],
                x["can_orchestrate"],
                not x["quota_snoozed"],
                -int(x.get("instance_priority", DEFAULT_INSTANCE_PRIORITY)),
                SUBSCRIPTION_TIER_PRIORITY.get(x.get("subscription_tier", "standard"), 2),
            ),
            reverse=True,
        )
        return id_matches[0]
    return None


# ---------------------------------------------------------------------------
# Retry chains, failure escalation & review verdicts (removes LLM bookkeeping)
# ---------------------------------------------------------------------------
MAX_EDIT_ATTEMPTS = 4
DEFAULT_WARM_CACHE_TTL_S = 300
WARM_CTX_HARD_CAP_K = 120
WARM_CTX_WINDOW_RATIO = 0.5
MAX_WARM_ROUNDS = 2
TIERED_PRICING_THRESHOLD_K = {"anthropic": 200, "google": 200, "openai": 272}
MAX_ATTEMPT_HISTORY = 8
REPLAN_KEYS = (
    "goal", "caller_model", "mode", "domain", "anchors", "allow_globs", "deny_globs",
    "frozen_globs", "acceptance_criteria", "non_goals", "verify_cmds", "parallel", "user_directive",
    "parent_thread_id", "cross_family", "est_ctx_k", "shared_decisions", "complexity", "profile",
)
EDIT_TURN_BUDGET_BY_ROLE = {"SCANNER": 8, "BUILDER": 20, "VISUAL_DATA": 15, "MAPPER": 12, "DEEP_RCA": 12}

WARM_REUSE_GUARDS = [
    "Same parent thread only — NEVER send to a childThreadId from before a parent thread fork.",
    "Do NOT switch model or reasoning_effort in-thread; if escalating model or changing strategy, cold-restart via fallback_plan_args.",
    "If the child thread is bloated with unrelated build/terminal noise or cache_expires_at has passed, use fallback_plan_args instead.",
]

FAILURE_GUIDANCE = {
    "FAIL_SCOPE": "Scope violation — revert out-of-scope files and confine all edits strictly to allowlisted globs.",
    "FAIL_SHORTCUT": "Anti-shortcut violation — remove skipped tests, type/lint suppressions, or test-env backdoors and fix the root cause.",
    "FAIL_EMPTY_DIFF": "Previous attempt produced zero file changes — apply the required bounded edit directly or stop immediately as Blocked with path:line.",
    "FAIL_CMD": "Verification command failed — inspect the error tail/log and fix the underlying defect.",
    "REVIEW_REJECT": "Cross-family reviewer rejected the diff — address every cited path:line defect and re-verify.",
}


def load_ticket(sdir, task_id):
    path = os.path.join(sdir, "tickets", f"{task_id}.json")
    if not task_id or not os.path.isfile(path):
        return None
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def save_ticket(sdir, ticket):
    atomic_write_text(os.path.join(sdir, "tickets", f"{ticket['task_id']}.json"), json.dumps(ticket, indent=2) + "\n")


def ticket_failed(ticket):
    outcome = str(ticket.get("outcome") or "")
    return (outcome not in ("", "PASS", "UNAVAILABLE_QUOTA", "SUPERSEDED")) or ticket.get("review_verdict") == "reject"


def resolve_retry_chain(sdir, retry_of, new_mode="edit"):
    """Attempt number, root id, failed models, fingerprints & compact history inherited from a parent ticket (retry_of)."""
    chain = {
        "attempt": 1, "root_task_id": "", "parent_task_id": "",
        "failed_models": [], "failure_fingerprints": [], "resume_edit": None,
        "original_goal": "", "attempt_history": [], "last_failure_fingerprint": "",
        "same_root_cause_streak": 0, "parent_thread_id": "", "parent_artifact_path": "",
        "escalate_effort": False, "prior_effort": "", "escalation_reason": "",
    }
    parent = load_ticket(sdir, str(retry_of or "").strip())
    if not parent:
        return chain
    failed = list(parent.get("failed_models") or [])
    pkey = f"{parent.get('instance_id')}:{parent.get('model_id')}"
    if ticket_failed(parent) and pkey not in failed:
        failed.append(pkey)
    fps = list(parent.get("failure_fingerprints") or [])
    pfp = str(parent.get("failure_fingerprint") or "").strip()
    if pfp and pfp not in fps:
        fps.append(pfp)
    orig_goal = str(parent.get("original_goal") or parent.get("goal") or "").strip()
    resume = parent.get("resume_edit")
    if parent.get("mode") == "edit" and new_mode == "read_only":
        resume = {k: parent.get(k) for k in REPLAN_KEYS}
        resume["goal"] = orig_goal
        resume["role"] = parent.get("role")
        resume["repo_path"] = parent.get("repo_root") or ""
    parent_art = str(parent.get("artifact_path") or "").strip()
    if parent_art and not os.path.isfile(parent_art):
        parent_art = ""
    parent_outcome = str(parent.get("outcome") or "").strip().upper()
    parent_rev = str(parent.get("review_verdict") or "").strip().lower()
    # Outcome-driven effort laddering: escalate ONLY on correctness failures (FAIL_CMD / REVIEW_REJECT),
    # never on execution-discipline violations (FAIL_SCOPE / FAIL_SHORTCUT / FAIL_EMPTY_DIFF).
    is_correctness_fail = (parent_outcome in CORRECTNESS_FAILURE_CLASSES) or (parent_rev == "reject")
    esc_reason = ("review_reject" if parent_rev == "reject" else parent_outcome.lower()) if is_correctness_fail else ""
    chain.update(
        attempt=int(parent.get("attempt") or 1) + 1,
        root_task_id=parent.get("root_task_id") or parent["task_id"],
        parent_task_id=parent["task_id"],
        failed_models=failed,
        failure_fingerprints=fps,
        resume_edit=resume,
        original_goal=orig_goal,
        attempt_history=list(parent.get("attempt_history") or [])[-MAX_ATTEMPT_HISTORY:],
        last_failure_fingerprint=str(parent.get("last_failure_fingerprint") or pfp or "").strip(),
        same_root_cause_streak=int(parent.get("same_root_cause_streak") or 0),
        parent_thread_id=str(parent.get("parent_thread_id") or "").strip(),
        parent_artifact_path=parent_art if parent.get("mode") == "read_only" else "",
        escalate_effort=bool(is_correctness_fail and new_mode == "edit"),
        prior_effort=str(parent.get("effort") or "").strip().lower(),
        escalation_reason=esc_reason,
    )
    return chain


def _resolve_warm_ttl(pol_global, family=""):
    """Resolve effective warm-reuse cache TTL: respects global kill-switch (0) and optional per-family overrides."""
    base_ttl = int((pol_global or {}).get("warm_cache_ttl_s", DEFAULT_WARM_CACHE_TTL_S))
    if base_ttl <= 0:
        return 0
    fam_map = (pol_global or {}).get("warm_cache_ttl_by_family") or {}
    fam_l = str(family or "").strip().lower()
    if fam_l and isinstance(fam_map, dict) and fam_l in fam_map:
        return int(fam_map[fam_l])
    return base_ttl


def compute_healthy_ctx_cap_k(max_input_k=200, family="", cap_override_k=0):
    """Healthy context ceiling (in K tokens) for warm subagent reuse:
    min(120K hard ceiling, 50% of model context window, provider stepped-pricing threshold),
    or an explicit user-configured cap_override_k (clamped to window size) for future long-context models.
    """
    win_k = int(max_input_k or 200)
    if win_k <= 0:
        win_k = 200
    if int(cap_override_k or 0) > 0:
        return min(int(cap_override_k), win_k)
    ratio_cap = max(32, int(win_k * WARM_CTX_WINDOW_RATIO))
    tiered_cap = TIERED_PRICING_THRESHOLD_K.get(str(family or "").lower(), WARM_CTX_HARD_CAP_K)
    return min(WARM_CTX_HARD_CAP_K, ratio_cap, tiered_cap)


def evaluate_warm_reuse(
    ticket,
    failure,
    ctx_k=0,
    child_thread_id="",
    idle_s=None,
    max_input_k=200,
    family="",
    warm_cache_ttl_s=DEFAULT_WARM_CACHE_TTL_S,
    doom_loop=False,
    same_root_cause_streak=1,
    context_noisy=False,
    parent_thread_id="",
    allow_readonly_followup=False,
    cap_override_k=0,
):
    """Deterministically decides whether a worker thread may be warmly continued via t3_thread_send."""
    healthy_cap = compute_healthy_ctx_cap_k(max_input_k=max_input_k, family=family, cap_override_k=cap_override_k)
    ttl = int(warm_cache_ttl_s if warm_cache_ttl_s is not None else DEFAULT_WARM_CACHE_TTL_S)
    if ttl <= 0:
        return False, "warm_reuse_disabled", healthy_cap
    if not str(child_thread_id or "").strip():
        return False, "missing_child_thread_id", healthy_cap
    saved_parent = str(ticket.get("parent_thread_id") or "").strip()
    cur_parent = str(parent_thread_id or "").strip()
    if saved_parent and cur_parent and saved_parent != cur_parent:
        return False, "cross_fork_parent_mismatch", healthy_cap
    slot = str(ticket.get("role") or "").upper()
    mode_s = str(ticket.get("mode") or "edit")
    if mode_s != "edit" or slot in ("MAPPER", "DEEP_RCA"):
        if (
            allow_readonly_followup
            and mode_s == "read_only"
            and slot in ("MAPPER", "DEEP_RCA")
            and str(failure or "") in ("", "FOLLOWUP_OPEN_QUESTIONS")
        ):
            pass  # clean read-only MAPPER/DEEP_RCA investigation eligible for warm continuation
        else:
            return False, "ephemeral_readonly_task", healthy_cap
    if slot == "SCANNER":
        return False, "role_upgrade_requires_cold_restart", healthy_cap
    if str(failure) == "FAIL_EMPTY_DIFF":
        return False, "empty_diff_stall", healthy_cap
    if doom_loop or int(same_root_cause_streak or 0) >= 2:
        return False, "same_root_cause_circuit_breaker", healthy_cap
    if int(ticket.get("warm_rounds") or 0) >= MAX_WARM_ROUNDS:
        return False, "warm_round_cap_reached", healthy_cap
    if bool(context_noisy):
        return False, "context_noisy_rot", healthy_cap
    if idle_s is not None and int(idle_s) > ttl:
        return False, "prefix_cache_cold", healthy_cap
    if int(ctx_k or 0) > healthy_cap:
        return False, "context_budget_exceeded", healthy_cap
    return True, ("readonly_clean_followup" if mode_s == "read_only" else "eligible"), healthy_cap


def _append_attempt_history(ticket, failure, summary="", fail_log_path="", fingerprint="", disproven=""):
    hist = list(ticket.get("attempt_history") or [])
    excerpt = _extract_failure_excerpt(summary, max_chars=240)
    entry = {
        "attempt": int(ticket.get("attempt") or 1),
        "warm_round": int(ticket.get("warm_rounds") or 0),
        "model": f"{ticket.get('instance_id')}:{ticket.get('model_id')}" if ticket.get("instance_id") else str(ticket.get("model_id") or ""),
        "role": str(ticket.get("role") or ""),
        "outcome": str(failure or ""),
        "fingerprint": str(fingerprint or ""),
        "excerpt": excerpt,
    }
    if fail_log_path:
        entry["fail_log_path"] = str(fail_log_path)
    if disproven:
        entry["disproven"] = str(disproven)[:240]
    hist.append(entry)
    ticket["attempt_history"] = hist[-MAX_ATTEMPT_HISTORY:]
    return ticket["attempt_history"]


def _format_warm_followup_message(ticket, failure, why, guidance, fail_log_path="", critic_report_path="", extra_evidence=""):
    lines = [
        f"[t3-dispatch Warm Follow-Up | Task `{ticket['task_id']}` | Failure: `{failure}`]",
        "Continue in this same thread (do NOT restart from scratch or expand scope). Fix the localized gate/review failure below and re-run verification:",
        f"- **Failure Summary**: {why}",
        f"- **Guidance**: {guidance}",
    ]
    if fail_log_path:
        lines.append(f"- **Full Failure Log**: `{fail_log_path}` (inspect directly instead of guessing).")
    if critic_report_path:
        lines.append(f"- **Consolidated Critic Report**: `{critic_report_path}` (address every cited `path:line` defect).")
    elif extra_evidence:
        lines.append(f"- **Critic Evidence**:\n{extra_evidence}")
    allow_g = ticket.get("allow_globs") or []
    deny_g = ticket.get("deny_globs") or []
    frozen_g = ticket.get("frozen_globs") or []
    if allow_g:
        lines.append(f"- **Allowlisted Globs**: `{', '.join(allow_g)}`")
    if deny_g:
        lines.append(f"- **Forbidden Globs**: `{', '.join(deny_g)}`")
    if frozen_g:
        lines.append(f"- **Frozen Contract (Read-Only)**: `{', '.join(frozen_g)}`")
    vcmds = ticket.get("verify_cmds") or []
    if vcmds:
        lines.append(f"- **Required Verification Commands**: `{' && '.join(vcmds)}`")
    lines.append("If this same root cause fails again with no new evidence, stop immediately as `Blocked` with exact `path:line` details.")
    return "\n".join(lines)


def _is_docs_only_scope(allow_globs, anchors):
    """True when scoped edit targets are exclusively documentation/text paths."""
    items = [str(x).strip().lower() for x in (list(allow_globs or []) + list(anchors or [])) if str(x).strip()]
    if not items:
        return False
    for p in items:
        if p.startswith("docs/") or p.endswith((".md", ".mdx", ".rst", ".txt")) or os.path.basename(p).startswith(("license", "changelog")):
            continue
        return False
    return True


def _suggest_verify_cmds(repo_root):
    """Infer up to 2 lightweight, fail-fast verification command suggestions from repo markers."""
    root = str(repo_root or "").strip()
    if not root or not os.path.isdir(root):
        return []
    out = []
    if os.path.isfile(os.path.join(root, "Cargo.toml")):
        out.append("cargo test")
    if os.path.isfile(os.path.join(root, "pyproject.toml")) or os.path.isfile(os.path.join(root, "pytest.ini")):
        out.append("pytest -x")
    if os.path.isfile(os.path.join(root, "package.json")):
        out.append("npm test")
    if os.path.isfile(os.path.join(root, "go.mod")):
        out.append("go test -failfast ./...")
    if not out and os.path.isfile(os.path.join(root, "scripts", "test-suite.sh")):
        out.append("bash scripts/test-suite.sh")
    if not out and os.path.isfile(os.path.join(root, "Makefile")):
        out.append("make test")
    return out[:2]


def _cap_failure_summary(summary, max_lines=12, max_bytes=1200):
    """Keep MCP failure summary concise (<=12 lines / <=1200 UTF-8 bytes including verdict)."""
    txt = str(summary or "").strip()
    if not txt:
        return ""
    lines = txt.splitlines()
    if len(lines) <= max_lines and len(txt.encode("utf-8")) <= max_bytes:
        return txt
    verdict_lines = [ln for ln in lines if ln.startswith("[VERIFY-DIFF:")]
    body_lines = [ln for ln in lines if not ln.startswith("[VERIFY-DIFF:")]
    verdict = verdict_lines[-1] if verdict_lines else ""
    if len(verdict.encode("utf-8")) > max_bytes:
        verdict = verdict.encode("utf-8")[: max(32, max_bytes - 3)].decode("utf-8", errors="ignore") + "..."
    keep_body = max(1, max_lines - (1 if verdict else 0))
    tail_lines = body_lines[-keep_body:]
    if len(body_lines) > keep_body:
        tail_lines = ["...(truncated; inspect fail_log_path)"] + tail_lines[-(keep_body - 1):] if keep_body > 1 else tail_lines
    joined = ("\n".join(tail_lines) + ("\n" + verdict if verdict else "")).strip()
    if len(joined.encode("utf-8")) <= max_bytes:
        return joined
    verdict_b = len(verdict.encode("utf-8")) + (1 if verdict else 0)
    budget_b = max(0, max_bytes - verdict_b)
    if budget_b < 24:
        return verdict
    body_bytes = "\n".join(tail_lines).encode("utf-8")
    if len(body_bytes) > budget_b:
        clipped_b = body_bytes[-(budget_b - 3):]
        clipped = "..." + clipped_b.decode("utf-8", errors="ignore")
    else:
        clipped = body_bytes.decode("utf-8", errors="ignore")
    return f"{clipped}\n{verdict}".strip() if verdict else clipped


def _extract_failure_excerpt(summary, max_chars=480):
    """Preserve the [VERIFY-DIFF: ...] verdict line AND the tail of stderr/stdout where the real assertion lives."""
    txt = str(summary or "").strip()
    if not txt:
        return ""
    if len(txt) <= max_chars:
        return txt
    lines = txt.splitlines()
    verdict_lines = [ln for ln in lines if ln.startswith("[VERIFY-DIFF:")]
    body_lines = [ln for ln in lines if not ln.startswith("[VERIFY-DIFF:")]
    verdict = verdict_lines[-1] if verdict_lines else ""
    body = "\n".join(body_lines).strip()
    budget = max(120, max_chars - len(verdict) - 4)
    tail = ("..." + body[-(budget - 3):]) if len(body) > budget else body
    return f"{verdict}\n{tail}".strip() if verdict and tail else (verdict or tail)


def _compute_failure_fingerprint(failure, summary, repo_path="", base_used="", ignore_paths=None):
    """Error-signature fingerprint of (failure class, normalized error tail) to detect doom loops."""
    tail = _extract_failure_excerpt(summary, max_chars=360)
    norm_tail = re.sub(r"\b\d+s\b|\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}Z?\b|t3d-[0-9a-f-]+", "<t>", tail)
    h = hashlib.sha256()
    h.update(f"{failure}\n{norm_tail}\n".encode("utf-8", errors="replace"))
    return h.hexdigest()[:12]


def _replan_args(ticket, **overrides):
    args = {k: ticket.get(k) for k in REPLAN_KEYS if ticket.get(k) not in (None, "", [], {})}
    base_goal = str(ticket.get("original_goal") or ticket.get("goal") or "").strip()
    if base_goal:
        args["goal"] = base_goal
    if ticket.get("gate_exemptions"):
        args["gate_exemptions"] = ticket["gate_exemptions"]
    if not ticket.get("auto_light_routed"):
        args["role"] = ticket.get("role")
    if ticket.get("repo_root"):
        args["repo_path"] = ticket["repo_root"]
    args["retry_of"] = ticket["task_id"]
    for k, v in overrides.items():  # None drops the key (e.g. allow_globs for a read-only RCA)
        if v is None:
            args.pop(k, None)
        else:
            args[k] = v
    return args


def build_escalation_plan(
    ticket,
    failure,
    summary="",
    fail_log_path="",
    prev_fingerprints=None,
    cur_fingerprint="",
    child_thread_id="",
    ctx_k=0,
    idle_s=None,
    context_noisy=False,
    parent_thread_id="",
    warm_cache_ttl_s=DEFAULT_WARM_CACHE_TTL_S,
    same_root_cause_streak=None,
    cap_override_k=0,
    now_dt=None,
):
    """Deterministic next step after a failed attempt (Stage-1 failure or reviewer REJECT).
    Supports bounded warm reuse (t3_thread_send) when cache & context are healthy, and immediate
    circuit-breaking to cancel_and_rca on 2 consecutive same-root-cause failures.
    """
    now_dt = now_dt or utc_now()
    attempt = int(ticket.get("attempt") or 1)
    warm_rounds = int(ticket.get("warm_rounds") or 0)
    slot = str(ticket.get("role") or "").upper()
    base_goal = str(ticket.get("original_goal") or ticket.get("goal") or "").strip()
    excerpt = _extract_failure_excerpt(summary, max_chars=480)
    why = f"{failure}: {excerpt}".strip() if excerpt else str(failure)
    guidance = FAILURE_GUIDANCE.get(str(failure), "Fix the root cause and re-verify.")
    log_hint = f"\nFull failure log: `{fail_log_path}`" if fail_log_path else ""
    prev_fps = list(prev_fingerprints if prev_fingerprints is not None else (ticket.get("failure_fingerprints") or []))
    doom_loop = bool(cur_fingerprint and cur_fingerprint in prev_fps)
    if same_root_cause_streak is None:
        streak = 2 if doom_loop else 1
    else:
        streak = int(same_root_cause_streak)

    eff_child_tid = str(child_thread_id or "").strip() or str(ticket.get("child_thread_id") or "").strip()
    metrics_unknown = []
    if idle_s is None:
        metrics_unknown.append("idle_s")
    if int(ctx_k or 0) <= 0:
        metrics_unknown.append("ctx_k")
    warm_ok, warm_reason, healthy_cap = evaluate_warm_reuse(
        ticket,
        failure,
        ctx_k=ctx_k,
        child_thread_id=eff_child_tid,
        idle_s=idle_s,
        max_input_k=ticket.get("max_input_k") or 200,
        family=ticket.get("family") or "",
        warm_cache_ttl_s=warm_cache_ttl_s,
        doom_loop=doom_loop,
        same_root_cause_streak=streak,
        context_noisy=context_noisy,
        parent_thread_id=parent_thread_id,
        cap_override_k=cap_override_k,
    )

    def _annotate_cold(out):
        if eff_child_tid:
            out["cold_restart_reason"] = warm_reason
            out["healthy_ctx_cap_k"] = healthy_cap
            if warm_reason in (
                "same_root_cause_circuit_breaker",
                "context_noisy_rot",
                "context_budget_exceeded",
                "role_upgrade_requires_cold_restart",
                "cross_fork_parent_mismatch",
            ):
                out["cancel_child_recommended"] = True
        if metrics_unknown:
            out["metrics_unknown"] = list(metrics_unknown)
        if streak >= 2:
            out["same_root_cause_streak"] = streak
        return out

    if attempt >= MAX_EDIT_ATTEMPTS - 1 or (attempt >= 2 and slot == "DEEP_RCA"):
        out = {
            "attempt": attempt, "action": "ask_user",
            "message": f"{attempt} attempts in this chain failed ({why}). Stop delegating; report to the user with the evidence.",
        }
        if fail_log_path:
            out["fail_log_path"] = fail_log_path
        if doom_loop:
            out["doom_loop_detected"] = True
        return _annotate_cold(out)

    # Immediate circuit-breaker: 2 consecutive failures on the same root cause (even during warm rounds at attempt == 1).
    if streak >= 2 or (doom_loop and warm_rounds >= 1):
        shift_note = (
            "\nFORCED PERSPECTIVE SHIFT (circuit-breaker: identical failure fingerprint repeated): "
            "discard the prior hypothesis completely and diagnose from first principles."
        )
        out = {
            "attempt": attempt, "action": "cancel_and_rca",
            "doom_loop_detected": True,
            "message": (
                "Circuit-breaker tripped (same root cause failed 2 consecutive times): "
                "task_cancel the child thread, run a clean read-only DEEP_RCA first, then cold-restart "
                "the edit with a compact Anti-Drift Brief (dispatch_verify on the RCA returns resume_plan_args)."
            ),
            "next_plan_args": _replan_args(
                ticket, mode="read_only", role="DEEP_RCA", allow_globs=None, verify_cmds=None, parallel=None, gate_exemptions=None,
                goal=(
                    f"Root-cause why {attempt} attempt(s) failed ({why}).{shift_note}{log_hint}\n"
                    f"Do not edit files; report the root cause with path:line evidence.\n\nOriginal goal: {base_goal}"
                ),
            ),
        }
        if fail_log_path:
            out["fail_log_path"] = fail_log_path
        return _annotate_cold(out)

    if attempt == 1 and slot == "SCANNER":
        out = {
            "attempt": attempt, "action": "replan_role",
            "message": f"SCANNER missed once ({failure}): cold-restart as BUILDER with targeted gate feedback (no in-thread role upgrade).",
            "next_plan_args": _replan_args(
                ticket, role="BUILDER",
                goal=f"{base_goal}\n\nPrevious attempt failed ({why}). {guidance}{log_hint}",
            ),
        }
        if str(failure) in CORRECTNESS_FAILURE_CLASSES:
            out["effort_escalation_pending"] = True
        if fail_log_path:
            out["fail_log_path"] = fail_log_path
        return _annotate_cold(out)

    if attempt == 1 and warm_ok:
        ttl = int(warm_cache_ttl_s if warm_cache_ttl_s is not None else DEFAULT_WARM_CACHE_TTL_S)
        remaining_ttl = max(0, ttl - int(idle_s)) if idle_s is not None else ttl
        expires_at = (now_dt + datetime.timedelta(seconds=remaining_ttl)).strftime("%Y-%m-%dT%H:%M:%SZ")
        fallback_args = _replan_args(
            ticket,
            goal=f"{base_goal}\n\nPrevious attempt failed ({why}). {guidance}{log_hint}",
        )
        out = {
            "attempt": attempt,
            "warm_round": warm_rounds + 1,
            "action": "warm_followup",
            "reuse_eligible": True,
            "healthy_ctx_cap_k": healthy_cap,
            "cache_ttl_s": ttl,
            "remaining_ttl_s": remaining_ttl,
            "cache_expires_at": expires_at,
            "message": (
                f"Warm reuse eligible (round {warm_rounds + 1}/{MAX_WARM_ROUNDS}, ctx cap <= {healthy_cap}K, cache warm until {expires_at}): "
                "send targeted gate feedback via t3_thread_send_args instead of paying cold-start cache overhead. "
                "If parent thread was forked or child context is noisy/stale, use fallback_plan_args instead."
            ),
            "t3_thread_send_args": {
                "threadId": eff_child_tid,
                "mode": "auto",
                "message": _format_warm_followup_message(ticket, failure, why, guidance, fail_log_path=fail_log_path),
            },
            "warm_reuse_guards": list(WARM_REUSE_GUARDS),
            "fallback_plan_args": fallback_args,
        }
        if metrics_unknown:
            out["metrics_unknown"] = list(metrics_unknown)
        if fail_log_path:
            out["fail_log_path"] = fail_log_path
        return out

    if attempt == 1:
        out = {
            "attempt": attempt, "action": "retry",
            "message": f"First failure ({failure}): cold-restart once with targeted gate feedback.",
            "next_plan_args": _replan_args(
                ticket,
                goal=f"{base_goal}\n\nPrevious attempt failed ({why}). {guidance}{log_hint}",
            ),
        }
        if str(failure) in CORRECTNESS_FAILURE_CLASSES:
            out["effort_escalation_pending"] = True
        if failure == "FAIL_EMPTY_DIFF":
            out["stalled_empty_diff"] = True
        if fail_log_path:
            out["fail_log_path"] = fail_log_path
        return _annotate_cold(out)

    shift_note = (
        "\nFORCED PERSPECTIVE SHIFT (doom loop detected — identical failure fingerprint repeated): "
        "discard the prior hypothesis completely and diagnose from first principles."
        if doom_loop else ""
    )
    out = {
        "attempt": attempt, "action": "cancel_and_rca",
        "message": (
            ("Doom loop detected (identical failure signature repeated): " if doom_loop else "Two stalls in this chain: ")
            + "task_cancel any still-running child, run a read-only DEEP_RCA first, then re-plan "
            "the edit from the RCA result (dispatch_verify on the RCA returns resume_plan_args; failed models are deprioritized)."
        ),
        "next_plan_args": _replan_args(
            ticket, mode="read_only", role="DEEP_RCA", allow_globs=None, verify_cmds=None, parallel=None, gate_exemptions=None,
            goal=(
                f"Root-cause why {attempt} attempts failed ({why}).{shift_note}{log_hint}\n"
                f"Do not edit files; report the root cause with path:line evidence.\n\nOriginal goal: {base_goal}"
            ),
        ),
    }
    if doom_loop:
        out["doom_loop_detected"] = True
    if fail_log_path:
        out["fail_log_path"] = fail_log_path
    return _annotate_cold(out)


def append_review_verdict(sdir, ticket, verdict, notes="", now_dt=None, reviewer=None, lens="", critic_index=0, aggregate_verdict="", batch_review_id=""):
    now_dt = now_dt or utc_now()
    rec = {
        "ts": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "task_id": ticket["task_id"],
        "root_task_id": ticket.get("root_task_id") or ticket["task_id"],
        "model": ticket.get("model_id"),
        "author": f"{ticket.get('instance_id')}:{ticket.get('model_id')}",
        "reviewer": (reviewer or {}).get("key") or ticket.get("alt_reviewer") or "",
        "domain": ticket.get("domain"),
        "verdict": verdict,
        "notes": str(notes or "")[:500],
        "critic_index": critic_index,
        "lens": lens,
        "aggregate_verdict": aggregate_verdict or verdict,
        "batch_review_id": batch_review_id,
    }
    path = os.path.join(sdir, "telemetry", "reviews.jsonl")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with state_lock(sdir, ".ledger.lock"):
        with open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    return rec


CAPABILITIES_MAX_AGE_HOURS = 168  # provider/model edits are caught earlier by the settings fingerprint
CAPABILITIES_FINGERPRINT_KEYS = ("providerInstances", "providerModelPreferences")


def t3_settings_fingerprint(settings_path=None):
    """Short hash of the settings.json sections that shape the model catalog ("" when unreadable)."""
    try:
        with open(settings_path or get_t3_settings_path(), "r", encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return ""
    if not isinstance(data, dict):
        return ""
    sub = {k: data.get(k) for k in CAPABILITIES_FINGERPRINT_KEYS}
    return hashlib.sha256(json.dumps(sub, sort_keys=True, ensure_ascii=False).encode("utf-8")).hexdigest()[:16]


def capabilities_status(state_dir=None, t3_settings_path=None, now_dt=None):
    """{'age_h', 'stale', 'reason'}: reason is missing | settings_changed | expired | ''."""
    path = os.path.join(state_dir or get_state_dir(), "cache", "t3_capabilities.json")
    try:
        with open(path, "r", encoding="utf-8") as f:
            doc = json.load(f)
    except (OSError, ValueError):
        return {"age_h": None, "stale": True, "reason": "missing"}
    synced = parse_iso_utc(str(doc.get("synced_at") or ""))
    if synced is None:
        return {"age_h": None, "stale": True, "reason": "missing"}
    age = round(((now_dt or utc_now()) - synced).total_seconds() / 3600.0, 1)
    snap_fp = str(doc.get("settings_fingerprint") or "")
    if snap_fp and snap_fp != t3_settings_fingerprint(t3_settings_path):
        return {"age_h": age, "stale": True, "reason": "settings_changed"}
    if age > CAPABILITIES_MAX_AGE_HOURS:
        return {"age_h": age, "stale": True, "reason": "expired"}
    return {"age_h": age, "stale": False, "reason": ""}


ACP_SELF_SYNC_ENV = ("T3_ACP_MCP_NODE", "T3_ACP_MCP_ENDPOINT", "T3_ACP_MCP_AUTHORIZATION")


def acp_mcp_call(tool, arguments=None, timeout=8):
    """Call a T3 MCP tool through T3's documented `acp-mcp-call` fast path.

    Only works when T3 injected its per-session ACP MCP env into this process (ACP drivers such as
    antigravity); Codex/Claude/OpenCode children do not get it. Returns (structured_result|None, reason).
    Never logs env values (the authorization token is a per-session secret).
    """
    if os.environ.get("T3_DISPATCH_NO_SELF_SYNC"):
        return None, "disabled"
    args_json = json.dumps(arguments or {})
    call_bin = os.environ.get("T3_ACP_MCP_CALL", "")
    if call_bin:  # Windows launcher: reads the JSON args from stdin
        cmd, stdin_txt = [call_bin, tool, "-"], args_json
    else:
        if any(not os.environ.get(k) for k in ACP_SELF_SYNC_ENV):
            return None, "no_acp_env"
        node = os.environ["T3_ACP_MCP_NODE"]
        if not os.path.isfile(node):
            return None, "acp_node_missing"
        entry = os.environ.get("T3_ACP_MCP_ENTRYPOINT", "")
        cmd, stdin_txt = [node] + ([entry] if entry else []) + ["acp-mcp-call", tool, args_json], None
    env = dict(os.environ)
    env["ELECTRON_RUN_AS_NODE"] = "1"
    try:
        proc = subprocess.run(cmd, input=stdin_txt, env=env, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "timeout"
    except OSError as exc:
        return None, f"spawn_failed:{exc.__class__.__name__}"
    if proc.returncode != 0:
        return None, f"exit_{proc.returncode}"
    try:
        data = json.loads(proc.stdout)
    except ValueError:
        return None, "bad_json"
    if isinstance(data, dict) and data.get("isError"):
        return None, "tool_error"
    return unwrap_capabilities_payload(data), "ok"


def fetch_capabilities_via_acp(timeout=8):
    """orchestrator_capabilities via acp_mcp_call; (payload|None, reason)."""
    payload, why = acp_mcp_call("orchestrator_capabilities", {}, timeout=timeout)
    if payload is None:
        return None, why
    if not isinstance(payload, dict) or not isinstance(payload.get("providers"), list):
        return None, "unexpected_shape"
    return payload, "ok"


MCP_SERVER_NAMES = ("t3-dispatch", "t3-dispatch-mcp")


def mcp_registration_status(settings_path=None):
    """Where t3-dispatch-mcp is registered for T3 agents.

    T3 persists its MCP registry in settings.json `mcpServers` (written by T3 itself, `transport` schema);
    under an ACP session the live registry is also readable via t3_mcp_servers_read. Returns
    {'registered': True|False|None, 'source': ...}; None = cannot verify from this process.
    """
    try:
        with open(settings_path or get_t3_settings_path(), "r", encoding="utf-8") as f:
            raw = json.load(f)
        reg = raw.get("mcpServers") if isinstance(raw, dict) else None
        hit = next((reg[n] for n in MCP_SERVER_NAMES if n in reg), None) if isinstance(reg, dict) else None
        if hit is not None:
            enabled = not isinstance(hit, dict) or hit.get("enabled", True) is not False
            return {"registered": enabled, "source": "settings.json" + ("" if enabled else " (disabled)")}
    except (OSError, ValueError):
        pass
    res, why = acp_mcp_call("t3_mcp_servers_read", {})
    if isinstance(res, dict) and isinstance(res.get("servers"), dict):
        hit = next((res["servers"][n] for n in MCP_SERVER_NAMES if n in res["servers"]), None)
        if hit is None:
            return {"registered": False, "source": "t3-registry"}
        enabled = not isinstance(hit, dict) or hit.get("enabled", True) is not False
        return {"registered": enabled, "source": "t3-registry" + ("" if enabled else " (disabled)")}
    return {"registered": None, "source": f"unverified:{why}"}


def ensure_fresh_capabilities(sync_capabilities=None, state_dir=None, t3_settings_path=None, now_dt=None):
    """Refresh the machine-wide snapshot before planning. Order: caller-supplied payload, then ACP self-sync
    (only when stale). Returns the status dict plus `source` (caller | acp_self_sync | cache) and `self_sync`."""
    sdir = state_dir or get_state_dir()
    if sync_capabilities:
        save_capabilities_snapshot(sync_capabilities, state_dir=sdir, t3_settings_path=t3_settings_path)
        st = capabilities_status(sdir, t3_settings_path, now_dt)
        return {**st, "source": "caller"}
    st = capabilities_status(sdir, t3_settings_path, now_dt)
    if not st["stale"]:
        return {**st, "source": "cache"}
    payload, why = fetch_capabilities_via_acp()
    if payload is not None:
        save_capabilities_snapshot(payload, state_dir=sdir, t3_settings_path=t3_settings_path)
        return {**capabilities_status(sdir, t3_settings_path, now_dt), "source": "acp_self_sync", "self_sync": "ok"}
    return {**st, "source": "cache", "self_sync": why}


def capabilities_snapshot_age_hours(state_dir=None, now_dt=None):
    """Age of the machine-wide orchestrator_capabilities snapshot in hours (None when missing)."""
    path = os.path.join(state_dir or get_state_dir(), "cache", "t3_capabilities.json")
    try:
        with open(path, "r", encoding="utf-8") as f:
            synced = parse_iso_utc(str(json.load(f).get("synced_at") or ""))
    except (OSError, ValueError):
        return None
    if synced is None:
        return None
    return round(((now_dt or utc_now()) - synced).total_seconds() / 3600.0, 1)


def plan_and_lock_task(*args, **kwargs):
    """Plan + lock one ticket. The capabilities snapshot is refreshed *before* planning (caller payload or
    ACP self-sync); a stale snapshot is advisory only, so callers never re-plan just to sync."""
    sync = kwargs.pop("sync_capabilities", None)
    supersedes = str(kwargs.pop("supersedes", "") or "")
    sdir = kwargs.get("state_dir") or get_state_dir()
    cap = ensure_fresh_capabilities(sync, state_dir=sdir, t3_settings_path=kwargs.get("t3_settings_path"), now_dt=kwargs.get("now_dt"))
    res = _plan_and_lock_task_impl(*args, **kwargs)
    if isinstance(res, dict):
        annotate_capabilities(res, cap)
        if supersedes and not res.get("delegation_blocked"):
            res["superseded"] = mark_ticket_superseded(sdir, supersedes, res["task_id"])
    return res


MAX_BATCH_TASKS = 20


def _normalize_rel_path(pat):
    s = str(pat or "").strip().replace("\\", "/")
    s = re.sub(r":\d+(?:-\d+)?$", "", s)
    while s.startswith("./"):
        s = s[2:]
    return s.rstrip("/")


def _glob_to_regex(pat):
    s = _normalize_rel_path(pat)
    out = ["^"]
    i, n = 0, len(s)
    while i < n:
        if s[i:i + 3] == "**/":
            out.append("(?:.*/)?")
            i += 3
        elif s[i:i + 2] == "**":
            out.append(".*")
            i += 2
        elif s[i] == "*":
            out.append("[^/]*")
            i += 1
        elif s[i] == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(s[i]))
            i += 1
    out.append("$")
    return re.compile("".join(out))


def _path_matches_glob(path, pat):
    p = _normalize_rel_path(path)
    g = _normalize_rel_path(pat)
    if not p or not g:
        return False
    return bool(_glob_to_regex(g).match(p))


def _has_wildcard(pat):
    return any(ch in pat for ch in ("*", "?", "["))


def _globs_may_overlap(pat_a, pat_b):
    """Conservative static overlap check between two repo-relative file/glob patterns."""
    a = _normalize_rel_path(pat_a)
    b = _normalize_rel_path(pat_b)
    if not a or not b:
        return True
    if a == b:
        return True
    wa, wb = _has_wildcard(a), _has_wildcard(b)
    if not wa and not wb:
        return a.startswith(b + "/") or b.startswith(a + "/")
    if not wa and wb:
        return _path_matches_glob(a, b)
    if wa and not wb:
        return _path_matches_glob(b, a)
    sa = [seg for seg in a.split("/") if seg]
    sb = [seg for seg in b.split("/") if seg]
    for pa, pb in zip(sa, sb):
        if _has_wildcard(pa) or _has_wildcard(pb):
            return True
        if pa != pb:
            return False
    return True


def _find_dirty_anchors(pre_dirty, anchors, allow_globs):
    """Detect parent uncommitted dirty files that overlap a worktree task's anchors or allow_globs."""
    if not pre_dirty:
        return []
    dirty_paths = sorted(pre_dirty.keys())
    norm_anchors = [_normalize_rel_path(a) for a in (anchors or []) if _normalize_rel_path(a)]
    norm_allows = [_normalize_rel_path(g) for g in (allow_globs or []) if _normalize_rel_path(g)]
    hits = []
    for dp in dirty_paths:
        if any(_globs_may_overlap(dp, a) for a in norm_anchors) or any(_path_matches_glob(dp, g) for g in norm_allows):
            hits.append(dp)
    return hits[:10]


def plan_batch(task_kwargs_list, sync_capabilities=None, state_dir=None, t3_settings_path=None, now_dt=None, **_ignored):
    """Plan a parallel fan-out in one call: one capabilities refresh, pre-flight scope collision check,
    automatic mutual exclusion between disjoint edit tasks, and one locked ticket per task."""
    if not isinstance(task_kwargs_list, list) or not task_kwargs_list:
        raise ValueError("tasks must be a non-empty list")
    if len(task_kwargs_list) > MAX_BATCH_TASKS:
        raise ValueError(f"at most {MAX_BATCH_TASKS} tasks per batch")
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    cap = ensure_fresh_capabilities(sync_capabilities, state_dir=sdir, t3_settings_path=t3_settings_path, now_dt=now_dt)
    batch_id = f"t3b-{now_dt.strftime('%Y%m%d%H%M%S')}-{uuid.uuid4().hex[:6]}"

    # Pre-flight scope collision analysis across parallel edit tasks + auto mutual-exclusion on disjoint globs.
    edit_indices = [i for i, kw in enumerate(task_kwargs_list) if str(kw.get("mode") or "edit") == "edit"]
    scope_conflicts = []
    auto_deny_by_idx = defaultdict(list)

    if len(edit_indices) > 1:
        for i in edit_indices:
            ag = [str(g).strip() for g in (task_kwargs_list[i].get("allow_globs") or []) if str(g).strip()]
            if not ag:
                scope_conflicts.append({
                    "type": "unscoped_parallel_edit",
                    "tasks": [i],
                    "message": f"Parallel edit task[{i}] omits allow_globs (repo-wide write risk). Pin disjoint allow_globs before spawning.",
                })
        for pos, i in enumerate(edit_indices):
            ag_i = [str(g).strip() for g in (task_kwargs_list[i].get("allow_globs") or []) if str(g).strip()]
            an_i = [str(a).strip() for a in (task_kwargs_list[i].get("anchors") or []) if str(a).strip()]
            for j in edit_indices[pos + 1:]:
                ag_j = [str(g).strip() for g in (task_kwargs_list[j].get("allow_globs") or []) if str(g).strip()]
                an_j = [str(a).strip() for a in (task_kwargs_list[j].get("anchors") or []) if str(a).strip()]
                overlaps = []
                if ag_i and ag_j:
                    for pa in ag_i:
                        for pb in ag_j:
                            if _globs_may_overlap(pa, pb):
                                overlaps.append([pa, pb])
                elif an_i and an_j:
                    for pa in an_i:
                        for pb in an_j:
                            if _globs_may_overlap(pa, pb):
                                overlaps.append([pa, pb])
                if overlaps:
                    scope_conflicts.append({
                        "type": "scope_overlap",
                        "tasks": [i, j],
                        "patterns": overlaps[:6],
                        "message": f"Parallel edit tasks [{i}, {j}] have overlapping scope ({overlaps[0][0]} <-> {overlaps[0][1]}). Freeze shared interfaces via frozen_globs or serialize.",
                    })
                elif ag_i and ag_j:
                    # Disjoint concrete scopes: auto-inject sibling allow_globs into deny_globs for deterministic mutual exclusion.
                    auto_deny_by_idx[i].extend(ag_j)
                    auto_deny_by_idx[j].extend(ag_i)

    # Map conflicting edit indices so real scope collisions block spawning unless explicitly overridden via user_directive.
    conflicts_by_idx = defaultdict(list)
    for c in scope_conflicts:
        for tidx in (c.get("tasks") or []):
            conflicts_by_idx[tidx].append(c)

    # Capture repo baseline once per unique repo_path in the batch.
    baselines_by_repo = {}
    plans = []
    for idx, raw_kw in enumerate(task_kwargs_list):
        kw = {k: v for k, v in raw_kw.items() if k not in ("sync_capabilities", "supersedes")}
        raw_ud = kw.get("user_directive")
        has_ud_escape = bool(isinstance(raw_ud, dict) and raw_ud.get("allow_scope_conflict") is True)
        if idx in conflicts_by_idx and not has_ud_escape:
            c_list = conflicts_by_idx[idx]
            plans.append({
                "delegation_blocked": True,
                "block_reason": "PARALLEL_SCOPE_CONFLICT",
                "batch_id": batch_id,
                "batch_index": idx,
                "conflicts": c_list,
                "recommended_action": "fix_scope_or_serialize",
                "message": (
                    f"Parallel edit task[{idx}] blocked due to scope conflict ({', '.join(c['type'] for c in c_list)}). "
                    "Pin disjoint allow_globs, freeze shared interfaces via frozen_globs, serialize the tasks, "
                    "or explicitly acknowledge via user_directive.allow_scope_conflict=true."
                ),
            })
            continue
        rpath = str(kw.get("repo_path") or "").strip()
        if rpath not in baselines_by_repo:
            baselines_by_repo[rpath] = capture_repo_baseline(rpath or ".", strict=bool(rpath))
        extra_deny = auto_deny_by_idx.get(idx) or []
        if extra_deny:
            merged_deny = list(kw.get("deny_globs") or [])
            for g in extra_deny:
                if g not in merged_deny:
                    merged_deny.append(g)
            kw["deny_globs"] = merged_deny
        plans.append(_plan_and_lock_task_impl(
            state_dir=sdir, t3_settings_path=t3_settings_path, now_dt=now_dt,
            baseline=baselines_by_repo[rpath], batch_id=batch_id, batch_index=idx, **kw,
        ))
    out = {
        "batch": True,
        "batch_id": batch_id,
        "count": len(plans),
        "blocked": sum(1 for p in plans if p.get("delegation_blocked")),
        "scope_conflicts": scope_conflicts,
        "plans": plans,
    }
    if len(edit_indices) > 1:
        merge_order = sorted(
            edit_indices,
            key=lambda i: (len(task_kwargs_list[i].get("allow_globs") or []) or 99, i),
        )
        out["merge_guidance"] = {
            "recommended_merge_order": [plans[i].get("task_id") for i in merge_order if plans[i].get("task_id")],
            "note": "Merge worktrees sequentially (narrowest scope first), rebasing and re-running verify_cmds after each merge.",
        }
    return annotate_capabilities(out, cap)


def annotate_capabilities(res, cap):
    res["capabilities_stale"] = bool(cap.get("stale"))
    if cap.get("source") == "acp_self_sync":
        res["capabilities_source"] = "acp_self_sync"
    if cap.get("stale"):
        res["capabilities_stale_reason"] = cap.get("reason")
        res["capabilities_hint"] = (
            "Advisory only: this plan is valid, do NOT re-plan. If this thread already holds orchestrator_capabilities "
            "output, pass it as sync_capabilities on your NEXT dispatch_plan; otherwise do not call it just for this."
        )
    return res


def mark_ticket_superseded(sdir, old_task_id, new_task_id):
    old = load_ticket(sdir, old_task_id)
    if not old or old.get("outcome"):
        return False
    old["outcome"] = "SUPERSEDED"
    old["superseded_by"] = new_task_id
    save_ticket(sdir, old)
    return True


def normalize_user_directive(raw):
    """Validate an explicit in-chat user instruction ({model, effort, isolation, reason, options, allow_scope_conflict}); {} when absent."""
    if not isinstance(raw, dict):
        return {}
    out = {k: str(raw.get(k) or "").strip() for k in ("model", "effort", "isolation", "reason")}
    out = {k: v for k, v in out.items() if v}
    if "effort" in out:
        out["effort"] = out["effort"].lower()
    if "isolation" in out:
        out["isolation"] = out["isolation"].lower()
        if out["isolation"] not in ("worktree", "shared"):
            raise ValueError("user_directive.isolation must be 'worktree' or 'shared'")
    raw_opts = raw.get("options")
    if isinstance(raw_opts, dict) and raw_opts:
        out["options"] = {str(k): v for k, v in raw_opts.items() if str(k).strip() and v is not None}
    if raw.get("allow_scope_conflict") is True:
        out["allow_scope_conflict"] = True
    return out if any(k in out for k in ("model", "effort", "isolation", "options", "allow_scope_conflict")) else {}


def _resolve_user_pinned_model(raw, models_list):
    """Match '<instance>:<model>' or a bare model id. Returns (entry, '') or (None, USER_MODEL_UNKNOWN|USER_MODEL_UNAVAILABLE).
    Role policy (can_delegate, tiers, snoozes) is deliberately ignored: only hard T3 availability counts."""
    want = str(raw or "").strip().lower()
    matches = [m for m in models_list if m["key"].lower() == want]
    if not matches:
        matches = [m for m in models_list if m["model_id"].lower() == want]
    if not matches and ":" in want:
        matches = [m for m in models_list if m["model_id"].lower() == want.split(":", 1)[1]]
    if not matches:
        return None, "USER_MODEL_UNKNOWN"
    runnable = [m for m in matches if m["enabled"] and m.get("cap_can_run_child", True)]
    if not runnable:
        return None, "USER_MODEL_UNAVAILABLE"
    runnable.sort(
        key=lambda m: (
            m["quota_snoozed"],
            _effective_provider_order_key(m),
            -SUBSCRIPTION_TIER_PRIORITY.get(m.get("subscription_tier", "standard"), 2),
            m["key"],
        )
    )
    return runnable[0], ""


VALID_SHORTCUT_EXEMPTIONS = ("test_skip", "type_suppress", "lint_suppress", "test_backdoor")


def normalize_gate_exemptions(raw):
    """Validate and canonicalize optional Stage-1 verify-diff exemptions locked on a ticket."""
    if not raw:
        return {}
    if not isinstance(raw, dict):
        raise ValueError("gate_exemptions must be an object")
    out = {}
    for bkey in ("allow_empty_diff", "allow_assertion_drop", "allow_protected_configs"):
        if raw.get(bkey):
            out[bkey] = True
    sc_raw = raw.get("allow_shortcuts") or []
    if isinstance(sc_raw, str):
        sc_raw = [sc_raw]
    shortcuts = []
    for item in sc_raw:
        sv = str(item or "").strip().lower()
        if not sv:
            continue
        if sv not in VALID_SHORTCUT_EXEMPTIONS:
            raise ValueError(
                f"Invalid gate_exemptions.allow_shortcuts '{sv}' (valid: {', '.join(VALID_SHORTCUT_EXEMPTIONS)})"
            )
        if sv not in shortcuts:
            shortcuts.append(sv)
    if shortcuts:
        out["allow_shortcuts"] = shortcuts
    return out


def _domain_tags_match(query_domain, candidate_tag):
    """Match normalized domain tags by exact match, substring, or non-generic token overlap."""
    q = str(query_domain or "").strip().lower()
    c = str(candidate_tag or "").strip().lower()
    if not q or not c or q == "general" or c == "general":
        return False
    if q == c or q in c or c in q:
        return True
    stop = {"all", "general", "code", "dev", "task", "check", "mode", "app"}
    qt = {tok for tok in re.split(r"[-_/\s]+", q) if len(tok) >= 2 and tok not in stop}
    ct = {tok for tok in re.split(r"[-_/\s]+", c) if len(tok) >= 2 and tok not in stop}
    return bool(qt & ct)


def _plan_and_lock_task_impl(
    goal,
    caller_model="",
    mode="edit",
    role="AUTO",
    domain="general",
    anchors=None,
    allow_globs=None,
    deny_globs=None,
    frozen_globs=None,
    acceptance_criteria=None,
    non_goals=None,
    verify_cmds=None,
    gate_exemptions=None,
    parallel=False,
    preferred_model="",
    sync_capabilities=None,
    repo_path="",
    baseline=None,
    retry_of="",
    user_directive=None,
    artifact_out=None,
    verified_facts=None,
    disproven_approaches=None,
    parent_thread_id="",
    shared_decisions=None,
    est_ctx_k=0,
    cross_family=False,
    complexity="auto",
    profile="",
    batch_id="",
    batch_index=0,
    state_dir=None,
    runtime_dir=None,
    t3_settings_path=None,
    now_dt=None,
):
    sdir = state_dir or get_state_dir()
    rdir = runtime_dir or get_runtime_dir()
    now_dt = now_dt or utc_now()

    if sync_capabilities:  # direct callers only; plan_and_lock_task/plan_batch refresh before planning
        save_capabilities_snapshot(sync_capabilities, state_dir=sdir, t3_settings_path=t3_settings_path)

    chain = resolve_retry_chain(sdir, retry_of, mode)
    avoid_counts = defaultdict(int)
    if chain["attempt"] >= 3:  # two stalls already: deprioritize every model that failed in this chain
        for k in chain["failed_models"]:
            avoid_counts[k] += 1

    reg = build_registered_models_catalog(
        state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3_settings_path, now_dt=now_dt
    )
    pol_global = reg.get("role_policy_global") or DEFAULT_ROLE_POLICY_GLOBAL

    repo_profile_cfg = load_repo_profile((baseline or {}).get("repo_root") or repo_path or ".")
    raw_profile = str(profile or "").strip().lower()
    if raw_profile and raw_profile not in VALID_PROJECT_PROFILES:
        raise ValueError(f"Invalid profile '{profile}'. Valid: {', '.join(VALID_PROJECT_PROFILES)}")
    eff_profile = raw_profile or str(repo_profile_cfg.get("profile") or "")
    eff_complexity = str(complexity or "auto").strip().lower() or "auto"
    if eff_complexity not in VALID_COMPLEXITIES:
        raise ValueError(f"Invalid complexity '{complexity}'. Valid: {', '.join(VALID_COMPLEXITIES)}")

    role_explicit = bool(role and str(role).upper() != "AUTO")
    slot = infer_role_slot(goal, mode=mode, domain=domain, anchors=anchors) if not role_explicit else role.upper()
    auto_light_routed = False
    trivial_overridden_by_risk = False
    has_hard_signal = bool(
        _HARD_OR_SENSITIVE_TASK_RE.search(f"{goal} {domain}")
        or any(_HARD_OR_SENSITIVE_TASK_RE.search(str(p)) for p in list(anchors or []) + list(allow_globs or []))
    )
    if not role_explicit and mode == "edit" and chain["attempt"] == 1:
        if eff_complexity == "trivial":
            if has_hard_signal:
                trivial_overridden_by_risk = True
            else:
                slot = "SCANNER"
                auto_light_routed = True
        elif eff_complexity == "hard":
            slot = "BUILDER"
        elif eff_complexity == "auto":
            if eff_profile == "economy" and not has_hard_signal:
                slot = "SCANNER"
                auto_light_routed = True
            elif eff_profile == "balanced" and is_trivial_edit_task(
                goal, domain=domain, anchors=anchors, allow_globs=allow_globs,
                frozen_globs=frozen_globs, parallel=parallel,
            ):
                slot = "SCANNER"
                auto_light_routed = True
    elif not role_explicit and mode == "read_only" and eff_profile == "economy" and slot == "DEEP_RCA" and not has_hard_signal:
        slot = "MAPPER" if _REVIEW_GOAL_RE.search(goal) else "SCANNER"

    # Effective review policy & scout allowance layered: profile.toml > profile preset > global policy.
    eff_review_mode = str(
        repo_profile_cfg.get("review_mode")
        or ("on_demand" if eff_profile == "economy" else ("risk_gated" if eff_profile == "critical" else ""))
    ).strip().lower()
    if eff_review_mode and eff_review_mode not in VALID_REVIEW_MODES:
        eff_review_mode = "risk_gated"
    eff_max_critics = repo_profile_cfg.get("max_critics")
    if "allow_native_readonly_scouts" in repo_profile_cfg:
        allow_scouts_cfg = bool(repo_profile_cfg["allow_native_readonly_scouts"])
    elif eff_profile == "economy":
        allow_scouts_cfg = False
    else:
        allow_scouts_cfg = bool(pol_global.get("allow_native_readonly_scouts", True))

    role_cfg = next((r for r in reg["roles"] if str(r.get("slot", "")).upper() == slot), None)
    if role_cfg is None and reg["roles"]:
        role_cfg = reg["roles"][0]
    role_queue_obj = next(
        (rq for rq in reg.get("role_queues", []) if str(rq.get("slot", "")).upper() == slot),
        None,
    )
    slot_priority_strict = bool(role_queue_obj and role_queue_obj.get("priority_customized"))
    if role_queue_obj and role_queue_obj.get("models"):
        slot_queue = list(role_queue_obj["models"])
    else:
        slot_queue = []
        if role_cfg:
            for rk in ("primary", "fallback"):
                mv = str(role_cfg.get(rk) or "").strip()
                if mv and mv not in slot_queue:
                    slot_queue.append(mv)
    slot_effort = (
        (role_queue_obj.get("default_effort") if role_queue_obj else None)
        or ((role_cfg.get("initial_effort") or role_cfg.get("default_effort")) if role_cfg else None)
        or "medium"
    )
    slot_escalation_effort = (
        (role_queue_obj.get("escalation_effort") if role_queue_obj else None)
        or (role_cfg.get("escalation_effort") if role_cfg else None)
        or "high"
    )
    critical_builder = (eff_profile == "critical" and slot == "BUILDER" and mode == "edit")
    eff_min_tier = None
    if role_cfg and role_cfg.get("min_tier") is not None:
        try:
            eff_min_tier = int(role_cfg["min_tier"])
        except (TypeError, ValueError):
            eff_min_tier = None
    if critical_builder:
        eff_min_tier = max(eff_min_tier or 0, 2)

    top_orchestrators = [
        m["key"]
        for m in sorted(
            (m for m in reg["models"] if m["enabled"] and m["can_orchestrate"]),
            key=lambda x: (
                1 if x["quota_snoozed"] else 0,
                -int(x["capability_tier"]),
                -(x["telemetry_7d"]["win_rate_pct"] or 80.0),
                _effective_provider_order_key(x),
                -SUBSCRIPTION_TIER_PRIORITY.get(x.get("subscription_tier", "standard"), 2),
                x["key"],
            ),
        )
    ][:4]

    # Gate 1: Orchestrator Eligibility Verification on caller_model
    caller_raw = str(caller_model or "").strip()
    caller_entry = _resolve_caller_entry(caller_raw, reg["models"])
    is_small_task = (len(anchors or []) <= 2 and slot in ("SCANNER", "BUILDER") and not parallel)

    channels_by_id = {c["id"]: c for c in reg["channels"]}

    def _auto_select():
        """Gates 1-3 + scoring. Returns a delegation_blocked dict or (chosen, snoozed_skipped, skipped_uphill, all_snoozed_warning)."""
        if caller_entry is None and pol_global.get("block_unknown_caller", True):
            return {
                "delegation_blocked": True,
                "block_reason": "UNKNOWN_OR_MISSING_CALLER_MODEL",
                "caller_model": caller_raw or "(missing)",
                "recommended_action": "direct_in_thread" if is_small_task else "switch_top_level_orchestrator",
                "recommended_orchestrators": top_orchestrators,
                "message": (
                    f"Delegation blocked: caller_model '{caller_raw or '(missing)'}' is not registered in the approved orchestrator allowlist. "
                    "Do NOT call delegate_task—handle small edits directly in this thread, or ask the user to switch the top-level T3 chat to: "
                    + (", ".join(top_orchestrators) if top_orchestrators else "(enable an orchestrator in t3-dispatch ui)")
                    + "."
                ),
            }

        if caller_entry is not None and (not caller_entry["can_orchestrate"] or not caller_entry["enabled"]):
            return {
                "delegation_blocked": True,
                "block_reason": "CALLER_NOT_ORCHESTRATOR",
                "caller_model": caller_entry["key"],
                "caller_capability_tier": caller_entry["capability_tier"],
                "caller_capability_tier_label": caller_entry["capability_tier_label"],
                "recommended_action": "direct_in_thread" if is_small_task else "switch_top_level_orchestrator",
                "recommended_orchestrators": top_orchestrators,
                "message": (
                    f"Delegation blocked: active top-level model '{caller_entry['key']}' ({caller_entry['capability_tier_label']}) "
                    "is disabled as an orchestrator to prevent weak-orchestrator delegation distortion. "
                    + (
                        "Complete this localized task directly in the current thread without calling delegate_task."
                        if is_small_task
                        else f"Do NOT call delegate_task; advise the user to switch the top-level T3 thread to: {', '.join(top_orchestrators) or '(none enabled)'}."
                    )
                ),
            }


        # Gate 2: Strictly enforce UI-checked Worker Allowlist (can_delegate)
        base_pool = [m for m in reg["models"] if m["enabled"] and m["can_delegate"]]
        if not base_pool:
            return {
                "delegation_blocked": True,
                "block_reason": "EMPTY_WORKER_POOL",
                "caller_model": caller_entry["key"] if caller_entry else caller_raw,
                "recommended_action": "direct_in_thread",
                "recommended_orchestrators": top_orchestrators,
                "message": "Delegation blocked: zero worker models currently have 'can_delegate' enabled in t3-dispatch ui.",
            }

        # Optional Gate 2b: Generic cross-family filter (e.g. independent pre-code or architecture audit)
        if cross_family and caller_entry is not None and str(caller_entry.get("family") or "").strip():
            cf_caller_fam = str(caller_entry["family"]).strip().lower()
            cf_pool = [m for m in base_pool if str(m.get("family") or "").strip().lower() != cf_caller_fam]
            if not cf_pool:
                return {
                    "delegation_blocked": True,
                    "block_reason": "NO_CROSS_FAMILY_WORKER",
                    "caller_model": caller_entry["key"],
                    "caller_family": cf_caller_fam,
                    "recommended_action": "ask_user",
                    "message": (
                        f"Delegation blocked: cross_family=true requested from '{cf_caller_fam}' caller "
                        f"'{caller_entry['key']}', but zero enabled workers from another model family are available."
                    ),
                }
            base_pool = cf_pool

        # Gate 3: Anti-Uphill Capability Tier Lock (worker_tier <= caller_tier for edit tasks,
        # with optional read-only DEEP_RCA (or cross-family MAPPER) consultation exception for T2 -> T3)
        skipped_uphill = []
        if caller_entry is not None and pol_global.get("forbid_uphill_edit", True):
            c_tier = caller_entry["capability_tier"]
            readonly_t2_consult = (
                mode == "read_only"
                and (slot == "DEEP_RCA" or (cross_family and slot == "MAPPER"))
                and c_tier >= 2
                and pol_global.get("allow_t2_readonly_t3", True)
            )
            max_worker_tier = 3 if readonly_t2_consult else c_tier

            if preferred_model:
                pm_l = preferred_model.strip().lower()
                pref_hit = next(
                    (m for m in base_pool if m["key"].lower() == pm_l or m["model_id"].lower() == pm_l),
                    None,
                )
                if pref_hit is not None and pref_hit["capability_tier"] > max_worker_tier:
                    return {
                        "delegation_blocked": True,
                        "block_reason": "UPHILL_ORCHESTRATION_FORBIDDEN",
                        "caller_model": caller_entry["key"],
                        "caller_capability_tier": c_tier,
                        "requested_worker": pref_hit["key"],
                        "requested_worker_tier": pref_hit["capability_tier"],
                        "recommended_action": "switch_top_level_orchestrator",
                        "recommended_orchestrators": [k for k in top_orchestrators if k != caller_entry["key"]] or top_orchestrators,
                        "message": (
                            f"Delegation blocked: {caller_entry['capability_tier_label']} orchestrator '{caller_entry['key']}' "
                            f"cannot dispatch stronger {pref_hit['capability_tier_label']} worker '{pref_hit['key']}' in '{mode}' mode. "
                            "Either dispatch a peer/downhill worker or ask the user to switch the top-level T3 chat to a T3 orchestrator."
                        ),
                    }

            skipped_uphill = [m["key"] for m in base_pool if m["capability_tier"] > max_worker_tier]
            tier_pool = [m for m in base_pool if m["capability_tier"] <= max_worker_tier]
            if not tier_pool:
                return {
                    "delegation_blocked": True,
                    "block_reason": "UPHILL_ORCHESTRATION_FORBIDDEN",
                    "caller_model": caller_entry["key"],
                    "caller_capability_tier": c_tier,
                    "skipped_uphill_models": skipped_uphill,
                    "recommended_action": "switch_top_level_orchestrator",
                    "recommended_orchestrators": top_orchestrators,
                    "message": (
                        f"Delegation blocked: all enabled worker models ({', '.join(skipped_uphill)}) exceed "
                        f"caller '{caller_entry['key']}' ({caller_entry['capability_tier_label']}) capability tier."
                    ),
                }
            base_pool = tier_pool

        non_snoozed_pool = [m for m in base_pool if not m["quota_snoozed"]]
        snoozed_skipped = [
            {"key": m["key"], "reset_at": m["quota_snooze_info"]["reset_at"]}
            for m in base_pool if m["quota_snoozed"] and m["quota_snooze_info"]
        ]

        all_snoozed_warning = False
        if non_snoozed_pool:
            candidates = non_snoozed_pool
        else:
            # Every registered model on the machine is snoozed -> sort by earliest reset_at as graceful last resort
            candidates = sorted(base_pool, key=lambda m: (m["quota_snooze_info"] or {}).get("reset_at", "9999"))
            all_snoozed_warning = True

        pm_l = preferred_model.strip().lower() if preferred_model else ""

        def _pref_match(m):
            if not pm_l or m["quota_snoozed"]:
                return 0
            if m["key"].lower() == pm_l:
                return 2
            if m["model_id"].lower() == pm_l:
                return 1
            return 0

        def _is_conserved_minimal(m):
            # Conserve minimal subscription pools on routine high-volume tasks,
            # preserving headroom at full weight for DEEP_RCA & cross-family verification.
            return m.get("subscription_tier", "standard") == "minimal" and slot in ("SCANNER", "MAPPER", "BUILDER")

        def _channel_health_rank(m):
            ch = channels_by_id.get(m["preferred_channel"])
            if not ch:
                return 2
            st = ch["effective_status"]
            if st in ("cooldown", "down", "disabled"):
                return 0
            if st == "throttled":
                return 1
            return 2

        def _channel_cost(m):
            ch = channels_by_id.get(m["preferred_channel"])
            return float(ch["cost_multiplier"]) if ch else 1.0

        def _score_model_pure(m):
            sc = 0.0
            if role_cfg:
                if m["model_id"] == role_cfg.get("primary"):
                    sc += 55.0
                elif m["model_id"] == role_cfg.get("fallback"):
                    sc += 35.0

            prof = m["personalization"]
            dom_l = str(domain or "").lower()
            if dom_l and dom_l != "general":
                if any(_domain_tags_match(dom_l, d) for d in prof["preferred_domains"]):
                    sc += 28.0
                if any(_domain_tags_match(dom_l, d) for d in prof["avoid_domains"]):
                    sc -= 40.0

            # Context-window fit & optional role min_tier soft penalty (never hard-blocks future models).
            est_k = int(est_ctx_k or 0)
            if est_k > 0 and int(m.get("max_input_k") or 200) < est_k:
                sc -= 45.0
            if eff_min_tier is not None:
                if int(m.get("capability_tier") or 2) < eff_min_tier:
                    sc -= 30.0

            ch = channels_by_id.get(m["preferred_channel"])
            if ch:
                if ch["effective_status"] == "throttled":
                    sc -= 35.0
                sc -= float(ch["cost_multiplier"]) * 12.0
            if m.get("subscription_tier") == "metered" and slot in ("SCANNER", "MAPPER", "BUILDER"):
                sc -= 8.0
            if eff_profile == "economy" and mode == "edit" and chain["attempt"] == 1 and eff_complexity != "hard":
                # Economy profile favors low-cost T1/T2 workers over flagship T3 on first-attempt edits.
                tier_i = int(m.get("capability_tier") or 2)
                if tier_i >= 3:
                    sc -= 25.0
                elif tier_i == 1 and not has_hard_signal:
                    sc += 12.0

            t7 = m["telemetry_7d"]
            if t7["runs"] >= 1:
                # Bayesian shrinkage (prior 75% win rate, pseudo-count 6) prevents small-sample whiplash.
                bayes_global = (float(t7["passes"]) + 4.5) / (float(t7["runs"]) + 6.0)
                sc += ((bayes_global - 0.75) / 0.25) * 20.0
            if dom_l and dom_l != "general" and t7.get("domain_win"):
                d_passes, d_runs = 0, 0
                for d_key, d_val in t7["domain_win"].items():
                    dk_l = str(d_key or "").lower()
                    if dk_l == "general":
                        continue
                    if dk_l == dom_l or dom_l in dk_l or dk_l in dom_l:
                        d_passes += int(d_val.get("passes") or 0)
                        d_runs += int(d_val.get("runs") or 0)
                if d_runs >= 1:
                    bayes_dom = (float(d_passes) + 2.25) / (float(d_runs) + 3.0)
                    sc += ((bayes_dom - 0.75) / 0.25) * 16.0
            if t7["http_429"] >= 3:
                sc -= 20.0
            sc -= min(30.0, 10.0 * t7.get("review_rejects", 0))  # Stage-2 reviewer REJECTs in the last 7 days
            return sc

        # Layer 1: Independent model selection (pure model score + coarse availability buckets;
        # no premium/standard or instance_priority leakage across distinct model_ids).
        groups = defaultdict(list)
        for m in candidates:
            groups[m["model_id"]].append(m)

        dom_l_check = str(domain or "").lower()
        slot_rank_map = {mid: idx for idx, mid in enumerate(slot_queue)}

        def _is_domain_avoided(m):
            if not dom_l_check:
                return False
            avoid_list = (m.get("personalization") or {}).get("avoid_domains") or []
            return any(dom_l_check in d.lower() or d.lower() in dom_l_check for d in avoid_list if d)

        def _slot_rank(m):
            return slot_rank_map.get(m["model_id"], len(slot_queue) + 1000)

        def _exceeds_window(m):
            est_k = int(est_ctx_k or 0)
            return est_k > 0 and int(m.get("max_input_k") or 200) < est_k

        def _below_min_tier(m):
            if eff_min_tier is None:
                return False
            return int(m.get("capability_tier") or 2) < eff_min_tier

        def _layer1_instance_key(m):
            econ_relaxed = (eff_profile == "economy" and mode == "edit" and chain["attempt"] == 1 and eff_complexity != "hard")
            use_strict_slot = bool(slot_priority_strict and not econ_relaxed)
            return (
                -_pref_match(m),
                0 if _channel_health_rank(m) > 0 else 1,
                1 if _exceeds_window(m) else 0,
                avoid_counts.get(m["key"], 0),
                1 if _is_conserved_minimal(m) else 0,
                0 if econ_relaxed else (1 if _below_min_tier(m) else 0),
                (1 if _is_domain_avoided(m) else 0) if use_strict_slot else 0,
                _slot_rank(m) if use_strict_slot else 0,
                -_score_model_pure(m),
                (m.get("quota_snooze_info") or {}).get("reset_at", "9999") if all_snoozed_warning else "",
                m["model_id"],
            )

        ranked_models = sorted(
            groups.items(),
            key=lambda kv: min(_layer1_instance_key(m) for m in kv[1]),
        )
        _, chosen_group = ranked_models[0]

        # Layer 2: Independent provider instance selection for the chosen model_id.
        def _layer2_provider_key(m):
            exact_pref = bool(pm_l and not m["quota_snoozed"] and m["key"].lower() == pm_l)
            return (
                0 if exact_pref else 1,
                1 if m["quota_snoozed"] else 0,
                avoid_counts.get(m["key"], 0),
                -_channel_health_rank(m),
                1 if _is_conserved_minimal(m) else 0,
                _effective_provider_order_key(m),
                -SUBSCRIPTION_TIER_PRIORITY.get(m.get("subscription_tier", "standard"), 2),
                _channel_cost(m),
                m["key"],
            )

        ranked_providers = sorted(chosen_group, key=_layer2_provider_key)
        return ranked_providers[0], snoozed_skipped, skipped_uphill, all_snoozed_warning

    # Precedence: explicit user instruction > hard scope/verify locks > USER-OVERRIDE config > role policy > scoring.
    ud = normalize_user_directive(user_directive)
    user_override = None
    if ud.get("model"):
        pinned, pin_err = _resolve_user_pinned_model(ud["model"], reg["models"])
        if pinned is None:
            return {
                "delegation_blocked": True,
                "block_reason": pin_err,
                "caller_model": caller_entry["key"] if caller_entry else caller_raw,
                "requested_worker": ud["model"],
                "recommended_action": "ask_user" if pin_err == "USER_MODEL_UNAVAILABLE" else "resync_capabilities",
                "message": (
                    f"User-pinned model '{ud['model']}' is registered but its T3 instance is disabled or cannot run child tasks. "
                    "Tell the user; do not silently pick another model."
                    if pin_err == "USER_MODEL_UNAVAILABLE"
                    else f"User-pinned model '{ud['model']}' is not in the model catalog. Call orchestrator_capabilities once, "
                    "then re-run dispatch_plan with it in sync_capabilities; if still unknown, ask the user."
                ),
            }
        chosen = pinned
        snoozed_skipped, skipped_uphill, all_snoozed_warning = [], [], False
        bypassed, warnings = [], []
        if caller_entry is None:
            if pol_global.get("block_unknown_caller", True):
                bypassed.append("unknown_caller_gate")
        elif not caller_entry["can_orchestrate"] or not caller_entry["enabled"]:
            bypassed.append("orchestrator_gate")
        if not pinned["can_delegate"]:
            bypassed.append("worker_allowlist")
        if caller_entry is not None and pol_global.get("forbid_uphill_edit", True):
            ro_consult = (
                mode == "read_only"
                and (slot == "DEEP_RCA" or (cross_family and slot == "MAPPER"))
                and caller_entry["capability_tier"] >= 2
                and pol_global.get("allow_t2_readonly_t3", True)
            )
            if pinned["capability_tier"] > (3 if ro_consult else caller_entry["capability_tier"]):
                bypassed.append("uphill_gate")
        if pinned["quota_snoozed"]:
            bypassed.append("quota_snooze")
            warnings.append(f"'{pinned['key']}' is quota-snoozed until {(pinned['quota_snooze_info'] or {}).get('reset_at', '?')}; it may stop early.")
        user_override = {"model": pinned["key"], "bypassed": bypassed, "warnings": warnings}
    else:
        auto = _auto_select()
        if isinstance(auto, dict):
            return auto
        chosen, snoozed_skipped, skipped_uphill, all_snoozed_warning = auto
    prof = chosen["personalization"]

    allowed_effs = [e.lower() for e in chosen["allowed_efforts"]]
    effort_escalated = False
    effort_ladder_reason = ""
    if ud.get("effort"):  # user-chosen effort ignores per-model banned_efforts; only T3-legal values are enforced
        effort = nearest_legal_effort(ud["effort"], allowed_effs or ["medium"])
        user_override = user_override or {"bypassed": [], "warnings": []}
        user_override["effort"] = effort
        if ud["effort"] not in AUTO_EFFORTS and effort != ud["effort"]:
            user_override["warnings"].append(f"effort '{ud['effort']}' is not offered by '{chosen['key']}'; using '{effort}'.")
        if effort in set(prof["banned_efforts"]):
            user_override["warnings"].append(f"effort '{effort}' is banned by routing policy for '{chosen['key']}'; proceeding due to user_directive.")
    else:
        want_eff = str(prof["default_effort_override"] or slot_effort or "medium").strip().lower()
        if slot == "BUILDER" and mode == "edit" and repo_profile_cfg.get("builder_effort"):
            want_eff = str(repo_profile_cfg["builder_effort"]).strip().lower()
        banned_effs = set(prof["banned_efforts"])
        legal_effs = [e for e in allowed_effs if e not in banned_effs] or allowed_effs or ["medium"]
        effort = nearest_legal_effort(want_eff, legal_effs)
        # Critical profile or T1-primary domain-avoidance (e.g. finance/quant/shared-lib) starts T2+ BUILDER at high effort.
        primary_mid = slot_queue[0] if slot_queue else (role_cfg.get("primary") if role_cfg else "")
        dom_l_eff = str(domain or "").lower()
        t1_primary_domain_avoided = False
        if (
            slot == "BUILDER"
            and mode == "edit"
            and eff_profile != "economy"
            and chain["attempt"] == 1
            and primary_mid
            and chosen["model_id"] != primary_mid
            and dom_l_eff
        ):
            for pm_entry in reg["models"]:
                if pm_entry["model_id"] == primary_mid and int(pm_entry.get("capability_tier") or 2) < 2:
                    p_avoid = (pm_entry.get("personalization") or {}).get("avoid_domains") or []
                    if any(dom_l_eff in d.lower() or d.lower() in dom_l_eff for d in p_avoid if d):
                        t1_primary_domain_avoided = True
                        break
        if (
            (critical_builder or t1_primary_domain_avoided)
            and not repo_profile_cfg.get("builder_effort")
            and effort not in AUTO_EFFORTS
        ):
            crit_target = str(slot_escalation_effort or "high").strip().lower()
            crit_clamped = nearest_legal_effort(crit_target, legal_effs)
            def _eff_rank(e):
                return EFFORT_ORDER.index(e) if e in EFFORT_ORDER else EFFORT_ORDER.index("medium")
            if _eff_rank(crit_clamped) > _eff_rank(effort):
                effort = crit_clamped
                effort_escalated = True
                effort_ladder_reason = "critical_profile" if critical_builder else "critical_domain_avoid"
        if chain.get("escalate_effort") and mode == "edit" and effort not in AUTO_EFFORTS:
            prior_eff = str(chain.get("prior_effort") or "").strip().lower()
            base_eff = prior_eff if (prior_eff and prior_eff not in AUTO_EFFORTS) else effort
            laddered = _escalate_effort_step(base_eff, slot_escalation_effort, legal_effs)
            if laddered != effort:
                effort = laddered
                effort_escalated = True
                effort_ladder_reason = str(chain.get("escalation_reason") or "correctness_failure")

    ch_id = chosen["preferred_channel"]
    ch_obj = channels_by_id.get(ch_id)
    if ch_obj and ch_obj["effective_status"] in ("cooldown", "down", "disabled"):
        healthy_ch = next((c for c in reg["channels"] if c["effective_status"] == "healthy"), None)
        if healthy_ch:
            ch_id = healthy_ch["id"]
            ch_obj = healthy_ch

    anchors = list(anchors or [])
    allow_globs = list(allow_globs or [])
    deny_globs = list(deny_globs or [])
    frozen_globs = [str(g).strip() for g in (frozen_globs or []) if str(g).strip()]
    acceptance_criteria = [str(x).strip() for x in (acceptance_criteria or []) if str(x).strip()]
    non_goals = [str(x).strip() for x in (non_goals or []) if str(x).strip()]
    verify_cmds = list(verify_cmds or [])
    verified_facts_list = [str(x).strip() for x in (verified_facts or []) if str(x).strip()]
    disproven_list = [str(x).strip() for x in (disproven_approaches or []) if str(x).strip()]
    eff_parent_thread_id = str(parent_thread_id or "").strip() or str(chain.get("parent_thread_id") or "").strip()
    orig_goal = str(chain.get("original_goal") or goal.strip()).strip()

    # Contract-First / Interface Freeze: frozen_globs are readable reference contracts and strictly forbidden to edit.
    for fg in frozen_globs:
        if fg not in deny_globs:
            deny_globs.append(fg)
        if fg not in anchors:
            anchors.append(fg)

    task_id = f"t3d-{now_dt.strftime('%Y%m%d%H%M%S')}-{uuid.uuid4().hex[:6]}"
    want_artifact = (
        mode == "read_only"
        and (artifact_out is True or (artifact_out is None and slot in ("DEEP_RCA", "MAPPER")))
    )
    want_overflow_artifact = (
        mode == "read_only"
        and not want_artifact
        and artifact_out is None
        and slot in ("SCANNER", "VISUAL_DATA")
    )
    artifact_path = allocate_artifact_path(repo_path or ".", task_id) if (want_artifact or want_overflow_artifact) else ""
    shared_decisions_list = [str(x).strip() for x in (shared_decisions or []) if str(x).strip()]
    strict_turn_budgets = bool(pol_global.get("strict_turn_budgets", False))

    is_batch_or_parallel = bool(batch_id or parallel)
    is_review_goal = bool(mode == "read_only" and slot == "DEEP_RCA" and _REVIEW_GOAL_RE.search(goal))
    native_scouts = bool(
        allow_scouts_cfg
        and slot in ("BUILDER", "DEEP_RCA")
        and not is_batch_or_parallel
        and not (mode == "read_only" and (cross_family or is_review_goal))
    )
    if mode == "read_only":
        header = "[Role: T3 Delegated Subagent — Read-Only Analysis | Modify ZERO files. Do NOT load t3-dispatch or call T3 delegate_task.]"
        custom_rules = prof["review_rules"] or prof["edit_rules"]
    else:
        header = "[Role: T3 Delegated Subagent — Bounded Edit | Do NOT load t3-dispatch or call T3 delegate_task.]"
        custom_rules = prof["edit_rules"]

    brief_lines = [header, "", f"## Goal (Domain: `{domain}`)", goal.strip()]
    anti_drift_handoff = False
    if chain["attempt"] >= 2:
        anti_drift_handoff = True
        scope_parts = []
        if allow_globs:
            scope_parts.append(f"allow=`{', '.join(allow_globs)}`")
        if anchors:
            scope_parts.append(f"anchors=`{', '.join(anchors[:6])}`")
        scope_str = "; ".join(scope_parts) if scope_parts else "(repo-wide bounded to goal)"

        facts_parts = list(verified_facts_list[:4])
        if chain.get("parent_artifact_path"):
            facts_parts.append(f"Prior RCA artifact: `{chain['parent_artifact_path']}`")
        facts_str = "; ".join(facts_parts) if facts_parts else "Verify directly from anchors (no raw log dumps)."

        falsified_parts = list(disproven_list[:4])
        for h in (chain.get("attempt_history") or [])[-4:]:
            lbl = f"attempt {h.get('attempt', '?')}"
            if h.get("warm_round"):
                lbl += f".w{h['warm_round']}"
            note = f"{lbl} [{h.get('model') or '?'} -> {h.get('outcome') or '?'}]: {str(h.get('excerpt') or '').replace(chr(10), ' ')[:140]}"
            if h.get("fail_log_path"):
                note += f" (log: `{h['fail_log_path']}`)"
            falsified_parts.append(note)
        falsified_str = "; ".join(falsified_parts) if falsified_parts else "Previous attempt failed; avoid repeating the same approach."

        constraint_parts = []
        if frozen_globs:
            constraint_parts.append(f"frozen_globs=`{', '.join(frozen_globs)}`")
        if non_goals:
            constraint_parts.append(f"non_goals={'; '.join(non_goals[:3])}")
        if deny_globs:
            constraint_parts.append(f"deny=`{', '.join(deny_globs[:4])}`")
        constraints_str = "; ".join(constraint_parts) if constraint_parts else "Respect strict scope boundaries and zero shortcuts."

        verify_parts = []
        if verify_cmds:
            verify_parts.append(f"cmds=`{' && '.join(verify_cmds)}`")
        if acceptance_criteria:
            verify_parts.append(f"criteria={'; '.join(acceptance_criteria[:3])}")
        verify_str = "; ".join(verify_parts) if verify_parts else "Pass Stage-1 scope/shortcut gate and report real exit codes."

        brief_lines.extend([
            "\n## Cold-Restart Handoff (Anti-Drift Brief)",
            f"1. **Scope & Core Anchors**: {scope_str}",
            f"2. **Verified Facts & Artifacts**: {facts_str}",
            f"3. **Falsified Approaches (Do NOT Repeat)**: {falsified_str}",
            f"4. **Immutable Constraints**: {constraints_str}",
            f"5. **Acceptance & Verification**: {verify_str}",
        ])
    if native_scouts:
        brief_lines.append("\n## Bounded Native Read-Only Scouts\n- You may use at most 3 native read-only research/explore subagents. Scouts may inspect and report only; no edits. Keep all file edits and verification in this current thread.")
    elif mode == "read_only":
        brief_lines[0] = "[Role: T3 Delegated Subagent — Read-Only Analysis | Modify ZERO files. Single thread; do not spawn subagents. Do NOT load t3-dispatch or call T3 delegate_task.]"
    elif mode == "edit":
        brief_lines[0] = "[Role: T3 Delegated Subagent — Bounded Edit | Single thread. Do NOT load t3-dispatch or call T3 delegate_task; do not spawn subagents.]"
    if shared_decisions_list:
        brief_lines.append("\n## Shared Decisions (Immutable Across Parallel Workers)")
        for sd in shared_decisions_list[:6]:
            brief_lines.append(f"- {sd}")
    if acceptance_criteria:
        brief_lines.append("\n## Acceptance Criteria")
        for ac in acceptance_criteria:
            brief_lines.append(f"- {ac}")
    if non_goals:
        brief_lines.append("\n## Non-Goals (Out of Scope)")
        for ng in non_goals:
            brief_lines.append(f"- {ng}")
    if anchors:
        brief_lines.append("\n## Target Anchors (No Blind Full-Repo Scans)")
        for a in anchors:
            brief_lines.append(f"- `{a}`")
    if mode == "edit":
        brief_lines.append("\n## Strict Scope Boundaries")
        brief_lines.append(f"- **Allowlisted globs**: `{', '.join(allow_globs) if allow_globs else '(repo-wide except protected configs)'}`")
        if deny_globs:
            brief_lines.append(f"- **Forbidden globs**: `{', '.join(deny_globs)}`")
        if frozen_globs:
            brief_lines.append(f"- **Frozen contract (read-only)**: `{', '.join(frozen_globs)}` — treat as fixed interface; do NOT edit.")
        if verify_cmds:
            brief_lines.append("\n## Required Verification Commands (Run & Report Real Exit Codes)")
            for c in verify_cmds:
                brief_lines.append(f"- `{c}`")
            brief_lines.append("- Prefer fail-fast flags (e.g. `pytest -x`, `jest --bail`, `go test -failfast`) while iterating; run the full listed commands once before finishing.")
        turn_cap = EDIT_TURN_BUDGET_BY_ROLE.get(slot, 20)
        brief_lines.append("\n## Execution Discipline")
        if strict_turn_budgets:
            brief_lines.append(f"- Target budget: `<= {turn_cap}` tool rounds (advisory). If 2 consecutive verification runs hit the same failure with no new evidence, stop as `Blocked` instead of looping.")
        else:
            brief_lines.append("- If 2 consecutive verification runs hit the same failure with no new evidence, stop as `Blocked` instead of looping.")
        brief_lines.append("- Ambiguity stop: never guess missing cross-module contracts or ambiguous requirements; stop immediately as `Blocked` with exact `path:line` questions.")
    else:
        brief_lines.append("\n## Read-Only Discipline")
        if strict_turn_budgets:
            brief_lines.append("- Modify ZERO tracked/repo files (`git status --porcelain` must stay empty). Target budget: `<= 10` tool rounds (advisory); abort if 2 consecutive rounds add no new `path:line` or primary-source URL evidence.")
        else:
            brief_lines.append("- Modify ZERO tracked/repo files (`git status --porcelain` must stay empty). Abort if 2 consecutive rounds add no new `path:line` or primary-source URL evidence.")
        if want_artifact and artifact_path:
            brief_lines.append(f"- Artifact handoff: write full findings with exact `path:line` or source URL evidence to `{artifact_path}` (inside `.git/`, keeps worktree clean), and return ONLY a concise `<= 10`-line executive summary in chat.")
        elif want_overflow_artifact and artifact_path:
            brief_lines.append(f"- Size-triggered spill: keep chat response `<= 15` lines (no raw log/code dumps). ONLY if full findings exceed ~15 lines, write details to `{artifact_path}` and return the concise summary + path.")

    if custom_rules:
        brief_lines.append(f"\n## Personalized Model Guardrails (`{chosen['key']}`)")
        for idx, rtxt in enumerate(custom_rules[:4], 1):
            brief_lines.append(f"{idx}. {rtxt}")

    brief_lines.append("\n## Output Format\nReport concisely (`<= 15` lines; no raw log/code dumps) in 3 sections (`Completed / Unverified / Blocked`) with exact `path:line` (or source URLs) and real exit codes.")
    assembled_brief = "\n".join(brief_lines)
    # Tail recitation ONLY on cold restarts or long briefs (>2000 chars) to counter lost-in-the-middle without taxing short tasks.
    if chain["attempt"] >= 2 or len(assembled_brief) > 2000:
        recite = []
        if allow_globs and mode == "edit":
            recite.append(f"Scope allow: `{', '.join(allow_globs[:4])}`")
        if frozen_globs:
            recite.append(f"Do NOT edit frozen: `{', '.join(frozen_globs[:4])}`")
        if verify_cmds:
            v_str = " && ".join(verify_cmds[:3])
            if len(v_str) > 120:
                v_str = v_str[:117].rstrip() + "..."
            recite.append(f"Verify: `{v_str}`")
        elif mode == "read_only":
            recite.append("Read-only: modify ZERO files")
        if recite:
            assembled_brief += "\n\n## Non-negotiables (Re-read)\n" + "\n".join(f"- {r}" for r in recite[:3])

    if ud.get("isolation"):
        use_worktree = ud["isolation"] == "worktree"
        user_override = user_override or {"bypassed": [], "warnings": []}
        user_override["isolation"] = ud["isolation"]
    else:
        use_worktree = bool(mode == "edit" and parallel)
    chosen_oid = chosen.get("effort_option_id")
    if chosen_oid is None:
        chosen_oid = DEFAULT_EFFORT_OPTION_BY_PROVIDER.get(str(chosen.get("t3_provider") or ""), "")
    if chosen_oid and isinstance(ud.get("options"), dict) and chosen_oid in ud["options"]:
        user_override = user_override or {"bypassed": [], "warnings": []}
        user_override["warnings"].append(
            f"Ignored effort key '{chosen_oid}' in user_directive.options; use user_directive.effort to override reasoning effort."
        )
    goal_head = (goal.strip().splitlines() or ["task"])[0]
    delegate_args = build_delegate_task_args(
        chosen,
        effort,
        assembled_brief,
        title=f"{slot}: {goal_head}",
        task_role=T3_TASK_ROLE_BY_MODE.get(mode, "general"),
        client_request_id=task_id,
        isolation="worktree" if use_worktree else "",
        extra_options=ud.get("options"),
    )

    norm_exemptions = normalize_gate_exemptions(gate_exemptions)
    raw_repo_arg = str(repo_path or "").strip()

    # Lock the diff baseline now: reroutes inherit the original one so partial edits stay attributable.
    repo_baseline = (
        baseline if baseline is not None else capture_repo_baseline(raw_repo_arg or ".", strict=bool(raw_repo_arg))
    )
    dirty_anchors = (
        _find_dirty_anchors(repo_baseline.get("pre_dirty"), anchors, allow_globs)
        if use_worktree else []
    )
    brief_bytes = len(assembled_brief.encode("utf-8"))
    verify_missing = bool(
        mode == "edit"
        and not verify_cmds
        and not norm_exemptions.get("allow_empty_diff")
        and not _is_docs_only_scope(allow_globs, anchors)
    )
    suggested_verify = (
        _suggest_verify_cmds(repo_baseline.get("repo_root") or raw_repo_arg or ".")
        if verify_missing else []
    )

    ticket = {
        "task_id": task_id,
        "created_at": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "caller_model": caller_entry["key"] if caller_entry else caller_raw,
        "goal": goal,
        "original_goal": orig_goal,
        "mode": mode,
        "role": slot,
        "domain": domain,
        "cross_family": bool(cross_family),
        "est_ctx_k": int(est_ctx_k or 0),
        "complexity": eff_complexity,
        "profile": eff_profile,
        "auto_light_routed": auto_light_routed,
        **({"effective_review_mode": eff_review_mode} if eff_review_mode else {}),
        **({"effective_max_critics": int(eff_max_critics)} if eff_max_critics is not None else {}),
        "shared_decisions": shared_decisions_list,
        "anchors": anchors,
        "parallel": bool(parallel),
        "instance_id": chosen["instance_id"],
        "t3_provider": chosen["t3_provider"],
        "model_id": chosen["model_id"],
        "family": chosen["family"],
        "capability_tier": int(chosen["capability_tier"]),
        "max_input_k": int(chosen.get("max_input_k") or 200),
        "effort": effort,
        "effort_escalated": effort_escalated,
        "brief_bytes": brief_bytes,
        "verify_missing": verify_missing,
        "channel": ch_id,
        "allow_globs": allow_globs,
        "deny_globs": deny_globs,
        "frozen_globs": frozen_globs,
        "acceptance_criteria": acceptance_criteria,
        "non_goals": non_goals,
        "verify_cmds": verify_cmds,
        "verified_facts": verified_facts_list,
        "disproven_approaches": disproven_list,
        "parent_thread_id": eff_parent_thread_id,
        "child_thread_id": "",
        "warm_rounds": 0,
        "warm_followup_pending": False,
        "artifact_path": artifact_path,
        "batch_id": batch_id,
        "batch_index": int(batch_index or 0),
        "repo_root": repo_baseline.get("repo_root", ""),
        "base_sha": repo_baseline.get("base_sha", ""),
        "pre_dirty": repo_baseline.get("pre_dirty", {}),
        "pre_dirty_truncated": bool(repo_baseline.get("pre_dirty_truncated", False)),
        "attempt": chain["attempt"],
        "root_task_id": chain["root_task_id"] or task_id,
        "parent_task_id": chain["parent_task_id"],
        "failed_models": chain["failed_models"],
        "failure_fingerprints": chain["failure_fingerprints"],
        "last_failure_fingerprint": chain["last_failure_fingerprint"],
        "same_root_cause_streak": chain["same_root_cause_streak"],
        "attempt_history": chain["attempt_history"],
        "resume_edit": chain["resume_edit"],
    }
    if norm_exemptions:
        ticket["gate_exemptions"] = norm_exemptions
    if ud:
        ticket["user_directive"] = ud
        ticket["user_override"] = user_override
    tickets_dir = os.path.join(sdir, "tickets")
    atomic_write_text(os.path.join(tickets_dir, f"{task_id}.json"), json.dumps(ticket, indent=2) + "\n")

    res_out = {
        "delegation_blocked": False,
        "task_id": task_id,
        "attempt": chain["attempt"],
        "caller_model": caller_entry["key"] if caller_entry else caller_raw,
        "caller_capability_tier": caller_entry["capability_tier"] if caller_entry else None,
        "role_slot": slot,
        "baseline": {
            "base_sha": repo_baseline.get("base_sha", ""),
            "pre_dirty_files": len(repo_baseline.get("pre_dirty") or {}),
        },
        "selected": {
            "key": chosen["key"],
            "instance_id": chosen["instance_id"],
            "t3_provider": chosen["t3_provider"],
            "model": chosen["model_id"],
            "family": chosen["family"],
            "capability_tier": chosen["capability_tier"],
            "capability_tier_label": chosen["capability_tier_label"],
            "subscription_tier": chosen["subscription_tier"],
            "instance_priority": chosen.get("instance_priority", DEFAULT_INSTANCE_PRIORITY),
            "reasoning_effort": effort,
            **({"effort_escalated": True, "effort_ladder_reason": effort_ladder_reason} if effort_escalated else {}),
            "brief_bytes": brief_bytes,
            "channel": ch_id,
            "channel_multiplier": ch_obj["cost_multiplier"] if ch_obj else 1.0,
            "win_rate_7d_pct": chosen["telemetry_7d"]["win_rate_pct"],
            "matched_prompt_ids": prof["matched_ids"],
            "injected_word_count": prof["edit_word_count"] if mode == "edit" else prof["review_word_count"],
            "skipped_quota_snoozed": snoozed_skipped,
            "skipped_uphill_models": skipped_uphill,
            "all_snoozed_warning": all_snoozed_warning,
        },
        **({"user_override": user_override} if user_override else {}),
        **({"project_profile": eff_profile} if eff_profile else {}),
        **({"profile_warnings": repo_profile_cfg["_warnings"]} if repo_profile_cfg.get("_warnings") else {}),
        **({"complexity": eff_complexity} if eff_complexity != "auto" else {}),
        **({"complexity_warning": "complexity='trivial' overridden: task matches hard/sensitive risk signals; kept on BUILDER."} if trivial_overridden_by_risk else {}),
        **({"review_hint": "Lightweight worker selected; verify the diff directly (or run dispatch_verify) before proceeding."} if auto_light_routed else {}),
        **({"artifact_path": artifact_path} if artifact_path else {}),
        **({"batch_id": batch_id} if batch_id else {}),
        **({"anti_drift_handoff": True, "handoff_items": 5} if anti_drift_handoff else {}),
        "delegate_task_args": delegate_args,
    }
    if norm_exemptions:
        res_out["gate_exemptions"] = norm_exemptions
    if not raw_repo_arg and mode == "edit":
        res_out["repo_path_warning"] = (
            "Advisory: repo_path was omitted (fell back to MCP server cwd). "
            "Pass an explicit absolute repo_path in multi-window sessions to avoid cross-repo baseline drift."
        )
    if dirty_anchors:
        res_out["worktree_dirty_anchors"] = dirty_anchors
        res_out["worktree_warning"] = (
            "Worktree children branch from committed HEAD and will NOT see uncommitted parent edits in: "
            + ", ".join(dirty_anchors)
            + ". Commit/stash first or use shared isolation."
        )

    if verify_missing:
        res_out["verify_missing"] = True
        res_out["verify_cmds_warning"] = (
            "Advisory: no verify_cmds supplied for this code edit; Stage-1 cannot execute runtime checks "
            "and will flag unverified_code_edit."
        )
        if suggested_verify:
            res_out["suggested_verify_cmds"] = suggested_verify

    # Anti-over-delegation soft advisory (non-blocking): T2/T3 orchestrators delegating a localized 1-2 file
    # non-parallel edit without user_directive pay ~75K-125K cold-cache spawn tax + handoff friction.
    non_frozen_anchors = [a for a in anchors if a not in frozen_globs]
    has_localized_anchors = (
        1 <= len(non_frozen_anchors) <= 2
        or (not non_frozen_anchors and 1 <= len(allow_globs) <= 2 and all(not _has_wildcard(g) for g in allow_globs))
    )
    has_localized_allows = (not allow_globs) or (len(allow_globs) <= 2 and all("**" not in g for g in allow_globs))
    if (
        mode == "edit"
        and not parallel
        and not batch_id
        and not ud
        and not retry_of
        and caller_entry is not None
        and caller_entry["capability_tier"] >= 2
        and slot in ("SCANNER", "BUILDER")
        and has_localized_anchors
        and has_localized_allows
    ):
        res_out["direct_edit_recommended"] = True
        res_out["delegation_advisory"] = (
            f"Advisory: localized 1-2 file non-parallel edit from a T{caller_entry['capability_tier']} orchestrator. "
            "Spawning a child thread incurs ~75K-125K cold-cache overhead and sequential handoff risk; "
            "edit directly in-thread unless you need context isolation or a distinct model family."
        )
    elif (
        mode == "read_only"
        and not parallel
        and not batch_id
        and not ud
        and not retry_of
        and slot == "SCANNER"
        and len(non_frozen_anchors) <= 2
    ):
        res_out["native_fast_path_recommended"] = True
        res_out["delegation_advisory"] = (
            "Advisory: lightweight read-only lookup (<=2 anchors). Consider in-thread lookup or a native "
            "same-provider subagent (e.g. Agent/spawn_agent/invoke_subagent) to avoid MCP + cold-start overhead."
        )
    return res_out


def verify_locked_task(
    task_id,
    repo_path="",
    base_ref="",
    turns=0,
    ctx_k=0,
    http_429=0,
    quota_exhausted=False,
    reset_in="5h",
    reset_at="",
    snooze_scope="instance",
    quota_reason="",
    inline_bundle=False,
    review_verdict="",
    review_notes="",
    critic_verdicts=None,
    child_thread_id="",
    idle_s=None,
    context_noisy=False,
    parent_thread_id="",
    usage=None,
    state_dir=None,
    runtime_dir=None,
    t3_settings_path=None,
    now_dt=None,
):
    sdir = state_dir or get_state_dir()
    rdir = runtime_dir or get_runtime_dir()
    now_dt = now_dt or utc_now()

    ticket_path = os.path.join(sdir, "tickets", f"{task_id}.json")
    if not os.path.isfile(ticket_path):
        raise ValueError(f"Unknown task_id '{task_id}' (no locked ticket at {ticket_path})")

    with open(ticket_path, "r", encoding="utf-8") as f:
        ticket = json.load(f)

    repo_path = str(repo_path or "").strip() or str(ticket.get("repo_root") or "").strip() or "."
    pol_glob_now = load_role_policy(sdir).get("global", {})
    warm_cache_ttl_s = _resolve_warm_ttl(pol_glob_now, family=ticket.get("family") or "")
    warm_ctx_cap_override_k = int(pol_glob_now.get("warm_ctx_cap_k", 0) or 0)
    review_mode_cfg = str(
        ticket.get("effective_review_mode")
        or pol_glob_now.get("review_mode", DEFAULT_ROLE_POLICY_GLOBAL["review_mode"])
        or "risk_gated"
    ).strip().lower()
    if review_mode_cfg not in VALID_REVIEW_MODES:
        review_mode_cfg = "risk_gated"

    eff_child_tid = str(child_thread_id or "").strip() or str(ticket.get("child_thread_id") or "").strip()
    if eff_child_tid:
        ticket["child_thread_id"] = eff_child_tid
    eff_ctx_k = int(ctx_k or 0) or int(ticket.get("last_ctx_k") or 0)
    if int(ctx_k or 0) > 0:
        ticket["last_ctx_k"] = int(ctx_k)
    eff_parent_tid = str(parent_thread_id or "").strip()

    def _compute_idle_for_review():
        if idle_s is not None:
            return int(idle_s)
        prev_v = parse_iso_utc(str(ticket.get("verified_at") or ""))
        if prev_v is not None:
            return max(0, int((now_dt - prev_v).total_seconds()))
        return None

    def _record_failure_state(failure_cls, summary_txt, fail_log_p=""):
        prev_fps = list(ticket.get("failure_fingerprints") or [])
        prev_last_fp = str(ticket.get("last_failure_fingerprint") or ticket.get("failure_fingerprint") or "").strip()
        if prev_last_fp and prev_last_fp not in prev_fps:
            prev_fps.append(prev_last_fp)
        fp = _compute_failure_fingerprint(failure_cls, summary_txt, repo_path)
        doom_hit = bool(fp and (fp in prev_fps or fp == prev_last_fp))
        if fp and fp == prev_last_fp:
            streak = int(ticket.get("same_root_cause_streak") or 1) + 1
        elif doom_hit:
            streak = 2
        else:
            streak = 1
        ticket["failure_fingerprints"] = prev_fps
        ticket["failure_fingerprint"] = fp
        ticket["last_failure_fingerprint"] = fp
        ticket["same_root_cause_streak"] = streak
        _append_attempt_history(ticket, failure_cls, summary_txt, fail_log_path=fail_log_p, fingerprint=fp)
        return prev_fps, fp, streak

    # Branch R: record the cross-family reviewer's verdict (no re-run of the Stage-1 gate).
    verdict = str(review_verdict or "").strip().lower()
    if critic_verdicts is not None:
        critics = critic_verdicts
        if not isinstance(critics, list) or not critics:
            raise ValueError("critic_verdicts must be a non-empty list of {reviewer, verdict, notes} with approve/reject verdicts")
        norm_critics = []
        for c in critics:
            if not isinstance(c, dict):
                raise ValueError("critic_verdicts entries must be objects with reviewer and verdict")
            rev_raw = c.get("reviewer")
            ver_raw = c.get("verdict")
            if not isinstance(rev_raw, str) or not rev_raw.strip():
                raise ValueError("each critic_verdicts entry requires a non-empty string 'reviewer'")
            if not isinstance(ver_raw, str) or ver_raw.strip().lower() not in ("approve", "reject"):
                raise ValueError("each critic_verdicts entry requires 'verdict' to be 'approve' or 'reject'")
            notes_txt = str(c.get("notes") or "")
            rep_p = str(c.get("report_path") or "").strip()
            if rep_p:
                if os.path.isfile(rep_p):
                    try:
                        with open(rep_p, "r", encoding="utf-8", errors="replace") as rf:
                            file_notes = rf.read(32769)
                        if len(file_notes) > 32768:
                            file_notes = file_notes[:32768].rstrip() + f"\n...(truncated at 32KB; full report at `{rep_p}`)"
                        else:
                            file_notes = file_notes.strip()
                        if file_notes:
                            notes_txt = (f"{notes_txt}\n{file_notes}".strip() if notes_txt else file_notes)
                    except OSError as exc:
                        warn_txt = f"[WARN: failed to read report_path `{rep_p}`: {exc}]"
                        notes_txt = (f"{notes_txt}\n{warn_txt}".strip() if notes_txt else warn_txt)
                else:
                    warn_txt = f"[WARN: report_path not found `{rep_p}`]"
                    notes_txt = (f"{notes_txt}\n{warn_txt}".strip() if notes_txt else warn_txt)
            norm_critics.append({
                "reviewer": rev_raw.strip(),
                "verdict": ver_raw.strip().lower(),
                "notes": notes_txt,
                "report_path": rep_p,
            })
        batch_id = f"{task_id}-{uuid.uuid4().hex[:10]}"
        rejects = [c for c in norm_critics if c["verdict"] == "reject"]
        aggregate = "reject" if rejects else "approve"
        consensus = "unanimous" if len(rejects) in (0, len(norm_critics)) else "split"
        reviewer_map = {
            c.get("key"): c for c in (ticket.get("alt_review_critics") or [])
            if isinstance(c, dict) and isinstance(c.get("key"), str)
        }
        for idx, critic in enumerate(norm_critics):
            rev_info = reviewer_map.get(critic["reviewer"], {"key": critic["reviewer"]})
            append_review_verdict(
                sdir, ticket, critic["verdict"], critic["notes"], now_dt=now_dt,
                reviewer=rev_info, lens=rev_info.get("lens", ""), critic_index=idx,
                aggregate_verdict=aggregate, batch_review_id=batch_id,
            )
        ticket["review_verdict"] = aggregate
        save_ticket(sdir, ticket)
        out = {
            "task_id": task_id,
            "review_recorded": True,
            "verdict": aggregate,
            "consensus": consensus,
            "vote_summary": f"{len(rejects)}/{len(norm_critics)} reject",
            "critics_recorded": len(norm_critics),
        }
        if rejects:
            evidence_lines = []
            seen_ev = set()
            for c in rejects:
                lens_lbl = reviewer_map.get(c["reviewer"], {}).get("lens", "")
                tag = f"{c['reviewer']} / {lens_lbl}" if lens_lbl else c["reviewer"]
                deduped_body = []
                for ln in str(c["notes"] or "").splitlines():
                    norm_ln = ln.strip()
                    if norm_ln and norm_ln.lower() in seen_ev:
                        continue
                    if norm_ln:
                        seen_ev.add(norm_ln.lower())
                    deduped_body.append(ln)
                body_str = "\n".join(deduped_body).strip()
                if body_str:
                    evidence_lines.append(f"[{tag}] {body_str}".rstrip())
            combined_notes = "\n".join(evidence_lines)
            summary_notes = combined_notes
            report_path = ""
            if len(combined_notes) > 1200:
                report_path = publish_critic_report(repo_path, task_id, combined_notes)
                if report_path:
                    summary_notes = f"Combined critic evidence is in `{report_path}`."
                    out["critic_report_path"] = report_path
            prev_fps, fp, streak = _record_failure_state("REVIEW_REJECT", summary_notes)
            esc = build_escalation_plan(
                ticket, "REVIEW_REJECT", summary_notes,
                prev_fingerprints=prev_fps,
                cur_fingerprint=fp,
                child_thread_id=eff_child_tid,
                ctx_k=eff_ctx_k,
                idle_s=_compute_idle_for_review(),
                context_noisy=context_noisy,
                parent_thread_id=eff_parent_tid,
                warm_cache_ttl_s=warm_cache_ttl_s,
                same_root_cause_streak=streak,
                cap_override_k=warm_ctx_cap_override_k,
                now_dt=now_dt,
            )
            if esc.get("cold_restart_reason"):
                ticket["last_warm_rejected_reason"] = esc["cold_restart_reason"]
            if report_path:
                esc["critic_report_path"] = report_path
            for plan_key in ("next_plan_args", "fallback_plan_args"):
                if plan_key in esc:
                    if report_path:
                        esc[plan_key]["goal"] += f"\n\nRead consolidated critic report: `{report_path}`"
                    elif len(combined_notes) > 480:
                        esc[plan_key]["goal"] += f"\n\nConsolidated critic evidence:\n{combined_notes}"
            if esc.get("action") == "warm_followup":
                ticket["warm_followup_pending"] = True
                if report_path:
                    esc["t3_thread_send_args"]["message"] += f"\n- **Consolidated Critic Report**: `{report_path}`"
                elif len(combined_notes) > 480:
                    esc["t3_thread_send_args"]["message"] += f"\n- **Consolidated Critic Evidence**:\n{combined_notes}"
            else:
                ticket["warm_followup_pending"] = False
            save_ticket(sdir, ticket)
            out["escalation_plan"] = esc
        return out
    if verdict:
        if verdict not in ("approve", "reject"):
            raise ValueError("review_verdict must be 'approve' or 'reject'")
        rec = append_review_verdict(sdir, ticket, verdict, review_notes, now_dt=now_dt)
        ticket["review_verdict"] = verdict
        out = {"task_id": task_id, "review_recorded": True, "verdict": verdict, "reviewer": rec["reviewer"]}
        if verdict == "reject":
            prev_fps, fp, streak = _record_failure_state("REVIEW_REJECT", review_notes)
            esc = build_escalation_plan(
                ticket, "REVIEW_REJECT", review_notes,
                prev_fingerprints=prev_fps,
                cur_fingerprint=fp,
                child_thread_id=eff_child_tid,
                ctx_k=eff_ctx_k,
                idle_s=_compute_idle_for_review(),
                context_noisy=context_noisy,
                parent_thread_id=eff_parent_tid,
                warm_cache_ttl_s=warm_cache_ttl_s,
                same_root_cause_streak=streak,
                cap_override_k=warm_ctx_cap_override_k,
                now_dt=now_dt,
            )
            if esc.get("cold_restart_reason"):
                ticket["last_warm_rejected_reason"] = esc["cold_restart_reason"]
            ticket["warm_followup_pending"] = (esc.get("action") == "warm_followup")
            out["escalation_plan"] = esc
        save_ticket(sdir, ticket)
        return out

    # Branch A: Out-of-Quota / Usage-Limit Abort -> Park via Quota Snooze, 0% Quality Penalty, Auto-Reroute!
    if quota_exhausted:
        scope_key = (
            f"{ticket['instance_id']}:{ticket['model_id']}"
            if str(snooze_scope).lower() == "model"
            else ticket["instance_id"]
        )
        snooze_entry = set_quota_snooze(
            scope=scope_key,
            reset_in=reset_in,
            reset_at=reset_at,
            reason=quota_reason or f"Quota limit hit on task {task_id}",
            state_dir=sdir,
            now_dt=now_dt,
        )
        append_quota_unavailable_ledger(
            model_id=ticket["model_id"],
            channel_id=ticket["channel"],
            effort=ticket["effort"],
            domain=ticket["domain"],
            task_id=task_id,
            detail=f"quota_snoozed:{scope_key}_until_{snooze_entry['reset_at']}",
            state_dir=sdir,
            now_dt=now_dt,
        )
        ud_prev = ticket.get("user_directive") or {}
        if ud_prev.get("model"):  # never silently swap a model the user named
            ticket["outcome"] = "UNAVAILABLE_QUOTA"
            save_ticket(sdir, ticket)
            return {
                "task_id": task_id,
                "passed": False,
                "quota_exhausted": True,
                "quota_snoozed": True,
                "stage1_status": "UNAVAILABLE_QUOTA",
                "win_rate_penalized": False,
                "snooze": snooze_entry,
                "rerouted_plan": None,
                "action": "ask_user",
                "message": (
                    f"User-pinned model '{ticket['instance_id']}:{ticket['model_id']}' hit its quota (reset {snooze_entry['reset_at']}). "
                    "Ask the user to wait or name another model, then dispatch_plan with user_directive.model."
                ),
            }
        rerouted = plan_and_lock_task(
            goal=ticket["goal"],
            caller_model=ticket.get("caller_model") or "",
            mode=ticket["mode"],
            role="AUTO" if ticket.get("auto_light_routed") else ticket["role"],
            domain=ticket["domain"],
            user_directive={k: v for k, v in ud_prev.items() if k != "model"} or None,
            anchors=ticket.get("anchors") or [],
            allow_globs=ticket.get("allow_globs") or [],
            deny_globs=ticket.get("deny_globs") or [],
            frozen_globs=ticket.get("frozen_globs") or [],
            acceptance_criteria=ticket.get("acceptance_criteria") or [],
            non_goals=ticket.get("non_goals") or [],
            verify_cmds=ticket.get("verify_cmds") or [],
            gate_exemptions=ticket.get("gate_exemptions") or None,
            parallel=bool(ticket.get("parallel", False)),
            cross_family=bool(ticket.get("cross_family", False)),
            est_ctx_k=int(ticket.get("est_ctx_k") or 0),
            complexity=str(ticket.get("complexity") or "auto"),
            profile=str(ticket.get("profile") or ""),
            shared_decisions=ticket.get("shared_decisions") or [],
            parent_thread_id=ticket.get("parent_thread_id") or "",
            baseline={
                "repo_root": ticket.get("repo_root", ""),
                "base_sha": ticket.get("base_sha", ""),
                "pre_dirty": ticket.get("pre_dirty") or {},
                "pre_dirty_truncated": bool(ticket.get("pre_dirty_truncated", False)),
            },
            state_dir=sdir,
            runtime_dir=rdir,
            t3_settings_path=t3_settings_path,
            now_dt=now_dt,
        )
        # A quota stop is not a quality failure: the rerouted ticket keeps this attempt's chain position.
        new_t = load_ticket(sdir, rerouted.get("task_id", "")) if isinstance(rerouted, dict) else None
        if new_t:
            for k in (
                "attempt", "root_task_id", "parent_task_id", "failed_models", "failure_fingerprints",
                "resume_edit", "original_goal", "attempt_history", "last_failure_fingerprint",
                "same_root_cause_streak", "parent_thread_id",
            ):
                new_t[k] = ticket.get(k, new_t.get(k))
            new_t["root_task_id"] = new_t.get("root_task_id") or task_id
            save_ticket(sdir, new_t)
        ticket["outcome"] = "UNAVAILABLE_QUOTA"
        save_ticket(sdir, ticket)
        return {
            "task_id": task_id,
            "passed": False,
            "quota_exhausted": True,
            "quota_snoozed": True,
            "stage1_status": "UNAVAILABLE_QUOTA",
            "win_rate_penalized": False,
            "snooze": snooze_entry,
            "rerouted_plan": rerouted,
        }

    # Branch B: Standard Deterministic Git & Test Verification Gate
    if ticket.get("warm_followup_pending"):
        ticket["warm_rounds"] = int(ticket.get("warm_rounds") or 0) + 1
        ticket["warm_followup_pending"] = False

    verify_script = os.path.join(rdir, "scripts", "verify-diff.sh")
    if not os.path.isfile(verify_script):
        raise RuntimeError(f"Missing verify-diff.sh at {verify_script}")

    cfgs = load_state_configs(state_dir=sdir, runtime_dir=rdir)
    gate_regexes = []
    for q in cfgs["quirks"]:
        if str(q.get("lever") or "").lower() == "gate" and str(q.get("status") or "trial").lower() not in ("expired", "rejected", "disabled"):
            expired, _ = is_entry_expired(q, now_dt)
            if not expired and q.get("rule"):
                gate_regexes.append(f"({q['rule']})")

    bundle_dir = os.path.join(sdir, "cache", "bundles")
    os.makedirs(bundle_dir, exist_ok=True)
    bundle_path = os.path.join(bundle_dir, f"review-{task_id}.md")
    fail_log_tmp = os.path.join(bundle_dir, f"fail-{task_id}.log")
    full_diff_out = allocate_full_diff_path(repo_path, task_id)
    for p in (bundle_path, fail_log_tmp, full_diff_out):
        if p and os.path.exists(p):
            os.unlink(p)

    created_dt = parse_iso_utc(ticket.get("created_at", ""))
    worker_elapsed_s = max(0, int((now_dt - created_dt).total_seconds())) if created_dt else 0
    root_tid = str(ticket.get("root_task_id") or task_id)
    attempt_num = int(ticket.get("attempt") or 1)

    base_used, ignore_paths = resolve_verify_baseline(ticket, repo_path, base_ref)

    cmd = [
        "bash", verify_script,
        "--repo", os.path.abspath(repo_path),
        "--base", base_used,
        "--state-dir", sdir,
        "--task-id", task_id,
        "--root-task-id", root_tid,
        "--attempt", str(attempt_num),
        "--worker-elapsed", str(worker_elapsed_s),
        "--fail-log", fail_log_tmp,
        "--model", ticket["model_id"],
        "--channel", ticket["channel"],
        "--effort", ticket["effort"],
        "--domain", ticket["domain"],
        "--role", str(ticket.get("role") or ""),
        "--review-mode", review_mode_cfg,
        "--warm-rounds", str(int(ticket.get("warm_rounds") or 0)),
        "--brief-bytes", str(int(ticket.get("brief_bytes") or 0)),
        "--turns", str(int(turns or 0)),
        "--ctx-k", str(int(ctx_k or 0)),
        "--http-429", str(int(http_429 or 0)),
    ]
    if ticket.get("verify_missing"):
        cmd.append("--verify-missing")
    if isinstance(usage, dict):
        for uk, flag in (
            ("input_tokens", "--input-tokens"),
            ("output_tokens", "--output-tokens"),
            ("cached_tokens", "--cached-tokens"),
            ("reasoning_tokens", "--reasoning-tokens"),
        ):
            if usage.get(uk) is not None and not isinstance(usage.get(uk), bool):
                try:
                    iv = max(0, int(usage[uk]))
                    cmd.extend([flag, str(iv)])
                except (TypeError, ValueError):
                    pass
        cost_raw = usage.get("cost_usd") if "cost_usd" in usage else usage.get("cost_usd_est")
        if cost_raw is not None and not isinstance(cost_raw, bool):
            try:
                fv = max(0.0, float(cost_raw))
                cmd.extend(["--cost-usd", f"{fv:.6f}".rstrip("0").rstrip(".") or "0"])
            except (TypeError, ValueError):
                pass
    if ignore_paths:
        ignore_file = os.path.join(bundle_dir, f"ignore-{task_id}.txt")
        atomic_write_text(ignore_file, "\n".join(ignore_paths) + "\n")
        cmd.extend(["--ignore-paths-file", ignore_file])

    if ticket["mode"] == "read_only":
        cmd.append("--read-only")
    else:
        gex = normalize_gate_exemptions(ticket.get("gate_exemptions"))
        if gex.get("allow_empty_diff"):
            cmd.append("--allow-empty")
        if gex.get("allow_protected_configs"):
            cmd.append("--no-protect-configs")
        if gex.get("allow_assertion_drop"):
            cmd.append("--allow-assertion-drop")
        for sc_cat in gex.get("allow_shortcuts", []):
            cmd.extend(["--allow-shortcut", sc_cat])
        if ticket.get("allow_globs"):
            cmd.extend(["--allow", ",".join(ticket["allow_globs"])])
        if ticket.get("deny_globs"):
            cmd.extend(["--deny", ",".join(ticket["deny_globs"])])
        for vcmd in ticket.get("verify_cmds", []):
            cmd.extend(["--cmd", vcmd])
        if gate_regexes:
            cmd.extend(["--extra-ban-regex", "|".join(gate_regexes)])
        cmd.extend(["--emit-review-bundle", bundle_path, "--bundle-on-risk-only"])
        if inline_bundle:
            cmd.extend(["--max-bundle-bytes", str(INLINE_BUNDLE_MAX_BYTES)])
        if full_diff_out:
            cmd.extend(["--full-diff-out", full_diff_out])

    env_clean = dict(os.environ)
    env_clean.pop("BASH_ENV", None)
    proc = subprocess.run(cmd, env=env_clean, capture_output=True, text=True)

    stdout_txt = proc.stdout.strip()
    stderr_txt = proc.stderr.strip()
    daily_pulse_alert = ""
    if "[T3-DISPATCH DAILY PULSE ALERT]" in stdout_txt:
        main_part, pulse_part = stdout_txt.split("[T3-DISPATCH DAILY PULSE ALERT]", 1)
        stdout_txt = main_part.strip()
        daily_pulse_alert = pulse_part.strip()

    passed = (proc.returncode == 0)
    needs_alt = ("NEEDS_ALT_REVIEW=true" in stdout_txt) and os.path.isfile(bundle_path)
    suppressed_raw = next(
        (x.split("review_suppressed=", 1)[1].split()[0] for x in stdout_txt.splitlines() if "review_suppressed=" in x),
        "",
    )
    m_risk = re.search(r"(?:^|\s)risk=([^\s]+)", stdout_txt)
    risk_raw_top = m_risk.group(1) if m_risk else ""
    risks_top = {x.strip() for x in risk_raw_top.split(",") if x.strip() and x.strip().lower() != "none"}
    high_risk_top = bool(risks_top & set(SEMANTIC_HIGH_RISK_TRIGGERS))

    stage1_map = {0: "PASS", 2: "FAIL_SCOPE", 3: "FAIL_SHORTCUT", 4: "FAIL_CMD", 5: "FAIL_EMPTY_DIFF"}
    raw_summary = stdout_txt or stderr_txt
    capped_summary = raw_summary if passed else _cap_failure_summary(raw_summary)
    resp = {
        "task_id": task_id,
        "passed": passed,
        "exit_code": proc.returncode,
        "stage1_status": stage1_map.get(proc.returncode, "ERROR"),
        "summary": capped_summary,
        "needs_alt_review": needs_alt,
        "high_risk": high_risk_top,
        "review_mode": review_mode_cfg,
        "daily_pulse_alert": daily_pulse_alert,
        "base_ref_used": base_used,
        "ignored_preexisting_files": len(ignore_paths),
        "worker_elapsed_s": worker_elapsed_s,
    }
    if suppressed_raw:
        resp["review_suppressed_reason"] = suppressed_raw
    if not passed and resp["stage1_status"] == "FAIL_CMD":
        m_cmd = re.search(r"=== FAILED COMMAND \[[^\]]+\] \([^)]*\): (.+?) ===", raw_summary)
        if m_cmd:
            resp["failed_cmd"] = m_cmd.group(1).strip()

    ticket["outcome"] = resp["stage1_status"]
    ticket["worker_elapsed_s"] = worker_elapsed_s
    ticket["verified_at"] = now_dt.strftime("%Y-%m-%dT%H:%M:%SZ")
    if int(ticket.get("warm_rounds") or 0) > 0:
        resp["warm_rounds"] = int(ticket["warm_rounds"])
    if not passed:
        fail_log_published = ""
        if os.path.isfile(fail_log_tmp):
            with open(fail_log_tmp, "r", encoding="utf-8", errors="replace") as flf:
                fail_log_published = publish_failure_log(repo_path, task_id, flf.read())
        if fail_log_published:
            resp["fail_log_path"] = fail_log_published
            ticket["fail_log_path"] = fail_log_published
        prev_fps, fp, streak = _record_failure_state(
            resp["stage1_status"], stdout_txt or stderr_txt, fail_log_p=fail_log_published
        )
        resp["failure_fingerprint"] = fp
        resp["same_root_cause_streak"] = streak
        esc = build_escalation_plan(
            ticket, resp["stage1_status"], stdout_txt or stderr_txt,
            fail_log_path=fail_log_published,
            prev_fingerprints=prev_fps,
            cur_fingerprint=fp,
            child_thread_id=eff_child_tid,
            ctx_k=eff_ctx_k,
            idle_s=idle_s,
            context_noisy=context_noisy,
            parent_thread_id=eff_parent_tid,
            warm_cache_ttl_s=warm_cache_ttl_s,
            same_root_cause_streak=streak,
            cap_override_k=warm_ctx_cap_override_k,
            now_dt=now_dt,
        )
        if esc.get("cold_restart_reason"):
            ticket["last_warm_rejected_reason"] = esc["cold_restart_reason"]
        ticket["warm_followup_pending"] = (esc.get("action") == "warm_followup")
        resp["escalation_plan"] = esc
    else:
        ticket["warm_followup_pending"] = False
        ticket["same_root_cause_streak"] = 0
        art_p = str(ticket.get("artifact_path") or "").strip()
        art_exists = bool(art_p and os.path.isfile(art_p))
        if art_exists:
            resp["artifact_path"] = art_p
            resp["artifact_bytes"] = os.path.getsize(art_p)
        if ticket.get("mode") == "read_only" and str(ticket.get("role") or "").upper() in ("MAPPER", "DEEP_RCA") and eff_child_tid:
            ro_ok, ro_reason, ro_cap = evaluate_warm_reuse(
                ticket,
                "FOLLOWUP_OPEN_QUESTIONS",
                ctx_k=eff_ctx_k,
                child_thread_id=eff_child_tid,
                idle_s=idle_s,
                max_input_k=ticket.get("max_input_k") or 200,
                family=ticket.get("family") or "",
                warm_cache_ttl_s=warm_cache_ttl_s,
                context_noisy=context_noisy,
                parent_thread_id=eff_parent_tid,
                allow_readonly_followup=True,
                cap_override_k=warm_ctx_cap_override_k,
            )
            ro_remaining = max(0, warm_cache_ttl_s - int(idle_s)) if idle_s is not None else warm_cache_ttl_s
            ro_unknown = []
            if idle_s is None:
                ro_unknown.append("idle_s")
            if int(eff_ctx_k or 0) <= 0:
                ro_unknown.append("ctx_k")
            ro_info = {
                "eligible": ro_ok,
                "reason": ro_reason,
                "healthy_ctx_cap_k": ro_cap,
                "cache_ttl_s": warm_cache_ttl_s,
                "remaining_ttl_s": ro_remaining,
            }
            if ro_unknown:
                ro_info["metrics_unknown"] = ro_unknown
            if ro_ok:
                ro_info["cache_expires_at"] = (now_dt + datetime.timedelta(seconds=ro_remaining)).strftime("%Y-%m-%dT%H:%M:%SZ")
                ro_info["child_thread_id"] = eff_child_tid
            resp["readonly_warm_followup"] = ro_info
        if ticket.get("mode") == "read_only" and ticket.get("resume_edit"):
            resume = dict(ticket["resume_edit"])
            resume["retry_of"] = task_id
            if art_exists:
                resume["goal"] = (
                    f"{resume.get('goal', '')}\n\n"
                    f"Read prior RCA artifact first: `{art_p}` (from RCA task {task_id}) and apply the root-cause fix."
                )
                resp["rca_artifact_path"] = art_p
            else:
                resume["goal"] = f"{resume.get('goal', '')}\n\nRoot cause (from RCA task {task_id}): <paste the RCA findings here>"
            resp["resume_plan_args"] = {k: v for k, v in resume.items() if v not in (None, "", [])}
    # Clear any prior reviewer assignment before persisting the new verification pass so
    # reverifying (e.g. standard-risk same-family fallback -> high-risk empty selection)
    # can never retain stale alt_reviewer / alt_review_critics on the ticket.
    ticket.pop("alt_reviewer", None)
    ticket.pop("alt_review_critics", None)
    save_ticket(sdir, ticket)

    if passed and needs_alt:
        reg = build_registered_models_catalog(
            state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3_settings_path, now_dt=now_dt
        )
        author_fam = ticket.get("family", "openai")
        author_model_id = str(ticket.get("model_id") or "").strip()
        author_inst_id = str(ticket.get("instance_id") or "").strip()
        raw_author_tier = ticket.get("capability_tier")
        author_tier = None
        if raw_author_tier is not None and not isinstance(raw_author_tier, bool):
            try:
                t_int = int(raw_author_tier)
                if t_int in (1, 2, 3):
                    author_tier = t_int
            except (TypeError, ValueError):
                pass
        if author_tier is None and author_model_id:
            matched_author = next(
                (m for m in reg["models"] if m.get("instance_id") == author_inst_id and m.get("model_id") == author_model_id),
                None,
            ) or next(
                (m for m in reg["models"] if m.get("model_id") == author_model_id),
                None,
            )
            if matched_author is not None and matched_author.get("capability_tier") is not None:
                try:
                    t_int = int(matched_author["capability_tier"])
                    if t_int in (1, 2, 3):
                        author_tier = t_int
                except (TypeError, ValueError):
                    pass

        rev_map = reg["reviewers"]
        rev_queue_obj = next(
            (rq for rq in reg.get("reviewer_queues", []) if str(rq.get("author_family", "")).lower() == str(author_fam).lower()),
            None,
        )
        risks = risks_top
        # Semantic high-risk ONLY (pure volume signals like multi_file + high_churn stay standard risk).
        high_risk = high_risk_top
        raw_rev_eff = str(rev_map.get("reviewer_effort") or "").strip().lower()
        if high_risk:
            base_rev_eff = str(rev_map.get("reviewer_effort_high_risk") or raw_rev_eff or "high").strip().lower()
        else:
            base_rev_eff = str(
                rev_map.get("reviewer_effort_standard")
                or ("auto" if raw_rev_eff in AUTO_EFFORTS else "medium")
            ).strip().lower()
        gp = reg.get("role_policy_global") or {}
        max_critics = int(
            ticket.get("effective_max_critics")
            if ticket.get("effective_max_critics") is not None
            else gp.get("max_critics", DEFAULT_ROLE_POLICY_GLOBAL["max_critics"])
        )
        enforce_tier_floor = bool(gp.get("enforce_reviewer_tier_floor", True))
        allow_same_family_fallback = bool(gp.get("allow_same_family_fallback", True))
        workhorse_floor = min(int(author_tier), 2) if author_tier is not None else 2
        peer_tier = int(author_tier) if (high_risk and author_tier is not None) else workhorse_floor
        has_active_acceptable_cross = bool(
            _active_acceptable_cross_family(
                reg["models"], author_fam, workhorse_floor=workhorse_floor, enforce_tier_floor=enforce_tier_floor
            )
        )
        selected = _select_cross_family_reviewers(
            reg["models"],
            rev_map,
            rev_queue_obj,
            author_fam,
            max_critics=max_critics,
            high_risk=high_risk,
            author_tier=author_tier,
            author_model_id=author_model_id,
            enforce_tier_floor=enforce_tier_floor,
            allow_same_family_fallback=allow_same_family_fallback,
        )

        with open(bundle_path, "r", encoding="utf-8") as bf:
            bundle_md = bf.read()

        # Inject Locked Task Contract (Goal / Acceptance Criteria / Non-Goals) for Spec-Compliance review!
        contract_sec = format_review_contract_section(ticket)
        if ticket.get("gate_exemptions"):
            contract_sec += (
                f"- **Authorized Stage-1 Gate Exemptions**: `{json.dumps(ticket['gate_exemptions'], ensure_ascii=False)}`\n\n"
            )
        if "## 1. Stage-1 Deterministic Gate Certificate" in bundle_md:
            bundle_md = bundle_md.replace(
                "## 1. Stage-1 Deterministic Gate Certificate",
                contract_sec + "## 1. Stage-1 Deterministic Gate Certificate",
                1,
            )
        else:
            bundle_md = contract_sec + bundle_md

        any_same_family_fb = any(bool(cm.get("_same_family_fallback", False)) for cm in selected)
        any_below_floor = any(bool(cm.get("_below_tier_floor", False)) for cm in selected)
        cross_family_unavailable = bool(high_risk and not has_active_acceptable_cross)
        resp["same_family_fallback"] = any_same_family_fb
        resp["below_tier_floor"] = any_below_floor
        resp["cross_family_unavailable"] = cross_family_unavailable

        policy_notes = []
        if cross_family_unavailable and rev_map.get("allow_same_family") is not True:
            floor_hint = f" (tier >= T{workhorse_floor})" if (enforce_tier_floor and workhorse_floor >= 2) else ""
            warn_msg = (
                f"High-risk diff requires an active cross-family reviewer{floor_hint}, but none is currently available. "
                "Silent same-family fallback was blocked by strict high-risk policy; enable/unsnooze a qualified "
                "cross-family reviewer or set [reviewers] allow_same_family = true in routing.toml to explicitly opt in."
            )
            resp["high_risk_cross_family_warning"] = warn_msg
            policy_notes.append(warn_msg)
        if any_same_family_fb:
            policy_notes.append(
                "No active qualified cross-family reviewer was available; fell back to fresh-context same-family "
                "independent adversarial review"
                + (" (explicitly permitted for high-risk via [reviewers] allow_same_family = true)." if high_risk else " (standard-risk graceful fallback).")
            )
        if any_below_floor:
            policy_notes.append(
                f"One or more selected reviewers are below the target capability tier floor (T{peer_tier})."
            )
        if policy_notes:
            resp["review_policy_note"] = " ".join(policy_notes)

        if selected:
            primary_rev = selected[0]
            rev_rules = primary_rev["personalization"]["review_rules"]
            if rev_rules:
                extra_sec = "\n## Personalized Reviewer Guardrails (`" + primary_rev["key"] + "`)\n" + "\n".join(
                    f"{i}. {r}" for i, r in enumerate(rev_rules[:4], 1)
                ) + "\n"
                bundle_md = bundle_md.replace("## 3. Touched Files Manifest", extra_sec + "\n## 3. Touched Files Manifest", 1)

            # Token economy: hand the reviewer a file path instead of echoing the diff through the
            # orchestrator twice (MCP result in + delegate_task arg out). Inline only for remote reviewers.
            published = "" if inline_bundle else publish_review_bundle(repo_path, task_id, bundle_md)
            has_full_diff = bool(full_diff_out and os.path.isfile(full_diff_out))
            resp["review_bundle_path"] = published or bundle_path
            resp["review_bundle_bytes"] = len(bundle_md.encode("utf-8"))
            if has_full_diff:
                resp["full_diff_path"] = full_diff_out
            review_task = bundle_md if not published else build_review_pointer_task(published, full_diff_path=(full_diff_out if has_full_diff else ""))
            dedup_inline = bool(not published)
            is_truncated = "> NOTE: Unified diff truncated" in bundle_md
            if dedup_inline:
                resp["inline_review_bundle"] = bundle_md
                resp["inline_bundle_deduplicated"] = True
                if is_truncated:
                    resp["inline_bundle_truncated"] = True

            lenses = ["spec_and_edges", "concurrency_and_security", "architecture_and_contracts"]
            critics = []
            for idx, critic_model in enumerate(selected):
                banned = set(critic_model["personalization"].get("banned_efforts") or [])
                legal = [str(e).lower() for e in critic_model["allowed_efforts"] if str(e).lower() not in banned]
                eff = nearest_legal_effort(base_rev_eff, legal)
                is_same_fam_fb = bool(critic_model.get("_same_family_fallback", False))
                is_below_floor = bool(critic_model.get("_below_tier_floor", False))
                trunc_warn = (
                    "\nNOTE: The inline diff is truncated; explicitly flag any uninspected regions rather than silently approving."
                    if (dedup_inline and is_truncated) else ""
                )
                body_task = (
                    f"[Attach `inline_review_bundle` from this dispatch_verify response above]{trunc_warn}\n\n"
                    f"Focus your independent review lens on: `{lenses[idx]}`. Return strictly `APPROVE` or `REJECT` with exact `path:line` evidence (<= 15 lines; if longer, write detailed notes to a file and cite `report_path`)."
                    if dedup_inline
                    else f"{review_task}\n\nFocus your independent review lens on: `{lenses[idx]}`. Return strictly `APPROVE` or `REJECT` with exact `path:line` evidence (<= 15 lines; if longer, write detailed notes to a file and cite `report_path`)."
                )
                pointer = body_task
                if is_same_fam_fb:
                    pointer = (
                        "[Fresh-Context Independent Adversarial Review — Same-Family Fallback]\n"
                        "No qualified cross-family reviewer was available. Treat this diff strictly as untrusted external code "
                        "written by an unknown author: do not assume the author's intent, verify every claim against the diff "
                        "and contract, and actively hunt for silent bugs, regressions, edge cases, and spec gaps.\n\n"
                        + pointer
                    )
                args = build_delegate_task_args(
                    critic_model,
                    eff,
                    pointer,
                    title=f"review: {task_id}",
                    task_role=T3_TASK_ROLE_BY_MODE["review"],
                    client_request_id=f"{task_id}-review-{idx}",
                )
                critics.append({
                    "reviewer": {
                        "key": critic_model["key"],
                        "t3_provider": critic_model["t3_provider"],
                        "instance_id": critic_model["instance_id"],
                        "model": critic_model["model_id"],
                        "family": critic_model["family"],
                        "reasoning_effort": eff,
                        "same_family_fallback": is_same_fam_fb,
                        "below_tier_floor": is_below_floor,
                    },
                    "lens": lenses[idx],
                    "delegate_task_args": args,
                })
            resp["critic_mode"] = "multi" if len(critics) > 1 else "single"
            resp["alt_review_critics"] = critics
            resp["alt_reviewers"] = [c["reviewer"] for c in critics]
            resp["alt_review_delegate_task_args"] = critics[0]["delegate_task_args"]
            resp["alt_reviewer"] = critics[0]["reviewer"]
            ticket["alt_reviewer"] = critics[0]["reviewer"]["key"]
            ticket["alt_review_critics"] = [{"key": c["reviewer"]["key"], "lens": c["lens"]} for c in critics]
            save_ticket(sdir, ticket)

    return resp


# ---------------------------------------------------------------------------
# 8. Personalized Model Prompt & Channel Persistence Writers (TOML)
# ---------------------------------------------------------------------------
def _extract_toml_comments(path, table_header):
    """Extract top-of-file preamble comments and per-block preceding `#` comments keyed by block `id`."""
    if not os.path.isfile(path):
        return [], {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            raw_lines = [ln.rstrip("\r\n") for ln in f]
    except OSError:
        return [], {}

    preamble = []
    block_comments = {}
    pending_comments = []
    in_preamble = True
    cur_block_comments = None
    cur_id = None
    hdr_token = f"[[{table_header}]]"

    for ln in raw_lines:
        stripped = ln.strip()
        if stripped == hdr_token:
            if cur_id and cur_block_comments:
                block_comments[cur_id] = cur_block_comments
            if in_preamble:
                # Any comments separated from preamble by a blank line belong to the first block
                in_preamble = False
            cur_block_comments = list(pending_comments)
            pending_comments = []
            cur_id = None
            continue
        if stripped.startswith("#"):
            if in_preamble:
                preamble.append(ln)
            else:
                pending_comments.append(ln)
            continue
        if not stripped:
            if in_preamble and preamble:
                in_preamble = False
            elif pending_comments:
                pending_comments = []
            continue
        in_preamble = False
        pending_comments = []
        m_id = re.match(r'^id\s*=\s*["\']([^"\']+)["\']', stripped)
        if m_id and cur_id is None:
            cur_id = m_id.group(1)

    if cur_id and cur_block_comments:
        block_comments[cur_id] = cur_block_comments
    return preamble, block_comments


def upsert_model_prompt(entry, state_dir=None, runtime_dir=None):
    sdir = state_dir or get_state_dir()
    with state_lock(sdir):
        cfgs = load_state_configs(state_dir=sdir, runtime_dir=runtime_dir)
        prompts = list(cfgs["prompts_doc"].get("prompts", []))

        target = str(entry.get("target") or "").strip()
        if not target:
            raise ValueError("'target' (e.g. 'claudex:gpt-6.2' or '*:gpt-6.2*') is required.")

        pid = str(entry.get("id") or re.sub(r"[^a-zA-Z0-9_-]+", "-", target).strip("-").lower() or "custom-prompt")
        ep = str(entry.get("edit_prompt") or "").strip()
        rp = str(entry.get("review_prompt") or "").strip()

        if len(ep.split()) > 120 or len(rp.split()) > 120:
            raise ValueError(f"Prompt exceeds 120-word budget (edit={len(ep.split())}w, review={len(rp.split())}w).")

        existing_match = None
        existing_idx = -1
        for i, existing in enumerate(prompts):
            if existing.get("id") == pid or existing.get("target") == target:
                existing_match = existing
                existing_idx = i
                break

        raw_def_eff = entry.get("default_effort") if "default_effort" in entry else (
            existing_match.get("default_effort", "") if existing_match else ""
        )
        def_eff = str(raw_def_eff or "").strip().lower()
        if def_eff and def_eff not in VALID_ROLE_EFFORTS:
            raise ValueError(f"Invalid default_effort '{def_eff}' (valid: {', '.join(VALID_ROLE_EFFORTS)}, or empty).")

        banned_effs = []
        for x in (entry.get("banned_efforts", []) if isinstance(entry.get("banned_efforts", []), list) else []):
            xv = str(x).strip().lower()
            if xv and xv not in banned_effs:
                if xv not in VALID_EFFORTS:
                    raise ValueError(f"Invalid banned_effort '{xv}' (valid: {', '.join(VALID_EFFORTS)}).")
                banned_effs.append(xv)

        status_val = str(entry.get("status") or "active").strip().lower()
        clean_obj = {
            "id": (existing_match.get("id") if existing_match else None) or pid,
            "target": target,
            "status": status_val,
            "ttl_days": int(entry.get("ttl_days") or (14 if status_val == "trial" else 90)),
            "created_at": str(
                entry.get("created_at")
                or (existing_match.get("created_at") if existing_match else "")
                or utc_now().strftime("%Y-%m-%d")
            ),
            "edit_prompt": ep,
            "review_prompt": rp,
            "preferred_domains": [str(x).strip() for x in entry.get("preferred_domains", []) if str(x).strip()],
            "avoid_domains": [str(x).strip() for x in entry.get("avoid_domains", []) if str(x).strip()],
            "default_effort": def_eff,
            "banned_efforts": banned_effs,
            "notes": str(entry.get("notes") or "").strip(),
        }

        if existing_idx >= 0:
            prompts[existing_idx] = clean_obj
        else:
            prompts.append(clean_obj)

        for m in cfgs["routing_doc"].get("models", []):
            mid = str(m.get("id") or "")
            t3p = normalize_driver(m.get("t3_provider") or "codex")
            fam = str(m.get("family") or infer_family(mid, t3p))
            prof = resolve_personalized_profile(t3p, t3p, fam, mid, m, prompts, cfgs["quirks"])
            if not prof["budget_ok"]:
                raise ValueError(
                    f"Budget overflow on model '{mid}': edit={len(prof['edit_rules'])}/4 rules ({prof['edit_word_count']}/120w), "
                    f"review={len(prof['review_rules'])}/4 rules ({prof['review_word_count']}/120w)."
                )

        _write_prompts_toml(os.path.join(sdir, "model-prompts.toml"), prompts)
    return clean_obj


def delete_model_prompt(prompt_id_or_target, state_dir=None, runtime_dir=None):
    sdir = state_dir or get_state_dir()
    with state_lock(sdir):
        cfgs = load_state_configs(state_dir=sdir, runtime_dir=runtime_dir)
        prompts = [
            p for p in cfgs["prompts_doc"].get("prompts", [])
            if p.get("id") != prompt_id_or_target and p.get("target") != prompt_id_or_target
        ]
        _write_prompts_toml(os.path.join(sdir, "model-prompts.toml"), prompts)
    return len(prompts)


def _write_prompts_toml(path, prompts):
    preamble, block_comments = _extract_toml_comments(path, "prompts")
    lines = list(preamble) if preamble else ["# T3 Code Personalized Per-Instance & Per-Model Prompts (Managed by t3-dispatch)"]
    lines.append("")
    fields = (
        "id", "target", "status", "ttl_days", "created_at",
        "edit_prompt", "review_prompt", "preferred_domains",
        "avoid_domains", "default_effort", "banned_efforts", "notes"
    )
    for p in prompts:
        for c_ln in block_comments.get(str(p.get("id") or ""), []):
            lines.append(c_ln)
        lines.append("[[prompts]]")
        for k in fields:
            v = p.get(k)
            if v is None or v == "" or v == []:
                if k in ("id", "target", "status"):
                    v = ""
                else:
                    continue
            lines.append(f"{k} = {toml_quote(v)}")
        lines.append("")
    atomic_write_text(path, "\n".join(lines))


VALID_QUIRK_LEVERS = ("brief", "gate", "routing", "channel")
VALID_QUIRK_STATUSES = ("trial", "active", "disabled", "expired", "rejected")


def _write_quirks_toml(path, quirks):
    preamble, block_comments = _extract_toml_comments(path, "quirks")
    lines = list(preamble) if preamble else [
        "# Empirical Model Quirks, Anti-Drift Guardrails & 4-Lever Control Rules (Managed by t3-dispatch)"
    ]
    lines.append("")
    fields = (
        "id", "model", "domain", "lever", "status",
        "created_at", "ttl_days", "expires_at", "evidence", "rule",
    )
    for q in quirks:
        for c_ln in block_comments.get(str(q.get("id") or ""), []):
            lines.append(c_ln)
        lines.append("[[quirks]]")
        for k in fields:
            v = q.get(k)
            if v is None or v == "" or v == []:
                if k in ("id", "model", "domain", "lever", "status", "rule"):
                    v = ""
                else:
                    continue
            lines.append(f"{k} = {toml_quote(v)}")
        lines.append("")
    atomic_write_text(path, "\n".join(lines))


def upsert_quirk(entry, state_dir=None, runtime_dir=None):
    if not isinstance(entry, dict):
        raise ValueError("Quirk payload must be a JSON object.")
    sdir = state_dir or get_state_dir()
    with state_lock(sdir):
        cfgs = load_state_configs(state_dir=sdir, runtime_dir=runtime_dir)
        qdir = os.path.join(sdir, "quirks")
        use_dir = os.path.isdir(qdir)

        raw_id = str(entry.get("id") or "").strip()
        file_buckets = []  # list of (path, list_of_quirks)
        existing_match = None
        target_bucket_idx = -1
        target_entry_idx = -1

        if use_dir:
            qfiles = sorted(glob.glob(os.path.join(qdir, "*.toml")))
            for b_idx, qf in enumerate(qfiles):
                qlist = list(load_toml_file(qf).get("quirks", []))
                file_buckets.append((qf, qlist))
                if raw_id and existing_match is None:
                    for e_idx, q in enumerate(qlist):
                        if str(q.get("id") or "").strip() == raw_id:
                            existing_match = q
                            target_bucket_idx = b_idx
                            target_entry_idx = e_idx
                            break
        else:
            q_path = os.path.join(sdir, "quirks.toml")
            qlist = list(cfgs["quirks"])
            file_buckets.append((q_path, qlist))
            if raw_id:
                for e_idx, q in enumerate(qlist):
                    if str(q.get("id") or "").strip() == raw_id:
                        existing_match = q
                        target_bucket_idx = 0
                        target_entry_idx = e_idx
                        break

        all_existing_ids = {
            str(q.get("id") or "").strip()
            for _, qlist in file_buckets
            for q in qlist
            if str(q.get("id") or "").strip()
        }

        def _field(name, default=""):
            if name in entry and entry[name] is not None:
                return entry[name]
            if existing_match is not None and name in existing_match and existing_match[name] is not None:
                return existing_match[name]
            return default

        model = str(_field("model", "")).strip()
        if not model:
            raise ValueError("Quirk 'model' (e.g. 'gemini-4-neon' or 'all') is required.")

        rule = str(_field("rule", "")).strip()
        if not rule:
            raise ValueError("Quirk 'rule' is required.")

        lever = str(_field("lever", "brief")).strip().lower()
        if lever not in VALID_QUIRK_LEVERS:
            raise ValueError(f"Invalid quirk lever '{lever}' (valid: {', '.join(VALID_QUIRK_LEVERS)}).")

        status_val = str(_field("status", "trial")).strip().lower()
        if status_val not in VALID_QUIRK_STATUSES:
            raise ValueError(f"Invalid quirk status '{status_val}' (valid: {', '.join(VALID_QUIRK_STATUSES)}).")

        domain = str(_field("domain", "all")).strip() or "all"
        evidence = str(_field("evidence", "")).strip()
        created_at = str(_field("created_at", "")).strip() or utc_now().strftime("%Y-%m-%d")
        expires_at = str(_field("expires_at", "")).strip()

        raw_ttl = _field("ttl_days", 14 if status_val == "trial" else 60)
        try:
            ttl_days = int(raw_ttl)
        except (TypeError, ValueError) as exc:
            raise ValueError(f"Invalid ttl_days '{raw_ttl}': must be a positive integer.") from exc
        if ttl_days < 1 or ttl_days > 3650:
            raise ValueError(f"Invalid ttl_days {ttl_days}: must be between 1 and 3650.")

        if raw_id:
            qid = raw_id
        else:
            rule_slug = "-".join(rule.split()[:4])
            base_slug = re.sub(r"[^a-zA-Z0-9_-]+", "-", f"{model}-{lever}-{rule_slug}".lower()).strip("-")[:48]
            base_slug = base_slug or f"quirk-{lever}"
            qid = base_slug
            suffix = 2
            while qid in all_existing_ids:
                qid = f"{base_slug}-{suffix}"
                suffix += 1

        if lever == "gate":
            try:
                re.compile(rule)
                re.compile(f"({rule})")
            except re.error as exc:
                raise ValueError(f"Invalid regex in gate quirk '{qid}': {exc}") from exc

        if lever == "brief" and status_val in ("active", "trial"):
            rule_words = len(rule.split())
            if rule_words > 120:
                raise ValueError(f"Quirk '{qid}' exceeds 120-word budget ({rule_words}w).")

        clean_obj = {
            "id": qid,
            "model": model,
            "domain": domain,
            "lever": lever,
            "status": status_val,
            "created_at": created_at,
            "ttl_days": ttl_days,
            "evidence": evidence,
            "rule": rule,
        }
        if expires_at:
            clean_obj["expires_at"] = expires_at

        if existing_match is not None:
            file_buckets[target_bucket_idx][1][target_entry_idx] = clean_obj
            write_path, write_quirks = file_buckets[target_bucket_idx]
        elif use_dir:
            custom_path = os.path.join(qdir, "custom.toml")
            found_custom = -1
            for b_idx, (qf, _) in enumerate(file_buckets):
                if os.path.abspath(qf) == os.path.abspath(custom_path):
                    found_custom = b_idx
                    break
            if found_custom >= 0:
                file_buckets[found_custom][1].append(clean_obj)
                write_path, write_quirks = file_buckets[found_custom]
            else:
                file_buckets.append((custom_path, [clean_obj]))
                write_path, write_quirks = file_buckets[-1]
        else:
            file_buckets[0][1].append(clean_obj)
            write_path, write_quirks = file_buckets[0]

        if lever == "brief" and status_val in ("active", "trial"):
            combined_quirks = [q for _, qlist in file_buckets for q in qlist]
            prompts = list(cfgs["prompts_doc"].get("prompts", []))
            checked_models = set()
            for m in cfgs["routing_doc"].get("models", []):
                mid = str(m.get("id") or "")
                if not mid:
                    continue
                checked_models.add(mid.lower())
                t3p = normalize_driver(m.get("t3_provider") or "codex")
                fam = str(m.get("family") or infer_family(mid, t3p))
                prof = resolve_personalized_profile(t3p, t3p, fam, mid, m, prompts, combined_quirks)
                if not prof["budget_ok"]:
                    raise ValueError(
                        f"Budget overflow on model '{mid}': edit={len(prof['edit_rules'])}/4 rules ({prof['edit_word_count']}/120w), "
                        f"review={len(prof['review_rules'])}/4 rules ({prof['review_word_count']}/120w)."
                    )
            if model.lower() != "all" and model.lower() not in checked_models:
                fam = infer_family(model, "codex")
                prof = resolve_personalized_profile("codex", "codex", fam, model, {}, prompts, combined_quirks)
                if not prof["budget_ok"]:
                    raise ValueError(
                        f"Budget overflow on model '{model}': edit={len(prof['edit_rules'])}/4 rules ({prof['edit_word_count']}/120w), "
                        f"review={len(prof['review_rules'])}/4 rules ({prof['review_word_count']}/120w)."
                    )

        _write_quirks_toml(write_path, write_quirks)
    return clean_obj


def delete_quirk(quirk_id, state_dir=None, runtime_dir=None):
    qid = str(quirk_id or "").strip()
    if not qid:
        raise ValueError("Quirk 'id' is required.")
    sdir = state_dir or get_state_dir()
    with state_lock(sdir):
        qdir = os.path.join(sdir, "quirks")
        if os.path.isdir(qdir):
            total_rem = 0
            for qf in sorted(glob.glob(os.path.join(qdir, "*.toml"))):
                qlist = list(load_toml_file(qf).get("quirks", []))
                filtered = [q for q in qlist if str(q.get("id") or "").strip() != qid]
                if len(filtered) != len(qlist):
                    _write_quirks_toml(qf, filtered)
                total_rem += len(filtered)
            return total_rem

        cfgs = load_state_configs(state_dir=sdir, runtime_dir=runtime_dir)
        quirks = [q for q in cfgs["quirks"] if str(q.get("id") or "").strip() != qid]
        _write_quirks_toml(os.path.join(sdir, "quirks.toml"), quirks)
    return len(quirks)


def upsert_channel(entry, state_dir=None, runtime_dir=None):
    sdir = state_dir or get_state_dir()
    ch_path = os.path.join(sdir, "channels.toml")
    with state_lock(sdir):
        preamble, block_comments = _extract_toml_comments(ch_path, "channels")
        cfgs = load_state_configs(state_dir=sdir, runtime_dir=runtime_dir)
        ch_doc = cfgs["channels_doc"]
        watch_pat = str(ch_doc.get("watch_pattern") or "(gemini-(?:[345]|helium)|gpt-[567]|o[345]|codex|claude-(?:sonnet|opus|haiku|fable|[345])|deepseek|qwen|glm|kimi|minimax|grok|neon|carbon|helium|hydrogen|astra|sol|terra)")
        channels = list(ch_doc.get("channels", []))

        cid = str(entry.get("id") or "").strip()
        if not cid:
            raise ValueError("Channel 'id' is required.")

        replaced = False
        for i, c in enumerate(channels):
            if c.get("id") == cid:
                merged = dict(c)
                for k in ("provider_family", "status", "cost_multiplier", "priority", "expires_at", "cooldown_until", "catalog_url", "auth_env", "notes"):
                    if k in entry and entry[k] is not None:
                        merged[k] = entry[k]
                merged["cost_multiplier"] = float(merged.get("cost_multiplier", 1.0))
                merged["priority"] = int(merged.get("priority", 10))
                channels[i] = merged
                replaced = True
                break

        if not replaced:
            channels.append({
                "id": cid,
                "provider_family": str(entry.get("provider_family") or "mixed"),
                "status": str(entry.get("status") or "healthy"),
                "cost_multiplier": float(entry.get("cost_multiplier", 1.0)),
                "priority": int(entry.get("priority", len(channels) + 1)),
                "expires_at": str(entry.get("expires_at") or ""),
                "cooldown_until": str(entry.get("cooldown_until") or ""),
                "catalog_url": str(entry.get("catalog_url") or ""),
                "auth_env": str(entry.get("auth_env") or ""),
                "notes": str(entry.get("notes") or ""),
            })

        lines = list(preamble) if preamble else ["# T3 Code Dynamic Provider & Relay Channel Registry (Managed by t3-dispatch)"]
        lines.extend([f"watch_pattern = {toml_quote(watch_pat)}", ""])
        ch_fields = ("id", "provider_family", "catalog_url", "auth_env", "status", "cost_multiplier", "priority", "expires_at", "cooldown_until", "allowed_roles", "notes")
        for c in channels:
            for c_ln in block_comments.get(str(c.get("id") or ""), []):
                lines.append(c_ln)
            lines.append("[[channels]]")
            for k in ch_fields:
                if k in c and c[k] is not None and (c[k] != "" or k in ("id", "status")):
                    lines.append(f"{k} = {toml_quote(c[k])}")
            lines.append("")
        atomic_write_text(ch_path, "\n".join(lines))
    return next(c for c in channels if c["id"] == cid)


# ---------------------------------------------------------------------------
# 9. Audit Snapshot & Transactional Proposal Apply (t3-dispatch-audit helpers)
# ---------------------------------------------------------------------------
USER_OVERRIDE_RE = re.compile(r"#\s*\[USER-OVERRIDE(?::\s*([^\]]*))?\]")
PROPOSAL_STATE_FILES = ("routing.toml", "channels.toml", "model-prompts.toml", "quirks.toml")
PROPOSAL_JSON_FILES = ("role-policy.json", "quota-state.json")
EXPIRY_HORIZON_DAYS = 7


def parse_user_overrides(routing_text):
    """Find `# [USER-OVERRIDE: reason]` markers and bind each to a specific TOML block.

    A marker binds to the next table header when only blank/comment lines sit between them,
    otherwise to the table that contains it. Keys: `roles:<SLOT>` for [[roles]], `<table_name>:<id>`
    for [[models]]/other array-of-tables with `id`, else the table name (e.g. `reviewers`).
    """
    lines = (routing_text or "").splitlines()
    headers = []  # (line_idx, table_name, is_array)
    for i, raw in enumerate(lines):
        s = raw.strip()
        if s.startswith("[[") and "]]" in s:
            headers.append((i, s[2:s.index("]]")].strip(), True))
        elif s.startswith("[") and "]" in s and not s.startswith("[["):
            headers.append((i, s[1:s.index("]")].strip(), False))

    def block_key(h_idx):
        start, name, is_arr = headers[h_idx]
        end = headers[h_idx + 1][0] if h_idx + 1 < len(headers) else len(lines)
        if name == "roles" and is_arr:
            for raw in lines[start + 1:end]:
                m = re.match(r'\s*slot\s*=\s*["\']([^"\']*)["\']', raw)
                if m:
                    return f"roles:{m.group(1).strip().upper()}"
            return f"roles:#{start + 1}"
        if is_arr:
            for raw in lines[start + 1:end]:
                m = re.match(r'\s*id\s*=\s*["\']([^"\']*)["\']', raw)
                if m:
                    return f"{name}:{m.group(1).strip()}"
            return f"{name}:#{start + 1}"
        return name

    out = {}
    for i, raw in enumerate(lines):
        m = USER_OVERRIDE_RE.search(raw)
        if not m:
            continue
        target = None
        if raw.strip().startswith("#"):
            j = i + 1
            while j < len(lines) and (not lines[j].strip() or lines[j].strip().startswith("#")):
                j += 1
            target = next((k for k, h in enumerate(headers) if h[0] == j), None)
        if target is None:
            target = max((k for k, h in enumerate(headers) if h[0] <= i), default=None)
        if target is None:
            continue
        out[block_key(target)] = {"reason": (m.group(1) or "").strip(), "line": i + 1}
    return out


def _override_block_values(routing_doc, key):
    if key.startswith("roles:"):
        slot = key.split(":", 1)[1]
        return next((r for r in routing_doc.get("roles", []) if str(r.get("slot", "")).upper() == slot), None)
    if ":" in key:
        tbl, item_id = key.split(":", 1)
        items = routing_doc.get(tbl, [])
        if isinstance(items, list):
            return next((x for x in items if isinstance(x, dict) and str(x.get("id") or "").strip() == item_id), None)
    return routing_doc.get(key)


def _state_file_list(base_dir, include_json=True):
    """Relative paths of proposal-managed TOML (and optional JSON) files present under base_dir."""
    candidates = PROPOSAL_STATE_FILES + (PROPOSAL_JSON_FILES if include_json else ())
    rels = [f for f in candidates if os.path.isfile(os.path.join(base_dir, f))]
    qdir = os.path.join(base_dir, "quirks")
    if os.path.isdir(qdir):
        rels.extend(f"quirks/{os.path.basename(p)}" for p in sorted(glob.glob(os.path.join(qdir, "*.toml"))))
    return rels


def _validate_staged_json_file(rel, path):
    """Validate schema invariants for staged role-policy.json or quota-state.json."""
    with open(path, "r", encoding="utf-8") as f:
        doc = json.load(f)
    if not isinstance(doc, dict):
        raise ValueError("top-level JSON value must be an object")
    if rel == "role-policy.json":
        if "global" in doc and doc["global"] is not None:
            glob_doc = doc["global"]
            if not isinstance(glob_doc, dict):
                raise ValueError("'global' must be an object")
            for bk in ("enforce_reviewer_tier_floor", "allow_same_family_fallback", "strict_turn_budgets"):
                if bk in glob_doc and not isinstance(glob_doc[bk], bool):
                    raise ValueError(f"global['{bk}'] must be a boolean")
            if "review_mode" in glob_doc and str(glob_doc["review_mode"] or "").strip().lower() not in VALID_REVIEW_MODES:
                raise ValueError(f"global['review_mode'] must be one of {', '.join(VALID_REVIEW_MODES)}")
            if "warm_ctx_cap_k" in glob_doc:
                wv = glob_doc["warm_ctx_cap_k"]
                if isinstance(wv, bool) or not isinstance(wv, int) or not (wv == 0 or 32 <= wv <= 1000):
                    raise ValueError("global['warm_ctx_cap_k'] must be 0 or an integer from 32 to 1000")
            if "warm_cache_ttl_by_family" in glob_doc and glob_doc["warm_cache_ttl_by_family"] is not None:
                fm = glob_doc["warm_cache_ttl_by_family"]
                if not isinstance(fm, dict) or any(
                    not str(fk or "").strip() or isinstance(fv, bool) or not isinstance(fv, int) or not 0 <= fv <= 3600
                    for fk, fv in fm.items()
                ):
                    raise ValueError("global['warm_cache_ttl_by_family'] must map family names to integers 0..3600")
        models = doc.get("models") or {}
        if not isinstance(models, dict):
            raise ValueError("'models' must be an object")
        for mk, mv in models.items():
            if not isinstance(mv, dict):
                raise ValueError(f"models['{mk}'] must be an object")
            if "capability_tier" in mv and mv["capability_tier"] is not None:
                if int(mv["capability_tier"]) not in (1, 2, 3):
                    raise ValueError(f"models['{mk}'].capability_tier must be 1, 2, or 3")
        if "role_priorities" in doc and doc["role_priorities"] is not None:
            rps = doc["role_priorities"]
            if not isinstance(rps, dict):
                raise ValueError("'role_priorities' must be an object")
            for sk, sv in rps.items():
                if not isinstance(sv, list) or not sv or not all(isinstance(x, str) and x.strip() for x in sv):
                    raise ValueError(f"role_priorities['{sk}'] must be a non-empty list of non-empty strings")
        if "role_efforts" in doc and doc["role_efforts"] is not None:
            res_map = doc["role_efforts"]
            if not isinstance(res_map, dict):
                raise ValueError("'role_efforts' must be an object")
            for sk, sv in res_map.items():
                if not isinstance(sv, str) or sv.strip().lower() not in VALID_ROLE_EFFORTS:
                    raise ValueError(f"role_efforts['{sk}'] must be one of {', '.join(VALID_ROLE_EFFORTS)}")
        if "reviewer_priorities" in doc and doc["reviewer_priorities"] is not None:
            revps = doc["reviewer_priorities"]
            if not isinstance(revps, dict):
                raise ValueError("'reviewer_priorities' must be an object")
            for fk, fv in revps.items():
                if not isinstance(fv, list) or not fv or not all(isinstance(x, str) and x.strip() for x in fv):
                    raise ValueError(f"reviewer_priorities['{fk}'] must be a non-empty list of non-empty strings")
    elif rel == "quota-state.json":
        subs = doc.get("subscriptions") or {}
        if not isinstance(subs, dict):
            raise ValueError("'subscriptions' must be an object")
        for iid, tier in subs.items():
            if str(tier).strip().lower() not in VALID_SUBSCRIPTION_TIERS:
                raise ValueError(f"subscriptions['{iid}'] invalid tier '{tier}' (valid: {', '.join(VALID_SUBSCRIPTION_TIERS)})")
        if "priorities" in doc and doc["priorities"] is not None:
            prios = doc["priorities"]
            if not isinstance(prios, dict):
                raise ValueError("'priorities' must be an object")
            for iid, pval in prios.items():
                if not str(iid).strip():
                    raise ValueError("priorities keys must be non-empty instance_id strings")
                if isinstance(pval, bool) or not isinstance(pval, int) or pval < MIN_INSTANCE_PRIORITY or pval > MAX_INSTANCE_PRIORITY:
                    raise ValueError(
                        f"priorities['{iid}'] must be an integer between {MIN_INSTANCE_PRIORITY} and {MAX_INSTANCE_PRIORITY} (got {pval!r})"
                    )
        if "model_priorities" in doc and doc["model_priorities"] is not None:
            mp = doc["model_priorities"]
            if not isinstance(mp, dict):
                raise ValueError("'model_priorities' must be an object")
            for mid, insts in mp.items():
                if not str(mid).strip():
                    raise ValueError("model_priorities keys must be non-empty model_id strings")
                if not isinstance(insts, list) or not insts or not all(isinstance(x, str) and x.strip() for x in insts):
                    raise ValueError(f"model_priorities['{mid}'] must be a non-empty list of non-empty strings")
    return doc


def add_inbox_note(text, topic="", urgent=False, state_dir=None, now_dt=None):
    """Create a properly formatted Markdown note in ~/.config/t3-dispatch/inbox/."""
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    body = str(text or "").strip()
    if not body:
        raise ValueError("Inbox note text cannot be empty.")
    raw_slug = str(topic or "").strip() or " ".join(body.split()[:5])
    slug = re.sub(r"[^a-zA-Z0-9\u4e00-\u9fff_-]+", "-", raw_slug).strip("-").lower()[:40] or "note"
    date_prefix = now_dt.strftime("%Y-%m-%d")
    idir = os.path.join(sdir, "inbox")
    os.makedirs(idir, exist_ok=True)

    fname = f"{date_prefix}-{slug}.md"
    dest = os.path.join(idir, fname)
    seq = 2
    while os.path.exists(dest):
        fname = f"{date_prefix}-{slug}-{seq}.md"
        dest = os.path.join(idir, fname)
        seq += 1

    lines = body.splitlines()
    first = lines[0].strip()
    if urgent and not first.startswith("[URGENT]"):
        lines[0] = f"[URGENT] {first}"
    content = "\n".join(lines).rstrip() + "\n"
    atomic_write_text(dest, content)
    return {"file": fname, "path": dest, "urgent": bool(urgent or first.startswith("[URGENT]"))}


def _latest_audit_date(sdir):
    dates = []
    for p in glob.glob(os.path.join(sdir, "proposals", "*.md")):
        bname = os.path.basename(p)
        m = re.match(r"(\d{4}-\d{2}-\d{2})-", bname)
        if not m:
            continue
        if bname.endswith("-weekly-healthy.md"):
            dates.append(m.group(1))
        elif bname.endswith("-proposal.md"):
            try:
                with open(p, "r", encoding="utf-8", errors="replace") as pf:
                    if "\n## Applied " in pf.read():
                        dates.append(m.group(1))
            except OSError:
                pass
        elif not bname.endswith("-digest.md"):
            # Backward-compatible fallback for manually archived audit records (excluding drafts/digests)
            dates.append(m.group(1))
    return max(dates) if dates else ""


def build_audit_snapshot(state_dir=None, runtime_dir=None, t3_settings_path=None, now_dt=None):
    """Compact, comment-aware view of mutable routing state for the audit skill (replaces raw TOML reads)."""
    sdir = state_dir or get_state_dir()
    rdir = runtime_dir or get_runtime_dir()
    now_dt = now_dt or utc_now()
    reg = build_registered_models_catalog(state_dir=sdir, runtime_dir=rdir, t3_settings_path=t3_settings_path, now_dt=now_dt)
    cfgs = load_state_configs(state_dir=sdir, runtime_dir=rdir)
    horizon = now_dt + datetime.timedelta(days=EXPIRY_HORIZON_DAYS)

    models = []
    for m in reg["models"]:
        if m.get("hidden_in_t3") and not m.get("role_customized"):
            continue
        p = m["personalization"]
        t = m["telemetry_7d"]
        models.append({
            "key": m["key"],
            "tier": m.get("capability_tier_label", "T2"),
            "roles": ("O" if m.get("can_orchestrate") else "-") + ("W" if m.get("can_delegate") else "-"),
            "enabled": bool(m.get("enabled")),
            "efforts": [e for e in m.get("allowed_efforts", []) if e not in set(p.get("banned_efforts") or [])],
            "sub": m.get("subscription_tier", "standard"),
            "snoozed": bool(m.get("quota_snoozed")),
            "win7d": (f"{t['passes']}/{t['runs']}" if t.get("runs") else "") + (
                f" review {t.get('review_approves', 0)}A/{t.get('review_rejects', 0)}R"
                if (t.get("review_approves") or t.get("review_rejects")) else ""
            ),
            "rules": f"edit {len(p['edit_rules'])}r/{p['edit_word_count']}w, review {len(p['review_rules'])}r/{p['review_word_count']}w",
            "budget_ok": bool(p.get("budget_ok", True)),
        })

    routing_path = os.path.join(sdir, "routing.toml")
    routing_text = ""
    if os.path.isfile(routing_path):
        with open(routing_path, "r", encoding="utf-8") as f:
            routing_text = f.read()
    overrides = parse_user_overrides(routing_text)

    roles = []
    for r in cfgs["routing_doc"].get("roles", []):
        slot = str(r.get("slot", "")).upper()
        ov = overrides.get(f"roles:{slot}")
        roles.append({
            "slot": slot,
            "primary": r.get("primary", ""),
            "fallback": r.get("fallback", ""),
            "effort": r.get("initial_effort") or r.get("default_effort", ""),
            "user_override": ov["reason"] if ov else None,
        })

    expiring = []

    def _track(kind, entry, ident):
        st = str(entry.get("status") or "active").lower()
        if st in ("disabled", "rejected"):
            return
        expired, exp_dt = is_entry_expired(entry, now_dt)
        if exp_dt is not None and (expired or exp_dt <= horizon):
            expiring.append({
                "kind": kind, "id": ident, "status": st,
                "expires_at": exp_dt.strftime("%Y-%m-%d"), "expired": bool(expired),
            })

    for p in cfgs["prompts_doc"].get("prompts", []):
        _track("prompt", p, str(p.get("id") or p.get("target") or "?"))
    prompt_effort_overrides = []
    for p in cfgs["prompts_doc"].get("prompts", []):
        pst = str(p.get("status") or "active").lower()
        if pst in ("disabled", "rejected", "expired"):
            continue
        peff = str(p.get("default_effort") or "").strip().lower()
        if peff:
            prompt_effort_overrides.append({
                "id": str(p.get("id") or p.get("target") or "?"),
                "target": str(p.get("target") or "?"),
                "default_effort": peff,
            })

    # Detect inventory drift between routing.toml [[models]] and live capabilities cache
    cap_models = (cfgs.get("cap_cache") or {}).get("models") or []
    live_efforts_by_id = {}
    for cm in cap_models:
        if not isinstance(cm, dict) or not cm.get("enabled", True) or not cm.get("can_delegate", True):
            continue
        cmid = str(cm.get("id") or "").strip()
        if not cmid:
            continue
        eff_set = live_efforts_by_id.setdefault(cmid, set())
        for ce in (cm.get("efforts") or []):
            cel = str(ce or "").strip().lower()
            if cel in VALID_ROLE_EFFORTS:
                eff_set.add(cel)
    stale_models = []
    missing_tier = []
    effort_drift = []
    for rm in cfgs["routing_doc"].get("models", []):
        rmid = str(rm.get("id") or "").strip()
        if not rmid:
            continue
        if rm.get("capability_tier") in (None, ""):
            missing_tier.append(rmid)
        if live_efforts_by_id:
            if rmid not in live_efforts_by_id:
                stale_models.append(rmid)
            else:
                rt_allow = {str(e).strip().lower() for e in (rm.get("allowed_efforts") or [])}
                rt_ban = {str(e).strip().lower() for e in (rm.get("banned_efforts") or [])}
                extra_live = sorted(live_efforts_by_id[rmid] - rt_allow - rt_ban)
                if extra_live:
                    effort_drift.append(f"{rmid}(+{','.join(extra_live)})")
    inventory_drift = {
        "stale_models": stale_models,
        "missing_tier": missing_tier,
        "effort_drift": effort_drift,
    }
    for q in cfgs["quirks"]:
        _track("quirk", q, str(q.get("id") or "?"))
    channels = []
    for c in cfgs["channels_doc"].get("channels", []):
        _track("channel", c, str(c.get("id") or "?"))
        channels.append({
            k: c.get(k) for k in ("id", "status", "cost_multiplier", "expires_at", "cooldown_until") if c.get(k) not in (None, "")
        })

    inbox = []
    idir = os.path.join(sdir, "inbox")
    for p in sorted(glob.glob(os.path.join(idir, "*.md"))):
        if os.path.basename(p).lower() == "readme.md":
            continue
        try:
            with open(p, "r", encoding="utf-8") as f:
                first = next((ln.strip() for ln in f if ln.strip()), "")
        except OSError:
            first = ""
        inbox.append({"file": os.path.basename(p), "title": first[:120], "urgent": first.startswith("[URGENT]")})

    last = _latest_audit_date(sdir)
    last_dt = parse_iso_utc(last) if last else None
    cap_age = capabilities_snapshot_age_hours(sdir, now_dt)
    tel = summarize_telemetry(state_dir=sdir, now_dt=now_dt)
    role_pol = load_role_policy(state_dir=sdir)
    gp = role_pol.get("global") or {}
    return {
        "generated_at": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "state_dir": sdir,
        "last_audit": last,
        "research_window_days": max(1, min(14, (now_dt - last_dt).days)) if last_dt else 14,
        "capabilities_age_h": cap_age,
        "telemetry_7d": {
            "runs": tel["total_runs"],
            "quota_events": tel["total_quota_events"],
            "by_effort": tel.get("by_effort", {}),
            "by_role": tel.get("by_role", {}),
            "by_reviewer": tel.get("by_reviewer", {}),
            "orchestration_tax": tel.get("orchestration_tax", {}),
        },
        "global_policy": {
            "review_mode": gp.get("review_mode", DEFAULT_ROLE_POLICY_GLOBAL["review_mode"]),
            "max_critics": gp.get("max_critics", DEFAULT_ROLE_POLICY_GLOBAL["max_critics"]),
            "strict_turn_budgets": bool(gp.get("strict_turn_budgets", DEFAULT_ROLE_POLICY_GLOBAL["strict_turn_budgets"])),
            "warm_cache_ttl_s": gp.get("warm_cache_ttl_s", DEFAULT_ROLE_POLICY_GLOBAL["warm_cache_ttl_s"]),
            "forbid_uphill_edit": bool(gp.get("forbid_uphill_edit", DEFAULT_ROLE_POLICY_GLOBAL["forbid_uphill_edit"])),
            "allow_native_readonly_scouts": bool(gp.get("allow_native_readonly_scouts", DEFAULT_ROLE_POLICY_GLOBAL["allow_native_readonly_scouts"])),
        },
        "prompt_effort_overrides": prompt_effort_overrides,
        "inventory_drift": inventory_drift,
        "models": models,
        "roles": roles,
        "role_priorities": dict(role_pol.get("role_priorities") or {}),
        "role_efforts": dict(role_pol.get("role_efforts") or {}),
        "reviewers": cfgs["routing_doc"].get("reviewers", {}),
        "reviewer_priorities": dict(role_pol.get("reviewer_priorities") or {}),
        "model_provider_priorities": dict(reg.get("model_provider_priorities") or {}),
        "user_overrides": [{"key": k, **v} for k, v in sorted(overrides.items())],
        "budget_overflows": [m["key"] for m in models if not m["budget_ok"]],
        "expiring_7d": expiring,
        "channels": channels,
        "inbox": inbox,
        "state_files": _state_file_list(sdir),
    }


def format_audit_snapshot(snap):
    """Human/LLM-friendly compact text (roughly 1/4 the size of the raw TOML files)."""
    out = [
        f"# t3-dispatch audit snapshot ({snap['generated_at']})",
        f"last_audit={snap['last_audit'] or 'never'} research_window={snap['research_window_days']}d "
        f"capabilities_age_h={snap['capabilities_age_h'] if snap['capabilities_age_h'] is not None else 'missing'} "
        f"7d_runs={snap['telemetry_7d']['runs']} quota_events={snap['telemetry_7d']['quota_events']}",
        "",
        "## models (key | tier | O/W | sub | efforts | win7d | brief budget)",
    ]
    for m in snap["models"]:
        flags = ("" if m["enabled"] else " DISABLED") + (" SNOOZED" if m["snoozed"] else "") + ("" if m["budget_ok"] else " OVER-BUDGET")
        out.append(f"- {m['key']} | {m['tier']} | {m['roles']} | {m['sub']} | {','.join(m['efforts'])} | {m['win7d'] or '-'} | {m['rules']}{flags}")
    out.append("\n## roles (slot: primary -> fallback @effort)")
    for r in snap["roles"]:
        ov = f"  [USER-OVERRIDE: {r['user_override']}]" if r["user_override"] is not None else ""
        out.append(f"- {r['slot']}: {r['primary']} -> {r['fallback'] or '-'} @{r['effort'] or '-'}{ov}")
    rp_ov = snap.get("role_priorities") or {}
    re_ov = snap.get("role_efforts") or {}
    if rp_ov or re_ov:
        out.append("\n## role_priorities (role-policy.json overrides)")
        for sl in sorted(set(rp_ov) | set(re_ov)):
            q_str = " -> ".join(rp_ov[sl]) if sl in rp_ov else "(routing default)"
            e_str = f" @{re_ov[sl]}" if sl in re_ov else ""
            out.append(f"- {sl}: {q_str}{e_str}")
    out.append("\n## reviewers")
    out.append("- " + ", ".join(f"{k}={v}" for k, v in sorted(snap["reviewers"].items())) if snap["reviewers"] else "- (none)")
    rev_ov = snap.get("reviewer_priorities") or {}
    if rev_ov:
        out.append("\n## reviewer_priorities (role-policy.json overrides)")
        for fam in sorted(rev_ov):
            out.append(f"- {fam}: {' -> '.join(rev_ov[fam])}")
    mp_ov = snap.get("model_provider_priorities") or {}
    if mp_ov:
        out.append("\n## model_provider_priorities (quota-state.json overrides)")
        for mid in sorted(mp_ov):
            out.append(f"- {mid}: {' -> '.join(mp_ov[mid])}")
    gp = snap.get("global_policy") or {}
    if gp:
        out.append(
            f"\n## policy_global\n- review_mode={gp.get('review_mode')} max_critics={gp.get('max_critics')} "
            f"strict_turns={gp.get('strict_turn_budgets')} warm_ttl={gp.get('warm_cache_ttl_s')}s "
            f"forbid_uphill={gp.get('forbid_uphill_edit')}"
        )
    pe_ov = snap.get("prompt_effort_overrides") or []
    if pe_ov:
        out.append("\n## prompt_effort_overrides (overrides role slot effort!)")
        out.extend(f"- {x['id']} ({x['target']}): default_effort={x['default_effort']}" for x in pe_ov)
    idrift = snap.get("inventory_drift") or {}
    if any(idrift.get(k) for k in ("stale_models", "missing_tier", "effort_drift")):
        out.append("\n## inventory_drift (routing.toml vs capabilities)")
        if idrift.get("stale_models"):
            out.append(f"- stale_models: {', '.join(idrift['stale_models'])}")
        if idrift.get("missing_tier"):
            out.append(f"- missing_tier: {', '.join(idrift['missing_tier'])}")
        if idrift.get("effort_drift"):
            out.append(f"- effort_drift: {', '.join(idrift['effort_drift'])}")
    out.append(f"\n## user overrides ({len(snap['user_overrides'])}) — never change without explicit user approval")
    out.extend(f"- {o['key']} (routing.toml:{o['line']}): {o['reason'] or '(no reason)'}" for o in snap["user_overrides"])
    out.append(f"\n## expiring within {EXPIRY_HORIZON_DAYS}d ({len(snap['expiring_7d'])})")
    out.extend(f"- {e['kind']} {e['id']} [{e['status']}] {'EXPIRED' if e['expired'] else 'expires'} {e['expires_at']}" for e in snap["expiring_7d"])
    out.append("\n## channels")
    out.extend("- " + " ".join(f"{k}={v}" for k, v in c.items()) for c in snap["channels"])
    out.append(f"\n## inbox ({len(snap['inbox'])} unprocessed)")
    out.extend(f"- {n['file']}: {n['title']}" for n in snap["inbox"])
    otax = (snap.get("telemetry_7d") or {}).get("orchestration_tax") or {}
    beff = (snap.get("telemetry_7d") or {}).get("by_effort") or {}
    if otax.get("edit_runs") or beff:
        out.append("\n## orchestration tax & effort (7d)")
        if otax.get("edit_runs"):
            cost_str = f" cost=${otax['cost_usd_total']}" if otax.get("cost_usd_total") is not None else ""
            out.append(
                f"- edit={otax['edit_runs']} pass={otax['edit_passes']} alt_review={otax.get('alt_review_rate_pct')}% "
                f"high_risk={otax.get('high_risk_rate_pct')}% cmd0={otax.get('cmd0_edit_rate_pct')}% "
                f"rev/pass={otax.get('reviews_per_edit_pass')} avg_verify={otax.get('avg_verify_duration_s')}s "
                f"avg_worker={otax.get('avg_worker_elapsed_s')}s{cost_str}"
            )
        if beff:
            parts = [f"{ek}:{ev['passes']}/{ev['runs']}({ev['win_rate_pct']}%)" for ek, ev in sorted(beff.items())]
            out.append("- by_effort: " + ", ".join(parts))
    if snap["budget_overflows"]:
        out.append(f"\n!! budget overflow: {', '.join(snap['budget_overflows'])}")
    return "\n".join(out) + "\n"


def stage_proposal(topic="routing", reuse=False, with_json=False, state_dir=None, now_dt=None):
    """Copy current proposal-managed TOML (and optional role/quota JSON) state into proposals/staged-<date>-<topic>/."""
    sdir = state_dir or get_state_dir()
    date_dt = now_dt if now_dt is not None else datetime.datetime.now().astimezone()
    now_dt = now_dt or utc_now()
    slug = re.sub(r"[^a-z0-9-]+", "-", str(topic or "routing").lower()).strip("-") or "routing"
    dest = os.path.join(sdir, "proposals", f"staged-{date_dt.strftime('%Y-%m-%d')}-{slug}")
    reused = False
    if os.path.exists(dest):
        if not reuse:
            raise ValueError(f"Staging dir already exists: {dest} (pass --reuse to reuse it, or apply/delete it first)")
        reused = True

    os.makedirs(dest, exist_ok=True)
    files = _state_file_list(sdir, include_json=True)
    for rel in files:
        dst_p = os.path.join(dest, rel)
        if reused and os.path.isfile(dst_p):
            continue
        src = os.path.join(sdir, rel)
        with open(src, "r", encoding="utf-8") as f:
            atomic_write_text(dst_p, f.read())

    if with_json:
        rp_dst = os.path.join(dest, "role-policy.json")
        if not os.path.isfile(rp_dst):
            rp = load_role_policy(sdir)
            doc_rp = {
                "updated_at": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "global": rp["global"],
                "models": rp["models"],
            }
            if rp.get("role_priorities"):
                doc_rp["role_priorities"] = rp["role_priorities"]
            if rp.get("role_efforts"):
                doc_rp["role_efforts"] = rp["role_efforts"]
            if rp.get("reviewer_priorities"):
                doc_rp["reviewer_priorities"] = rp["reviewer_priorities"]
            atomic_write_text(rp_dst, json.dumps(doc_rp, indent=2, ensure_ascii=False) + "\n")
        qs_dst = os.path.join(dest, "quota-state.json")
        if not os.path.isfile(qs_dst):
            qs = load_quota_state(sdir, now_dt=now_dt)
            clean_sn = {k: {ik: iv for ik, iv in v.items() if ik != "remaining_minutes"} for k, v in sorted(qs["snoozes"].items())}
            doc_qs = {
                "updated_at": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "subscriptions": dict(sorted(qs["subscriptions"].items())),
                "priorities": dict(sorted(qs["priorities"].items())),
                "snoozes": clean_sn,
            }
            if qs.get("model_priorities"):
                doc_qs["model_priorities"] = {k: list(v) for k, v in sorted(qs["model_priorities"].items())}
            atomic_write_text(qs_dst, json.dumps(doc_qs, indent=2, ensure_ascii=False) + "\n")

    return {"staged_dir": dest, "files": _state_file_list(dest, include_json=True), "reused": reused}


def _run_compile(rdir, sdir, check_only, allow_same_family=False):
    # Config updates only validate state invariants; SKILL.md is a static thin trigger
    # rendered at install/upgrade time, so apply-proposal never rewrites runtime SKILL.md.
    _ = check_only  # retained for staged vs. post-write call-site distinction
    script = os.path.join(rdir, "scripts", "compile.sh")
    cmd = ["bash", script, "--state-dir", sdir, "--check"]
    if allow_same_family:
        cmd.append("--allow-same-family")
    env = dict(os.environ)
    env.pop("BASH_ENV", None)
    proc = subprocess.run(cmd, capture_output=True, text=True, env=env)
    return proc.returncode, (proc.stdout + proc.stderr).strip()


def apply_proposal(
    staged_dir,
    dry_run=False,
    lift_overrides=None,
    proposal_md="",
    allow_same_family=False,
    state_dir=None,
    runtime_dir=None,
    now_dt=None,
):
    """Validate and atomically apply a staged proposal.

    Steps: diff staged vs live -> dry-run compile against a merged temp state -> USER-OVERRIDE guard
    -> (unless dry_run) timestamped backups -> write -> real compile -> automatic rollback on failure.
    """
    import difflib
    import shutil

    sdir = state_dir or get_state_dir()
    rdir = runtime_dir or get_runtime_dir()
    now_dt = now_dt or utc_now()
    staged_dir = os.path.abspath(os.path.expanduser(staged_dir))
    lift = {str(x).strip() for x in (lift_overrides or []) if str(x).strip()}
    lift |= {f"roles:{x.upper()}" for x in list(lift) if ":" not in x}  # bare slot name, e.g. BUILDER
    res = {"staged_dir": staged_dir, "dry_run": bool(dry_run), "status": "", "changed": [], "errors": []}

    if not os.path.isdir(staged_dir):
        res.update(status="ERROR", errors=[f"Staged dir not found: {staged_dir}"])
        return res

    staged_rt_file = os.path.join(staged_dir, "routing.toml")
    if allow_same_family and os.path.isfile(staged_rt_file):
        try:
            rt_doc_tmp = load_toml_file(staged_rt_file)
            rev_tmp = rt_doc_tmp.get("reviewers")
            if isinstance(rev_tmp, dict) and not rev_tmp.get("allow_same_family"):
                with open(staged_rt_file, "r", encoding="utf-8") as f:
                    rt_raw = f.read()
                if "[reviewers]" in rt_raw and "allow_same_family" not in rt_raw:
                    rt_raw = rt_raw.replace("[reviewers]\n", "[reviewers]\nallow_same_family = true\n", 1)
                    atomic_write_text(staged_rt_file, rt_raw)
        except Exception:
            pass

    staged_files = _state_file_list(staged_dir, include_json=True)
    extra = sorted(
        os.path.relpath(p, staged_dir)
        for p in glob.glob(os.path.join(staged_dir, "**", "*"), recursive=True)
        if os.path.isfile(p) and os.path.relpath(p, staged_dir) not in staged_files
    )
    if extra:
        allowed_desc = ", ".join(PROPOSAL_STATE_FILES + PROPOSAL_JSON_FILES)
        res["errors"].append(f"Unsupported files in staged dir (only {allowed_desc} and quirks/*.toml): {extra}")

    hard_errors = list(res["errors"])
    diffs = []
    for rel in staged_files:
        staged_p = os.path.join(staged_dir, rel)
        with open(staged_p, "r", encoding="utf-8") as f:
            new_txt = f.read()
        live_p = os.path.join(sdir, rel)
        old_txt = ""
        if os.path.isfile(live_p):
            with open(live_p, "r", encoding="utf-8") as f:
                old_txt = f.read()
        elif rel in PROPOSAL_JSON_FILES:
            if rel == "role-policy.json":
                rp_def = load_role_policy(sdir)
                try:
                    st_doc = json.loads(new_txt)
                    if (
                        st_doc.get("global") == rp_def["global"]
                        and (st_doc.get("models") or {}) == rp_def["models"]
                        and (st_doc.get("role_priorities") or {}) == rp_def["role_priorities"]
                        and (st_doc.get("role_efforts") or {}) == rp_def["role_efforts"]
                        and (st_doc.get("reviewer_priorities") or {}) == rp_def["reviewer_priorities"]
                    ):
                        continue
                except Exception:
                    pass
            elif rel == "quota-state.json":
                qs_def = load_quota_state(sdir, now_dt=now_dt)
                try:
                    st_doc = json.loads(new_txt)
                    if (
                        (st_doc.get("subscriptions") or {}) == qs_def["subscriptions"]
                        and (st_doc.get("priorities") or {}) == qs_def["priorities"]
                        and (st_doc.get("model_priorities") or {}) == qs_def["model_priorities"]
                        and (st_doc.get("snoozes") or {}) == qs_def["snoozes"]
                    ):
                        continue
                except Exception:
                    pass
        if new_txt == old_txt:
            continue
        try:
            if rel.endswith(".json"):
                _validate_staged_json_file(rel, staged_p)
            else:
                load_toml_file(staged_p)
        except Exception as exc:  # noqa: BLE001 - surface any parser failure verbatim
            err_msg = f"{rel}: {'JSON' if rel.endswith('.json') else 'TOML'} validation error: {exc}"
            res["errors"].append(err_msg)
            hard_errors.append(err_msg)
        res["changed"].append(rel)
        diffs.append("".join(difflib.unified_diff(
            old_txt.splitlines(True), new_txt.splitlines(True), fromfile=f"live/{rel}", tofile=f"staged/{rel}", n=1
        )))
    res["diff"] = "\n".join(diffs)

    # USER-OVERRIDE guard: every existing override block must survive byte-for-byte in values + marker.
    def _read(p):
        if not os.path.isfile(p):
            return ""
        with open(p, "r", encoding="utf-8") as f:
            return f.read()

    live_rt = _read(os.path.join(sdir, "routing.toml"))
    staged_rt_path = os.path.join(staged_dir, "routing.toml")
    staged_rt = _read(staged_rt_path) if os.path.isfile(staged_rt_path) else live_rt
    live_ov, staged_ov = parse_user_overrides(live_rt), parse_user_overrides(staged_rt)
    live_doc = load_toml_file(os.path.join(sdir, "routing.toml")) if live_rt else {}
    staged_doc = load_toml_file(staged_rt_path) if os.path.isfile(staged_rt_path) else live_doc
    violations = []
    for key in sorted(live_ov):
        if key in lift:
            continue
        if key not in staged_ov:
            violations.append(f"{key}: USER-OVERRIDE marker removed")
        elif _override_block_values(live_doc, key) != _override_block_values(staged_doc, key):
            violations.append(f"{key}: values of a USER-OVERRIDE block changed")
    res["override_violations"] = violations
    res["overrides_added"] = sorted(set(staged_ov) - set(live_ov))
    res["overrides_lifted"] = sorted(k for k in live_ov if k in lift)
    if violations:
        res["errors"].append("USER-OVERRIDE guard failed (pass --lift-override <SLOT|table> only with explicit user approval)")

    if not res["changed"] and not res["errors"]:
        res["status"] = "NOOP"
        return res

    # Dry-run compile against live state overlaid with staged files.
    tmp_state = tempfile.mkdtemp(prefix="t3d-proposal-")
    try:
        for rel in _state_file_list(sdir, include_json=True):
            os.makedirs(os.path.dirname(os.path.join(tmp_state, rel)), exist_ok=True)
            shutil.copy2(os.path.join(sdir, rel), os.path.join(tmp_state, rel))
        for rel in staged_files:
            os.makedirs(os.path.dirname(os.path.join(tmp_state, rel)), exist_ok=True)
            shutil.copy2(os.path.join(staged_dir, rel), os.path.join(tmp_state, rel))
        rc, out = _run_compile(rdir, tmp_state, check_only=True, allow_same_family=allow_same_family)
    finally:
        shutil.rmtree(tmp_state, ignore_errors=True)
    res["compile_check"] = out
    res["compile_ok"] = (rc == 0 and not hard_errors)
    if rc != 0:
        res["errors"].append("compile.sh --check failed on the staged state")
        hard_errors.append("compile.sh --check failed on the staged state")

    if dry_run and res["compile_ok"] and violations:
        res["status"] = "DRY_RUN_NEEDS_LIFT"
        return res
    if res["errors"]:
        res["status"] = "REJECTED"
        return res
    if dry_run:
        res["status"] = "DRY_RUN_OK"
        return res

    state_lock_ctx = state_lock(sdir)
    state_lock_ctx.__enter__()
    ts = now_dt.strftime("%Y%m%d-%H%M%S")
    bdir = os.path.join(sdir, "backups")
    os.makedirs(bdir, exist_ok=True)
    backups, created = {}, []
    for rel in res["changed"]:
        live_p = os.path.join(sdir, rel)
        if os.path.isfile(live_p):
            bpath = os.path.join(bdir, f"{rel.replace('/', '__')}.bak.{ts}")
            shutil.copy2(live_p, bpath)
            backups[rel] = bpath
        else:
            created.append(rel)
    res["backups"] = sorted(backups.values())

    def _rollback():
        for rel, bpath in backups.items():
            shutil.copy2(bpath, os.path.join(sdir, rel))
        for rel in created:
            p = os.path.join(sdir, rel)
            if os.path.isfile(p):
                os.unlink(p)

    try:
        for rel in res["changed"]:
            with open(os.path.join(staged_dir, rel), "r", encoding="utf-8") as f:
                atomic_write_text(os.path.join(sdir, rel), f.read())
        rc, out = _run_compile(rdir, sdir, check_only=False, allow_same_family=allow_same_family)
    except Exception as exc:  # noqa: BLE001 - any failure must roll back
        rc, out = 1, f"apply aborted: {exc}"
    res["compile"] = out
    try:
        if rc != 0:
            _rollback()
            res["status"] = "ROLLED_BACK"
            res["errors"].append("compile.sh failed after write; live state restored from backups")
            return res

        res["status"] = "APPLIED"
        if "role-policy.json" in res["changed"]:
            rp_now = load_role_policy(sdir)
            if rp_now["global"].get("auto_sync_provider_symlinks", True):
                res["symlink_sync"] = sync_provider_skill_symlinks(state_dir=sdir, runtime_dir=rdir)
        if proposal_md:
            pm = os.path.abspath(os.path.expanduser(proposal_md))
            summary = [
                "", f"## Applied {now_dt.strftime('%Y-%m-%d %H:%MZ')}",
                f"- Files: {', '.join(res['changed'])}",
                f"- Backups: {', '.join(os.path.basename(b) for b in res['backups']) or '(new files only)'}",
                f"- Overrides added: {', '.join(res['overrides_added']) or '-'}; lifted: {', '.join(res['overrides_lifted']) or '-'}",
                f"- compile.sh: {out.splitlines()[-1] if out else 'OK'}",
            ]
            with open(pm, "a", encoding="utf-8") as f:
                f.write("\n".join(summary) + "\n")
            res["proposal_md"] = pm
        shutil.rmtree(staged_dir, ignore_errors=True)
        return res
    finally:
        state_lock_ctx.__exit__(None, None, None)


# ---------------------------------------------------------------------------
# 10. Doctor Inventory Alignment, Recent Tickets Feed & State Garbage Collection
# ---------------------------------------------------------------------------
def check_routing_inventory_alignment(state_dir=None, runtime_dir=None, t3_settings_path=None):
    """Verify required routing.toml role slots have at least one locally backed T3 model."""
    t3_info = inspect_t3_settings_readonly(t3_settings_path)
    if not (t3_info["exists"] and t3_info["valid_json"] and t3_info["instances"]):
        return {"checked": False, "unbacked_slots": [], "backed_slots": []}

    reg = build_registered_models_catalog(
        state_dir=state_dir, runtime_dir=runtime_dir, t3_settings_path=t3_settings_path
    )
    local_sources = {"t3:settings.json", "t3:capabilities", "t3:customModels"}
    locally_backed_ids = {
        m["model_id"]
        for m in reg["models"]
        if m["enabled"] and m["can_delegate"] and (set(m.get("sources") or []) & local_sources)
    }

    required_slots = ("SCANNER", "MAPPER", "BUILDER", "DEEP_RCA")
    roles_by_slot = {str(r.get("slot") or "").upper(): r for r in reg.get("roles", [])}
    backed, unbacked = [], []
    for slot in required_slots:
        rcfg = roles_by_slot.get(slot) or {}
        cands = [str(rcfg.get("primary") or "").strip(), str(rcfg.get("fallback") or "").strip()]
        cands = [c for c in cands if c]
        if any(c in locally_backed_ids for c in cands):
            backed.append(slot)
        else:
            unbacked.append({"slot": slot, "configured": cands})
    return {"checked": True, "backed_slots": backed, "unbacked_slots": unbacked}


def list_recent_tickets(state_dir=None, limit=40):
    """Return recent locked tickets merged with Stage-1 outcomes, Stage-2 reviews, and inbox/proposal counts."""
    sdir = state_dir or get_state_dir()
    tdir = os.path.join(sdir, "tickets")
    outcomes_by_tid = {}
    ledger_p = os.environ.get("T3_DISPATCH_LEDGER") or os.path.join(sdir, "telemetry", "outcomes.jsonl")
    if os.path.isfile(ledger_p):
        try:
            with open(ledger_p, "r", encoding="utf-8", errors="replace") as f:
                for ln in f:
                    ln = ln.strip()
                    if not ln:
                        continue
                    try:
                        row = json.loads(ln)
                        tid = str(row.get("task_id") or "")
                        if tid:
                            outcomes_by_tid[tid] = row
                    except ValueError:
                        continue
        except OSError:
            pass

    reviews_by_tid = {}
    rev_p = os.path.join(sdir, "telemetry", "reviews.jsonl")
    if os.path.isfile(rev_p):
        try:
            with open(rev_p, "r", encoding="utf-8", errors="replace") as f:
                for ln in f:
                    ln = ln.strip()
                    if not ln:
                        continue
                    try:
                        row = json.loads(ln)
                        tid = str(row.get("task_id") or "")
                        if tid:
                            reviews_by_tid[tid] = row
                    except ValueError:
                        continue
        except OSError:
            pass

    ticket_files = sorted(glob.glob(os.path.join(tdir, "*.json")), reverse=True)[: max(1, int(limit or 40))]
    items = []
    for tp in ticket_files:
        try:
            with open(tp, "r", encoding="utf-8") as f:
                t = json.load(f)
        except (OSError, ValueError):
            continue
        tid = str(t.get("task_id") or os.path.splitext(os.path.basename(tp))[0])
        oc = outcomes_by_tid.get(tid) or {}
        rv = reviews_by_tid.get(tid) or {}
        status = str(oc.get("stage1") or t.get("outcome") or ("SUPERSEDED" if t.get("superseded_by") else "LOCKED"))
        items.append({
            "task_id": tid,
            "created_at": t.get("created_at", ""),
            "role": t.get("role", "AUTO"),
            "mode": t.get("mode", "edit"),
            "domain": t.get("domain", "general"),
            "caller_model": t.get("caller_model", ""),
            "worker": f"{t.get('instance_id', '')}:{t.get('model_id', '')}".strip(":"),
            "effort": t.get("effort", ""),
            "attempt": int(t.get("attempt") or 1),
            "root_task_id": t.get("root_task_id") or tid,
            "stage1_status": status,
            "detail": str(oc.get("detail") or ""),
            "files_changed": oc.get("files_changed", 0),
            "lines_added": oc.get("lines_added", 0),
            "lines_deleted": oc.get("lines_deleted", 0),
            "duration_s": oc.get("duration_s", 0),
            "needs_alt_review": bool(oc.get("needs_alt_review", False)),
            "review_verdict": str(rv.get("verdict") or t.get("review_verdict") or ""),
            "review_notes": str(rv.get("notes") or ""),
            "reviewer": str(rv.get("reviewer") or t.get("alt_reviewer") or ""),
            "gate_exemptions": t.get("gate_exemptions") or {},
            "user_directive": t.get("user_directive") or {},
            "goal": str(t.get("goal") or "").splitlines()[0][:160] if t.get("goal") else "",
        })

    inbox_dir = os.path.join(sdir, "inbox")
    inbox_notes = [
        os.path.basename(p)
        for p in sorted(glob.glob(os.path.join(inbox_dir, "*.md")))
        if os.path.basename(p).lower() != "readme.md"
    ]
    prop_dir = os.path.join(sdir, "proposals")
    staged_dirs = [os.path.basename(p) for p in sorted(glob.glob(os.path.join(prop_dir, "staged-*"))) if os.path.isdir(p)]
    return {
        "tickets": items,
        "unprocessed_inbox": inbox_notes,
        "staged_proposals": staged_dirs,
    }


def prune_stale_state(state_dir=None, keep_days=30, bundle_keep_days=14, dry_run=False, now_dt=None):
    """Garbage-collect expired ticket snapshots, temporary bundles, and abandoned staged-* dirs."""
    sdir = state_dir or get_state_dir()
    now_dt = now_dt or utc_now()
    ticket_cutoff = now_dt.timestamp() - max(1, int(keep_days)) * 86400
    bundle_cutoff = now_dt.timestamp() - max(1, int(bundle_keep_days)) * 86400

    removed = {"tickets": 0, "bundles": 0, "staged_dirs": 0}
    with state_lock(sdir):
        for tp in glob.glob(os.path.join(sdir, "tickets", "t3d-*.json")):
            try:
                stale = os.path.getmtime(tp) < ticket_cutoff
                if not stale:
                    with open(tp, "r", encoding="utf-8") as f:
                        tdoc = json.load(f)
                    cdt = parse_iso_utc(str(tdoc.get("created_at") or ""))
                    if cdt is not None and cdt.timestamp() < ticket_cutoff:
                        stale = True
                if stale:
                    if not dry_run:
                        os.unlink(tp)
                    removed["tickets"] += 1
            except (OSError, ValueError):
                continue

        for bp in glob.glob(os.path.join(sdir, "cache", "bundles", "*")):
            try:
                if os.path.isfile(bp) and os.path.getmtime(bp) < bundle_cutoff:
                    if not dry_run:
                        os.unlink(bp)
                    removed["bundles"] += 1
            except OSError:
                continue

        for sp in glob.glob(os.path.join(sdir, "proposals", "staged-*")):
            try:
                if os.path.isdir(sp) and os.path.getmtime(sp) < bundle_cutoff:
                    if not dry_run:
                        shutil.rmtree(sp, ignore_errors=True)
                    removed["staged_dirs"] += 1
            except OSError:
                continue

    return {"dry_run": bool(dry_run), "keep_days": int(keep_days), "bundle_keep_days": int(bundle_keep_days), **removed}
