"""Pure topic reconcile: one TopicView per session -> diff against TopicRecord -> ops.

    views = core._views(now)
    ops   = topics.diff(views, records, inflight)

Because diff compares desired state with Telegram-confirmed state, a crash at any point
converges on the next run, and a replayed spool produces one diff of the final state.
Notes are events, not state, so they are not in TopicView; core emits them separately.

op_key uses one key per topic kind, so a close and a rename for the same session can be in
flight together. That differs from the sketch's single ("topic", sid) key, which would let
one op silently replace the other in the outbox.
"""
from __future__ import annotations

from typing import Mapping, Sequence

import reducer
from model import (AnswerPress, CloseReason, CloseTopic, CreateTopic, DeleteMessage, DeleteStray, EditAgentList, EditAsk,
                   EditOpening, EditStatus, Live, OpeningAwaitingFill, OpeningOwed, OpeningView,
                   PostAgentList, PostAsk, PostAskPrompt, PostMessage, PostOpening, PostStatus, Priority, ProbeTopic,
                   RenameTopic,
                   ReopenTopic, SendNote, SessionId, StatusMeta, TitleFacts, TopicOp, TopicRecord, TopicView)

TITLE_MAX_CODEPOINTS = 128
SEPARATOR = " · "


def host_label(raw: str) -> str:
    """The display host: the reachable address without a user@ prefix. Empty when none is set."""
    text = (raw or "").strip()
    if "@" in text:
        text = text.rsplit("@", 1)[1]
    return text


def title(host: str, path: str, name: str) -> str:
    dir = shorten(path)
    if not dir:
        return _cut(host + SEPARATOR + name, TITLE_MAX_CODEPOINTS)
    budget = TITLE_MAX_CODEPOINTS - len(host) - 2 * len(SEPARATOR) - len(name)
    if budget < 2:
        return _cut(host + SEPARATOR + name, TITLE_MAX_CODEPOINTS)
    return host + SEPARATOR + _cut(dir, budget) + SEPARATOR + name


def _cut(text: str, limit: int) -> str:
    return text[:limit]


def name(session_id: SessionId, custom: str | None, session_name: str | None) -> str:
    for candidate in (custom, session_name):
        clean = (candidate or "").strip()
        if clean:
            return clean
    return session_id[:8]


def facts(project_dir: str | None, session_name: str | None, shown: TitleFacts, cwd: str) -> TitleFacts:
    path = next((p for p in (project_dir, shown.path, cwd) if p), None)
    return TitleFacts(path, session_name if session_name is not None else shown.session_name)


def abbreviate(path: str, home: str) -> str:
    root = home[:-1] if len(home) > 1 and home.endswith("/") else home
    if not root or root == "/":
        return path
    if path == root:
        return "~"
    if path.startswith(root + "/"):
        return "~" + path[len(root):]
    return path


def shorten(path: str) -> str:
    """The short folder a title shows: home and root stay whole, a one-level folder stays exact
    because it is already short, and a deeper path keeps only its last component."""
    if not path or path in ("~", "/"):
        return path
    if path.startswith("~/"):
        rest = path[2:]
    elif path.startswith("/"):
        rest = path[1:]
    else:
        rest = path
    parts = [part for part in rest.split("/") if part]
    if len(parts) <= 1:
        return path
    return "…/" + parts[-1]


def opening(version: str | None, model: str | None, effort: str | None, path: str) -> OpeningView:
    lines = [f"Claude Code v{version}" if version is not None else "Claude Code"]
    if model is not None and effort is not None:
        lines.append(f"{model} with {effort} effort")
    elif model is not None:
        lines.append(model)
    elif effort is not None:
        lines.append(f"{effort} effort")
    if path:
        lines.append(path)
    return OpeningView("\n".join(lines), version is not None and model is not None)


def status_text(live: Live, meta: StatusMeta | None, read_only: bool, now: float) -> str:
    """The pinned status message: reducer.status_label, then model and effort, then 5h and 7d usage,
    then subagent, background-job, and task counts, then a read-only line. Deterministic."""
    lines = [reducer.status_label(live)]
    if meta is not None:
        who = _person(meta)
        if who:
            lines.append(who)
        usage = _usage(meta, now)
        if usage:
            lines.append(usage)
    counts = _counts(live.work)
    if counts:
        lines.append(counts)
    if read_only:
        lines.append("read-only from Telegram")
    return "\n".join(lines)


def _person(meta: StatusMeta) -> str:
    model = (meta.model or "").strip() or None
    effort = (meta.effort or "").strip() or None
    if effort is not None:
        lowered = effort.lower()
        effort = "XHigh" if lowered == "xhigh" else lowered.capitalize()
    if model and effort:
        return f"{model} · {effort}"
    return model or effort or ""


def _usage(meta: StatusMeta, now: float) -> str:
    parts: list[str] = []
    for label, used, reset in (("5h", meta.usage_5h, meta.reset_5h),
                               ("7d", meta.usage_7d, meta.reset_7d)):
        if used is None:
            continue
        if reset is not None and reset <= now:
            continue
        parts.append(f"{label} {round(100 - used)}% left")
    return " · ".join(parts)


def _counts(work) -> str:
    parts: list[str] = []
    subagents = sum(1 for run in work.subagents if not run.ended)
    if subagents:
        parts.append(f"{subagents} subagent" + ("" if subagents == 1 else "s"))
    jobs = len(work.background_jobs)
    if jobs:
        parts.append(f"{jobs} background job" + ("" if jobs == 1 else "s"))
    summary = reducer.task_summary(work)
    if summary:
        parts.append(summary)
    return " · ".join(parts)


def op_key(op: TopicOp) -> tuple:
    if isinstance(op, CreateTopic):
        return ("topic", "create", op.session_id)
    if isinstance(op, CloseTopic):
        return ("topic", "close", op.session_id)
    if isinstance(op, ReopenTopic):
        return ("topic", "reopen", op.session_id)
    if isinstance(op, RenameTopic):
        return ("topic", "rename", op.session_id)
    if isinstance(op, (PostOpening, EditOpening)):
        return ("opening", op.session_id)
    if isinstance(op, (PostStatus, EditStatus, ProbeTopic)):
        return ("status", op.session_id)
    if isinstance(op, SendNote):
        return ("note", op.note)
    if isinstance(op, PostMessage):
        return ("message", op.message)
    if isinstance(op, PostAgentList):
        return ("agentlist", op.session_id, op.list_id)
    if isinstance(op, EditAgentList):
        return ("agentedit", op.session_id, op.list_id)
    if isinstance(op, DeleteStray):
        return ("stray", op.chat_id, op.message_id)
    if isinstance(op, DeleteMessage):
        return ("delete", op.session_id, op.message_id)
    if isinstance(op, AnswerPress):
        return ("press", op.callback_id)
    if isinstance(op, PostAsk):
        return ("ask", op.ask, op.part)
    if isinstance(op, EditAsk):
        return ("askedit", op.ask, op.part)
    if isinstance(op, PostAskPrompt):
        return ("askprompt", op.ask, op.part, op.sequence)
    raise TypeError("unknown topic op")


def priority(op: TopicOp) -> Priority:
    if isinstance(op, (CreateTopic, DeleteStray)):
        # A stray delete and a create are both leading. On this host a create is ASK, so the delete
        # takes the same tier and its earlier sequence keeps it ahead of the recreate.
        return Priority.ASK
    if isinstance(op, (CloseTopic, ReopenTopic, RenameTopic)):
        return Priority.LIFECYCLE
    if isinstance(op, SendNote):
        return op.priority
    if isinstance(op, PostMessage):
        return op.post.priority
    if isinstance(op, DeleteMessage):
        return Priority.REPLY
    if isinstance(op, (PostAgentList, EditAgentList)):
        return Priority.REPLY
    if isinstance(op, (PostOpening, EditOpening)):
        return Priority.NOTICE
    if isinstance(op, (PostStatus, EditStatus, ProbeTopic)):
        return Priority.STATUS
    if isinstance(op, (AnswerPress, PostAsk, EditAsk, PostAskPrompt)):
        return Priority.ASK
    raise TypeError("unknown topic op")


def paced(op: TopicOp) -> bool:
    """A callback answer posts nothing into the chat, whose group limit counts messages, so it keeps none of the
    chat's pacing, as on the Local Machine: it goes inside the 1 s gap without restarting it (S3.2a), spends no slot of the
    20-per-61 s window, and no held tier holds it. A press's answer never waits behind an edit or a full window."""
    return not isinstance(op, AnswerPress)


def post_thread(op: TopicOp) -> int | None:
    """The topic a new message from this op lands in, or None for an edit, a topic op, or a General note.
    A topic's posts go out in queue order whatever their priority, so a prompt echo stays above the next ask."""
    if isinstance(op, (PostOpening, PostStatus, PostMessage, PostAgentList, PostAsk, PostAskPrompt, SendNote)):
        return op.thread
    return None


def status_topic(op: TopicOp) -> int | None:
    if isinstance(op, (PostStatus, EditStatus)):
        return op.thread
    return None


def cost(op: TopicOp) -> int:
    """Budget slots the op spends: a status send plus its pin, or a close with its notice, costs 2."""
    if isinstance(op, PostStatus):
        return 2
    if isinstance(op, CloseTopic):
        return 2 if op.reason in (CloseReason.ENDED, CloseReason.KILLED) else 1
    if isinstance(op, PostMessage):
        return len(op.post.parts)
    return 1


def settled(record: TopicRecord) -> bool:
    """The topic's opening and pinned status are posted or refused, so later messages may follow."""
    return not isinstance(record.opening, OpeningOwed) and record.status_message_id is not None


def diff(views: Mapping[SessionId, TopicView], records: Mapping[SessionId, TopicRecord],
         inflight: frozenset, owed: frozenset = frozenset()) -> Sequence[TopicOp]:
    """Ops that move Telegram from `records` toward `views`. Pure and deterministic.

    Never emits an op whose key is in `inflight`. `owed` holds the sessions with held messages.
    A view with no record creates one, even a closed view that still owes messages, and emits
    nothing else for that session. A close is a session's last op: it waits until the opening and
    the pinned status are settled and nothing is owed. A closing view still posts its opening and
    status but edits neither; an open view edits the status only when the rendered text changed.
    """
    ops: list[TopicOp] = []
    for session_id in sorted(views):
        view = views[session_id]
        record = records.get(session_id)
        if record is None:
            if view.closed is None or session_id in owed:
                _append(ops, CreateTopic(session_id, view.title, view.facts), inflight)
            continue
        closing = record.closed is None and view.closed is not None
        if closing:
            if settled(record) and session_id not in owed:
                _append(ops, CloseTopic(session_id, record.thread_id, view.closed), inflight)
        elif record.closed is not None and view.closed is None:
            _append(ops, ReopenTopic(session_id, record.thread_id), inflight)
        if record.title != view.title:
            _append(ops, RenameTopic(session_id, record.thread_id, view.title, view.facts), inflight)
        if view.closed is not None and not closing:
            continue
        if record.closed is None and view.opening is not None:
            if isinstance(record.opening, OpeningOwed):
                _append(ops, PostOpening(session_id, record.thread_id, view.opening.text,
                                         view.opening.complete), inflight)
            elif isinstance(record.opening, OpeningAwaitingFill) and view.opening.complete and not closing:
                _append(ops, EditOpening(session_id, record.thread_id, record.opening.message_id,
                                         view.opening.text), inflight)
        if not isinstance(record.opening, OpeningOwed):
            if record.status_message_id is None:
                _append(ops, PostStatus(session_id, record.thread_id, view.status_text), inflight)
            elif record.status_text != view.status_text and not closing:
                _append(ops, EditStatus(session_id, record.thread_id, record.status_message_id,
                                        view.status_text), inflight)
    return ops


def _append(ops: list[TopicOp], op: TopicOp, inflight: frozenset) -> None:
    if op_key(op) not in inflight:
        ops.append(op)
