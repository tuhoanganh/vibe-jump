"""The prompt gate: when an owner's Telegram prompt may reach a session, and the FIFO it waits in otherwise.

Pure, and held to PromptGate.swift by bridge-golden/prompts/gate.json, which the Swift self-test writes. A queue
keeps prompt text in memory only; refs() is what state.json persists, so a restart can say which prompts it
dropped. classify_box reads the input box from a `capture-pane -p -e` screen and the cursor, as Claude Code
2.1.345 draws it (app/Tests/fixtures/claude-2.1.345/box).
"""
from __future__ import annotations

import enum
import hashlib
import re
import unicodedata
from dataclasses import dataclass, field
from typing import Union

RETRY_S = 10.0
DELIVERABLE = frozenset(("done", "waiting", "starting"))


class Verdict(enum.Enum):
    PROMPT = "prompt"
    COMMAND = "command"
    CONTROL = "control"
    BLANK = "blank"


def verdict(text: str) -> tuple[Verdict, tuple[str, ...]]:
    """A first `/` or `!` runs a Claude command or a shell, and a control character types as a key."""
    head = next((ch for ch in text if ch not in " \n"), None)
    if head is None:
        return Verdict.BLANK, ()
    if head in "/!":
        return Verdict.COMMAND, ()
    if any(ch != "\n" and unicodedata.category(ch) == "Cc" for ch in text):
        return Verdict.CONTROL, ()
    return Verdict.PROMPT, tuple(text.split("\n"))


class Decision(enum.Enum):
    DELIVER = "deliver"
    QUEUE = "queue"
    ENDED = "ended"
    READ_ONLY = "read_only"


@dataclass(frozen=True)
class GateState:
    phase: str = "starting"
    ask: bool = False
    topic_open: bool = True
    terminal: bool = True


def decide(state: GateState) -> Decision:
    if not state.topic_open or state.phase == "ended":
        return Decision.ENDED
    if not state.terminal:
        return Decision.READ_ONLY
    if state.phase in DELIVERABLE and not state.ask:
        return Decision.DELIVER
    return Decision.QUEUE


class Reply(enum.Enum):
    QUEUED = "queued"
    ENDED = "ended"
    READ_ONLY = "read_only"
    REFUSED_COMMAND = "refused_command"
    REFUSED_CONTROL = "refused_control"
    HELD_DIALOG = "held_dialog"
    HELD_DRAFT = "held_draft"
    HELD_CLEARED = "held_cleared"
    HELD_BUSY = "held_busy"
    HELD_UNKNOWN = "held_unknown"
    FAILED = "failed"
    NOT_YET = "not_yet"
    DROPPED = "dropped"

    @property
    def text(self) -> str:
        return _REPLY_TEXT[self]

    @property
    def silent(self) -> bool:
        return self not in (Reply.FAILED, Reply.DROPPED)


_REPLY_TEXT = {
    Reply.QUEUED: "Claude is busy, so your prompt is queued.",
    Reply.ENDED: "This session has ended.",
    Reply.READ_ONLY: "This session has no terminal VibeJump can type into, so it is read-only from Telegram.",
    Reply.REFUSED_COMMAND: "A prompt that starts with / or ! runs a command in Claude, so VibeJump didn't send it.",
    Reply.REFUSED_CONTROL: "This prompt has a control character VibeJump can't type, so it wasn't sent.",
    Reply.HELD_DIALOG: "Claude is showing a dialog, so your prompt waits.",
    Reply.HELD_DRAFT: "Claude's input box has unsent text, so your prompt waits.",
    Reply.HELD_CLEARED: "Claude's input box had unsent text. VibeJump cleared it, and your prompt goes next.",
    Reply.HELD_BUSY: "Claude is still working, so your prompt waits.",
    Reply.HELD_UNKNOWN: "VibeJump can't read Claude's input box, so your prompt waits.",
    Reply.FAILED: "VibeJump couldn't reach Claude's terminal, so your prompt wasn't sent.",
    Reply.NOT_YET: "Not yet",
    Reply.DROPPED: "Dropped: VibeJump restarted. Send it again.",
}


class Outcome(enum.Enum):
    """What a delivery reports. READY means the box was verified free and nothing typed it (S4.1)."""
    DELIVERED = "delivered"
    READY = "ready"
    FAILED = "failed"
    HELD_DIALOG = "held_dialog"
    HELD_DRAFT = "held_draft"
    HELD_CLEARED = "held_cleared"
    HELD_BUSY = "held_busy"
    HELD_UNKNOWN = "held_unknown"

    @property
    def held(self) -> bool:
        return self.value.startswith("held_")


@dataclass(frozen=True)
class Respond:
    message_id: int
    reply: Reply


@dataclass(frozen=True)
class Dispatch:
    message_id: int
    lines: tuple[str, ...]


Action = Union[Respond, Dispatch]


@dataclass
class PromptQueue:
    """One session's FIFO. wait_move holds the next prompt after a delivery until the session leaves a
    deliverable state and comes back, so each move into one sends one prompt."""
    state: GateState = field(default_factory=GateState)
    items: list[Dispatch] = field(default_factory=list)
    inflight: Dispatch | None = None
    wait_move: bool = False
    retry_at: float | None = None
    told: set[int] = field(default_factory=set)

    def refs(self) -> list[int]:
        return ([self.inflight.message_id] if self.inflight else []) + [item.message_id for item in self.items]

    def drain(self, now: float) -> list[Action]:
        if self.inflight is not None or self.wait_move or not self.items:
            return []
        if self.retry_at is not None and now < self.retry_at:
            return []
        if decide(self.state) is not Decision.DELIVER:
            return []
        self.inflight = self.items.pop(0)
        self.retry_at = None
        return [self.inflight]

    def set_state(self, state: GateState, now: float) -> list[Action]:
        self.state = state
        decision = decide(state)
        if decision in (Decision.ENDED, Decision.READ_ONLY):
            reply = Reply(decision.value)
            out: list[Action] = [Respond(item.message_id, reply) for item in self.items]
            self.told -= {item.message_id for item in self.items}
            self.items = []
            self.retry_at = None
            self.wait_move = False
            return out
        if decision is not Decision.DELIVER:
            self.wait_move = False
        return self.drain(now)

    def observe(self, state: GateState) -> None:
        """A state seen between drains, such as one hook in a batch. A fast turn's working phase still counts
        as the move a delivered prompt waits for."""
        self.state = state
        if decide(state) is Decision.QUEUE:
            self.wait_move = False

    def receive(self, message_id: int, text: str, now: float) -> list[Action]:
        kind, lines = verdict(text)
        if kind is Verdict.BLANK:
            return []
        if kind is Verdict.COMMAND:
            return [Respond(message_id, Reply.REFUSED_COMMAND)]
        if kind is Verdict.CONTROL:
            return [Respond(message_id, Reply.REFUSED_CONTROL)]
        decision = decide(self.state)
        if decision in (Decision.ENDED, Decision.READ_ONLY):
            return [Respond(message_id, Reply(decision.value))]
        self.items.append(Dispatch(message_id, lines))
        out = self.drain(now)
        if not any(isinstance(action, Dispatch) and action.message_id == message_id for action in out):
            out.append(Respond(message_id, Reply.QUEUED))
        return out

    def settle(self, message_id: int, outcome: Outcome, now: float) -> list[Action]:
        item = self.inflight
        if item is None or item.message_id != message_id:
            return []
        self.inflight = None
        out: list[Action] = []
        if outcome is Outcome.DELIVERED:
            self.wait_move = True
            self.told.discard(message_id)
        elif outcome is Outcome.READY:
            self.told.discard(message_id)
            out.append(Respond(message_id, Reply.NOT_YET))
        elif outcome is Outcome.FAILED:
            self.told.discard(message_id)
            out.append(Respond(message_id, Reply.FAILED))
        else:
            decision = decide(self.state)
            if decision in (Decision.ENDED, Decision.READ_ONLY):
                self.told.discard(message_id)
                out.append(Respond(message_id, Reply(decision.value)))
            else:
                self.items.insert(0, item)
                self.retry_at = now + RETRY_S
                if message_id not in self.told:
                    out.append(Respond(message_id, Reply(outcome.value)))
                self.told.add(message_id)
        return out + self.drain(now)

    def tick(self, now: float) -> list[Action]:
        return self.drain(now)


class BoxKind(enum.Enum):
    EMPTY = "empty"
    DRAFT = "draft"
    DIALOG = "dialog"
    BUSY = "busy"
    UNKNOWN = "unknown"


@dataclass(frozen=True)
class Box:
    """A draft's digest covers its text and the cursor, so a box someone is still editing never reads as stable."""
    kind: BoxKind
    digest: str | None = None


_SGR = re.compile(r"\x1b\[([0-9;:]*)m")
_ESCAPE = re.compile(r"\x1b(?:\[[0-9;:?]*[A-Za-z]|\][^\x07]*\x07|.)")
_POINTER = re.compile(r"^\s*❯\s*\d+\.")
_MARK = ("❯ ", "❯ ")


def _cells(line: str) -> list[tuple[str, bool]]:
    """Each character with whether SGR 2 (dim) was on when it was drawn."""
    cells: list[tuple[str, bool]] = []
    dim = False
    at = 0
    while at < len(line):
        if line[at] == "\x1b":
            sgr = _SGR.match(line, at)
            if sgr:
                for param in (sgr.group(1) or "0").replace(":", ";").split(";"):
                    if param in ("", "0", "22"):
                        dim = False
                    elif param == "2":
                        dim = True
                at = sgr.end()
                continue
            other = _ESCAPE.match(line, at)
            at = other.end() if other else at + 1
            continue
        cells.append((line[at], dim))
        at += 1
    return cells


def _plain(cells: list[tuple[str, bool]]) -> str:
    return "".join(ch for ch, _ in cells)


def _rule(text: str) -> bool:
    stripped = text.strip()
    return bool(stripped) and all(ch == "─" for ch in stripped)


def _blank(cells: list[tuple[str, bool]]) -> bool:
    return all(ch.isspace() for ch, _ in cells)


def classify_box(screen: str, cursor_x: int, cursor_y: int) -> Box:
    """Empty only when the cursor sits right after the marker and every cell right of it is blank or dim:
    a dim cell is Claude's placeholder or suggestion, never the owner's text. A screen without the box at the
    cursor is a dialog when a numbered pointer shows, else unreadable."""
    rows = [_cells(line) for line in screen.split("\n")]
    plain = [_plain(cells) for cells in rows]
    if not 0 <= cursor_y < len(rows):
        return Box(BoxKind.UNKNOWN)
    top = cursor_y
    while top > 0 and not plain[top].startswith(_MARK) and plain[top].startswith("  "):
        top -= 1
    if not plain[top].startswith(_MARK) or top == 0 or not _rule(plain[top - 1]):
        return Box(BoxKind.DIALOG if any(_POINTER.match(line) for line in plain) else BoxKind.UNKNOWN)
    bottom = next((i for i in range(top + 1, len(plain)) if _rule(plain[i])), None)
    if bottom is None or cursor_y >= bottom:
        return Box(BoxKind.UNKNOWN)
    footer = next((line for line in plain[bottom + 1:] if line.strip()), "")
    if "esc to interrupt" in footer:
        return Box(BoxKind.BUSY)
    if "again to exit" in footer.lower():
        return Box(BoxKind.UNKNOWN)
    first = rows[top][2:]
    rest = rows[top + 1:bottom]
    if cursor_y == top and cursor_x == 2 and all(ch.isspace() or dim for ch, dim in first) \
            and all(_blank(cells) for cells in rest):
        return Box(BoxKind.EMPTY)
    text = "\n".join(line.rstrip() for line in plain[top:bottom])
    digest = hashlib.sha256(f"{cursor_x},{cursor_y}\n{text}".encode()).hexdigest()
    return Box(BoxKind.DRAFT, digest)
