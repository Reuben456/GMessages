#!/bin/zsh
# Builds GMessages.app next to this folder (in ~/Applications).
set -euo pipefail
cd "$(dirname "$0")"

APP="../GMessages.app"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT

# Quit a running copy so the new build replaces it cleanly.
osascript -e 'tell application id "local.gmessages.desktop" to quit' >/dev/null 2>&1 || true

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  App.swift -o "$APP/Contents/MacOS/GMessages"

cp inject.js "$APP/Contents/Resources/inject.js"

swiftc -O make_icon.swift -o "$BUILD/make_icon"
"$BUILD/make_icon" "$BUILD/GMessages.iconset"
iconutil -c icns "$BUILD/GMessages.iconset" -o "$APP/Contents/Resources/GMessages.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>GMessages</string>
  <key>CFBundleDisplayName</key><string>GMessages</string>
  <key>CFBundleIdentifier</key><string>local.gmessages.desktop</string>
  <key>CFBundleExecutable</key><string>GMessages</string>
  <key>CFBundleIconFile</key><string>GMessages</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.social-networking</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Used to record audio messages.</string>
  <key>NSCameraUsageDescription</key><string>Used to take photos to send.</string>
</dict>
</plist>
PLIST

codesign --force --deep -s - "$APP"
echo "Built $(cd .. && pwd)/GMessages.app"
