#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

VERSION=2.0.0
APP=build/VibeJump.app

swift build -c release
BIN="$(swift build -c release --show-bin-path)/VibeJump"

rm -rf "$APP" build/AppIcon.iconset build/make-icon
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VibeJump"

swiftc -O make-icon.swift -o build/make-icon
build/make-icon build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>local.vibejump</string>
	<key>CFBundleName</key><string>VibeJump</string>
	<key>CFBundleDisplayName</key><string>VibeJump</string>
	<key>CFBundleExecutable</key><string>VibeJump</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSUIElement</key><true/>
	<key>NSHighResolutionCapable</key><true/>
	<key>VJUninstall</key><integer>1</integer>
	<key>NSPrincipalClass</key><string>NSApplication</string>
	<key>NSAppleEventsUsageDescription</key><string>VibeJump opens and focuses iTerm2 tabs for your Claude sessions, and types the prompts you send from Telegram.</string>
	<key>CFBundleURLTypes</key>
	<array>
		<dict>
			<key>CFBundleURLName</key><string>VibeJump</string>
			<key>CFBundleURLSchemes</key>
			<array><string>vibejump</string></array>
		</dict>
	</array>
</dict>
</plist>
PLIST

install -m 755 ../vibe-jump "$APP/Contents/Resources/vibe-jump"
# The Local Machine bot's Telegram avatar, committed from `Tests/creature-build.sh`.
install -m 644 Resources/creature/creature-A-indigo.mp4 "$APP/Contents/Resources/creature-A-indigo.mp4"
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

choose_signing_identity
if [ -n "$SIGN_NAME" ]; then
  echo "signing with $SIGN_NAME"
  codesign --force --deep -s "$SIGN_ARG" "$APP"
else
  echo "note: signing identity '$SIGN_ARG' not found; the app is ad-hoc signed and the Keychain will ask for your password again after each install"
  codesign --force --deep -s - "$APP"
fi
echo "built $PWD/$APP"
