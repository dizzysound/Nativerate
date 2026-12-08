import Foundation

// Run: scripts/tests/run.sh
var failed = 0
func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
    if got != want { print("FAIL \(name): got \(got), want \(want)"); failed += 1 } else { print("ok   \(name)") }
}

let t0 = Date(timeIntervalSince1970: 1_000)
var f = StatFreshness()
check("nothing applied yet: any line is fresh", f.isFresh(lineDate: t0, alreadySwitched: false), true)

// track 1 (96 kHz) line at t0 is applied; the track changes to a 44.1 kHz stream whose line is late
f.noteApplied(lineDate: t0)
check("previous track's line is stale on the new track", f.isFresh(lineDate: t0, alreadySwitched: false), false)
check("an older line is stale too", f.isFresh(lineDate: t0.addingTimeInterval(-1), alreadySwitched: false), false)
check("the new track's line (later) is fresh", f.isFresh(lineDate: t0.addingTimeInterval(1.5), alreadySwitched: false), true)
check("a switched track may read its own line again", f.isFresh(lineDate: t0, alreadySwitched: true), true)

f.noteApplied(lineDate: t0.addingTimeInterval(1.5))
check("the newer line is now the applied one", f.isFresh(lineDate: t0.addingTimeInterval(1.5), alreadySwitched: false), false)
f.noteApplied(lineDate: t0)
check("an older note never moves the mark back", f.isFresh(lineDate: t0.addingTimeInterval(1), alreadySwitched: false), false)

if failed > 0 { print("\(failed) failed"); exit(1) }
print("all passed")
