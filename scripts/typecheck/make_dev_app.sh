#!/bin/bash
# Wrap the SwiftPM build in a minimal ad-hoc-signed .app so Bundle.main has an Info.plist.
# Uses its own bundle id (and so its own defaults domain) to stay clear of the installed app.
# CONFIG=release builds optimized (RendererEngine's IO loop wants it at high sample rates).
# SANITIZE=address: ASan build. BUILD_PATH=<dir>: SwiftPM build path.
# For distributing to another Mac, use make_xcode_dev_app.sh (embeds MediaRemoteAdapter safely inside the app).
set -euo pipefail
CONFIG=${CONFIG:-debug}
SANITIZE=${SANITIZE:-}
cd "$(dirname "$0")"
REPO=$(cd ../.. && pwd)
BP=${BUILD_PATH:-.build}
SHA=$(git -C "$REPO" rev-parse --short HEAD)
DIRTY=$(git -C "$REPO" diff --quiet HEAD -- Nativerate HALPlugin || echo "-dirty")
COMMIT="${SHA}${DIRTY}"

mkdir -p Sources/Nativerate
rm -f Sources/Nativerate/*.swift
for f in "$REPO"/Nativerate/*.swift; do
  ln -s "$f" "Sources/Nativerate/$(basename "$f")"
done

if [ -n "$SANITIZE" ]; then
  swift build -c "$CONFIG" --build-path "$BP" --sanitize="$SANITIZE"
else
  swift build -c "$CONFIG" --build-path "$BP"
fi

APP=".build/Nativerate Dev.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BP/$CONFIG"/Nativerate "$BP/$CONFIG"/*.dylib "$APP/Contents/MacOS/"
cp -R "$BP/$CONFIG/MediaRemoteAdapter_MediaRemoteAdapter.bundle" "$APP/Contents/Resources/"
cp "$REPO/Nativerate/Nativerate.sdef" "$APP/Contents/Resources/"
"$REPO/HALPlugin/build.sh" >/dev/null
cp -R "$REPO/HALPlugin/LSOutput.driver" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.dizzysound.Nativerate.dev</string>
<key>CFBundleName</key><string>Nativerate Dev</string>
<key>CFBundleExecutable</key><string>Nativerate</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>dev</string>
<key>CFBundleVersion</key><string>0</string>
<key>LSGitCommit</key><string>${COMMIT}</string>
<key>LSUIElement</key><true/>
<key>NSAppleScriptEnabled</key><true/>
<key>OSAScriptingDefinition</key><string>Nativerate.sdef</string>
<key>NSAppleEventsUsageDescription</key><string>This permission is required for local file sample rate detection.</string>
<key>NSAudioCaptureUsageDescription</key><string>Exclusive Mode takes Music's audio from the output device and plays it back unchanged, so it can switch the sample rate without cutting tracks.</string>
<key>NSMicrophoneUsageDescription</key><string>Exclusive Mode reads Music's audio back from the Nativerate virtual device (its loopback input) to play it to your DAC unchanged.</string>
</dict></plist>
PLIST
codesign -s - --force --deep --entitlements "$REPO/Nativerate/Nativerate.entitlements" "$APP"
codesign --verify --deep --strict "$APP"
echo "$PWD/$APP"
