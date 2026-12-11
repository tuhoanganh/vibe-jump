#!/bin/bash
# install.sh's file step in temp HOMEs. The app build, `open`, and `--sync` never run.
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/vj-install-test.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
check() {   # <label> <command...>
  local label="$1"; shift
  if "$@"; then pass=$((pass + 1)); printf 'PASS %s\n' "$label"
  else fail=$((fail + 1)); printf 'FAIL %s\n' "$label"; fi
}

run_install() {   # <home>: install_local_files against a sandbox HOME
  HOME="$1" bash -c '. "$1/install.sh" && install_local_files' _ "$ROOT"
}

sync_note() {   # <home>: the first-install note install.sh prints before its sync
  HOME="$1" bash -c '. "$1/install.sh" >/dev/null 2>&1; remote_sync_note "$2"' _ "$ROOT" "$1"
}

# A fresh HOME has no ~/.local/share, so the copy has no app/ parent to create.
H=$T/fresh; mkdir -p "$H"
run_install "$H" >/dev/null 2>"$T/fresh.err"; rc=$?
check "a fresh HOME with no app/ parent installs" test $rc = 0
[ $rc = 0 ] || sed 's/^/  /' "$T/fresh.err"
check "the Bridge copy lands" test -f "$H/.local/share/vibe-jump/app/Bridge/__main__.py"
check "the ctl is executable" test -x "$H/.local/share/vibe-jump/app/Bridge/vj-bridge-ctl"
check "no __pycache__ is copied" test ! -e "$H/.local/share/vibe-jump/app/Bridge/__pycache__"
check "remote-setup.sh is installed" cmp -s "$ROOT/remote-setup.sh" "$H/.local/share/vibe-jump/remote-setup.sh"
check "hosts.example is installed as hosts" cmp -s "$ROOT/hosts.example" "$H/.config/vibe-jump/hosts"
check "a fresh HOME says hosts appear after VibeJump launches" eval '[[ "$(sync_note "$H")" == *"after VibeJump launches"* ]]'
printf '{"hosts":[]}\n' > "$H/.config/vibe-jump/remotes.json"
check "a HOME with remotes.json gets no launch note" eval '[ -z "$(sync_note "$H")" ]'

# A rerun replaces the copy and keeps an existing host list.
printf 'stale\n' > "$H/.local/share/vibe-jump/app/Bridge/stale.txt"
printf 'custom host\n' > "$H/.config/vibe-jump/hosts"
run_install "$H" >/dev/null 2>"$T/rerun.err"; rc=$?
check "a rerun succeeds" test $rc = 0
check "a rerun replaces the Bridge copy" test ! -e "$H/.local/share/vibe-jump/app/Bridge/stale.txt"
check "a rerun keeps the host list" test "$(cat "$H/.config/vibe-jump/hosts")" = 'custom host'

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
