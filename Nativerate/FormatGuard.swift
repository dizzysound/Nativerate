//
//  FormatGuard.swift
//  Nativerate
//
//  Format guard, pure logic: decides when another app has changed the DAC's nominal rate, bit depth
//  or mixability, or taken (or dropped) its hog while the engine holds the DAC. It reports each change once and never acts
//  by itself: the user's Restore button does. No Core Audio here, so scripts/tests can run it.
//

import CoreAudio
import Foundation

/// What the guard reads from the DAC. `hogOwner`: -1 nobody; `HogMode.unknown` the read failed.
struct DACState: Equatable {
    var rate: Double
    var hogOwner: pid_t
    /// The stream's physical format; nil when it could not be read.
    var physicalBits: UInt32? = nil
    var nonMixable: Bool? = nil
}

struct FormatGuardNotice: Equatable {
    var rateChanged: Bool
    var hogLost: Bool
    /// The pid that holds the DAC now, when it is another process.
    var otherOwner: pid_t?
    var observedRate: Double
    var expectedRate: Double
    /// The observed physical format, and the depth the engine set.
    var physicalBits: UInt32? = nil
    var nonMixable: Bool? = nil
    var expectedBits: UInt32? = nil
    var bitsChanged = false
    var mixabilityLost = false
}

/// The order of the engine's calls to the watcher. begin() and expect() finish later on the main queue,
/// where a call made after them has to win.
struct GuardOrder {
    /// No detection: set from the call on, until an expect() that is still the last call is confirmed.
    private(set) var paused = false
    private var calls = 0
    private var lastEnd = 0

    mutating func begin() -> Int { calls += 1; paused = true; return calls }
    mutating func suspend() { calls += 1; paused = true }
    mutating func end() { calls += 1; paused = true; lastEnd = calls }
    mutating func resume() { calls += 1; paused = false }
    mutating func expect() -> Int { calls += 1; return calls }

    /// True when end() came after `call`: a begin() that old must not take the DAC up again.
    func ended(since call: Int) -> Bool { lastEnd > call }

    /// Unpauses for the expect() that took `call`. False when a later call made it stale.
    mutating func confirm(_ call: Int) -> Bool {
        guard call == calls else { return false }
        paused = false
        return true
    }
}

struct FormatGuard {
    /// Consecutive polls that must show the same deviation before it is reported. The engine's own
    /// switches set the rate, then record it; this keeps a poll in between from raising a notice.
    static let confirmations = 2
    static let rateTolerance = 0.5 // Hz

    private(set) var expected: DACState?
    private let ownPid: pid_t
    private var candidate: DACState?
    private var candidateCount = 0
    private var reported: DACState?

    init(ownPid: pid_t) { self.ownPid = ownPid }

    var expectsHog: Bool { expected.map { $0.hogOwner == ownPid } ?? false }

    /// The engine set this state itself (take the DAC, switch the rate). Forgets earlier notices.
    mutating func expect(_ s: DACState) {
        expected = s
        candidate = nil; candidateCount = 0; reported = nil
    }

    mutating func reset() {
        expected = nil
        candidate = nil; candidateCount = 0; reported = nil
    }

    /// What differs from the expected state. An unread value never counts.
    private func differences(_ s: DACState, _ exp: DACState) -> (rate: Bool, hog: Bool, bits: Bool, mixability: Bool) {
        (abs(s.rate - exp.rate) > Self.rateTolerance,
         expectsHog && s.hogOwner != HogMode.unknown && s.hogOwner != ownPid,
         exp.physicalBits != nil && s.physicalBits != nil && s.physicalBits != exp.physicalBits,
         exp.nonMixable == true && s.nonMixable == false)
    }

    /// True when `s` differs from the expected state.
    func deviates(_ s: DACState?) -> Bool {
        guard let exp = expected, let s, s.rate > 0 else { return false }
        let d = differences(s, exp)
        return d.rate || d.hog || d.bits || d.mixability
    }

    /// Restore acts only on what the notice reported: false when the DAC has changed or cleared since,
    /// including another process taking the hog from the one named.
    func stillMatches(_ n: FormatGuardNotice, _ s: DACState) -> Bool {
        guard let exp = expected, abs(s.rate - n.observedRate) <= Self.rateTolerance else { return false }
        let d = differences(s, exp)
        guard d.hog == n.hogLost, d.bits == n.bitsChanged, d.mixability == n.mixabilityLost else { return false }
        if n.hogLost, s.hogOwner != (n.otherOwner ?? -1) { return false }
        return !n.bitsChanged || s.physicalBits == n.physicalBits
    }

    /// Nothing (set-up, switch, Restore) writes to a DAC another process holds, or whose owner can't be read.
    static func mayRestore(_ status: HogMode.Status, ownPid: pid_t) -> Bool {
        switch status {
        case .free, .unsupported: return true
        case .owned(let pid): return pid == ownPid
        case .unreadable: return false
        }
    }

    /// Stops and starts an IOProc on the DAC. The stop releases I/O, and another process can take a DAC that
    /// is not hogged right then, so the owner is asked again before the start. False when refused.
    static func restart(mayStart: () -> Bool, stop: () -> Void, start: () -> Void) -> Bool {
        guard mayStart() else { return false }
        stop()
        guard mayStart() else { return false }
        start()
        return true
    }

    /// The device a Play would be heard on: the default output, or the DAC behind the virtual device.
    static func heardOn(currentDefault: AudioObjectID, ls: AudioObjectID, dac: AudioObjectID) -> AudioObjectID {
        currentDefault == ls ? dac : currentDefault
    }

    /// True while set-up must not try for the DAC: another client plays to it, or another process holds it
    /// (or its owner can't be read). A held DAC can be idle, so `running` alone misses it.
    static func isBusy(_ live: HogMode.Status, running: Bool, ownPid: pid_t) -> Bool {
        running || !mayRestore(live, ownPid: ownPid)
    }

    /// One poll. Returns a notice only the first time a confirmed deviation appears; the same
    /// deviation stays quiet until the DAC returns to the expected state or changes again.
    mutating func observe(_ s: DACState?) -> FormatGuardNotice? {
        guard let exp = expected, let s, s.rate > 0 else { return nil }
        let d = differences(s, exp)
        let hogKnown = s.hogOwner != HogMode.unknown
        guard d.rate || d.hog || d.bits || d.mixability else {
            candidate = nil; candidateCount = 0; reported = nil
            return nil
        }
        let seen = DACState(rate: s.rate, hogOwner: hogKnown ? s.hogOwner : (reported?.hogOwner ?? -1),
                            physicalBits: s.physicalBits ?? reported?.physicalBits,
                            nonMixable: s.nonMixable ?? reported?.nonMixable)
        if seen == candidate { candidateCount += 1 } else { candidate = seen; candidateCount = 1 }
        guard candidateCount >= Self.confirmations, seen != reported else { return nil }
        reported = seen
        return FormatGuardNotice(
            rateChanged: d.rate,
            hogLost: d.hog,
            otherOwner: d.hog && seen.hogOwner > 0 ? seen.hogOwner : nil,
            observedRate: s.rate,
            expectedRate: exp.rate,
            physicalBits: s.physicalBits,
            nonMixable: s.nonMixable,
            expectedBits: exp.physicalBits,
            bitsChanged: d.bits,
            mixabilityLost: d.mixability
        )
    }

    /// Notice wording. States facts only.
    static func text(_ n: FormatGuardNotice, dacName: String) -> String {
        let name = dacName.isEmpty ? "The DAC" : dacName
        func hz(_ r: Double) -> String { r.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(r / 1000)) kHz" : String(format: "%.1f kHz", r / 1000) }
        var parts: [String] = []
        if n.rateChanged { parts.append("another app changed it from \(hz(n.expectedRate)) to \(hz(n.observedRate))") }
        if n.bitsChanged, let from = n.expectedBits, let to = n.physicalBits {
            parts.append("another app changed it from \(from)-bit to \(to)-bit")
        }
        if n.mixabilityLost { parts.append("it is no longer in the non-mixable format") }
        if n.hogLost {
            parts.append(n.otherOwner.map { "process \($0) now holds it" } ?? "Exclusive Mode no longer holds it")
        }
        return "\(name): " + parts.joined(separator: "; ") + "."
    }
}
