"""Domain types for the VM bridge. No I/O.

Every boundary parses its own raw input into these types: store.py (env, state),
telegram.py (Bot API results, updates).
"""
from __future__ import annotations

import enum
from dataclasses import dataclass
from typing import Union


@dataclass
class Config:
    api_base: str
    chat_id: int
    allow: frozenset[int]
    host_label: str
    icon_color: int
    bot_username: str = ""


@dataclass(frozen=True)
class Ok:
    thread: int | None = None
    message_id: int | None = None


@dataclass(frozen=True)
class NotModified:
    pass


@dataclass(frozen=True)
class RetryAfter:
    seconds: float


@dataclass(frozen=True)
class ThreadGone:
    pass


@dataclass(frozen=True)
class Conflict:
    pass


@dataclass(frozen=True)
class NetworkDown:
    pass


@dataclass(frozen=True)
class Refused:
    description: str


ApiResult = Union[Ok, NotModified, RetryAfter, ThreadGone, Conflict, NetworkDown, Refused]


class DropReason(enum.Enum):
    CHAT = "chat"
    SENDER = "sender"
    TOPIC = "topic"
    KIND = "kind"
    SERVICE = "service"
    OTHER_BOT = "other-bot"


class CommandName(enum.Enum):
    SCREEN = "screen"
    ESC = "esc"
    INTERRUPT = "interrupt"
    KEY = "key"
    KILL = "kill"
    RENAME = "rename"
    STATUS = "status"
    LIST = "list"
    NEW = "new"


@dataclass(frozen=True)
class Text:
    thread: int | None
    message_id: int
    reply_to: int | None
    text: str


@dataclass(frozen=True)
class Command:
    thread: int | None
    message_id: int
    name: CommandName
    args: str


@dataclass(frozen=True)
class Press:
    callback_id: str
    message_id: int
    kind: str
    token: str
    index: int


@dataclass(frozen=True)
class Drop:
    reason: DropReason


Inbound = Union[Text, Command, Press, Drop]


@dataclass(frozen=True)
class Update:
    update_id: int
    item: Inbound
