//
//  FormatGuard.swift
//  Nativerate
//
//  Format guard, pure logic: decides when another app has changed the DAC's nominal rate or taken
//  (or dropped) its hog while the engine holds the DAC. It reports each change once and never acts
//  by itself: the user's Restore button does. No Core Audio here, so scripts/tests can run it.
//

import Foundation

/// What the guard reads from the DAC. `hogOwner`: -1 nobody; `HogMode.unknown` the read failed.
struct DACState: Equatable {
    var rate: Double
    var hogOwner: pid_t
}

struct FormatGuardNotice: Equatable {
    var rateChanged: Bool
    var hogLost: Bool
    /// The pid that holds the DAC now, when it is another process.
    var otherOwner: pid_t?
    var observedRate: Double
    var expectedRate: Double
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

    /// True when `s` differs from the expected state (rate, or a lost hog we expected to keep).
    func deviates(_ s: DACState?) -> Bool {
        guard let exp = expected, let s, s.rate > 0 else { return false }
        return abs(s.rate - exp.rate) > Self.rateTolerance
            || (expectsHog && s.hogOwner != HogMode.unknown && s.hogOwner != ownPid)
    }

    /// One poll. Returns a notice only the first time a confirmed deviation appears; the same
    /// deviation stays quiet until the DAC returns to the expected state or changes again.
    mutating func observe(_ s: DACState?) -> FormatGuardNotice? {
        guard let exp = expected, let s, s.rate > 0 else { return nil }
        let rateChanged = abs(s.rate - exp.rate) > Self.rateTolerance
        let hogKnown = s.hogOwner != HogMode.unknown
        let hogLost = expectsHog && hogKnown && s.hogOwner != ownPid
        guard rateChanged || hogLost else {
            candidate = nil; candidateCount = 0; reported = nil
            return nil
        }
        let seen = DACState(rate: s.rate, hogOwner: hogKnown ? s.hogOwner : (reported?.hogOwner ?? -1))
        if seen == candidate { candidateCount += 1 } else { candidate = seen; candidateCount = 1 }
        guard candidateCount >= Self.confirmations, seen != reported else { return nil }
        reported = seen
        return FormatGuardNotice(
            rateChanged: rateChanged,
            hogLost: hogLost,
            otherOwner: hogLost && seen.hogOwner > 0 ? seen.hogOwner : nil,
            observedRate: s.rate,
            expectedRate: exp.rate
        )
    }

    /// Notice wording. States facts only.
    static func text(_ n: FormatGuardNotice, dacName: String) -> String {
        let name = dacName.isEmpty ? "The DAC" : dacName
        func hz(_ r: Double) -> String { r.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(r / 1000)) kHz" : String(format: "%.1f kHz", r / 1000) }
        var parts: [String] = []
        if n.rateChanged { parts.append("another app changed it from \(hz(n.expectedRate)) to \(hz(n.observedRate))") }
        if n.hogLost {
            parts.append(n.otherOwner.map { "process \($0) now holds it" } ?? "Exclusive Mode no longer holds it")
        }
        return "\(name): " + parts.joined(separator: "; ") + "."
    }
}
