#!/bin/zsh
# VibeJump parallel test runner. usage: zsh app/Tests/run-all.sh [ROOT]
# ROOT defaults to the repo that holds this script; every suite path resolves inside it.
# The whole run is one `lockf /tmp/vj-suites.lock`, so two agents never test at once.
# Suites run together except telegram-test, which runs alone afterwards (see its start).
setopt noequals

SELF="${0:A}"
if [[ -z ${VJ_RUN_ALL_LOCKED:-} ]]; then
  export VJ_RUN_ALL_LOCKED=1
  exec /usr/bin/lockf /tmp/vj-suites.lock /bin/zsh "$SELF" "$@"
fi

ROOT="${1:-${SELF:h:h:h}}"
[[ -d $ROOT ]] || { print -u2 "run-all: no such ROOT: $ROOT"; exit 2 }
ROOT="${ROOT:A}"

OUT="/tmp/vj-verify/${ROOT:t}"
rm -rf "$OUT"
mkdir -p "$OUT"
SUM="$OUT/summary.txt"
: > "$SUM"
record() { print -r -- "$*" >> "$SUM" }

record "HEAD $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || print n/a)"
record "ROOT $ROOT"

TOTAL0=$SECONDS
t0=$SECONDS
/bin/bash "$ROOT/app/build.sh" > "$OUT/build.log" 2>&1
rc=$?
record "== build rc=$rc $((SECONDS-t0))s"
if (( rc != 0 )); then
  tail -n 20 "$OUT/build.log" | sed 's/^/  /' >> "$SUM"
  print -r -- "BUILD FAILED, see $OUT/build.log"
  print -r -- "--- $SUM ---"
  cat "$SUM"
  exit 1
fi

BUILT="$ROOT/app/build/VibeJump.app/Contents/MacOS/VibeJump"
FAKE_ENGINE="$ROOT/app/Tests/fake-engine.sh"
# fake-engine.sh appends every invocation to FAKE_ENGINE_LOG, defaulting to a shared /tmp path.
export FAKE_ENGINE_LOG="$OUT/fake-engine.log"

typeset -A RC SEC P F
typeset -a PIDS SKIPPED NAMES
typeset -i ANY_FAIL=0

run_one() {  # <name> <command...>: writes <name>.log and "<rc> <seconds>" to <name>.meta
  local name=$1; shift
  local t0=$SECONDS
  "$@" > "$OUT/$name.log" 2>&1
  local rc=$?
  print -r -- "$rc $((SECONDS-t0))" > "$OUT/$name.meta"
  return 0
}

start() {  # <name> <check-path> <command...>
  local name=$1 check=$2; shift 2
  if [[ ! -e $check ]]; then
    SKIPPED+=("$name (missing $check)")
    return
  fi
  NAMES+=("$name")
  run_one "$name" "$@" &
  PIDS+=($!)
}

if [[ -x $BUILT && -f $FAKE_ENGINE ]]; then
  start swift "$BUILT" env VIBE_JUMP_ENGINE="$FAKE_ENGINE" "$BUILT" --selftest
else
  SKIPPED+=("swift (missing $BUILT or $FAKE_ENGINE)")
fi
start pyz       "$ROOT/app/Bridge/__main__.py"       /usr/bin/python3 -I "$ROOT/app/Bridge" selftest "$ROOT/app/Tests/bridge-golden"
start engine    "$ROOT/app/Tests/engine-test.sh"     /bin/zsh "$ROOT/app/Tests/engine-test.sh"
start remote    "$ROOT/app/Tests/remote-test.sh"     /bin/zsh "$ROOT/app/Tests/remote-test.sh"
start uninstall "$ROOT/app/Tests/uninstall-test.sh"  /bin/zsh "$ROOT/app/Tests/uninstall-test.sh"
start install   "$ROOT/app/Tests/install-test.sh"    /bin/bash "$ROOT/app/Tests/install-test.sh"

for p in $PIDS; do wait $p 2>/dev/null; done

# Serial phase. telegram-test.sh runs headless VibeJump instances (--telegram-poll-once,
# --telegram-serve) that create an NSApplication; beside the swift --selftest they flipped its
# GUI focus checks (an inactive NSApp, a non-key panel). It also shares the
# local.vibejump.test defaults domain with uninstall-test, which has already finished here.
if [[ -e "$ROOT/app/Tests/telegram-test.sh" ]]; then
  NAMES+=(telegram)
  run_one telegram /bin/zsh "$ROOT/app/Tests/telegram-test.sh"
else
  SKIPPED+=("telegram (missing $ROOT/app/Tests/telegram-test.sh)")
fi

counts() {  # <log> -> "<pass>/<fail>" from the suite's own summary line, else PASS/FAIL line counts
  local log=$1 line p f
  local re_pass='([0-9]+) PASS / ([0-9]+) FAIL'
  local re_lower='([0-9]+) passed, ([0-9]+) failed'
  line=$(grep -E '([0-9]+) PASS / ([0-9]+) FAIL|([0-9]+) passed, ([0-9]+) failed' "$log" 2>/dev/null | tail -n 1)
  if [[ $line =~ $re_pass ]]; then print -r -- "$match[1]/$match[2]"; return; fi
  if [[ $line =~ $re_lower ]]; then print -r -- "$match[1]/$match[2]"; return; fi
  p=$(grep -c '^PASS' "$log" 2>/dev/null)
  f=$(grep -c '^FAIL' "$log" 2>/dev/null)
  print -r -- "${p:-0}/${f:-0}"
}

for name in $NAMES; do
  read -r rc sec < "$OUT/$name.meta"
  c=$(counts "$OUT/$name.log")
  p=${c%/*} f=${c#*/}
  RC[$name]=$rc SEC[$name]=$sec P[$name]=$p F[$name]=$f
  record "== $name rc=$rc ${sec}s pass=$p fail=$f"
  (( rc == 0 && f == 0 )) || ANY_FAIL=1
done
for s in $SKIPPED; do record "== skipped $s"; done

record ""
printf '%-10s %3s %5s %6s %6s\n' suite rc sec pass fail >> "$SUM"
for name in $NAMES; do
  printf '%-10s %3s %5s %6s %6s\n' "$name" "${RC[$name]}" "${SEC[$name]}" "${P[$name]}" "${F[$name]}" >> "$SUM"
done
record "== total $((SECONDS-TOTAL0))s"

print -r -- "--- $SUM ---"
cat "$SUM"
if (( ANY_FAIL )); then
  print -r -- "SOME SUITES FAILED"
  exit 1
fi
print -r -- "ALL SUITES PASSED"
