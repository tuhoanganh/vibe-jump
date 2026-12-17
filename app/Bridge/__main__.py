"""vj-bridge.pyz entry point.

The lock is the single-instance boundary across systemd and cron. state.json is
written before any ack or Telegram call leaves the process, so a crash replays
from the last commit and never confirms past it. The pane scan and meta read are
I/O here, not in core: the tick hands MetaSeen and PanesSeen to core's inbox.
"""
from __future__ import annotations

import fcntl
import os
import queue
import signal
import socket
import subprocess
import sys
import threading
import time

if __package__ in (None, ""):
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import avatar
import core as core_module
import service
import store
import subagents
import telegram
import tmux
import topics
import transcript
from model import AgentTicks, Cursor, MetaSeen, PaneId, PanesSeen, TranscriptSeen, Update
from spool import SpoolReader

USAGE = "usage: vj-bridge.pyz run|ensure|service install|uninstall|restart|selftest [golden-dir]"
DEFAULT_TICK_S = 60.0


def _get_me(api: telegram.BotApi) -> tuple[str, int] | None:
    delay = 1
    for attempt in range(6):
        result, payload = api.call("getMe", {}, 10)
        if isinstance(result, telegram.Ok) and isinstance(payload, dict):
            username = payload.get("username")
            bot_id = payload.get("id")
            return (username if isinstance(username, str) else "",
                    bot_id if isinstance(bot_id, int) and not isinstance(bot_id, bool) else 0)
        if attempt < 5:
            time.sleep(delay)
            delay = min(delay * 2, 16)
    return None


def _queue_inputs(pending: list, batch, tails, paths: dict) -> None:
    pending.append(batch)
    if batch.at_eof:
        seen = tails.read(paths)
        if seen:
            pending.append(TranscriptSeen(seen))


def _tick_seconds() -> float:
    raw = os.environ.get("VJ_BRIDGE_TICK_S")
    try:
        value = float(raw) if raw else DEFAULT_TICK_S
    except ValueError:
        value = DEFAULT_TICK_S
    return min(max(value, 0.2), 3600.0)


def _budget() -> int | None:
    """A test bridge may widen the 20-per-minute window, exactly as the Local Machine test instance does."""
    raw = os.environ.get("VJ_BRIDGE_TG_BUDGET")
    try:
        value = int(raw) if raw else 0
    except ValueError:
        return None
    return value if value > 0 else None


def _primary_ipv4() -> str:
    try:
        address = socket.gethostbyname(socket.gethostname())
    except OSError:
        return ""
    return "" if address.startswith("127.") else address


def _display_host(label: str) -> str:
    """The host a topic title shows. The configured address wins; an old config without one falls
    back to this machine's primary IPv4, then its hostname."""
    return topics.host_label(label) or _primary_ipv4() or socket.gethostname() or "remote"


def _scan_panes() -> tuple[bool, tuple]:
    """`tmux list-panes -a`. A missing server is an ok empty scan; any other failure is not ok,
    so a broken tmux never closes a topic."""
    try:
        done = subprocess.run(
            ["tmux", "list-panes", "-a", "-F", "#{pane_id}"],
            capture_output=True, text=True, timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return False, ()
    output = (done.stdout or "") + (done.stderr or "")
    if done.returncode != 0:
        if "no server running" in output:
            return True, ()
        return False, ()
    panes = (PaneId.parse(line.strip()) for line in (done.stdout or "").splitlines())
    return True, tuple(pane for pane in panes if pane is not None)


def _save_or_exit(state_path, saved, log: store.SafeLog) -> None:
    try:
        store.save_state(state_path, saved)
    except OSError:
        log.event("state write fail")
        log.close()
        os._exit(1)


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
    api = telegram.BotApi(cfg, token, log)
    me = _get_me(api)
    if me is None:
        log.event("tg health fail")
        log.close()
        return 1
    username, bot_id = me
    cfg.bot_username = username
    log.event("bridge up", bot=f"@{username}", pid=os.getpid())

    state_path = bridge / "state.json"
    loaded = store.load_state_or_set_aside(state_path)
    saved = loaded.saved
    store.bind_bot(saved, bot_id, log)
    if loaded.unreadable:
        log.event("state unreadable")
    if loaded.unreadable and not loaded.bad_copy:
        log.event("state set aside failed")
    if loaded.usernames:
        saved.pins = cfg.allow.kept(saved.pins)
    else:
        log.event("usernames off reason=state-unreadable")
        saved.pins = {}
    # One avatar attempt per connect. Its record lives in state.json, so a reconnect with the same bot
    # and file makes no call, and a refusal is retried only on the next connect.
    if avatar.ensure(api, saved, log):
        _save_or_exit(state_path, saved, log)
    reader = SpoolReader(bridge, log)
    if not saved.spool_inode:
        start = reader.initial()
        saved.spool_inode = start.inode
        saved.spool_offset = start.offset
    core = core_module.Core.start(saved, store.read_meta(bridge), log, host=_display_host(cfg.host_label))
    if core.dropped:
        log.event("state sessions dropped", count=core.dropped)

    inbox: "queue.Queue" = queue.Queue()
    ops: "queue.Queue" = queue.Queue()
    acks: "queue.Queue" = queue.Queue()
    threading.excepthook = lambda args: os._exit(1)
    poller = telegram.Poller(api, cfg, saved.last_update_id, acks, inbox, log, pins=saved.pins,
                             usernames=loaded.usernames)
    threading.Thread(target=poller.run, name="poller", daemon=True).start()
    sender = telegram.Sender(api, cfg, ops, inbox, log, budget=_budget())
    threading.Thread(target=sender.run, name="sender", daemon=True).start()
    jobs: "queue.Queue" = queue.Queue()
    hands = tmux.Hands(jobs, inbox, log=log)
    threading.Thread(target=hands.run, name="hands", daemon=True).start()

    stopping = threading.Event()
    signal.signal(signal.SIGTERM, lambda signum, frame: stopping.set())
    signal.signal(signal.SIGINT, lambda signum, frame: stopping.set())

    tails = transcript.Tails()
    tails.watch(core.transcripts())
    tick = _tick_seconds()
    next_tick = 0.0
    started = time.monotonic()
    last_beat = started
    updates_seen = 0

    while not stopping.is_set():
        now = time.time()
        if now >= next_tick:
            metas = store.read_meta(bridge)
            ok, panes = _scan_panes()
            inbox.put(MetaSeen(metas))
            inbox.put(PanesSeen(ok, panes))
            # The refresh rides the same tick: read each running subagent's transcript here, keeping
            # file I/O out of core, and hand the numbers in.
            ticks = []
            for session_id, agent_id, path in core.running_agents():
                live = subagents.running_stats(path, now)
                ticks.append((session_id, agent_id, live.tokens, live.elapsed_ms))
            if ticks:
                inbox.put(AgentTicks(tuple(ticks)))
            next_tick = now + tick

        timeout = min(core_module.SPOOL_TICK_S, max(0.0, next_tick - now))
        try:
            first = inbox.get(timeout=timeout)
        except queue.Empty:
            first = None
        pending = []
        if first is not None:
            pending.append(first)
            while True:
                try:
                    pending.append(inbox.get_nowait())
                except queue.Empty:
                    break
        updates_seen += sum(1 for msg in pending if isinstance(msg, Update))
        batch = reader.read(core.cursor)
        # Read after the spool, so a Stop in this batch finds every tool call before it, and only once the spool
        # is caught up, so a replay's older replies are not overtaken by newer text. Queue it after the batch,
        # since the batch's events happened before the lines read after it.
        _queue_inputs(pending, batch, tails, core.transcripts())

        effects = core.handle(pending, time.time())
        tails.watch(core.transcripts())
        if effects.commit:
            saved = core.snapshot()
            _save_or_exit(state_path, saved, log)
            if batch.at_eof:
                rotated = reader.rotate_if_due(Cursor(saved.spool_inode, saved.spool_offset))
                if rotated is not None:
                    core.cursor = rotated
                    saved.spool_inode = rotated.inode
                    saved.spool_offset = rotated.offset
                    _save_or_exit(state_path, saved, log)
        if effects.acked is not None:
            acks.put(effects.acked)
        for op in effects.ops:
            ops.put(op)
        for job in effects.jobs:
            jobs.put(job)

        stats = core.last_stats
        if stats.records or stats.torn:
            log.event("spool", records=stats.records, hooks=stats.hooks, skipped=stats.skipped,
                      poison=stats.poison, phases=stats.phases, torn=stats.torn)

        beat = time.monotonic()
        if beat - last_beat >= 60:
            log.event("bridge up", bot=f"@{username}", pid=os.getpid(),
                      uptime=int(beat - started), updates=updates_seen, replays=core.take_replays())
            drops = core.take_drops()
            if drops:
                log.event("tg drop", **{reason.value: count for reason, count in drops.items()})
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
