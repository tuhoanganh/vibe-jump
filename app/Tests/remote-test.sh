#!/bin/zsh
# Tests for remote-setup.sh (v6 hooks step) and the --tunnel VM-side script. Temp dirs only:
# every run uses a fresh HOME, nothing touches the real home or any host.
setopt noequals
ROOT="${0:A:h:h:h}"
SETUP="$ROOT/remote-setup.sh"
ENGINE="$ROOT/vibe-jump"

T="$(mktemp -d "${TMPDIR:-/tmp}/vj-remote-test.XXXXXX")" || exit 1
typeset -i fails=0 homes=0
typeset -a bgpids
cleanup() {
  local p
  for p in $bgpids; do kill $p 2>/dev/null; done
  rm -rf "$T"
}
trap cleanup EXIT

pass() { print "PASS $1"; }
fail() { print "FAIL $1${2:+ ($2)}"; fails+=1; }
assert() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }

# pyenv shims break under a temp HOME, so expose the real interpreter through a private bin dir
PYREAL="$(python3 -c 'import sys; print(sys.executable)')" || { print "FAIL no python3 on PATH"; exit 1; }
mkdir -p "$T/pybin" "$T/tmuxtmp"
ln -s "$PYREAL" "$T/pybin/python3"
PY="$T/pybin/python3"

cat > "$T/fx.py" <<'VJ_FX'
import json, sys

MARK = "vibe-jump/hook.curlrc"
CMD = r"""f="$HOME/.config/vibe-jump/hook.curlrc"; [ -r "$f" ] && curl -sf --connect-timeout 1 -m 3 -K "$f" -H "X-VJ-Pane: $TMUX_PANE" --data-binary @- -o /dev/null; exit 0"""
PERMISSION_CMD = r"""f="$HOME/.config/vibe-jump/hook.curlrc"; [ -r "$f" ] && curl -sf --connect-timeout 1 -m 86400 -K "$f" -H "X-VJ-Pane: $TMUX_PANE" --data-binary @-; exit 0"""
EVENTS = [("SessionStart", "startup|resume|clear|fork"), ("UserPromptSubmit", None), ("PreToolUse", None),
          ("PermissionRequest", None), ("PostToolUse", None), ("Notification", None), ("Stop", None), ("SessionEnd", None),
          ("PreCompact", None), ("PostCompact", None), ("StopFailure", None)]
FOREIGN = {
    "SessionStart": {"matcher": "startup", "hooks": [{"type": "command", "command": "/opt/tools/hello.sh --start"}]},
    "PreToolUse": {"matcher": "Bash", "hooks": [{"type": "command", "command": "/opt/tools/audit.sh"}]},
    "Stop": {"hooks": [{"type": "command", "command": "/opt/tools/done.sh", "timeout": 10}]},
}


def stringify(o):
    return json.dumps(o, indent=2, ensure_ascii=False) + "\n"


def apple(o):
    return json.dumps(o, indent=2, separators=(",", " : "), sort_keys=True, ensure_ascii=False).replace("/", "\\/") + "\n"


def desired(n, m):
    g = {"matcher": m} if m else {}
    held = n == "PermissionRequest"
    g["hooks"] = [{"type": "command", "command": PERMISSION_CMD if held else CMD, "timeout": 86400 if held else 5}]
    return g


def ours(h):
    return MARK in h.get("command", "")


def load(p):
    return json.load(open(p))


def put(p, text):
    open(p, "w").write(text)


cmd, path = sys.argv[1], sys.argv[2]
if cmd == "mk-apple":
    put(path, apple({"model": "opus", "env": {"DIR": "/srv/app"}, "hooks": {k: [v] for k, v in FOREIGN.items()}}))
elif cmd == "mk-string":
    put(path, stringify({"theme": "dark", "hooks": {k: [v] for k, v in FOREIGN.items()}, "model": "opus"}))
elif cmd == "mk-stale":
    stale = {"matcher": "startup|resume", "hooks": [{"type": "command", "command": "echo " + MARK + " old", "timeout": 9}]}
    mixed = {"hooks": [{"type": "command", "command": "/opt/tools/done.sh"},
                       {"type": "command", "command": "echo " + MARK, "timeout": 1}]}
    put(path, stringify({"hooks": {
        "SessionStart": [FOREIGN["SessionStart"], stale, stale],
        "Stop": [mixed, stale],
        "Notification": [stale]}}))
elif cmd == "mk-v5":
    old = r"""f="$HOME/.config/vibe-jump/hook.curlrc"; [ -r "$f" ] && curl -sf --connect-timeout 1 -m 3 -K "$f" -H "X-VJ-Pane: $TMUX_PANE" --data-binary @- -o /dev/null; exit 0"""
    g = lambda m: dict(({"matcher": m} if m else {}), hooks=[{"type": "command", "command": old, "timeout": 5}])
    put(path, stringify({"hooks": {n: [g(m)] for n, m in EVENTS}}))
elif cmd == "resort":
    put(path, apple(load(path)))
elif cmd == "style":
    o, raw = load(path), open(path).read()
    print("apple" if raw == apple(o) else "string" if raw == stringify(o) else "other")
elif cmd == "stats":
    o = load(path)
    ev = o.get("hooks", {})
    hooks = [h for gs in ev.values() for g in gs for h in g["hooks"]]
    mine = [h for h in hooks if ours(h)]
    exact = sum(1 for n, m in EVENTS
                if [g for g in ev.get(n, []) if any(ours(h) for h in g["hooks"])] == [desired(n, m)])
    print("ours=%d current=%d exact=%d foreign=%d" % (
        len(mine), sum(1 for n, m in EVENTS for g in ev.get(n, []) if g == desired(n, m)), exact, len(hooks) - len(mine)))
elif cmd == "foreign":
    ev = load(path)["hooks"]
    print("yes" if all(ev[n][0] == g for n, g in FOREIGN.items()) else "no")
VJ_FX
has() { local o=$1; shift; local n; for n in "$@"; do [[ "$o" == *"$n"* ]] || return 1; done; }
fx() { "$PY" -I "$T/fx.py" "$@"; }

newhome() { homes+=1; REPLY="$T/home$homes"; mkdir -p "$REPLY"; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
fmode() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1"; }

# run_setup <home> [args]: sets OUT and RC
run_setup() {
  local h=$1; shift
  OUT="$(PATH="$T/pybin:$PATH" HOME="$h" TMUX_TMPDIR="$T/tmuxtmp" sh -s -- "$@" < "$SETUP" 2>&1)"; RC=$?
}
backups() { local -a b; b=( $1/.claude/settings.json.vibejump-*.bak(N) ); REPLY=${#b}; }

# 1. fresh HOME
newhome; h=$REPLY
run_setup $h
assert "1 fresh install reports hooks=changed" has "$OUT" "VJ_SETUP_OK version=6 tmux=" "hooks=changed"
S="$h/.claude/settings.json"
assert "1 settings.json is 0600" [ "$(fmode $S)" = 600 ]
assert "1 11 of our groups, all exact" [ "$(fx stats $S)" = "ours=11 current=11 exact=11 foreign=0" ]
assert "1 version file written" [ "$(<$h/.config/vibe-jump/version)" = 6 ]
sum1=$(sha $S)
run_setup $h
assert "1 second run reports hooks=unchanged" has "$OUT" "hooks=unchanged"
assert "1 settings.json bytes identical" [ "$(sha $S)" = "$sum1" ]
backups $h; assert "1 no backup appeared" [ $REPLY -eq 0 ]

# 2. apple-style fixture
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-apple $S; orig2=$(sha $S)
run_setup $h
assert "2 install changed" has "$OUT" "hooks=changed"
assert "2 still apple style" [ "$(fx style $S)" = apple ]
assert "2 foreign groups unchanged and first" [ "$(fx foreign $S)" = yes ]
assert "2 ours present" [ "$(fx stats $S)" = "ours=11 current=11 exact=11 foreign=3" ]
backups $h; assert "2 one backup" [ $REPLY -eq 1 ]
bk=( $h/.claude/settings.json.vibejump-*.bak ); assert "2 backup holds original bytes" [ "$(sha $bk[1])" = "$orig2" ]
run_setup $h --uninstall-hooks
assert "2 uninstall reports changed" [ "$OUT" = "VJ_UNINSTALL_OK hooks=changed" ]
assert "2 uninstall restores original bytes" [ "$(sha $S)" = "$orig2" ]

# 3. stringify-style fixture
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-string $S; orig3=$(sha $S)
run_setup $h
assert "3 install changed" has "$OUT" "hooks=changed"
assert "3 still stringify style" [ "$(fx style $S)" = string ]
assert "3 foreign groups unchanged and first" [ "$(fx foreign $S)" = yes ]
assert "3 unrelated top-level key kept first" [ "$("$PY" -I -c 'import json,sys; print(list(json.load(open(sys.argv[1])))[0])' $S)" = theme ]
backups $h; assert "3 one backup" [ $REPLY -eq 1 ]
bk=( $h/.claude/settings.json.vibejump-*.bak ); assert "3 backup holds original bytes" [ "$(sha $bk[1])" = "$orig3" ]
run_setup $h --uninstall-hooks
assert "3 uninstall restores original bytes" [ "$(sha $S)" = "$orig3" ]

# 4. stale entry plus duplicate
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-stale $S
run_setup $h
assert "4 install changed" has "$OUT" "hooks=changed"
assert "4 exactly 11 of ours, all current" [ "$(fx stats $S)" = "ours=11 current=11 exact=11 foreign=2" ]

# 4b. a v5 install (every command discards the reply) is upgraded in place
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-v5 $S
run_setup $h
assert "4b v5 install is rewritten" has "$OUT" "hooks=changed"
assert "4b all 11 now exact, PermissionRequest passes the reply through" [ "$(fx stats $S)" = "ours=11 current=11 exact=11 foreign=0" ]
run_setup $h
assert "4b second run reports hooks=unchanged" has "$OUT" "hooks=unchanged"

# 5. apple style re-sorted the way Vibe Island writes it
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-apple $S
run_setup $h
fx resort $S; sum5=$(sha $S); backups $h; nb=$REPLY
run_setup $h
assert "5 re-run reports unchanged" has "$OUT" "hooks=unchanged"
assert "5 nothing written" [ "$(sha $S)" = "$sum5" ]
backups $h; assert "5 no new backup" [ $REPLY -eq $nb ]

# 6. symlinked settings.json
newhome; h=$REPLY; mkdir -p $h/.claude $h/real; S="$h/.claude/settings.json"
fx mk-string $h/real/settings-real.json
ln -s ../real/settings-real.json $S
run_setup $h
assert "6 link is still a link" [ -L $S ]
assert "6 target got the hooks" [ "$(fx stats $h/real/settings-real.json)" = "ours=11 current=11 exact=11 foreign=3" ]
backups $h; assert "6 backup sits next to the target, not in .claude" [ $REPLY -eq 0 -a -n "$(print -l $h/real/settings-real.json.vibejump-*.bak(N))" ]

# 7. malformed JSON
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
print -rn -- '{ "hooks": [oops' > $S; orig7=$(sha $S)
run_setup $h
assert "7 reports VJ_SETUP_FAIL" has "$OUT" "VJ_SETUP_FAIL hooks: "
assert "7 exits non-zero" [ $RC -ne 0 ]
assert "7 settings bytes unchanged" [ "$(sha $S)" = "$orig7" ]
assert "7 no version file" [ ! -e $h/.config/vibe-jump/version ]
backups $h; assert "7 no backup" [ $REPLY -eq 0 ]

# 8. --uninstall-hooks touches only hooks and hook.curlrc
newhome; h=$REPLY; S="$h/.claude/settings.json"
run_setup $h
print -r -- 'url = "x"' > $h/.config/vibe-jump/hook.curlrc
rc_sum=$(sha $h/.bashrc); tm_sum=$(sha $h/.tmux.conf)
run_setup $h --uninstall-hooks
assert "8 prints VJ_UNINSTALL_OK" [ "$OUT" = "VJ_UNINSTALL_OK hooks=changed" ]
assert "8 hook.curlrc removed" [ ! -e $h/.config/vibe-jump/hook.curlrc ]
assert "8 .bashrc untouched" [ "$(sha $h/.bashrc)" = "$rc_sum" ]
assert "8 .tmux.conf untouched" [ "$(sha $h/.tmux.conf)" = "$tm_sum" ]
assert "8 version file kept" [ "$(<$h/.config/vibe-jump/version)" = 6 ]
assert "8 no hooks left" [ "$("$PY" -I -c 'import json,sys; print(json.load(open(sys.argv[1])))' $S)" = "{}" ]
run_setup $h --uninstall-hooks
assert "8 second uninstall unchanged" [ "$OUT" = "VJ_UNINSTALL_OK hooks=unchanged" ]

# 9. no python3
newhome; h=$REPLY
mkdir -p $T/nopy
for tool in awk grep cat cp tail mkdir rm tr cut; do ln -sf "$(command -v $tool)" $T/nopy/$tool; done
OUT="$(PATH="$T/nopy" HOME="$h" TMUX_TMPDIR="$T/tmuxtmp" /bin/sh -s -- < "$SETUP" 2>&1)"; RC=$?
assert "9 skipped-no-python3 and setup finishes" [ $RC -eq 0 -a "$OUT" = "VJ_SETUP_OK version=6 tmux=no curl=no hooks=skipped-no-python3" ]
assert "9 version file written, no settings.json" [ -e $h/.config/vibe-jump/version -a ! -e $h/.claude/settings.json ]

# 10. tunnel VM-side command
mkdir -p $T/tunhome/.config/vibe-jump
print -r -- user@192.0.2.10 > $T/tunhome/.config/vibe-jump/hosts
line="$(VIBE_JUMP_DRYRUN=1 VIBE_JUMP_LOG=$T/vj.log HOME=$T/tunhome "$ENGINE" --tunnel user@192.0.2.10 5001)"
argv=( ${(Q)${(z)line}} )
rcmd="$argv[-1]"
assert "10 dry run prints the exec sh -c command" has "$rcmd" "exec sh -c '" "exit 0'"

wait_for() { local i; for (( i=0; i<200; i++ )); do eval "$1" && return 0; sleep 0.025; done; return 1; }
reap() {   # <pid>: sets TRC to its exit status, or 999 after a 5s deadline
  local pid=$1
  wait_for "! kill -0 $pid 2>/dev/null" || { kill $pid 2>/dev/null; TRC=999; wait $pid 2>/dev/null; return; }
  wait $pid; TRC=$?
}
# start_inst <home> <fifo>: sets PID (the instance reads its stdin from the fifo)
# zsh leaves its {fd} writers open in forked children, which would defer another instance's EOF,
# so the child shell closes fds 10-19 before it runs the command.
start_inst() {
  mkfifo "$2"
  HOME="$1" sh -c 'exec 10>&- 11>&- 12>&- 13>&- 14>&- 15>&- 16>&- 17>&- 18>&- 19>&-; eval "$1"' vj "$rcmd" < "$2" &
  PID=$!; bgpids+=$PID
}
tok1=$(printf 'a1%.0s' {1..32}); tok2=$(printf 'b2%.0s' {1..32})

# 10a. valid line, then EOF
newhome; ha=$REPLY; cfg="$ha/.config/vibe-jump/hook.curlrc"
start_inst $ha $T/fa; pa=$PID; exec {fa}> $T/fa
print -u $fa -r -- "40111 $tok1"
assert "10 config appears after the line" wait_for "[ -f $cfg ]"
assert "10 config is 0600" [ "$(fmode $cfg)" = 600 ]
assert "10 config url line has the VM port" [ "$(head -1 $cfg)" = 'url = "http://127.0.0.1:40111/hook"' ]
assert "10 config carries the token" grep -qF "Bearer $tok1" $cfg
exec {fa}>&-; reap $pa
assert "10 exits 0 on EOF" [ $TRC -eq 0 ]
assert "10 config removed after stdin closes" [ ! -e $cfg ]

# 10b. non-hex token
newhome; hb=$REPLY
start_inst $hb $T/fb; pb=$PID; exec {fb}> $T/fb
print -u $fb -r -- "40111 NOTHEX"
reap $pb; exec {fb}>&-
assert "10 bad token exits 2" [ $TRC -eq 2 ]
assert "10 bad token writes nothing" [ ! -e $hb/.config/vibe-jump/hook.curlrc ]

# 10c. stdin closed before any line
newhome; hc=$REPLY
start_inst $hc $T/fc; pc=$PID; exec {fc}> $T/fc; exec {fc}>&-
reap $pc
assert "10 EOF before any line exits 0" [ $TRC -eq 0 ]
assert "10 EOF before any line writes nothing" [ ! -e $hc/.config/vibe-jump/hook.curlrc ]

# 10d. a newer instance owns the file
newhome; hd=$REPLY; cfg="$hd/.config/vibe-jump/hook.curlrc"
start_inst $hd $T/fd1; p1=$PID; exec {f1}> $T/fd1
print -u $f1 -r -- "40111 $tok1"
wait_for "grep -q 40111 $cfg 2>/dev/null"
start_inst $hd $T/fd2; p2=$PID; exec {f2}> $T/fd2
print -u $f2 -r -- "40222 $tok2"
assert "10 second instance overwrote the file" wait_for "grep -q 40222 $cfg 2>/dev/null"
exec {f1}>&-; reap $p1
assert "10 first exit leaves the newer config" [ $TRC -eq 0 -a -f $cfg ]
assert "10 and it is still the newer config" grep -q 40222 $cfg
exec {f2}>&-; reap $p2
assert "10 last exit removes it" [ ! -e $cfg ]

if (( fails )); then print "$fails FAILED"; exit 1; fi
print "ALL PASSED"
