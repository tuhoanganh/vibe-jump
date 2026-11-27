#!/usr/bin/env python3
"""A stand-in for OmniRoute's usage endpoint, for live checks of VibeJump without the real router.

Usage: omniroute-stub.py --port N --mode-file PATH
The mode is read from PATH on every request: ok, multi, multi-missing, empty, 401, 403, noclaude, slow or redirect.
multi-missing is multi without the Claude Team account, so switching from multi to it shows a greyed row.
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


def count_quota(used, total):
    return {"used": used, "total": total, "resetAt": None, "unlimited": False}


def unlimited_quota():
    return {"used": 0, "total": 100, "resetAt": None, "unlimited": True}


def personal():
    return {"enabled": True, "dailyLimitUsd": 10, "weeklyLimitUsd": 50, "dailySpentUsd": 3.2, "weeklySpentUsd": 41,
            "dailyResetAtIso": iso(timedelta(hours=4)), "weeklyResetAtIso": iso(timedelta(days=3, hours=2)),
            "dailyExceeded": False, "weeklyExceeded": False}


def multi_body(with_team=True):
    """This key's spend limit and seven connections: a Limited Claude Max with a routing cutoff, a Claude Pro
    whose session OmniRoute could not read, Codex, an Anthropic API key, OpenRouter with a balance, and Claude Team."""
    soon, week = iso(timedelta(hours=2, minutes=13)), iso(timedelta(days=3, hours=4))
    snaps = [
        {"connectionId": "stub-claude-c1a0", "provider": "claude", "plan": "max_20x", "quotaWindowThresholds": None, "quotas": {
            "session (5h)": quota(40, soon),
            "weekly (7d)": quota(7, week),
        }},
        {"connectionId": "stub-claude-77be", "provider": "claude", "plan": "default_claude_max_20x",
         "quotaWindowThresholds": {"session (5h)": 10}, "quotas": {
            "session (5h)": dict(quota(96, soon), claudeQuota={"kind": "session", "active": True, "severity": "critical"}),
            "weekly (7d)": quota(50, week),
        }},
        {"connectionId": "stub-claude-9d21", "provider": "claude", "plan": "pro", "quotaWindowThresholds": None, "quotas": {
            "session (5h)": dict(count_quota(0, 100), resetAt=soon, fractionReported=False),
            "weekly (7d)": quota(30, iso(timedelta(days=5))),
        }},
        {"connectionId": "stub-codex-e403", "provider": "codex", "plan": "plus", "quotaWindowThresholds": None, "quotas": {
            "session": dict(count_quota(90, 100), resetAt=iso(timedelta(minutes=41))),
            "weekly": dict(count_quota(10, 100), resetAt=week),
            "code_review_weekly": count_quota(1, 4),
            "reserve_credits": count_quota(1, 2),
        }},
        {"connectionId": "stub-anthropic-a1f0", "provider": "anthropic", "plan": "API key", "quotaWindowThresholds": None, "quotas": {
            "requests": count_quota(30, 100),
            "input_tokens": count_quota(40000, 100000),
            "output_tokens": unlimited_quota(),
            "tokens": count_quota(0, 0),
        }},
        {"connectionId": "stub-openrouter-0r55", "provider": "openrouter", "plan": "OpenRouter (Free Tier)", "quotaWindowThresholds": None, "quotas": {
            "credits": {"used": 0, "total": 0, "remaining": 8.4, "resetAt": None, "unlimited": True, "currency": "USD", "displayName": "Credits"},
            "free_daily": dict(count_quota(5, 50), resetAt=iso(timedelta(hours=9))),
        }},
    ]
    if with_team:
        snaps.append({"connectionId": "stub-claude-t3am", "provider": "claude", "plan": "team", "quotaWindowThresholds": None,
                      "quotas": {"session (5h)": quota(20, soon), "weekly (7d)": quota(15, week)}})
    return {"allowed": True, "personal": personal(), "provider": snaps[0], "providers": snaps}


def empty_body():
    """What OmniRoute 3.8.55 sends a key without the self:account-quota scope."""
    return {"allowed": True, "personal": personal(), "provider": None, "providers": []}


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
        if mode in ("multi", "multi-missing"):
            return self.send(200, multi_body(with_team=mode == "multi"))
        if mode == "empty":
            return self.send(200, empty_body())
        self.send(200, ok_body(mode != "noclaude"))

    def log_message(self, *args):
        pass


parser = argparse.ArgumentParser()
parser.add_argument("--port", type=int, required=True)
parser.add_argument("--mode-file", required=True)
args = parser.parse_args()
Handler.mode_file = args.mode_file
ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
