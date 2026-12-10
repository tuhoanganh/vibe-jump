"""The per-turn subagent list, held to the Mac's SubagentList by bridge-golden/subagents.

One silent message per turn lists every subagent: a state symbol, the agent type, and the Agent tool
call's short description. A SubagentStop edits its row to done and adds the transcript's elapsed time
and token count. The subagent's prompt never appears; the transcript is read for those two numbers only.
"""
from __future__ import annotations

import json
import os
from dataclasses import dataclass
from datetime import datetime

MAX_ROWS = 20
MAX_TEXT = 120


@dataclass(frozen=True)
class Stats:
    tokens: int | None = None
    elapsed_ms: int | None = None


@dataclass(frozen=True)
class Row:
    agent_id: str
    type: str
    description: str | None = None
    done: bool = False
    stats: Stats | None = None


def clean(text: str) -> str:
    """Collapse whitespace and cap, exactly as SessionWork.capped does in Swift."""
    flat = " ".join(text.split())
    return flat if len(flat) <= MAX_TEXT else flat[:MAX_TEXT - 1] + "…"


class AgentList:
    def __init__(self) -> None:
        self.rows: list[Row] = []
        self._calls: list[tuple[str, str | None]] = []

    def start_turn(self) -> None:
        self.rows = []
        self._calls = []

    def call(self, type: str, description: str | None) -> None:
        cleaned = clean(type)
        note = clean(description) if description else None
        self._calls.append((cleaned, note or None))
        if len(self._calls) > MAX_ROWS:
            self._calls.pop(0)

    def start(self, agent_id: str, type: str) -> None:
        if any(row.agent_id == agent_id for row in self.rows):
            return
        cleaned = clean(type)
        self._append(Row(agent_id, cleaned, self._take_call(cleaned)))

    def stop(self, agent_id: str, type: str, stats: Stats | None) -> None:
        for index, row in enumerate(self.rows):
            if row.agent_id == agent_id:
                self.rows[index] = Row(row.agent_id, row.type, row.description, True, stats)
                return
        cleaned = clean(type)
        self._append(Row(agent_id, cleaned, self._take_call(cleaned), True, stats))

    def text(self) -> str | None:
        if not self.rows:
            return None
        return "\n".join(format_row(row) for row in self.rows)

    def _append(self, row: Row) -> None:
        self.rows.append(row)
        if len(self.rows) > MAX_ROWS:
            self.rows.pop(0)

    def _take_call(self, cleaned: str) -> str | None:
        for index, (type, description) in enumerate(self._calls):
            if type == cleaned:
                del self._calls[index]
                return description
        return None


def format_row(row: Row) -> str:
    parts = [escape(row.type)]
    if row.description:
        parts.append(escape(row.description))
    state = "done" if row.done else "running"
    if row.stats is not None:
        elapsed = time_text(row.stats.elapsed_ms)
        if elapsed:
            state += " · " + elapsed
        tokens = tokens_text(row.stats.tokens)
        if tokens:
            state += " · " + tokens
    parts.append(state)
    return ("● " if row.done else "○ ") + " · ".join(parts)


def time_text(ms: int | None) -> str | None:
    """Elapsed as 45s, 22m 27s, or 1h 2m."""
    if ms is None or ms < 0:
        return None
    seconds = ms // 1000
    if seconds < 60:
        return f"{seconds}s"
    if seconds < 3600:
        return f"{seconds // 60}m {seconds % 60}s"
    return f"{seconds // 3600}h {(seconds % 3600) // 60}m"


def tokens_text(count: int | None) -> str | None:
    """Tokens as 950 tokens, 180.7k tokens, or 1.2M tokens. Integer tenths, so both hosts round alike."""
    if count is None or count < 0:
        return None
    if count >= 1_000_000:
        tenths = (count + 50_000) // 100_000
        return f"{tenths // 10}.{tenths % 10}M tokens"
    if count >= 1000:
        tenths = (count + 50) // 100
        if tenths >= 10_000:
            return tokens_text(1_000_000)
        return f"{tenths // 10}.{tenths % 10}k tokens"
    return f"{count} tokens"


def escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def transcript_path(session_id: str, session_transcript: str | None, agent_id: str,
                    explicit: str | None) -> str | None:
    """The transcript SubagentStop names, or the file Claude Code keeps beside the session transcript."""
    if explicit:
        return explicit
    if not session_transcript or not session_id or not agent_id:
        return None
    directory = os.path.dirname(session_transcript)
    if not directory:
        return None
    return os.path.join(directory, session_id, "subagents", f"agent-{agent_id}.jsonl")


def stats(path: str | None) -> Stats:
    """Tokens are the last assistant message's usage sum; elapsed is the last timestamp minus the first.
    A missing or partial file, or one with neither, yields None for that number."""
    if not path:
        return Stats()
    tokens: int | None = None
    first: datetime | None = None
    last: datetime | None = None
    try:
        handle = open(path, "rb")
    except OSError:
        return Stats()
    with handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if not isinstance(obj, dict):
                continue
            stamp = obj.get("timestamp")
            if isinstance(stamp, str):
                date = _date(stamp)
                if date is not None:
                    if first is None:
                        first = date
                    last = date
            if obj.get("type") != "assistant":
                continue
            message = obj.get("message")
            usage = message.get("usage") if isinstance(message, dict) else None
            if not isinstance(usage, dict):
                continue
            total = 0
            for key in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"):
                value = usage.get(key)
                total += value if isinstance(value, int) and not isinstance(value, bool) else 0
            tokens = total
    elapsed = None
    if first is not None and last is not None and last >= first:
        elapsed = int(round((last - first).total_seconds() * 1000))
    return Stats(tokens, elapsed)


def _date(text: str) -> datetime | None:
    try:
        return datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return None
