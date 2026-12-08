"""Prints PASS/FAIL lines; exits 1 on any FAIL. argv[0], when given, is the golden dir.

The golden files are written by the Swift self-test (BridgeGoldenSelfTest.swift) from
app/Tests/hook-samples and synthesized payloads, and replayed here. The Swift side is the source of truth; the
Python side never writes them.

    bridge-golden/reducer/<case>.json
      {"case": "...", "steps": [{"sample": "local-012-UserPromptSubmit.json",
        "body": {...}, "expect": {"phase": "...", "status": "...", "finishes": false,
        "running": 0, "tasks": null}}]}
"""
from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path

import core as core_module
import model
import reducer
import service
import spool
import store
import telegram
from model import Command, CommandName, Config, Drop, DropReason, Press, Text

TOKEN = "123456789:" + "a" * 32
CHAT = -1001234567890
ALLOW = frozenset({263847120, 263847121})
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


def _check_parse() -> None:
    cfg = _cfg()
    _eq(telegram.parse_update(_message(chat={"id": -100999}), cfg), Drop(DropReason.CHAT))
    _eq(telegram.parse_update(_message(**{"from": {"id": 999}}), cfg), Drop(DropReason.SENDER))
    _eq(telegram.parse_update(_message(text=""), cfg), Drop(DropReason.SERVICE))
    _eq(telegram.parse_update(_message(text=None), cfg), Drop(DropReason.SERVICE))
    _eq(telegram.parse_update({"update_id": 1, "edited_message": {}}, cfg), Drop(DropReason.KIND))
    _eq(telegram.parse_update(_message(text="/status@otherbot"), cfg), Drop(DropReason.OTHER_BOT))
    _eq(telegram.parse_update(_message(), cfg), Text(None, 10, None, "hello"))
    _eq(telegram.parse_update(_message(text="/status", message_thread_id=7), cfg),
        Command(7, 10, CommandName.STATUS, ""))
    _eq(telegram.parse_update(_message(text="/word now"), cfg), Text(None, 10, None, "/word now"))
    ok_cb = {"update_id": 1, "callback_query": {
        "id": "cb1", "from": {"id": 263847120},
        "message": {"message_id": 5, "chat": {"id": CHAT}}, "data": "perm:tok:2"}}
    _eq(telegram.parse_update(ok_cb, cfg), Press("cb1", 5, "perm", "tok", 2))
    bad_cb = {"update_id": 1, "callback_query": {
        "id": "cb1", "from": {"id": 263847120},
        "message": {"message_id": 5, "chat": {"id": CHAT}}, "data": "nope"}}
    _eq(telegram.parse_update(bad_cb, cfg), Drop(DropReason.KIND))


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
    _eq(core.handle_spool(reader.read(core.cursor)), True)
    stats = core.last_stats
    _eq((stats.records, stats.hooks, stats.skipped, stats.poison), (3, 1, 1, 1))
    _eq(core.cursor.offset, len(raw))
    _eq(len(core.sessions), 1)
    session = core.sessions[model.SessionId("sid-1")]
    _eq(reducer.phase_label(session.live.phase), "thinking")
    snapshot = core.snapshot()
    _eq(list(snapshot.sessions), ["sid-1"])
    _eq(reducer.from_state(snapshot.sessions["sid-1"]), reducer.redact(session.live))
    _eq(core.handle_spool(reader.read(core.cursor)), False)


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


def main(argv: list[str]) -> int:
    golden_root = Path(argv[0]) if argv else None
    passed = failed = 0
    with tempfile.TemporaryDirectory() as raw:
        tmp = Path(raw)
        checks = [
            ("write_private is atomic 0600", lambda: _check_write(tmp)),
            ("load_env accepts a 0600 file and rejects unsafe ones", lambda: _check_env(tmp)),
            ("load_env validates the API base scheme and loopback", lambda: _check_api_base(tmp)),
            ("state round-trips sessions and rejects corruption", lambda: _check_state(tmp)),
            ("SafeLog writes safe fields and rejects free text", lambda: _check_log(tmp)),
            ("service unit and cron lines keep their invariants", _check_unit),
            ("parse_update enforces chat, sender, kind, and command rules", _check_parse),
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
        golden_passed, golden_failed = _check_golden(golden_root)
        passed += golden_passed
        failed += golden_failed
    print(f"{passed} passed, {failed} failed")
    if failed:
        return 1
    print("ALL PASSED")
    return 0
