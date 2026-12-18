//
//  SignalPath.swift
//  Nativerate
//
//  The state mark on the menu-bar icon and the "Track 96/24 → DAC 96/24 integer, hogged" menu line.
//  Pure logic: it only words what Exclusive Mode's engine already knows (the track's rate and depth, the
//  format of the DAC it holds). It measures nothing and runs no check; the Bit-perfect check stays
//  on demand. "Bit-perfect" here means: nothing the engine knows of changes the samples.
//

import Foundation

struct SignalPath: Equatable {

    enum State: Equatable {
        /// No DAC held, or no track playing: nothing to say.
        case idle
        /// Lossy source: there is no bit-perfect path to claim.
        case lossy
        /// The track's rate differs from the DAC's.
        case resampled
        /// Same rate, but a known setting or reading changes the samples, or the DAC isn't hogged or
        /// isn't in an integer, non-mixable format, or the DAC's depth is below the track's (or unknown).
        case altered
        case bitPerfect
    }

    /// What the engine published. `nil` rates mean "not known".
    struct Input: Equatable {
        var dacHeld: Bool
        var trackRate: Double?
        var trackBits: Int?
        var lossy: Bool
        var dacRate: Double?
        var dacBits: Int?
        var dacFloat: Bool
        var hogged: Bool
        var nonMixable: Bool
        /// A known change to the samples: samples off the bit grid, Sound Check scaling, software volume,
        /// overshoot protection.
        var samplesChanged: Bool

        init(dacHeld: Bool, trackRate: Double?, trackBits: Int?, lossy: Bool, dacRate: Double?, dacBits: Int?,
             dacFloat: Bool, hogged: Bool, nonMixable: Bool, samplesChanged: Bool) {
            self.dacHeld = dacHeld; self.trackRate = trackRate; self.trackBits = trackBits; self.lossy = lossy
            self.dacRate = dacRate; self.dacBits = dacBits; self.dacFloat = dacFloat
            self.hogged = hogged; self.nonMixable = nonMixable; self.samplesChanged = samplesChanged
        }
    }

    let state: State
    /// The menu line; nil while idle.
    let line: String?

    init(_ i: Input) {
        guard i.dacHeld, let trackRate = i.trackRate, let dacRate = i.dacRate else {
            state = .idle; line = nil; return
        }
        if i.lossy {
            state = .lossy
        } else if abs(trackRate - dacRate) > 0.5 {
            state = .resampled
        } else if i.samplesChanged || !i.hogged || !i.nonMixable || !Self.depthHeld(i) {
            state = .altered
        } else {
            state = .bitPerfect
        }
        let track = i.lossy ? "lossy \(Self.rate(trackRate))" : Self.format(trackRate, i.trackBits)
        let dac = Self.format(dacRate, i.dacBits) + (i.dacBits == nil ? "" : (i.dacFloat ? " float" : " integer"))
        line = "Track \(track) → DAC \(dac), \(i.hogged ? "hogged" : "not hogged")"
    }

    /// The DAC's depth holds the track's. Unknown depth on either side gives no claim. A float DAC
    /// format (32-bit) holds up to 24-bit sources.
    private static func depthHeld(_ i: Input) -> Bool {
        guard let t = i.trackBits, let d = i.dacBits else { return false }
        return i.dacFloat ? t <= 24 : d >= t
    }

    /// "96", "44.1", "88.2".
    static func rate(_ hz: Double) -> String {
        let k = hz / 1000
        return k == k.rounded() ? String(Int(k)) : String(format: "%g", (k * 10).rounded() / 10)
    }

    /// "96/24", or "96" when the depth isn't known.
    static func format(_ hz: Double, _ bits: Int?) -> String {
        rate(hz) + (bits.map { "/\($0)" } ?? "")
    }

    /// Short words for the icon's accessibility label.
    var word: String? {
        switch state {
        case .idle: return nil
        case .lossy: return "lossy source"
        case .resampled: return "resampled"
        case .altered: return "samples changed"
        case .bitPerfect: return "bit-perfect"
        }
    }

    /// The mark beside the icon: a different shape for each state, because a template menu-bar image
    /// has no colour to tell them apart. nil while idle.
    var symbol: String? {
        switch state {
        case .idle: return nil
        case .lossy: return "minus"
        case .resampled: return "arrow.triangle.2.circlepath"
        case .altered: return "exclamationmark"
        case .bitPerfect: return "checkmark"
        }
    }
}
