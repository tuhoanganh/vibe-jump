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

check() {   # <label> <command...>
  local label="$1"; shift
  if "$@"; then (( pass++ )); print "PASS $label"
  else (( fail++ )); print "FAIL $label"; fi
}

# --uninstall-remote against fake ssh and defaults on PATH: "ssh" runs the remote command locally with
# HOME=$T/remote/<host>, or fails like an unreachable host for down@...
T="$(mktemp -d "${TMPDIR:-/tmp}/vj-engine-test.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p $T/bin $T/home/.config/vibe-jump $T/home/Library/Caches/vibe-jump $T/remote/user@192.0.2.10
PYREAL="$(python3 -c 'import sys; print(sys.executable)')" && ln -s "$PYREAL" $T/bin/python3
print '#!/bin/sh
exit 1' > $T/bin/defaults
cat > $T/bin/ssh <<'FAKE_SSH'
#!/bin/sh
eval "host=\${$(($# - 1))}"; eval "cmd=\${$#}"
printf '%s\n' "$*" >> "$VJ_T/ssh.log"
case "$host" in
  down@*) echo "ssh: connect to host ${host#*@} port 22: Operation timed out" >&2; exit 255 ;;
  auth@*) echo "${host}: Permission denied (publickey)." >&2; exit 255 ;;
  hostkey@*) echo "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
Host key verification failed." >&2; exit 255 ;;
  unreach@*) echo "ssh: connect to host ${host#*@} port 22: Connection refused" >&2; exit 255 ;;
  flaky@*) n=$(cat "$VJ_T/flaky.count" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$VJ_T/flaky.count"
           [ "$n" -le 1 ] && { echo "ssh: connection reset by peer" >&2; exit 255; } ;;
esac
HOME="$VJ_T/remote/$host" exec sh -c "$cmd"
FAKE_SSH
chmod +x $T/bin/defaults $T/bin/ssh
cat > $T/bin/systemctl <<'FAKE_SYSTEMCTL'
#!/bin/sh
printf '%s\n' "$*" >> "$VJ_T/systemctl.log"
exit 0
FAKE_SYSTEMCTL
cat > $T/bin/loginctl <<'FAKE_LOGINCTL'
#!/bin/sh
printf '%s\n' "$*" >> "$VJ_T/loginctl.log"
case "$1" in show-user) echo "Linger=no" ;; esac
exit 0
FAKE_LOGINCTL
cat > $T/bin/crontab <<'FAKE_CRONTAB'
#!/bin/sh
printf '%s\n' "$*" >> "$VJ_T/crontab.log"
case "$1" in
  -l) [ -f "$VJ_T/crontab.txt" ] && { cat "$VJ_T/crontab.txt"; exit 0; }; exit 1 ;;
  -) cat > "$VJ_T/crontab.txt" ;;
esac
exit 0
FAKE_CRONTAB
chmod +x $T/bin/systemctl $T/bin/loginctl $T/bin/crontab
print -l user@192.0.2.10 down@192.0.2.11 > $T/home/.config/vibe-jump/hosts
print 'ok 8 1' > $T/home/Library/Caches/vibe-jump/sync-user@192.0.2.10
REMOTE=$T/remote/user@192.0.2.10
print -rn -- 'export EDITOR=vi' > $REMOTE/.bashrc
cp $REMOTE/.bashrc $T/bashrc.orig
PATH="$T/bin:$PATH" HOME=$REMOTE sh -s < "${ENGINE:h}/remote-setup.sh" >/dev/null
unsync() { OUT="$(VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --uninstall-remote "$@" 2>&1)"; RC=$?; }

unsync
check "uninstall-remote cleans a reachable host" [ "${${(f)OUT}[1]}" = "user@192.0.2.10 ok hooks=changed statusline=changed rc=.bashrc,.tmux.conf dir=removed" ]
check "uninstall-remote reports an unreachable host and goes on" [ "${${(f)OUT}[2]}" = "down@192.0.2.11 failed unreachable: ssh: connect to host 192.0.2.11 port 22: Operation timed out" ]
check "uninstall-remote exits 1 when a host failed" [ $RC -eq 1 ]
check "uninstall-remote restores the Remote Machine .bashrc bytes" cmp -s $T/bashrc.orig $REMOTE/.bashrc
check "uninstall-remote removes the Remote Machine config dir" [ ! -e $REMOTE/.config/vibe-jump ]
check "uninstall-remote sends --uninstall in batch mode" grep -q -- "-o BatchMode=yes .*user@192.0.2.10 sh -s -- --uninstall" $T/ssh.log
check "uninstall-remote starts no shared connection" grep -q -- "-o ControlMaster=no .*user@192.0.2.10 sh -s -- --uninstall" $T/ssh.log
check "uninstall-remote logs one line per host" [ "$(grep -c -E 'unsync (user@192.0.2.10 ok|down@192.0.2.11 failed)' $T/vj.log)" = 2 ]
check "uninstall-remote drops the host's sync stamp" [ ! -e $T/home/Library/Caches/vibe-jump/sync-user@192.0.2.10 ]
unsync user@192.0.2.10
check "uninstall-remote of one host, run again, is unchanged" [ "$OUT" = "user@192.0.2.10 ok hooks=unchanged statusline=unchanged rc=unchanged dir=absent" -a $RC -eq 0 ]
unsync other@192.0.2.99
check "uninstall-remote refuses an unknown host" [ $RC -eq 2 ]
: > $T/ssh.log
print -r -- 'echo VJ_SETUP_OK' > $T/old-setup.sh
OUT="$(VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_SETUP=$T/old-setup.sh "$ENGINE" --uninstall-remote 2>&1)"; RC=$?
check "uninstall-remote refuses a remote-setup.sh without --uninstall, before any ssh" [ $RC -eq 2 -a ! -s $T/ssh.log ]

: > $T/ssh.log; : > $T/vj.log; : > $T/systemctl.log; : > $T/loginctl.log
BT="123456789:$(printf 'b%.0s' {1..32})"
BOUT="$(print -r -- "TG_TOKEN=$BT
TG_CHAT_ID=-1001234567890
TG_ALLOW=263847120" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --bridge-setup user@192.0.2.10 2>&1)"; BRC=$?
BE=$REMOTE/.config/vibe-jump/bridge/bridge.env
check "bridge-setup exits 0" [ $BRC -eq 0 ]
check "bridge-setup prints VJ_SETUP_OK with bridge=systemd" eval '[[ "$BOUT" == *VJ_SETUP_OK* && "$BOUT" == *bridge=systemd* ]]'
check "bridge.env is 0600" [ "$(stat -f %Lp "$BE" 2>/dev/null || stat -c %a "$BE")" = 600 ]
check "bridge.env holds the token, chat, and allow" eval 'grep -qF "VJ_BRIDGE_TOKEN=$BT" "$BE" && grep -qF "VJ_BRIDGE_CHAT_ID=-1001234567890" "$BE" && grep -qF "VJ_BRIDGE_ALLOW=263847120" "$BE"'
check "bridge-setup defaults the icon to the Remote Machine bot colour" grep -qF 'VJ_BRIDGE_ICON_COLOR=9367192' "$BE"
BT_B64="$(print -rn -- "$BT" | base64 | tr -d '\r\n')"
check "token and its base64 stay out of vj.log and ssh.log" [ -z "$(grep -F -e "$BT" -e "$BT_B64" $T/vj.log $T/ssh.log 2>/dev/null)" ]
: > $T/ssh.log
NOUT="$(print -r -- "TG_CHAT_ID=-1001234567890
TG_ALLOW=263847120" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --bridge-setup user@192.0.2.10 2>&1)"; NRC=$?
check "bridge-setup without a token fails" [ $NRC -eq 1 -a "$NOUT" = "VJ_BRIDGE_FAIL bad-token" ]
check "and makes no ssh call" [ ! -s $T/ssh.log ]
allow_setup() { AOUT="$(print -r -- "TG_TOKEN=$BT
TG_CHAT_ID=-1001234567890
TG_ALLOW=$1" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --bridge-setup user@192.0.2.10 2>&1)"; ARC=$?; }
allow_setup "263847120, @TuHoang0 teammate_x"
check "bridge-setup accepts ids and usernames together" [ $ARC -eq 0 ]
check "bridge.env keeps usernames lowercase with their @" grep -qxF 'VJ_BRIDGE_ALLOW=263847120,@tuhoang0,@teammate_x' "$BE"
for bad in "@abcd" "@tu-hoang0" '@tuhoang0;VJ_BRIDGE_TOKEN=x' '@tuhoang0$(id)' "@$(printf 'a%.0s' {1..33})"; do
  : > $T/ssh.log
  allow_setup "$bad"
  check "bridge-setup refuses the allow entry ${(q)bad} before any ssh" eval '[[ $ARC -eq 1 && "$AOUT" == "VJ_BRIDGE_FAIL bad-allow" && ! -s $T/ssh.log ]]'
done

# --bridge-notify: {sessionId, rename|archive|unarchive} on stdin, a result word on stdout
NT_SID=41503308-0000-4000-8000-000000000001
SP=$REMOTE/.config/vibe-jump/bridge/spool.jsonl
notify() { OUT="$(print -rn -- "$2" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --bridge-notify "$1" 2>&1)"; RC=$?; }
ncount() { "$PYREAL" -I -c 'import json,sys
print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)["kind"] == "notify"))' "$1" 2>/dev/null || print 0; }
nbody() { "$PYREAL" -I -c 'import json,sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip() and json.loads(l)["kind"] == "notify"]
print(json.dumps(rows[int(sys.argv[2])]["body"], separators=(",", ":"), sort_keys=True))' "$1" "$2"; }
nraw() { "$PYREAL" -I -c 'import sys
print("yes" if open(sys.argv[1]).read().startswith("\n{\"kind\":\"notify\",\"pane\":null,\"body\":") else "no")' "$1"; }

: > $T/ssh.log
notify user@192.0.2.10 "{\"sessionId\":\"$NT_SID\",\"rename\":\"kubespray\"}"
check "bridge-notify rename prints VJ_NOTIFY_OK" [ "$OUT" = VJ_NOTIFY_OK -a $RC -eq 0 ]
check "bridge-notify rename appended one record" [ "$(ncount $SP)" = 1 ]
check "bridge-notify rename record is a null-pane notify line" [ "$(nraw $SP)" = yes ]
check "bridge-notify rename body carries the session and the name" [ "$(nbody $SP 0)" = "{\"rename\":\"kubespray\",\"sessionId\":\"$NT_SID\"}" ]
notify user@192.0.2.10 "{\"sessionId\":\"$NT_SID\",\"archive\":true}"
check "bridge-notify archive prints VJ_NOTIFY_OK" [ "$OUT" = VJ_NOTIFY_OK -a $RC -eq 0 ]
check "bridge-notify archive appended a second record" [ "$(ncount $SP)" = 2 ]
check "bridge-notify archive body carries the session and archive" [ "$(nbody $SP 1)" = "{\"archive\":true,\"sessionId\":\"$NT_SID\"}" ]

: > $T/ssh.log
notify user@192.0.2.10 'not json'
check "bridge-notify rejects bad JSON" [ "$OUT" = "VJ_NOTIFY_FAIL bad-json" -a $RC -eq 2 ]
check "bridge-notify bad JSON makes no ssh call" [ ! -s $T/ssh.log ]
notify other@192.0.2.99 "{\"sessionId\":\"$NT_SID\",\"rename\":\"x\"}"
check "bridge-notify rejects an unknown host" [ "$OUT" = "VJ_NOTIFY_FAIL bad-host" -a $RC -eq 2 ]
check "bridge-notify unknown host makes no ssh call" [ ! -s $T/ssh.log ]

print -l flaky@192.0.2.12 nobridge@192.0.2.13 >> $T/home/.config/vibe-jump/hosts
mkdir -p "$T/remote/flaky@192.0.2.12/.config/vibe-jump/bridge" "$T/remote/nobridge@192.0.2.13"
cp $REMOTE/.config/vibe-jump/bridge/vj-bridge-ctl "$T/remote/flaky@192.0.2.12/.config/vibe-jump/bridge/"
chmod 700 "$T/remote/flaky@192.0.2.12/.config/vibe-jump/bridge/vj-bridge-ctl"
FLSP="$T/remote/flaky@192.0.2.12/.config/vibe-jump/bridge/spool.jsonl"
: > $T/ssh.log; rm -f $T/flaky.count
notify flaky@192.0.2.12 "{\"sessionId\":\"$NT_SID\",\"rename\":\"retry\"}"
check "bridge-notify retries once and succeeds" [ "$OUT" = VJ_NOTIFY_OK -a $RC -eq 0 ]
check "bridge-notify retry made exactly two ssh attempts" [ "$(grep -c . $T/ssh.log)" = 2 ]
check "bridge-notify retry appended exactly one record" [ "$(ncount $FLSP)" = 1 ]

: > $T/ssh.log
notify nobridge@192.0.2.13 "{\"sessionId\":\"$NT_SID\",\"rename\":\"x\"}"
check "bridge-notify reports no-bridge when the ctl is missing" [ "$OUT" = "VJ_NOTIFY_FAIL no-bridge" -a $RC -eq 1 ]

: > $T/ssh.log
notify down@192.0.2.11 "{\"sessionId\":\"$NT_SID\",\"rename\":\"x\"}"
check "bridge-notify reports an unreachable host" [ "$OUT" = "VJ_NOTIFY_FAIL unreachable" -a $RC -eq 1 ]
check "bridge-notify unreachable made two attempts" [ "$(grep -c . $T/ssh.log)" = 2 ]

# --bridge-uninstall: one Remote Machine's bridge goes, the panel hooks stay, no retry
hookcount() {   # <settings.json> <marker>: hook commands carrying the marker
  "$PYREAL" -I -c 'import json,sys
ev = json.load(open(sys.argv[1])).get("hooks", {})
print(sum(1 for gs in ev.values() for g in gs for h in g.get("hooks", []) if sys.argv[2] in h.get("command", "")))' "$1" "$2"
}
unbridge() { OUT="$(VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --bridge-uninstall "$@" 2>&1)"; RC=$?; }
: > $T/ssh.log; : > $T/systemctl.log; : > $T/loginctl.log
unbridge user@192.0.2.10
check "bridge-uninstall prints VJ_BRIDGE_UNINSTALL_OK" eval '[[ "$OUT" == VJ_BRIDGE_UNINSTALL_OK* && $RC -eq 0 ]]'
check "bridge-uninstall removes the Remote Machine bridge dir" [ ! -e $REMOTE/.config/vibe-jump/bridge ]
check "bridge-uninstall removes the 15 bridge hook groups" [ "$(hookcount $REMOTE/.claude/settings.json 'vibe-jump/bridge/')" = 0 ]
check "bridge-uninstall keeps the 15 panel hook groups" [ "$(hookcount $REMOTE/.claude/settings.json 'vibe-jump/hook.curlrc')" = 15 ]
check "bridge-uninstall removes the unit file" [ ! -e $REMOTE/.config/systemd/user/vj-bridge.service ]
check "bridge-uninstall logs disable --now" grep -qF -- 'disable --now vj-bridge.service' $T/systemctl.log
check "bridge-uninstall logs disable-linger" grep -qF 'disable-linger' $T/loginctl.log
check "bridge-uninstall sends --uninstall-bridge in batch mode" grep -q -- "-o BatchMode=yes .*user@192.0.2.10 sh -s -- --uninstall-bridge" $T/ssh.log
check "bridge-uninstall starts no shared connection" grep -q -- "-o ControlMaster=no .*user@192.0.2.10 sh -s -- --uninstall-bridge" $T/ssh.log

: > $T/ssh.log
unbridge other@192.0.2.99
check "bridge-uninstall refuses an unknown host" [ "$OUT" = "VJ_BRIDGE_UNINSTALL_FAIL bad-host" -a $RC -eq 2 ]
check "bridge-uninstall unknown host makes no ssh call" [ ! -s $T/ssh.log ]
unbridge down@192.0.2.11
check "bridge-uninstall reports an unreachable host" [ "$OUT" = "VJ_BRIDGE_UNINSTALL_FAIL unreachable" -a $RC -eq 1 ]

cat > $T/bin/tmux <<'FAKE_TMUX'
#!/bin/sh
case "$1" in
  capture-pane) cat "$VJ_T/pane" ;;
  send-keys) shift; printf '%s\n' "$*" >> "$VJ_T/keys.log"; cp "$VJ_T/after" "$VJ_T/pane" ;;
esac
FAKE_TMUX
chmod +x $T/bin/tmux

# --hosts and --list --json read the app's list at $HOME/.config/vibe-jump/remotes.json.
print 'VJ_VERSION=11
[ "$1" = "--uninstall" ] && exit 0' > $T/setup11.sh
RH=$T/remhome; mkdir -p "$RH/.config/vibe-jump" "$T/nohome"
cat > "$RH/.config/vibe-jump/remotes.json" <<'JSON'
{"hosts":[
 {"user":"user","host":"192.0.2.10","sshOptions":"-p 2222 -i ~/.ssh/id_ed25519 -o ProxyCommand=evil","connect":true},
 {"user":"off","host":"192.0.2.9","sshOptions":"","connect":false}
]}
JSON
mkdir -p "$T/remote/user@192.0.2.10/.config/vibe-jump"
print 11 > "$T/remote/user@192.0.2.10/.config/vibe-jump/version"
hosts_out="$(HOME=$RH VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_SETUP=$T/setup11.sh "$ENGINE" --hosts)"
check "--hosts resolves a remotes host with its ssh options" eval '[[ "$hosts_out" == *"user@192.0.2.10  opts: -p 2222 -i $RH/.ssh/id_ed25519  [remotes]"* ]]'
check "--hosts marks a disconnected remotes host" eval '[[ "$hosts_out" == *"off@192.0.2.9  opts: (none)  [remotes]  connect=no"* ]]'
check "--hosts drops an ssh option outside the allowlist" eval '[[ "$hosts_out" != *ProxyCommand* ]]'
file_out="$(HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_SETUP=$T/setup11.sh "$ENGINE" --hosts)"
check "--hosts prints [file] for a hosts-file entry" eval '[[ "$file_out" == *"user@192.0.2.10  opts: (none)  [file]"* ]]'
check "an absent remotes.json says hosts appear after launch" grep -q "no app hosts until VibeJump launches" $T/vj.log
: > $T/ssh.log
list_out="$(HOME=$RH VJ_T=$T PATH="$T/bin:$PATH" VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_SETUP=$T/setup11.sh "$ENGINE" --list --json 2>/dev/null)"
jhost() { print -r -- "$1" | "$PYREAL" -I -c 'import json,sys
print(next(x.get(sys.argv[2]) for x in json.load(sys.stdin)["hosts"] if x["key"] == sys.argv[1]))' "$2" "$3"; }
jroot() { print -r -- "$1" | "$PYREAL" -I -c 'import json,sys; print(json.load(sys.stdin).get("remoteSetupVersion"))'; }
check "the poll lists a disconnected host with connect false" [ "$(jhost "$list_out" off@192.0.2.9 connect)" = False ]
check "the poll lists a connected host with connect true" [ "$(jhost "$list_out" user@192.0.2.10 connect)" = True ]
check "the poll reads setupVersion from the host" [ "$(jhost "$list_out" user@192.0.2.10 setupVersion)" = 11 ]
check "the poll carries the root remoteSetupVersion" [ "$(jroot "$list_out")" = 11 ]
check "a disconnected host gets no ssh" [ -z "$(grep -F ' off@192.0.2.9 ' $T/ssh.log)" ]
check "a connected host is polled" [ "$(grep -c -F ' user@192.0.2.10 ' $T/ssh.log)" -ge 1 ]
printf '{"hosts":[{"user":"ov","host":"192.0.2.77","connect":true}]}' > $T/override.json
ov_out="$(VIBE_JUMP_REMOTES=$T/override.json HOME=$RH VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_SETUP=$T/setup11.sh "$ENGINE" --hosts)"
check "VIBE_JUMP_REMOTES overrides the path" eval '[[ "$ov_out" == *ov@192.0.2.77* && "$ov_out" != *user@192.0.2.10* ]]'
island_b64="$(print -rn -- '[{"host":"192.0.2.50","user":"island","sshOptions":"","deployed":true,"autoConnect":true}]' | base64 | tr -d '\r\n')"
printf '#!/bin/sh\necho "$*" >> "$VJ_T/defaults.log"\necho %s\n' "'$island_b64'" > $T/bin/defaults
chmod +x $T/bin/defaults; : > $T/defaults.log
island_out="$(HOME=$RH VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_SETUP=$T/setup11.sh "$ENGINE" --hosts)"
check "a fake defaults that returns a Vibe Island host adds nothing" eval '[[ "$island_out" != *island@192.0.2.50* && ! -s $T/defaults.log ]]'
printf 'not json' > $T/bad-remotes.json
bad_out="$(VIBE_JUMP_REMOTES=$T/bad-remotes.json HOME=$T/nohome VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_SETUP=$T/setup11.sh "$ENGINE" --hosts)"
check "a malformed remotes.json yields no hosts" [ "$bad_out" = "(no hosts)" ]
check "a malformed remotes.json is reported" grep -q "remotes.json is malformed" $T/vj.log
printf '{"hosts":[]}' > $T/empty-remotes.json
empty_out="$(VIBE_JUMP_REMOTES=$T/empty-remotes.json HOME=$T/nohome VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_SETUP=$T/setup11.sh "$ENGINE" --hosts)"
check "an empty remotes.json yields no hosts" [ "$empty_out" = "(no hosts)" ]
print '#!/bin/sh
exit 1' > $T/bin/defaults; chmod +x $T/bin/defaults

RULE=────────────────────────────────────────────────────────────
CMD='python3 -c "print(4201)"'
BASH_DIALOG="❯ Run this exact Bash command: $CMD

$RULE
 Bash command

 $CMD
 Print the number 4201 with Python

 This command requires approval

 Do you want to proceed?
 ❯ 1. Yes
   2. Yes, and don’t ask again for: python3 *
   3. Yes, and switch to auto mode · auto mode handles these prompts for you
   4. No

 Esc to cancel · Tab to amend"
SHORT_DIALOG="$RULE
 Bash command

 $CMD

 Do you want to proceed?
 ❯ 1. Yes
   2. No

 Esc to cancel"
WRITE_DIALOG="$RULE
 Create file
 probe-note.txt
  1 hello
 Do you want to create probe-note.txt?
 ❯ 1. Yes
   2. Yes, and switch to accept edits (auto-approve file edits and common file commands) for this session (shift+tab)
   3. No

 Esc to cancel · Tab to amend"
LONG='python3 -c "import sys; print(\"a line long enough that the terminal wraps it\", sys.version)"'
WRAPPED_DIALOG="$RULE
 Bash command

 python3 -c \"import sys; print(\\\"a line long enough that the ter
 minal wraps it\\\", sys.version)\"

 Do you want to proceed?
 ❯ 1. Yes
   2. No"
IDLE="⏺ Bash($CMD)
  ⎿  4201

$RULE
❯
$RULE
  ⏸ manual mode on"
STALE="$BASH_DIALOG

$RULE
❯
$RULE"

LK=$REMOTE/.config/vibe-jump/locks/pane-3.lock
answer() {   # <screen> <choice> <request text> [screen after the key]: an answer with no recent key to the pane
  [ -e $LK ] && : > $LK
  answer_now "$@"
}
answer_now() {
  print -r -- "$1" > $T/pane; print -r -- "${4:-$IDLE}" > $T/after; : > $T/keys.log
  OUT="$(print -r -- "$3" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log "$ENGINE" --answer user@192.0.2.10 %3 "$2" 2>&1)"; RC=$?
  KEYS="$(<$T/keys.log)"
}
direct() {   # <screen> <request text> <answer.py args...>: answer.py run on the Remote Machine as the bridge runs it
  local req="$2"
  print -r -- "$1" > $T/pane; print -r -- "$IDLE" > $T/after; : > $T/keys.log; [ -e $LK ] && : > $LK
  shift 2
  OUT="$(print -r -- "$req" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$REMOTE "$PYREAL" -I $REMOTE/.config/vibe-jump/answer.py %3 "$@" 2>&1)"; RC=$?
  KEYS="$(<$T/keys.log)"
}
sent() { [ "$OUT" = "{\"ok\": true, \"option\": $1, \"cleared\": true}" -a "$KEYS" = "-t %3 $1" -a $RC -eq 0 ]; }
refused() { [ "$OUT" = "{\"ok\": false, \"dialog\": $1, \"error\": \"$2\"}" -a -z "$KEYS" ]; }

: > $T/ssh.log
answer "$BASH_DIALOG" yes "$CMD"; check "answer yes picks option 1" sent 1
answer "$BASH_DIALOG" always "$CMD"; check "answer always picks the don't ask again option" sent 2
answer "$BASH_DIALOG" auto "$CMD"; check "answer auto picks the auto mode option" sent 3
answer "$BASH_DIALOG" no "$CMD"; check "answer no picks the No option, not Escape" sent 4
answer "$SHORT_DIALOG" no "$CMD"; check "answer no finds No as option 2 when the dialog has two options" sent 2
answer "$SHORT_DIALOG" always "$CMD"; check "answer always refuses a dialog with no don't ask again option" refused true "Claude's prompt has no always option, so nothing was sent."
answer "$SHORT_DIALOG" auto "$CMD"; check "answer auto refuses a dialog with no auto mode option" refused true "Claude's prompt has no auto option, so nothing was sent."
answer "$BASH_DIALOG" yes "$CMD" "$BASH_DIALOG"
check "answer reports a dialog that is still on screen after the key" [ "$OUT" = '{"ok": true, "option": 1, "cleared": false}' -a "$KEYS" = "-t %3 1" ]
answer "$WRITE_DIALOG" always "probe-note.txt"; check "answer always picks accept edits on a file dialog" sent 2
answer "${BASH_DIALOG/don’t ask again for: python3 \*/always allow access to scratch from this project}" always "$CMD"
check "answer always picks an always allow access option" sent 2
answer "$WRAPPED_DIALOG" yes "$LONG"; check "answer matches a command the terminal wrapped" sent 1
answer "$BASH_DIALOG" yes 'python3 -c "print(9)"'; check "answer refuses a dialog for another command" refused true "Claude's prompt is for another request, so nothing was sent."
answer "$SHORT_DIALOG" yes "Run this exact Bash command"; check "answer looks for the request inside the dialog only" refused true "Claude's prompt is for another request, so nothing was sent."
answer "$IDLE" yes "$CMD"; check "answer refuses when no dialog is on screen" refused false "Claude shows no permission prompt in that pane."
answer "$STALE" yes "$CMD"; check "answer refuses a dialog that Claude's prompt box has replaced" refused false "Claude shows no permission prompt in that pane."
answer "$BASH_DIALOG" maybe "$CMD"; check "answer rejects an unknown choice before any ssh" [ "$OUT" = '{"ok":false,"error":"invalid choice"}' -a $RC -eq 1 ]
OUT="$(VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log "$ENGINE" --answer user@192.0.2.10 '%3;id' yes </dev/null 2>&1)"
check "answer rejects a bad pane id" [ "$OUT" = '{"ok":false,"error":"invalid pane id"}' ]
OUT="$(VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log "$ENGINE" --answer other@192.0.2.99 %3 yes </dev/null 2>&1)"
check "answer rejects an unknown host" [ "$OUT" = '{"ok":false,"error":"unknown or invalid host"}' ]
answer "$BASH_DIALOG" yes "   "; check "answer rejects an empty request text" [ "$OUT" = '{"ok":false,"error":"missing or oversized request text"}' -a -z "$KEYS" ]

PUSH_DIALOG="${SHORT_DIALOG/$CMD/git push --force origin main}"
answer "$PUSH_DIALOG" yes "git push"; check "answer refuses a command that is only the start of the dialog's command" refused true "Claude's prompt is for another request, so nothing was sent."
answer "$PUSH_DIALOG" yes "--force origin main"; check "answer refuses a command that is only the end of the dialog's command" refused true "Claude's prompt is for another request, so nothing was sent."
answer "$PUSH_DIALOG" yes "git push --force origin main"; check "answer matches the dialog's whole command" sent 1
answer "$BASH_DIALOG" yes "$CMD"
answer_now "$BASH_DIALOG" yes "$CMD"; check "answer refuses right after another key to the pane, which may have answered the dialog it was meant for" refused true "Another answer just ran, so nothing was sent."
"$PYREAL" -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(30)' $LK $T/held &
HOLD=$!
for _ in {1..50}; do [ -e $T/held ] && break; sleep 0.1; done
t0=$SECONDS
answer "$BASH_DIALOG" yes "$CMD"; check "answer refuses at once while another answer holds the pane's lock" eval 'refused true "Another answer just ran, so nothing was sent." && (( SECONDS - t0 < 5 ))'
kill $HOLD; wait $HOLD 2>/dev/null

direct "$BASH_DIALOG" "$CMD" --check
SCR="${${OUT#*\"screen\": \"}%\"\}}"
check "answer.py --check names the dialog that shows the request by its screen id" [ "$OUT" = "{\"dialog\": true, \"screen\": \"$SCR\"}" -a ${#SCR} -eq 16 -a -z "$KEYS" ]
direct "$BASH_DIALOG" 'python3 -c "print(9)"' --check; check "answer.py --check gives no screen id for another request" [ "$OUT" = '{"dialog": true, "screen": null}' ]
direct "$IDLE" "$CMD" --check; check "answer.py --check reports no dialog" [ "$OUT" = '{"dialog": false, "screen": null}' ]
direct "${BASH_DIALOG/Print the number 4201 with Python/Print it again}" "$CMD" yes --by telegram --screen $SCR
check "answer.py sends nothing to a newer dialog for the same command" refused false "Claude's prompt changed, so nothing was sent."
direct "$BASH_DIALOG" "$CMD" yes --by telegram --screen $SCR; check "answer.py answers the dialog its screen id names" sent 1
direct "$BASH_DIALOG" "$CMD" yes --screen ZZ; check "answer.py rejects a malformed screen id" eval '[[ "$OUT" == "{\"ok\": false, \"error\": \"usage: "* && -z "$KEYS" ]]'
direct "$BASH_DIALOG" "$CMD" yes --by vibejump; check "answer.py accepts the Local Machine's --by vibejump" sent 1
direct "$BASH_DIALOG" "$CMD" yes --by mac; check "answer.py still accepts a legacy --by mac" sent 1
check "answer keeps the request text out of the log and the ssh command line" [ -z "$(grep -F 'print(4201)' $T/vj.log $T/ssh.log)" ]
B64="$(print -rn -- "$CMD" | base64 | tr -d '\r\n')"
check "answer keeps the request text and its base64 out of the argument vector" [ -z "$(grep -F -e 'print(4201)' -e "$B64" $T/vj.log $T/ssh.log 2>/dev/null)" ]
check "answer runs the answer.py remote-setup installed, for the Local Machine" grep -qF 'vibe-jump/answer.py' $T/ssh.log
check "answer.py is installed 0600" [ "$(stat -f %Lp $REMOTE/.config/vibe-jump/answer.py 2>/dev/null || stat -c %a $REMOTE/.config/vibe-jump/answer.py)" = 600 ]
check "answer.py takes the pane's lock under locks/" [ -e $REMOTE/.config/vibe-jump/locks/pane-3.lock ]

mkdir -p $REMOTE/.config/vibe-jump/bridge
cp "${ENGINE:h}/app/Bridge/vj-bridge-ctl" $REMOTE/.config/vibe-jump/bridge/vj-bridge-ctl
chmod 700 $REMOTE/.config/vibe-jump/bridge/vj-bridge-ctl
ASP=$REMOTE/.config/vibe-jump/bridge/spool.jsonl
abody() { "$PYREAL" -I -c 'import json,sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(len(rows), json.dumps(rows[-1]["body"], separators=(",", ":"), sort_keys=True) if rows else "")' "$ASP" 2>/dev/null || print 0; }
FP="$("$PYREAL" -I -c 'import hashlib,re,sys; print(hashlib.sha256(re.sub(r"\s+", "", sys.argv[1])[:160].encode()).hexdigest()[:16])' "$CMD")"
answer "$BASH_DIALOG" always "$CMD"; check "answer with a bridge still prints the pinned line" sent 2
check "a cleared Local Machine answer appends one answer notice for the bridge" [ "$(abody)" = "1 {\"by\":\"vibejump\",\"choice\":\"always\",\"pane\":\"%3\",\"request\":\"$FP\"}" ]
answer "$BASH_DIALOG" yes 'python3 -c "print(9)"'
check "a refused answer sends no notice" [ "$(abody)" = "1 {\"by\":\"vibejump\",\"choice\":\"always\",\"pane\":\"%3\",\"request\":\"$FP\"}" ]
answer "$BASH_DIALOG" yes "$CMD" "$BASH_DIALOG"
check "an answer whose dialog stays on screen sends no notice" [ "$(abody | cut -d' ' -f1)" = 1 ]
check "the notice carries no request text" [ -z "$(grep -F 'print(4201)' $ASP)" ]

Q_DIALOG="$RULE
  Ask · City

  Which city?
  ❯ 1. Hanoi
       The capital
    2. Hue
       Hue
    3. Type something else

  ↑/↓ to navigate · enter to select · esc to cancel"
QS='{"questions":[{"question":"Which city?","header":"City","options":["Hanoi","Hue"],"multiSelect":false}]'
qanswer() {   # <screen> <request json>: --answer-question through the engine, with no recent key to the pane
  print -r -- "$1" > $T/pane; print -r -- "$IDLE" > $T/after; : > $T/keys.log; [ -e $LK ] && : > $LK
  OUT="$(print -r -- "$2" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log "$ENGINE" --answer-question user@192.0.2.10 %3 2>&1)"; RC=$?
  KEYS="$(<$T/keys.log)"
}
qrefused() { [ "$OUT" = "{\"ok\": false, \"dialog\": $1, \"error\": \"$2\"}" -a -z "$KEYS" ]; }
INVALID='{"ok": false, "error": "missing or invalid answers"}'
QFP="$("$PYREAL" -I -c 'import hashlib, json, re
key = json.dumps({"questions": [{"question": "Which city?", "header": "City", "options": ["Hanoi", "Hue"], "multiSelect": False}]},
                 sort_keys=True, ensure_ascii=False, separators=(",", ":"))
print(hashlib.sha256(re.sub(r"\s+", "", key)[:160].encode()).hexdigest()[:16])')"
: > $T/ssh.log
qanswer "$Q_DIALOG" "$QS"',"answers":[{"options":[0]}]}'
check "answer-question keys the option under the cursor and reports the dialog cleared" [ "$OUT" = '{"ok": true, "cleared": true}' -a "$KEYS" = "-t %3 Enter" -a $RC -eq 0 ]
check "a cleared Local Machine question answer appends one question notice for the bridge" [ "$(abody)" = "2 {\"by\":\"vibejump\",\"choice\":\"question\",\"pane\":\"%3\",\"request\":\"$QFP\"}" ]
check "answer-question runs answer.py's key script with --by vibejump" grep -qF "'%3' question --by vibejump" $T/ssh.log
qanswer "$IDLE" "$QS"',"answers":[{"options":[0]}]}'
check "answer-question refuses when no question is on screen" qrefused false "Claude shows no question in that pane."
qanswer "$BASH_DIALOG" "$QS"',"answers":[{"options":[0]}]}'
check "answer-question takes a permission dialog for no question" qrefused false "Claude shows no question in that pane."
qanswer "${Q_DIALOG/Which city?/Which town?}" "$QS"',"answers":[{"options":[0]}]}'
check "answer-question refuses a dialog for another question" qrefused true "Claude's question is another one, so nothing was sent."
qanswer "${Q_DIALOG/Type something else/Da Nang}" "$QS"',"answers":[{"options":[0]}]}'
check "answer-question refuses a dialog someone started answering in the terminal" qrefused false "Claude's question is already being answered in the terminal, so nothing was sent."
qanswer "$Q_DIALOG" "$QS"',"answers":[{"options":[0,1]}]}'
check "answer-question refuses two picks on a single select" [ "$OUT" = "$INVALID" -a -z "$KEYS" ]
qanswer "$Q_DIALOG" "$QS"',"answers":[{"text":"/compact VJQ-SECRET-TEXT"}]}'
check "answer-question refuses typed text that would run as a command" [ "$OUT" = "$INVALID" -a -z "$KEYS" ]
qanswer "$Q_DIALOG" "$QS"',"answers":[{"text":" \n\t"}]}'
check "answer-question refuses empty typed text, so Enter never lands on an empty row" [ "$OUT" = "$INVALID" -a -z "$KEYS" ]
qanswer "$Q_DIALOG" "$QS"',"answers":[{"options":["0"]}]}'
check "answer-question refuses an option that is not an index" [ "$OUT" = "$INVALID" -a -z "$KEYS" ]
: > $T/ssh.log
qanswer "$Q_DIALOG" 'VJQ-SECRET-TEXT'
check "answer-question rejects a request that is not JSON before any ssh" [ "$OUT" = '{"ok":false,"error":"missing or invalid answers"}' -a $RC -eq 1 -a ! -s $T/ssh.log ]
OUT="$(VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log "$ENGINE" --answer-question user@192.0.2.10 '%3;id' </dev/null 2>&1)"
check "answer-question rejects a bad pane id" [ "$OUT" = '{"ok":false,"error":"invalid pane id"}' ]
check "answer-question keeps typed text out of the log and the ssh command line" [ -z "$(grep -F 'VJQ-SECRET' $T/vj.log $T/ssh.log)" ]
TAB1="$RULE
  Ask  City   Food   Submit

  Which city?
  ❯ 1. Hanoi
       Hanoi
    2. Hue
       Hue
    3. Type something else

  ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel"
TAB2_TICKED="$RULE
  Ask  City ✔   Food ✔   Submit

  Which food?
  ❯ 1. [ ] Pho
           Pho
    2. [✔] Bun
           Bun
    3. [ ] Type something else
       Next

  ↑/↓ to navigate · ←/→ to switch · space to toggle · esc to cancel"
QS2='{"questions":[{"question":"Which city?","header":"City","options":["Hanoi","Hue"],"multiSelect":false},{"question":"Which food?","header":"Food","options":["Pho","Bun"],"multiSelect":true}],"answers":[{"options":[0]},{"options":[0]}]}'
print -r -- "$TAB1" > $T/pane; print -r -- "$TAB2_TICKED" > $T/after; : > $T/keys.log; : > $LK
OUT="$(print -r -- "$QS2" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$REMOTE "$PYREAL" -I $REMOTE/.config/vibe-jump/answer.py %3 question 2>&1)"
check "a later question someone already ticked in the terminal stops the script after the first question's key" \
  [ "$OUT" = '{"ok": false, "dialog": false, "error": "Claude'"'"'s question didn'"'"'t take the whole answer. Finish it in the terminal."}' -a "$(<$T/keys.log)" = "-t %3 Enter" ]
direct "$Q_DIALOG" "$QS}" question --check
QSCR="${${OUT#*\"screen\": \"}%\"\}}"
check "answer.py question --check names an untouched question dialog by its screen id" [ "$OUT" = "{\"dialog\": true, \"screen\": \"$QSCR\"}" -a ${#QSCR} -eq 16 -a "$QSCR" != "$SCR" ]
direct "${Q_DIALOG/Type something else/Da Nang}" "$QS}" question --check
check "answer.py question --check gives no screen id once the terminal has typed into it" [ "$OUT" = '{"dialog": true, "screen": null}' ]
direct "$BASH_DIALOG" "$QS}" question --check
check "answer.py question --check sees no question in a permission dialog" [ "$OUT" = '{"dialog": false, "screen": null}' ]
OLD_DIALOG="$RULE
 ☐ City

 Which city?

 ❯ 1. Hanoi
   2. Hue
   3. Type something.
 $RULE
   4. Chat about this

 Enter to select · ↑/↓ to navigate · Esc to cancel"
direct "$OLD_DIALOG" "$QS}" question --check
check "answer.py question --check counts a question dialog it can't read as on screen, with no screen id" [ "$OUT" = '{"dialog": true, "screen": null}' ]
direct "$OLD_DIALOG" "$QS"',"answers":[{"options":[0]}]}' question --by telegram
check "answer.py sends no key to a question dialog it can't read" qrefused true "Claude's question is another one, so nothing was sent."
direct "$Q_DIALOG" "$QS"',"answers":[{"options":[0]}]}' question --by telegram --screen 0123456789abcdef
check "answer.py sends nothing to a question dialog its screen id doesn't name" qrefused false "Claude's question changed, so nothing was sent."
direct "$Q_DIALOG" "$QS"',"answers":[{"options":[0]}]}' question --by telegram --screen $QSCR
check "answer.py answers the question dialog its screen id names" [ "$OUT" = '{"ok": true, "cleared": true}' -a "$KEYS" = "-t %3 Enter" ]
rm -rf $REMOTE/.config/vibe-jump/bridge

mv $REMOTE/.config/vibe-jump/answer.py $T/answer.py.kept
answer "$BASH_DIALOG" yes "$CMD"
check "answer on a host without answer.py asks to reconnect and sends no key" [ "$OUT" = '{"ok":false,"error":"VibeJump on that host is out of date. Reconnect it, then answer again."}' -a -z "$KEYS" -a $RC -eq 1 ]
mv $T/answer.py.kept $REMOTE/.config/vibe-jump/answer.py

# --test-host and --setup: one fake ssh per verb, the result lines the app parses.
SETUP_V="$(grep -m1 '^VJ_VERSION=' "${ENGINE:h}/remote-setup.sh" | cut -d= -f2)"
test_host_run() { OUT="$(print -r -- "HOST=$1
SSH_OPTIONS=$2" | VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --test-host 2>&1)"; RC=$?; }
setup_run() { OUT="$(VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --setup "$@" 2>&1)"; RC=$?; }
HOSTS_BEFORE="$(<$T/home/.config/vibe-jump/hosts)"
: > $T/ssh.log
test_host_run user@192.0.2.10 ""
check "test-host ok reads setup, tmux, python3, and no dropped options" [ "$OUT" = "VJ_TEST_OK setup=11 tmux=yes python3=yes dropped=0" -a $RC -eq 0 ]
check "test-host uses ConnectTimeout=8 and no shared connection" grep -q -- "-o ConnectTimeout=8.*-o ControlMaster=no.*-o ControlPath=none.*user@192.0.2.10" $T/ssh.log
check "test-host keeps StrictHostKeyChecking at ask" grep -q -- "-o StrictHostKeyChecking=ask" $T/ssh.log
: > $T/ssh.log
test_host_run user@192.0.2.10 "-p 2222 -o ProxyCommand=evil"
check "test-host keeps a valid option and counts the dropped one" [ "$OUT" = "VJ_TEST_OK setup=11 tmux=yes python3=yes dropped=1" -a $RC -eq 0 ]
check "test-host refuses ProxyCommand before ssh" [ -z "$(grep -F ProxyCommand $T/ssh.log)" ]
check "test-host passes the kept port to ssh" grep -q -- "-p 2222" $T/ssh.log
test_host_run auth@192.0.2.20 ""
check "test-host reports auth" [ "$OUT" = "VJ_TEST_FAIL auth" -a $RC -eq 1 ]
test_host_run hostkey@192.0.2.21 ""
check "test-host reports hostkey" [ "$OUT" = "VJ_TEST_FAIL hostkey" -a $RC -eq 1 ]
test_host_run unreach@192.0.2.22 ""
check "test-host reports unreachable" [ "$OUT" = "VJ_TEST_FAIL unreachable" -a $RC -eq 1 ]
test_host_run down@192.0.2.23 ""
check "test-host reports a connect timeout" [ "$OUT" = "VJ_TEST_FAIL timeout" -a $RC -eq 1 ]
: > $T/ssh.log
test_host_run 'bad;host' ""
check "test-host rejects a bad host before any ssh" [ "$OUT" = "VJ_TEST_FAIL bad-host" -a $RC -eq 2 -a ! -s $T/ssh.log ]
check "test-host never writes the host list" [ "$(<$T/home/.config/vibe-jump/hosts)" = "$HOSTS_BEFORE" ]
: > $T/ssh.log
setup_run user@192.0.2.10
check "setup prints the last VJ_SETUP_OK line" eval '[[ "$OUT" == "VJ_SETUP_OK version=$SETUP_V "* && $RC -eq 0 ]]'
check "setup sends the setup script in batch mode" grep -q -- "-o BatchMode=yes .*user@192.0.2.10 sh -s" $T/ssh.log
setup_run down@192.0.2.11
check "setup reports an unreachable host" [ "$OUT" = "VJ_SETUP_FAIL unreachable" -a $RC -eq 1 ]
setup_run other@192.0.2.99
check "setup refuses an unknown host" eval '[[ $RC -eq 2 && "$OUT" == *"not a known host"* ]]'
setup_run 'bad;host'
check "setup refuses an invalid host" eval '[[ $RC -eq 2 && "$OUT" == *"invalid host"* ]]'

print "$pass passed, $fail failed"
(( fail == 0 ))
