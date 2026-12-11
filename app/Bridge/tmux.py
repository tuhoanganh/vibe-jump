"""Hands: the one thread that sends keys, so a press or a dialog probe never blocks core.

Every key the bridge sends goes through ~/.config/vibe-jump/answer.py, which remote-setup.sh installs and
`vibe-jump --answer` also runs. answer.py takes the pane's lock in ~/.config/vibe-jump/locks around its capture,
its key, and its clear poll, so a Telegram answer and a Mac answer to one dialog send one key between them. The
request text goes on stdin, never in an argument vector, and no output text reaches the log.
"""
from __future__ import annotations

import json
import queue
import subprocess
import sys
from pathlib import Path

import store
from model import AnswerDone, AnswerJob, AnswerRefused, AnswerSent, ProbeDone, ProbeJob

ANSWER_PY = store.BRIDGE_DIR.parent / "answer.py"
# answer.py may wait 10 s for the pane's lock, then 2 s for the dialog to clear.
ANSWER_TIMEOUT_S = 30
PROBE_TIMEOUT_S = 10
NOT_RUN = "Couldn't run the answer on this host."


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


def parse_probe(stdout: str) -> bool | None:
    try:
        reply = json.loads(stdout.strip() or "null")
    except ValueError:
        return None
    if not isinstance(reply, dict) or not isinstance(reply.get("dialog"), bool):
        return None
    return reply["dialog"]


class Hands:
    def __init__(self, jobs: "queue.Queue", inbox: "queue.Queue", path: Path = ANSWER_PY, log=None) -> None:
        self._jobs = jobs
        self._inbox = inbox
        self._path = path
        self._log = log

    def run(self) -> None:
        while True:
            job = self._jobs.get()
            if isinstance(job, AnswerJob):
                self._inbox.put(AnswerDone(job, self.answer(job)))
            elif isinstance(job, ProbeJob):
                self._inbox.put(ProbeDone(job, self.probe(job)))

    def answer(self, job: AnswerJob) -> AnswerSent | AnswerRefused:
        out = self._run([job.pane.value, job.answer.value, "--by", "telegram"], job.expect, ANSWER_TIMEOUT_S)
        return AnswerRefused(True, NOT_RUN) if out is None else parse_answer(out)

    def probe(self, job: ProbeJob) -> bool | None:
        out = self._run([job.pane.value, "--check"], "", PROBE_TIMEOUT_S)
        return None if out is None else parse_probe(out)

    def _run(self, args: list[str], stdin: str, timeout: float) -> str | None:
        if not self._path.is_file():
            if self._log is not None:
                self._log.event("hands answer.py missing")
            return None
        try:
            done = subprocess.run([sys.executable, "-I", str(self._path), *args], input=stdin,
                                  capture_output=True, text=True, timeout=timeout)
        except (OSError, subprocess.SubprocessError):
            return None
        return done.stdout
