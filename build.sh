#!/bin/bash
# Builds Oha.app in this folder. Usage: ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

# SWIFT_BUILD_FLAGS lets packagers pass extra flags, e.g. --disable-sandbox under Homebrew.
# shellcheck disable=SC2086
swift build -c release --product Oha ${SWIFT_BUILD_FLAGS:-}
BIN=$(swift build -c release --show-bin-path ${SWIFT_BUILD_FLAGS:-})
APP=Oha.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Oha" "$APP/Contents/MacOS/Oha"
# SwiftPM resource bundles that FluidAudio looks up at runtime.
find "$BIN" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$APP/Contents/Resources/" \;

# llama.cpp ships as a framework that has to travel inside the app.
mkdir -p "$APP/Contents/Frameworks"
cp -R "$BIN/llama.framework" "$APP/Contents/Frameworks/"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Oha" 2>/dev/null || true

cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Oha</string>
    <key>CFBundleDisplayName</key><string>Oha</string>
    <key>CFBundleIdentifier</key><string>local.oha.readaloud</string>
    <key>CFBundleExecutable</key><string>Oha</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.2.0</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>Oha listens while you hold Option so it can type what you say. Audio is transcribed on your Mac and never leaves it.</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP/Contents/Frameworks/llama.framework"
codesign --force --sign - "$APP"
echo "Built $APP"
