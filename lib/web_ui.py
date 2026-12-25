#!/usr/bin/env python3
"""Zero-dependency localhost Web Dashboard server for `t3-dispatch ui`.

Binds strictly to 127.0.0.1 by default and protects all mutating POST endpoints
with a per-process cryptographic X-T3-Token header to block cross-origin CSRF / DNS rebinding.
"""

import argparse
import errno
import json
import os
import secrets
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import t3_dispatch_core as core  # noqa: E402


def create_handler(csrf_token, ui_root):
    if os.path.isdir(ui_root):
        ui_dir_real = os.path.realpath(ui_root)
        html_template_path = os.path.join(ui_dir_real, "index.html")
    else:
        html_template_path = os.path.realpath(ui_root)
        ui_dir_real = os.path.dirname(html_template_path)

    asset_mime_types = {
        ".css": "text/css; charset=utf-8",
        ".js": "text/javascript; charset=utf-8",
    }

    class DispatchUIHandler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            if os.environ.get("T3_DISPATCH_UI_VERBOSE") == "1":
                super().log_message(fmt, *args)

        def _send_json(self, code, payload):
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)

        def _read_json_body(self):
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0 or length > 2_000_000:
                return {}
            body = self.rfile.read(length).decode("utf-8")
            return json.loads(body) if body.strip() else {}

        def _verify_csrf(self):
            tok = self.headers.get("X-T3-Token", "")
            return secrets.compare_digest(tok, csrf_token)

        def do_GET(self):
            parsed = urlparse(self.path)
            if parsed.path in ("/", "/index.html"):
                with open(html_template_path, "r", encoding="utf-8") as f:
                    html = f.read().replace("__T3_CSRF_TOKEN__", csrf_token)
                raw = html.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(raw)
                return

            if parsed.path.startswith("/assets/"):
                rel_raw = unquote(parsed.path[len("/assets/"):])
                if not rel_raw or "\x00" in rel_raw or rel_raw.startswith("/") or "\\" in rel_raw:
                    self._send_json(404, {"ok": False, "error": "Not found"})
                    return
                candidate = os.path.realpath(os.path.join(ui_dir_real, rel_raw))
                try:
                    contained = os.path.commonpath([ui_dir_real, candidate]) == ui_dir_real
                except ValueError:
                    contained = False
                _, ext = os.path.splitext(candidate)
                mime = asset_mime_types.get(ext.lower())
                if not contained or candidate == ui_dir_real or not mime or not os.path.isfile(candidate):
                    self._send_json(404, {"ok": False, "error": "Not found"})
                    return
                with open(candidate, "rb") as f:
                    raw = f.read()
                self.send_response(200)
                self.send_header("Content-Type", mime)
                self.send_header("Content-Length", str(len(raw)))
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.end_headers()
                self.wfile.write(raw)
                return

            if parsed.path == "/api/state":
                try:
                    reg = core.build_registered_models_catalog()
                    self._send_json(200, {"ok": True, "data": reg})
                except Exception as exc:
                    self._send_json(500, {"ok": False, "error": str(exc)})
                return

            if parsed.path == "/api/tickets":
                try:
                    feed = core.list_recent_tickets(limit=50)
                    self._send_json(200, {"ok": True, "data": feed})
                except Exception as exc:
                    self._send_json(500, {"ok": False, "error": str(exc)})
                return

            self._send_json(404, {"ok": False, "error": "Not found"})

        def do_POST(self):
            if not self._verify_csrf():
                self._send_json(403, {"ok": False, "error": "Invalid or missing X-T3-Token"})
                return

            parsed = urlparse(self.path)
            try:
                body = self._read_json_body()
            except Exception as exc:
                self._send_json(400, {"ok": False, "error": f"Invalid JSON: {exc}"})
                return

            try:
                if parsed.path == "/api/model-prompt":
                    if body.get("delete"):
                        rem = core.delete_model_prompt(str(body.get("id") or body.get("target") or ""))
                        self._send_json(200, {"ok": True, "remaining": rem})
                    else:
                        saved = core.upsert_model_prompt(body)
                        self._send_json(200, {"ok": True, "prompt": saved})
                    return

                if parsed.path == "/api/quirk":
                    if body.get("delete"):
                        rem = core.delete_quirk(str(body.get("id") or ""))
                        self._send_json(200, {"ok": True, "remaining": rem})
                    else:
                        saved = core.upsert_quirk(body)
                        self._send_json(200, {"ok": True, "quirk": saved})
                    return

                if parsed.path == "/api/channel":
                    saved_ch = core.upsert_channel(body)
                    self._send_json(200, {"ok": True, "channel": saved_ch})
                    return

                if parsed.path == "/api/role-policy":
                    if isinstance(body.get("global"), dict):
                        res = core.set_global_role_policy(body["global"])
                        self._send_json(200, {"ok": True, **res})
                        return
                    if isinstance(body.get("items"), list):
                        last_res = {"symlink_sync": {"synced": False}}
                        for item in body["items"]:
                            if isinstance(item, dict) and item.get("target"):
                                last_res = core.set_model_role_policy(
                                    target=str(item["target"]),
                                    can_orchestrate=item.get("can_orchestrate") if "can_orchestrate" in item else None,
                                    can_delegate=item.get("can_delegate") if "can_delegate" in item else None,
                                    capability_tier=item.get("capability_tier") if "capability_tier" in item else None,
                                    reset_default=bool(item.get("reset_default", False)),
                                )
                        self._send_json(200, {"ok": True, **last_res})
                        return
                    res = core.set_model_role_policy(
                        target=str(body.get("target") or ""),
                        can_orchestrate=body.get("can_orchestrate") if "can_orchestrate" in body else None,
                        can_delegate=body.get("can_delegate") if "can_delegate" in body else None,
                        capability_tier=body.get("capability_tier") if "capability_tier" in body else None,
                        reset_default=bool(body.get("reset_default", False)),
                    )
                    self._send_json(200, {"ok": True, **res})
                    return

                if parsed.path == "/api/quota-snooze":
                    scope = str(body.get("scope") or "").strip()
                    if body.get("clear"):
                        res = core.clear_quota_snooze(scope or "all")
                        self._send_json(200, {"ok": True, **res})
                    else:
                        entry = core.set_quota_snooze(
                            scope=scope,
                            reset_in=str(body.get("reset_in") or "5h"),
                            reset_at=str(body.get("reset_at") or ""),
                            reason=str(body.get("reason") or "UI manual quota snooze"),
                        )
                        self._send_json(200, {"ok": True, "snooze": entry})
                    return

                if parsed.path == "/api/subscription":
                    iid = str(body.get("instance_id") or "").strip()
                    has_tier = ("subscription_tier" in body and body.get("subscription_tier") is not None) or (
                        "tier" in body and body.get("tier") is not None
                    )
                    has_prio = "priority" in body or "instance_priority" in body or bool(body.get("clear_priority"))
                    pval = None if body.get("clear_priority") else (
                        body.get("priority") if "priority" in body else body.get("instance_priority")
                    )
                    if has_prio and not has_tier:
                        res = core.set_instance_priority(instance_id=iid, priority=pval)
                    else:
                        res = core.set_instance_subscription(
                            instance_id=iid,
                            tier=str(body.get("subscription_tier") or body.get("tier") or "").strip(),
                            **({"priority": pval} if has_prio else {}),
                        )
                    self._send_json(200, {"ok": True, **res})
                    return

                if parsed.path == "/api/instance-priority":
                    pval = None if body.get("clear") else (
                        body.get("priority") if "priority" in body else body.get("instance_priority")
                    )
                    res = core.set_instance_priority(
                        instance_id=str(body.get("instance_id") or "").strip(),
                        priority=pval,
                    )
                    self._send_json(200, {"ok": True, **res})
                    return

                if parsed.path == "/api/instance-priorities":
                    res = core.set_instance_priorities_order(
                        instance_ids=body.get("instance_ids") if "instance_ids" in body else None,
                        clear=bool(body.get("clear", False)),
                        step=body.get("step", 10),
                    )
                    self._send_json(200, {"ok": True, **res})
                    return

                if parsed.path == "/api/model-provider-priorities":
                    res = core.set_model_provider_priority(
                        model_id=body.get("model_id") if "model_id" in body else "",
                        instance_ids=body.get("instance_ids") if "instance_ids" in body else None,
                        reset_default=bool(body.get("reset_default", False)),
                    )
                    self._send_json(200, {"ok": True, **res})
                    return

                if parsed.path == "/api/role-priorities":
                    res = core.set_role_priority(
                        slot=str(body.get("slot") or "").strip(),
                        models=body.get("models") if "models" in body else None,
                        default_effort=body.get("default_effort") if "default_effort" in body else None,
                        reset_default=bool(body.get("reset_default", False)),
                    )
                    self._send_json(200, {"ok": True, **res})
                    return

                if parsed.path == "/api/reviewer-priorities":
                    res = core.set_reviewer_priority(
                        author_family=str(body.get("author_family") or "").strip(),
                        models=body.get("models") if "models" in body else None,
                        reset_default=bool(body.get("reset_default", False)),
                    )
                    self._send_json(200, {"ok": True, **res})
                    return

                if parsed.path == "/api/inbox":
                    note = core.add_inbox_note(
                        text=str(body.get("text") or "").strip(),
                        topic=str(body.get("topic") or "").strip(),
                        urgent=bool(body.get("urgent", False)),
                    )
                    self._send_json(200, {"ok": True, "note": note})
                    return

                if parsed.path == "/api/pulse":
                    mode_flag = "--weekly" if body.get("mode") == "weekly" else "--daily"
                    collector = os.path.join(core.get_runtime_dir(), "scripts", "collect-diff.sh")
                    env_clean = dict(os.environ)
                    env_clean.pop("BASH_ENV", None)
                    proc = subprocess.run(
                        ["bash", collector, mode_flag, "--state-dir", core.get_state_dir()],
                        env=env_clean,
                        capture_output=True,
                        text=True,
                    )
                    self._send_json(200, {
                        "ok": True,
                        "mode": body.get("mode", "daily"),
                        "report": proc.stdout.strip() or proc.stderr.strip(),
                    })
                    return

                self._send_json(404, {"ok": False, "error": "Unknown API endpoint"})
            except Exception as exc:
                self._send_json(400, {"ok": False, "error": str(exc)})

    return DispatchUIHandler


def _ui_paths():
    cache_dir = os.path.join(core.get_state_dir(), "cache")
    return (
        os.path.join(cache_dir, "ui-server.json"),
        os.path.join(cache_dir, "ui-server.log"),
    )


def _format_url(host, port):
    h = host.strip()
    if ":" in h and not h.startswith("["):
        h = f"[{h}]"
    return f"http://{h}:{port}"


def _probe_host(host):
    h = host.strip()
    if h in ("0.0.0.0", ""):
        return "127.0.0.1"
    if h in ("::", "[::]"):
        return "::1"
    return h


def _read_pidfile(pidfile):
    if not os.path.isfile(pidfile):
        return None
    try:
        with open(pidfile, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def _write_pidfile(pidfile, host, port, url, log_path):
    payload = {
        "pid": os.getpid(),
        "host": host,
        "port": port,
        "url": url,
        "log_path": log_path,
        "started_at": core.utc_now().strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    core.atomic_write_text(pidfile, json.dumps(payload, indent=2, ensure_ascii=False) + "\n")


def _remove_pidfile(pidfile, expected_pid=None):
    if not pidfile or not os.path.exists(pidfile):
        return
    if expected_pid is not None:
        info = _read_pidfile(pidfile)
        if isinstance(info, dict) and info.get("pid") != expected_pid:
            return
    try:
        os.unlink(pidfile)
    except OSError:
        pass


def _pid_exists(pid):
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _is_ui_process(pid):
    if not _pid_exists(pid):
        return False
    cmdline_path = f"/proc/{pid}/cmdline"
    if os.path.isfile(cmdline_path):
        try:
            with open(cmdline_path, "rb") as f:
                raw = f.read()
            return b"web_ui.py" in raw
        except OSError:
            return False
    return True


def _probe_health(host, port, timeout=2.0):
    url = f"{_format_url(_probe_host(host), port)}/api/state"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            body = json.loads(resp.read().decode("utf-8"))
        if isinstance(body, dict) and body.get("ok"):
            return True, body.get("data") or {}
        return False, "unexpected /api/state response"
    except urllib.error.HTTPError as exc:
        return False, f"HTTP {exc.code}"
    except Exception as exc:
        return False, str(exc)


def _tail_file(path, max_lines=12):
    if not path or not os.path.isfile(path):
        return ""
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = [ln.rstrip("\n") for ln in f.readlines() if ln.strip()]
        return "\n".join(lines[-max_lines:])
    except OSError:
        return ""


def _build_status_payload(pidfile, logfile):
    info = _read_pidfile(pidfile)
    state_dir = core.get_state_dir()
    if not info:
        return {
            "running": False,
            "status": "stopped",
            "state_dir": state_dir,
            "pidfile": pidfile,
            "log_path": logfile,
        }

    pid = info.get("pid")
    host = str(info.get("host") or "127.0.0.1")
    port = info.get("port")
    url = str(info.get("url") or (_format_url(host, port) if port else ""))
    log_path = str(info.get("log_path") or logfile)

    if not _is_ui_process(pid):
        return {
            "running": False,
            "status": "stale",
            "stale_pid": pid,
            "url": url,
            "state_dir": state_dir,
            "pidfile": pidfile,
            "log_path": log_path,
        }

    healthy, detail = _probe_health(host, int(port), timeout=2.0) if port else (False, "missing port")
    res = {
        "running": healthy,
        "status": "running" if healthy else "unhealthy",
        "pid": pid,
        "host": host,
        "port": port,
        "url": url,
        "started_at": info.get("started_at"),
        "state_dir": state_dir,
        "pidfile": pidfile,
        "log_path": log_path,
    }
    if healthy and isinstance(detail, dict):
        res["models"] = len(detail.get("models") or [])
        res["runs_7d"] = detail.get("telemetry_total_runs_7d", 0)
        res["active_snoozes"] = len(detail.get("active_snoozes") or [])
        res["quota_events_7d"] = detail.get("telemetry_quota_events_7d", 0)
    else:
        res["error"] = str(detail)
    return res


def _cmd_status(args):
    pidfile, logfile = _ui_paths()
    st = _build_status_payload(pidfile, logfile)
    if args.json:
        print(json.dumps(st, indent=2, ensure_ascii=False))
    elif st["status"] == "running":
        print(f"==> t3-dispatch UI is running (pid={st['pid']}) at {st['url']}")
        print(f"    State dir   : {st['state_dir']}")
        print(f"    Log file    : {st['log_path']}")
        print(
            f"    Summary     : models={st.get('models', 0)} runs_7d={st.get('runs_7d', 0)} "
            f"active_snoozes={st.get('active_snoozes', 0)}"
        )
    elif st["status"] == "unhealthy":
        print(f"==> t3-dispatch UI process alive (pid={st['pid']}) but unhealthy: {st.get('error')}")
        print(f"    URL         : {st['url']}")
        print(f"    Log file    : {st['log_path']}")
    elif st["status"] == "stale":
        print(f"==> t3-dispatch UI is stopped (stale pidfile for pid={st.get('stale_pid')})")
        print(f"    State dir   : {st['state_dir']}")
    else:
        print("==> t3-dispatch UI is stopped")
        print(f"    State dir   : {st['state_dir']}")
    sys.exit(0 if st["status"] == "running" else 1)


def _cmd_stop(args):
    pidfile, logfile = _ui_paths()
    info = _read_pidfile(pidfile)
    if not info:
        print("==> t3-dispatch UI is not running.")
        return

    pid = info.get("pid")
    if not _is_ui_process(pid):
        _remove_pidfile(pidfile)
        print(f"==> Removed stale UI pidfile (pid={pid} is not a running t3-dispatch UI process).")
        return

    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        _remove_pidfile(pidfile, expected_pid=pid)
        print("==> t3-dispatch UI already stopped.")
        return

    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if not _pid_exists(pid):
            break
        time.sleep(0.1)

    if _pid_exists(pid):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        kill_deadline = time.monotonic() + 2.0
        while time.monotonic() < kill_deadline:
            if not _pid_exists(pid):
                break
            time.sleep(0.05)

    _remove_pidfile(pidfile, expected_pid=pid)
    print(f"==> Stopped t3-dispatch UI (pid={pid}).")


def _graphical_session_available():
    if sys.platform == "darwin" or os.name == "nt":
        return True
    return bool(os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))


def _open_browser(url):
    """Best-effort GUI browser launch without handing the TTY to a text browser.

    On headless Linux, webbrowser/xdg-open can fall back to www-browser/lynx,
    which takes over the terminal running `t3-dispatch ui`. Skip auto-open
    there, and always detach stdio/session for the opener we do launch.
    """
    if not _graphical_session_available():
        return False
    try:
        if sys.platform == "darwin":
            cmd = ["open", url]
        elif os.name == "nt":
            os.startfile(url)  # type: ignore[attr-defined]
            return True
        else:
            opener = shutil.which("xdg-open")
            if not opener:
                return False
            cmd = [opener, url]
        subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
        )
        return True
    except Exception:
        return False


def _cmd_start(args):
    if args.print_token:
        sys.stderr.write("ERROR: --print-token is only supported in foreground mode.\n")
        sys.exit(1)

    pidfile, logfile = _ui_paths()
    st = _build_status_payload(pidfile, logfile)
    if st["status"] == "running":
        print(f"==> t3-dispatch UI already running (pid={st['pid']}) at {st['url']}")
        print(f"    Log file    : {st['log_path']}")
        if not args.no_open and not _open_browser(st["url"]):
            print(f"    Auto-open skipped; open manually: {st['url']}")
        return
    if st["status"] == "unhealthy":
        sys.stderr.write(
            f"ERROR: Existing t3-dispatch UI process (pid={st['pid']}) is unhealthy ({st.get('error')}). "
            "Run `t3-dispatch ui stop` first.\n"
        )
        sys.exit(1)
    if st["status"] == "stale":
        _remove_pidfile(pidfile)

    os.makedirs(os.path.dirname(logfile), exist_ok=True)
    cmd = [
        sys.executable,
        os.path.abspath(__file__),
        "run",
        "--host",
        args.host,
        "--port",
        str(args.port),
        "--no-open",
        "--write-pidfile",
        pidfile,
        "--log-file",
        logfile,
    ]
    with open(logfile, "w", encoding="utf-8") as log_fh:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=log_fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            close_fds=True,
        )

    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        rc = proc.poll()
        if rc is not None:
            _remove_pidfile(pidfile, expected_pid=proc.pid)
            tail = _tail_file(logfile)
            sys.stderr.write(f"ERROR: t3-dispatch UI failed to start (exit={rc}).\n")
            if tail:
                sys.stderr.write(f"{tail}\n")
            sys.exit(1)
        info = _read_pidfile(pidfile)
        if info and info.get("pid") == proc.pid and info.get("port"):
            healthy, _ = _probe_health(str(info.get("host") or args.host), int(info["port"]), timeout=1.5)
            if healthy:
                url = str(info.get("url") or _format_url(args.host, info["port"]))
                print(f"==> t3-dispatch UI started (pid={proc.pid}) at {url}")
                print(f"    State dir   : {core.get_state_dir()}")
                print(f"    Log file    : {logfile}")
                if not args.no_open and not _open_browser(url):
                    print(f"    Auto-open skipped; open manually: {url}")
                return
        time.sleep(0.05)

    try:
        proc.terminate()
        proc.wait(timeout=2)
    except Exception:
        try:
            proc.kill()
        except Exception:
            pass
    _remove_pidfile(pidfile, expected_pid=proc.pid)
    tail = _tail_file(logfile)
    sys.stderr.write("ERROR: Timed out waiting for t3-dispatch UI to become healthy.\n")
    if tail:
        sys.stderr.write(f"{tail}\n")
    sys.exit(1)


def _cmd_run(args):
    ui_dir = os.path.join(HERE, "ui")
    html_path = os.path.join(ui_dir, "index.html")
    if not os.path.isfile(html_path):
        sys.stderr.write(f"ERROR: Missing UI template at {html_path}\n")
        sys.exit(1)

    if not args.write_pidfile and not args.print_token and int(args.port) != 0:
        pidfile, logfile = _ui_paths()
        st = _build_status_payload(pidfile, logfile)
        if st.get("status") == "running" and int(st.get("port") or 0) == int(args.port):
            print(f"==> t3-dispatch UI already running (pid={st['pid']}) at {st['url']}", flush=True)
            if not args.no_open and not _open_browser(st["url"]):
                print(f"    Auto-open skipped; open manually: {st['url']}", flush=True)
            return

    token = secrets.token_hex(16)
    try:
        server = ThreadingHTTPServer((args.host, args.port), create_handler(token, ui_dir))
    except OSError as exc:
        if getattr(exc, "errno", None) == errno.EADDRINUSE:
            sys.stderr.write(
                f"ERROR: {args.host}:{args.port} is already in use. "
                "Try `t3-dispatch ui --port 0` (auto-select free port) or `t3-dispatch ui status`.\n"
            )
            sys.exit(1)
        raise
    actual_host, actual_port = server.server_address
    url = _format_url(actual_host, actual_port)

    if args.write_pidfile:
        _write_pidfile(args.write_pidfile, actual_host, actual_port, url, args.log_file or "")

    def _handle_sigterm(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, _handle_sigterm)

    print(f"==> t3-dispatch UI listening at {url}", flush=True)
    print(f"    State dir   : {core.get_state_dir()}", flush=True)
    print(f"    T3 settings : {core.get_t3_settings_path()} (read-only)", flush=True)
    if args.print_token:
        print(f"    CSRF token  : {token}", flush=True)

    if not args.no_open and not args.write_pidfile:
        if not _open_browser(url):
            print(f"    Auto-open skipped; open manually: {url}", flush=True)

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping t3-dispatch UI.", flush=True)
    finally:
        server.server_close()
        if args.write_pidfile:
            _remove_pidfile(args.write_pidfile, expected_pid=os.getpid())


def main(argv=None):
    parser = argparse.ArgumentParser(description="t3-dispatch Localhost Web Dashboard")
    parser.add_argument(
        "action",
        nargs="?",
        default="run",
        choices=["run", "start", "status", "stop"],
        help="Lifecycle action: start (background), status, stop, or run (default foreground)",
    )
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=7331, help="Bind port (default: 7331, use 0 for auto)")
    parser.add_argument("--no-open", action="store_true", help="Do not auto-open browser tab")
    parser.add_argument("--print-token", action="store_true", help="Print CSRF token on startup (foreground only)")
    parser.add_argument("--json", action="store_true", help="Emit JSON output (status action)")
    parser.add_argument("--write-pidfile", default="", help=argparse.SUPPRESS)
    parser.add_argument("--log-file", default="", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)

    if args.action == "start":
        _cmd_start(args)
    elif args.action == "status":
        _cmd_status(args)
    elif args.action == "stop":
        _cmd_stop(args)
    else:
        _cmd_run(args)


if __name__ == "__main__":
    main()
