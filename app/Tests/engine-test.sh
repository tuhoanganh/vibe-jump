#!/bin/zsh
# Checks the engine's background-tab matching without touching iTerm2.
ENGINE="${0:A:h}/../../vibe-jump"
export VIBE_JUMP_LOG=/dev/null
pass=0 fail=0
U1=11111111-2222-3333-4444-555555555555
U2=66666666-7777-8888-9999-000000000000
ID=0badf00d
NAME=nightly-sweep
T=$'\t'

expect() {   # <label> <expected output> <session lines>
  local got
  got="$(print -r -- "$3" | "$ENGINE" --match-bg-tab "$ID" "$NAME")"
  if [[ "$got" == "$2" ]]; then (( pass++ )); print "PASS $1"
  else (( fail++ )); print "FAIL $1 (got '${got}', want '$2')"; fi
}

expect "exact name" $U1 "$U1${T}nightly-sweep"
expect "glyph prefix" $U1 "$U1${T}✳ nightly-sweep"
expect "spinner glyph prefix" $U1 "$U1${T}◑ nightly-sweep"
expect "job-name suffix" $U1 "$U1${T}nightly-sweep (claude)"
expect "glyph and suffix" $U1 "$U1${T}✳ nightly-sweep (claude)"
expect "id label" $U1 "$U1${T}$ID"
expect "id label with suffix" $U1 "$U1${T}$ID (claude)"
expect "no match" "" "$U1${T}other-session (claude)"
expect "name only a prefix of another" "" "$U1${T}nightly-sweep-two (claude)"
expect "name only a suffix of another" "" "$U1${T}my-nightly-sweep"
expect "alphanumeric before the name is not a glyph" "" "$U1${T}x nightly-sweep"
expect "first of two candidates wins" $U1 "$U2${T}unrelated"$'\n'"$U1${T}✳ nightly-sweep"$'\n'"$U2${T}nightly-sweep"
expect "invalid unique ID is skipped" $U2 "not-a-uuid${T}nightly-sweep"$'\n'"$U2${T}nightly-sweep"

check_exit() {   # <label> <want> <args...>
  local label="$1" want="$2" rc
  shift 2
  "$ENGINE" "$@" >/dev/null 2>&1; rc=$?
  if (( rc == want )); then (( pass++ )); print "PASS $label"
  else (( fail++ )); print "FAIL $label (exit $rc, want $want)"; fi
}

check_exit "find rejects a bad id" 2 --find-bg-tab zzzz $NAME
check_exit "find rejects an upper-case id" 2 --find-bg-tab 0BADF00D $NAME
check_exit "find rejects a name with a control character" 2 --find-bg-tab $ID $'bad\x01name'
check_exit "find rejects a name with a tab" 2 --find-bg-tab $ID $'bad\tname'
check_exit "find rejects an empty name" 2 --find-bg-tab $ID ""
check_exit "find rejects a 201 character name" 2 --find-bg-tab $ID "${(l:201::a:)}"

print "$pass passed, $fail failed"
(( fail == 0 ))
