#!/bin/zsh
# Never start the VibeJump app UI with a sandbox HOME: runningboardd faults on its mismatched identity, and the app
# now refuses (exit 2). The app binary runs here only through --hooks and --uninstall, with the user's own HOME.
# An app without the VJUninstall marker is a shell stub that only logs, and uninstall.sh must never run it.
#
# uninstall.sh end to end in sandbox HOMEs: a stub engine that never runs ssh, a copy of the built app,
# a stand-in process for the running app, test Keychain items and the test preferences domain. The installed
# app and the real HOME are never touched.
# usage: uninstall-test.sh [built VibeJump.app]   (default app/build/VibeJump.app)
setopt noequals
ROOT="${0:A:h:h:h}"
BUILT="${1:-$ROOT/app/build/VibeJump.app}"
[[ -x "$BUILT/Contents/MacOS/VibeJump" ]] || { print "FAIL no built app at $BUILT (run app/build.sh)"; exit 1; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print :VJUninstall' $BUILT/Contents/Info.plist 2>/dev/null)" == 1 ]] ||
  { print "FAIL $BUILT has no VJUninstall marker (rebuild with app/build.sh)"; exit 1; }
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
REAL_HOME="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory | awk '{print $2}')"
REAL_APP_BIN="$REAL_HOME/Applications/VibeJump.app/Contents/MacOS/VibeJump"
SERVICE="VibeJump OmniRoute API key (test)"
DOMAIN=local.vibejump.test.uninstall

T="$(mktemp -d "${TMPDIR:-/tmp}/vj-uninstall-test.XXXXXX")" || exit 1
typeset -i fails=0 passes=0
typeset -a started homes
cleanup() {
  local p h i quiet=0 plist="$HOME/Library/Preferences/$DOMAIN.plist"
  for p in $started; do kill $p 2>/dev/null; done
  for h in $homes; do [[ -e $h/Applications/VibeJump.app ]] && "$LSREGISTER" -u $h/Applications/VibeJump.app 2>/dev/null; done
  while security delete-generic-password -s "$SERVICE" >/dev/null 2>&1; do :; done
  defaults delete $DOMAIN >/dev/null 2>&1
  for (( i=0; i<100 && quiet < 5; i++ )); do
    if [[ -e $plist ]]; then
      quiet=0
      [[ $(stat -f %z $plist 2>/dev/null || print 0) -gt 42 ]] && { sleep 0.1; continue; }
      rm -f $plist
    else
      quiet=$(( quiet + 1 ))
    fi
    sleep 0.05
  done
  rm -rf "$T"
}
trap cleanup EXIT

pass() { print "PASS $1"; passes+=1; }
fail() { print "FAIL $1${2:+ ($2)}"; fails+=1; }
assert() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
has() { local o=$1; shift; local n; for n in "$@"; do [[ "$o" == *"$n"* ]] || return 1; done; }
row() { [[ "$OUT" == *$'\n'"  ${(r:34:)1} $2"$'\n'* ]]; }
rowp() { [[ "$OUT" == *$'\n'"  ${(r:34:)1} $2"* ]]; }
exited() { local s; s=$(ps -o stat= -p $1 2>/dev/null); [[ -z "$s" || "$s" == Z* ]]; }
gone() { local p; for p in "$@"; do [[ -e $p || -L $p ]] && { print -u2 "  still there: $p"; return 1; }; done; return 0; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
tree_sum() { (cd "$1" && find . -type f ! -path ./integrations/iterm2.json -exec shasum -a 256 {} + | sort | shasum -a 256 | cut -d' ' -f1); }
wait_for() { local i; for (( i=0; i<300; i++ )); do eval "$1" && return 0; sleep 0.05; done; return 1; }

newhome() {
  REPLY="$T/home${#homes}"; homes+=$REPLY
  mkdir -p $REPLY/.local/bin $REPLY/.local/share/vibe-jump $REPLY/.config/vibe-jump $REPLY/Library/Caches/vibe-jump \
    $REPLY/Library/Logs $REPLY/Library/Preferences $REPLY/.ssh $REPLY/.vibe-island/integrations
  cat > $REPLY/.local/bin/vibe-jump <<'STUB'
#!/bin/sh
# Stub engine for uninstall-test.sh: records its arguments, then reports the hosts in remotes.json
# for --uninstall-remote. dev@192.0.2.11 fails unreachable when $STUB_FAIL exists.
printf '%s|%s\n' "$*" "${VIBE_JUMP_SETUP:-}" >> "$STUB_LOG"
[ "$1" = --uninstall-remote ] || exit 0
python3 - "$HOME/.config/vibe-jump/remotes.json" "$STUB_FAIL" <<'PY'
import json, os, sys
try:
    hosts = json.load(open(sys.argv[1])).get("hosts", [])
except Exception:
    hosts = []
fail = os.path.exists(sys.argv[2])
for h in hosts:
    key = "%s@%s" % (h.get("user"), h.get("host"))
    if key == "dev@192.0.2.11" and fail:
        print("dev@192.0.2.11 failed unreachable: ssh: connect to host 192.0.2.11 port 22: Operation timed out")
    elif key == "dev@192.0.2.11":
        print("dev@192.0.2.11 ok hooks=unchanged statusline=unchanged rc=unchanged dir=absent")
    elif key == "user@192.0.2.10":
        print("user@192.0.2.10 ok hooks=changed statusline=changed rc=.bashrc,.tmux.conf dir=removed")
sys.exit(1 if fail else 0)
PY
STUB
  chmod 755 $REPLY/.local/bin/vibe-jump
  cp $ROOT/remote-setup.sh $REPLY/.local/share/vibe-jump/
  cp $ROOT/hosts.example $REPLY/.config/vibe-jump/hosts
  print 'ok 8 1' > $REPLY/Library/Caches/vibe-jump/sync-user@192.0.2.10
  print '{"hosts":[{"user":"user","host":"192.0.2.10","connect":true},{"user":"dev","host":"192.0.2.11","connect":true}]}' \
    > $REPLY/.config/vibe-jump/remotes.json
  print '{"displayName":"Other terminal"}' > $REPLY/.vibe-island/integrations/other.json
  print 'Host example' > $REPLY/.ssh/config
}

mkdir -p $T/bin
print -r -- '#!/bin/sh
printf "%s\n" "$*" >> "$SSH_LOG"' > $T/bin/ssh
chmod 755 $T/bin/ssh

# run_uninstall <home> [NAME=value ...]: sets OUT and RC. The default VIBE_JUMP_FRESH_APP names no app, so
# uninstall.sh never builds into the repo's app/build, which holds $BUILT.
run_uninstall() {
  OUT="$(env -u VIBE_JUMP_LOG -u VIBE_JUMP_ENGINE -u VIBE_JUMP_CACHE HOME=$1 PATH="$T/bin:$PATH" SSH_LOG=$T/ssh.log \
    VIBE_JUMP_SUPPORT_DIR="$1/Library/Application Support/VibeJump" VIBE_JUMP_TEST_SUITE=$DOMAIN \
    STUB_LOG=$T/stub.log STUB_FAIL=$T/stub-fail \
    VIBE_JUMP_FRESH_APP=$T/no-fresh-app "${@:2}" "$ROOT/uninstall.sh" 2>&1)"; RC=$?
  print -r -- "$OUT" > $T/out-$(( ++runs )).txt
}
typeset -i runs=0

defaults delete $DOMAIN >/dev/null 2>&1
real_before="$(pgrep -f "$REAL_APP_BIN")"

# A. a full install, with the app running
newhome; H=$REPLY
SUP="$H/Library/Application Support/VibeJump"
S=$H/.claude/settings.json
APPBIN=$H/Applications/VibeJump.app/Contents/MacOS/VibeJump
mkdir -p $H/.claude $H/Applications "$SUP"
ditto "$BUILT" $H/Applications/VibeJump.app
cp $ROOT/iterm2.json $H/.vibe-island/integrations/iterm2.json
print 'log line' > $H/Library/Logs/vibe-jump.log
: > $H/.ssh/cm-vibejump-0123abcd; : > $H/.ssh/cm-other
(cd $H/.ssh && python3 -I -c 'import socket; socket.socket(socket.AF_UNIX).bind("cm-vibejump-feedface")')
: > $H/Library/Preferences/local.vibejump.selftest-1.plist; : > $H/Library/Preferences/local.vibejump.render.settings.A.plist
: > $H/Library/Preferences/app.vibeisland.macos.plist
python3 -I -c 'import json, sys; open(sys.argv[1], "w").write(json.dumps({
    "model": "opus",
    "hooks": {"SessionStart": [{"matcher": "startup", "hooks": [{"type": "command", "command": "/opt/vi/bridge --start"}]}],
              "Stop": [{"hooks": [{"type": "command", "command": "/opt/vi/bridge --stop", "timeout": 10}]}]},
    "statusLine": {"type": "command", "command": "/opt/vi/statusline", "padding": 0}}, indent=2) + "\n")' $S
cp $S $T/settings.orig
island_before=$(tree_sum $H/.vibe-island)
inst="$(VIBE_JUMP_SUPPORT_DIR="$SUP" VIBE_JUMP_LOG=$T/cli.log $APPBIN --hooks install --settings $S)"
assert "A hooks installed by the app" has "$inst" "install: changed"
cp $S $T/settings.installed
assert "A install wrapped the statusLine" grep -q 'VibeJump/statusline.sh' $S
security add-generic-password -s "$SERVICE" -a uninstall-test-1 -w not-a-secret -A >/dev/null
security add-generic-password -s "$SERVICE" -a uninstall-test-2 -w not-a-secret -A >/dev/null
defaults write $DOMAIN uninstallProbe -string present
# The stand-in's command line starts with the app's path, and on SIGTERM it stops its tunnel as the app does.
tunnel='(exec -a "vibe-jump --tunnel user@192.0.2.10 5000" sleep 300) & trap "kill $!; exit" TERM; wait'
zsh -c 'exec -a "$1" zsh -c "$2"' vj "$APPBIN" "$tunnel" &
apppid=$!; started+=$apppid
wait_for "pgrep -qP $apppid" || fail "A stand-in app started its tunnel"
zsh -c 'exec -a "$1" sleep 300' vj "$H/.local/bin/vibe-jump --tunnel user@192.0.2.10 5001" &
strayp=$!; started+=$strayp

run_uninstall $H
assert "A exits 0" [ $RC -eq 0 ]
assert "A sandbox app exited" exited $apppid
wait $apppid 2>/dev/null
assert "A a tunnel left behind by the engine is stopped" eval 'exited $strayp && row tunnels "removed(stopped 1 left after the app quit)"'
assert "A installed app's pid unchanged" [ "$(pgrep -f "$REAL_APP_BIN")" = "$real_before" ]
assert "A settings.json equals the pre-install bytes" [ "$(sha $S)" = "$(sha $T/settings.orig)" ]
bk=( $H/.claude/settings.json.vibejump-*.bak(N) )
assert "A settings backups kept (install and uninstall)" [ ${#bk} -eq 2 ]
assert "A every VibeJump path is gone" gone $H/Applications/VibeJump.app $H/.local/bin/vibe-jump $H/.local/share/vibe-jump \
  $H/.config/vibe-jump $H/Library/Caches/vibe-jump "$SUP" $H/Library/Logs/vibe-jump.log $H/.ssh/cm-vibejump-0123abcd $H/.ssh/cm-vibejump-feedface \
  $H/Library/Preferences/local.vibejump.selftest-1.plist $H/Library/Preferences/local.vibejump.render.settings.A.plist \
  $H/.vibe-island/integrations/iterm2.json
assert "A only the live shared ssh connection was asked to exit" [ "$(<$T/ssh.log)" = "-F /dev/null -S $H/.ssh/cm-vibejump-feedface -O exit vibejump-uninstall" ]
assert "A foreign files kept" [ -e $H/.ssh/config -a -e $H/.ssh/cm-other -a -e $H/Library/Preferences/app.vibeisland.macos.plist ]
assert "A the rest of ~/.vibe-island unchanged" [ "$(tree_sum $H/.vibe-island)" = "$island_before" ]
assert "A the engine was asked for --uninstall-remote with the repo's remote-setup.sh" \
  [ "$(head -1 $T/stub.log)" = "--uninstall-remote|$ROOT/remote-setup.sh" ]
security find-generic-password -s "$SERVICE" >/dev/null 2>&1; krc=$?
assert "A test Keychain items gone" [ $krc -eq 44 ]
assert "A test preferences key gone" eval '! defaults read $DOMAIN uninstallProbe >/dev/null 2>&1'
assert "A reports each step" eval 'row "running app" removed && row "Remote Machine user@192.0.2.10" "removed(hooks=changed statusline=changed rc=.bashrc,.tmux.conf dir=removed)" && row "Remote Machine dev@192.0.2.11" absent && rowp "Claude Code hooks" "removed(backup " && row "login item" "skipped(test)" && row "privacy permissions" "skipped(test)" && row "OmniRoute API key" "removed(2)" && row "app preferences" removed && row "Vibe Island integration" removed'
assert "A reminds to restart Vibe Island" has "$OUT" "Restart Vibe Island"
sum_after=$(sha $S)

run_uninstall $H
assert "A second run exits 0" [ $RC -eq 0 ]
assert "A second run removes nothing" eval '[[ "$OUT" != *removed* ]]'
assert "A second run reports the Remote Machines absent" row "Remote Machines" "absent(no installed engine)"
assert "A second run leaves settings.json alone" [ "$(sha $S)" = "$sum_after" ]
assert "A second run has no restart reminder" eval '[[ "$OUT" != *"Restart Vibe Island"* ]]'

# B. no app, one Remote Machine unreachable, a Vibe Island integration that is not ours
newhome; H2=$REPLY
print -r -- '{"displayName":"iTerm2 (custom)","bundleIdentifier":"com.googlecode.iterm2"}' > $H2/.vibe-island/integrations/iterm2.json
iterm_sum=$(sha $H2/.vibe-island/integrations/iterm2.json)
security add-generic-password -s "$SERVICE" -a uninstall-test-3 -w not-a-secret -A >/dev/null
: > $T/stub-fail
run_uninstall $H2
assert "B exits 1 when a Remote Machine failed" [ $RC -eq 1 ]
assert "B reports the unreachable Remote Machine" row "Remote Machine dev@192.0.2.11" "failed(unreachable: ssh: connect to host 192.0.2.11 port 22: Operation timed out)"
assert "B keeps the engine and the host list to retry" [ -x $H2/.local/bin/vibe-jump -a -e $H2/.config/vibe-jump/hosts ]
assert "B removes what the retry does not need" gone $H2/.local/share/vibe-jump $H2/Library/Caches/vibe-jump
assert "B prints the command to run on each unreachable Remote Machine" has "$OUT" "ssh dev@192.0.2.11 'sh -s -- --uninstall' < $ROOT/remote-setup.sh"
assert "B keeps an iterm2.json that is not ours" eval 'row "Vibe Island integration" "kept(not ours)" && [ "$(sha $H2/.vibe-island/integrations/iterm2.json)" = "$iterm_sum" ]'
assert "B no app means no hooks to remove" eval 'row "Claude Code hooks" absent && row "VibeJump.app" absent'
assert "B without the app, the Keychain item still goes" eval 'row "OmniRoute API key" "removed(1)"'
rm $T/stub-fail
run_uninstall $H2
assert "B retry exits 0" [ $RC -eq 0 ]
assert "B retry removes the engine and the host list" gone $H2/.local/bin/vibe-jump $H2/.config/vibe-jump

# stub_app <home> <script> [marker]: an app bundle whose binary is the shell script, with VJUninstall only if asked
stub_app() {
  local c=$1/Applications/VibeJump.app/Contents
  mkdir -p $c/MacOS
  print -r -- "$2" > $c/MacOS/VibeJump
  chmod 755 $c/MacOS/VibeJump
  print -r -- "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
<key>CFBundleIdentifier</key><string>local.vibejump.uninstall-test</string>
<key>CFBundleExecutable</key><string>VibeJump</string>${3:+
<key>VJUninstall</key><integer>1</integer>}
</dict></plist>" > $c/Info.plist
}
OLD_APP='#!/bin/sh
printf "%s\n" "$0 $*" >> '$T/old-app.log

# old_app_home: a home with an app from before --uninstall and the hooks a current app installed; sets H3 and SUP3
old_app_home() {
  newhome; H3=$REPLY; SUP3="$H3/Library/Application Support/VibeJump"
  mkdir -p $H3/.claude "$SUP3"
  stub_app $H3 "$OLD_APP"
  cp $T/settings.orig $H3/.claude/settings.json
  VIBE_JUMP_SUPPORT_DIR="$SUP3" VIBE_JUMP_LOG=$T/cli.log "$BUILT/Contents/MacOS/VibeJump" --hooks install --settings $H3/.claude/settings.json >/dev/null
  print 'log line' > $H3/Library/Logs/vibe-jump.log
}

# C. an installed app from before --uninstall, and a fresh build to use in its place
old_app_home
assert "C hooks installed" grep -qF "$SUP3/statusline.sh" $H3/.claude/settings.json
mkdir -p $T/fresh && ditto "$BUILT" $T/fresh/VibeJump.app
run_uninstall $H3 VIBE_JUMP_FRESH_APP=$T/fresh/VibeJump.app
assert "C exits 0" [ $RC -eq 0 ]
assert "C the old app was never run" [ ! -e $T/old-app.log ]
assert "C reports the fresh build" row "app binary" "fresh build(the installed app predates --uninstall)"
assert "C the fresh build removed the hooks" rowp "Claude Code hooks" "removed(backup "
assert "C settings.json equals the pre-install bytes" [ "$(sha $H3/.claude/settings.json)" = "$(sha $T/settings.orig)" ]
assert "C the old app, the fresh build and the support files are gone" gone $H3/Applications/VibeJump.app $T/fresh/VibeJump.app "$SUP3"

# C2. the same old app, and no swift to build a fresh one
old_app_home
mkdir -p $T/noswift
print -r -- '#!/bin/sh
echo "$*" >> '$T/swift.log'
exit 127' > $T/noswift/swift
chmod 755 $T/noswift/swift
built_sum=$(sha $BUILT/Contents/MacOS/VibeJump)
run_uninstall $H3 VIBE_JUMP_FRESH_APP= PATH="$T/noswift:$T/bin:$PATH"
assert "C2 exits 1" [ $RC -eq 1 ]
assert "C2 tried to build" [ -s $T/swift.log ]
assert "C2 the old app was never run" [ ! -e $T/old-app.log ]
assert "C2 the repo's built app is untouched" [ "$(sha $BUILT/Contents/MacOS/VibeJump)" = "$built_sum" ]
assert "C2 reports the hooks failed" row "Claude Code hooks" "failed(the installed app predates --uninstall; run ./install.sh, then ./uninstall.sh)"
assert "C2 keeps the app and the support files" eval 'row "VibeJump.app" "kept(needed to remove the hooks)" && row "support files" "kept(the Claude Code hooks may still use them)" && [ -x $H3/Applications/VibeJump.app/Contents/MacOS/VibeJump ]'
assert "C2 settings.json still points at an existing statusline.sh" eval 'grep -qF "$SUP3/statusline.sh" $H3/.claude/settings.json && [ -e "$SUP3/statusline.sh" ]'
assert "C2 removes what the hooks do not need" gone $H3/.local/bin/vibe-jump $H3/.local/share/vibe-jump $H3/Library/Caches/vibe-jump $H3/Library/Logs/vibe-jump.log
assert "C2 prints the next step" has "$OUT" "Run ./install.sh, then ./uninstall.sh again."

# D. an app with the marker whose --uninstall never exits
newhome; H4=$REPLY
stub_app $H4 '#!/bin/bash
exec -a "$0" sleep 120' marker
hung=$H4/Applications/VibeJump.app/Contents/MacOS/VibeJump
run_uninstall $H4
assert "D stops the app after 30 s" row "app uninstall" "failed(no exit within 30 s; stopped)"
assert "D the hung app is gone" eval '[ -z "$(pgrep -f "^$hung")" ]'
assert "D exits 1 and keeps the app" eval '[ $RC -eq 1 ] && [ -x $hung ]'

if [[ -n "${VJ_EVIDENCE_DIR:-}" ]]; then
  mkdir -p "$VJ_EVIDENCE_DIR"
  diff -u $T/settings.orig $T/settings.installed > "$VJ_EVIDENCE_DIR/local-settings-install.diff"
  diff -u $T/settings.orig $S > "$VJ_EVIDENCE_DIR/local-settings-after-uninstall.diff"
  cp $T/out-1.txt "$VJ_EVIDENCE_DIR/local-uninstall-run1.txt"
  cp $T/out-2.txt "$VJ_EVIDENCE_DIR/local-uninstall-run2.txt"
  cp $T/out-3.txt "$VJ_EVIDENCE_DIR/local-uninstall-remote-unreachable.txt"
fi

print "$passes passed, $fails failed"
(( fails == 0 ))
