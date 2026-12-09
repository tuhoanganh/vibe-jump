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
BR=""; SRV=""; BR2=""; SRV2=""
cleanup() { kill ${BR:-} ${SRV:-} ${BR2:-} ${SRV2:-} 2>/dev/null; tmux kill-server >/dev/null 2>&1; rm -rf "$T"; }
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
SCRATCH="$H/vjprobe-test"; mkdir -p "$SCRATCH"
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
elif op == "sends":
    tid = int(sys.argv[3])
    print(" ".join(str(r.get("message_id")) for r in rows if r.get("method") == "sendMessage" and r.get("ok") and r.get("thread") == tid))
elif op == "order":
    tid = int(sys.argv[3])
    sends = [i for i, r in enumerate(rows) if r.get("method") == "sendMessage" and r.get("ok") and r.get("thread") == tid]
    pins = [i for i, r in enumerate(rows) if r.get("method") == "pinChatMessage" and r.get("ok")]
    if len(sends) < 2:
        print("no")
    else:
        first, second = rows[sends[0]], rows[sends[1]]
        status_pins = [i for i in pins if rows[i].get("message_id") == second.get("message_id")]
        opening_pinned = any(rows[i].get("message_id") == first.get("message_id") for i in pins)
        silent = first.get("silent") and second.get("silent")
        print("yes" if status_pins and sends[1] < status_pins[0] and silent and not opening_pinned else "no")
elif op == "edits":
    mid = int(sys.argv[3])
    lens = [str(r.get("text_len")) for r in rows if r.get("method") == "editMessageText" and r.get("ok") and r.get("message_id") == mid]
    print(" ".join(lens))
Q_PY
Q() { python3 -I "$T/q.py" "$T/calls.log" "$@"; }
hook() { printf '%s\n' "$2" | TMUX_PANE="$1" VJ_BRIDGE_DIR="$D" sh "$D/vj-bridge-ctl" hook; }
notify() { printf '%s' "$1" | VJ_BRIDGE_DIR="$D" sh "$D/vj-bridge-ctl" notify; }

SID=41503308-0000-4000-8000-000000000001
SID2=51503308-0000-4000-8000-000000000002
hook "$PANE" "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"source\":\"startup\"}"

ck "SessionStart creates the topic" wait_for "[ -n \"\$(Q created)\" ]"
T1="$(Q created | awk '{print $1}')"
ck "the topic is named host, folder, and sid8" [ "$(Q name createForumTopic)" = "vj-test · ~/vjprobe-test · 41503308" ]
ck "the status message is pinned" wait_for "[ \"\$(Q has pinChatMessage)\" = yes ]"
ck "SessionStart creates, then sends the opening, then the status, then pins the status" [ "$(Q order $T1)" = yes ]
OPENING="$(Q sends $T1 | awk '{print $1}')"
BARE="Claude Code
~/vjprobe-test"
ck "the opening before any meta is the header and the start path" [ "$(Q field sendMessage text_len)" = "${#BARE}" ]
mkdir -p "$D/meta"; chmod 700 "$D/meta"
printf '{"session_id":"%s","model":"Sonnet 5.5","effort":"xhigh","five_hour":null,"seven_day":null,"version":"2.1.339","project_dir":"%s","session_name":null}\n' "$SID" "$SCRATCH" > "$D/meta/$SID.json"
FULL="Claude Code v2.1.339
Sonnet 5.5 with xhigh effort
~/vjprobe-test"
ck "the first meta read fills the opening with one edit" wait_for "[ \"\$(Q edits $OPENING)\" = ${#FULL} ]"

hook "$PANE" "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH/sub\",\"prompt\":\"PROMPT_SECRET_MARKER_7Q2Z\"}"
E0="$(Q count editMessageText)"
hook "$PANE" "{\"hook_event_name\":\"Stop\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"last_assistant_message\":\"done\"}"
ck "Stop edits the pinned status past the 20 s floor" wait_long "[ \"\$(Q count editMessageText)\" -gt $E0 ]"
ck "a cd and the tmux session name rename nothing" [ "$(Q count editForumTopic)" = 0 ]
ck "the opening is filled once" [ "$(Q edits $OPENING)" = "${#FULL}" ]

notify "{\"sessionId\":\"$SID\",\"rename\":\"kubespray2\"}"
ck "a rename notify renames the topic" wait_for "[ -n \"\$(Q last-edit-name)\" ]"
ck "the renamed topic carries the new name" has "$(Q last-edit-name)" kubespray2
notify "{\"sessionId\":\"$SID\",\"archive\":true}"
ck "an archive notify closes the topic" wait_for "[ \"\$(Q thread-op closeForumTopic $T1)\" = yes ]"
notify "{\"sessionId\":\"$SID\",\"unarchive\":true}"
ck "an unarchive notify reopens the topic" wait_for "[ \"\$(Q thread-op reopenForumTopic $T1)\" = yes ]"

kill $BR 2>/dev/null; wait $BR 2>/dev/null
S0="$(Q count sendMessage)"; C0="$(Q count createForumTopic)"; E1="$(Q count editMessageText)"
HOME="$H" TMUX_TMPDIR="$TMUX_TMPDIR" VJ_BRIDGE_TICK_S=1 "${BRIDGE_LAUNCH[@]}" run >/dev/null 2>&1 &
BR=$!
ck "the bridge restarts" wait_for "[ \"\$(grep -c 'bridge up' $D/bridge.log)\" -ge 2 ]"
hook "$PANE" "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH/sub\",\"prompt\":\"again\"}"
ck "a restart edits the status" wait_long "[ \"\$(Q count editMessageText)\" -gt $E1 ]"
ck "a restart posts no second opening and creates nothing" [ "$(Q count sendMessage)" = "$S0" -a "$(Q count createForumTopic)" = "$C0" ]

N0="$(Q rows)"
hook "$PANE" "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"reason\":\"exit\"}"
ck "SessionEnd posts the end message then closes the topic" wait_long "[ \"\$(Q since-ordered $N0 sendMessage closeForumTopic)\" = yes ]"

SCRATCH2="$H/vjprobe-dead"; mkdir -p "$SCRATCH2"
tmux new-session -d -s vjprobe-dead -c "$SCRATCH2" "$ROOT/app/Tests/stub-claude.sh"
wait_for "tmux has-session -t =vjprobe-dead"
PANE2="$(pane_of vjprobe-dead)"
hook "$PANE2" "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"$SID2\",\"transcript_path\":\"$T/t2.jsonl\",\"cwd\":\"$SCRATCH2\",\"source\":\"startup\"}"
ck "a second session creates its own topic" wait_for "[ \"\$(Q count createForumTopic)\" -ge 2 ]"
T2="$(Q created | awk '{print $2}')"
ck "the second topic is named for its host, start path, and sid8" [ "$(Q last-create-name)" = "vj-test · ~/vjprobe-dead · 51503308" ]
tmux kill-session -t '=vjprobe-dead'
ck "a dead pane closes its topic on the next tick" wait_dead "[ \"\$(Q thread-op closeForumTopic $T2)\" = yes ]"

kill $BR $SRV 2>/dev/null
tmux kill-server >/dev/null 2>&1

# A state.json left by another bot has a watermark above this bot's ids. The bridge must reset it,
# replay the pending ids, and move its offset forward instead of asking for 928235530 forever.
H2="$T/home-stale"; D2="$H2/.config/vibe-jump/bridge"
PORT2="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
mkdir -p "$H2/.config/vibe-jump" "$D2"; chmod 700 "$H2/.config/vibe-jump" "$D2"
( umask 077
  cat > "$D2/bridge.env" <<EOF
VJ_BRIDGE_TOKEN=$TOKEN
VJ_BRIDGE_CHAT_ID=-1001234567890
VJ_BRIDGE_ALLOW=263847120
VJ_BRIDGE_API_BASE=http://127.0.0.1:$PORT2
EOF
  chmod 600 "$D2/bridge.env" )
printf '%s\n' '{"version":1,"last_update_id":928235529,"spool":{"inode":0,"offset":0},"sessions":{},"topics":{},"names":{},"archived":[],"panes":{},"panes_gone":[],"notes":[],"next_note":1}' > "$D2/state.json"
chmod 600 "$D2/state.json"
cat > "$T/stale-updates.json" <<'EOF'
[{"update_id":1001,"message":{"message_id":1,"chat":{"id":-1001234567890,"type":"supergroup","is_forum":true},"from":{"id":263847120,"username":"owner"},"text":"one"}},
 {"update_id":1002,"message":{"message_id":2,"chat":{"id":-1001234567890,"type":"supergroup","is_forum":true},"from":{"id":263847120,"username":"owner"},"text":"two"}},
 {"update_id":1003,"message":{"message_id":3,"chat":{"id":-1001234567890,"type":"supergroup","is_forum":true},"from":{"id":263847120,"username":"owner"},"text":"three"}},
 {"update_id":1004,"message":{"message_id":4,"chat":{"id":-1001234567890,"type":"supergroup","is_forum":true},"from":{"id":263847120,"username":"owner"},"text":"four"}},
 {"update_id":1005,"message":{"message_id":5,"chat":{"id":-1001234567890,"type":"supergroup","is_forum":true},"from":{"id":263847120,"username":"owner"},"text":"five"}}]
EOF
python3 -I "$ROOT/app/Tests/fake-botapi.py" --port "$PORT2" --mode-file "$T/mode" \
  --token "$TOKEN" --updates-file "$T/stale-updates.json" --poll-sleep 0.5 > "$T/stale-calls.log" 2>&1 &
SRV2=$!
port2_up() { python3 -c 'import socket, sys; s = socket.socket(); s.settimeout(0.2); s.connect(("127.0.0.1", int(sys.argv[1]))); s.close()' "$PORT2" 2>/dev/null; }
wait_for port2_up
HOME="$H2" TMUX_TMPDIR="$TMUX_TMPDIR" VJ_BRIDGE_TICK_S=1 "${BRIDGE_LAUNCH[@]}" run >/dev/null 2>&1 &
BR2=$!
stale_ready() { python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("last_update_id")==1005 else 1)' "$D2/state.json" 2>/dev/null; }
ck "a stale cross-bot watermark replays the served ids within 5 s" wait_until stale_ready 50
next_offset() { grep -q '"method":"getUpdates".*"offset":1006}' "$T/stale-calls.log" 2>/dev/null; }
ck "the poller asks past the last served id within 5 s" wait_until next_offset 50
ck "state.json holds the last served id" [ "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("last_update_id"))' "$D2/state.json")" = 1005 ]
NCALLS="$(grep -c '"method":"getUpdates"' "$T/stale-calls.log")"
ck "the stuck loop does not spin getUpdates" [ "$NCALLS" -lt 20 ]
kill $BR2 $SRV2 2>/dev/null; BR2=""; SRV2=""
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
