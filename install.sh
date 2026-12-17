#!/bin/bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

# --skip-remote is accepted and ignored (install is local only; Remote Machines are set up by vibe-jump --sync)

APP="$HOME/Applications/VibeJump.app"
PLIST="$APP/Contents/Info.plist"
PB=/usr/libexec/PlistBuddy

mkdir -p "$HOME/.local/bin" "$HOME/Library/Logs" "$HOME/Applications"
install -m 755 vibe-jump "$HOME/.local/bin/vibe-jump"
echo "installed ~/.local/bin/vibe-jump"

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# First valid "Apple Development" identity in a `security find-identity -v -p
# codesigning` listing on stdin, as "HASH NAME"; prints nothing if there is none.
apple_development_identity() {
  sed -n 's/^[[:space:]]*[0-9][0-9]*) \([0-9A-Fa-f]\{40\}\) "\(Apple Development: [^"]*\)"[[:space:]]*$/\1 \2/p' | head -n 1
}

# Sets SIGN_ARG (what codesign -s takes) and SIGN_NAME (what we print). Prefer an
# Apple Development certificate: its Team ID keeps the Keychain partition stable
# across rebuilds. Then the self-signed identity, then ad hoc (empty SIGN_NAME).
choose_signing_identity() {
  local line=""
  if [ -z "${VIBE_JUMP_SIGN_IDENTITY:-}" ]; then
    line=$(security find-identity -v -p codesigning 2>/dev/null | apple_development_identity) || line=""
  fi
  if [ -n "$line" ]; then
    SIGN_ARG="${line%% *}"
    SIGN_NAME="${line#* }"
    return 0
  fi
  SIGN_ARG="${VIBE_JUMP_SIGN_IDENTITY:-VibeJump Local Signing}"
  SIGN_NAME=""
  if security find-certificate -c "$SIGN_ARG" >/dev/null 2>&1; then
    SIGN_NAME="$SIGN_ARG"
  fi
}

build_applet_fallback() {
  rm -rf "$APP"
  osacompile -o "$APP" VibeJump.applescript
  pset() { # key type value
    "$PB" -c "Set :$1 $3" "$PLIST" 2>/dev/null || "$PB" -c "Add :$1 $2 $3" "$PLIST"
  }
  pset CFBundleIdentifier string local.vibejump
  "$PB" -c "Delete :CFBundleURLTypes" "$PLIST" 2>/dev/null || true
  "$PB" -c "Add :CFBundleURLTypes array" "$PLIST"
  "$PB" -c "Add :CFBundleURLTypes:0 dict" "$PLIST"
  "$PB" -c "Add :CFBundleURLTypes:0:CFBundleURLName string VibeJump" "$PLIST"
  "$PB" -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" "$PLIST"
  "$PB" -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string vibejump" "$PLIST"
  pset LSUIElement bool true
  pset NSAppleEventsUsageDescription string "VibeJump focuses iTerm2 tabs when you click a session in Vibe Island."
  choose_signing_identity
  if [ -n "$SIGN_NAME" ]; then
    echo "signing with $SIGN_NAME"
    codesign --force --deep -s "$SIGN_ARG" "$APP"
  else
    echo "note: signing identity '$SIGN_ARG' not found; the app is ad-hoc signed and the Keychain will ask for your password again after each install"
    codesign --force --deep -s - "$APP"
  fi
  "$LSREGISTER" -f "$APP"
  echo "built and registered $APP (AppleScript fallback)"
}

build_native_app() {
  command -v swift >/dev/null 2>&1 || { echo "swift not found"; return 1; }
  ./app/build.sh || return 1
  if osascript -e 'application id "local.vibejump" is running' 2>/dev/null | grep -q true; then
    osascript -e 'tell application id "local.vibejump" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6; do pgrep -x VibeJump >/dev/null || pgrep -x applet >/dev/null || break; sleep 0.5; done
    pkill -x VibeJump 2>/dev/null || true
  fi
  rm -rf "$APP"
  ditto app/build/VibeJump.app "$APP" || return 1
  "$LSREGISTER" -f "$APP"
  "$LSREGISTER" -u "$PWD/app/build/VibeJump.app" 2>/dev/null || true
  rm -rf "$PWD/app/build/VibeJump.app"
  echo "built and registered $APP (native menu bar app)"
}

install_local_files() {
  mkdir -p "$HOME/.vibe-island/integrations"
  cp iterm2.json "$HOME/.vibe-island/integrations/iterm2.json"
  mkdir -p "$HOME/.config/vibe-jump" "$HOME/.local/share/vibe-jump/app"
  # optional manual host list; VibeJump's Remote Machines settings own the main list
  [ -e "$HOME/.config/vibe-jump/hosts" ] || cp hosts.example "$HOME/.config/vibe-jump/hosts"
  install -m 644 remote-setup.sh "$HOME/.local/share/vibe-jump/remote-setup.sh"
  rm -rf "$HOME/.local/share/vibe-jump/app/Bridge"
  cp -R app/Bridge "$HOME/.local/share/vibe-jump/app/Bridge"
  rm -rf "$HOME/.local/share/vibe-jump/app/Bridge/__pycache__"
  chmod 755 "$HOME/.local/share/vibe-jump/app/Bridge/vj-bridge-ctl"
  echo "installed ~/.local/share/vibe-jump/remote-setup.sh (v$(grep -m1 '^VJ_VERSION=' remote-setup.sh | cut -d= -f2))"
}

# A first install runs before the app has launched, so remotes.json may not exist yet. Say where
# the hosts will come from instead of letting the sync quietly find none.
remote_sync_note() {   # <home>
  [ -e "$1/.config/vibe-jump/remotes.json" ] || \
    echo "no remotes.json yet; remote hosts appear after VibeJump launches (its first launch imports them once)."
}

# app/Tests/install-test.sh sources this file for install_local_files and remote_sync_note.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

if build_native_app; then
  open "$APP"
else
  echo "native app build failed or swift is missing; falling back to the AppleScript applet (no menu bar panel, no hotkey)"
  build_applet_fallback
fi

install_local_files

remote_sync_note "$HOME"

# push remote setup to every discovered Remote Machine (idempotent; also re-checked in the background after clicks)
LOG="${VIBE_JUMP_LOG:-$HOME/Library/Logs/vibe-jump.log}"
if [ -r "$LOG" ]; then before=$(wc -l < "$LOG"); else before=0; fi
echo "syncing remote hosts ..."
"$HOME/.local/bin/vibe-jump" --sync --force || true
echo "sync log lines (from $LOG):"
if [ -r "$LOG" ]; then tail -n +"$((before + 1))" "$LOG" | grep -E 'sync' || echo "  (no sync lines; check $LOG)"
else echo "  check $LOG"; fi

echo
echo "Done. Remote hosts come from VibeJump's Remote Machines settings; no install is needed on each Remote Machine."
echo "Restart Vibe Island so it loads ~/.vibe-island/integrations/iterm2.json"
