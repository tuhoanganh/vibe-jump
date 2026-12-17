"""The text Claude writes between tool calls, tailed from each session's transcript. Mirrors the Local Machine's
TranscriptTail; app/Tests/bridge-golden/conversation pins both through the same turns.

A main-thread assistant text block is in-between once a tool_use follows it in the same turn. A user
entry other than a tool result starts a turn, so the text before it was a final answer, which the Stop
hook posts. A tail starts at the end of the file the first time it is seen, and again after the file is
replaced or shrinks, so no block is read twice and no history is posted. A file that did not exist yet
is read from its first byte, skipping entries stamped before the tail was created and entries with no
stamp. Each read resumes where the last stopped and reads at most READ_CAP bytes. Text is never logged.
"""
from __future__ import annotations

import json
import os
import time
from dataclasses import dataclass, field
from datetime import datetime

READ_CAP = 1 << 20


@dataclass
class Tail:
    path: str
    ident: tuple[int, int] | None
    offset: int
    pending: list[str] = field(default_factory=list)
    partial: bytearray = field(default_factory=bytearray)
    since: float | None = None


def _stamp(value: object) -> float | None:
    if not isinstance(value, str):
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def scan(lines: list[bytes], pending: list[str], since: float | None = None) -> tuple[list[str], list[str]]:
    """(confirmed in-between texts, texts still waiting for a tool call) after the complete lines."""
    confirmed: list[str] = []
    pending = list(pending)
    for line in lines:
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if not isinstance(entry, dict) or entry.get("isSidechain") is True:
            continue
        if since is not None:
            stamp = _stamp(entry.get("timestamp"))
            if stamp is None or stamp < since:
                continue
        message = entry.get("message")
        content = message.get("content") if isinstance(message, dict) else None
        kind = entry.get("type")
        if kind == "user":
            if not (isinstance(content, list)
                    and any(isinstance(block, dict) and block.get("type") == "tool_result" for block in content)):
                pending = []
            continue
        if kind != "assistant" or entry.get("isApiErrorMessage") is True or not isinstance(content, list):
            continue
        for block in content:
            if not isinstance(block, dict):
                continue
            if block.get("type") == "text" and isinstance(block.get("text"), str) and block["text"].strip():
                pending.append(block["text"])
            elif block.get("type") == "tool_use":
                confirmed.extend(pending)
                pending = []
    return confirmed, pending


class Tails:
    """One tail per watched session. The shell calls read before core.handle and watch after it, so a
    session core just learned starts at the end of its file before the next lines land."""

    def __init__(self, now=time.time) -> None:
        self._tails: dict[str, Tail] = {}
        self._now = now

    def watch(self, paths: dict) -> None:
        for session_id in list(self._tails):
            if session_id not in paths:
                del self._tails[session_id]
        for session_id, path in paths.items():
            tail = self._tails.get(session_id)
            if tail is None or tail.path != path:
                self._start(session_id, path)

    def read(self, paths: dict) -> tuple:
        """((session_id, texts), ...) for each watched session whose transcript confirmed a block."""
        known = {session_id: path for session_id, path in paths.items()
                 if session_id in self._tails and self._tails[session_id].path == path}
        self.watch(paths)
        seen = []
        for session_id in known:
            texts = self._advance(self._tails[session_id])
            if texts:
                seen.append((session_id, tuple(texts)))
        return tuple(seen)

    def _start(self, session_id: str, path: str) -> None:
        try:
            info = os.stat(path)
        except OSError:
            self._tails[session_id] = Tail(path, None, 0, since=self._now())
            return
        self._tails[session_id] = Tail(path, (info.st_dev, info.st_ino), info.st_size)

    def _advance(self, tail: Tail) -> list[str]:
        try:
            with open(tail.path, "rb") as handle:
                info = os.fstat(handle.fileno())
                ident = (info.st_dev, info.st_ino)
                if tail.ident is None:
                    tail.ident = ident
                elif ident != tail.ident or info.st_size < tail.offset:
                    tail.ident = ident
                    tail.offset = info.st_size
                    tail.pending = []
                    tail.partial.clear()
                    tail.since = None
                    return []
                if info.st_size > tail.offset:
                    want = min(info.st_size - tail.offset, READ_CAP)
                    handle.seek(tail.offset)
                    data = handle.read(want)
                    tail.offset += len(data)
                    tail.partial.extend(data)
                since = tail.since
                if tail.offset >= info.st_size:
                    tail.since = None
        except OSError:
            return []
        end = tail.partial.rfind(b"\n")
        if end < 0:
            return []
        complete = bytes(tail.partial[:end])
        del tail.partial[:end + 1]
        confirmed, tail.pending = scan(complete.split(b"\n"), tail.pending, since)
        return confirmed
