#!/bin/zsh
# End-to-end signed, notarized, and stapled release pipeline for Nativerate.
# Produces in OUT_DIR (default: ./dist/<version>):
#   - Nativerate-<version>.dmg          (signed, notarized, stapled drag-and-drop disk image)
#   - Nativerate-<version>.zip          (contains notarized & stapled Nativerate.app + README.txt)
#   - appcast.xml                       (Sparkle update feed for that zip, signed with the update key)
#   - LSOutput-<driver-version>.pkg     (signed, notarized, stapled standalone HAL driver installer)
#
# Usage:
#   NOTARY_PROFILE="nativerate-notary" ./scripts/release.sh
#
# Environment overrides:
#   CODE_SIGN_IDENTITY  - "Developer ID Application: Name (TEAMID)" (auto-detected if omitted)
#   PKG_SIGN_IDENTITY   - "Developer ID Installer: Name (TEAMID)"   (auto-detected if omitted)
#   DEVELOPMENT_TEAM    - 10-char Apple Team ID                     (extracted from cert if omitted)
#   NOTARY_PROFILE      - keychain profile from `xcrun notarytool store-credentials`
#   OUT_DIR             - output directory (default: dist/v<MARKETING_VERSION>)
#   SKIP_TESTS          - set to 1 to skip pre-flight unit tests & HAL sanitizer checks
#   SKIP_PKG            - set to 1 to skip building standalone LSOutput-<ver>.pkg
#   SPARKLE_PUBLIC_ED_KEY - public key of the Sparkle update key (required; see docs/UPDATES.md)
#   SPARKLE_KEY_FILE / SPARKLE_KEY_ACCOUNT / SPARKLE_BIN - where the private key and sign_update are
set -euo pipefail

REPO_ROOT="${0:A:h:h}"
cd "$REPO_ROOT"

APP_VER=$(grep -m1 "MARKETING_VERSION" Nativerate.xcodeproj/project.pbxproj | sed 's/.*= \(.*\);/\1/')
DRV_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" HALPlugin/Info.plist)
OUT_DIR="${OUT_DIR:-$REPO_ROOT/dist/v${APP_VER}}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
SKIP_TESTS="${SKIP_TESTS:-}"
SKIP_PKG="${SKIP_PKG:-}"

detect_identity() {
    local prefix="$1"
    security find-identity -v -p basic 2>/dev/null \
        | grep "\"${prefix}:" \
        | head -n 1 \
        | sed -E 's/.*"([^"]+)".*/\1/' || true
}

APP_SIGN_ID="${CODE_SIGN_IDENTITY:-$(detect_identity "Developer ID Application")}"
PKG_SIGN_ID="${PKG_SIGN_IDENTITY:-$(detect_identity "Developer ID Installer")}"
DEV_TEAM="${DEVELOPMENT_TEAM:-$(echo "$APP_SIGN_ID" | sed -nE 's/.*\(([A-Z0-9]{10})\).*/\1/p')}"

if [ -z "$APP_SIGN_ID" ]; then
    echo "error: no 'Developer ID Application' certificate found in keychain." >&2
    echo "See docs/SIGNING-AND-NOTARIZATION.md for one-time setup." >&2
    exit 1
fi

echo "=== Nativerate v${APP_VER} (HAL driver ${DRV_VER}) Release ==="
echo "  App Identity : $APP_SIGN_ID"
echo "  Pkg Identity : ${PKG_SIGN_ID:-<none>}"
echo "  Team ID      : ${DEV_TEAM:-<unset>}"
echo "  Notary Prof  : ${NOTARY_PROFILE:-<disabled — local signed build only>}"
echo "  Output Dir   : $OUT_DIR"

if [ -z "$SKIP_TESTS" ]; then
    echo "=== Running pure-logic unit tests ==="
    ./scripts/tests/run.sh
    echo "=== Running HALPlugin ASan/UBSan + ThreadSanitizer checks ==="
    ./HALPlugin/test_sanitizers.sh
fi

mkdir -p "$OUT_DIR"
ZIP_OUT="$OUT_DIR/Nativerate-${APP_VER}.zip"
DMG_OUT="$OUT_DIR/Nativerate-${APP_VER}.dmg"
PKG_OUT="$OUT_DIR/LSOutput-${DRV_VER}.pkg"

echo "=== Building, signing, and notarizing Nativerate.app ==="
SPARKLE_TOOLS=$(mktemp -d /tmp/nativerate-sparkle.XXXX)
trap 'rm -rf "$SPARKLE_TOOLS"' EXIT
RELEASE=1 \
SPARKLE_BIN_OUT="$SPARKLE_TOOLS" \
CODE_SIGN_IDENTITY="$APP_SIGN_ID" \
DEVELOPMENT_TEAM="$DEV_TEAM" \
NOTARY_PROFILE="$NOTARY_PROFILE" \
./scripts/typecheck/make_xcode_dev_app.sh "$ZIP_OUT"

echo "=== Signing the Sparkle appcast ==="
SPARKLE_BIN="${SPARKLE_BIN:-$SPARKLE_TOOLS}" ./scripts/make_appcast.sh "$ZIP_OUT" "$OUT_DIR/appcast.xml"

WORK=$(mktemp -d /tmp/nativerate-dmg.XXXX)
trap 'rm -rf "$WORK" "$SPARKLE_TOOLS"' EXIT

echo "=== Packaging Nativerate-${APP_VER}.dmg ==="
ditto -x -k "$ZIP_OUT" "$WORK/unzipped"
mkdir -p "$WORK/dmg-root"
ditto "$WORK/unzipped/Nativerate.app" "$WORK/dmg-root/Nativerate.app"
ln -s /Applications "$WORK/dmg-root/Applications"

rm -f "$DMG_OUT"
hdiutil create \
    -volname "Nativerate ${APP_VER}" \
    -srcfolder "$WORK/dmg-root" \
    -ov -format UDZO \
    "$DMG_OUT"

codesign --force --sign "$APP_SIGN_ID" --timestamp "$DMG_OUT"

if [ -n "$NOTARY_PROFILE" ]; then
    echo "=== Notarizing and stapling DMG ==="
    xcrun notarytool submit "$DMG_OUT" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG_OUT"
    xcrun stapler validate "$DMG_OUT"
    spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_OUT"
fi

if [ -z "$SKIP_PKG" ]; then
    if [ -n "$PKG_SIGN_ID" ]; then
        echo "=== Building, signing, and notarizing LSOutput-${DRV_VER}.pkg ==="
        SIGN_IDENTITY="$APP_SIGN_ID" \
        PKG_SIGN_IDENTITY="$PKG_SIGN_ID" \
        NOTARY_PROFILE="$NOTARY_PROFILE" \
        ./scripts/make_driver_pkg.sh "$PKG_OUT"
    else
        echo "note: skipping signed .pkg (no 'Developer ID Installer' certificate in keychain)"
    fi
fi

echo "=== Release artifacts ready ==="
ls -lh "$OUT_DIR"
