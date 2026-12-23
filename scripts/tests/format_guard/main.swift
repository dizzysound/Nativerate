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

// physical-only drift: same rate and hog, different depth or mixability
func exclusive() -> FormatGuard {
    var g = FormatGuard(ownPid: me)
    g.expect(DACState(rate: 96000, hogOwner: me, physicalBits: 24, nonMixable: true))
    return g
}
func at(bits: UInt32? = 24, nonMixable: Bool? = true, owner: pid_t = me) -> DACState {
    DACState(rate: 96000, hogOwner: owner, physicalBits: bits, nonMixable: nonMixable)
}
g = exclusive()
check(twice(&g, at()) == nil, "same physical format is quiet")
let depth = twice(&g, at(bits: 16))
check(depth?.bitsChanged == true && depth?.rateChanged == false && depth?.hogLost == false, "depth-only change is reported")
check(depth.map { FormatGuard.text($0, dacName: "X") } == "X: another app changed it from 24-bit to 16-bit.", "depth wording")
g = exclusive()
let mix = twice(&g, at(nonMixable: false))
check(mix?.mixabilityLost == true && mix?.bitsChanged == false, "mixability loss is reported")
check(mix.map { FormatGuard.text($0, dacName: "X") } == "X: it is no longer in the non-mixable format.", "mixability wording")
if let mix {
    check(g.stillMatches(mix, at(nonMixable: false)), "the reported mixability loss still matches")
    check(!g.stillMatches(mix, at()), "a cleared mixability loss is stale")
    var other = at(nonMixable: false)
    other.rate += 48000
    check(!g.stillMatches(mix, other), "a rate change makes it stale")
}
g = exclusive()
check(twice(&g, at(bits: nil, nonMixable: nil)) == nil && !g.deviates(at(bits: nil, nonMixable: nil)), "unread physical format is not a change")

// a competing process taking over from another is stale for Restore
g = exclusive()
let held = twice(&g, at(owner: 555))!
check(held.otherOwner == 555 && g.stillMatches(held, at(owner: 555)), "the reported owner still matches")
check(!g.stillMatches(held, at(owner: 666)), "owner 555 -> 666 is stale")
check(!g.stillMatches(held, at()), "a cleared deviation is stale")
check(!g.stillMatches(held, at(bits: 16, owner: 555)), "a further depth change is stale")
g = exclusive()
let shallow = twice(&g, at(bits: 16))!
check(g.stillMatches(shallow, at(bits: 16)) && !g.stillMatches(shallow, at(bits: 32)), "another depth is stale")

check(FormatGuard.mayRestore(.free, ownPid: me) && FormatGuard.mayRestore(.owned(me), ownPid: me)
      && FormatGuard.mayRestore(.unsupported, ownPid: me), "restore allowed when free, ours or without hog mode")
check(!FormatGuard.mayRestore(.owned(555), ownPid: me) && !FormatGuard.mayRestore(.unreadable(-1), ownPid: me), "no restore on a foreign or unreadable owner")

// set-up does not try for a DAC that is held but idle
check(FormatGuard.isBusy(.owned(555), running: false, ownPid: me) && FormatGuard.isBusy(.unreadable(-1), running: false, ownPid: me), "an idle DAC with a foreign or unreadable owner is busy")
check(FormatGuard.isBusy(.free, running: true, ownPid: me), "a DAC another client plays to is busy")
check(!FormatGuard.isBusy(.free, running: false, ownPid: me) && !FormatGuard.isBusy(.owned(me), running: false, ownPid: me)
      && !FormatGuard.isBusy(.unsupported, running: false, ownPid: me), "an idle DAC that is free, ours or without hog mode is not busy")

// a restart asks who holds the DAC again between the stop and the start
var owner = HogMode.Status.free, calls: [String] = []
func restarted(takenByStop: Bool) -> Bool {
    calls = []
    return FormatGuard.restart(mayStart: { FormatGuard.mayRestore(owner, ownPid: me) },
                               stop: { calls.append("stop"); if takenByStop { owner = .owned(555) } },
                               start: { calls.append("start") })
}
check(restarted(takenByStop: false) && calls == ["stop", "start"], "a free DAC is stopped and started")
check(!restarted(takenByStop: true) && calls == ["stop"], "a DAC taken as the stop released it is not started")
check(!restarted(takenByStop: false) && calls.isEmpty, "a held DAC is neither stopped nor started")

// a Play is checked against the device it would be heard on
check(FormatGuard.heardOn(currentDefault: 3, ls: 3, dac: 7) == 7, "a Play into the virtual device is heard on the DAC behind it")
check(FormatGuard.heardOn(currentDefault: 9, ls: 3, dac: 7) == 9 && FormatGuard.heardOn(currentDefault: 7, ls: 3, dac: 7) == 7, "else it is heard on the default output")
check(FormatGuard.heardOn(currentDefault: 3, ls: 3, dac: 0) == 0, "a virtual device with no DAC behind it is heard nowhere")

// the engine's calls finish later on the main queue: a call made meanwhile wins
var order = GuardOrder()
var began = order.begin()
check(order.paused && !order.ended(since: began), "begin() takes the DAC and stays paused")
order.suspend()
check(order.paused && !order.ended(since: began), "a switch after begin() keeps the DAC and stays paused")
var settled = order.expect()
check(order.paused, "expect() does not unpause before it is confirmed")
check(order.confirm(settled) && !order.paused, "expect() unpauses when nothing came after it")
settled = order.expect()
order.suspend()
check(!order.confirm(settled) && order.paused, "a switch after expect() makes it stale")
settled = order.expect()
order.end()
check(!order.confirm(settled) && order.paused, "letting go after expect() makes it stale")
began = order.begin()
order.end()
check(order.ended(since: began), "letting go after begin() wins")
began = order.begin()
check(!order.ended(since: began), "an earlier end() does not stop a new begin()")
order.resume()
check(!order.paused, "resume() unpauses at once")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("format_guard: all passed")
