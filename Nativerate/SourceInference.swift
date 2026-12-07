//
//  SourceInference.swift
//  Nativerate
//

import Foundation

enum SourceInference {
    /// A track whose samples fit neither the 16- nor the 24-bit grid, and whose source no decoder line of its
    /// own told: lossy only on a positive sign. The decoder Music reused for it (the newest line) was lossy
    /// (coffee: "Get Behind the Mule" on Another Day's AAC decoder), or the track started on a lossy decoder.
    /// No line at all (the first track after launch: Music set its decoder up before Nativerate listened) says
    /// nothing, and guessing lossy there labeled lossless ALAC lossy (coffee, 2026-10-24, 24-bit "Hip").
    ///
    /// A stream that started lossy and then got its lossless decoder (`upgradedToLossless`) is a different
    /// case: the lossless decoder plays, and off the grids can be Music's volume or Sound Check (pastor Mac,
    /// 2026-10-29: "Love In The Past Tense", 24 bit at 96k, AAC at the start, labeled lossy; its plain 24-bit
    /// tracks are off both grids too). The start then counts only when nothing readable in Music changes samples.
    static func offGridIsLossy(trackStartedLossy: Bool, upgradedToLossless: Bool = false, sourceKnown: Bool, newestDecoderLossy: Bool, musicLeavesSamplesAlone: () -> Bool) -> Bool {
        if trackStartedLossy { return !upgradedToLossless || musicLeavesSamplesAlone() }
        return !sourceKnown && newestDecoderLossy && musicLeavesSamplesAlone()
    }

    /// Whether the current track is an Apple Music subscription stream, the only kind the Dolby Atmos setting
    /// can change. Music marks one with cloud status "subscription" (also when it is downloaded). A track with
    /// no file on disk and no cloud status at all is a stream whose library info Music leaves empty (pastor,
    /// 2026-10-18). Local files and matched, uploaded or purchased tracks are not.
    static func isSubscriptionStream(cloud: String, localFile: Bool) -> Bool {
        switch cloud.lowercased() {
        case "subscription": return true
        case "", "missing value": return !localFile
        default: return false
        }
    }

    struct LibraryResolution: Equatable {
        let lossy: Bool
        let streamed: Bool
        let filePath: String?
        let note: String
    }

    /// Resolves Music's library metadata for `expectedName`.
    /// #121: A failed lookup or mismatched track name must never silently masquerade as a verified local file;
    /// log the failure/mismatch and treat it as an unverified stream so the gate holds for the track's own decoder line.
    static func resolveLibrarySource(
        expectedName: String,
        reported: (name: String, kind: String, cloud: String, localFile: Bool, filePath: String?)?
    ) -> LibraryResolution {
        guard let s = reported else {
            return LibraryResolution(
                lossy: false,
                streamed: true,
                filePath: nil,
                note: "library: unavailable (trackSource failed); treating as unverified stream"
            )
        }
        if !expectedName.isEmpty && s.name != expectedName {
            return LibraryResolution(
                lossy: false,
                streamed: true,
                filePath: nil,
                note: "library: name mismatch (got \"\(s.name)\", expected \"\(expectedName)\"); treating as unverified stream"
            )
        }
        let lossyKind = s.kind.contains("AAC") || s.kind == "MPEG audio file"
        let lossy = lossyKind && (s.localFile || s.cloud == "uploaded")
        let streamed = !s.localFile && s.cloud != "uploaded"
        let note = "library: \(s.kind), \(s.cloud.isEmpty ? "no cloud status" : s.cloud), \(s.localFile ? "file on disk" : "no file on disk")\(lossy ? ": lossy" : "")"
        return LibraryResolution(
            lossy: lossy,
            streamed: streamed,
            filePath: s.localFile ? s.filePath : nil,
            note: note
        )
    }

    /// #122: While holding a stream at the gate for its own decoder line, defer a lossy decoder line
    /// until either a lossless line arrives or the 3 s hold times out.
    static func shouldDeferLossyDuringHold(lossless: Bool, holdingForStream: Bool) -> Bool {
        !lossless && holdingForStream
    }

    /// #125: Whether a parsed decoder line goes to the log. Music logs bursts of identical lines, so a line
    /// that repeats the previous one within 0.5 s is left out; one that says something new is always logged.
    /// The old rule compared only the rate, so a stream's ALAC line 0.1-0.4 s after its AAC line at the same
    /// rate ("Been Undone (Bright-Side Mix)", 24-bit ALAC at 44.1k) was parsed and used but never logged, and
    /// the exported log showed only lossy lines for a lossless stream.
    static func shouldLogDecoderLine(_ line: DecoderInputFormat, previous: DecoderInputFormat?, sincePrevious: TimeInterval) -> Bool {
        guard let p = previous else { return true }
        return p.rate != line.rate || p.lossless != line.lossless || p.bits != line.bits || sincePrevious > 0.5
    }
}

/// Consistent parser for Music's `optimizeSongVolume` (Sound Check) preference across all call sites.
/// In macOS Music, Sound Check is ON by default when the key is absent, explicitly OFF when 0/false,
/// and explicitly ON when non-zero/true.
enum MusicSoundCheckPref: Equatable {
    case off
    case on
    case absent

    var isEnabled: Bool { self != .off }

    static func parse(_ raw: Any?) -> MusicSoundCheckPref {
        guard let num = raw as? NSNumber else { return .absent }
        return num.intValue == 0 ? .off : .on
    }
}

/// Parses Core Audio's `Input format:` log line using exact codec FourCCs (`'alac'`, `'qlac'`, `'flac'`,
/// `'lpcm'`) instead of broad substring matching like `contains("lac")`.
/// #120: Rejects encoder log lines (e.g. `ACMP4AACBaseEncoder.cpp:311 ... Input format: 2 ch, 44100 Hz, Float32, interleaved`)
/// and raw floating-point PCM encoder inputs, which belong to Sync Library uploads rather than playback decoders.
struct DecoderInputFormat: Equatable {
    let rate: Double
    let bits: Int?
    let lossless: Bool

    static func parse(_ line: String) -> DecoderInputFormat? {
        guard let r = line.range(of: "Input format:") else { return nil }
        let prefix = line[..<r.lowerBound]
        if prefix.range(of: "Encoder", options: .caseInsensitive) != nil {
            return nil
        }
        let rest = line[r.upperBound...]
        if rest.range(of: #"\bFloat(?:32|64)\b"#, options: .regularExpression) != nil {
            return nil
        }
        guard let hz = rest.range(of: #"[0-9]+(?:\.[0-9]+)? Hz"#, options: .regularExpression),
              let rate = Double(rest[hz].dropLast(3)),
              rate > 0, rate.isFinite else { return nil }
        let lossless = rest.range(of: #"(?:'(?:alac|qlac|flac|lpcm)'|\b(?:alac|qlac|flac|lpcm)\b)"#, options: .regularExpression) != nil
        var bits = rest.range(of: #"from [0-9]+-bit source"#, options: .regularExpression)
            .flatMap { Int(rest[$0].dropFirst(5).prefix { $0.isNumber }) }
        if bits == nil, rest.range(of: #"(?:'lpcm'|\blpcm\b)"#, options: .regularExpression) != nil,
           rest.contains("integer"),
           let b = rest.range(of: #"[0-9]+-bit"#, options: .regularExpression)
            .flatMap({ Int(rest[$0].prefix { $0.isNumber }) }),
           b > 0 {
            bits = b
        }
        return DecoderInputFormat(rate: rate, bits: bits, lossless: lossless)
    }
}

/// Music's "Sound Check on, flags 0x0, err 0, scalar 0.434" line (com.apple.coreaudio, MEMixerChannel): the gain
/// Music applies to a track's samples. The log shows what Music actually applied, which can differ from
/// `optimizeSongVolume` until Music restarts after the preference changes.
struct SoundCheckLine: Equatable {
    let on: Bool
    let scalar: Double

    /// Music logs the scalar with three decimals; 1.000 leaves the samples alone.
    var changesSamples: Bool { abs(scalar - 1) > 0.0005 }

    static func parse(_ line: String) -> SoundCheckLine? {
        let on: Bool
        let after: Substring
        if let r = line.range(of: "Sound Check on,") {
            on = true; after = line[r.upperBound...]
        } else if let r = line.range(of: "Sound Check off,") {
            on = false; after = line[r.upperBound...]
        } else {
            return nil
        }
        guard let sr = after.range(of: "scalar ") else { return nil }
        let digits = after[sr.upperBound...].prefix { $0.isNumber || $0 == "." }
        guard let scalar = Double(digits), scalar.isFinite else { return nil }
        return SoundCheckLine(on: on, scalar: scalar)
    }
}

/// The Sound Check lines Music logged since the engine started, tied to the playing track. Music sets the next
/// track's mixer up while the current one plays, so the newest line may belong to the next track. A track's
/// lines are the newest one logged before it started and after the previous track's setup window (its setup,
/// pre-rolled or not; an older line is the previous track's, which a track with no line of its own must not
/// inherit) and any within `grace` seconds after it started (a setup that came after Playing); later lines are
/// the next track's. A scaled line inside the previous track's grace is ambiguous (its late setup, or this
/// track's pre-roll after a fast skip): it counts for this track only when the previous track already had a line
/// before it started (found the same way counts), so the previous track's late setup was not its only line. The
/// first track start the engine sees has no previous setup window, so only a line within `firstStartWindow`
/// seconds before it counts (an older one is the track that was playing when the engine started). Scaled wins among a track's
/// lines (it keeps a lossless track from being labeled lossy for samples Music scaled). Without a track start,
/// or a line for the track, nothing is known.
struct SoundCheckHistory {
    private var entries: [(at: MonotonicInstant, line: SoundCheckLine)] = []
    private var trackStart: MonotonicInstant?
    private var previousTrackStart: MonotonicInstant?
    private var previousHadLineBeforeStart = false
    private var trackHadLineBeforeStart = false

    mutating func record(_ line: SoundCheckLine, at: MonotonicInstant) {
        entries.append((at, line))
        if entries.count > 50 { entries.removeFirst(entries.count - 50) }
    }

    mutating func trackStarted(at: MonotonicInstant, grace: TimeInterval = 5) {
        previousTrackStart = trackStart
        previousHadLineBeforeStart = trackHadLineBeforeStart
        trackStart = at
        trackHadLineBeforeStart = preStartLine(at, grace: grace) != nil
    }

    mutating func clear() {
        entries = []; trackStart = nil; previousTrackStart = nil
        previousHadLineBeforeStart = false; trackHadLineBeforeStart = false
    }

    /// With no earlier track start there is no floor to cut off the line of a track that was already playing when
    /// the engine started, so such a line counts only when it is recent (`firstStartWindow`). A line inside the
    /// window that is the unseen earlier track's late setup cannot be told from the track's own pre-roll setup:
    /// no field of the line is known to name a track, so that narrow case still takes it.
    private func lineBeforeStart(_ start: MonotonicInstant, after previous: MonotonicInstant?, grace: TimeInterval) -> SoundCheckLine? {
        let floor = previous.map { $0.addingTimeInterval(grace) } ?? start.addingTimeInterval(-Self.firstStartWindow)
        return entries.last(where: { $0.at <= start && $0.at > floor })?.line
    }

    static let firstStartWindow: TimeInterval = 10

    /// The line logged before `start` that is the track's own, including a scaled one the previous track's grace
    /// window makes ambiguous. A track found that way still counts as having had a line before its start, so a
    /// run of fast skips keeps the scaled signal.
    private func preStartLine(_ start: MonotonicInstant, grace: TimeInterval) -> SoundCheckLine? {
        if let before = lineBeforeStart(start, after: previousTrackStart, grace: grace) { return before }
        guard let prev = previousTrackStart, previousHadLineBeforeStart else { return nil }
        return entries.last(where: { $0.at > prev && $0.at <= start && $0.line.changesSamples })?.line
    }

    /// The line that stands for the playing track; nil when none is known.
    /// When the only pre-start candidate is an ambiguous line from the previous track's grace window,
    /// an unambiguous post-start line logged for this track takes precedence over it.
    func forTrack(grace: TimeInterval = 5) -> SoundCheckLine? {
        guard let start = trackStart else { return nil }
        let postLines = entries.filter { $0.at > start && $0.at.timeIntervalSince(start) <= grace }.map { $0.line }
        var lines: [SoundCheckLine] = []
        if let cleanBefore = lineBeforeStart(start, after: previousTrackStart, grace: grace) {
            lines.append(cleanBefore)
        } else if postLines.isEmpty, let ambiguousBefore = preStartLine(start, grace: grace) {
            lines.append(ambiguousBefore)
        }
        lines += postLines
        return lines.first { $0.changesSamples } ?? lines.last
    }

    /// nil: no line for the playing track, so nothing is known.
    func changesSamples(grace: TimeInterval = 5) -> Bool? { forTrack(grace: grace)?.changesSamples }
}
