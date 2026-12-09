#!/bin/sh
# stub-claude.sh: a stand-in for `claude` inside tmux for app/Tests/bridge-test.sh.
# It draws a prompt box and stays alive until TERM/INT, so the bridge sees a live Claude
# pane.
trap 'exit 0' TERM INT HUP
printf '\033[2J\033[H'
printf ' VibeJump bridge test stub\n\n'
printf '─────────────────────────────\n'
printf '> \n'
printf '─────────────────────────────\n'
printf ' ? for shortcuts\n'
while :; do sleep 1; done
