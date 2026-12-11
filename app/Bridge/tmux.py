"""Hands: the one thread that sends keys, so a press or a dialog probe never blocks core.

Every key the bridge sends goes through ~/.config/vibe-jump/answer.py, which remote-setup.sh installs and
`vibe-jump --answer` also runs. answer.py takes the pane's lock in ~/.config/vibe-jump/locks around its capture,
its key, and its clear poll, and refuses when another answer holds it, so a Telegram answer and a Mac answer to
one dialog send one key between them. A press runs with the screen id its ask recorded, so it keys only that
dialog. The request text goes on stdin, never in an argument vector, and no output text reaches the log.
"""
from __future__ import annotations

import json
import queue
import subprocess
import sys
import time
from pathlib import Path

import store
from model import (AnswerDone, AnswerJob, AnswerOutcome, AnswerRefused, AnswerSent, AnswerUnknown, ProbeDone,
                   ProbeJob)

ANSWER_PY = store.BRIDGE_DIR.parent / "answer.py"
# answer.py polls 2 s for the dialog to clear and gives its notice 2 s.
ANSWER_TIMEOUT_S = 15
PROBE_TIMEOUT_S = 10
NOT_RUN = "Couldn't run the answer on this host."
STALE = "That press waited too long, so nothing was sent."


def parse_answer(stdout: str) -> AnswerSent | AnswerRefused:
    """answer.py's last output line, parsed at the boundary. Anything unreadable counts as no key sent."""
    lines = [line for line in stdout.splitlines() if line.strip()]
    try:
        reply = json.loads(lines[-1]) if lines else None
    except ValueError:
        reply = None
    if not isinstance(reply, dict) or not isinstance(reply.get("ok"), bool):
        return AnswerRefused(True, NOT_RUN)
    if reply["ok"]:
        return AnswerSent(reply.get("cleared") is True)
    error = reply.get("error")
    return AnswerRefused(reply.get("dialog") is not False, error if isinstance(error, str) else NOT_RUN)


def parse_probe(stdout: str) -> tuple[bool | None, str | None]:
    try:
        reply = json.loads(stdout.strip() or "null")
    except ValueError:
        return None, None
    if not isinstance(reply, dict) or not isinstance(reply.get("dialog"), bool):
        return None, None
    screen = reply.get("screen")
    return reply["dialog"], screen if reply["dialog"] and isinstance(screen, str) else None


class Hands:
    def __init__(self, jobs: "queue.Queue", inbox: "queue.Queue", path: Path = ANSWER_PY, log=None) -> None:
        self._jobs = jobs
        self._inbox = inbox
        self._path = path
        self._log = log

    def run(self) -> None:
        while True:
            self._inbox.put(self.do(self._jobs.get()))

    def do(self, job: AnswerJob | ProbeJob) -> AnswerDone | ProbeDone:
        """Every job gets its result, so no ask waits on a press forever."""
        try:
            if isinstance(job, AnswerJob):
                return AnswerDone(job, self.answer(job))
            return ProbeDone(job, *self.probe(job))
        except Exception:
            self._event("hands failed")
            return AnswerDone(job, AnswerUnknown()) if isinstance(job, AnswerJob) else ProbeDone(job, None)

    def answer(self, job: AnswerJob) -> AnswerOutcome:
        if time.time() > job.deadline:
            return AnswerRefused(True, STALE)
        args = [job.pane.value, job.answer.value, "--by", "telegram", "--screen", job.screen]
        try:
            out = self._run(args, job.expect, ANSWER_TIMEOUT_S)
        except subprocess.TimeoutExpired:
            self._event("hands answer timeout")
            return AnswerUnknown()
        return AnswerRefused(True, NOT_RUN) if out is None else parse_answer(out)

    def probe(self, job: ProbeJob) -> tuple[bool | None, str | None]:
        try:
            out = self._run([job.pane.value, "--check"], job.expect, PROBE_TIMEOUT_S)
        except subprocess.TimeoutExpired:
            return None, None
        return (None, None) if out is None else parse_probe(out)

    def _run(self, args: list[str], stdin: str, timeout: float) -> str | None:
        """answer.py's output, or None when it could not start. A timeout raises, since a key may be out."""
        if not self._path.is_file():
            self._event("hands answer.py missing")
            return None
        try:
            done = subprocess.run([sys.executable, "-I", str(self._path), *args], input=stdin, capture_output=True,
                                  encoding="utf-8", errors="replace", timeout=timeout)
        except OSError:
            return None
        return done.stdout

    def _event(self, name: str) -> None:
        if self._log is not None:
            self._log.event(name)
