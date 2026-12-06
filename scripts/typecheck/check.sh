#!/bin/bash
# Symlink the app's sources into the package and compile them.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p Sources/Nativerate
rm -f Sources/Nativerate/*.swift
for f in ../../Nativerate/*.swift; do
  ln -s "../../$f" "Sources/Nativerate/$(basename "$f")"
done
swift build
