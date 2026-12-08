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
from model import (AnswerPress, CloseReason, CloseTopic, CreateTopic, EditStatus, Live, PostStatus,
                   Priority, RenameTopic, ReopenTopic, SendNote, SessionId, StatusMeta, TopicOp,
                   TopicRecord, TopicView)

TITLE_MAX_CODEPOINTS = 128


def title(cwd: str, name: str | None, session_id: SessionId) -> str:
    """`<folder> · <name>`, cut to 128 code points.

    The folder is the last non-empty component of cwd, or the session-id prefix when cwd is
    bare. A name that is missing or equals the folder falls back to the prefix, so
    `claude-kubespray` in `kubespray` titles as `kubespray · 41503308`.
    """
    folder = _folder(cwd)
    short = session_id[:8]
    folder = folder or short
    clean = (name or "").strip() or None
    if clean is None or clean == folder:
        clean = short
    full = folder if folder == clean else f"{folder} · {clean}"
    return full[:TITLE_MAX_CODEPOINTS]


def _folder(cwd: str) -> str:
    for part in reversed((cwd or "").split("/")):
        if part:
            return part
    return ""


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
    if isinstance(op, (PostStatus, EditStatus)):
        return ("status", op.session_id)
    if isinstance(op, SendNote):
        return ("note", op.note)
    if isinstance(op, AnswerPress):
        return ("press", op.callback_id)
    raise TypeError("unknown topic op")


def priority(op: TopicOp) -> Priority:
    if isinstance(op, CreateTopic):
        return Priority.ASK
    if isinstance(op, (CloseTopic, ReopenTopic, RenameTopic)):
        return Priority.LIFECYCLE
    if isinstance(op, SendNote):
        return op.priority
    if isinstance(op, (PostStatus, EditStatus)):
        return Priority.STATUS
    if isinstance(op, AnswerPress):
        return Priority.ASK
    raise TypeError("unknown topic op")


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
    return 1


def diff(views: Mapping[SessionId, TopicView], records: Mapping[SessionId, TopicRecord],
         inflight: frozenset) -> Sequence[TopicOp]:
    """Ops that move Telegram from `records` toward `views`. Pure and deterministic.

    Never emits an op whose key is in `inflight`. A view with no record creates one and emits
    nothing else for that session. A status post or edit is emitted only for an open view, and
    an edit only when the rendered text changed. A closed view emits no status work.
    """
    ops: list[TopicOp] = []
    for session_id in sorted(views):
        view = views[session_id]
        record = records.get(session_id)
        if record is None:
            if view.closed is None:
                _append(ops, CreateTopic(session_id, view.title), inflight)
            continue
        if record.closed is None and view.closed is not None:
            _append(ops, CloseTopic(session_id, record.thread_id, view.closed), inflight)
        elif record.closed is not None and view.closed is None:
            _append(ops, ReopenTopic(session_id, record.thread_id), inflight)
        if record.title != view.title:
            _append(ops, RenameTopic(session_id, record.thread_id, view.title), inflight)
        if view.closed is None:
            if record.status_message_id is None:
                _append(ops, PostStatus(session_id, record.thread_id, view.status_text), inflight)
            elif record.status_text != view.status_text:
                _append(ops, EditStatus(session_id, record.thread_id, record.status_message_id,
                                        view.status_text), inflight)
    return ops


def _append(ops: list[TopicOp], op: TopicOp, inflight: frozenset) -> None:
    if op_key(op) not in inflight:
        ops.append(op)
