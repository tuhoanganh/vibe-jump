"""Domain types for the Remote Machine bridge. No I/O.

Every boundary parses its own raw input into these types: store.py (env, state),
telegram.py (Bot API results, updates), spool.py (records), reducer.decode (hook
bodies). core.py and reducer.py see only these types.
"""
from __future__ import annotations

import enum
import re
from dataclasses import dataclass
from enum import IntEnum
from typing import NewType, Union

import commands
from prompts import Outcome


@dataclass(frozen=True)
class Allowlist:
    """The Bot API cannot look up an id from a username."""
    ids: frozenset[int]
    usernames: frozenset[str]

    def __post_init__(self) -> None:
        # Telegram usernames are case-insensitive.
        object.__setattr__(self, "usernames", frozenset(name.lower() for name in self.usernames))

    def kept(self, pins: dict[str, int]) -> dict[str, int]:
        return {name: uid for name, uid in pins.items() if name in self.usernames}


@dataclass(frozen=True)
class Pin:
    username: str
    user_id: int


@dataclass
class Config:
    api_base: str
    chat_id: int
    allow: Allowlist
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
    """A send's topic is gone. misrouted is the topic a send asked for when Telegram answered 200
    but put the message somewhere else, and message_id is that stray, so the Sender can delete it."""
    misrouted: int | None = None
    message_id: int | None = None


@dataclass(frozen=True)
class Conflict:
    pass


@dataclass(frozen=True)
class NetworkDown:
    pass


@dataclass(frozen=True)
class Refused:
    description: str
    code: int | None = None


ApiResult = Union[Ok, NotModified, RetryAfter, ThreadGone, Conflict, NetworkDown, Refused]


class DropReason(enum.Enum):
    CHAT = "chat"
    SENDER = "sender"
    TOPIC = "topic"
    KIND = "kind"
    SERVICE = "service"
    OTHER_BOT = "other-bot"
    PIN_MISMATCH = "pin-mismatch"
    USERNAMES_OFF = "usernames-off"


class CommandName(enum.Enum):
    SCREEN = "screen"
    ESC = "esc"
    INTERRUPT = "interrupt"
    KEY = "key"
    KILL = "kill"
    RENAME = "rename"
    STATUS = "status"
    NOW = "now"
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
    sent_at: int | None


@dataclass(frozen=True)
class Press:
    callback_id: str
    message_id: int
    kind: str
    token: str
    index: int


@dataclass(frozen=True)
class Pinned:
    thread: int | None
    message_id: int


@dataclass(frozen=True)
class Drop:
    reason: DropReason


Inbound = Union[Text, Command, Press, Pinned, Drop]


@dataclass(frozen=True)
class Update:
    update_id: int
    item: Inbound
    pin: Pin | None = None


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
    agent_transcript_path: str | None = None   # SubagentStop only; older payloads omit it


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
    ANSWER = "answer"          # answer.py --by notice {pane, choice, by, request}
    NOTIFY = "notify"          # Local Machine --bridge-notify {sessionId, rename|archive|unarchive}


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


class CloseReason(enum.Enum):
    ENDED = "ended"
    ARCHIVED = "archived"
    KILLED = "killed"


@dataclass(frozen=True)
class StatusMeta:
    """One session's statusLine values, from meta/<sid>.json. Used percentages are 0..100;
    resets are epoch seconds. Every field but the id may be absent. project_dir is the folder the
    session started in."""
    session_id: SessionId
    model: str | None = None
    effort: str | None = None
    usage_5h: int | None = None
    usage_7d: int | None = None
    reset_5h: float | None = None
    reset_7d: float | None = None
    version: str | None = None
    project_dir: str | None = None
    session_name: str | None = None


@dataclass(frozen=True)
class TitleFacts:
    path: str | None = None
    session_name: str | None = None


@dataclass(frozen=True)
class OpeningOwed:
    pass


@dataclass(frozen=True)
class OpeningAwaitingFill:
    message_id: int


@dataclass(frozen=True)
class OpeningView:
    text: str
    complete: bool


@dataclass(frozen=True)
class TopicRecord:
    """Telegram-confirmed state of one topic, persisted in state.json."""
    thread_id: int
    title: str
    status_message_id: int | None = None
    status_text: str | None = None
    closed: CloseReason | None = None
    facts: TitleFacts = TitleFacts()
    opening: OpeningOwed | OpeningAwaitingFill | None = None


@dataclass(frozen=True)
class TopicView:
    """Desired state of one session's topic, derived from live state each reconcile."""
    session_id: SessionId
    title: str
    closed: CloseReason | None
    status_text: str
    facts: TitleFacts = TitleFacts()
    opening: OpeningView | None = None


class Priority(IntEnum):
    """Lower sends first. Asks and topic creates lead so a reserved budget slot reaches them."""
    ASK = 0
    LIFECYCLE = 1
    REPLY = 2
    NOTICE = 3
    PROGRESS = 4
    STATUS = 5


@dataclass(frozen=True)
class CreateTopic:
    session_id: SessionId
    title: str
    facts: TitleFacts = TitleFacts()


@dataclass(frozen=True)
class PostOpening:
    session_id: SessionId
    thread: int
    text: str
    complete: bool


@dataclass(frozen=True)
class EditOpening:
    session_id: SessionId
    thread: int
    message_id: int
    text: str


@dataclass(frozen=True)
class PostStatus:
    session_id: SessionId
    thread: int
    text: str


@dataclass(frozen=True)
class EditStatus:
    session_id: SessionId
    thread: int
    message_id: int
    text: str


@dataclass(frozen=True)
class RenameTopic:
    session_id: SessionId
    thread: int
    title: str
    facts: TitleFacts = TitleFacts()


@dataclass(frozen=True)
class ProbeTopic:
    """editForumTopic on the topic's own stored title: TOPIC_NOT_MODIFIED means the status message was
    deleted, TOPIC_ID_INVALID means the topic was. It holds the status slot, and text is the status
    text to record if the probe is refused."""
    session_id: SessionId
    thread: int
    title: str
    text: str


@dataclass(frozen=True)
class CloseTopic:
    session_id: SessionId
    thread: int
    reason: CloseReason


@dataclass(frozen=True)
class ReopenTopic:
    session_id: SessionId
    thread: int


@dataclass(frozen=True)
class SendNote:
    """A message that is an event, not derivable from state. Its note id indexes the durable outbox. reply_to is
    the owner's message a prompt reply answers; with reaction set, html is an emoji put on that message instead.
    keyboard, when set, is inline buttons (label, callback_data) rows."""
    session_id: str | None
    thread: int | None
    note: int
    html: str
    silent: bool
    priority: Priority
    reply_to: int | None = None
    reaction: bool = False
    keyboard: tuple = ()


@dataclass(frozen=True)
class MessagePost:
    """A conversation message into a topic: a reply's HTML parts, a silent prompt echo, or a one-liner.
    parts go out in one op so their order holds; a reply longer than a window is split into posts."""
    parts: tuple[str, ...]
    silent: bool
    html: bool
    priority: Priority
    # The owner's Telegram prompt this message answers. Only the first part replies to it.
    reply_to: int | None = None
    # An error reply: the prompt it answers gets a flame, not a party popper.
    error: bool = False


@dataclass(frozen=True)
class PostMessage:
    """One held conversation message, addressed to the session's current thread when it is sent. Its
    durable id orders it against the session's other messages, so a requeue keeps its place."""
    session_id: SessionId
    thread: int
    message: int
    post: MessagePost


@dataclass(frozen=True)
class PostAgentList:
    """One turn's whole subagent list, posted once and edited in place. list_id separates a later
    turn's message from an earlier one; it is not persisted, because the list is not."""
    session_id: SessionId
    thread: int
    list_id: int
    text: str


@dataclass(frozen=True)
class EditAgentList:
    session_id: SessionId
    thread: int
    message_id: int
    list_id: int
    text: str


@dataclass(frozen=True)
class DeleteStray:
    """A message Telegram accepted into General for a deleted topic. The Sender queues it at once;
    it never reaches core and is not persisted."""
    chat_id: int
    message_id: int
    sid8: str


@dataclass(frozen=True)
class DeleteMessage:
    """A progress message taken back out of its topic when the Stop reply carries the same text."""
    session_id: SessionId
    message_id: int


@dataclass(frozen=True)
class AnswerPress:
    callback_id: str
    text: str


@dataclass(frozen=True)
class PostAsk:
    """One message of a pane ask: a permission's only one, or one question of a question set. keyboard rows
    hold (label, callback_data) pairs."""
    session_id: SessionId
    thread: int
    ask: int
    text: str
    keyboard: tuple
    part: int = 0


@dataclass(frozen=True)
class EditAsk:
    """A posted ask message's new buttons, or with text, its new text and buttons."""
    session_id: SessionId
    message_id: int
    ask: int
    text: str | None
    keyboard: tuple
    part: int = 0


@dataclass(frozen=True)
class PostAskPrompt:
    """Other…'s ForceReply prompt for one question. A reply to it becomes that question's typed answer."""
    session_id: SessionId
    thread: int
    ask: int
    part: int
    text: str
    sequence: int


TopicOp = Union[CreateTopic, PostOpening, EditOpening, PostStatus, EditStatus, RenameTopic, ProbeTopic,
                CloseTopic, ReopenTopic, SendNote, PostMessage, PostAgentList, EditAgentList, DeleteStray,
                DeleteMessage, AnswerPress, PostAsk, EditAsk, PostAskPrompt]


class PaneAnswer(enum.Enum):
    """PermissionAnswer on a pane route. The value is the word answer.py takes."""
    DENY = "no"
    ALLOW_ONCE = "yes"
    ALWAYS_ALLOW = "always"
    AUTO_MODE = "auto"


class AnswerSource(enum.Enum):
    """Who answered an ask. Only VIBEJUMP and TELEGRAM travel on the wire; an install that predates the
    rename sends the legacy word mac."""
    VIBEJUMP = "vibejump"
    TELEGRAM = "telegram"
    TERMINAL = "terminal"

    @classmethod
    def from_wire(cls, value: object) -> "AnswerSource | None":
        if not isinstance(value, str):
            return None
        if value == "mac":
            return cls.VIBEJUMP
        return {cls.VIBEJUMP.value: cls.VIBEJUMP, cls.TELEGRAM.value: cls.TELEGRAM}.get(value)


class Machine(enum.Enum):
    """Where the session runs, relative to the machine running VibeJump."""
    LOCAL = "local"
    REMOTE = "remote"


def answer_label(source: AnswerSource, machine: Machine) -> str:
    """The place an ask's message names. Only a terminal's name depends on the machine."""
    if source is AnswerSource.VIBEJUMP:
        return "VibeJump"
    if source is AnswerSource.TELEGRAM:
        return "Telegram"
    return "Terminal (Remote Machine)" if machine is Machine.REMOTE else "Terminal (Local Machine)"


@dataclass(frozen=True)
class AnswerJob:
    """Run answer.py for a Telegram press, keyed only to the dialog whose screen id the ask recorded.
    callback_id is answered once its outcome is known. Hands skips a job still queued at deadline."""
    ask: int
    pane: PaneId
    answer: PaneAnswer
    expect: str
    screen: str
    callback_id: str
    deadline: float


@dataclass(frozen=True)
class QuestionJob:
    """Run answer.py's key script for a question set, keyed only to the dialog whose screen id the ask
    recorded. request is answer.py's stdin: the questions and the chosen answers. callback_id is the press
    that completed the set, or None for an Other… reply; session_id takes a reply's notice."""
    ask: int
    session_id: SessionId
    pane: PaneId
    request: str
    screen: str
    callback_id: str | None
    reply: str
    deadline: float


@dataclass(frozen=True)
class ProbeJob:
    """Ask answer.py whether the ask's pane shows a permission dialog, or with question a question dialog,
    and its screen id if it shows expect."""
    ask: int
    pane: PaneId
    expect: str
    question: bool = False


@dataclass(frozen=True)
class PromptJob:
    """Check a session's pane right before its prompt goes in. message_id is the owner's prompt, which finds the
    queue its outcome settles. lines never reach a log or an argument vector."""
    session_id: SessionId
    pane: PaneId
    message_id: int
    lines: tuple[str, ...]


@dataclass(frozen=True)
class ScreenJob:
    """Capture a session's pane for /screen. message_id is the owner's command message."""
    session_id: SessionId
    pane: PaneId
    message_id: int


@dataclass(frozen=True)
class KeyJob:
    """Send one allowlisted key to a session's pane for /esc, /interrupt, or /key."""
    session_id: SessionId
    pane: PaneId
    message_id: int
    key: commands.CommandKey


@dataclass(frozen=True)
class KillJob:
    """Kill a session's pane after its Confirm press."""
    session_id: SessionId
    pane: PaneId
    message_id: int


@dataclass(frozen=True)
class NowJob:
    """Type a /now prompt straight into a session's pane, busy box included. message_id is the /now message;
    lines never reach a log or an argument vector."""
    session_id: SessionId
    pane: PaneId
    message_id: int
    lines: tuple[str, ...]


HandsJob = Union[AnswerJob, QuestionJob, ProbeJob, PromptJob, ScreenJob, KeyJob, KillJob, NowJob]


@dataclass(frozen=True)
class AnswerSent:
    cleared: bool


@dataclass(frozen=True)
class AnswerRefused:
    """No key was sent. dialog says whether the pane still shows the ask's dialog."""
    dialog: bool
    error: str


@dataclass(frozen=True)
class AnswerUnknown:
    """answer.py did not report, so a key may have been sent."""


AnswerOutcome = Union[AnswerSent, AnswerRefused, AnswerUnknown]


@dataclass(frozen=True)
class AnswerDone:
    job: AnswerJob | QuestionJob
    outcome: AnswerOutcome


@dataclass(frozen=True)
class ProbeDone:
    """present is None when the probe could not run. screen is the dialog's id when it shows the ask's request."""
    job: ProbeJob
    present: bool | None
    screen: str | None = None


@dataclass(frozen=True)
class PromptDone:
    job: PromptJob
    outcome: Outcome


@dataclass(frozen=True)
class ScreenDone:
    job: ScreenJob
    html: str | None


@dataclass(frozen=True)
class KeyDone:
    """sent, busy (an answer holds the pane lock), or failed."""
    job: KeyJob
    outcome: str


@dataclass(frozen=True)
class KillDone:
    """killed, refused (not a Claude pane), or failed."""
    job: KillJob
    outcome: str


@dataclass(frozen=True)
class NowDone:
    job: NowJob
    outcome: commands.NowOutcome


@dataclass(frozen=True)
class KillConfirm:
    """An in-memory /kill Confirm button's token target. expiry is epoch seconds."""
    session_id: SessionId
    pane: PaneId
    message_id: int
    expires: float


@dataclass(frozen=True)
class OpResult:
    """The Sender's report for one op. reply carries ids from calls Telegram accepted before a final
    failure, so a partial requeue never repeats an accepted call and still reports its message id."""
    op: TopicOp
    result: ApiResult
    reply: Ok | None = None


@dataclass(frozen=True)
class MetaSeen:
    """A statusLine read: metas replace Session.meta. Panes travel only in PanesSeen."""
    metas: dict


@dataclass(frozen=True)
class TranscriptSeen:
    """The shell's transcript tail read: ((session_id, texts), ...), each text a main-thread block a tool call
    followed. Core posts them; it never opens a transcript itself."""
    entries: tuple = ()


@dataclass(frozen=True)
class AgentTicks:
    """The shell's transcript read for each running subagent: (session_id, agent_id, tokens,
    elapsed_ms). Core applies the numbers to the rows; it never opens a transcript itself."""
    entries: tuple = ()


@dataclass(frozen=True)
class PanesSeen:
    """A `tmux list-panes` scan. ok gates closing topics for absent panes."""
    ok: bool
    panes: tuple[PaneId, ...] = ()
