#!/bin/bash
# add_bench_brief.sh <out-dir> — bench builds only: copy the tester brief (from the private research
# repo beside this one, or $BENCH_BRIEF) into <out-dir> and point the README at it.
# With RELEASE set it does nothing: the public release zip must never carry the brief.
set -euo pipefail
OUT=${1:?usage: add_bench_brief.sh <out-dir>}
[ -z "${RELEASE:-}" ] || exit 0
BRIEF="${BENCH_BRIEF:-../Nativerate-research/renderer-engine/BENCH-BRIEF.md}"
if [ -f "$BRIEF" ]; then
  cp "$BRIEF" "$OUT/BENCH-BRIEF.md"
  echo "What to test, the rules and what is already known: BENCH-BRIEF.md." >> "$OUT/README.txt"
fi
