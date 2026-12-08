"""vj-bridge.pyz entry point.

The lock is the single-instance boundary across systemd and cron. state.json is
written before any ack or Telegram call leaves the process, so a crash replays
from the last commit and never confirms past it. The spool is read every
SPOOL_TICK_S, and a commit happens only when the cursor or last_update_id moved.
Until the bridge drives sessions, an accepted message gets a silent "Not yet"
and a press gets "expired", sent straight through BotApi at most one call per
REPLY_GAP_S.
"""
from __future__ import annotations

import fcntl
import os
import queue
import signal
import sys
import threading
import time

if __package__ in (None, ""):
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import core as core_module
import service
import store
import telegram
from model import Command, Conflict, Cursor, Drop, NetworkDown, Ok, Press, RetryAfter, Text, Update
from spool import SpoolReader

USAGE = "usage: vj-bridge.pyz run|ensure|service install|uninstall|restart|selftest [golden-dir]"
REPLY_GAP_S = 1.0
REPLY_ATTEMPTS = 3


def _get_me(api: telegram.BotApi) -> str | None:
    delay = 1
    for attempt in range(6):
        result, payload = api.call("getMe", {}, 10)
        if isinstance(result, telegram.Ok) and isinstance(payload, dict):
            username = payload.get("username")
            return username if isinstance(username, str) else ""
        if attempt < 5:
            time.sleep(delay)
            delay = min(delay * 2, 16)
    return None


def _save_or_exit(state_path, saved, log: store.SafeLog) -> None:
    try:
        store.save_state(state_path, saved)
    except OSError:
        log.event("state write fail")
        log.close()
        os._exit(1)


def _reply(item: object, chat_id: int) -> tuple[str, dict] | None:
    if isinstance(item, (Text, Command)):
        params = {"chat_id": chat_id, "text": "Not yet", "disable_notification": True}
        if item.thread is not None:
            params["message_thread_id"] = item.thread
        return "sendMessage", params
    if isinstance(item, Press):
        return "answerCallbackQuery", {"callback_query_id": item.callback_id, "text": "expired"}
    return None


class _Replies:
    """Direct BotApi sends: REPLY_GAP_S between calls, and a 429 sleeps its retry_after and retries."""

    def __init__(self, api: telegram.BotApi, log: store.SafeLog) -> None:
        self._api = api
        self._log = log
        self._last = 0.0

    def send(self, method: str, params: dict) -> None:
        for _ in range(REPLY_ATTEMPTS):
            wait = self._last + REPLY_GAP_S - time.monotonic()
            if wait > 0:
                time.sleep(wait)
            result, _ = self._api.call(method, params, telegram.SEND_TIMEOUT_S)
            self._last = time.monotonic()
            if isinstance(result, RetryAfter):
                self._log.event(f"tg {method} retry-after")
                time.sleep(result.seconds)
                continue
            if isinstance(result, (NetworkDown, Conflict)):
                self._log.event(f"tg {method} unreachable")
            elif not isinstance(result, Ok):
                self._log.event(f"tg {method} failed")
            return


def run() -> int:
    bridge = store.BRIDGE_DIR
    try:
        bridge.mkdir(mode=0o700, parents=True, exist_ok=True)
        lock_fd = os.open(bridge / "bridge.lock", os.O_RDWR | os.O_CREAT, 0o600)
    except OSError as err:
        print(f"vj-bridge: config {err}", file=sys.stderr)
        return 78
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(lock_fd)
        return 0
    try:
        cfg, token = store.load_env(bridge / "bridge.env")
    except store.ConfigError as err:
        print(f"vj-bridge: config {err}", file=sys.stderr)
        return 78
    log = store.SafeLog(bridge / "bridge.log", token)
    api = telegram.BotApi(cfg, token)
    username = _get_me(api)
    if username is None:
        log.event("tg health fail")
        log.close()
        return 1
    cfg.bot_username = username
    log.event("bridge up", bot=f"@{username}", pid=os.getpid())

    state_path = bridge / "state.json"
    try:
        saved = store.load_state(state_path)
    except store.StateError:
        log.event("state unreadable")
        saved = store.Saved()

    reader = SpoolReader(bridge, log)
    if not saved.spool_inode:
        start = reader.initial()
        saved.spool_inode = start.inode
        saved.spool_offset = start.offset
    core = core_module.Core.start(saved, log)
    if core.dropped:
        log.event("state sessions dropped", count=core.dropped)

    inbox: "queue.Queue[Update]" = queue.Queue()
    acks: "queue.Queue[int]" = queue.Queue()
    threading.excepthook = lambda args: os._exit(1)
    poller = telegram.Poller(api, cfg, saved.last_update_id, acks, inbox, log)
    threading.Thread(target=poller.run, name="poller", daemon=True).start()
    replies = _Replies(api, log)

    stopping = threading.Event()
    signal.signal(signal.SIGTERM, lambda signum, frame: stopping.set())
    signal.signal(signal.SIGINT, lambda signum, frame: stopping.set())

    started = time.monotonic()
    last_beat = started
    updates_seen = 0
    drops: dict = {}

    while not stopping.is_set():
        try:
            pending = [inbox.get(timeout=core_module.SPOOL_TICK_S)]
        except queue.Empty:
            pending = []
        while pending:
            try:
                pending.append(inbox.get_nowait())
            except queue.Empty:
                break
        updates_seen += len(pending)

        changed = False
        sends = []
        for update in pending:
            if update.update_id <= core.last_update_id:
                continue
            core.last_update_id = update.update_id
            changed = True
            if isinstance(update.item, Drop):
                drops[update.item.reason] = drops.get(update.item.reason, 0) + 1
                continue
            call = _reply(update.item, cfg.chat_id)
            if call is not None:
                sends.append(call)
        batch = reader.read(core.cursor)
        if core.handle_spool(batch):
            changed = True
        if changed:
            saved = core.snapshot()
            _save_or_exit(state_path, saved, log)
            if batch.at_eof:
                rotated = reader.rotate_if_due(Cursor(saved.spool_inode, saved.spool_offset))
                if rotated is not None:
                    core.cursor = rotated
                    saved.spool_inode = rotated.inode
                    saved.spool_offset = rotated.offset
                    _save_or_exit(state_path, saved, log)
        if pending:
            acks.put(core.last_update_id)
        for method, params in sends:
            replies.send(method, params)

        stats = core.last_stats
        if stats.records or stats.torn:
            log.event("spool", records=stats.records, hooks=stats.hooks, skipped=stats.skipped,
                      poison=stats.poison, phases=stats.phases, torn=stats.torn)

        beat = time.monotonic()
        if beat - last_beat >= 60:
            log.event("bridge up", bot=f"@{username}", pid=os.getpid(),
                      uptime=int(beat - started), updates=updates_seen)
            if drops:
                log.event("tg drop", **{reason.value: count for reason, count in drops.items()})
                drops = {}
            last_beat = beat

    log.event("bridge down", uptime=int(time.monotonic() - started))
    log.close()
    return 0


def main(argv: list[str]) -> int:
    if not argv:
        print(USAGE, file=sys.stderr)
        return 2
    command = argv[0]
    if command == "run":
        return run()
    if command == "ensure":
        service.ensure()
        return 0
    if command == "service":
        if len(argv) != 2 or argv[1] not in ("install", "uninstall", "restart"):
            print(USAGE, file=sys.stderr)
            return 2
        handler = {"install": service.install, "uninstall": service.uninstall, "restart": service.restart}
        word = handler[argv[1]]()
        print(f"service={word}")
        return 1 if word.startswith("failed-") else 0
    if command == "selftest":
        import selftest
        return selftest.main(argv[1:])
    print(USAGE, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
