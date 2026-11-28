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
# HOME=$T/vm/<host>, or fails like an unreachable host for down@...
T="$(mktemp -d "${TMPDIR:-/tmp}/vj-engine-test.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p $T/bin $T/home/.config/vibe-jump $T/home/Library/Caches/vibe-jump $T/vm/user@192.0.2.10
PYREAL="$(python3 -c 'import sys; print(sys.executable)')" && ln -s "$PYREAL" $T/bin/python3
print '#!/bin/sh
exit 1' > $T/bin/defaults
cat > $T/bin/ssh <<'FAKE_SSH'
#!/bin/sh
eval "host=\${$(($# - 1))}"; eval "cmd=\${$#}"
printf '%s\n' "$*" >> "$VJ_T/ssh.log"
case "$host" in
  down@*) echo "ssh: connect to host ${host#*@} port 22: Operation timed out" >&2; exit 255 ;;
esac
HOME="$VJ_T/vm/$host" exec sh -c "$cmd"
FAKE_SSH
chmod +x $T/bin/defaults $T/bin/ssh
print -l user@192.0.2.10 down@192.0.2.11 > $T/home/.config/vibe-jump/hosts
print 'ok 8 1' > $T/home/Library/Caches/vibe-jump/sync-user@192.0.2.10
VM=$T/vm/user@192.0.2.10
print -rn -- 'export EDITOR=vi' > $VM/.bashrc
cp $VM/.bashrc $T/bashrc.orig
PATH="$T/bin:$PATH" HOME=$VM sh -s < "${ENGINE:h}/remote-setup.sh" >/dev/null
unsync() { OUT="$(VJ_T=$T PATH="$T/bin:$PATH" HOME=$T/home VIBE_JUMP_LOG=$T/vj.log VIBE_JUMP_CACHE=$T/home/Library/Caches/vibe-jump "$ENGINE" --uninstall-remote "$@" 2>&1)"; RC=$?; }

unsync
check "uninstall-remote cleans a reachable host" [ "${${(f)OUT}[1]}" = "user@192.0.2.10 ok hooks=changed statusline=changed rc=.bashrc,.tmux.conf dir=removed" ]
check "uninstall-remote reports an unreachable host and goes on" [ "${${(f)OUT}[2]}" = "down@192.0.2.11 failed unreachable: ssh: connect to host 192.0.2.11 port 22: Operation timed out" ]
check "uninstall-remote exits 1 when a host failed" [ $RC -eq 1 ]
check "uninstall-remote restores the VM .bashrc bytes" cmp -s $T/bashrc.orig $VM/.bashrc
check "uninstall-remote removes the VM config dir" [ ! -e $VM/.config/vibe-jump ]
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

print "$pass passed, $fail failed"
(( fail == 0 ))
