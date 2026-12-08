"""The token lives in BotApi and in no other variable. BotApi.call turns every
exception into a parsed result, so no traceback can print the URL.
"""
from __future__ import annotations

import json
import queue
import time
import urllib.error
import urllib.request

from model import (
    Command,
    CommandName,
    Config,
    Conflict,
    Drop,
    DropReason,
    NetworkDown,
    NotModified,
    Ok,
    Press,
    Refused,
    RetryAfter,
    Text,
    ThreadGone,
    Update,
)

POLL_TIMEOUT_S = 50
HTTP_TIMEOUT_S = 60
SEND_TIMEOUT_S = 10
BACKOFF_S = (1, 2, 4, 8, 16, 30)
CONFLICT_RETRY_S = 60
ALLOWED_UPDATES = ["message", "callback_query"]
IDLE_POLL_S = 0.5


class BotApi:
    def __init__(self, cfg: Config, token: str) -> None:
        self._cfg = cfg
        self._token = token

    def _redact(self, text: str) -> str:
        return text.replace(self._token, "<token>") if self._token else text

    def _http_error(self, err: urllib.error.HTTPError) -> object:
        try:
            body = json.loads(err.read().decode("utf-8"))
        except Exception:
            body = None
        description = "refused"
        params = {}
        if isinstance(body, dict):
            if isinstance(body.get("description"), str):
                description = body["description"]
            if isinstance(body.get("parameters"), dict):
                params = body["parameters"]
        if err.code == 409:
            return Conflict()
        if "conflict" in description.lower():
            return Conflict()
        if err.code == 429:
            seconds = params.get("retry_after", 5)
            try:
                seconds = float(seconds)
            except (TypeError, ValueError):
                seconds = 5.0
            return RetryAfter(seconds)
        if err.code == 400:
            lowered = description.lower()
            if "message thread not found" in lowered:
                return ThreadGone()
            if "message is not modified" in lowered:
                return NotModified()
        return Refused(self._redact(description))

    def call(self, method: str, params: dict, timeout: float) -> tuple[object, object]:
        url = f"{self._cfg.api_base}/bot{self._token}/{method}"
        try:
            data = json.dumps(params).encode("utf-8")
            request = urllib.request.Request(
                url, data=data, method="POST", headers={"Content-Type": "application/json"}
            )
            try:
                with urllib.request.urlopen(request, timeout=timeout) as response:
                    raw = response.read()
            except urllib.error.HTTPError as err:
                return self._http_error(err), None
            parsed = json.loads(raw.decode("utf-8"))
            if not isinstance(parsed, dict):
                return NetworkDown(), None
            if parsed.get("ok") is not True:
                description = parsed.get("description")
                if not isinstance(description, str):
                    description = "refused"
                return Refused(self._redact(description)), None
            result = parsed.get("result")
            thread = result.get("message_thread_id") if isinstance(result, dict) else None
            message_id = result.get("message_id") if isinstance(result, dict) else None
            return Ok(thread, message_id), result
        except Exception:
            return NetworkDown(), None


def _int(value: object) -> int | None:
    if isinstance(value, bool) or not isinstance(value, int):
        return None
    return value


def _user_id(container: object) -> int | None:
    if not isinstance(container, dict):
        return None
    return _int(container.get("id"))


def parse_update(raw: dict, cfg: Config) -> object:
    if "message" in raw:
        return _parse_message(raw.get("message"), cfg)
    if "callback_query" in raw:
        return _parse_callback(raw.get("callback_query"), cfg)
    return Drop(DropReason.KIND)


def _parse_message(message: object, cfg: Config) -> object:
    if not isinstance(message, dict):
        return Drop(DropReason.KIND)
    if _user_id(message.get("chat")) != cfg.chat_id:
        return Drop(DropReason.CHAT)
    sender = _user_id(message.get("from"))
    if sender is None or sender not in cfg.allow:
        return Drop(DropReason.SENDER)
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
        head, _, args = text.partition(" ")
        name = head[1:]
        if "@" in name:
            name, at_bot = name.split("@", 1)
            if not cfg.bot_username or at_bot.lower() != cfg.bot_username.lower():
                return Drop(DropReason.OTHER_BOT)
        try:
            return Command(thread, message_id, CommandName(name), args)
        except ValueError:
            return Text(thread, message_id, reply_to, text)
    return Text(thread, message_id, reply_to, text)


def _parse_callback(query: object, cfg: Config) -> object:
    if not isinstance(query, dict):
        return Drop(DropReason.KIND)
    message = query.get("message")
    if not isinstance(message, dict):
        return Drop(DropReason.KIND)
    if _user_id(message.get("chat")) != cfg.chat_id:
        return Drop(DropReason.CHAT)
    sender = _user_id(query.get("from"))
    if sender is None or sender not in cfg.allow:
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


class Poller:
    def __init__(self, api: BotApi, cfg: Config, committed: int, acks: "queue.Queue[int]",
                 inbox: "queue.Queue[Update]", log=None) -> None:
        self._api = api
        self._cfg = cfg
        self._committed = committed
        self._acks = acks
        self._inbox = inbox
        self._log = log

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
            ids = []
            for entry in updates:
                if not isinstance(entry, dict) or _int(entry.get("update_id")) is None:
                    continue
                update_id = entry["update_id"]
                ids.append(update_id)
                self._inbox.put(Update(update_id, parse_update(entry, self._cfg)))
            if not ids:
                continue
            max_id = max(ids)
            while True:
                acked = self._acks.get()
                if acked >= max_id:
                    self._committed = acked
                    break
