#!/bin/zsh
# Build LSOutput.driver into $OUT_DIR (defaults to this script's directory).
# Manual install (admin):
#   sudo ditto LSOutput.driver /Library/Audio/Plug-Ins/HAL/LSOutput.driver
#   sudo chown -R root:wheel /Library/Audio/Plug-Ins/HAL/LSOutput.driver
#   sudo chmod -R a+rX /Library/Audio/Plug-Ins/HAL/LSOutput.driver
#   sudo xattr -cr /Library/Audio/Plug-Ins/HAL/LSOutput.driver
#   sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod
set -euo pipefail
SRC_DIR="${0:A:h}"
OUT_DIR="${OUT_DIR:-$SRC_DIR}"
SIGN_ID="${SIGN_IDENTITY:--}"
BUNDLE="$OUT_DIR/LSOutput.driver"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
clang -bundle -O2 -Wall -Wextra -Wno-unused-function -Wno-unused-parameter \
  -Werror=implicit-function-declaration -fstack-protector-strong -fvisibility=hidden \
  -mmacosx-version-min=13.0 -arch arm64 -arch x86_64 \
  -framework CoreAudio -framework CoreFoundation \
  -o "$BUNDLE/Contents/MacOS/LSOutput" "$SRC_DIR/LSOutput.c"
cp "$SRC_DIR/Info.plist" "$BUNDLE/Contents/Info.plist"
plutil -lint "$BUNDLE/Contents/Info.plist" >/dev/null
chmod -R a+rX "$BUNDLE" # coreaudiod (_coreaudiod) must read it; ditto keeps the modes
if [ -n "$SIGN_ID" ] && [ "$SIGN_ID" != "-" ]; then
  codesign --force --sign "$SIGN_ID" --options runtime --timestamp "$BUNDLE"
else
  codesign --force --sign - --timestamp=none "$BUNDLE"
fi
codesign -dv "$BUNDLE" 2>&1 | grep -E "Identifier|Signature" || true
