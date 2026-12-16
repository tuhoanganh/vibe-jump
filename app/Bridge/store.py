"""Files under ~/.config/vibe-jump/bridge/ (dir 0700). One writer per file.

    bridge.env      0600  remote-setup, from ssh stdin   token, chat id, allowlist, host label, icon color
    vj-bridge.pyz   0600  remote-setup                   the program (zipapp)
    vj-bridge-ctl   0700  remote-setup                   the spool's only writer (sh)
    state.json      0600  the daemon                     last_update_id, spool cursor, redacted sessions, pins
    bridge.log      0600  SafeLog                        ids and counts, never prompt text or the token
    bridge.lock     0600  the daemon (flock)             single instance across systemd and cron
    linger-by-vj    0600  service.py                     present only if install turned linger on

A crash leaves the old file or the new one, never a torn one. The token is parsed
here and appears in no exception message.
"""
from __future__ import annotations

import enum
import json
import logging
import logging.handlers
import os
import re
import stat
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import NamedTuple

from model import Allowlist, Config, SessionId, StatusMeta

BRIDGE_DIR = Path("~/.config/vibe-jump/bridge").expanduser()
BAD_STATE_NAME = "state.bad.json"
BAD_STATE_MARKER = b"state.json was unreadable and its bytes could not be copied\n"
DEFAULT_API_BASE = "https://api.telegram.org"
DEFAULT_ICON_COLOR = 9367192
TOKEN_RE = re.compile(r"^[0-9]{5,20}:[A-Za-z0-9_-]{20,}$")
SAFE_FIELD_RE = re.compile(r"^[A-Za-z0-9_@.%:+-]{1,64}$")
API_BASE_RE = re.compile(r"^https?://[A-Za-z0-9_.:/-]+$")
USERNAME_RE = re.compile(r"^@?([A-Za-z0-9_]{5,32})$")
META_STEM_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
LOG_MAX_BYTES = 512 * 1024
LOG_BACKUPS = 2


class ConfigError(Exception):
    """bridge.env is unusable. str() is a reason word safe to print."""


class StateError(Exception):
    """state.json is present but unreadable."""


def write_file(path: Path, data: bytes | str, mode: int) -> None:
    path = Path(path)
    parent = path.parent
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    blob = data.encode("utf-8") if isinstance(data, str) else data
    tmp = parent / f".{path.name}.{os.urandom(4).hex()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        os.fchmod(fd, mode)
        os.write(fd, blob)
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    os.close(fd)
    os.replace(tmp, path)
    dfd = os.open(parent, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def write_private(path: Path, data: bytes | str) -> None:
    write_file(path, data, 0o600)


def _env_values(path: Path) -> dict[str, str]:
    try:
        st = os.stat(path)
    except FileNotFoundError:
        raise ConfigError("missing") from None
    except OSError:
        raise ConfigError("unreadable") from None
    if not stat.S_ISREG(st.st_mode):
        raise ConfigError("not-regular")
    if st.st_mode & 0o777 != 0o600:
        raise ConfigError("unsafe-permissions")
    if st.st_uid != os.getuid():
        raise ConfigError("not-owner")
    try:
        text = Path(path).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        raise ConfigError("unreadable") from None
    values: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            raise ConfigError("bad-line")
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip()
    return values


def load_env(path: Path) -> tuple[Config, str]:
    values = _env_values(Path(path))
    token = values.get("VJ_BRIDGE_TOKEN", "")
    if not token:
        raise ConfigError("no-token")
    if not TOKEN_RE.match(token):
        raise ConfigError("bad-token")
    try:
        chat_id = int(values.get("VJ_BRIDGE_CHAT_ID", ""), 10)
    except ValueError:
        raise ConfigError("bad-chat") from None
    if chat_id >= 0:
        raise ConfigError("bad-chat")
    allow = _parse_allow(values.get("VJ_BRIDGE_ALLOW", ""))
    try:
        icon_color = int(values.get("VJ_BRIDGE_ICON_COLOR") or str(DEFAULT_ICON_COLOR), 10)
    except ValueError:
        raise ConfigError("bad-icon") from None
    api_base = (values.get("VJ_BRIDGE_API_BASE") or DEFAULT_API_BASE).rstrip("/")
    if not API_BASE_RE.match(api_base):
        raise ConfigError("bad-api")
    config = Config(
        api_base=api_base,
        chat_id=chat_id,
        allow=allow,
        host_label=values.get("VJ_BRIDGE_HOST_LABEL", ""),
        icon_color=icon_color,
    )
    return config, token


def _parse_allow(raw: str) -> Allowlist:
    ids: set[int] = set()
    usernames: set[str] = set()
    for part in re.split(r"[,\s]+", raw.strip()):
        if not part:
            continue
        if re.fullmatch(r"[0-9]+", part):
            uid = int(part, 10)
            if uid <= 0:
                raise ConfigError("bad-allow")
            ids.add(uid)
            continue
        match = USERNAME_RE.fullmatch(part)
        if match is None:
            raise ConfigError("bad-allow")
        usernames.add(match.group(1))
    if not ids and not usernames:
        raise ConfigError("bad-allow")
    return Allowlist(frozenset(ids), frozenset(usernames))


@dataclass
class Saved:
    last_update_id: int = 0
    bot_id: int = 0
    spool_inode: int = 0
    spool_offset: int = 0
    sessions: dict[str, dict] = field(default_factory=dict)
    topics: dict[str, dict] = field(default_factory=dict)
    names: dict[str, str] = field(default_factory=dict)
    archived: list[str] = field(default_factory=list)
    panes: dict[str, str] = field(default_factory=dict)
    panes_gone: list[str] = field(default_factory=list)
    notes: list[list] = field(default_factory=list)
    messages: list[list] = field(default_factory=list)
    next_note: int = 1
    next_message: int = 1
    pins: dict[str, int] = field(default_factory=dict)
    # The MP4 hash this bot last set as its avatar. Cleared when the bot id changes, so a new token
    # sets the avatar again.
    avatar_hash: str = ""
    # Each queued prompt as [session_id, message_id], never its text, so a restart can say which it dropped.
    prompts: list[list] = field(default_factory=list)


def _stored_int(value: object) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise StateError("corrupt")
    return value


def _stored_dict(value: object, inner: type) -> dict:
    if not isinstance(value, dict):
        raise StateError("corrupt")
    for key, item in value.items():
        if not isinstance(key, str) or not isinstance(item, inner):
            raise StateError("corrupt")
    return value


def _stored_names(value: object) -> dict[str, str]:
    if not isinstance(value, dict):
        raise StateError("corrupt")
    for key, item in value.items():
        if not isinstance(key, str) or not isinstance(item, str):
            raise StateError("corrupt")
    return value


def _stored_list(value: object) -> list[str]:
    if not isinstance(value, list) or any(not isinstance(item, str) for item in value):
        raise StateError("corrupt")
    return value


def _stored_pins(value: object) -> dict[str, int]:
    if not isinstance(value, dict):
        raise StateError("corrupt")
    for key, item in value.items():
        if not isinstance(key, str):
            raise StateError("corrupt")
        _stored_int(item)
    return value


def _stored_text(value: object) -> str:
    if not isinstance(value, str):
        raise StateError("corrupt")
    return value


def _stored_notes(value: object) -> list[list]:
    if not isinstance(value, list) or any(not isinstance(item, list) for item in value):
        raise StateError("corrupt")
    return value


def load_state(path: Path) -> Saved:
    path = Path(path)
    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        return Saved()
    try:
        parsed = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        raise StateError("corrupt") from None
    if not isinstance(parsed, dict) or parsed.get("version") != 1:
        raise StateError("corrupt")
    spool = parsed.get("spool", {})
    if not isinstance(spool, dict):
        raise StateError("corrupt")
    return Saved(
        last_update_id=_stored_int(parsed.get("last_update_id", 0)),
        bot_id=_stored_int(parsed.get("bot_id", 0)),
        spool_inode=_stored_int(spool.get("inode", 0)),
        spool_offset=_stored_int(spool.get("offset", 0)),
        sessions=_stored_dict(parsed.get("sessions", {}), dict),
        topics=_stored_dict(parsed.get("topics", {}), dict),
        names=_stored_names(parsed.get("names", {})),
        archived=_stored_list(parsed.get("archived", [])),
        panes=_stored_names(parsed.get("panes", {})),
        panes_gone=_stored_list(parsed.get("panes_gone", [])),
        notes=_stored_notes(parsed.get("notes", [])),
        messages=_stored_notes(parsed.get("messages", [])),
        next_note=_stored_int(parsed.get("next_note", 1)),
        next_message=_stored_int(parsed.get("next_message", 1)),
        pins=_stored_pins(parsed.get("pins", {})),
        avatar_hash=_stored_text(parsed.get("avatar_hash", "")),
        prompts=_stored_notes(parsed.get("prompts", [])),
    )


class StateLoad(NamedTuple):
    saved: Saved
    usernames: bool
    unreadable: bool
    bad_copy: bool


def bind_bot(saved: Saved, bot_id: int, log=None) -> bool:
    """Update ids are per bot. A watermark left by another bot makes the poller ask for ids the
    server never sends, so reset it once and record which bot the watermark belongs to."""
    if saved.bot_id == bot_id:
        return False
    discarded = saved.last_update_id != 0
    if discarded and log is not None:
        log.event("state bot changed")
    saved.last_update_id = 0
    saved.bot_id = bot_id
    saved.avatar_hash = ""
    return discarded


def _write_bad(bad: Path, data: bytes) -> bool:
    try:
        bad.write_bytes(data)
    except OSError:
        return False
    try:
        os.chmod(bad, 0o600)
    except OSError:
        pass
    return True


def _set_aside_unreadable(path: Path, bad: Path) -> bool:
    """Make state.bad.json exist so the next run still turns usernames off. A rename is atomic; a
    filesystem that denies it falls back to copying the bytes, then to a marker naming the reason."""
    try:
        os.replace(path, bad)
        return True
    except OSError:
        pass
    try:
        data = path.read_bytes()
    except OSError:
        data = None
    if data is not None and _write_bad(bad, data):
        return True
    return _write_bad(bad, BAD_STATE_MARKER) or bad.exists()


def load_state_or_set_aside(path: Path) -> StateLoad:
    """A missing file is a first run. An unreadable file is renamed to state.bad.json; while that
    copy exists usernames stay off, so a later save cannot hide the problem or re-pin a username.
    If the rename is denied, a byte copy or a marker stands in, so the copy still exists."""
    path = Path(path)
    bad = path.with_name(BAD_STATE_NAME)
    if bad.exists():
        try:
            return StateLoad(load_state(path), False, False, True)
        except StateError:
            return StateLoad(Saved(), False, False, True)
    try:
        return StateLoad(load_state(path), True, False, False)
    except StateError:
        return StateLoad(Saved(), False, True, _set_aside_unreadable(path, bad))


def _ordered(mapping: dict) -> dict:
    return {key: mapping[key] for key in sorted(mapping)}


def save_state(path: Path, saved: Saved) -> None:
    payload = {
        "version": 1,
        "bot_id": saved.bot_id,
        "last_update_id": saved.last_update_id,
        "spool": {"inode": saved.spool_inode, "offset": saved.spool_offset},
        "sessions": _ordered(saved.sessions),
        "topics": _ordered(saved.topics),
        "names": _ordered(saved.names),
        "archived": sorted(saved.archived),
        "panes": _ordered(saved.panes),
        "panes_gone": sorted(saved.panes_gone),
        "notes": saved.notes,
        "messages": saved.messages,
        "next_note": saved.next_note,
        "next_message": saved.next_message,
        "pins": _ordered(saved.pins),
        "avatar_hash": saved.avatar_hash,
        "prompts": saved.prompts,
    }
    write_private(Path(path), json.dumps(payload, separators=(",", ":")) + "\n")


def read_meta(bridge_dir: Path) -> dict[SessionId, StatusMeta]:
    """Scan <bridge_dir>/meta/*.json, written by the statusLine wrapper. Never raises: a bad file is
    dropped, and an entry whose session_id does not match its file stem is dropped."""
    out: dict[SessionId, StatusMeta] = {}
    meta_dir = Path(bridge_dir) / "meta"
    try:
        paths = sorted(meta_dir.glob("*.json"))
    except OSError:
        return out
    for path in paths:
        if META_STEM_RE.fullmatch(path.stem) is None:
            continue
        try:
            parsed = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError, UnicodeDecodeError):
            continue
        meta = _parse_meta(parsed, path.stem)
        if meta is not None:
            out[meta.session_id] = meta
    return out


def _parse_meta(obj: object, stem: str) -> StatusMeta | None:
    if not isinstance(obj, dict):
        return None
    session_id = obj.get("session_id")
    if not isinstance(session_id, str) or session_id != stem:
        return None
    model = _clip(obj.get("model"), 64)
    effort = _clip(obj.get("effort"), 16)
    if effort is not None:
        effort = effort.lower()
    five_used, five_reset = _window(obj.get("five_hour"))
    seven_used, seven_reset = _window(obj.get("seven_day"))
    return StatusMeta(SessionId(session_id), model, effort, five_used, seven_used, five_reset, seven_reset,
                      _clean(obj.get("version"), 32), _path(obj.get("project_dir")),
                      _clean(obj.get("session_name"), 128))


def _clip(value: object, limit: int) -> str | None:
    if not isinstance(value, str):
        return None
    text = value.strip()
    return text[:limit] if text else None


def _clean(value: object, limit: int) -> str | None:
    if not isinstance(value, str) or _has_control(value):
        return None
    text = value.strip()
    return text[:limit] if text else None


def _path(value: object) -> str | None:
    if not isinstance(value, str) or not value.startswith("/") or len(value) > 1024 or _has_control(value):
        return None
    return value


def _has_control(text: str) -> bool:
    return any(ord(c) < 0x20 or 0x7F <= ord(c) <= 0x9F for c in text)


def _window(obj: object) -> tuple[int | None, float | None]:
    if not isinstance(obj, dict):
        return None, None
    used = obj.get("used")
    if isinstance(used, bool) or not isinstance(used, int):
        used = None
    else:
        used = max(0, min(100, used))
    reset = obj.get("resets_at")
    if isinstance(reset, bool) or not isinstance(reset, (int, float)):
        reset = None
    else:
        reset = float(reset)
    return used, reset


class _Handler(logging.handlers.RotatingFileHandler):
    def _open(self):
        fd = os.open(self.baseFilename, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        return os.fdopen(fd, self.mode, encoding=self.encoding, errors=self.errors)


class _RedactingFormatter(logging.Formatter):
    def __init__(self, token: str) -> None:
        super().__init__("%(asctime)s %(message)s")
        self._token = token

    def formatTime(self, record: logging.LogRecord, datefmt: str | None = None) -> str:
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(record.created))

    def format(self, record: logging.LogRecord) -> str:
        line = super().format(record)
        return line.replace(self._token, "<token>") if self._token else line


class SafeLog:
    """The only logger. Fields are limited to int, bool, float, Enum, None, and short ids, so a prompt or the token cannot be logged by accident."""

    def __init__(self, path: Path, token: str) -> None:
        self._token = token
        path = Path(path)
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self._log = logging.getLogger(f"vj-bridge-{id(self)}")
        self._log.setLevel(logging.INFO)
        self._log.propagate = False
        self._handler = _Handler(str(path), maxBytes=LOG_MAX_BYTES, backupCount=LOG_BACKUPS, encoding="utf-8")
        self._handler.setFormatter(_RedactingFormatter(token))
        self._log.addHandler(self._handler)

    def _field(self, value: object) -> str:
        if isinstance(value, bool):
            return "true" if value else "false"
        if isinstance(value, enum.Enum):
            return str(value.value)
        if isinstance(value, int):
            return str(value)
        if isinstance(value, float):
            return str(value)
        if value is None:
            return "-"
        if isinstance(value, str):
            if (self._token and self._token in value) or not SAFE_FIELD_RE.match(value):
                raise TypeError("unsafe log field")
            return value
        raise TypeError("unsafe log field")

    def event(self, event: str, /, **fields: object) -> None:
        if not isinstance(event, str) or not event or "\n" in event:
            raise TypeError("unsafe log name")
        if self._token and self._token in event:
            raise TypeError("unsafe log name")
        parts = [f"{key}={self._field(value)}" for key, value in fields.items()]
        self._log.info(event + (" " + " ".join(parts) if parts else ""))

    def close(self) -> None:
        self._log.removeHandler(self._handler)
        self._handler.close()
