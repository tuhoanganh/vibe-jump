#!/bin/bash
# Checks uninstall.sh's pid matchers and its signal guard against a fake process table, without sending a signal:
# stub ps, pgrep and kill come first on PATH, and every fake pid is above the macOS pid limit (99999).
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/vj-matchers.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
H="$T/home"
APP_BIN="$H/Applications/VibeJump.app/Contents/MacOS/VibeJump"
ENG="$H/.local/bin/vibe-jump"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=8 -o ControlMaster=no -o ControlPath=none -o ExitOnForwardFailure=yes -o ServerAliveInterval=5 -o ServerAliveCountMax=2"
OTHER=/Users/other
pass=0 fail=0

check() {   # <label> <want> <got>
  if [ "$3" = "$2" ]; then pass=$((pass + 1)); echo "PASS $1"
  else fail=$((fail + 1)); echo "FAIL $1 (got '$3', want '$2')"; fi
}

mkdir -p "$T/stubs" "$T/killbin"
cat > "$T/stubs/ps" <<'STUB'
#!/bin/sh
for a; do last=$a; done
case "$*" in
  "-axww -o pid= -o command=") exec awk -F'\t' '{ printf "%6s %s\n", $1, $3 }' "$PS_FIXTURE" ;;
  "-ww -o command= -p "*) exec awk -F'\t' -v p="$last" 'BEGIN { r = 1 } $1 == p { print $3; r = 0 } END { exit r }' "$PS_FIXTURE" ;;
  "-o stat= -p "*) exec awk -F'\t' -v p="$last" 'BEGIN { r = 1 } $1 == p { print "S"; r = 0 } END { exit r }' "$PS_FIXTURE" ;;
  *) echo "stub ps: unexpected arguments: $*" >&2; exit 64 ;;
esac
STUB
cat > "$T/stubs/pgrep" <<'STUB'
#!/bin/sh
[ "$1" = -P ] || { echo "stub pgrep: unexpected arguments: $*" >&2; exit 64; }
exec awk -F'\t' -v p="$2" 'BEGIN { r = 1 } $2 == p { print $1; r = 0 } END { exit r }' "$PS_FIXTURE"
STUB
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$KILL_LOG"\n' > "$T/killbin/kill"
chmod 755 "$T/stubs/ps" "$T/stubs/pgrep" "$T/killbin/kill"

# pid, ppid, command
row() { printf '%s\t%s\t%s\n' "$@"; }
{
  row 1 0 /sbin/launchd
  row 900101 1 "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow console"
  row 900102 1 /System/Library/CoreServices/Dock.app/Contents/MacOS/Dock
  row 900103 1 "vim $ENG"
  row 900104 1 "less /bin/zsh $ENG --tunnel user@192.0.2.10 5000"
  row 900105 1 "grep $ENG --tunnel"
  row 900110 1 "$APP_BIN"
  row 900111 1 "$APP_BIN -NSDocumentRevisionsDebugMode YES"
  row 900112 1 "${APP_BIN}Helper"
  row 900120 900110 "$SSH -R 127.0.0.1:0:127.0.0.1:5000 user@192.0.2.10 exec sh -c 'cat >/dev/null'"
  row 900121 900110 "/bin/zsh $ENG --tunnel user@192.0.2.11 5001"
  row 900122 900110 "/bin/sh -c true"
  row 900130 1 "/bin/zsh $ENG --tunnel user@192.0.2.10 5002"
  row 900131 1 "$H/Applications/VibeJump.app/Contents/Resources/vibe-jump --tunnel user@192.0.2.10 5003"
  row 900132 1 "/bin/zsh $ENG --list"
  row 900140 1 "$OTHER/Applications/VibeJump.app/Contents/MacOS/VibeJump"
  row 900141 1 "/bin/zsh $OTHER/.local/bin/vibe-jump --tunnel user@192.0.2.10 5004"
  row 900150 1 "$ROOT/app/build/VibeJump.app/Contents/MacOS/VibeJump --uninstall --settings $H/.claude/settings.json"
} > "$T/table.tsv"
{ row 1 0 "$APP_BIN"; row $$ 1 "$APP_BIN"; row "$PPID" 1 "$APP_BIN"; } > "$T/self.tsv"

REAL_PATH="$PATH"
export PATH="$T/killbin:$T/stubs:$PATH" PS_FIXTURE="$T/table.tsv" KILL_LOG="$T/kill.log"
: > "$KILL_LOG"
# VIBE_JUMP_SUPPORT_DIR keeps uninstall.sh on its test names even if sourcing ever ran the steps.
HOME="$H" VIBE_JUMP_SUPPORT_DIR="$H/support" source "$ROOT/uninstall.sh"
killed() { local k; k=$(cat "$KILL_LOG"); : > "$KILL_LOG"; echo "$k"; }
last_record() { [ ${#STEPS[@]} = 0 ] || echo "${STEPS[${#STEPS[@]}-1]}|${RESULTS[${#RESULTS[@]}-1]}"; }

signal_ours canary TERM 900110
check "a signal goes through the kill stub on PATH" "-TERM 900110" "$(killed)"
[ $fail = 0 ] || { echo "the kill stub is not in use; stopping before any other check"; exit 1; }

check "an empty pattern matches no process" "" "$(pids_starting "")"
check "a nonsense pattern matches no process" "" "$(pids_starting "/no/such/vibe-jump-$$")"
check "the app matcher finds only the app, with and without arguments" "900110 900111" "$(echo $(pids_starting "$APP_BIN"))"
check "the tunnel matcher finds only tunnels of this install" "900121 900130 900131" "$(echo $(tunnel_pids))"

signal_ours mixed TERM 900101 900102 900103 900104 900105 900110 900112 900120 900122 900132 900140 900141 999999 0 -1 x; rc=$?
check "signal_ours drops foreign pids and keeps this install's" "0 -TERM 900110 900120 900132" "$rc $(killed)"
signal_ours gone TERM 999999 900101
check "signal_ours sends nothing when no pid is ours" "" "$(killed)"
signal_ours "app uninstall" KILL 900150
check "signal_ours can stop a fresh build's --uninstall that hangs" "-KILL 900150" "$(killed)"
PS_FIXTURE="$T/self.tsv" signal_ours self TERM 1 $$ "$PPID"
check "signal_ours never signals launchd, itself or its parent, whatever their command line" "" "$(killed)"

signal_ours capped TERM $(seq 900110 900130); rc=$?
check "signal_ours refuses 21 pids, signalling none" "1|capped|failed(refused: 21 matches)|" "$rc|$(last_record)|$(killed)"
signal_ours incident TERM $(seq 900000 900637); rc=$?
check "signal_ours refuses the 638 pids of the logout incident" "1|incident|failed(refused: 638 matches)|" "$rc|$(last_record)|$(killed)"
signal_ours cap TERM 900110 $(seq 900200 900218); rc=$?
check "signal_ours accepts 20 pids" "0 -TERM 900110" "$rc $(killed)"

mkdir -p "$T/tunhome/.config/vibe-jump"
echo user@192.0.2.10 > "$T/tunhome/.config/vibe-jump/hosts"
line="$(VIBE_JUMP_DRYRUN=1 VIBE_JUMP_LOG=/dev/null HOME="$T/tunhome" "$ROOT/vibe-jump" --tunnel user@192.0.2.10 5001)"
check "the engine's tunnel ssh starts with the ssh line signal_ours accepts" "yes" "$(starts_with_any "$line" "${OURS[5]}" && echo yes)"

want="900110 $APP_BIN
900111 $APP_BIN -NSDocumentRevisionsDebugMode YES
900120 $SSH -R 127.0.0.1:0:127.0.0.1:5000 user@192.0.2.10 exec sh -c 'cat >/dev/null'
900121 /bin/zsh $ENG --tunnel user@192.0.2.11 5001
900130 /bin/zsh $ENG --tunnel user@192.0.2.10 5002
900131 $H/Applications/VibeJump.app/Contents/Resources/vibe-jump --tunnel user@192.0.2.10 5003"
out="$(HOME="$H" "$ROOT/uninstall.sh" --list-targets)"; rc=$?
check "--list-targets lists the app, its VibeJump children and the tunnels" "$want" "$out"
check "--list-targets exits 0 and signals nothing" "0|" "$rc|$(killed)"

mkdir -p "$T/empty"
out="$(PATH="$T/killbin:$REAL_PATH" HOME="$T/empty" "$ROOT/uninstall.sh" --list-targets)"; rc=$?
check "--list-targets on the real process table with an empty HOME lists nothing" "0||" "$rc|$out|$(killed)"

check "uninstall.sh signals only in signal_ours" '[ $# = 0 ] || env kill "-$sig" "$@" 2>/dev/null' "$(grep -w kill "$ROOT/uninstall.sh" | sed 's/^ *//')"
check "uninstall.sh never uses pkill or killall" "" "$(grep -nE 'pkill|killall' "$ROOT/uninstall.sh")"

echo "$pass passed, $fail failed"
[ $fail = 0 ]
