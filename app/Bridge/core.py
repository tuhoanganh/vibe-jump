"""All domain state for the bridge, on one thread. No file, network, or clock I/O; a SafeLog may be
handed in at start so ids and counts reach bridge.log without core opening a file.

sessions, topic records, durable notes, the spool cursor, and last_update_id move together. The
caller commits snapshot() in one state.json write before any op or ack leaves the process, so a
spool record or update is applied exactly once relative to disk. Every handle() reconciles once:
topics.diff reproduces the topic ops from state, and pending notes are released in id order.

The durable outbox is `notes`: the messages that are events and cannot be derived from state.
Creates, status, renames, closes, and reopens are derived, so they are never persisted. A note
leaves only when Telegram confirms it.
"""
from __future__ import annotations

import os
import re
from dataclasses import dataclass, replace
from typing import Sequence

import conversation
import reducer
import store
import subagents
import topics
from model import (AnswerPress, AskLedger, CloseReason, CloseTopic, Command, CreateTopic, Cursor,
                   Done, Drop, DropReason, EditAgentList, EditOpening, EditStatus, Ended, EventKind, Live,
                   MessagePost, MetaSeen, NotModified, Ok, OpeningAwaitingFill, OpeningOwed, OpResult,
                   PaneId, PanesSeen, Pinned, PostAgentList, PostMessage, PostOpening, PostStatus, Press,
                   Priority, ProbeTopic, RecordKind, Refused, ReopenTopic, RenameTopic, SendNote, SessionId,
                   SpoolBatch, StatusMeta, Text, ThreadGone, TitleFacts, TopicOp, TopicRecord, TopicView,
                   Update)

SPOOL_TICK_S = 0.25

_SID_RE = re.compile(r"[A-Za-z0-9]{1,8}")


class _Poison(Exception):
    """A record that cannot become domain state. Counted; the cursor still advances."""


@dataclass
class Stats:
    records: int = 0
    hooks: int = 0
    skipped: int = 0
    poison: int = 0
    phases: int = 0
    torn: int = 0


@dataclass
class TurnNotice:
    """One turn's one-liner bookkeeping. A reply already says the session waits, so an idle
    notification adds its line only in a turn that ended without one, and only once."""
    replied: bool = False
    idle_posted: bool = False


@dataclass
class Session:
    id: SessionId
    live: Live
    pane: PaneId | None = None
    name: str | None = None
    archived: bool = False
    pane_gone: bool = False
    meta: StatusMeta | None = None
    ask: AskLedger | None = None


@dataclass(frozen=True)
class Note:
    """One durable outbox entry. Persisted as [id, session_id, html, silent, priority] until
    Telegram confirms it. This is the only reply text state.json holds."""
    session_id: str | None
    html: str
    silent: bool
    priority: Priority


@dataclass(frozen=True)
class HeldMessage:
    """One unsent conversation message, persisted until Telegram confirms or refuses it. Its
    topic's close waits for it."""
    session_id: SessionId
    post: MessagePost


@dataclass
class AgentState:
    """One turn's subagent list and the message it lives in. list_id separates a later turn's message
    from an earlier one; text is what Telegram last confirmed or what a failed attempt taught us not to
    repeat. Never persisted: a restart starts a fresh list."""
    list_id: int
    agents: subagents.AgentList
    message_id: int | None = None
    text: str | None = None


@dataclass(frozen=True)
class Effects:
    """What one handle() asks the shell to do, in this order. The order is the commit point."""
    commit: bool
    acked: int | None = None
    ops: tuple[TopicOp, ...] = ()


class Core:
    def __init__(self, saved: store.Saved, metas: dict | None = None, log=None,
                 home: str | None = None, host: str = "Local") -> None:
        self._logger = log
        self.home = home if home is not None else os.path.expanduser("~")
        self.host = host
        self.sessions: dict[SessionId, Session] = {}
        self.topics: dict[SessionId, TopicRecord] = {}
        self.notes: dict[int, Note] = {}
        self.messages: dict[int, HeldMessage] = {}
        self.agent_lists: dict[SessionId, AgentState] = {}
        self.next_list = 1
        self.inflight: set[tuple] = set()
        self.create_refused: set[SessionId] = set()
        self.drops = {reason: 0 for reason in DropReason}
        self.cursor = Cursor(saved.spool_inode, saved.spool_offset)
        self.last_update_id = saved.last_update_id
        self.bot_id = saved.bot_id
        self.avatar_hash = saved.avatar_hash
        self.pins = dict(saved.pins)
        self.next_note = saved.next_note
        self.next_message = saved.next_message
        self.echoes = conversation.Echoes()
        self.turn_notices: dict[SessionId, TurnNotice] = {}
        self.last_stats = Stats()
        self.dropped = 0
        self.replays = 0
        self._pending_ops: list[TopicOp] = []
        self._restore(saved)
        if metas:
            for session_id, meta in metas.items():
                session = self.sessions.get(session_id)
                if session is not None:
                    session.meta = meta

    @classmethod
    def start(cls, saved: store.Saved, metas: dict | None = None, log=None,
              home: str | None = None, host: str = "Local") -> "Core":
        return cls(saved, metas, log, home, host)

    def _restore(self, saved: store.Saved) -> None:
        for raw_sid, obj in saved.sessions.items():
            live = reducer.from_state(obj)
            if live is None:
                self.dropped += 1
                continue
            session_id = SessionId(raw_sid)
            self.sessions[session_id] = Session(session_id, live)
        for raw_sid, obj in saved.topics.items():
            record = _topic_from(obj)
            if record is not None:
                self.topics[SessionId(raw_sid)] = record
        for raw_sid, name in saved.names.items():
            session = self.sessions.get(SessionId(raw_sid))
            if session is not None:
                session.name = name
        for raw_sid in saved.archived:
            session = self.sessions.get(SessionId(raw_sid))
            if session is not None:
                session.archived = True
        for raw_sid, raw_pane in saved.panes.items():
            session = self.sessions.get(SessionId(raw_sid))
            if session is not None:
                session.pane = PaneId.parse(raw_pane)
        for raw_sid in saved.panes_gone:
            session = self.sessions.get(SessionId(raw_sid))
            if session is not None:
                session.pane_gone = True
        for item in saved.notes:
            parsed = _note_from(item)
            if parsed is not None:
                self.notes[parsed[0]] = parsed[1]
        if self.notes:
            self.next_note = max(self.next_note, max(self.notes) + 1)
        for item in saved.messages:
            parsed = _held_from(item)
            if parsed is not None:
                self.messages[parsed[0]] = parsed[1]
        if self.messages:
            self.next_message = max(self.next_message, max(self.messages) + 1)

    def handle(self, msgs: Sequence[object], now: float) -> Effects:
        changed = False
        saw_update = False
        self.last_stats = Stats()
        self._pending_ops = []
        for msg in msgs:
            if isinstance(msg, SpoolBatch):
                before = self.cursor
                self._merge_stats(self._apply_batch(msg, now))
                if self.cursor != before:
                    changed = True
            elif isinstance(msg, Update):
                saw_update = True
                if self._on_update(msg, now):
                    changed = True
            elif isinstance(msg, OpResult):
                if self._on_result(msg, now):
                    changed = True
            elif isinstance(msg, MetaSeen):
                self._on_meta(msg)
            elif isinstance(msg, PanesSeen):
                if self._on_panes(msg):
                    changed = True
        ops = list(self._pending_ops)
        for op in ops:
            self.inflight.add(topics.op_key(op))
        ops.extend(self._reconcile(now))
        acked = self.last_update_id if saw_update else None
        return Effects(commit=changed, acked=acked, ops=tuple(ops))

    def snapshot(self) -> store.Saved:
        sessions = {str(sid): reducer.to_state(reducer.redact(session.live))
                    for sid, session in self.sessions.items()}
        topic_state = {
            str(sid): {
                "thread_id": record.thread_id,
                "title": record.title,
                "status_message_id": record.status_message_id,
                "status_text": record.status_text,
                "closed": record.closed.value if record.closed is not None else None,
                "path": record.facts.path,
                "session_name": record.facts.session_name,
                "opening": _opening_to(record.opening),
            }
            for sid, record in self.topics.items()
        }
        names = {str(sid): s.name for sid, s in self.sessions.items() if s.name is not None}
        archived = [str(sid) for sid, s in self.sessions.items() if s.archived]
        panes = {str(sid): s.pane.value for sid, s in self.sessions.items() if s.pane is not None}
        panes_gone = [str(sid) for sid, s in self.sessions.items() if s.pane_gone]
        notes = [[nid, note.session_id, note.html, note.silent, int(note.priority)]
                 for nid, note in self.notes.items()]
        messages = [[mid, str(held.session_id), list(held.post.parts), held.post.silent,
                     held.post.html, int(held.post.priority)]
                    for mid, held in self.messages.items()]
        return store.Saved(
            last_update_id=self.last_update_id,
            bot_id=self.bot_id,
            spool_inode=self.cursor.inode,
            spool_offset=self.cursor.offset,
            sessions=sessions,
            topics=topic_state,
            names=names,
            archived=archived,
            panes=panes,
            panes_gone=panes_gone,
            notes=notes,
            messages=messages,
            next_note=self.next_note,
            next_message=self.next_message,
            pins=dict(self.pins),
            avatar_hash=self.avatar_hash,
        )

    def take_drops(self) -> dict:
        current = {reason: self.drops[reason] for reason in DropReason if self.drops[reason]}
        for reason in DropReason:
            self.drops[reason] = 0
        return current

    def take_replays(self) -> int:
        current = self.replays
        self.replays = 0
        return current

    def _apply_batch(self, batch: SpoolBatch, now: float) -> Stats:
        stats = Stats(torn=batch.torn)
        for record in batch.records:
            stats.records += 1
            try:
                word, phase, session_id = self._on_record(record, now)
            except Exception:
                stats.poison += 1
                if self._logger is not None:
                    self._logger.event("spool poison", kind=record.kind)
                continue
            if word == "hook":
                stats.hooks += 1
                if phase is not None:
                    stats.phases += 1
                    self._log("spool phase", sid=_sid8(session_id), to=phase)
            elif word == "skipped":
                stats.skipped += 1
        self.cursor = batch.cursor
        return stats

    def _on_record(self, record, now: float) -> tuple[str, str | None, SessionId | None]:
        if record.kind is RecordKind.HOOK:
            return self._on_hook(record, now)
        if record.kind is RecordKind.NOTIFY:
            self._on_notify(record)
            return "notify", None, None
        return "skipped", None, None

    def _on_hook(self, record, now: float) -> tuple[str, str | None, SessionId | None]:
        event = reducer.decode(record.body)
        if event is None:
            raise _Poison()
        session_id = event.session_id
        session = self.sessions.get(session_id)
        base = session.live if session is not None else reducer.fresh(event)
        live, change = reducer.apply(base, event)
        if session is None:
            session = Session(session_id, live)
            self.sessions[session_id] = session
        else:
            session.live = live
        if record.pane is not None:
            session.pane = record.pane
            session.pane_gone = False
        if event.kind is EventKind.SESSION_START:
            session.archived = False
            self.create_refused.discard(session_id)
        elif event.kind in (EventKind.USER_PROMPT_SUBMIT, EventKind.PERMISSION_REQUEST):
            session.archived = False
        self._subagents(event)
        self._conversation(event, change, session_id, now)
        phase = reducer.phase_kind(change.new) if change is not None else None
        return "hook", phase, session_id

    def _conversation(self, event, change, session_id: SessionId, now: float) -> None:
        """Hold the reply, echo, or one-liner a hook event produces, under the Mac's gates."""
        if event.agent is not None:
            return
        kind = event.kind
        if kind is EventKind.USER_PROMPT_SUBMIT:
            posts = conversation.posts_for(event)
            if not posts:
                return
            self.turn_notices[session_id] = TurnNotice()
            if self.echoes.matches(event.prompt or "", session_id, now):
                self._log(f"tg echo skipped {_sid8(session_id)}")
                return
            for post in posts:
                self._hold(session_id, post)
            return
        if kind is EventKind.STOP:
            # The reply ignores the panel's Finished rule. A turn that leaves background work running, or a
            # system turn, still ends with text the owner reads. A repeated Stop at done changes no phase.
            if change is None or not isinstance(change.new, Done):
                return
        elif kind in (EventKind.PRE_COMPACT, EventKind.POST_COMPACT):
            if change is None:
                return
        elif kind not in (EventKind.NOTIFICATION, EventKind.STOP_FAILURE):
            return
        posts = conversation.posts_for(event)
        notice = self._turn_notice(session_id)
        if posts and kind is EventKind.STOP:
            notice.replied = True
        elif posts and kind is EventKind.NOTIFICATION and event.notification_type == "idle_prompt":
            if notice.replied or notice.idle_posted:
                return
            notice.idle_posted = True
        for post in posts:
            self._hold(session_id, post)

    def _turn_notice(self, session_id: SessionId) -> TurnNotice:
        notice = self.turn_notices.get(session_id)
        if notice is None:
            notice = TurnNotice()
            self.turn_notices[session_id] = notice
        return notice

    def _hold(self, session_id: SessionId, post: MessagePost) -> None:
        message_id = self.next_message
        self.next_message += 1
        self.messages[message_id] = HeldMessage(session_id, post)

    def _subagents(self, event) -> None:
        """A turn's subagent list, held to the Mac's SubagentList. A user prompt starts a fresh turn;
        an Agent call names the subagent the next start reports; a stop reads its transcript's numbers."""
        session_id = event.session_id
        kind = event.kind
        if kind is EventKind.USER_PROMPT_SUBMIT:
            if reducer.display_prompt(event.prompt or "") is None:
                return
            state = self.agent_lists.get(session_id)
            if state is None:
                return
            state.agents.start_turn()
            state.message_id = None
            state.text = None
            state.list_id = self._next_list_id()
            return
        if kind is EventKind.PRE_TOOL_USE:
            if event.agent is not None or event.tool is None or event.tool.name != "Agent":
                return
            state = self._agent_state(session_id)
            state.agents.call(_tool_input(event.tool.input, "subagent_type") or "agent",
                              _tool_input(event.tool.input, "description"))
            return
        if kind is EventKind.SUBAGENT_START and event.agent is not None:
            path = subagents.meta_path(str(session_id), event.transcript_path, event.agent.id, None)
            self._agent_state(session_id).agents.start(
                event.agent.id, event.agent.type, subagents.meta(path))
            return
        if kind is EventKind.SUBAGENT_STOP and event.agent is not None:
            state = self._agent_state(session_id)
            path = subagents.transcript_path(str(session_id), event.transcript_path, event.agent.id,
                                             event.agent_transcript_path)
            meta = subagents.meta(subagents.meta_path(str(session_id), event.transcript_path,
                                                      event.agent.id, event.agent_transcript_path))
            state.agents.stop(event.agent.id, event.agent.type, subagents.stats(path), meta)

    def _agent_state(self, session_id: SessionId) -> AgentState:
        state = self.agent_lists.get(session_id)
        if state is None:
            state = AgentState(self._next_list_id(), subagents.AgentList())
            self.agent_lists[session_id] = state
        return state

    def _next_list_id(self) -> int:
        value = self.next_list
        self.next_list += 1
        return value

    def remember_prompt(self, text: str, session_id: SessionId, now: float) -> None:
        """The prompt path records the text it pasted, so the echo it causes is not posted back."""
        self.echoes.remember(text, session_id, now)

    def _on_notify(self, record) -> None:
        body = record.body
        raw_sid = body.get("sessionId")
        if not isinstance(raw_sid, str):
            raise _Poison()
        session = self.sessions.get(SessionId(raw_sid))
        if session is None:
            return
        if isinstance(body.get("rename"), str):
            session.name = body["rename"].strip() or None
        if "archive" in body and not _effective_ask(session):
            session.archived = True
        if "unarchive" in body:
            session.archived = False

    def _on_update(self, update: Update, now: float) -> bool:
        if update.update_id <= self.last_update_id:
            self.replays += 1
            return False
        self.last_update_id = update.update_id
        if update.pin is not None:
            self.pins[update.pin.username] = update.pin.user_id
            self._log("tg pin", user=f"@{update.pin.username}", id=update.pin.user_id)
        item = update.item
        if isinstance(item, Drop):
            self.drops[item.reason] += 1
            return True
        if isinstance(item, Pinned):
            self._on_pinned(item)
            return True
        if isinstance(item, (Text, Command)):
            self._on_inbound(item)
            return True
        if isinstance(item, Press):
            self._pending_ops.append(AnswerPress(item.callback_id, "expired"))
            return True
        return True

    def _on_inbound(self, item) -> None:
        thread = item.thread
        if thread is None:
            self._add_note(None, "Not yet", True, Priority.NOTICE)
            return
        session_id, record = self._topic_by_thread(thread)
        if record is None:
            self.drops[DropReason.TOPIC] += 1
            return
        if record.closed is not None:
            self._add_note(str(session_id), "This session has ended", False, Priority.NOTICE)
            return
        self._add_note(str(session_id), "Not yet", True, Priority.NOTICE)

    def _on_pinned(self, item: Pinned) -> None:
        session_id = None
        if item.thread is not None:
            session_id, record = self._topic_by_thread(item.thread)
            if record is None:
                self.drops[DropReason.TOPIC] += 1
                return
        self._add_note(None if session_id is None else str(session_id), "Pinned, send it again", False,
                       Priority.NOTICE)

    def _add_note(self, session_id: str | None, html: str, silent: bool, priority: Priority) -> None:
        note_id = self.next_note
        self.next_note += 1
        self.notes[note_id] = Note(session_id, html, silent, priority)

    def _topic_by_thread(self, thread: int) -> tuple[SessionId | None, TopicRecord | None]:
        for session_id, record in self.topics.items():
            if record.thread_id == thread:
                return session_id, record
        return None, None

    def _on_result(self, result: OpResult, now: float) -> bool:
        op = result.op
        self.inflight.discard(topics.op_key(op))
        if isinstance(result.result, ThreadGone):
            if result.result.misrouted is not None:
                session_id = _op_session(op)
                if session_id is not None:
                    self._log("tg topic misrouted", sid=_sid8(session_id), thread=result.result.misrouted)
            if isinstance(op, ProbeTopic):
                self._log("tg topic probe", sid=_sid8(op.session_id), thread=op.thread, state="gone")
            if isinstance(op, PostMessage):
                self._log(f"tg message requeued {_sid8(op.session_id)}")
            if isinstance(op, (PostAgentList, EditAgentList)):
                self._reset_agent_message(op.session_id, op.list_id)
                self._log(f"tg list requeued {_sid8(op.session_id)}")
            return self._forget(op)
        if isinstance(result.result, (Ok, NotModified)):
            return self._apply(op, result.reply, refused=False)
        return self._apply(op, result.reply, refused=True)

    def _forget(self, op: TopicOp) -> bool:
        """Drop the record the op addressed. A gone answer or failed edit that names an older
        thread says nothing about the topic that replaced it, so it is ignored."""
        session_id = _op_session(op)
        if session_id is None:
            return False
        record = self.topics.get(session_id)
        if record is None:
            return False
        op_thread = getattr(op, "thread", None)
        if op_thread is not None and op_thread != record.thread_id:
            return False
        self.topics.pop(session_id, None)
        self._drop_session_inflight(session_id)
        state = self.agent_lists.get(session_id)
        if state is not None:
            state.message_id = None
            state.text = None
        self._log("tg topic gone", sid=_sid8(session_id), thread=record.thread_id)
        return True

    def _drop_session_inflight(self, session_id: SessionId) -> None:
        drop = set()
        for key in self.inflight:
            if len(key) == 3 and key[0] == "topic" and key[2] == session_id:
                drop.add(key)
            elif len(key) == 2 and key[0] in ("status", "opening", "agentlist", "agentedit") \
                    and key[1] == session_id:
                drop.add(key)
            elif len(key) == 2 and key[0] == "note" and _note_session(self.notes.get(key[1])) == session_id:
                drop.add(key)
            elif len(key) == 2 and key[0] == "message":
                held = self.messages.get(key[1])
                if held is not None and held.session_id == session_id:
                    drop.add(key)
        self.inflight -= drop

    def _apply(self, op: TopicOp, reply, refused: bool) -> bool:
        if isinstance(op, PostAgentList):
            return self._apply_agent_post(op, reply, refused)
        if isinstance(op, EditAgentList):
            return self._apply_agent_edit(op, refused)
        if refused and not isinstance(op, PostMessage):
            self._log("tg op failed", kind=_kind_word(op))
        if isinstance(op, CreateTopic):
            return self._apply_create(op, reply, refused)
        if isinstance(op, PostOpening):
            record = self.topics.get(op.session_id)
            if record is None:
                return False
            message_id = reply.message_id if reply is not None else None
            fill = None if refused or op.complete or message_id is None else OpeningAwaitingFill(message_id)
            self.topics[op.session_id] = replace(record, opening=fill)
            if not refused:
                self._log("tg opening post", sid=_sid8(op.session_id), thread=op.thread)
            return True
        if isinstance(op, EditOpening):
            record = self.topics.get(op.session_id)
            if record is None:
                return False
            self.topics[op.session_id] = replace(record, opening=None)
            if not refused:
                self._log("tg opening fill", sid=_sid8(op.session_id))
            return True
        if isinstance(op, PostStatus):
            record = self.topics.get(op.session_id)
            if record is None:
                return False
            message_id = reply.message_id if reply is not None and reply.message_id is not None \
                else record.status_message_id
            if message_id is None:
                message_id = 0
            self.topics[op.session_id] = replace(record, status_message_id=message_id,
                                                 status_text=op.text)
            self._log("tg status post", sid=_sid8(op.session_id))
            return True
        if isinstance(op, EditStatus):
            record = self.topics.get(op.session_id)
            if record is None:
                return False
            if refused:
                # A failed edit of a replaced topic's status says nothing about the topic that
                # replaced it; reconciling plans the new topic's status instead of probing.
                if record.thread_id != op.thread:
                    return False
                self._pending_ops.append(ProbeTopic(op.session_id, record.thread_id, record.title, op.text))
                return False
            self.topics[op.session_id] = replace(record, status_text=op.text)
            self._log("tg status edit", sid=_sid8(op.session_id))
            return True
        if isinstance(op, ProbeTopic):
            record = self.topics.get(op.session_id)
            if record is None:
                return False
            if refused:
                self.topics[op.session_id] = replace(record, status_text=op.text)
                return True
            self._log("tg topic probe", sid=_sid8(op.session_id), thread=op.thread, state="alive")
            self.topics[op.session_id] = replace(record, status_message_id=None, status_text=None)
            return True
        if isinstance(op, RenameTopic):
            record = self.topics.get(op.session_id)
            if record is None:
                return False
            self.topics[op.session_id] = replace(record, title=op.title, facts=op.facts)
            self._log("tg topic rename", sid=_sid8(op.session_id), thread=op.thread)
            return True
        if isinstance(op, CloseTopic):
            record = self.topics.get(op.session_id)
            if record is None:
                return False
            self.topics[op.session_id] = replace(record, closed=op.reason)
            self._log("tg topic close", sid=_sid8(op.session_id), thread=op.thread)
            return True
        if isinstance(op, ReopenTopic):
            record = self.topics.get(op.session_id)
            if record is None:
                return False
            self.topics[op.session_id] = replace(record, closed=None)
            self._log("tg topic reopen", sid=_sid8(op.session_id), thread=op.thread)
            return True
        if isinstance(op, SendNote):
            if op.note in self.notes:
                del self.notes[op.note]
                return True
            return False
        if isinstance(op, PostMessage):
            if refused:
                self.messages.pop(op.message, None)
                self._log(f"tg message failed {_sid8(op.session_id)}")
                return True
            return self.messages.pop(op.message, None) is not None
        return False

    def _apply_agent_post(self, op: PostAgentList, reply, refused: bool) -> bool:
        state = self.agent_lists.get(op.session_id)
        if state is None or state.list_id != op.list_id:
            return False
        if refused:
            state.text = op.text
            self._log("tg list post failed", sid=_sid8(op.session_id))
            return True
        message_id = reply.message_id if reply is not None and reply.message_id is not None else 0
        state.message_id = message_id
        state.text = op.text
        self._log("tg list post", sid=_sid8(op.session_id), thread=op.thread,
                  rows=len(state.agents.rows))
        return True

    def _apply_agent_edit(self, op: EditAgentList, refused: bool) -> bool:
        state = self.agent_lists.get(op.session_id)
        if state is None or state.list_id != op.list_id:
            return False
        state.text = op.text
        if refused:
            self._log("tg list edit failed", sid=_sid8(op.session_id))
        else:
            self._log("tg list edit", sid=_sid8(op.session_id), rows=len(state.agents.rows))
        return True

    def _reset_agent_message(self, session_id: SessionId, list_id: int) -> None:
        state = self.agent_lists.get(session_id)
        if state is None or state.list_id != list_id:
            return
        state.message_id = None
        state.text = None

    def _apply_create(self, op: CreateTopic, reply, refused: bool) -> bool:
        if refused:
            self.create_refused.add(op.session_id)
            return False
        thread = reply.thread if reply is not None else None
        if thread is None:
            self.create_refused.add(op.session_id)
            self._log("tg op failed", kind="create")
            return False
        self.topics[op.session_id] = TopicRecord(thread, op.title, facts=op.facts, opening=OpeningOwed())
        self.create_refused.discard(op.session_id)
        self._log("tg topic create", sid=_sid8(op.session_id), thread=thread)
        return True

    def _on_meta(self, seen: MetaSeen) -> None:
        for session_id, session in self.sessions.items():
            session.meta = seen.metas.get(session_id)

    def _on_panes(self, seen: PanesSeen) -> bool:
        if not seen.ok:
            return False
        return self._apply_panes(seen.panes)

    def _apply_panes(self, panes: tuple) -> bool:
        present = set(panes)
        changed = False
        for session in self.sessions.values():
            if session.pane is None or isinstance(session.live.phase, Ended):
                continue
            if session.pane not in present and not session.pane_gone:
                session.pane_gone = True
                changed = True
        return changed

    def _views(self, now: float) -> dict[SessionId, TopicView]:
        views: dict[SessionId, TopicView] = {}
        for session_id, session in self.sessions.items():
            if isinstance(session.live.phase, Ended):
                closed = CloseReason.ENDED
            elif session.pane_gone:
                closed = CloseReason.KILLED
            elif session.archived:
                closed = CloseReason.ARCHIVED
            else:
                closed = None
            meta = session.meta
            record = self.topics.get(session_id)
            facts = topics.facts(meta.project_dir if meta else None, meta.session_name if meta else None,
                                 record.facts if record else TitleFacts(), session.live.cwd)
            shown = topics.abbreviate(facts.path, self.home) if facts.path else ""
            name = topics.name(session_id, session.name, facts.session_name)
            text = topics.status_text(session.live, meta, session.pane is None, now)
            opening = topics.opening(meta.version if meta else None, meta.model if meta else None,
                                     meta.effort if meta else None, shown)
            views[session_id] = TopicView(session_id, topics.title(self.host, shown, name), closed, text, facts, opening)
        return views

    def _reconcile(self, now: float) -> list[TopicOp]:
        views = self._views(now)
        for session_id in self.create_refused:
            views.pop(session_id, None)
        owed = frozenset(held.session_id for held in self.messages.values())
        agent_ops = self._agent_ops(views)
        owed = owed | frozenset(op.session_id for op in agent_ops)
        ops = list(topics.diff(views, self.topics, frozenset(self.inflight), owed))
        for note_id in sorted(self.notes):
            if ("note", note_id) in self.inflight:
                continue
            note = self.notes[note_id]
            thread = None
            if note.session_id is not None:
                record = self.topics.get(SessionId(note.session_id))
                if record is None:
                    continue
                thread = record.thread_id
            ops.append(SendNote(note.session_id, thread, note_id, note.html, note.silent,
                                note.priority))
        for message_id in sorted(self.messages):
            if ("message", message_id) in self.inflight:
                continue
            held = self.messages[message_id]
            record = self.topics.get(held.session_id)
            if record is None:
                continue
            if record.closed is not None:
                # A message held while the topic was closed follows the reopen it is waiting for,
                # or, when the topic stays closed, is posted into it: a bot admin can post there.
                view = views.get(held.session_id)
                if view is not None and view.closed is None:
                    continue
            elif not topics.settled(record):
                # The topic's first two messages stay the opening and the pinned status.
                continue
            self._log(f"tg message post {_sid8(held.session_id)} thread={record.thread_id} "
                      f"parts={len(held.post.parts)}" + (" silent" if held.post.silent else ""))
            ops.append(PostMessage(held.session_id, record.thread_id, message_id, held.post))
        ops.extend(agent_ops)
        for op in ops:
            self.inflight.add(topics.op_key(op))
        return ops

    def _agent_ops(self, views: dict[SessionId, TopicView]) -> list[TopicOp]:
        """The subagent list work this reconcile owes: one post for the turn, or one edit when its text
        moved. It waits for the topic and its opening and pinned status, like a conversation message, and
        its session stays owed so the close follows it."""
        ops: list[TopicOp] = []
        for session_id in sorted(self.agent_lists):
            state = self.agent_lists[session_id]
            text = state.agents.text()
            if not text:
                continue
            record = self.topics.get(session_id)
            if record is None:
                continue
            if record.closed is None:
                if not topics.settled(record):
                    continue
            else:
                view = views.get(session_id)
                if view is not None and view.closed is None:
                    continue
            if state.message_id is None:
                if ("agentlist", session_id) in self.inflight or state.text == text:
                    continue
                ops.append(PostAgentList(session_id, record.thread_id, state.list_id, text))
            elif state.text != text and ("agentedit", session_id) not in self.inflight:
                ops.append(EditAgentList(session_id, record.thread_id, state.message_id,
                                         state.list_id, text))
        return ops

    def _merge_stats(self, stats: Stats) -> None:
        self.last_stats.records += stats.records
        self.last_stats.hooks += stats.hooks
        self.last_stats.skipped += stats.skipped
        self.last_stats.poison += stats.poison
        self.last_stats.phases += stats.phases
        self.last_stats.torn += stats.torn

    def _log(self, name: str, **fields: object) -> None:
        if self._logger is not None:
            self._logger.event(name, **fields)


def _effective_ask(session: Session) -> bool:
    if not reducer.pending_ask(session.live):
        return False
    return session.ask is None or session.ask.resolution is None


def _op_session(op: TopicOp) -> SessionId | None:
    if isinstance(op, (CreateTopic, PostOpening, EditOpening, PostStatus, EditStatus, RenameTopic,
                       ProbeTopic, CloseTopic, ReopenTopic, PostMessage, PostAgentList, EditAgentList)):
        return op.session_id
    if isinstance(op, SendNote) and op.session_id is not None:
        return SessionId(op.session_id)
    return None


def _note_session(note: Note | None) -> SessionId | None:
    if note is None or note.session_id is None:
        return None
    return SessionId(note.session_id)


def _tool_input(value: object, key: str) -> str | None:
    if isinstance(value, dict):
        raw = value.get(key)
        if isinstance(raw, str) and raw:
            return raw
    return None


def _kind_word(op: TopicOp) -> str:
    if isinstance(op, CreateTopic):
        return "create"
    if isinstance(op, (PostOpening, EditOpening)):
        return "opening"
    if isinstance(op, (PostStatus, EditStatus)):
        return "status"
    if isinstance(op, ProbeTopic):
        return "probe"
    if isinstance(op, RenameTopic):
        return "rename"
    if isinstance(op, CloseTopic):
        return "close"
    if isinstance(op, ReopenTopic):
        return "reopen"
    if isinstance(op, SendNote):
        return "note"
    if isinstance(op, PostMessage):
        return "message"
    if isinstance(op, PostAgentList):
        return "list"
    if isinstance(op, EditAgentList):
        return "list-edit"
    return "press"


def _topic_from(obj: object) -> TopicRecord | None:
    if not isinstance(obj, dict):
        return None
    thread = obj.get("thread_id")
    title = obj.get("title")
    if isinstance(thread, bool) or not isinstance(thread, int) or not isinstance(title, str):
        return None
    message_id = obj.get("status_message_id")
    if message_id is not None and (isinstance(message_id, bool) or not isinstance(message_id, int)):
        return None
    text = obj.get("status_text")
    if text is not None and not isinstance(text, str):
        return None
    raw_closed = obj.get("closed")
    closed = None
    if raw_closed is not None:
        try:
            closed = CloseReason(raw_closed)
        except ValueError:
            return None
    path = obj.get("path")
    session_name = obj.get("session_name")
    if any(value is not None and not isinstance(value, str) for value in (path, session_name)):
        return None
    raw_opening = obj.get("opening")
    if raw_opening is None:
        opening = None
    elif raw_opening == "owed":
        opening = OpeningOwed()
    elif isinstance(raw_opening, int) and not isinstance(raw_opening, bool):
        opening = OpeningAwaitingFill(raw_opening)
    else:
        return None
    return TopicRecord(thread, title, message_id, text, closed, TitleFacts(path, session_name), opening)


def _opening_to(opening: OpeningOwed | OpeningAwaitingFill | None) -> str | int | None:
    if isinstance(opening, OpeningOwed):
        return "owed"
    if isinstance(opening, OpeningAwaitingFill):
        return opening.message_id
    return None


def _note_from(item: object) -> tuple[int, Note] | None:
    if not isinstance(item, list) or len(item) != 5:
        return None
    note_id, session_id, html, silent, priority = item
    if isinstance(note_id, bool) or not isinstance(note_id, int):
        return None
    if session_id is not None and not isinstance(session_id, str):
        return None
    if not isinstance(html, str) or not isinstance(silent, bool):
        return None
    if isinstance(priority, bool) or not isinstance(priority, int):
        return None
    try:
        level = Priority(priority)
    except ValueError:
        return None
    return note_id, Note(session_id, html, silent, level)


def _held_from(item: object) -> tuple[int, HeldMessage] | None:
    if not isinstance(item, list) or len(item) != 6:
        return None
    message_id, session_id, parts, silent, html, priority = item
    if isinstance(message_id, bool) or not isinstance(message_id, int):
        return None
    if not isinstance(session_id, str) or not session_id:
        return None
    if not isinstance(parts, list) or not parts or any(not isinstance(part, str) for part in parts):
        return None
    if not isinstance(silent, bool) or not isinstance(html, bool):
        return None
    if isinstance(priority, bool) or not isinstance(priority, int):
        return None
    try:
        level = Priority(priority)
    except ValueError:
        return None
    return message_id, HeldMessage(SessionId(session_id), MessagePost(tuple(parts), silent, html, level))


def _sid8(session_id: SessionId) -> str:
    prefix = session_id[:8]
    return prefix if _SID_RE.fullmatch(prefix) else "unknown"
