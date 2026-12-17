"""Hands: the one thread that sends keys, so a press, a dialog probe, or a prompt check never blocks core.

Every key for a dialog goes through ~/.config/vibe-jump/answer.py, which remote-setup.sh installs and
`vibe-jump --answer` and `--answer-question` also run. answer.py takes the pane's lock in ~/.config/vibe-jump/locks
around its capture, its keys, and its clear poll, and refuses when another answer holds it, so a Telegram answer
and a Local Machine answer to one dialog never both send keys. A press runs with the screen id its ask recorded, so it keys
only that dialog. The request text and a question's answers go on stdin, never in an argument vector, and no
output text reaches the log.

A prompt takes the same pane lock, reads the screen and the cursor, and is typed only into an input box that reads
empty, still under the lock: each line goes through a named tmux buffer loaded from stdin and pasted without -p,
a backslash then Enter joins the lines, and one Enter submits (S0.4b). A draft is cleared with C-c, never Escape (which
leaves the draft and interrupts a turn), and only when it is the same in two reads 1 s apart, at most once per pane
per 10 s; the prompt then goes on the next check.
"""
from __future__ import annotations

import enum
import fcntl
import json
import os
import queue
import secrets
import subprocess
import sys
import time
from pathlib import Path

import commands
import store
from model import (AnswerDone, AnswerJob, AnswerOutcome, AnswerRefused, AnswerSent, AnswerUnknown, KeyDone, KeyJob,
                   KillDone, KillJob, NowDone, NowJob, PaneId, ProbeDone, ProbeJob, PromptDone, PromptJob,
                   QuestionJob, ScreenDone, ScreenJob)
from prompts import Box, BoxKind, Outcome, _cells, classify_box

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
# Claude redraws its footer this soon after a key.
ESC_SETTLE_S = 0.3
# The busy /now submit. False falls back to plain Enter, read at Claude's next tool boundary.
NOW_SEND_NOW = True
TMUX_TIMEOUT_S = 5
SETTINGS = Path.home() / ".claude" / "settings.json"
_HELD = {BoxKind.DRAFT: Outcome.HELD_DRAFT, BoxKind.DIALOG: Outcome.HELD_DIALOG, BoxKind.BUSY: Outcome.HELD_BUSY,
         BoxKind.UNKNOWN: Outcome.HELD_UNKNOWN, BoxKind.NORMAL: Outcome.HELD_NORMAL}


class Locked(enum.Enum):
    """Why the pane lock was not taken: another answer holds it, or a key went in less than QUIET_S ago."""
    HELD = "held"
    QUIET = "quiet"


def pane_lock(pane: PaneId, locks: Path = LOCKS, quiet: bool = True) -> int | Locked:
    """The lock answer.py takes for this pane. The file holds the time of the pane's last key."""
    locks.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(locks / f"pane-{pane.value[1:]}.lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return Locked.HELD
    try:
        last = float(os.pread(fd, 32, 0))
    except (ValueError, OSError):
        last = 0.0
    # The stamp is rounded to the millisecond, so a read right after it can come out a hair negative.
    if quiet and -1.0 <= time.time() - last < QUIET_S:
        os.close(fd)
        return Locked.QUIET
    return fd


def vim_mode(path: Path = SETTINGS) -> bool:
    """Whether Claude's editorMode is vim. A settings file that exists but can't be read counts as vim, which only
    holds prompts."""
    try:
        settings = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return False
    except (OSError, ValueError):
        return True
    return isinstance(settings, dict) and settings.get("editorMode") == "vim"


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
                 locks: Path = LOCKS, sleep=time.sleep, clock=time.monotonic, settings: Path = SETTINGS) -> None:
        self._jobs = jobs
        self._inbox = inbox
        self._path = path
        self._log = log
        self._locks = locks
        self._sleep = sleep
        self._clock = clock
        self._settings = settings
        self._cleared: dict[str, float] = {}

    def run(self) -> None:
        while True:
            self._inbox.put(self.do(self._jobs.get()))

    def do(self, job: AnswerJob | QuestionJob | ProbeJob | PromptJob | ScreenJob | KeyJob | KillJob | NowJob):
        """Every job gets its result, so no ask waits on a press forever and no prompt waits on a delivery."""
        try:
            if isinstance(job, AnswerJob):
                return AnswerDone(job, self.answer(job))
            if isinstance(job, QuestionJob):
                return AnswerDone(job, self.question(job))
            if isinstance(job, PromptJob):
                return PromptDone(job, self.prompt(job))
            if isinstance(job, NowJob):
                return NowDone(job, self.now(job))
            if isinstance(job, ScreenJob):
                return ScreenDone(job, self.screen(job))
            if isinstance(job, KeyJob):
                return KeyDone(job, self.key(job))
            if isinstance(job, KillJob):
                return KillDone(job, self.kill(job))
            return ProbeDone(job, *self.probe(job))
        except Exception:
            self._event("hands failed")
            # The prompt may already be typed, and a retry would type it twice.
            if isinstance(job, PromptJob):
                return PromptDone(job, Outcome.FAILED)
            if isinstance(job, NowJob):
                return NowDone(job, commands.NowOutcome.PARTIAL)
            if isinstance(job, ScreenJob):
                return ScreenDone(job, None)
            if isinstance(job, KeyJob):
                return KeyDone(job, "failed")
            if isinstance(job, KillJob):
                return KillDone(job, "failed")
            return ProbeDone(job, None) if isinstance(job, ProbeJob) else AnswerDone(job, AnswerUnknown())

    def screen(self, job: ScreenJob) -> str | None:
        """One tmux call reads the pane size and the visible styled screen, then renders it for Telegram."""
        out = self._tmux("display-message", "-p", "-t", job.pane.value, "#{pane_width} #{pane_height}", ";",
                         "capture-pane", "-p", "-e", "-t", job.pane.value)
        if out is None:
            return None
        head, _, screen = out.partition("\n")
        try:
            width, height = (int(part) for part in head.split())
        except ValueError:
            return None
        return commands.render_screen([_cells(line) for line in screen.split("\n")], width, height)

    def key(self, job: KeyJob) -> str:
        """One allowlisted key. quiet=False skips the 2 s quiet window; a held lock still means an answer
        is being typed. In vim mode an Escape that leaves an idle box in normal mode is followed by `i`: Telegram
        has no key to leave normal mode, and every prompt waits while the box is in it."""
        fd = pane_lock(job.pane, self._locks, quiet=False)
        if fd is Locked.HELD:
            return "busy"
        try:
            sent = self._tmux("send-keys", "-t", job.pane.value, job.key.tmux) is not None
            if sent:
                _stamp(fd)
                if job.key is commands.CommandKey.ESC:
                    self._sleep(ESC_SETTLE_S)
                    if self._box(job.pane).kind is BoxKind.NORMAL \
                            and self._tmux("send-keys", "-t", job.pane.value, "-l", "i") is not None:
                        _stamp(fd)
                        self._event("hands key insert")
            return "sent" if sent else "failed"
        finally:
            os.close(fd)

    def kill(self, job: KillJob) -> str:
        """Kill only a pane whose current command is claude, whatever its tmux session name."""
        out = self._tmux("display-message", "-p", "-t", job.pane.value, "#{pane_current_command} #{session_name}")
        if out is None:
            return "failed"
        command = out.strip().partition(" ")[0]
        if command != "claude":
            return "refused"
        return "killed" if self._tmux("kill-pane", "-t", job.pane.value) is not None else "failed"

    def prompt(self, job: PromptJob) -> Outcome:
        """Types the prompt when the box reads empty under the pane lock. A lock another answer holds means a
        dialog is being answered."""
        fd = pane_lock(job.pane, self._locks)
        if fd is Locked.HELD:
            return Outcome.HELD_DIALOG
        if fd is Locked.QUIET:
            return Outcome.HELD_QUIET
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
            if box.kind is not BoxKind.EMPTY:
                return _HELD[box.kind]
            typed = self._type(job.pane, job.lines) == "sent"
            _stamp(fd)
            return Outcome.DELIVERED if typed else Outcome.FAILED
        finally:
            os.close(fd)

    def now(self, job: NowJob) -> commands.NowOutcome:
        """One /now attempt: busy box included, no quiet window, no draft clear, one submit key set by box.busy."""
        fd = pane_lock(job.pane, self._locks, quiet=False)
        if fd is Locked.HELD:
            return commands.NowOutcome.ANSWER_BUSY
        try:
            box = self._box(job.pane, busy_ok=True)
            if box.kind is BoxKind.DRAFT:
                return commands.NowOutcome.DRAFT
            if box.kind is BoxKind.DIALOG:
                return commands.NowOutcome.DIALOG
            if box.kind is BoxKind.NORMAL:
                return commands.NowOutcome.NORMAL
            if box.kind is not BoxKind.EMPTY:
                return commands.NowOutcome.UNKNOWN
            submit = commands.NowKey.submit(box.busy, NOW_SEND_NOW)
            result = self._type(job.pane, job.lines, submit=submit, now=True)
            _stamp(fd)
            if result == "sent":
                return commands.NowOutcome.DELIVERED_BUSY if box.busy else commands.NowOutcome.DELIVERED_IDLE
            return commands.NowOutcome.PARTIAL if result == "partial" else commands.NowOutcome.FAILED
        finally:
            os.close(fd)

    def _type(self, pane: PaneId, lines: tuple[str, ...], submit: tuple[str, ...] = ("Enter",),
              now: bool = False) -> str:
        """S0.4b: each line through its own buffer, a backslash then Enter between lines, the submit keys at the
        end. A failure after the first key clears what went in with C-c, since the box was empty before, unless
        now: C-c would end the running turn, so the outcome is partial instead. Each Enter waits for a read that
        shows no dialog and no working turn, because Enter on a dialog picks its first option; a /now skips the
        busy check."""
        reached = False
        for index, line in enumerate(lines):
            if line:
                if not self._paste(pane, line):
                    break
                reached = True
            last = index == len(lines) - 1
            if not last:
                if self._tmux("send-keys", "-t", pane.value, "-l", "\\") is None:
                    break
                reached = True
            kind = self._box(pane, busy_ok=now).kind
            if kind is BoxKind.DIALOG or (kind is BoxKind.BUSY and not now):
                self._event("hands prompt stopped before enter")
                return "partial" if now and reached else "failed"
            if last:
                for key in submit:
                    if self._tmux("send-keys", "-t", pane.value, key) is None:
                        self._event("hands prompt failed")
                        return "partial" if now and reached else "failed"
                    reached = True
                return "sent"
            if self._tmux("send-keys", "-t", pane.value, "Enter") is None:
                break
        if reached:
            if now:
                self._event("hands prompt partial")
                return "partial"
            self._tmux("send-keys", "-t", pane.value, "C-c")
        self._event("hands prompt failed")
        return "partial" if now and reached else "failed"

    def _paste(self, pane: PaneId, line: str) -> bool:
        """The line reaches tmux on stdin and lives in a buffer only this paste uses, which -d deletes."""
        name = f"vj-prompt-{os.getpid()}-{secrets.token_hex(4)}"
        if self._tmux("load-buffer", "-b", name, "-", stdin=line) is None:
            return False
        if self._tmux("paste-buffer", "-d", "-b", name, "-t", pane.value) is None:
            self._tmux("delete-buffer", "-b", name)
            return False
        return True

    def _box(self, pane: PaneId, busy_ok: bool = False) -> Box:
        """One tmux call reads the cursor and the screen together, so the two cannot come from different draws."""
        out = self._tmux("display-message", "-p", "-t", pane.value, "#{cursor_x} #{cursor_y}", ";",
                         "capture-pane", "-p", "-e", "-t", pane.value)
        head, _, screen = (out or "").partition("\n")
        try:
            x, y = (int(part) for part in head.split())
        except ValueError:
            return Box(BoxKind.UNKNOWN)
        return classify_box(screen, x, y, vim=vim_mode(self._settings), busy_ok=busy_ok)

    def _tmux(self, *args: str, stdin: str | None = None) -> str | None:
        try:
            done = subprocess.run(["tmux", *args], input=stdin, capture_output=True, encoding="utf-8",
                                  errors="replace", timeout=TMUX_TIMEOUT_S)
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
