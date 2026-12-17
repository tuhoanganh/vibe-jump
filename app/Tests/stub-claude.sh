#!/bin/sh
# stub-claude.sh: a stand-in for `claude` inside tmux for app/Tests/bridge-test.sh.
# It draws a prompt box and stays alive until TERM/INT, so the bridge sees a live Claude
# pane. Given a directory, it also draws Claude's permission dialog while <dir>/<N>.dialog
# (N is the pane number) holds a command, appends every key it reads to <dir>/<N>.keys,
# and a digit answers the dialog.
# While <dir>/<N>.question holds AskUserQuestion's {"questions": [...]}, it draws Claude's question dialog as
# Claude Code 2.1.345 does (app/Tests/fixtures/claude-2.1.345): `Ask · <header>` for one question, a tab bar
# for a set, each option over its description, and a `Type something else` row. Enter picks and moves on in a
# single select. In a multi select Enter toggles, text typed into `Type something else` fills and ticks that
# row, and Enter on that row or on Submit (Next in a set) moves on. A set, or one question left with no answer,
# ends on a review screen of `<header>: <answer>` lines. Enter on an empty `Type something else` row does
# nothing in a single select and moves to Submit in a multi select, as 2.1.345 does, and is recorded in
# <N>.empty. Each key goes to <N>.qkeys, and the outcome, the answers or {"declined": why}, is appended to
# <N>.answered. With "deaf": true the dialog drops typed text.
# The prompt box is drawn as 2.1.345 draws it (fixtures/claude-2.1.345/box): `❯` and a no-break space, a dim
# placeholder, and the cursor right after the marker. <N>.draft holds the box's text, drawn with the cursor after
# it: typed text joins it, a backslash then Enter starts a new line, Enter submits it as one JSON line in
# <N>.prompts, and C-c clears it. Enter is logged to <N>.keys as `Enter`. While <N>.busy exists the footer reads
# `esc to interrupt`, as a working turn's does.
trap 'exit 0' TERM INT HUP
draft=
busy=
box() {
  printf '\033[2J\033[H'
  printf ' VibeJump bridge test stub\n\n'
  printf '─────────────────────────────\n'
  if [ -n "$draft" ]; then
    printf '❯\302\240%s\n' "$draft"
  else
    printf '❯\302\240\033[2mTry "fix lint errors"\033[0m\n'
  fi
  printf '─────────────────────────────\n'
  if [ -n "$busy" ]; then printf '  esc to interrupt\n'; else printf ' ? for shortcuts\n'; fi
  printf '\033[4;%dH' $((3 + ${#draft}))
}
QUESTION_PY='
import json, os, select, sys

p = sys.argv[1]
spec = json.load(open(p + ".question"))
questions = spec["questions"]
for q in questions:
    q["notes"] = [(o.get("description") or o["label"]) if isinstance(o, dict) else o for o in q["options"]]
    q["options"] = [o["label"] if isinstance(o, dict) else o for o in q["options"]]
deaf = spec.get("deaf", False)
count = len(questions)
tab, at, review = 0, 0, False
ticked = [set() for _ in questions]
typed = [""] * count
answers = [None] * count


def out(text):
    sys.stdout.write(text)
    sys.stdout.flush()


def head():
    if count == 1:
        return "  Ask · " + questions[0]["header"]
    marks = [q["header"] + (" ✔" if answers[i] is not None or ticked[i] else "") for i, q in enumerate(questions)]
    return "  Ask " + " ".join(" %s " % mark for mark in marks + ["Submit"])


def shown(i):
    """An answer as the review lists it: a multi select writes a part holding a comma or a quote as JSON."""
    a = answers[i]
    if not a:
        return "Not answered"
    if not isinstance(a, list):
        return a
    return ", ".join(json.dumps(s, ensure_ascii=False) if "," in s or chr(34) in s else s for s in a)


def row(i, text):
    return ("  ❯ " if at == i else "    ") + text


def draw():
    lines = ["─" * 60, head(), ""]
    if review:
        width = max(len(q["header"]) for q in questions) + 1
        lines += ["  " + (q["header"] + ":").ljust(width) + "  " + shown(i) for i, q in enumerate(questions)]
        lines += ["", row(0, "1. Submit answers"), row(1, "2. Cancel"), ""]
        hints = ["←/→ to switch" if count > 1 else "← to go back", "enter to select"]
    else:
        q = questions[tab]
        multi = q.get("multiSelect", False)
        n = len(q["options"])
        lines.append("  " + q["question"])
        for i, option in enumerate(q["options"]):
            box = ("[✔] " if i in ticked[tab] else "[ ] ") if multi else ""
            lines.append(row(i, "%d. %s%s" % (i + 1, box, option)))
            lines.append(" " * (11 if multi else 7) + q["notes"][i])
        box = ("[✔] " if n in ticked[tab] else "[ ] ") if multi else ""
        lines.append(row(n, "%d. %s%s" % (n + 1, box, typed[tab] or "Type something else")))
        if multi:
            lines.append(row(n + 1, "   " + ("Submit" if count == 1 else "Next")))
        lines.append("")
        if at == n:
            hints = ["enter to confirm" if multi else "enter to submit", "ctrl+g to edit in Vim"]
        elif at > n:
            hints = ["enter to confirm"]
        else:
            hints = (["←/→ to switch"] if count > 1 else []) + ["space to toggle" if multi else "enter to select"]
    lines.append("  " + " · ".join(["↑/↓ to navigate"] + hints + ["esc to cancel"]))
    out("\033[2J\033[H" + "\n".join(line.rstrip() for line in lines) + "\n")


def finish(result):
    with open(p + ".answered", "a") as f:
        f.write(json.dumps(result) + "\n")
    os.remove(p + ".question")
    out("\033[?2004l")
    sys.exit(0)


def log(word):
    with open(p + ".qkeys", "a") as f:
        f.write(word + "\n")


def advance():
    global tab, at, review
    if tab < count - 1:
        tab, at = tab + 1, 0
    elif count > 1 or not answers[tab]:
        review, at = True, 0
    else:
        finish({"answers": answers})


def enter():
    global at
    if review:
        finish({"answers": answers} if at == 0 else {"declined": "cancel"})
    q = questions[tab]
    multi = q.get("multiSelect", False)
    n = len(q["options"])
    if at == n and not typed[tab]:
        with open(p + ".empty", "a") as f:
            f.write("Enter\n")
        if multi:
            at = n + 1
        return
    if multi and at == n:
        at = n + 1
        return
    if multi and at < n:
        ticked[tab] ^= {at}
        return
    if multi:
        answers[tab] = [o for i, o in enumerate(q["options"]) if i in ticked[tab]] + ([typed[tab]] if n in ticked[tab] else [])
    else:
        answers[tab] = typed[tab] if at == n else q["options"][at]
    advance()


def last_row():
    if review:
        return 1
    q = questions[tab]
    return len(q["options"]) + (1 if q.get("multiSelect", False) else 0)


def text(chars):
    if review or deaf or at != len(questions[tab]["options"]):
        return
    typed[tab] += chars
    if questions[tab].get("multiSelect", False):
        ticked[tab].add(at)

out("\033[?2004h")
draw()
pending = b""
while True:
    ready, _, _ = select.select([0], [], [], 0.05)
    if ready:
        chunk = os.read(0, 4096)
        if not chunk:
            sys.exit(0)
        pending += chunk
        continue
    if not pending:
        continue
    if pending.startswith(b"\033[200~"):
        end = pending.find(b"\033[201~")
        if end < 0:
            continue
        chars = pending[6:end].decode("utf-8", "replace")
        pending = pending[end + 6:]
        log("paste")
        text(chars)
    elif pending[:3] in (b"\033[A", b"\033OA"):
        pending = pending[3:]
        log("Up")
        at = max(at - 1, 0)
    elif pending[:3] in (b"\033[B", b"\033OB"):
        pending = pending[3:]
        log("Down")
        at = min(at + 1, last_row())
    elif pending[:1] in (b"\r", b"\n"):
        pending = pending[1:]
        log("Enter")
        enter()
    elif pending[:1] == b"\033":
        pending = pending[1:]
        log("Esc")
        finish({"declined": "esc"})
    else:
        chars = pending.decode("utf-8", "replace")
        pending = b""
        log("text")
        text(chars)
    draw()
'
BOX_PY='
import codecs, json, os, select, subprocess, sys

p, question = sys.argv[1], sys.argv[2]
RULE = "─" * 29


def read(suffix):
    try:
        with open(p + suffix, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        return None


def write(suffix, text):
    with open(p + suffix, "w", encoding="utf-8") as f:
        f.write(text)


def remove(suffix):
    try:
        os.remove(p + suffix)
    except FileNotFoundError:
        pass


def out(text):
    sys.stdout.write(text)
    sys.stdout.flush()


def draw_box(draft, busy):
    lines = draft.split("\n")
    text = "\033[2J\033[H VibeJump bridge test stub\n\n" + RULE + "\n"
    if draft:
        text += "❯ " + lines[0] + "\n" + "".join("  " + line + "\n" for line in lines[1:])
    else:
        text += "❯ \033[2mTry \"fix lint errors\"\033[0m\n"
    text += RULE + "\n" + ("  esc to interrupt\n" if busy else " ? for shortcuts\n")
    out(text + "\033[%d;%dH" % (4 + len(lines) - 1, 3 + (len(lines[-1]) if draft else 0)))


def draw_dialog(command):
    out("\033[2J\033[H" + RULE + "\n Bash command\n\n %s\n\n Do you want to proceed?\n" % command.rstrip("\n")
        + " ❯ 1. Yes\n   2. Yes, and don’t ask again for: python3 *\n"
        + "   3. Yes, and switch to auto mode · auto mode handles these prompts for you\n   4. No\n\n"
        + " Esc to cancel · Tab to amend\n")


NAMES = {"\r": "Enter", "\n": "Enter", "\x1b": "Escape", "\x03": "C-c", "\x15": "C-u", "\x18": "C-x",
         "\x13": "C-s", "\t": "Tab", " ": "Space"}
SEQS = {"\x1b[A": "Up", "\x1bOA": "Up", "\x1b[B": "Down", "\x1bOB": "Down", "\x1b[C": "Right",
        "\x1bOC": "Right", "\x1b[D": "Left", "\x1bOD": "Left", "\x1b[Z": "BTab"}


def key(name, raw=None):
    global shown, drawn
    with open(p + ".keys", "a", encoding="utf-8") as f:
        f.write(name + "\n")
    ch = name if raw is None else raw
    if shown:
        if ch in "123456789":
            remove(".dialog")
            shown, drawn = False, None
        return
    if len(ch) != 1:
        return
    draft = read(".draft") or ""
    if ch == "\x03" or ch == "\x15":
        remove(".draft")
    elif ch in "\r\n":
        if draft.endswith("\\"):
            write(".draft", draft[:-1] + "\n")
        elif draft:
            with open(p + ".prompts", "a", encoding="utf-8") as f:
                f.write(json.dumps({"prompt": draft}, ensure_ascii=False) + "\n")
            remove(".draft")
    elif ch != "\x1b":
        write(".draft", draft + ch)


def handle(pending):
    while pending:
        ch = pending[0]
        if ch == "\x1b":
            if len(pending) == 1:
                return pending
            if pending[1] in "[O":
                at = 2
                while at < len(pending) and not ("@" <= pending[at] <= "~"):
                    at += 1
                if at >= len(pending):
                    return pending
                seq, pending = pending[:at + 1], pending[at + 1:]
                key(SEQS.get(seq, seq), "")
                continue
            pending = pending[1:]
            key(NAMES["\x1b"], "\x1b")
            continue
        pending = pending[1:]
        if ch in "\r\n":
            key("Enter", ch)
        elif ch == "\x03":
            key("C-c", ch)
        elif ch == "\x15":
            key("C-u", ch)
        elif ch == "\x18":
            key("C-x", ch)
        elif ch == "\x13":
            key("C-s", ch)
        elif ch == "\t":
            key("Tab", ch)
        elif ord(ch) >= 32:
            key(ch, ch)
    return pending


decoder = codecs.getincrementaldecoder("utf-8")("replace")
pending = ""
shown, drawn = False, None
while True:
    if read(".question"):
        subprocess.run([sys.executable, "-I", "-c", question, p])
        drawn = None
        continue
    if not shown:
        dialog = read(".dialog")
        state = (read(".draft") or "", os.path.exists(p + ".busy"))
        if dialog and dialog.strip():
            draw_dialog(dialog)
            shown = True
        elif state != drawn:
            draw_box(*state)
            drawn = state
    ready, _, _ = select.select([0], [], [], 0.05)
    if ready:
        data = os.read(0, 4096)
        if not data:
            sys.exit(0)
        pending = handle(pending + decoder.decode(data))
    elif pending == "\x1b":
        pending = ""
        key("Escape", "\x1b")
'
box
dir="${1:-}"
if [ -z "$dir" ]; then
  while :; do sleep 1; done
fi
# -ixon: C-s is the second key of Claude's send-now chord, so the tty must pass it on, not stop output.
stty -icanon -echo -isig -ixon min 0 time 2
exec python3 -I -c "$BOX_PY" "$dir/${TMUX_PANE#%}" "$QUESTION_PY"
