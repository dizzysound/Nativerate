import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

func input(track: Double? = 96000, bits: Int? = 24, lossy: Bool = false, dac: Double? = 96000, dacBits: Int? = 24,
           float: Bool = false, held: Bool = true, hogged: Bool = true, nonMixable: Bool = true, changed: Bool = false) -> SignalPath.Input {
    .init(dacHeld: held, trackRate: track, trackBits: bits, lossy: lossy, dacRate: dac, dacBits: dacBits,
          dacFloat: float, hogged: hogged, nonMixable: nonMixable, samplesChanged: changed)
}

let bp = SignalPath(input())
check(bp.state == .bitPerfect, "same rate, hogged, integer: bit-perfect")
check(bp.line == "Track 96/24 → DAC 96/24 integer, hogged", "line text: \(bp.line ?? "nil")")
check(bp.symbol == "checkmark" && bp.word == "bit-perfect", "bit-perfect mark and word")

check(SignalPath(input(held: false)).state == .idle && SignalPath(input(held: false)).line == nil, "no DAC held: idle, no line")
check(SignalPath(input(track: nil)).state == .idle, "no track: idle")
check(SignalPath(input(dac: nil)).state == .idle, "DAC format unknown: idle")

let lossy = SignalPath(input(track: 44100, bits: nil, lossy: true, dac: 44100, dacBits: 24))
check(lossy.state == .lossy, "lossy source")
check(lossy.line == "Track lossy 44.1 → DAC 44.1/24 integer, hogged", "lossy line: \(lossy.line ?? "nil")")

let rs = SignalPath(input(track: 44100, bits: 16, dac: 48000, dacBits: 24))
check(rs.state == .resampled, "rates differ: resampled")
check(rs.line == "Track 44.1/16 → DAC 48/24 integer, hogged", "resampled line: \(rs.line ?? "nil")")

check(SignalPath(input(changed: true)).state == .altered, "known sample change: altered")
check(SignalPath(input(hogged: false)).state == .altered, "not hogged: altered")
check(SignalPath(input(hogged: false)).line == "Track 96/24 → DAC 96/24 integer, not hogged", "not hogged line")
check(SignalPath(input(nonMixable: false)).state == .altered, "mixable format: altered")
check(SignalPath(input(dacBits: 32, float: true)).line == "Track 96/24 → DAC 96/32 float, hogged", "float DAC line")
check(SignalPath(input(bits: nil, dacBits: nil)).line == "Track 96 → DAC 96, hogged", "unknown depths drop the /bits")
check(SignalPath(input(track: 88200, bits: 24, dac: 88200)).line?.hasPrefix("Track 88.2/24 → DAC 88.2/24") == true, "88.2 shown")
check(SignalPath(input(lossy: true, changed: true)).state == .lossy, "lossy beats altered")
check(SignalPath(input(track: 44100, dac: 48000, changed: true)).state == .resampled, "resampled beats altered")
check(SignalPath(input(bits: 24, dacBits: 16)).state == .altered, "DAC depth below track depth: altered")
check(SignalPath(input(bits: 16, dacBits: 24)).state == .bitPerfect, "DAC depth above track depth: bit-perfect")
check(SignalPath(input(bits: nil)).state == .altered, "track depth unknown: no bit-perfect claim")
check(SignalPath(input(dacBits: nil)).state == .altered, "DAC depth unknown: no bit-perfect claim")
let marks = Set([SignalPath.State.lossy, .resampled, .altered, .bitPerfect].map { s -> String in
    var i = input(); switch s { case .lossy: i.lossy = true; case .resampled: i.dacRate = 48000; case .altered: i.hogged = false; default: break }
    return SignalPath(i).symbol! })
check(marks.count == 4, "each state has its own mark shape")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("signal_path: all passed")
