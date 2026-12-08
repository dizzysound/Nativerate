import Foundation

// Run: scripts/tests/run.sh
var failed = 0
func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
    if got != want { print("FAIL \(name): got \(got), want \(want)"); failed += 1 } else { print("ok   \(name)") }
}

// Arrival numbers from the log observer (wall-clock dates play no part, so a clock set back changes nothing).
let t0: UInt64 = 1_000
var f = StatFreshness()
check("nothing applied yet: any line is fresh", f.isFresh(lineOrder: t0, alreadySwitched: false), true)

// track 1 (96 kHz) line at t0 is applied; the track changes to a 44.1 kHz stream whose line is late
f.noteApplied(lineOrder: t0)
check("previous track's line is stale on the new track", f.isFresh(lineOrder: t0, alreadySwitched: false), false)
check("an older line is stale too", f.isFresh(lineOrder: (t0 - 1), alreadySwitched: false), false)
check("the new track's line (later) is fresh", f.isFresh(lineOrder: (t0 + 2), alreadySwitched: false), true)
check("a switched track may read its own line again", f.isFresh(lineOrder: t0, alreadySwitched: true), true)

f.noteApplied(lineOrder: (t0 + 2))
check("the newer line is now the applied one", f.isFresh(lineOrder: (t0 + 2), alreadySwitched: false), false)
f.noteApplied(lineOrder: t0)
check("an older note never moves the mark back", f.isFresh(lineOrder: (t0 + 1), alreadySwitched: false), false)

check("a line without an arrival number is fresh", f.isFresh(lineOrder: nil, alreadySwitched: false), true)
f.noteApplied(lineOrder: nil)
check("noting a line without a number keeps the mark", f.isFresh(lineOrder: (t0 + 2), alreadySwitched: false), false)

if failed > 0 { print("\(failed) failed"); exit(1) }
print("all passed")
