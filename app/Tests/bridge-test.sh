#!/bin/bash
# VM integration test for the bridge: fake Bot API + the real bridge + a real tmux server +
# stub-claude.sh. It runs on a VM inside a temp HOME; the Mac has no tmux, so it is written to
# run there later. It drives hooks exactly as the hook group does and notifies exactly as
# `vibe-jump --bridge-notify` does.
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

for tool in tmux python3; do
  if ! command -v $tool >/dev/null 2>&1; then
    printf '%s\n' "FAIL bridge-test needs $tool (run it on the VM, not the Mac)"
    printf '%s\n' "1 FAILED, 0 passed"
    exit 1
  fi
done

T="$(mktemp -d "${TMPDIR:-/tmp}/vj-bridge-test.XXXXXX")" || { printf '%s\n' "FAIL mktemp"; exit 1; }
# The bridge scans a bare `tmux list-panes -a`, i.e. the default socket. A private TMUX_TMPDIR keeps
# that socket out of the user's tmux server while staying visible to the bridge, which inherits it.
export TMUX_TMPDIR="$T/tmuxtmp"; mkdir -p "$TMUX_TMPDIR"
H="$T/home"; D="$H/.config/vibe-jump/bridge"
BR=""; SRV=""
cleanup() { kill ${BR:-} ${SRV:-} 2>/dev/null; tmux kill-server >/dev/null 2>&1; rm -rf "$T"; }
trap cleanup EXIT

pass=0 fail=0
P() { pass=$((pass + 1)); printf '%s\n' "PASS $1"; }
F() { fail=$((fail + 1)); printf '%s\n' "FAIL $1${2:+ ($2)}"; }
ck() { local name="$1"; shift; if "$@"; then P "$name"; else F "$name"; fi; }
has() { local o="$1"; shift; local n; for n in "$@"; do [[ "$o" == *"$n"* ]] || return 1; done; return 0; }
wait_until() { local i n="${2:-200}"; for (( i = 0; i < n; i++ )); do eval "$1" && return 0; sleep 0.1; done; return 1; }
wait_for() { wait_until "$1" 200; }    # 20 s
wait_long() { wait_until "$1" 300; }   # 30 s, past the 20 s status floor
wait_dead() { wait_until "$1" 80; }    # 8 s, the 1 s pane tick

mkdir -p "$H/.config/vibe-jump" "$D"
chmod 700 "$H/.config/vibe-jump" "$D"
TOKEN="123456789:$(printf 'a%.0s' {1..32})"
PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
( umask 077
  cat > "$D/bridge.env" <<EOF
VJ_BRIDGE_TOKEN=$TOKEN
VJ_BRIDGE_CHAT_ID=-1001234567890
VJ_BRIDGE_ALLOW=263847120
VJ_BRIDGE_HOST_LABEL=vj-test
VJ_BRIDGE_ICON_COLOR=9367192
VJ_BRIDGE_API_BASE=http://127.0.0.1:$PORT
EOF
  chmod 600 "$D/bridge.env" )
printf 'ok\n' > "$T/mode"
printf '[]\n' > "$T/updates.json"

python3 -I "$ROOT/app/Tests/fake-botapi.py" --port "$PORT" --mode-file "$T/mode" \
  --token "$TOKEN" --updates-file "$T/updates.json" --poll-sleep 0.5 > "$T/calls.log" 2> "$T/server.err" &
SRV=$!
port_up() { python3 -c 'import socket, sys; s = socket.socket(); s.settimeout(0.2); s.connect(("127.0.0.1", int(sys.argv[1]))); s.close()' "$PORT" 2>/dev/null; }
wait_for port_up || { printf '%s\n' "FAIL the fake Bot API never listened"; printf '%s\n' "1 FAILED, 0 passed"; exit 1; }

cp "$ROOT/app/Bridge/vj-bridge-ctl" "$D/vj-bridge-ctl"
chmod 700 "$D/vj-bridge-ctl"

# -I drops the source dir from sys.path, so insert it before running __main__.py from source (no zipapp).
BRIDGE_LAUNCH=(python3 -I -c 'import runpy, sys; sys.path.insert(0, sys.argv[1]); sys.argv = sys.argv[2:]; runpy.run_path(sys.argv[0], run_name="__main__")' "$ROOT/app/Bridge" "$ROOT/app/Bridge/__main__.py")
HOME="$H" TMUX_TMPDIR="$TMUX_TMPDIR" VJ_BRIDGE_TICK_S=1 "${BRIDGE_LAUNCH[@]}" run >/dev/null 2>&1 &
BR=$!
ck "the bridge starts and reaches the fake Bot API" wait_for "grep -q 'bridge up' $D/bridge.log 2>/dev/null"

TAB=$'\t'
pane_of() { tmux list-panes -a -F "#{pane_id}${TAB}#{session_name}" | awk -F"$TAB" -v s="$1" '$2 == s { print $1; exit }'; }
SCRATCH="$T/vjprobe-test"; mkdir -p "$SCRATCH"
tmux new-session -d -s vjprobe-test -c "$SCRATCH" "$ROOT/app/Tests/stub-claude.sh"
wait_for "tmux has-session -t =vjprobe-test"
PANE="$(pane_of vjprobe-test)"
if [[ -z "$PANE" ]]; then printf '%s\n' "FAIL could not read the tmux pane id"; printf '%s\n' "1 FAILED, $pass passed"; exit 1; fi

cat > "$T/q.py" <<'Q_PY'
import json, sys

rows = []
for line in open(sys.argv[1]):
    line = line.strip()
    if not line:
        continue
    try:
        rows.append(json.loads(line))
    except ValueError:
        pass  # the server may be mid-write on the last line
op = sys.argv[2]
methods = [r.get("method") for r in rows]

if op == "rows":
    print(len(rows))
elif op == "has":
    print("yes" if sys.argv[3] in methods else "no")
elif op == "count":
    print(sum(1 for m in methods if m == sys.argv[3]))
elif op == "name":
    for r in rows:
        if r.get("method") == sys.argv[3]:
            print(r.get("name", "")); break
elif op == "last-create-name":
    names = [r.get("name", "") for r in rows if r.get("method") == "createForumTopic"]
    print(names[-1] if names else "")
elif op == "last-edit-name":
    names = [r.get("name", "") for r in rows if r.get("method") == "editForumTopic"]
    print(names[-1] if names else "")
elif op == "created":
    print(" ".join(str(r.get("thread")) for r in rows if r.get("method") == "createForumTopic"))
elif op == "ordered":
    want = sys.argv[3:]; pos = 0
    for m in methods:
        if pos < len(want) and m == want[pos]:
            pos += 1
    print("yes" if pos == len(want) else "no")
elif op == "since-ordered":
    start = int(sys.argv[3]); want = sys.argv[4:]; pos = 0
    for r in rows[start:]:
        if pos < len(want) and r.get("method") == want[pos]:
            pos += 1
    print("yes" if pos == len(want) else "no")
elif op == "thread-op":
    m = sys.argv[3]; tid = int(sys.argv[4])
    print("yes" if any(r.get("method") == m and r.get("thread") == tid for r in rows) else "no")
elif op == "field":
    for r in rows:
        if r.get("method") == sys.argv[3]:
            print(r.get(sys.argv[4], "")); break
Q_PY
Q() { python3 -I "$T/q.py" "$T/calls.log" "$@"; }
hook() { printf '%s\n' "$2" | TMUX_PANE="$1" VJ_BRIDGE_DIR="$D" sh "$D/vj-bridge-ctl" hook; }
notify() { printf '%s' "$1" | VJ_BRIDGE_DIR="$D" sh "$D/vj-bridge-ctl" notify; }

SID=41503308-0000-4000-8000-000000000001
SID2=51503308-0000-4000-8000-000000000002
hook "$PANE" "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"source\":\"startup\"}"

ck "SessionStart creates the topic" wait_for "[ -n \"\$(Q created)\" ]"
T1="$(Q created | awk '{print $1}')"
ck "the topic is named <folder> · <sid8>" [ "$(Q name createForumTopic)" = "vjprobe-test · 41503308" ]
ck "the status message is sent into the new topic" wait_for "[ \"\$(Q thread-op sendMessage $T1)\" = yes ]"
ck "the status message has text" [ "$(Q field sendMessage text_len)" -gt 0 ]
ck "the status message is pinned" wait_for "[ \"\$(Q has pinChatMessage)\" = yes ]"
ck "the pin targets a real message" [ "$(Q field pinChatMessage message_id)" -gt 0 ]
ck "SessionStart creates, sends, then pins, in order" [ "$(Q ordered createForumTopic sendMessage pinChatMessage)" = yes ]

hook "$PANE" "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"prompt\":\"PROMPT_SECRET_MARKER_7Q2Z\"}"
E0="$(Q count editMessageText)"
hook "$PANE" "{\"hook_event_name\":\"Stop\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"last_assistant_message\":\"done\"}"
ck "Stop edits the pinned status past the 20 s floor" wait_long "[ \"\$(Q count editMessageText)\" -gt $E0 ]"

notify "{\"sessionId\":\"$SID\",\"rename\":\"kubespray2\"}"
ck "a rename notify renames the topic" wait_for "[ -n \"\$(Q last-edit-name)\" ]"
ck "the renamed topic carries the new name" has "$(Q last-edit-name)" kubespray2
notify "{\"sessionId\":\"$SID\",\"archive\":true}"
ck "an archive notify closes the topic" wait_for "[ \"\$(Q thread-op closeForumTopic $T1)\" = yes ]"
notify "{\"sessionId\":\"$SID\",\"unarchive\":true}"
ck "an unarchive notify reopens the topic" wait_for "[ \"\$(Q thread-op reopenForumTopic $T1)\" = yes ]"

N0="$(Q rows)"
hook "$PANE" "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"reason\":\"exit\"}"
ck "SessionEnd posts the end message then closes the topic" wait_long "[ \"\$(Q since-ordered $N0 sendMessage closeForumTopic)\" = yes ]"

SCRATCH2="$T/vjprobe-dead"; mkdir -p "$SCRATCH2"
tmux new-session -d -s vjprobe-dead -c "$SCRATCH2" "$ROOT/app/Tests/stub-claude.sh"
wait_for "tmux has-session -t =vjprobe-dead"
PANE2="$(pane_of vjprobe-dead)"
hook "$PANE2" "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"$SID2\",\"transcript_path\":\"$T/t2.jsonl\",\"cwd\":\"$SCRATCH2\",\"source\":\"startup\"}"
ck "a second session creates its own topic" wait_for "[ \"\$(Q count createForumTopic)\" -ge 2 ]"
T2="$(Q created | awk '{print $2}')"
ck "the second topic is named for its folder and sid8" [ "$(Q last-create-name)" = "vjprobe-dead · 51503308" ]
tmux kill-session -t '=vjprobe-dead'
ck "a dead pane closes its topic on the next tick" wait_dead "[ \"\$(Q thread-op closeForumTopic $T2)\" = yes ]"

kill $BR $SRV 2>/dev/null
tmux kill-server >/dev/null 2>&1
ck "bridge.log carries no prompt text" [ -z "$(grep -F PROMPT_SECRET_MARKER_7Q2Z "$D/bridge.log" 2>/dev/null)" ]
topics_ok() { python3 -I -c 'import json, sys
s = json.load(open(sys.argv[1])); want = {int(x) for x in sys.argv[2:]}; found = set()
def walk(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if isinstance(k, str) and "thread" in k.lower() and isinstance(v, int) and not isinstance(v, bool):
                found.add(v)
            walk(v)
    elif isinstance(o, list):
        for v in o: walk(v)
walk(s)
print("ok" if want <= found else "missing %s from %s" % (want, sorted(found)))' "$D/state.json" $T1 $T2; }
ck "state.json holds both topics" [ "$(topics_ok)" = ok ]

if (( fail )); then printf '%s\n' "$fail FAILED, $pass passed"; exit 1; fi
printf '%s\n' "ALL PASSED ($pass checks)"
