#!/bin/zsh
# Tests for remote-setup.sh (v8: hooks and statusLine steps) and the --tunnel script that runs on the Remote Machine. Temp dirs only:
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

# Service-manager shims: the bridge step must be testable with no real systemd, linger, or crontab.
mkdir -p "$T/bin"
export VJ_TEST_T="$T"
cat > "$T/bin/systemctl" <<'SHIM'
#!/bin/sh
printf '%s\n' "$*" >> "$VJ_TEST_T/systemctl.log"
case "$*" in
  *"--user show-environment"*) [ "${VJ_TEST_NO_SYSTEMD:-0}" = 1 ] && exit 1 ;;
esac
exit 0
SHIM
cat > "$T/bin/loginctl" <<'SHIM'
#!/bin/sh
printf '%s\n' "$*" >> "$VJ_TEST_T/loginctl.log"
case "$1" in show-user) echo "Linger=${VJ_TEST_LINGER:-no}" ;; esac
exit 0
SHIM
cat > "$T/bin/crontab" <<'SHIM'
#!/bin/sh
printf '%s\n' "$*" >> "$VJ_TEST_T/crontab.log"
case "$1" in
  -l) [ -f "$VJ_TEST_T/crontab.txt" ] && { cat "$VJ_TEST_T/crontab.txt"; exit 0; }; exit 1 ;;
  -) cat > "$VJ_TEST_T/crontab.txt" ;;
esac
exit 0
SHIM
chmod +x "$T/bin/systemctl" "$T/bin/loginctl" "$T/bin/crontab"

BRIDGE_SRC="$ROOT/app/Bridge"
BRIDGE_PYZ="$T/vj-bridge.pyz"
( cd "$BRIDGE_SRC" && if [[ -f creature-B-ember.mp4 ]]; then
    zip -q -X "$BRIDGE_PYZ" *.py creature-B-ember.mp4
  else
    zip -q -X "$BRIDGE_PYZ" *.py
  fi ) || { print "FAIL cannot build the bridge pyz"; exit 1; }
BRIDGE_PYZ_B64="$(base64 < "$BRIDGE_PYZ" | tr -d '\r\n')"
BRIDGE_CTL_B64="$(base64 < "$BRIDGE_SRC/vj-bridge-ctl" | tr -d '\r\n')"

cat > "$T/fx.py" <<'VJ_FX'
import json, sys

MARK = "vibe-jump/hook.curlrc"
CMD = r"""f="$HOME/.config/vibe-jump/hook.curlrc"; [ -r "$f" ] && curl -sf --connect-timeout 1 -m 3 -K "$f" -H "X-VJ-Pane: $TMUX_PANE" --data-binary @- -o /dev/null; exit 0"""
PERMISSION_CMD = r"""f="$HOME/.config/vibe-jump/hook.curlrc"; [ -r "$f" ] && curl -sf --connect-timeout 1 -m 86400 -K "$f" -H "X-VJ-Pane: $TMUX_PANE" --data-binary @-; exit 0"""
BRIDGE_MARK = "vibe-jump/bridge/"
BRIDGE_CMD = r"""f="$HOME/.config/vibe-jump/bridge/vj-bridge-ctl"; if [ -x "$f" ]; then exec "$f" hook; fi; cat >/dev/null; exit 0"""
EVENTS = [("SessionStart", "startup|resume|clear|fork"), ("UserPromptSubmit", None), ("PreToolUse", None),
          ("PermissionRequest", None), ("PostToolUse", None), ("Notification", None), ("Stop", None), ("SessionEnd", None),
          ("PreCompact", None), ("PostCompact", None), ("StopFailure", None), ("SubagentStart", None),
          ("SubagentStop", None), ("TaskCreated", None), ("TaskCompleted", None)]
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


def bours(h):
    return BRIDGE_MARK in h.get("command", "")


def bdesired(n, m):
    g = {"matcher": m} if m else {}
    g["hooks"] = [{"type": "command", "command": BRIDGE_CMD, "timeout": 5}]
    return g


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
    foreign = sum(1 for h in hooks if not ours(h) and not bours(h))
    print("ours=%d current=%d exact=%d foreign=%d" % (
        len(mine), sum(1 for n, m in EVENTS for g in ev.get(n, []) if g == desired(n, m)), exact, foreign))
elif cmd == "bstats":
    o = load(path)
    ev = o.get("hooks", {})
    hooks = [h for gs in ev.values() for g in gs for h in g["hooks"]]
    mine = [h for h in hooks if bours(h)]
    exact = sum(1 for n, m in EVENTS
                if [g for g in ev.get(n, []) if any(bours(h) for h in g["hooks"])] == [bdesired(n, m)])
    print("bridge=%d current=%d exact=%d" % (
        len(mine), sum(1 for n, m in EVENTS for g in ev.get(n, []) if g == bdesired(n, m)), exact))
elif cmd == "bcmd":
    ev = load(path).get("hooks", {})
    gs = [g for g in ev.get(sys.argv[3], []) if any(bours(h) for h in g.get("hooks", []))]
    print(json.dumps(gs[0]) if gs else "None")
elif cmd == "mk-sl":
    put(path, stringify({"model": "opus", "statusLine": {"type": "command", "command": "/opt/vi/bridge --flag", "padding": 2, "refreshInterval": 5}}))
elif cmd == "mk-full":
    put(path, stringify({"model": "opus", "hooks": {k: [v] for k, v in FOREIGN.items()},
                         "statusLine": {"type": "command", "command": "/opt/vi/bridge --flag", "padding": 2}}))
elif cmd == "mk-nosl":
    put(path, stringify({"model": "opus"}))
elif cmd == "mk-slweird":
    put(path, stringify({"model": "opus", "statusLine": {"type": "static", "text": "hi"}}))
elif cmd == "mk-slnum":
    put(path, stringify({"statusLine": {"type": "command", "command": 5}}))
elif cmd == "set-cmd":
    o = load(path)
    o["statusLine"]["command"] = sys.argv[3]
    put(path, stringify(o))
elif cmd == "sl-get":
    print(json.dumps(load(path).get("statusLine", "ABSENT"), sort_keys=True))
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
  OUT="$( {
    print -r -- "VJ_BRIDGE_PYZ_B64='$BRIDGE_PYZ_B64'"
    print -r -- "VJ_BRIDGE_CTL_B64='$BRIDGE_CTL_B64'"
    [[ -n "${BRIDGE_ENV_TEXT:-}" ]] && print -r -- "VJ_BRIDGE_ENV_B64='$(print -rn -- "$BRIDGE_ENV_TEXT" | base64 | tr -d '\r\n')'"
    cat "$SETUP"
  } | PATH="$T/bin:$T/pybin:$PATH" HOME="$h" TMUX_TMPDIR="$T/tmuxtmp" sh -s -- "$@" 2>&1 )"; RC=$?
}
backups() { local -a b; b=( $1/.claude/settings.json.vibejump-*.bak(N) ); REPLY=${#b}; }

# 1. fresh HOME
newhome; h=$REPLY
run_setup $h
assert "1 fresh install reports hooks=changed" has "$OUT" "VJ_SETUP_OK version=37 tmux=" "hooks=changed" "statusline=changed"
S="$h/.claude/settings.json"
assert "1 settings.json is 0600" [ "$(fmode $S)" = 600 ]
assert "1 15 of our groups, all exact" [ "$(fx stats $S)" = "ours=15 current=15 exact=15 foreign=0" ]
assert "1 version file written" [ "$(<$h/.config/vibe-jump/version)" = 37 ]
A="$h/.config/vibe-jump/answer.py"
assert "1 answer.py installed 0600" [ "$(fmode $A)" = 600 ]
assert "1 answer.py compiles" "$PY" -I -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$A"
assert "1 answer.py refuses a bad pane before reading stdin" [ "$(print -r -- x | "$PY" -I "$A" '%3;id' yes | "$PY" -I -c 'import json,sys; print(json.load(sys.stdin)["ok"])')" = False ]
assert "1 answer.py --check with no tmux pane reports no dialog" [ "$(print -r -- 'ls' | PATH="$T/bin:$T/pybin:$PATH" TMUX_TMPDIR="$T/tmuxtmp" "$PY" -I "$A" %999 --check)" = '{"dialog": false, "screen": null}' ]
captures() {   # <answer.py>: replays the real Claude 2.1.345 captures, printing only the ones that fail
  local out
  out="$("$PY" -I "$ROOT/app/Tests/answer-fixtures.py" "$1" "$ROOT/app/Tests/fixtures/claude-2.1.345")" && return 0
  print -r -- "$out" | grep -v '^ok '
  return 1
}
assert "1 answer.py reads every real Claude 2.1.345 capture: probe, cursor, ticks, typed text, review" captures "$A"
assert "1 15 bridge groups, all exact" [ "$(fx bstats $S)" = "bridge=15 current=15 exact=15" ]
bp=$(fx bcmd $S PermissionRequest)
assert "1 PermissionRequest bridge group times out at 5" [ "$("$PY" -I -c 'import json,sys; print(json.loads(sys.argv[1])["hooks"][0]["timeout"])' "$bp")" = 5 ]
assert "1 PermissionRequest bridge command runs vj-bridge-ctl hook" has "$bp" "vj-bridge-ctl" "hook"
assert "1 panel PermissionRequest group still times out at 86400" [ "$("$PY" -I -c 'import json,sys; gs=json.load(open(sys.argv[1]))["hooks"]["PermissionRequest"]; print([g["hooks"][0]["timeout"] for g in gs if "hook.curlrc" in g["hooks"][0]["command"]][0])' $S)" = 86400 ]
sum1=$(sha $S); backups $h; nb1=$REPLY
run_setup $h
assert "1 second run reports hooks=unchanged" has "$OUT" "hooks=unchanged"
assert "1 settings.json bytes identical" [ "$(sha $S)" = "$sum1" ]
assert "1 second run reports statusline=unchanged" has "$OUT" "statusline=unchanged"
backups $h; assert "1 second run wrote no new backup" [ $REPLY -eq $nb1 ]
assert "1 second run leaves bridge groups exact" [ "$(fx bstats $S)" = "bridge=15 current=15 exact=15" ]

# 2. apple-style fixture
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-apple $S; orig2=$(sha $S)
run_setup $h
assert "2 install changed" has "$OUT" "hooks=changed"
assert "2 still apple style" [ "$(fx style $S)" = apple ]
assert "2 foreign groups unchanged and first" [ "$(fx foreign $S)" = yes ]
assert "2 ours present" [ "$(fx stats $S)" = "ours=15 current=15 exact=15 foreign=3" ]
backups $h; assert "2 two backups (hooks step, then statusline step)" [ $REPLY -eq 2 ]
bk=( $h/.claude/settings.json.vibejump-*.bak ); assert "2 one backup holds original bytes" [ "$(sha $bk[1])" = "$orig2" -o "$(sha $bk[2])" = "$orig2" ]
run_setup $h --uninstall-hooks
assert "2 uninstall reports changed" [ "$OUT" = "VJ_UNINSTALL_OK hooks=changed statusline=changed" ]
assert "2 uninstall restores original bytes" [ "$(sha $S)" = "$orig2" ]

# 3. stringify-style fixture
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-string $S; orig3=$(sha $S)
run_setup $h
assert "3 install changed" has "$OUT" "hooks=changed"
assert "3 still stringify style" [ "$(fx style $S)" = string ]
assert "3 foreign groups unchanged and first" [ "$(fx foreign $S)" = yes ]
assert "3 unrelated top-level key kept first" [ "$("$PY" -I -c 'import json,sys; print(list(json.load(open(sys.argv[1])))[0])' $S)" = theme ]
backups $h; assert "3 two backups (hooks step, then statusline step)" [ $REPLY -eq 2 ]
bk=( $h/.claude/settings.json.vibejump-*.bak ); assert "3 one backup holds original bytes" [ "$(sha $bk[1])" = "$orig3" -o "$(sha $bk[2])" = "$orig3" ]
run_setup $h --uninstall-hooks
assert "3 uninstall restores original bytes" [ "$(sha $S)" = "$orig3" ]

# 4. stale entry plus duplicate
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-stale $S
run_setup $h
assert "4 install changed" has "$OUT" "hooks=changed"
assert "4 exactly 15 of ours, all current" [ "$(fx stats $S)" = "ours=15 current=15 exact=15 foreign=2" ]

# 4b. a v5 install (every command discards the reply) is upgraded in place
newhome; h=$REPLY; mkdir -p $h/.claude; S="$h/.claude/settings.json"
fx mk-v5 $S
run_setup $h
assert "4b v5 install is rewritten" has "$OUT" "hooks=changed"
assert "4b all 15 now exact, PermissionRequest passes the reply through" [ "$(fx stats $S)" = "ours=15 current=15 exact=15 foreign=0" ]
assert "4b all 15 bridge groups exact" [ "$(fx bstats $S)" = "bridge=15 current=15 exact=15" ]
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
assert "6 target got the hooks" [ "$(fx stats $h/real/settings-real.json)" = "ours=15 current=15 exact=15 foreign=3" ]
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
assert "8 prints VJ_UNINSTALL_OK" [ "$OUT" = "VJ_UNINSTALL_OK hooks=changed statusline=changed" ]
assert "8 statusline files removed" [ ! -e $h/.config/vibe-jump/statusline.sh -a ! -e $h/.config/vibe-jump/statusline.py -a ! -e $h/.config/vibe-jump/statusline.next ]
assert "8 hook.curlrc removed" [ ! -e $h/.config/vibe-jump/hook.curlrc ]
assert "8 .bashrc untouched" [ "$(sha $h/.bashrc)" = "$rc_sum" ]
assert "8 .tmux.conf untouched" [ "$(sha $h/.tmux.conf)" = "$tm_sum" ]
assert "8 version file kept" [ "$(<$h/.config/vibe-jump/version)" = 37 ]
assert "8 no hooks left" [ "$("$PY" -I -c 'import json,sys; print(json.load(open(sys.argv[1])))' $S)" = "{}" ]
assert "8 no bridge groups left" [ "$(fx bstats $S)" = "bridge=0 current=0 exact=0" ]
run_setup $h --uninstall-hooks
assert "8 second uninstall unchanged" [ "$OUT" = "VJ_UNINSTALL_OK hooks=unchanged statusline=skipped-no-helper" ]

# 9. no python3
newhome; h=$REPLY
mkdir -p $T/nopy
for tool in awk grep cat cp tail mkdir rm tr cut; do ln -sf "$(command -v $tool)" $T/nopy/$tool; done
OUT="$(PATH="$T/nopy" HOME="$h" TMUX_TMPDIR="$T/tmuxtmp" /bin/sh -s -- < "$SETUP" 2>&1)"; RC=$?
assert "9 skipped-no-python3 and setup finishes" [ $RC -eq 0 -a "$OUT" = "VJ_SETUP_OK version=37 tmux=no curl=no hooks=skipped-no-python3 statusline=skipped-no-python3 bridge=skipped-no-python3" ]
assert "9 version file written, no settings.json" [ -e $h/.config/vibe-jump/version -a ! -e $h/.claude/settings.json ]

# 10. tunnel command run on the Remote Machine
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
  HOME="$1" PATH="$T/pybin:$PATH" sh -c 'exec 10>&- 11>&- 12>&- 13>&- 14>&- 15>&- 16>&- 17>&- 18>&- 19>&-; eval "$1"' vj "$rcmd" < "$2" &
  PID=$!; bgpids+=$PID
}
tok1=$(printf 'a1%.0s' {1..32}); tok2=$(printf 'b2%.0s' {1..32})

# 10a. valid line, then EOF
newhome; ha=$REPLY; cfg="$ha/.config/vibe-jump/hook.curlrc"
start_inst $ha $T/fa; pa=$PID; exec {fa}> $T/fa
print -u $fa -r -- "40111 $tok1"
assert "10 config appears after the line" wait_for "[ -f $cfg ]"
assert "10 config is 0600" [ "$(fmode $cfg)" = 600 ]
assert "10 config url line has the Remote Machine port" [ "$(head -1 $cfg)" = 'url = "http://127.0.0.1:40111/hook"' ]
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

# 11. setup writes the wrapper files and reports statusline=
newhome; h=$REPLY; d=$h/.config/vibe-jump; S=$h/.claude/settings.json
run_setup $h
assert "11 setup output ends with hooks and statusline fields" [ "${OUT##*hooks=changed }" = "statusline=changed bridge=systemd" ]
assert "11 config dir is 0700" [ "$(fmode $d)" = 700 ]
assert "11 wrapper is executable and helper is readable" [ "$(fmode $d/statusline.sh)" = 755 -a "$(fmode $d/statusline.py)" = 644 ]
assert "11 absent statusLine was added with our command" [ "$(fx sl-get $S)" = "{\"command\": \"sh \\\"$d/statusline.sh\\\"\", \"type\": \"command\"}" ]
assert "11 next is empty" [ -e $d/statusline.next -a ! -s $d/statusline.next ]
mkdir -p $T/sl; cp $d/statusline.sh $d/statusline.py $T/sl/

# slhome: a temp HOME holding the wrapper files and no settings.json; slrun <verb> sets OUT and RC
slhome() { newhome; h=$REPLY; d=$h/.config/vibe-jump; S=$h/.claude/settings.json; N=$d/statusline.next
  mkdir -p $h/.claude $d; cp $T/sl/statusline.sh $T/sl/statusline.py $d/; }
slrun() { OUT="$(HOME=$h "$PY" -I $d/statusline.py $1 2>&1 </dev/null)"; RC=$?; }

# 12. install wraps a foreign command
slhome; fx mk-sl $S; orig12=$(sha $S)
slrun install
assert "12 install reports changed" [ "$OUT" = changed -a $RC -eq 0 ]
assert "12 command is ours with an absolute path" [ "$("$PY" -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["statusLine"]["command"])' $S)" = "sh \"$d/statusline.sh\"" ]
assert "12 next holds the foreign command exactly" [ "$(cat $N; echo x)" = "/opt/vi/bridge --flagx" ]
assert "12 padding and refreshInterval kept" [ "$("$PY" -I -c 'import json,sys; o=json.load(open(sys.argv[1])); print(o["statusLine"]["padding"], o["statusLine"]["refreshInterval"], o["statusLine"]["type"], o["model"])' $S)" = "2 5 command opus" ]
backups $h; nb12=$REPLY
assert "12 one backup holds the original" [ $nb12 -eq 1 -a "$(sha $(print -l $h/.claude/settings.json.vibejump-*.bak))" = "$orig12" ]
sum12=$(sha $S)
slrun install
assert "12 second install is unchanged" [ "$OUT" = unchanged ]
assert "12 second install wrote nothing and no backup" [ "$(sha $S)" = "$sum12" ]
backups $h; assert "12 no new backup" [ $REPLY -eq $nb12 ]
slrun ensure
assert "12 ensure is unchanged too" [ "$OUT" = unchanged ]

# 13. Vibe Island rewrites the command, ensure re-wraps; our own command never lands in next
fx set-cmd $S "/opt/vi/bridge2 --new"
slrun ensure
assert "13 ensure re-wraps" [ "$OUT" = changed ]
assert "13 next updated to the rewritten command" [ "$(cat $N; echo x)" = "/opt/vi/bridge2 --newx" ]
assert "13 padding survives the rewrite" [ "$("$PY" -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["statusLine"]["padding"])' $S)" = 2 ]
fx set-cmd $S "sh \"/other/.config/vibe-jump/statusline.sh\""
slrun ensure
assert "13 a command with our marker is left alone" [ "$OUT" = unchanged ]
assert "13 next never holds the marker" [ "$(grep -c 'vibe-jump/statusline.sh' $N)" = 0 ]
assert "13 next still the last foreign command" [ "$(cat $N)" = "/opt/vi/bridge2 --new" ]

# 14. uninstall restores the exact original bytes
slhome; fx mk-sl $S; orig14=$(sha $S)
slrun install; slrun uninstall
assert "14 uninstall reports changed" [ "$OUT" = changed ]
assert "14 settings.json is byte-identical to the original" [ "$(sha $S)" = "$orig14" ]
assert "14 next removed" [ ! -e $N ]
slrun uninstall
assert "14 second uninstall is unchanged" [ "$OUT" = unchanged ]

# 15. absent statusLine: added, then removed
slhome; fx mk-nosl $S; orig15=$(sha $S)
slrun install
assert "15 statusLine added" [ "$OUT" = changed -a "$(fx sl-get $S)" = "{\"command\": \"sh \\\"$d/statusline.sh\\\"\", \"type\": \"command\"}" ]
assert "15 next is empty" [ -e $N -a ! -s $N ]
slrun uninstall
assert "15 uninstall removes the key and restores the bytes" [ "$(fx sl-get $S)" = '"ABSENT"' -a "$(sha $S)" = "$orig15" ]

# 16. unsupported shapes are left untouched
slhome; fx mk-slweird $S; orig16=$(sha $S)
slrun install
assert "16 non-command type is skipped-unsupported" [ "$OUT" = skipped-unsupported -a $RC -eq 0 ]
assert "16 file untouched, no backup, no next" [ "$(sha $S)" = "$orig16" -a ! -e $N ]
backups $h; assert "16 no backup" [ $REPLY -eq 0 ]
slhome; fx mk-slnum $S; orig16=$(sha $S)
slrun ensure
assert "16 non-string command is skipped-unsupported" [ "$OUT" = skipped-unsupported -a "$(sha $S)" = "$orig16" ]

# 17. the wrapper: pass-through plus one POST to a local listener
cat > $T/listen.py <<'VJ_LISTEN'
import http.server, sys

portfile, out = sys.argv[1], sys.argv[2]


class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        open(out + ".body", "wb").write(body)
        open(out + ".hdr", "w").write(str(self.headers))
        open(out + ".count", "a").write("x")
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *a):
        pass


srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(srv.server_address[1]))
srv.serve_forever()
VJ_LISTEN
slhome
"$PY" -I $T/listen.py $T/lport $T/lout & bgpids+=$!
wait_for "[ -s $T/lport ]"
print -r -- "url = \"http://127.0.0.1:$(<$T/lport)/hook\"
header = \"Authorization: Bearer ${(l:64::c:)}\"
header = \"Content-Type: application/json\"" > $d/hook.curlrc
print -rn -- 'sed s/a/b/' > $N
got="$(printf '{"a":1}' | HOME=$h sh $d/statusline.sh)"; wrc=$?
assert "17 wrapper prints the original command's output" [ "$got" = '{"b":1}' -a $wrc -eq 0 ]
assert "17 listener got the POST" wait_for "[ -s $T/lout.body ]"
sleep 0.3
assert "17 exactly one POST" [ "$(wc -c < $T/lout.count | tr -d ' ')" = 1 ]
assert "17 body is the exact stdin" [ "$(cat $T/lout.body; echo x)" = '{"a":1}x' ]
assert "17 X-VJ-Kind header is set" grep -qi '^X-VJ-Kind: statusline' $T/lout.hdr
assert "17 curlrc header is still sent" grep -qi '^Authorization: Bearer ' $T/lout.hdr

# 18. the wrapper without a curlrc, and without a next command
rm -f $d/hook.curlrc
got="$(printf '{"a":1}' | HOME=$h sh $d/statusline.sh)"; wrc=$?
assert "18 no curlrc still passes through and exits 0" [ "$got" = '{"b":1}' -a $wrc -eq 0 ]
: > $N
got="$(printf '{"a":1}' | HOME=$h sh $d/statusline.sh)"; wrc=$?
assert "18 empty next prints nothing and exits 0" [ -z "$got" -a $wrc -eq 0 ]
print -rn -- 'cat; exit 3' > $N
got="$(printf 'tail\n\n' | HOME=$h sh $d/statusline.sh)"; wrc=$?
assert "18 next's exit code is ignored" [ "$got" = tail -a $wrc -eq 0 ]
got="$(printf 'a\n\n' | HOME=$h sh $d/statusline.sh | od -An -c | tr -d ' ')"
assert "18 trailing newlines reach next unchanged" [ "$got" = 'a\n\n' ]

# 19. the tunnel remote_script re-wraps a rewritten statusLine
slhome; fx mk-sl $S
start_inst $h $T/fe; pe=$PID; exec {fe}> $T/fe
print -u $fe -r -- "40111 $tok1"
assert "19 tunnel connect wraps the foreign command" wait_for "grep -q 'vibe-jump/statusline.sh' $S"
assert "19 next holds the foreign command" [ "$(cat $N)" = "/opt/vi/bridge --flag" ]
exec {fe}>&-; reap $pe
assert "19 remote_script still exits 0" [ $TRC -eq 0 ]
fx set-cmd $S "/opt/vi/bridge3"
start_inst $h $T/ff; pf=$PID; exec {ff}> $T/ff
print -u $ff -r -- "40111 $tok1"
assert "19 reconnect re-wraps the rewritten command" wait_for "[ \"\$(cat $N)\" = /opt/vi/bridge3 ]"
assert "19 settings point at our wrapper again" grep -q 'vibe-jump/statusline.sh' $S
exec {ff}>&-; reap $pf
assert "19 config removed as before" [ ! -e $d/hook.curlrc ]
newhome; h=$REPLY; mkdir -p $h/.claude
start_inst $h $T/fg; pg=$PID; exec {fg}> $T/fg
print -u $fg -r -- "40111 $tok1"
assert "19 no helper installed is fine" wait_for "[ -f $h/.config/vibe-jump/hook.curlrc ]"
exec {fg}>&-; reap $pg
assert "19 and exits 0" [ $TRC -eq 0 ]

# 19b. the statusLine meta writer: model, effort, and usage into bridge/meta/<sid>.json
MSID=ABCDEF12-3456-7890-ABCD-EF1234567890
MBODY="{\"session_id\":\"$MSID\",\"version\":\" 2.1.337 \",\"session_name\":\" Casual greeting \",\"cwd\":\"/home/u/proj/sub\",\"workspace\":{\"current_dir\":\"/home/u/proj/sub\",\"project_dir\":\"/home/u/proj\"},\"model\":{\"display_name\":\"  Opus 4.5  \"},\"effort\":{\"level\":\"XHIGH\"},\"rate_limits\":{\"five_hour\":{\"used_percentage\":49.6,\"resets_at\":1700000000.5},\"seven_day\":{\"used_percentage\":123.4,\"resets_at\":null}}}"
MEXPECT="{\"effort\":\"xhigh\",\"five_hour\":{\"resets_at\":1700000000.5,\"used\":50},\"model\":\"Opus 4.5\",\"project_dir\":\"/home/u/proj\",\"session_id\":\"$MSID\",\"session_name\":\"Casual greeting\",\"seven_day\":{\"resets_at\":null,\"used\":100},\"version\":\"2.1.337\"}"
meta_home() { slhome; mkdir -p $d/bridge; chmod 700 $d/bridge; M=$d/bridge/meta/$MSID.json; }
mrun() { HOME=$h PATH="$T/pybin:$PATH" sh $d/statusline.sh; }
meta_home
print -rn -- "$MBODY" | mrun
assert "19b meta file written" wait_for "[ -f $M ]"
assert "19b meta file is 0600" [ "$(fmode $M)" = 600 ]
assert "19b meta dir is 0700" [ "$(fmode $d/bridge/meta)" = 700 ]
assert "19b meta JSON is exact (trimmed text, lowered effort, rounded and clamped used, project dir not cwd)" [ "$(<$M)" = "$MEXPECT" ]
msum=$(sha $M)
print -rn -- "$MBODY" | mrun
sleep 0.3
assert "19b an identical body leaves the file byte-identical" [ "$(sha $M)" = "$msum" ]
print -rn -- "${MBODY/49.6/12.0}" | mrun
assert "19b a changed body updates the file" wait_for "grep -q '\"used\":12' $M"
print -rn -- "{\"session_id\":\"$MSID\",\"session_name\":\"two\\nlines\",\"workspace\":{\"project_dir\":\"home/u/proj\"}}" | mrun
assert "19b a relative project dir and a control character in the session name are dropped" wait_for "grep -q '\"project_dir\":null,.*\"session_name\":null' $M"
meta_home
print -rn -- '{"model":{"display_name":"x"},"effort":{"level":"high"}}' | mrun
sleep 0.3
assert "19b no session_id writes nothing" [ ! -e $d/bridge/meta ]
meta_home
print -rn -- '{"session_id":"../x","model":{"display_name":"x"}}' | mrun
sleep 0.3
assert "19b an unsafe session_id writes nothing outside meta/" [ ! -e $d/bridge/meta -a ! -e $d/bridge/x.json -a ! -e $d/x.json ]

# 20. a failing statusline step does not fail setup
newhome; h=$REPLY; mkdir -p $h/.config/vibe-jump/statusline.next
run_setup $h
assert "20 setup still prints VJ_SETUP_OK" has "$OUT" "VJ_SETUP_OK version=37" "hooks=changed" "statusline=failed-"
assert "20 and exits 0" [ $RC -eq 0 ]
assert "20 reason is one token" [ "$(print -r -- "$OUT" | wc -l | tr -d ' ')" = 1 ]

tree_sum() { (cd "$1" && find . -type f -exec shasum -a 256 {} + | sort | shasum -a 256 | cut -d' ' -f1); }
# evidence <name> <before> <after>: the diff, kept when VJ_EVIDENCE_DIR is set
evidence() { [[ -n "${VJ_EVIDENCE_DIR:-}" ]] && mkdir -p "$VJ_EVIDENCE_DIR" && diff -u "$2" "$3" > "$VJ_EVIDENCE_DIR/$1.diff"; }

newhome; h=$REPLY; S=$h/.claude/settings.json; mkdir -p $h/.claude $T/orig21
print -rn -- $'# my bashrc\nexport EDITOR=vi' > $h/.bashrc
print -r -- 'alias ll="ls -l"' > $h/.zshrc
print -r -- 'set -g mouse on' > $h/.tmux.conf
fx mk-full $S
for f in .bashrc .zshrc .tmux.conf; do cp $h/$f $T/orig21/$f; done; cp $S $T/orig21/settings.json
run_setup $h
assert "21 setup ok on a HOME with every file" has "$OUT" "VJ_SETUP_OK" "hooks=changed" "statusline=changed"
print -r -- 'url = "x"' > $h/.config/vibe-jump/hook.curlrc
mkdir -p $T/inst21; for f in .bashrc .zshrc .tmux.conf; do cp $h/$f $T/inst21/$f; done; cp $S $T/inst21/settings.json
backups $h; nb21=$REPLY
run_setup $h --uninstall
assert "21 --uninstall reports every part" [ "$OUT" = "VJ_UNINSTALL_OK hooks=changed statusline=changed rc=.bashrc,.zshrc,.tmux.conf dir=removed" -a $RC -eq 0 ]
for f in .bashrc .zshrc .tmux.conf; do
  assert "21 $f has its original bytes" cmp -s $T/orig21/$f $h/$f
done
assert "21 settings.json has its original bytes" cmp -s $T/orig21/settings.json $S
assert "21 ~/.config/vibe-jump is gone" [ ! -e $h/.config/vibe-jump ]
assert "21 rc backups kept" [ -s $h/.bashrc.vibe-jump.bak -a -s $h/.zshrc.vibe-jump.bak -a -s $h/.tmux.conf.vibe-jump.bak ]
backups $h; assert "21 settings backups kept, plus one per uninstall step" [ $REPLY -eq $(( nb21 + 2 )) ]
for f in .bashrc .zshrc .tmux.conf .claude/settings.json; do
  evidence remote-${${f:t}#.}-install $T/orig21/${f:t} $T/inst21/${f:t}
  evidence remote-${${f:t}#.}-after-uninstall $T/orig21/${f:t} $h/$f
done
sum21=$(tree_sum $h)
run_setup $h --uninstall
assert "21 second --uninstall is unchanged and exits 0" [ "$OUT" = "VJ_UNINSTALL_OK hooks=unchanged statusline=unchanged rc=unchanged dir=absent" -a $RC -eq 0 ]
assert "21 second --uninstall writes nothing" [ "$(tree_sum $h)" = "$sum21" ]

newhome; h=$REPLY; S=$h/.claude/settings.json
run_setup $h
run_setup $h --uninstall
assert "22 --uninstall on a HOME that had no files" [ "$OUT" = "VJ_UNINSTALL_OK hooks=changed statusline=changed rc=.bashrc,.tmux.conf dir=removed" -a $RC -eq 0 ]
assert "22 the .tmux.conf setup created is removed" [ ! -e $h/.tmux.conf ]
assert "22 .bashrc is left empty next to its empty backup" [ -e $h/.bashrc -a ! -s $h/.bashrc -a -e $h/.bashrc.vibe-jump.bak -a ! -s $h/.bashrc.vibe-jump.bak ]
assert "22 settings.json is left as {}" [ "$(<$S)" = "{}" ]
assert "22 ~/.config/vibe-jump is gone" [ ! -e $h/.config/vibe-jump ]
sum22=$(tree_sum $h)
run_setup $h --uninstall
assert "22 second --uninstall is unchanged" [ "$OUT" = "VJ_UNINSTALL_OK hooks=unchanged statusline=unchanged rc=unchanged dir=absent" -a $RC -eq 0 -a "$(tree_sum $h)" = "$sum22" ]

newhome; h=$REPLY
run_setup $h --uninstall
assert "23 --uninstall on a HOME setup never touched changes nothing" [ "$OUT" = "VJ_UNINSTALL_OK hooks=unchanged statusline=unchanged rc=unchanged dir=absent" -a $RC -eq 0 -a -z "$(ls -A $h)" ]

newhome; h=$REPLY
print -r -- 'export A=1' > $h/.bashrc
run_setup $h
print -r -- 'export B=2' >> $h/.bashrc
run_setup $h --uninstall
assert "24 a line added after setup survives, the block goes" [ "$(<$h/.bashrc)" = $'export A=1\nexport B=2' ]

newhome; h=$REPLY; S=$h/.claude/settings.json
run_setup $h
OUT="$(PATH="$T/nopy" HOME="$h" /bin/sh -s -- --uninstall < "$SETUP" 2>&1)"; RC=$?
assert "25 without python3, hooks still in settings.json fail the uninstall" [ "$OUT" = "VJ_UNINSTALL_FAIL hooks=failed-no-python3 statusline=failed-no-python3 rc=.bashrc,.tmux.conf dir=kept" -a $RC -eq 1 ]
assert "25 and ~/.config/vibe-jump stays for the statusLine wrapper" [ -e $h/.config/vibe-jump/statusline.sh ]

# 26. bridge install with secrets: files, unit, linger, and no token on disk outside bridge.env
TOK="123456789:$(printf 'a%.0s' {1..32})"
newhome; h=$REPLY; d=$h/.config/vibe-jump; u=$h/.config/systemd/user/vj-bridge.service
: > $T/systemctl.log; : > $T/loginctl.log; : > $T/crontab.log; rm -f $T/crontab.txt
export BRIDGE_ENV_TEXT="VJ_BRIDGE_TOKEN=$TOK
VJ_BRIDGE_CHAT_ID=-1001234567890
VJ_BRIDGE_ALLOW=263847120"
run_setup $h
unset BRIDGE_ENV_TEXT
assert "26 setup reports bridge=systemd" has "$OUT" "VJ_SETUP_OK version=37" "bridge=systemd"
assert "26 bridge dir is 0700" [ "$(fmode $d/bridge)" = 700 ]
assert "26 bridge.env is 0600" [ "$(fmode $d/bridge/bridge.env)" = 600 ]
assert "26 pyz is 0600" [ "$(fmode $d/bridge/vj-bridge.pyz)" = 600 ]
assert "26 ctl is 0700" [ "$(fmode $d/bridge/vj-bridge-ctl)" = 700 -a -x "$d/bridge/vj-bridge-ctl" ]
assert "26 unit has KillMode=process" grep -qF 'KillMode=process' $u
assert "26 unit has UMask=0077" grep -qF 'UMask=0077' $u
assert "26 unit has no PrivateTmp/ProtectHome" eval '! grep -q -e PrivateTmp -e ProtectHome $u'
assert "26 linger stamp is 0600" [ "$(fmode $d/bridge/linger-by-vj)" = 600 ]
assert "26 logged enable-linger" grep -qF 'enable-linger' $T/loginctl.log
assert "26 logged systemctl enable and restart" eval 'grep -qF "enable vj-bridge.service" $T/systemctl.log && grep -qF "restart vj-bridge.service" $T/systemctl.log'
assert "26 hooks still 15 exact" [ "$(fx stats $h/.claude/settings.json)" = "ours=15 current=15 exact=15 foreign=0" ]
assert "26 token absent from stdout" [ -z "$(print -r -- "$OUT" | grep -F "$TOK")" ]
for f in $h/.claude/settings.json $h/.bashrc $h/.tmux.conf $u; do
  assert "26 token absent from ${${f:t}}" eval '! grep -qF "$TOK" "$f"'
done

# 27. uninstall after a bridge install keeps the exact result fields and tears the service down
: > $T/systemctl.log; : > $T/loginctl.log
run_setup $h --uninstall
assert "27 uninstall reports the same fields" [ "$OUT" = "VJ_UNINSTALL_OK hooks=changed statusline=changed rc=.bashrc,.tmux.conf dir=removed" ]
assert "27 bridge dir removed" [ ! -e $d/bridge ]
assert "27 unit file removed" [ ! -e $u ]
assert "27 logged disable-linger" grep -qF 'disable-linger' $T/loginctl.log

# 28. bridge-only uninstall: the service and its hooks go, the panel hooks, statusLine wrapper and version stay
newhome; h=$REPLY; d=$h/.config/vibe-jump; u=$h/.config/systemd/user/vj-bridge.service
: > $T/systemctl.log; : > $T/loginctl.log; : > $T/crontab.log; rm -f $T/crontab.txt
export BRIDGE_ENV_TEXT="VJ_BRIDGE_TOKEN=123456789:$(printf 'c%.0s' {1..32})
VJ_BRIDGE_CHAT_ID=-1001234567890
VJ_BRIDGE_ALLOW=263847120"
run_setup $h
unset BRIDGE_ENV_TEXT
assert "28 setup installs the bridge" has "$OUT" "VJ_SETUP_OK version=37" "bridge=systemd"
assert "28 setup leaves 15 panel and 15 bridge groups" eval '[[ "$(fx stats $h/.claude/settings.json)" = "ours=15 current=15 exact=15 foreign=0" && "$(fx bstats $h/.claude/settings.json)" = "bridge=15 current=15 exact=15" ]]'
: > $T/systemctl.log; : > $T/loginctl.log
run_setup $h --uninstall-bridge
assert "28 bridge uninstall reports removed and changed" [ "$OUT" = "VJ_BRIDGE_UNINSTALL_OK service=removed hooks=changed" -a $RC -eq 0 ]
assert "28 bridge dir removed" [ ! -e $d/bridge ]
assert "28 unit file removed" [ ! -e $u ]
assert "28 logged disable --now and disable-linger" eval 'grep -qF "disable --now vj-bridge.service" $T/systemctl.log && grep -qF "disable-linger" $T/loginctl.log'
assert "28 panel hooks stay exact" [ "$(fx stats $h/.claude/settings.json)" = "ours=15 current=15 exact=15 foreign=0" ]
assert "28 bridge hooks gone" [ "$(fx bstats $h/.claude/settings.json)" = "bridge=0 current=0 exact=0" ]
assert "28 statusLine wrapper and version stay" eval '[[ -f $d/statusline.sh && -f $d/statusline.py && "$(<$d/version)" = 37 ]]'
run_setup $h --uninstall-bridge
assert "28 a second run is absent and unchanged" [ "$OUT" = "VJ_BRIDGE_UNINSTALL_OK service=absent hooks=unchanged" -a $RC -eq 0 ]

# 29. no user systemd: cron fallback with two marked lines, no unit file
newhome; h=$REPLY; d=$h/.config/vibe-jump; u=$h/.config/systemd/user/vj-bridge.service
: > $T/systemctl.log; : > $T/loginctl.log; : > $T/crontab.log; rm -f $T/crontab.txt
export VJ_TEST_NO_SYSTEMD=1
run_setup $h
unset VJ_TEST_NO_SYSTEMD
assert "29 setup reports bridge=cron" has "$OUT" "bridge=cron"
assert "29 crontab holds two marked lines" [ "$(grep -cF '# vibe-jump-bridge' $T/crontab.txt)" = 2 ]
assert "29 crontab has @reboot and */5" eval 'grep -qF "@reboot" $T/crontab.txt && grep -qF "*/5 * * * *" $T/crontab.txt'
assert "29 no unit file written" [ ! -e $u ]
run_setup $h --uninstall
assert "29 uninstall removes the cron lines" [ -z "$(grep -F '# vibe-jump-bridge' $T/crontab.txt)" ]
assert "29 uninstall leaves no unit file" [ ! -e $u ]

# 30. the shipped zipapp's own selftest passes on this machine
newhome; h=$REPLY; d=$h/.config/vibe-jump
run_setup $h
assert "30 pyz selftest prints ALL PASSED" [ "$("$PY" -I "$d/bridge/vj-bridge.pyz" selftest 2>&1 | tail -1)" = "ALL PASSED" ]

# 31. the installed bridge command drains stdin without the ctl, then appends one record through it
newhome; h=$REPLY; S=$h/.claude/settings.json
run_setup $h
BCMD="$("$PY" -I -c 'import json,sys; print(json.loads(sys.argv[1])["hooks"][0]["command"])' "$(fx bcmd $S PermissionRequest)")"
rm -f $h/.config/vibe-jump/bridge/vj-bridge-ctl
out="$(print -r -- '{"hook_event_name":"Stop"}' | HOME=$h TMUX_PANE='%3' sh -c "$BCMD")"; rc=$?
assert "31 no ctl exits 0 and prints nothing" [ $rc -eq 0 -a -z "$out" ]
mkdir -p $h/.config/vibe-jump/bridge
printf '%s' "$BRIDGE_CTL_B64" | base64 -d > $h/.config/vibe-jump/bridge/vj-bridge-ctl
chmod 700 $h/.config/vibe-jump/bridge/vj-bridge-ctl
SP=$h/.config/vibe-jump/bridge/spool.jsonl
print -r -- '{"hook_event_name":"Stop","session_id":"s1"}' | HOME=$h TMUX_PANE='%3' sh -c "$BCMD"; rc=$?
assert "31 ctl exits 0" [ $rc -eq 0 ]
assert "31 spool holds exactly one record" [ "$("$PY" -I -c 'import sys; print(sum(1 for l in open(sys.argv[1]) if l.strip()))' $SP)" = 1 ]
assert "31 record is the hook body for pane %3" [ "$("$PY" -I -c 'import json,sys; r=[json.loads(l) for l in open(sys.argv[1]) if l.strip()][0]; print(r["kind"], r["pane"], json.dumps(r["body"], sort_keys=True))' $SP)" = 'hook %3 {"hook_event_name": "Stop", "session_id": "s1"}' ]

if (( fails )); then print "$fails FAILED"; exit 1; fi
print "ALL PASSED"
