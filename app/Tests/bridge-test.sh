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
HOME="$H" TMUX_TMPDIR="$TMUX_TMPDIR" VJ_BRIDGE_TICK_S=1 VJ_BRIDGE_TG_BUDGET=64 "${BRIDGE_LAUNCH[@]}" run >/dev/null 2>&1 &
BR=$!
ck "the bridge starts and reaches the fake Bot API" wait_for "grep -q 'bridge up' $D/bridge.log 2>/dev/null"
ck "the bridge formatter passes the golden HTML, echo, and conversation" \
  [ "$(python3 -I "$ROOT/app/Bridge" selftest "$ROOT/app/Tests/bridge-golden" 2>&1 | tail -1)" = "ALL PASSED" ]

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
elif op == "len":
    mid = int(sys.argv[3])
    print(next((r.get("text_len") for r in rows if r.get("method") == "sendMessage" and r.get("ok")
                and r.get("message_id") == mid), 0))
elif op == "silent":
    tid = int(sys.argv[3])
    print(" ".join(str(r.get("message_id")) for r in rows if r.get("method") == "sendMessage" and r.get("ok")
                   and r.get("thread") == tid and r.get("silent")))
elif op == "sound":
    tid = int(sys.argv[3])
    print(" ".join(str(r.get("message_id")) for r in rows if r.get("method") == "sendMessage" and r.get("ok")
                   and r.get("thread") == tid and not r.get("silent")))
elif op == "thread-of":
    mid = int(sys.argv[3])
    print(next((r.get("thread") for r in rows if r.get("method") == "sendMessage" and r.get("ok")
                and r.get("message_id") == mid), ""))
elif op == "pos":
    tid = int(sys.argv[3]); mid = int(sys.argv[4])
    ids = [r.get("message_id") for r in rows if r.get("method") == "sendMessage" and r.get("ok")
           and r.get("thread") == tid]
    print(ids.index(mid) if mid in ids else -1)
elif op == "count-len":
    print(sum(1 for r in rows if r.get("method") == "sendMessage" and r.get("ok")
              and r.get("text_len") == int(sys.argv[3])))
elif op == "html":
    tid = int(sys.argv[3])
    print(" ".join(str(r.get("message_id")) for r in rows if r.get("method") == "sendMessage" and r.get("ok")
                   and r.get("thread") == tid and r.get("html")))
elif op == "general-left":
    landed = [r.get("message_id") for r in rows if r.get("method") == "sendMessage" and r.get("general")]
    deleted = {r.get("message_id") for r in rows if r.get("method") == "deleteMessage" and r.get("ok")}
    print(len([m for m in landed if m not in deleted]))
elif op == "last-general":
    landed = [r.get("message_id") for r in rows if r.get("method") == "sendMessage" and r.get("general")]
    print(landed[-1] if landed else "")
elif op == "ask-post":
    tid = int(sys.argv[3])
    posts = [r for r in rows if r.get("method") == "sendMessage" and r.get("ok") and r.get("thread") == tid
             and r.get("buttons")]
    print(" ".join([str(posts[-1].get("message_id"))] + posts[-1]["buttons"]) if posts else "")
elif op == "ask-final":
    mid = int(sys.argv[3])
    print(" ".join(str(r.get("text_len")) for r in rows if r.get("method") == "editMessageText" and r.get("ok")
                   and r.get("message_id") == mid and r.get("buttons") == []))
elif op == "ask-keys":
    mid = int(sys.argv[3])
    edits = [r for r in rows if r.get("method") in ("editMessageReplyMarkup", "editMessageText") and r.get("ok")
             and r.get("message_id") == mid and r.get("buttons")]
    print(" ".join(edits[-1]["buttons"]) if edits else "")
elif op == "answered":
    print(" ".join(str(r.get("callback")) for r in rows if r.get("method") == "answerCallbackQuery" and r.get("ok")))
elif op == "timeline":
    tid = int(sys.argv[3])
    print(" ".join(("send:%s" % r.get("text_len")) if r.get("method") == "sendMessage" else "close"
                   for r in rows if r.get("ok") and r.get("thread") == tid
                   and r.get("method") in ("sendMessage", "closeForumTopic")))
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

thread_sends() { Q sends "$1" | wc -w | tr -d ' '; }
wait_thread() { local tid=$1 want=$2; wait_until "[ \"\$(thread_sends $tid)\" -ge $want ]"; }
last_send() { Q sends "$1" | awk '{print $NF}'; }
sample_body() { python3 -I -c 'import json,sys; b=json.load(open(sys.argv[1]))["body"]; b["session_id"]=sys.argv[2]; b["cwd"]=sys.argv[3]; print(json.dumps(b))' "$1" "$2" "$3"; }
echo_len() { python3 -I -c 'import json,sys; sys.path.insert(0,sys.argv[2]); import conversation; b=json.load(open(sys.argv[1]))["body"]; print(len(conversation.echo_parts(b["prompt"])[0].encode()))' "$1" "$ROOT/app/Bridge"; }
line_len() { python3 -I -c 'import sys; sys.stdout.write(str(len(sys.argv[1].encode())))' "$1"; }

# The remote hook samples become the reply, the echo, and the one-liners a VM session posts.
CONV_PROMPT="$ROOT/app/Tests/hook-samples/remote-006-UserPromptSubmit.json"
CONV_STOP="$ROOT/app/Tests/hook-samples/remote-010-Stop.json"
CONV_ECHO_LEN="$(echo_len "$CONV_PROMPT")"
S_ECHO="$(thread_sends $T1)"
hook "$PANE" "$(sample_body "$CONV_PROMPT" "$SID" "$SCRATCH")"
ck "a remote prompt posts an echo into the topic" wait_thread $T1 $((S_ECHO + 1))
CONV_ECHO="$(last_send $T1)"
ck "the echo quotes the prompt behind a header" [ "$(Q len $CONV_ECHO)" = "$CONV_ECHO_LEN" ]
ck "the echo lands in the session thread" [ "$(Q thread-of $CONV_ECHO)" = "$T1" ]
ck "the echo is silent" [ "$(Q silent $T1 | awk '{print $NF}')" = "$CONV_ECHO" ]
ck "the echo is HTML" [ "$(Q html $T1 | awk '{print $NF}')" = "$CONV_ECHO" ]

S_REPLY="$(thread_sends $T1)"
hook "$PANE" "$(sample_body "$CONV_STOP" "$SID" "$SCRATCH")"
ck "a finished turn posts its reply" wait_thread $T1 $((S_REPLY + 1))
CONV_REPLY="$(last_send $T1)"
ck "the reply carries the Stop message" [ "$(Q len $CONV_REPLY)" = "6" ]
ck "the reply is HTML" [ "$(Q html $T1 | awk '{print $NF}')" = "$CONV_REPLY" ]
ck "the reply sounds" [ "$(Q sound $T1 | awk '{print $NF}')" = "$CONV_REPLY" ]
ck "the echo is sent before the reply" [ "$(Q pos $T1 $CONV_ECHO)" -lt "$(Q pos $T1 $CONV_REPLY)" ]

check_line() {
  local sample="$1" line="$2" silent="$3" before mid want
  want="$(line_len "$line")"
  before="$(thread_sends $T1)"
  hook "$PANE" "$(sample_body "$sample" "$SID" "$SCRATCH")"
  if ! wait_thread $T1 $((before + 1)); then F "$line posted"; return; fi
  mid="$(last_send $T1)"
  if [ "$(Q len $mid)" = "$want" ]; then P "$line posted"; else F "$line posted" "len $(Q len $mid) != $want"; fi
  if [ "$silent" = 1 ]; then
    [ "$(Q silent $T1 | awk '{print $NF}')" = "$mid" ] && P "$line is silent" || F "$line is silent"
  else
    [ "$(Q sound $T1 | awk '{print $NF}')" = "$mid" ] && P "$line sounds" || F "$line sounds"
  fi
}
# A reply already told the owner the session waits, so its idle notification adds nothing.
IDLE_SAMPLE="$ROOT/app/Tests/hook-samples/local-run2-005-Notification.json"
N_IDLE="$(thread_sends $T1)"
hook "$PANE" "$(sample_body "$IDLE_SAMPLE" "$SID" "$SCRATCH")"
sleep 1
ck "an idle notification after a reply posts nothing" [ "$(thread_sends $T1)" = "$N_IDLE" ]
check_line "$ROOT/app/Tests/hook-samples/doc-s21-001-PreCompact.json" "🗜 Compacting the conversation" 1
check_line "$ROOT/app/Tests/hook-samples/doc-s21-002-PostCompact.json" "✅ Compaction finished" 1
check_line "$ROOT/app/Tests/hook-samples/doc-s21-003-StopFailure.json" "⚠️ Error: rate_limit" 0
ck "no reply or prompt text reaches the bridge log" [ -z "$(grep -F PONG-B "$D/bridge.log" 2>/dev/null)" ]

# A new turn that ends without a reply, such as an interrupt, gets the waiting line once.
hook "$PANE" "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"prompt\":\"an interrupted turn\"}"
ck "the interrupt turn posts its echo" wait_thread $T1 $((N_IDLE + 4))
check_line "$IDLE_SAMPLE" "⏳ Waiting for your input" 0
N_ONCE="$(thread_sends $T1)"
hook "$PANE" "$(sample_body "$IDLE_SAMPLE" "$SID" "$SCRATCH")"
sleep 1
ck "the idle line posts at most once per turn" [ "$(thread_sends $T1)" = "$N_ONCE" ]

# One silent list per turn, edited in place as each subagent stops.
SL_FIXTURE="$ROOT/app/Tests/fixtures/agent-aefa466a22bcab1ca.jsonl"
SL_LENS="$(python3 -I -c 'import sys
sys.path.insert(0, sys.argv[1])
import subagents
a = subagents.AgentList()
a.call("general-purpose", "probe one")
a.start("sl-a1", "general-purpose")
running = len(a.text().encode())
a.stop("sl-a1", "general-purpose", subagents.stats(sys.argv[2]))
print(running, len(a.text().encode()))' "$ROOT/app/Bridge" "$SL_FIXTURE")"
read -r SL_RUN_LEN SL_DONE_LEN <<< "$SL_LENS"
SL_BASE="$(thread_sends $T1)"
hook "$PANE" "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"prompt\":\"run one agent\"}"
ck "the subagent turn starts with the prompt echo" wait_thread $T1 $((SL_BASE + 1))
SL_BEFORE="$(thread_sends $T1)"
hook "$PANE" "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"tool_name\":\"Agent\",\"tool_use_id\":\"call-sl-1\",\"tool_input\":{\"subagent_type\":\"general-purpose\",\"description\":\"probe one\"}}"
hook "$PANE" "{\"hook_event_name\":\"SubagentStart\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"agent_id\":\"sl-a1\",\"agent_type\":\"general-purpose\"}"
ck "a subagent start posts one list message" wait_thread $T1 $((SL_BEFORE + 1))
SL_LIST="$(last_send $T1)"
ck "the list row shows the run running" [ "$(Q len $SL_LIST)" = "$SL_RUN_LEN" ]
ck "the list is silent" has "$(Q silent $T1)" "$SL_LIST"
ck "the list is HTML" has "$(Q html $T1)" "$SL_LIST"
hook "$PANE" "{\"hook_event_name\":\"SubagentStop\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH\",\"agent_id\":\"sl-a1\",\"agent_type\":\"general-purpose\",\"agent_transcript_path\":\"$SL_FIXTURE\"}"
ck "a subagent stop edits the list" wait_for "[ -n \"\$(Q edits $SL_LIST)\" ]"
ck "the done row carries Claude Code's own elapsed time and tokens" \
  [ "$(Q edits $SL_LIST | awk '{print $NF}')" = "$SL_DONE_LEN" ]
ck "the stop posted no second list" [ "$(thread_sends $T1)" = "$((SL_BEFORE + 1))" ]
ck "the list text stays out of the bridge log" [ -z "$(grep -F 'probe one' "$D/bridge.log" 2>/dev/null)" ]
ck "the transcript path stays out of the bridge log" [ -z "$(grep -F 'agent-aefa' "$D/bridge.log" 2>/dev/null)" ]

notify "{\"sessionId\":\"$SID\",\"rename\":\"kubespray2\"}"
ck "a rename notify renames the topic" wait_for "[ -n \"\$(Q last-edit-name)\" ]"
ck "the renamed topic carries the new name" has "$(Q last-edit-name)" kubespray2
notify "{\"sessionId\":\"$SID\",\"archive\":true}"
ck "an archive notify closes the topic" wait_for "[ \"\$(Q thread-op closeForumTopic $T1)\" = yes ]"
notify "{\"sessionId\":\"$SID\",\"unarchive\":true}"
ck "an unarchive notify reopens the topic" wait_for "[ \"\$(Q thread-op reopenForumTopic $T1)\" = yes ]"

kill $BR 2>/dev/null; wait $BR 2>/dev/null
OPENING_POSTS="$(Q count-len ${#FULL})"; C0="$(Q count createForumTopic)"; E1="$(Q count editMessageText)"
HOME="$H" TMUX_TMPDIR="$TMUX_TMPDIR" VJ_BRIDGE_TICK_S=1 VJ_BRIDGE_TG_BUDGET=64 "${BRIDGE_LAUNCH[@]}" run >/dev/null 2>&1 &
BR=$!
ck "the bridge restarts" wait_for "[ \"\$(grep -c 'bridge up' $D/bridge.log)\" -ge 2 ]"
AV_BYTES="$(wc -c < "$ROOT/app/Bridge/creature-B-ember.mp4" | tr -d ' ')"
ck "the first connect sets the bot's creature avatar once" [ "$(Q count setMyProfilePhoto)" = 1 ]
ck "the avatar is the animated MP4 multipart" [ "$(Q field setMyProfilePhoto type)" = animated ]
ck "the avatar's static frame is the working creature" [ "$(Q field setMyProfilePhoto main_frame)" = 3.5 ]
ck "the multipart carries the shipped MP4" [ "$(Q field setMyProfilePhoto file_bytes)" = "$AV_BYTES" ]
ck "the multipart file part is named by the photo's attach ref" [ "$(Q field setMyProfilePhoto file_field)" = anim ]
ck "a reconnect with the same bot and file sets no second avatar" [ "$(Q count setMyProfilePhoto)" = 1 ]
ck "the avatar record holds only the hash" [ "$(python3 -I -c 'import json,sys; s=json.load(open(sys.argv[1])); print(len(s.get("avatar_hash","")))' "$D/state.json")" = 64 ]
hook "$PANE" "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"$SID\",\"transcript_path\":\"$T/t1.jsonl\",\"cwd\":\"$SCRATCH/sub\",\"prompt\":\"again\"}"
ck "a restart edits the status" wait_long "[ \"\$(Q count editMessageText)\" -gt $E1 ]"
ck "a restart posts no second opening and creates nothing" [ "$(Q count-len ${#FULL})" = "$OPENING_POSTS" -a "$(Q count createForumTopic)" = "$C0" ]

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
ck "a dead pane closes its topic after its opening and status" wait_for "[ \"\$(Q thread-op closeForumTopic $T2)\" = yes ]"
ck "the dead pane's topic holds the opening, the status, the end notice, then the close" \
  [ "$(Q timeline $T2 | awk '{$1 = "opening"; $2 = "status"; print}')" = "opening status send:13 close" ]

# After the owner deletes a topic, a send can answer 200 and land in General. The stray must be
# deleted and the message re-sent into the recreated topic after its opening and status.
SID3=61503308-0000-4000-8000-000000000003
SCRATCH3="$H/vjprobe-conv"; mkdir -p "$SCRATCH3"
tmux new-session -d -s vjprobe-conv -c "$SCRATCH3" "$ROOT/app/Tests/stub-claude.sh"
wait_for "tmux has-session -t =vjprobe-conv"
PANE3="$(pane_of vjprobe-conv)"
C_CREATES="$(Q count createForumTopic)"
hook "$PANE3" "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"$SID3\",\"transcript_path\":\"$T/t3.jsonl\",\"cwd\":\"$SCRATCH3\",\"source\":\"startup\"}"
ck "the stray test session creates its topic" wait_for "[ \"\$(Q count createForumTopic)\" -gt $C_CREATES ]"
T3="$(Q created | awk '{print $3}')"
ck "the stray test topic posts its opening and status" wait_thread $T3 2
make_echo_len() { python3 -I -c 'import sys; sys.path.insert(0,sys.argv[2]); import conversation; print(len(conversation.echo_parts(sys.argv[1])[0].encode()))' "$1" "$ROOT/app/Bridge"; }
DEL_ECHO_LEN="$(make_echo_len DELETED_ECHO_7K)"
printf 'deleted:%s\n' "$T3" > "$T/mode"
C_BEFORE="$(Q count createForumTopic)"
hook "$PANE3" "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"$SID3\",\"transcript_path\":\"$T/t3.jsonl\",\"cwd\":\"$SCRATCH3\",\"prompt\":\"DELETED_ECHO_7K\"}"
ck "the send into the deleted topic is discovered as a misroute" wait_for "grep -q 'tg topic misrouted sid=61503308 thread=$T3' $D/bridge.log"
ck "the deleted topic is dropped" wait_for "grep -q 'tg topic gone sid=61503308 thread=$T3' $D/bridge.log"
ck "the stray send lands in General" wait_for "[ -n \"\$(Q last-general)\" ]"
STRAY="$(Q last-general)"
ck "the stray send is deleted from General" wait_for "grep -q 'tg stray deleted 61503308 message=$STRAY' $D/bridge.log"
ck "the delete targets the stray message" [ -n "$(grep '"method":"deleteMessage"' "$T/calls.log" | grep "\"message_id\":$STRAY")" ]
ck "nothing is left in General" [ "$(Q general-left)" = 0 ]
ck "the gone message is requeued" grep -q 'tg message requeued 61503308' "$D/bridge.log"
ck "the deleted topic is recreated" wait_for "[ \"\$(Q count createForumTopic)\" -gt $C_BEFORE ]"
T4="$(Q created | awk '{print $4}')"
ck "the recreated topic holds the opening, the status, then the echo" wait_thread $T4 3
DEL_ECHO="$(Q sends $T4 | awk '{print $3}')"
ck "the third message in the recreated topic is the re-sent echo" [ "$(Q len $DEL_ECHO)" = "$DEL_ECHO_LEN" ]
ck "the re-sent echo is silent" [ "$(Q silent $T4 | awk '{print $3}')" = "$DEL_ECHO" ]
ck "the re-sent echo lands after the opening and the status" [ "$(Q pos $T4 $DEL_ECHO)" = 2 ]
hook "$PANE3" "{\"hook_event_name\":\"Stop\",\"session_id\":\"$SID3\",\"transcript_path\":\"$T/t3.jsonl\",\"cwd\":\"$SCRATCH3\",\"last_assistant_message\":\"PONG-D\"}"
ck "the next reply follows the re-sent echo" wait_thread $T4 4
ck "the reply comes after the re-sent echo" [ "$(Q pos $T4 $(Q sends $T4 | awk '{print $4}'))" = 3 ]
ck "General stays empty after the reply" [ "$(Q general-left)" = 0 ]
printf 'ok\n' > "$T/mode"

# `claude -p` ends right after its reply: Stop and SessionEnd land within a second of the first hook.
# The topic still gets its opening, status, echo, and reply, and only then the close.
SID5=71503308-0000-4000-8000-000000000005
SCRATCH5="$H/vjprobe-quick"; mkdir -p "$SCRATCH5"
tmux new-session -d -s vjprobe-quick -c "$SCRATCH5" "$ROOT/app/Tests/stub-claude.sh"
wait_for "tmux has-session -t =vjprobe-quick"
PANE5="$(pane_of vjprobe-quick)"
Q_CREATES="$(Q count createForumTopic)"
hook "$PANE5" "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"$SID5\",\"transcript_path\":\"$T/t5.jsonl\",\"cwd\":\"$SCRATCH5\",\"source\":\"startup\"}"
hook "$PANE5" "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"$SID5\",\"transcript_path\":\"$T/t5.jsonl\",\"cwd\":\"$SCRATCH5\",\"prompt\":\"QUICK_PROMPT_5R\"}"
hook "$PANE5" "{\"hook_event_name\":\"Stop\",\"session_id\":\"$SID5\",\"transcript_path\":\"$T/t5.jsonl\",\"cwd\":\"$SCRATCH5\",\"last_assistant_message\":\"PONG-Q\"}"
hook "$PANE5" "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"$SID5\",\"transcript_path\":\"$T/t5.jsonl\",\"cwd\":\"$SCRATCH5\",\"reason\":\"other\"}"
ck "a session that ends right after its reply still creates its topic" wait_for "[ \"\$(Q count createForumTopic)\" -gt $Q_CREATES ]"
T5="$(Q created | awk '{print $NF}')"
ck "the quick session's topic closes" wait_for "[ \"\$(Q thread-op closeForumTopic $T5)\" = yes ]"
sleep 2
QUICK_BARE="Claude Code
~/vjprobe-quick"
QUICK_WANT="send:${#QUICK_BARE} status send:$(make_echo_len QUICK_PROMPT_5R) send:6 send:13 close"
ck "the quick topic gets the opening, status, echo, reply, end notice, then the close" \
  [ "$(Q timeline $T5 | awk '{$2 = "status"; print}')" = "$QUICK_WANT" ]
ck "the quick session's status is pinned" [ -n "$(grep '"method":"pinChatMessage"' "$T/calls.log" | grep "\"message_id\":$(Q sends $T5 | awk '{print $2}')")" ]
ck "no held message is skipped" [ -z "$(grep -F 'tg message skipped' "$D/bridge.log")" ]
ck "General stays empty after the quick session" [ "$(Q general-left)" = 0 ]

# A pane permission posts one message with the pane-route buttons, and answer.py, installed from
# remote-setup.sh, answers it. A Telegram press and the Mac's `--by vibejump` answer take the same pane lock.
awk '/^cat <<.VJ_ANSWER_PY.$/ { on = 1; next } /^VJ_ANSWER_PY$/ { on = 0 } on' "$ROOT/remote-setup.sh" \
  > "$H/.config/vibe-jump/answer.py"
ck "remote-setup.sh carries a compilable answer.py" \
  python3 -I -c 'import sys; compile(open(sys.argv[1]).read(), "answer.py", "exec")' "$H/.config/vibe-jump/answer.py"
STUB="$T/stub"; mkdir -p "$STUB"
SID6=81503308-0000-4000-8000-000000000006
SCRATCH6="$H/vjprobe-ask"; mkdir -p "$SCRATCH6"
tmux new-session -d -s vjprobe-ask -c "$SCRATCH6" "$ROOT/app/Tests/stub-claude.sh $STUB"
wait_for "tmux has-session -t =vjprobe-ask"
PANE6="$(pane_of vjprobe-ask)"; KEYS6="$STUB/${PANE6#%}.keys"
A_CREATES="$(Q count createForumTopic)"
hook "$PANE6" "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"$SID6\",\"transcript_path\":\"$T/t6.jsonl\",\"cwd\":\"$SCRATCH6\",\"source\":\"startup\"}"
ck "the ask session creates its topic" wait_for "[ \"\$(Q count createForumTopic)\" -gt $A_CREATES ]"
T6="$(Q created | awk '{print $NF}')"
ck "the ask topic posts its opening and status" wait_thread $T6 2

ask_cmd() { printf 'python3 -c "print(%s)"' "$1"; }
ask_len() {   # <command> <vibejump:CHOICE | telegram:CHOICE | terminal>: bytes of the ask's final text
  python3 -I -c 'import sys
sys.path.insert(0, sys.argv[1])
import asks, model
tool = model.ToolCall("Bash", None, {"command": sys.argv[2], "description": "Print a number"})
how = sys.argv[3]
outcome = asks.TERMINAL if how == "terminal" else asks.answered(model.AnswerSource(how.split(":")[0]), model.PaneAnswer(how.split(":")[1]))
print(len(asks.closing(asks.html(tool), outcome).encode()))' "$ROOT/app/Bridge" "$1" "$2"
}
DIALOG6="$STUB/${PANE6#%}.dialog"
permission() {   # <command> [agent id]: the PermissionRequest hook for a Bash command, a subagent's when given an id
  hook "$PANE6" "$(python3 -I -c 'import json, sys
body = {"hook_event_name": "PermissionRequest", "session_id": sys.argv[1], "transcript_path": "/t6",
        "cwd": sys.argv[2], "tool_name": "Bash", "permission_suggestions": [],
        "tool_input": {"command": sys.argv[3], "description": "Print a number"}}
if sys.argv[4:]:
    body.update(agent_id=sys.argv[4], agent_type="Explore")
print(json.dumps(body))' "$SID6" "$SCRATCH6" "$@")"
}
seen_count() { grep -c 'tg ask seen' "$D/bridge.log"; }
raise_ask() {   # <n> [dialog line]: draws a dialog for print(n), sends its PermissionRequest, waits for the post
                # and for a probe to see the dialog, and sets AMID and ABTN0..ABTN3
  local cmd before seen
  cmd="$(ask_cmd "$1")"; before="$(Q ask-post $T6)"; seen="$(seen_count)"
  printf '%s\n' "$cmd" ${2:+"$2"} > "$DIALOG6"
  permission "$cmd"
  wait_until "[ -n \"\$(Q ask-post $T6)\" -a \"\$(Q ask-post $T6)\" != \"$before\" ]" 200 || return 1
  wait_until "[ \"\$(seen_count)\" -gt $seen ]" 200 || return 1
  read -r AMID ABTN0 ABTN1 ABTN2 ABTN3 <<< "$(Q ask-post $T6)"
}
terminal_key() {   # answers the dialog on screen in the pane, as the owner at the terminal would
  tmux send-keys -t "$PANE6" 1
  wait_until "[ ! -e \"$DIALOG6\" ]" 50
}
after_quiet() { sleep 2; }   # answer.py refuses for 2 s after its last key to the pane
press() {   # <update id> <message id> <callback_data>
  printf '[{"update_id":%s,"callback_query":{"id":"cb%s","from":{"id":263847120,"username":"owner"},"message":{"message_id":%s,"chat":{"id":-1001234567890}},"data":"%s"}}]\n' \
    "$1" "$1" "$2" "$3" > "$T/updates.json"
}
mac_answer() {   # <choice> <command>: what `vibe-jump --answer` runs on the VM over ssh
  printf '%s' "$2" | HOME="$H" TMUX_TMPDIR="$TMUX_TMPDIR" python3 -I "$H/.config/vibe-jump/answer.py" "$PANE6" "$1" --by vibejump
}
legacy_answer() {   # <choice> <command>: an install that predates the rename sends --by mac
  printf '%s' "$2" | HOME="$H" TMUX_TMPDIR="$TMUX_TMPDIR" python3 -I "$H/.config/vibe-jump/answer.py" "$PANE6" "$1" --by mac
}

ck "a pane permission posts its message" raise_ask 4201
ck "the message carries four buttons, ask:<token>:<index>" eval '[[ "$ABTN0" == ask:*:0 && "$ABTN3" == ask:*:3 ]]'
ck "the ask is HTML and sounds" eval 'has "$(Q html $T6)" "$AMID" && has "$(Q sound $T6)" "$AMID"'
N_LINE="$(thread_sends $T6)"
hook "$PANE6" "{\"hook_event_name\":\"Notification\",\"session_id\":\"$SID6\",\"transcript_path\":\"/t6\",\"cwd\":\"$SCRATCH6\",\"notification_type\":\"permission_prompt\",\"message\":\"Claude needs your permission to use Bash\"}"
sleep 1
ck "the ask stands in for the Waiting for permission line" [ "$(thread_sends $T6)" = "$N_LINE" ]
press 5001 "$AMID" "$ABTN1"
ck "a Telegram press sends the dialog's Allow Once key" wait_for "[ \"\$(cat $KEYS6 2>/dev/null)\" = 1 ]"
ck "the message ends Answered in Telegram: Allow Once, with no buttons" \
  wait_for "[ \"\$(Q ask-final $AMID)\" = $(ask_len "$(ask_cmd 4201)" telegram:yes) ]"
ck "the press is answered" wait_for "has \"\$(Q answered)\" cb5001"
sleep 1
ck "the bridge's own press leaves no unmatched notice in the log" [ -z "$(grep -F 'tg ask notice unmatched' "$D/bridge.log")" ]
press 5002 "$AMID" "$ABTN1"
ck "a repeat press is answered" wait_for "has \"\$(Q answered)\" cb5002"
ck "and sends no second key" [ "$(cat "$KEYS6")" = 1 ]

: > "$KEYS6"
ck "a second permission posts its message" raise_ask 4202
after_quiet
MOUT="$(mac_answer no "$(ask_cmd 4202)")"
ck "a Mac answer prints the pinned line" [ "$MOUT" = '{"ok": true, "option": 4, "cleared": true}' ]
ck "the Mac answer edits the message to Answered in VibeJump: Deny" \
  wait_for "[ \"\$(Q ask-final $AMID)\" = $(ask_len "$(ask_cmd 4202)" vibejump:no) ]"

: > "$KEYS6"
ck "a third permission posts its message" raise_ask 4203
after_quiet
LOCK6="$H/.config/vibe-jump/locks/pane-${PANE6#%}.lock"
BUSY='{"ok": false, "dialog": true, "error": "Another answer just ran, so nothing was sent."}'
exec 8>>"$LOCK6"; flock 8
ck "a Mac answer while another answer holds the pane's lock refuses at once" [ "$(mac_answer yes "$(ask_cmd 4203)")" = "$BUSY" ]
press 5003 "$AMID" "$ABTN1"
ck "so does a Telegram press" wait_for "grep -q 'tg ask answer ask=3 answer=yes outcome=refused' $D/bridge.log"
exec 8>&-
ck "and the refused press is answered" wait_for "has \"\$(Q answered)\" cb5003"
ck "the refused press gets fresh buttons" wait_for "[ -n \"\$(Q ask-keys $AMID)\" ]"
ck "neither sent a key" [ ! -s "$KEYS6" ]
read -r ABTN0 ABTN1 ABTN2 ABTN3 <<< "$(Q ask-keys $AMID)"
press 5004 "$AMID" "$ABTN1"
ck "a press once the lock is free sends the key" wait_for "[ \"\$(cat $KEYS6 2>/dev/null)\" = 1 ]"
wait_until "[ ! -e \"$DIALOG6\" ]" 50
printf '%s\n' "$(ask_cmd 9999)" > "$DIALOG6"
ck "a Mac answer within 2 s of that key refuses, since it may be meant for the dialog the key answered" \
  [ "$(mac_answer yes "$(ask_cmd 9999)")" = "$BUSY" ]
ck "and the press's message names Telegram" \
  wait_for "[ \"\$(Q ask-final $AMID)\" = $(ask_len "$(ask_cmd 4203)" telegram:yes) ]"
ck "the key went only to the dialog the press was for" [ "$(cat "$KEYS6")" = 1 ]
terminal_key

: > "$KEYS6"
ck "a fourth permission posts its message" raise_ask 4204
terminal_key
hook "$PANE6" "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"$SID6\",\"transcript_path\":\"/t6\",\"cwd\":\"$SCRATCH6\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"x\"},\"tool_response\":{}}"
ck "a dialog answered in the terminal ends Answered in Terminal (Remote Machine)" \
  wait_for "[ \"\$(Q ask-final $AMID)\" = $(ask_len "$(ask_cmd 4204)" terminal) ]"

: > "$KEYS6"
ck "a fifth permission posts its message once a probe sees its dialog" raise_ask 4205 "first of two"
terminal_key
printf '%s\n%s\n' "$(ask_cmd 4205)" "second of two" > "$DIALOG6"
ck "a second dialog for the same command is drawn before its request reaches the bridge" \
  wait_for "tmux capture-pane -p -t \"$PANE6\" | grep -q 'second of two'"
after_quiet
press 5005 "$AMID" "$ABTN1"
ck "a press for the first dialog finds it gone" \
  wait_for "grep -q 'tg ask answer ask=5 answer=yes outcome=refused' $D/bridge.log"
ck "and sends no key to the second dialog" [ "$(cat "$KEYS6")" = 1 ]
ck "the first dialog's ask ends Answered in Terminal (Remote Machine)" \
  wait_for "[ \"\$(Q ask-final $AMID)\" = $(ask_len "$(ask_cmd 4205)" terminal) ]"
OTHER='{"ok": false, "dialog": true, "error": "Claude'"'"'s prompt is for another request, so nothing was sent."}'
ck "a Mac answer for a command that only starts the dialog's command sends nothing" \
  [ "$(mac_answer yes 'python3 -c')" = "$OTHER" ]
ck "nor does one whose command runs into the dialog's next line" \
  [ "$(mac_answer yes "$(ask_cmd 4205) second")" = "$OTHER" ]
ck "and the second dialog got no key" [ "$(cat "$KEYS6")" = 1 ]
terminal_key

: > "$KEYS6"
ck "a sixth permission posts its message" raise_ask 4206
POSTS6="$(Q ask-post $T6)"; N_LINE="$(thread_sends $T6)"
permission 'ls -la' a6
hook "$PANE6" "{\"hook_event_name\":\"Notification\",\"session_id\":\"$SID6\",\"transcript_path\":\"/t6\",\"cwd\":\"$SCRATCH6\",\"notification_type\":\"permission_prompt\",\"message\":\"Claude needs your permission to use Bash\"}"
ck "a subagent's permission posts its waiting line" wait_for "[ \"\$(thread_sends $T6)\" -gt $N_LINE ]"
ck "and no second ask" [ "$(Q ask-post $T6)" = "$POSTS6" ]
ck "and leaves the main ask open" [ -z "$(Q ask-final $AMID)" ]
press 5006 "$AMID" "$ABTN1"
ck "a press still answers the main ask" wait_for "[ \"\$(cat $KEYS6 2>/dev/null)\" = 1 ]"
ck "no request text reaches the bridge log" [ -z "$(grep -F -e 'print(420' -e 'of two' "$D/bridge.log")" ]

: > "$KEYS6"
ck "a seventh permission posts its message" raise_ask 4207
after_quiet
ck "a legacy --by mac answer prints the pinned line" [ "$(legacy_answer yes "$(ask_cmd 4207)")" = '{"ok": true, "option": 1, "cleared": true}' ]
ck "and its message names VibeJump" wait_for "[ \"\$(Q ask-final $AMID)\" = $(ask_len "$(ask_cmd 4207)" vibejump:yes) ]"
tmux kill-session -t '=vjprobe-ask'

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
HOME="$H2" TMUX_TMPDIR="$TMUX_TMPDIR" VJ_BRIDGE_TICK_S=1 VJ_BRIDGE_TG_BUDGET=64 "${BRIDGE_LAUNCH[@]}" run >/dev/null 2>&1 &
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
