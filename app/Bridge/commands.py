"""Topic commands: the pure parse, decide, and screen render shared by the Remote Machine bridge and held equal to
TopicCommand.swift by bridge-golden/commands/commands.json.

No I/O. A command's reply text or reaction, a key, and a rename are decided here; the host carries them out.
"""
from __future__ import annotations

import enum
import unicodedata
from dataclasses import dataclass

import prompts


class CommandKey(enum.Enum):
    ENTER = "enter"
    ESC = "esc"
    TAB = "tab"
    SHIFT_TAB = "shift-tab"
    UP = "up"
    DOWN = "down"
    LEFT = "left"
    RIGHT = "right"
    SPACE = "space"
    CTRL_U = "ctrl-u"
    CTRL_C = "ctrl-c"
    ONE = "1"
    TWO = "2"
    THREE = "3"
    FOUR = "4"
    FIVE = "5"
    SIX = "6"
    SEVEN = "7"
    EIGHT = "8"
    NINE = "9"

    @property
    def label(self) -> str:
        return _KEY_LABEL[self]

    @property
    def tmux(self) -> str:
        return _KEY_TMUX[self]

    @property
    def bytes(self) -> str:
        return _KEY_BYTES[self]

    @classmethod
    def parse(cls, word: str) -> "CommandKey | None":
        """The canonical name or an alias, lowercased. Ctrl-C is never accepted by /key: two idle Ctrl-C
        exit Claude."""
        lowered = word.lower()
        alias = {"return": "enter", "escape": "esc", "btab": "shift-tab", "s-tab": "shift-tab",
                 "c-u": "ctrl-u", "ctrl-c": None, "c-c": None}.get(lowered, lowered)
        if alias is None:
            return None
        try:
            return cls(alias)
        except ValueError:
            return None


class CommandReply(enum.Enum):
    ENDED = "ended"
    READ_ONLY = "read_only"
    KILL_LOCAL = "kill_local"
    KILL_CONFIRM = "kill_confirm"
    KILL_REFUSED = "kill_refused"
    KILL_FAILED = "kill_failed"
    KEY_USAGE = "key_usage"
    RENAME_USAGE = "rename_usage"
    RENAME_LONG = "rename_long"
    RENAME_CONTROL = "rename_control"
    TERMINAL_FAILED = "terminal_failed"
    ANSWER_BUSY = "answer_busy"
    STALE = "stale"
    EXPIRED = "expired"
    KILLING = "killing"
    NOT_YET = "not_yet"
    NOW_USAGE = "now_usage"
    NOW_COMMAND = "now_command"
    NOW_CONTROL = "now_control"
    NOW_DIALOG = "now_dialog"
    NOW_DRAFT = "now_draft"
    NOW_UNKNOWN = "now_unknown"
    NOW_NORMAL = "now_normal"
    NOW_PARTIAL = "now_partial"

    @property
    def text(self) -> str | None:
        return _REPLY_TEXT.get(self)

    @property
    def reaction(self) -> str | None:
        """The emoji a refusal puts on the owner's command message in place of a text reply."""
        return _REPLY_REACTION.get(self)

    @property
    def silent(self) -> bool:
        return self is not CommandReply.NOW_PARTIAL


_REPLY_TEXT = {
    CommandReply.ENDED: "This session has ended.",
    CommandReply.READ_ONLY: "This session is read-only from Telegram.",
    CommandReply.KILL_LOCAL: "VibeJump can't end Local Machine sessions.",
    CommandReply.KILL_CONFIRM: "Kill this session?",
    CommandReply.KILL_REFUSED: "Not a Claude pane, so it wasn't killed.",
    CommandReply.KILL_FAILED: "Couldn't kill the pane.",
    CommandReply.KEY_USAGE: "Usage: /key enter, esc, tab, shift-tab, up, down, left, right, space, ctrl-u, "
                            "or 1 to 9.",
    CommandReply.RENAME_USAGE: "Usage: /rename <name>",
    CommandReply.RENAME_LONG: "A name is at most 64 characters.",
    CommandReply.RENAME_CONTROL: "A name can't have control characters.",
    CommandReply.TERMINAL_FAILED: "Couldn't reach the terminal.",
    CommandReply.ANSWER_BUSY: "An answer is being typed. Try again.",
    CommandReply.STALE: "Sent too long ago, so not run. Send it again.",
    CommandReply.EXPIRED: "Expired. Send /kill again.",
    CommandReply.KILLING: "Killing.",
    CommandReply.NOT_YET: "Not yet",
    CommandReply.NOW_USAGE: "Usage: /now <prompt>",
    CommandReply.NOW_COMMAND: "/now can't send / or ! commands.",
    CommandReply.NOW_CONTROL: "/now can't send control characters.",
    CommandReply.NOW_UNKNOWN: "Couldn't read Claude's input box, so it wasn't sent.",
    CommandReply.NOW_NORMAL: "Claude's input box is in vim normal mode, so it wasn't sent.",
    CommandReply.NOW_PARTIAL: "Typing stopped partway. Check the terminal.",
}

# The same reactions a held prompt gets for the same box states (prompts.Reply.HELD_DIALOG and HELD_DRAFT).
_REPLY_REACTION = {
    CommandReply.NOW_DIALOG: prompts.Reply.HELD_DIALOG.reaction,
    CommandReply.NOW_DRAFT: prompts.Reply.HELD_DRAFT.reaction,
}


_KEY_LABEL = {
    CommandKey.ENTER: "Enter", CommandKey.ESC: "Esc", CommandKey.TAB: "Tab",
    CommandKey.SHIFT_TAB: "Shift-Tab", CommandKey.UP: "Up", CommandKey.DOWN: "Down",
    CommandKey.LEFT: "Left", CommandKey.RIGHT: "Right", CommandKey.SPACE: "Space",
    CommandKey.CTRL_U: "Ctrl-U", CommandKey.CTRL_C: "Ctrl-C",
    CommandKey.ONE: "1", CommandKey.TWO: "2", CommandKey.THREE: "3", CommandKey.FOUR: "4",
    CommandKey.FIVE: "5", CommandKey.SIX: "6", CommandKey.SEVEN: "7", CommandKey.EIGHT: "8",
    CommandKey.NINE: "9",
}
_KEY_TMUX = {
    CommandKey.ENTER: "Enter", CommandKey.ESC: "Escape", CommandKey.TAB: "Tab",
    CommandKey.SHIFT_TAB: "BTab", CommandKey.UP: "Up", CommandKey.DOWN: "Down",
    CommandKey.LEFT: "Left", CommandKey.RIGHT: "Right", CommandKey.SPACE: "Space",
    CommandKey.CTRL_U: "C-u", CommandKey.CTRL_C: "C-c",
    CommandKey.ONE: "1", CommandKey.TWO: "2", CommandKey.THREE: "3", CommandKey.FOUR: "4",
    CommandKey.FIVE: "5", CommandKey.SIX: "6", CommandKey.SEVEN: "7", CommandKey.EIGHT: "8",
    CommandKey.NINE: "9",
}
_KEY_BYTES = {
    CommandKey.ENTER: "\r", CommandKey.ESC: "\x1b", CommandKey.TAB: "\t",
    CommandKey.SHIFT_TAB: "\x1b[Z", CommandKey.UP: "\x1b[A", CommandKey.DOWN: "\x1b[B",
    CommandKey.LEFT: "\x1b[D", CommandKey.RIGHT: "\x1b[C", CommandKey.SPACE: " ",
    CommandKey.CTRL_U: "\x15", CommandKey.CTRL_C: "\x03",
    CommandKey.ONE: "1", CommandKey.TWO: "2", CommandKey.THREE: "3", CommandKey.FOUR: "4",
    CommandKey.FIVE: "5", CommandKey.SIX: "6", CommandKey.SEVEN: "7", CommandKey.EIGHT: "8",
    CommandKey.NINE: "9",
}


_WHITE_SPACE = frozenset(
    [chr(code) for code in range(0x09, 0x0E)] + [" ", "\x85", "\xa0", "\u1680"]
    + [chr(code) for code in range(0x2000, 0x200B)] + ["\u2028", "\u2029", "\u202f", "\u205f", "\u3000"]
)


def _whitespace_words(text: str) -> list[str]:
    """Unicode White_Space on code points, so the split matches Swift's TopicCommand.parse."""
    words: list[str] = []
    current: list[str] = []
    for ch in text:
        if ch in _WHITE_SPACE:
            if current:
                words.append("".join(current))
                current = []
        else:
            current.append(ch)
    if current:
        words.append("".join(current))
    return words


@dataclass(frozen=True)
class TopicCommand:
    """One parsed topic command: kind names the word and value holds its argument."""
    kind: str
    value: object = None

    @classmethod
    def parse(cls, name: str, args: str) -> "TopicCommand":
        lowered = name.lower()
        if lowered in ("screen", "esc", "interrupt", "kill", "status"):
            return cls(lowered)
        if lowered == "now":
            rest = args.lstrip(" \t\n")
            kind, lines = prompts.verdict(rest)
            if kind is prompts.Verdict.BLANK:
                return cls("usage", CommandReply.NOW_USAGE.value)
            if kind is prompts.Verdict.COMMAND:
                return cls("usage", CommandReply.NOW_COMMAND.value)
            if kind is prompts.Verdict.CONTROL:
                return cls("usage", CommandReply.NOW_CONTROL.value)
            return cls("now", lines)
        if lowered == "key":
            parts = _whitespace_words(args)
            if len(parts) != 1:
                return cls("usage", CommandReply.KEY_USAGE.value)
            key = CommandKey.parse(parts[0])
            return cls("key", key.value) if key is not None else cls("usage", CommandReply.KEY_USAGE.value)
        if lowered == "rename":
            clean = " ".join(_whitespace_words(args))
            if not clean:
                return cls("usage", CommandReply.RENAME_USAGE.value)
            if any(unicodedata.category(ch) == "Cc" for ch in clean):
                return cls("usage", CommandReply.RENAME_CONTROL.value)
            if len(clean) > 64:
                return cls("usage", CommandReply.RENAME_LONG.value)
            return cls("rename", clean)
        if lowered in ("list", "new"):
            return cls("general", lowered)
        return cls("general", name)


@dataclass(frozen=True)
class CommandState:
    phase: str = "starting"
    ask: bool = False
    topic_open: bool = True
    terminal: bool = True
    host: str = "local"
    age: int | None = None
    # A Ctrl-C was already sent for this phase, so a second /interrupt sends Escape instead.
    interrupted: bool = False

    def gate(self) -> prompts.GateState:
        return prompts.GateState(self.phase, self.ask, self.topic_open, self.terminal)


@dataclass(frozen=True)
class CommandAction:
    kind: str
    value: object = None

    @property
    def word(self) -> str:
        return self.kind


class CommandPlan:
    @staticmethod
    def decide(command: TopicCommand, state: CommandState) -> CommandAction:
        if command.kind == "general":
            return CommandAction("not_yet")
        if command.kind == "usage":
            return CommandAction("reply", command.value)
        if prompts.decide(state.gate()).value == "ended":
            return CommandAction("reply", CommandReply.ENDED.value)
        if command.kind in ("esc", "interrupt", "key", "kill", "now") \
                and state.age is not None and state.age > 120:
            return CommandAction("reply", CommandReply.STALE.value)
        if command.kind == "kill" and state.host == "local":
            return CommandAction("reply", CommandReply.KILL_LOCAL.value)
        if not state.terminal and command.kind in ("screen", "esc", "interrupt", "key", "kill", "now"):
            return CommandAction("reply", CommandReply.READ_ONLY.value)
        if command.kind == "now" and (state.ask or state.phase in ("permission", "question")):
            return CommandAction("reply", CommandReply.NOW_DIALOG.value)
        if command.kind == "screen":
            return CommandAction("screen")
        if command.kind == "esc":
            return CommandAction("key", "esc")
        if command.kind == "key":
            return CommandAction("key", command.value)
        if command.kind == "interrupt":
            if state.interrupted:
                return CommandAction("key", "esc")
            busy = state.phase in ("working", "thinking", "compacting")
            return CommandAction("key", "ctrl-c" if busy else "esc")
        if command.kind == "rename":
            return CommandAction("rename", command.value)
        if command.kind == "kill":
            return CommandAction("confirm_kill")
        if command.kind == "status":
            return CommandAction("status")
        if command.kind == "now":
            return CommandAction("now", command.value)
        return CommandAction("not_yet")


class NowOutcome(enum.Enum):
    DELIVERED_BUSY = "delivered_busy"
    DELIVERED_IDLE = "delivered_idle"
    DIALOG = "dialog"
    DRAFT = "draft"
    UNKNOWN = "unknown"
    NORMAL = "normal"
    ANSWER_BUSY = "answer_busy"
    FAILED = "failed"
    PARTIAL = "partial"


class NowKey:
    """Ctrl+X Ctrl+S is Claude Code's send-now chord, bound to chat:sendNow, while busy; Enter while idle."""
    SUBMIT_BUSY_BYTES = "\x18\x13"
    SUBMIT_IDLE_BYTES = "\r"

    @staticmethod
    def submit(busy: bool, send_now: bool = True) -> tuple[str, ...]:
        return ("C-x", "C-s") if busy and send_now else ("Enter",)


def _swift_ws(ch: str) -> bool:
    return ch in (" ", "\t") or unicodedata.category(ch) == "Zs"


def _swift_trimmed(text: str) -> str:
    start, end = 0, len(text)
    while start < end and _swift_ws(text[start]):
        start += 1
    while end > start and _swift_ws(text[end - 1]):
        end -= 1
    return text[start:end]


def _is_rule(line: str) -> bool:
    trimmed = _swift_trimmed(line)
    return bool(trimmed) and all(ch == "─" for ch in trimmed)


def _is_marker(line: str) -> bool:
    return line.startswith(("❯ ", "❯\u00a0"))


def _box(lines: list[str]) -> tuple[int, int] | None:
    marker = next((i for i in range(len(lines) - 1, 0, -1)
                   if _is_marker(lines[i]) and _is_rule(lines[i - 1])), None)
    if marker is None:
        return None
    bottom = next((i for i in range(marker + 1, len(lines)) if _is_rule(lines[i])), None)
    return None if bottom is None else (marker, bottom)


def _escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def render_screen(rows: list[list[tuple[str, bool]]], columns: int, height: int) -> str:
    """The visible terminal: the last 60 lines, HTML-escaped, with Claude's faint input-box suggestion and
    placeholder blanked. Must equal ScreenText.render in TopicCommand.swift."""
    plain = ["".join(ch for ch, _ in line) for line in rows]
    cells = [[(ch, faint) for ch, faint in line] for line in rows]
    found = _box(plain)
    if found is not None:
        marker, bottom = found
        for row in range(marker, bottom):
            cells[row] = [(" " if faint and (row > marker or column >= 2) else ch, faint)
                          for column, (ch, faint) in enumerate(rows[row])]
    lines = ["".join(ch for ch, _ in line).rstrip() for line in cells]
    while lines and lines[-1] == "":
        lines.pop()
    lines = lines[-60:]
    while lines and len("\n".join(lines).encode("utf-16-le")) // 2 > 3900:
        lines.pop(0)
    body = _escape("\n".join(lines)) if lines else "(blank)"
    return f"{columns}x{height}\n<pre>{body}</pre>"
