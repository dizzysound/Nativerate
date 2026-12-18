#!/usr/bin/env bash
# Update the Homebrew cask for a published release.
# Usage: scripts/bump_cask.sh <version> [path-to-homebrew-tap-clone]
# Downloads the release DMG, computes its sha256 and rewrites Casks/nativerate.rb
# in the tap clone (default: ../homebrew-tap). Does not commit or push.
set -euo pipefail
VER="${1:?usage: bump_cask.sh <version> [tap-dir]}"
TAP="${2:-$(cd "$(dirname "$0")/../.." && pwd)/homebrew-tap}"
CASK="$TAP/Casks/nativerate.rb"
[ -f "$CASK" ] || { echo "no cask at $CASK" >&2; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
gh release download "v$VER" -R dizzysound/Nativerate -p "Nativerate-$VER.dmg" -D "$TMP"
SHA=$(shasum -a 256 "$TMP/Nativerate-$VER.dmg" | awk '{print $1}')
sed -i.bak -E "s/^(  version )\".*\"/\1\"$VER\"/; s/^(  sha256 )\".*\"/\1\"$SHA\"/" "$CASK"
rm -f "$CASK.bak"
echo "cask -> version $VER, sha256 $SHA"
