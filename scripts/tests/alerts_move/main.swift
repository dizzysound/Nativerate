import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

// first move: record before and target
check(AlertsMove.record(saved: nil, before: "dac", target: "spk") == ["dac", "spk"], "first move records [before, target]")
// already on the target: nothing to record
check(AlertsMove.record(saved: nil, before: "spk", target: "spk") == nil, "no record when before == target")
// same target again: keep the record
check(AlertsMove.record(saved: ["dac", "spk"], before: "spk", target: "spk") == nil, "same target keeps the record")
// second move to another device: before stays, target follows (the bug left [dac, spk], so restore saw cur != moved[1])
check(AlertsMove.record(saved: ["dac", "spk"], before: "spk", target: "hp") == ["dac", "hp"], "second move updates the target")
// malformed saved value is treated as none
check(AlertsMove.record(saved: ["x"], before: "dac", target: "spk") == ["dac", "spk"], "malformed record replaced")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("alerts_move: all passed")
