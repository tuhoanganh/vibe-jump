#!/usr/bin/env python3
"""A stand-in for OmniRoute's usage endpoint, for live checks of VibeJump without the real router.

Usage: omniroute-stub.py --port N --mode-file PATH
The mode is read from PATH on every request: ok, 401, 403, noclaude, slow or redirect.
Only the dummy key vj-stub-key is accepted.
"""
import argparse
import json
import time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY = "vj-stub-key"
USAGE_PATH = "/api/usage/om-usage"


def iso(delta):
    moment = datetime.now(timezone.utc) + delta
    return moment.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (moment.microsecond // 1000)


def quota(used, reset):
    return {"used": used, "total": 100, "remaining": 100 - used, "resetAt": reset,
            "remainingPercentage": 100 - used, "unlimited": False}


def snapshot(provider, quotas):
    return {"connectionId": provider + "-stub", "provider": provider, "plan": None,
            "quotas": quotas, "quotaWindowThresholds": None}


def codex():
    return snapshot("codex", {"session (5h)": quota(90, iso(timedelta(hours=1)))})


def claude():
    return snapshot("claude", {
        "session (5h)": quota(40, iso(timedelta(hours=2))),
        "weekly (7d)": quota(7, iso(timedelta(days=3))),
        "weekly opus (7d)": quota(55, iso(timedelta(days=3))),
    })


def ok_body(with_claude):
    snaps = [codex(), claude()] if with_claude else [codex()]
    return {"allowed": True, "personal": None, "provider": snaps[0], "providers": snaps}


class Handler(BaseHTTPRequestHandler):
    mode_file = ""

    def mode(self):
        with open(self.mode_file) as f:
            return f.read().strip()

    def send(self, status, body=None, headers=None):
        data = json.dumps(body).encode() if body is not None else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)
        print(self.command, self.path.split("?")[0], "auth=" + self.auth, status, flush=True)

    def do_GET(self):
        header = self.headers.get("Authorization")
        self.auth = "missing" if header is None else "ok" if header == "Bearer " + KEY else "wrong"
        mode = self.mode()
        denied = {"allowed": False, "error": {"message": "stub"}}
        if mode == "403":
            return self.send(403, denied)
        if self.path.split("?")[0] != USAGE_PATH:
            return self.send(404, {"error": "not found"})
        if self.auth != "ok" or mode == "401":
            return self.send(401, denied)
        if mode == "redirect":
            return self.send(307, None, {"Location": "/elsewhere"})
        if mode == "slow":
            time.sleep(8)
        self.send(200, ok_body(mode != "noclaude"))

    def log_message(self, *args):
        pass


parser = argparse.ArgumentParser()
parser.add_argument("--port", type=int, required=True)
parser.add_argument("--mode-file", required=True)
args = parser.parse_args()
Handler.mode_file = args.mode_file
ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
