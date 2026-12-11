#!/usr/bin/env python3
"""Replays the 2026-12-11 17:11 ask through a VM bridge's Sender against fake-botapi.py.

usage: tg-latency-bench.py --bridge A_DIR [--bridge B_DIR] [--runs N] [--stall S] [--latency L] [--handshake H]

Each run starts a fresh fake and a fresh Sender in a child process. Sides alternate A, B, A, B. The
timeline, in seconds after the warm-up status edit at 0:
  2  the press's callback answer and the ask's "Answered in Telegram" edit (core queues them together)
  3  Claude's reply into the topic
  8  the next prompt's "Your prompt" echo
  11 the next ask's post
With --stall the first answerCallbackQuery hangs S seconds, as at 17:11:18. Defaults model the VM's
measured link: 0.24 s per request, 0.6 s more on a new connection.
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

        def reply_post(message, silent):
            return model.PostMessage(sid, THREAD, message,
                                     model.MessagePost((f"m{message}",), silent, True, model.Priority.REPLY))

        answer = model.AnswerPress("cb7", "")
        edit = model.EditAsk(sid, 901, 7, "Answered in Telegram: Hanoi", ())
        reply = reply_post(1, False)
        echo = reply_post(2, True)
        ask = model.PostAsk(sid, THREAD, 8, "ask 8", (), 0)
        timeline = [(0.0, model.EditStatus(sid, THREAD, 900, "warm")), (2.0, answer), (2.0, edit),
                    (3.0, reply), (8.0, echo), (11.0, ask)]
        names = {answer: "answer", edit: "edit", reply: "reply", echo: "echo", ask: "ask"}
        queued, done = {}, {}
        start = time.monotonic()

        def collect():
            while len(done) < len(timeline):
                result = inbox.get()
                done.setdefault(names.get(result.op, "warm"), (time.monotonic() - start, type(result.result).__name__))

        collector = threading.Thread(target=collect, daemon=True)
        collector.start()
        for at, op in timeline:
            time.sleep(max(0.0, start + at - time.monotonic()))
            ops.put(op)
            queued[names.get(op, "warm")] = time.monotonic() - start
        collector.join(timeout=60)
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
    }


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
                                        "--stall", str(args.stall), "--latency", str(args.latency),
                                        "--handshake", str(args.handshake)],
                                       capture_output=True, text=True, timeout=120)
            if child.returncode != 0:
                raise SystemExit(child.stderr)
            run = json.loads(child.stdout)
            runs[side].append(run)
            print(json.dumps({"side": side, "run": index, **{k: run[k] for k in ("after_s", "order", "fresh")}}),
                  flush=True)
    for side, results in runs.items():
        print(f"== {side} ({len(results)} runs, stall {args.stall}s)")
        for name in ("answer", "edit", "reply", "echo", "ask"):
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
        missing = [r["outcome"] for r in results if len(r["outcome"]) < 6]
        print(f"  incomplete runs {len(missing)} {missing}")


if __name__ == "__main__":
    main()
