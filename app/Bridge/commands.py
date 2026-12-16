"""Topic commands: the pure parse, decide, and screen render shared by the VM bridge and held equal to
TopicCommand.swift by bridge-golden/commands/commands.json.

No I/O. A command's reply text, the 👀 reaction, a key, and a rename are decided here; the host carries them out.
"""
from __future__ import annotations

import enum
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
        return ""

    @property
    def tmux(self) -> str:
        return ""

    @property
    def bytes(self) -> str:
        return ""

    @classmethod
    def parse(cls, word: str) -> "CommandKey | None":
        return None


class CommandReply(enum.Enum):
    ENDED = "ended"
    READ_ONLY = "read_only"
    KILL_MAC = "kill_mac"
    KILL_CONFIRM = "kill_confirm"
    KILL_REFUSED = "kill_refused"
    KILL_FAILED = "kill_failed"
    KEY_USAGE = "key_usage"
    RENAME_USAGE = "rename_usage"
    RENAME_LONG = "rename_long"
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
    def text(self) -> str:
        return _REPLY_TEXT[self]

    @property
    def silent(self) -> bool:
        return self is not CommandReply.NOW_PARTIAL


_REPLY_TEXT = {
    CommandReply.ENDED: "This session has ended.",
    CommandReply.READ_ONLY: "This session is read-only from Telegram.",
    CommandReply.KILL_MAC: "VibeJump can't end Mac sessions.",
    CommandReply.KILL_CONFIRM: "Kill this session?",
    CommandReply.KILL_REFUSED: "Not a Claude pane, so it wasn't killed.",
    CommandReply.KILL_FAILED: "Couldn't kill the pane.",
    CommandReply.KEY_USAGE: "Usage: /key enter, esc, tab, shift-tab, up, down, left, right, space, ctrl-u, "
                            "or 1 to 9.",
    CommandReply.RENAME_USAGE: "Usage: /rename <name>",
    CommandReply.RENAME_LONG: "A name is at most 64 characters.",
    CommandReply.TERMINAL_FAILED: "Couldn't reach the terminal.",
    CommandReply.ANSWER_BUSY: "An answer is being typed. Try again.",
    CommandReply.STALE: "Sent too long ago, so not run. Send it again.",
    CommandReply.EXPIRED: "Expired. Send /kill again.",
    CommandReply.KILLING: "Killing.",
    CommandReply.NOT_YET: "Not yet",
    CommandReply.NOW_USAGE: "Usage: /now <prompt>",
    CommandReply.NOW_COMMAND: "/now can't send / or ! commands.",
    CommandReply.NOW_CONTROL: "/now can't send control characters.",
    CommandReply.NOW_DIALOG: "Claude is showing a dialog, so it wasn't sent.",
    CommandReply.NOW_DRAFT: "Unsent text in the box, so not sent.",
    CommandReply.NOW_UNKNOWN: "Couldn't read Claude's input box, so it wasn't sent.",
    CommandReply.NOW_NORMAL: "Claude's input box is in vim normal mode, so it wasn't sent.",
    CommandReply.NOW_PARTIAL: "Typing stopped partway. Check the terminal.",
}


@dataclass(frozen=True)
class TopicCommand:
    """One parsed topic command: kind names the word and value holds its argument."""
    kind: str
    value: object = None

    @classmethod
    def parse(cls, name: str, args: str) -> "TopicCommand":
        return cls("general", name)


@dataclass(frozen=True)
class CommandState:
    phase: str = "starting"
    ask: bool = False
    topic_open: bool = True
    terminal: bool = True
    host: str = "mac"
    age: int | None = None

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
        return CommandAction("not_yet")


def render_screen(rows: list[list[tuple[str, bool]]], columns: int, height: int) -> str:
    return ""
