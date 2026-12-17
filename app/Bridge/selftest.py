"""Prints PASS/FAIL lines; exits 1 on any FAIL. argv[0], when given, is the golden dir.

The golden files are written by the Swift self-test (BridgeGoldenSelfTest.swift) from
app/Tests/hook-samples and synthesized payloads, and replayed here. The Swift side is the source of truth; the
Python side never writes them.

    bridge-golden/reducer/<case>.json
      {"case": "...", "steps": [{"sample": "local-012-UserPromptSubmit.json",
        "body": {...}, "expect": {"phase": "...", "status": "...", "finishes": false,
        "running": 0, "tasks": null}}]}

    bridge-golden/conversation/<sample>.json
      {"sample": "remote-010-Stop.json", "posts": [{"parts": [...], "silent": false, "html": true}]}

    bridge-golden/conversation/turn-<case>.json
      {"case": "...", "steps": [{"body": {...}, "posts": [...]}]}

    bridge-golden/subagents/<case>.json
      {"case": "...", "steps": [{"kind": "call|start|stop|turn", ...}], "texts": [null, "..."]}

    bridge-golden/prompts/gate.json
      {"case": "gate", "retry_s": 10, "lag_retry_s": 1, "move_wait_s": 15, "replies": {"<key>": {"text": "...", "silent": true}},
       "texts": [{"text": "...", "verdict": "...", "lines": [...]}], "decisions": [{"phase": "...", ...}],
       "queues": [{"name": "...", "steps": [{"do": "state|prompt|settle|tick", "expect": [...], "refs": [...]}]}]}

The input-box screens under fixtures/claude-2.1.345/box are real captures; each must classify as its manifest says.
"""
from __future__ import annotations

import fcntl
import html
import json
import os
import queue
import re
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

import asks
import commands
import avatar
import conversation
import fcntl
import core as core_module
import model
import prompts
import reducer
import service
import spool
import store
import subagents
import telegram
import tghtml
import tmux
import topics
import transcript
from model import Allowlist, Command, CommandName, Config, Drop, DropReason, Pin, Pinned, Press, Text, Update

TOKEN = "123456789:" + "a" * 32
CHAT = -1001234567890
ALLOW = Allowlist(frozenset({263847120, 263847121}), frozenset())
ICON = 7322096


def _mode(path: Path) -> int:
    return os.stat(path).st_mode & 0o777


def _eq(got, want) -> None:
    if got != want:
        raise AssertionError(f"{got!r} != {want!r}")


def _raises(exc, fn, word: str | None = None) -> None:
    try:
        fn()
    except exc as err:
        if word is not None and str(err) != word:
            raise AssertionError(f"reason {str(err)!r} != {word!r}") from None
        return
    raise AssertionError(f"did not raise {exc.__name__}")


def _env_text(allow: str = "263847120,263847121", api_base: str = "https://api.telegram.org") -> str:
    return "\n".join([
        "# bridge env",
        f"VJ_BRIDGE_TOKEN={TOKEN}",
        f"VJ_BRIDGE_CHAT_ID={CHAT}",
        f"VJ_BRIDGE_ALLOW={allow}",
        "VJ_BRIDGE_HOST_LABEL=juniper@10.98.99.100",
        f"VJ_BRIDGE_ICON_COLOR={ICON}",
        f"VJ_BRIDGE_API_BASE={api_base}",
    ]) + "\n"


def _cfg() -> Config:
    return Config(
        api_base="https://api.telegram.org",
        chat_id=CHAT,
        allow=ALLOW,
        host_label="juniper@10.98.99.100",
        icon_color=ICON,
        bot_username="ourbot",
    )


def _message(**overrides) -> dict:
    base = {"message_id": 10, "chat": {"id": CHAT}, "from": {"id": 263847120}, "text": "hello"}
    base.update(overrides)
    return {"update_id": 1, "message": base}


def _check_write(tmp: Path) -> None:
    path = tmp / "sub" / "state.json"
    store.write_private(path, "one")
    store.write_private(path, "two")
    _eq(path.read_text(), "two")
    _eq(_mode(path), 0o600)
    names = sorted(p.name for p in path.parent.iterdir())
    _eq(names, ["state.json"])


def _check_env(tmp: Path) -> None:
    path = tmp / "bridge.env"
    store.write_file(path, _env_text(), 0o600)
    cfg, token = store.load_env(path)
    _eq(token, TOKEN)
    _eq(cfg.chat_id, CHAT)
    _eq(cfg.allow, ALLOW)
    _eq(cfg.host_label, "juniper@10.98.99.100")
    _eq(cfg.icon_color, ICON)
    _eq(cfg.api_base, "https://api.telegram.org")
    os.chmod(path, 0o644)
    _raises(store.ConfigError, lambda: store.load_env(path), "unsafe-permissions")
    store.write_file(path, f"VJ_BRIDGE_CHAT_ID={CHAT}\nVJ_BRIDGE_ALLOW=1\n", 0o600)
    _raises(store.ConfigError, lambda: store.load_env(path), "no-token")
    store.write_file(path, _env_text(allow=" 1  -2 "), 0o600)
    _raises(store.ConfigError, lambda: store.load_env(path), "bad-allow")


def _check_api_base(tmp: Path) -> None:
    path = tmp / "bridge.env"
    store.write_file(path, _env_text(api_base="ftp://x"), 0o600)
    _raises(store.ConfigError, lambda: store.load_env(path), "bad-api")
    store.write_file(path, _env_text(api_base="http://127.0.0.1:8080"), 0o600)
    cfg, _ = store.load_env(path)
    _eq(cfg.api_base, "http://127.0.0.1:8080")


def _check_env_icon(tmp: Path) -> None:
    path = tmp / "bridge.env"
    store.write_file(path, _env_text().replace(f"VJ_BRIDGE_ICON_COLOR={ICON}\n", ""), 0o600)
    cfg, _ = store.load_env(path)
    _eq(cfg.icon_color, store.DEFAULT_ICON_COLOR)
    store.write_file(path, _env_text().replace(f"VJ_BRIDGE_ICON_COLOR={ICON}", "VJ_BRIDGE_ICON_COLOR=nope"), 0o600)
    _raises(store.ConfigError, lambda: store.load_env(path), "bad-icon")


def _check_state(tmp: Path) -> None:
    path = tmp / "state.json"
    _eq(store.load_state(path), store.Saved())
    sessions = {"s1": {"phase": {"kind": "done", "message": None}}}
    store.save_state(path, store.Saved(last_update_id=7, spool_inode=3, spool_offset=9, sessions=sessions))
    _eq(_mode(path), 0o600)
    saved = store.load_state(path)
    _eq((saved.last_update_id, saved.spool_inode, saved.spool_offset), (7, 3, 9))
    _eq(saved.sessions, sessions)
    path.write_text('{"version":1,"last_update_id":2,"spool":{"inode":1,"offset":0}}')
    _eq(store.load_state(path).sessions, {})
    path.write_text("{not json")
    _raises(store.StateError, lambda: store.load_state(path))
    path.write_text('{"version":2}')
    _raises(store.StateError, lambda: store.load_state(path))


def _check_state_bad(tmp: Path) -> None:
    bridge = tmp / "bad-state"
    bridge.mkdir()
    path = bridge / "state.json"
    bad = bridge / "state.bad.json"
    path.write_text("{not json")
    first = store.load_state_or_set_aside(path)
    _eq((first.usernames, first.unreadable, first.saved), (False, True, store.Saved()))
    _eq((path.exists(), bad.read_text()), (False, "{not json"))
    cfg = _username_cfg(frozenset({42}))
    pins = first.saved.pins
    _eq(telegram.admit(cfg.allow, {"id": 42, "username": "tuhoang0"}, pins, usernames=False),
        telegram.Allowed(None))
    _eq(telegram.parse_update(_message(**{"from": {"id": 555, "username": "tuhoang0"}}), cfg, pins,
                              usernames=False), (Drop(DropReason.USERNAMES_OFF), None))
    _eq(telegram.parse_update(_message(**{"from": {"id": 42}}), cfg, pins, usernames=False),
        (Text(None, 10, None, "hello"), None))
    batch, after = telegram.parse_batch(
        [{"update_id": 801, "message": {"message_id": 801, "chat": {"id": CHAT},
                                        "from": {"id": 555, "username": "tuhoang0"}, "text": "PIN-SENTINEL"}}],
        cfg, pins, usernames=False)
    _eq((batch[0].item, batch[0].pin, after), (Drop(DropReason.USERNAMES_OFF), None, {}))
    again = store.load_state_or_set_aside(path)
    _eq((again.usernames, again.unreadable), (False, False))
    bad.unlink()
    _eq(store.load_state_or_set_aside(path).usernames, True)


def _check_state_bad_replace_fails(tmp: Path) -> None:
    bridge = tmp / "bad-state-replace"
    bridge.mkdir()
    path = bridge / "state.json"
    bad = bridge / "state.bad.json"
    path.write_text("{not json")
    real = os.replace

    def deny_bad(src, dst, *args, **kwargs):
        if Path(dst) == bad:
            raise OSError("replace denied")
        return real(src, dst, *args, **kwargs)

    os.replace = deny_bad
    try:
        first = store.load_state_or_set_aside(path)
        store.save_state(path, first.saved)
    finally:
        os.replace = real
    again = store.load_state_or_set_aside(path)
    _eq((again.usernames, again.unreadable), (False, False))
    _eq(bad.read_text(), "{not json")


def _check_state_bad_copy_fails(tmp: Path) -> None:
    bridge = tmp / "bad-state-copy"
    bridge.mkdir()
    path = bridge / "state.json"
    bad = bridge / "state.bad.json"
    original = "{not json"
    path.write_text(original)
    real_replace = os.replace
    real_write = Path.write_bytes

    def deny_bad(src, dst, *args, **kwargs):
        if Path(dst) == bad:
            raise OSError("replace denied")
        return real_replace(src, dst, *args, **kwargs)

    def deny_copy(self, data):
        if self == bad and data == original.encode():
            raise OSError("copy denied")
        return real_write(self, data)

    os.replace = deny_bad
    Path.write_bytes = deny_copy
    try:
        first = store.load_state_or_set_aside(path)
        store.save_state(path, first.saved)
    finally:
        os.replace = real_replace
        Path.write_bytes = real_write
    again = store.load_state_or_set_aside(path)
    _eq((again.usernames, again.unreadable), (False, False))
    if not bad.read_bytes():
        raise AssertionError("marker is empty")


def _check_bot_watermark(tmp: Path) -> None:
    log = _CaptureLog()
    saved = store.Saved(last_update_id=928235529, bot_id=111)
    _eq(store.bind_bot(saved, 222, log), True)
    _eq((saved.last_update_id, saved.bot_id), (0, 222))
    _eq([name for name, _ in log.events], ["state bot changed"])
    core = core_module.Core.start(saved)
    effects = core.handle([Update(1001, Drop(DropReason.CHAT)),
                           Update(1005, Drop(DropReason.CHAT))], 1000.0)
    _eq((core.last_update_id, effects.acked, core.snapshot().bot_id), (1005, 1005, 222))
    effects = core.handle([Update(1005, Drop(DropReason.CHAT))], 1000.0)
    _eq((effects.commit, effects.acked, core.take_replays()), (False, 1005, 1))
    same = store.Saved(last_update_id=7, bot_id=222)
    _eq(store.bind_bot(same, 222, log), False)
    _eq(same.last_update_id, 7)
    path = tmp / "bot-state.json"
    store.save_state(path, saved)
    loaded = store.load_state(path)
    _eq((loaded.bot_id, loaded.last_update_id), (222, 0))


def _check_log(tmp: Path) -> None:
    path = tmp / "bridge.log"
    log = store.SafeLog(path, TOKEN)
    log.event("bridge up", bot="@ourbot", pid=42, ok=True)
    log.event("tg drop", **{"other-bot": 2, "none": None})
    log.close()
    _eq(_mode(path), 0o600)
    text = path.read_text()
    if "bridge up bot=@ourbot pid=42 ok=true" not in text:
        raise AssertionError("normal event missing")
    if "tg drop other-bot=2 none=-" not in text:
        raise AssertionError("enum or none field missing")
    if TOKEN in text:
        raise AssertionError("token written")
    log = store.SafeLog(path, TOKEN)
    for bad in ("some free text", TOKEN):
        try:
            log.event("bad", field=bad)
        except TypeError:
            pass
        else:
            raise AssertionError(f"accepted {bad!r}")
    log.close()
    _eq(path.read_text().count("field="), 0)


def _check_unit() -> None:
    for needle in ("KillMode=process", "UMask=0077", "Restart=always", "Environment=PATH=%h/.local/bin"):
        if needle not in service.UNIT:
            raise AssertionError(f"UNIT missing {needle}")
    for banned in ("PrivateTmp", "ProtectHome"):
        if banned in service.UNIT:
            raise AssertionError(f"UNIT has {banned}")
    _eq(len(service.CRON_LINES), 2)
    if not all(service.CRON_MARK in line for line in service.CRON_LINES):
        raise AssertionError("cron line unmarked")
    if not any(line.startswith("@reboot ") for line in service.CRON_LINES):
        raise AssertionError("no @reboot line")
    if not any("*/5 * * * *" in line for line in service.CRON_LINES):
        raise AssertionError("no */5 line")


def _item(raw: dict, cfg: Config) -> object:
    item, pin = telegram.parse_update(raw, cfg, {})
    _eq(pin, None)
    return item


def _check_parse() -> None:
    cfg = _cfg()
    _eq(_item(_message(chat={"id": -100999}), cfg), Drop(DropReason.CHAT))
    _eq(_item(_message(**{"from": {"id": 999}}), cfg), Drop(DropReason.SENDER))
    _eq(_item(_message(text=""), cfg), Drop(DropReason.SERVICE))
    _eq(_item(_message(text=None), cfg), Drop(DropReason.SERVICE))
    _eq(_item({"update_id": 1, "edited_message": {}}, cfg), Drop(DropReason.KIND))
    _eq(_item(_message(text="/status@otherbot"), cfg), Drop(DropReason.OTHER_BOT))
    _eq(_item(_message(), cfg), Text(None, 10, None, "hello"))
    _eq(_item(_message(text="/status", message_thread_id=7), cfg),
        Command(7, 10, CommandName.STATUS, "", None))
    _eq(_item(_message(text="/status", message_thread_id=7, date=1700000000), cfg),
        Command(7, 10, CommandName.STATUS, "", 1700000000))
    _eq(_item(_message(text="/key\tup", date=1700000000), cfg),
        Command(None, 10, CommandName.KEY, "up", 1700000000))
    _eq(_item(_message(text="/rename two\nlines", date=1700000000), cfg),
        Command(None, 10, CommandName.RENAME, "two\nlines", 1700000000))
    _eq(_item(_message(text="/now\ttwo\nlines", date=1700000000), cfg),
        Command(None, 10, CommandName.NOW, "two\nlines", 1700000000))
    _eq(_item(_message(text="/status", date=True), cfg), Command(None, 10, CommandName.STATUS, "", None))
    _eq(_item(_message(text="/word now"), cfg), Text(None, 10, None, "/word now"))
    ok_cb = {"update_id": 1, "callback_query": {
        "id": "cb1", "from": {"id": 263847120},
        "message": {"message_id": 5, "chat": {"id": CHAT}}, "data": "perm:tok:2"}}
    _eq(_item(ok_cb, cfg), Press("cb1", 5, "perm", "tok", 2))
    bad_cb = {"update_id": 1, "callback_query": {
        "id": "cb1", "from": {"id": 263847120},
        "message": {"message_id": 5, "chat": {"id": CHAT}}, "data": "nope"}}
    _eq(_item(bad_cb, cfg), Drop(DropReason.KIND))


OWNER = {"id": 263847120, "username": "TuHoang0"}
OWNER_PIN = Pin("tuhoang0", 263847120)


def _username_cfg(ids: frozenset = frozenset()) -> Config:
    cfg = _cfg()
    cfg.allow = Allowlist(ids, frozenset({"tuhoang0"}))
    return cfg


def _check_env_allow(tmp: Path) -> None:
    path = tmp / "bridge.env"
    store.write_file(path, _env_text(allow="263847120, @TuHoang0 tuhoang0,teammate_x"), 0o600)
    cfg, _ = store.load_env(path)
    _eq(cfg.allow, Allowlist(frozenset({263847120}), frozenset({"tuhoang0", "teammate_x"})))
    store.write_file(path, _env_text(allow="@tuhoang0"), 0o600)
    _eq(store.load_env(path)[0].allow, Allowlist(frozenset(), frozenset({"tuhoang0"})))
    for bad in ("", " , ", "@abcd", "@tu-hoang", "-5", "0", "@" + "a" * 33, "263847120,@tuhoang0;x"):
        store.write_file(path, _env_text(allow=bad), 0o600)
        _raises(store.ConfigError, lambda: store.load_env(path), "bad-allow")


def _check_pin_parse() -> None:
    cfg = _username_cfg()
    pinned = {"tuhoang0": 263847120}
    _eq(telegram.parse_update(_message(**{"from": OWNER}, message_thread_id=7), cfg, {}),
        (Pinned(7, 10), OWNER_PIN))
    _eq(telegram.parse_update(_message(**{"from": OWNER}, text="/status"), cfg, {}), (Pinned(None, 10), OWNER_PIN))
    _eq(telegram.parse_update(_message(**{"from": OWNER}, text=""), cfg, {}), (Drop(DropReason.SERVICE), OWNER_PIN))
    _eq(telegram.parse_update(_message(**{"from": OWNER}), cfg, pinned), (Text(None, 10, None, "hello"), None))
    impostor = {"id": 777, "username": "TUHOANG0"}
    _eq(telegram.parse_update(_message(**{"from": impostor}), cfg, pinned), (Drop(DropReason.PIN_MISMATCH), None))
    renamed = {"id": 263847120, "username": "someone_new"}
    _eq(telegram.parse_update(_message(**{"from": renamed}), cfg, pinned), (Text(None, 10, None, "hello"), None))
    _eq(telegram.parse_update(_message(**{"from": {"id": 263847120}}), cfg, pinned)[0], Text(None, 10, None, "hello"))
    stranger = {"id": 42, "username": "stranger1"}
    _eq(telegram.parse_update(_message(**{"from": stranger}), cfg, pinned), (Drop(DropReason.SENDER), None))
    _eq(telegram.parse_update(_message(**{"from": OWNER}), _username_cfg(frozenset({263847120})), {}),
        (Text(None, 10, None, "hello"), OWNER_PIN))
    mixed_case = _cfg()
    mixed_case.allow = Allowlist(frozenset(), frozenset({"TuHoang0"}))
    _eq(telegram.parse_update(_message(**{"from": OWNER}), mixed_case, {}), (Pinned(None, 10), OWNER_PIN))
    press = {"update_id": 1, "callback_query": {
        "id": "cb1", "from": OWNER, "message": {"message_id": 5, "chat": {"id": CHAT}}, "data": "perm:tok:2"}}
    _eq(telegram.parse_update(press, cfg, {}), (Drop(DropReason.SENDER), None))
    _eq(telegram.parse_update(press, cfg, pinned), (Press("cb1", 5, "perm", "tok", 2), None))


def _check_pin_batch() -> None:
    def entry(update_id: int, sender: dict, text: str) -> dict:
        return {"update_id": update_id, "message": {"message_id": update_id, "chat": {"id": CHAT},
                                                    "from": sender, "text": text}}
    before: dict[str, int] = {}
    batch, after = telegram.parse_batch([entry(71, OWNER, "PIN-SENTINEL"),
                                         entry(72, {"id": 777, "username": "tuhoang0"}, "IMPOSTOR-SENTINEL"),
                                         entry(73, OWNER, "/status")], _username_cfg(), before)
    _eq(batch, [Update(71, Pinned(None, 71), OWNER_PIN),
                Update(72, Drop(DropReason.PIN_MISMATCH)),
                Update(73, Command(None, 73, CommandName.STATUS, "", None))])
    _eq((before, after), ({}, {"tuhoang0": 263847120}))


def _check_core_pin(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log)
    effects = core.handle([Update(71, Pinned(None, 71), OWNER_PIN), Update(72, Drop(DropReason.PIN_MISMATCH))], 1000.0)
    _eq((effects.commit, effects.acked), (True, 72))
    notes = [op for op in effects.ops if isinstance(op, model.SendNote)]
    _eq([(note.thread, note.html, note.silent) for note in notes], [(None, "Pinned, send it again", False)])
    _eq(core.drops[DropReason.PIN_MISMATCH], 1)
    _eq([fields for name, fields in log.events if name == "tg pin"], [{"user": "@tuhoang0", "id": 263847120}])
    path = tmp / "pins-state.json"
    store.save_state(path, core.snapshot())
    saved = store.load_state(path)
    _eq((saved.pins, saved.last_update_id), ({"tuhoang0": 263847120}, 72))
    _eq(core_module.Core.start(saved).pins, {"tuhoang0": 263847120})
    if "SENTINEL" in path.read_text():
        raise AssertionError("message text reached state.json")
    path.write_text('{"version":1,"pins":{"tuhoang0":"263847120"}}')
    _raises(store.StateError, lambda: store.load_state(path))

    core = core_module.Core.start(store.Saved())
    _open_session(core)
    effects = core.handle([Update(80, Pinned(42, 80), OWNER_PIN)], 1000.0)
    note = next(op for op in effects.ops if isinstance(op, model.SendNote))
    _eq((note.thread, note.html), (42, "Pinned, send it again"))


def _check_pin_kept() -> None:
    pins = {"tuhoang0": 263847120, "gone_name": 5}
    _eq(Allowlist(frozenset(), frozenset({"tuhoang0"})).kept(pins), {"tuhoang0": 263847120})
    _eq(Allowlist(frozenset({263847120}), frozenset()).kept(pins), {})


def _record(kind: str, pane: str | None, body: dict) -> bytes:
    return (b'{"kind":' + json.dumps(kind).encode() + b',"pane":' + json.dumps(pane).encode()
            + b',"body":' + json.dumps(body, separators=(",", ":")).encode() + b"}")


def _appended(*records: bytes) -> bytes:
    return b"".join(b"\n" + record + b"\n" for record in records)


def _spool_dir(tmp: Path, name: str) -> tuple[Path, Path]:
    directory = tmp / name
    directory.mkdir()
    return directory, directory / spool.SPOOL_NAME


def _check_spool_framing(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "framing")
    first = _record("hook", "%1", {"hook_event_name": "Stop"})
    second = _record("notify", None, {"sessionId": "x"})
    raw = _appended(first, second)
    path.write_bytes(raw)
    reader = spool.SpoolReader(directory)
    cursor = reader.initial()
    _eq(cursor.offset, 0)
    batch = reader.read(cursor)
    _eq(len(batch.records), 2)
    _eq(batch.records[0].seq, raw.index(first))
    _eq(batch.records[1].seq, raw.index(second))
    _eq(batch.records[0].kind, model.RecordKind.HOOK)
    _eq(batch.records[0].pane, model.PaneId.parse("%1"))
    _eq(batch.records[0].body, {"hook_event_name": "Stop"})
    _eq(batch.records[1].pane, None)
    _eq(batch.torn, 0)
    _eq(batch.at_eof, True)
    _eq(batch.cursor.offset, len(raw))
    _eq(reader.size(), len(raw))
    again = reader.read(batch.cursor)
    _eq(again.records, ())
    _eq(again.at_eof, True)


def _check_spool_torn(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "torn")
    good_first = _record("hook", "%2", {"a": 1})
    bad = b'{"kind":"nope","pane":null,"body":{}}'
    good_last = _record("hook", "%3", {"b": 2})
    raw = _appended(good_first, bad, good_last)
    path.write_bytes(raw)
    reader = spool.SpoolReader(directory)
    batch = reader.read(reader.initial())
    _eq(len(batch.records), 2)
    _eq(batch.torn, 1)
    _eq(batch.cursor.offset, len(raw))
    _eq(batch.at_eof, True)


def _check_spool_partial(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "partial")
    first = _record("hook", "%4", {"a": 1})
    second = _record("hook", "%5", {"c": 3})
    complete = _appended(first)
    path.write_bytes(complete + second[:10])
    reader = spool.SpoolReader(directory)
    batch = reader.read(reader.initial())
    _eq(len(batch.records), 1)
    _eq(batch.cursor.offset, len(complete))
    _eq(batch.at_eof, False)
    path.write_bytes(complete + second + b"\n")
    later = reader.read(batch.cursor)
    _eq(len(later.records), 1)
    _eq(later.records[0].body, {"c": 3})
    _eq(later.records[0].seq, len(complete))
    _eq(later.at_eof, True)


def _check_spool_long_line(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "long-line")
    saved_chunk = spool.READ_CHUNK
    spool.READ_CHUNK = 64
    try:
        first = _record("hook", "%9", {"pad": "x" * 150})
        second = _record("hook", "%10", {"tail": True})
        if not (spool.READ_CHUNK < len(first) < spool.MAX_RECORD):
            raise AssertionError("fixture is not between READ_CHUNK and MAX_RECORD")
        raw = first + b"\n" + second + b"\n"
        path.write_bytes(raw)
        reader = spool.SpoolReader(directory)
        batch = reader.read(reader.initial())
        _eq(len(batch.records), 2)
        _eq(batch.torn, 0)
        _eq(batch.records[0].seq, raw.index(first))
        _eq(batch.records[1].seq, raw.index(second))
        _eq(batch.records[1].body, {"tail": True})
        _eq(batch.cursor.offset, len(raw))
        _eq(batch.at_eof, True)
    finally:
        spool.READ_CHUNK = saved_chunk


def _check_spool_oversized(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "oversized")
    saved_record = spool.MAX_RECORD
    saved_chunk = spool.READ_CHUNK
    spool.MAX_RECORD = 128
    spool.READ_CHUNK = 64
    try:
        oversized = _record("hook", "%11", {"pad": "y" * 300})
        good = _record("hook", "%12", {"after": True})
        if len(oversized) <= spool.MAX_RECORD:
            raise AssertionError("fixture is not oversized")
        raw = oversized + b"\n" + good + b"\n"
        path.write_bytes(raw)
        reader = spool.SpoolReader(directory)
        batch = reader.read(reader.initial())
        _eq(batch.records, ())
        _eq(batch.torn, 1)
        _eq(batch.cursor.offset, len(oversized) + 1)
        _eq(batch.at_eof, False)
        later = reader.read(batch.cursor)
        _eq(len(later.records), 1)
        _eq(later.records[0].body, {"after": True})
        _eq(later.records[0].seq, len(oversized) + 1)
        _eq(later.torn, 0)
        _eq(later.cursor.offset, len(raw))
        _eq(later.at_eof, True)
    finally:
        spool.MAX_RECORD = saved_record
        spool.READ_CHUNK = saved_chunk


def _check_spool_reject(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "reject")
    bad_kind = b'{"kind":"wat","pane":null,"body":{}}'
    bad_pane = b'{"kind":"hook","pane":"abc","body":{}}'
    path.write_bytes(_appended(bad_kind, bad_pane))
    reader = spool.SpoolReader(directory)
    batch = reader.read(reader.initial())
    _eq(batch.records, ())
    _eq(batch.torn, 2)


def _check_spool_inode(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "inode")
    first = _record("hook", "%6", {"first": True})
    path.write_bytes(_appended(first))
    reader = spool.SpoolReader(directory)
    batch = reader.read(reader.initial())
    _eq(len(batch.records), 1)
    second = _record("hook", "%7", {"second": True})
    replacement = directory / "spool.next"
    replacement.write_bytes(_appended(second))
    os.replace(replacement, path)
    later = reader.read(batch.cursor)
    _eq(len(later.records), 1)
    _eq(later.records[0].body, {"second": True})
    _eq(later.cursor.offset, len(_appended(second)))


def _check_spool_rotation(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "rotation")
    saved = spool.ROTATE_AT
    spool.ROTATE_AT = 32
    try:
        raw = _appended(_record("hook", "%8", {"pad": "x" * 64}))
        path.write_bytes(raw)
        reader = spool.SpoolReader(directory)
        batch = reader.read(reader.initial())
        _eq(batch.at_eof, True)
        rotated = reader.rotate_if_due(batch.cursor)
        if rotated is None:
            raise AssertionError("no rotation")
        _eq(rotated.offset, 0)
        if rotated.inode == batch.cursor.inode:
            raise AssertionError("inode unchanged")
        _eq(os.stat(path).st_size, 0)
        _eq(_mode(path), 0o600)
        _eq((directory / spool.ROTATED_NAME).read_bytes(), raw)
        _eq(reader.rotate_if_due(rotated), None)
    finally:
        spool.ROTATE_AT = saved


def _check_decode() -> None:
    _eq(reducer.decode(b"{}"), None)
    _eq(reducer.decode(b"not json"), None)
    _eq(reducer.decode(b'{"hook_event_name":"Nope","session_id":"s","cwd":"/","transcript_path":"t"}'), None)
    _eq(reducer.decode({"hook_event_name": "Stop"}), None)
    _eq(reducer.decode({"hook_event_name": "UserPromptSubmit", "session_id": "s", "cwd": "/",
                        "transcript_path": "t"}), None)
    payload = {"hook_event_name": "Stop", "session_id": "s", "cwd": "/", "transcript_path": "t",
               "last_assistant_message": "hi"}
    fixture = {"method": "POST", "path": "/hook", "headers": {}, "body": payload}
    _eq(reducer.decode(payload), reducer.decode(fixture))
    event = reducer.decode(payload)
    _eq(event.kind, model.EventKind.STOP)
    _eq(event.message, "hi")


def _check_redact() -> None:
    tool = model.ToolCall("Bash", "u1", {"command": "secret"})
    done = model.Live(model.Done("secret reply"), model.TurnOrigin.USER, False, model.Work(), "/c", "/t")
    redacted = reducer.redact(done)
    _eq(redacted.phase, model.Done(None))
    _eq(done.phase, model.Done("secret reply"))
    permission = model.Live(model.NeedsPermission(tool), model.TurnOrigin.USER, False, model.Work(), "/c", "/t")
    _eq(reducer.redact(permission).phase.tool.input is model.REDACTED, True)
    nested = model.Live(model.Compacting(model.NeedsPermission(tool)), model.TurnOrigin.USER, False,
                        model.Work(), "/c", "/t")
    _eq(reducer.redact(nested).phase, model.Compacting(model.NeedsPermission(
        model.ToolCall("Bash", "u1", model.REDACTED))))
    failed = model.Live(model.Failed("rate_limit"), model.TurnOrigin.USER, False, model.Work(), "/c", "/t")
    _eq(reducer.redact(failed).phase, model.Failed("rate_limit"))


def _check_status_override() -> None:
    running = model.Work(subagents=(model.SubagentRun("a", None, "agent", False, False),))
    done = model.Live(model.Done("hi"), model.TurnOrigin.USER, False, running, "/c", "/t")
    _eq(reducer.status_label(done), "working")
    idle = model.Live(model.Done("hi"), model.TurnOrigin.USER, False, model.Work(), "/c", "/t")
    _eq(reducer.status_label(idle), "done")
    jobs = model.Work(background_jobs=frozenset({"bt1"}))
    _eq(reducer.status_label(model.Live(model.Done(None), model.TurnOrigin.USER, False, jobs, "/c", "/t")),
        "working")
    _eq(reducer.status_label(model.Live(model.Failed("rate_limit"), model.TurnOrigin.SYSTEM, False,
                                        model.Work(), "/c", "/t")), "rate-limited")
    _eq(reducer.status_label(model.Live(model.Failed("tool_error"), model.TurnOrigin.SYSTEM, False,
                                        model.Work(), "/c", "/t")), "error · tool error")


def _check_state_codec() -> None:
    tool = model.ToolCall("Bash", "u1", {"command": "secret"})
    live = model.Live(
        model.Compacting(model.AnsweringQuestion(tool, (model.Question("q", "h", ("a", "b"), True),))),
        model.TurnOrigin.HAND_BACK, True,
        model.Work((model.SubagentRun("a", None, "agent", True, False),),
                   (("t1", model.TaskState.IN_PROGRESS),), frozenset({"bt1"})),
        "/cwd", "/transcript",
    )
    redacted = reducer.redact(live)
    _eq(reducer.from_state(reducer.to_state(redacted)), redacted)
    _eq(reducer.from_state({"phase": {"kind": "nope"}}), None)
    _eq(reducer.from_state(None), None)
    _eq(reducer.from_state({"phase": {"kind": "thinking"}}), None)


SID = "41503308-aaaa-bbbb"


def _hook(kind: str, sid: str = SID, pane: str | None = None, cwd: str = "/home/jun/proj",
          seq: int = 0, **extra) -> model.Record:
    body = {"hook_event_name": kind, "session_id": sid, "cwd": cwd, "transcript_path": "/t"}
    body.update(extra)
    return model.Record(seq, model.RecordKind.HOOK, model.PaneId.parse(pane), body)


def _notify(sid: str = SID, **fields) -> model.Record:
    body = {"sessionId": sid}
    body.update(fields)
    return model.Record(0, model.RecordKind.NOTIFY, None, body)


def _batch(records, inode: int = 1, offset: int = 0) -> model.SpoolBatch:
    return model.SpoolBatch(tuple(records), model.Cursor(inode, offset), 0, True)


def _accept(op, thread: int | None = None, message_id: int | None = None) -> model.OpResult:
    reply = model.Ok(thread, message_id)
    return model.OpResult(op, reply, reply)


def _accept_all(core, effects, now: float, thread: int = 42, message_id: int = 500):
    results = _accepted(effects, thread, message_id)
    if not results:
        return core.handle([], now)
    return core.handle(results, now)


def _accepted(effects, thread: int = 42, message_id: int = 500) -> list:
    results = []
    for op in effects.ops:
        if isinstance(op, model.CreateTopic):
            results.append(_accept(op, thread=thread))
        elif isinstance(op, model.PostOpening):
            results.append(_accept(op, message_id=message_id - 1))
        elif isinstance(op, model.PostStatus):
            results.append(_accept(op, message_id=message_id))
        else:
            results.append(_accept(op))
    return results


def _open_session(core, sid: str = SID, pane: str = "%1", now: float = 1000.0) -> None:
    effects = core.handle([_batch([_hook("SessionStart", sid, pane=pane)])], now)
    create = next(op for op in effects.ops if isinstance(op, model.CreateTopic))
    effects = core.handle([_accept(create, thread=42)], now)
    opening = next(op for op in effects.ops if isinstance(op, model.PostOpening))
    effects = core.handle([_accept(opening, message_id=499)], now)
    post = next(op for op in effects.ops if isinstance(op, model.PostStatus))
    core.handle([_accept(post, message_id=500)], now)


def _check_title() -> None:
    home = "/Users/x"
    _eq(topics.abbreviate("/Users/x", home), "~")
    _eq(topics.abbreviate("/Users/x/Downloads/ai-artifacts", home), "~/Downloads/ai-artifacts")
    _eq(topics.abbreviate("/Users/xavier/proj", home), "/Users/xavier/proj")
    _eq(topics.abbreviate("/Users/x/proj", "/Users/x/"), "~/proj")
    _eq(topics.host_label("juniper@10.98.99.100"), "10.98.99.100")
    _eq(topics.host_label("10.98.99.100"), "10.98.99.100")
    _eq(topics.host_label("  "), "")
    sid = model.SessionId("f80bd79a-5dc6")
    _eq(topics.name(sid, "Mine", "Casual greeting"), "Mine")
    _eq(topics.name(sid, None, "Casual greeting"), "Casual greeting")
    _eq(topics.name(sid, "  ", None), "f80bd79a")
    _eq(topics.shorten("/opt"), "/opt")
    _eq(topics.shorten("~/proj"), "~/proj")
    _eq(topics.shorten("~"), "~")
    _eq(topics.shorten("/"), "/")
    _eq(topics.shorten("~/Downloads/ai-artifacts"), "…/ai-artifacts")
    _eq(topics.shorten("/private/var/folders/sq/T/vjs19/work/proj"), "…/proj")
    _eq(topics.title("Local", "~/Downloads/ai-artifacts", "f80bd79a"), "Local · …/ai-artifacts · f80bd79a")
    _eq(topics.title("10.98.99.100", "~/proj", "f80bd79a"), "10.98.99.100 · ~/proj · f80bd79a")
    _eq(topics.title("Local", "", "f80bd79a"), "Local · f80bd79a")
    deep = "~/Downloads/a/b/c/deep/folder"
    _eq(topics.title("Local", deep, "n" * 100), "Local · …/folder · " + "n" * 100)
    tight = topics.title("Local", deep, "n" * 118)
    _eq((tight, len(tight)), ("Local · " + "n" * 118, 126))
    long_dir = "~/Downloads/a/b/" + "d" * 30
    _eq(topics.title("Local", long_dir, "n" * 108), "Local · …/" + "d" * 7 + " · " + "n" * 108)
    _eq(topics.title("Local", deep, "x" * 200), "Local · " + "x" * 120)
    emoji_name = "b" * 100 + "👨‍👩‍👧‍👦"
    emoji = topics.title("10.98.99.100", deep, emoji_name)
    _eq((emoji, len(emoji)), ("10.98.99.100 · …/f · " + emoji_name, 128))
    shown = model.TitleFacts("/Users/x/proj", "Shown name")
    _eq(topics.facts("/Users/x/start", "Live name", shown, "/Users/x/start/sub"),
        model.TitleFacts("/Users/x/start", "Live name"))
    _eq(topics.facts(None, None, shown, "/Users/x/proj/sub"), shown)
    _eq(topics.facts(None, None, model.TitleFacts(), "/Users/x/proj"), model.TitleFacts("/Users/x/proj", None))


def _check_opening_text() -> None:
    full = topics.opening("2.1.339", "claude-combo-opus-5-5", "xhigh", "~/Downloads/ai-artifacts")
    _eq(full, model.OpeningView(
        "Claude Code v2.1.339\nclaude-combo-opus-5-5 with xhigh effort\n~/Downloads/ai-artifacts", True))
    _eq(topics.opening(None, None, None, "~/proj"), model.OpeningView("Claude Code\n~/proj", False))
    _eq(topics.opening("2.1.337", "Sonnet 5.5", None, "~/proj"),
        model.OpeningView("Claude Code v2.1.337\nSonnet 5.5\n~/proj", True))
    _eq(topics.opening(None, None, "high", "~/proj"), model.OpeningView("Claude Code\nhigh effort\n~/proj", False))


def _check_opening_diff() -> None:
    sid = model.SessionId(SID)
    partial = topics.opening(None, None, None, "~/proj")
    full = topics.opening("2.1.339", "Opus 5.5", "high", "~/proj")
    view = lambda opening: model.TopicView(sid, "~/proj · 41503308", None, "starting", opening=opening)
    record = lambda opening, closed=None: model.TopicRecord(42, "~/proj · 41503308", None, None, closed,
                                                           opening=opening)
    owed = model.PostOpening(sid, 42, "Claude Code\n~/proj", False)
    _eq(topics.diff({sid: view(partial)}, {sid: record(model.OpeningOwed())}, frozenset()), [owed])
    _eq(topics.diff({sid: view(partial)}, {sid: record(model.OpeningOwed())}, frozenset({topics.op_key(owed)})), [])
    _eq(topics.diff({sid: view(full)}, {sid: record(None)}, frozenset()), [model.PostStatus(sid, 42, "starting")])
    _eq(topics.diff({sid: view(partial)}, {sid: record(model.OpeningAwaitingFill(5))}, frozenset()),
        [model.PostStatus(sid, 42, "starting")])
    _eq(topics.diff({sid: view(full)}, {sid: record(model.OpeningAwaitingFill(5))}, frozenset())[0],
        model.EditOpening(sid, 42, 5, full.text))
    closed = model.TopicView(sid, "~/proj · 41503308", model.CloseReason.ARCHIVED, "starting", opening=full)
    _eq(topics.diff({sid: closed}, {sid: record(model.OpeningOwed(), model.CloseReason.ARCHIVED)}, frozenset()), [])
    calls = telegram.calls_for(owed, CHAT)
    _eq([call[0] for call in calls], ["sendMessage"])
    _eq((calls[0][1]["message_thread_id"], calls[0][1]["disable_notification"]), (42, True))
    edit = telegram.calls_for(model.EditOpening(sid, 42, 5, full.text), CHAT)
    _eq([(call[0], call[1]["message_id"]) for call in edit], [("editMessageText", 5)])


def _check_status_text() -> None:
    live = model.Live(model.Starting(), model.TurnOrigin.SYSTEM, False, model.Work(), "/c", "/t")
    _eq(topics.status_text(live, None, False, 100.0), "starting")
    meta = model.StatusMeta(model.SessionId(SID), "claude-opus-4-1", "xhigh", 40, 90, None, 50.0)
    _eq(topics.status_text(live, meta, False, 100.0),
        "starting\nclaude-opus-4-1 · XHigh\n5h 60% left")
    work = model.Work((model.SubagentRun("a", None, "agent", False, False),),
                      (("t", model.TaskState.IN_PROGRESS),), frozenset({"j"}))
    busy = model.Live(model.Starting(), model.TurnOrigin.SYSTEM, False, work, "/c", "/t")
    _eq(topics.status_text(busy, None, False, 100.0),
        "starting\n1 subagent · 1 background job · 1 in progress")
    _eq(topics.status_text(live, None, True, 100.0), "starting\nread-only from Telegram")


def _check_diff() -> None:
    sid = model.SessionId(SID)
    view_open = model.TopicView(sid, "proj · kubespray", None, "starting")
    view_end = model.TopicView(sid, "proj · kubespray", model.CloseReason.ENDED, "ended")
    view_arch = model.TopicView(sid, "proj · kubespray", model.CloseReason.ARCHIVED, "ended")
    create = model.CreateTopic(sid, "proj · kubespray")
    _eq(topics.diff({sid: view_open}, {}, frozenset()), [create])
    _eq(topics.diff({sid: view_open}, {}, frozenset({topics.op_key(create)})), [])
    _eq(topics.diff({sid: view_end}, {}, frozenset()), [])
    plain = model.TopicRecord(42, "proj · kubespray")
    _eq(topics.diff({sid: view_open}, {sid: plain}, frozenset()), [model.PostStatus(sid, 42, "starting")])
    settled = model.TopicRecord(42, "proj · kubespray", 5, "starting")
    _eq(topics.diff({sid: view_open}, {sid: settled}, frozenset()), [])
    stale = model.TopicRecord(42, "proj · kubespray", 5, "done")
    _eq(topics.diff({sid: view_open}, {sid: stale}, frozenset()),
        [model.EditStatus(sid, 42, 5, "starting")])
    _eq(topics.diff({sid: view_end}, {sid: settled}, frozenset()),
        [model.CloseTopic(sid, 42, model.CloseReason.ENDED)])
    ended = model.TopicRecord(42, "proj · kubespray", 5, "starting", model.CloseReason.ENDED)
    _eq(topics.diff({sid: view_open}, {sid: ended}, frozenset()), [model.ReopenTopic(sid, 42)])
    renamed = model.TopicRecord(42, "old", 5, "starting")
    _eq(topics.diff({sid: view_open}, {sid: renamed}, frozenset()),
        [model.RenameTopic(sid, 42, "proj · kubespray")])
    legacy = model.TopicRecord(9, "/private/tmp/vj-s01-scratch · 01234567", 5, "starting")
    upgraded = model.TopicView(sid, "Local · …/vj-s01-scratch · 01234567", None, "starting")
    _eq(topics.diff({sid: upgraded}, {sid: legacy}, frozenset()),
        [model.RenameTopic(sid, 9, "Local · …/vj-s01-scratch · 01234567")])
    _eq(topics.diff({sid: view_arch}, {sid: settled}, frozenset()),
        [model.CloseTopic(sid, 42, model.CloseReason.ARCHIVED)])
    archived = model.TopicRecord(42, "proj · kubespray", 5, "starting", model.CloseReason.ARCHIVED)
    _eq(topics.diff({sid: view_open}, {sid: archived}, frozenset()), [model.ReopenTopic(sid, 42)])


def _check_op_keys() -> None:
    sid = model.SessionId(SID)
    create = model.CreateTopic(sid, "t")
    close = model.CloseTopic(sid, 42, model.CloseReason.ENDED)
    rename = model.RenameTopic(sid, 42, "t")
    post = model.PostStatus(sid, 42, "s")
    press = model.AnswerPress("cb", "expired")
    _eq(topics.op_key(create), ("topic", "create", sid))
    _eq(topics.op_key(close), ("topic", "close", sid))
    _eq(topics.op_key(rename), ("topic", "rename", sid))
    if topics.op_key(close) == topics.op_key(rename):
        raise AssertionError("close and rename share a key")
    _eq(topics.op_key(post), ("status", sid))
    _eq(topics.op_key(press), ("press", "cb"))
    _eq(topics.priority(create), model.Priority.ASK)
    _eq(topics.priority(close), model.Priority.LIFECYCLE)
    _eq(topics.priority(post), model.Priority.STATUS)
    _eq(topics.priority(press), model.Priority.ASK)
    _eq(topics.cost(create), 1)
    _eq(topics.cost(close), 2)
    _eq(topics.cost(model.CloseTopic(sid, 42, model.CloseReason.ARCHIVED)), 1)
    _eq(topics.cost(post), 2)
    opening = model.PostOpening(sid, 42, "o", False)
    _eq(topics.op_key(opening), ("opening", sid))
    _eq(topics.op_key(model.EditOpening(sid, 42, 5, "o")), ("opening", sid))
    _eq(topics.cost(opening), 1)
    if not topics.priority(create) < topics.priority(opening) < topics.priority(post):
        raise AssertionError("the opening does not rank between creation and status")
    probe = model.ProbeTopic(sid, 42, "t", "s")
    _eq(topics.op_key(probe), ("status", sid))
    _eq(topics.priority(probe), model.Priority.STATUS)
    _eq(topics.cost(probe), 1)
    _eq(topics.status_topic(probe), None)
    calls = telegram.calls_for(probe, CHAT)
    _eq([call[0] for call in calls], ["editForumTopic"])
    _eq(calls[0][1], {"chat_id": CHAT, "message_thread_id": 42, "name": "t"})
    kill_note = model.SendNote(sid, 42, 7, "Kill this session?", True, model.Priority.NOTICE, 21,
                               False, ((("Confirm", "kill:tok:0"),),))
    _eq(topics.op_key(kill_note), ("note", 7))
    _eq(topics.priority(kill_note), model.Priority.NOTICE)
    _eq(topics.cost(kill_note), 1)
    _eq(topics.post_thread(kill_note), 42)
    note_calls = telegram.calls_for(kill_note, CHAT)
    _eq([call[0] for call in note_calls], ["sendMessage"])
    _eq(note_calls[0][1]["reply_markup"],
        {"inline_keyboard": [[{"text": "Confirm", "callback_data": "kill:tok:0"}]]})
    _eq(note_calls[0][1]["reply_parameters"], {"message_id": 21, "allow_sending_without_reply": True})


API_TOKEN = "123456:SELFTEST-SECRET"


def _bot_server(replies: list, drop: bool = False, stalls: list | None = None):
    """A local Bot API on HTTP/1.1 keep-alive. Each request takes the next (status, body) reply and the next
    stall in seconds. drop closes each connection after its reply without saying so, as an idle timeout does.
    Returns the server and the (connection, method) of every request it read."""
    import http.server
    import itertools
    import threading
    seen = []
    connections = itertools.count(1)
    stalls = list(stalls or [])

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def setup(self) -> None:
            super().setup()
            self.connection_id = next(connections)

        def do_POST(self) -> None:
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            seen.append((self.connection_id, self.path.rsplit("/", 1)[-1]))
            status, body = replies.pop(0) if replies else (200, {"ok": True, "result": True})
            if stalls:
                time.sleep(stalls.pop(0))
            data = json.dumps(body).encode()
            try:
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            except OSError:
                pass
            if drop:
                self.close_connection = True

        def log_message(self, *args) -> None:
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, seen


def _local_api(server, log=None) -> telegram.BotApi:
    cfg = Config(api_base=f"http://127.0.0.1:{server.server_address[1]}", chat_id=CHAT, allow=ALLOW,
                 host_label="h", icon_color=ICON)
    return telegram.BotApi(cfg, API_TOKEN, log)


def _calls_logged(log) -> list[tuple]:
    calls = [fields for name, fields in log.events if name == "tg call"]
    if any(API_TOKEN in str(value) for fields in calls for value in fields.values()):
        raise AssertionError("the token reached the log")
    if any(not isinstance(fields["ms"], int) for fields in calls):
        raise AssertionError("a call logged no latency")
    return [(fields["method"], fields["outcome"], fields["conn"]) for fields in calls]


def _check_api_errors() -> None:
    def refusal(status: int, description: str, **extra) -> tuple:
        return status, dict({"ok": False, "error_code": status, "description": description}, **extra)

    server, _ = _bot_server([
        refusal(400, "Bad Request: TOPIC_ID_INVALID"),
        refusal(400, "Bad Request: TOPIC_NOT_MODIFIED"),
        refusal(400, "Bad Request: message thread not found"),
        refusal(400, "Bad Request: message is not modified: same"),
        refusal(400, "Bad Request: PHOTO_INVALID"),
        refusal(429, "Too Many Requests: retry after 7", parameters={"retry_after": 7}),
        refusal(409, "Conflict: terminated by other getUpdates request"),
        (200, {"ok": True, "result": {"message_id": 5, "message_thread_id": 42, "is_topic_message": True}}),
    ])
    try:
        api = _local_api(server)
        results = [api.call("sendMessage", {}, 2)[0] for _ in range(7)]
        _eq([type(result) for result in results[:4]],
            [model.ThreadGone, model.NotModified, model.ThreadGone, model.NotModified])
        _eq((type(results[4]), results[4].code), (model.Refused, 400))
        _eq((results[5], type(results[6])), (model.RetryAfter(7.0), model.Conflict))
        _eq(api.call("sendMessage", {"message_thread_id": 42}, 2)[0], model.Ok(42, 5))
    finally:
        server.shutdown()


def _check_api_keepalive() -> None:
    server, seen = _bot_server([])
    log = _CaptureLog()
    try:
        api = _local_api(server, log)
        _eq([api.call(method, {}, 2)[0] for method in ("sendMessage", "editMessageText", "getUpdates")],
            [model.Ok(), model.Ok(), model.Ok()])
        _eq(seen, [(1, "sendMessage"), (1, "editMessageText"), (1, "getUpdates")])
        _eq(_calls_logged(log), [("sendMessage", "ok", "fresh"), ("editMessageText", "ok", "reused")])
        saved = telegram.KEEPALIVE_IDLE_S
        telegram.KEEPALIVE_IDLE_S = 0.0
        try:
            api.call("sendMessage", {}, 2)
        finally:
            telegram.KEEPALIVE_IDLE_S = saved
        _eq((seen[-1][0], _calls_logged(log)[-1]), (2, ("sendMessage", "ok", "fresh")))
    finally:
        server.shutdown()


def _check_api_redial() -> None:
    server, seen = _bot_server([], drop=True)
    log = _CaptureLog()
    try:
        api = _local_api(server, log)
        _eq([api.call("sendMessage", {}, 2)[0] for _ in range(3)], [model.Ok()] * 3)
        _eq([method for _, method in seen], ["sendMessage"] * 3)
        _eq(len({connection for connection, _ in seen}), 3)
        _eq([conn for _, _, conn in _calls_logged(log)], ["fresh", "redial", "redial"])
    finally:
        server.shutdown()


def _check_api_timeout() -> None:
    server, seen = _bot_server([], stalls=[1.0])
    log = _CaptureLog()
    try:
        api = _local_api(server, log)
        started = time.monotonic()
        result, _ = api.call("answerCallbackQuery", {}, 0.3)
        elapsed = time.monotonic() - started
        _eq((result, elapsed < 0.9), (model.NetworkDown(), True))
        _eq(api.call("editMessageText", {}, 2)[0], model.Ok())
        _eq(_calls_logged(log), [("answerCallbackQuery", "timeout", "fresh"), ("editMessageText", "ok", "fresh")])
    finally:
        server.shutdown()
        server.server_close()
    refused = _CaptureLog()
    _eq(_local_api(server, refused).call("getUpdates", {}, 0.5)[0], model.NetworkDown())
    _eq(_calls_logged(refused), [("getUpdates", "unreachable", "fresh")])


def _check_poll_dead_link() -> None:
    import queue
    import threading

    class DeadThenUpdate:
        def __init__(self) -> None:
            self.calls = []
            self.replies = [(model.NetworkDown(), None),
                            (model.Ok(), [{"update_id": 9, "message": {"message_id": 9, "chat": {"id": CHAT},
                                                                       "from": {"id": 263847120}, "text": "hi"}}])]

        def call(self, method: str, params: dict, timeout: float) -> tuple:
            self.calls.append((method, params, timeout))
            if self.replies:
                return self.replies.pop(0)
            threading.Event().wait()

    api = DeadThenUpdate()
    cfg = Config(api_base="http://127.0.0.1:1", chat_id=CHAT, allow=ALLOW, host_label="h", icon_color=ICON)
    inbox = queue.Queue()
    poller = telegram.Poller(api, cfg, 8, queue.Queue(), inbox)
    threading.Thread(target=poller.run, daemon=True).start()
    _eq((inbox.get(timeout=5).update_id, len(api.calls)), (9, 2))
    _, params, read_timeout = api.calls[0]
    # A long poll open across a link drop answers only at the read timeout, so that timeout bounds the delay.
    _eq((params["offset"], params["timeout"] + 3 <= read_timeout <= 15), (9, True))


def _check_core_create(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved(), home="/home/jun")
    effects = core.handle([_batch([_hook("SessionStart", SID, pane="%1")])], 1000.0)
    _eq([type(op) for op in effects.ops], [model.CreateTopic])
    create = effects.ops[0]
    _eq(create.title, "Local · ~/proj · 41503308")
    effects = core.handle([_accept(create, thread=42)], 1000.0)
    _eq(effects.ops, (model.PostOpening(model.SessionId(SID), 42, "Claude Code\n~/proj", False),))
    effects = core.handle([_accept(effects.ops[0], message_id=499)], 1000.0)
    _eq([type(op) for op in effects.ops], [model.PostStatus])
    post = effects.ops[0]
    _eq(post.thread, 42)
    calls = telegram.calls_for(post, CHAT, model.Ok(None, 500))
    _eq([call[0] for call in calls], ["sendMessage", "pinChatMessage"])
    _eq(calls[0][1]["disable_notification"], True)
    _eq(calls[1][1]["disable_notification"], True)


def _check_core_idempotent(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    _eq(core.handle([], 1000.0).ops, ())
    _eq(core.handle([], 1000.0).ops, ())


def _check_core_stop(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="hi")])], 1000.0)
    statuses = [op for op in effects.ops if isinstance(op, model.EditStatus)]
    _eq([op.text.split("\n")[0] for op in statuses], ["done"])
    # The record never saw this turn's prompt, as after a restart, and the reply still posts.
    _eq([m.post.parts for m in _messages(effects)], [("hi",)])


def _check_core_end(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    effects = core.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="exit")])], 1000.0)
    _eq([type(op) for op in effects.ops], [model.CloseTopic])
    close = effects.ops[0]
    _eq(close.reason, model.CloseReason.ENDED)
    calls = telegram.calls_for(close, CHAT)
    _eq([call[0] for call in calls], ["sendMessage", "closeForumTopic"])
    _eq(calls[0][1]["text"], "Session ended")


def _check_core_resume(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    effects = core.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="exit")])], 1000.0)
    _accept_all(core, effects, 1000.0)
    effects = core.handle([_batch([_hook("SessionStart", SID, pane="%1")])], 1000.0)
    _eq(any(isinstance(op, model.ReopenTopic) for op in effects.ops), True)
    _eq(any(isinstance(op, model.CloseTopic) for op in effects.ops), False)


def _check_core_notify(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved(), home="/home/jun")
    _open_session(core)
    effects = core.handle([_batch([_notify(SID, rename="kubespray")])], 1000.0)
    rename = next(op for op in effects.ops if isinstance(op, model.RenameTopic))
    calls = telegram.calls_for(rename, CHAT)
    _eq([call[0] for call in calls], ["editForumTopic"])
    _eq(calls[0][1]["name"], "Local · ~/proj · kubespray")
    _accept_all(core, effects, 1000.0)
    effects = core.handle([_batch([_notify(SID, rename="")])], 1000.0)
    cleared = next(op for op in effects.ops if isinstance(op, model.RenameTopic))
    _eq(cleared.title, "Local · ~/proj · 41503308")
    _accept_all(core, effects, 1000.0)
    effects = core.handle([_batch([_notify(SID, archive=True)])], 1000.0)
    close = next(op for op in effects.ops if isinstance(op, model.CloseTopic))
    _eq(close.reason, model.CloseReason.ARCHIVED)
    _eq([call[0] for call in telegram.calls_for(close, CHAT)], ["closeForumTopic"])
    _accept_all(core, effects, 1000.0)
    effects = core.handle([_batch([_notify(SID, unarchive=True)])], 1000.0)
    reopen = next(op for op in effects.ops if isinstance(op, model.ReopenTopic))
    _eq([call[0] for call in telegram.calls_for(reopen, CHAT)], ["reopenForumTopic"])


def _check_core_closed_prompt(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    effects = core.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="exit")])], 1000.0)
    _accept_all(core, effects, 1000.0)
    effects = core.handle([model.Update(1, model.Text(42, 10, None, "hi"))], 1000.0)
    notes = [op for op in effects.ops if isinstance(op, model.SendNote)]
    _eq(len(notes), 1)
    _eq((notes[0].html, notes[0].silent, notes[0].reply_to), (prompts.Reply.ENDED.text, True, 10))
    _eq(notes[0].priority, model.Priority.NOTICE)
    _eq(effects.jobs, ())
    _eq(any(isinstance(op, model.ReopenTopic) for op in effects.ops), False)


def _check_core_dead_pane(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    effects = core.handle([model.PanesSeen(True, ())], 1000.0)
    close = next(op for op in effects.ops if isinstance(op, model.CloseTopic))
    _eq(close.reason, model.CloseReason.KILLED)
    _eq([call[0] for call in telegram.calls_for(close, CHAT)],
        ["sendMessage", "closeForumTopic"])


def _check_core_reseen_pane(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    sid = model.SessionId(SID)
    effects = core.handle([model.PanesSeen(True, ())], 1000.0)
    close = next(op for op in effects.ops if isinstance(op, model.CloseTopic))
    _eq(close.reason, model.CloseReason.KILLED)
    _accept_all(core, effects, 1000.0)
    effects = core.handle([model.PanesSeen(True, (model.PaneId.parse("%1"),))], 1000.0)
    _eq(any(isinstance(op, model.ReopenTopic) for op in effects.ops), False)
    _eq(core.sessions[sid].pane_gone, True)
    effects = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="hi")])], 1000.0)
    _eq(core.sessions[sid].pane_gone, False)
    _eq(any(isinstance(op, model.ReopenTopic) for op in effects.ops), True)


def _check_core_refused_settles(tmp: Path) -> None:
    sid = model.SessionId(SID)
    core = core_module.Core.start(store.Saved())
    effects = core.handle([_batch([_hook("SessionStart", SID, pane="%1")])], 1000.0)
    create = next(op for op in effects.ops if isinstance(op, model.CreateTopic))
    effects = core.handle([model.OpResult(create, model.Refused("blocked"), None)], 1000.0)
    _eq(sid in core.create_refused, True)
    _eq(any(isinstance(op, model.CreateTopic) for op in effects.ops), False)
    _eq(any(isinstance(op, model.CreateTopic) for op in core.handle([], 1000.0).ops), False)
    effects = core.handle([_batch([_hook("SessionStart", SID, pane="%1")])], 1000.0)
    _eq(any(isinstance(op, model.CreateTopic) for op in effects.ops), True)

    core = core_module.Core.start(store.Saved())
    effects = core.handle([_batch([_hook("SessionStart", SID, pane="%1")])], 1000.0)
    create = next(op for op in effects.ops if isinstance(op, model.CreateTopic))
    effects = core.handle([_accept(create, thread=42)], 1000.0)
    opening = next(op for op in effects.ops if isinstance(op, model.PostOpening))
    effects = core.handle([model.OpResult(opening, model.Refused("blocked"), None)], 1000.0)
    _eq(core.topics[sid].opening, None)
    post = next(op for op in effects.ops if isinstance(op, model.PostStatus))
    effects = core.handle([model.OpResult(post, model.Refused("blocked"), None)], 1000.0)
    record = core.topics[sid]
    if record.status_message_id is None:
        raise AssertionError("refused status left no message id")
    _eq(record.status_text, post.text)
    _eq(any(isinstance(op, model.PostStatus) for op in effects.ops), False)
    _eq(any(isinstance(op, model.PostStatus) for op in core.handle([], 1000.0).ops), False)


def _check_core_opening(tmp: Path) -> None:
    sid = model.SessionId(SID)
    start = "/home/jun/proj"
    core = core_module.Core.start(store.Saved(), home="/home/jun")

    def meta(model_name: str, session_name: str | None = None) -> model.MetaSeen:
        return model.MetaSeen({sid: model.StatusMeta(sid, model_name, "xhigh", version="2.1.337", project_dir=start,
                                                     session_name=session_name)})

    effects = core.handle([_batch([_hook("SessionStart", SID, pane="%1", cwd=start)])], 1000.0)
    create = effects.ops[0]
    _eq(create, model.CreateTopic(sid, "Local · ~/proj · 41503308", model.TitleFacts(start, None)))
    effects = core.handle([_accept(create, thread=42)], 1000.0)
    _eq([type(op) for op in effects.ops], [model.PostOpening])
    effects = core.handle([_accept(effects.ops[0], message_id=499)], 1000.0)
    _eq([type(op) for op in effects.ops], [model.PostStatus])
    effects = _accept_all(core, effects, 1000.0)

    effects = core.handle([meta("Sonnet 5.5")], 1000.0)
    fills = [op for op in effects.ops if isinstance(op, model.EditOpening)]
    _eq(fills, [model.EditOpening(sid, 42, 499, "Claude Code v2.1.337\nSonnet 5.5 with xhigh effort\n~/proj")])
    _eq(any(isinstance(op, model.RenameTopic) for op in effects.ops), False)
    _accept_all(core, effects, 1000.0)
    effects = core.handle([meta("Opus 5.5")], 1000.0)
    _eq(any(isinstance(op, model.EditOpening) for op in effects.ops), False)
    _accept_all(core, effects, 1000.0)

    effects = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", cwd=start + "/app/src", prompt="go")])],
                          1000.0)
    _eq(any(isinstance(op, model.RenameTopic) for op in effects.ops), False)
    _accept_all(core, effects, 1000.0)

    effects = core.handle([meta("Opus 5.5", "Casual greeting")], 1000.0)
    renames = [op for op in effects.ops if isinstance(op, model.RenameTopic)]
    _eq(renames, [model.RenameTopic(sid, 42, "Local · ~/proj · Casual greeting", model.TitleFacts(start, "Casual greeting"))])
    _accept_all(core, effects, 1000.0)

    path = tmp / "opening-state.json"
    store.save_state(path, core.snapshot())
    again = core_module.Core.start(store.load_state(path), home="/home/jun")
    effects = again.handle([_batch([_hook("Stop", SID, pane="%1", cwd=start + "/app/src")])], 1000.0)
    kinds = {type(op) for op in effects.ops}
    _eq(kinds & {model.CreateTopic, model.PostOpening, model.EditOpening, model.RenameTopic}, set())

    effects = again.handle([model.OpResult(model.EditStatus(sid, 42, 500, "x"), model.ThreadGone(), None)], 1000.0)
    recreate = next(op for op in effects.ops if isinstance(op, model.CreateTopic))
    effects = again.handle([_accept(recreate, thread=43)], 1000.0)
    _eq([type(op) for op in effects.ops], [model.PostOpening])


def _check_golden_topics(root: Path) -> tuple[int, int]:
    passed = failed = 0
    for path in sorted((root / "topics").glob("*.json")):
        cases = 0
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
            for case in document["titles"]:
                cases += 1
                shown = topics.abbreviate(case["path"], case["home"]) if case["path"] else ""
                name = topics.name(model.SessionId(case["session_id"]), case["custom"], case["session_name"])
                _eq(topics.title(case["host"], shown, name), case["title"])
            for case in document["openings"]:
                cases += 1
                _eq(topics.opening(case["version"], case["model"], case["effort"], case["path"]),
                    model.OpeningView(case["text"], case["complete"]))
        except Exception as err:
            failed += 1
            print(f"FAIL golden topics {path.stem} ({err})")
        else:
            passed += 1
            print(f"PASS golden topics {path.stem} ({cases} cases)")
    return passed, failed


class _CaptureLog:
    def __init__(self) -> None:
        self.events = []

    def event(self, event: str, /, **fields) -> None:
        self.events.append((event, fields))


def _check_core_phase_log(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log)
    secret = "PONG-SECRET-7A"
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt=secret)])], 1000.0)
    phases = [fields for name, fields in log.events if name == "spool phase"]
    _eq(phases, [{"sid": "41503308", "to": "thinking"}])
    _eq(core.last_stats.phases, 1)
    if any(secret in repr(fields) for _, fields in log.events):
        raise AssertionError("prompt text reached the log")


def _check_core_thread_gone(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="hi")])], 1000.0)
    edit = next(op for op in effects.ops if isinstance(op, model.EditStatus))
    effects = core.handle([model.OpResult(edit, model.ThreadGone(), None)], 1000.0)
    _eq(model.SessionId(SID) in core.topics, False)
    _eq(any(isinstance(op, model.CreateTopic) for op in effects.ops), True)


def _check_core_probe(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log, home="/home/jun")
    _open_session(core)
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="hi")])], 1000.0)
    edit = next(op for op in effects.ops if isinstance(op, model.EditStatus))
    effects = core.handle([model.OpResult(edit, model.Refused("Bad Request: message to edit not found"), None)],
                          1000.0)
    probes = [op for op in effects.ops if isinstance(op, model.ProbeTopic)]
    _eq(len(probes), 1)
    probe = probes[0]
    _eq((probe.thread, probe.title, probe.text), (42, "Local · ~/proj · 41503308", edit.text))
    _eq(any(isinstance(op, model.PostStatus) for op in effects.ops), False)

    effects = core.handle([model.OpResult(probe, model.NotModified(), None)], 1000.0)
    posts = [op for op in effects.ops if isinstance(op, model.PostStatus)]
    _eq([(post.thread, post.text) for post in posts], [(42, edit.text)])
    _eq(("tg topic probe", {"sid": SID[:8], "thread": 42, "state": "alive"}) in log.events, True)

    core = core_module.Core.start(store.Saved(), log=log, home="/home/jun")
    _open_session(core)
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="hi")])], 1000.0)
    edit = next(op for op in effects.ops if isinstance(op, model.EditStatus))
    effects = core.handle([model.OpResult(edit, model.Refused("Bad Request: message to edit not found"), None)],
                          1000.0)
    probe = next(op for op in effects.ops if isinstance(op, model.ProbeTopic))
    effects = core.handle([model.OpResult(probe, model.ThreadGone(), None)], 1000.0)
    _eq(model.SessionId(SID) in core.topics, False)
    _eq(any(isinstance(op, model.CreateTopic) for op in effects.ops), True)
    _eq(any(isinstance(op, model.PostStatus) for op in effects.ops), False)
    _eq(("tg topic probe", {"sid": SID[:8], "thread": 42, "state": "gone"}) in log.events, True)


def _check_misroute() -> None:
    params = {"message_thread_id": 92}
    _eq(telegram.misroute_of(params, {"message_id": 302, "text": "x"}), (92, 302))
    _eq(telegram.misroute_of(params, {"message_id": 302, "message_thread_id": 91,
                                      "is_topic_message": True}), (92, 302))
    _eq(telegram.misroute_of(params, {"message_id": 302, "message_thread_id": 92,
                                      "is_topic_message": True}), None)
    _eq(telegram.misroute_of({"message_id": 1}, {"message_id": 302}), None)
    _eq(telegram.misroute_of(params, True), None)
    _eq(telegram.misroute_of(params, {"message_thread_id": 92}), None)


def _check_core_misroute(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log)
    _open_session(core)
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="hi")])], 1000.0)
    edit = next(op for op in effects.ops if isinstance(op, model.EditStatus))
    core.handle([model.OpResult(edit, model.ThreadGone(edit.thread), None)], 1000.0)
    names = [name for name, _ in log.events]
    _eq("tg topic misrouted" in names, True)
    _eq(names.index("tg topic misrouted") < names.index("tg topic gone"), True)
    fields = next(f for name, f in log.events if name == "tg topic misrouted")
    _eq(fields, {"sid": SID[:8], "thread": edit.thread})
    _eq(model.SessionId(SID) in core.topics, False)


def _messages(effects) -> list:
    return [op for op in effects.ops if isinstance(op, model.PostMessage)]


def _names(log) -> list[str]:
    return [name for name, _ in log.events]


def _said(text: str, sidechain: bool = False) -> bytes:
    return (json.dumps({"type": "assistant", "isSidechain": sidechain,
                        "message": {"content": [{"type": "text", "text": text}]}}) + "\n").encode()


def _tool_use(sidechain: bool = False) -> bytes:
    return (json.dumps({"type": "assistant", "isSidechain": sidechain,
                        "message": {"content": [{"type": "tool_use", "id": "c", "name": "Read", "input": {}}]}})
            + "\n").encode()


def _user_line(text: str) -> bytes:
    return (json.dumps({"type": "user", "message": {"content": text}}) + "\n").encode()


def _stamp(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, timezone.utc).isoformat().replace("+00:00", "Z")


def _timed_said(text: str, epoch: float) -> bytes:
    return (json.dumps({"type": "assistant", "timestamp": _stamp(epoch),
                        "message": {"content": [{"type": "text", "text": text}]}}) + "\n").encode()


def _timed_tool(epoch: float) -> bytes:
    return (json.dumps({"type": "assistant", "timestamp": _stamp(epoch),
                        "message": {"content": [{"type": "tool_use", "id": "c", "name": "Read", "input": {}}]}})
            + "\n").encode()


def _append(path: Path, data: bytes) -> None:
    with open(path, "ab") as handle:
        handle.write(data)


def _check_transcript_tails(tmp: Path) -> None:
    path = tmp / "tail.jsonl"
    path.write_bytes(_said("history") + _tool_use())
    tails = transcript.Tails()
    paths = {"s": str(path)}
    tails.watch(paths)
    _eq(tails.read(paths), ())
    _append(path, _said("one") + _tool_use())
    _eq(tails.read(paths), (("s", ("one",)),))
    line = _tool_use()
    _append(path, _said("two") + line[:10])
    _eq(tails.read(paths), ())
    _append(path, line[10:])
    _eq(tails.read(paths), (("s", ("two",)),))
    _append(path, _said("final") + _user_line("next prompt") + _tool_use() + _said("inside", sidechain=True)
            + _tool_use(sidechain=True))
    _eq(tails.read(paths), ())

    restarted = transcript.Tails()
    restarted.watch(paths)
    _append(path, _tool_use())
    _eq(restarted.read(paths), ())
    _append(path, _said("after restart") + _tool_use())
    _eq(restarted.read(paths), (("s", ("after restart",)),))

    _append(path, _said("pending"))
    _eq(restarted.read(paths), ())
    replaced = tmp / "replaced.jsonl"
    replaced.write_bytes(_said("rewritten") + _tool_use())
    os.replace(replaced, path)
    _append(path, _tool_use())
    _eq(restarted.read(paths), ())
    _append(path, _said("new file") + _tool_use())
    _eq(restarted.read(paths), (("s", ("new file",)),))
    path.write_bytes(b"")
    _eq(restarted.read(paths), ())
    _append(path, _said("after truncate") + _tool_use())
    _eq(restarted.read(paths), (("s", ("after truncate",)),))

    later = tmp / "later.jsonl"
    moved = {"s": str(later)}
    clock = 1_800_000_000.0
    fresh = transcript.Tails(now=lambda: clock)
    _eq(fresh.read(moved), ())
    _append(later, _timed_said("old", clock - 300) + _timed_tool(clock - 300) + _said("no stamp") + _tool_use()
            + _timed_said("from the first byte", clock + 300) + _timed_tool(clock + 300))
    _eq(fresh.read(moved), (("s", ("from the first byte",)),))
    _eq(fresh.read({}), ())
    _append(later, _said("unwatched") + _tool_use())
    _eq(fresh.read(moved), ())

    history = tmp / "history.jsonl"
    history.write_bytes(_timed_said("before", clock - 300) + _timed_tool(clock - 300)
                        + _said("no stamp") + _tool_use())
    old_tail = transcript.Tails(now=lambda: clock)
    _eq(old_tail.read({"s": str(history)}), ())

    cap_path = tmp / "cap.jsonl"
    cap_path.write_bytes(b"")
    capped = transcript.Tails()
    cap_paths = {"s": str(cap_path)}
    capped.watch(cap_paths)
    _eq(capped.read(cap_paths), ())
    saved_cap = transcript.READ_CAP
    transcript.READ_CAP = 32
    try:
        _append(cap_path, _said("capped") + _tool_use())
        tail = capped._tails["s"]
        start = tail.offset
        _eq(capped.read(cap_paths), ())
        _eq((tail.offset, len(tail.partial)), (start + 32, 32))
        _eq(capped.read(cap_paths), ())
        _eq(tail.offset, start + 64)
        seen = []
        for _ in range(60):
            seen.extend(text for _, texts in capped.read(cap_paths) for text in texts)
            if seen:
                break
        _eq(seen, ["capped"])
    finally:
        transcript.READ_CAP = saved_cap


def _check_core_progress_lane(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log, home="/home/jun")
    _open_session(core)
    sid = model.SessionId(SID)
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="go")])], 1000.0)
    first = _messages(core.handle([model.TranscriptSeen(((sid, ("**A**",)),))], 1000.0))
    _eq([(m.post.parts, m.post.silent, m.post.reply_to) for m in first], [(("<b>A</b>",), True, None)])
    _eq(_messages(core.handle([model.TranscriptSeen(((sid, ("B",)),))], 1000.0)), [])
    _eq(_messages(core.handle([model.TranscriptSeen(((sid, ("C",)),))], 1000.0)), [])
    merged = _messages(core.handle([_accept(first[0])], 1000.0))
    _eq([m.post.parts for m in merged], [tuple(tghtml.parts("B\n\nC"))])
    _eq(_messages(core.handle([model.TranscriptSeen(((sid, ("D",)),))], 1000.0)), [])
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="Done.")])], 1000.0)
    stop_posts = _messages(effects)
    _eq([(m.post.parts, m.post.silent) for m in stop_posts], [(("D",), True), (("Done.",), False)])
    _eq([m.post.priority for m in stop_posts], [model.Priority.PROGRESS, model.Priority.REPLY])
    core.handle(_accepted(effects) + [_accept(merged[0])], 1000.0)
    _eq(_messages(core.handle([model.TranscriptSeen(((sid, (" Done.\n",)),))], 1000.0)), [])
    _eq(core.progress, {})
    _eq("tg progress" in _names(log), True)
    if any("Done." in repr(fields) or "<b>A</b>" in repr(fields) for _, fields in log.events):
        raise AssertionError("progress text reached the log")
    _eq(model.Priority.NOTICE < model.Priority.PROGRESS < model.Priority.STATUS, True)


def _check_core_progress_reply(tmp: Path) -> None:
    sid = model.SessionId(SID)
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log, home="/home/jun")
    _open_session(core)
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="go")])], 1000.0)
    first = _messages(core.handle([model.TranscriptSeen(((sid, ("**Final**",)),))], 1000.0))
    core.handle([_accept(first[0], message_id=700)], 1000.0)
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message=" **Final** ")])], 1000.0)
    deletes = [op for op in effects.ops if isinstance(op, model.DeleteMessage)]
    _eq(deletes, [model.DeleteMessage(sid, 700)])
    _eq([(m.post.parts, m.post.silent, m.post.reply_to) for m in _messages(effects)],
        [(("<b>Final</b>",), False, None)])
    core.handle(_accepted(effects), 1000.0)
    _eq(core.progress, {})

    other = core_module.Core.start(store.Saved(), home="/home/jun")
    _open_session(other)
    other.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="go")])], 1000.0)
    effects = other.handle([
        model.TranscriptSeen(((sid, ("Kept",)),)),
        model.TranscriptSeen(((sid, ("Dropped",)),)),
        model.TranscriptSeen(((sid, ("Also",)),)),
        _batch([_hook("Stop", SID, pane="%1", last_assistant_message="Dropped")]),
    ], 1000.0)
    posts = _messages(effects)
    _eq([(m.post.parts, m.post.silent) for m in posts],
        [(tuple(tghtml.parts("Kept\n\nAlso")), True), (("Dropped",), False)])
    _eq([op for op in effects.ops if isinstance(op, model.DeleteMessage)], [])

    pending = core_module.Core.start(store.Saved(), home="/home/jun")
    _open_session(pending)
    pending.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="go")])], 1000.0)
    post = _messages(pending.handle([model.TranscriptSeen(((sid, ("Late",)),))], 1000.0))
    effects = pending.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="Late")])], 1000.0)
    _eq([type(op) for op in effects.ops if isinstance(op, model.DeleteMessage)], [])
    effects = pending.handle([_accept(post[0], message_id=701)], 1000.0)
    deletes = [op for op in effects.ops if isinstance(op, model.DeleteMessage)]
    _eq(deletes, [model.DeleteMessage(sid, 701)])


def _check_core_reply_cleared(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved(), home="/home/jun")
    _open_session(core)
    sid = model.SessionId(SID)
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="go")])], 1000.0)
    core.handle([model.TranscriptSeen(((sid, ("In between",)),))], 1000.0)
    core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="Final.")])], 1000.0)
    _eq(core.last_replies.get(sid), "Final.")
    core.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="exit")])], 1000.0)
    _eq(core.last_replies.get(sid), None)
    _eq(core.progress.get(sid), None)


def _check_queue_inputs_order(tmp: Path) -> None:
    import __main__ as entry
    path = tmp / "ordered.jsonl"
    path.write_bytes(b"")
    tails = transcript.Tails()
    paths = {"s": str(path)}
    tails.watch(paths)
    _append(path, _said("fresh") + _tool_use())
    batch = model.SpoolBatch((), model.Cursor(1, 0), 0, True)
    pending = [model.MetaSeen({})]
    entry._queue_inputs(pending, batch, tails, paths)
    _eq([type(msg) for msg in pending], [model.MetaSeen, model.SpoolBatch, model.TranscriptSeen])
    _eq(pending[2].entries, (("s", ("fresh",)),))


def _check_link_previews_off() -> None:
    post = model.MessagePost(("a", "b"), True, True, model.Priority.REPLY, 7)
    ops = [model.PostMessage(model.SessionId(SID), 42, 1, post),
           model.SendNote(SID, 42, 1, "n", True, model.Priority.NOTICE),
           model.EditStatus(model.SessionId(SID), 42, 9, "s"),
           model.PostStatus(model.SessionId(SID), 42, "s")]
    calls = [call for op in ops for call in telegram.calls_for(op, -1001, model.Ok(42, 9))]
    _eq([(method, params.get("link_preview_options")) for method, params in calls],
        [("sendMessage", {"is_disabled": True})] * 3 + [("editMessageText", {"is_disabled": True}),
                                                        ("sendMessage", {"is_disabled": True}),
                                                        ("pinChatMessage", None)])
    _eq(telegram.calls_for(model.DeleteMessage(model.SessionId(SID), 700), CHAT),
        (("deleteMessage", {"chat_id": CHAT, "message_id": 700}),))


def _check_core_reply_and_echo(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log, home="/home/jun")
    _open_session(core)
    sid = model.SessionId(SID)

    effects = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="hello")])], 1000.0)
    messages = _messages(effects)
    _eq(len(messages), 1)
    echo = messages[0]
    _eq((echo.thread, echo.post.parts, echo.post.silent, echo.post.html, echo.post.priority),
        (42, tuple(conversation.echo_parts("hello")), True, True, model.Priority.REPLY))
    core.handle([_accept(echo)], 1000.0)

    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="**PONG-A**")])],
                          1000.0)
    messages = _messages(effects)
    _eq(len(messages), 1)
    reply = messages[0]
    _eq((reply.thread, reply.post.parts, reply.post.silent, reply.post.html, reply.post.priority),
        (42, ("<b>PONG-A</b>",), False, True, model.Priority.REPLY))
    core.handle([_accept(reply)], 1000.0)

    names = _names(log)
    _eq("tg message post 41503308 thread=42 parts=1 silent" in names, True)
    _eq("tg message post 41503308 thread=42 parts=1" in names, True)
    if any("PONG-A" in repr(fields) for _, fields in log.events) or "PONG-A" in " ".join(names):
        raise AssertionError("reply text reached the log")
    if "hello" in " ".join(names):
        raise AssertionError("prompt text reached the log")

    # A repeated Stop at done posts nothing.
    _eq(_messages(core.handle([_batch([_hook("Stop", SID, pane="%1",
                                              last_assistant_message="**PONG-A**")])], 1000.0)), [])


def _check_core_one_liners(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)

    def feed(kind: str, **fields):
        effects = core.handle([_batch([_hook(kind, SID, pane="%1", **fields)])], 1000.0)
        messages = _messages(effects)
        for message in messages:
            core.handle([_accept(message)], 1000.0)
        return messages

    idle = feed("Notification", notification_type="idle_prompt", message="Claude is waiting")
    _eq([(m.post.parts, m.post.silent, m.post.html, m.post.priority) for m in idle],
        [(("⏳ Waiting for your input",), False, False, model.Priority.NOTICE)])
    permission = feed("Notification", notification_type="permission_prompt", message="needs permission")
    _eq([m.post.parts for m in permission], [("🔐 Waiting for permission",)])
    _eq(feed("Notification", notification_type="other", message="x"), [])

    failure = feed("StopFailure", error="rate_limit")
    _eq([(m.post.parts, m.post.silent) for m in failure],
        [(("⚠️ Error: rate_limit",), False)])

    started = feed("PreCompact", trigger="manual")
    _eq([(m.post.parts, m.post.silent) for m in started],
        [(("🗜 Compacting the conversation",), True)])
    # A doubled compaction start has no phase change, so it posts nothing.
    _eq(feed("PreCompact", trigger="manual"), [])
    ended = feed("PostCompact", trigger="manual")
    _eq([(m.post.parts, m.post.silent) for m in ended],
        [(("✅ Compaction finished",), True)])
    _eq(feed("PostCompact", trigger="manual"), [])

    # A reply already says the session waits: its idle notification adds nothing, until a new turn
    # that ends without a reply (an interrupt) gets one line, at most once.
    quiet = core_module.Core.start(store.Saved())
    _open_session(quiet)

    def feed_quiet(kind: str, **fields):
        effects = quiet.handle([_batch([_hook(kind, SID, pane="%1", **fields)])], 1000.0)
        messages = _messages(effects)
        for message in messages:
            quiet.handle([_accept(message)], 1000.0)
        return messages

    feed_quiet("UserPromptSubmit", prompt="start a turn")
    replied = feed_quiet("Stop", last_assistant_message="done")
    _eq([m.post.parts for m in replied], [("done",)])
    _eq(feed_quiet("Notification", notification_type="idle_prompt", message="waiting"), [])
    _eq(feed_quiet("Notification", notification_type="idle_prompt", message="waiting"), [])
    feed_quiet("UserPromptSubmit", prompt="interrupted")
    once = feed_quiet("Notification", notification_type="idle_prompt", message="waiting")
    _eq([m.post.parts for m in once], [("⏳ Waiting for your input",)])
    _eq(feed_quiet("Notification", notification_type="idle_prompt", message="waiting"), [])


def _check_core_echo_skip(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log)
    _open_session(core)
    sid = model.SessionId(SID)

    core.remember_prompt("hello", sid, 1000.0, 7)
    effects = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="hello")])], 1000.0)
    _eq(_messages(effects), [])
    _eq("tg echo skipped 41503308" in _names(log), True)

    core.remember_prompt("hello", sid, 1000.0, 7)
    effects = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="hello")])], 1121.0)
    _eq([m.post.parts for m in _messages(effects)], [tuple(conversation.echo_parts("hello"))])

    core.remember_prompt("one\ntwo", sid, 2000.0, 8)
    wrapped = '\n\n<pasted_content id="7b2c">\none\ntwo\n</pasted_content>'
    _eq(_messages(core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt=wrapped)])], 2000.0)), [])

    _eq(_messages(core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1",
                                              prompt="<system-reminder>injected</system-reminder>")])], 2000.0)), [])


def _check_core_messages_wait(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    effects = core.handle([_batch([_hook("SessionStart", SID, pane="%1"),
                                   _hook("UserPromptSubmit", SID, pane="%1", prompt="early")])], 1000.0)
    _eq([type(op) for op in effects.ops], [model.CreateTopic])
    create = effects.ops[0]

    effects = core.handle([_accept(create, thread=42)], 1000.0)
    _eq([type(op) for op in effects.ops], [model.PostOpening])
    _eq(_messages(effects), [])

    opening = effects.ops[0]
    effects = core.handle([_accept(opening, message_id=499)], 1000.0)
    _eq([type(op) for op in effects.ops], [model.PostStatus])
    _eq(_messages(effects), [])

    status = effects.ops[0]
    effects = core.handle([_accept(status, message_id=500)], 1000.0)
    messages = _messages(effects)
    _eq([(m.thread, m.post.parts) for m in messages], [(42, tuple(conversation.echo_parts("early")))])


def _sent_in_outbox_order(core, effects, hooks_before_create: list, hooks_after_create: list) -> list[str]:
    """Plays Telegram the way the Sender does: the queued op with the leading (priority, seq) is
    sent and confirmed next, so a close queued at its lifecycle tier would overtake a status."""
    queue = list(effects.ops)
    for hook in hooks_before_create:
        queue.extend(core.handle([_batch([hook])], 1000.0).ops)
    sent: list[str] = []
    pending_hooks = list(hooks_after_create)
    while queue:
        op = min(queue, key=lambda queued: (topics.priority(queued), queue.index(queued)))
        queue.remove(op)
        if isinstance(op, model.CreateTopic):
            result = _accept(op, thread=42)
        elif isinstance(op, model.PostOpening):
            result = _accept(op, message_id=499)
        elif isinstance(op, model.PostStatus):
            result = _accept(op, message_id=500)
        else:
            result = _accept(op)
        sent.append(type(op).__name__ if not isinstance(op, model.PostMessage) else
                    ("echo" if op.post.silent else "reply"))
        queue.extend(core.handle([result], 1000.0).ops)
        for hook in pending_hooks:
            queue.extend(core.handle([_batch([hook])], 1000.0).ops)
        pending_hooks = []
    return sent


def _check_core_end_after_reply(tmp: Path) -> None:
    sid = model.SessionId(SID)
    turn = [_hook("UserPromptSubmit", SID, pane="%1", prompt="Reply PONG"),
            _hook("Stop", SID, pane="%1", last_assistant_message="PONG"),
            _hook("SessionEnd", SID, pane="%1", reason="exit")]
    want = ["CreateTopic", "PostOpening", "PostStatus", "echo", "reply", "CloseTopic"]
    for before, after in ((turn, []), ([], turn), (turn[:1], turn[1:])):
        log = _CaptureLog()
        core = core_module.Core.start(store.Saved(), log=log)
        start = core.handle([_batch([_hook("SessionStart", SID, pane="%1")])], 1000.0)
        _eq(_sent_in_outbox_order(core, start, before, after), want)
        _eq(core.messages, {})
        _eq(core.topics[sid].closed, model.CloseReason.ENDED)
        _eq([name for name in _names(log) if "skipped" in name], [])


def _check_close_waits_diff() -> None:
    sid = model.SessionId(SID)
    ended = model.TopicView(sid, "t", model.CloseReason.ENDED, "ended", opening=topics.opening(None, None, None, ""))
    close = model.CloseTopic(sid, 42, model.CloseReason.ENDED)
    owed_opening = model.TopicRecord(42, "t", opening=model.OpeningOwed())
    _eq(topics.diff({sid: ended}, {sid: owed_opening}, frozenset()), [model.PostOpening(sid, 42, "Claude Code", False)])
    no_status = model.TopicRecord(42, "t")
    _eq(topics.diff({sid: ended}, {sid: no_status}, frozenset()), [model.PostStatus(sid, 42, "ended")])
    settled = model.TopicRecord(42, "t", 5, "done", opening=model.OpeningAwaitingFill(4))
    _eq(topics.diff({sid: ended}, {sid: settled}, frozenset(), frozenset({sid})), [])
    _eq(topics.diff({sid: ended}, {sid: settled}, frozenset()), [close])
    _eq(topics.diff({sid: ended}, {}, frozenset(), frozenset({sid})), [model.CreateTopic(sid, "t")])
    _eq(topics.diff({sid: ended}, {}, frozenset()), [])


def _check_core_message_closed(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log)
    _open_session(core)
    effects = core.handle([_batch([_notify(SID, archive=True)])], 1000.0)
    _accept_all(core, effects, 1000.0)
    effects = core.handle([_batch([_hook("Notification", SID, pane="%1", notification_type="idle_prompt",
                                         message="waiting")])], 1000.0)
    _eq([(m.thread, m.post.parts) for m in _messages(effects)], [(42, ("⏳ Waiting for your input",))])

    effects = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="back")])], 1000.0)
    reopen = next(op for op in effects.ops if isinstance(op, model.ReopenTopic))
    _eq(len([m for m in _messages(effects) if m.post.silent]), 0)
    effects = core.handle([_accept(reopen)], 1000.0)
    _eq([m.post.parts for m in _messages(effects) if m.post.silent], [tuple(conversation.echo_parts("back"))])
    _eq([name for name in _names(log) if "skipped" in name], [])


def _check_core_message_requeue(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log)
    _open_session(core)
    sid = model.SessionId(SID)

    effects = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="first")])], 1000.0)
    echo = _messages(effects)[0]
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="second")])], 1000.0)
    reply = _messages(effects)[0]

    gone = core.handle([model.OpResult(echo, model.ThreadGone(42, 1006), None)], 1000.0)
    _eq(sid in core.topics, False)
    _eq("tg message requeued 41503308" in _names(log), True)
    _eq(sorted(core.messages), [echo.message, reply.message])

    recreate = next(op for op in gone.ops if isinstance(op, model.CreateTopic))
    effects = core.handle([_accept(recreate, thread=56)], 1000.0)
    opening = next(op for op in effects.ops if isinstance(op, model.PostOpening))
    effects = core.handle([_accept(opening, message_id=201)], 1000.0)
    status = next(op for op in effects.ops if isinstance(op, model.PostStatus))
    effects = core.handle([_accept(status, message_id=202)], 1000.0)

    resent = _messages(effects)
    _eq([(m.thread, m.post.parts) for m in resent],
        [(56, tuple(conversation.echo_parts("first"))), (56, ("second",))])
    _eq([m.message for m in resent], sorted([echo.message, reply.message]))

    # A gone answer that names the old thread keeps the recreated topic.
    stale = model.PostMessage(sid, 42, reply.message, reply.post)
    core.handle([model.OpResult(stale, model.ThreadGone(42, 1007), None)], 1000.0)
    _eq(core.topics[sid].thread_id, 56)


def _check_core_stale_status(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    sid = model.SessionId(SID)
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="hi")])], 1000.0)
    edit = next(op for op in effects.ops if isinstance(op, model.EditStatus))
    # Replace the topic before the old status edit fails.
    gone = core.handle([model.OpResult(edit, model.ThreadGone(42), None)], 1000.0)
    recreate = next(op for op in gone.ops if isinstance(op, model.CreateTopic))
    core.handle([_accept(recreate, thread=56)], 1000.0)
    # An edit of the old thread's status must not probe the topic that replaced it.
    effects = core.handle([model.OpResult(model.EditStatus(sid, 42, 500, "x"),
                                          model.Refused("message to edit not found"), None)], 1000.0)
    _eq(any(isinstance(op, model.ProbeTopic) for op in effects.ops), False)
    _eq(core.topics[sid].thread_id, 56)


def _check_sender_stray(tmp: Path) -> None:
    post = model.MessagePost(("quoted prompt",), True, False, model.Priority.REPLY)
    op = model.PostMessage(model.SessionId(SID), 42, 1, post)

    log = _CaptureLog()
    api = _ScriptedApi([(model.ThreadGone(42, 302), None), (model.Ok(), {"ok": True})])
    sender = telegram.Sender(api, _cfg(), queue.Queue(), queue.Queue(), log)
    sender._outbox.put(op, 0.0)
    entry, _ = sender._outbox.next_due(0.0)
    result = sender._deliver(entry)
    _eq(isinstance(result.result, model.ThreadGone), True)
    _eq((result.result.misrouted, result.result.message_id), (42, 302))
    strays = [pending.op for pending in sender._outbox.pending.values()
              if isinstance(pending.op, model.DeleteStray)]
    _eq(len(strays), 1)
    _eq((strays[0].chat_id, strays[0].message_id, strays[0].sid8), (CHAT, 302, SID[:8]))
    _eq(telegram.calls_for(strays[0], CHAT),
        (("deleteMessage", {"chat_id": CHAT, "message_id": 302}),))
    _eq(topics.priority(strays[0]), model.Priority.ASK)

    stray_entry = next(iter(sender._outbox.pending.values()))
    _eq(sender._deliver(stray_entry), None)
    _eq("tg stray deleted 41503308 message=302" in _names(log), True)

    refused = _CaptureLog()
    api = _ScriptedApi([(model.Refused("Bad Request: message can't be deleted"), None)])
    sender = telegram.Sender(api, _cfg(), queue.Queue(), queue.Queue(), refused)
    sender._outbox.put(model.DeleteStray(CHAT, 303, SID[:8]), 0.0)
    entry, _ = sender._outbox.next_due(0.0)
    sender._deliver(entry)
    _eq("tg stray delete failed 41503308 reason=refused" in _names(refused), True)


def _check_outbox_unpaced_answer() -> None:
    sid = model.SessionId(SID)
    box = telegram.Outbox()
    edit = model.EditAsk(sid, 600, 1, None, ())
    box.put(edit, 0.0)
    entry, _ = box.next_due(0.0)
    box.record_call(0.0, None, topics.paced(entry.op))
    box.succeeded(entry)
    box.put(model.EditAsk(sid, 600, 1, None, (), 1), 0.2)
    box.put(model.AnswerPress("cb1", ""), 0.2)
    entry, _ = box.next_due(0.2)
    _eq(entry.op, model.AnswerPress("cb1", ""))
    box.record_call(0.2, None, topics.paced(entry.op))
    box.succeeded(entry)
    entry, wait = box.next_due(0.3)
    _eq((entry, round(wait, 3)), (None, 0.7))
    _eq(box.next_due(1.0)[0].op, model.EditAsk(sid, 600, 1, None, (), 1))
    _eq(len(box.sent_at), 1)


def _check_outbox_answer_unbudgeted() -> None:
    sid = model.SessionId(SID)
    box = telegram.Outbox()
    for index in range(telegram.BUDGET_OPS):
        box.record_call(float(index), None)
    edit = model.EditAsk(sid, 600, 7, "Answered", ())
    box.put(edit, 30.0)
    box.put(model.AnswerPress("cb7", ""), 30.0)
    entry, _ = box.next_due(30.0)
    _eq(entry.op, model.AnswerPress("cb7", ""))
    box.record_call(30.0, None, topics.paced(entry.op))
    box.succeeded(entry)
    _eq(box.next_due(30.0), (None, telegram.BUDGET_WINDOW_S - 30.0))

    # Answers alone never fill the window, so a chat write still goes after any number of them.
    box = telegram.Outbox()
    for index in range(2 * telegram.BUDGET_OPS):
        box.record_call(index * 0.1, None, paced=False)
    box.put(_outbox_note(1), 5.0)
    _eq(type(box.next_due(5.0)[0].op), model.SendNote)


def _check_sender_answer_retry_after() -> None:
    clock = _Clock(0.0)
    saved = telegram.time
    telegram.time = clock
    try:
        api = _ScriptedApi([(model.RetryAfter(3.0), None), (model.Ok(), None), (model.Ok(None, 501), None)])
        sender = telegram.Sender(api, _cfg(), queue.Queue(), queue.Queue())
        answer = model.AnswerPress("cb7", "Hanoi")
        note = _outbox_note(1)
        sender._outbox.put(answer, 0.0)
        sender._outbox.put(note, 0.0)
        _eq(sender._deliver(sender._outbox.next_due(0.0)[0]), None)
        _eq(sender._outbox.next_due(1.0), (None, 2.0))
        clock.now = 3.0
        first = sender._deliver(sender._outbox.next_due(3.0)[0])
        second = sender._deliver(sender._outbox.next_due(3.0)[0])
        _eq((first.op, type(first.result), second.op, type(second.result)), (answer, model.Ok, note, model.Ok))
        _eq([method for method, _ in api.calls], ["answerCallbackQuery", "answerCallbackQuery", "sendMessage"])
    finally:
        telegram.time = saved


def _drain(box: telegram.Outbox, at: float) -> list:
    """Every op the outbox sends from `at`, each accepted, a gap apart."""
    sent = []
    while box.pending:
        entry, wait = box.next_due(at)
        if entry is None:
            at += max(wait, 0.1)
            continue
        sent.append(entry.op)
        box.record_call(at, topics.status_topic(entry.op), topics.paced(entry.op))
        box.succeeded(entry)
    return sent


def _check_outbox_topic_order() -> None:
    sid = model.SessionId(SID)
    echo = model.PostMessage(sid, 42, 1, model.MessagePost(("echo",), True, True, model.Priority.REPLY))
    ask = model.PostAsk(sid, 42, 8, "ask", ())
    other = model.PostAsk(model.SessionId("77777777-aaaa-bbbb"), 43, 9, "ask", ())
    edit = model.EditAsk(sid, 600, 7, "Answered", ())
    box = telegram.Outbox()
    for op in (echo, ask, other, edit):
        box.put(op, 0.0)
    _eq(_drain(box, 0.0), [other, edit, echo, ask])

    # The echo waiting on backoff holds its topic's ask; the other topic's ask still goes.
    box = telegram.Outbox()
    for op in (echo, ask, other):
        box.put(op, 0.0)
    box.pending[topics.op_key(echo)].not_before = 30.0
    entry, _ = box.next_due(0.0)
    _eq(entry.op, other)
    box.record_call(0.0, None)
    _eq(box.next_due(5.0)[0], None)
    _eq(_drain(box, 30.0), [echo, ask])

    progress = model.PostMessage(sid, 42, 1, model.MessagePost(("p",), True, True, model.Priority.PROGRESS))
    other_reply = model.PostMessage(model.SessionId("77777777-aaaa-bbbb"), 43, 2,
                                    model.MessagePost(("o",), False, True, model.Priority.REPLY))
    reply = model.PostMessage(sid, 42, 3, model.MessagePost(("r",), False, True, model.Priority.REPLY))
    box = telegram.Outbox()
    for op in (progress, other_reply, reply):
        box.put(op, 0.0)
    _eq(_drain(box, 0.0), [other_reply, progress, reply])

    # With room for one more call, the answer takes it ahead of its topic's queued block.
    box = telegram.Outbox()
    for _ in range(box.budget - telegram.ASK_RESERVE - 1):
        box.record_call(0.0, None)
    box.put(progress, 0.0)
    box.put(reply, 0.0)
    _eq(_drain(box, 1.1), [reply, progress])


def _check_outbox_ask_order() -> None:
    sid = model.SessionId(SID)
    progress = model.PostMessage(sid, 42, 1, model.MessagePost(("p",), True, True, model.Priority.PROGRESS))
    echo = model.PostMessage(sid, 42, 2, model.MessagePost(("echo",), True, True, model.Priority.REPLY))
    ask = model.PostAsk(sid, 42, 8, "ask", ())
    box = telegram.Outbox()
    for op in (progress, ask):
        box.put(op, 0.0)
    _eq(_drain(box, 0.0), [ask, progress])

    box = telegram.Outbox()
    for op in (echo, progress, ask):
        box.put(op, 0.0)
    _eq(_drain(box, 0.0), [echo, ask, progress])

    opening = model.PostOpening(sid, 42, "opening", True)
    status = model.PostStatus(sid, 42, "status")
    reply = model.PostMessage(sid, 42, 3, model.MessagePost(("r",), False, True, model.Priority.REPLY))
    box = telegram.Outbox()
    for op in (opening, status, reply):
        box.put(op, 0.0)
    _eq(_drain(box, 0.0), [opening, status, reply])


def _check_outbox_backoff_out_of_turn() -> None:
    sid = model.SessionId(SID)
    progress = model.PostMessage(sid, 42, 1, model.MessagePost(("p",), True, True, model.Priority.PROGRESS))
    reply = model.PostMessage(sid, 42, 2, model.MessagePost(("r",), False, True, model.Priority.REPLY))
    other = model.PostMessage(model.SessionId("77777777-aaaa-bbbb"), 43, 3,
                              model.MessagePost(("o",), False, True, model.Priority.REPLY))
    box = telegram.Outbox()
    for op in (progress, reply, other):
        box.put(op, 0.0)
    box.pending[topics.op_key(reply)].not_before = 30.0
    _eq(_drain(box, 0.0), [other, progress, reply])


def _check_outbox_split_progress() -> None:
    sid = model.SessionId(SID)
    split = model.PostMessage(sid, 42, 1, model.MessagePost(("p1", "p2", "p3"), True, True, model.Priority.PROGRESS))
    reply = model.PostMessage(sid, 42, 2, model.MessagePost(("r",), False, True, model.Priority.REPLY))
    box = telegram.Outbox()
    for _ in range(box.budget - telegram.ASK_RESERVE - 4):
        box.record_call(0.0, None)
    box.put(split, 0.0)
    entry, _ = box.next_due(1.1)
    box.record_call(1.1, None)
    box.requeue(entry, 1.1, 1, 0)
    box.put(reply, 1.1)
    _eq(_drain(box, 2.2), [split, reply])


def _check_answer_backoff_holds_nothing() -> None:
    sid = model.SessionId(SID)
    box = telegram.Outbox()
    box.put(model.AnswerPress("cb7", ""), 0.0)
    box.pending[("press", "cb7")].not_before = 1.0
    edit = model.EditAsk(sid, 600, 7, "Answered", ())
    box.put(edit, 0.0)
    _eq(box.next_due(0.0)[0].op, edit)


def _check_sender_answer_tries() -> None:
    clock = _Clock(0.0)
    saved = telegram.time
    telegram.time = clock
    try:
        api = _ScriptedApi([(model.NetworkDown(), None)] * 4 + [(model.Ok(), None)])
        inbox = queue.Queue()
        sender = telegram.Sender(api, _cfg(), queue.Queue(), inbox)
        answer = model.AnswerPress("cb7", "Hanoi")
        sender._outbox.put(answer, 0.0)
        _eq(sender._deliver(sender._outbox.next_due(0.0)[0]), None)
        clock.now = 1.0
        result = sender._deliver(sender._outbox.next_due(1.0)[0])
        _eq((result.op, result.result, sender._outbox.pending), (answer, model.NetworkDown(), {}))
        _eq(api.timeouts, [telegram.ANSWER_TIMEOUT_S] * 2)
        # A send keeps retrying with backoff, since dropping it would lose a message.
        note = _outbox_note(1)
        sender._outbox.put(note, 1.0)
        _eq(sender._deliver(sender._outbox.next_due(1.0)[0]), None)
        clock.now = 3.0
        _eq(sender._deliver(sender._outbox.next_due(3.0)[0]), None)
        clock.now = 5.0
        _eq(type(sender._deliver(sender._outbox.next_due(5.0)[0]).result), model.Ok)
        _eq(api.timeouts[2:], [telegram.SEND_TIMEOUT_S] * 3)
    finally:
        telegram.time = saved


def _check_outbox_tier_order() -> None:
    sid = model.SessionId(SID)
    echo = model.PostMessage(sid, 42, 1, model.MessagePost(("echo",), True, False, model.Priority.REPLY))
    reply = model.PostMessage(sid, 42, 2, model.MessagePost(("y",), False, True, model.Priority.REPLY))
    status = model.PostStatus(sid, 42, "done")
    box = telegram.Outbox()
    box.put(echo, 0.0)
    box.put(reply, 0.0)
    box.put(status, 0.0)
    order = []
    at = 0.0
    for _ in range(3):
        entry, _ = box.next_due(at)
        if entry is None:
            break
        order.append(entry.op)
        box.record_call(at, topics.status_topic(entry.op))
        box.succeeded(entry)
        at += 1.1
    _eq(order, [echo, reply, status])

    progress = model.PostMessage(sid, 42, 1, model.MessagePost(("p",), True, True, model.Priority.PROGRESS))
    other = model.PostMessage(model.SessionId("77777777-aaaa-bbbb"), 43, 2,
                              model.MessagePost(("r",), False, True, model.Priority.REPLY))
    status2 = model.PostStatus(sid, 42, "done")
    tier_box = telegram.Outbox()
    for op in (progress, other, status2):
        tier_box.put(op, 0.0)
    _eq(_drain(tier_box, 0.0), [other, progress, status2])

    # A reply waiting on backoff holds the later reply-priority op behind it.
    box = telegram.Outbox()
    blocked = model.PostMessage(sid, 42, 1, model.MessagePost(("a",), False, True, model.Priority.REPLY))
    later = model.PostMessage(sid, 42, 2, model.MessagePost(("b",), False, True, model.Priority.REPLY))
    ask = model.AnswerPress("cb", "expired")
    box.put(blocked, 0.0)
    box.pending[topics.op_key(blocked)].not_before = 50.0
    box.put(later, 0.0)
    box.put(ask, 0.0)
    entry, _ = box.next_due(0.0)
    _eq(entry.op, ask)
    entry, wait = box.next_due(0.0)
    _eq(entry, None)
    _eq(wait > 0, True)
    entry, _ = box.next_due(50.0)
    _eq(entry.op, blocked)
    entry, _ = box.next_due(51.1)
    _eq(entry.op, later)

    # A reply larger than the non-ask window spends one slot per part, so the split keeps it fitting.
    parts = tuple(str(index) for index in range(19))
    post = model.MessagePost(parts, False, True, model.Priority.REPLY)
    _eq(topics.cost(model.PostMessage(sid, 42, 3, post)), 19)


def _check_echo_parts() -> None:
    header = "<b>Your prompt</b>\n<blockquote expandable>"
    _eq(conversation.echo_parts("hello"), [header + "hello</blockquote>"])
    _eq(conversation.echo_parts("a < b & c\nd"), [header + "a &lt; b &amp; c\nd</blockquote>"])
    long = conversation.echo_parts("x" * 5000)
    _eq(len(long), 2)
    _eq(long[0].startswith(header), True)
    _eq(long[1].startswith("<blockquote expandable>"), True)
    _eq(all(part.endswith("</blockquote>") for part in long), True)
    _eq("<b>" in long[1], False)


def _check_golden_echo(root: Path) -> tuple[int, int]:
    passed = failed = 0
    for path in sorted((root / "echo").glob("*.json")):
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
            _eq(conversation.echo_parts(document["prompt"]), document["parts"])
        except Exception as err:
            failed += 1
            print(f"FAIL golden echo {path.stem} ({err})")
        else:
            passed += 1
            print(f"PASS golden echo {path.stem} ({len(document['parts'])} parts)")
    return passed, failed


def _check_golden_conversation(root: Path) -> tuple[int, int]:
    passed = failed = 0
    samples = root.parent / "hook-samples"
    for path in sorted((root / "conversation").glob("*.json")):
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
            if "steps" in document:
                _replay_conversation_turns(document["steps"])
                count = f"{len(document['steps'])} steps"
            else:
                fixture = json.loads((samples / document["sample"]).read_text(encoding="utf-8"))
                event = reducer.decode(fixture.get("body", fixture))
                _eq(_post_dicts(conversation.posts_for(event)), document["posts"])
                count = f"{len(document['posts'])} posts"
        except Exception as err:
            failed += 1
            print(f"FAIL golden conversation {path.stem} ({err})")
        else:
            passed += 1
            print(f"PASS golden conversation {path.stem} ({count})")
    return passed, failed


def _post_dicts(posts) -> list[dict]:
    return [{"parts": list(post.parts), "silent": post.silent, "html": post.html}
            | ({} if post.reply_to is None else {"reply_to": post.reply_to}) for post in posts]


def _replay_conversation_turns(steps: list) -> None:
    """Each step through core, a hook or an owner's Telegram prompt that is typed, every op answered and every
    prompt delivered, must post what the Local Machine posted. A transcript step appends to the file every `/t` path stands
    for; the tails are read before each hook and watched after it, as the main loop does."""
    with tempfile.TemporaryDirectory() as raw:
        path = os.path.join(raw, "t.jsonl")
        open(path, "wb").close()
        _replay_conversation_steps(steps, path)


def _replay_conversation_steps(steps: list, path: str) -> None:
    core = core_module.Core.start(store.Saved())
    tails = transcript.Tails()
    counter = 100
    sent = {}
    for index, step in enumerate(steps):
        if "transcript" in step:
            with open(path, "ab") as handle:
                handle.write(step["transcript"].encode("utf-8"))
        prompt = step.get("telegram_prompt")
        if prompt is not None:
            thread = next(iter(core.topics.values())).thread_id
            effects = core.handle([Update(prompt["message_id"], Text(thread, prompt["message_id"], None,
                                                                     prompt["text"]))], 1000.0)
            name = "telegram_prompt"
        else:
            seen = tails.read(core.transcripts())
            msgs = [model.TranscriptSeen(seen)] if seen else []
            body = step.get("body")
            if body is not None:
                if body.get("transcript_path") == "/t":
                    body = dict(body, transcript_path=path)
                msgs.append(_batch([model.Record(0, model.RecordKind.HOOK, model.PaneId.parse("%1"), body)]))
            effects = core.handle(msgs, 1000.0)
            tails.watch(core.transcripts())
            name = body["hook_event_name"] if body is not None else "transcript"
        got = []
        deleted = []
        for _ in range(10):
            if not effects.ops and not effects.jobs:
                break
            got += _post_dicts(message.post for message in _messages(effects))
            results = []
            for op in effects.ops:
                counter += 1
                reply = model.Ok(42 if isinstance(op, model.CreateTopic) else None,
                                 None if isinstance(op, model.CreateTopic) else counter)
                if isinstance(op, model.PostMessage):
                    sent[counter] = list(op.post.parts)
                if isinstance(op, model.DeleteMessage):
                    deleted.append(sent.get(op.message_id, []))
                results.append(model.OpResult(op, reply, reply))
            typed = [model.PromptDone(job, prompts.Outcome.DELIVERED) for job in effects.jobs
                     if isinstance(job, model.PromptJob)]
            effects = core.handle(results + typed, 1000.0)
        if got != step["posts"]:
            raise AssertionError(f"step {index} {name}: {got!r} != {step['posts']!r}")
        if deleted != step.get("deleted", []):
            raise AssertionError(f"step {index} {name} deleted: {deleted!r} != {step.get('deleted', [])!r}")


def _step_meta(step: dict) -> subagents.Meta | None:
    fields = step.get("meta")
    if not isinstance(fields, dict):
        return None
    return subagents.Meta(fields.get("type"), fields.get("description"), fields.get("parent"))


def _check_golden_subagents(root: Path) -> tuple[int, int]:
    """The Local Machine writes each step's rendered list; replaying the same steps here must match line for line."""
    passed = failed = 0
    for path in sorted((root / "subagents").glob("*.json")):
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
            agents = subagents.AgentList()
            texts = []
            for step in document["steps"]:
                kind = step.get("kind")
                meta = _step_meta(step)
                if kind == "turn":
                    agents.start_turn()
                elif kind == "call":
                    agents.call(step["type"], step.get("description"))
                elif kind == "start":
                    agents.start(step["id"], step["type"], meta)
                elif kind == "run":
                    agents.observe(step["id"],
                                   subagents.Stats(step.get("tokens"), step.get("elapsed_ms")))
                elif kind == "stop":
                    agents.stop(step["id"], step["type"],
                                subagents.Stats(step.get("tokens"), step.get("elapsed_ms")), meta)
                texts.append(agents.text())
            _eq(texts, document["texts"])
        except Exception as err:
            failed += 1
            print(f"FAIL golden subagents {path.stem} ({err})")
        else:
            passed += 1
            print(f"PASS golden subagents {path.stem} ({len(document['steps'])} steps)")
    try:
        stats = subagents.stats(str(root.parent / "fixtures" / "agent-aefa466a22bcab1ca.jsonl"))
        _eq(stats.tokens, 180666)
        _eq(stats.elapsed_ms, 1347582)
    except Exception as err:
        failed += 1
        print(f"FAIL golden subagents real transcript ({err})")
    else:
        passed += 1
        print("PASS golden subagents real transcript (180666 tokens, 1347582 ms)")
    return passed, failed


def _check_subagent_formatting(tmp: Path) -> None:
    _eq(subagents.time_text(45_000), "45s")
    _eq(subagents.time_text(1_347_582), "22m 27s")
    _eq(subagents.time_text(3_720_000), "1h 2m")
    _eq(subagents.time_text(None), None)
    _eq(subagents.tokens_text(950), "950 tokens")
    _eq(subagents.tokens_text(180_666), "180.7k tokens")
    _eq(subagents.tokens_text(1_200_000), "1.2M tokens")
    _eq(subagents.tokens_text(None), None)
    _eq(subagents.transcript_path("60fe", "/p/60fe.jsonl", "a1", None), "/p/60fe/subagents/agent-a1.jsonl")
    _eq(subagents.transcript_path("60fe", "/p/60fe.jsonl", "a1", "/explicit.jsonl"), "/explicit.jsonl")
    _eq(subagents.transcript_path("60fe", "", "a1", None), None)
    _eq(subagents.meta_path("60fe", "/p/60fe.jsonl", "a1", None), "/p/60fe/subagents/agent-a1.meta.json")
    _eq(subagents.meta("/nonexistent/agent-1.meta.json"), None)
    _eq(subagents.stats("/nonexistent/agent.jsonl"), subagents.Stats())
    agents = subagents.AgentList()
    agents.call("Explore", "find <it> & more")
    agents.start("x", "Explore")
    _eq(agents.text(), "○ Explore · find &lt;it&gt; &amp; more · running")
    agents.stop("y", "general-purpose", None)
    _eq(agents.rows[1].done, True)
    agents.start_turn()
    _eq(agents.text(), None)

    # A resumed subagent's repeat start clears the stop's numbers; a blank or nested event stays out.
    resumed = subagents.AgentList()
    resumed.call("Explore", "find it")
    resumed.start("x", "Explore")
    resumed.stop("x", "Explore", subagents.Stats(10, 1000))
    resumed.start("x", "Explore")
    _eq((resumed.rows[0].done, resumed.rows[0].stats, resumed.rows[0].description), (False, None, "find it"))
    blank = subagents.AgentList()
    blank.start("m", "", subagents.Meta("Explore", "From meta"))
    _eq(blank.text(), "○ Explore · From meta · running")
    blank.stop("ghost", "", None)
    _eq(len(blank.rows), 1)
    nested = subagents.AgentList()
    nested.call("general-purpose", "parent")
    nested.start("p", "general-purpose")
    nested.start("c", "Explore", subagents.Meta("Explore", "child", "p"))
    nested.stop("c", "Explore", None, subagents.Meta("Explore", "child", "p"))
    _eq(len(nested.rows), 1)

    # A running row shows the done row's formats; a done row keeps the stop's own figures.
    running = subagents.AgentList()
    running.call("Explore", "tick me")
    running.start("r", "Explore", transcript=str(tmp / "r.jsonl"))
    _eq(running.has_running, True)
    running.observe("r", subagents.Stats(41_200, 192_000))
    _eq(running.text(), "○ Explore · tick me · running · 3m 12s · 41.2k tokens")
    running.observe("r", subagents.Stats(50_000, 252_000))
    _eq(running.text(), "○ Explore · tick me · running · 4m 12s · 50.0k tokens")
    running.stop("r", "Explore", subagents.Stats(60_000, 300_000))
    _eq(running.has_running, False)
    running.observe("r", subagents.Stats())
    _eq(running.text(), "● Explore · tick me · done · 5m 0s · 60.0k tokens")

    live = tmp / "live-running.jsonl"
    live.write_text(
        '{"type":"user","timestamp":"2026-12-10T00:00:00.000Z"}\n'
        '{"type":"assistant","timestamp":"2026-12-10T00:00:30.000Z","message":{"usage":'
        '{"input_tokens":41000,"output_tokens":200}}}\n',
        encoding="utf-8")
    _eq(subagents.running_stats(str(live), 1_796_860_992.0), subagents.Stats(41_200, 192_000))
    _eq(subagents.running_stats("/nonexistent/agent.jsonl", 1_796_860_992.0), subagents.Stats())


def _check_core_subagent_list(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    transcript = tmp / "agent-a1.jsonl"
    transcript.write_text(
        '{"type":"user","timestamp":"2026-12-10T00:00:00.000Z"}\n'
        '{"type":"assistant","timestamp":"2026-12-10T00:00:45.000Z","message":{"usage":'
        '{"input_tokens":100,"cache_creation_input_tokens":200,"cache_read_input_tokens":300,'
        '"output_tokens":350}}}\n',
        encoding="utf-8")
    # The start derives the transcript beside the session transcript, so the tick can find it.
    running_path = tmp / SID / "subagents" / "agent-a1.jsonl"
    running_path.parent.mkdir(parents=True)
    running_path.write_text(transcript.read_text(encoding="utf-8"), encoding="utf-8")

    effects = core.handle([_batch([
        _hook("UserPromptSubmit", prompt="run one agent"),
        _hook("PreToolUse", tool_name="Agent",
              tool_input={"subagent_type": "Explore", "description": "find it"}, tool_use_id="c1"),
        _hook("SubagentStart", agent_id="a1", agent_type="Explore",
              transcript_path=str(tmp / f"{SID}.jsonl")),
    ])], 1001.0)
    posts = [op for op in effects.ops if isinstance(op, model.PostAgentList)]
    _eq(len(posts), 1)
    _eq(posts[0].text, "○ Explore · find it · running")
    _eq(topics.priority(posts[0]), model.Priority.REPLY)
    _eq(telegram.calls_for(posts[0], -100)[0][1]["disable_notification"], True)
    _eq(telegram.calls_for(posts[0], -100)[0][1]["parse_mode"], "HTML")
    for op in effects.ops:
        if not isinstance(op, model.PostAgentList):
            core.handle([_accept(op, message_id=601)], 1001.5)
    effects = core.handle([_accept(posts[0], message_id=600)], 1002.0)
    _eq([op for op in effects.ops if isinstance(op, model.PostAgentList)], [])

    # A refresh tick reads the running transcript and edits the row; the same numbers change nothing.
    tick = model.AgentTicks(((model.SessionId(SID), "a1", 950, 192_000),))
    effects = core.handle([tick], 1_796_860_992.0)
    edits = [op for op in effects.ops if isinstance(op, model.EditAgentList)]
    _eq(len(edits), 1)
    _eq(edits[0].text, "○ Explore · find it · running · 3m 12s · 950 tokens")
    _eq(edits[0].message_id, 600)
    core.handle([_accept(edits[0])], 1_796_860_992.5)
    effects = core.handle([tick], 1_796_860_992.5)
    _eq([op for op in effects.ops if isinstance(op, model.EditAgentList)], [])

    effects = core.handle([_batch([_hook("SubagentStop", agent_id="a1", agent_type="Explore",
                                         agent_transcript_path=str(transcript))])], 1003.0)
    edits = [op for op in effects.ops if isinstance(op, model.EditAgentList)]
    _eq(len(edits), 1)
    _eq(edits[0].text, "● Explore · find it · done · 45s · 950 tokens")
    _eq(edits[0].message_id, 600)
    core.handle([_accept(edits[0])], 1003.5)

    # A stop and SessionEnd in one batch: the close waits for the list edit.
    effects = core.handle([_batch([
        _hook("PreToolUse", tool_name="Agent",
              tool_input={"subagent_type": "Explore", "description": "find it again"}, tool_use_id="c2"),
        _hook("SubagentStart", agent_id="a2", agent_type="Explore"),
    ])], 1004.0)
    for op in effects.ops:
        if isinstance(op, model.EditAgentList):
            core.handle([_accept(op)], 1005.0)
    effects = core.handle([_batch([
        _hook("SubagentStop", agent_id="a2", agent_type="Explore",
              agent_transcript_path=str(transcript)),
        _hook("SessionEnd", reason="other"),
    ])], 1006.0)
    _eq([op for op in effects.ops if isinstance(op, model.CloseTopic)], [])
    pending = [op for op in effects.ops if isinstance(op, model.EditAgentList)]
    _eq(len(pending), 1)
    effects = core.handle([_accept(pending[0])], 1007.0)
    _eq(len([op for op in effects.ops if isinstance(op, model.CloseTopic)]), 1)

    # A SubagentStart that carries no agent_type reads the meta file beside the transcript.
    fresh = core_module.Core.start(store.Saved())
    _open_session(fresh)
    base = tmp / "meta" / f"{SID}.jsonl"
    meta_file = tmp / "meta" / SID / "subagents" / "agent-m1.meta.json"
    meta_file.parent.mkdir(parents=True)
    meta_file.write_text(json.dumps({"agentType": "Explore", "description": "From the meta file"}),
                         encoding="utf-8")
    effects = fresh.handle([_batch([
        _hook("UserPromptSubmit", prompt="one more"),
        _hook("SubagentStart", agent_id="m1", agent_type="", transcript_path=str(base)),
    ])], 1010.0)
    posts = [op.text for op in effects.ops if isinstance(op, model.PostAgentList)]
    _eq(posts, ["○ Explore · From the meta file · running"])


def _check_core_agent_turns(tmp: Path) -> None:
    """A turn's list outlives its turn while a row runs, and one session keeps only its last lists."""
    core = core_module.Core.start(store.Saved())
    _open_session(core)

    def turn(number: int):
        effects = core.handle([_batch([
            _hook("UserPromptSubmit", prompt=f"turn {number}"),
            _hook("PreToolUse", tool_name="Agent",
                  tool_input={"subagent_type": "Explore", "description": f"run {number}"},
                  tool_use_id=f"c{number}"),
            _hook("SubagentStart", agent_id=f"t{number}", agent_type="Explore"),
        ])], 1100.0 + number)
        posts = [op for op in effects.ops if isinstance(op, model.PostAgentList)]
        for op in posts:
            core.handle([_accept(op, message_id=600 + number)], 1100.5 + number)
        return posts

    first = turn(1)
    _eq(len(first), 1)
    second = turn(2)
    _eq(len(second), 1)
    _eq(second[0].list_id != first[0].list_id, True)
    _eq(second[0].text, "○ Explore · run 2 · running")

    # Turn 1's agent stopping edits turn 1's message, not the newer turn's list.
    effects = core.handle([_batch([_hook("SubagentStop", agent_id="t1", agent_type="Explore",
                                         agent_transcript_path=str(tmp / "absent.jsonl"))])], 1103.0)
    edits = [op for op in effects.ops if isinstance(op, model.EditAgentList)]
    _eq(len(edits), 1)
    _eq((edits[0].message_id, edits[0].list_id), (601, first[0].list_id))
    core.handle([_accept(edits[0])], 1103.5)

    # Six running lists exceed the cap, so the oldest running list is dropped and its agent's late
    # stop lands in the newest list instead of editing a message that was dropped.
    for number in range(3, 8):
        _eq(len(turn(number)), 1)
    effects = core.handle([_batch([_hook("SubagentStop", agent_id="t2", agent_type="Explore",
                                         agent_transcript_path=str(tmp / "absent.jsonl"))])], 1110.0)
    edits = [op for op in effects.ops if isinstance(op, model.EditAgentList)]
    _eq(len(edits), 1)
    _eq(edits[0].message_id, 607)


class _AvatarApi:
    def __init__(self, result=None):
        self.calls = []
        self.result = result if result is not None else model.Ok()

    def call_multipart(self, method, fields, files, timeout):
        self.calls.append((method, dict(fields), {k: (v[0], v[1], len(v[2])) for k, v in files.items()}))
        return self.result


class _AvatarLog:
    def __init__(self):
        self.lines = []

    def event(self, name, **fields):
        self.lines.append((name, fields))


def _check_avatar(tmp: Path) -> None:
    saved = store.Saved(bot_id=7)
    api = _AvatarApi()
    log = _AvatarLog()
    _eq(avatar.ensure(api, saved, log), True)
    _eq(len(api.calls), 1)
    method, fields, files = api.calls[0]
    _eq(method, "setMyProfilePhoto")
    _eq(list(fields), ["photo"])
    _eq(json.loads(fields["photo"]),
        {"type": "animated", "animation": "attach://anim", "main_frame_timestamp": 3.5})
    _eq(list(files), ["anim"])
    _eq(files["anim"][1], "video/mp4")
    _eq(files["anim"][2] > 0, True)
    _eq(saved.avatar_hash, avatar.digest(avatar.load()))
    _eq(log.lines[-1][0], "avatar set")

    _eq(avatar.ensure(api, saved, log), False)
    _eq(len(api.calls), 1)

    store.bind_bot(saved, 8)
    _eq(saved.avatar_hash, "")
    _eq(avatar.ensure(api, saved, log), True)
    _eq(len(api.calls), 2)

    refused = store.Saved(bot_id=7)
    failing = _AvatarApi(model.Refused("PHOTO_INVALID", 400))
    _eq(avatar.ensure(failing, refused, log), False)
    _eq(refused.avatar_hash, "")
    _eq(log.lines[-1], ("avatar failed", {"code": 400}))

    state_path = tmp / "avatar-state.json"
    store.save_state(state_path, saved)
    _eq(store.load_state(state_path).avatar_hash, saved.avatar_hash)


def _check_state_topics(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    effects = core.handle([_batch([_notify(SID, rename="kubespray")])], 1000.0)
    _accept_all(core, effects, 1000.0)
    core.handle([model.PanesSeen(True, (model.PaneId.parse("%1"),))], 1000.0)
    effects = core.handle([_batch([_notify(SID, archive=True)])], 1000.0)
    _accept_all(core, effects, 1000.0)
    core.handle([model.Update(1, model.Text(42, 10, None, "hi"))], 1000.0)
    path = tmp / "topics-state.json"
    store.save_state(path, core.snapshot())
    again = core_module.Core.start(store.load_state(path))
    _eq(again.topics, core.topics)
    _eq(again.notes, core.notes)
    session = again.sessions[model.SessionId(SID)]
    _eq(session.name, "kubespray")
    _eq(session.archived, True)
    _eq(session.pane, model.PaneId.parse("%1"))
    _eq(again.topics[model.SessionId(SID)].opening, model.OpeningAwaitingFill(499))
    core.handle([model.PanesSeen(True, ())], 1000.0)
    store.save_state(path, core.snapshot())
    killed = core_module.Core.start(store.load_state(path))
    _eq(killed.sessions[model.SessionId(SID)].pane_gone, True)


class _Clock:
    def __init__(self, now: float = 0.0) -> None:
        self.now = now

    def time(self) -> float:
        return self.now


class _ScriptedApi:
    def __init__(self, script) -> None:
        self.script = list(script)
        self.calls = []
        self.timeouts = []

    def call(self, method: str, params: dict, timeout: float):
        self.calls.append((method, params))
        self.timeouts.append(timeout)
        return self.script.pop(0)


def _outbox_note(index: int, priority: model.Priority = model.Priority.NOTICE) -> model.SendNote:
    return model.SendNote(None, None, index, "n", True, priority)


def _check_outbox_merge() -> None:
    box = telegram.Outbox()
    box.put(model.PostStatus(model.SessionId(SID), 7, "one"), 0.0)
    box.put(model.PostStatus(model.SessionId(SID), 7, "two"), 0.0)
    entry, _ = box.next_due(0.0)
    _eq(entry.op.text, "two")


def _check_outbox_priority() -> None:
    box = telegram.Outbox()
    box.put(model.EditStatus(model.SessionId(SID), 7, 5, "e"), 0.0)
    box.put(_outbox_note(1), 0.0)
    entry, _ = box.next_due(0.0)
    _eq(type(entry.op), model.SendNote)


def _check_outbox_budget() -> None:
    box = telegram.Outbox()
    now = 0.0
    for index in range(19):
        box.put(_outbox_note(index), now)
        entry, _ = box.next_due(now)
        _eq(type(entry.op), model.SendNote)
        box.record_call(now, telegram.topics.status_topic(entry.op))
        now += 1.0
    box.put(_outbox_note(100), now)
    entry, _ = box.next_due(now)
    _eq(entry, None)
    box.put(model.AnswerPress("cb", "expired"), now)
    entry, _ = box.next_due(now)
    _eq(type(entry.op), model.AnswerPress)


def _check_outbox_gap() -> None:
    box = telegram.Outbox()
    box.put(_outbox_note(1), 0.0)
    entry, _ = box.next_due(0.0)
    box.record_call(0.0, None)
    box.put(_outbox_note(2), 0.5)
    entry, wait = box.next_due(0.5)
    _eq(entry, None)
    _eq(round(wait, 6), 0.5)
    entry, _ = box.next_due(1.0)
    _eq(type(entry.op), model.SendNote)


def _check_outbox_status_floor() -> None:
    box = telegram.Outbox()
    sid = model.SessionId(SID)
    box.put(model.PostStatus(sid, 7, "a"), 0.0)
    entry, _ = box.next_due(0.0)
    box.record_call(0.0, telegram.topics.status_topic(entry.op))
    box.put(model.EditStatus(sid, 7, 5, "b"), 1.0)
    entry, wait = box.next_due(1.0)
    _eq(entry, None)
    if not 19.0 <= wait <= 20.0:
        raise AssertionError(f"wait {wait} outside the floor")
    entry, _ = box.next_due(20.0)
    _eq(type(entry.op), model.EditStatus)


def _check_outbox_rate_limit() -> None:
    clock = _Clock(0.0)
    saved = telegram.time
    telegram.time = clock
    try:
        api = _ScriptedApi([(model.Ok(None, 500), {"message_id": 500}),
                            (model.RetryAfter(5.0), None),
                            (model.Ok(None, None), None)])
        sender = telegram.Sender(api, _cfg(), queue.Queue(), queue.Queue())
        op = model.PostStatus(model.SessionId(SID), 7, "status")
        sender._outbox.put(op, 0.0)
        entry, _ = sender._outbox.next_due(0.0)
        _eq(sender._deliver(entry), None)
        pending = sender._outbox.pending[topics.op_key(op)]
        _eq(pending.from_index, 1)
        _eq(pending.reply.message_id, 500)
        _eq([method for method, _ in api.calls], ["sendMessage", "pinChatMessage"])
        clock.now = 20.0
        entry, _ = sender._outbox.next_due(20.0)
        result = sender._deliver(entry)
        _eq(type(result.result), model.Ok)
        _eq(result.reply.message_id, 500)
        _eq([method for method, _ in api.calls], ["sendMessage", "pinChatMessage", "pinChatMessage"])
    finally:
        telegram.time = saved


def _check_outbox_backoff() -> None:
    clock = _Clock(0.0)
    saved = telegram.time
    telegram.time = clock
    try:
        api = _ScriptedApi([(model.NetworkDown(), None), (model.NetworkDown(), None),
                            (model.Ok(None, None), None)])
        sender = telegram.Sender(api, _cfg(), queue.Queue(), queue.Queue())
        op = _outbox_note(1)
        sender._outbox.put(op, 0.0)
        entry, _ = sender._outbox.next_due(0.0)
        _eq(sender._deliver(entry), None)
        pending = sender._outbox.pending[topics.op_key(op)]
        _eq(pending.not_before, 1.0)
        _eq(pending.attempts, 1)
        clock.now = 1.0
        entry, _ = sender._outbox.next_due(1.0)
        _eq(sender._deliver(entry), None)
        pending = sender._outbox.pending[topics.op_key(op)]
        _eq(pending.not_before, 3.0)
        _eq(pending.attempts, 2)
        clock.now = 3.0
        entry, _ = sender._outbox.next_due(3.0)
        result = sender._deliver(entry)
        _eq(type(result.result), model.Ok)
        _eq([method for method, _ in api.calls], ["sendMessage", "sendMessage", "sendMessage"])
    finally:
        telegram.time = saved


def _check_outbox_not_modified() -> None:
    clock = _Clock(0.0)
    saved = telegram.time
    telegram.time = clock
    try:
        api = _ScriptedApi([(model.NotModified(), None)])
        sender = telegram.Sender(api, _cfg(), queue.Queue(), queue.Queue())
        op = model.EditStatus(model.SessionId(SID), 7, 5, "t")
        sender._outbox.put(op, 0.0)
        entry, _ = sender._outbox.next_due(0.0)
        result = sender._deliver(entry)
        _eq(type(result.result), model.NotModified)
        _eq(sender._outbox.pending, {})
    finally:
        telegram.time = saved


def _check_meta(tmp: Path) -> None:
    _eq(store.DEFAULT_ICON_COLOR, 9367192)
    directory = tmp / "meta-bridge"
    meta_dir = directory / "meta"
    meta_dir.mkdir(parents=True)
    good = {"session_id": SID, "model": "claude-opus-4-1", "effort": " XHIGH ",
            "five_hour": {"used": 40, "resets_at": 50.0}, "seven_day": {"used": 90}}
    (meta_dir / f"{SID}.json").write_text(json.dumps(good))
    (meta_dir / "wrong.json").write_text(json.dumps({"session_id": "other"}))
    (meta_dir / "bad name.json").write_text(json.dumps({"session_id": "bad name"}))
    (meta_dir / "broken.json").write_text("{")
    metas = store.read_meta(directory)
    _eq(list(metas), [model.SessionId(SID)])
    meta = metas[model.SessionId(SID)]
    _eq((meta.model, meta.effort), ("claude-opus-4-1", "xhigh"))
    _eq((meta.usage_5h, meta.reset_5h, meta.usage_7d, meta.reset_7d), (40, 50.0, 90, None))
    _eq((meta.version, meta.project_dir, meta.session_name), (None, None, None))
    started = dict(good, version=" 2.1.337 ", project_dir="/home/jun/proj", session_name=" Casual greeting ")
    (meta_dir / f"{SID}.json").write_text(json.dumps(started))
    meta = store.read_meta(directory)[model.SessionId(SID)]
    _eq((meta.version, meta.project_dir, meta.session_name), ("2.1.337", "/home/jun/proj", "Casual greeting"))
    for bad in ({"project_dir": "proj"}, {"project_dir": "/a\nb"}, {"project_dir": "/" + "p" * 1024},
                {"session_name": "two\nlines"}):
        (meta_dir / f"{SID}.json").write_text(json.dumps(dict(good, **bad)))
        meta = store.read_meta(directory)[model.SessionId(SID)]
        _eq((meta.project_dir, meta.session_name), (None, None))
    (meta_dir / f"{SID}.json").write_text(json.dumps(dict(good, version="9" * 40, session_name="s" * 200)))
    meta = store.read_meta(directory)[model.SessionId(SID)]
    _eq((len(meta.version), len(meta.session_name)), (32, 128))


def _check_core(tmp: Path) -> None:
    directory, path = _spool_dir(tmp, "core")
    good = {"hook_event_name": "UserPromptSubmit", "session_id": "sid-1", "cwd": "/c",
            "transcript_path": "/t", "prompt": "hi"}
    raw = _appended(
        _record("hook", "%1", {"hook_event_name": "Nope"}),
        _record("notify", None, {"sessionId": "sid-1"}),
        _record("hook", "%1", good),
    )
    path.write_bytes(raw)
    reader = spool.SpoolReader(directory)
    core = core_module.Core.start(store.Saved())
    core.handle([reader.read(core.cursor)], 1000.0)
    stats = core.last_stats
    _eq((stats.records, stats.hooks, stats.skipped, stats.poison), (3, 1, 0, 1))
    _eq(core.cursor.offset, len(raw))
    _eq(len(core.sessions), 1)
    session = core.sessions[model.SessionId("sid-1")]
    _eq(reducer.phase_label(session.live.phase), "thinking")
    snapshot = core.snapshot()
    _eq(list(snapshot.sessions), ["sid-1"])
    _eq(reducer.from_state(snapshot.sessions["sid-1"]), reducer.redact(session.live))


def _check_golden(root: Path) -> tuple[int, int]:
    passed = failed = 0
    for path in sorted((root / "reducer").glob("*.json")):
        steps = []
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
            steps = document["steps"]
            live = None
            for step in steps:
                body = step.get("body")
                if body is None:
                    sample = step.get("sample")
                    if not isinstance(sample, str):
                        raise AssertionError("step has neither body nor sample")
                    fixture = json.loads((root.parent / "hook-samples" / sample).read_text(encoding="utf-8"))
                    body = fixture["body"]
                event = reducer.decode(body)
                if event is None:
                    raise AssertionError("decode returned None")
                if live is None:
                    live = reducer.fresh(event)
                live, change = reducer.apply(live, event)
                expect = step["expect"]
                _eq(reducer.phase_label(live.phase), expect["phase"])
                _eq(reducer.status_label(live), expect["status"])
                _eq(change.finishes if change else False, expect["finishes"])
                _eq(reducer.running_background(live.work), expect["running"])
                _eq(reducer.task_summary(live.work), expect["tasks"])
        except Exception as err:
            failed += 1
            print(f"FAIL golden {path.stem} ({err})")
        else:
            passed += 1
            print(f"PASS golden {path.stem} ({len(steps)} steps)")
    return passed, failed


def _check_golden_html(root: Path) -> tuple[int, int]:
    passed = failed = 0
    for path in sorted((root / "html").glob("*.json")):
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
            _eq(tghtml.parts(document["markdown"]), document["parts"])
        except Exception as err:
            failed += 1
            print(f"FAIL golden html {path.stem} ({err})")
        else:
            passed += 1
            print(f"PASS golden html {path.stem} ({len(document['parts'])} parts)")
    return passed, failed


BASH_ASK = {"command": "python3 -c 'print(4201)'", "description": "Print the number 4201"}


def _ask_core(log=None):
    core = core_module.Core.start(store.Saved(), log=log)
    tokens = iter(f"tok{n:02d}" for n in range(1, 100))
    core.asks = asks.Asks(token=lambda: next(tokens))
    _open_session(core)
    return core


def _raise_ask(core, tool_input=None, tool="Bash", now: float = 1000.0, sid: str = SID, pane: str = "%1"):
    effects = core.handle([_batch([_hook("PermissionRequest", sid, pane=pane, tool_name=tool,
                                         tool_input=tool_input or BASH_ASK)])], now)
    return [op for op in effects.ops if isinstance(op, model.PostAsk)]


def _press(core, token: str, index: int, update_id: int, now: float = 1000.0):
    return core.handle([Update(update_id, Press(f"cb{update_id}", 600, "ask", token, index))], now)


def _press_replies(effects) -> list[str]:
    return [op.text for op in effects.ops if isinstance(op, model.AnswerPress)]


def _edits(effects) -> list:
    return [op for op in effects.ops if isinstance(op, model.EditAsk)]


def _labels(keyboard) -> list[list[str]]:
    return [[text for text, _ in row] for row in keyboard]


SCREEN = "5c4e3d2b1a090807"


def _see(core, ask: int = 1, screen: str | None = SCREEN, present: bool | None = True, now: float = 1000.0,
         records=(), expect: str = BASH_ASK["command"], pane: str = "%1"):
    """A probe result for the ask, taken from the inbox before the spool read that holds records."""
    job = model.ProbeJob(ask, model.PaneId(pane), expect)
    return core.handle([model.ProbeDone(job, present, screen), _batch(records)], now)


def _post_ask(core, now: float = 1000.0, message_id: int = 600, seen: bool = True, **kwargs):
    posts = _raise_ask(core, now=now, **kwargs)
    _eq(len(posts), 1)
    core.handle([_accept(posts[0], message_id=message_id)], now)
    if seen:
        _see(core, ask=posts[0].ask, now=now)
    return posts[0]


def _check_core_ask_post(tmp: Path) -> None:
    log = _CaptureLog()
    core = _ask_core(log)
    posts = _raise_ask(core)
    _eq(len(posts), 1)
    post = posts[0]
    _eq((post.thread, post.text), (42, "<b>🔐 Print the number 4201</b>\n<pre>python3 -c 'print(4201)'</pre>"))
    _eq(_labels(post.keyboard), [["Deny", "Allow Once"], ["Always Allow", "Auto Mode"]])
    _eq([data for row in post.keyboard for _, data in row], [f"ask:tok01:{i}" for i in range(4)])
    _eq(topics.priority(post), model.Priority.ASK)
    _eq(core.handle([], 1000.0).ops, ())
    calls = telegram.calls_for(post, CHAT)
    _eq([method for method, _ in calls], ["sendMessage"])
    _eq((calls[0][1]["parse_mode"], calls[0][1]["reply_markup"]["inline_keyboard"][1][1]),
        ("HTML", {"text": "Auto Mode", "callback_data": "ask:tok01:3"}))
    core.handle([_accept(post, message_id=600)], 1000.0)
    line = core.handle([_batch([_hook("Notification", SID, pane="%1", notification_type="permission_prompt",
                                      message="needs permission")])], 1000.0)
    _eq(_messages(line), [])
    if any("4201" in str(fields) for _, fields in log.events):
        raise AssertionError("request text reached the log")

    plan = _ask_core()
    _eq(_raise_ask(plan, tool="ExitPlanMode", tool_input={"plan": "x"}), [])
    line = plan.handle([_batch([_hook("Notification", SID, pane="%1", notification_type="permission_prompt",
                                      message="needs permission")])], 1000.0)
    _eq([m.post.parts for m in _messages(line)], [("🔐 Waiting for permission",)])

    paneless = _ask_core()
    paneless.handle([_batch([_hook("SessionStart", "51503308-aaaa", cwd="/home/jun/other")])], 1000.0)
    _eq(_raise_ask(paneless, sid="51503308-aaaa", pane=None), [])

    waiting = core_module.Core.start(store.Saved())
    waiting.handle([_batch([_hook("SessionStart", SID, pane="%1")])], 1000.0)
    _eq(_raise_ask(waiting), [])

    gone = _ask_core()
    effects = gone.handle([model.OpResult(_raise_ask(gone)[0], model.ThreadGone(), None)], 1000.0)
    reposts = []
    for _ in range(4):
        reposts = [op for op in effects.ops if isinstance(op, model.PostAsk)]
        if reposts:
            break
        effects = _accept_all(gone, effects, 1000.0, thread=43)
    _eq([(op.thread, op.ask) for op in reposts], [(43, 1)])


def _check_core_ask_press(tmp: Path) -> None:
    core = _ask_core()
    _post_ask(core)
    effects = _press(core, "tok01", 1, 101)
    _eq(effects.jobs, (model.AnswerJob(1, model.PaneId("%1"), model.PaneAnswer.ALLOW_ONCE,
                                       "python3 -c 'print(4201)'", SCREEN, "cb101", 1000.0 + asks.PRESS_TTL_S),))
    _eq(_press_replies(effects), [])
    _eq(_press_replies(_press(core, "tok01", 0, 102)), ["already answered"])
    _eq(_press_replies(_press(core, "nope", 0, 103)), ["expired"])
    done = core.handle([model.AnswerDone(effects.jobs[0], model.AnswerSent(True))], 1001.0)
    _eq(_press_replies(done), ["Allow Once"])
    edit = _edits(done)[0]
    _eq((edit.message_id, edit.keyboard), (600, ()))
    if not edit.text.endswith("\n\nAnswered in Telegram: Allow Once"):
        raise AssertionError(edit.text)
    _eq(telegram.calls_for(edit, CHAT)[0][1]["reply_markup"], {"inline_keyboard": []})
    core.handle([_accept(edit)], 1001.0)
    _eq(core.asks.asks, {})

    auto = _ask_core()
    _post_ask(auto)
    effects = _press(auto, "tok01", 3, 101)
    _eq((_press_replies(effects), effects.jobs), (["Tap Confirm to Auto Mode"], ()))
    keyboard = _edits(effects)[0]
    _eq((keyboard.text, _labels(keyboard.keyboard)), (None, [["Confirm Auto Mode", "Back"]]))
    _eq(telegram.calls_for(keyboard, CHAT)[0][0], "editMessageReplyMarkup")
    auto.handle([_accept(keyboard)], 1000.0)
    back = _press(auto, "tok02", 1, 102)
    _eq(_labels(_edits(back)[0].keyboard), [["Deny", "Allow Once"], ["Always Allow", "Auto Mode"]])
    auto.handle([_accept(_edits(back)[0])], 1000.0)
    _eq(_press_replies(_press(auto, "tok02", 0, 103)), ["already answered"])
    again = _press(auto, "tok03", 3, 104)
    _eq(again.jobs, ())
    auto.handle([_accept(_edits(again)[0])], 1000.0)
    confirm = _press(auto, "tok04", 0, 105)
    _eq([job.answer for job in confirm.jobs], [model.PaneAnswer.AUTO_MODE])

    refused = _ask_core()
    _post_ask(refused)
    job = _press(refused, "tok01", 0, 101).jobs[0]
    effects = refused.handle([model.AnswerDone(job, model.AnswerRefused(True, "Claude's prompt is for another "
                                                                         "request, so nothing was sent."))], 1000.0)
    _eq(_press_replies(effects), ["Claude's prompt is for another request, so nothing was sent."])
    _eq((_edits(effects)[0].text, _edits(effects)[0].keyboard[0][0][1]), (None, "ask:tok02:0"))
    refused.handle([_accept(_edits(effects)[0])], 1000.0)
    job = _press(refused, "tok02", 0, 102).jobs[0]
    effects = refused.handle([model.AnswerDone(job, model.AnswerSent(False))], 1000.0)
    _eq(_press_replies(effects), [asks.STILL_SHOWN])


def _check_core_ask_notice(tmp: Path) -> None:
    core = _ask_core()
    _post_ask(core)
    request = asks.fingerprint("python3 -c 'print(4201)'")

    def notice(**fields):
        body = {"pane": "%1", "choice": "no", "by": "vibejump", "request": request}
        body.update(fields)
        return model.Record(0, model.RecordKind.ANSWER, None, body)

    effects = core.handle([_batch([notice(request="0" * 16)])], 1000.0)
    _eq(_edits(effects), [])
    effects = core.handle([_batch([notice(choice="maybe"), notice(by="remote"), notice(by=5), notice(pane="x")])], 1000.0)
    _eq(core.last_stats.poison, 4)
    effects = core.handle([_batch([notice()])], 1000.0)
    edit = _edits(effects)[0]
    if not edit.text.endswith("\n\nAnswered in VibeJump: Deny"):
        raise AssertionError(edit.text)
    core.handle([_accept(edit)], 1000.0)
    _eq(_press_replies(_press(core, "tok01", 1, 101)), ["expired"])
    core.handle([_batch([_notify(archive=True)])], 1000.0)
    _eq(core.sessions[model.SessionId(SID)].archived, True)
    core.handle([_batch([_notify(unarchive=True), _hook("PermissionRequest", SID, pane="%1",
                                                        tool_name="AskUserQuestion",
                                                        tool_input={"questions": [{"question": "Which?",
                                                                                   "options": [{"label": "A"}]}]})])],
                1000.0)
    core.handle([_batch([_notify(archive=True)])], 1000.0)
    _eq(core.sessions[model.SessionId(SID)].archived, False)

    race = _ask_core()
    _post_ask(race)
    job = _press(race, "tok01", 1, 101).jobs[0]
    first = race.handle([_batch([notice(choice="always")])], 1000.0)
    _eq(_edits(first)[0].text.endswith("Answered in VibeJump: Always Allow"), True)
    race.handle([_accept(_edits(first)[0])], 1000.0)
    later = race.handle([model.AnswerDone(job, model.AnswerRefused(False, "Claude shows no permission prompt in "
                                                                           "that pane."))], 1000.0)
    _eq((_press_replies(later), _edits(later)), (["Claude shows no permission prompt in that pane."], []))

    replaced = _ask_core()
    _post_ask(replaced)
    second = _raise_ask(replaced, tool_input={"command": "ls"})
    replaced.handle([_accept(second[0], message_id=601)], 1000.0)
    effects = replaced.handle([_batch([notice(choice="yes")])], 1000.5)
    _eq([(edit.message_id, edit.text.endswith("Answered in VibeJump: Allow Once")) for edit in _edits(effects)],
        [(600, True)])


def _check_core_ask_terminal(tmp: Path) -> None:
    core = _ask_core()
    _post_ask(core)
    core.handle([_batch([_hook("PostToolUse", SID, pane="%1", tool_name="Bash", tool_input=BASH_ASK,
                               tool_response={})])], 1001.0)
    _eq(_edits(core.handle([], 1003.9)), [])
    edit = _edits(core.handle([], 1004.0))[0]
    if not edit.text.endswith("\n\nAnswered in Terminal (Remote Machine)"):
        raise AssertionError(edit.text)

    grace = _ask_core()
    _post_ask(grace)
    grace.handle([_batch([_hook("PostToolUse", SID, pane="%1", tool_name="Bash", tool_input=BASH_ASK,
                                tool_response={})])], 1001.0)
    # An install that predates the rename still sends mac.
    body = {"pane": "%1", "choice": "yes", "by": "mac", "request": asks.fingerprint(BASH_ASK["command"])}
    edit = _edits(grace.handle([_batch([model.Record(0, model.RecordKind.ANSWER, None, body)])], 1002.0))[0]
    _eq(edit.text.endswith("Answered in VibeJump: Allow Once"), True)

    probed = _ask_core()
    _post_ask(probed)
    _eq(probed.handle([], 1014.0).jobs, ())
    jobs = probed.handle([], 1015.0).jobs
    _eq(jobs, (model.ProbeJob(1, model.PaneId("%1"), BASH_ASK["command"]),))
    _eq(probed.handle([], 1016.0).jobs, ())
    probed.handle([model.ProbeDone(jobs[0], True)], 1016.0)
    jobs = probed.handle([], 1030.0).jobs
    probed.handle([model.ProbeDone(jobs[0], False)], 1030.0)
    jobs = probed.handle([], 1045.0).jobs
    _eq(_edits(probed.handle([model.ProbeDone(jobs[0], None)], 1045.0)), [])
    jobs = probed.handle([], 1060.0).jobs
    edit = _edits(probed.handle([model.ProbeDone(jobs[0], False)], 1060.0))[0]
    _eq(edit.text.endswith("Answered in Terminal (Remote Machine)"), True)

    ended = _ask_core()
    _post_ask(ended)
    edit = _edits(ended.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="exit")])], 1001.0))[0]
    _eq(edit.text.endswith("\n\nNo longer pending"), True)
    closes = [op for op in ended.handle([], 1001.0).ops if isinstance(op, model.CloseTopic)]
    _eq(closes, [])
    effects = ended.handle([_accept(edit)], 1001.0)
    _eq([type(op) for op in effects.ops if isinstance(op, model.CloseTopic)], [model.CloseTopic])

    unposted = core_module.Core.start(store.Saved())
    unposted.handle([_batch([_hook("SessionStart", SID, pane="%1")])], 1000.0)
    _eq(_raise_ask(unposted), [])
    unposted.handle([_batch([_hook("PostToolUse", SID, pane="%1", tool_name="Bash", tool_input=BASH_ASK,
                                   tool_response={})])], 1001.0)
    unposted.handle([], 1005.0)
    _eq(unposted.asks.asks, {})


def _check_core_ask_bind(tmp: Path) -> None:
    log = _CaptureLog()
    core = _ask_core(log)
    post = _post_ask(core, seen=False)
    _eq(_press_replies(_press(core, "tok01", 1, 101)), [asks.NOT_SEEN])
    _eq([fields for name, fields in log.events if name == "tg ask press refused"], [{"ask": post.ask, "reason": "unbound"}])
    _eq(_press(core, "tok01", 1, 102).jobs, ())
    _see(core, screen=None, present=False)
    _eq(core.handle([], 1000.4).jobs, ())
    for now in (1000.5, 1001.0, 1001.5):
        jobs = core.handle([], now).jobs
        _eq(jobs, (model.ProbeJob(post.ask, model.PaneId("%1"), BASH_ASK["command"]),))
        _see(core, screen=None, present=False, now=now)
    _eq(_edits(core.handle([], 1004.0)), [])
    _see(core, now=1002.0)
    _eq([job.screen for job in _press(core, "tok01", 1, 103, now=1002.0).jobs], [SCREEN])

    stale = _ask_core()
    _post_ask(stale, seen=False)
    newer = _hook("PermissionRequest", SID, pane="%1", tool_name="Bash", tool_input=BASH_ASK)
    _see(stale, records=[newer])
    _eq([ask.screen for ask in stale.asks.asks.values()], [None, None])
    _eq(_press_replies(_press(stale, "tok01", 1, 101)), ["expired"])

    behind = _ask_core()
    _post_ask(behind, seen=False)
    job = model.ProbeJob(1, model.PaneId("%1"), BASH_ASK["command"])
    behind.handle([model.ProbeDone(job, True, SCREEN), model.SpoolBatch((), model.Cursor(1, 0), 0, False)], 1000.0)
    _eq(behind.asks.asks[1].screen, None)

    covered = _ask_core()
    _post_ask(covered, seen=False)
    _see(covered, records=[_hook("PermissionRequest", SID, pane="%1", agent_id="a1", agent_type="Explore",
                                 tool_name="Bash", tool_input=BASH_ASK)])
    _eq(_press_replies(_press(covered, "tok01", 1, 101)), [asks.NOT_SEEN])


def _check_core_ask_subagent(tmp: Path) -> None:
    core = _ask_core()
    _post_ask(core)
    effects = core.handle([_batch([_hook("PermissionRequest", SID, pane="%1", agent_id="a1", agent_type="Explore",
                                         tool_name="Bash", tool_input={"command": "ls"})])], 1001.0)
    _eq(([op for op in effects.ops if isinstance(op, model.PostAsk)], _edits(effects)), ([], []))
    _eq(_edits(core.handle([], 1010.0)), [])
    _eq(isinstance(core.asks.asks[1].state, asks.Open), True)
    line = core.handle([_batch([_hook("Notification", SID, pane="%1", notification_type="permission_prompt",
                                      message="needs permission")])], 1010.0)
    _eq([m.post.parts for m in _messages(line)], [("🔐 Waiting for permission",)])
    _eq(len(_press(core, "tok01", 1, 101, now=1010.0).jobs), 1)


def _check_core_ask_endings(tmp: Path) -> None:
    core = _ask_core()
    _post_ask(core)
    second = _raise_ask(core)
    core.handle([_accept(second[0], message_id=601)], 1000.0)
    # An install that predates the rename still sends mac.
    body = {"pane": "%1", "choice": "yes", "by": "mac", "request": asks.fingerprint(BASH_ASK["command"])}
    effects = core.handle([_batch([model.Record(0, model.RecordKind.ANSWER, None, body)])], 1000.5)
    _eq([(edit.message_id, edit.text.endswith("Answered in VibeJump: Allow Once")) for edit in _edits(effects)],
        [(601, True)])

    unknown = _ask_core()
    _post_ask(unknown)
    job = _press(unknown, "tok01", 1, 101).jobs[0]
    effects = unknown.handle([model.AnswerDone(job, model.AnswerUnknown())], 1001.0)
    _eq((_press_replies(effects), _edits(effects)), ([asks.UNKNOWN], []))
    _eq(_press_replies(_press(unknown, "tok01", 1, 102, now=1001.0)), ["already answered"])
    _eq(_edits(unknown.handle([], 1004.0))[0].text.endswith("Answered in Terminal (Remote Machine)"), True)

    refused = _ask_core()
    _post_ask(refused)
    edit = _edits(_press(refused, "tok01", 3, 101))[0]
    for attempt in range(asks.EDIT_TRIES):
        effects = refused.handle([model.OpResult(edit, model.Refused("Bad Request"), None)], 1000.0)
        retry = _edits(effects)
        if attempt < asks.EDIT_TRIES - 1:
            _eq([(op.message_id, _labels(op.keyboard)) for op in retry], [(600, [["Confirm Auto Mode", "Back"]])])
            edit = retry[0]
        else:
            _eq(retry, [])


QUESTIONS = {"questions": [
    {"question": "Pick a color?", "header": "Color", "multiSelect": False,
     "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue"}]},
    {"question": "Pick letters?", "header": "Letters", "multiSelect": True,
     "options": [{"label": "A"}, {"label": "B"}, {"label": "C"}]},
]}
ONE_QUESTION = {"questions": [{"question": "Which city?", "header": "City",
                               "options": [{"label": "Hanoi"}, {"label": "Hue"}]}]}


def _questions_key(tool_input) -> str:
    return asks.questions_key(asks.asked_questions(model.ToolCall("AskUserQuestion", None, tool_input)))


def _raise_questions(core, tool_input=None, now: float = 1000.0, seen: bool = True, message_id: int = 600):
    """Posts the question set's messages, accepts them as message_id, message_id + 1, ..., and lets a probe see it."""
    tool_input = tool_input or QUESTIONS
    effects = core.handle([_batch([_hook("PermissionRequest", SID, pane="%1", tool_name="AskUserQuestion",
                                         tool_input=tool_input)])], now)
    posts = [op for op in effects.ops if isinstance(op, model.PostAsk)]
    core.handle([_accept(post, message_id=message_id + post.part) for post in posts], now)
    if seen:
        _see(core, ask=posts[0].ask, now=now, expect=_questions_key(tool_input))
    return posts


def _notes(effects) -> list[str]:
    return [op.html for op in effects.ops if isinstance(op, model.SendNote)]


def _reply(core, reply_to: int, text: str, update_id: int, now: float = 1000.0):
    return core.handle([Update(update_id, Text(42, 900 + update_id, reply_to, text))], now)


def _check_core_question_post(tmp: Path) -> None:
    log = _CaptureLog()
    core = _ask_core(log)
    posts = _raise_questions(core, seen=False)
    _eq([(post.part, post.thread) for post in posts], [(0, 42), (1, 42)])
    _eq(posts[0].text, "<b>❓ Color</b> (1 of 2)\nPick a color?\n\n1. <b>Red</b>\nWarm\n2. <b>Blue</b>")
    _eq(_labels(posts[0].keyboard), [["1. Red"], ["2. Blue"], ["Other…"]])
    _eq(_labels(posts[1].keyboard), [["1. A"], ["2. B"], ["3. C"], ["Other…", "Submit"]])
    _eq([data for row in posts[1].keyboard for _, data in row], [f"ask:tok02:{i}" for i in range(5)])
    _see(core, screen=None, present=False, expect=_questions_key(QUESTIONS))
    _eq(core.handle([], 1000.5).jobs, (model.ProbeJob(1, model.PaneId("%1"), _questions_key(QUESTIONS), True),))
    _eq(_press_replies(_press(core, "tok01", 0, 101)), ["Red"])
    unseen_log = _CaptureLog()
    unseen = _ask_core(unseen_log)
    _raise_questions(unseen, tool_input=ONE_QUESTION, seen=False)
    _eq((_press_replies(_press(unseen, "tok01", 0, 101)), _press(unseen, "tok01", 0, 102).jobs), ([asks.NOT_SEEN], ()))
    _eq([fields for name, fields in unseen_log.events if name == "tg ask press refused"],
        [{"ask": 1, "reason": "unbound"}, {"ask": 1, "reason": "unbound"}])
    if any("Pick" in str(fields) for _, fields in log.events):
        raise AssertionError("question text reached the log")


def _check_core_question_press(tmp: Path) -> None:
    core = _ask_core()
    _raise_questions(core)
    pick = _press(core, "tok01", 1, 101)
    _eq((_press_replies(pick), pick.jobs), (["Blue"], ()))
    edit = _edits(pick)[0]
    _eq((edit.message_id, edit.part, edit.keyboard, edit.text.endswith("\n\nPicked: Blue")), (600, 0, (), True))
    core.handle([_accept(edit)], 1000.0)
    _eq(_press_replies(_press(core, "tok01", 0, 102)), ["already answered"])
    _eq(_press_replies(_press(core, "tok02", 4, 103)), [asks.PICK_ONE])
    toggle = _press(core, "tok02", 0, 104)
    _eq((_press_replies(toggle), [(e.text, _labels(e.keyboard)[0]) for e in _edits(toggle)]), ([""], [(None, ["✓ 1. A"])]))
    core.handle([_accept(_edits(toggle)[0])], 1000.0)
    core.handle([_accept(op) for op in _edits(_press(core, "tok02", 2, 105))], 1000.0)
    submit = _press(core, "tok02", 4, 106)
    _eq(_press_replies(submit), [])
    job = submit.jobs[0]
    _eq((type(job), job.pane, job.screen, job.callback_id, job.reply, job.deadline),
        (model.QuestionJob, model.PaneId("%1"), SCREEN, "cb106", asks.SUBMITTED, 1000.0 + asks.PRESS_TTL_S))
    _eq(json.loads(job.request)["answers"], [{"options": [1]}, {"options": [0, 2]}])
    _eq(json.loads(job.request)["questions"][1], {"question": "Pick letters?", "header": "Letters",
                                                  "options": ["A", "B", "C"], "multiSelect": True})
    _eq(_press_replies(_press(core, "tok02", 0, 107)), ["already answered"])
    done = core.handle([model.AnswerDone(job, model.AnswerSent(True))], 1001.0)
    _eq(_press_replies(done), [asks.SUBMITTED])
    _eq(sorted((e.message_id, e.keyboard, e.text.rsplit("\n\n", 1)[1]) for e in _edits(done)),
        [(600, (), "Answered in Telegram: Blue"), (601, (), "Answered in Telegram: A, C")])

    refused = _ask_core()
    _raise_questions(refused)
    refused.handle([_accept(op) for op in _edits(_press(refused, "tok01", 0, 101))], 1000.0)
    toggle = _press(refused, "tok02", 1, 102)
    _eq(toggle.jobs, ())
    refused.handle([_accept(op) for op in _edits(toggle)], 1000.0)
    job = _press(refused, "tok02", 4, 103).jobs[0]
    effects = refused.handle([model.AnswerDone(job, model.AnswerRefused(True, "Another answer just ran, so nothing "
                                                                             "was sent."))], 1000.0)
    _eq(_press_replies(effects), ["Another answer just ran, so nothing was sent."])
    _eq(sorted((e.part, _labels(e.keyboard)[0][0]) for e in _edits(effects)), [(0, "1. Red"), (1, "1. A")])
    _eq([[data for row in e.keyboard for _, data in row][0] for e in sorted(_edits(effects), key=lambda e: e.part)],
        ["ask:tok03:0", "ask:tok04:0"])

    partial = _ask_core()
    _raise_questions(partial, tool_input=ONE_QUESTION)
    job = _press(partial, "tok01", 0, 101).jobs[0]
    effects = partial.handle([model.AnswerDone(job, model.AnswerRefused(False, "Finish it in the terminal."))], 1000.0)
    _eq((_press_replies(effects), _edits(effects)), (["Finish it in the terminal."], []))
    edit = _edits(partial.handle([], 1003.0))[0]
    _eq(edit.text.endswith("\n\nAnswered in Terminal (Remote Machine)"), True)


def _check_core_question_other(tmp: Path) -> None:
    core = _ask_core()
    _raise_questions(core)
    effects = _press(core, "tok01", 2, 101)
    _eq(_press_replies(effects), [asks.REPLY_PROMPT])
    prompt = next(op for op in effects.ops if isinstance(op, model.PostAskPrompt))
    _eq((prompt.thread, prompt.part, prompt.text),
        (42, 0, "✏️ Reply to this message with your answer to question 1.\n<i>Pick a color?</i>"))
    call = telegram.calls_for(prompt, CHAT)[0]
    _eq((call[0], call[1]["reply_markup"]), ("sendMessage", {"force_reply": True, "input_field_placeholder": "Your answer"}))
    _eq(topics.priority(prompt), model.Priority.ASK)
    # A repeat tap while the prompt posts, or after, answers with the hint and posts no second prompt.
    again = _press(core, "tok01", 2, 102)
    _eq((_press_replies(again), [op for op in again.ops if isinstance(op, model.PostAskPrompt)]),
        ([asks.REPLY_PROMPT], []))
    core.handle([_accept(prompt, message_id=700)], 1000.0)
    again = _press(core, "tok01", 2, 103)
    _eq((_press_replies(again), [op for op in again.ops if isinstance(op, model.PostAskPrompt)]),
        ([asks.REPLY_PROMPT], []))
    _eq(_notes(_reply(core, 699, "just a message", 104)), [prompts.Reply.HELD_DIALOG.reaction])
    _eq(_notes(_reply(core, 700, "  ", 105)), [asks.AS_TEXT])
    _eq(_notes(_reply(core, 700, "/compact", 106)), [asks.NO_COMMAND])
    _eq(_notes(_reply(core, 700, "x" * 501, 107)), [asks.TOO_LONG])
    effects = _reply(core, 700, " Da\nNang\u200b ", 108)
    _eq((_notes(effects), effects.jobs), ([], ()))
    edit = _edits(effects)[0]
    _eq((edit.part, edit.text.endswith("\n\nPicked: Da Nang")), (0, True))
    _eq(_notes(_reply(core, 700, "Hue", 109)), ["already answered"])
    _eq(_press_replies(_press(core, "tok01", 2, 110)), ["already answered"])

    single = _ask_core()
    _raise_questions(single, tool_input=ONE_QUESTION)
    single.handle([_accept(op, message_id=700) for op in _press(single, "tok01", 2, 101).ops
                   if isinstance(op, model.PostAskPrompt)], 1000.0)
    effects = _reply(single, 700, "Da Nang", 102)
    job = effects.jobs[0]
    _eq((job.callback_id, json.loads(job.request)["answers"]), (None, [{"text": "Da Nang"}]))
    done = single.handle([model.AnswerDone(job, model.AnswerRefused(True, "Claude's question is another one, so "
                                                                         "nothing was sent."))], 1000.0)
    _eq(_notes(done), ["Claude's question is another one, so nothing was sent."])
    _eq(len(_reply(single, 700, "Da Nang", 103).jobs), 1)

    # A prompt Telegram refused frees the question for another Other… tap.
    failed = _ask_core()
    _raise_questions(failed, tool_input=ONE_QUESTION)
    prompt = next(op for op in _press(failed, "tok01", 2, 101).ops if isinstance(op, model.PostAskPrompt))
    failed.handle([model.OpResult(prompt, model.Refused("Bad Request"), None)], 1000.0)
    retry = _press(failed, "tok01", 2, 102)
    _eq((_press_replies(retry), len([op for op in retry.ops if isinstance(op, model.PostAskPrompt)])),
        ([asks.REPLY_PROMPT], 1))


def _check_core_question_endings(tmp: Path) -> None:
    core = _ask_core()
    _raise_questions(core)
    core.handle([_accept(op) for op in _edits(_press(core, "tok01", 0, 101))], 1000.0)
    request = asks.fingerprint(_questions_key(QUESTIONS))
    notice = {"pane": "%1", "choice": "question", "by": "vibejump", "request": request}
    _eq(_edits(core.handle([_batch([model.Record(0, model.RecordKind.ANSWER, None,
                                                 dict(notice, choice="yes"))])], 1000.0)), [])
    effects = core.handle([_batch([model.Record(0, model.RecordKind.ANSWER, None, notice)])], 1000.0)
    _eq(sorted((e.part, e.text.rsplit("\n\n", 1)[1]) for e in _edits(effects)),
        [(0, "Answered in VibeJump"), (1, "Answered in VibeJump")])
    _eq(_press_replies(_press(core, "tok02", 0, 102)), ["expired"])

    telegram_notice = _ask_core()
    _raise_questions(telegram_notice, tool_input=ONE_QUESTION)
    job = _press(telegram_notice, "tok01", 1, 101).jobs[0]
    body = {"pane": "%1", "choice": "question", "by": "telegram", "request": asks.fingerprint(_questions_key(ONE_QUESTION))}
    effects = telegram_notice.handle([_batch([model.Record(0, model.RecordKind.ANSWER, None, body)])], 1000.0)
    _eq([e.text.rsplit("\n\n", 1)[1] for e in _edits(effects)], ["Answered in Telegram: Hue"])
    later = telegram_notice.handle([model.AnswerDone(job, model.AnswerSent(True))], 1000.0)
    _eq((_press_replies(later), _edits(later)), (["Hue"], []))

    terminal = _ask_core()
    _raise_questions(terminal)
    terminal.handle([_batch([_hook("PostToolUse", SID, pane="%1", tool_name="AskUserQuestion", tool_input=QUESTIONS,
                                   tool_response={})])], 1001.0)
    effects = terminal.handle([], 1004.0)
    _eq(sorted(e.text.rsplit("\n\n", 1)[1] for e in _edits(effects)), [asks.TERMINAL, asks.TERMINAL])

    permission = _ask_core()
    _raise_questions(permission)
    effects = permission.handle([_batch([_hook("PermissionRequest", SID, pane="%1", tool_name="Bash",
                                               tool_input=BASH_ASK)])], 1001.0)
    _eq(len([op for op in effects.ops if isinstance(op, model.PostAsk)]), 1)
    effects = permission.handle([], 1004.0)
    _eq(sorted(e.text.rsplit("\n\n", 1)[1] for e in _edits(effects)), [asks.TERMINAL, asks.TERMINAL])


def _check_question_text() -> None:
    _eq([asks.free_text(raw) for raw in ("  Da\nNang ", "a\u200bb\tc", "/x", " !x", "\x1b[201~x", " ", "x" * 501,
                                         "a\ud800b")],
        ["Da Nang", "a b c", None, None, "[201~x", None, None, "a b"])



def _check_hands(tmp: Path) -> None:
    script = tmp / "answer-fake.py"
    seen = tmp / "answer-fake.argv"
    script.write_text("import json, sys, time\n"
                      f"open({str(seen)!r}, 'w').write(json.dumps([sys.argv[1:], sys.stdin.read()]))\n"
                      "if sys.argv[2] == 'no':\n    time.sleep(5)\n"
                      "sys.stdout.buffer.write(b'\\xff\\xfe\\n{\"ok\": true, \"option\": 1, \"cleared\": true}\\n')\n")
    hands = tmux.Hands(queue.Queue(), queue.Queue(), path=script)

    def job(answer: model.PaneAnswer, deadline: float) -> model.AnswerJob:
        return model.AnswerJob(1, model.PaneId("%1"), answer, "ls -la ~/Tải xuống", SCREEN, "cb1", deadline)

    _eq(hands.do(job(model.PaneAnswer.ALLOW_ONCE, time.time() + 60)).outcome, model.AnswerSent(True))
    _eq(json.loads(seen.read_text(encoding="utf-8")),
        [["%1", "yes", "--screen", SCREEN], "ls -la ~/Tải xuống"])
    seen.unlink()
    _eq(hands.do(job(model.PaneAnswer.ALLOW_ONCE, time.time() - 1)).outcome, model.AnswerRefused(True, tmux.STALE))
    _eq(seen.exists(), False)
    kept = tmux.ANSWER_TIMEOUT_S
    tmux.ANSWER_TIMEOUT_S = 0.5
    try:
        _eq(hands.do(job(model.PaneAnswer.DENY, time.time() + 60)).outcome, model.AnswerUnknown())
    finally:
        tmux.ANSWER_TIMEOUT_S = kept

    class Broken(tmux.Hands):
        def answer(self, job):
            raise UnicodeDecodeError("utf-8", b"\xff", 0, 1, "bad")

        def probe(self, job):
            raise RuntimeError("bad")

    broken = Broken(queue.Queue(), queue.Queue(), path=script)
    probe = model.ProbeJob(1, model.PaneId("%1"), "ls")
    _eq((broken.do(job(model.PaneAnswer.ALLOW_ONCE, 0.0)).outcome, broken.do(probe)),
        (model.AnswerUnknown(), model.ProbeDone(probe, None)))

    request = json.dumps({"questions": [], "answers": [{"text": "Đà Nẵng"}]}, ensure_ascii=False)
    question = model.QuestionJob(1, model.SessionId(SID), model.PaneId("%1"), request, SCREEN, "cb1", "Hue",
                                 time.time() + 60)
    _eq(hands.do(question).outcome, model.AnswerSent(True))
    _eq(json.loads(seen.read_text(encoding="utf-8")), [["%1", "question", "--screen", SCREEN], request])
    hands.do(model.ProbeJob(1, model.PaneId("%1"), "{}", True))
    _eq(json.loads(seen.read_text(encoding="utf-8")), [["%1", "question", "--check"], "{}"])


def _check_answer_labels() -> None:
    _eq([model.answer_label(source, machine) for source in model.AnswerSource for machine in model.Machine],
        ["VibeJump", "VibeJump", "Telegram", "Telegram", "Terminal (Local Machine)", "Terminal (Remote Machine)"])
    _eq([model.AnswerSource.from_wire(value) for value in ("vibejump", "telegram", "mac", "remote", None, ["x"])],
        [model.AnswerSource.VIBEJUMP, model.AnswerSource.TELEGRAM, model.AnswerSource.VIBEJUMP, None, None, None])


def _check_hands_parse() -> None:
    _eq(tmux.parse_answer('{"ok": true, "option": 1, "cleared": true}\n'), model.AnswerSent(True))
    _eq(tmux.parse_answer('{"ok": true, "option": 1, "cleared": false}'), model.AnswerSent(False))
    _eq(tmux.parse_answer('{"ok": false, "dialog": false, "error": "gone"}'), model.AnswerRefused(False, "gone"))
    _eq(tmux.parse_answer('{"ok": false, "error": "invalid choice"}'), model.AnswerRefused(True, "invalid choice"))
    _eq(tmux.parse_answer("Traceback"), model.AnswerRefused(True, tmux.NOT_RUN))
    _eq(tmux.parse_answer(""), model.AnswerRefused(True, tmux.NOT_RUN))
    _eq([tmux.parse_probe(out) for out in ('{"dialog": true, "screen": "ab"}', '{"dialog": true, "screen": null}',
                                           '{"dialog": false, "screen": "ab"}', "", "x", '{"dialog": 1}')],
        [(True, "ab"), (True, None), (False, None), (None, None), (None, None), (None, None)])


def _replay_questions(document: dict) -> None:
    """Replays the Local Machine's question messages through a question ask on this bridge, then the panel's request."""
    for rule in document["text_rules"]:
        _eq(asks.free_text(rule["raw"]), rule["text"])
    for case in document["asks"]:
        tokens = iter(f"t{n}" for n in range(100))
        table = asks.Asks(token=lambda: next(tokens))
        ask = table.raise_questions(model.SessionId(SID), model.PaneId("%1"),
                                    model.ToolCall("AskUserQuestion", None, case["tool_input"]), 0.0)
        _eq(len(ask.parts), len(case["messages"]))
        choices = []
        for number, (part, message, choice) in enumerate(zip(ask.parts, case["messages"], case["choices"]), 1):
            _eq(table._view(ask, part), (message["html"], part.grant.keyboard()))
            _eq(_labels(part.grant.keyboard()), message["rows"])
            _eq(asks.prompt_html(part.asked, number, len(ask.parts)), message["prompt"])
            if "empty_submit" in message:
                _eq(table.press(part.grant.token, len(part.grant.buttons) - 1), asks.PressReply(message["empty_submit"]))
                table.press(part.grant.token, 0)
                _eq(_labels(part.grant.keyboard()), message["toggled_rows"])
            wire = {"text": asks.free_text(choice["text"])} if "text" in choice \
                else {"options": sorted(part.asked.labels.index(label) for label in choice["options"])}
            choices.append(wire)
            part.grant, part.choice = None, wire
            _eq(table._view(ask, part), (message["picked"], ()))
        endings = {"vibejump": asks.Ended(asks.answered_in(model.AnswerSource.VIBEJUMP)),
                   "telegram": asks.Ended(asks.answered_in(model.AnswerSource.TELEGRAM), picked=True),
                   "terminal": asks.Ended(asks.TERMINAL), "gone": asks.Ended(asks.GONE)}
        for index, (part, message) in enumerate(zip(ask.parts, case["messages"])):
            for ending in message["endings"]:
                ask.state = endings[ending["source"]]
                _eq(table._view(ask, part), (ending["text"], ()))
        request = json.loads(case["request"])
        _eq(json.loads(asks.question_request(ask.questions, choices)), request)
        indexes = [index for answer in request["answers"] for index in answer.get("options", [])]
        _eq(all(type(index) is int for index in indexes), True)


def _check_golden_asks(root: Path) -> tuple[int, int]:
    passed = failed = 0
    for path in sorted((root / "asks").glob("*.json")):
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
            if document["case"] == "question":
                _replay_questions(document)
                passed += 1
                print(f"PASS golden asks {path.stem} ({len(document['asks'])} asks)")
                continue
            _eq([(choice["label"], choice["choice"]) for choice in document["choices"]],
                [(asks.LABELS[answer], answer.value) for answer in asks.ANSWERS])
            for case in document["asks"]:
                tool = model.ToolCall(case["tool_name"], None, case["tool_input"])
                _eq(asks.html(tool), case["html"])
                _eq(asks.expect(tool), case["expect"])
                table = asks.Asks(token=lambda: "t")
                ask = table.raise_ask(model.SessionId(SID), model.PaneId("%1"), tool, 0.0)
                _eq(_labels(ask.parts[0].grant.keyboard()), case["rows"])
                auto = next(i for i, (_, answer) in enumerate(ask.parts[0].grant.buttons)
                            if answer is model.PaneAnswer.AUTO_MODE)
                _eq(table.press("t", auto), asks.PressReply(case["confirm_reply"]))
                _eq(_labels(ask.parts[0].grant.keyboard()), case["confirm_rows"])
                outcomes = {"vibejump": asks.answered(model.AnswerSource.VIBEJUMP, model.PaneAnswer.ALLOW_ONCE),
                            "telegram": asks.answered(model.AnswerSource.TELEGRAM, model.PaneAnswer.AUTO_MODE),
                            "terminal": asks.TERMINAL, "gone": asks.GONE}
                for ending in case["endings"]:
                    _eq(asks.closing(case["html"], outcomes[ending["source"]]), ending["text"])
        except Exception as err:
            failed += 1
            print(f"FAIL golden asks {path.stem} ({err})")
        else:
            passed += 1
            print(f"PASS golden asks {path.stem} ({len(document['asks'])} asks)")
    return passed, failed


def _prompt_core(log=None):
    core = core_module.Core.start(store.Saved(), log=log)
    _open_session(core)
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="typed at the terminal")])], 1000.0)
    return core


def _say(core, message_id: int, text: str, now: float = 1000.0):
    return core.handle([Update(message_id, Text(42, message_id, 1, text))], now)


def _prompt_notes(effects) -> list:
    return [(op.html, op.reply_to) for op in effects.ops if isinstance(op, model.SendNote)]


def _prompt_jobs(effects) -> list:
    return [(job.message_id, job.lines) for job in effects.jobs if isinstance(job, model.PromptJob)]


def _settle(core, effects, outcome: prompts.Outcome, now: float = 1000.0):
    job = next(job for job in effects.jobs if isinstance(job, model.PromptJob))
    return core.handle([model.PromptDone(job, outcome)], now)


def _check_core_prompt_gate(tmp: Path) -> None:
    log = _CaptureLog()
    core = _prompt_core(log)
    queued = _say(core, 11, "fix the build\nthen run the tests")
    _eq((_prompt_notes(queued), _prompt_jobs(queued), queued.commit), ([(prompts.Reply.QUEUED.reaction, 11)], [], True))
    _eq(telegram.calls_for(next(op for op in queued.ops if isinstance(op, model.SendNote)), CHAT),
        (("setMessageReaction", {"chat_id": CHAT, "message_id": 11,
                                 "reaction": [{"type": "emoji", "emoji": "\U0001F971"}]}),))
    _eq(core.snapshot().prompts, [[SID, 11]])
    done = core.handle([_batch([_hook("Stop", SID, pane="%1")])], 1001.0)
    _eq(_prompt_jobs(done), [(11, ("fix the build", "then run the tests"))])
    _eq(done.jobs[-1].pane, model.PaneId("%1"))
    echo = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1",
                                      prompt="fix the build\nthen run the tests")])], 1002.0)
    _eq(_messages(echo), [])
    typed = _settle(core, done, prompts.Outcome.DELIVERED, 1003.0)
    _eq((_prompt_notes(typed), core.snapshot().prompts, typed.commit), ([(prompts.Reply.DELIVERED.reaction, 11)], [], True))
    mark = next(op for op in typed.ops if isinstance(op, model.SendNote))
    _eq(telegram.calls_for(mark, CHAT), (("setMessageReaction", {"chat_id": CHAT, "message_id": 11,
                                                                 "reaction": [{"type": "emoji", "emoji": "\U0001F440"}]}),))
    other = model.PostMessage(model.SessionId("77777777-aaaa-bbbb"), 43, 2,
                              model.MessagePost(("o",), False, True, model.Priority.REPLY))
    answer = model.PostMessage(model.SessionId(SID), mark.thread, 3,
                               model.MessagePost(("a",), False, True, model.Priority.REPLY, 11))
    box = telegram.Outbox()
    for op in (mark, other, answer):
        box.put(op, 0.0)
    _eq(_drain(box, 0.0), [mark, other, answer])
    block = model.PostMessage(model.SessionId(SID), mark.thread, 1,
                              model.MessagePost(("b",), True, True, model.Priority.PROGRESS))
    box = telegram.Outbox()
    for op in (block, mark, answer):
        box.put(op, 0.0)
    _eq(_drain(box, 0.0), [block, mark, answer])
    box = telegram.Outbox()
    for _ in range(box.budget - telegram.ASK_RESERVE - 1):
        box.record_call(0.0, None)
    for op in (block, mark, answer):
        box.put(op, 0.0)
    _eq(_drain(box, 1.1), [mark, block, answer])
    path = tmp / "reaction-state.json"
    store.save_state(path, core.snapshot())
    reloaded = core_module.Core.start(store.load_state(path)).notes
    _eq((reloaded, [note.reply_to for note in reloaded.values() if note.reaction]), (core.notes, [11, 11]))
    _eq([note.html for note in reloaded.values()], [prompts.Reply.QUEUED.reaction, prompts.Reply.DELIVERED.reaction])
    texts = [fields for name, fields in log.events if name.startswith("tg prompt")]
    _eq(any("fix the build" in str(value) for fields in texts for value in fields.values()), False)
    _eq(_prompt_notes(_say(core, 12, "/compact")), [(prompts.Reply.REFUSED_COMMAND.text, 12)])
    _eq(_prompt_notes(_say(core, 13, "  !rm -rf ~")), [(prompts.Reply.REFUSED_COMMAND.text, 13)])
    _eq(_prompt_notes(_say(core, 14, "a\x1b[2Jb")), [(prompts.Reply.REFUSED_CONTROL.text, 14)])
    _eq(_prompt_notes(_say(core, 15, " \n ")), [])
    note = next(op for op in _say(core, 16, "/compact").ops if isinstance(op, model.SendNote))
    _eq(telegram.calls_for(note, CHAT)[0][1]["reply_parameters"],
        {"message_id": 16, "allow_sending_without_reply": True})


def _check_core_prompt_fifo(tmp: Path) -> None:
    core = _prompt_core()
    for message_id in (21, 22, 23):
        _say(core, message_id, f"step {message_id}")
    _eq(core.snapshot().prompts, [[SID, 21], [SID, 22], [SID, 23]])
    # A deleted topic loses its record until the diff recreates it; its queue stays.
    record = core.topics.pop(model.SessionId(SID))
    _eq((_prompt_notes(core.handle([], 1000.5)), core.snapshot().prompts[0]), ([], [SID, 21]))
    core.topics[model.SessionId(SID)] = record
    first = core.handle([_batch([_hook("Stop", SID, pane="%1")])], 1001.0)
    _eq(_prompt_jobs(first), [(21, ("step 21",))])
    _eq(_prompt_jobs(_settle(core, first, prompts.Outcome.DELIVERED, 1002.0)), [])
    _eq(_prompt_jobs(core.handle([], 1003.0)), [])
    # A fast turn's prompt and Stop in one batch still count as the move the next prompt waits for.
    second = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="step 21"),
                                  _hook("Stop", SID, pane="%1")])], 1004.0)
    _eq(_prompt_jobs(second), [(22, ("step 22",))])
    _settle(core, second, prompts.Outcome.DELIVERED, 1005.0)
    third = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="step 22"),
                                 _hook("Stop", SID, pane="%1")])], 1006.0)
    _eq(_prompt_jobs(third), [(23, ("step 23",))])
    _say(core, 24, "step 24", 1006.5)
    _settle(core, third, prompts.Outcome.DELIVERED, 1007.0)
    _eq(_prompt_jobs(core.handle([], 1007.0 + prompts.MOVE_WAIT_S - 0.1)), [])
    _eq(_prompt_jobs(core.handle([], 1007.0 + prompts.MOVE_WAIT_S)), [(24, ("step 24",))])


def _check_core_prompt_dialog(tmp: Path) -> None:
    core = _prompt_core()
    _say(core, 31, "after the dialog")
    asked = core.handle([_batch([_hook("PermissionRequest", SID, pane="%1", tool_name="Bash",
                                       tool_input={"command": "ls"})])], 1001.0)
    _eq(_prompt_jobs(asked), [])
    done = core.handle([_batch([_hook("PostToolUse", SID, pane="%1", tool_name="Bash", tool_input={"command": "ls"}),
                                _hook("Stop", SID, pane="%1")])], 1002.0)
    _eq(_prompt_jobs(done), [(31, ("after the dialog",))])
    held = _settle(core, done, prompts.Outcome.HELD_DIALOG, 1003.0)
    _eq((_prompt_notes(held), _prompt_jobs(held)), ([(prompts.Reply.HELD_DIALOG.reaction, 31)], []))
    _eq(_prompt_jobs(core.handle([], 1012.9)), [])
    retry = core.handle([], 1013.0)
    _eq(_prompt_jobs(retry), [(31, ("after the dialog",))])
    _eq(_prompt_notes(_settle(core, retry, prompts.Outcome.HELD_DIALOG, 1014.0)), [])
    ended = core.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="exit")])], 1015.0)
    _eq((_prompt_notes(ended), core.snapshot().prompts), ([(prompts.Reply.ENDED.text, 31)], []))


def _check_core_prompt_lag(tmp: Path) -> None:
    core = _prompt_core()
    _say(core, 22, "4+4")
    _say(core, 25, "8+8")
    done = core.handle([_batch([_hook("Stop", SID, pane="%1")])], 1023.0)
    _eq(_prompt_jobs(done), [(22, ("4+4",))])
    _eq(_prompt_jobs(_settle(core, done, prompts.Outcome.HELD_BUSY, 1023.0)), [])
    _eq(_prompt_jobs(core.handle([], 1023.9)), [])
    first = core.handle([], 1024.0)
    _eq(_prompt_jobs(first), [(22, ("4+4",))])
    _settle(core, first, prompts.Outcome.DELIVERED, 1024.0)
    turn = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="4+4"),
                                _hook("Stop", SID, pane="%1")])], 1025.0)
    _eq(_prompt_jobs(turn), [(25, ("8+8",))])
    _eq(_prompt_jobs(_settle(core, turn, prompts.Outcome.HELD_QUIET, 1025.0)), [])
    _eq(_prompt_jobs(core.handle([], 1026.0)), [(25, ("8+8",))])


def _check_core_prompt_lag_endless(tmp: Path) -> None:
    core = _prompt_core()
    _say(core, 26, "behind a box that stays busy")
    now = 1001.0
    effects = core.handle([_batch([_hook("Stop", SID, pane="%1")])], now)
    for _ in range(1100):
        _settle(core, effects, prompts.Outcome.HELD_BUSY, now)
        now += prompts.RETRY_S
        effects = core.handle([], now)
        _eq(_prompt_jobs(effects), [(26, ("behind a box that stays busy",))])
    _settle(core, effects, prompts.Outcome.HELD_BUSY, now)
    _eq(_prompt_jobs(core.handle([], now + prompts.RETRY_S - 0.1)), [])
    _eq(_prompt_jobs(core.handle([], now + prompts.RETRY_S)), [(26, ("behind a box that stays busy",))])


def _check_core_prompt_restart(tmp: Path) -> None:
    core = _prompt_core()
    _say(core, 41, "kept only as a ref")
    path = tmp / "prompt-state.json"
    store.save_state(path, core.snapshot())
    _eq("kept only as a ref" in path.read_text(encoding="utf-8"), False)
    again = core_module.Core.start(store.load_state(path))
    effects = again.handle([], 2000.0)
    # The queued reply never left, so the durable outbox sends it first.
    _eq((_prompt_notes(effects), effects.commit),
        ([(prompts.Reply.QUEUED.reaction, 41), (prompts.Reply.DROPPED.text, 41)], True))
    _eq(again.snapshot().prompts, [])
    _eq([op.silent for op in effects.ops if isinstance(op, model.SendNote)], [True, False])
    store.save_state(path, again.snapshot())
    _eq(core_module.Core.start(store.load_state(path)).notes, again.notes)


def _answers(effects) -> list:
    """Where each sounding message replies, one entry per Bot API call: the owner's message id, or None."""
    return [[(params.get("reply_parameters") or {}).get("message_id") for _, params in telegram.calls_for(op, CHAT)]
            for op in _messages(effects) if not op.post.silent]


def _typed(core, message_id: int, text: str, now: float):
    """The owner's prompt is typed into the session and its UserPromptSubmit arrives."""
    effects = _say(core, message_id, text, now)
    _eq(_prompt_jobs(effects), [(message_id, (text,))])
    _settle(core, effects, prompts.Outcome.DELIVERED, now)
    return core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt=text)])], now)


def _stop(core, text: str, now: float):
    return core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message=text)])], now)


def _check_core_prompt_threading(tmp: Path) -> None:
    log = _CaptureLog()
    core = core_module.Core.start(store.Saved(), log=log)
    _open_session(core)
    first = _say(core, 51, "what is 7+7")
    _settle(core, first, prompts.Outcome.DELIVERED, 1000.0)
    _eq(_prompt_jobs(_say(core, 52, "what is 8+8", 1000.5)), [])
    _eq(_answers(core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="what is 7+7")])], 1001.0)),
        [])
    answered = _stop(core, "14", 1002.0)
    _eq(_answers(answered), [[51]])
    _eq(telegram.calls_for(_messages(answered)[0], CHAT)[0][1]["reply_parameters"],
        {"message_id": 51, "allow_sending_without_reply": True})
    _eq(any(name.startswith("tg message post 41503308") and name.endswith(" reply=51") for name, _ in log.events),
        True)
    _eq(_prompt_jobs(answered), [(52, ("what is 8+8",))])
    _settle(core, answered, prompts.Outcome.DELIVERED, 1002.5)
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="what is 8+8")])], 1003.0)
    long = "16. " + "Eight and eight make sixteen. " * 150
    _eq(_answers(_stop(core, long, 1004.0)), [[52, None]])

    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="typed at the terminal")])], 1005.0)
    _eq(_answers(_stop(core, "From the terminal.", 1006.0)), [[None]])

    effects = _say(core, 53, "what is 9+9", 1007.0)
    _settle(core, effects, prompts.Outcome.DELIVERED, 1007.0)
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="typed at the terminal first")])], 1008.0)
    _eq(_answers(_stop(core, "Terminal first.", 1009.0)), [[None]])

    _typed(core, 54, "this one fails", 1010.0)
    failed = core.handle([_batch([_hook("StopFailure", SID, pane="%1", error="rate_limit")])], 1011.0)
    _eq(_answers(failed), [[54]])

    _stop(core, "Recovered.", 1012.0)
    _typed(core, 55, "interrupted", 1013.0)
    core.handle([_batch([_hook("Notification", SID, pane="%1", notification_type="idle_prompt", message="idle")])],
                1014.0)
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1",
                               prompt="<task-notification>\n<task-id>bt1</task-id>\n</task-notification>")])], 1015.0)
    _eq(_answers(_stop(core, "The job finished.", 1016.0)), [[None]])

    _typed(core, 56, "answered before the restart", 1017.0)
    held = _stop(core, "Before the restart.", 1018.0)
    path = tmp / "thread-state.json"
    store.save_state(path, core.snapshot())
    _eq(_answers(core_module.Core.start(store.load_state(path)).handle([], 2000.0)),
        [[51], [52, None], [None], [None], [54], [None], [None], [None], [56]])
    core.handle([_accept(op) for op in _messages(held)], 1019.0)
    _typed(core, 57, "answered after the restart", 1020.0)
    store.save_state(path, core.snapshot())
    again = core_module.Core.start(store.load_state(path))
    _eq(_answers(again.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="After.")])], 2000.0))[-1],
        [None])
    _eq(any("what is" in name or "restart" in name for name, _ in log.events), False)


def _check_core_answered_reaction(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    _typed(core, 51, "what is 7+7", 1000.0)
    answered = _stop(core, "14", 1002.0)
    posts = _messages(answered)
    _eq(_answers(answered), [[51]])
    _eq(_prompt_notes(answered), [])
    refused = core.handle([model.OpResult(posts[0], model.Refused("Bad Request"), None)], 1003.0)
    _eq(_prompt_notes(refused), [])
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    _typed(core, 51, "what is 7+7", 1000.0)
    posts = _messages(_stop(core, "14", 1002.0))
    marked = core.handle([_accept(op) for op in posts], 1003.0)
    note = next(op for op in marked.ops if isinstance(op, model.SendNote))
    _eq((note.html, note.reply_to, note.reaction, note.priority, note.silent),
        ("\U0001F389", 51, True, model.Priority.REPLY, True))
    _eq(telegram.calls_for(note, CHAT),
        (("setMessageReaction", {"chat_id": CHAT, "message_id": 51,
                                 "reaction": [{"type": "emoji", "emoji": "\U0001F389"}]}),))
    _eq(_prompt_notes(core.handle([], 1004.0)), [])
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="typed at the terminal")])], 1005.0)
    plain = _messages(_stop(core, "Plain.", 1006.0))
    _eq(_prompt_notes(core.handle([_accept(op) for op in plain], 1007.0)), [])
    _typed(core, 52, "this one fails", 1008.0)
    failed = core.handle([_batch([_hook("StopFailure", SID, pane="%1", error="rate_limit")])], 1009.0)
    held = [m for m in _messages(failed) if m.post.reply_to == 52]
    _eq([m.post.error for m in held], [True])
    path = tmp / "error-state.json"
    store.save_state(path, core.snapshot())
    _eq([row[6:] for row in json.loads(path.read_text(encoding="utf-8"))["messages"] if row[6:][:1] == [52]],
        [[52, True]])
    again = core_module.Core.start(store.load_state(path))
    revived = [op for op in again.handle([], 2000.0).ops if isinstance(op, model.PostMessage)
               and op.post.reply_to == 52]
    _eq([op.post.error for op in revived], [True])
    flame = next(op for op in core.handle([_accept(op) for op in held], 1010.0).ops if isinstance(op, model.SendNote))
    _eq((flame.html, flame.reply_to, flame.reaction, flame.priority), ("\U0001F525", 52, True, model.Priority.REPLY))
    # eyes and party popper are both REPLY-tier notes on one message: the outbox sends them in note order
    eyes = model.SendNote(SID, 42, 1, "\U0001F440", True, model.Priority.REPLY, 51, True)
    party = model.SendNote(SID, 42, 2, "\U0001F389", True, model.Priority.REPLY, 51, True)
    box = telegram.Outbox()
    box.put(eyes, 0.0)
    box.put(party, 0.0)
    _eq(_drain(box, 0.0), [eyes, party])
    # and a party popper never passes eyes that are backing off
    box = telegram.Outbox()
    box.put(eyes, 0.0)
    entry, _ = box.next_due(0.0)
    box.requeue(entry, 5.0, 0, 1)
    box.put(party, 0.0)
    _eq(box.next_due(0.0)[0], None)
    later, _ = box.next_due(5.0)
    _eq(later.op, eyes)


def _check_core_untyped_prompt_echo(tmp: Path) -> None:
    for outcome, typed_text in ((prompts.Outcome.HELD_BUSY, "run the tests"),
                                (prompts.Outcome.FAILED, "please run the tests now")):
        core = core_module.Core.start(store.Saved())
        _open_session(core)
        effects = _say(core, 61, "run the tests")
        _eq(_prompt_jobs(effects), [(61, ("run the tests",))])
        _settle(core, effects, outcome)
        typed = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt=typed_text)])], 1001.0)
        _eq([m.post.parts for m in _messages(typed)], [tuple(conversation.echo_parts(typed_text))])
        _eq(_answers(_stop(core, "Tests pass.", 1002.0)), [[None]])


def _check_core_held_message_columns(tmp: Path) -> None:
    core = core_module.Core.start(store.Saved())
    _open_session(core)
    core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="typed at the terminal")])], 1000.0)
    _stop(core, "Plain.", 1001.0)
    _typed(core, 71, "from Telegram", 1002.0)
    _stop(core, "Threaded.", 1003.0)
    path = tmp / "columns-state.json"
    store.save_state(path, core.snapshot())
    rows = json.loads(path.read_text(encoding="utf-8"))["messages"]
    _eq([(len(row), row[6] if len(row) == 7 else None) for row in rows], [(6, None), (6, None), (7, 71)])
    _eq(_answers(core_module.Core.start(store.load_state(path)).handle([], 2000.0)), [[None], [71]])


def _check_api_refusal_logged(tmp: Path) -> None:
    def refusal(description: str) -> tuple:
        return 400, {"ok": False, "error_code": 400, "description": description}

    server, _ = _bot_server([refusal("Bad Request: REACTION_INVALID"),
                             refusal('Bad Request: can\'t parse entities: Unsupported start tag "SECRET_TAG" at byte 3')])
    path = tmp / "refusal.log"
    log = store.SafeLog(path, API_TOKEN)
    try:
        api = _local_api(server, log)
        _eq(type(api.call("setMessageReaction", {}, 2)[0]), model.Refused)
        api.call("sendMessage", {}, 2)
    finally:
        server.shutdown()
        log.close()
    lines = [line.split(" ", 1)[1] for line in path.read_text(encoding="utf-8").splitlines()]
    _eq([re.sub(r"ms=\d+", "ms=N", line) for line in lines],
        ["tg call method=setMessageReaction ms=N outcome=400 conn=fresh error=REACTION_INVALID",
         "tg call method=sendMessage ms=N outcome=400 conn=reused "
         "error=Bad_Request:_can_t_parse_entities:_Unsupported_start_tag"])


def _check_hands_prompt(tmp: Path) -> None:
    box = Path(__file__).resolve().parent.parent / "Tests" / "fixtures" / "claude-2.1.345" / "box"
    if not box.is_dir():
        return
    bin_dir = tmp / "fake-tmux-bin"
    bin_dir.mkdir(exist_ok=True)
    calls = tmp / "fake-tmux.calls"
    fake = bin_dir / "tmux"
    # Each call is one line of its arguments after the command; load-buffer adds a `stdin` line with what it read.
    # VJ_FAIL names a command to fail, after VJ_FAIL_AFTER successful calls of it. With VJ_LATER set, every screen
    # read after the first shows that fixture instead.
    fake.write_text('#!/bin/sh\ncmd="$1"; shift\n'
                    'if [ "$cmd" = display-message ]; then f="$VJ_FIXTURE"; '
                    'if [ -n "${VJ_LATER:-}" ] && [ -e "$VJ_CALLS.seen" ]; then f="$VJ_LATER"; fi; '
                    'touch "$VJ_CALLS.seen"; cut -d" " -f1,2 "$f.cursor"; cat "$f.ansi.txt"; exit 0; fi\n'
                    'printf "%s\\n" "$cmd $*" >> "$VJ_CALLS"\n'
                    'if [ "$cmd" = load-buffer ]; then printf "stdin %s\\n" "$(cat)" >> "$VJ_CALLS"; fi\n'
                    'if [ "$cmd" = "${VJ_FAIL:-}" ]; then n="$(cat "$VJ_CALLS.n" 2>/dev/null || echo 0)"; '
                    'echo $((n + 1)) > "$VJ_CALLS.n"; [ "$n" -ge "${VJ_FAIL_AFTER:-0}" ] && exit 1; fi\n'
                    'exit 0\n')
    fake.chmod(0o755)
    clock = [100.0]
    locks = tmp / "locks"
    settings = tmp / "claude-settings.json"
    hands = tmux.Hands(queue.Queue(), queue.Queue(), locks=locks, sleep=lambda seconds: None,
                       clock=lambda: clock[0], settings=settings)
    lines = ("PROMPT-SENTINEL one", "", "it's \"$(date)\" \\")
    job = model.PromptJob(model.SessionId(SID), model.PaneId("%7"), 51, lines)
    saved = {name: os.environ.get(name)
             for name in ("PATH", "VJ_FIXTURE", "VJ_CALLS", "VJ_FAIL", "VJ_FAIL_AFTER", "VJ_LATER")}
    os.environ.update(PATH=f"{bin_dir}{os.pathsep}{saved['PATH']}", VJ_CALLS=str(calls))

    def run(name: str) -> prompts.Outcome:
        os.environ["VJ_FIXTURE"] = str(box / name)
        lock = locks / "pane-7.lock"
        if lock.exists():
            lock.write_text("0")
        return hands.do(job).outcome

    def taken() -> list[str]:
        out = calls.read_text().splitlines() if calls.exists() else []
        calls.unlink(missing_ok=True)
        Path(f"{calls}.n").unlink(missing_ok=True)
        Path(f"{calls}.seen").unlink(missing_ok=True)
        return out

    try:
        for name, held in (("busy-mid", prompts.Outcome.HELD_BUSY), ("dialog-permission", prompts.Outcome.HELD_DIALOG),
                           ("armed-after-clear", prompts.Outcome.HELD_UNKNOWN)):
            _eq((name, run(name)), (name, held))
        _eq(taken(), [])

        _eq(run("empty-start"), prompts.Outcome.DELIVERED)
        typed = taken()
        names = [line.split()[2] for line in typed if line.startswith("load-buffer")]
        _eq([line.replace(names[0], "B1").replace(names[-1], "B2") for line in typed],
            ["load-buffer -b B1 -", "stdin PROMPT-SENTINEL one", "paste-buffer -d -b B1 -t %7",
             "send-keys -t %7 -l \\", "send-keys -t %7 Enter",
             "send-keys -t %7 -l \\", "send-keys -t %7 Enter",
             "load-buffer -b B2 -", "stdin it's \"$(date)\" \\", "paste-buffer -d -b B2 -t %7",
             "send-keys -t %7 Enter"])
        _eq((len(set(names)), all(name.startswith("vj-prompt-") for name in names)), (2, True))
        _eq([line for line in typed if not line.startswith("stdin") and "SENTINEL" in line], [])
        _eq(hands.do(job).outcome, prompts.Outcome.HELD_QUIET)
        _eq(taken(), [])

        _eq(run("draft-one"), prompts.Outcome.HELD_CLEARED)
        _eq(taken(), ["send-keys -t %7 C-c"])
        _eq(hands.do(job).outcome, prompts.Outcome.HELD_QUIET)
        clock[0] += 9.0
        _eq(run("draft-one"), prompts.Outcome.HELD_DRAFT)
        clock[0] += 1.0
        _eq(run("draft-multi"), prompts.Outcome.HELD_CLEARED)
        _eq(taken(), ["send-keys -t %7 C-c"])

        settings.write_text('{"editorMode": "vim"}')
        _eq(run("empty-start"), prompts.Outcome.HELD_NORMAL)
        settings.write_text("{broken")
        _eq(run("empty-start"), prompts.Outcome.HELD_NORMAL)
        settings.unlink()
        _eq(taken(), [])

        os.environ["VJ_FAIL"] = "paste-buffer"
        _eq(run("empty-start"), prompts.Outcome.FAILED)
        failed = taken()
        _eq((failed[-1].startswith("delete-buffer -b vj-prompt-"), any("C-c" in line for line in failed)), (True, False))
        os.environ.update(VJ_FAIL="load-buffer", VJ_FAIL_AFTER="1")
        _eq(run("empty-start"), prompts.Outcome.FAILED)
        _eq(taken()[-1], "send-keys -t %7 C-c")
        os.environ.pop("VJ_FAIL")
        os.environ.pop("VJ_FAIL_AFTER")

        os.environ["VJ_LATER"] = str(box / "dialog-permission")
        _eq(run("empty-start"), prompts.Outcome.FAILED)
        stopped = taken()
        _eq((stopped[-1], any("Enter" in line or "C-c" in line for line in stopped)), ("send-keys -t %7 -l \\", False))
        os.environ["VJ_LATER"] = str(box / "busy-mid")
        _eq(run("empty-start"), prompts.Outcome.FAILED)
        _eq(any("Enter" in line for line in taken()), False)
        os.environ.pop("VJ_LATER")

        (locks / "pane-7.lock").write_text("0")
        held = os.open(locks / "pane-7.lock", os.O_RDWR)
        fcntl.flock(held, fcntl.LOCK_EX)
        try:
            os.environ["VJ_FIXTURE"] = str(box / "empty-start")
            _eq(hands.do(job).outcome, prompts.Outcome.HELD_DIALOG)
        finally:
            os.close(held)
        _eq(taken(), [])
    finally:
        for name, value in saved.items():
            if value is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = value



def _command_core(log=None, pane: str | None = "%1"):
    core = core_module.Core.start(store.Saved(), log=log)
    _open_session(core, pane=pane)
    return core


def _send_command(core, name: str, args: str = "", message_id: int = 11, thread: int | None = 42,
                  sent_at: int | None = None, now: float = 1000.0):
    update = model.Update(core.last_update_id + 1,
                          model.Command(thread, message_id, model.CommandName[name.upper()], args, sent_at))
    return core.handle([update], now)


def _command_notes(effects) -> list[tuple[str, int | None]]:
    return [(op.html, op.reply_to) for op in effects.ops if isinstance(op, model.SendNote)]


def _has_reaction(notes: list[model.Note], message_id: int) -> bool:
    return any(op.reaction and op.reply_to == message_id and op.html == "\U0001F440"
               and op.priority is model.Priority.REPLY for op in notes)


def _check_core_commands(tmp: Path) -> None:
    log = _CaptureLog()
    core = _command_core(log)
    escaped = asks.escape

    screen_eff = _send_command(core, "screen", message_id=11)
    screen_job = next(job for job in screen_eff.jobs if isinstance(job, model.ScreenJob))
    _eq((screen_job.session_id, screen_job.pane, screen_job.message_id), (model.SessionId(SID), model.PaneId("%1"), 11))
    shown = core.handle([model.ScreenDone(screen_job, "<80>x<24>\n<pre>hi</pre>")], 1000.5)
    note = next(op for op in shown.ops if isinstance(op, model.SendNote))
    _eq((note.html, note.silent, note.priority, note.reply_to),
        ("<80>x<24>\n<pre>hi</pre>", True, model.Priority.NOTICE, 11))
    calls = telegram.calls_for(note, CHAT)
    _eq((calls[0][0], calls[0][1]["parse_mode"], calls[0][1]["disable_notification"],
         calls[0][1]["reply_parameters"], calls[0][1]["message_thread_id"]),
        ("sendMessage", "HTML", True, {"message_id": 11, "allow_sending_without_reply": True}, 42))
    failed = core.handle([model.ScreenDone(screen_job, None)], 1000.5)
    _eq(_command_notes(failed), [(escaped(commands.CommandReply.TERMINAL_FAILED.text), 11)])

    esc_eff = _send_command(core, "esc", message_id=12)
    key_job = next(job for job in esc_eff.jobs if isinstance(job, model.KeyJob))
    _eq((key_job.session_id, key_job.pane, key_job.message_id, key_job.key),
        (model.SessionId(SID), model.PaneId("%1"), 12, commands.CommandKey.ESC))
    sent = core.handle([model.KeyDone(key_job, "sent")], 1000.5)
    react = next(op for op in sent.ops if isinstance(op, model.SendNote))
    _eq((react.html, react.reply_to, react.reaction, react.priority), ("\U0001F440", 12, True, model.Priority.REPLY))
    _eq(telegram.calls_for(react, CHAT)[0][0], "setMessageReaction")
    _eq(_command_notes(core.handle([model.KeyDone(key_job, "busy")], 1000.5)),
        [(escaped(commands.CommandReply.ANSWER_BUSY.text), 12)])
    _eq(_command_notes(core.handle([model.KeyDone(key_job, "failed")], 1000.5)),
        [(escaped(commands.CommandReply.TERMINAL_FAILED.text), 12)])

    idle = _send_command(core, "interrupt", message_id=13)
    _eq([job.key for job in idle.jobs if isinstance(job, model.KeyJob)], [commands.CommandKey.ESC])
    core.handle([_batch([_hook("PreToolUse", SID, pane="%1", tool_name="Bash",
                              tool_input={"command": "true"})])], 1000.5)
    working = _send_command(core, "interrupt", message_id=14)
    _eq([job.key for job in working.jobs if isinstance(job, model.KeyJob)], [commands.CommandKey.CTRL_C])
    again = _send_command(core, "interrupt", message_id=24)
    _eq([job.key for job in again.jobs if isinstance(job, model.KeyJob)], [commands.CommandKey.ESC])
    core.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="done")])], 1000.6)
    core.handle([_batch([_hook("PreToolUse", SID, pane="%1", tool_name="Bash",
                              tool_input={"command": "true"})])], 1000.7)
    next_turn = _send_command(core, "interrupt", message_id=25)
    _eq([job.key for job in next_turn.jobs if isinstance(job, model.KeyJob)], [commands.CommandKey.CTRL_C])

    key_eff = _send_command(core, "key", "down", message_id=15)
    _eq([job.key for job in key_eff.jobs if isinstance(job, model.KeyJob)], [commands.CommandKey.DOWN])
    bogus = _send_command(core, "key", "bogus", message_id=16)
    _eq(bogus.jobs, ())
    _eq(_command_notes(bogus), [(escaped(commands.CommandReply.KEY_USAGE.text), 16)])

    rename_eff = _send_command(core, "rename", "S43 name", message_id=17)
    _eq(core.sessions[model.SessionId(SID)].name, "S43 name")
    rename = next(op for op in rename_eff.ops if isinstance(op, model.RenameTopic))
    _eq(rename.title.endswith("S43 name"), True)
    _eq(_has_reaction([op for op in rename_eff.ops if isinstance(op, model.SendNote)], 17), True)

    status_eff = _send_command(core, "status", message_id=18)
    session = core.sessions[model.SessionId(SID)]
    want_status = html.escape(topics.status_text(session.live, session.meta, session.pane is None, 1000.0))
    _eq(_command_notes(status_eff), [(want_status, 18)])

    general = _send_command(core, "screen", message_id=19, thread=None)
    _eq(_command_notes(general), [("Not yet", None)])
    listed = _send_command(core, "list", message_id=20)
    _eq((listed.jobs, _command_notes(listed)), ((), [("Not yet", 20)]))

    queue_core = _command_core()
    queue_core.handle([_batch([_hook("PreToolUse", SID, pane="%1", tool_name="Bash",
                                     tool_input={"command": "true"})])], 1000.0)
    queue_core.handle([model.Update(1, model.Text(42, 30, 1, "queued prompt"))], 1001.0)
    _eq(queue_core.snapshot().prompts, [[SID, 30]])
    queued_esc = _send_command(queue_core, "esc", message_id=31, now=1001.0)
    _eq(([job.key for job in queued_esc.jobs if isinstance(job, model.KeyJob)], queue_core.snapshot().prompts),
        ([commands.CommandKey.ESC], [[SID, 30]]))
    esc_job = next(job for job in queued_esc.jobs if isinstance(job, model.KeyJob))
    freed = queue_core.handle([model.KeyDone(esc_job, "sent")], 1001.5)
    _eq([job.message_id for job in freed.jobs if isinstance(job, model.PromptJob)], [30])

    stale = _send_command(core, "esc", message_id=33, sent_at=879, now=1000.0)
    _eq((stale.jobs, _command_notes(stale)), ((), [(escaped(commands.CommandReply.STALE.text), 33)]))
    fresh = _send_command(core, "esc", message_id=34, sent_at=880, now=1000.0)
    _eq(len([job for job in fresh.jobs if isinstance(job, model.KeyJob)]), 1)

    ended_core = _command_core()
    ended_core.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="other")])], 1000.0)
    ended = _send_command(ended_core, "screen", message_id=35)
    _eq((ended.jobs, _command_notes(ended)), ((), [(escaped(commands.CommandReply.ENDED.text), 35)]))

    read_only = _command_core(pane=None)
    ro = _send_command(read_only, "screen", message_id=36)
    _eq((ro.jobs, _command_notes(ro)), ((), [(escaped(commands.CommandReply.READ_ONLY.text), 36)]))
    ro_rename = _send_command(read_only, "rename", "n", message_id=37)
    _eq(_has_reaction([op for op in ro_rename.ops if isinstance(op, model.SendNote)], 37), True)

    texts = [fields for name, fields in log.events if name in ("tg command", "tg command done")]
    _eq(any("S43 name" in repr(fields) for fields in texts), False)


def _check_core_kill_confirm(tmp: Path) -> None:
    core = _command_core()
    eff = _send_command(core, "kill", message_id=21)
    note = next(op for op in eff.ops if isinstance(op, model.SendNote))
    _eq((note.html, note.silent, note.reply_to, len(note.keyboard)),
        (asks.escape(commands.CommandReply.KILL_CONFIRM.text), True, 21, 1))
    label, data = note.keyboard[0][0]
    _eq((label, data.startswith("kill:") and data.endswith(":0")), ("Confirm", True))
    _eq(eff.jobs, ())
    _eq(core.snapshot().notes, [])

    token = data.split(":")[1]
    def press(callback_id: str, now: float, message_id: int = 600):
        return core.handle([model.Update(core.last_update_id + 1,
                                         model.Press(callback_id, message_id, "kill", token, 0))], now)
    first = press("cb1", 1001.0)
    answers = [op for op in first.ops if isinstance(op, model.AnswerPress)]
    jobs = [job for job in first.jobs if isinstance(job, model.KillJob)]
    _eq(([(a.callback_id, a.text) for a in answers], len(jobs)), ([("cb1", commands.CommandReply.KILLING.text)], 1))
    _eq((jobs[0].session_id, jobs[0].pane, jobs[0].message_id), (model.SessionId(SID), model.PaneId("%1"), 21))
    second = press("cb2", 1001.5)
    _eq(([op.text for op in second.ops if isinstance(op, model.AnswerPress)],
         [job for job in second.jobs if isinstance(job, model.KillJob)]),
        ([commands.CommandReply.EXPIRED.text], []))

    done = core.handle([model.KillDone(jobs[0], "killed")], 1002.0)
    close = next(op for op in done.ops if isinstance(op, model.CloseTopic))
    _eq((close.reason, core.sessions[model.SessionId(SID)].pane_gone), (model.CloseReason.KILLED, True))

    for callback_id, outcome, now, reply in (("cb3", "refused", 1003.0, commands.CommandReply.KILL_REFUSED),
                                             ("cb4", "failed", 1004.0, commands.CommandReply.KILL_FAILED)):
        other = _command_core()
        kill_eff = _send_command(other, "kill", message_id=22)
        kill_note = next(op for op in kill_eff.ops if isinstance(op, model.SendNote))
        token2 = kill_note.keyboard[0][0][1].split(":")[1]
        pressed = other.handle([model.Update(other.last_update_id + 1,
                                             model.Press(callback_id, 610, "kill", token2, 0))], 1001.0)
        job2 = next(job for job in pressed.jobs if isinstance(job, model.KillJob))
        result = other.handle([model.KillDone(job2, outcome)], now)
        _eq(_command_notes(result), [(asks.escape(reply.text), 22)])
        _eq(other.sessions[model.SessionId(SID)].pane_gone, False)

    late_core = _command_core()
    late_eff = _send_command(late_core, "kill", message_id=23, now=1000.0)
    _eq(len(late_core.kill_confirms), 1)
    late_core.handle([], 1061.0)
    _eq(late_core.kill_confirms, {})
    late_note = next(op for op in late_eff.ops if isinstance(op, model.SendNote))
    token3 = late_note.keyboard[0][0][1].split(":")[1]
    late = late_core.handle([model.Update(late_core.last_update_id + 1,
                                          model.Press("cb5", 620, "kill", token3, 0))], 1061.0)
    _eq(([op.text for op in late.ops if isinstance(op, model.AnswerPress)],
         [job for job in late.jobs if isinstance(job, model.KillJob)]),
        ([commands.CommandReply.EXPIRED.text], []))

    ended_core = _command_core()
    ended_eff = _send_command(ended_core, "kill", message_id=24, now=1000.0)
    ended_note = next(op for op in ended_eff.ops if isinstance(op, model.SendNote))
    token4 = ended_note.keyboard[0][0][1].split(":")[1]
    ended_core.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="other")])], 1000.5)
    ended = ended_core.handle([model.Update(ended_core.last_update_id + 1,
                                            model.Press("cb6", 630, "kill", token4, 0))], 1001.0)
    _eq(([op.text for op in ended.ops if isinstance(op, model.AnswerPress)],
         [job for job in ended.jobs if isinstance(job, model.KillJob)]),
        ([commands.CommandReply.ENDED.text], []))

    asked = _ask_core()
    _post_ask(asked)
    asked_eff = _send_command(asked, "kill", message_id=25, now=1000.0)
    asked_note = next(op for op in asked_eff.ops if isinstance(op, model.SendNote))
    token5 = asked_note.keyboard[0][0][1].split(":")[1]
    pressed = asked.handle([model.Update(asked.last_update_id + 1,
                                         model.Press("cb7", 640, "kill", token5, 0))], 1001.0)
    asked_job = next(job for job in pressed.jobs if isinstance(job, model.KillJob))
    killed = asked.handle([model.KillDone(asked_job, "killed")], 1002.0)
    edit = _edits(killed)[0]
    _eq(edit.text.endswith("\n\n" + asks.GONE), True)
    _eq(asked.asks.waiting(model.SessionId(SID)), False)


def _check_hands_commands(tmp: Path) -> None:
    locks = tmp / "cmd-locks"
    pane = model.PaneId("%7")
    lock_file = locks / "pane-7.lock"
    locks.mkdir(exist_ok=True)
    lock_file.write_text("%.3f" % (time.time() - 0.5))
    fd = tmux.pane_lock(pane, locks, quiet=False)
    _eq(isinstance(fd, int), True)
    if isinstance(fd, int):
        os.close(fd)
    _eq(tmux.pane_lock(pane, locks), tmux.Locked.QUIET)
    held = os.open(lock_file, os.O_RDWR)
    fcntl.flock(held, fcntl.LOCK_EX)
    try:
        _eq(tmux.pane_lock(pane, locks, quiet=False), tmux.Locked.HELD)
    finally:
        os.close(held)

    class Fake:
        def __init__(self) -> None:
            self.calls: list[tuple] = []
            self.reply: str | None = None
            self.fail: tuple | None = None

        def __call__(self, *args: str, stdin: str | None = None) -> str | None:
            self.calls.append(args)
            if self.fail is not None and args[:len(self.fail)] == self.fail:
                return None
            if args and args[0] == "display-message":
                return self.reply
            return ""

    hands = tmux.Hands(queue.Queue(), queue.Queue(), locks=locks, settings=tmp / "settings.json")
    fake = Fake()
    hands._tmux = fake
    lock_file.write_text("%.3f" % (time.time() - 0.5))

    key = model.KeyJob(model.SessionId(SID), pane, 5, commands.CommandKey.DOWN)
    fake.reply = None
    _eq((hands.do(key).outcome, fake.calls), ("sent", [("send-keys", "-t", "%7", "Down")]))
    _eq(time.time() - float(lock_file.read_text()) < 2.0, True)
    fake.calls.clear()
    held = os.open(lock_file, os.O_RDWR)
    fcntl.flock(held, fcntl.LOCK_EX)
    try:
        _eq((hands.do(key).outcome, fake.calls), ("busy", []))
    finally:
        os.close(held)
    fake.calls.clear()
    fake.fail = ("send-keys", "-t", "%7", "Up")
    _eq(hands.do(model.KeyJob(model.SessionId(SID), pane, 6, commands.CommandKey.UP)).outcome, "failed")
    fake.fail = None

    settings = tmp / "settings.json"
    settings.write_text('{"editorMode": "vim"}')
    hands._sleep = lambda seconds: None
    rule = "\u2500" * 20
    esc = model.KeyJob(model.SessionId(SID), pane, 9, commands.CommandKey.ESC)
    for footer, keys in (("  ? for shortcuts", [("Escape",), ("-l", "i")]), ("  -- INSERT --", [("Escape",)]),
                         ("  esc to interrupt", [("Escape",)])):
        fake.calls.clear()
        fake.reply = f"2 1\n{rule}\n\u276f \n{rule}\n{footer}\n"
        _eq((footer, hands.do(esc).outcome, [call[3:] for call in fake.calls if call[0] == "send-keys"]),
            (footer, "sent", keys))
    settings.unlink()
    fake.calls.clear()
    fake.reply = f"2 1\n{rule}\n\u276f \n{rule}\n  ? for shortcuts\n"
    _eq((hands.do(esc).outcome, [call[3:] for call in fake.calls if call[0] == "send-keys"]), ("sent", [("Escape",)]))

    fake.calls.clear()
    fake.reply = "80 24\n❯ \x1b[2mTry \"x\"\x1b[0m\n"
    screen_job = model.ScreenJob(model.SessionId(SID), pane, 7)
    done = hands.do(screen_job)
    _eq(fake.calls, [("display-message", "-p", "-t", "%7", "#{pane_width} #{pane_height}", ";",
                      "capture-pane", "-p", "-e", "-t", "%7")])
    rows = [prompts._cells(line) for line in fake.reply.split("\n", 1)[1].split("\n")]
    _eq(done, model.ScreenDone(screen_job, commands.render_screen(rows, 80, 24)))
    fake.calls.clear()
    fake.reply = "bad"
    _eq(hands.do(screen_job).html, None)
    fake.calls.clear()
    fake.fail = ("display-message",)
    _eq(hands.do(screen_job).html, None)
    fake.fail = None

    def kill_outcome(output: str | None, kill: str | None = "") -> tuple[str, list[tuple]]:
        fake.calls.clear()
        job = model.KillJob(model.SessionId(SID), pane, 8)
        def tmux_call(*args: str, stdin: str | None = None) -> str | None:
            fake.calls.append(args)
            if args[0] == "display-message":
                return output
            if args[0] == "kill-pane":
                return kill
            return ""
        hands._tmux = tmux_call
        try:
            return hands.do(job).outcome, list(fake.calls)
        finally:
            hands._tmux = fake
    _eq(kill_outcome("bash vjprobe-x "), ("refused", [("display-message", "-p", "-t", "%7",
                                                        "#{pane_current_command} #{session_name}")]))
    _eq(kill_outcome("claude x ")[0], "killed")
    _eq(kill_outcome("bash claude-x ")[0], "refused")
    _eq(kill_outcome(None), ("failed", [("display-message", "-p", "-t", "%7",
                                         "#{pane_current_command} #{session_name}")]))
    _eq(kill_outcome("claude x ", None)[0], "failed")


def _check_core_now(tmp: Path) -> None:
    log = _CaptureLog()
    core = _command_core(log)
    sid = model.SessionId(SID)
    core.handle([_batch([_hook("PreToolUse", SID, pane="%1", tool_name="Bash",
                              tool_input={"command": "true"})])], 1000.0)
    core.handle([model.Update(core.last_update_id + 1, model.Text(42, 30, 1, "queued prompt"))], 1001.0)
    refs = core.snapshot().prompts
    _eq(refs, [[SID, 30]])
    eff = _send_command(core, "now", "steer", message_id=41, now=1002.0)
    job = next(j for j in eff.jobs if isinstance(j, model.NowJob))
    _eq((job.session_id, job.pane, job.message_id, job.lines),
        (sid, model.PaneId("%1"), 41, ("steer",)))
    _eq(core.snapshot().prompts, refs)
    _eq(core.echoes.take("steer", sid, 1002.5), 41)
    core.echoes.remember("steer", sid, 1002.5, 41)
    done = core.handle([model.NowDone(job, commands.NowOutcome.DELIVERED_BUSY)], 1002.6)
    _eq(core.turn_prompts.get(sid), 41)
    _eq(_has_reaction([op for op in done.ops if isinstance(op, model.SendNote)], 41), True)
    echo = core.handle([_batch([_hook("UserPromptSubmit", SID, pane="%1", prompt="steer")])], 1002.7)
    _eq(_messages(echo), [])
    _eq(core.turn_prompts.get(sid), 41)

    idle = _command_core()
    idle.handle([_batch([_hook("Stop", SID, pane="%1", last_assistant_message="done")])], 1000.0)
    eff2 = _send_command(idle, "now", "hello", message_id=42, now=1001.0)
    job2 = next(j for j in eff2.jobs if isinstance(j, model.NowJob))
    idle.handle([model.NowDone(job2, commands.NowOutcome.DELIVERED_IDLE)], 1001.0)
    after = idle.handle([model.Update(idle.last_update_id + 1, model.Text(42, 50, 1, "after now"))], 1002.0)
    _eq(idle.snapshot().prompts, [[SID, 50]])
    _eq([op.html for op in after.ops if isinstance(op, model.SendNote) and op.reply_to == 50],
        [prompts.Reply.QUEUED.reaction])

    for outcome, reply in [(commands.NowOutcome.UNKNOWN, commands.CommandReply.NOW_UNKNOWN),
                           (commands.NowOutcome.NORMAL, commands.CommandReply.NOW_NORMAL),
                           (commands.NowOutcome.ANSWER_BUSY, commands.CommandReply.ANSWER_BUSY),
                           (commands.NowOutcome.FAILED, commands.CommandReply.TERMINAL_FAILED),
                           (commands.NowOutcome.PARTIAL, commands.CommandReply.NOW_PARTIAL)]:
        other = _command_core()
        sent = _send_command(other, "now", "x", message_id=60)
        sent_job = next(j for j in sent.jobs if isinstance(j, model.NowJob))
        result = other.handle([model.NowDone(sent_job, outcome)], 1000.5)
        note = next(op for op in result.ops if isinstance(op, model.SendNote))
        _eq((note.html, note.silent, note.reply_to), (asks.escape(reply.text), reply.silent, 60))
        _eq(other.echoes.take("x", sid, 1000.5), None)

    for outcome, reply in [(commands.NowOutcome.DIALOG, commands.CommandReply.NOW_DIALOG),
                           (commands.NowOutcome.DRAFT, commands.CommandReply.NOW_DRAFT)]:
        other = _command_core()
        sent = _send_command(other, "now", "x", message_id=60)
        sent_job = next(j for j in sent.jobs if isinstance(j, model.NowJob))
        result = other.handle([model.NowDone(sent_job, outcome)], 1000.5)
        note = next(op for op in result.ops if isinstance(op, model.SendNote))
        _eq((note.html, note.silent, note.reply_to, note.reaction, note.priority, reply.text),
            (reply.reaction, True, 60, True, model.Priority.REPLY, None))
        _eq(telegram.calls_for(note, CHAT)[0][0], "setMessageReaction")
        _eq(other.echoes.take("x", sid, 1000.5), None)
    _eq((commands.CommandReply.NOW_DIALOG.reaction, commands.CommandReply.NOW_DRAFT.reaction),
        ("\U0001F914", "\U0001F54A"))

    for args, reply in (("", commands.CommandReply.NOW_USAGE),
                        ("/compact", commands.CommandReply.NOW_COMMAND),
                        ("a\x07", commands.CommandReply.NOW_CONTROL)):
        bad = _send_command(core, "now", args, message_id=43)
        _eq(([j for j in bad.jobs if isinstance(j, model.NowJob)], _command_notes(bad)),
            ([], [(asks.escape(reply.text), 43)]))
    stale = _send_command(core, "now", "x", message_id=45, sent_at=879, now=1000.0)
    _eq((stale.jobs, _command_notes(stale)), ((), [(asks.escape(commands.CommandReply.STALE.text), 45)]))
    ended_core = _command_core()
    ended_core.handle([_batch([_hook("SessionEnd", SID, pane="%1", reason="other")])], 1000.0)
    ended = _send_command(ended_core, "now", "x", message_id=46)
    _eq((ended.jobs, _command_notes(ended)), ((), [(asks.escape(commands.CommandReply.ENDED.text), 46)]))
    ro_core = _command_core(pane=None)
    ro = _send_command(ro_core, "now", "x", message_id=47)
    _eq((ro.jobs, _command_notes(ro)), ((), [(asks.escape(commands.CommandReply.READ_ONLY.text), 47)]))
    ask = _command_core()
    ask.handle([_batch([_hook("PermissionRequest", SID, pane="%1", tool_name="Bash",
                              tool_input=BASH_ASK)])], 1000.0)
    blocked = _send_command(ask, "now", "x", message_id=48)
    _eq(([j for j in blocked.jobs if isinstance(j, model.NowJob)], _command_notes(blocked)),
        ([], [(commands.CommandReply.NOW_DIALOG.reaction, 48)]))
    texts = [fields for name, fields in log.events if name in ("tg command", "tg command done", "tg command now")]
    _eq(any("steer" in repr(fields) for fields in texts), False)


def _check_hands_now(tmp: Path) -> None:
    locks = tmp / "now-locks"
    locks.mkdir(exist_ok=True)
    pane = model.PaneId("%7")
    lock_file = locks / "pane-7.lock"
    settings = tmp / "now-settings.json"
    rule = "─" * 10

    class Fake:
        def __init__(self) -> None:
            self.calls: list[tuple] = []
            self.stdins: list[str | None] = []
            self.reply = ""
            self.pastes = 0
            self.fail_after: int | None = None

        def __call__(self, *args: str, stdin: str | None = None) -> str | None:
            self.calls.append(args)
            if args and args[0] == "display-message":
                return self.reply
            if args and args[0] == "load-buffer":
                self.stdins.append(stdin)
            if args and args[0] == "paste-buffer":
                self.pastes += 1
                if self.fail_after is not None and self.pastes > self.fail_after:
                    return None
            return ""

    hands = tmux.Hands(queue.Queue(), queue.Queue(), locks=locks, settings=settings)
    fake = Fake()
    hands._tmux = fake

    def job(lines: tuple[str, ...] = ("steer",), message_id: int = 1) -> model.NowJob:
        return model.NowJob(model.SessionId(SID), pane, message_id, lines)

    def run(screen: str, cursor: tuple[int, int] = (2, 1), lines: tuple[str, ...] = ("steer",)):
        fake.calls.clear()
        fake.stdins.clear()
        fake.pastes = 0
        fake.fail_after = None
        lock_file.write_text("0")
        fake.reply = f"{cursor[0]} {cursor[1]}\n{screen}"
        return hands.do(job(lines))

    def actions() -> list[tuple]:
        out = []
        for call in fake.calls:
            if call[0] == "display-message":
                continue
            out.append(tuple("B" if part.startswith("vj-prompt-") else part for part in call))
        return out

    busy = "\n".join([rule, "❯ ", rule, "  esc to interrupt"])
    done = run(busy)
    _eq(done.outcome, commands.NowOutcome.DELIVERED_BUSY)
    _eq(actions(), [("load-buffer", "-b", "B", "-"), ("paste-buffer", "-d", "-b", "B", "-t", "%7"),
                    ("send-keys", "-t", "%7", "C-x"), ("send-keys", "-t", "%7", "C-s")])
    _eq(fake.stdins, ["steer"])
    _eq(any("Enter" in call or "C-c" in call for call in actions()), False)

    idle_screen = "\n".join([rule, "❯ ", rule, " ? for shortcuts"])
    _eq(run(idle_screen).outcome, commands.NowOutcome.DELIVERED_IDLE)
    _eq(actions()[-1], ("send-keys", "-t", "%7", "Enter"))

    draft = "\n".join([rule, "❯ hello", rule])
    _eq(run(draft, cursor=(7, 1)).outcome, commands.NowOutcome.DRAFT)
    _eq(actions(), [])
    draft_multi = "\n".join([rule, "❯ one", "  two", rule])
    _eq(run(draft_multi, cursor=(3, 1)).outcome, commands.NowOutcome.DRAFT)
    _eq(actions(), [])

    dialog = "\n".join(["❯ 1. Yes", "  2. No"])
    _eq(run(dialog, cursor=(0, 0)).outcome, commands.NowOutcome.DIALOG)
    _eq(actions(), [])
    settings.write_text('{"editorMode": "vim"}')
    normal = "\n".join([rule, "❯ ", rule, "  -- NORMAL --"])
    _eq(run(normal).outcome, commands.NowOutcome.NORMAL)
    _eq(actions(), [])
    settings.unlink()
    _eq(run("no box here", cursor=(0, 0)).outcome, commands.NowOutcome.UNKNOWN)
    _eq(actions(), [])

    lock_file.write_text("%.3f" % (time.time() - 0.5))
    fake.reply = f"2 1\n{busy}"
    fake.calls.clear()
    _eq(hands.do(job()).outcome, commands.NowOutcome.DELIVERED_BUSY)
    held = os.open(lock_file, os.O_RDWR)
    fcntl.flock(held, fcntl.LOCK_EX)
    try:
        fake.calls.clear()
        _eq(hands.do(job()).outcome, commands.NowOutcome.ANSWER_BUSY)
        _eq(actions(), [])
    finally:
        os.close(held)

    failed = run(busy, lines=("one", "two"))
    _eq(failed.outcome, commands.NowOutcome.DELIVERED_BUSY)
    fake.reply = f"2 1\n{busy}"
    fake.calls.clear()
    fake.stdins.clear()
    fake.pastes = 0
    fake.fail_after = 1
    lock_file.write_text("0")
    partial = hands.do(job(("one", "two")))
    _eq(partial.outcome, commands.NowOutcome.PARTIAL)
    _eq(any("C-c" in call for call in actions()), False)

    try:
        tmux.NOW_SEND_NOW = False
        _eq(run(busy).outcome, commands.NowOutcome.DELIVERED_BUSY)
        _eq(actions()[-1], ("send-keys", "-t", "%7", "Enter"))
    finally:
        tmux.NOW_SEND_NOW = True


def _check_golden_commands(root: Path) -> tuple[int, int]:
    path = root / "commands" / "commands.json"
    if not path.exists():
        return 0, 0
    document = json.loads(path.read_text(encoding="utf-8"))
    passed = failed = 0
    cfg = _cfg()
    cfg.bot_username = "vjbot"

    def texts() -> None:
        for case in document["texts"]:
            raw = {"update_id": 1, "message": {"message_id": 11, "is_topic_message": True,
                                               "message_thread_id": 60, "chat": {"id": CHAT, "type": "supergroup"},
                                               "from": {"id": 263847120}, "text": case["text"]}}
            item, _ = telegram.parse_update(raw, cfg, {})
            if isinstance(item, model.Command):
                got = {"kind": "command", "name": item.name.value, "args": item.args}
            elif isinstance(item, Drop):
                got = {"kind": "drop", "reason": item.reason.value}
            elif isinstance(item, model.Text):
                got = {"kind": "prompt"}
            else:
                got = {"kind": "other"}
            _eq([case["text"], got], [case["text"], case["result"]])

    def parses() -> None:
        for row in document["parses"]:
            command = commands.TopicCommand.parse(row["name"], row["args"])
            got = {"kind": command.kind}
            if command.value is not None:
                got["value"] = list(command.value) if isinstance(command.value, tuple) else command.value
            want = {key: value for key, value in row.items() if key not in ("name", "args")}
            _eq([row["name"], row["args"], got], [row["name"], row["args"], want])

    def decisions() -> None:
        for row in document["decisions"]:
            command = commands.TopicCommand(row["command"]["kind"], row["command"].get("value"))
            state = commands.CommandState(phase=row["phase"], ask=row["ask"], topic_open=row["topic_open"],
                                          terminal=row["terminal"], host=row["host"], age=row["age"],
                                          interrupted=row.get("interrupted", False))
            action = commands.CommandPlan.decide(command, state)
            got = {"action": action.kind}
            if action.value is not None:
                got["value"] = action.value
            want = {"action": row["action"]}
            if "value" in row:
                want["value"] = row["value"]
            _eq([row["phase"], row["command"], got], [row["phase"], row["command"], want])

    def keys() -> None:
        _eq({key.value: {"label": key.label, "tmux": key.tmux, "bytes": key.bytes} for key in commands.CommandKey},
            document["keys"])

    def replies() -> None:
        _eq({reply.value: {"text": reply.text, "reaction": reply.reaction} for reply in commands.CommandReply},
            document["replies"])

    def screens() -> None:
        for case in document["screens"]:
            rows = [[(ch, index in set(row["faint"])) for index, ch in enumerate(row["text"])]
                    for row in case["rows"]]
            _eq([case["name"], commands.render_screen(rows, case["columns"], case["height"])],
                [case["name"], case["html"]])

    def now_boxes() -> None:
        for case in document["now_boxes"]:
            lines = []
            for row in case["rows"]:
                faint = set(row["faint"])
                lines.append("".join(f"\x1b[2m{ch}\x1b[0m" if index in faint else ch
                                     for index, ch in enumerate(row["text"])))
            screen = "\n".join(lines)
            cursor = case["cursor"]
            box = prompts.classify_box(screen, cursor["x"], cursor["row"], vim=case["vim"], busy_ok=True)
            plain = prompts.classify_box(screen, cursor["x"], cursor["row"], vim=case["vim"], busy_ok=False)
            _eq([case["name"], box.kind.value, box.busy, plain.kind.value],
                [case["name"], case["kind"], case["busy"], case["kind_without_busy"]])

    def now_keys() -> None:
        want = {
            "submit_busy": {"bytes": commands.NowKey.SUBMIT_BUSY_BYTES,
                            "tmux": list(commands.NowKey.submit(True))},
            "submit_idle": {"bytes": commands.NowKey.SUBMIT_IDLE_BYTES,
                            "tmux": list(commands.NowKey.submit(False))},
        }
        _eq(want, document["now_keys"])

    for name, check in [("texts", texts), ("parses", parses), ("decisions", decisions), ("keys", keys),
                        ("replies", replies), ("screens", screens), ("now_boxes", now_boxes),
                        ("now_keys", now_keys)]:
        try:
            check()
        except Exception as err:
            failed += 1
            print(f"FAIL golden commands {name} ({err})")
        else:
            passed += 1
            print(f"PASS golden commands {name}")
    return passed, failed


def _check_commands_fixtures(root: Path) -> tuple[int, int]:
    folder = root.parent / "fixtures" / "claude-2.1.345" / "box"
    passed = failed = 0
    for name in ("empty-after-turn", "draft-one"):
        try:
            ansi = (folder / f"{name}.ansi.txt").read_text(encoding="utf-8")
            cursor = [int(part) for part in (folder / f"{name}.cursor").read_text().split()[:4]]
            rows = [prompts._cells(line) for line in ansi.split("\n")]
            html = commands.render_screen(rows, cursor[2], cursor[3])
            body = html.split("<pre>", 1)[1].rsplit("</pre>", 1)[0]
            lines = body.split("\n")
            if name == "empty-after-turn":
                _eq(any(line == "❯" for line in lines), True)
            else:
                _eq(any(line.startswith("❯\xa0") and line.endswith("Reply with exactly one word: ready")
                         for line in lines), True)
        except Exception as err:
            failed += 1
            print(f"FAIL screen fixture {name} ({err})")
        else:
            passed += 1
            print(f"PASS screen fixture {name}")
    return passed, failed


def _check_box_wrapped() -> None:
    rule = "─" * 40
    footer = "  -- INSERT --"

    def box(first: str, second: str) -> prompts.BoxKind:
        return prompts.classify_box("\n".join(["", rule, "❯ " + first, "  " + second, rule, footer]), 2, 2).kind

    dim = "\x1b[2m{}\x1b[0m"
    _eq(box(dim.format("a suggestion long enough"), dim.format("to wrap onto a second row")), prompts.BoxKind.EMPTY)
    _eq(box(dim.format("a suggestion long enough"), "the owner's wrapped draft"), prompts.BoxKind.DRAFT)
    _eq(box('Try "npm test"', ""), prompts.BoxKind.DRAFT)


def _check_box_fixtures(root: Path) -> tuple[int, int]:
    folder = root.parent / "fixtures" / "claude-2.1.345" / "box"
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    names = sorted(path.name[:-len(".ansi.txt")] for path in folder.glob("*.ansi.txt"))
    passed = failed = 0
    for name in sorted(set(names) | set(manifest["screens"])):
        try:
            want = manifest["screens"][name]["remote"]
            x, y = (int(part) for part in (folder / f"{name}.cursor").read_text().split()[:2])
            ansi = (folder / f"{name}.ansi.txt").read_text(encoding="utf-8")
            got = prompts.classify_box(ansi, x, y)
            _eq(got.kind.value, want)
            busy_ok = prompts.classify_box(ansi, x, y, busy_ok=True)
            if name in ("busy-early", "busy-mid"):
                _eq((busy_ok.kind.value, busy_ok.busy), ("empty", True))
            else:
                _eq((busy_ok.kind.value, busy_ok.busy), (want, False))
        except Exception as err:
            failed += 1
            print(f"FAIL box fixture {name} ({err!r})")
        else:
            passed += 1
            print(f"PASS box fixture {name} ({want})")
    return passed, failed


def _replay_prompt_steps(steps: list) -> int:
    fifo = prompts.PromptQueue()
    for index, step in enumerate(steps):
        now = float(step["now"])
        do = step["do"]
        if do == "state":
            out = fifo.set_state(prompts.GateState(step["phase"], step["ask"], step["topic_open"], step["terminal"]),
                                 now)
        elif do == "prompt":
            out = fifo.receive(step["id"], step["text"], now)
        elif do == "settle":
            out = fifo.settle(step["id"], prompts.Outcome(step["outcome"]), now)
        elif do == "tick":
            out = fifo.tick(now)
        elif do == "now":
            out = fifo.typed_now(now)
        elif do == "interrupt":
            out = fifo.interrupted(now)
        else:
            raise AssertionError(f"step {index} does {do!r}")
        got = [["reply", action.message_id, action.reply.value] if isinstance(action, prompts.Respond)
               else ["dispatch", action.message_id, list(action.lines)] for action in out]
        if got != step["expect"]:
            raise AssertionError(f"step {index} {do}: {got!r} != {step['expect']!r}")
        if fifo.refs() != step["refs"]:
            raise AssertionError(f"step {index} {do} refs: {fifo.refs()!r} != {step['refs']!r}")
    return len(steps)


def _check_golden_prompts(root: Path) -> tuple[int, int]:
    passed = failed = 0
    for path in sorted((root / "prompts").glob("*.json")):
        document = json.loads(path.read_text(encoding="utf-8"))

        def texts() -> None:
            for case in document["texts"]:
                kind, lines = prompts.verdict(case["text"])
                _eq([kind.value, list(lines)], [case["verdict"], case.get("lines", [])])

        def decisions() -> None:
            for case in document["decisions"]:
                state = prompts.GateState(case["phase"], case["ask"], case["topic_open"], case["terminal"])
                _eq([case, prompts.decide(state).value], [case, case["decision"]])

        checks = [
            ("replies", lambda: _eq({reply.value: {"text": reply.text, "reaction": reply.reaction,
                                                   "silent": reply.silent} for reply in prompts.Reply},
                                    document["replies"])),
            ("retry", lambda: _eq(prompts.RETRY_S, float(document["retry_s"]))),
            ("lag retry", lambda: _eq(prompts.LAG_RETRY_S, float(document["lag_retry_s"]))),
            ("move wait", lambda: _eq(prompts.MOVE_WAIT_S, float(document["move_wait_s"]))),
            ("texts", texts),
            ("decisions", decisions),
        ]
        checks += [(f"queue {case['name']}", lambda case=case: _replay_prompt_steps(case["steps"]))
                   for case in document["queues"]]
        for name, check in checks:
            try:
                check()
            except Exception as err:
                failed += 1
                print(f"FAIL golden prompts {path.stem} {name} ({err})")
            else:
                passed += 1
                print(f"PASS golden prompts {path.stem} {name}")
    return passed, failed


def main(argv: list[str]) -> int:
    golden_root = Path(argv[0]) if argv else None
    passed = failed = 0
    with tempfile.TemporaryDirectory() as raw:
        tmp = Path(raw)
        checks = [
            ("write_private is atomic 0600", lambda: _check_write(tmp)),
            ("load_env accepts a 0600 file and rejects unsafe ones", lambda: _check_env(tmp)),
            ("load_env validates the API base scheme and loopback", lambda: _check_api_base(tmp)),
            ("load_env defaults a missing icon color and rejects a bad one", lambda: _check_env_icon(tmp)),
            ("state round-trips sessions and rejects corruption", lambda: _check_state(tmp)),
            ("an unreadable state.json is set aside and turns usernames off", lambda: _check_state_bad(tmp)),
            ("a failed set-aside still keeps usernames off across a restart", lambda: _check_state_bad_replace_fails(tmp)),
            ("a failed set-aside copy leaves a marker that keeps usernames off", lambda: _check_state_bad_copy_fails(tmp)),
            ("a watermark from another bot resets once and processes lower ids", lambda: _check_bot_watermark(tmp)),
            ("SafeLog writes safe fields and rejects free text", lambda: _check_log(tmp)),
            ("service unit and cron lines keep their invariants", _check_unit),
            ("parse_update enforces chat, sender, kind, and command rules", _check_parse),
            ("load_env parses ids and @usernames and refuses a bad entry", lambda: _check_env_allow(tmp)),
            ("a username pins on its first message and then admits only that id", _check_pin_parse),
            ("a pin in a batch refuses an impostor later in the same batch", _check_pin_batch),
            ("core commits a pin with its update and replies Pinned, send it again", lambda: _check_core_pin(tmp)),
            ("a username removed from the allowlist loses its pin at start", _check_pin_kept),
            ("spool framing round-trips with seq at the brace", lambda: _check_spool_framing(tmp)),
            ("a torn line costs one line and the cursor advances", lambda: _check_spool_torn(tmp)),
            ("a partial trailing line waits", lambda: _check_spool_partial(tmp)),
            ("a line over READ_CHUNK but under MAX_RECORD completes", lambda: _check_spool_long_line(tmp)),
            ("an oversized line is skipped and the next record follows", lambda: _check_spool_oversized(tmp)),
            ("a bad kind or bad pane is torn", lambda: _check_spool_reject(tmp)),
            ("an inode change restarts at 0", lambda: _check_spool_inode(tmp)),
            ("rotation at a consumed EOF leaves an empty spool", lambda: _check_spool_rotation(tmp)),
            ("decode rejects unknown events and missing fields", _check_decode),
            ("redact clears done text and tool input, keeps the error", _check_redact),
            ("status_label reads done with background as working", _check_status_override),
            ("the state codec round-trips redacted Live", _check_state_codec),
            ("core counts poison, skipped, and advances the cursor", lambda: _check_core(tmp)),
            ("read_meta accepts valid files, caps text, and drops bad paths", lambda: _check_meta(tmp)),
            ("a title is the host, the short folder, and name, cut to 128 code points", _check_title),
            ("the opening lists version, model with effort, and the start path", _check_opening_text),
            ("an owed opening goes before the status and fills once", _check_opening_diff),
            ("status text carries state, model, usage, counts, and read-only", _check_status_text),
            ("diff creates, posts, edits, closes, reopens, renames, and archives", _check_diff),
            ("op keys separate kinds and priorities and costs match calls", _check_op_keys),
            ("a TOPIC_ID_INVALID and TOPIC_NOT_MODIFIED 400 parse as gone and unchanged", _check_api_errors),
            ("one thread reuses one connection and redials an idle one", _check_api_keepalive),
            ("a connection the server closed is redialed once, with no repeat", _check_api_redial),
            ("a stalled call ends at its timeout and logs no token", _check_api_timeout),
            ("a long poll on a dead link gives up within 15 s and the next poll gets the update",
             _check_poll_dead_link),
            ("a topic's posts keep queue order across priorities", _check_outbox_topic_order),
            ("an ask passes its topic's progress but not its echo; opening and status keep topic order",
             _check_outbox_ask_order),
            ("a post backing off out of its topic's turn holds no other topic", _check_outbox_backoff_out_of_turn),
            ("a post passes a split block only when the window lacks room for the block's rest",
             _check_outbox_split_progress),
            ("a callback answer's backoff holds no edit", _check_answer_backoff_holds_nothing),
            ("a callback answer is tried twice, a send until it lands", _check_sender_answer_tries),
            ("a SessionStart creates the topic and posts the pinned status", lambda: _check_core_create(tmp)),
            ("a repeated reconcile sends nothing twice", lambda: _check_core_idempotent(tmp)),
            ("a Stop edits the status to done", lambda: _check_core_stop(tmp)),
            ("a SessionEnd posts Session ended and closes the topic", lambda: _check_core_end(tmp)),
            ("a SessionStart after ended reopens the topic", lambda: _check_core_resume(tmp)),
            ("a notify rename, archive, unarchive drive edit, close, reopen", lambda: _check_core_notify(tmp)),
            ("a prompt in a closed topic sends the ended note, no reopen", lambda: _check_core_closed_prompt(tmp)),
            ("a dead pane closes the topic as killed", lambda: _check_core_dead_pane(tmp)),
            ("a re-seen dead pane does not reopen the topic", lambda: _check_core_reseen_pane(tmp)),
            ("a refused create and status settle without retrying", lambda: _check_core_refused_settles(tmp)),
            ("a phase change logs one sid-and-kind line with no text", lambda: _check_core_phase_log(tmp)),
            ("threadGone drops the topic and the next diff recreates it", lambda: _check_core_thread_gone(tmp)),
            ("a failed status edit probes the topic before any re-post", lambda: _check_core_probe(tmp)),
            ("a send that lands in General counts as a gone topic", _check_misroute),
            ("a misrouted send logs the topic and drops it", lambda: _check_core_misroute(tmp)),
            ("a reply, an echo, and one-liners post under the Local Machine's gates", lambda: _check_core_reply_and_echo(tmp)),
            ("one-liners cover idle, permission, failure, and compaction", lambda: _check_core_one_liners(tmp)),
            ("a delivered prompt is not echoed, with a 120 s expiry", lambda: _check_core_echo_skip(tmp)),
            ("the echo is a header and a quoted, escaped prompt", _check_echo_parts),
            ("a message waits for the opening and the pinned status", lambda: _check_core_messages_wait(tmp)),
            ("a message for a closed topic posts there, or after its reopen", lambda: _check_core_message_closed(tmp)),
            ("a session ending right after its reply closes last, after every message",
             lambda: _check_core_end_after_reply(tmp)),
            ("a close waits for the opening, the status, and held messages", _check_close_waits_diff),
            ("a gone message is requeued and resent in order", lambda: _check_core_message_requeue(tmp)),
            ("a stale status edit does not probe the replacement topic", lambda: _check_core_stale_status(tmp)),
            ("the Sender deletes a stray General message and logs it", lambda: _check_sender_stray(tmp)),
            ("the outbox keeps a tier in order behind a held op", _check_outbox_tier_order),
            ("the opening posts once, fills once, and a cd or restart renames nothing", lambda: _check_core_opening(tmp)),
            ("state.json round-trips topics, notes, names, archived, panes", lambda: _check_state_topics(tmp)),
            ("the outbox merges by key and the newest text wins", _check_outbox_merge),
            ("the outbox sends lower priorities first", _check_outbox_priority),
            ("the outbox spends 19 non-ask calls and reserves the 20th for an ask", _check_outbox_budget),
            ("consecutive sends keep a 1 s gap", _check_outbox_gap),
            ("one topic's status edits keep a 20 s floor", _check_outbox_status_floor),
            ("a 429 pauses and retries only the unaccepted call", _check_outbox_rate_limit),
            ("an unreachable call retries with backoff", _check_outbox_backoff),
            ("notModified settles the op as success", _check_outbox_not_modified),
            ("a callback answer goes inside the 1 s gap and does not restart it", _check_outbox_unpaced_answer),
            ("a callback answer spends no budget and passes an edit the full window holds",
             _check_outbox_answer_unbudgeted),
            ("a 429 on a callback answer pauses everything for retry_after, then both go",
             _check_sender_answer_retry_after),
            ("a subagent row formats time and tokens like the Local Machine", lambda: _check_subagent_formatting(tmp)),
            ("one subagent list is posted per turn and edited per stop", lambda: _check_core_subagent_list(tmp)),
            ("a running row ticks, an older turn's list stays live, and six lists cap at five",
             lambda: _check_core_agent_turns(tmp)),
            ("the avatar is set once per bot and file", lambda: _check_avatar(tmp)),
            ("a pane permission posts the Local Machine's text with pane-route buttons, and a plan stays read-only",
             lambda: _check_core_ask_post(tmp)),
            ("a press runs answer.py once, Auto Mode takes Confirm, and a refusal regrants",
             lambda: _check_core_ask_press(tmp)),
            ("a matching notice names who answered, and a Local Machine answer beats a racing press",
             lambda: _check_core_ask_notice(tmp)),
            ("a dialog gone with no notice reads Answered in Terminal (Remote Machine), and an ended session closes last",
             lambda: _check_core_ask_terminal(tmp)),
            ("a press keys only the dialog a probe saw for its ask, and a newer request stops the binding",
             lambda: _check_core_ask_bind(tmp)),
            ("a subagent's permission leaves the main ask open, posts no ask, and keeps its waiting line",
             lambda: _check_core_ask_subagent(tmp)),
            ("a notice ends the open ask, an unknown run reopens nothing, and a refused edit is retried",
             lambda: _check_core_ask_endings(tmp)),
            ("a question set posts one message per question with the Local Machine's buttons, and waits for its dialog",
             lambda: _check_core_question_post(tmp)),
            ("a pick, toggles, and Submit run one key script for the set, and a refusal starts the set over",
             lambda: _check_core_question_press(tmp)),
            ("Other… posts a ForceReply, and only a clean reply to it becomes the typed answer",
             lambda: _check_core_question_other(tmp)),
            ("a question notice names who answered, and a dialog gone or replaced reads Answered in Terminal",
             lambda: _check_core_question_endings(tmp)),
            ("a typed answer is pasted as one clean line, never a command", _check_question_text),
            ("Hands passes the screen id, skips a stale press, and reports every job", lambda: _check_hands(tmp)),
            ("the four answer labels name the source and the machine, and one parse accepts the legacy word",
             _check_answer_labels),
            ("answer.py's output parses at the boundary", _check_hands_parse),
            ("a prompt queues while busy, goes out on Stop, skips its echo, and is marked with a durable reaction "
             "that goes ahead of its answer and of answers queued after it",
             lambda: _check_core_prompt_gate(tmp)),
            ("queued prompts leave in order, one per move into a deliverable state",
             lambda: _check_core_prompt_fifo(tmp)),
            ("a dialog holds a queued prompt with no second reply, a held check retries after 10 s, and an end "
             "drains the queue",
             lambda: _check_core_prompt_dialog(tmp)),
            ("a busy box or a quiet window right after a turn ends holds the next prompt 1 s, not 10",
             lambda: _check_core_prompt_lag(tmp)),
            ("a box drawn busy through 1100 holds in a row keeps retrying every 10 s",
             lambda: _check_core_prompt_lag_endless(tmp)),
            ("a queued prompt persists as a ref with no text and is dropped with a reply on restart",
             lambda: _check_core_prompt_restart(tmp)),
            ("each Telegram prompt's answer or error replies to it, two queued prompts each get their own, a "
             "multi-part answer replies once, and a terminal turn, an interrupted turn, or a restart threads nothing",
             lambda: _check_core_prompt_threading(tmp)),
            ("a posted answer puts a party popper on the prompt it answers, and a refused, plain, or unthreaded one "
             "puts none", lambda: _check_core_answered_reaction(tmp)),
            ("a held or failed prompt leaves no echo, so the same text typed at the terminal is echoed and its answer "
             "threads nothing", lambda: _check_core_untyped_prompt_echo(tmp)),
            ("a held message row has a 7th reply_to column only when threaded, so a v32 bridge keeps the rest, and "
             "both shapes load", lambda: _check_core_held_message_columns(tmp)),
            ("a refused call logs Telegram's error word, never text after a quote, even an uppercase word",
             lambda: _check_api_refusal_logged(tmp)),
            ("a wrapped dim suggestion is an empty box, while wrapped plain text or a plain Try \"…\" is a draft",
             _check_box_wrapped),
            ("a transcript tail posts a block once a tool call follows it, never history, a final answer, a "
             "subagent's text, or a block twice across a restart, a partial line, a replaced file, or a truncate",
             lambda: _check_transcript_tails(tmp)),
            ("in-between text goes one post at a time, blocks that queue merge, unsent progress is queued ahead "
             "of the reply and a block equal to the answer is not posted again", lambda: _check_core_progress_lane(tmp)),
            ("a reply deletes a posted progress message with the same text, drops an unsent one from the backlog, "
             "and posts the other unsent blocks merged ahead of it", lambda: _check_core_progress_reply(tmp)),
            ("the reply text and progress state are cleared when the session ends", lambda: _check_core_reply_cleared(tmp)),
            ("the main loop queues the spool batch ahead of the transcript blocks read after it",
             lambda: _check_queue_inputs_order(tmp)),
            ("every sendMessage and editMessageText turns link previews off", _check_link_previews_off),
            ("a prompt is typed line by line from stdin into an empty box only, held by a quiet window, vim normal "
             "mode, a draft, or a held lock, a failed paste is cleaned up, and no Enter lands on a dialog",
             lambda: _check_hands_prompt(tmp)),
            ("topic commands route to jobs and notes: screen, keys, rename, status, ended, read-only, stale, and "
             "a queued prompt freed by the interrupt key once it is sent", lambda: _check_core_commands(tmp)),
            ("kill confirms with a one-use 60 s button; expired, ended, refused, and failed answer; killed closes "
             "the topic KILLED", lambda: _check_core_kill_confirm(tmp)),
            ("Hands keys and kills through the pane lock and renders a screen with no lock",
             lambda: _check_hands_commands(tmp)),
            ("a /now jumps ahead of queued prompts, threads the turn's reply, and maps every refusal",
             lambda: _check_core_now(tmp)),
            ("Hands types /now into a busy box with C-x C-s, an idle box with Enter, and refuses a draft or lock",
             lambda: _check_hands_now(tmp)),
        ]
        for name, check in checks:
            try:
                check()
            except Exception as err:
                failed += 1
                print(f"FAIL {name} ({err})")
            else:
                passed += 1
                print(f"PASS {name}")
    if golden_root is not None:
        for check in (_check_golden, _check_golden_topics, _check_golden_html, _check_golden_echo,
                      _check_golden_conversation, _check_golden_subagents, _check_golden_asks,
                      _check_golden_commands, _check_commands_fixtures,
                      _check_golden_prompts, _check_box_fixtures):
            golden_passed, golden_failed = check(golden_root)
            passed += golden_passed
            failed += golden_failed
    print(f"{passed} passed, {failed} failed")
    if failed:
        return 1
    print("ALL PASSED")
    return 0
