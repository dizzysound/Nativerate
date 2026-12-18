#!/bin/bash
# Writes the Sparkle appcast for one release zip, signed with the owner's EdDSA key.
#
# Usage: scripts/make_appcast.sh <Nativerate-X.zip> [appcast.xml]
#   The appcast goes next to the zip unless a second path is given. Upload it to the GitHub
#   release as "appcast.xml": the app reads releases/latest/download/appcast.xml.
#
# Environment:
#   SPARKLE_BIN       directory that holds Sparkle's sign_update (default: found in Xcode's package
#                     artifacts, or in $HOME/Developer/tools/sparkle/bin)
#   SPARKLE_KEY_FILE  private key file (default: the key "ed25519" in the login keychain, made once
#                     with Sparkle's generate_keys)
#   SPARKLE_KEY_ACCOUNT  keychain account name for that key (default: ed25519)
#   DOWNLOAD_BASE     where the zip is served from (default: the GitHub release page for the version)
set -euo pipefail

ZIP="${1:?usage: make_appcast.sh <Nativerate-X.zip> [appcast.xml]}"
OUT="${2:-$(dirname "$ZIP")/appcast.xml}"

find_sign_update() {
  if [ -n "${SPARKLE_BIN:-}" ]; then echo "$SPARKLE_BIN/sign_update"; return; fi
  local f
  f=$(find "$HOME/Library/Developer/Xcode/DerivedData" "$HOME/Developer/tools/sparkle" -path '*bin/sign_update' -type f 2>/dev/null | head -n 1 || true)
  echo "$f"
}
SIGN_UPDATE=$(find_sign_update)
if [ -z "$SIGN_UPDATE" ] || [ ! -x "$SIGN_UPDATE" ]; then
  echo "error: Sparkle's sign_update not found. Build the app once in Xcode (it fetches Sparkle) or set SPARKLE_BIN." >&2
  exit 1
fi

TMP=$(mktemp -d /tmp/nativerate-appcast.XXXX)
trap 'rm -rf "$TMP"' EXIT
ditto -x -k "$ZIP" "$TMP"
PLIST="$TMP/Nativerate.app/Contents/Info.plist"
[ -f "$PLIST" ] || { echo "error: $ZIP has no Nativerate.app at its top level" >&2; exit 1; }
pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST"; }
SHORT=$(pb CFBundleShortVersionString)
BUILD=$(pb CFBundleVersion)
MINOS=$(pb LSMinimumSystemVersion)
PUBKEY=$(pb SUPublicEDKey 2>/dev/null || true)
if [ -z "$PUBKEY" ]; then
  echo "error: the app in $ZIP has an empty SUPublicEDKey. Build with SPARKLE_PUBLIC_ED_KEY set to the public key." >&2
  exit 1
fi

SIGN_ARGS=("$ZIP")
if [ -n "${SPARKLE_KEY_FILE:-}" ]; then SIGN_ARGS+=(--ed-key-file "$SPARKLE_KEY_FILE"); else SIGN_ARGS+=(--account "${SPARKLE_KEY_ACCOUNT:-ed25519}"); fi
# sign_update prints the signature attribute: sparkle:edSignature="..." (plus a length attribute)
SIG_OUT=$("$SIGN_UPDATE" "${SIGN_ARGS[@]}")
ED_SIG=$(printf '%s' "$SIG_OUT" | sed -nE 's/.*sparkle:edSignature="([^"]+)".*/\1/p')
[ -n "$ED_SIG" ] || { echo "error: no edSignature in sign_update output" >&2; exit 1; }
# The signature must verify under the public key bundled in the app, or Sparkle rejects the update.
HERE=$(cd "$(dirname "$0")" && pwd)
swift "$HERE/verify_ed_signature.swift" "$ZIP" "$PUBKEY" "$ED_SIG" \
  || { echo "error: the signature does not match the app's SUPublicEDKey. Check SPARKLE_KEY_FILE / SPARKLE_KEY_ACCOUNT." >&2; exit 1; }
LENGTH=$(stat -f%z "$ZIP")

TAG="v${SHORT}"
BASE="${DOWNLOAD_BASE:-https://github.com/dizzysound/Nativerate/releases/download/${TAG}}"
URL="${BASE}/$(basename "$ZIP")"
DATE=$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")

cat > "$OUT" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Nativerate</title>
    <item>
      <title>Version ${SHORT}</title>
      <pubDate>${DATE}</pubDate>
      <link>https://github.com/dizzysound/Nativerate/releases/tag/${TAG}</link>
      <sparkle:version>${BUILD}</sparkle:version>
      <sparkle:shortVersionString>${SHORT}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>${MINOS}</sparkle:minimumSystemVersion>
      <enclosure url="${URL}" length="${LENGTH}" type="application/octet-stream" sparkle:edSignature="${ED_SIG}" />
    </item>
  </channel>
</rss>
XML
echo "wrote $OUT (version ${SHORT}, build ${BUILD})"
