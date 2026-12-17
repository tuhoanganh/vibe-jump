#!/bin/zsh
# Headless update-loop test against fake-botapi.py. No UI is launched; the fake token arrives on stdin.
setopt noequals
ROOT="${0:A:h:h:h}"
BUILT="${1:-$ROOT/app/build/VibeJump.app}"
BIN="$BUILT/Contents/MacOS/VibeJump"
STUB="$ROOT/app/Tests/fake-botapi.py"
[[ -x "$BIN" ]] || { print "FAIL no built app at $BUILT (run app/build.sh)"; exit 1; }
[[ -f "$STUB" ]] || { print "FAIL no fake-botapi.py at $STUB"; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/vj-telegram-test.XXXXXX")" || exit 1
typeset -i fails=0 passes=0
DOMAIN=local.vibejump.test.telegram
export VIBE_JUMP_TEST_SUITE="$DOMAIN"
SUPPORT="$T/support"
LOG="$T/app.log"
STUBLOG="$T/stub.log"
MODE="$T/mode"
TOKEN="424242:VJ-S13-E2E-FAKE"
SID="33f2544e-fb61-4cc9-811d-6f6f217ab16b"
# The stub does not rate-limit, and this script's hook samples exceed the real 20-per-minute cap.
export VIBE_JUMP_TG_BUDGET=64
SUPPORT2="$T/support2"
LOG2="$T/serve.log"
SERVE_LOG="$T/serve.out"
CTL="$T/ctl"
typeset -i STUB_PID=0
typeset -i SERVE_PID=0
typeset -i PORT=0
typeset -i CTL_OPEN=0

cleanup() {
  local p="$HOME/Library/Preferences/$DOMAIN.plist" i quiet=0
  (( SERVE_PID > 0 )) && kill $SERVE_PID 2>/dev/null
  (( CTL_OPEN > 0 )) && exec 8>&- 2>/dev/null
  (( STUB_PID > 0 )) && kill $STUB_PID 2>/dev/null
  defaults delete $DOMAIN >/dev/null 2>&1
  for (( i=0; i<100 && quiet < 5; i++ )); do
    if [[ -e $p ]]; then
      quiet=0
      [[ $(stat -f %z $p 2>/dev/null || print 0) -gt 42 ]] && { sleep 0.1; continue; }
      rm -f $p
    else
      quiet=$(( quiet + 1 ))
    fi
    sleep 0.05
  done
  [[ -n ${VJ_KEEP:-} ]] && { print "kept $T"; return; }
  rm -rf "$T"
}
trap cleanup EXIT

pass() { print "PASS $1"; passes+=1; }
fail() { print "FAIL $1${2:+ ($2)}"; fails+=1; }
same() { [[ "$2" == "$3" ]] && pass "$1" || fail "$1" "got '$2', want '$3'"; }
has() { local label=$1 file=$2 pat=$3; grep -q -- "$pat" "$file" 2>/dev/null && pass "$label" || fail "$label" "missing '$pat'"; }
hasnt() { local label=$1 file=$2 pat=$3; grep -q -- "$pat" "$file" 2>/dev/null && fail "$label" "found '$pat'" || pass "$label"; }
wait_for() {
  local pat=$1 file=$2
  local i
  for (( i=0; i<240; i++ )); do
    grep -q -- "$pat" "$file" 2>/dev/null && return 0
    sleep 0.05
  done
  return 1
}
wait_count() {
  local pat=$1 file=$2 want=$3
  local i n
  for (( i=0; i<240; i++ )); do
    n=$(grep -c -- "$pat" "$file" 2>/dev/null)
    (( ${n:-0} >= want )) && return 0
    sleep 0.05
  done
  return 1
}

defaults delete $DOMAIN >/dev/null 2>&1
mkdir -p "$SUPPORT"
defaults write $DOMAIN telegram.enabled -bool YES
defaults write $DOMAIN telegram.chatId -string "-1005617049053"
defaults write $DOMAIN telegram.allowedUserIds -string "263847120"
: > "$MODE"

cat > "$T/updates.json" <<'JSON'
[
 {"update_id":900001,"message":{"message_id":11,"is_topic_message":true,"message_thread_id":60,"chat":{"id":-1005617049053,"type":"supergroup"},"from":{"id":263847120},"text":"S13-PROMPT-SENTINEL","reply_to_message":{"message_id":60}}},
 {"update_id":900002,"message":{"message_id":12,"chat":{"id":-1005617049053,"type":"supergroup"},"from":{"id":263847120},"text":"/list"}},
 {"update_id":900003,"message":{"message_id":13,"is_topic_message":true,"message_thread_id":60,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":""}},
 {"update_id":900004,"message":{"message_id":14,"chat":{"id":-1002003004005,"type":"supergroup"},"from":{"id":263847120},"text":"S13-FOREIGN-CHAT-SENTINEL"}},
 {"update_id":900005,"message":{"message_id":15,"chat":{"id":-1005617049053},"from":{"id":42},"text":"S13-FOREIGN-SENDER-SENTINEL"}},
 {"update_id":900006,"callback_query":{"id":"cbq-1","from":{"id":263847120},"data":"ask:tok123:1","message":{"message_id":16,"chat":{"id":-1005617049053}}}}
]
JSON

cat > "$T/updates2.json" <<'JSON'
[
 {"update_id":900010,"message":{"message_id":21,"is_topic_message":true,"message_thread_id":60,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":"S13-RESTART-SENTINEL"}}
]
JSON

start_stub() {
  local updates_file=$1 poll_sleep=${2:-0}
  shift $(( $# < 2 ? $# : 2 ))
  (( STUB_PID > 0 )) && { kill $STUB_PID 2>/dev/null; wait $STUB_PID 2>/dev/null; }
  PORT=$(( 20000 + (RANDOM % 20000) ))
  : > "$STUBLOG"
  python3 -I "$STUB" --port $PORT --mode-file "$MODE" --updates-file "$updates_file" --poll-sleep $poll_sleep "$@" >"$STUBLOG" 2>&1 &
  STUB_PID=$!
  local i
  for (( i=0; i<100; i++ )); do nc -z 127.0.0.1 $PORT 2>/dev/null && return 0; sleep 0.05; done
  return 1
}

poll_once() {
  local outfile=$1
  print -r -- "$TOKEN" | VIBE_JUMP_SUPPORT_DIR="$SUPPORT" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" \
    VIBE_JUMP_LOG="$LOG" "$BIN" --telegram-poll-once >"$outfile" 2>&1
}

start_stub "$T/updates.json" || { print "FAIL stub did not start"; exit 1; }
poll_once "$T/run1.out"; RC1=$?
same "the first poll exits 0" "$RC1" "0"
same "three accepted and three dropped" "$(grep -o 'accepted=[0-9]* dropped=[0-9]*' "$T/run1.out")" "accepted=3 dropped=3"
has "getUpdates asks for offset 1" "$STUBLOG" '"method":"getUpdates"'
grep '"method":"getUpdates"' "$STUBLOG" | grep -q '"offset":1}' && pass "the request carries offset 1" || fail "the request carries offset 1"
same "two Not yet replies" "$(grep -c '"method":"sendMessage".*"text_len":7' "$STUBLOG")" "2"
grep '"method":"sendMessage"' "$STUBLOG" | grep -q '"thread":60}' && pass "one reply lands in thread 60" || fail "one reply lands in thread 60"
has "every press is answered" "$STUBLOG" '"method":"answerCallbackQuery"'
has "the service message is a drop" "$LOG" "tg drop reason=service"
has "the foreign chat is a drop" "$LOG" "tg drop reason=chat"
has "the foreign sender is a drop" "$LOG" "tg drop reason=sender"
has "the first offset is committed" "$SUPPORT/telegram-offset" "900006"
hasnt "the prompt text is not logged" "$LOG" "S13-PROMPT-SENTINEL"
hasnt "the foreign chat text is not logged" "$LOG" "S13-FOREIGN-CHAT-SENTINEL"
hasnt "the foreign sender text is not logged" "$LOG" "S13-FOREIGN-SENDER-SENTINEL"

start_stub "$T/updates2.json" || { print "FAIL stub did not start"; exit 1; }
poll_once "$T/run2.out"; RC2=$?
same "the second poll exits 0" "$RC2" "0"
grep '"method":"getUpdates"' "$STUBLOG" | grep -q '"offset":900007}' && pass "the restart asks from the stored offset" || fail "the restart asks from the stored offset"
has "the offset advances to the new id" "$SUPPORT/telegram-offset" "900010"
hasnt "the restart text is not logged" "$LOG" "S13-RESTART-SENTINEL"

SUPPORT_STALE="$T/support-stale"
LOG_STALE="$T/stale.log"
mkdir -p "$SUPPORT_STALE"
print -r -- "928235529" > "$SUPPORT_STALE/telegram-offset"
stale_poll() {
  print -r -- "$TOKEN" | VIBE_JUMP_SUPPORT_DIR="$SUPPORT_STALE" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" \
    VIBE_JUMP_LOG="$LOG_STALE" "$BIN" --telegram-poll-once >"$1" 2>&1
}
start_stub "$T/updates.json" || { print "FAIL stub did not start"; exit 1; }
stale_poll "$T/stale1.out"; RCS1=$?
same "a plain-number offset left by another bot still polls" "$RCS1" "0"
grep '"method":"getUpdates"' "$STUBLOG" | grep -q '"offset":1}' && pass "the stale watermark resets to the start" || fail "the stale watermark resets to the start"
same "the low ids below the stale watermark are processed" \
  "$(grep -o 'accepted=[0-9]* dropped=[0-9]*' "$T/stale1.out")" "accepted=3 dropped=3"
has "the bot switch is logged once" "$LOG_STALE" "tg offset bot changed"
has "the offset is rebound to this bot" "$SUPPORT_STALE/telegram-offset" "900006"
start_stub "$T/updates2.json" || { print "FAIL stub did not start"; exit 1; }
stale_poll "$T/stale2.out"; RCS2=$?
same "the rebound offset polls cleanly" "$RCS2" "0"
grep '"method":"getUpdates"' "$STUBLOG" | grep -q '"offset":900007}' && pass "the next poll asks past the rebound offset" || fail "the next poll asks past the rebound offset"
has "the rebound offset advances" "$SUPPORT_STALE/telegram-offset" "900010"

print -r -- conflict > "$MODE"
start_stub "$T/updates2.json" || { print "FAIL stub did not start"; exit 1; }
poll_once "$T/run3.out"; RC3=$?
same "a 409 exits 1" "$RC3" "1"
has "a 409 names the other copy" "$T/run3.out" "Another copy is polling this bot"
grep '"method":"getUpdates"' "$STUBLOG" | grep -q '"status":409' && pass "the 409 reaches the poller" || fail "the 409 reaches the poller"
same "a 409 sends nothing" "$(grep -c '"method":"sendMessage"' "$STUBLOG")" "0"

: > "$MODE"
SUPPORT_PIN="$T/support-pin"
LOG_PIN="$T/pin.log"
mkdir -p "$SUPPORT_PIN"
defaults write $DOMAIN telegram.allowedUserIds -string "@TuHoang0"
cat > "$T/pin-updates.json" <<'JSON'
[
 {"update_id":920001,"message":{"message_id":41,"chat":{"id":-1005617049053,"type":"supergroup"},"from":{"id":263847120,"username":"tuhoang0"},"text":"PIN-FIRST-SENTINEL"}},
 {"update_id":920002,"message":{"message_id":42,"chat":{"id":-1005617049053},"from":{"id":263847120,"username":"tuhoang0"},"text":"/list"}},
 {"update_id":920003,"message":{"message_id":43,"chat":{"id":-1005617049053},"from":{"id":777000777,"username":"TuHoang0"},"text":"PIN-IMPOSTOR-SENTINEL"}}
]
JSON
cat > "$T/pin-updates2.json" <<'JSON'
[
 {"update_id":920010,"message":{"message_id":51,"chat":{"id":-1005617049053},"from":{"id":263847120,"username":"renamed_owner"},"text":"PIN-RENAMED-SENTINEL"}},
 {"update_id":920011,"message":{"message_id":52,"chat":{"id":-1005617049053},"from":{"id":777000777,"username":"tuhoang0"},"text":"PIN-IMPOSTOR-SENTINEL"}}
]
JSON
pin_poll() {
  print -r -- "$TOKEN" | VIBE_JUMP_SUPPORT_DIR="$SUPPORT_PIN" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" \
    VIBE_JUMP_LOG="$LOG_PIN" "$BIN" --telegram-poll-once >"$1" 2>&1
}
send_lens() {
  python3 -I -c 'import json,sys
print(" ".join(str(e["text_len"]) for e in map(json.loads, open(sys.argv[1])) if e.get("method")=="sendMessage"))' "$STUBLOG"
}

start_stub "$T/pin-updates.json" || { print "FAIL stub did not start"; exit 1; }
pin_poll "$T/pin1.out"; RCP1=$?
same "a username-only allowlist polls" "$RCP1" "0"
same "the first message pins, the owner's next is accepted, the impostor is dropped" \
  "$(grep -o 'accepted=[0-9]* dropped=[0-9]*' "$T/pin1.out")" "accepted=2 dropped=1"
same "Pinned, send it again goes first, then Not yet" "$(send_lens)" "21 7"
has "the pin is logged with its id" "$LOG_PIN" "tg pin user=@tuhoang0 id=263847120"
has "the impostor is dropped as a pin mismatch" "$LOG_PIN" "tg drop reason=pin-mismatch"
has "the pin is saved in the support folder" "$SUPPORT_PIN/telegram-pins.json" '"tuhoang0":263847120'
same "the pin file is 0600" "$(stat -f '%Lp' "$SUPPORT_PIN/telegram-pins.json")" "600"

start_stub "$T/pin-updates2.json" || { print "FAIL stub did not start"; exit 1; }
pin_poll "$T/pin2.out"; RCP2=$?
same "after a restart the renamed owner is accepted and the impostor dropped" \
  "$RCP2 $(grep -o 'accepted=[0-9]* dropped=[0-9]*' "$T/pin2.out")" "0 accepted=1 dropped=1"
same "the renamed owner gets Not yet, not a second pin" "$(send_lens)" "7"
same "both impostor messages are logged as pin mismatches" "$(grep -c 'tg drop reason=pin-mismatch' "$LOG_PIN")" "2"
same "the pin is logged once" "$(grep -c 'tg pin ' "$LOG_PIN")" "1"
hasnt "no message text is logged" "$LOG_PIN" "SENTINEL"

SUPPORT_BAD="$T/support-bad"
LOG_BAD="$T/bad.log"
mkdir -p "$SUPPORT_BAD"
print -r -- '{not json' > "$SUPPORT_BAD/telegram-pins.json"
defaults write $DOMAIN telegram.allowedUserIds -string "42, @tuhoang0"
cat > "$T/bad-updates.json" <<'JSON'
[
 {"update_id":930001,"message":{"message_id":61,"chat":{"id":-1005617049053,"type":"supergroup"},"from":{"id":555,"username":"tuhoang0"},"text":"BAD-USERNAME-SENTINEL"}},
 {"update_id":930002,"message":{"message_id":62,"chat":{"id":-1005617049053},"from":{"id":42},"text":"/list"}}
]
JSON
bad_poll() {
  print -r -- "$TOKEN" | VIBE_JUMP_SUPPORT_DIR="$SUPPORT_BAD" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" \
    VIBE_JUMP_LOG="$LOG_BAD" "$BIN" --telegram-poll-once >"$1" 2>&1
}
start_stub "$T/bad-updates.json" || { print "FAIL stub did not start"; exit 1; }
bad_poll "$T/bad1.out"; RCB1=$?
same "a corrupt pin file still starts the poll" "$RCB1" "0"
same "the username sender is dropped and the numeric id admitted" \
  "$(grep -o 'accepted=[0-9]* dropped=[0-9]*' "$T/bad1.out")" "accepted=1 dropped=1"
has "the username sender is dropped as usernames-off" "$LOG_BAD" "tg drop reason=usernames-off"
has "the run logs usernames off" "$LOG_BAD" "tg pins unreadable usernames=off"
has "the corrupt pin file is set aside as .bad" "$SUPPORT_BAD/telegram-pins.bad.json" '{not json'
[[ ! -e "$SUPPORT_BAD/telegram-pins.json" ]] && pass "no new pin file is written while usernames are off" || fail "no new pin file is written while usernames are off"
hasnt "no pin is taken" "$LOG_BAD" "tg pin "
hasnt "no username text is logged" "$LOG_BAD" "SENTINEL"
defaults write $DOMAIN telegram.allowedUserIds -string "263847120"
print -r -- '[]' > "$T/empty.json"
mkdir -p "$SUPPORT2"
start_stub "$T/empty.json" || { print "FAIL stub did not start"; exit 1; }
mkfifo "$CTL"
VIBE_JUMP_SUPPORT_DIR="$SUPPORT2" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" VIBE_JUMP_LOG="$LOG2" \
  VIBE_JUMP_TG_STATUS_FLOOR=0 \
  "$BIN" --telegram-serve --no-poll < "$CTL" > "$SERVE_LOG" 2>&1 &
SERVE_PID=$!
exec 8> "$CTL"
CTL_OPEN=1
print -r -- "$TOKEN" >&8
for (( i=0; i<240; i++ )); do [[ -f "$SUPPORT2/hook.curlrc" ]] && break; sleep 0.05; done
[[ -f "$SUPPORT2/hook.curlrc" ]] && pass "the serve instance starts its hook server" || fail "the serve instance starts its hook server"

SAMPLE="$ROOT/app/Tests/hook-samples/local-011-SessionEnd.json"
START="/private/tmp/vj-s01-scratch"
HOOK_DIR="$SUPPORT2"
post_body() { curl -sS -K "$HOOK_DIR/hook.curlrc" --data-binary @- >/dev/null 2>&1; }
post_sample() {
  python3 -I -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["body"],sys.stdout)' "$1" | post_body
}
post_cwd() {
  python3 -I -c 'import json,sys; b=json.load(open(sys.argv[1]))["body"]; b["cwd"]=sys.argv[2]; json.dump(b,sys.stdout)' "$1" "$2" | post_body
}
post_as() {
  python3 -I -c 'import json,sys; b=json.load(open(sys.argv[1]))["body"]; b["session_id"]=sys.argv[2]; b["cwd"]=sys.argv[3]; json.dump(b,sys.stdout)' "$1" "$2" "$3" | post_body
}
post_statusline() { curl -sS -K "$HOOK_DIR/hook.curlrc" -H "X-VJ-Kind: statusline" --data-binary @- >/dev/null 2>&1; }
cat > "$T/q.py" <<'Q_PY'
import json, sys

rows = []
for line in open(sys.argv[1]):
    try:
        rows.append(json.loads(line))
    except ValueError:
        pass
op = sys.argv[2]
sends = lambda tid: [i for i, r in enumerate(rows) if r.get("method") == "sendMessage" and r.get("ok") and r.get("thread") == tid]
edits = lambda mid: [r for r in rows if r.get("method") == "editMessageText" and r.get("ok") and r.get("message_id") == mid]
if op == "sends":
    print(" ".join(str(rows[i].get("message_id")) for i in sends(int(sys.argv[3]))))
elif op == "order":
    found = sends(int(sys.argv[3]))
    if len(found) < 2:
        print("no")
    else:
        first, second = (rows[i] for i in found[:2])
        pins = [i for i, r in enumerate(rows) if r.get("method") == "pinChatMessage" and r.get("ok")]
        status_pins = [i for i in pins if rows[i].get("message_id") == second.get("message_id")]
        opening_pinned = any(rows[i].get("message_id") == first.get("message_id") for i in pins)
        silent = first.get("silent") and second.get("silent")
        print("yes" if status_pins and found[1] < status_pins[0] and silent and not opening_pinned else "no")
elif op == "edits":
    print(len(edits(int(sys.argv[3]))))
elif op == "len":
    mid = int(sys.argv[3])
    print(next((r.get("text_len") for r in rows if r.get("method") == "sendMessage" and r.get("message_id") == mid), ""))
elif op == "edit-len":
    found = edits(int(sys.argv[3]))
    print(found[0].get("text_len") if found else "")
elif op == "last-edit-len":
    found = edits(int(sys.argv[3]))
    print(found[-1].get("text_len") if found else "")
elif op == "count":
    print(sum(1 for r in rows if r.get("method") == sys.argv[3] and r.get("ok") == (sys.argv[4] == "ok")))
elif op == "last-thread":
    threads = [r.get("thread") for r in rows if r.get("method") == "createForumTopic" and r.get("ok")]
    print(threads[-1] if threads else "")
elif op == "sound":
    print(" ".join(str(rows[i].get("message_id")) for i in sends(int(sys.argv[3])) if not rows[i].get("silent")))
elif op == "silent":
    print(" ".join(str(rows[i].get("message_id")) for i in sends(int(sys.argv[3])) if rows[i].get("silent")))
elif op == "html":
    print(" ".join(str(rows[i].get("message_id")) for i in sends(int(sys.argv[3])) if rows[i].get("html")))
elif op == "thread-of":
    mid = int(sys.argv[3])
    print(next((r.get("thread") for r in rows if r.get("method") == "sendMessage" and r.get("ok")
                and r.get("message_id") == mid), ""))
elif op == "count-len":
    print(sum(1 for r in rows if r.get("method") == "sendMessage" and r.get("ok")
              and r.get("text_len") == int(sys.argv[3])))
elif op == "pos":
    found = sends(int(sys.argv[3]))
    print(next((i for i, idx in enumerate(found) if rows[idx].get("message_id") == int(sys.argv[4])), -1))
elif op == "general-left":
    landed = [r.get("message_id") for r in rows if r.get("method") == "sendMessage" and r.get("general")]
    deleted = {r.get("message_id") for r in rows if r.get("method") == "deleteMessage" and r.get("ok")}
    print(len([m for m in landed if m not in deleted]))
elif op == "last-general":
    landed = [r.get("message_id") for r in rows if r.get("method") == "sendMessage" and r.get("general")]
    print(landed[-1] if landed else "")
elif op == "timeline":
    tid = int(sys.argv[3])
    print(" ".join(("send:%s" % r.get("text_len")) if r.get("method") == "sendMessage" else "close"
                   for r in rows if r.get("ok") and r.get("thread") == tid
                   and r.get("method") in ("sendMessage", "closeForumTopic")))
elif op == "ask":
    posts = [r for r in rows if r.get("method") == "sendMessage" and r.get("ok") and r.get("buttons")]
    print("%s %s" % (posts[-1].get("message_id"), posts[-1]["buttons"][int(sys.argv[3])]) if posts else "")
elif op == "ask-count":
    posts = [r for r in rows if r.get("method") == "sendMessage" and r.get("ok") and r.get("message_id") == int(sys.argv[3])]
    print(len(posts[-1].get("buttons") or []) if posts else "")
elif op == "ask-close":
    found = [r for r in rows if r.get("method") == "editMessageText" and r.get("ok")
             and r.get("message_id") == int(sys.argv[3]) and "buttons" in r]
    print("%s %s" % (found[-1].get("text_len"), len(found[-1]["buttons"])) if found else "")
elif op == "callback-len":
    found = [r for r in rows if r.get("method") == "answerCallbackQuery" and r.get("ok")]
    print(found[-1].get("text_len") if found else "")
elif op == "ask-post-t":
    found = [r for r in rows if r.get("method") == "sendMessage" and r.get("ok")
             and r.get("message_id") == int(sys.argv[3]) and r.get("buttons")]
    print(found[0].get("t") if found else "")
elif op == "press-t":
    found = [r for r in rows if r.get("method") == "getUpdates" and r.get("got")]
    print(found[0].get("t") if found else "")
elif op == "ask-buttons":
    found = [r for r in rows if r.get("method") == "sendMessage" and r.get("ok")
             and r.get("message_id") == int(sys.argv[3]) and r.get("buttons")]
    print(" ".join(found[-1]["buttons"]) if found else "")
elif op == "checked":
    found = [r for r in rows if r.get("method") == "editMessageReplyMarkup" and r.get("ok")
             and r.get("message_id") == int(sys.argv[3])]
    print(",".join(str(i) for i in found[-1].get("checked", [])) if found else "none")
elif op == "answer-t":
    found = [r for r in rows if r.get("method") == "answerCallbackQuery" and r.get("ok") and r.get("callback") == sys.argv[3]]
    print(found[0].get("t") if found else "")
elif op == "ask-close-t":
    found = [r for r in rows if r.get("method") == "editMessageText" and r.get("ok")
             and r.get("message_id") == int(sys.argv[3]) and "buttons" in r]
    print(found[0].get("t") if found else "")
elif op in ("after", "first-after"):
    # The Bot API calls after time T, named for the ask message ASK; `after` marks with `*` a call
    # that opened a connection and gives each one's seconds after T.
    start, ask = float(sys.argv[3]), int(sys.argv[4])
    def name(r):
        m = r.get("method")
        if m == "editMessageText":
            return "close" if r.get("message_id") == ask and "buttons" in r else "edit"
        return {"answerCallbackQuery": "answer", "editForumTopic": "rename", "sendMessage": "send"}.get(m, m)
    calls = [r for r in rows if r.get("method") != "getUpdates" and r.get("t", 0) > start]
    if op == "after":
        print(" ".join("%s%s@%.2f" % (name(r), "*" if r.get("fresh") else "", r["t"] - start) for r in calls))
    else:
        print(" ".join(name(r) for r in calls[:int(sys.argv[5])]))
elif op == "fresh":
    print(sum(1 for r in rows if r.get("method") != "getUpdates" and r.get("fresh")
              and r.get("t", 0) > float(sys.argv[3])))
elif op == "poll-across":
    t = float(sys.argv[3])
    print("yes" if any(r.get("method") == "getUpdates" and r.get("t0", t) < t < r.get("t", 0) for r in rows) else "no")
elif op == "poll-shared":
    polls = {r.get("conn") for r in rows if r.get("method") == "getUpdates"}
    print(sum(1 for r in rows if r.get("method") != "getUpdates" and r.get("conn") in polls))
elif op == "last-edit-name":
    names = [r.get("name", "") for r in rows if r.get("method") == "editForumTopic" and r.get("ok")]
    print(names[-1] if names else "")
Q_PY
Q() { python3 -I "$T/q.py" "$STUBLOG" "$@"; }
until_q() {
  local want=$1 i; shift
  for (( i=0; i<240; i++ )); do [[ "$(Q "$@")" == "$want" ]] && return 0; sleep 0.05; done
  return 1
}
until_more() {
  local base=$1 i; shift
  for (( i=0; i<240; i++ )); do (( $(Q "$@") > base )) && return 0; sleep 0.05; done
  return 1
}
wait_sends() {
  local thread=$1 want=$2 i
  for (( i=0; i<240; i++ )); do
    (( $(Q sends "$thread" | wc -w | tr -d ' ') >= want )) && return 0
    sleep 0.05
  done
  return 1
}
session_start() {
  python3 -I -c 'import json,sys
b=json.load(open(sys.argv[1]))["body"]
b["hook_event_name"]="SessionStart"; b["source"]=sys.argv[2]
b["session_id"]=sys.argv[3] if len(sys.argv)>3 else b["session_id"]
for k in ("reason","prompt_id"): b.pop(k,None)
json.dump(b,sys.stdout)' "$SAMPLE" "$@" | post_body
}

session_start startup
wait_for '"method":"createForumTopic"' "$STUBLOG" && pass "a SessionStart creates a topic" || fail "a SessionStart creates a topic"
THREAD="$(python3 -I -c 'import json,sys
for line in open(sys.argv[1]):
    entry=json.loads(line)
    if entry.get("method")=="createForumTopic":
        print(entry.get("thread","")); break' "$STUBLOG")"
[[ -n "$THREAD" ]] && pass "the created topic has a thread id" || fail "the created topic has a thread id"
has "the topic is named host, folder, and session" "$STUBLOG" "\"name\":\"Local · …/vj-s01-scratch · 33f2544e\""
has "the topic uses the Local Machine bot's icon color" "$STUBLOG" '"icon_color":7322096'

wait_for '"method":"pinChatMessage"' "$STUBLOG" && pass "a SessionStart pins the status message" || fail "a SessionStart pins the status message"
OPENING_MSG="$(Q sends $THREAD | awk '{print $1}')"
STATUS_MSG="$(Q sends $THREAD | awk '{print $2}')"
[[ -n "$OPENING_MSG" && -n "$STATUS_MSG" ]] && pass "the opening and the status message have message ids" || fail "the opening and the status message have message ids"
same "the silent opening comes first, then the silent status, then the pin of the status" "$(Q order $THREAD)" "yes"
BARE="Claude Code
$START"
same "the opening before any statusLine is the header and the start path" "$(Q len $OPENING_MSG)" "${#BARE}"
grep '"method":"pinChatMessage"' "$STUBLOG" | grep -q "\"message_id\":$STATUS_MSG" && pass "the pin targets the status message" || fail "the pin targets the status message"
grep '"method":"pinChatMessage"' "$STUBLOG" | grep -q '"silent":true' && pass "the pin is silent" || fail "the pin is silent"
wait_for "tg opening post 33f2544e thread=$THREAD" "$LOG2" && pass "the opening is logged" || fail "the opening is logged"

post_sample "$ROOT/app/Tests/hook-samples/local-001-UserPromptSubmit.json"
wait_for '"method":"editMessageText"' "$STUBLOG" && pass "a prompt edits the status message" || fail "a prompt edits the status message"
grep '"method":"editMessageText"' "$STUBLOG" | grep -q "\"message_id\":$STATUS_MSG" && pass "the prompt edit targets the status message" || fail "the prompt edit targets the status message"

post_sample "$ROOT/app/Tests/hook-samples/local-005-Stop.json"
wait_count '"method":"editMessageText"' "$STUBLOG" 2 && pass "a Stop edits the status message again" || fail "a Stop edits the status message again"

print -r -- editnotfound > "$MODE"
STATUS_POSTS_BEFORE="$(grep -c "tg status post 33f2544e thread=$THREAD" "$LOG2")"
post_sample "$ROOT/app/Tests/hook-samples/local-006-UserPromptSubmit.json"
for (( i=0; i<240; i++ )); do
  (( $(grep -c "tg status post 33f2544e thread=$THREAD" "$LOG2") > STATUS_POSTS_BEFORE )) && break; sleep 0.05
done
NEW_STATUS="$(grep "tg status post 33f2544e thread=$THREAD message=" "$LOG2" | tail -1 | sed 's/.*message=//')"
(( $(grep -c "tg status post 33f2544e thread=$THREAD" "$LOG2") > STATUS_POSTS_BEFORE )) && pass "a missing status message is re-posted" || fail "a missing status message is re-posted"
[[ -n "$NEW_STATUS" && "$NEW_STATUS" != "$STATUS_MSG" ]] && pass "the re-post gets a new message id" || fail "the re-post gets a new message id"
for (( i=0; i<240; i++ )); do grep '"method":"pinChatMessage"' "$STUBLOG" | grep -q "\"message_id\":$NEW_STATUS" && break; sleep 0.05; done
grep '"method":"pinChatMessage"' "$STUBLOG" | grep -q "\"message_id\":$NEW_STATUS" && pass "the re-post is pinned" || fail "the re-post is pinned"
wait_for "tg topic probe 33f2544e thread=$THREAD alive" "$LOG2" && pass "the failed edit probes the live topic" || fail "the failed edit probes the live topic"
PROBE_LINE="$(grep -n '"method":"editForumTopic"' "$STUBLOG" | head -1 | cut -d: -f1)"
grep '"method":"editForumTopic"' "$STUBLOG" | head -1 | grep -q '"status":400' && pass "the probe is refused as not modified" || fail "the probe is refused as not modified"
grep '"method":"editForumTopic"' "$STUBLOG" | head -1 | grep -q "\"name\":\"Local · …/vj-s01-scratch · 33f2544e\"" && pass "the probe carries the topic's stored title" || fail "the probe carries the topic's stored title"
REPOST_LINE="$(grep -n "\"method\":\"sendMessage\".*\"message_id\":$NEW_STATUS" "$STUBLOG" | head -1 | cut -d: -f1)"
(( ${PROBE_LINE:-0} > 0 && ${PROBE_LINE:-0} < ${REPOST_LINE:-0} )) && pass "the probe goes out before the re-post" || fail "the probe goes out before the re-post"

: > "$MODE"
post_sample "$ROOT/app/Tests/hook-samples/local-010-Stop.json"
for (( i=0; i<240; i++ )); do grep '"method":"editMessageText"' "$STUBLOG" | grep -q "\"message_id\":$NEW_STATUS" && break; sleep 0.05; done
grep '"method":"editMessageText"' "$STUBLOG" | grep -q "\"message_id\":$NEW_STATUS" && pass "the Stop edits the re-posted status" || fail "the Stop edits the re-posted status"

E0="$(Q edits $NEW_STATUS)"
print -r -- "{\"session_id\":\"$SID\",\"version\":\"2.1.339\",\"model\":{\"display_name\":\"claude-combo-opus-5-5\"},\"effort\":{\"level\":\"xhigh\"},\"cwd\":\"$START\",\"workspace\":{\"current_dir\":\"$START\",\"project_dir\":\"$START\"}}" | post_statusline
until_q 1 edits $OPENING_MSG && pass "the first statusLine fills the opening with one edit" || fail "the first statusLine fills the opening with one edit"
FULL="Claude Code v2.1.339
claude-combo-opus-5-5 with xhigh effort
$START"
same "the filled opening carries the version, model with effort, and the start path" "$(Q edit-len $OPENING_MSG)" "${#FULL}"
until_more $E0 edits $NEW_STATUS || fail "the statusLine edits the status"
E1="$(Q edits $NEW_STATUS)"
TOPIC_EDITS_BEFORE_CD="$(grep -c '"method":"editForumTopic"' "$STUBLOG")"
post_cwd "$ROOT/app/Tests/hook-samples/local-006-UserPromptSubmit.json" "$START/app/Sources/VibeJump"
until_more $E1 edits $NEW_STATUS && pass "a prompt after a cd edits the status" || fail "a prompt after a cd edits the status"
same "a cd keeps the start folder in the title" "$(grep -c '"method":"editForumTopic"' "$STUBLOG")" "$TOPIC_EDITS_BEFORE_CD"
same "the opening is filled once" "$(Q edits $OPENING_MSG)" "1"

print -r -- "rename $SID Test Rename" >&8
wait_for "\"method\":\"editForumTopic\".*\"name\":\"Local · …/vj-s01-scratch · Test Rename\"" "$STUBLOG" && pass "a panel rename edits the topic" || fail "a panel rename edits the topic"
has "the rename carries the panel name" "$STUBLOG" "\"name\":\"Local · …/vj-s01-scratch · Test Rename\""
grep '"method":"editForumTopic"' "$STUBLOG" | grep -q "\"thread\":$THREAD" && pass "the rename targets the created thread" || fail "the rename targets the created thread"

SENDS_BEFORE="$(grep -c '"method":"sendMessage"' "$STUBLOG")"
print -r -- "archive $SID" >&8
wait_for '"method":"closeForumTopic"' "$STUBLOG" && pass "an archive closes the topic" || fail "an archive closes the topic"
same "an archive close sends no message" "$(grep -c '"method":"sendMessage"' "$STUBLOG")" "$SENDS_BEFORE"

print -r -- "unarchive $SID" >&8
wait_for '"method":"reopenForumTopic"' "$STUBLOG" && pass "an unarchive reopens the topic" || fail "an unarchive reopens the topic"

post_sample "$SAMPLE"
wait_count '"method":"closeForumTopic"' "$STUBLOG" 2 && pass "SessionEnd closes the topic" || fail "SessionEnd closes the topic"
has "SessionEnd posts Session ended silently" "$STUBLOG" '"text_len":13'
grep '"method":"sendMessage"' "$STUBLOG" | grep -q "\"thread\":$THREAD" && pass "the end notice lands in the topic" || fail "the end notice lands in the topic"

session_start resume
wait_count '"method":"reopenForumTopic"' "$STUBLOG" 2 && pass "a resume reopens the topic" || fail "a resume reopens the topic"

wait_for "tg topic create 33f2544e thread=$THREAD" "$LOG2" && pass "the create is logged" || fail "the create is logged"
wait_for "tg topic rename 33f2544e thread=$THREAD" "$LOG2" && pass "the rename is logged" || fail "the rename is logged"
same "two closes are logged" "$(grep -c "tg topic close 33f2544e thread=$THREAD" "$LOG2")" "2"
same "two reopens are logged" "$(grep -c "tg topic reopen 33f2544e thread=$THREAD" "$LOG2")" "2"
has "the topic map records the thread" "$SUPPORT2/telegram-topics.json" "\"threadId\":$THREAD"
has "the topic map keeps the session id" "$SUPPORT2/telegram-topics.json" "$SID"
stored() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["topics"][0].get(sys.argv[2]))' "$SUPPORT2/telegram-topics.json" "$1"; }
same "the topic map keeps the renamed title" "$(stored title)" "Local · …/vj-s01-scratch · Test Rename"
same "the topic map keeps the start folder" "$(stored path)" "$START"
same "the topic map is 0600" "$(stat -f '%Lp' "$SUPPORT2/telegram-topics.json")" "600"

exec 8>&-
CTL_OPEN=0
kill $SERVE_PID 2>/dev/null
wait $SERVE_PID 2>/dev/null
SERVE_PID=0

CREATES="$(Q count createForumTopic ok)"
OPENING_POSTS="$(Q count-len ${#FULL})"
LAUNCH_EDITS="$(Q edits $NEW_STATUS)"
CTL2="$T/ctl2"
SERVE2_LOG="$T/serve2.out"
rm -f "$SUPPORT2/hook.curlrc"
mkfifo "$CTL2"
VIBE_JUMP_SUPPORT_DIR="$SUPPORT2" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" VIBE_JUMP_LOG="$LOG2" \
  VIBE_JUMP_TG_STATUS_FLOOR=0 \
  "$BIN" --telegram-serve --no-poll < "$CTL2" > "$SERVE2_LOG" 2>&1 &
SERVE_PID=$!
exec 8> "$CTL2"
CTL_OPEN=1
print -r -- "$TOKEN" >&8
for (( i=0; i<240; i++ )); do [[ -f "$SUPPORT2/hook.curlrc" ]] && break; sleep 0.05; done
post_sample "$ROOT/app/Tests/hook-samples/local-010-Stop.json"
until_more $LAUNCH_EDITS edits $NEW_STATUS && pass "a relaunch edits the stored status" || fail "a relaunch edits the stored status"
same "a relaunch posts no second opening" "$(Q count-len ${#FULL})" "$OPENING_POSTS"
same "a relaunch creates no topic" "$(Q count createForumTopic ok)" "$CREATES"

DELETED_THREAD="$(stored threadId)"
DELETED_SENDS="$(grep -c "\"method\":\"sendMessage\".*\"thread\":$DELETED_THREAD" "$STUBLOG")"
DELETED_GENERAL="$(grep -c '"general":true' "$STUBLOG")"
DELETED_REPOSTS="$(grep -c "tg status repost 33f2544e" "$LOG2")"
DELETED_CREATES="$(Q count createForumTopic ok)"
ECHO6_LEN=$(python3 -I -c 'import json,sys; sys.path.insert(0,sys.argv[2]); import conversation; b=json.load(open(sys.argv[1]))["body"]; print(len(conversation.echo_parts(b["prompt"])[0].encode()))' "$ROOT/app/Tests/hook-samples/local-006-UserPromptSubmit.json" "$ROOT/app/Bridge")
print -r -- "deleted:$DELETED_THREAD" > "$MODE"
post_sample "$ROOT/app/Tests/hook-samples/local-006-UserPromptSubmit.json"
wait_for "tg topic misrouted 33f2544e thread=$DELETED_THREAD" "$LOG2" && pass "the echo send discovers the deleted topic" || fail "the echo send discovers the deleted topic"
wait_for "tg topic gone 33f2544e thread=$DELETED_THREAD" "$LOG2" && pass "the deleted topic is dropped" || fail "the deleted topic is dropped"
same "the echo is the only send into the deleted thread" "$(grep -c "\"method\":\"sendMessage\".*\"thread\":$DELETED_THREAD" "$STUBLOG")" "$((DELETED_SENDS + 1))"
DELETED_STRAY="$(Q last-general)"
wait_for "tg stray deleted 33f2544e message=$DELETED_STRAY" "$LOG2" && pass "the echo that landed in General is deleted" || fail "the echo that landed in General is deleted"
grep '"method":"deleteMessage"' "$STUBLOG" | grep -q "\"message_id\":$DELETED_STRAY" && pass "the delete targets the stray echo" || fail "the delete targets the stray echo"
same "nothing is left in General" "$(Q general-left)" "0"
same "no status re-post follows the echo send" "$(grep -c "tg status repost 33f2544e" "$LOG2")" "$DELETED_REPOSTS"
until_more $DELETED_CREATES count createForumTopic ok && pass "the echo send recreates the topic" || fail "the echo send recreates the topic"
DELETED_NEW="$(Q last-thread)"
wait_for "tg status post 33f2544e thread=$DELETED_NEW" "$LOG2" && pass "the recreated topic gets a fresh status" || fail "the recreated topic gets a fresh status"
has "the echo is requeued" "$LOG2" "tg message requeued 33f2544e"
wait_sends $DELETED_NEW 3 && pass "the echo is re-sent into the recreated topic" || fail "the echo is re-sent into the recreated topic"
until_q yes order $DELETED_NEW && pass "the recreated topic gets the opening first, then the pinned status" || fail "the recreated topic gets the opening first, then the pinned status"
DELETED_ECHO="$(Q sends $DELETED_NEW | awk '{print $3}')"
same "the third message in the recreated topic is the echo" "$(Q len $DELETED_ECHO)" "$ECHO6_LEN"
same "the re-sent echo stays silent" "$(Q silent $DELETED_NEW | awk '{print $3}')" "$DELETED_ECHO"
post_sample "$ROOT/app/Tests/hook-samples/local-010-Stop.json"
wait_sends $DELETED_NEW 4 && pass "the next reply follows the echo in the recreated topic" || fail "the next reply follows the echo in the recreated topic"
same "the reply comes after the re-sent echo" "$(Q pos $DELETED_NEW "$(Q sends $DELETED_NEW | awk '{print $4}')")" "3"
same "General stays empty after the reply" "$(Q general-left)" "0"
same "the recreated topic holds the opening, the status, the echo once, and the reply" "$(Q sends $DELETED_NEW | wc -w | tr -d ' ')" "4"
: > "$MODE"

GONE_CREATES="$(Q count createForumTopic fail)"
print -r -- threadgone > "$MODE"
post_sample "$ROOT/app/Tests/hook-samples/local-010-Stop.json"
wait_for "tg topic gone 33f2544e" "$LOG2" && pass "a deleted topic is forgotten" || fail "a deleted topic is forgotten"
until_more $GONE_CREATES count createForumTopic fail || fail "the recreate waits for the next event"
: > "$MODE"
post_sample "$ROOT/app/Tests/hook-samples/local-006-UserPromptSubmit.json"
until_more $CREATES count createForumTopic ok && pass "the next event recreates the topic" || fail "the next event recreates the topic"
NEW_THREAD="$(Q last-thread)"
for (( i=0; i<240; i++ )); do [[ "$(Q order $NEW_THREAD)" == yes ]] && break; sleep 0.05; done
same "the recreated topic gets the opening first, then the pinned status" "$(Q order $NEW_THREAD)" "yes"

GENERAL_CREATES="$(Q count createForumTopic ok)"
print -r -- general > "$MODE"
post_sample "$ROOT/app/Tests/hook-samples/local-010-Stop.json"
wait_for "tg topic misrouted 33f2544e thread=$NEW_THREAD" "$LOG2" && pass "a send that lands in General is logged as a misroute" || fail "a send that lands in General is logged as a misroute"
same "the misroute is logged once" "$(grep -c "tg topic misrouted 33f2544e thread=$NEW_THREAD" "$LOG2")" "1"
STRAY="$(python3 -I -c 'import json,sys
for line in open(sys.argv[1]):
    entry=json.loads(line)
    if entry.get("method")=="sendMessage" and entry.get("general"):
        print(entry.get("message_id")); break' "$STUBLOG")"
[[ -n "$STRAY" ]] && pass "the stray General message has an id" || fail "the stray General message has an id"
grep '"method":"pinChatMessage"' "$STUBLOG" | grep -q "\"message_id\":$STRAY" && fail "the stray message is not pinned" "pinned $STRAY" || pass "the stray message is not pinned"
until_more $GENERAL_CREATES count createForumTopic ok && pass "the misrouted topic is recreated" || fail "the misrouted topic is recreated"
wait_for "tg stray deleted 33f2544e message=$STRAY" "$LOG2" && pass "the misrouted message is deleted from General" || fail "the misrouted message is deleted from General"
same "nothing is left in General after the misroute" "$(Q general-left)" "0"
: > "$MODE"

exec 8>&-
CTL_OPEN=0
kill $SERVE_PID 2>/dev/null
wait $SERVE_PID 2>/dev/null
SERVE_PID=0

SUPPORT_CONV="$T/support-conv"
LOG_CONV="$T/conv.log"
SERVE_CONV="$T/conv.out"
CTL_CONV="$T/ctl-conv"
mkdir -p "$SUPPORT_CONV"
print -r -- '[]' > "$T/conv-updates.json"
start_stub "$T/conv-updates.json" || { print "FAIL stub did not start"; exit 1; }
mkfifo "$CTL_CONV"
VIBE_JUMP_SUPPORT_DIR="$SUPPORT_CONV" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" VIBE_JUMP_LOG="$LOG_CONV" \
  VIBE_JUMP_TG_STATUS_FLOOR=0 \
  "$BIN" --telegram-serve --no-poll < "$CTL_CONV" > "$SERVE_CONV" 2>&1 &
SERVE_PID=$!
exec 8> "$CTL_CONV"
CTL_OPEN=1
print -r -- "$TOKEN" >&8
for (( i=0; i<240; i++ )); do [[ -f "$SUPPORT_CONV/hook.curlrc" ]] && break; sleep 0.05; done
[[ -f "$SUPPORT_CONV/hook.curlrc" ]] && pass "the conversation instance starts its hook server" || fail "the conversation instance starts its hook server"
HOOK_DIR="$SUPPORT_CONV"

session_start startup
wait_for '"method":"pinChatMessage"' "$STUBLOG" && pass "the conversation session gets a pinned status" || fail "the conversation session gets a pinned status"
CONV_THREAD="$(Q last-thread)"
ECHO_LEN=$(python3 -I -c 'import json,sys; sys.path.insert(0,sys.argv[2]); import conversation; b=json.load(open(sys.argv[1]))["body"]; print(len(conversation.echo_parts(b["prompt"])[0].encode()))' "$ROOT/app/Tests/hook-samples/local-001-UserPromptSubmit.json" "$ROOT/app/Bridge")
IDLE_LEN=$(python3 -I -c 'import sys; print(len(sys.argv[1].encode()))' "⏳ Waiting for your input")
CSTART_LEN=$(python3 -I -c 'import sys; print(len(sys.argv[1].encode()))' "🗜 Compacting the conversation")
CEND_LEN=$(python3 -I -c 'import sys; print(len(sys.argv[1].encode()))' "✅ Compaction finished")
FAIL_LEN=$(python3 -I -c 'import sys; print(len(sys.argv[1].encode()))' "⚠️ Error: rate_limit")

post_sample "$ROOT/app/Tests/hook-samples/local-001-UserPromptSubmit.json"
wait_sends $CONV_THREAD 3 && pass "a prompt posts an echo into the topic" || fail "a prompt posts an echo into the topic"
CONV_ECHO="$(Q sends $CONV_THREAD | awk '{print $3}')"
same "the echo lands in the session thread" "$(Q thread-of $CONV_ECHO)" "$CONV_THREAD"
same "the echo quotes the prompt behind a header" "$(Q len $CONV_ECHO)" "$ECHO_LEN"
same "the echo is silent" "$(Q silent $CONV_THREAD | awk '{print $3}')" "$CONV_ECHO"

post_sample "$ROOT/app/Tests/hook-samples/local-005-Stop.json"
wait_sends $CONV_THREAD 4 && pass "a finished turn posts its reply" || fail "a finished turn posts its reply"
CONV_REPLY="$(Q sends $CONV_THREAD | awk '{print $4}')"
same "the reply lands in the session thread" "$(Q thread-of $CONV_REPLY)" "$CONV_THREAD"
same "the reply carries the Stop message" "$(Q len $CONV_REPLY)" "6"
same "the reply is the first sounding message" "$(Q sound $CONV_THREAD | awk '{print $1}')" "$CONV_REPLY"
ECHO_POS="$(Q pos $CONV_THREAD $CONV_ECHO)"
REPLY_POS="$(Q pos $CONV_THREAD $CONV_REPLY)"
(( ECHO_POS >= 0 && ECHO_POS < REPLY_POS )) && pass "the echo is sent before the reply" || fail "the echo is sent before the reply"

# A reply already told the owner the session waits, so its idle notification adds nothing.
post_as "$ROOT/app/Tests/hook-samples/local-run2-005-Notification.json" "$SID" "$START"
sleep 1
same "an idle notification after a reply posts nothing" "$(Q sends $CONV_THREAD | wc -w | tr -d ' ')" "4"

post_as "$ROOT/app/Tests/hook-samples/doc-s21-001-PreCompact.json" "$SID" "$START"
wait_sends $CONV_THREAD 5 && pass "compaction start posts one line" || fail "compaction start posts one line"
CONV_CSTART="$(Q sends $CONV_THREAD | awk '{print $5}')"
same "the compaction start line is the expected copy" "$(Q len $CONV_CSTART)" "$CSTART_LEN"
same "the compaction start line is silent" "$(Q silent $CONV_THREAD | awk '{print $4}')" "$CONV_CSTART"

post_as "$ROOT/app/Tests/hook-samples/doc-s21-002-PostCompact.json" "$SID" "$START"
wait_sends $CONV_THREAD 6 && pass "compaction end posts one line" || fail "compaction end posts one line"
CONV_CEND="$(Q sends $CONV_THREAD | awk '{print $6}')"
same "the compaction end line is the expected copy" "$(Q len $CONV_CEND)" "$CEND_LEN"
same "the compaction end line is silent" "$(Q silent $CONV_THREAD | awk '{print $5}')" "$CONV_CEND"

post_as "$ROOT/app/Tests/hook-samples/doc-s21-003-StopFailure.json" "$SID" "$START"
wait_sends $CONV_THREAD 7 && pass "a StopFailure posts one line" || fail "a StopFailure posts one line"
CONV_FAIL="$(Q sends $CONV_THREAD | awk '{print $7}')"
same "the failure line names the error kind" "$(Q len $CONV_FAIL)" "$FAIL_LEN"
same "the failure line sounds" "$(Q sound $CONV_THREAD | awk '{print $2}')" "$CONV_FAIL"

# A new turn that ends without a reply, such as an interrupt, gets the waiting line once.
post_as "$ROOT/app/Tests/hook-samples/local-006-UserPromptSubmit.json" "$SID" "$START"
wait_sends $CONV_THREAD 8 && pass "a new turn posts its echo" || fail "a new turn posts its echo"
post_as "$ROOT/app/Tests/hook-samples/local-run2-005-Notification.json" "$SID" "$START"
wait_sends $CONV_THREAD 9 && pass "an idle notification in a turn with no reply posts one line" || fail "an idle notification in a turn with no reply posts one line"
CONV_IDLE="$(Q sends $CONV_THREAD | awk '{print $9}')"
same "the idle line says it waits for the owner" "$(Q len $CONV_IDLE)" "$IDLE_LEN"
same "the idle line sounds" "$(Q sound $CONV_THREAD | awk '{print $3}')" "$CONV_IDLE"
post_as "$ROOT/app/Tests/hook-samples/local-run2-005-Notification.json" "$SID" "$START"
sleep 1
same "the idle line posts at most once per turn" "$(Q sends $CONV_THREAD | wc -w | tr -d ' ')" "9"

# `claude -p` ends right after its reply: Stop and SessionEnd arrive within a second of the first hook.
# The topic still gets its opening, status, echo, and reply, and only then the close.
QUICK_SID="66f2544e-fb61-4cc9-811d-6f6f217ab16b"
QUICK_CREATES="$(Q count createForumTopic ok)"
session_start startup "$QUICK_SID"
post_as "$ROOT/app/Tests/hook-samples/local-001-UserPromptSubmit.json" "$QUICK_SID" "$START"
post_as "$ROOT/app/Tests/hook-samples/local-005-Stop.json" "$QUICK_SID" "$START"
post_as "$SAMPLE" "$QUICK_SID" "$START"
until_more $QUICK_CREATES count createForumTopic ok && pass "a session that ends right after its reply still creates its topic" || fail "a session that ends right after its reply still creates its topic"
QUICK_THREAD="$(Q last-thread)"
wait_for "tg topic close 66f2544e thread=$QUICK_THREAD" "$LOG_CONV" && pass "the quick session's topic closes" || fail "the quick session's topic closes"
sleep 1
same "the quick topic gets the opening, status, echo, reply, end notice, then the close" \
  "$(Q timeline $QUICK_THREAD | awk '{$1 = "opening"; $2 = "status"; print}')" "opening status send:$ECHO_LEN send:6 send:13 close"
same "the quick topic's opening comes first, then its pinned status" "$(Q order $QUICK_THREAD)" "yes"
hasnt "no held message is skipped" "$LOG_CONV" "tg message skipped"
same "General stays empty after the quick session" "$(Q general-left)" "0"

hasnt "the reply text is absent from the app log" "$LOG_CONV" "PONG-A"
hasnt "the prompt text is absent from the app log" "$LOG_CONV" "Run the command pwd"
hasnt "the failure details are absent from the app log" "$LOG_CONV" "SECRET-DETAILS"
hasnt "the failure reply is absent from the app log" "$LOG_CONV" "SECRET-LAST"
hasnt "the compaction summary is absent from the app log" "$LOG_CONV" "SECRET-SUMMARY"
hasnt "the compaction instructions are absent from the app log" "$LOG_CONV" "SECRET-INSTRUCTIONS"

exec 8>&-
CTL_OPEN=0
kill $SERVE_PID 2>/dev/null
wait $SERVE_PID 2>/dev/null
SERVE_PID=0

SUPPORT_SL="$T/support-subagents"
LOG_SL="$T/subagents.log"
SERVE_SL="$T/subagents.out"
CTL_SL="$T/ctl-subagents"
mkdir -p "$SUPPORT_SL"
print -r -- '[]' > "$T/sl-updates.json"
start_stub "$T/sl-updates.json" || { print "FAIL stub did not start"; exit 1; }
mkfifo "$CTL_SL"
VIBE_JUMP_SUPPORT_DIR="$SUPPORT_SL" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" VIBE_JUMP_LOG="$LOG_SL" \
  VIBE_JUMP_TG_STATUS_FLOOR=0 \
  "$BIN" --telegram-serve --no-poll < "$CTL_SL" > "$SERVE_SL" 2>&1 &
SERVE_PID=$!
exec 8> "$CTL_SL"
CTL_OPEN=1
print -r -- "$TOKEN" >&8
for (( i=0; i<240; i++ )); do [[ -f "$SUPPORT_SL/hook.curlrc" ]] && break; sleep 0.05; done
[[ -f "$SUPPORT_SL/hook.curlrc" ]] && pass "the subagent instance starts its hook server" || fail "the subagent instance starts its hook server"
HOOK_DIR="$SUPPORT_SL"

SL_SID="77a2544e-fb61-4cc9-811d-6f6f217ab16b"
SL_FIXTURE="$ROOT/app/Tests/fixtures/agent-aefa466a22bcab1ca.jsonl"
post_agent_call() {
  python3 -I -c 'import json,sys
print(json.dumps({"hook_event_name":"PreToolUse","session_id":sys.argv[1],"cwd":sys.argv[2],
  "transcript_path":"/tmp/sl.jsonl","permission_mode":"default","tool_name":"Agent",
  "tool_use_id":sys.argv[3],"tool_input":{"subagent_type":sys.argv[4],"description":sys.argv[5]}}))' \
    "$SL_SID" "$START" "$1" "$2" "$3" | post_body
}
post_subagent() {
  python3 -I -c 'import json,sys
body={"hook_event_name":sys.argv[1],"session_id":sys.argv[2],"cwd":sys.argv[3],
      "transcript_path":"/tmp/sl.jsonl","agent_id":sys.argv[4],"agent_type":sys.argv[5]}
if len(sys.argv) > 6 and sys.argv[6]:
    body["agent_transcript_path"] = sys.argv[6]
print(json.dumps(body))' "$1" "$SL_SID" "$START" "$2" "$3" "${4:-}" | post_body
}
cat > "$T/lists.py" <<'LISTS_PY'
import sys
sys.path.insert(0, sys.argv[1])
import subagents

a = subagents.AgentList()
a.call("general-purpose", "probe one")
a.start("a1", "general-purpose")
lens = [len(a.text().encode())]
a.stop("a1", "general-purpose", subagents.Stats(180666, 1347582))
lens.append(len(a.text().encode()))
a.call("Explore", "find the callers")
a.start("a2", "Explore")
lens.append(len(a.text().encode()))
a.stop("a2", "Explore", subagents.Stats())
lens.append(len(a.text().encode()))
print(*lens)
LISTS_PY
read -r SL1 SL2 SL3 SL4 <<< "$(python3 -I "$T/lists.py" "$ROOT/app/Bridge")"

session_start startup "$SL_SID"
wait_for '"method":"pinChatMessage"' "$STUBLOG" && pass "the subagent session gets a pinned status" || fail "the subagent session gets a pinned status"
SL_THREAD="$(Q last-thread)"
sl_sends() { Q sends "$1" | wc -w | tr -d ' '; }
post_as "$ROOT/app/Tests/hook-samples/local-001-UserPromptSubmit.json" "$SL_SID" "$START"
wait_sends $SL_THREAD 3 && pass "the subagent turn starts with the prompt echo" || fail "the subagent turn starts with the prompt echo"
SENDS1="$(sl_sends $SL_THREAD)"

post_agent_call call-fg-1 general-purpose "probe one"
post_subagent SubagentStart a1 general-purpose
wait_sends $SL_THREAD $((SENDS1 + 1)) && pass "the first subagent posts one list message" || fail "the first subagent posts one list message"
SL_LIST="$(Q sends $SL_THREAD | awk '{print $NF}')"
same "the list shows the row running" "$(Q len $SL_LIST)" "$SL1"
same "the list is silent" "$(Q silent $SL_THREAD | awk '{print $NF}')" "$SL_LIST"
same "the list is HTML" "$(Q html $SL_THREAD | awk '{print $NF}')" "$SL_LIST"
SL_EDITS="$(Q edits $SL_LIST)"

post_subagent SubagentStop a1 general-purpose "$SL_FIXTURE"
until_more $SL_EDITS edits $SL_LIST && pass "the stop edits the list" || fail "the stop edits the list"
same "the done row carries Claude Code's own elapsed time and tokens" "$(Q last-edit-len $SL_LIST)" "$SL2"
same "the stop posted no second list" "$(sl_sends $SL_THREAD)" "$((SENDS1 + 1))"

SLE="$(Q edits $SL_LIST)"
post_agent_call call-fg-2 Explore "find the callers"
post_subagent SubagentStart a2 Explore
until_more $SLE edits $SL_LIST && pass "a second start edits the list" || fail "a second start edits the list"
same "the second row shows running" "$(Q last-edit-len $SL_LIST)" "$SL3"
SL_EDITS="$(Q edits $SL_LIST)"
post_subagent SubagentStop a2 Explore
until_more $SL_EDITS edits $SL_LIST && pass "the second stop edits the list" || fail "the second stop edits the list"
same "a missing transcript still shows the row done" "$(Q last-edit-len $SL_LIST)" "$SL4"
same "one list message covers both stops" "$(sl_sends $SL_THREAD)" "$((SENDS1 + 1))"
hasnt "the list text is not in the app log" "$LOG_SL" "probe one"
hasnt "the subagent transcript path is not in the app log" "$LOG_SL" "agent-aefa"

# The close still comes last, after the list's last edit.
post_subagent SubagentStart a3 Explore
sleep 0.2
post_subagent SubagentStop a3 Explore
post_as "$SAMPLE" "$SL_SID" "$START"
wait_for "tg topic close 77a2544e thread=$SL_THREAD" "$LOG_SL" && pass "the subagent session's topic closes" || fail "the subagent session's topic closes"
LAST_EDIT_LINE="$(grep -n "tg list edit 77a2544e" "$LOG_SL" | tail -1 | cut -d: -f1)"
CLOSE_LINE="$(grep -n "tg topic close 77a2544e" "$LOG_SL" | head -1 | cut -d: -f1)"
(( ${LAST_EDIT_LINE:-0} > 0 && ${LAST_EDIT_LINE:-0} < ${CLOSE_LINE:-0} )) && pass "the close follows the list's last edit" || fail "the close follows the list's last edit"

exec 8>&-
CTL_OPEN=0
kill $SERVE_PID 2>/dev/null
wait $SERVE_PID 2>/dev/null
SERVE_PID=0

# The Local Machine bot sets its animated creature avatar once per bot and file.
SUPPORT_AV="$T/support-avatar"
LOG_AV="$T/avatar.log"
SERVE_AV="$T/avatar.out"
mkdir -p "$SUPPORT_AV"
start_stub "$T/empty.json" || { print "FAIL stub did not start"; exit 1; }
av_poll() {
  print -r -- "$TOKEN" | VIBE_JUMP_SUPPORT_DIR="$SUPPORT_AV" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" \
    VIBE_JUMP_LOG="$LOG_AV" "$BIN" --telegram-poll-once >"$1" 2>&1
}
: > "$MODE"
av_poll "$T/av1.out"; RCAV1=$?
same "the first avatar connect exits 0" "$RCAV1" "0"
same "the first connect sets the avatar once" "$(grep -c '"method":"setMyProfilePhoto"' "$STUBLOG")" "1"
has "the avatar is an animated MP4 multipart upload" "$STUBLOG" '"method":"setMyProfilePhoto"'
grep '"method":"setMyProfilePhoto"' "$STUBLOG" | grep -q '"type":"animated"' && pass "the avatar names the animated type" || fail "the avatar names the animated type"
grep '"method":"setMyProfilePhoto"' "$STUBLOG" | grep -q '"main_frame":3.5' && pass "the avatar's static frame is the working creature" || fail "the avatar's static frame is the working creature"
grep '"method":"setMyProfilePhoto"' "$STUBLOG" | grep -q '"multipart":true' && pass "the avatar arrives as multipart" || fail "the avatar arrives as multipart"
AV_BYTES="$(stat -f %z "$ROOT/app/Resources/creature/creature-A-indigo.mp4")"
same "the multipart carries the bundled MP4" "$(grep '"method":"setMyProfilePhoto"' "$STUBLOG" | head -1 | sed 's/.*"file_bytes":\([0-9]*\).*/\1/')" "$AV_BYTES"
has "the avatar record names the bot" "$SUPPORT_AV/telegram-avatar.json" '"botId":424242'
same "the avatar record is 0600" "$(stat -f '%Lp' "$SUPPORT_AV/telegram-avatar.json")" "600"
av_poll "$T/av2.out"; RCAV2=$?
same "the second avatar connect exits 0" "$RCAV2" "0"
same "a reconnect with the same bot and file sets nothing" "$(grep -c '"method":"setMyProfilePhoto"' "$STUBLOG")" "1"
hasnt "the avatar never logs the token" "$LOG_AV" "$TOKEN"

print -r -- avatarfail > "$MODE"
rm -f "$SUPPORT_AV/telegram-avatar.json"
av_poll "$T/av3.out"
same "a refused avatar is tried once and not recorded" "$(grep -c '"method":"setMyProfilePhoto"' "$STUBLOG")" "2"
[[ ! -e "$SUPPORT_AV/telegram-avatar.json" ]] && pass "a refused avatar writes no record" || fail "a refused avatar writes no record"
has "the refusal is logged as metadata only" "$LOG_AV" "tg avatar failed code=400"
: > "$MODE"
av_poll "$T/av4.out"
same "the next connect retries and sets it" "$(grep -c '"method":"setMyProfilePhoto"' "$STUBLOG")" "3"
[[ -e "$SUPPORT_AV/telegram-avatar.json" ]] && pass "the retry records the avatar" || fail "the retry records the avatar"

# The fake validates setMyProfilePhoto the way Telegram does: one `photo` JSON field naming the file part.
AV_MP4="$ROOT/app/Resources/creature/creature-A-indigo.mp4"
OLD_CODE="$(curl -s -o /dev/null -w '%{http_code}' \
  -F type=animated -F animation=attach://anim -F main_frame_timestamp=3.5 \
  -F "anim=@$AV_MP4;type=video/mp4" \
  "http://127.0.0.1:$PORT/bot$TOKEN/setMyProfilePhoto")"
same "the fake rejects the old three-field avatar shape" "$OLD_CODE" "400"
NEW_CODE="$(curl -s -o /dev/null -w '%{http_code}' \
  --form-string 'photo={"type":"animated","animation":"attach://anim","main_frame_timestamp":3.5}' \
  -F "anim=@$AV_MP4;type=video/mp4" \
  "http://127.0.0.1:$PORT/bot$TOKEN/setMyProfilePhoto")"
same "the fake accepts the photo JSON shape" "$NEW_CODE" "200"

reaction_code() {
  curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    --data-binary "{\"chat_id\":-1005617049053,\"message_id\":1,\"reaction\":$1}" \
    "http://127.0.0.1:$PORT/bot$TOKEN/setMessageReaction"
}
same "the fake accepts a listed emoji reaction" "$(reaction_code '[{"type":"emoji","emoji":"👀"}]')" "200"
for status_emoji in 🥱 🤔 🕊 🎉; do
  same "the fake accepts the status reaction $status_emoji" "$(reaction_code "[{\"type\":\"emoji\",\"emoji\":\"$status_emoji\"}]")" "200"
done
same "the fake refuses the dove with a variation selector" "$(reaction_code '[{"type":"emoji","emoji":"🕊️"}]')" "400"
same "the fake refuses an emoji outside the reaction list" "$(reaction_code '[{"type":"emoji","emoji":"👍️"}]')" "400"
same "the fake refuses a reaction that is not a list" "$(reaction_code '{"type":"emoji","emoji":"👀"}')" "400"
same "the fake refuses a reaction item without an emoji" "$(reaction_code '[{"type":"emoji"}]')" "400"
same "the fake refuses a reaction item that is not an object" "$(reaction_code '["👀"]')" "400"

SUPPORT3="$T/support3"
LOG3="$T/idle.log"
SERVE3_LOG="$T/idle.out"
CTL3="$T/ctl3"
mkdir -p "$SUPPORT3"
defaults write $DOMAIN telegram.allowedUserIds -string ""
print -r -- '[]' > "$T/idle-updates.json"
start_stub "$T/idle-updates.json" 0.5 || { print "FAIL stub did not start"; exit 1; }
mkfifo "$CTL3"
VIBE_JUMP_SUPPORT_DIR="$SUPPORT3" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" VIBE_JUMP_LOG="$LOG3" \
  VIBE_JUMP_TG_STATUS_FLOOR=0 \
  "$BIN" --telegram-serve < "$CTL3" > "$SERVE3_LOG" 2>&1 &
SERVE_PID=$!
exec 8> "$CTL3"
CTL_OPEN=1
print -r -- "$TOKEN" >&8
for (( i=0; i<240; i++ )); do [[ -f "$SUPPORT3/hook.curlrc" ]] && break; sleep 0.05; done
[[ -f "$SUPPORT3/hook.curlrc" ]] && pass "the idle instance starts its hook server" || fail "the idle instance starts its hook server"
HOOK_DIR="$SUPPORT3"

session_start startup
session_start startup 44f2544e-fb61-4cc9-811d-6f6f217ab16b
session_start startup 55f2544e-fb61-4cc9-811d-6f6f217ab16b
post_sample "$ROOT/app/Tests/hook-samples/local-001-UserPromptSubmit.json"
wait_for "tg idle reason=noAllowedUsers" "$LOG3" && pass "an empty allowlist logs why the bridge is idle" || fail "an empty allowlist logs why the bridge is idle"
sleep 1
same "the idle reason is logged once, not per event" "$(grep -c 'tg idle' "$LOG3")" "1"
hasnt "an empty allowlist creates no topic" "$STUBLOG" '"method":"createForumTopic"'
hasnt "an empty allowlist does not poll" "$STUBLOG" '"method":"getUpdates"'

print -r -- "allow 2" >&8
wait_for '"method":"createForumTopic"' "$STUBLOG" && pass "an allowed id creates the topic with no new hook event" || fail "an allowed id creates the topic with no new hook event"
wait_for "tg ready" "$LOG3" && pass "the bridge logs ready" || fail "the bridge logs ready"
until_q 3 count createForumTopic ok && pass "three sessions waiting on an idle bridge each get a topic" || fail "three sessions waiting on an idle bridge each get a topic" "$(Q count createForumTopic ok) created"
for thread in $(python3 -I -c 'import json,sys
print(" ".join(str(json.loads(l).get("thread")) for l in open(sys.argv[1]) if json.loads(l).get("method")=="createForumTopic" and json.loads(l).get("ok")))' "$STUBLOG"); do
  until_q yes order $thread || fail "topic $thread gets the opening first, then the pinned status"
done
post_sample "$ROOT/app/Tests/hook-samples/local-005-Stop.json"
wait_for '"method":"createForumTopic"' "$STUBLOG"

print -r -- "allow 263847120" >&8
sleep 0.3
print -r -- '[{"update_id":910001,"message":{"message_id":31,"chat":{"id":-1005617049053,"type":"supergroup"},"from":{"id":263847120},"text":"/list"}}]' > "$T/idle-updates.json"
wait_for '"text_len":7' "$STUBLOG" && pass "a message from the finished id is accepted" || fail "a message from the finished id is accepted"
hasnt "the finished id is not dropped as a stranger" "$LOG3" "tg drop reason=sender"
print -r -- '[]' > "$T/idle-updates.json"
same "ready is logged once" "$(grep -c 'tg ready' "$LOG3")" "1"

# The prompt gate: a busy session queues a topic prompt and delivers it on its next move into done. A test serve
# has no iTerm2 writer, so that delivery fails with a reply. A session with no iTerm2 tab is read-only.
post_iterm() {
  python3 -I -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["body"],sys.stdout)' "$1" |
    curl -sS -K "$HOOK_DIR/hook.curlrc" -H "X-VJ-Iterm: w0t0p0:S41-TAB" --data-binary @- >/dev/null 2>&1
}
topic_of() {
  python3 -I -c 'import json,sys
for line in open(sys.argv[1]):
    e = json.loads(line)
    if e.get("method") == "createForumTopic" and e.get("ok") and e.get("name","").endswith(sys.argv[2]):
        print(e.get("thread")); break' "$STUBLOG" "$1"
}
reply_len() {
  python3 -I -c 'import json,sys
print(" ".join(str(e["text_len"]) for e in map(json.loads, open(sys.argv[1]))
               if e.get("method") == "sendMessage" and e.get("ok") and e.get("reply_to") == int(sys.argv[2])))' "$STUBLOG" "$1"
}
until_reply() {
  local i; for (( i=0; i<240; i++ )); do [[ "$(reply_len $1)" == "$2" ]] && return 0; sleep 0.05; done; return 1
}
YAWN="🥱"
reaction_log() {  # <message id>: every setMessageReaction that landed on the message, one emoji list per call
  python3 -I -c 'import json,sys
print(" ".join("".join(e.get("reaction") or []) for e in map(json.loads, open(sys.argv[1]))
               if e.get("method") == "setMessageReaction" and e.get("ok") and e.get("message_id") == int(sys.argv[2])))' "$STUBLOG" "$1"
}
until_reactions() {  # <message id> <expected log>
  local i; for (( i=0; i<240; i++ )); do [[ "$(reaction_log $1)" == "$2" ]] && return 0; sleep 0.05; done; return 1
}
READ_ONLY_TEXT="This session has no terminal VibeJump can type into, so it is read-only from Telegram."
FAILED_TEXT="VibeJump couldn't reach Claude's terminal, so your prompt wasn't sent."
BUSY_THREAD="$(topic_of 33f2544e)"
IDLE_THREAD="$(topic_of 44f2544e)"
post_iterm "$ROOT/app/Tests/hook-samples/local-006-UserPromptSubmit.json"
sleep 0.3
print -r -- "[{\"update_id\":910002,\"message\":{\"message_id\":32,\"is_topic_message\":true,\"message_thread_id\":${BUSY_THREAD:-0},\"chat\":{\"id\":-1005617049053},\"from\":{\"id\":263847120},\"text\":\"S41-QUEUED-SENTINEL\"}}]" > "$T/idle-updates.json"
until_reactions 32 "$YAWN" && pass "a prompt while Claude works is queued with a yawning reaction on it" \
  || fail "a prompt while Claude works is queued with a yawning reaction on it" "$(reaction_log 32)"
same "a queued prompt gets no text reply" "$(reply_len 32)" ""
print -r -- '[]' > "$T/idle-updates.json"
post_iterm "$ROOT/app/Tests/hook-samples/local-005-Stop.json"
until_reply 32 "${#FAILED_TEXT}" && pass "the queued prompt goes out on the next done, and a failed delivery replies" \
  || fail "the queued prompt goes out on the next done, and a failed delivery replies" "$(reply_len 32)"
same "a failed delivery leaves the one yawning reaction, set once" "$(reaction_log 32)" "$YAWN"
print -r -- "[{\"update_id\":910003,\"message\":{\"message_id\":33,\"is_topic_message\":true,\"message_thread_id\":${IDLE_THREAD:-0},\"chat\":{\"id\":-1005617049053},\"from\":{\"id\":263847120},\"text\":\"S41-READONLY-SENTINEL\"}}]" > "$T/idle-updates.json"
until_reply 33 "${#READ_ONLY_TEXT}" && pass "a session with no iTerm2 tab answers read-only" \
  || fail "a session with no iTerm2 tab answers read-only" "$(reply_len 33)"
print -r -- '[]' > "$T/idle-updates.json"
hasnt "no prompt text reaches the log" "$LOG3" "SENTINEL"
has "the prompt is logged by message id" "$LOG3" "tg prompt 33f2544e message=32 prompt"

cmd_update() {  # <update id> <thread> <message id> <text>
  python3 -I -c 'import json,sys
msg={"message_id": int(sys.argv[3]), "is_topic_message": True, "message_thread_id": int(sys.argv[2]),
     "chat": {"id": -1005617049053, "type": "supergroup"}, "from": {"id": 263847120}, "text": sys.argv[4]}
print(json.dumps([{"update_id": int(sys.argv[1]), "message": msg}]))' "$1" "$2" "$3" "$4" > "$T/idle-updates.json"
}
cmd_len() {
  python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import commands; print(len(commands.CommandReply(sys.argv[2]).text.encode()))' "$ROOT/app/Bridge" "$1"
}
status_len() {
  python3 -I -c 'import json,sys
rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tid=int(sys.argv[2])
sends=[r for r in rows if r.get("method")=="sendMessage" and r.get("ok") and r.get("thread")==tid]
mid=sends[1].get("message_id") if len(sends)>1 else 0
edits=[r.get("text_len") for r in rows if r.get("method")=="editMessageText" and r.get("ok") and r.get("message_id")==mid]
print(edits[-1] if edits else next((s.get("text_len") for s in sends if s.get("message_id")==mid), 0))' "$STUBLOG" "$1"
}
status_debug() {
  python3 -I -c 'import json,sys
rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tid=int(sys.argv[2])
sends=[r for r in rows if r.get("method")=="sendMessage" and r.get("ok") and r.get("thread")==tid]
print("sends", [(s.get("message_id"), s.get("text_len")) for s in sends[:4]],
      "edits", [(r.get("message_id"), r.get("text_len")) for r in rows if r.get("method")=="editMessageText" and r.get("ok")][-6:])' "$STUBLOG" "$1"
}
until_yes() { local i; for (( i=0; i<240; i++ )); do [[ "$(eval "$1")" == yes ]] && return 0; sleep 0.05; done; return 1; }
reacted_on() {
  python3 -I -c 'import json,sys
print("yes" if any(r.get("method")=="setMessageReaction" and r.get("ok") and r.get("message_id")==int(sys.argv[2]) and r.get("reaction")==["👀"] for r in map(json.loads, open(sys.argv[1]))) else "no")' "$STUBLOG" "$1"
}
renamed_to() {
  python3 -I -c 'import json,sys
n=sum(1 for r in map(json.loads, open(sys.argv[1])) if r.get("method")=="editForumTopic" and r.get("ok") and str(r.get("name","")).endswith(" ".join(sys.argv[2:])))
print("yes" if n == 1 else "no")' "$STUBLOG" "$@"
}
SCREEN_FAILED_LEN="$(cmd_len terminal_failed)"
KEY_USAGE_LEN="$(cmd_len key_usage)"
KILL_LOCAL_LEN="$(cmd_len kill_local)"
NOW_USAGE_LEN="$(cmd_len now_usage)"
NOW_COMMAND_LEN="$(cmd_len now_command)"
# The Stop's earlier status edit (before the iTerm2 place was known) can still be queued behind the
# prompt replies, and /status reads the live status text, so wait for the pinned status to catch up.
DONE_STATUS=$'done\nXHigh'
sleep 1
for (( i=0; i<240; i++ )); do [[ "$(status_len "$BUSY_THREAD")" == "${#DONE_STATUS}" ]] && break; sleep 0.05; done
STATUS_LEN="$(status_len "$BUSY_THREAD")"
same "the pinned status settles on the done phase before /status" "$STATUS_LEN" "${#DONE_STATUS}"
cmd_update 910010 "$BUSY_THREAD" 34 "/rename S43 name"
until_yes 'reacted_on 34' && pass "/rename reacts with eyes on the command" || fail "/rename reacts with eyes on the command"
until_yes 'renamed_to S43 name' && pass "/rename makes one editForumTopic whose name ends with the new name" || fail "/rename makes one editForumTopic whose name ends with the new name"
cmd_update 910011 "$BUSY_THREAD" 35 "/status"
until_reply 35 "$STATUS_LEN" && pass "/status replies with the pinned status text" || fail "/status replies with the pinned status text" "$(reply_len 35) vs $STATUS_LEN; $(status_debug "$BUSY_THREAD")"
cmd_update 910012 "$BUSY_THREAD" 36 "/kill"
until_reply 36 "$KILL_LOCAL_LEN" && pass "/kill on the Local Machine refuses with kill_local" || fail "/kill on the Local Machine refuses with kill_local" "$(reply_len 36) vs $KILL_LOCAL_LEN"
cmd_update 910013 "$BUSY_THREAD" 37 "/screen"
until_reply 37 "$SCREEN_FAILED_LEN" && pass "/screen with no reachable iTerm2 replies terminal_failed" || fail "/screen with no reachable iTerm2 replies terminal_failed" "$(reply_len 37) vs $SCREEN_FAILED_LEN"
cmd_update 910014 "$BUSY_THREAD" 38 "/key bogus"
until_reply 38 "$KEY_USAGE_LEN" && pass "/key bogus replies the usage" || fail "/key bogus replies the usage" "$(reply_len 38) vs $KEY_USAGE_LEN"
cmd_update 910015 "$BUSY_THREAD" 39 "/now SENTINELNOW"
until_reply 39 "$SCREEN_FAILED_LEN" && pass "/now with no reachable iTerm2 replies terminal_failed" || fail "/now with no reachable iTerm2 replies terminal_failed" "$(reply_len 39) vs $SCREEN_FAILED_LEN"
cmd_update 910016 "$BUSY_THREAD" 40 "/now"
until_reply 40 "$NOW_USAGE_LEN" && pass "/now alone replies the usage" || fail "/now alone replies the usage" "$(reply_len 40) vs $NOW_USAGE_LEN"
cmd_update 910017 "$BUSY_THREAD" 41 "/now /x"
until_reply 41 "$NOW_COMMAND_LEN" && pass "/now /x refuses a command" || fail "/now /x refuses a command" "$(reply_len 41) vs $NOW_COMMAND_LEN"
print -r -- '[]' > "$T/idle-updates.json"
hasnt "no command argument reaches the log" "$LOG3" "S43 name"
hasnt "no key argument reaches the log" "$LOG3" "bogus"
hasnt "no /now text reaches the log" "$LOG3" "SENTINELNOW"

exec 8>&-
CTL_OPEN=0
kill $SERVE_PID 2>/dev/null
wait $SERVE_PID 2>/dev/null
SERVE_PID=0

SUPPORT_ASK="$T/support-ask"
LOG_ASK="$T/ask.log"
SERVE_ASK="$T/ask.out"
CTL_ASK="$T/ctl-ask"
mkdir -p "$SUPPORT_ASK"
mkfifo "$CTL_ASK"
defaults write $DOMAIN telegram.allowedUserIds -string "263847120"
print -r -- '[]' > "$T/ask-updates.json"
# The fake answers like api.telegram.org from here: 0.2 s per request plus 0.4 s for a new
# connection's TCP and TLS, and a getUpdates that holds 25 s unless an update arrives.
start_stub "$T/ask-updates.json" 25 --long-poll --latency 0.2 --handshake 0.4 || { print "FAIL stub did not start"; exit 1; }
# The real status floor stays on here: every hold and answer changes the status, and the ask's post and
# close must not wait for that edit's floor.
ask_serve() {
  rm -f "$SUPPORT_ASK/hook.curlrc"
  VIBE_JUMP_SUPPORT_DIR="$SUPPORT_ASK" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" VIBE_JUMP_LOG="$LOG_ASK" \
    "$BIN" --telegram-serve < "$CTL_ASK" >> "$SERVE_ASK" 2>&1 &
  SERVE_PID=$!
  exec 8> "$CTL_ASK"
  CTL_OPEN=1
  print -r -- "$TOKEN" >&8
  local i
  for (( i=0; i<240; i++ )); do [[ -f "$SUPPORT_ASK/hook.curlrc" ]] && return 0; sleep 0.05; done
  return 1
}
ask_stop() {
  exec 8>&-
  CTL_OPEN=0
  kill $SERVE_PID 2>/dev/null
  wait $SERVE_PID 2>/dev/null
  SERVE_PID=0
}
ask_hook() {
  python3 -I -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["body"],sys.stdout)' "$1" \
    | curl -sS -K "$HOOK_DIR/hook.curlrc" --data-binary @- > "$2" 2>/dev/null
}
until_exit() { local i; for (( i=0; i<240; i++ )); do kill -0 $1 2>/dev/null || return 0; sleep 0.05; done; return 1 }
until_ask() {
  local not=$1 button=${2:-1} i got
  for (( i=0; i<600; i++ )); do got=$(Q ask $button); [[ -n $got && ${got%% *} != $not ]] && { print -r -- "$got"; return 0 }; sleep 0.05; done
  return 1
}
zmodload zsh/datetime
lag() { python3 -I -c 'import sys; print("%.2f" % (float(sys.argv[2]) - float(sys.argv[1])))' "$1" "$2" 2>/dev/null || print 99; }
quick() {
  local label=$1 seconds=$2
  print "  $label: ${seconds}s"
  (( seconds < 2 )) && pass "$label under 2 s" || fail "$label under 2 s" "${seconds}s"
}

ask_serve && pass "the ask instance starts its hook server" || fail "the ask instance starts its hook server"
HOOK_DIR="$SUPPORT_ASK"
session_start startup
post_sample "$ROOT/app/Tests/hook-samples/local-001-UserPromptSubmit.json"
until_q 1 count createForumTopic ok
ASK_THREAD=$(Q last-thread)
until_q yes order $ASK_THREAD || fail "the ask topic settles before its first ask"
ASK_HOOK_T=$EPOCHREALTIME
ask_hook "$ROOT/app/Tests/hook-samples/local-003-PermissionRequest.json" "$T/ask-reply1.json" &
ASK_CURL=$!
ASK1=$(until_ask 0)
ASK_MID=${ASK1%% *}
ASK_DATA=${ASK1#* }
same "a held permission posts its message with buttons into the session's topic" "$(Q thread-of ${ASK_MID:-0})" "$ASK_THREAD"
quick "the ask post follows the held hook" "$(lag $ASK_HOOK_T "$(Q ask-post-t ${ASK_MID:-0})")"
[[ $ASK_DATA =~ '^ask:[0-9a-f]{16}:1$' ]] && pass "the Allow Once button carries ask:<token>:1" || fail "the Allow Once button carries ask:<token>:1" "$ASK_DATA"
post_as "$ROOT/app/Tests/hook-samples/local-run1-004-Notification.json" "$SID" "$START"
# The owner takes a few seconds to read the ask. By then the queue holds only the hold's status edit,
# inside that edit's 20 s floor.
sleep 3
print -r -- "[{\"update_id\":920001,\"callback_query\":{\"id\":\"cbq-ask\",\"from\":{\"id\":263847120},\"data\":\"$ASK_DATA\",\"message\":{\"message_id\":${ASK_MID:-0},\"chat\":{\"id\":-1005617049053}}}}]" > "$T/ask-updates.json"
until_exit $ASK_CURL && pass "a Telegram press releases the held hook" || fail "a Telegram press releases the held hook"
has "the hook prints the Allow Once decision" "$T/ask-reply1.json" '"behavior":"allow"'
hasnt "Allow Once keeps no rule" "$T/ask-reply1.json" 'updatedPermissions'
until_q 10 callback-len && pass "the press is answered with its label" || fail "the press is answered with its label" "$(Q callback-len)"
for (( i=0; i<600; i++ )); do [[ -n "$(Q ask-close ${ASK_MID:-0})" ]] && break; sleep 0.05; done
same "the answered message loses its buttons" "$(Q ask-close ${ASK_MID:-0} | cut -d' ' -f2)" "0"
quick "the ask close follows the press update" "$(lag "$(Q press-t)" "$(Q ask-close-t ${ASK_MID:-0})")"
print "  calls after the press: $(Q after "$(Q press-t)" ${ASK_MID:-0})"
same "the press's close goes first, then its answer" "$(Q first-after "$(Q press-t)" ${ASK_MID:-0} 2)" "close answer"
same "the close and the answer reuse a kept-alive connection" "$(Q fresh "$(Q ask-post-t ${ASK_MID:-0})")" "0"
same "the ask post went while a long poll was open" "$(Q poll-across "$(Q ask-post-t ${ASK_MID:-0})")" "yes"
same "no call rides the long poll's connection" "$(Q poll-shared)" "0"
same "a permission_prompt notification adds no line beside the ask's own message" "$(Q count-len 27)" "0"
has "the press is logged by session and answer only" "$LOG_ASK" "tg ask press ${SID:0:8} allowOnce"

print -r -- '[]' > "$T/ask-updates.json"
python3 -I -c 'import json,sys
sample=json.load(open(sys.argv[1])); sample["body"]["session_id"]=sys.argv[2]
json.dump(sample,open(sys.argv[3],"w"))' "$ROOT/app/Tests/hook-samples/s04-ask-perm-003-PermissionRequest.json" "$SID" "$T/question.json"
ask_hook "$T/question.json" "$T/ask-reply-q.json" &
ASK_CURLQ=$!
ASKQ=$(until_ask ${ASK_MID:-0} 0)
ASK_MIDQ=${ASKQ%% *}
ASK_DATAQ=${ASKQ#* }
same "a held question posts its message into the session's topic" "$(Q thread-of ${ASK_MIDQ:-0})" "$ASK_THREAD"
same "the question offers its two options and Other…" "$(Q ask-count ${ASK_MIDQ:-0})" "3"
post_as "$ROOT/app/Tests/hook-samples/local-run1-004-Notification.json" "$SID" "$START"
print -r -- "[{\"update_id\":920002,\"callback_query\":{\"id\":\"cbq-question\",\"from\":{\"id\":263847120},\"data\":\"$ASK_DATAQ\",\"message\":{\"message_id\":${ASK_MIDQ:-0},\"chat\":{\"id\":-1005617049053}}}}]" > "$T/ask-updates.json"
until_exit $ASK_CURLQ && pass "a Telegram tap on a question option releases the held hook" || fail "a Telegram tap on a question option releases the held hook"
has "the hook allows the question" "$T/ask-reply-q.json" '"behavior":"allow"'
has "the hook answers the question with the tapped option, as the panel does" "$T/ask-reply-q.json" '"answers":{"Pick a color.":"Red"}'
for (( i=0; i<600; i++ )); do [[ -n "$(Q ask-close ${ASK_MIDQ:-0})" ]] && break; sleep 0.05; done
same "the answered question loses its buttons" "$(Q ask-close ${ASK_MIDQ:-0} | cut -d' ' -f2)" "0"
same "a permission_prompt while a question waits adds no line" "$(Q count-len 27)" "0"
has "the question answer is logged by session and question count only" "$LOG_ASK" "tg ask press ${SID:0:8} questions=1"
hasnt "the ask log holds no question text" "$LOG_ASK" "Pick a color"

print -r -- '[]' > "$T/ask-updates.json"
python3 -I -c 'import json,sys
sample=json.load(open(sys.argv[1])); b=sample["body"]; b["session_id"]=sys.argv[2]
q=b["tool_input"]["questions"][0]; q.update(question="Pick toppings.", header="Toppings", multiSelect=True)
q["options"]=[{"label":"Cheese"},{"label":"Ham"},{"label":"Olives"}]
json.dump(sample,open(sys.argv[3],"w"))' "$ROOT/app/Tests/hook-samples/s04-ask-perm-003-PermissionRequest.json" "$SID" "$T/multi.json"
ask_hook "$T/multi.json" "$T/ask-reply-m.json" &
ASK_CURLM=$!
ASKM=$(until_ask ${ASK_MIDQ:-0} 0)
ASK_MIDM=${ASKM%% *}
MULTI=(${=$(Q ask-buttons ${ASK_MIDM:-0})})
same "a multiSelect question offers three toggles, Other… and Submit" "${#MULTI}" "5"
typeset -a TAPS
tap() {  # <update id> <callback id> <button data>: appends one press to what getUpdates returns
  TAPS+=("{\"update_id\":$1,\"callback_query\":{\"id\":\"$2\",\"from\":{\"id\":263847120},\"data\":\"$3\",\"message\":{\"message_id\":${ASK_MIDM:-0},\"chat\":{\"id\":-1005617049053}}}}")
  print -r -- "[${(j:,:)TAPS}]" > "$T/ask-updates.tmp" && mv "$T/ask-updates.tmp" "$T/ask-updates.json"
}
# The owner taps as fast as a thumb goes: Cheese, Olives half a second later, then Cheese again to clear it.
sleep 3
TAP1=$EPOCHREALTIME; tap 920011 cb-m1 "${MULTI[1]}"
sleep 0.5
TAP2=$EPOCHREALTIME; tap 920012 cb-m2 "${MULTI[3]}"
sleep 0.5
TAP3=$EPOCHREALTIME; tap 920013 cb-m3 "${MULTI[1]}"
for (( i=0; i<240; i++ )); do [[ -n "$(Q answer-t cb-m3)" ]] && break; sleep 0.05; done
for (( i=0; i<100; i++ )); do [[ "$(Q checked ${ASK_MIDM:-0})" == "2" ]] && break; sleep 0.05; done
print "  calls after the first toggle: $(Q after $TAP1 ${ASK_MIDM:-0})"
for pair in "1 $TAP1" "2 $TAP2" "3 $TAP3"; do
  n=${pair%% *}
  lagged=$(lag ${pair#* } "$(Q answer-t cb-m$n)")
  print "  toggle $n answered after ${lagged}s"
  (( lagged < 1.5 )) && pass "toggle $n is answered within 1.5 s" || fail "toggle $n is answered within 1.5 s" "${lagged}s"
done
same "the keyboard ends with Olives checked and Cheese cleared" "$(Q checked ${ASK_MIDM:-0})" "2"
wait_for "tg ask keyboard ${SID:0:8} message=${ASK_MIDM:-0} ok" "$LOG_ASK" && pass "a keyboard edit's result is logged by message id" \
  || fail "a keyboard edit's result is logged by message id"
tap 920014 cb-m4 "${MULTI[5]}"
until_exit $ASK_CURLM && pass "Submit releases the held multiSelect hook" || fail "Submit releases the held multiSelect hook"
has "the hook answers with the checked option only" "$T/ask-reply-m.json" '"answers":{"Pick toppings.":"Olives"}'
hasnt "the ask log holds no option label" "$LOG_ASK" "Olives"

print -r -- '[]' > "$T/ask-updates.json"
# The next permission comes a few seconds later, again inside a status edit's floor.
sleep 3
ASK_HOOK_T=$EPOCHREALTIME
ask_hook "$ROOT/app/Tests/hook-samples/local-008-PermissionRequest.json" "$T/ask-reply2.json" &
ASK_CURL2=$!
ASK2=$(until_ask ${ASK_MIDM:-0})
ASK_MID2=${ASK2%% *}
quick "the next ask post follows its held hook" "$(lag $ASK_HOOK_T "$(Q ask-post-t ${ASK_MID2:-0})")"
print "  calls after the first ask post: $(Q after "$(Q ask-post-t ${ASK_MID:-0})" ${ASK_MID:-0})"
wait_for "\"messageId\":${ASK_MID2:-0}" "$SUPPORT_ASK/telegram-pending.json" && pass "a pending ask's message id is persisted" || fail "a pending ask's message id is persisted"
ask_stop
until_exit $ASK_CURL2
ask_serve || fail "the ask instance restarts"
until_q "52 0" ask-close ${ASK_MID2:-0} && pass "a restart edits the leftover ask to the restart text and removes its buttons" \
  || fail "a restart edits the leftover ask to the restart text and removes its buttons" "$(Q ask-close ${ASK_MID2:-0})"
wait_for "tg ask expire ${SID:0:8} message=${ASK_MID2:-0}" "$LOG_ASK" && pass "the expiry is logged by message id" || fail "the expiry is logged by message id"
for (( i=0; i<240; i++ )); do grep -q "\"messageId\":${ASK_MID2:-0}" "$SUPPORT_ASK/telegram-pending.json" || break; sleep 0.05; done
hasnt "the expired ref leaves the pending file" "$SUPPORT_ASK/telegram-pending.json" "\"messageId\":${ASK_MID2:-0}"
hasnt "the ask log holds no command text" "$LOG_ASK" "rtk pwd"
ask_stop

SUPPORT_CHECK="$T/support-check"
mkdir -p "$SUPPORT_CHECK"
tg_check() {
  print -r -- "$TOKEN" | VIBE_JUMP_SUPPORT_DIR="$SUPPORT_CHECK" VIBE_JUMP_TG_API="http://127.0.0.1:$PORT" \
    "$BIN" --telegram-check >"$1" 2>&1
}
start_stub "$T/empty.json" || { print "FAIL stub did not start"; exit 1; }
defaults write $DOMAIN telegram.allowedUserIds -string ""
tg_check "$T/check1.out"; RCC1=$?
same "a check with an empty allowlist exits 2" "$RCC1" "2"
same "a check with an empty allowlist says why, as the pane does" "$(<"$T/check1.out")" "Add at least one allowed user id"
[[ ! -s "$STUBLOG" ]] && pass "a check with an empty allowlist makes no API call" || fail "a check with an empty allowlist makes no API call" "$(wc -l < "$STUBLOG") calls"
defaults delete $DOMAIN telegram.chatId
tg_check "$T/check2.out"; RCC2=$?
same "a check with no chat id exits 2 and says why" "$RCC2 $(<"$T/check2.out")" "2 Add the group chat id"
[[ ! -s "$STUBLOG" ]] && pass "a check with no chat id makes no API call" || fail "a check with no chat id makes no API call"
defaults write $DOMAIN telegram.chatId -string "-1005617049053"
defaults write $DOMAIN telegram.allowedUserIds -string "263847120"
tg_check "$T/check3.out"; RCC3=$?
same "a check with an allowlist connects and exits 0" "$RCC3 $(<"$T/check3.out")" "0 Connected as @vj_test_bot in VibeJump"
same "a connected check calls getMe, getChat, getChatMember" "$(grep -o '"method":"[a-zA-Z]*"' "$STUBLOG" | tr '\n' ' ')" '"method":"getMe" "method":"getChat" "method":"getChatMember" '

if grep -rq -- "$TOKEN" "$LOG" "$SUPPORT" "$STUBLOG" "$T"/run1.out "$T"/run2.out "$T"/run3.out "$LOG2" "$SUPPORT2" "$SERVE_LOG" "$SERVE2_LOG" "$LOG3" "$SUPPORT3" "$SERVE3_LOG" \
     "$LOG_PIN" "$SUPPORT_PIN" "$T"/pin1.out "$T"/pin2.out "$LOG_BAD" "$SUPPORT_BAD" "$T"/bad1.out \
     "$LOG_CONV" "$SUPPORT_CONV" "$SERVE_CONV" "$LOG_ASK" "$SUPPORT_ASK" "$SERVE_ASK" 2>/dev/null; then
  fail "the token is absent from the logs and the support folder"
else
  pass "the token is absent from the logs and the support folder"
fi

print "telegram-test: $passes PASS / $fails FAIL"
(( fails == 0 )) || exit 1
