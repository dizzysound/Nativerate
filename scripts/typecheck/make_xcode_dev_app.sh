#!/bin/bash
# Build for another Mac, with Xcode. Default: a bench build, "Nativerate Dev.app" (bundle id
# com.dizzysound.Nativerate.dev, beside the regular app), zipped with a README into <dest>
# (default ~/Desktop/Nativerate-Dev-<commit>.zip). With RELEASE=1: the release build,
# "Nativerate.app" (bundle id com.dizzysound.Nativerate), default ~/Desktop/Nativerate-<version>.zip.
# Universal (arm64 + x86_64).
# Xcode embeds MediaRemoteAdapter's resource bundle inside the signed app (no /Users/Shared workaround).
#
# Updates: with RELEASE=1, set SPARKLE_PUBLIC_ED_KEY to the public EdDSA key (see docs/UPDATES.md).
#
# Developer ID signing & notarization:
#   - When RELEASE=1 and CODE_SIGN_IDENTITY is unset, automatically detects an installed
#     "Developer ID Application" certificate from the keychain (falls back to ad-hoc "-" if none).
#   - Set NOTARY_PROFILE="<keychain-profile>" (created via `xcrun notarytool store-credentials`)
#     to automatically notarize, staple, and Gatekeeper-verify the built .app before zipping.
set -euo pipefail
cd "$(dirname "$0")/../.."
RELEASE=${RELEASE:-}
NOTARY_PROFILE=${NOTARY_PROFILE:-}
REV=$(git rev-parse --short HEAD)
DIRTY=$(git diff --quiet HEAD -- Nativerate HALPlugin || echo "-dirty")
COMMIT="${REV}${DIRTY}"
VER=""
if [ -n "$RELEASE" ]; then
  APP="Nativerate"; BID=com.dizzysound.Nativerate
  VER=$(grep -m1 "MARKETING_VERSION" Nativerate.xcodeproj/project.pbxproj | sed 's/.*= \(.*\);/\1/')
  DEST=${1:-"$HOME/Desktop/Nativerate-$VER.zip"}
  RUN="Quit LosslessSwitcher (the app this grew out of) if it runs, then open Nativerate."
else
  APP="Nativerate Dev"; BID=com.dizzysound.Nativerate.dev
  DEST=${1:-"$HOME/Desktop/Nativerate-Dev-$REV.zip"}
  RUN="Quit the regular Nativerate if it runs, then open Nativerate Dev."
fi

detect_app_identity() {
  security find-identity -v -p codesigning 2>/dev/null \
    | grep '"Developer ID Application:' \
    | head -n 1 \
    | sed -E 's/.*"([^"]+)".*/\1/' || true
}

extract_team_id() {
  echo "$1" | sed -nE 's/.*\(([A-Z0-9]{10})\).*/\1/p'
}

if [ -n "$RELEASE" ] && [ -z "${SPARKLE_PUBLIC_ED_KEY:-}" ]; then
  echo "error: RELEASE=1 needs SPARKLE_PUBLIC_ED_KEY (the public half of the Sparkle update key); without it the app cannot install updates" >&2
  exit 1
fi

SIGN_ID=${CODE_SIGN_IDENTITY:-}
if [ -z "$SIGN_ID" ] && { [ -n "$RELEASE" ] || [ -n "$NOTARY_PROFILE" ]; }; then
  SIGN_ID=$(detect_app_identity)
fi
SIGN_ID=${SIGN_ID:--}

DEV_TEAM=${DEVELOPMENT_TEAM:-}
if [ -z "$DEV_TEAM" ] && [ "$SIGN_ID" != "-" ]; then
  DEV_TEAM=$(extract_team_id "$SIGN_ID")
fi

if [ -n "$NOTARY_PROFILE" ] && [ "$SIGN_ID" = "-" ]; then
  echo "error: NOTARY_PROFILE is set but no Developer ID Application certificate was found (set CODE_SIGN_IDENTITY)" >&2
  exit 1
fi

if [ "$SIGN_ID" != "-" ]; then
  HARDENED=YES
  if [ -n "$NOTARY_PROFILE" ]; then
    SIGN_NOTE="Developer ID signed & Apple notarized ($SIGN_ID)."
  else
    SIGN_NOTE="Developer ID signed ($SIGN_ID, hardened runtime enabled)."
  fi
else
  HARDENED=NO
  SIGN_NOTE="Ad-hoc signed: each copy asks again for Microphone and Automation (Music)."
  if [ -n "$RELEASE" ]; then
    echo "warning: RELEASE=1 without Developer ID CODE_SIGN_IDENTITY; building ad-hoc with hardened runtime off" >&2
  fi
fi

DD=$(mktemp -d /tmp/ls-xcode.XXXX)
cleanup() { rm -rf "$DD"; }
trap cleanup EXIT

# Never mask xcodebuild exit status behind grep/sort pipes.
if ! xcodebuild -project Nativerate.xcodeproj -scheme Nativerate -configuration Release -derivedDataPath "$DD" \
  CODE_SIGN_IDENTITY="$SIGN_ID" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$DEV_TEAM" \
  ENABLE_HARDENED_RUNTIME="$HARDENED" OTHER_CODE_SIGN_FLAGS="--timestamp" \
  PRODUCT_BUNDLE_IDENTIFIER="$BID" LS_GIT_COMMIT="$COMMIT" SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-}" build >"$DD/build.log" 2>&1; then
  grep -E "error:|BUILD FAILED" "$DD/build.log" || tail -n 50 "$DD/build.log"
  exit 1
fi
grep -E "BUILD SUCCEEDED" "$DD/build.log" || true

# Release: keep Sparkle's sign_update; $DD is deleted on exit (SPARKLE_BIN_OUT is set by release.sh).
if [ -n "${SPARKLE_BIN_OUT:-}" ]; then
  mkdir -p "$SPARKLE_BIN_OUT"
  cp -R "$DD"/SourcePackages/artifacts/sparkle/Sparkle/bin/. "$SPARKLE_BIN_OUT/"
fi

OUT="$DD/out"; mkdir -p "$OUT"
APP_PATH="$OUT/$APP.app"
ditto "$DD/Build/Products/Release/Nativerate.app" "$APP_PATH"

# Re-sign nested code inside-out with Hardened Runtime + secure timestamp when using Developer ID
# so Apple notarization verifies every nested binary/bundle cleanly without get-task-allow.
if [ "$SIGN_ID" != "-" ]; then
  ENTITLEMENTS="Nativerate/Nativerate.entitlements"
  if [ -d "$APP_PATH/Contents/Resources/LSOutput.driver" ]; then
    codesign --force --sign "$SIGN_ID" --options runtime --timestamp "$APP_PATH/Contents/Resources/LSOutput.driver"
  fi
  # Sparkle ships its helpers ad-hoc signed; sign them inside-out first (Sparkle docs, code signing).
  SPK="$APP_PATH/Contents/Frameworks/Sparkle.framework/Versions/B"
  if [ -d "$SPK" ]; then
    find "$SPK/XPCServices" -maxdepth 1 -name "*.xpc" -print0 2>/dev/null \
      | while IFS= read -r -d '' item; do
          codesign --force --sign "$SIGN_ID" --options runtime --timestamp "$item"
        done
    [ -e "$SPK/Autoupdate" ] && codesign --force --sign "$SIGN_ID" --options runtime --timestamp "$SPK/Autoupdate"
    [ -d "$SPK/Updater.app" ] && codesign --force --sign "$SIGN_ID" --options runtime --timestamp "$SPK/Updater.app"
  fi
  if [ -d "$APP_PATH/Contents/Frameworks" ]; then
    find "$APP_PATH/Contents/Frameworks" -maxdepth 2 \( -name "*.framework" -o -name "*.dylib" \) -print0 \
      | while IFS= read -r -d '' item; do
          codesign --force --sign "$SIGN_ID" --options runtime --timestamp "$item"
        done
  fi
  codesign --force --sign "$SIGN_ID" --options runtime --timestamp --entitlements "$ENTITLEMENTS" "$APP_PATH"
fi

codesign --verify --deep --strict --verbose=2 "$APP_PATH"
P="$APP_PATH/Contents/Resources/LSOutput.driver/Contents/Info.plist"
[ "$(stat -f %Lp "$P")" = 644 ] || { echo "error: LSOutput.driver Info.plist is not world-readable" >&2; exit 1; }

if [ -n "$NOTARY_PROFILE" ]; then
  NOTARY_ZIP="$DD/notary-submit.zip"
  ditto -c -k --keepParent "$APP_PATH" "$NOTARY_ZIP"
  echo "Submitting $APP.app for Apple notarization (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_PATH"
  xcrun stapler validate "$APP_PATH"
  spctl --assess --type execute --verbose=4 "$APP_PATH"
fi

if [ -n "$NOTARY_PROFILE" ]; then
  OPEN_STEP="2. Open $APP.app directly (signed and Apple-notarized; no Gatekeeper workaround needed)."
else
  OPEN_STEP="2. Right-click the app > Open the first time (or: xattr -dr com.apple.quarantine \"$APP.app\")."
fi

cat > "$OUT/README.txt" <<TXT
$APP ${VER:+$VER }(branch $(git rev-parse --abbrev-ref HEAD) of dizzysound/Nativerate, $COMMIT, Xcode build $(date '+%Y-%m-%d %H:%M')).
Universal (Apple Silicon and Intel). $SIGN_NOTE

1. Unzip anywhere local (/Applications or ~/Applications; not an iCloud-synced Desktop or Documents).
$OPEN_STEP
3. $RUN No setup script is needed.
4. Menu-bar item (a speaker icon; on a notched MacBook it can hide under the notch):
   Install Exclusive Mode Driver... (administrator password; audio restarts for a moment; it turns
   Exclusive Mode on). Allow Microphone and Automation.
Engine log: ~/Library/Logs/Nativerate-ExclusiveMode.log
Remove: menu Settings > Advanced > Exclusive Mode driver > Remove..., then delete the app.
If something goes wrong: menu About Nativerate > Export logs..., and send the zip with what you did.
TXT
# bench builds only: the tester brief from the private research repo (never in a RELEASE zip)
./scripts/typecheck/add_bench_brief.sh "$OUT"
TMPZIP="$DD/archive.zip"
(cd "$OUT" && ditto -c -k --sequesterRsrc . "$TMPZIP")
mv -f "$TMPZIP" "$DEST"
echo "$DEST"
