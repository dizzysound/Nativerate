import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

let held = ExclusiveReadings<String>(dacHeld: true, offGrid: true, nearGrid: 16, soundCheck: "sc")
check(held.offGrid && held.nearGrid == 16 && held.soundCheck == "sc", "readings pass through while a DAC is held")
let standard = ExclusiveReadings<String>(dacHeld: false, offGrid: true, nearGrid: 16, soundCheck: "sc")
check(!standard.offGrid, "offGrid hidden in Standard Mode")
check(standard.nearGrid == 0, "nearGrid hidden in Standard Mode")
check(standard.soundCheck == nil, "stale Sound Check hidden in Standard Mode (live preference answers)")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("exclusive_readings: all passed")
