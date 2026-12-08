"""Prints PASS/FAIL lines; exits 1 on any FAIL."""
from __future__ import annotations

import os
import tempfile
from pathlib import Path

import service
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
    store.save_state(path, store.Saved(last_update_id=7))
    _eq(_mode(path), 0o600)
    _eq(store.load_state(path), store.Saved(last_update_id=7))
    path.write_text('{"version":1}')
    _eq(store.load_state(path), store.Saved())
    path.write_text('{"version":1,"last_update_id":"7"}')
    _raises(store.StateError, lambda: store.load_state(path))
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


def main() -> int:
    passed = failed = 0
    with tempfile.TemporaryDirectory() as raw:
        tmp = Path(raw)
        checks = [
            ("write_private is atomic 0600", lambda: _check_write(tmp)),
            ("load_env accepts a 0600 file and rejects unsafe ones", lambda: _check_env(tmp)),
            ("load_env validates the API base scheme and loopback", lambda: _check_api_base(tmp)),
            ("state round-trips last_update_id and rejects corruption", lambda: _check_state(tmp)),
            ("SafeLog writes safe fields and rejects free text", lambda: _check_log(tmp)),
            ("service unit and cron lines keep their invariants", _check_unit),
            ("parse_update enforces chat, sender, kind, and command rules", _check_parse),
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
    print(f"{passed} passed, {failed} failed")
    if failed:
        return 1
    print("ALL PASSED")
    return 0
