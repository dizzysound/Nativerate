import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

let me: pid_t = 100
func fresh(hog: Bool = true, rate: Double = 96000) -> FormatGuard {
    var g = FormatGuard(ownPid: me)
    g.expect(DACState(rate: rate, hogOwner: hog ? me : -1))
    return g
}
func twice(_ g: inout FormatGuard, _ s: DACState) -> FormatGuardNotice? {
    _ = g.observe(s); return g.observe(s)
}

// no change: nothing, however often we poll
var g = fresh()
for _ in 0..<5 { check(g.observe(DACState(rate: 96000, hogOwner: me)) == nil, "steady state is quiet") }

// a rate change needs two matching polls
g = fresh()
check(g.observe(DACState(rate: 44100, hogOwner: me)) == nil, "first poll of a change is held back")
let n1 = g.observe(DACState(rate: 44100, hogOwner: me))
check(n1?.rateChanged == true && n1?.hogLost == false, "second poll reports the rate change")
check(n1?.observedRate == 44100 && n1?.expectedRate == 96000, "notice carries both rates")
// one notice per change: no more while it stays the same
for _ in 0..<5 { check(g.observe(DACState(rate: 44100, hogOwner: me)) == nil, "no repeat notice for the same change") }
// a further change is a new notice
check(twice(&g, DACState(rate: 48000, hogOwner: me))?.observedRate == 48000, "a second, different change reports again")
// back to expected, then the same change again: reported again
check(g.observe(DACState(rate: 96000, hogOwner: me)) == nil, "back to expected is quiet")
check(twice(&g, DACState(rate: 44100, hogOwner: me)) != nil, "a repeat after recovery reports again")

// a flicker (one poll) never reports
g = fresh()
check(g.observe(DACState(rate: 44100, hogOwner: me)) == nil, "flicker poll 1")
check(g.observe(DACState(rate: 96000, hogOwner: me)) == nil, "flicker back")
check(g.observe(DACState(rate: 44100, hogOwner: me)) == nil, "flicker again starts over")

// the engine's own switch: expect() before the next polls
g = fresh()
_ = g.observe(DACState(rate: 44100, hogOwner: me))
g.expect(DACState(rate: 44100, hogOwner: me))
check(twice(&g, DACState(rate: 44100, hogOwner: me)) == nil, "own switch is not a change")

// another process takes the hog
g = fresh()
let n2 = twice(&g, DACState(rate: 96000, hogOwner: 555))
check(n2?.hogLost == true && n2?.rateChanged == false && n2?.otherOwner == 555, "hog taken by pid 555")
check(FormatGuard.text(n2!, dacName: "Babyface").contains("process 555"), "text names the process")
// hog dropped (nobody holds it)
g = fresh()
let n3 = twice(&g, DACState(rate: 96000, hogOwner: -1))
check(n3?.hogLost == true && n3?.otherOwner == nil, "hog released by someone: no other owner named")
// rate and hog together: one notice
g = fresh()
let n4 = twice(&g, DACState(rate: 48000, hogOwner: 7))
check(n4?.rateChanged == true && n4?.hogLost == true, "rate and hog in one notice")

// shared mode (engine does not hog): hog owner is not watched, rate is
g = fresh(hog: false)
check(twice(&g, DACState(rate: 96000, hogOwner: 555)) == nil, "no hog expected: other owner is not a change")
check(twice(&g, DACState(rate: 44100, hogOwner: 555))?.rateChanged == true, "rate still watched without hog")

// unknown hog read and unreadable rate are ignored
g = fresh()
check(twice(&g, DACState(rate: 96000, hogOwner: HogMode.unknown)) == nil, "unknown hog read is not a change")
check(g.observe(nil) == nil && g.observe(DACState(rate: 0, hogOwner: me)) == nil, "unreadable state is ignored")
// tolerance
check(twice(&g, DACState(rate: 96000.3, hogOwner: me)) == nil, "sub-Hz difference is not a change")
// not armed
var idle = FormatGuard(ownPid: me)
check(twice(&idle, DACState(rate: 1, hogOwner: 5)) == nil, "no expectation, no notice")
g = fresh(); g.reset()
check(twice(&g, DACState(rate: 1, hogOwner: 5)) == nil, "reset disarms")

// deviates(): true only for a rate or hog difference, so a cleared deviation can be told from a quiet one
g = fresh()
check(!g.deviates(DACState(rate: 96000, hogOwner: me)), "expected state does not deviate")
check(g.deviates(DACState(rate: 48000, hogOwner: me)), "rate change deviates")
check(g.deviates(DACState(rate: 96000, hogOwner: 5)), "lost hog deviates")
check(!g.deviates(nil) && !g.deviates(DACState(rate: 96000, hogOwner: HogMode.unknown)), "unreadable state does not deviate")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("format_guard: all passed")
