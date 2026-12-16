#!/usr/bin/env python3
import argparse
import itertools
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KNOWN = {"getMe", "getChat", "getChatMember", "getUpdates", "sendMessage", "editMessageText", "createForumTopic",
         "editForumTopic", "closeForumTopic", "reopenForumTopic", "pinChatMessage", "editMessageReplyMarkup",
         "answerCallbackQuery", "deleteMessage", "setMyProfilePhoto", "setMessageReaction"}
# ReactionTypeEmoji's emoji list in the Bot API docs. Telegram refuses any other emoji, a variation selector included.
REACTIONS = set("👍 👎 ❤ 🔥 🥰 👏 😁 🤔 🤯 😱 🤬 😢 🎉 🤩 🤮 💩 🙏 👌 🕊 🤡 🥱 🥴 😍 🐳 ❤‍🔥 🌚 🌭 💯 🤣 ⚡ 🍌 🏆 💔 🤨 😐 "
                "🍓 🍾 💋 🖕 😈 😴 😭 🤓 👻 👨‍💻 👀 🎃 🙈 😇 😨 🤝 ✍ 🤗 🫡 🎅 🎄 ☃ 💅 🤪 🗿 🆒 💘 🙉 🦄 😘 💊 🙊 😎 👾 "
                "🤷‍♂ 🤷 🤷‍♀ 😡".split())
MESSAGE_IDS = itertools.count(1000)
THREAD_IDS = itertools.count(1)


def valid_reaction(reaction):
    return isinstance(reaction, list) and all(
        isinstance(item, dict) and item.get("type") == "emoji" and item.get("emoji") in REACTIONS for item in reaction)


def parse_multipart(raw, content_type):
    """Enough of multipart/form-data to name the fields, count the file parts, and size them."""
    boundary = ""
    for part in content_type.split(";")[1:]:
        key, _, value = part.strip().partition("=")
        if key == "boundary":
            boundary = value.strip('"')
    fields = {}
    if not boundary:
        return fields
    files = 0
    for section in raw.split(b"--" + boundary.encode()):
        section = section.strip(b"\r\n")
        if not section or section == b"--":
            continue
        head, _, content = section.partition(b"\r\n\r\n")
        text = head.decode("latin-1")
        name = ""
        for line in text.split("\r\n"):
            if line.lower().startswith("content-disposition:"):
                for piece in line.split(";"):
                    key, _, value = piece.strip().partition("=")
                    if key.strip().lower() == "name":
                        name = value.strip('"')
        if "filename=" in text:
            files += 1
            fields["file_bytes"] = len(content.rstrip(b"\r\n"))
            fields["file_field"] = name
        elif name:
            fields[name] = content.rstrip(b"\r\n").decode("utf-8", "replace")
    fields["files"] = files
    return fields


def validate_profile_photo(params):
    """setMyProfilePhoto takes one `photo` parameter: a JSON-serialized InputProfilePhoto that names
    its file with attach://<name>. Reject anything else, including the old three-field shape, the way
    Telegram does: 400 with a description naming the missing parameter."""
    raw = params.get("photo")
    if not isinstance(raw, str):
        return 'Bad Request: parameter "photo" is required'
    try:
        photo = json.loads(raw)
    except ValueError:
        return "Bad Request: can't parse profile photo JSON"
    if not isinstance(photo, dict):
        return "Bad Request: can't parse profile photo JSON"
    kind = photo.get("type")
    if kind not in ("static", "animated"):
        return 'Bad Request: field "type" of the profile photo is required'
    key = "photo" if kind == "static" else "animation"
    attach = photo.get(key)
    prefix = "attach://"
    if not isinstance(attach, str) or not attach.startswith(prefix) or len(attach) == len(prefix):
        return f'Bad Request: field "{key}" of the profile photo must be an attach:// reference'
    name = attach[len(prefix):]
    if params.get("file_field") != name or not params.get("files"):
        return f'Bad Request: file part "{name}" is missing'
    return None


class Handler(BaseHTTPRequestHandler):
    # Keep-alive, as the real Bot API, so a client that reuses its connection is visible in `conn`.
    protocol_version = "HTTP/1.1"
    mode_file = ""
    updates_file = ""
    token = ""
    poll_sleep = 0.0
    # Real-network shape: `latency` per request, plus `handshake` on a connection's first request
    # (TCP and TLS to api.telegram.org cost about two round trips).
    latency = 0.0
    handshake = 0.0
    long_poll = False
    stalled = False
    connections = itertools.count(1)

    def setup(self):
        super().setup()
        self.conn = next(Handler.connections)
        self.requests = 0
    # A `general` mode misroutes exactly one sendMessage before behaving normally again, so the
    # recreate that follows is not misrouted too. Reset whenever the mode leaves `general`.
    general_done = False
    # The Bot API's own view of the chat: each topic's current name, and which topic a message
    # landed in, so a topic op can answer TOPIC_NOT_MODIFIED or TOPIC_ID_INVALID like the real one.
    names = {}
    threads_by_message = {}
    # Messages that landed in General and are still there, so deleteMessage can take them back out.
    in_general = set()
    # Every message the bot sent and has not deleted, so deleteMessage can take back any of them.
    sent_messages = set()

    def mode(self):
        try:
            with open(self.mode_file) as f:
                return f.read().strip() or "ok"
        except OSError:
            return "ok"

    def deleted_thread(self):
        mode = self.mode()
        if not mode.startswith("deleted:"):
            return None
        try:
            return int(mode.split(":", 1)[1])
        except ValueError:
            return None

    def updates(self):
        if not self.updates_file:
            return []
        try:
            with open(self.updates_file) as f:
                return json.load(f)
        except (OSError, ValueError):
            return []

    def send(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        self.started = time.time()
        self.requests += 1
        delay = self.latency + (self.handshake if self.requests == 1 else 0)
        if delay:
            time.sleep(delay)
        parts = self.path.split("?")[0].strip("/").split("/")
        method = parts[-1] if parts else "?"
        mode = self.mode()
        if mode.startswith("stall:") and not Handler.stalled:
            # stall:<method>:<seconds> holds that method's first call, as a lossy network does.
            _, stalled, seconds = mode.split(":")
            if method == stalled:
                Handler.stalled = True
                time.sleep(float(seconds))
        token = parts[0][3:] if parts and parts[0].startswith("bot") else ""
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        content_type = self.headers.get("Content-Type") or ""
        if content_type.startswith("multipart/form-data"):
            params = parse_multipart(raw, content_type)
        else:
            try:
                params = json.loads(raw or b"{}")
            except ValueError:
                params = {}
            if not isinstance(params, dict):
                params = {}
        if self.token and token != self.token:
            self.log(method, params, 401, False)
            return self.send(401, {"ok": False, "error_code": 401, "description": "Unauthorized"})
        if method not in KNOWN:
            self.log(method, params, 404, False)
            return self.send(404, {"ok": False, "error_code": 404, "description": f"Not Found: {method}"})
        if method == "setMyProfilePhoto":
            error = validate_profile_photo(params)
            if error:
                self.log(method, params, 400, False)
                return self.send(400, {"ok": False, "error_code": 400, "description": error})
        if mode != "general":
            Handler.general_done = False
        if mode == "general":
            # Reproduce the observed deletion: the status edit fails, then the re-post lands in General.
            if method == "editMessageText":
                self.log(method, params, 400, False)
                return self.send(400, {"ok": False, "error_code": 400,
                                       "description": "Bad Request: message to edit not found"})
            if method == "sendMessage" and "message_thread_id" in params and not Handler.general_done:
                Handler.general_done = True
                message = {"message_id": next(MESSAGE_IDS), "date": int(time.time()),
                           "chat": {"id": params.get("chat_id")}, "text": params.get("text", "")}
                body = {"ok": True, "result": message}
                Handler.in_general.add(message["message_id"])
                self.log(method, params, 200, True, body, general=True)
                return self.send(200, body)
        if mode == "threadgone":
            self.log(method, params, 400, False)
            return self.send(400, {"ok": False, "error_code": 400, "description": "Bad Request: message thread not found"})
        deleted = self.deleted_thread()
        if deleted is not None:
            # Reproduce the measured deletion: an edit of the topic's status message fails with a
            # message error, every topic op answers TOPIC_ID_INVALID, and a send into the thread
            # answers 200 after landing in General.
            if method == "editMessageText" and Handler.threads_by_message.get(params.get("message_id")) == deleted:
                self.log(method, params, 400, False)
                return self.send(400, {"ok": False, "error_code": 400,
                                       "description": "Bad Request: message to edit not found"})
            if method in ("editForumTopic", "closeForumTopic", "reopenForumTopic") \
                    and params.get("message_thread_id") == deleted:
                self.log(method, params, 400, False)
                return self.send(400, {"ok": False, "error_code": 400,
                                       "description": "Bad Request: TOPIC_ID_INVALID"})
            if method == "sendMessage" and params.get("message_thread_id") == deleted:
                message = {"message_id": next(MESSAGE_IDS), "date": int(time.time()),
                           "chat": {"id": params.get("chat_id")}, "text": params.get("text", "")}
                body = {"ok": True, "result": message}
                Handler.in_general.add(message["message_id"])
                self.log(method, params, 200, True, body, general=True)
                return self.send(200, body)
        if mode == "avatarfail" and method == "setMyProfilePhoto":
            self.log(method, params, 400, False)
            return self.send(400, {"ok": False, "error_code": 400, "description":
                                   "Bad Request: PHOTO_INVALID"})
        if mode == "notmodified":
            self.log(method, params, 400, False)
            return self.send(400, {"ok": False, "error_code": 400, "description":
                                   "Bad Request: message is not modified: specified new message content and reply "
                                   "markup are exactly the same as a current content and reply markup of the message"})
        if mode == "editnotfound" and method == "editMessageText":
            self.log(method, params, 400, False)
            return self.send(400, {"ok": False, "error_code": 400,
                                   "description": "Bad Request: message to edit not found"})
        if mode == "conflict":
            self.log(method, params, 409, False)
            return self.send(409, {"ok": False, "error_code": 409, "description":
                                   "Conflict: terminated by other getUpdates request; make sure that only one bot instance is running"})
        if mode == "429" or mode.startswith("429:"):
            seconds = int(mode.split(":", 1)[1]) if ":" in mode else 18
            self.log(method, params, 429, False)
            return self.send(429, {"ok": False, "error_code": 429,
                                   "description": f"Too Many Requests: retry after {seconds}",
                                   "parameters": {"retry_after": seconds}})
        if method == "setMessageReaction" and not valid_reaction(params.get("reaction")):
            self.log(method, params, 400, False)
            return self.send(400, {"ok": False, "error_code": 400, "description": "Bad Request: REACTION_INVALID"})
        if method == "deleteMessage":
            target = params.get("message_id")
            if target not in Handler.sent_messages:
                self.log(method, params, 400, False)
                return self.send(400, {"ok": False, "error_code": 400,
                                       "description": "Bad Request: message to delete not found"})
            Handler.sent_messages.discard(target)
            Handler.in_general.discard(target)
        if method == "editForumTopic":
            thread = params.get("message_thread_id")
            if Handler.names.get(thread) == params.get("name"):
                self.log(method, params, 400, False)
                return self.send(400, {"ok": False, "error_code": 400,
                                       "description": "Bad Request: TOPIC_NOT_MODIFIED"})
            if isinstance(thread, int):
                Handler.names[thread] = params.get("name")
        body = self.result(method, params)
        self.log(method, params, 200, True, body)
        self.send(200, body)

    def result(self, method, params):
        if method == "getMe":
            return {"ok": True, "result": {"id": 424242, "is_bot": True, "first_name": "VibeJump Test",
                                           "username": "vj_test_bot"}}
        if method == "getChat":
            return {"ok": True, "result": {"id": params.get("chat_id"), "type": "supergroup", "is_forum": True,
                                           "title": "VibeJump"}}
        if method == "getChatMember":
            return {"ok": True, "result": {"status": "administrator", "can_manage_topics": True,
                                           "can_pin_messages": True, "can_delete_messages": False}}
        if method == "getUpdates":
            offset = params.get("offset")

            def pending():
                updates = self.updates()
                if isinstance(offset, int) and offset > 0:
                    updates = [u for u in updates
                               if isinstance(u, dict) and isinstance(u.get("update_id"), int)
                               and u["update_id"] >= offset]
                return updates

            updates = pending()
            if not updates and not self.long_poll:
                time.sleep(self.poll_sleep)
            # A long poll, as the real one: it answers as soon as an update arrives, or empty at the end.
            deadline = time.time() + self.poll_sleep
            while self.long_poll and not updates and time.time() < deadline:
                time.sleep(min(0.05, max(0.0, deadline - time.time())))
                updates = pending()
            return {"ok": True, "result": updates}
        if method in ("sendMessage", "editMessageText"):
            message = {"message_id": params.get("message_id") or next(MESSAGE_IDS),
                       "date": int(time.time()),
                       "chat": {"id": params.get("chat_id")},
                       "text": params.get("text", "")}
            if "message_thread_id" in params:
                message["message_thread_id"] = params["message_thread_id"]
                message["is_topic_message"] = True
            return {"ok": True, "result": message}
        if method == "createForumTopic":
            thread = next(THREAD_IDS)
            Handler.names[thread] = params.get("name", "")
            return {"ok": True, "result": {"message_thread_id": thread,
                                           "name": params.get("name", ""),
                                           "icon_color": params.get("icon_color")}}
        return {"ok": True, "result": True}

    def log(self, method, params, status, ok, result=None, general=False):
        text = params.get("text")
        entry = {"t": round(time.time(), 3), "method": method, "status": status, "ok": bool(ok),
                 "text_len": len(text.encode()) if isinstance(text, str) else 0,
                 "t0": round(self.started, 3), "conn": self.conn, "fresh": self.requests == 1}
        if general:
            entry["general"] = True
        if method in ("sendMessage", "editMessageText") and isinstance(result, dict):
            assigned = (result.get("result") or {}).get("message_id")
            if assigned is not None:
                entry["message_id"] = assigned
                Handler.sent_messages.add(assigned)
                if "message_thread_id" in params:
                    Handler.threads_by_message[assigned] = params["message_thread_id"]
        if params.get("disable_notification"):
            entry["silent"] = True
        if params.get("parse_mode") == "HTML":
            entry["html"] = True
        if "message_thread_id" in params:
            entry["thread"] = params["message_thread_id"]
        reply = params.get("reply_parameters")
        if isinstance(reply, dict) and "message_id" in reply:
            entry["reply_to"] = reply["message_id"]
        if "name" in params:
            entry["name"] = params["name"]
        if "icon_color" in params:
            entry["icon_color"] = params["icon_color"]
        if method == "getUpdates":
            if isinstance(result, dict):
                entry["got"] = len(result.get("result") or [])
            entry["offset"] = params.get("offset")
        if method in ("pinChatMessage", "editMessageText", "editMessageReplyMarkup", "deleteMessage",
                      "setMessageReaction") and "message_id" in params:
            entry["message_id"] = params["message_id"]
        if method == "setMessageReaction" and valid_reaction(params.get("reaction")):
            entry["reaction"] = [r["emoji"] for r in params["reaction"]]
        markup = params.get("reply_markup")
        if isinstance(markup, dict):
            keys = [b for row in markup.get("inline_keyboard") or [] for b in row]
            entry["buttons"] = [b.get("callback_data") for b in keys]
            entry["checked"] = [i for i, b in enumerate(keys) if str(b.get("text", "")).startswith("✓")]
            if markup.get("force_reply"):
                entry["force_reply"] = True
        if method == "answerCallbackQuery":
            entry["callback"] = params.get("callback_query_id")
        if method == "createForumTopic" and isinstance(result, dict):
            entry["thread"] = (result.get("result") or {}).get("message_thread_id")
        if method == "setMyProfilePhoto":
            entry["multipart"] = bool(params.get("files"))
            entry["file_field"] = params.get("file_field")
            entry["file_bytes"] = params.get("file_bytes")
            photo = {}
            raw = params.get("photo")
            if isinstance(raw, str):
                try:
                    parsed = json.loads(raw)
                except ValueError:
                    parsed = None
                if isinstance(parsed, dict):
                    photo = parsed
            entry["type"] = photo.get("type")
            if photo.get("type") == "animated":
                entry["main_frame"] = photo.get("main_frame_timestamp")
        print(json.dumps(entry, separators=(",", ":"), ensure_ascii=False), flush=True)

    def log_message(self, *args):
        pass


parser = argparse.ArgumentParser()
parser.add_argument("--port", type=int, required=True)
parser.add_argument("--mode-file", required=True)
parser.add_argument("--token", default="")
parser.add_argument("--updates-file", default="")
parser.add_argument("--poll-sleep", type=float, default=0.0)
parser.add_argument("--latency", type=float, default=0.0)
parser.add_argument("--handshake", type=float, default=0.0)
parser.add_argument("--long-poll", action="store_true")
args = parser.parse_args()
Handler.latency = args.latency
Handler.handshake = args.handshake
Handler.long_poll = args.long_poll
Handler.mode_file = args.mode_file
Handler.token = args.token
Handler.updates_file = args.updates_file
Handler.poll_sleep = args.poll_sleep
ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
