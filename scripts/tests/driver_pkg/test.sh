#!/bin/bash
# The driver .pkg must be built from a component plist with BundleIsRelocatable = false.
# (pkgbuild on macOS 15-26 defaults it to true; 27 defaults to false, so check the plist itself too.)
set -u
cd "$(dirname "$0")/../../.."
T=$(mktemp -d); trap "rm -rf $T" EXIT
B=$T/root/Library/Audio/Plug-Ins/HAL/LSOutput.driver/Contents
mkdir -p $B/MacOS; cp HALPlugin/Info.plist $B/Info.plist; : > $B/MacOS/LSOutput
fail=0
scripts/driver_pkg_component_plist.sh $T/root $T/c.plist || { echo "FAIL helper"; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c "Print :0:BundleIsRelocatable" $T/c.plist)" = false ] || { echo "FAIL BundleIsRelocatable is not false"; fail=1; }
/usr/bin/pkgbuild --root $T/root --component-plist $T/c.plist --identifier t.fixed --version 1 --install-location / $T/fixed.pkg >/dev/null 2>&1
pkgutil --expand $T/fixed.pkg $T/fixed
! grep -q "<relocate>" $T/fixed/PackageInfo || { echo "FAIL pkg lists a relocatable bundle"; fail=1; }
exit $fail
