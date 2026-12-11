"""Replays real Claude Code screen captures through answer.py.

usage: python3 -I answer-fixtures.py <answer.py> <fixtures dir>

The dir holds `<name>.txt` captures (`tmux capture-pane -p`) and manifest.json, which names each capture's
question set and what the screen shows. Every capture must have an entry, so a new capture can't go unchecked.
Each capture goes through `answer.py --check` as the bridge runs it, with a tmux that prints the capture, and
then through the question parser for the cursor, the ticks, the typed text, and the review list.
Prints one line per capture and exits 1 when any fails.
"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile

FAKE_TMUX = """#!/bin/sh
[ "$1" = capture-pane ] && cat "$VJ_FIXTURE"
exit 0
"""


def load(path):
    spec = importlib.util.spec_from_file_location("answer", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def probe(answer, home, fixture, args, stdin):
    env = dict(os.environ, PATH=os.path.join(home, "bin") + os.pathsep + os.environ.get("PATH", ""), HOME=home,
               VJ_FIXTURE=fixture)
    done = subprocess.run([sys.executable, "-I", answer, "%1", *args], input=stdin, capture_output=True,
                          encoding="utf-8", env=env, timeout=20)
    try:
        return json.loads(done.stdout)
    except ValueError:
        return done.stdout


def check_probe(answer, home, fixture, questions, want):
    """What the bridge's probe would get wrong for this capture, or None."""
    if "permission" in want:
        got = probe(answer, home, fixture, ["--check"], want["permission"])
        if not isinstance(got, dict) or got.get("dialog") is not True or not got.get("screen"):
            return "--check did not name the permission dialog: %r" % (got,)
    asked = json.dumps({"questions": questions})
    got = probe(answer, home, fixture, ["question", "--check"], asked)
    present = "none" not in want and "permission" not in want
    bound = want.get("untouched", False)
    if not isinstance(got, dict) or got.get("dialog") is not present or (got.get("screen") is not None) != bound:
        return "question --check gave %r, expected dialog %s and %s screen id" % (got, present, "a" if bound else "no")
    return None


def check(a, screen, questions, want):
    """The first way the parse differs from want, or None."""
    d = a.question_dialog(screen)
    if "none" in want:
        if a.asking(screen) or d is not None:
            return "a screen with no question dialog parsed as one"
        return None
    if "permission" in want:
        found = a.dialog(screen)
        if found is None or not a.shows(found, want["permission"]) or a.asking(screen) or d is not None:
            return "the permission dialog did not parse as one, or parsed as a question"
        return None
    if not a.asking(screen) or d is None:
        return "the question dialog did not parse"
    at = a.cursor(d)
    rows = a.numbered(d)
    if "review" in want:
        if not a.review(d) or at is None or at[0] != want["cursor"]:
            return "not a review screen with the cursor on row %s" % want["cursor"]
        parts = want["review"]
        if parts is None:
            return "a review screen of no answer matched" if a.review_lists(d, questions, [[q["options"][0]] for q in questions]) else None
        if not a.review_lists(d, questions, parts):
            return "the review screen does not list the answers given"
        wrong = parts[:-1] + [parts[-1][:-1] + [parts[-1][-1] + "x"]]
        if a.review_lists(d, questions, wrong):
            return "the review screen matched a different answer"
        return None
    index = want["question"]
    q = questions[index]
    if not a.on_question(d, q) or any(a.on_question(d, other) for other in questions if other is not q):
        return "question %d did not parse as the one on screen" % index
    if a.shows_all(d, questions) != (index == 0):
        return "shows_all should hold only on the first question"
    cursor = want["cursor"]
    if at is None or (at[0] != cursor if isinstance(cursor, int) else (at[0], at[1]) != (None, cursor)):
        return "cursor %r, expected %r" % (at, cursor)
    ticks = sorted(n for n in rows if a.ticked(d, n))
    if ticks != want["ticked"]:
        return "ticked %r, expected %r" % (ticks, want["ticked"])
    typed = a.unbox(rows[len(q["options"]) + 1])[1]
    if "typed" in want:
        line = a.squash(typed)
        if not line or not a.squash(want["typed"]).startswith(line):
            return "the free text row shows %r" % typed
    elif not a.PLACEHOLDER.match(typed):
        return "the free text row is not the placeholder: %r" % typed
    if a.untouched(d, questions) != want["untouched"]:
        return "untouched should be %s" % want["untouched"]
    return None


def verdict(answer, a, home, folder, sets, name, want):
    if want is None:
        return "no manifest entry"
    fixture = os.path.join(folder, name + ".txt")
    if not os.path.isfile(fixture):
        return "no capture"
    questions = sets[want["set"]]
    why = check_probe(answer, home, fixture, questions, want)
    if why is not None:
        return why
    with open(fixture, encoding="utf-8") as f:
        screen = f.read()
    try:
        return check(a, screen, questions, want)
    except Exception as e:
        return "%s: %s" % (type(e).__name__, e)


def main(argv):
    answer, folder = argv
    a = load(answer)
    with open(os.path.join(folder, "manifest.json"), encoding="utf-8") as f:
        manifest = json.load(f)
    names = sorted(n[:-4] for n in os.listdir(folder) if n.endswith(".txt") and not n.endswith(".ansi.txt"))
    failed = 0
    with tempfile.TemporaryDirectory() as home:
        os.mkdir(os.path.join(home, "bin"))
        tmux = os.path.join(home, "bin", "tmux")
        with open(tmux, "w") as f:
            f.write(FAKE_TMUX)
        os.chmod(tmux, 0o755)
        for name in sorted(set(names) | set(manifest["screens"])):
            why = verdict(answer, a, home, folder, manifest["sets"], name, manifest["screens"].get(name))
            print("ok %s" % name if why is None else "FAIL %s: %s" % (name, why))
            failed += why is not None
    print("%d captures, %d failed" % (len(names), failed))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
