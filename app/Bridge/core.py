"""Session state for the bridge, on one thread. No file, network, or clock I/O; a SafeLog may be
handed in at start so ids and counts reach bridge.log without core opening a file.

sessions, the spool cursor, and last_update_id move together. The caller commits snapshot() in
one state.json write before any ack or Telegram call leaves the process, so a spool record is
applied exactly once relative to disk.
"""
from __future__ import annotations

import re
from dataclasses import dataclass

import reducer
import store
from model import Cursor, Live, RecordKind, SessionId, SpoolBatch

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
class Session:
    id: SessionId
    live: Live


class Core:
    def __init__(self, saved: store.Saved, log=None) -> None:
        self._logger = log
        self.sessions: dict[SessionId, Session] = {}
        self.cursor = Cursor(saved.spool_inode, saved.spool_offset)
        self.last_update_id = saved.last_update_id
        self.last_stats = Stats()
        self.dropped = 0
        for raw_sid, obj in saved.sessions.items():
            live = reducer.from_state(obj)
            if live is None:
                self.dropped += 1
                continue
            session_id = SessionId(raw_sid)
            self.sessions[session_id] = Session(session_id, live)

    @classmethod
    def start(cls, saved: store.Saved, log=None) -> "Core":
        return cls(saved, log)

    def handle_spool(self, batch: SpoolBatch) -> bool:
        """Apply one read. True when the cursor moved, so the caller must commit before any ack or send."""
        before = self.cursor
        self.last_stats = self._apply_batch(batch)
        return self.cursor != before

    def snapshot(self) -> store.Saved:
        sessions = {str(sid): reducer.to_state(reducer.redact(session.live))
                    for sid, session in self.sessions.items()}
        return store.Saved(
            last_update_id=self.last_update_id,
            spool_inode=self.cursor.inode,
            spool_offset=self.cursor.offset,
            sessions=sessions,
        )

    def _apply_batch(self, batch: SpoolBatch) -> Stats:
        stats = Stats(torn=batch.torn)
        for record in batch.records:
            stats.records += 1
            if record.kind is not RecordKind.HOOK:
                stats.skipped += 1
                continue
            try:
                phase, session_id = self._on_hook(record)
            except Exception:
                stats.poison += 1
                if self._logger is not None:
                    self._logger.event("spool poison", kind=record.kind)
                continue
            stats.hooks += 1
            if phase is not None:
                stats.phases += 1
                self._log("spool phase", sid=_sid8(session_id), to=phase)
        self.cursor = batch.cursor
        return stats

    def _on_hook(self, record) -> tuple[str | None, SessionId]:
        event = reducer.decode(record.body)
        if event is None:
            raise _Poison()
        session_id = event.session_id
        session = self.sessions.get(session_id)
        base = session.live if session is not None else reducer.fresh(event)
        live, change = reducer.apply(base, event)
        if session is None:
            self.sessions[session_id] = Session(session_id, live)
        else:
            session.live = live
        phase = reducer.phase_kind(change.new) if change is not None else None
        return phase, session_id

    def _log(self, name: str, **fields: object) -> None:
        if self._logger is not None:
            self._logger.event(name, **fields)


def _sid8(session_id: SessionId) -> str:
    prefix = session_id[:8]
    return prefix if _SID_RE.fullmatch(prefix) else "unknown"
