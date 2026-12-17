#!/usr/bin/env python3
"""Zero-dependency localhost Web Dashboard server for `t3-dispatch ui`.

Binds strictly to 127.0.0.1 by default and protects all mutating POST endpoints
with a per-process cryptographic X-T3-Token header to block cross-origin CSRF / DNS rebinding.
"""

import argparse
import json
import os
import secrets
import subprocess
import sys
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import t3_dispatch_core as core  # noqa: E402


def create_handler(csrf_token, html_template_path):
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

            if parsed.path == "/api/state":
                try:
                    reg = core.build_registered_models_catalog()
                    self._send_json(200, {"ok": True, "data": reg})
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
                    res = core.set_instance_subscription(
                        instance_id=str(body.get("instance_id") or "").strip(),
                        tier=str(body.get("subscription_tier") or body.get("tier") or "").strip(),
                    )
                    self._send_json(200, {"ok": True, **res})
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


def main(argv=None):
    parser = argparse.ArgumentParser(description="t3-dispatch Localhost Web Dashboard")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=7331, help="Bind port (default: 7331, use 0 for auto)")
    parser.add_argument("--no-open", action="store_true", help="Do not auto-open browser tab")
    parser.add_argument("--print-token", action="store_true", help="Print CSRF token on startup (for tests)")
    args = parser.parse_args(argv)

    html_path = os.path.join(HERE, "ui_index.html")
    if not os.path.isfile(html_path):
        sys.stderr.write(f"ERROR: Missing UI template at {html_path}\n")
        sys.exit(1)

    token = secrets.token_hex(16)
    server = ThreadingHTTPServer((args.host, args.port), create_handler(token, html_path))
    actual_host, actual_port = server.server_address
    url = f"http://{actual_host}:{actual_port}"

    print(f"==> t3-dispatch UI listening at {url}", flush=True)
    print(f"    State dir   : {core.get_state_dir()}", flush=True)
    print(f"    T3 settings : {core.get_t3_settings_path()} (read-only)", flush=True)
    if args.print_token:
        print(f"    CSRF token  : {token}", flush=True)

    if not args.no_open:
        try:
            webbrowser.open(url)
        except Exception:
            pass

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping t3-dispatch UI.")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
