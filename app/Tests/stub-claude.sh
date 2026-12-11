#!/bin/sh
# stub-claude.sh: a stand-in for `claude` inside tmux for app/Tests/bridge-test.sh.
# It draws a prompt box and stays alive until TERM/INT, so the bridge sees a live Claude
# pane. Given a directory, it also draws Claude's permission dialog while <dir>/<N>.dialog
# (N is the pane number) holds a command, appends every key it reads to <dir>/<N>.keys,
# and a digit answers the dialog.
# While <dir>/<N>.question holds AskUserQuestion's {"questions": [...]}, it draws Claude's question dialog as
# S0.5 measured it: a tab per question plus Submit, Enter picks and moves on in a single
# select and toggles in a multi select, text typed into `Type something.` fills that row, and
# a set of several questions ends on `Review your answers`. Enter on an empty `Type something.`
# row cancels every answer, as Claude does. Each key goes to <N>.qkeys, and the outcome, the
# answers or {"declined": why}, is appended to <N>.answered. With "deaf": true the dialog
# drops typed text.
trap 'exit 0' TERM INT HUP
box() {
  printf '\033[2J\033[H'
  printf ' VibeJump bridge test stub\n\n'
  printf '─────────────────────────────\n'
  printf '> \n'
  printf '─────────────────────────────\n'
  printf ' ? for shortcuts\n'
}
QUESTION_PY='
import json, os, select, sys

p = sys.argv[1]
spec = json.load(open(p + ".question"))
questions = spec["questions"]
for q in questions:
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


def draw():
    lines = ["─" * 40]
    if review:
        lines += [" Review your answers", ""]
        for q, a in zip(questions, answers):
            lines.append("  ● %s → %s" % (q["question"], ", ".join(a) if isinstance(a, list) else a))
        lines += [""] + [(" ❯ " if at == i else "   ") + row for i, row in enumerate(["1. Submit answers", "2. Cancel"])]
        lines += ["", " Enter to select · Esc to cancel"]
    else:
        q = questions[tab]
        multi = q.get("multiSelect", False)
        if count > 1:
            marks = "  ".join(("☒ " if answers[i] is not None else "☐ ") + item["header"] for i, item in enumerate(questions))
            lines.append(" ←  %s  ✔ Submit  →" % marks)
        else:
            lines.append(" ☐ " + q["header"])
        lines += ["", " " + q["question"], ""]
        n = len(q["options"])
        for i, option in enumerate(q["options"]):
            box = ("[✔] " if i in ticked[tab] else "[ ] ") if multi else ""
            lines.append((" ❯ " if at == i else "   ") + "%d. %s%s" % (i + 1, box, option))
            lines.append("      " + option + " explained")
        other = typed[tab] or ("Type something" if multi else "Type something.")
        box = ("[✔] " if n in ticked[tab] else "[ ] ") if multi else ""
        lines.append((" ❯ " if at == n else "   ") + "%d. %s%s" % (n + 1, box, other))
        if multi:
            lines.append((" ❯ " if at == n + 1 else "   ") + "Next")
        else:
            lines += [" " + "─" * 40, (" ❯ " if at == n + 1 else "   ") + "%d. Chat about this" % (n + 2)]
        nav = "Tab/Arrow keys" if count > 1 else "↑/↓"
        lines += ["", " Enter to select · %s to navigate · Esc to cancel" % nav]
    out("\033[2J\033[H" + "\n".join(lines) + "\n")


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
    elif count > 1:
        review, at = True, 0
    else:
        finish({"answers": answers})


def enter():
    global review
    if review:
        finish({"answers": answers} if at == 0 else {"declined": "cancel"})
    q = questions[tab]
    n = len(q["options"])
    if at == n and not typed[tab]:
        finish({"declined": "empty"})
    if q.get("multiSelect", False):
        if at <= n:
            ticked[tab] ^= {at}
            return
        picks = [option for i, option in enumerate(q["options"]) if i in ticked[tab]]
        answers[tab] = picks + ([typed[tab]] if n in ticked[tab] else [])
        advance()
        return
    if at == n + 1:
        finish({"declined": "chat"})
    answers[tab] = typed[tab] if at == n else q["options"][at]
    advance()


def last_row():
    if review:
        return 1
    return len(questions[tab]["options"]) + 1


def text(chars):
    if review or deaf or at != len(questions[tab]["options"]):
        return
    typed[tab] += chars


out("\033[?2004h")
draw()
pending = b""
while True:
    ready, _, _ = select.select([0], [], [], 0.05)
    if ready:
        chunk = os.read(0, 4096)
        pending += chunk
        if chunk:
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
box
dir="${1:-}"
if [ -z "$dir" ]; then
  while :; do sleep 1; done
fi
p="$dir/${TMUX_PANE#%}"
stty -icanon -echo min 0 time 2
shown=
while :; do
  if [ -s "$p.question" ]; then
    python3 -I -c "$QUESTION_PY" "$p"
    box
    continue
  fi
  if [ -z "$shown" ] && [ -s "$p.dialog" ]; then
    printf '\033[2J\033[H'
    printf '─────────────────────────────\n'
    printf ' Bash command\n\n'
    printf ' %s\n\n' "$(cat "$p.dialog")"
    printf ' Do you want to proceed?\n'
    printf ' ❯ 1. Yes\n'
    printf '   2. Yes, and don’t ask again for: python3 *\n'
    printf '   3. Yes, and switch to auto mode · auto mode handles these prompts for you\n'
    printf '   4. No\n\n'
    printf ' Esc to cancel · Tab to amend\n'
    shown=1
  fi
  k=$(dd bs=1 count=1 2>/dev/null)
  [ -n "$k" ] || continue
  printf '%s\n' "$k" >> "$p.keys"
  case "$k" in
    [1-9]) if [ -n "$shown" ]; then rm -f "$p.dialog"; shown=; box; fi ;;
  esac
done
