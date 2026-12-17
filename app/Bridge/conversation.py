"""What a hook event posts into its topic: a reply, a prompt echo, a one-liner, or the turn's in-between text.

Mirrors the Local Machine's TelegramBridge.receive, PromptEchoes, and MessagePost. The reply gate and the
echo skip are state decisions, so core applies them; everything here is a pure transform over one
HookEvent. app/Tests/bridge-golden/conversation pins both against the Swift output: a sample file
holds one event's posts, a turn file a hook sequence's posts through core.
"""
from __future__ import annotations

import model
import reducer
import tghtml
from model import EventKind, MessagePost, Priority

ECHO_HEADER = "<b>Your prompt</b>\n"
ECHO_OPEN = "<blockquote expandable>"
ECHO_CLOSE = "</blockquote>"
ECHO_HEADER_VISIBLE = len("Your prompt\n".encode("utf-16-le")) // 2
ECHO_LIMIT = 4096
# One op cannot exceed a non-ask window, so a longer reply goes out in several posts.
PARTS_PER_OP = 19
EXPIRY_S = 120.0

WAITING_INPUT = "⏳ Waiting for your input"
WAITING_PERMISSION = "🔐 Waiting for permission"
COMPACTING_STARTED = "🗜 Compacting the conversation"
COMPACTING_FINISHED = "✅ Compaction finished"


def posts_for(event: model.HookEvent) -> tuple[MessagePost, ...]:
    """The messages one hook produces when it is allowed to post. Empty for anything else.

    The caller posts a main-thread Stop only when its phase change lands in done, not on the panel's
    Finished, and compaction only on a phase change; a UserPromptSubmit on the echo skip. A system-injected prompt yields nothing because display_prompt returns None.
    """
    if event.agent is not None:
        return ()
    kind = event.kind
    if kind is EventKind.USER_PROMPT_SUBMIT:
        shown = reducer.display_prompt(event.prompt or "")
        if shown is None:
            return ()
        return _chunked(echo_parts(shown), True, True, Priority.REPLY)
    if kind is EventKind.STOP:
        text = event.message
        if text is None or not text.strip():
            return ()
        return _chunked(tghtml.parts(text), False, True, Priority.REPLY)
    line = notice_line(event)
    return () if line is None else (line,)


def progress_posts(texts) -> tuple[MessagePost, ...]:
    """The in-between blocks one post carries: silent, rendered like a reply, never a reply to the prompt.
    Blocks that queued together are joined into one message."""
    return _chunked(tghtml.parts("\n\n".join(texts)), True, True, Priority.PROGRESS)


def _chunked(parts: list[str], silent: bool, html: bool, priority: Priority) -> tuple[MessagePost, ...]:
    return tuple(MessagePost(tuple(parts[start:start + PARTS_PER_OP]), silent, html, priority)
                 for start in range(0, len(parts), PARTS_PER_OP))


def echo_parts(prompt: str) -> list[str]:
    """The echo Telegram shows: a bold header, then the prompt quoted and escaped. Only the first
    part carries the header, and every part closes its quote. Must equal the Local Machine's htmlParts."""
    chunks = _echo_chunks(prompt)
    return [(ECHO_HEADER if index == 0 else "") + ECHO_OPEN + _escape(chunk) + ECHO_CLOSE
            for index, chunk in enumerate(chunks)]


def _echo_chunks(prompt: str) -> list[str]:
    """Split the unescaped prompt on the 4096 visible limit, reserving the header on the first part."""
    if not prompt:
        return []
    chunks: list[str] = []
    current = ""
    visible = 0
    budget = ECHO_LIMIT - ECHO_HEADER_VISIBLE
    for char in prompt:
        width = len(char.encode("utf-16-le")) // 2
        if visible + width > budget:
            chunks.append(current)
            current = ""
            visible = 0
            budget = ECHO_LIMIT
        current += char
        visible += width
    if current:
        chunks.append(current)
    return chunks


def _escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def notice_line(event: model.HookEvent) -> MessagePost | None:
    """The one-liner for a Notification, StopFailure, or compaction event, or None."""
    kind = event.kind
    if kind is EventKind.NOTIFICATION:
        if event.notification_type == "idle_prompt":
            return MessagePost((WAITING_INPUT,), False, False, Priority.NOTICE)
        if event.notification_type == "permission_prompt":
            return MessagePost((WAITING_PERMISSION,), False, False, Priority.NOTICE)
        return None
    if kind is EventKind.STOP_FAILURE:
        return MessagePost((f"⚠️ Error: {event.error or 'unknown'}",), False, False, Priority.NOTICE)
    if kind is EventKind.PRE_COMPACT:
        return MessagePost((COMPACTING_STARTED,), True, False, Priority.NOTICE)
    if kind is EventKind.POST_COMPACT:
        return MessagePost((COMPACTING_FINISHED,), True, False, Priority.NOTICE)
    return None


class Echoes:
    """The prompts the bridge pasted into a session, so their UserPromptSubmit echo is not posted
    back and the turn it starts knows which owner message it answers. A match accepts the pasted
    text anywhere in the incoming prompt, or after the paste wrapper and leading newlines are
    stripped. Text stays in memory for the expiry window and is never logged or persisted."""

    def __init__(self) -> None:
        self._by_session: dict[model.SessionId, list[tuple[str, float, int]]] = {}

    def remember(self, text: str, session_id: model.SessionId, now: float, message_id: int) -> None:
        """A retry of the same message replaces its earlier entry."""
        trimmed = text.strip()
        if not trimmed:
            return
        self._prune(session_id, now)
        entries = [entry for entry in self._by_session.get(session_id, []) if entry[2] != message_id]
        self._by_session[session_id] = entries + [(trimmed, now, message_id)]

    def take(self, raw: str, session_id: model.SessionId, now: float) -> int | None:
        """The owner's message this prompt echoes, or None when the bridge did not type it. The entry is
        taken, so two prompts with the same text each match their own message: an exact match beats a
        containing one, oldest first."""
        self._prune(session_id, now)
        entries = self._by_session.get(session_id)
        if not entries:
            return None
        incoming = unwrapped(raw)
        match = next((entry for entry in entries if incoming == entry[0]), None) \
            or next((entry for entry in entries if entry[0] in incoming), None)
        if match is None:
            return None
        entries.remove(match)
        if not entries:
            self._by_session.pop(session_id, None)
        return match[2]

    def forget(self, session_id: model.SessionId, message_id: int) -> None:
        entries = [entry for entry in self._by_session.get(session_id, []) if entry[2] != message_id]
        if entries:
            self._by_session[session_id] = entries
        else:
            self._by_session.pop(session_id, None)

    def _prune(self, session_id: model.SessionId, now: float) -> None:
        entries = self._by_session.get(session_id)
        if entries is None:
            return
        live = [entry for entry in entries if now - entry[1] < EXPIRY_S]
        if live:
            self._by_session[session_id] = live
        else:
            self._by_session.pop(session_id, None)


def unwrapped(raw: str) -> str:
    """Remove the paste wrapper and the leading newlines Claude Code adds to a large multi-line
    paste, keeping the pasted text itself."""
    text = raw
    start = text.find("<pasted_content")
    if start >= 0:
        close = text.find(">", start)
        if close >= 0:
            text = text[:start] + text[close + 1:]
    end = text.find("</pasted_content>")
    if end >= 0:
        text = text[:end] + text[end + len("</pasted_content>"):]
    return text.strip()
