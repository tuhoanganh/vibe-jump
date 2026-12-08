"""Domain types for the VM bridge. No I/O.

Every boundary parses its own raw input into these types: store.py (env, state),
telegram.py (Bot API results, updates), spool.py (records), reducer.decode (hook
bodies). core.py and reducer.py see only these types.
"""
from __future__ import annotations

import enum
import re
from dataclasses import dataclass
from typing import NewType, Union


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


SessionId = NewType("SessionId", str)      # Claude session_id, stable across --resume


@dataclass(frozen=True)
class PaneId:
    """A tmux pane id, `%N`. parse is the validating constructor the bridge uses."""
    value: str

    @classmethod
    def parse(cls, raw: str | None) -> "PaneId | None":
        if raw is None or re.fullmatch(r"%[0-9]+", raw) is None:
            return None
        return cls(raw)


@dataclass(frozen=True)
class ToolCall:
    name: str
    use_id: str | None
    input: object          # parsed JSON; REDACTED after a restart (state.json holds no text)


REDACTED = object()


@dataclass(frozen=True)
class AgentOrigin:
    id: str
    type: str


@dataclass(frozen=True)
class BackgroundTasks:
    agents: frozenset[str]
    jobs: frozenset[str]


@dataclass(frozen=True)
class Question:
    text: str
    header: str
    options: tuple[str, ...]
    multi: bool


class EventKind(enum.Enum):
    SESSION_START = "SessionStart"
    USER_PROMPT_SUBMIT = "UserPromptSubmit"
    PRE_TOOL_USE = "PreToolUse"
    PERMISSION_REQUEST = "PermissionRequest"
    POST_TOOL_USE = "PostToolUse"
    NOTIFICATION = "Notification"
    STOP = "Stop"
    SESSION_END = "SessionEnd"
    PRE_COMPACT = "PreCompact"
    POST_COMPACT = "PostCompact"
    STOP_FAILURE = "StopFailure"
    SUBAGENT_START = "SubagentStart"
    SUBAGENT_STOP = "SubagentStop"
    TASK_CREATED = "TaskCreated"
    TASK_COMPLETED = "TaskCompleted"


@dataclass(frozen=True)
class HookEvent:
    """One decoded hook payload, mirroring HookEvent.swift's required fields per kind.

    The per-kind fields the reducer reads are prompt, tool, response, message,
    notification type, reason, error, source, and task id. Unknown event names
    never become a HookEvent: decode returns None, as Swift's .unrecognized is ignored.
    """
    kind: EventKind
    session_id: SessionId
    cwd: str
    transcript_path: str
    agent: AgentOrigin | None
    effort: str | None
    background: BackgroundTasks | None     # Stop and StopFailure only
    prompt: str | None = None
    tool: ToolCall | None = None
    response: object | None = None
    message: str | None = None             # Stop.last_assistant_message, Notification.message
    notification_type: str | None = None
    reason: str | None = None              # SessionEnd
    error: str | None = None               # StopFailure kind, never its text in logs
    source: str | None = None              # SessionStart
    task_id: str | None = None


class TurnOrigin(enum.Enum):
    USER = "user"
    HAND_BACK = "handBack"
    SYSTEM = "system"


@dataclass(frozen=True)
class Starting:
    pass


@dataclass(frozen=True)
class Working:
    pass


@dataclass(frozen=True)
class Thinking:
    pass


@dataclass(frozen=True)
class WaitingInput:
    pass


@dataclass(frozen=True)
class Compacting:
    resume: "Phase"


@dataclass(frozen=True)
class Failed:
    error: str


@dataclass(frozen=True)
class NeedsPermission:
    tool: ToolCall


@dataclass(frozen=True)
class AnsweringQuestion:
    tool: ToolCall
    questions: tuple[Question, ...]


@dataclass(frozen=True)
class Done:
    last_message: str | None


@dataclass(frozen=True)
class Ended:
    reason: str


Phase = Union[Starting, Working, Thinking, WaitingInput, Compacting, Failed,
              NeedsPermission, AnsweringQuestion, Done, Ended]


@dataclass(frozen=True)
class SubagentRun:
    agent_id: str | None
    call_id: str | None
    type: str
    background: bool
    ended: bool


class TaskState(enum.Enum):
    PENDING = "pending"
    IN_PROGRESS = "inProgress"
    COMPLETED = "completed"


@dataclass(frozen=True)
class Work:
    """The slice of SessionWork.swift that status text and the finish rule need. No descriptions, no activity line."""
    subagents: tuple[SubagentRun, ...] = ()
    tasks: tuple[tuple[str, TaskState], ...] = ()
    background_jobs: frozenset[str] = frozenset()


@dataclass(frozen=True)
class Live:
    """Reducer output for one session: the Swift LiveSession fields the status and finish rules need."""
    phase: Phase
    turn_origin: TurnOrigin
    deferred_finish: bool
    work: Work
    cwd: str
    transcript_path: str


@dataclass(frozen=True)
class PhaseChange:
    old: Phase
    new: Phase
    finishes: bool


class RecordKind(enum.Enum):
    HOOK = "hook"              # Claude Code hook payload; pane from the hook's $TMUX_PANE
    ANSWER = "answer"          # answer.py --by notice {pane, choice, by}
    NOTIFY = "notify"          # Mac --bridge-notify {sessionId, rename|archive|unarchive}


@dataclass(frozen=True)
class Record:
    """One complete spool line. body is the producer's parsed JSON object, not yet a domain type."""
    seq: int                   # byte offset of the record's `{`; total order across all kinds
    kind: RecordKind
    pane: PaneId | None
    body: object


@dataclass(frozen=True)
class Cursor:
    """A durable read position, committed in state.json with the state it produced."""
    inode: int
    offset: int


@dataclass(frozen=True)
class SpoolBatch:
    """What the main loop hands core after one spool read."""
    records: tuple[Record, ...]
    cursor: Cursor             # past the last complete line read
    torn: int                  # lines skipped as invalid or oversized
    at_eof: bool
