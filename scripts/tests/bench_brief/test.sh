#!/bin/bash
# The release zip must not carry BENCH-BRIEF.md; a bench build still does.
set -u
cd "$(dirname "$0")/../../.."
S=scripts/typecheck/add_bench_brief.sh
T=$(mktemp -d) || exit 1
trap 'rm -rf -- "$T"' EXIT
echo secret > "$T/brief.md"
fail=0
for mode in bench release; do
  mkdir -p "$T/$mode"; echo readme > "$T/$mode/README.txt"
  if [ "$mode" = release ]; then RELEASE=1 BENCH_BRIEF="$T/brief.md" "$S" "$T/$mode"; else RELEASE= BENCH_BRIEF="$T/brief.md" "$S" "$T/$mode"; fi
done
[ -f "$T/bench/BENCH-BRIEF.md" ] || { echo "FAIL bench build lost the brief"; fail=1; }
grep -q BENCH-BRIEF "$T/bench/README.txt" || { echo "FAIL bench README lacks the brief line"; fail=1; }
[ ! -e "$T/release/BENCH-BRIEF.md" ] || { echo "FAIL release build carries BENCH-BRIEF.md"; fail=1; }
! grep -q BENCH-BRIEF "$T/release/README.txt" || { echo "FAIL release README mentions the brief"; fail=1; }
exit $fail
