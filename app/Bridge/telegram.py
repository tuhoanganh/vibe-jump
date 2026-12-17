"""The token lives in BotApi and in no other variable. BotApi.call turns every
exception into a parsed result, so no traceback can print the URL.
"""
from __future__ import annotations

import http.client
import json
import os
import queue
import re
import socket
import ssl
import threading
import time
import urllib.parse
from collections import deque
from dataclasses import dataclass, field

import topics
from model import (
    Allowlist,
    AnswerPress,
    CloseReason,
    CloseTopic,
    Command,
    CommandName,
    Config,
    Conflict,
    CreateTopic,
    DeleteMessage,
    DeleteStray,
    Drop,
    DropReason,
    EditAgentList,
    EditAsk,
    EditOpening,
    EditStatus,
    NetworkDown,
    NotModified,
    Ok,
    OpResult,
    Pin,
    Pinned,
    PostAgentList,
    PostAsk,
    PostAskPrompt,
    PostMessage,
    PostOpening,
    PostStatus,
    Press,
    Priority,
    ProbeTopic,
    Refused,
    RenameTopic,
    ReopenTopic,
    RetryAfter,
    SendNote,
    Text,
    ThreadGone,
    TopicOp,
    Update,
)

# The Remote Machine's link to Telegram drops for 10-50 s every few minutes (2026-12-17 bridge.log), and the
# long poll open across a drop never answers. An idle long poll sends nothing, so only the read timeout finds the
# dead socket, and an update sent meanwhile waits for it. A short poll keeps that wait under HTTP_TIMEOUT_S; the
# margin lets Telegram's empty answer arrive before the client gives up.
POLL_TIMEOUT_S = 10
HTTP_TIMEOUT_S = 15
# A reused connection answers in about 0.25 s and a new one in under 2.5 s from the Remote Machine (2026-12-12), so a
# call past these timeouts has stalled. A stalled call holds every op behind it.
SEND_TIMEOUT_S = 5
ANSWER_TIMEOUT_S = 3
# A callback answer is useless once the client gives up on it, so a failed one is tried once more.
ANSWER_TRIES = 2
# Telegram keeps an idle connection at least 90 s (S3.1b); an older one is redialed before use.
KEEPALIVE_IDLE_S = 60.0
BACKOFF_S = (1, 2, 4, 8, 16, 30)
CONFLICT_RETRY_S = 60
ALLOWED_UPDATES = ["message", "callback_query"]
IDLE_POLL_S = 0.5

BUDGET_OPS = 20
BUDGET_WINDOW_S = 61.0
ASK_RESERVE = 1
MIN_GAP_S = 1.0
STATUS_FLOOR_S = 20.0
RETRY_DELAYS = (1, 2, 4, 8, 16, 30)
MAX_SLEEP_S = 5.0
_ERROR_CODE = re.compile(r"[A-Z][A-Z0-9_]{2,63}")
_UNSAFE_LOG = re.compile(r"[^A-Za-z0-9_@.%:+-]+")


class _Failed(Exception):
    """A call that got no HTTP response. It carries words for the log, never the URL."""

    def __init__(self, outcome: str, conn: str) -> None:
        super().__init__(outcome)
        self.outcome = outcome
        self.conn = conn


class BotApi:
    """Each thread keeps one keep-alive connection, so the Poller's long poll never holds the Sender's. From the
    Remote Machine a reused connection answers in 0.24 s and a new one in 0.85 s (median of 9, 2026-12-12)."""

    def __init__(self, cfg: Config, token: str, log=None) -> None:
        self._token = token
        self._log = log
        base = urllib.parse.urlsplit(cfg.api_base)
        self._connection = http.client.HTTPSConnection if base.scheme == "https" else http.client.HTTPConnection
        self._host = base.hostname or ""
        self._port = base.port
        self._prefix = base.path.rstrip("/")
        self._local = threading.local()

    def _redact(self, text: str) -> str:
        return text.replace(self._token, "<token>") if self._token else text

    def _error(self, status: int, body: object) -> object:
        description = "refused"
        params = {}
        if isinstance(body, dict):
            if isinstance(body.get("description"), str):
                description = body["description"]
            if isinstance(body.get("parameters"), dict):
                params = body["parameters"]
        if status == 409:
            return Conflict()
        if "conflict" in description.lower():
            return Conflict()
        if status == 429:
            seconds = params.get("retry_after", 5)
            try:
                seconds = float(seconds)
            except (TypeError, ValueError):
                seconds = 5.0
            return RetryAfter(seconds)
        if status == 400:
            lowered = description.lower()
            if "message thread not found" in lowered or "topic_id_invalid" in lowered:
                return ThreadGone()
            if "message is not modified" in lowered or "topic_not_modified" in lowered:
                return NotModified()
        return Refused(self._redact(description), status)

    def call_multipart(self, method: str, fields: dict, files: dict, timeout: float) -> object:
        """A multipart upload, for setMyProfilePhoto. `files` maps a form field to
        (filename, content type, bytes). The token stays in the URL, never in the body."""
        boundary = "vj-" + os.urandom(16).hex()
        body = bytearray()
        for name in sorted(fields):
            body += f"--{boundary}\r\n".encode()
            body += f'Content-Disposition: form-data; name="{name}"\r\n\r\n'.encode()
            body += f"{fields[name]}\r\n".encode()
        for name, (filename, content_type, blob) in files.items():
            body += f"--{boundary}\r\n".encode()
            body += f'Content-Disposition: form-data; name="{name}"; filename="{filename}"\r\n'.encode()
            body += f"Content-Type: {content_type}\r\n\r\n".encode()
            body += blob
            body += b"\r\n"
        body += f"--{boundary}--\r\n".encode()
        result, _ = self._call(method, bytes(body), f"multipart/form-data; boundary={boundary}", timeout, {})
        return result

    def call(self, method: str, params: dict, timeout: float) -> tuple[object, object]:
        try:
            data = json.dumps(params).encode("utf-8")
        except (TypeError, ValueError):
            return NetworkDown(), None
        return self._call(method, data, "application/json", timeout, params)

    def _call(self, method: str, body: bytes, content_type: str, timeout: float,
              params: dict) -> tuple[object, object]:
        started = time.monotonic()
        try:
            status, raw, conn = self._post(method, body, content_type, timeout)
        except _Failed as failed:
            self._note(method, started, failed.outcome, failed.conn)
            return NetworkDown(), None
        try:
            result, payload = self._parse(status, raw, params)
        except Exception:
            result, payload = NetworkDown(), None
        ok = status == 200 and isinstance(result, (Ok, ThreadGone))
        error = error_word(result.description) if isinstance(result, Refused) else None
        self._note(method, started, "ok" if ok else str(status), conn, error)
        return result, payload

    def _post(self, method: str, body: bytes, content_type: str, timeout: float) -> tuple[int, bytes, str]:
        """(status, body, fresh|reused|redial). A reused connection the server already closed fails before the
        server reads the request, so it is redialed once, at once."""
        local = self._local
        conn = getattr(local, "conn", None)
        if conn is None:
            conn = local.conn = self._connection(self._host, self._port, timeout=timeout)
        elif conn.sock is not None and time.monotonic() - local.used > KEEPALIVE_IDLE_S:
            conn.close()
        conn.timeout = timeout
        word = "fresh" if conn.sock is None else "reused"
        path = f"{self._prefix}/bot{self._token}/{method}"
        while True:
            if conn.sock is not None:
                conn.sock.settimeout(timeout)
            try:
                conn.request("POST", path, body, {"Content-Type": content_type})
                response = conn.getresponse()
                raw = response.read()
            except socket.timeout:
                conn.close()
                raise _Failed("timeout", word) from None
            except (ConnectionError, ssl.SSLEOFError):
                conn.close()
                if word == "reused":
                    word = "redial"
                    continue
                raise _Failed("unreachable", word) from None
            except Exception:
                conn.close()
                raise _Failed("unreachable", word) from None
            local.used = time.monotonic()
            return response.status, raw, word

    def _parse(self, status: int, raw: bytes, params: dict) -> tuple[object, object]:
        try:
            body = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            body = None
        if not 200 <= status < 300:
            return self._error(status, body), None
        if not isinstance(body, dict):
            return NetworkDown(), None
        if body.get("ok") is not True:
            description = body.get("description")
            if not isinstance(description, str):
                description = "refused"
            code = body.get("error_code")
            return Refused(self._redact(description), code if isinstance(code, int) else None), None
        result = body.get("result")
        misroute = misroute_of(params, result)
        if misroute is not None:
            return ThreadGone(misroute[0], misroute[1]), result
        thread = result.get("message_thread_id") if isinstance(result, dict) else None
        message_id = result.get("message_id") if isinstance(result, dict) else None
        return Ok(thread, message_id), result

    def _note(self, method: str, started: float, outcome: str, conn: str, error: str | None = None) -> None:
        # A long poll lasts as long as its timeout, so only a failed one says anything about the link.
        if self._log is None or (method == "getUpdates" and outcome == "ok"):
            return
        fields = {"method": method, "ms": round((time.monotonic() - started) * 1000), "outcome": outcome,
                  "conn": conn}
        if error is not None:
            fields["error"] = error
        self._log.event("tg call", **fields)


def error_word(description: str) -> str:
    """Telegram's refusal as one log field: its code word, such as REACTION_INVALID, or else its words. Only the
    description before its first quote is read, since a quote can open text the bot sent."""
    head = description.split('"')[0]
    code = _ERROR_CODE.search(head)
    if code is not None:
        return code.group(0)
    return _UNSAFE_LOG.sub("_", head).strip("_")[:64] or "refused"


def misroute_of(params: dict, result: object) -> tuple[int, int] | None:
    """The requested topic and the stray message id when Telegram returned a message outside it.

    A send that carried message_thread_id N must come back as a message in topic N with
    is_topic_message true. A message with no thread id, a different one, or no is_topic_message
    landed somewhere else, so it counts as a gone topic even though Telegram answered 200.
    """
    if not isinstance(result, dict):
        return None
    sent_to = params.get("message_thread_id")
    if isinstance(sent_to, bool) or not isinstance(sent_to, int):
        return None
    message_id = result.get("message_id")
    if isinstance(message_id, bool) or not isinstance(message_id, int):
        return None
    if result.get("message_thread_id") != sent_to or result.get("is_topic_message") is not True:
        return (sent_to, message_id)
    return None


def _int(value: object) -> int | None:
    if isinstance(value, bool) or not isinstance(value, int):
        return None
    return value


def _user_id(container: object) -> int | None:
    if not isinstance(container, dict):
        return None
    return _int(container.get("id"))


@dataclass(frozen=True)
class Allowed:
    also_pin: Pin | None = None


@dataclass(frozen=True)
class Pinning:
    pin: Pin


def admit(allow: Allowlist, sender: object, pins: dict[str, int], usernames: bool = True) -> Allowed | Pinning | Drop:
    user_id = _user_id(sender)
    if user_id is None:
        return Drop(DropReason.SENDER)
    raw_name = sender.get("username")
    held = raw_name.lower() if isinstance(raw_name, str) and raw_name.lower() in allow.usernames else None
    claim = Pin(held, user_id) if usernames and held is not None and held not in pins else None
    if user_id in allow.ids:
        return Allowed(claim)
    if not usernames:
        return Drop(DropReason.USERNAMES_OFF if held is not None else DropReason.SENDER)
    if any(pins.get(name) == user_id for name in allow.usernames):
        return Allowed(claim)
    if claim is not None:
        return Pinning(claim)
    return Drop(DropReason.SENDER if held is None else DropReason.PIN_MISMATCH)


def parse_update(raw: dict, cfg: Config, pins: dict[str, int], usernames: bool = True) -> tuple[object, Pin | None]:
    if "message" in raw:
        return _parse_message(raw.get("message"), cfg, pins, usernames)
    if "callback_query" in raw:
        return _parse_callback(raw.get("callback_query"), cfg, pins, usernames), None
    return Drop(DropReason.KIND), None


def parse_batch(entries: list, cfg: Config, pins: dict[str, int],
                usernames: bool = True) -> tuple[list[Update], dict[str, int]]:
    out = []
    pins = dict(pins)
    for entry in entries:
        if not isinstance(entry, dict) or _int(entry.get("update_id")) is None:
            continue
        item, pin = parse_update(entry, cfg, pins, usernames)
        if pin is not None:
            pins[pin.username] = pin.user_id
        out.append(Update(entry["update_id"], item, pin))
    return out, pins


def _parse_message(message: object, cfg: Config, pins: dict[str, int], usernames: bool) -> tuple[object, Pin | None]:
    if not isinstance(message, dict):
        return Drop(DropReason.KIND), None
    if _user_id(message.get("chat")) != cfg.chat_id:
        return Drop(DropReason.CHAT), None
    admission = admit(cfg.allow, message.get("from"), pins, usernames)
    if isinstance(admission, Drop):
        return admission, None
    item = _parse_admitted(message, cfg)
    if isinstance(admission, Allowed):
        return item, admission.also_pin
    if isinstance(item, Drop):
        return item, admission.pin
    return Pinned(item.thread, item.message_id), admission.pin


def _parse_admitted(message: dict, cfg: Config) -> object:
    message_id = _int(message.get("message_id"))
    if message_id is None:
        return Drop(DropReason.KIND)
    text = message.get("text")
    if not isinstance(text, str) or text == "":
        return Drop(DropReason.SERVICE)
    thread = _int(message.get("message_thread_id"))
    reply_to = None
    replied = message.get("reply_to_message")
    if isinstance(replied, dict):
        reply_to = _int(replied.get("message_id"))
    if text.startswith("/"):
        at = next((i for i, ch in enumerate(text) if ch in " \t\n"), None)
        head, args = (text, "") if at is None else (text[:at], text[at + 1:])
        name = head[1:]
        if "@" in name:
            name, at_bot = name.split("@", 1)
            if not cfg.bot_username or at_bot.lower() != cfg.bot_username.lower():
                return Drop(DropReason.OTHER_BOT)
        try:
            return Command(thread, message_id, CommandName(name), args, _int(message.get("date")))
        except ValueError:
            return Text(thread, message_id, reply_to, text)
    return Text(thread, message_id, reply_to, text)


def _parse_callback(query: object, cfg: Config, pins: dict[str, int], usernames: bool) -> object:
    if not isinstance(query, dict):
        return Drop(DropReason.KIND)
    message = query.get("message")
    if not isinstance(message, dict):
        return Drop(DropReason.KIND)
    if _user_id(message.get("chat")) != cfg.chat_id:
        return Drop(DropReason.CHAT)
    admission = admit(cfg.allow, query.get("from"), pins, usernames)
    if isinstance(admission, Drop):
        return admission
    if isinstance(admission, Pinning):
        return Drop(DropReason.SENDER)
    message_id = _int(message.get("message_id"))
    callback_id = query.get("id")
    data = query.get("data")
    if message_id is None or not isinstance(callback_id, str) or not isinstance(data, str):
        return Drop(DropReason.KIND)
    parts = data.split(":")
    if len(parts) != 3:
        return Drop(DropReason.KIND)
    kind, token, raw_index = parts
    if not kind or not token:
        return Drop(DropReason.KIND)
    try:
        index = int(raw_index, 10)
    except ValueError:
        return Drop(DropReason.KIND)
    return Press(callback_id, message_id, kind, token, index)


@dataclass
class Pending:
    """One op in flight. from_index is the next call to run; reply holds ids from calls Telegram
    already accepted, so a requeue never repeats them and still reports their message id."""
    op: TopicOp
    seq: int
    from_index: int = 0
    attempts: int = 0
    not_before: float = 0.0
    reply: Ok | None = None


@dataclass
class Outbox:
    """Keyed priority queue with one rate budget, a 1 s gap, and a per-topic status floor.

    A newer op with the same key replaces a queued one. Ordering is (priority, seq), except that a topic's posts
    keep their queue order, and in-between text yields its place to an ask, or only when the window lacks room for
    it and the later post (_overtakes_progress). A post that is not its topic's turn holds nothing. A sliding 61 s
    window holds at most 20 accepted chat writes; an op at ASK priority may use all 20, any other op only 19 so an
    ask always has a slot. A callback answer is unpaced (topics.paced): it skips the gap, the window, and a held
    tier. A 429 on any call pauses the whole outbox for retry_after and requeues the failing op from the failed
    call. A network failure requeues from the failed call after a backoff. notModified, threadGone, and a refusal
    all end the op.

    There is no lastSent dedupe: core updates its record from the OpResult, so it never re-emits
    a settled op. A repeat could only come from core, not from this queue.
    """
    pending: dict[tuple, Pending] = field(default_factory=dict)
    sent_at: deque = field(default_factory=deque)
    status_at: dict[int, float] = field(default_factory=dict)
    paused_until: float = 0.0
    last_call: float | None = None
    seq: int = 0
    # A test bridge may widen the window: its stub does not rate-limit. Production keeps 20.
    budget: int = BUDGET_OPS

    def put(self, op: TopicOp, now: float) -> None:
        self.seq += 1
        self.pending[topics.op_key(op)] = Pending(op, self.seq, 0, 0, now)

    def next_due(self, now: float) -> tuple[Pending | None, float]:
        """(op to send now, 0) or (None, seconds until something may be due; 0 when idle)."""
        horizon = now - BUDGET_WINDOW_S
        while self.sent_at and self.sent_at[0] <= horizon:
            self.sent_at.popleft()
        if not self.pending:
            return None, 0.0
        if self.paused_until > now:
            return None, self.paused_until - now
        gap = self.last_call + MIN_GAP_S if self.last_call is not None and self.last_call + MIN_GAP_S > now else None
        blocked: float | None = gap
        # An op waiting on backoff or budget holds the later ops of its tier, so a tier stays FIFO.
        held_tiers: set[Priority] = set()
        # Only a topic's oldest queued post may go, so its messages land in queue order whatever their tier.
        heads: dict[int, int] = {}
        for entry in self.pending.values():
            thread = topics.post_thread(entry.op)
            if thread is not None and entry.seq < heads.get(thread, entry.seq + 1):
                heads[thread] = entry.seq
        ordered = sorted(self.pending.items(), key=lambda item: (topics.priority(item[1].op), item[1].seq))
        for key, entry in ordered:
            tier = topics.priority(entry.op)
            paced = topics.paced(entry.op)
            if paced and (tier in held_tiers or gap is not None):
                continue
            thread = topics.post_thread(entry.op)
            if thread is not None and heads[thread] != entry.seq and not self._overtakes_progress(entry, thread):
                continue
            if entry.not_before > now:
                blocked = _earlier(blocked, entry.not_before)
                # A callback answer orders nothing, so its backoff holds nothing.
                if paced:
                    held_tiers.add(tier)
                continue
            topic = topics.status_topic(entry.op)
            if topic is not None and topic in self.status_at:
                floor = self.status_at[topic] + STATUS_FLOOR_S
                if floor > now:
                    blocked = _earlier(blocked, floor)
                    held_tiers.add(tier)
                    continue
            calls = topics.cost(entry.op)
            cap = self.budget if tier == Priority.ASK else self.budget - ASK_RESERVE
            if paced and len(self.sent_at) + calls > cap:
                needed = len(self.sent_at) + calls - cap
                if needed > 0 and len(self.sent_at) >= needed:
                    blocked = _earlier(blocked, self.sent_at[needed - 1] + BUDGET_WINDOW_S)
                held_tiers.add(tier)
                continue
            del self.pending[key]
            return entry, 0.0
        if blocked is not None:
            return None, max(0.0, blocked - now)
        return None, 0.0

    def _overtakes_progress(self, entry: Pending, thread: int) -> bool:
        """The Local Machine's TelegramOutbox.overtakesProgress: a post passes its topic's queued in-between text if it is an
        ask, which blocks the owner, or else only when the window lacks room for the text's unsent calls and the
        post's, so an answer never waits on the budget behind it."""
        tier = topics.priority(entry.op)
        if tier == Priority.PROGRESS:
            return False
        ahead = [other for other in self.pending.values()
                 if topics.post_thread(other.op) == thread and other.seq < entry.seq]
        if any(topics.priority(other.op) != Priority.PROGRESS for other in ahead):
            return False
        if tier == Priority.ASK:
            return True
        unsent = sum(topics.cost(other.op) - other.from_index for other in ahead)
        unsent += topics.cost(entry.op) - entry.from_index
        return len(self.sent_at) + unsent > self.budget - ASK_RESERVE

    def record_call(self, now: float, status_topic: int | None, paced: bool = True) -> None:
        if paced:
            self.sent_at.append(now)
            self.last_call = now
        if status_topic is not None:
            self.status_at[status_topic] = now

    def succeeded(self, entry: Pending) -> None:
        key = topics.op_key(entry.op)
        if self.pending.get(key) is entry:
            del self.pending[key]

    def pause(self, until: float) -> None:
        self.paused_until = max(self.paused_until, until)

    def requeue(self, entry: Pending, at: float, from_index: int, attempts: int) -> None:
        key = topics.op_key(entry.op)
        if key in self.pending:
            return
        entry.from_index = from_index
        entry.attempts = attempts
        entry.not_before = at
        self.pending[key] = entry


def _earlier(lhs: float | None, rhs: float) -> float:
    return rhs if lhs is None else min(lhs, rhs)


def _retry_delay(attempts: int) -> float:
    return float(RETRY_DELAYS[min(max(attempts, 1), len(RETRY_DELAYS)) - 1])


def _merge_reply(reply: Ok | None, result: Ok) -> Ok:
    thread = reply.thread if reply is not None else None
    message_id = reply.message_id if reply is not None else None
    if result.thread is not None:
        thread = result.thread
    if result.message_id is not None:
        message_id = result.message_id
    return Ok(thread, message_id)


# Every text the bot sends or edits turns its link previews off, as on the Local Machine.
NO_PREVIEW = {"link_preview_options": {"is_disabled": True}}
_TEXT_METHODS = frozenset(("sendMessage", "editMessageText"))


def calls_for(op: TopicOp, chat_id: int, reply: Ok | None = None, icon_color: int = 0) -> tuple:
    """Op -> ordered (method, params). The only place that names Bot API methods and payload shapes."""
    return tuple((method, params | NO_PREVIEW if method in _TEXT_METHODS else params)
                 for method, params in _calls(op, chat_id, reply, icon_color))


def _calls(op: TopicOp, chat_id: int, reply: Ok | None, icon_color: int) -> tuple:
    if isinstance(op, CreateTopic):
        return (("createForumTopic",
                 {"chat_id": chat_id, "name": op.title, "icon_color": icon_color}),)
    if isinstance(op, PostOpening):
        return (("sendMessage", {"chat_id": chat_id, "message_thread_id": op.thread,
                                 "text": op.text, "disable_notification": True}),)
    if isinstance(op, EditOpening):
        return (("editMessageText",
                 {"chat_id": chat_id, "message_id": op.message_id, "text": op.text}),)
    if isinstance(op, PostStatus):
        calls = [("sendMessage", {"chat_id": chat_id, "message_thread_id": op.thread,
                                  "text": op.text, "disable_notification": True})]
        if reply is not None and reply.message_id is not None:
            calls.append(("pinChatMessage", {"chat_id": chat_id, "message_id": reply.message_id,
                                             "disable_notification": True}))
        return tuple(calls)
    if isinstance(op, EditStatus):
        return (("editMessageText",
                 {"chat_id": chat_id, "message_id": op.message_id, "text": op.text}),)
    if isinstance(op, RenameTopic):
        return (("editForumTopic",
                 {"chat_id": chat_id, "message_thread_id": op.thread, "name": op.title}),)
    if isinstance(op, ProbeTopic):
        return (("editForumTopic",
                 {"chat_id": chat_id, "message_thread_id": op.thread, "name": op.title}),)
    if isinstance(op, CloseTopic):
        calls = []
        if op.reason in (CloseReason.ENDED, CloseReason.KILLED):
            calls.append(("sendMessage", {"chat_id": chat_id, "message_thread_id": op.thread,
                                          "text": "Session ended", "disable_notification": True}))
        calls.append(("closeForumTopic", {"chat_id": chat_id, "message_thread_id": op.thread}))
        return tuple(calls)
    if isinstance(op, ReopenTopic):
        return (("reopenForumTopic", {"chat_id": chat_id, "message_thread_id": op.thread}),)
    if isinstance(op, SendNote) and op.reaction:
        return (("setMessageReaction", {"chat_id": chat_id, "message_id": op.reply_to,
                                        "reaction": [{"type": "emoji", "emoji": op.html}]}),)
    if isinstance(op, SendNote):
        params = {"chat_id": chat_id, "text": op.html, "parse_mode": "HTML",
                  "disable_notification": op.silent}
        if op.thread is not None:
            params["message_thread_id"] = op.thread
        if op.reply_to is not None:
            params["reply_parameters"] = {"message_id": op.reply_to, "allow_sending_without_reply": True}
        if op.keyboard:
            params["reply_markup"] = _markup(op.keyboard)
        return (("sendMessage", params),)
    if isinstance(op, PostMessage):
        calls = []
        for index, part in enumerate(op.post.parts):
            params = {"chat_id": chat_id, "message_thread_id": op.thread, "text": part}
            if op.post.silent:
                params["disable_notification"] = True
            if op.post.html:
                params["parse_mode"] = "HTML"
            if index == 0 and op.post.reply_to is not None:
                params["reply_parameters"] = {"message_id": op.post.reply_to, "allow_sending_without_reply": True}
            calls.append(("sendMessage", params))
        return tuple(calls)
    if isinstance(op, PostAgentList):
        return (("sendMessage", {"chat_id": chat_id, "message_thread_id": op.thread, "text": op.text,
                                 "disable_notification": True, "parse_mode": "HTML"}),)
    if isinstance(op, EditAgentList):
        return (("editMessageText", {"chat_id": chat_id, "message_id": op.message_id, "text": op.text,
                                     "parse_mode": "HTML"}),)
    if isinstance(op, DeleteStray):
        return (("deleteMessage", {"chat_id": op.chat_id, "message_id": op.message_id}),)
    if isinstance(op, DeleteMessage):
        return (("deleteMessage", {"chat_id": chat_id, "message_id": op.message_id}),)
    if isinstance(op, AnswerPress):
        return (("answerCallbackQuery", {"callback_query_id": op.callback_id, "text": op.text}),)
    if isinstance(op, PostAsk):
        return (("sendMessage", {"chat_id": chat_id, "message_thread_id": op.thread, "text": op.text,
                                 "parse_mode": "HTML", "reply_markup": _markup(op.keyboard)}),)
    if isinstance(op, EditAsk):
        if op.text is None:
            return (("editMessageReplyMarkup", {"chat_id": chat_id, "message_id": op.message_id,
                                                "reply_markup": _markup(op.keyboard)}),)
        return (("editMessageText", {"chat_id": chat_id, "message_id": op.message_id, "text": op.text,
                                     "parse_mode": "HTML", "reply_markup": _markup(op.keyboard)}),)
    if isinstance(op, PostAskPrompt):
        return (("sendMessage", {"chat_id": chat_id, "message_thread_id": op.thread, "text": op.text,
                                 "parse_mode": "HTML",
                                 "reply_markup": {"force_reply": True, "input_field_placeholder": "Your answer"}}),)
    raise TypeError("unknown topic op")


def _markup(keyboard: tuple) -> dict:
    return {"inline_keyboard": [[{"text": text, "callback_data": data} for text, data in row] for row in keyboard]}


class Sender:
    """Thread body: drain ops from core, send what the outbox allows, report one OpResult per op.

    Reports land on core's inbox. The token stays in BotApi; logs carry a method word and no text.
    """

    def __init__(self, api: BotApi, cfg: Config, ops: "queue.Queue", inbox: "queue.Queue",
                 log=None, budget: int | None = None) -> None:
        self._api = api
        self._cfg = cfg
        self._ops = ops
        self._inbox = inbox
        self._log = log
        self._outbox = Outbox(budget=budget if budget and budget > 0 else BUDGET_OPS)

    def run(self) -> None:
        while True:
            entry, wait = self._outbox.next_due(time.time())
            if entry is None:
                self._sleep(wait)
                continue
            result = self._deliver(entry)
            if result is not None:
                self._inbox.put(result)

    def _sleep(self, wait: float) -> None:
        timeout = min(wait, MAX_SLEEP_S) if wait > 0 else MAX_SLEEP_S
        try:
            op = self._ops.get(timeout=timeout)
        except queue.Empty:
            return
        self._outbox.put(op, time.time())
        while True:
            try:
                self._outbox.put(self._ops.get_nowait(), time.time())
            except queue.Empty:
                return

    def _deliver(self, entry: Pending) -> OpResult | None:
        op = entry.op
        if isinstance(op, DeleteStray):
            return self._deliver_stray(entry)
        status_topic = topics.status_topic(op)
        while True:
            calls = calls_for(op, self._cfg.chat_id, entry.reply, self._cfg.icon_color)
            if entry.from_index >= len(calls):
                self._outbox.succeeded(entry)
                reply = entry.reply
                final = Ok(reply.thread if reply else None, reply.message_id if reply else None)
                return OpResult(op, final, reply)
            method, params = calls[entry.from_index]
            result, _ = self._api.call(method, params,
                                       ANSWER_TIMEOUT_S if isinstance(op, AnswerPress) else SEND_TIMEOUT_S)
            now = time.time()
            if isinstance(result, Ok):
                self._outbox.record_call(now, status_topic, topics.paced(op))
                entry.reply = _merge_reply(entry.reply, result)
                entry.from_index += 1
                continue
            if isinstance(result, RetryAfter):
                self._outbox.pause(now + result.seconds)
                self._outbox.requeue(entry, now, entry.from_index, entry.attempts)
                self._event(f"tg {method} retry-after")
                return None
            if isinstance(result, (NetworkDown, Conflict)):
                attempts = entry.attempts + 1
                self._event(f"tg {method} unreachable")
                if isinstance(op, AnswerPress) and attempts >= ANSWER_TRIES:
                    self._outbox.succeeded(entry)
                    return OpResult(op, result, entry.reply)
                self._outbox.requeue(entry, now + _retry_delay(attempts), entry.from_index, attempts)
                return None
            if isinstance(result, NotModified):
                self._outbox.succeeded(entry)
                self._event(f"tg {method} not-modified")
                return OpResult(op, result, entry.reply)
            if isinstance(result, ThreadGone):
                self._outbox.succeeded(entry)
                if result.misrouted is not None and result.message_id is not None:
                    # Telegram accepted the send into General. Count the call, then delete the stray
                    # ahead of the recreate at the same leading tier, since it was queued first.
                    self._outbox.record_call(now, status_topic)
                    self._outbox.put(DeleteStray(self._cfg.chat_id, result.message_id, op_sid8(op)), now)
                self._event(f"tg {method} thread-gone")
                return OpResult(op, result, entry.reply)
            self._outbox.succeeded(entry)
            self._event(f"tg {method} failed")
            return OpResult(op, result, entry.reply)

    def _deliver_stray(self, entry: Pending) -> None:
        """One deleteMessage for a stray Telegram accepted into General. A refusal is logged and the
        stray stays; a 429 or a network failure is retried."""
        op = entry.op
        result, _ = self._api.call("deleteMessage",
                                   {"chat_id": op.chat_id, "message_id": op.message_id}, SEND_TIMEOUT_S)
        now = time.time()
        if isinstance(result, Ok):
            self._outbox.record_call(now, None)
            self._outbox.succeeded(entry)
            self._event(f"tg stray deleted {op.sid8} message={op.message_id}")
            return None
        if isinstance(result, RetryAfter):
            self._outbox.pause(now + result.seconds)
            self._outbox.requeue(entry, now, 0, entry.attempts)
            self._event("tg deleteMessage retry-after")
            return None
        if isinstance(result, (NetworkDown, Conflict)):
            attempts = entry.attempts + 1
            self._outbox.requeue(entry, now + _retry_delay(attempts), 0, attempts)
            self._event("tg deleteMessage unreachable")
            return None
        self._outbox.succeeded(entry)
        reason = "gone" if isinstance(result, ThreadGone) else "refused"
        self._event(f"tg stray delete failed {op.sid8} reason={reason}")
        return None

    def _event(self, name: str) -> None:
        if self._log is not None:
            self._log.event(name)


_SID8_RE = re.compile(r"[A-Za-z0-9]{1,8}")


def op_sid8(op: TopicOp) -> str:
    """The session prefix a log line names, or `-` for an op with no session."""
    raw = getattr(op, "session_id", None)
    if isinstance(raw, str) and raw:
        prefix = raw[:8]
        return prefix if _SID8_RE.fullmatch(prefix) else "unknown"
    return "-"


class Poller:
    def __init__(self, api: BotApi, cfg: Config, committed: int, acks: "queue.Queue[int]",
                 inbox: "queue.Queue[Update]", log=None, pins: dict[str, int] | None = None,
                 usernames: bool = True) -> None:
        self._api = api
        self._cfg = cfg
        self._committed = committed
        self._acks = acks
        self._inbox = inbox
        self._log = log
        self._pins_ahead_of_core = dict(pins or {})
        self._usernames = usernames

    def run(self) -> None:
        backoff = 0
        refused = False
        while True:
            result, payload = self._api.call(
                "getUpdates",
                {"offset": self._committed + 1, "timeout": POLL_TIMEOUT_S, "allowed_updates": ALLOWED_UPDATES},
                HTTP_TIMEOUT_S,
            )
            if isinstance(result, Conflict):
                if self._log:
                    self._log.event("tg conflict")
                time.sleep(CONFLICT_RETRY_S)
                continue
            if isinstance(result, NetworkDown):
                time.sleep(BACKOFF_S[min(backoff, len(BACKOFF_S) - 1)])
                backoff += 1
                continue
            if isinstance(result, RetryAfter):
                time.sleep(result.seconds)
                continue
            if not isinstance(result, Ok):
                if isinstance(result, Refused) and not refused:
                    if self._log:
                        self._log.event("tg poll refused")
                    refused = True
                time.sleep(1)
                continue
            backoff = 0
            refused = False
            updates = payload if isinstance(payload, list) else []
            if not updates:
                time.sleep(IDLE_POLL_S)
                continue
            batch, self._pins_ahead_of_core = parse_batch(updates, self._cfg, self._pins_ahead_of_core,
                                                          self._usernames)
            if not batch:
                continue
            for update in batch:
                self._inbox.put(update)
            max_id = max(update.update_id for update in batch)
            while True:
                acked = self._acks.get()
                if acked >= max_id:
                    self._committed = acked
                    break
