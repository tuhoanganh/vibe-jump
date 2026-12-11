#!/bin/sh
# stub-claude.sh: a stand-in for `claude` inside tmux for app/Tests/bridge-test.sh.
# It draws a prompt box and stays alive until TERM/INT, so the bridge sees a live Claude
# pane. Given a directory, it also draws Claude's permission dialog while <dir>/<N>.dialog
# (N is the pane number) holds a command, appends every key it reads to <dir>/<N>.keys,
# and a digit answers the dialog.
trap 'exit 0' TERM INT HUP
box() {
  printf '\033[2J\033[H'
  printf ' VibeJump bridge test stub\n\n'
  printf '─────────────────────────────\n'
  printf '> \n'
  printf '─────────────────────────────\n'
  printf ' ? for shortcuts\n'
}
box
dir="${1:-}"
if [ -z "$dir" ]; then
  while :; do sleep 1; done
fi
p="$dir/${TMUX_PANE#%}"
stty -icanon -echo min 0 time 2
shown=
while :; do
  if [ -z "$shown" ] && [ -s "$p.dialog" ]; then
    printf '\033[2J\033[H'
    printf '─────────────────────────────\n'
    printf ' Bash command\n\n'
    printf ' %s\n\n' "$(cat "$p.dialog")"
    printf ' Do you want to proceed?\n'
    printf ' ❯ 1. Yes\n'
    printf '   2. Yes, and don’t ask again for: python3 *\n'
    printf '   3. Yes, and switch to auto mode · auto mode handles these prompts for you\n'
    printf '   4. No\n\n'
    printf ' Esc to cancel · Tab to amend\n'
    shown=1
  fi
  k=$(dd bs=1 count=1 2>/dev/null)
  [ -n "$k" ] || continue
  printf '%s\n' "$k" >> "$p.keys"
  case "$k" in
    [1-9]) if [ -n "$shown" ]; then rm -f "$p.dialog"; shown=; box; fi ;;
  esac
done
