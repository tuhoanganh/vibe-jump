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
DOMAIN=local.vibejump.test
SUPPORT="$T/support"
LOG="$T/app.log"
STUBLOG="$T/stub.log"
MODE="$T/mode"
TOKEN="424242:VJ-S13-E2E-FAKE"
typeset -i STUB_PID=0
typeset -i PORT=0

cleanup() {
  (( STUB_PID > 0 )) && kill $STUB_PID 2>/dev/null
  defaults delete $DOMAIN >/dev/null 2>&1
  [[ -s $T/domain.plist ]] && defaults import $DOMAIN $T/domain.plist >/dev/null 2>&1
  [[ -n ${VJ_KEEP:-} ]] && { print "kept $T"; return; }
  rm -rf "$T"
}
trap cleanup EXIT

pass() { print "PASS $1"; passes+=1; }
fail() { print "FAIL $1${2:+ ($2)}"; fails+=1; }
same() { [[ "$2" == "$3" ]] && pass "$1" || fail "$1" "got '$2', want '$3'"; }
has() { local label=$1 file=$2 pat=$3; grep -q -- "$pat" "$file" 2>/dev/null && pass "$label" || fail "$label" "missing '$pat'"; }
hasnt() { local label=$1 file=$2 pat=$3; grep -q -- "$pat" "$file" 2>/dev/null && fail "$label" "found '$pat'" || pass "$label"; }

defaults export $DOMAIN "$T/domain.plist" >/dev/null 2>&1 || true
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
  local updates_file=$1
  (( STUB_PID > 0 )) && { kill $STUB_PID 2>/dev/null; wait $STUB_PID 2>/dev/null; }
  PORT=$(( 20000 + (RANDOM % 20000) ))
  : > "$STUBLOG"
  python3 -I "$STUB" --port $PORT --mode-file "$MODE" --updates-file "$updates_file" >"$STUBLOG" 2>&1 &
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

print -r -- conflict > "$MODE"
start_stub "$T/updates2.json" || { print "FAIL stub did not start"; exit 1; }
poll_once "$T/run3.out"; RC3=$?
same "a 409 exits 1" "$RC3" "1"
has "a 409 names the other copy" "$T/run3.out" "Another copy is polling this bot"
grep '"method":"getUpdates"' "$STUBLOG" | grep -q '"status":409' && pass "the 409 reaches the poller" || fail "the 409 reaches the poller"
same "a 409 sends nothing" "$(grep -c '"method":"sendMessage"' "$STUBLOG")" "0"

if grep -rq -- "$TOKEN" "$LOG" "$SUPPORT" "$STUBLOG" "$T"/run1.out "$T"/run2.out "$T"/run3.out 2>/dev/null; then
  fail "the token is absent from the logs and the support folder"
else
  pass "the token is absent from the logs and the support folder"
fi

print "telegram-test: $passes PASS / $fails FAIL"
(( fails == 0 )) || exit 1
