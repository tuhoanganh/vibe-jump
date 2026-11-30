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
	<key>NSAppleEventsUsageDescription</key><string>VibeJump opens and focuses iTerm2 tabs for your Claude sessions.</string>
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
codesign --force --deep -s - "$APP"
echo "built $PWD/$APP"
