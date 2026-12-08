#!/bin/zsh
# driver_pkg_component_plist.sh <root> <out.plist>
# Component plist for pkgbuild: every bundle in <root> gets BundleIsRelocatable = false.
# pkgbuild defaults it to true; installer(8) would then move the payload onto another copy of the
# same bundle id (the LSOutput.driver inside Nativerate.app) instead of /Library/Audio/Plug-Ins/HAL.
set -euo pipefail
ROOT=${1:?usage: driver_pkg_component_plist.sh <root> <out.plist>}
PLIST=${2:?usage: driver_pkg_component_plist.sh <root> <out.plist>}
/usr/bin/pkgbuild --analyze --root "$ROOT" "$PLIST" >/dev/null
n=$(/usr/libexec/PlistBuddy -c "Print" "$PLIST" | grep -c "RootRelativeBundlePath" || true)
[ "$n" -gt 0 ] || { echo "error: pkgbuild found no bundle in $ROOT" >&2; exit 1; }
for ((i = 0; i < n; i++)); do
    /usr/libexec/PlistBuddy -c "Set :$i:BundleIsRelocatable false" "$PLIST" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Add :$i:BundleIsRelocatable bool false" "$PLIST"
done
