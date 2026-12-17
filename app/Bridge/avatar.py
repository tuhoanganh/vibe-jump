"""The Remote Machine bot's animated creature avatar.

The MP4 ships inside vj-bridge.pyz (see remote-setup: the zipapp carries it beside the .py files).
setMyProfilePhoto takes it as multipart with `attach://anim`, and the recorded hash in state.json makes
the call happen only when the bot or the file changes. A failure is one metadata-only log line and a
retry on the next connect, never in a loop.
"""
from __future__ import annotations

import hashlib
import json
import os
import sys
import zipfile
from pathlib import Path

from model import Ok

NAME = "creature-B-ember.mp4"
FILENAME = "creature.mp4"
CONTENT_TYPE = "video/mp4"
MAIN_FRAME = 3.5
SEND_TIMEOUT_S = 30.0


def load() -> bytes | None:
    """The committed MP4 next to this file (source runs and tests), else the one inside the pyz."""
    try:
        return Path(__file__).with_name(NAME).read_bytes()
    except OSError:
        pass
    try:
        with zipfile.ZipFile(os.path.abspath(sys.argv[0])) as archive:
            return archive.read(NAME)
    except (OSError, KeyError, ValueError, zipfile.BadZipFile):
        return None


def digest(blob: bytes) -> str:
    return hashlib.sha256(blob).hexdigest()


def ensure(api, saved, log) -> bool:
    """Set this bot's avatar when state.json does not already record this exact file for this bot.
    Returns True when state changed and the caller must commit it."""
    blob = load()
    if blob is None:
        log.event("avatar absent")
        return False
    hash_value = digest(blob)
    if saved.avatar_hash == hash_value:
        return False
    photo = json.dumps(
        {"type": "animated", "animation": "attach://anim", "main_frame_timestamp": MAIN_FRAME}
    )
    result = api.call_multipart(
        "setMyProfilePhoto",
        {"photo": photo},
        {"anim": (FILENAME, CONTENT_TYPE, blob)},
        SEND_TIMEOUT_S,
    )
    if not isinstance(result, Ok):
        log.event("avatar failed", code=getattr(result, "code", None))
        return False
    saved.avatar_hash = hash_value
    log.event("avatar set", bytes=len(blob))
    return True
