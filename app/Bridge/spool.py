"""The intake spool: the hook contract, framing, the cursor, rotation.

Every local producer appends through `vj-bridge-ctl` (the only writer):
  - the bridge hook group, one per Claude Code event       kind=hook    (pane from $TMUX_PANE)
  - answer.py --by <vibejump|telegram>, or legacy <mac>, after a cleared answer    kind=answer
  - the Local Machine's --bridge-notify over ssh                       kind=notify
The bridge only reads. It has no listening socket, no port, and no inbound token.

Wire format, owned here:   ("\\n" '{"kind":K,"pane":P,"body":B}' "\\n")*

Invariants:
  * Record identity is the byte offset of its `{` (`seq`). One file gives one total
    order across hooks, answers, and notifies, so no dedupe table and no clock.
  * read() returns only newline-terminated lines. A trailing partial line waits for
    the next read. A line that is not a valid record is skipped and counted (`spool
    torn`), never logged by content. A line over MAX_RECORD is skipped unparsed.
  * Only core's thread calls read() and rotate_if_due(). The cursor it returns is
    committed in the same state.json write as the state it produced (see core.py).
  * rotate_if_due() runs only right after a commit whose cursor is at EOF, holds the
    writers' flock, and re-checks the size under it. So at most one rotation happens
    between two commits, and a crash after the rename is recovered by the inode check.
"""
from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path

from model import Cursor, PaneId, Record, RecordKind, SpoolBatch

SPOOL_NAME = "spool.jsonl"
ROTATED_NAME = "spool.1.jsonl"       # replaced on each rotation; never read back
ROTATE_AT = 4 * 1024 * 1024
SPOOL_CAP = 64 * 1024 * 1024         # enforced by vj-bridge-ctl, which drops records past it
MAX_RECORD = 16 * 1024 * 1024        # a longer line is skipped without json.loads
READ_CHUNK = 4 * 1024 * 1024         # the normal read window; a longer line is completed up to MAX_RECORD


class SpoolReader:
    def __init__(self, bridge_dir: Path, log=None) -> None:
        self._path = Path(bridge_dir) / SPOOL_NAME
        self._rotated = Path(bridge_dir) / ROTATED_NAME
        self._log = log

    def _event(self, name: str, **fields: object) -> None:
        if self._log is not None:
            self._log.event(name, **fields)

    def initial(self) -> Cursor:
        """Cursor for a first start with no state.json: offset 0 of the current file."""
        try:
            st = os.stat(self._path)
        except OSError:
            return Cursor(0, 0)
        return Cursor(st.st_ino, 0)

    def size(self) -> int:
        """Current byte size, or 0 when the file is absent. S1.7b's catch-up marks its end with it."""
        try:
            return os.stat(self._path).st_size
        except OSError:
            return 0

    def read(self, cursor: Cursor) -> SpoolBatch:
        """Every complete record after cursor. A line longer than READ_CHUNK is completed from
        the rest of the file when it fits MAX_RECORD; a longer one is skipped unparsed."""
        try:
            st = os.stat(self._path)
        except OSError:
            return SpoolBatch((), cursor, 0, True)
        if st.st_ino != cursor.inode:
            self._event("spool new-inode")
            cursor = Cursor(st.st_ino, 0)
        elif st.st_size < cursor.offset:
            self._event("spool truncated")
            cursor = Cursor(st.st_ino, 0)
        if st.st_size == cursor.offset:
            return SpoolBatch((), cursor, 0, True)
        remaining = st.st_size - cursor.offset
        window = min(remaining, READ_CHUNK)
        try:
            with open(self._path, "rb") as handle:
                handle.seek(cursor.offset)
                raw = handle.read(window)
                cut = raw.rfind(b"\n")
                if cut >= 0:
                    return _parse_batch(st, cursor, raw[:cut + 1])
                if remaining <= MAX_RECORD:
                    raw += handle.read(remaining - window)
                    cut = raw.rfind(b"\n")
                    if cut < 0:
                        return SpoolBatch((), cursor, 0, False)
                    return _parse_batch(st, cursor, raw[:cut + 1])
                probe = raw[:MAX_RECORD + 1]
                extra = 0
                if len(probe) < MAX_RECORD + 1:
                    more = handle.read(MAX_RECORD + 1 - len(probe))
                    probe += more
                    extra = len(more)
                cut = probe.rfind(b"\n")
                if cut >= 0:
                    return _parse_batch(st, cursor, probe[:cut + 1])
                # The line exceeds MAX_RECORD. Discard it in bounded chunks so a huge line
                # never sits in memory: advance the cursor past its newline, or to EOF.
                position = cursor.offset + len(raw) + extra
                while True:
                    chunk = handle.read(1 << 20)
                    if not chunk:
                        break
                    index = chunk.find(b"\n")
                    if index >= 0:
                        position += index + 1
                        break
                    position += len(chunk)
                return SpoolBatch((), Cursor(st.st_ino, position), 1, position >= st.st_size)
        except OSError:
            return SpoolBatch((), cursor, 0, True)

    def rotate_if_due(self, committed: Cursor) -> Cursor | None:
        """Called only right after a commit of `committed`. Returns the new cursor, or None."""
        if committed.offset < ROTATE_AT:
            return None
        try:
            fd = os.open(self._path, os.O_RDWR)
        except OSError:
            return None
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX)
            except OSError:
                return None
            try:
                st = os.fstat(fd)
                if st.st_ino != committed.inode or st.st_size != committed.offset:
                    return None
                os.replace(self._path, self._rotated)
                try:
                    new_fd = os.open(self._path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                except FileExistsError:
                    new_fd = os.open(self._path, os.O_WRONLY)
                try:
                    new_inode = os.fstat(new_fd).st_ino
                finally:
                    os.close(new_fd)
                return Cursor(new_inode, 0)
            finally:
                try:
                    fcntl.flock(fd, fcntl.LOCK_UN)
                except OSError:
                    pass
        finally:
            os.close(fd)


def _parse_batch(st: os.stat_result, cursor: Cursor, data: bytes) -> SpoolBatch:
    records: list[Record] = []
    torn = 0
    position = cursor.offset
    for line in data.split(b"\n")[:-1]:
        seq = position
        position += len(line) + 1
        if not line:
            continue
        record = parse_line(seq, line)
        if record is None:
            torn += 1
        else:
            records.append(record)
    end = cursor.offset + len(data)
    return SpoolBatch(tuple(records), Cursor(st.st_ino, end), torn, end >= st.st_size)


def parse_line(seq: int, raw: bytes) -> Record | None:
    """A valid record is a JSON object with kind in RecordKind, pane null or a `%N` string
    (PaneId.parse), and a body that is an object. Anything else is None. Never raises."""
    if len(raw) > MAX_RECORD:
        return None
    try:
        parsed = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return None
    if not isinstance(parsed, dict):
        return None
    raw_kind = parsed.get("kind")
    try:
        kind = RecordKind(raw_kind)
    except (ValueError, TypeError):
        return None
    raw_pane = parsed.get("pane")
    if raw_pane is None:
        pane = None
    elif isinstance(raw_pane, str):
        pane = PaneId.parse(raw_pane)
        if pane is None:
            return None
    else:
        return None
    body = parsed.get("body")
    if not isinstance(body, dict):
        return None
    return Record(seq, kind, pane, body)
