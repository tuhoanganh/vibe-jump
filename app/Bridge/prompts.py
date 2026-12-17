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
LAG_RETRY_S = 1.0
MOVE_WAIT_S = 15.0
DELIVERABLE = frozenset(("done", "waiting", "starting"))
# A dialog phase outlives its ask when no hook follows the answer: a deny, or Escape in the terminal, leaves Claude
# idle with the phase unchanged until the next prompt. With no ask pending the prompt may go, and the delivery's box
# check holds it while a dialog or a turn still shows.
DIALOG = frozenset(("permission", "question"))


_LEADING_BLANK = frozenset(("Zs", "Zl", "Zp", "Cf"))


class Verdict(enum.Enum):
    PROMPT = "prompt"
    COMMAND = "command"
    CONTROL = "control"
    BLANK = "blank"


def verdict(text: str) -> tuple[Verdict, tuple[str, ...]]:
    """A first `/` or `!` runs a Claude command or a shell, and a control character types as a key. Any Unicode
    space or invisible format character before the first `/` or `!` still counts as leading. A last line ending in
    `\\` gets a space, because `\\` then Enter makes a new line in Claude's box, not a submit."""
    head = next((ch for ch in text if ch != "\n" and unicodedata.category(ch) not in _LEADING_BLANK), None)
    if head is None:
        return Verdict.BLANK, ()
    if head in "/!":
        return Verdict.COMMAND, ()
    if any(ch != "\n" and unicodedata.category(ch) == "Cc" for ch in text):
        return Verdict.CONTROL, ()
    lines = text.split("\n")
    if lines[-1].endswith("\\"):
        lines[-1] += " "
    return Verdict.PROMPT, tuple(lines)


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
    if (state.phase in DELIVERABLE or state.phase in DIALOG) and not state.ask:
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
    HELD_QUIET = "held_quiet"
    HELD_NORMAL = "held_normal"
    FAILED = "failed"
    DROPPED = "dropped"
    # Not messages: the bridge marks the owner's prompt with a reaction once it is typed, and again when the turn's
    # answer posts.
    DELIVERED = "delivered"
    ANSWERED = "answered"
    ERRORED = "errored"

    @property
    def text(self) -> str | None:
        return _REPLY_TEXT.get(self)

    @property
    def reaction(self) -> str | None:
        """The emoji a reaction reply puts on the owner's message. A text reply has none."""
        return _REPLY_REACTION.get(self)

    @property
    def silent(self) -> bool:
        return self not in (Reply.FAILED, Reply.DROPPED)


_REPLY_TEXT = {
    Reply.ENDED: "This session has ended.",
    Reply.READ_ONLY: "This session has no terminal VibeJump can type into, so it is read-only from Telegram.",
    Reply.REFUSED_COMMAND: "A prompt that starts with / or ! runs a command in Claude, so VibeJump didn't send it.",
    Reply.REFUSED_CONTROL: "This prompt has a control character VibeJump can't type, so it wasn't sent.",
    Reply.HELD_UNKNOWN: "VibeJump can't read Claude's input box, so your prompt waits.",
    Reply.HELD_NORMAL: "Claude's input box is in vim normal mode, so your prompt waits until it is back in insert mode.",
    Reply.FAILED: "VibeJump couldn't reach Claude's terminal, so your prompt wasn't sent.",
    Reply.DROPPED: "Dropped: VibeJump restarted. Send it again.",
}

# Bot API ReactionTypeEmoji code points: a dove has no variation selector.
_REPLY_REACTION = {
    Reply.QUEUED: "\U0001F971", Reply.HELD_BUSY: "\U0001F971", Reply.HELD_QUIET: "\U0001F971",
    Reply.HELD_DIALOG: "\U0001F914",
    Reply.HELD_DRAFT: "\U0001F54A", Reply.HELD_CLEARED: "\U0001F54A",
    Reply.DELIVERED: "\U0001F440",
    Reply.ANSWERED: "\U0001F389",
    Reply.ERRORED: "\U0001F525",
}


class Outcome(enum.Enum):
    """What a delivery reports. A held outcome typed nothing and retries; HELD_QUIET is answer.py's quiet window
    after a key, which only the Remote Machine has."""
    DELIVERED = "delivered"
    FAILED = "failed"
    HELD_DIALOG = "held_dialog"
    HELD_DRAFT = "held_draft"
    HELD_CLEARED = "held_cleared"
    HELD_BUSY = "held_busy"
    HELD_UNKNOWN = "held_unknown"
    HELD_QUIET = "held_quiet"
    HELD_NORMAL = "held_normal"

    @property
    def held(self) -> bool:
        return self.value.startswith("held_")

    @property
    def lag(self) -> bool:
        """The box or the pane lock is behind the hook that freed the prompt: Claude draws its box busy until its
        Stop hooks return, and the quiet window after the last prompt's Enter can outlast a fast turn. Time alone
        ends either, and no hook says when."""
        return self in (Outcome.HELD_BUSY, Outcome.HELD_QUIET)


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
    """One session's FIFO. move_deadline holds the next prompt after a delivery until the session leaves a
    deliverable state and comes back, or until MOVE_WAIT_S passes with no move seen, so each move into one sends
    one prompt. Each prompt gets at most one waiting text reply over its life; a reaction
    reply goes whenever it changes the reaction already on the message and never counts as that text reply."""
    state: GateState = field(default_factory=GateState)
    items: list[Dispatch] = field(default_factory=list)
    inflight: Dispatch | None = None
    move_deadline: float | None = None
    # The session left a deliverable state while the prompt in flight was typed: the move a delivery waits for.
    moved_in_flight: bool = False
    retry_at: float | None = None
    # Lag holds in a row for the head prompt since the session last moved: each doubles the next retry from
    # LAG_RETRY_S, up to RETRY_S.
    lags: int = 0
    told: set[int] = field(default_factory=set)
    # The busy phase an interrupt key found. No Stop hook follows an interrupt, so while the session still reads
    # that phase the head prompt may go, and the delivery's box check holds it until Claude is idle.
    interrupted_in: str | None = None

    def _decision(self) -> Decision:
        decision = decide(self.state)
        if decision is Decision.QUEUE and not self.state.ask and self.state.phase == self.interrupted_in:
            return Decision.DELIVER
        return decision

    # The reaction last sent for each prompt message, so a repeated hold does not set it again.
    reactions: dict[int, str] = field(default_factory=dict)

    def refs(self) -> list[int]:
        return ([self.inflight.message_id] if self.inflight else []) + [item.message_id for item in self.items]

    def drain(self, now: float) -> list[Action]:
        if self.move_deadline is not None and now >= self.move_deadline:
            self.move_deadline = None
        if self.inflight is not None or self.move_deadline is not None or not self.items:
            return []
        if self.retry_at is not None and now < self.retry_at:
            return []
        if self._decision() is not Decision.DELIVER:
            return []
        self.inflight = self.items.pop(0)
        self.moved_in_flight = False
        self.retry_at = None
        return [self.inflight]

    def set_state(self, state: GateState, now: float) -> list[Action]:
        self._see(state)
        decision = self._decision()
        if decision in (Decision.ENDED, Decision.READ_ONLY):
            reply = Reply(decision.value)
            out: list[Action] = [Respond(item.message_id, reply) for item in self.items]
            self.told -= {item.message_id for item in self.items}
            for item in self.items:
                self.reactions.pop(item.message_id, None)
            self.items = []
            self.retry_at = None
            self.move_deadline = None
            self.lags = 0
            return out
        if decision is not Decision.DELIVER:
            self._moved()
        return self.drain(now)

    def observe(self, state: GateState) -> None:
        """A state seen between drains, such as one hook in a batch. A fast turn's working phase still counts
        as the move a delivered prompt waits for."""
        self._see(state)
        if self._decision() is Decision.QUEUE:
            self._moved()

    def _see(self, state: GateState) -> None:
        if state.phase != self.interrupted_in:
            self.interrupted_in = None
        self.state = state

    def _moved(self) -> None:
        self.move_deadline = None
        self.lags = 0
        if self.inflight is not None:
            self.moved_in_flight = True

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
            waiting = Reply.HELD_DIALOG if self.state.ask else Reply.QUEUED
            out.append(Respond(message_id, waiting))
            self.reactions[message_id] = waiting.reaction
        return out

    def settle(self, message_id: int, outcome: Outcome, now: float) -> list[Action]:
        item = self.inflight
        if item is None or item.message_id != message_id:
            return []
        self.inflight = None
        lags, self.lags = self.lags, 0
        out: list[Action] = []
        if outcome is Outcome.DELIVERED:
            self.interrupted_in = None
            # A move seen while the prompt was typed is the one to wait for: still under way, or already over.
            moved = self.moved_in_flight or decide(self.state) is not Decision.DELIVER
            self.move_deadline = None if moved else now + MOVE_WAIT_S
            self.told.discard(message_id)
            self.reactions.pop(message_id, None)
            out.append(Respond(message_id, Reply.DELIVERED))
        elif outcome is Outcome.FAILED:
            self.told.discard(message_id)
            self.reactions.pop(message_id, None)
            out.append(Respond(message_id, Reply.FAILED))
        else:
            decision = decide(self.state)
            if decision in (Decision.ENDED, Decision.READ_ONLY):
                self.told.discard(message_id)
                self.reactions.pop(message_id, None)
                out.append(Respond(message_id, Reply(decision.value)))
            else:
                self.items.insert(0, item)
                if outcome.lag:
                    wait = min(RETRY_S, LAG_RETRY_S * 2 ** lags)
                    self.retry_at = now + wait
                    self.lags = lags + 1 if wait < RETRY_S else lags
                else:
                    self.retry_at = now + RETRY_S
                held = Reply(outcome.value)
                if held.reaction is not None:
                    if self.reactions.get(message_id) != held.reaction:
                        out.append(Respond(message_id, held))
                        self.reactions[message_id] = held.reaction
                elif message_id not in self.told:
                    out.append(Respond(message_id, held))
                    self.told.add(message_id)
        return out + self.drain(now)

    def tick(self, now: float) -> list[Action]:
        return self.drain(now)

    def interrupted(self, now: float) -> list[Action]:
        """An interrupt key reached the session's terminal."""
        if self.state.phase in ("working", "thinking"):
            self.interrupted_in = self.state.phase
        return self.drain(now)

    def typed_now(self, now: float) -> list[Action]:
        """An idle /now took the session's turn. The queued head waits for that turn as it would after a
        delivery, instead of meeting a busy box."""
        if self.inflight is None and decide(self.state) is Decision.DELIVER:
            self.move_deadline = now + MOVE_WAIT_S
            self.moved_in_flight = False
        return []


class BoxKind(enum.Enum):
    EMPTY = "empty"
    DRAFT = "draft"
    DIALOG = "dialog"
    BUSY = "busy"
    UNKNOWN = "unknown"
    # Vim mode with the box out of insert mode, where typed letters run vim commands.
    NORMAL = "normal"


@dataclass(frozen=True)
class Box:
    """A draft's digest covers its text and the cursor, so a box someone is still editing never reads as stable."""
    kind: BoxKind
    digest: str | None = None
    busy: bool = False


_SGR = re.compile(r"\x1b\[([0-9;:]*)m")
_ESCAPE = re.compile(r"\x1b(?:\[[0-9;:?]*[A-Za-z]|\][^\x07]*\x07|.)")
_POINTER = re.compile(r"^\s*❯\s*\d+\.")
_MARK = ("❯ ", "❯ ")
# A working turn's spinner line, `✢ Prestidigitating…`. A finished one, `✻ Brewed for 22s · done 1:19 PM`, has no
# ellipsis after its word, and transcript lines start with ⏺ or ❯.
_SPINNER = re.compile(r"^[^\w\s❯⏺] \S+…")


def _spinning(plain: list[str], rule: int) -> bool:
    """Whether the nearest line above the box's top rule that starts in column 0 is a working spinner. Indented
    lines between, such as a `⎿  Tip:` line or a right-aligned notice, are skipped."""
    above = next((line for line in reversed(plain[:rule]) if line[:1].strip()), "")
    return bool(_SPINNER.match(above))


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


def classify_box(screen: str, cursor_x: int, cursor_y: int, vim: bool = False, busy_ok: bool = False) -> Box:
    """Empty only when the cursor sits right after the marker and every box cell right of it is blank or dim:
    a dim cell is Claude's placeholder or suggestion, never the owner's text. A screen without the box at the
    cursor is a dialog when a numbered pointer shows, else unreadable. With vim mode on, a footer without
    `-- INSERT --` means normal mode. Claude is busy when the footer says `esc to interrupt`
    or a spinner works above the box; the Local Machine's 2.1.351 footer never says it. With busy_ok busy is set and the box
    is still classified."""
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
    footer = [line for line in plain[bottom + 1:] if line.strip()]
    busy = False
    if footer and "esc to interrupt" in footer[0] or _spinning(plain, top - 1):
        if not busy_ok:
            return Box(BoxKind.BUSY)
        busy = True
    if footer and "again to exit" in footer[0].lower():
        return Box(BoxKind.UNKNOWN)
    if vim and not any("-- INSERT --" in line for line in footer):
        return Box(BoxKind.NORMAL, busy=busy)
    first = rows[top][2:]
    rest = rows[top + 1:bottom]
    if cursor_y == top and cursor_x == 2 and all(ch.isspace() or dim for cells in [first, *rest] for ch, dim in cells):
        return Box(BoxKind.EMPTY, busy=busy)
    text = "\n".join(line.rstrip() for line in plain[top:bottom])
    digest = hashlib.sha256(f"{cursor_x},{cursor_y}\n{text}".encode()).hexdigest()
    return Box(BoxKind.DRAFT, digest, busy=busy)
