#!/usr/bin/env python3
"""Replays a live Remote Machine ask through a Remote Machine bridge's Sender against fake-botapi.py.

usage: tg-latency-bench.py --bridge A_DIR [--bridge B_DIR] [--scenario press|burst] [--runs N] [--stall S]
                           [--latency L] [--handshake H]

Each run starts a fresh fake and a fresh Sender in a child process. Sides alternate A, B, A, B.

The `press` scenario (default) is the 2026-12-11 17:11 ask, in seconds after the warm-up status edit at 0:
  2  the press's callback answer and the ask's "Answered in Telegram" edit (core queues them together)
  3  Claude's reply into the topic
  8  the next prompt's "Your prompt" echo
  11 the next ask's post
With --stall the first answerCallbackQuery hangs S seconds, as at 17:11:18.

The `burst` scenario is the 2026-12-11 17:57 multi-select: a new topic with its opening, pinned status,
rename and filled opening, three question posts, an echo and a reply, two status edits, four toggles
(each a keyboard edit and its callback answer), then Submit at 49 s, whose answer and "Answered in
Telegram" edit find 20 calls in the 61 s window when callback answers spend the budget.

Defaults model the Remote Machine's measured link: 0.24 s per request, 0.6 s more on a new connection.
"""
import argparse
import json
import queue
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

TOKEN = "123456:bench"
CHAT = -1001234567890
THREAD = 903
FAKE = Path(__file__).with_name("fake-botapi.py")


def one(args) -> dict:
    sys.path.insert(0, args.bridge)
    import model
    import telegram

    sid = model.SessionId("41503308-aaaa-bbbb-cccc-000000000000")
    port = _free_port()
    mode = Path(args.tmp) / "mode"
    mode.write_text(f"stall:answerCallbackQuery:{args.stall}" if args.stall else "ok")
    fake = subprocess.Popen([sys.executable, "-I", str(FAKE), "--port", str(port), "--mode-file", str(mode),
                             "--latency", str(args.latency), "--handshake", str(args.handshake)],
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    try:
        _wait_port(port)
        cfg = model.Config(api_base=f"http://127.0.0.1:{port}", chat_id=CHAT,
                           allow=model.Allowlist(frozenset({1}), frozenset()), host_label="bench", icon_color=0)
        api = telegram.BotApi(cfg, TOKEN)
        calls = []
        real_call = api.call

        def timed(method, params, timeout):
            started = time.monotonic()
            result = real_call(method, params, timeout)
            calls.append({"method": method, "ms": round((time.monotonic() - started) * 1000),
                          "outcome": type(result[0]).__name__})
            return result

        api.call = timed
        ops, inbox = queue.Queue(), queue.Queue()
        sender = telegram.Sender(api, cfg, ops, inbox)
        threading.Thread(target=sender.run, daemon=True).start()

        timeline = SCENARIOS[args.scenario](model, sid)
        names = {op: name for _, name, op in timeline}
        queued, done = {}, {}
        start = time.monotonic()

        def collect():
            while len(done) < len(timeline):
                result = inbox.get()
                done.setdefault(names[result.op], (time.monotonic() - start, type(result.result).__name__))

        collector = threading.Thread(target=collect, daemon=True)
        collector.start()
        for at, name, op in timeline:
            time.sleep(max(0.0, start + at - time.monotonic()))
            ops.put(op)
            queued[name] = time.monotonic() - start
        collector.join(timeout=timeline[-1][0] + 75)
    finally:
        fake.terminate()
        out, _ = fake.communicate(timeout=5)
    served = [json.loads(line) for line in out.splitlines() if line.startswith("{")]
    posts = [entry for entry in served if entry["method"] == "sendMessage" and entry.get("thread") == THREAD]
    return {
        "after_s": {name: round(done[name][0] - queued[name], 2) for name in done if name in queued},
        "outcome": {name: done[name][1] for name in done},
        "order": [_post_name(entry) for entry in posts],
        "calls": calls,
        "fresh": sum(1 for entry in served if entry.get("fresh")),
        "expected": len(timeline),
    }


def _press(model, sid) -> list:
    def reply_post(message, silent):
        return model.PostMessage(sid, THREAD, message,
                                 model.MessagePost((f"m{message}",), silent, True, model.Priority.REPLY))

    return [(0.0, "warm", model.EditStatus(sid, THREAD, 900, "warm")),
            (2.0, "answer", model.AnswerPress("cb7", "")),
            (2.0, "edit", model.EditAsk(sid, 901, 7, "Answered in Telegram: Hanoi", ())),
            (3.0, "reply", reply_post(1, False)),
            (8.0, "echo", reply_post(2, True)),
            (11.0, "ask", model.PostAsk(sid, THREAD, 8, "ask 8", (), 0))]


def _burst(model, sid) -> list:
    def post(message, silent):
        return model.PostMessage(sid, THREAD, message,
                                 model.MessagePost((f"m{message}",), silent, True, model.Priority.REPLY))

    def keys(part, checked):
        return ((("✓ a" if checked else "a", f"ask:t:{part}"),),)

    timeline = [(0.0, "create", model.CreateTopic(sid, "bench", model.TitleFacts())),
                (0.0, "opening", model.PostOpening(sid, THREAD, "opening", False)),
                (0.0, "status", model.PostStatus(sid, THREAD, "working")),
                (1.0, "rename", model.RenameTopic(sid, THREAD, "bench renamed")),
                (6.0, "fill", model.EditOpening(sid, THREAD, 1000, "opening filled")),
                (2.0, "echo", post(1, True)),
                (2.0, "reply", post(2, False))]
    timeline += [(0.5, f"q{part}", model.PostAsk(sid, THREAD, 8, f"question {part}", keys(part, False), part))
                 for part in range(3)]
    timeline += [(24.0, "status2", model.EditStatus(sid, THREAD, 1001, "waiting")),
                 (45.0, "status3", model.EditStatus(sid, THREAD, 1001, "still waiting"))]
    for index, (at, part) in enumerate(((26.0, 0), (30.0, 1), (34.0, 2), (46.0, 1))):
        timeline += [(at, f"toggle{index + 1}", model.EditAsk(sid, 2000 + part, 8, None, keys(part, index < 3), part)),
                     (at, f"answer{index + 1}", model.AnswerPress(f"cb{index + 1}", ""))]
    timeline += [(49.0, "answer", model.AnswerPress("cb-submit", "")),
                 (49.0, "edit", model.EditAsk(sid, 2000, 8, "Answered in Telegram: a", (), 0))]
    return sorted(timeline, key=lambda item: item[0])


SCENARIOS = {"press": _press, "burst": _burst}


def _post_name(entry: dict) -> str:
    if "buttons" in entry:
        return "ask"
    return "echo" if entry.get("silent") else "reply"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def _wait_port(port: int) -> None:
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.1).close()
            return
        except OSError:
            time.sleep(0.05)
    raise SystemExit("fake did not start")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bridge", action="append", required=True)
    parser.add_argument("--scenario", choices=sorted(SCENARIOS), default="press")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--stall", type=float, default=0.0)
    parser.add_argument("--latency", type=float, default=0.24)
    parser.add_argument("--handshake", type=float, default=0.6)
    parser.add_argument("--one", action="store_true")
    parser.add_argument("--tmp", default="")
    args = parser.parse_args()
    if args.one:
        args.bridge = args.bridge[0]
        print(json.dumps(one(args)))
        return
    runs ={side: [] for side in args.bridge}
    for index in range(args.runs):
        for side in args.bridge:
            with tempfile.TemporaryDirectory() as tmp:
                child = subprocess.run([sys.executable, "-I", __file__, "--one", "--bridge", side, "--tmp", tmp,
                                        "--scenario", args.scenario, "--stall", str(args.stall),
                                        "--latency", str(args.latency), "--handshake", str(args.handshake)],
                                       capture_output=True, text=True, timeout=180)
            if child.returncode != 0:
                raise SystemExit(child.stderr)
            run = json.loads(child.stdout)
            runs[side].append(run)
            print(json.dumps({"side": side, "run": index, **{k: run[k] for k in ("after_s", "order", "fresh")}}),
                  flush=True)
    for side, results in runs.items():
        print(f"== {side} ({len(results)} runs, {args.scenario}, stall {args.stall}s)")
        for name in results[0]["after_s"]:
            values = [r["after_s"][name] for r in results if name in r["after_s"]]
            if values:
                print(f"  {name:6} median {statistics.median(values):6.2f}s  range {min(values):.2f}-{max(values):.2f}"
                      f"  n={len(values)}")
        sends = [c["ms"] for r in results for c in r["calls"] if c["outcome"] == "Ok"]
        fails = [c for r in results for c in r["calls"] if c["outcome"] != "Ok"]
        print(f"  call   median {statistics.median(sends)} ms  range {min(sends)}-{max(sends)} ms  ok={len(sends)}"
              f"  failed={len(fails)} {sorted({(c['method'], c['outcome'], c['ms']) for c in fails})}")
        print(f"  fresh connections per run {[r['fresh'] for r in results]}")
        orders = {tuple(r["order"]) for r in results}
        print(f"  topic order {sorted(orders)}")
        missing = [r["outcome"] for r in results if len(r["outcome"]) < r["expected"]]
        print(f"  incomplete runs {len(missing)} {missing}")


if __name__ == "__main__":
    main()
