#!/bin/zsh
# Build (and optionally sign + notarize + staple) a standalone macOS installer .pkg
# for LSOutput.driver (/Library/Audio/Plug-Ins/HAL/LSOutput.driver).
#
# Usage:
#   ./scripts/make_driver_pkg.sh [output.pkg]
#
# Optional signing & notarization:
#   SIGN_IDENTITY="Developer ID Application: ..." \
#   PKG_SIGN_IDENTITY="Developer ID Installer: ..." \
#   NOTARY_PROFILE="nativerate-notary" \
#   ./scripts/make_driver_pkg.sh [output.pkg]
#
# When NOTARY_PROFILE is set (or AUTO_SIGN=1), Developer ID Application & Installer
# identities are auto-detected from the login keychain if not explicitly provided.
set -euo pipefail

REPO_ROOT="${0:A:h:h}"
HAL_DIR="$REPO_ROOT/HALPlugin"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$HAL_DIR/Info.plist")
OUT_PKG="${1:-$REPO_ROOT/LSOutput-${VERSION}.pkg}"

SIGN_ID="${SIGN_IDENTITY:-}"
PKG_SIGN_ID="${PKG_SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
AUTO_SIGN="${AUTO_SIGN:-}"

detect_identity() {
    local prefix="$1"
    security find-identity -v -p basic 2>/dev/null \
        | grep "\"${prefix}:" \
        | head -n 1 \
        | sed -E 's/.*"([^"]+)".*/\1/' || true
}

if [ -n "$NOTARY_PROFILE" ] || [ -n "$AUTO_SIGN" ]; then
    if [ -z "$SIGN_ID" ]; then
        SIGN_ID=$(detect_identity "Developer ID Application")
    fi
    if [ -z "$PKG_SIGN_ID" ]; then
        PKG_SIGN_ID=$(detect_identity "Developer ID Installer")
    fi
fi

if [ -n "$NOTARY_PROFILE" ]; then
    [ -n "$SIGN_ID" ] && [ "$SIGN_ID" != "-" ] || {
        echo "error: NOTARY_PROFILE requires a Developer ID Application certificate (set SIGN_IDENTITY)" >&2
        exit 1
    }
    [ -n "$PKG_SIGN_ID" ] || {
        echo "error: NOTARY_PROFILE requires a Developer ID Installer certificate (set PKG_SIGN_IDENTITY)" >&2
        exit 1
    }
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

ROOT="$WORK/root"
SCRIPTS="$WORK/scripts"
mkdir -p "$ROOT/Library/Audio/Plug-Ins/HAL" "$SCRIPTS"

OUT_DIR="$ROOT/Library/Audio/Plug-Ins/HAL" SIGN_IDENTITY="${SIGN_ID:--}" "$HAL_DIR/build.sh"
codesign --verify --deep --strict "$ROOT/Library/Audio/Plug-Ins/HAL/LSOutput.driver"

cat > "$SCRIPTS/postinstall" <<'EOF'
#!/bin/sh
set -eu
DST="/Library/Audio/Plug-Ins/HAL/LSOutput.driver"
/usr/bin/xattr -cr "$DST" || true
/usr/sbin/chown -R root:wheel "$DST"
/bin/chmod -R a+rX "$DST"
# macOS refuses the kickstart under SIP (14.4 and later)
/bin/launchctl kickstart -kp system/com.apple.audio.coreaudiod || /usr/bin/killall coreaudiod || true
exit 0
EOF
chmod +x "$SCRIPTS/postinstall"

# not relocatable: installer(8) must not move the payload onto the LSOutput.driver inside Nativerate.app
"$REPO_ROOT/scripts/driver_pkg_component_plist.sh" "$ROOT" "$WORK/component.plist"

ARGS=(
    --root "$ROOT"
    --component-plist "$WORK/component.plist"
    --scripts "$SCRIPTS"
    --identifier "com.dizzysound.LSOutput.pkg"
    --version "$VERSION"
    --install-location "/"
)
if [ -n "$PKG_SIGN_ID" ]; then
    ARGS+=(--sign "$PKG_SIGN_ID" --timestamp)
fi

/usr/bin/pkgbuild "${ARGS[@]}" "$OUT_PKG"

if [ -n "$PKG_SIGN_ID" ]; then
    pkgutil --check-signature "$OUT_PKG"
fi

if [ -n "$NOTARY_PROFILE" ]; then
    echo "Submitting $OUT_PKG for Apple notarization (profile: $NOTARY_PROFILE)..."
    xcrun notarytool submit "$OUT_PKG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$OUT_PKG"
    xcrun stapler validate "$OUT_PKG"
    spctl --assess --type install --verbose=4 "$OUT_PKG"
fi

echo "Built driver installer package: $OUT_PKG"
