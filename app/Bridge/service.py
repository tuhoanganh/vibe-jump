"""    python3 -I bridge/vj-bridge.pyz service install    -> service=systemd|cron|failed-<reason>
    python3 -I bridge/vj-bridge.pyz service uninstall  -> service=removed|absent|failed-<reason>
    python3 -I bridge/vj-bridge.pyz service restart    -> after an upgrade

Every step
derives from the state on disk, so a repeat finds nothing left to do.
"""
from __future__ import annotations

import fcntl
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

import store

UNIT_NAME = "vj-bridge.service"

# KillMode=process is load-bearing. /new can start the user's tmux server from
# inside this unit; the default control-group mode would kill every Claude session
# on each bridge restart. No PrivateTmp, ProtectHome, or TMUX_TMPDIR: the bridge
# must reach the user's default tmux socket. PATH starts with ~/.local/bin so a
# tmux server the bridge starts can resolve `claude`. StartLimitIntervalSec=0 keeps
# a crash loop retrying every 3 s; the ctl's 64 MB spool cap bounds the disk.
UNIT = """\
[Unit]
Description=VibeJump Telegram bridge
StartLimitIntervalSec=0

[Service]
Environment=PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/usr/bin/python3 -I %h/.config/vibe-jump/bridge/vj-bridge.pyz run
Restart=always
RestartSec=3
KillMode=process
UMask=0077

[Install]
WantedBy=default.target
"""

CRON_MARK = "# vibe-jump-bridge"
CRON_LINES = (
    "@reboot /usr/bin/python3 -I $HOME/.config/vibe-jump/bridge/vj-bridge.pyz ensure " + CRON_MARK,
    "*/5 * * * * /usr/bin/python3 -I $HOME/.config/vibe-jump/bridge/vj-bridge.pyz ensure " + CRON_MARK,
)


def _user() -> str:
    return os.environ.get("USER") or os.environ.get("LOGNAME") or ""


def _env() -> dict[str, str]:
    env = dict(os.environ)
    if "XDG_RUNTIME_DIR" not in env:
        runtime = f"/run/user/{os.getuid()}"
        if os.path.isdir(runtime):
            env["XDG_RUNTIME_DIR"] = runtime
    return env


def _run(argv: list[str], data: str | None = None) -> tuple[int, str]:
    try:
        proc = subprocess.run(
            argv,
            input=data,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            env=_env(),
            timeout=15,
        )
        return proc.returncode, proc.stdout or ""
    except (OSError, subprocess.SubprocessError):
        return 127, ""


def _systemd() -> bool:
    rc, _ = _run(["systemctl", "--user", "show-environment"])
    return rc == 0


def _has_crontab() -> bool:
    return shutil.which("crontab") is not None


def _cron_read() -> list[str] | None:
    rc, out = _run(["crontab", "-l"])
    if rc in (0, 1):
        return out.splitlines()
    return None


def _cron_write(lines: list[str]) -> bool:
    rc, _ = _run(["crontab", "-"], data="\n".join(lines) + "\n" if lines else "")
    return rc == 0


def _cron_marked(lines: list[str]) -> bool:
    return any(CRON_MARK in line for line in lines)


def _cron_strip(lines: list[str]) -> list[str]:
    return [line for line in lines if CRON_MARK not in line]


def _unit_path() -> Path:
    return Path.home() / ".config" / "systemd" / "user" / UNIT_NAME


def _linger_stamp() -> Path:
    return store.BRIDGE_DIR / "linger-by-vj"


def _enable_linger() -> None:
    user = _user()
    if not user:
        return
    rc, out = _run(["loginctl", "show-user", user, "-p", "Linger"])
    if rc == 0 and "Linger=no" in out:
        rc, _ = _run(["loginctl", "enable-linger", user])
        if rc == 0:
            try:
                store.write_private(_linger_stamp(), "")
            except OSError:
                pass


def _lock_free(path: Path) -> bool:
    if not path.exists():
        return True
    try:
        fd = os.open(path, os.O_RDWR)
    except OSError:
        return True
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return True
    except BlockingIOError:
        return False
    except OSError:
        return True
    finally:
        os.close(fd)


def _lock_held(path: Path) -> bool:
    if not path.exists():
        return False
    try:
        fd = os.open(path, os.O_RDWR)
    except OSError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except BlockingIOError:
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


def install() -> str:
    _enable_linger()
    if _systemd():
        unit = _unit_path()
        try:
            unit.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
            current = unit.read_text(encoding="utf-8") if unit.exists() else None
        except OSError:
            return "failed-unit-read"
        if current != UNIT:
            try:
                store.write_file(unit, UNIT, 0o644)
            except OSError:
                return "failed-unit-write"
        _run(["systemctl", "--user", "daemon-reload"])
        rc, _ = _run(["systemctl", "--user", "enable", UNIT_NAME])
        if rc != 0:
            return "failed-enable"
        if (store.BRIDGE_DIR / "bridge.env").exists():
            rc, _ = _run(["systemctl", "--user", "restart", UNIT_NAME])
            if rc != 0:
                return "failed-restart"
        lines = _cron_read()
        if lines and _cron_marked(lines):
            if not _cron_write(_cron_strip(lines)):
                return "failed-crontab"
        return "systemd"
    if not _has_crontab():
        return "failed-no-crontab"
    lines = _cron_read()
    if lines is None:
        return "failed-crontab-read"
    if not _cron_marked(lines):
        if not _cron_write(lines + list(CRON_LINES)):
            return "failed-crontab"
    ensure()
    return "cron"


def uninstall() -> str:
    unit = _unit_path()
    stamp = _linger_stamp()
    present = unit.exists() or stamp.exists()
    _run(["systemctl", "--user", "disable", "--now", UNIT_NAME])
    if unit.exists():
        try:
            unit.unlink()
        except OSError:
            return "failed-unit-remove"
        present = True
    _run(["systemctl", "--user", "daemon-reload"])
    lines = _cron_read()
    if lines and _cron_marked(lines):
        present = True
        if not _cron_write(_cron_strip(lines)):
            return "failed-crontab"
    deadline = time.monotonic() + 10.0
    while not _lock_free(store.BRIDGE_DIR / "bridge.lock"):
        if time.monotonic() >= deadline:
            break
        time.sleep(0.2)
    if stamp.exists():
        user = _user()
        if user:
            _run(["loginctl", "disable-linger", user])
        try:
            stamp.unlink()
        except OSError:
            pass
    return "removed" if present else "absent"


def ensure() -> str:
    lock = store.BRIDGE_DIR / "bridge.lock"
    if _lock_held(lock):
        return "running"
    try:
        store.BRIDGE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    except OSError:
        return "failed-mkdir"
    subprocess.Popen(
        [sys.executable, "-I", sys.argv[0], "run"],
        start_new_session=True,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        close_fds=True,
    )
    return "started"


def restart() -> str:
    if _systemd():
        rc, _ = _run(["systemctl", "--user", "restart", UNIT_NAME])
        return "restarted" if rc == 0 else "failed-restart"
    ensure()
    return "cron"
