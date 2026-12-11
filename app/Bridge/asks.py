"""Pane permission asks: one Telegram message per permission dialog on this VM, answered from its buttons.

Mirrors the Mac's TelegramAsks (TelegramAsk.swift) on a pane route, and app/Tests/bridge-golden/asks holds the
text, the buttons, the confirm step, and the endings to the Swift output. A press spends its keyboard's token, so
a repeat or stale tap never runs answer.py twice.

An ask ends one of four ways: answer.py's notice names who answered ("Answered on Mac: Allow Once"), the
bridge's own answer.py run reports a cleared dialog ("Answered in Telegram: Deny"), the dialog leaves with no
notice inside NOTICE_GRACE_S or two probes miss it ("Answered in the terminal"), or its session or pane ends
("No longer pending"). Pure and in memory: core sends the ops and runs the jobs, and a restart forgets every ask.
"""
from __future__ import annotations

import hashlib
import os
import re
from dataclasses import dataclass
from typing import Callable

from model import (AnswerRefused, AnswerSent, EditAsk, Ok, PaneAnswer, PaneId, PostAsk, ProbeJob, SessionId,
                   ToolCall)

LIMIT = 1000
# A notice comes from answer.py within about a second of its key; a dialog that leaves without one waits this
# long before it reads "Answered in the terminal".
NOTICE_GRACE_S = 3.0
PROBE_S = 15.0
PROBE_MISSES = 2

ANSWERS = (PaneAnswer.DENY, PaneAnswer.ALLOW_ONCE, PaneAnswer.ALWAYS_ALLOW, PaneAnswer.AUTO_MODE)
ANSWER_BUTTONS = tuple(("answer", answer) for answer in ANSWERS)
LABELS = {
    PaneAnswer.DENY: "Deny",
    PaneAnswer.ALLOW_ONCE: "Allow Once",
    PaneAnswer.ALWAYS_ALLOW: "Always Allow",
    PaneAnswer.AUTO_MODE: "Auto Mode",
}
PRIMARY = {"Bash": "command", "Edit": "file_path", "Write": "file_path", "Read": "file_path",
           "NotebookEdit": "file_path", "WebFetch": "url", "Grep": "pattern", "Glob": "pattern"}
FILE_TOOLS = frozenset({"Edit", "Write", "NotebookEdit", "Read"})
STILL_SHOWN = "The key was sent, but Claude still shows the prompt."

TERMINAL = "Answered in the terminal"
GONE = "No longer pending"


def _input(tool: ToolCall) -> dict:
    return tool.input if isinstance(tool.input, dict) else {}


def _text(tool: ToolCall, key: str) -> str | None:
    value = _input(tool).get(key)
    if not isinstance(value, str):
        return None
    trimmed = value.strip()
    return trimmed or None


def tool_line(tool: ToolCall) -> str:
    """ToolPreview.line: the tool's main string field, else its first string field by key, on one line."""
    fields = _input(tool)
    key = PRIMARY.get(tool.name)
    value = fields.get(key) if key is not None else None
    if not isinstance(value, str):
        value = next((fields[name] for name in sorted(fields) if isinstance(fields[name], str)), "")
    return " ".join(value.split())[:400]


def expect(tool: ToolCall) -> str:
    """What answer.py must find in the dialog: the command, or a file's name, which the dialog shows relative."""
    path = _text(tool, "file_path") if tool.name in FILE_TOOLS else None
    return _last_component(path) if path is not None else tool_line(tool)


def _last_component(path: str) -> str:
    stripped = path.rstrip("/")
    if not stripped:
        return "/"
    return stripped.rsplit("/", 1)[-1]


def excerpt(tool: ToolCall) -> str | None:
    fields = _input(tool)

    def lines(key: str, mark: str) -> list[str]:
        value = fields.get(key)
        return [mark + line for line in value.split("\n")] if isinstance(value, str) else []

    if tool.name == "Edit":
        diff = lines("old_string", "- ") + lines("new_string", "+ ")
    elif tool.name == "Write":
        diff = lines("content", "+ ")
    else:
        diff = []
    return "\n".join(diff) if diff else None


def html(tool: ToolCall) -> str:
    """The tool title, its code line, and for Edit and Write a diff excerpt, cut to LIMIT visible characters."""
    left = LIMIT

    def take(text: str) -> str:
        nonlocal left
        kept = text if len(text) <= left else text[:left - 1] + "…"
        left -= len(kept) + 1
        return kept

    out = "<b>" + escape(take("🔐 " + (_text(tool, "description") or tool.name))) + "</b>"
    for block in (tool_line(tool), excerpt(tool)):
        if block and left > 1:
            out += "\n<pre>" + escape(take(block)) + "</pre>"
    return out


def escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def closing(text: str, outcome: str) -> str:
    return text + "\n\n" + escape(outcome)


def answered(by: str, answer: PaneAnswer) -> str:
    place = "Answered on Mac" if by == "mac" else "Answered in Telegram"
    return f"{place}: {LABELS[answer]}"


def fingerprint(request: str) -> str:
    """answer.py's notice names its request by this value, never by its text."""
    key = re.sub(r"\s+", "", request)[:160]
    return hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]


@dataclass(frozen=True)
class Grant:
    """The keyboard on screen. Each button is ("answer" | "confirm" | "back", PaneAnswer | None)."""
    token: str
    buttons: tuple

    def keyboard(self) -> tuple:
        keys = [(_label(button), f"ask:{self.token}:{index}") for index, button in enumerate(self.buttons)]
        return tuple(tuple(keys[start:start + 2]) for start in range(0, len(keys), 2))


def _label(button: tuple) -> str:
    kind, answer = button
    if kind == "back":
        return "Back"
    return ("Confirm " if kind == "confirm" else "") + LABELS[answer]


@dataclass(frozen=True)
class Open:
    grant: Grant


@dataclass(frozen=True)
class Answering:
    answer: PaneAnswer


@dataclass(frozen=True)
class Cleared:
    """The dialog left the pane and no notice has said who answered."""
    since: float


@dataclass(frozen=True)
class Ended:
    outcome: str


@dataclass
class Ask:
    id: int
    session_id: SessionId
    pane: PaneId
    html: str
    expect: str
    state: Open | Answering | Cleared | Ended
    message_id: int | None = None
    posting: bool = False
    editing: bool = False
    dead: bool = False
    shown: tuple | None = None
    misses: int = 0
    next_probe: float = 0.0
    probing: bool = False


@dataclass(frozen=True)
class PressReply:
    text: str


@dataclass(frozen=True)
class PressRun:
    ask: int
    pane: PaneId
    answer: PaneAnswer
    expect: str


class Asks:
    def __init__(self, token: Callable[[], str] | None = None) -> None:
        self._token = token or (lambda: os.urandom(8).hex())
        self.asks: dict[int, Ask] = {}
        self.next_id = 1
        self.spent: set[str] = set()
        # Sessions whose newest ask was answered, while the reducer may still say it waits (a deny leaves
        # the phase until the next prompt).
        self.answered_sessions: set[SessionId] = set()

    def raise_ask(self, session_id: SessionId, pane: PaneId, tool: ToolCall, now: float) -> Ask:
        """A new dialog means any older one of the session was answered somewhere."""
        self.left(session_id, now)
        ask = Ask(self.next_id, session_id, pane, html(tool), expect(tool), Open(self._grant(ANSWER_BUTTONS)),
                  next_probe=now + PROBE_S)
        self.asks[ask.id] = ask
        self.next_id += 1
        return ask

    def requested(self, session_id: SessionId) -> None:
        """Any new PermissionRequest, a question or a plan too, waits until something answers it."""
        self.answered_sessions.discard(session_id)

    def left(self, session_id: SessionId, now: float) -> None:
        for ask in self._of(session_id):
            if isinstance(ask.state, Open):
                ask.state = Cleared(now)

    def gone(self, session_id: SessionId) -> None:
        for ask in self._of(session_id):
            if not isinstance(ask.state, Ended):
                ask.state = Ended(GONE)

    def pending(self, session_id: SessionId) -> bool:
        return any(not isinstance(ask.state, Ended) for ask in self._of(session_id))

    def notice(self, pane: PaneId, answer: PaneAnswer, by: str, request: str) -> Ask | None:
        """answer.py's notice ends the oldest unended ask on that pane whose request matches."""
        for ask in sorted(self.asks.values(), key=lambda a: a.id):
            if ask.pane == pane and not isinstance(ask.state, Ended) and fingerprint(ask.expect) == request:
                self._end(ask, answered(by, answer))
                return ask
        return None

    def press(self, token: str, index: int) -> PressReply | PressRun:
        if token in self.spent:
            return PressReply("already answered")
        ask = next((a for a in self.asks.values() if isinstance(a.state, Open) and a.state.grant.token == token), None)
        if ask is None or not 0 <= index < len(ask.state.grant.buttons):
            return PressReply("expired")
        kind, answer = ask.state.grant.buttons[index]
        self.spent.add(token)
        if kind == "answer" and answer is PaneAnswer.AUTO_MODE:
            ask.state = Open(self._grant((("confirm", answer), ("back", None))))
            return PressReply(f"Tap Confirm to {LABELS[answer]}")
        if kind == "back":
            ask.state = Open(self._grant(ANSWER_BUTTONS))
            return PressReply("")
        ask.state = Answering(answer)
        return PressRun(ask.id, ask.pane, answer, ask.expect)

    def answered(self, ask_id: int, answer: PaneAnswer, outcome: AnswerSent | AnswerRefused, now: float) -> str:
        """Applies the bridge's own answer.py run and returns the press's callback text."""
        ask = self.asks.get(ask_id)
        waiting = ask is not None and isinstance(ask.state, Answering)
        if isinstance(outcome, AnswerSent) and outcome.cleared:
            if ask is not None and not isinstance(ask.state, Ended):
                self._end(ask, answered("telegram", answer))
            return LABELS[answer]
        if isinstance(outcome, AnswerRefused) and not outcome.dialog:
            if waiting:
                ask.state = Cleared(now)
            return outcome.error
        if waiting:
            ask.state = Open(self._grant(ANSWER_BUTTONS))
        return STILL_SHOWN if isinstance(outcome, AnswerSent) else outcome.error

    def probes(self, now: float) -> list[ProbeJob]:
        jobs = []
        for ask in self.asks.values():
            if isinstance(ask.state, Open) and ask.message_id is not None and not ask.probing \
                    and ask.next_probe <= now:
                ask.probing = True
                ask.next_probe = now + PROBE_S
                jobs.append(ProbeJob(ask.id, ask.pane))
        return jobs

    def probed(self, ask_id: int, present: bool | None) -> None:
        ask = self.asks.get(ask_id)
        if ask is None:
            return
        ask.probing = False
        if present is None or not isinstance(ask.state, Open):
            return
        ask.misses = 0 if present else ask.misses + 1
        if ask.misses >= PROBE_MISSES:
            self._end(ask, TERMINAL)

    def expire(self, now: float) -> None:
        for ask in self.asks.values():
            if isinstance(ask.state, Cleared) and ask.state.since + NOTICE_GRACE_S <= now:
                self._end(ask, TERMINAL)

    def ops(self, thread_of: Callable[[SessionId], int | None]) -> list:
        """The post or edit each ask owes. An ask that ended before its post goes unposted, and one whose
        final edit Telegram confirmed is forgotten."""
        ops: list = []
        for ask_id in sorted(self.asks):
            ask = self.asks[ask_id]
            if ask.posting or ask.editing:
                continue
            if ask.message_id is None:
                if isinstance(ask.state, Ended) or ask.dead:
                    del self.asks[ask_id]
                    continue
                if not isinstance(ask.state, Open):
                    continue
                thread = thread_of(ask.session_id)
                if thread is None:
                    continue
                ask.posting = True
                text, keyboard = self._view(ask)
                ops.append(PostAsk(ask.session_id, thread, ask.id, text, keyboard))
                continue
            view = self._view(ask)
            if view == ask.shown:
                if isinstance(ask.state, Ended):
                    del self.asks[ask_id]
                continue
            text, keyboard = view
            ask.editing = True
            ops.append(EditAsk(ask.session_id, ask.message_id, ask.id,
                               None if ask.shown is not None and ask.shown[0] == text else text, keyboard))
        return ops

    def settled(self, op: PostAsk | EditAsk, reply: Ok | None, accepted: bool, gone: bool = False) -> None:
        ask = self.asks.get(op.ask)
        if ask is None:
            return
        if isinstance(op, PostAsk):
            ask.posting = False
            if gone:
                return
            if accepted and reply is not None and reply.message_id is not None:
                ask.message_id = reply.message_id
                ask.shown = (op.text, op.keyboard)
            else:
                ask.dead = True
            return
        ask.editing = False
        text = op.text if op.text is not None else (ask.shown[0] if ask.shown else ask.html)
        ask.shown = (text, op.keyboard)

    def owed(self) -> frozenset:
        """Sessions with an ask message still to post or settle, so their topic closes after it."""
        return frozenset(ask.session_id for ask in self.asks.values() if not ask.dead)

    def _view(self, ask: Ask) -> tuple:
        if isinstance(ask.state, Ended):
            return closing(ask.html, ask.state.outcome), ()
        if isinstance(ask.state, Open):
            return ask.html, ask.state.grant.keyboard()
        return ask.shown if ask.shown is not None else (ask.html, ())

    def _end(self, ask: Ask, outcome: str) -> None:
        ask.state = Ended(outcome)
        if outcome != GONE:
            self.answered_sessions.add(ask.session_id)

    def _of(self, session_id: SessionId) -> list[Ask]:
        return [ask for ask in self.asks.values() if ask.session_id == session_id]

    def _grant(self, buttons: tuple) -> Grant:
        return Grant(self._token(), buttons)
