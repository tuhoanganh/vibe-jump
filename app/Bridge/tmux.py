"""Hands: the one thread that sends keys, so a press, a dialog probe, or a prompt check never blocks core.

Every key for a dialog goes through ~/.config/vibe-jump/answer.py, which remote-setup.sh installs and
`vibe-jump --answer` and `--answer-question` also run. answer.py takes the pane's lock in ~/.config/vibe-jump/locks
around its capture, its keys, and its clear poll, and refuses when another answer holds it, so a Telegram answer
and a Mac answer to one dialog never both send keys. A press runs with the screen id its ask recorded, so it keys
only that dialog. The request text and a question's answers go on stdin, never in an argument vector, and no
output text reaches the log.

A prompt check takes the same pane lock, reads the screen and the cursor, and reports whether the input box is
free. A draft is cleared with C-c, never Escape (which leaves the draft and interrupts a turn), and only when it is
the same in two reads 1 s apart, at most once per pane per 10 s.
"""
from __future__ import annotations

import fcntl
import json
import os
import queue
import subprocess
import sys
import time
from pathlib import Path

import store
from model import (AnswerDone, AnswerJob, AnswerOutcome, AnswerRefused, AnswerSent, AnswerUnknown, PaneId, ProbeDone,
                   ProbeJob, PromptDone, PromptJob, QuestionJob)
from prompts import Box, BoxKind, Outcome, classify_box

ANSWER_PY = store.BRIDGE_DIR.parent / "answer.py"
# answer.py polls 2 s for the dialog to clear and gives its notice 2 s.
ANSWER_TIMEOUT_S = 15
# A question's key script waits up to 3 s for each screen it expects.
QUESTION_TIMEOUT_S = 90
PROBE_TIMEOUT_S = 10
NOT_RUN = "Couldn't run the answer on this host."
STALE = "That press waited too long, so nothing was sent."
LOCKS = store.BRIDGE_DIR.parent / "locks"
# answer.py's quiet window: no key lands within 2 s of the pane's last key.
QUIET_S = 2.0
DRAFT_GAP_S = 1.0
CLEAR_EVERY_S = 10.0
TMUX_TIMEOUT_S = 5
_HELD = {BoxKind.EMPTY: Outcome.READY, BoxKind.DRAFT: Outcome.HELD_DRAFT, BoxKind.DIALOG: Outcome.HELD_DIALOG,
         BoxKind.BUSY: Outcome.HELD_BUSY, BoxKind.UNKNOWN: Outcome.HELD_UNKNOWN}


def pane_lock(pane: PaneId, locks: Path = LOCKS) -> int | None:
    """The lock answer.py takes for this pane, or None while an answer holds it or keyed the pane within QUIET_S.
    The file holds the time of the pane's last key."""
    locks.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(locks / f"pane-{pane.value[1:]}.lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None
    try:
        last = float(os.pread(fd, 32, 0))
    except ValueError:
        last = 0.0
    # The stamp is rounded to the millisecond, so a read right after it can come out a hair negative.
    if -1.0 <= time.time() - last < QUIET_S:
        os.close(fd)
        return None
    return fd


def _stamp(fd: int) -> None:
    os.ftruncate(fd, 0)
    os.pwrite(fd, b"%.3f" % time.time(), 0)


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
    def __init__(self, jobs: "queue.Queue", inbox: "queue.Queue", path: Path = ANSWER_PY, log=None,
                 locks: Path = LOCKS, sleep=time.sleep, clock=time.monotonic) -> None:
        self._jobs = jobs
        self._inbox = inbox
        self._path = path
        self._log = log
        self._locks = locks
        self._sleep = sleep
        self._clock = clock
        self._cleared: dict[str, float] = {}

    def run(self) -> None:
        while True:
            self._inbox.put(self.do(self._jobs.get()))

    def do(self, job: AnswerJob | QuestionJob | ProbeJob | PromptJob) -> AnswerDone | ProbeDone | PromptDone:
        """Every job gets its result, so no ask waits on a press forever and no prompt waits on a check."""
        try:
            if isinstance(job, AnswerJob):
                return AnswerDone(job, self.answer(job))
            if isinstance(job, QuestionJob):
                return AnswerDone(job, self.question(job))
            if isinstance(job, PromptJob):
                return PromptDone(job, self.prompt(job))
            return ProbeDone(job, *self.probe(job))
        except Exception:
            self._event("hands failed")
            if isinstance(job, PromptJob):
                return PromptDone(job, Outcome.HELD_UNKNOWN)
            return ProbeDone(job, None) if isinstance(job, ProbeJob) else AnswerDone(job, AnswerUnknown())

    def prompt(self, job: PromptJob) -> Outcome:
        """READY when the box is free. A lock another answer holds means a dialog is being answered."""
        fd = pane_lock(job.pane, self._locks)
        if fd is None:
            return Outcome.HELD_DIALOG
        try:
            box = self._box(job.pane)
            if box.kind is BoxKind.DRAFT:
                self._sleep(DRAFT_GAP_S)
                again = self._box(job.pane)
                last = self._cleared.get(job.pane.value)
                if again == box and (last is None or self._clock() - last >= CLEAR_EVERY_S):
                    if self._tmux("send-keys", "-t", job.pane.value, "C-c") is None:
                        return Outcome.HELD_UNKNOWN
                    _stamp(fd)
                    self._cleared[job.pane.value] = self._clock()
                    self._event("hands prompt cleared")
                    return Outcome.HELD_CLEARED
                box = again
            return _HELD[box.kind]
        finally:
            os.close(fd)

    def _box(self, pane: PaneId) -> Box:
        """One tmux call reads the cursor and the screen together, so the two cannot come from different draws."""
        out = self._tmux("display-message", "-p", "-t", pane.value, "#{cursor_x} #{cursor_y}", ";",
                         "capture-pane", "-p", "-e", "-t", pane.value)
        head, _, screen = (out or "").partition("\n")
        try:
            x, y = (int(part) for part in head.split())
        except ValueError:
            return Box(BoxKind.UNKNOWN)
        return classify_box(screen, x, y)

    def _tmux(self, *args: str) -> str | None:
        try:
            done = subprocess.run(["tmux", *args], capture_output=True, encoding="utf-8", errors="replace",
                                  timeout=TMUX_TIMEOUT_S)
        except (OSError, subprocess.SubprocessError):
            return None
        return done.stdout if done.returncode == 0 else None

    def answer(self, job: AnswerJob) -> AnswerOutcome:
        return self._answer(job.deadline, [job.pane.value, job.answer.value, "--screen", job.screen], job.expect,
                            ANSWER_TIMEOUT_S)

    def question(self, job: QuestionJob) -> AnswerOutcome:
        return self._answer(job.deadline, [job.pane.value, "question", "--screen", job.screen], job.request,
                            QUESTION_TIMEOUT_S)

    def _answer(self, deadline: float, args: list[str], stdin: str, timeout: float) -> AnswerOutcome:
        if time.time() > deadline:
            return AnswerRefused(True, STALE)
        try:
            out = self._run(args, stdin, timeout)
        except subprocess.TimeoutExpired:
            self._event("hands answer timeout")
            return AnswerUnknown()
        return AnswerRefused(True, NOT_RUN) if out is None else parse_answer(out)

    def probe(self, job: ProbeJob) -> tuple[bool | None, str | None]:
        args = [job.pane.value, "question", "--check"] if job.question else [job.pane.value, "--check"]
        try:
            out = self._run(args, job.expect, PROBE_TIMEOUT_S)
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
