#!/bin/bash
# Removes everything install.sh, the VibeJump app and vibe-jump --sync added, on this Local Machine and on every Remote Machine.
# Keeps the settings.json.vibejump-*.bak and *.vibe-jump.bak backups. Safe to run again.
# ./uninstall.sh --list-targets prints the processes it would signal, and does nothing else.
# No set -e: every step reports its own result, and a failed step must not stop the later ones.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
REPO="$PWD"

APP="$HOME/Applications/VibeJump.app"
APP_BIN="$APP/Contents/MacOS/VibeJump"
ENGINE="$HOME/.local/bin/vibe-jump"
APP_ENGINE="$APP/Contents/Resources/vibe-jump"
SUPPORT="${VIBE_JUMP_SUPPORT_DIR:-$HOME/Library/Application Support/VibeJump}"
LOG="${VIBE_JUMP_LOG:-$HOME/Library/Logs/vibe-jump.log}"
CACHE="${VIBE_JUMP_CACHE:-$HOME/Library/Caches/vibe-jump}"
SETTINGS="$HOME/.claude/settings.json"
ITERM_JSON="$HOME/.vibe-island/integrations/iterm2.json"
FRESH_APP="${VIBE_JUMP_FRESH_APP:-$REPO/app/build/VibeJump.app}"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# The user's own home, even when a test gives this script a sandbox HOME.
REAL_HOME="$(id -P | cut -d: -f9)"

# VIBE_JUMP_SUPPORT_DIR marks a test run, as it does for the app. Preferences, the Keychain, the login item
# and privacy permissions belong to the user, not to $HOME, so a test run uses test names or skips them.
if [ -n "${VIBE_JUMP_SUPPORT_DIR:-}" ]; then
  TEST=1; DOMAIN="${VIBE_JUMP_TEST_SUITE:-local.vibejump.test}"; export VIBE_JUMP_TEST_SUITE="$DOMAIN"
  KEY_SERVICE="VibeJump OmniRoute API key (test)"
else
  TEST=0; DOMAIN=local.vibejump; KEY_SERVICE="VibeJump OmniRoute API key"
fi

STEPS=()
RESULTS=()
record() { STEPS+=("$1"); RESULTS+=("$2"); }
result_of() { local i; for i in "${!STEPS[@]}"; do [ "${STEPS[$i]}" = "$1" ] && echo "${RESULTS[$i]}"; done; }

# remove <step> <path...>: delete the paths that exist
remove() {
  local step="$1" found=0 p
  shift
  for p in "$@"; do
    [ -e "$p" ] || [ -L "$p" ] || continue
    found=1
    rm -rf "$p" || { record "$step" "failed(could not delete $p)"; return; }
  done
  if [ $found = 1 ]; then record "$step" removed; else record "$step" absent; fi
}

# Every command line this script may signal starts with one of these. The app runs the engine with /bin/zsh, and a
# tunnel's engine execs this ssh, which keeps the app's child pid but no longer shows an install path.
OURS=("$APP_BIN" "$ENGINE" "/bin/zsh $ENGINE" "$APP_ENGINE" "/bin/zsh $APP_ENGINE"
  "ssh -o BatchMode=yes -o ConnectTimeout=8 -o ControlMaster=no -o ControlPath=none -o ExitOnForwardFailure=yes -o ServerAliveInterval=5 -o ServerAliveCountMax=2"
  "$FRESH_APP/Contents/MacOS/VibeJump")
# One install runs one app and a few tunnels, so more pids than this means a matcher is broken.
MAX_TARGETS=20

# starts_with_any <command> <prefix...>: the command is one of the prefixes, alone or followed by arguments
starts_with_any() {
  local cmd="$1" p
  shift
  for p in "$@"; do
    [ -n "$p" ] || continue
    if [ "$cmd" = "$p" ] || [ "${cmd#"$p "}" != "$cmd" ]; then return 0; fi
  done
  return 1
}

# pids_starting <prefix...>: processes whose command line starts with one of the prefixes
pids_starting() {
  local pid cmd
  ps -axww -o pid= -o command= | while read -r pid cmd; do starts_with_any "$cmd" "$@" && echo "$pid"; done
}

# tunnel_pids: tunnels whose engine has not exec'd ssh yet, including ones a crashed app left behind
tunnel_pids() {
  pids_starting "$ENGINE --tunnel" "/bin/zsh $ENGINE --tunnel" "$APP_ENGINE --tunnel" "/bin/zsh $APP_ENGINE --tunnel"
}

# ours <pid...>: "<pid> <command>" for each pid whose command line is VibeJump's right now. Never this script, its
# parent or launchd.
ours() {
  local pid cmd
  for pid in "$@"; do
    case "$pid" in '' | *[!0-9]*) continue ;; esac
    [ "$pid" -gt 1 ] && [ "$pid" != $$ ] && [ "$pid" != "$PPID" ] || continue
    if cmd=$(ps -ww -o command= -p "$pid" 2>/dev/null) && starts_with_any "$cmd" "${OURS[@]}"; then echo "$pid $cmd"; fi
  done
}

# signal_ours <step> <signal> <pid...>: the only way this script signals a process. Refuses, signalling none, when
# more than MAX_TARGETS pids come in.
signal_ours() {
  local step="$1" sig="$2"
  shift 2
  if [ $# -gt $MAX_TARGETS ]; then record "$step" "failed(refused: $# matches)"; return 1; fi
  set -- $(ours "$@" | cut -d' ' -f1)
  # env runs the binary on PATH, not the shell builtin, so a test can stub it.
  [ $# = 0 ] || env kill "-$sig" "$@" 2>/dev/null
  return 0
}

# list_targets: what step_quit_app would signal, for --list-targets
list_targets() {
  local pids p
  pids=$(pids_starting "$APP_BIN")
  set -- $({ echo "$pids"; for p in $pids; do pgrep -P "$p"; done; tunnel_pids; } | sort -un)
  if [ $# -gt $MAX_TARGETS ]; then echo "refused: $# matches"; return 1; fi
  ours "$@"
}

# alive <pid...>: the pids still running (a zombie has exited and only waits for its parent)
alive() { local p s; for p in "$@"; do s=$(ps -o stat= -p "$p" 2>/dev/null) && [ -n "$s" ] && [ "${s#Z}" = "$s" ] && echo "$p"; done; }

# wait_gone <tenths> <pid...>: wait until none of the pids is alive
wait_gone() {
  local n="$1" i
  shift
  for ((i = 0; i < n; i++)); do [ -z "$(alive "$@")" ] && return 0; sleep 0.1; done
  [ -z "$(alive "$@")" ]
}

# Only the app at $APP is asked to quit. SIGTERM runs its normal quit path, which stops the tunnels.
step_quit_app() {
  local pids pid kids="" p cmd
  local -a kid_cmds=()
  pids=$(pids_starting "$APP_BIN")
  for pid in $pids; do kids="$kids $(pgrep -P "$pid" | tr '\n' ' ')"; done
  for p in $kids; do kid_cmds+=("$p $(ps -o command= -p "$p" 2>/dev/null)"); done
  if [ -z "$pids" ]; then
    record "running app" absent
  else
    signal_ours "running app" TERM $pids || return
    if wait_gone 100 $pids; then record "running app" removed
    else
      signal_ours "running app" KILL $(alive $pids) || return
      if wait_gone 20 $pids; then record "running app" "removed(killed after 10 s)"
      else record "running app" "failed(still running: $(alive $pids | tr '\n' ' '))"; fi
    fi
  fi

  # Children are matched by pid and the command line they had under the app, so a reused pid is never hit.
  local left=() entry
  wait_gone 50 $kids
  for entry in "${kid_cmds[@]+"${kid_cmds[@]}"}"; do
    p=${entry%% *}; cmd=${entry#* }
    [ -n "$(alive "$p")" ] && [ "$(ps -o command= -p "$p" 2>/dev/null)" = "$cmd" ] && left+=("$p")
  done
  for p in $(tunnel_pids); do left+=("$p"); done
  if [ ${#left[@]} = 0 ]; then
    if [ -n "$kids" ]; then record "tunnels" removed; else record "tunnels" absent; fi
    return
  fi
  signal_ours tunnels TERM "${left[@]}" || return
  if wait_gone 30 "${left[@]}"; then record "tunnels" "removed(stopped ${#left[@]} left after the app quit)"
  else record "tunnels" "failed(still running: $(alive "${left[@]}" | tr '\n' ' '))"; fi
}

# The installed engine knows the hosts (~/.config/vibe-jump/remotes.json and hosts).
# The repo's remote-setup.sh is sent, so an older installed copy without --uninstall is never used.
REMOTE_FAILED=()
step_remotes() {
  local engine="$ENGINE" out rc line host rest
  if [ ! -e "$ENGINE" ]; then record "Remote Machines" "absent(no installed engine)"; return; fi
  grep -q -- '--uninstall-remote' "$ENGINE" || engine="$REPO/vibe-jump"
  echo "Removing VibeJump from the Remote Machines ..."
  out=$(VIBE_JUMP_SETUP="$REPO/remote-setup.sh" "$engine" --uninstall-remote 2>&1); rc=$?
  if [ "$out" = "(no hosts)" ]; then record "Remote Machines" "absent(no hosts)"; return; fi
  if [ $rc -ge 2 ]; then record "Remote Machines" "failed(${out//$'\n'/ })"; return; fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    host=${line%% *}; rest=${line#* }
    case "$rest" in
      "ok hooks=unchanged statusline=unchanged rc=unchanged dir=absent") record "Remote Machine $host" absent ;;
      ok\ *) record "Remote Machine $host" "removed(${rest#ok })" ;;
      *) record "Remote Machine $host" "failed(${rest#failed })"; REMOTE_FAILED+=("$host") ;;
    esac
  done <<< "$out"
}

# The app removes its hooks, login item, Keychain items and preferences itself: the Keychain items are
# readable only by the app that saved them, so another tool deleting them could prompt.
step_app_data() {
  local why
  if has_marker "$APP"; then run_app_uninstall "$APP_BIN"; return; fi
  if [ ! -e "$APP" ] && ! grep -qsE 'VibeJump\\?/(hook\.curlrc|statusline\.sh)' "$SETTINGS"; then
    record "Claude Code hooks" absent
    if [ $TEST = 1 ]; then record "login item" "skipped(test)"; else record "login item" "absent(app not installed)"; fi
    step_keychain
    step_defaults
    return
  fi
  if [ -e "$APP" ]; then why="the installed app predates --uninstall"; else why="the app is gone"; fi
  if ! build_fresh_app; then
    record "Claude Code hooks" "failed($why; run ./install.sh, then ./uninstall.sh)"
    return
  fi
  record "app binary" "fresh build($why)"
  run_app_uninstall "$FRESH_APP/Contents/MacOS/VibeJump"
  "$LSREGISTER" -u "$FRESH_APP" >/dev/null 2>&1
  rm -rf "$FRESH_APP"
}

# An app built before --uninstall ignores the flag and opens its UI, so only an app with this key is ever run.
has_marker() {
  [ -x "$1/Contents/MacOS/VibeJump" ] &&
    [ "$(/usr/libexec/PlistBuddy -c 'Print :VJUninstall' "$1/Contents/Info.plist" 2>/dev/null)" = 1 ]
}

# VIBE_JUMP_FRESH_APP names an app to use instead of building one.
build_fresh_app() {
  if [ -z "${VIBE_JUMP_FRESH_APP:-}" ]; then
    command -v swift >/dev/null || return 1
    echo "Building VibeJump from this repo to remove its hooks ..."
    ./app/build.sh >/dev/null 2>&1 || return 1
  fi
  has_marker "$FRESH_APP"
}

# run_app_uninstall <binary>: records each "<step>: <result>" line the app prints, and stops it after 30 s
run_app_uninstall() {
  local tmp out rc pid line
  tmp=$(mktemp "${TMPDIR:-/tmp}/vj-uninstall.XXXXXX") || { record "app uninstall" "failed(mktemp)"; return; }
  # Under a sandbox HOME, runningboardd faults on the app's mismatched identity.
  HOME="$REAL_HOME" "$1" --uninstall --settings "$SETTINGS" > "$tmp" 2>/dev/null &
  pid=$!
  if ! wait_gone 300 "$pid"; then
    signal_ours "app uninstall" KILL "$pid"
    if wait_gone 20 "$pid"; then record "app uninstall" "failed(no exit within 30 s; stopped)"
    else record "app uninstall" "failed(no exit within 30 s; still running as pid $pid)"; fi
    rm -f "$tmp"
    return
  fi
  wait "$pid"; rc=$?
  out=$(cat "$tmp"); rm -f "$tmp"
  while IFS= read -r line; do
    case "$line" in
      *": "*) record "${line%%: *}" "${line#*: }" ;;
      ?*) record "app uninstall" "failed($line)" ;;
    esac
  done <<< "$out"
  case "$rc:$out" in 0:*|*failed*) ;; *) record "app uninstall" "failed(exit $rc)" ;; esac
}

# security finds the login keychain through HOME.
step_keychain() {
  local n=0 rc
  while :; do
    HOME="$REAL_HOME" security delete-generic-password -s "$KEY_SERVICE" >/dev/null 2>&1; rc=$?
    [ $rc = 0 ] && [ $n -lt 100 ] || break
    n=$((n + 1))
  done
  if [ $rc != 44 ]; then record "OmniRoute API key" "failed(security exit $rc)"
  elif [ $n -gt 0 ]; then record "OmniRoute API key" "removed($n)"
  else record "OmniRoute API key" absent; fi
}

step_defaults() {
  if ! defaults read "$DOMAIN" >/dev/null 2>&1; then record "app preferences" absent
  elif defaults delete "$DOMAIN" >/dev/null 2>&1; then record "app preferences" removed
  else record "app preferences" failed; fi
}

# cfprefsd leaves an empty local.vibejump.plist after the domain is emptied, so remove that file as well.
# A test run owns a test domain and must never read or delete the real domain's file.
step_prefs_file() {
  if [ $TEST = 1 ]; then record "app preferences file" "skipped(test)"; return; fi
  if defaults read "$DOMAIN" >/dev/null 2>&1; then record "app preferences file" "kept(still has keys)"; return; fi
  remove "app preferences file" "$HOME/Library/Preferences/$DOMAIN.plist"
}

# Needs the app still registered with LaunchServices, so it runs before the bundle goes.
step_privacy() {
  if [ $TEST = 1 ]; then record "privacy permissions" "skipped(test)"; return; fi
  if tccutil reset All local.vibejump >/dev/null 2>&1; then record "privacy permissions" removed
  else record "privacy permissions" "absent(app not registered)"; fi
}

step_app_bundle() {
  if [ ! -e "$APP" ]; then record "VibeJump.app" absent; return; fi
  "$LSREGISTER" -u "$APP" >/dev/null 2>&1
  remove "VibeJump.app" "$APP"
}

# Shared ssh connections live on for ControlPersist after their last use, so their masters are asked to exit.
step_ssh_masters() {
  local sock
  for sock in "$HOME"/.ssh/cm-vibejump-*; do
    [ -e "$sock" ] || continue
    [ -S "$sock" ] && ssh -F /dev/null -S "$sock" -O exit vibejump-uninstall >/dev/null 2>&1
  done
  remove "ssh connections" "$HOME"/.ssh/cm-vibejump-*
}

ITERM_REMOVED=0
step_iterm_json() {
  if [ ! -e "$ITERM_JSON" ]; then record "Vibe Island integration" absent
  elif cmp -s "$ITERM_JSON" "$REPO/iterm2.json" || grep -q 'vibejump://' "$ITERM_JSON"; then
    remove "Vibe Island integration" "$ITERM_JSON"
    [ -e "$ITERM_JSON" ] || ITERM_REMOVED=1
  else record "Vibe Island integration" "kept(not ours)"; fi
}

# app/Tests/uninstall-matchers-test.sh sources this file for the functions above.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
if [ "${1:-}" = --list-targets ]; then list_targets; exit; fi

echo "Uninstalling VibeJump ..."
step_quit_app
step_remotes
step_app_data
step_prefs_file
step_privacy
# settings.json may still run the support dir's statusline.sh and read its hook.curlrc, and a rerun needs the app.
case "$(result_of "Claude Code hooks")" in removed* | absent) HOOKS_LEFT=0 ;; *) HOOKS_LEFT=1 ;; esac
if [ $HOOKS_LEFT = 1 ]; then record "VibeJump.app" "kept(needed to remove the hooks)"; else step_app_bundle; fi
# With a Remote Machine left to clean, keep what the engine needs to find it, so ./uninstall.sh can run again.
if [ ${#REMOTE_FAILED[@]} -gt 0 ]; then
  record "engine" "kept(needed to retry the Remote Machines)"
  record "config" "kept(needed to retry the Remote Machines)"
else
  remove "engine" "$ENGINE"
  remove "config" "$HOME/.config/vibe-jump"
fi
remove "remote-setup copy" "$HOME/.local/share/vibe-jump"
remove "sync stamps" "$CACHE"
if [ $HOOKS_LEFT = 1 ]; then record "support files" "kept(the Claude Code hooks may still use them)"
else remove "support files" "$SUPPORT"; fi
remove "log" "$LOG"
step_ssh_masters
# Self-test runs leave one preferences file per test domain.
remove "test preferences" "$HOME"/Library/Preferences/local.vibejump.*.plist
step_iterm_json

echo
failed=0
for i in "${!STEPS[@]}"; do
  printf '  %-34s %s\n' "${STEPS[$i]}" "${RESULTS[$i]}"
  case "${RESULTS[$i]}" in failed*) failed=1 ;; esac
done
echo

backups=$(ls -1d "$HOME"/.claude/settings.json.vibejump-*.bak 2>/dev/null | wc -l | tr -d ' ')
[ "$backups" = 0 ] || echo "Kept $backups settings backup(s): ~/.claude/settings.json.vibejump-*.bak"
[ $ITERM_REMOVED = 0 ] || echo "Restart Vibe Island so it drops the VibeJump integration."
if [ ${#REMOTE_FAILED[@]} -gt 0 ]; then
  echo "Some Remote Machines were not cleaned. Run ./uninstall.sh again when they are reachable, or on each one run:"
  for host in "${REMOTE_FAILED[@]}"; do echo "  ssh $host 'sh -s -- --uninstall' < $REPO/remote-setup.sh"; done
fi
if [ $HOOKS_LEFT = 1 ]; then
  echo "Kept VibeJump.app and $SUPPORT, because the Claude Code hooks were not removed."
  echo "Run ./install.sh, then ./uninstall.sh again."
fi
if [ $failed = 1 ]; then echo "Some steps failed; see above."; exit 1; fi
echo "VibeJump is uninstalled."
