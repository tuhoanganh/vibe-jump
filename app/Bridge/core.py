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

import html
import os
import re
import secrets
from dataclasses import dataclass, field, replace
from typing import Sequence

import asks
import commands
import conversation
import prompts
import reducer
import store
import subagents
import topics
from model import (AgentTicks, AnswerDone, AnswerJob, AnswerPress, AnswerRefused, AnswerSent, AnswerSource,
                   AnswerUnknown, AnsweringQuestion, CloseReason, CloseTopic, Command, CreateTopic, Cursor,
                   DeleteMessage, Done,
                   Drop, DropReason, EditAgentList,
                   EditAsk, EditOpening, EditStatus, Ended, EventKind, HandsJob, KeyDone, KeyJob, KillConfirm,
                   KillDone, KillJob, Live, MessagePost, MetaSeen,
                   NeedsPermission, NotModified, NowDone, NowJob, Ok, OpeningAwaitingFill, OpeningOwed, OpResult,
                   PaneAnswer, PaneId,
                   PanesSeen, Pinned, PostAgentList, PostAsk, PostAskPrompt, PostMessage, PostOpening, PostStatus,
                   Press, Priority, ProbeDone, ProbeTopic, PromptDone, PromptJob, QuestionJob, RecordKind, Refused,
                   ReopenTopic,
                   RenameTopic, ScreenDone, ScreenJob, SendNote, SessionId, SpoolBatch, StatusMeta, Text,
                   ThreadGone, TitleFacts, TopicOp,
                   TopicRecord, TopicView, TranscriptSeen, Update)

SPOOL_TICK_S = 0.25
# The most subagent lists one session keeps live. Each costs at most one edit per refresh tick, so a
# small cap keeps the refresh inside the Bot API's shared per-chat budget.
MAX_LIVE_LISTS = 5

_SID_RE = re.compile(r"[A-Za-z0-9]{1,8}")
# Not starting: an auto-compact mid-turn sends SessionStart(source=compact), and the turn's answer still follows.
_TURN_OVER = frozenset(("done", "waiting", "failed", "ended"))
KILL_CONFIRM_TTL_S = 60.0
_COMMAND_REPLIES = {reply.value: reply for reply in commands.CommandReply}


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


@dataclass
class ProgressPost:
    """One progress post this turn. The Stop reply can take back the message that carries the same text."""
    held: int
    texts: tuple[str, ...]
    sent: int | None = None
    drop: bool = False


@dataclass
class ProgressLane:
    """A session's in-between text on its way out. One post is out at a time: held is its last message id
    while it waits in messages, and blocks that arrive meanwhile wait in backlog to go as one merged post,
    so a slow window costs one message per session, not one per block. Never persisted."""
    backlog: list[str] = field(default_factory=list)
    held: int | None = None
    posts: list[ProgressPost] = field(default_factory=list)


@dataclass(frozen=True)
class Note:
    """One durable outbox entry. Persisted as [id, session_id, html, silent, priority, reply_to, reaction] until
    Telegram confirms it. This is the only reply text state.json holds. A reaction note puts html, an emoji, on
    the reply_to message."""
    session_id: str | None
    html: str
    silent: bool
    priority: Priority
    reply_to: int | None = None
    reaction: bool = False
    keyboard: tuple = ()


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
    repeat. A session keeps its last few lists live, so a running row from an earlier turn is still
    edited after a newer turn posts. Never persisted: a restart starts a fresh list."""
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
    jobs: tuple[HandsJob, ...] = ()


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
        self.agent_lists: dict[SessionId, list[AgentState]] = {}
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
        self.turn_prompts: dict[SessionId, int] = {}
        # The phase each session was in when /interrupt sent Ctrl-C, so a repeat sends Escape until it changes.
        self.ctrl_c_sent: dict[SessionId, str] = {}
        self.progress: dict[SessionId, ProgressLane] = {}
        # The turn's posted answer, so a block a later tool call confirms is not posted a second time.
        self.last_replies: dict[SessionId, str] = {}
        self.kill_confirms: dict[str, KillConfirm] = {}
        self.turn_notices: dict[SessionId, TurnNotice] = {}
        self.last_stats = Stats()
        self.dropped = 0
        self.replays = 0
        self._pending_ops: list[TopicOp] = []
        self.asks = asks.Asks()
        self._jobs: list[HandsJob] = []
        # Prompt text lives only here. state.json keeps each queued prompt's ref, and _saved_refs is the set it
        # last committed, so a change in the refs commits before its keystroke leaves.
        self.prompts: dict[SessionId, prompts.PromptQueue] = {}
        self._saved_refs: list[list] = []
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
        for item in saved.prompts:
            if len(item) == 2 and isinstance(item[0], str) and isinstance(item[1], int) \
                    and not isinstance(item[1], bool):
                self._respond(SessionId(item[0]), item[1], prompts.Reply.DROPPED)
                self._saved_refs.append(item)

    def handle(self, msgs: Sequence[object], now: float) -> Effects:
        changed = False
        saw_update = False
        self.last_stats = Stats()
        self._pending_ops = []
        self._jobs = []
        probes: list[ProbeDone] = []
        caught_up = False
        for msg in msgs:
            if isinstance(msg, SpoolBatch):
                before = self.cursor
                self._merge_stats(self._apply_batch(msg, now))
                caught_up = caught_up or msg.at_eof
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
            elif isinstance(msg, AgentTicks):
                self._on_agent_ticks(msg)
            elif isinstance(msg, AnswerDone):
                self._on_answered(msg, now)
            elif isinstance(msg, ProbeDone):
                probes.append(msg)
            elif isinstance(msg, PromptDone):
                self._on_prompt_done(msg, now)
            elif isinstance(msg, NowDone):
                self._on_now_done(msg, now)
                changed = True
            elif isinstance(msg, ScreenDone):
                self._on_screen_done(msg)
                changed = True
            elif isinstance(msg, KeyDone):
                self._on_key_done(msg, now)
                changed = True
            elif isinstance(msg, KillDone):
                self._on_kill_done(msg)
                changed = True
            elif isinstance(msg, TranscriptSeen):
                self._on_transcript(msg)
        for session_id in sorted(self.progress):
            self._release_progress(session_id)
        # The main loop reads the spool after it takes a probe from the inbox, so a dialog the probe saw has
        # had its PermissionRequest applied above. Without a read to the end, a probe binds no screen.
        for probe in probes:
            if self.asks.probed(probe.job.ask, probe.present, probe.screen if caught_up else None, now):
                self._log("tg ask seen", ask=probe.job.ask)
        self.asks.expire(now)
        self.kill_confirms = {token: confirm for token, confirm in self.kill_confirms.items()
                              if now <= confirm.expires}
        self._jobs.extend(self.asks.probes(now))
        self._sync_prompts(now)
        refs = self._prompt_refs()
        if refs != self._saved_refs:
            changed = True
        if changed:
            self._saved_refs = refs
        ops = list(self._pending_ops)
        for op in ops:
            self.inflight.add(topics.op_key(op))
        ops.extend(self._reconcile(now))
        acked = self.last_update_id if saw_update else None
        return Effects(commit=changed, acked=acked, ops=tuple(ops), jobs=tuple(self._jobs))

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
        notes = [[nid, note.session_id, note.html, note.silent, int(note.priority), note.reply_to, note.reaction]
                 for nid, note in self.notes.items() if not note.keyboard]
        messages = [[mid, str(held.session_id), list(held.post.parts), held.post.silent,
                     held.post.html, int(held.post.priority)]
                    + ([] if held.post.reply_to is None else [held.post.reply_to])
                    + ([True] if held.post.error else [])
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
            prompts=self._prompt_refs(),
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
        if record.kind is RecordKind.ANSWER:
            self._on_answer_notice(record)
            return "answer", None, None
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
        self._track_ask(session, event, now)
        queue = self.prompts.get(session_id)
        if queue is not None:
            queue.observe(self._gate_state(session_id))
        self._subagents(event)
        self._conversation(event, change, session_id, now)
        if reducer.phase_kind(session.live.phase) in _TURN_OVER:
            self.turn_prompts.pop(session_id, None)
        if isinstance(session.live.phase, Ended):
            self.last_replies.pop(session_id, None)
            self.progress.pop(session_id, None)
        phase = reducer.phase_kind(change.new) if change is not None else None
        if self.ctrl_c_sent.get(session_id) != reducer.phase_kind(live.phase):
            self.ctrl_c_sent.pop(session_id, None)
        return "hook", phase, session_id

    def _conversation(self, event, change, session_id: SessionId, now: float) -> None:
        """Hold the reply, echo, or one-liner a hook event produces, under the Local Machine's gates."""
        if event.agent is not None:
            return
        kind = event.kind
        if kind is EventKind.USER_PROMPT_SUBMIT:
            self.last_replies.pop(session_id, None)
            lane = self.progress.get(session_id)
            if lane is not None:
                lane.posts = [post for post in lane.posts if post.drop]
            posts = conversation.posts_for(event)
            if not posts:
                self.turn_prompts.pop(session_id, None)
                return
            self.turn_notices[session_id] = TurnNotice()
            answered = self.echoes.take(event.prompt or "", session_id, now)
            if answered is None:
                self.turn_prompts.pop(session_id, None)
            else:
                self.turn_prompts[session_id] = answered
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
        elif kind is EventKind.NOTIFICATION and event.notification_type == "permission_prompt":
            # The ask's own message already sounds for a pane permission.
            if self.asks.waiting(session_id):
                return
        if posts and kind in (EventKind.STOP, EventKind.STOP_FAILURE):
            if kind is EventKind.STOP:
                reply = (event.message or "").strip()
                self._reply_progress(session_id, reply)
                self.last_replies[session_id] = reply
            self._flush_progress(session_id, track=False)
            reply_to = self.turn_prompts.pop(session_id, None)
            posts = (replace(posts[0], reply_to=reply_to,
                             error=kind is EventKind.STOP_FAILURE and reply_to is not None),) + posts[1:]
        for post in posts:
            self._hold(session_id, post)

    def _track_ask(self, session: Session, event, now: float) -> None:
        """A pane permission or question set becomes an ask with buttons. A plan's dialog keys are
        unmeasured, so a plan stays read-only. Leaving the permission or question phase clears the dialog.
        A subagent's event carries the main thread's phase, so it raises and ends nothing."""
        phase = session.live.phase
        if event.kind is EventKind.PERMISSION_REQUEST:
            self.asks.covered(session.id)
        if event.agent is not None:
            return
        if event.kind is EventKind.PERMISSION_REQUEST:
            self.asks.requested(session.id)
        if isinstance(phase, Ended):
            self.asks.gone(session.id)
        elif not isinstance(phase, (NeedsPermission, AnsweringQuestion)):
            self.asks.left(session.id, now)
        elif event.kind is EventKind.PERMISSION_REQUEST and session.pane is not None:
            if isinstance(phase, AnsweringQuestion):
                ask = self.asks.raise_questions(session.id, session.pane, phase.tool, now)
            elif phase.tool.name != reducer.PLAN_TOOL:
                ask = self.asks.raise_ask(session.id, session.pane, phase.tool, now)
            else:
                return
            if ask is not None:
                self._log("tg ask raise", sid=_sid8(session.id), ask=ask.id, parts=len(ask.parts))

    def _on_answer_notice(self, record) -> None:
        body = record.body
        pane = PaneId.parse(body.get("pane") if isinstance(body.get("pane"), str) else None)
        source = AnswerSource.from_wire(body.get("by"))
        request = body.get("request")
        try:
            answer = None if body.get("choice") == "question" else PaneAnswer(body.get("choice"))
        except ValueError:
            raise _Poison()
        if pane is None or source is None or not isinstance(request, str):
            raise _Poison()
        ask = self.asks.notice(pane, answer, source, request)
        if ask is None:
            self._log("tg ask notice unmatched", by=source.value)
        else:
            self._log("tg ask notice", sid=_sid8(ask.session_id), ask=ask.id, by=source.value,
                      answer=answer or "question")

    def _on_answered(self, done: AnswerDone, now: float) -> None:
        """A press hears the outcome as its callback answer. An Other… reply that completed a set hears only a
        failure, as a notice in its topic: success shows on the questions' messages."""
        job = done.job
        outcome = {AnswerSent: "sent", AnswerRefused: "refused", AnswerUnknown: "unknown"}[type(done.outcome)]
        if isinstance(job, QuestionJob):
            reply = self.asks.answered(job.ask, None, done.outcome, now, job.reply)
            if job.callback_id is not None:
                self._pending_ops.append(AnswerPress(job.callback_id, reply))
            elif not (isinstance(done.outcome, AnswerSent) and done.outcome.cleared):
                self._add_note(str(job.session_id), asks.escape(reply), True, Priority.NOTICE)
            self._log("tg ask answer", ask=job.ask, answer="question", outcome=outcome)
            return
        reply = self.asks.answered(job.ask, job.answer, done.outcome, now)
        self._pending_ops.append(AnswerPress(job.callback_id, reply))
        self._log("tg ask answer", ask=job.ask, answer=job.answer, outcome=outcome)

    def _turn_notice(self, session_id: SessionId) -> TurnNotice:
        notice = self.turn_notices.get(session_id)
        if notice is None:
            notice = TurnNotice()
            self.turn_notices[session_id] = notice
        return notice

    def _hold(self, session_id: SessionId, post: MessagePost) -> int:
        message_id = self.next_message
        self.next_message += 1
        self.messages[message_id] = HeldMessage(session_id, post)
        return message_id

    def transcripts(self) -> dict[SessionId, str]:
        """The shell's transcript tail list: every live session that names a transcript."""
        return {session_id: session.live.transcript_path for session_id, session in self.sessions.items()
                if session.live.transcript_path and not isinstance(session.live.phase, Ended)}

    def _on_transcript(self, seen: TranscriptSeen) -> None:
        for session_id, texts in seen.entries:
            if session_id not in self.sessions:
                continue
            lane = self.progress.setdefault(session_id, ProgressLane())
            for text in texts:
                if text.strip() == self.last_replies.get(session_id):
                    continue
                lane.backlog.append(text)
                self._release_progress(session_id)

    def _release_progress(self, session_id: SessionId) -> None:
        lane = self.progress[session_id]
        if lane.held is not None and lane.held in self.messages:
            return
        lane.held = None
        if lane.backlog:
            self._flush_progress(session_id)
        elif not lane.posts:
            del self.progress[session_id]

    def _reply_progress(self, session_id: SessionId, reply: str) -> None:
        """Drop the reply text from unsent progress, requeue the rest ahead of the reply, and delete a
        posted progress message that already carries it."""
        lane = self.progress.get(session_id)
        if lane is None or not reply:
            return
        backlog = [text for text in lane.backlog if text.strip() != reply]
        earlier: list[str] = []
        kept: list[ProgressPost] = []
        for post in lane.posts:
            matched = any(text.strip() == reply for text in post.texts)
            if post.held in self.messages and ("message", post.held) not in self.inflight:
                del self.messages[post.held]
                if lane.held == post.held:
                    lane.held = None
                earlier.extend(text for text in post.texts if text.strip() != reply)
            elif post.sent is not None:
                if matched:
                    self._pending_ops.append(DeleteMessage(session_id, post.sent))
                    self._log("tg progress delete", sid=_sid8(session_id), msg=post.sent)
            elif matched:
                post.drop = True
                kept.append(post)
        lane.backlog = earlier + backlog
        lane.posts = kept

    def _progress_sent(self, session_id: SessionId, message_id: int, reply) -> None:
        lane = self.progress.get(session_id)
        if lane is None:
            return
        for post in list(lane.posts):
            if post.held != message_id:
                continue
            if reply is not None and reply.message_id is not None:
                post.sent = reply.message_id
            if post.drop and post.sent is not None:
                self._pending_ops.append(DeleteMessage(session_id, post.sent))
                self._log("tg progress delete", sid=_sid8(session_id), msg=post.sent)
                lane.posts.remove(post)
            break

    def _progress_refused(self, session_id: SessionId, message_id: int) -> None:
        lane = self.progress.get(session_id)
        if lane is not None:
            lane.posts = [post for post in lane.posts if post.held != message_id]

    def _flush_progress(self, session_id: SessionId, track: bool = True) -> None:
        """Holds the waiting blocks as one post now. A reply calls it first, so the answer follows the turn's text;
        under a full window the outbox lets the answer go first."""
        lane = self.progress.get(session_id)
        if lane is None or not lane.backlog:
            return
        texts = tuple(lane.backlog)
        self._log("tg progress", sid=_sid8(session_id), blocks=len(lane.backlog))
        for post in conversation.progress_posts(texts):
            held = self._hold(session_id, post)
            if track:
                lane.posts.append(ProgressPost(held, texts))
            lane.held = held
        lane.backlog = []

    def _subagents(self, event) -> None:
        """A turn's subagent list, held to the Local Machine's SubagentList. A user prompt opens a fresh list and
        leaves older ones live while their rows run; an Agent call names the subagent the next start
        reports; a stop reads its transcript's numbers and edits whichever list holds its row."""
        session_id = event.session_id
        kind = event.kind
        if kind is EventKind.USER_PROMPT_SUBMIT:
            if reducer.display_prompt(event.prompt or "") is None:
                return
            if not self.agent_lists.get(session_id):
                return
            self._append_agent_list(session_id)
            return
        if kind is EventKind.PRE_TOOL_USE:
            if event.agent is not None or event.tool is None or event.tool.name != "Agent":
                return
            self._current_agent_list(session_id).agents.call(
                _tool_input(event.tool.input, "subagent_type") or "agent",
                _tool_input(event.tool.input, "description"))
            return
        if kind is EventKind.SUBAGENT_START and event.agent is not None:
            path = subagents.transcript_path(str(session_id), event.transcript_path, event.agent.id, None)
            meta = subagents.meta(subagents.meta_path(str(session_id), event.transcript_path,
                                                      event.agent.id, None))
            self._agent_list(session_id, event.agent.id).agents.start(
                event.agent.id, event.agent.type, meta, path)
            self._prune_agent_lists(session_id)
            return
        if kind is EventKind.SUBAGENT_STOP and event.agent is not None:
            path = subagents.transcript_path(str(session_id), event.transcript_path, event.agent.id,
                                             event.agent_transcript_path)
            meta = subagents.meta(subagents.meta_path(str(session_id), event.transcript_path,
                                                      event.agent.id, event.agent_transcript_path))
            self._agent_list(session_id, event.agent.id).agents.stop(
                event.agent.id, event.agent.type, subagents.stats(path), meta, path)
            self._prune_agent_lists(session_id)

    def _agent_list(self, session_id: SessionId, agent_id: str) -> AgentState:
        """The list that holds an agent's row, newest first, so a late stop finds the message a busy
        earlier turn posted. A new agent joins the newest list."""
        for state in reversed(self.agent_lists.get(session_id, [])):
            if any(row.agent_id == agent_id for row in state.agents.rows):
                return state
        return self._current_agent_list(session_id)

    def _current_agent_list(self, session_id: SessionId) -> AgentState:
        states = self.agent_lists.setdefault(session_id, [])
        if not states:
            states.append(AgentState(self._next_list_id(), subagents.AgentList()))
        return states[-1]

    def _agent_list_by_id(self, session_id: SessionId, list_id: int) -> AgentState | None:
        for state in self.agent_lists.get(session_id, []):
            if state.list_id == list_id:
                return state
        return None

    def _append_agent_list(self, session_id: SessionId) -> None:
        self.agent_lists.setdefault(session_id, []).append(
            AgentState(self._next_list_id(), subagents.AgentList()))
        self._prune_agent_lists(session_id)

    def _prune_agent_lists(self, session_id: SessionId) -> None:
        """Keeps the newest list plus any older one that still has a running row or owes an edit, then
        caps the rest so a long session's list state cannot grow without limit."""
        states = self.agent_lists.get(session_id)
        if not states:
            return
        newest = len(states) - 1
        kept = [state for index, state in enumerate(states)
                if index == newest or state.agents.has_running or state.text != state.agents.text()]
        while len(kept) > MAX_LIVE_LISTS:
            kept.pop(0)
        self.agent_lists[session_id] = kept

    def _next_list_id(self) -> int:
        value = self.next_list
        self.next_list += 1
        return value

    def remember_prompt(self, text: str, session_id: SessionId, now: float, message_id: int) -> None:
        """The prompt path records the text it pasted for the owner's message, so the echo it causes is not
        posted back."""
        self.echoes.remember(text, session_id, now, message_id)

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
        if "archive" in body and not self._effective_ask(session):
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
            self._on_inbound(item, now)
            return True
        if isinstance(item, Press):
            self._on_press(item, now)
            return True
        return True

    def _on_press(self, press: Press, now: float) -> None:
        if press.kind == "kill":
            self._on_kill_press(press, now)
            return
        result = self.asks.press(press.token, press.index) if press.kind == "ask" else asks.PressReply("expired")
        if isinstance(result, asks.PressReply):
            self._log_unbound(result)
            self._pending_ops.append(AnswerPress(press.callback_id, result.text))
        elif isinstance(result, asks.PressQuestions):
            self._run_questions(result, press.callback_id, now)
        else:
            self._log("tg ask press", ask=result.ask, answer=result.answer)
            self._jobs.append(AnswerJob(result.ask, result.pane, result.answer, result.expect, result.screen,
                                        press.callback_id, now + asks.PRESS_TTL_S))

    def _log_unbound(self, result: asks.PressReply) -> None:
        if result.unbound is not None:
            self._log("tg ask press refused", ask=result.unbound, reason="unbound")

    def _run_questions(self, result: asks.PressQuestions, callback_id: str | None, now: float) -> None:
        self._log("tg ask press", ask=result.ask, answer="question")
        self._jobs.append(QuestionJob(result.ask, result.session_id, result.pane, result.request, result.screen,
                                      callback_id, result.reply, now + asks.PRESS_TTL_S))

    def _on_inbound(self, item, now: float) -> None:
        thread = item.thread
        if thread is None:
            self._add_note(None, "Not yet", True, Priority.NOTICE)
            return
        session_id, record = self._topic_by_thread(thread)
        if record is None:
            self.drops[DropReason.TOPIC] += 1
            return
        if isinstance(item, Text) and item.reply_to is not None:
            result = self.asks.reply(item.reply_to, item.text)
            if isinstance(result, asks.PressQuestions):
                self._run_questions(result, None, now)
                return
            if isinstance(result, asks.PressReply):
                self._log_unbound(result)
                self._log("tg ask reply", sid=_sid8(session_id))
                if result.text:
                    self._add_note(str(session_id), asks.escape(result.text), True, Priority.NOTICE)
                return
        if isinstance(item, Text):
            queue = self.prompts.setdefault(session_id, prompts.PromptQueue())
            queue.observe(self._gate_state(session_id))
            self._log("tg prompt in", sid=_sid8(session_id), msg=item.message_id)
            self._prompt_actions(session_id, queue.receive(item.message_id, item.text, now), now)
        elif isinstance(item, Command):
            self._on_command(session_id, item, now)
        else:
            self._add_note(str(session_id), "Not yet", True, Priority.NOTICE)

    def _on_command(self, session_id: SessionId, item: Command, now: float) -> None:
        command = commands.TopicCommand.parse(item.name.value, item.args)
        gate = self._gate_state(session_id)
        age = None if item.sent_at is None else int(now) - item.sent_at
        state = commands.CommandState(gate.phase, gate.ask, gate.topic_open, gate.terminal, "remote", age,
                                      self.ctrl_c_sent.get(session_id) == gate.phase)
        action = commands.CommandPlan.decide(command, state)
        self._log("tg command", sid=_sid8(session_id), msg=item.message_id, name=item.name.value,
                  action=action.kind)
        if action.kind == "not_yet":
            self._add_note(str(session_id), "Not yet", True, Priority.NOTICE, item.message_id)
            return
        if action.kind == "reply":
            self._command_reply(session_id, item.message_id, _COMMAND_REPLIES[action.value])
            return
        session = self.sessions.get(session_id)
        if session is None:
            return
        if action.kind == "screen":
            self._jobs.append(ScreenJob(session_id, session.pane, item.message_id))
        elif action.kind == "key":
            key = commands.CommandKey(action.value)
            self._jobs.append(KeyJob(session_id, session.pane, item.message_id, key))
            if key is commands.CommandKey.CTRL_C:
                self.ctrl_c_sent[session_id] = gate.phase
        elif action.kind == "rename":
            session.name = action.value
            self._command_react(session_id, item.message_id)
        elif action.kind == "confirm_kill":
            token = secrets.token_urlsafe(8)
            self.kill_confirms[token] = KillConfirm(session_id, session.pane, item.message_id,
                                                    now + KILL_CONFIRM_TTL_S)
            self._add_note(str(session_id), asks.escape(commands.CommandReply.KILL_CONFIRM.text), True,
                           Priority.NOTICE, item.message_id,
                           keyboard=((("Confirm", f"kill:{token}:0"),),))
        elif action.kind == "status":
            text = topics.status_text(session.live, session.meta, session.pane is None, now)
            self._add_note(str(session_id), html.escape(text), True, Priority.NOTICE, item.message_id)
        elif action.kind == "now":
            lines = tuple(action.value)
            self.echoes.remember("\n".join(lines), session_id, now, item.message_id)
            self._jobs.append(NowJob(session_id, session.pane, item.message_id, lines))
            self._log("tg command now", sid=_sid8(session_id), msg=item.message_id, lines=len(lines))

    def _on_now_done(self, done: NowDone, now: float) -> None:
        job = done.job
        outcome = done.outcome
        self._log("tg command done", sid=_sid8(job.session_id), msg=job.message_id, outcome=outcome.value,
                  busy=outcome is commands.NowOutcome.DELIVERED_BUSY)
        if outcome is commands.NowOutcome.DELIVERED_BUSY:
            self.turn_prompts[job.session_id] = job.message_id
            self._command_react(job.session_id, job.message_id)
            return
        if outcome is commands.NowOutcome.DELIVERED_IDLE:
            self._command_react(job.session_id, job.message_id)
            queue = self.prompts.setdefault(job.session_id, prompts.PromptQueue())
            queue.observe(self._gate_state(job.session_id))
            queue.typed_now(now)
            return
        self.echoes.forget(job.session_id, job.message_id)
        reply = {
            commands.NowOutcome.DIALOG: commands.CommandReply.NOW_DIALOG,
            commands.NowOutcome.DRAFT: commands.CommandReply.NOW_DRAFT,
            commands.NowOutcome.UNKNOWN: commands.CommandReply.NOW_UNKNOWN,
            commands.NowOutcome.NORMAL: commands.CommandReply.NOW_NORMAL,
            commands.NowOutcome.ANSWER_BUSY: commands.CommandReply.ANSWER_BUSY,
            commands.NowOutcome.FAILED: commands.CommandReply.TERMINAL_FAILED,
            commands.NowOutcome.PARTIAL: commands.CommandReply.NOW_PARTIAL,
        }[outcome]
        self._command_reply(job.session_id, job.message_id, reply)

    def _command_reply(self, session_id: SessionId, message_id: int, reply: commands.CommandReply) -> None:
        if reply.reaction is not None:
            self._command_react(session_id, message_id, reply.reaction)
            return
        self._add_note(str(session_id), asks.escape(reply.text), reply.silent, Priority.NOTICE, message_id)

    def _command_react(self, session_id: SessionId, message_id: int,
                       emoji: str = prompts.Reply.DELIVERED.reaction) -> None:
        self._add_note(str(session_id), emoji, True, Priority.REPLY, message_id, reaction=True)

    def _on_screen_done(self, done: ScreenDone) -> None:
        job = done.job
        if done.html is None:
            self._command_reply(job.session_id, job.message_id, commands.CommandReply.TERMINAL_FAILED)
            return
        self._add_note(str(job.session_id), done.html, True, Priority.NOTICE, job.message_id)

    def _on_key_done(self, done: KeyDone, now: float) -> None:
        job = done.job
        if done.outcome == "sent":
            self._command_react(job.session_id, job.message_id)
            queue = self.prompts.get(job.session_id)
            if queue is not None and job.key in (commands.CommandKey.CTRL_C, commands.CommandKey.ESC):
                self._prompt_actions(job.session_id, queue.interrupted(now), now)
        else:
            if job.key is commands.CommandKey.CTRL_C:
                self.ctrl_c_sent.pop(job.session_id, None)
            if done.outcome == "busy":
                self._command_reply(job.session_id, job.message_id, commands.CommandReply.ANSWER_BUSY)
            else:
                self._command_reply(job.session_id, job.message_id, commands.CommandReply.TERMINAL_FAILED)

    def _on_kill_done(self, done: KillDone) -> None:
        job = done.job
        if done.outcome == "killed":
            session = self.sessions.get(job.session_id)
            if session is not None:
                session.pane_gone = True
            self.asks.gone(job.session_id)
            return
        reply = commands.CommandReply.KILL_REFUSED if done.outcome == "refused" else commands.CommandReply.KILL_FAILED
        self._command_reply(job.session_id, job.message_id, reply)

    def _on_kill_press(self, press: Press, now: float) -> None:
        confirm = self.kill_confirms.pop(press.token, None)
        if confirm is None or now > confirm.expires:
            self._pending_ops.append(AnswerPress(press.callback_id, commands.CommandReply.EXPIRED.text))
            return
        session = self.sessions.get(confirm.session_id)
        record = self.topics.get(confirm.session_id)
        ended = (session is None or reducer.phase_kind(session.live.phase) == "ended"
                 or session.pane != confirm.pane or session.pane_gone
                 or record is None or record.closed is not None)
        if ended:
            self._pending_ops.append(AnswerPress(press.callback_id, commands.CommandReply.ENDED.text))
            return
        self._pending_ops.append(AnswerPress(press.callback_id, commands.CommandReply.KILLING.text))
        self._jobs.append(KillJob(confirm.session_id, confirm.pane, confirm.message_id))

    def _gate_state(self, session_id: SessionId) -> prompts.GateState:
        """The topic's view, not its record, says whether it is open: a deleted topic has no record while it is
        recreated, and a resumed session's record stays closed until its reopen lands."""
        session = self.sessions.get(session_id)
        if session is None:
            return prompts.GateState(phase="ended", topic_open=False)
        return prompts.GateState(
            phase=reducer.phase_kind(session.live.phase),
            ask=self._effective_ask(session),
            topic_open=not session.archived and not session.pane_gone,
            terminal=session.pane is not None)

    def _sync_prompts(self, now: float) -> None:
        for session_id, queue in self.prompts.items():
            self._prompt_actions(session_id, queue.set_state(self._gate_state(session_id), now), now)

    def _prompt_actions(self, session_id: SessionId, actions: list, now: float) -> None:
        """A dispatch records its text for the echo skip before the job leaves, because the UserPromptSubmit
        it causes can reach the spool before Hands reports back."""
        for action in actions:
            if isinstance(action, prompts.Respond):
                self._respond(session_id, action.message_id, action.reply)
                continue
            pane = self.sessions[session_id].pane
            self.echoes.remember("\n".join(action.lines), session_id, now, action.message_id)
            self._jobs.append(PromptJob(session_id, pane, action.message_id, action.lines))
            self._log("tg prompt deliver", sid=_sid8(session_id), msg=action.message_id, lines=len(action.lines))

    def _on_prompt_done(self, done: PromptDone, now: float) -> None:
        job = done.job
        self._log("tg prompt outcome", sid=_sid8(job.session_id), msg=job.message_id, outcome=done.outcome)
        if done.outcome is not prompts.Outcome.DELIVERED:
            self.echoes.forget(job.session_id, job.message_id)
        queue = self.prompts.get(job.session_id)
        if queue is not None:
            self._prompt_actions(job.session_id, queue.settle(job.message_id, done.outcome, now), now)

    def _respond(self, session_id: SessionId, message_id: int, reply: prompts.Reply) -> None:
        emoji = reply.reaction
        # A reaction marks the owner's own message, so it waits behind no answer queued after it.
        self._add_note(str(session_id), reply.text if emoji is None else emoji, reply.silent,
                       Priority.NOTICE if emoji is None else Priority.REPLY, message_id, reaction=emoji is not None)
        self._log("tg prompt reply", sid=_sid8(session_id), msg=message_id, reply=reply)

    def _prompt_refs(self) -> list[list]:
        return [[str(session_id), message_id] for session_id, queue in sorted(self.prompts.items())
                for message_id in queue.refs()]

    def _on_pinned(self, item: Pinned) -> None:
        session_id = None
        if item.thread is not None:
            session_id, record = self._topic_by_thread(item.thread)
            if record is None:
                self.drops[DropReason.TOPIC] += 1
                return
        self._add_note(None if session_id is None else str(session_id), "Pinned, send it again", False,
                       Priority.NOTICE)

    def _add_note(self, session_id: str | None, html: str, silent: bool, priority: Priority,
                  reply_to: int | None = None, reaction: bool = False, keyboard: tuple = ()) -> None:
        note_id = self.next_note
        self.next_note += 1
        self.notes[note_id] = Note(session_id, html, silent, priority, reply_to, reaction, keyboard)

    def _topic_by_thread(self, thread: int) -> tuple[SessionId | None, TopicRecord | None]:
        for session_id, record in self.topics.items():
            if record.thread_id == thread:
                return session_id, record
        return None, None

    def _on_result(self, result: OpResult, now: float) -> bool:
        op = result.op
        self.inflight.discard(topics.op_key(op))
        if isinstance(op, DeleteMessage):
            if isinstance(result.result, (Ok, NotModified)):
                self._log("tg progress deleted", sid=_sid8(op.session_id), msg=op.message_id)
            else:
                self._log("tg progress delete failed", sid=_sid8(op.session_id))
            return False
        if isinstance(op, (PostAsk, EditAsk, PostAskPrompt)):
            gone = isinstance(result.result, ThreadGone)
            accepted = isinstance(result.result, (Ok, NotModified))
            self.asks.settled(op, result.reply, accepted, gone)
            word = {PostAsk: "post", EditAsk: "edit", PostAskPrompt: "prompt"}[type(op)]
            self._log("tg ask " + word, sid=_sid8(op.session_id), ask=op.ask, ok=accepted)
            return self._forget(op) if gone else False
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
        for state in self.agent_lists.get(session_id, []):
            state.message_id = None
            state.text = None
        self._log("tg topic gone", sid=_sid8(session_id), thread=record.thread_id)
        return True

    def _drop_session_inflight(self, session_id: SessionId) -> None:
        drop = set()
        for key in self.inflight:
            if len(key) == 3 and key[0] == "topic" and key[2] == session_id:
                drop.add(key)
            elif len(key) == 3 and key[0] in ("agentlist", "agentedit") and key[1] == session_id:
                drop.add(key)
            elif len(key) == 2 and key[0] in ("status", "opening") and key[1] == session_id:
                drop.add(key)
            elif len(key) == 2 and key[0] == "note" and _note_session(self.notes.get(key[1])) == session_id:
                drop.add(key)
            elif len(key) == 3 and key[0] == "delete" and key[1] == session_id:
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
                self._progress_refused(op.session_id, op.message)
                self._log(f"tg message failed {_sid8(op.session_id)}")
                return True
            self._progress_sent(op.session_id, op.message, reply)
            sent = self.messages.pop(op.message, None) is not None
            if sent and op.post.reply_to is not None:
                self._respond(op.session_id, op.post.reply_to,
                              prompts.Reply.ERRORED if op.post.error else prompts.Reply.ANSWERED)
            return sent
        return False

    def _apply_agent_post(self, op: PostAgentList, reply, refused: bool) -> bool:
        state = self._agent_list_by_id(op.session_id, op.list_id)
        if state is None:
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
        state = self._agent_list_by_id(op.session_id, op.list_id)
        if state is None:
            return False
        state.text = op.text
        if refused:
            self._log("tg list edit failed", sid=_sid8(op.session_id))
        else:
            self._log("tg list edit", sid=_sid8(op.session_id), rows=len(state.agents.rows))
        return True

    def _reset_agent_message(self, session_id: SessionId, list_id: int) -> None:
        state = self._agent_list_by_id(session_id, list_id)
        if state is not None:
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

    def _on_agent_ticks(self, ticks: AgentTicks) -> None:
        """A refresh tick's transcript numbers, applied to the running row that holds them. A done row
        keeps the stop's own figures; a row whose numbers did not move leaves its list's text alone."""
        for session_id, agent_id, tokens, elapsed in ticks.entries:
            for state in self.agent_lists.get(session_id, []):
                state.agents.observe(agent_id, subagents.Stats(tokens, elapsed))

    def running_agents(self) -> list[tuple[SessionId, str, str]]:
        """The shell's transcript read list: every running row that names a transcript."""
        rows = []
        for session_id, states in self.agent_lists.items():
            for state in states:
                for row in state.agents.rows:
                    if not row.done and row.transcript_path:
                        rows.append((session_id, row.agent_id, row.transcript_path))
        return rows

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
                self.asks.gone(session.id)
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
        ask_ops = self.asks.ops(self._ask_thread)
        owed = frozenset(held.session_id for held in self.messages.values()) | self.asks.owed()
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
                                note.priority, note.reply_to, note.reaction, note.keyboard))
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
                      f"parts={len(held.post.parts)}" + (" silent" if held.post.silent else "")
                      + ("" if held.post.reply_to is None else f" reply={held.post.reply_to}"))
            ops.append(PostMessage(held.session_id, record.thread_id, message_id, held.post))
        ops.extend(agent_ops)
        ops.extend(ask_ops)
        for op in ops:
            self.inflight.add(topics.op_key(op))
        return ops

    def _ask_thread(self, session_id: SessionId) -> int | None:
        """An ask follows its topic's opening and pinned status, like a conversation message."""
        record = self.topics.get(session_id)
        return record.thread_id if record is not None and topics.settled(record) else None

    def _effective_ask(self, session: Session) -> bool:
        return reducer.pending_ask(session.live) and session.id not in self.asks.answered_sessions

    def _agent_ops(self, views: dict[SessionId, TopicView]) -> list[TopicOp]:
        """The subagent list work this reconcile owes, per live list: one post for the turn, or one edit
        when its text moved. It waits for the topic and its opening and pinned status, like a
        conversation message, and its session stays owed so the close follows it."""
        ops: list[TopicOp] = []
        for session_id in sorted(self.agent_lists):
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
            for state in self.agent_lists[session_id]:
                text = state.agents.text()
                if not text:
                    continue
                if state.message_id is None:
                    key = ("agentlist", session_id, state.list_id)
                    if key in self.inflight or state.text == text:
                        continue
                    ops.append(PostAgentList(session_id, record.thread_id, state.list_id, text))
                elif state.text != text and ("agentedit", session_id, state.list_id) not in self.inflight:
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

    def _log(self, event: str, /, **fields: object) -> None:
        if self._logger is not None:
            self._logger.event(event, **fields)


def _op_session(op: TopicOp) -> SessionId | None:
    if isinstance(op, (CreateTopic, PostOpening, EditOpening, PostStatus, EditStatus, RenameTopic,
                       ProbeTopic, CloseTopic, ReopenTopic, PostMessage, PostAgentList, EditAgentList, DeleteMessage,
                       PostAsk, EditAsk, PostAskPrompt)):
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
    if not isinstance(item, list) or len(item) not in (5, 6, 7):
        return None
    note_id, session_id, html, silent, priority = item[:5]
    reply_to = item[5] if len(item) >= 6 else None
    reaction = item[6] if len(item) == 7 else False
    if reply_to is not None and (isinstance(reply_to, bool) or not isinstance(reply_to, int)):
        return None
    if not isinstance(reaction, bool) or (reaction and reply_to is None):
        return None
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
    return note_id, Note(session_id, html, silent, level, reply_to, reaction)


def _held_from(item: object) -> tuple[int, HeldMessage] | None:
    if not isinstance(item, list) or len(item) not in (6, 7, 8):
        return None
    message_id, session_id, parts, silent, html, priority = item[:6]
    reply_to = item[6] if len(item) >= 7 else None
    error = item[7] if len(item) == 8 else False
    if not isinstance(error, bool) or (error and reply_to is None):
        return None
    if reply_to is not None and (isinstance(reply_to, bool) or not isinstance(reply_to, int)):
        return None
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
    return message_id, HeldMessage(SessionId(session_id), MessagePost(tuple(parts), silent, html, level, reply_to, error))


def _sid8(session_id: SessionId) -> str:
    prefix = session_id[:8]
    return prefix if _SID_RE.fullmatch(prefix) else "unknown"
