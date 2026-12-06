#!/bin/bash
# Build a release Nativerate with SwiftPM (no Xcode) and install it to /Applications.
# - Build path is outside the repo: SwiftPM's resource accessor for MediaRemoteAdapter looks for its
#   bundle at <app>/MediaRemoteAdapter_MediaRemoteAdapter.bundle (which codesign rejects) or at the
#   compiled-in build path. Deleting $BP breaks track-change detection.
# - Info.plist, icon and asset catalog come from the existing install (or a Nativerate backup), since
#   actool and Xcode's Info.plist generation aren't available here.
# - The existing non-local app is zipped to $BACKUP_DIR first.
set -euo pipefail
cd "$(dirname "$0")"
REPO=$(cd ../.. && pwd)
BP="$HOME/Library/Application Support/Nativerate-build"
DEST=/Applications/Nativerate.app
BACKUP_DIR="$HOME/Developer/Nativerate-backups"
ENTITLEMENTS="$REPO/Nativerate/Nativerate.entitlements"
SHA=$(git -C "$REPO" rev-parse --short HEAD)
DIRTY=$(git -C "$REPO" diff --quiet HEAD -- Nativerate HALPlugin || echo "-dirty")
COMMIT="${SHA}${DIRTY}"

TMPT=""
STAGE_ROOT=""
cleanup() {
  [ -n "$TMPT" ] && rm -rf "$TMPT"
  [ -n "$STAGE_ROOT" ] && rm -rf "$STAGE_ROOT"
}
trap cleanup EXIT

mkdir -p Sources/Nativerate
rm -f Sources/Nativerate/*.swift
for f in "$REPO"/Nativerate/*.swift; do
  ln -s "$f" "Sources/Nativerate/$(basename "$f")"
done

# Never mask compilation failures with grep/|| true.
swift build -c release --build-path "$BP"
BIN="$BP/release"
[ -x "$BIN/Nativerate" ] || { echo "error: release binary missing at $BIN/Nativerate" >&2; exit 1; }

# Template for Info.plist and icons: current Nativerate install, else newest Nativerate backup.
TEMPLATE="$DEST"
if ! [ -d "$TEMPLATE" ]; then
  Z=$(ls -t "$BACKUP_DIR"/Nativerate-*.zip 2>/dev/null | head -1 || true)
  if [ -z "$Z" ]; then
    echo "error: no existing $DEST or Nativerate backup zip in $BACKUP_DIR; build once with make_xcode_dev_app.sh first" >&2
    exit 1
  fi
  TMPT=$(mktemp -d)
  ditto -x -k "$Z" "$TMPT"
  TEMPLATE="$TMPT/Nativerate.app"
  [ -d "$TEMPLATE" ] || { echo "error: backup archive $Z does not contain Nativerate.app" >&2; exit 1; }
fi

STAGE_ROOT=$(mktemp -d)
STAGE="$STAGE_ROOT/Nativerate.app"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "$BIN/Nativerate" "$BIN"/*.dylib "$STAGE/Contents/MacOS/"
cp -R "$BIN/MediaRemoteAdapter_MediaRemoteAdapter.bundle" "$STAGE/Contents/Resources/"
cp "$REPO/Nativerate/Nativerate.sdef" "$STAGE/Contents/Resources/"
"$REPO/HALPlugin/build.sh" >/dev/null
cp -R "$REPO/HALPlugin/LSOutput.driver" "$STAGE/Contents/Resources/"
for f in AppIcon.icns Assets.car; do
  [ -f "$TEMPLATE/Contents/Resources/$f" ] && cp "$TEMPLATE/Contents/Resources/$f" "$STAGE/Contents/Resources/"
done
cp "$TEMPLATE/Contents/Info.plist" "$STAGE/Contents/Info.plist"

PLIST="$STAGE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Print NSAudioCaptureUsageDescription" "$PLIST" >/dev/null 2>&1 || \
  /usr/libexec/PlistBuddy -c "Add NSAudioCaptureUsageDescription string Exclusive Mode takes Music's audio from the output device and plays it back unchanged, so it can switch the sample rate without cutting tracks." "$PLIST"
/usr/libexec/PlistBuddy -c "Print NSMicrophoneUsageDescription" "$PLIST" >/dev/null 2>&1 || \
  /usr/libexec/PlistBuddy -c "Add NSMicrophoneUsageDescription string Exclusive Mode reads Music's audio back from the Nativerate virtual device (its loopback input) to play it to your DAC unchanged." "$PLIST"
/usr/libexec/PlistBuddy -c "Set LSGitCommit $COMMIT" "$PLIST" 2>/dev/null || \
  /usr/libexec/PlistBuddy -c "Add LSGitCommit string $COMMIT" "$PLIST"
VER=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$PLIST" | sed 's/-local.*//')
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VER-local-$SHA" "$PLIST"

codesign -s - --force --deep --entitlements "$ENTITLEMENTS" "$STAGE"
codesign --verify --deep --strict "$STAGE"

# Ask running Nativerate instances to quit and wait for the process to exit before replacing the bundle.
osascript -e 'tell application id "com.dizzysound.Nativerate" to quit' 2>/dev/null || true
osascript -e 'tell application id "com.dizzysound.Nativerate.dev" to quit' 2>/dev/null || true
for _ in $(seq 1 50); do
  pgrep -x Nativerate >/dev/null 2>&1 || break
  sleep 0.2
done
if pgrep -x Nativerate >/dev/null 2>&1; then
  echo "error: Nativerate is still running after 10 s; quit it before installing" >&2
  exit 1
fi

if [ -d "$DEST" ] && ! /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$DEST/Contents/Info.plist" | grep -q -- "-local-"; then
  mkdir -p "$BACKUP_DIR"
  OLD=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$DEST/Contents/Info.plist")
  ditto -c -k --keepParent "$DEST" "$BACKUP_DIR/Nativerate-$OLD-upstream.zip"
  echo "backed up upstream $OLD to $BACKUP_DIR"
fi

rm -rf "$DEST"
ditto "$STAGE" "$DEST"
echo "installed $DEST ($VER-local-$SHA, commit $COMMIT)"
