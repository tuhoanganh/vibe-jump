#!/bin/sh
VJ_VERSION=36
# vibe-jump remote setup. Run on the Remote Machine:  ssh <opts> user@host 'sh -s' < remote-setup.sh
# Idempotent. Installs (1) a claude() wrapper block in ~/.bashrc (and ~/.zshrc if present),
# (2) a tmux.conf block, (3) VibeJump command hooks in ~/.claude/settings.json (needs python3;
# they stay silent unless the VibeJump tunnel has written ~/.config/vibe-jump/hook.curlrc),
# (4) ~/.config/vibe-jump/version, (5) a statusLine wrapper in front of the existing statusLine command
# (statusline.sh posts the statusLine JSON to the app, then runs the original command, which is kept in
# statusline.next; statusline.py edits settings.json). Old vibe-jump blocks are replaced.
# Remove only the hooks, the wrapper and the curl config:  ssh <host> 'sh -s -- --uninstall-hooks' < remote-setup.sh
# Remove everything (hooks, statusLine wrapper, rc and tmux blocks, ~/.config/vibe-jump), keeping the backups:
#   ssh <host> 'sh -s -- --uninstall' < remote-setup.sh
# POSIX sh, no sed -i (works on Linux, macOS, FreeBSD).

# vj_strip <file> <start-marker> <end-marker>: remove the marked block(s); an unterminated
# start marker leaves the following lines untouched.
vj_strip() {
  [ -f "$1" ] || return 0
  awk -v s="$2" -v e="$3" '
    !skip && $0 == s { skip = 1; buf = ""; next }
    skip { buf = buf $0 "\n"; if ($0 == e) { skip = 0; buf = "" } ; next }
    { print }
    END { if (skip) printf "%s", buf }
  ' "$1" > "$1.vj.$$" && cat "$1.vj.$$" > "$1"
  rm -f "$1.vj.$$"
}

# vj_nl <file>: make sure the file ends with a newline (or is empty)
vj_nl() {
  if [ -s "$1" ] && [ -n "$(tail -c1 "$1" 2>/dev/null)" ]; then echo >> "$1"; fi
}

# vj_hooks <install|uninstall>: merge or remove the VibeJump hooks in ~/.claude/settings.json.
# Prints "changed" or "unchanged" and exits 0, or prints a one-line reason and exits 1.
vj_hooks() {
python3 -I - "$1" <<'VJ_PY'
import json, os, sys, time

MARKER = "vibe-jump/hook.curlrc"
CMD = r"""f="$HOME/.config/vibe-jump/hook.curlrc"; [ -r "$f" ] && curl -sf --connect-timeout 1 -m 3 -K "$f" -H "X-VJ-Pane: $TMUX_PANE" --data-binary @- -o /dev/null; exit 0"""
PERMISSION_CMD = r"""f="$HOME/.config/vibe-jump/hook.curlrc"; [ -r "$f" ] && curl -sf --connect-timeout 1 -m 86400 -K "$f" -H "X-VJ-Pane: $TMUX_PANE" --data-binary @-; exit 0"""
EVENTS = [("SessionStart", "startup|resume|clear|fork"), ("UserPromptSubmit", None), ("PreToolUse", None),
          ("PermissionRequest", None), ("PostToolUse", None), ("Notification", None), ("Stop", None), ("SessionEnd", None),
          ("PreCompact", None), ("PostCompact", None), ("StopFailure", None), ("SubagentStart", None),
          ("SubagentStop", None), ("TaskCreated", None), ("TaskCompleted", None)]
BRIDGE_MARKER = "vibe-jump/bridge/"
BRIDGE_CMD = r"""f="$HOME/.config/vibe-jump/bridge/vj-bridge-ctl"; if [ -x "$f" ]; then exec "$f" hook; fi; cat >/dev/null; exit 0"""
BRIDGE_TIMEOUT = 5


class Fail(Exception):
    pass


def ours(h):
    return isinstance(h, dict) and isinstance(h.get("command"), str) and MARKER in h["command"]


def count(g):
    hs = g.get("hooks") if isinstance(g, dict) else None
    return sum(1 for h in hs if ours(h)) if isinstance(hs, list) else 0


def desired(name, matcher):
    g = {"matcher": matcher} if matcher else {}
    held = name == "PermissionRequest"
    g["hooks"] = [{"type": "command", "command": PERMISSION_CMD if held else CMD, "timeout": 86400 if held else 5}]
    return g


def is_current(s):
    ev = s.get("hooks")
    if not isinstance(ev, dict):
        return False
    if sum(count(g) for v in ev.values() if isinstance(v, list) for g in v) != len(EVENTS):
        return False
    for name, matcher in EVENTS:
        v = ev.get(name)
        gs = [g for g in v if count(g) > 0] if isinstance(v, list) else []
        if len(gs) != 1 or gs[0] != desired(name, matcher):
            return False
    return True


def bridge_ours(h):
    return isinstance(h, dict) and isinstance(h.get("command"), str) and BRIDGE_MARKER in h["command"]


def bridge_count(g):
    hs = g.get("hooks") if isinstance(g, dict) else None
    return sum(1 for h in hs if bridge_ours(h)) if isinstance(hs, list) else 0


def bridge_desired(name, matcher):
    g = {"matcher": matcher} if matcher else {}
    g["hooks"] = [{"type": "command", "command": BRIDGE_CMD, "timeout": BRIDGE_TIMEOUT}]
    return g


def bridge_current(s):
    ev = s.get("hooks")
    if not isinstance(ev, dict):
        return False
    if sum(bridge_count(g) for v in ev.values() if isinstance(v, list) for g in v) != len(EVENTS):
        return False
    for name, matcher in EVENTS:
        v = ev.get(name)
        gs = [g for g in v if bridge_count(g) > 0] if isinstance(v, list) else []
        if len(gs) != 1 or gs[0] != bridge_desired(name, matcher):
            return False
    return True


def uninstalling(s):
    if "hooks" not in s:
        return s
    ev = s["hooks"]
    if not isinstance(ev, dict):
        raise Fail('"hooks" is not an object')
    removed = False
    kept = {}
    for name, groups in ev.items():
        if not isinstance(groups, list):
            kept[name] = groups
            continue
        keep, touched = [], False
        for g in groups:
            hs = g.get("hooks") if isinstance(g, dict) else None
            if not (isinstance(hs, list) and any(ours(h) for h in hs)):
                keep.append(g)
                continue
            touched = True
            rest = [h for h in hs if not ours(h)]
            if rest:
                keep.append({**g, "hooks": rest})
        if not touched:
            kept[name] = groups
            continue
        removed = True
        if keep:
            kept[name] = keep
    if not removed:
        return s
    out = {k: v for k, v in s.items() if k != "hooks"} if not kept else {**s, "hooks": kept}
    return out


def bridge_removing(s):
    if "hooks" not in s:
        return s
    ev = s["hooks"]
    if not isinstance(ev, dict):
        raise Fail('"hooks" is not an object')
    removed = False
    kept = {}
    for name, groups in ev.items():
        if not isinstance(groups, list):
            kept[name] = groups
            continue
        keep, touched = [], False
        for g in groups:
            hs = g.get("hooks") if isinstance(g, dict) else None
            if not (isinstance(hs, list) and any(bridge_ours(h) for h in hs)):
                keep.append(g)
                continue
            touched = True
            rest = [h for h in hs if not bridge_ours(h)]
            if rest:
                keep.append({**g, "hooks": rest})
        if not touched:
            kept[name] = groups
            continue
        removed = True
        if keep:
            kept[name] = keep
    if not removed:
        return s
    out = {k: v for k, v in s.items() if k != "hooks"} if not kept else {**s, "hooks": kept}
    return out


def bridge_installing(s):
    top = dict(bridge_removing(s))
    ev = top.setdefault("hooks", {})
    if not isinstance(ev, dict):
        raise Fail('"hooks" is not an object')
    ev = dict(ev)
    top["hooks"] = ev
    for name, matcher in EVENTS:
        if name in ev:
            if not isinstance(ev[name], list):
                raise Fail("hooks.%s is not an array" % name)
            ev[name] = ev[name] + [bridge_desired(name, matcher)]
        else:
            ev[name] = [bridge_desired(name, matcher)]
    return top


def uninstalling_all(s):
    return bridge_removing(uninstalling(s))


def installing(s):
    if is_current(s) and bridge_current(s):
        return s
    top = uninstalling(s)
    top = dict(top)
    ev = top.setdefault("hooks", {})
    if not isinstance(ev, dict):
        raise Fail('"hooks" is not an object')
    ev = dict(ev)
    top["hooks"] = ev
    for name, matcher in EVENTS:
        if name in ev:
            if not isinstance(ev[name], list):
                raise Fail("hooks.%s is not an array" % name)
            ev[name] = ev[name] + [desired(name, matcher)]
        else:
            ev[name] = [desired(name, matcher)]
    return bridge_installing(top)


def stringify(o):
    return json.dumps(o, indent=2, ensure_ascii=False) + "\n"


def apple(o):
    return json.dumps(o, indent=2, separators=(",", " : "), sort_keys=True, ensure_ascii=False).replace("/", "\\/") + "\n"


def create_excl(path, data, mode):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.fchmod(fd, mode)
        os.write(fd, data)
        os.fsync(fd)
    finally:
        os.close(fd)


def write_backup(data, target, mode):
    stem = "%s.vibejump-%s" % (target, time.strftime("%Y%m%d-%H%M%S"))
    for n in range(1000):
        path = stem + (".bak" if n == 0 else "-%d.bak" % n)
        try:
            create_excl(path, data, mode)
            return
        except FileExistsError:
            continue
    raise Fail("could not pick a free backup name")


def write_atomic(data, target, mode):
    d, b = os.path.split(target)
    tmp = os.path.join(d, ".%s.vibejump-tmp-%s" % (b, os.urandom(4).hex()))
    try:
        create_excl(tmp, data, mode)
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def read(target):
    try:
        with open(target, "rb") as f:
            return f.read()
    except FileNotFoundError:
        return None


def apply(transform):
    target = os.path.realpath(os.path.join(os.environ["HOME"], ".claude", "settings.json"))
    for _ in range(3):
        original = read(target)
        try:
            text = original.decode("utf-8") if original is not None else "{}"
            parsed = json.loads(text)
        except ValueError:
            raise Fail("settings.json is not valid JSON")
        if not isinstance(parsed, dict):
            raise Fail("settings.json top level is not an object")
        result = transform(parsed)
        if result == parsed:
            return False
        if read(target) != original:
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        mode = 0o600
        render = stringify
        if original is not None:
            mode = os.stat(target).st_mode & 0o7777
            if text == apple(parsed):
                render = apple
            write_backup(original, target, mode)
        write_atomic(render(result).encode("utf-8"), target, mode)
        return True
    raise Fail("settings.json kept changing, nothing was written")


try:
    handler = {"install": installing, "uninstall": uninstalling_all,
               "bridge-install": bridge_installing, "bridge-uninstall": bridge_removing}.get(sys.argv[1], uninstalling)
    changed = apply(handler)
    print("changed" if changed else "unchanged")
except Fail as e:
    print(e)
    sys.exit(1)
except Exception as e:
    print("%s: %s" % (type(e).__name__, e))
    sys.exit(1)
VJ_PY
}

VJ_DIR="$HOME/.config/vibe-jump"

# vj_reason <text>: one short space-free token for a key=value field
vj_reason() { printf '%s' "$1" | tr '\n' ' ' | tr -c 'A-Za-z0-9._' _ | cut -c1-40; }

# vj_put <mode> <dest>: stdin to dest, atomically. The temp is 0600 from creation,
# so a secret is never world-readable before the final chmod.
vj_put() {
  (
    umask 077
    cat > "$2.vj.$$" && chmod "$1" "$2.vj.$$" && mv -f "$2.vj.$$" "$2" || { rm -f "$2.vj.$$"; exit 1; }
  )
}

vj_sl_sh() {
cat <<'VJ_SL_SH'
#!/bin/sh
# VibeJump statusLine wrapper: posts the statusLine JSON to the app in the background, then pipes the
# same JSON to the original statusLine command (statusline.next), whose output is the status line.
d="$HOME/.config/vibe-jump"
input=$(cat; echo x); input=${input%x}
if [ -r "$d/hook.curlrc" ] && command -v curl >/dev/null 2>&1; then
  { printf '%s' "$input" | curl -sf --connect-timeout 1 -m 2 -K "$d/hook.curlrc" -H "X-VJ-Kind: statusline" --data-binary @- -o /dev/null; } >/dev/null 2>&1 &
fi
# The bridge reads model, effort, and usage from meta/, not the spool, so a render during an outage cannot fill it.
if [ -d "$d/bridge" ] && [ -r "$d/statusline.py" ] && command -v python3 >/dev/null 2>&1; then
  { printf '%s' "$input" | python3 -I "$d/statusline.py" meta; } >/dev/null 2>&1 &
fi
if [ -s "$d/statusline.next" ]; then
  printf '%s' "$input" | sh -c "$(cat "$d/statusline.next")"
fi
exit 0
VJ_SL_SH
}

# statusline.py <install|ensure|uninstall>: the settings.json edit is a copy of vj_hooks' apply code, kept
# separate so the hooks path stays untouched. Prints "changed", "unchanged" or "skipped-<reason>".
vj_sl_py() {
cat <<'VJ_SL_PY'
import json, os, re, sys, time

MARKER = "vibe-jump/statusline.sh"
D = os.path.join(os.environ["HOME"], ".config", "vibe-jump")
NEXT = os.path.join(D, "statusline.next")
OURS = 'sh "%s/statusline.sh"' % D


class Fail(Exception):
    pass


class Skip(Exception):
    pass


def ours(sl):
    return isinstance(sl, dict) and isinstance(sl.get("command"), str) and MARKER in sl["command"]


def installing(s, plan):
    if "statusLine" not in s:
        plan["next"] = b""
        return {**s, "statusLine": {"type": "command", "command": OURS}}
    sl = s["statusLine"]
    if ours(sl):
        return s
    cmd = sl.get("command") if isinstance(sl, dict) else None
    if not isinstance(sl, dict) or sl.get("type") != "command" or not isinstance(cmd, str) or not cmd.strip():
        raise Skip("unsupported")
    plan["next"] = cmd.encode("utf-8")
    return {**s, "statusLine": {**sl, "command": OURS}}


def uninstalling(s, plan):
    sl = s.get("statusLine")
    if not ours(sl):
        return s
    nxt = read(NEXT)
    if nxt:
        return {**s, "statusLine": {**sl, "command": nxt.decode("utf-8")}}
    return {k: v for k, v in s.items() if k != "statusLine"}


def stringify(o):
    return json.dumps(o, indent=2, ensure_ascii=False) + "\n"


def apple(o):
    return json.dumps(o, indent=2, separators=(",", " : "), sort_keys=True, ensure_ascii=False).replace("/", "\\/") + "\n"


def create_excl(path, data, mode):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.fchmod(fd, mode)
        os.write(fd, data)
        os.fsync(fd)
    finally:
        os.close(fd)


def write_backup(data, target, mode):
    stem = "%s.vibejump-%s" % (target, time.strftime("%Y%m%d-%H%M%S"))
    for n in range(1000):
        path = stem + (".bak" if n == 0 else "-%d.bak" % n)
        try:
            create_excl(path, data, mode)
            return
        except FileExistsError:
            continue
    raise Fail("could not pick a free backup name")


def write_atomic(data, target, mode):
    d, b = os.path.split(target)
    tmp = os.path.join(d, ".%s.vibejump-tmp-%s" % (b, os.urandom(4).hex()))
    try:
        create_excl(tmp, data, mode)
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def read(target):
    try:
        with open(target, "rb") as f:
            return f.read()
    except FileNotFoundError:
        return None


def apply(transform, plan):
    target = os.path.realpath(os.path.join(os.environ["HOME"], ".claude", "settings.json"))
    for _ in range(3):
        original = read(target)
        try:
            text = original.decode("utf-8") if original is not None else "{}"
            parsed = json.loads(text)
        except ValueError:
            raise Fail("settings.json is not valid JSON")
        if not isinstance(parsed, dict):
            raise Fail("settings.json top level is not an object")
        plan.clear()
        result = transform(parsed, plan)
        if result == parsed:
            return False
        if read(target) != original:
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        mode = 0o600
        render = stringify
        if original is not None:
            mode = os.stat(target).st_mode & 0o7777
            if text == apple(parsed):
                render = apple
            write_backup(original, target, mode)
        if "next" in plan:
            os.makedirs(D, exist_ok=True)
            write_atomic(plan["next"], NEXT, 0o600)
        write_atomic(render(result).encode("utf-8"), target, mode)
        return True
    raise Fail("settings.json kept changing, nothing was written")


def _window(value):
    if not isinstance(value, dict):
        return None
    used = value.get("used_percentage")
    if isinstance(used, bool) or not isinstance(used, (int, float)):
        used = 0
    used = min(100, max(0, used))
    resets = value.get("resets_at")
    resets = float(resets) if isinstance(resets, (int, float)) and not isinstance(resets, bool) else None
    return {"used": round(used), "resets_at": resets}


def _text(value):
    if not isinstance(value, str):
        return None
    value = value.strip()
    return value or None


def _control(value):
    return any(ord(c) < 0x20 or 0x7F <= ord(c) <= 0x9F for c in value)


def _clean(value, limit):
    if not isinstance(value, str) or _control(value):
        return None
    value = value.strip()
    return value[:limit] if value else None


def _path(value):
    if not isinstance(value, str) or not value.startswith("/") or len(value) > 1024 or _control(value):
        return None
    return value


# Never prints, always exits 0, and rewrites the file only when its bytes change.
def _meta():
    bridge = os.path.join(D, "bridge")
    if not os.path.isdir(bridge):
        return
    try:
        obj = json.loads(sys.stdin.buffer.read().decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return
    if not isinstance(obj, dict):
        return
    sid = obj.get("session_id")
    if not isinstance(sid, str) or re.fullmatch(r"[A-Za-z0-9_-]{1,64}", sid) is None:
        return
    model = obj.get("model")
    model_name = _text(model.get("display_name")) if isinstance(model, dict) else None
    if model_name is not None:
        model_name = model_name[:64]
    effort = obj.get("effort")
    effort_level = _text(effort.get("level")) if isinstance(effort, dict) else None
    if effort_level is not None:
        effort_level = effort_level.lower()[:16]
    limits = obj.get("rate_limits")
    limits = limits if isinstance(limits, dict) else {}
    workspace = obj.get("workspace")
    project_dir = _path(workspace.get("project_dir")) if isinstance(workspace, dict) else None
    payload = {"session_id": sid, "model": model_name, "effort": effort_level,
               "five_hour": _window(limits.get("five_hour")),
               "seven_day": _window(limits.get("seven_day")),
               "version": _clean(obj.get("version"), 32), "project_dir": project_dir,
               "session_name": _clean(obj.get("session_name"), 128)}
    data = (json.dumps(payload, separators=(",", ":"), sort_keys=True) + "\n").encode("utf-8")
    meta_dir = os.path.join(bridge, "meta")
    target = os.path.join(meta_dir, sid + ".json")
    if read(target) == data:
        return
    os.makedirs(meta_dir, mode=0o700, exist_ok=True)
    try:
        os.chmod(meta_dir, 0o700)
    except OSError:
        pass
    write_atomic(data, target, 0o600)


if len(sys.argv) > 1 and sys.argv[1] == "meta":
    try:
        _meta()
    except BaseException:
        pass
    sys.exit(0)


try:
    if sys.argv[1] == "uninstall":
        changed = apply(uninstalling, {})
        try:
            os.unlink(NEXT)
        except FileNotFoundError:
            pass
    else:
        changed = apply(installing, {})
    print("changed" if changed else "unchanged")
except Skip as e:
    print("skipped-%s" % e)
except Fail as e:
    print(e)
    sys.exit(1)
except Exception as e:
    print("%s: %s" % (type(e).__name__, e))
    sys.exit(1)
VJ_SL_PY
}

# answer.py <pane> <yes|always|auto|no> [--by vibejump|telegram] [--screen <id>], request text on stdin: answers
# Claude's permission dialog in that pane, for `vibe-jump --answer` over ssh and for the Telegram bridge on this host.
# answer.py <pane> --check, request text on stdin: prints whether that pane shows a permission dialog, and the
# dialog's screen id when it shows that request.
# answer.py <pane> question [--by vibejump|telegram] [--screen <id>], {"questions": [...], "answers": [...]} on
# stdin: answers Claude's question dialog with a key script. `answer.py <pane> question --check` with
# {"questions": [...]} prints whether the pane shows a question dialog, and its screen id while it shows those
# questions untouched.
vj_answer_py() {
cat <<'VJ_ANSWER_PY'
"""Answers Claude's permission dialog in a tmux pane only when the pane shows one for the expected request and
the dialog offers the choice. It prints one JSON line and never echoes the request or option text, which can hold
the command.

A command dialog matches only when the command fills whole lines, so `git push` never answers
`git push --force`. --screen binds the answer to one dialog: the hash of its request text, which --check reports.

A question dialog, as Claude Code 2.1.345 draws it, takes a key script instead of a digit. Enter picks and moves on
in a single select. In a multi select Enter toggles, pasted text ticks the `Type something else` row, and Enter on
the Submit or Next row moves on. Free text is pasted into the `Type something else` row, and a set of several
questions ends on a review screen whose Enter is sent only when it lists exactly the answers given. Every key waits
for the screen the key before it should have made, and the script stops at the first screen it does not expect.
No Enter is ever sent on an empty `Type something else` row: Claude 2.1.332 cancelled every answer on one.
question --check reports a dialog for any screen that ends in a question footer, parsed or not, so the bridge
keeps an ask it cannot bind open instead of taking the dialog for answered.

A per-pane lock in ~/.config/vibe-jump/locks covers the capture, the keys, and the clear poll. An answer that
finds the lock held, or that comes within QUIET_S of the pane's last key, sends nothing: it may have been meant
for the dialog that key answered. After a cleared answer given --by, the notice {pane, choice, by, request} goes
to the bridge's spool when the bridge is installed.
"""
import fcntl, hashlib, json, os, re, subprocess, sys, time, unicodedata

RULE = re.compile(r"^\s*─+\s*$")
QUESTION = re.compile(r"^\s*Do you want to .+\?\s*$")
OPTION = re.compile(r"^[\s❯>]*(\d+)\.\s+(\S.*?)\s*$")
CHOICES = {
    "yes": lambda text: text == "Yes",
    "always": lambda text: text.startswith("Yes,") and "auto mode" not in text
        and re.search(r"don.t ask again|always allow|accept edits|this session", text, re.I) is not None,
    "auto": lambda text: text.startswith("Yes,") and "auto mode" in text,
    "no": lambda text: re.match(r"No\b", text) is not None,
}
COMMAND_DIALOG = "Bashcommand"
CONFIG = os.path.join(os.path.expanduser("~"), ".config", "vibe-jump")
QUIET_S = 2
NOTIFY_TIMEOUT_S = 2
MAX_REQUEST = 8000
MAX_QUESTIONS_REQUEST = 32000
BUSY = "Another answer just ran, so nothing was sent."

# Rows sit at column 2: the cursor or a space, then the number. Option descriptions are indented further.
NUMBERED = re.compile(r"^  ([❯ ]) (\d+)\. (\S.*?)\s*$")
CURSOR = re.compile(r"^  ❯ +(\S.*?)\s*$")
CHECKBOX = re.compile(r"^\[(.)\]\s*(.*)$")
PLACEHOLDER = re.compile(r"^Type something else$")
MOVE_ON = ("Submit", "Next")
REVIEW_ROWS = {1: "Submit answers", 2: "Cancel"}
KEYS = ("Down", "Up", "Enter")
MAX_TEXT = 500
STEP_S = 3
POLL_S = 0.1
MAX_MOVES = 12
NO_QUESTION = "Claude shows no question in that pane."
OTHER_QUESTION = "Claude's question is another one, so nothing was sent."
CHANGED_QUESTION = "Claude's question changed, so nothing was sent."
TOUCHED = "Claude's question is already being answered in the terminal, so nothing was sent."
PARTIAL = "Claude's question didn't take the whole answer. Finish it in the terminal."

def tmux(*args):
    try:
        return subprocess.run(["tmux", *args], capture_output=True).stdout.decode("utf-8", "replace")
    except OSError:
        return ""

def squash(text):
    return re.sub(r"\s+", "", text)

def request_key(expect):
    return squash(expect)[:160]

def fingerprint(expect):
    """Names the request in a notice without its text. The bridge computes the same value for its ask."""
    return hashlib.sha256(request_key(expect).encode("utf-8")).hexdigest()[:16]

def screen_id(request):
    return hashlib.sha256(squash("".join(request)).encode("utf-8")).hexdigest()[:16]

def dialog(screen):
    """The permission dialog at the bottom of the screen, as (request lines, [[digit, option text]]), or None."""
    lines = screen.splitlines()
    asks = [i for i, line in enumerate(lines) if QUESTION.match(line)]
    if not asks:
        return None
    q = asks[-1]
    options, i = [], q + 1
    while i < len(lines) and lines[i].strip():
        m = OPTION.match(lines[i])
        if m:
            options.append([int(m[1]), m[2]])
        elif options:
            options[-1][1] += " " + lines[i].strip()
        else:
            return None
        i += 1
    # Claude's prompt box below the options means the dialog was answered and this is its leftover text.
    if any(RULE.match(line) for line in lines[i:]):
        return None
    if len(options) < 2 or [n for n, _ in options] != list(range(1, len(options) + 1)) or options[0][1] != "Yes":
        return None
    top = max((j for j in range(q) if RULE.match(lines[j])), default=-1)
    return tuple(lines[top + 1:q + 1]), options

def shows(found, expect):
    if found is None or not expect.strip():
        return False
    lines = [squash(line) for line in found[0]]
    if next((line for line in lines if line), "") != COMMAND_DIALOG:
        return request_key(expect) in "".join(lines)
    want = squash(expect)
    for start in range(len(lines)):
        run = ""
        for line in lines[start:]:
            run += line
            if run == want:
                return True
            if len(run) > len(want):
                break
    return False

def answer(pane, choice, expect, screen):
    found = dialog(tmux("capture-pane", "-p", "-t", pane))
    if found is None:
        return {"ok": False, "dialog": False, "error": "Claude shows no permission prompt in that pane."}
    request, options = found
    if screen is not None and screen_id(request) != screen:
        return {"ok": False, "dialog": False, "error": "Claude's prompt changed, so nothing was sent."}
    if not shows(found, expect):
        return {"ok": False, "dialog": True, "error": "Claude's prompt is for another request, so nothing was sent."}
    digit = next((n for n, text in options if CHOICES[choice](text)), None)
    if digit is None or digit > 9:
        return {"ok": False, "dialog": True, "error": f"Claude's prompt has no {choice} option, so nothing was sent."}
    tmux("send-keys", "-t", pane, str(digit))
    for _ in range(8):
        time.sleep(0.25)
        after = dialog(tmux("capture-pane", "-p", "-t", pane))
        if after is None or after[0] != request:
            return {"ok": True, "option": digit, "cleared": True}
    return {"ok": True, "option": digit, "cleared": False}

def free_text(raw):
    """A typed answer as one pasteable line, or None. Control and format characters become spaces, and a leading
    / or ! is refused: if the dialog left before the paste, the text would run as a command in Claude's prompt."""
    if not isinstance(raw, str):
        return None
    text = " ".join("".join(" " if unicodedata.category(c) in ("Cc", "Cf", "Cs", "Zl", "Zp") else c for c in raw).split())
    if not text or len(text) > MAX_TEXT or text[0] in "/!":
        return None
    return text

def questions_key(questions):
    """The questions as the bridge writes them for a probe. A notice names them by its fingerprint."""
    return json.dumps({"questions": questions}, sort_keys=True, ensure_ascii=False, separators=(",", ":"))

def parse_questions(raw, answered):
    """(questions, answers) from the request on stdin, or None. Answers are option indexes or one free text."""
    try:
        body = json.loads(raw)
    except (ValueError, RecursionError):
        return None
    items = body.get("questions") if isinstance(body, dict) else None
    if not isinstance(items, list) or not 1 <= len(items) <= 8:
        return None
    questions = []
    for item in items:
        if not isinstance(item, dict):
            return None
        q = {"question": item.get("question"), "header": item.get("header"), "options": item.get("options"),
             "multiSelect": item.get("multiSelect")}
        if not isinstance(q["question"], str) or not q["question"].strip() or not isinstance(q["header"], str) \
                or not isinstance(q["multiSelect"], bool) or not isinstance(q["options"], list) \
                or not 1 <= len(q["options"]) <= 9 or not all(isinstance(o, str) and o.strip() for o in q["options"]):
            return None
        questions.append(q)
    if not answered:
        return questions, None
    raw_answers = body.get("answers")
    if not isinstance(raw_answers, list) or len(raw_answers) != len(questions):
        return None
    answers = []
    for q, a in zip(questions, raw_answers):
        if not isinstance(a, dict) or len(a) != 1:
            return None
        if "text" in a:
            text = free_text(a["text"])
            if text is None:
                return None
            answers.append({"text": text})
            continue
        picks = a.get("options")
        if not isinstance(picks, list) or not picks \
                or not all(type(p) is int and 0 <= p < len(q["options"]) for p in picks) \
                or len(set(picks)) != len(picks) or (not q["multiSelect"] and len(picks) != 1):
            return None
        answers.append({"options": sorted(picks)})
    return questions, answers

def unbox(text):
    """A row's text without a multi select's checkbox, and whether the box is ticked (None: no box)."""
    m = CHECKBOX.match(text)
    return (m[1] != " ", m[2]) if m else (None, text)

def rows_of(lines):
    """Each numbered row as [number, text, cursor], and the cursor's row when it has no number (Submit, Next)."""
    rows = []
    for line in lines:
        m = NUMBERED.match(line)
        if m:
            rows.append([int(m[2]), m[3], m[1] == "❯"])
            continue
        m = CURSOR.match(line)
        if m:
            rows.append([None, m[1], True])
    return rows

def asking(screen):
    """The screen ends in a question dialog's footer, whether or not question_dialog can read the dialog."""
    last = next((line for line in reversed(screen.splitlines()) if line.strip()), "").lower()
    return "to navigate" in last and "esc to cancel" in last

def question_dialog(screen):
    """Claude's question dialog at the bottom of the screen as {head, body, rows}, or None. head is the squashed
    line under the rule (`Ask · <header>`, or the tab bar of a set), and body the squashed text between it and the
    first numbered row: the question, or the review screen's `<header>: <answer>` lines."""
    if not asking(screen):
        return None
    lines = [line.rstrip() for line in screen.splitlines()]
    foot = max(i for i, line in enumerate(lines) if line.strip())
    heads = [i for i in range(1, foot) if lines[i].startswith("  Ask") and RULE.match(lines[i - 1])]
    if not heads:
        return None
    region = lines[heads[-1] + 1:foot]
    first = next((i for i, line in enumerate(region) if NUMBERED.match(line)), None)
    if first is None:
        return None
    # A question that wraps is drawn as a quote, each line behind a │.
    body = "".join(re.sub(r"^\s*│", "", line) for line in region[:first])
    return {"head": squash(lines[heads[-1]]), "body": squash(body), "rows": rows_of(region[first:])}

def numbered(d):
    return {n: text for n, text, _ in d["rows"] if n is not None}

def review(d):
    return numbered(d) == REVIEW_ROWS

def same_label(row, label):
    row, label = squash(row), squash(label)
    return row == label or (len(row) >= 20 and label.startswith(row.rstrip("…")))

def on_question(d, q):
    """d shows question q: its text, each option in order, and the free text row after them."""
    if d is None or review(d) or d["body"] != squash(q["question"]):
        return False
    rows = numbered(d)
    return set(rows) == set(range(1, len(q["options"]) + 2)) \
        and all(same_label(unbox(rows[k])[1], label) for k, label in enumerate(q["options"], 1))

def head_of(questions):
    """The pattern of the line under the rule. A set's tab bar draws ✔ after each tab with an answer or a tick."""
    if len(questions) == 1:
        return re.escape("Ask·" + squash(questions[0]["header"]))
    return "Ask" + "".join(re.escape(squash(q["header"])) + "(✔?)" for q in questions) + "Submit"

def shows_all(d, questions):
    return d is not None and re.fullmatch(head_of(questions), d["head"]) is not None and on_question(d, questions[0])

def blank(d, q):
    """d shows question q with no box ticked and no text typed."""
    rows = numbered(d)
    return PLACEHOLDER.match(unbox(rows[len(q["options"]) + 1])[1]) is not None \
        and not any(unbox(text)[0] for text in rows.values())

def untouched(d, questions):
    """d shows the questions as Claude drew them: no tab marked, and the first one blank. The other tabs are off
    screen, so the key script checks each one as it reaches it."""
    if not shows_all(d, questions):
        return False
    return not any(re.fullmatch(head_of(questions), d["head"]).groups()) and blank(d, questions[0])

def question_id(questions):
    """The screen id of a dialog that shows these questions untouched. It comes from the questions, not from how
    they are drawn, so a terminal of another width keeps it."""
    return hashlib.sha256(("q" + questions_key(questions)).encode("utf-8")).hexdigest()[:16]

def cursor(d):
    """(number, text) of the row under the cursor, or None. A Submit or Next row has no number."""
    return next(((n, text) for n, text, on in d["rows"] if on), None) if d is not None else None

def ticked(d, n):
    text = numbered(d).get(n)
    return text is not None and unbox(text)[0] is True

def said(q, a):
    """The parts of answer a as Claude lists them: the typed text, or each picked option's label."""
    return [a["text"]] if "text" in a else [q["options"][p] for p in a["options"]]

def review_lists(d, questions, parts):
    """The review screen lists exactly these answers, one `<header>: <answer>` line each. A multi select joins its
    parts with commas and writes a part holding a comma or a quote as a JSON string."""
    def shown(q, items):
        if not q["multiSelect"]:
            return items[0]
        return ", ".join(json.dumps(s, ensure_ascii=False) if "," in s or '"' in s else s for s in items)
    want = "".join(squash(q["header"]) + ":" + squash(shown(q, items)) for q, items in zip(questions, parts))
    return review(d) and re.fullmatch(head_of(questions), d["head"]) is not None and d["body"] == want

class Stop(Exception):
    """The screen is not the one the last key should have made."""

class Keys:
    def __init__(self, pane):
        self.pane = pane
        self.sent = False

    def capture(self):
        return tmux("capture-pane", "-p", "-t", self.pane)

    def read(self):
        return question_dialog(self.capture())

    def wait(self, test):
        """The screen once test holds for two reads in a row: a capture taken while Claude redraws can show half
        a frame."""
        deadline = time.time() + STEP_S
        held = False
        while True:
            d = self.read()
            ok = test(d)
            if ok and held:
                return d
            held = ok
            if time.time() >= deadline:
                raise Stop()
            time.sleep(POLL_S)

    def key(self, name):
        if name not in KEYS:
            raise Stop()
        tmux("send-keys", "-t", self.pane, name)
        self.sent = True

    def paste(self, text):
        """The text goes to tmux on stdin and is pasted, so it never reaches an argument vector or a key name."""
        name = "vjq-" + os.urandom(6).hex()
        try:
            subprocess.run(["tmux", "load-buffer", "-b", name, "-"], input=text.encode("utf-8"), capture_output=True)
        except OSError:
            raise Stop()
        tmux("paste-buffer", "-p", "-d", "-b", name, "-t", self.pane)
        self.sent = True

    def move(self, q, target):
        """The cursor onto numbered row target of question q, or onto its Submit or Next row for None, one arrow
        key at a time."""
        for _ in range(MAX_MOVES):
            d = self.wait(lambda d: on_question(d, q) and cursor(d) is not None)
            at = cursor(d)[0]
            if at == target:
                return d
            self.key("Up" if at is None or (target is not None and at > target) else "Down")
            self.wait(lambda d: not on_question(d, q) or cursor(d) is None or cursor(d)[0] != at)
        raise Stop()

    def enter(self, q, target):
        """Enter on the row it is meant for, read just before the key, never on an empty Type something else row.
        target None is a multi select's Submit or Next row."""
        d = self.read()
        at = cursor(d)
        if not on_question(d, q) or at is None or at[0] != target:
            raise Stop()
        if target is None and at[1] not in MOVE_ON:
            raise Stop()
        if PLACEHOLDER.match(unbox(at[1])[1]) or (at[0] == len(q["options"]) + 1 and not unbox(at[1])[1].strip()):
            raise Stop()
        self.key("Enter")

    def type_in(self, q, text):
        """Pastes text into q's empty free text row, read just before the paste, and waits for the row to show it
        (its first line, when it wraps) and, in a multi select, to tick it."""
        other = len(q["options"]) + 1
        self.move(q, other)
        d = self.read()
        if not on_question(d, q) or cursor(d) is None or cursor(d)[0] != other \
                or not PLACEHOLDER.match(unbox(numbered(d)[other])[1]):
            raise Stop()
        self.paste(text)
        want = squash(text)

        def shown(d):
            if not on_question(d, q) or cursor(d) is None or cursor(d)[0] != other:
                return False
            box, row = unbox(numbered(d)[other])
            row = squash(row)
            return len(row) >= min(len(want), 16) and want.startswith(row) and (not q["multiSelect"] or box is True)
        self.wait(shown)

def drive(keys, questions, answers):
    for q, a in zip(questions, answers):
        before = keys.wait(lambda d: on_question(d, q))
        if not blank(before, q):
            raise Stop()
        if q["multiSelect"]:
            target = None
        else:
            target = len(q["options"]) + 1 if "text" in a else a["options"][0] + 1
        if "text" in a:
            keys.type_in(q, a["text"])
        elif q["multiSelect"]:
            for n in [p + 1 for p in a["options"]]:
                keys.move(q, n)
                keys.enter(q, n)
                keys.wait(lambda d: on_question(d, q) and ticked(d, n))
        keys.move(q, target)
        keys.enter(q, target)
        keys.wait(lambda d: d is None or review(d) or not on_question(d, q))
    d = keys.wait(lambda d: d is None or review(d))
    if d is None:
        return
    if not review_lists(d, questions, [said(q, a) for q, a in zip(questions, answers)]) \
            or cursor(d) != (1, REVIEW_ROWS[1]):
        raise Stop()
    keys.key("Enter")
    keys.wait(lambda d: d is None)

def check_questions(pane, questions):
    screen = tmux("capture-pane", "-p", "-t", pane)
    return {"dialog": asking(screen),
            "screen": question_id(questions) if untouched(question_dialog(screen), questions) else None}

def answer_questions(keys, questions, answers, screen):
    shown = keys.capture()
    if not asking(shown):
        return {"ok": False, "dialog": False, "error": NO_QUESTION}
    d = question_dialog(shown)
    if not shows_all(d, questions):
        return {"ok": False, "dialog": True, "error": OTHER_QUESTION}
    if screen is not None and question_id(questions) != screen:
        return {"ok": False, "dialog": False, "error": CHANGED_QUESTION}
    if not untouched(d, questions):
        return {"ok": False, "dialog": False, "error": TOUCHED}
    try:
        drive(keys, questions, answers)
    except Stop:
        if keys.sent:
            return {"ok": False, "dialog": False, "error": PARTIAL}
        return {"ok": False, "dialog": True, "error": OTHER_QUESTION}
    return {"ok": True, "cleared": True}

def lock(pane):
    """The pane's lock, held until this process exits. None when another answer holds it or sent its key less
    than QUIET_S ago. The file holds the time of the pane's last key."""
    folder = os.path.join(CONFIG, "locks")
    os.makedirs(folder, mode=0o700, exist_ok=True)
    fd = os.open(os.path.join(folder, "pane-%s.lock" % pane[1:]), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None
    try:
        last = float(os.pread(fd, 32, 0))
    except ValueError:
        last = 0.0
    # The stamp is rounded to the millisecond, so a read right after it can come out a hair negative.
    if -1.0 <= time.time() - last < QUIET_S:
        os.close(fd)
        return None
    return fd

def stamp(fd):
    os.ftruncate(fd, 0)
    os.pwrite(fd, b"%.3f" % time.time(), 0)

def notify(pane, choice, by, expect):
    ctl = os.path.join(CONFIG, "bridge", "vj-bridge-ctl")
    if not os.access(ctl, os.X_OK):
        return
    body = json.dumps({"pane": pane, "choice": choice, "by": by, "request": fingerprint(expect)})
    try:
        subprocess.run([ctl, "answer"], input=body.encode("utf-8"), stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=NOTIFY_TIMEOUT_S)
    except (OSError, subprocess.SubprocessError):
        pass

def fail(error):
    print(json.dumps({"ok": False, "error": error}))
    return 2

def main(argv):
    usage = "usage: answer.py <pane> <yes|always|auto|no|question> [--by vibejump|telegram] [--screen <id>]" \
            " | <pane> [question] --check"
    if len(argv) < 2 or re.fullmatch(r"%[0-9]+", argv[0]) is None:
        return fail(usage)
    pane = argv[0]
    expect = sys.stdin.read(MAX_QUESTIONS_REQUEST + 1)
    if argv[1:] == ["--check"]:
        found = dialog(tmux("capture-pane", "-p", "-t", pane))
        print(json.dumps({"dialog": found is not None, "screen": screen_id(found[0]) if shows(found, expect) else None}))
        return 0
    if argv[1:] == ["question", "--check"]:
        parsed = parse_questions(expect, answered=False) if len(expect) <= MAX_QUESTIONS_REQUEST else None
        if parsed is None:
            return fail("missing or invalid questions")
        print(json.dumps(check_questions(pane, parsed[0])))
        return 0
    choice, flags = argv[1], argv[2:]
    options = dict(zip(flags[::2], flags[1::2]))
    by, screen = options.get("--by"), options.get("--screen")
    # mac is the word installs that predate the rename send.
    if len(flags) % 2 or len(options) != len(flags) // 2 or not set(options) <= {"--by", "--screen"} \
            or by not in (None, "vibejump", "telegram", "mac") or (screen is not None and re.fullmatch(r"[0-9a-f]{16}", screen) is None):
        return fail(usage)
    if choice == "question":
        parsed = parse_questions(expect, answered=True) if len(expect) <= MAX_QUESTIONS_REQUEST else None
        if parsed is None:
            print(json.dumps({"ok": False, "error": "missing or invalid answers"}))
            return 0
    elif choice not in CHOICES:
        return fail("invalid choice")
    elif not expect.strip() or len(expect) > MAX_REQUEST:
        return fail("missing or oversized request text")
    fd = lock(pane)
    if fd is None:
        print(json.dumps({"ok": False, "dialog": True, "error": BUSY}))
        return 0
    if choice == "question":
        keys = Keys(pane)
        try:
            result = answer_questions(keys, parsed[0], parsed[1], screen)
        except Exception:
            result = {"ok": False, "dialog": not keys.sent, "error": PARTIAL if keys.sent else "answer failed"}
        finally:
            if keys.sent:
                stamp(fd)
        expect = questions_key(parsed[0])
    else:
        result = answer(pane, choice, expect, screen)
        if result["ok"]:
            stamp(fd)
    print(json.dumps(result), flush=True)
    if by is not None and result.get("cleared"):
        notify(pane, choice, by, expect)
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
VJ_ANSWER_PY
}

# --uninstall-hooks: remove only the hooks, the statusLine wrapper and the curl config, touch nothing else.
if [ "${1:-}" = "--uninstall-hooks" ]; then
  rm -f "$VJ_DIR/hook.curlrc"
  if ! command -v python3 >/dev/null 2>&1; then
    echo "VJ_UNINSTALL_FAIL hooks: python3 not found"
    exit 1
  fi
  if out=$(vj_hooks uninstall); then
    # the wrapper files go only after the helper has unwrapped settings.json, or the status line would break
    VJ_STATUSLINE=skipped-no-helper
    if [ -r "$VJ_DIR/statusline.py" ]; then
      if VJ_STATUSLINE=$(python3 -I "$VJ_DIR/statusline.py" uninstall 2>&1 </dev/null); then
        rm -f "$VJ_DIR/statusline.sh" "$VJ_DIR/statusline.py" "$VJ_DIR/statusline.next"
      else
        VJ_STATUSLINE="failed-$(vj_reason "$VJ_STATUSLINE")"
      fi
    fi
    echo "VJ_UNINSTALL_OK hooks=$out statusline=$VJ_STATUSLINE"
    exit 0
  fi
  echo "VJ_UNINSTALL_FAIL hooks: $out"
  exit 1
fi

# --uninstall-bridge: remove one Remote Machine's bridge (service, bridge hook groups, bridge dir); the panel hooks,
# statusLine wrapper, rc/tmux blocks and ~/.config/vibe-jump stay. Idempotent.
if [ "${1:-}" = "--uninstall-bridge" ]; then
  # stop the service before its program disappears
  VJ_BSVC=absent
  [ -e "$VJ_DIR/bridge" ] && VJ_BSVC=removed
  if command -v python3 >/dev/null 2>&1 && [ -f "$VJ_DIR/bridge/vj-bridge.pyz" ]; then
    VJ_OUT=$(python3 -I "$VJ_DIR/bridge/vj-bridge.pyz" service uninstall 2>&1); VJ_RC=$?
    case "$VJ_OUT" in
      *service=*) VJ_BSVC="${VJ_OUT##*service=}"; VJ_BSVC="${VJ_BSVC%%[[:space:]]*}" ;;
      *) VJ_BSVC="$(vj_reason "$VJ_OUT")" ;;
    esac
    case "$VJ_BSVC" in failed-*) VJ_BFAIL=1 ;; *) VJ_BFAIL=0 ;; esac
    if [ "$VJ_RC" -ne 0 ] || [ "$VJ_BFAIL" -ne 0 ]; then
      echo "VJ_BRIDGE_UNINSTALL_FAIL service=$VJ_BSVC"
      exit 1
    fi
  else
    if command -v systemctl >/dev/null 2>&1; then
      systemctl --user disable --now vj-bridge.service >/dev/null 2>&1
    fi
    rm -f "$HOME/.config/systemd/user/vj-bridge.service"
    if command -v crontab >/dev/null 2>&1; then
      crontab -l 2>/dev/null | grep -vF '# vibe-jump-bridge' | crontab - 2>/dev/null
    fi
    if [ -e "$VJ_DIR/bridge/linger-by-vj" ]; then
      loginctl disable-linger "$USER" >/dev/null 2>&1
    fi
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "VJ_BRIDGE_UNINSTALL_FAIL hooks=no-python3"
    exit 1
  fi
  if VJ_BHOOKS=$(vj_hooks bridge-uninstall); then :; else
    echo "VJ_BRIDGE_UNINSTALL_FAIL hooks=$(vj_reason "$VJ_BHOOKS")"
    exit 1
  fi
  rm -rf "$VJ_DIR/bridge"
  echo "VJ_BRIDGE_UNINSTALL_OK service=$VJ_BSVC hooks=$VJ_BHOOKS"
  exit 0
fi

# vj_unrc <file>: remove our blocks; returns 1 when there were none. When what is left equals the backup
# plus the newline setup added before its block, the backup's exact bytes go back.
vj_unrc() {
  [ -f "$1" ] && grep -q '^# >>> vibe-jump' "$1" || return 1
  vj_strip "$1" '# >>> vibe-jump cct >>>' '# <<< vibe-jump cct <<<'
  vj_strip "$1" '# >>> vibe-jump >>>' '# <<< vibe-jump <<<'
  if [ -s "$1.vibe-jump.bak" ] && [ -n "$(tail -c1 "$1.vibe-jump.bak")" ] && { cat "$1.vibe-jump.bak"; echo; } | cmp -s - "$1"; then
    cat "$1.vibe-jump.bak" > "$1"
  fi
}

# --uninstall: everything setup added, except the backups. ~/.config/vibe-jump stays while the hooks or the
# statusLine could not be removed, because settings.json may still run the wrapper inside it.
if [ "${1:-}" = "--uninstall" ]; then
  # bridge teardown first: the service must stop before rm -rf removes its program.
  VJ_BRIDGE_TORN=1
  if command -v python3 >/dev/null 2>&1 && [ -f "$VJ_DIR/bridge/vj-bridge.pyz" ]; then
    python3 -I "$VJ_DIR/bridge/vj-bridge.pyz" service uninstall >/dev/null 2>&1 && VJ_BRIDGE_TORN=0
  fi
  if [ "$VJ_BRIDGE_TORN" -ne 0 ]; then
    if command -v systemctl >/dev/null 2>&1; then
      systemctl --user disable --now vj-bridge.service >/dev/null 2>&1
    fi
    rm -f "$HOME/.config/systemd/user/vj-bridge.service"
    if command -v crontab >/dev/null 2>&1; then
      crontab -l 2>/dev/null | grep -vF '# vibe-jump-bridge' | crontab - 2>/dev/null
    fi
    if [ -e "$VJ_DIR/bridge/linger-by-vj" ]; then
      loginctl disable-linger "$USER" >/dev/null 2>&1
    fi
  fi
  rm -f "$VJ_DIR/hook.curlrc"
  VJ_FAIL=""
  if command -v python3 >/dev/null 2>&1; then
    VJ_HOOKS=$(vj_hooks uninstall) || { VJ_FAIL=1; VJ_HOOKS="failed-$(vj_reason "$VJ_HOOKS")"; }
    VJ_STATUSLINE=$(vj_sl_py | python3 -I - uninstall 2>&1) || { VJ_FAIL=1; VJ_STATUSLINE="failed-$(vj_reason "$VJ_STATUSLINE")"; }
  elif grep -qsE 'vibe-jump\\?/(hook\.curlrc|statusline\.sh)' "$HOME/.claude/settings.json"; then
    VJ_FAIL=1; VJ_HOOKS=failed-no-python3; VJ_STATUSLINE=failed-no-python3
  else
    VJ_HOOKS=unchanged; VJ_STATUSLINE=unchanged
  fi
  VJ_RC=""
  vj_unrc "$HOME/.bashrc" && VJ_RC="$VJ_RC,.bashrc"
  vj_unrc "$HOME/.zshrc" && VJ_RC="$VJ_RC,.zshrc"
  if vj_unrc "$HOME/.tmux.conf"; then
    VJ_RC="$VJ_RC,.tmux.conf"
    # setup creates an empty .tmux.conf when there was none, and backs up only one that existed
    [ -s "$HOME/.tmux.conf" ] || [ -e "$HOME/.tmux.conf.vibe-jump.bak" ] || rm -f "$HOME/.tmux.conf"
  fi
  VJ_RC=${VJ_RC#,}
  if [ -n "$VJ_FAIL" ]; then VJ_DIRST=kept
  elif [ -e "$VJ_DIR" ]; then
    if rm -rf "$VJ_DIR"; then VJ_DIRST=removed; else VJ_FAIL=1; VJ_DIRST=failed; fi
  else VJ_DIRST=absent; fi
  VJ_FIELDS="hooks=$VJ_HOOKS statusline=$VJ_STATUSLINE rc=${VJ_RC:-unchanged} dir=$VJ_DIRST"
  if [ -n "$VJ_FAIL" ]; then echo "VJ_UNINSTALL_FAIL $VJ_FIELDS"; exit 1; fi
  echo "VJ_UNINSTALL_OK $VJ_FIELDS"
  exit 0
fi

BASHRC="$HOME/.bashrc"
[ -e "$BASHRC" ] || : > "$BASHRC"
[ -e "$BASHRC.vibe-jump.bak" ] || cp "$BASHRC" "$BASHRC.vibe-jump.bak"
[ -f "$HOME/.zshrc" ] && { [ -e "$HOME/.zshrc.vibe-jump.bak" ] || cp "$HOME/.zshrc" "$HOME/.zshrc.vibe-jump.bak"; }

vj_rc_block() {
cat <<'VJ_RC_BLOCK'
# >>> vibe-jump >>>
# claude() starts Claude Code inside a NEW tmux session, so Vibe Island can jump back to it.
# Escape hatches: `command claude ...` or `VIBE_JUMP_NO_TMUX=1 claude ...` skip the wrapper.
__vj_should_wrap() {
  [ -z "${TMUX:-}" ] || return 1
  if [ -z "${__VJ_ASSUME_TTY:-}" ]; then   # __VJ_ASSUME_TTY: test hook only
    [ -t 0 ] && [ -t 1 ] || return 1
  fi
  command -v tmux >/dev/null 2>&1 || return 1
  [ -z "${VIBE_JUMP_NO_TMUX:-}" ] || return 1
  local __vj_a
  for __vj_a in "$@"; do
    case "$__vj_a" in
      -p|--print|-h|--help|-v|--version|--output-format*|--input-format*) return 1 ;;
    esac
  done
  for __vj_a in "$@"; do
    case "$__vj_a" in
      -*) ;;
      agents|attach|auth|auto-mode|doctor|gateway|import|install|kill|logs|mcp|plugin|plugins|purge|respawn|rm|setup-token|stop|ultrareview|update|upgrade|config|migrate-installer|remote-control) return 1 ;;
      *) return 0 ;;
    esac
  done
  return 0
}

__vj_exported_names() {
  if [ -n "${BASH_VERSION:-}" ]; then compgen -e
  else eval 'print -rl -- ${(k)parameters[(R)*export*]}'; fi
}

# __vj_q <value>: print value single-quoted for sh (keeps newlines; ' becomes '\'')
__vj_q() {
  local __vj_rest="$1" __vj_out=""
  while case "$__vj_rest" in *\'*) true ;; *) false ;; esac; do
    __vj_out="$__vj_out${__vj_rest%%\'*}'\\''"
    __vj_rest="${__vj_rest#*\'}"
  done
  printf "'%s'" "$__vj_out$__vj_rest"
}

claude() {
  local __vj_bin __vj_base __vj_name __vj_n __vj_k __vj_v __vj_envf
  if ! __vj_should_wrap "$@"; then command claude "$@"; return; fi
  if [ -n "${BASH_VERSION:-}" ]; then __vj_bin="$(type -P claude)"; else __vj_bin="$(whence -p claude)"; fi
  if [ -z "$__vj_bin" ]; then command claude "$@"; return; fi
  __vj_base="claude-$(printf '%s' "$(basename "$PWD")" | tr -c 'A-Za-z0-9_-' '_')"
  __vj_name="$__vj_base"; __vj_n=2
  while tmux has-session -t "=$__vj_name" 2>/dev/null; do
    __vj_name="$__vj_base-$__vj_n"; __vj_n=$((__vj_n + 1))
  done
  # Pass PATH/auth env to the new pane through a private file, never on a command line
  # (argv of the long-lived tmux client is readable by other users via ps).
  __vj_envf="$(umask 077; mktemp "${TMPDIR:-/tmp}/vj-env.XXXXXX")" || { command claude "$@"; return; }
  for __vj_k in $(__vj_exported_names); do
    case "$__vj_k" in
      PATH|ANTHROPIC_*|CLAUDE_*) ;;
      *) continue ;;
    esac
    case "$__vj_k" in *[!A-Za-z0-9_]*|[0-9]*) continue ;; esac
    eval "__vj_v=\${$__vj_k}"
    printf 'export %s=%s\n' "$__vj_k" "$(__vj_q "$__vj_v")" >> "$__vj_envf"
  done
  tmux new-session -s "$__vj_name" -c "$PWD" sh -c '. "$1"; rm -f "$1"; shift; exec "$@"' vj-env "$__vj_envf" "$__vj_bin" "$@"
  rm -f "$__vj_envf"
}
# back-compat with the old helper
cct() { claude "$@"; }
# <<< vibe-jump <<<
VJ_RC_BLOCK
}

vj_install_rc() {
  vj_strip "$1" '# >>> vibe-jump cct >>>' '# <<< vibe-jump cct <<<'
  vj_strip "$1" '# >>> vibe-jump >>>' '# <<< vibe-jump <<<'
  vj_nl "$1"
  vj_rc_block >> "$1"
}
vj_install_rc "$BASHRC"
[ -f "$HOME/.zshrc" ] && vj_install_rc "$HOME/.zshrc"

TMUXCONF="$HOME/.tmux.conf"
if [ -f "$TMUXCONF" ]; then
  # back up the user's original only (never a file we already modified)
  grep -q '^# >>> vibe-jump >>>$' "$TMUXCONF" || [ -e "$TMUXCONF.vibe-jump.bak" ] || cp "$TMUXCONF" "$TMUXCONF.vibe-jump.bak"
else
  : > "$TMUXCONF"
fi
vj_strip "$TMUXCONF" '# >>> vibe-jump >>>' '# <<< vibe-jump <<<'
vj_nl "$TMUXCONF"
cat >> "$TMUXCONF" <<'VJ_TMUX_BLOCK'
# >>> vibe-jump >>>
# Claude Code inside tmux: https://code.claude.com/docs/en/terminal-config#configure-tmux
set -g allow-passthrough on
set -g focus-events on
set -s extended-keys on
set -as terminal-features 'xterm*:extkeys'
# <<< vibe-jump <<<
VJ_TMUX_BLOCK
if command -v tmux >/dev/null 2>&1 && tmux ls >/dev/null 2>&1; then
  tmux source-file "$TMUXCONF" >/dev/null 2>&1 || true
fi

VJ_HOOKS=skipped-no-python3
if command -v python3 >/dev/null 2>&1; then
  if VJ_HOOKS=$(vj_hooks install); then :; else
    echo "VJ_SETUP_FAIL hooks: $VJ_HOOKS"
    exit 1
  fi
fi

mkdir -p "$VJ_DIR"
echo "$VJ_VERSION" > "$VJ_DIR/version"

# statusLine wrapper: a failure here must not fail setup, the hooks matter more
VJ_STATUSLINE=skipped-no-python3
if command -v python3 >/dev/null 2>&1; then
  if chmod 700 "$VJ_DIR" && vj_sl_sh | vj_put 755 "$VJ_DIR/statusline.sh" && vj_sl_py | vj_put 644 "$VJ_DIR/statusline.py"; then
    if VJ_STATUSLINE=$(python3 -I "$VJ_DIR/statusline.py" install 2>&1 </dev/null); then :; else
      VJ_STATUSLINE="failed-$(vj_reason "$VJ_STATUSLINE")"
    fi
  else
    VJ_STATUSLINE=failed-write-files
  fi
  # vibe-jump --answer and the bridge run this file; a failed write leaves --answer reporting an old host.
  vj_answer_py | vj_put 600 "$VJ_DIR/answer.py"
fi

# A bridge failure never fails setup.
VJ_BRIDGE=skipped-no-python3
if command -v python3 >/dev/null 2>&1; then
  if [ -n "${VJ_BRIDGE_PYZ_B64:-}" ]; then
    mkdir -p "$VJ_DIR/bridge" && chmod 700 "$VJ_DIR/bridge"
    if printf '%s' "$VJ_BRIDGE_PYZ_B64" | base64 -d | vj_put 600 "$VJ_DIR/bridge/vj-bridge.pyz"; then
      if [ -n "${VJ_BRIDGE_CTL_B64:-}" ]; then
        printf '%s' "$VJ_BRIDGE_CTL_B64" | base64 -d | vj_put 700 "$VJ_DIR/bridge/vj-bridge-ctl"
      fi
      if [ -n "${VJ_BRIDGE_ENV_B64:-}" ]; then
        printf '%s' "$VJ_BRIDGE_ENV_B64" | base64 -d | vj_put 600 "$VJ_DIR/bridge/bridge.env"
      fi
      if VJ_BRIDGE_OUT=$(python3 -I "$VJ_DIR/bridge/vj-bridge.pyz" service install 2>&1); then
        VJ_BRIDGE=${VJ_BRIDGE_OUT#service=}
        case "$VJ_BRIDGE" in
          systemd|cron|failed-*) ;;
          *) VJ_BRIDGE="failed-$(vj_reason "$VJ_BRIDGE_OUT")" ;;
        esac
      else
        VJ_BRIDGE="failed-$(vj_reason "$VJ_BRIDGE_OUT")"
      fi
    else
      VJ_BRIDGE=failed-write-files
    fi
  else
    VJ_BRIDGE=skipped-no-program
  fi
fi

if command -v tmux >/dev/null 2>&1; then VJ_TMUX=yes; else VJ_TMUX=no; fi
if command -v curl >/dev/null 2>&1; then VJ_CURL=yes; else VJ_CURL=no; fi
echo "VJ_SETUP_OK version=$VJ_VERSION tmux=$VJ_TMUX curl=$VJ_CURL hooks=$VJ_HOOKS statusline=$VJ_STATUSLINE bridge=$VJ_BRIDGE"
