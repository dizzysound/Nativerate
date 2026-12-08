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
    ///
    /// `lossyRendition`: a track decided lossless logged a lossy line and no lossless one since (a stream that drops
    /// to AAC on a slow network). Off the grids after the await for the lossless audio, it is playing that rendition.
    static func offGridIsLossy(trackStartedLossy: Bool, upgradedToLossless: Bool = false, sourceKnown: Bool, newestDecoderLossy: Bool, lossyRendition: Bool = false, musicLeavesSamplesAlone: () -> Bool) -> Bool {
        if lossyRendition { return musicLeavesSamplesAlone() }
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

    /// Whether a decoder line at `line` can be a new track's own: after the previous track began, and not in that
    /// track's own window (its setup or lossless upgrade). Unless Music had already announced the new track
    /// (`announcedAt`) when the line came: a rapid skip starts a track inside the previous one's window, Music logs
    /// its decoder at once and never again, and the line was thrown away (pastor, 2026-12-07: Remember, O Thou Man
    /// and Sweetwater Stride, 3 s of silence at the gate before Music's rate decided).
    static func canBeOwnLine(_ line: MonotonicInstant, previousTrackAt: MonotonicInstant?, previousOwnUntil: MonotonicInstant?,
                             announcedAt: MonotonicInstant?) -> Bool {
        if let p = previousTrackAt, line <= p { return false }
        guard let until = previousOwnUntil else { return true }
        return line > until || announcedAt.map { line >= $0 } ?? false
    }

    /// How long before a stream's deciding Playing a decoder line that came ahead of Music's announcement of the
    /// track still counts as its own. Own lines came 0.22 s before; other tracks' lines were 1.1 s old or more.
    static let lineJustBeforePlaying: TimeInterval = 0.5

    /// #135: A stream's own line at another rate than Music gives for it, from before its deciding Playing, when no
    /// line at Music's rate was taken as its own. Music's catalog rate can be wrong (One Slip, 48k, and Age of Anxiety
    /// I, 96k, both said 44100), and with the DAC already there nothing holds and no later line comes. Its own line is
    /// the first lossless one since Music announced it (a later one is the next track's), or else one just before the
    /// Playing: Age of Anxiety I's decoder was set up as the next track of the one being skipped, before any notice
    /// named it. Never a line at the previous track's rate, which that track's seek or handover logs on the way out
    /// (one at Music's rate still counts: it keeps Music's).
    static func streamLineOverMusicRate(_ lines: [(at: MonotonicInstant, format: DecoderInputFormat)], musicRate: Double, previousRate: Double?,
                                        previousTrackAt: MonotonicInstant?, announcedAt: MonotonicInstant?,
                                        playingAt: MonotonicInstant) -> (at: MonotonicInstant, format: DecoderInputFormat)? {
        let candidates = lines.filter { l in
            l.format.lossless && (l.format.rate != previousRate || l.format.rate == musicRate)
                && l.at <= playingAt && (previousTrackAt.map { l.at > $0 } ?? true)
        }
        let sinceAnnounced = announcedAt.flatMap { a in candidates.first { $0.at >= a } }
        let justBefore = candidates.last.flatMap { playingAt.timeIntervalSince($0.at) <= lineJustBeforePlaying ? $0 : nil }
        guard let own = sinceAnnounced ?? justBefore, own.format.rate != musicRate else { return nil }
        // ALAC logs a depthless 'qlac' line and the depth one with it
        return candidates.last { l in
            l.format.rate == own.format.rate && l.format.bits != nil && abs(l.at.timeIntervalSince(own.at)) <= lineJustBeforePlaying
        } ?? own
    }

    /// How long before a track's Playing a decoder line can be its own setup and still verify Music's rate for it
    /// (the depth test in the engine, depthTrusted, uses the same 3 s).
    static let ownLineGrace: TimeInterval = 3

    /// #121: Whether Music's rate for a new track is unverified, so that a lossless line of its own at another rate
    /// in its window upgrades it. `ownLineAge`: how long before the Playing the line taken as the track's own came
    /// (negative: after it), nil with none. A line older than `ownLineGrace` verifies nothing: Age of Anxiety I, a
    /// 96k/24 stream played by ID after seeks in Down In It, took that track's 44.1k line 12.17 s before its Playing
    /// as its own (it was the newest at Music's catalog rate of 44100), skipped the library lookup, and its own 96k
    /// line 0.4 s later changed nothing. Such a line can also be a real pre-roll; it still decides the rate and the
    /// depth, only the upgrade stays open.
    /// `lineOverMusic` (#135): the rate came from the stream's own fresh lossless line, which replaced Music's: it is
    /// verified, and no next-track pre-roll may take it over (#142).
    static func musicRateUnverified(streamed: Bool, ownLineAge: TimeInterval?, verifiedFile: Bool, libraryLossy: Bool, lineOverMusic: Bool = false) -> Bool {
        if lineOverMusic { return false }
        guard let age = ownLineAge else { return streamed || (!verifiedFile && !libraryLossy) }
        return streamed || age > ownLineGrace
    }

    /// How long after a switch's play a decoder line still counts as the track's own. The play re-creates its decoder
    /// (1 s). A stream at Music's unverified rate: its own lossless line came 1.4-2.3 s after a play, past 1 s (#142),
    /// so the window stays the 3 s a new track gets.
    static func ownLineWindowAfterPlay(rateUnverified: Bool) -> TimeInterval { rateUnverified ? 3 : 1 }

    /// Whether a lossy decoder line of the playing track (at its rate, in its own window) marks its source lossy.
    /// Not once the track's own lossless line has come: an Apple Music lossless stream sets up its AAC rendition
    /// and its ALAC decoder in pairs, again on every seek, rewind or rebuffer (Down In It, 44.1k/16: decided
    /// lossless on its qlac line, AAC again 0.08 s later, labeled lossy for the whole track). That line only re-arms
    /// the grid's await for the lossless rendition (#124). A track whose only own lines are lossy ("Uniform") is
    /// lossy; a take-back's lossless line counts as the track's own too.
    static func ownLossyLineMarksLossy(sourceLossy: Bool, takeBackLine: Bool, ownLosslessLineSeen: Bool) -> Bool {
        !sourceLossy && !takeBackLine && !ownLosslessLineSeen
    }

    /// The decoder line that tells a taken-back new track's source, from those since its Playing (oldest first):
    /// only one at the rate it plays at (another rate's is another track's or another decoder's), the lossless one
    /// with a depth first (a stream sets up its AAC rendition beside it).
    static func takeBackSourceLine(_ lines: [DecoderInputFormat], rate: Double) -> DecoderInputFormat? {
        let own = lines.filter { $0.rate == rate }
        return own.last(where: { $0.lossless && $0.bits != nil }) ?? own.last
    }

    /// The rate of a taken-back new track Music gives a rate for, from the decoder lines since its Playing, and whether
    /// that rate stays unverified, so that its own lossless line at another rate upgrades it (as musicRateUnverified
    /// does for a new track). Music's rate for a stream is read before its decoder exists and can be another's: Age of
    /// Anxiety I, 96k/24, landed on during a take-back, said 44100 and played at 44.1 kHz. A lossless line at Music's
    /// rate confirms it (another rate's is then the next track's); else a stream's lossless line at another rate decides.
    static func takeBackRate(musicRate: Double, linesSinceStart: [DecoderInputFormat], streamed: Bool) -> (rate: Double, unverified: Bool) {
        let lossless = linesSinceStart.filter { $0.lossless }
        guard streamed, !lossless.contains(where: { $0.rate == musicRate }) else { return (musicRate, false) }
        guard let own = lossless.last else { return (musicRate, true) }
        return (own.rate, false)
    }

    /// #124, #143: Whether a decoder line belongs to the playing track: not the next track's pre-roll, and in its own
    /// window or at its rate (a seek, a handover). A lossy line past the window at another rate also counts when more
    /// than 13 s of the track are left (so it is not the next track's pre-roll): a stream that drops to its 48k AAC
    /// rendition on a seek or a slow network logs it at the AAC rate, not the track's.
    static func isPlayingTracksLine(preRoll: Bool, lossless: Bool, atTrackRate: Bool, inOwnWindow: Bool, left: @autoclosure () -> TimeInterval) -> Bool {
        // `left` asks Music for the position (a blocking AppleEvent): only a cross-rate lossy line needs it
        !preRoll && (atTrackRate || inOwnWindow || (!lossless && left() > 13))
    }

    /// A lossless line for a track labeled lossy, too late to be an upgrade that switches: the label alone follows it,
    /// and the samples check it. Only at the track's rate, and not in its last 13 s, when the line is the next track's.
    static func lateLineRelabelsLossless(sourceLossy: Bool, lossless: Bool, atTrackRate: Bool, left: TimeInterval) -> Bool {
        sourceLossy && lossless && atTrackRate && left > 13
    }

    /// #143: A lossless line with a depth right after the depthless lossless line that started an upgrade, at the
    /// same rate: Music logs each ALAC setup as a 'qlac' line and an 'alac ... from N-bit source' line within
    /// milliseconds. The depth belongs to that upgrade.
    static let upgradeDepthLineWindow: TimeInterval = 0.5
    static func depthCompletesUpgrade(pendingRate: Float64, pendingBits: Int?, rate: Float64, bits: Int?, sincePending: TimeInterval) -> Bool {
        pendingBits == nil && bits != nil && rate == pendingRate && sincePending >= 0 && sincePending < upgradeDepthLineWindow
    }

    /// #125: Whether a parsed decoder line goes to the log. Music logs bursts of identical lines, so a line
    /// that repeats the previous one within 0.5 s is left out; one that says something new is always logged.
    /// The old rule compared only the rate, so a stream's ALAC line 0.1-0.4 s after its AAC line at the same
    /// rate ("Been Undone (Bright-Side Mix)", 24-bit ALAC at 44.1k) was parsed and used but never logged, and
    /// the exported log showed only lossy lines for a lossless stream.
    /// `previous` is the last LOGGED line, and a line with no depth is the same as one with a depth: Music logs each
    /// ALAC setup as a depthless 'qlac' line and an 'alac ... from N-bit source' line, repeatedly, and comparing with
    /// the last parsed line printed "(lossless)" and "16-bit (lossless)" alternately, 2-4 lines per setup (engineS.log,
    /// Down In It). A depth after a depthless line, a depth change, and lossy <-> lossless are still logged.
    static func shouldLogDecoderLine(_ line: DecoderInputFormat, previous: DecoderInputFormat?, sincePrevious: TimeInterval) -> Bool {
        guard let p = previous else { return true }
        if p.rate != line.rate || p.lossless != line.lossless || sincePrevious > 0.5 { return true }
        guard let b = line.bits else { return false }
        return b != p.bits
    }
}

/// #125: The decoder lines that go to the log: each is compared with the last one logged, within 0.5 s of the last
/// one parsed (Music's bursts).
struct DecoderLineLog {
    private var lastLogged: DecoderInputFormat?
    private var lastLineAt: MonotonicInstant?

    mutating func shouldLog(_ line: DecoderInputFormat, at: MonotonicInstant) -> Bool {
        let since = lastLineAt.map { at.timeIntervalSince($0) } ?? 0
        lastLineAt = at
        guard SourceInference.shouldLogDecoderLine(line, previous: lastLogged, sincePrevious: since) else { return false }
        lastLogged = line
        return true
    }
}

/// A measuring window's sample counts (the engine's A counters, or their sum over windows): nonzero samples,
/// those off the 16-bit grid, off the 24-bit grid, off the 16-bit grid by more than 1/64 of a step, the
/// low-level ones (under 1/16 FS), and those more than 3/8 of a 24-bit step off its grid.
struct GridCounts: Equatable {
    var nz = 0, off16 = 0, off24 = 0, far16 = 0, low = 0, far24 = 0

    static let zero = GridCounts()

    static func + (a: GridCounts, b: GridCounts) -> GridCounts {
        GridCounts(nz: a.nz + b.nz, off16: a.off16 + b.off16, off24: a.off24 + b.off24, far16: a.far16 + b.far16, low: a.low + b.low, far24: a.far24 + b.far24)
    }

    /// The counters wrap, so a window is the wrapping difference of two snapshots.
    static func window(from a: GridCounts, to b: GridCounts) -> GridCounts {
        GridCounts(nz: b.nz &- a.nz, off16: b.off16 &- a.off16, off24: b.off24 &- a.off24, far16: b.far16 &- a.far16, low: b.low &- a.low, far24: b.far24 &- a.far24)
    }
}

extension SourceInference {
    /// How long after a Music notice or a decoder line of the playing track a measuring window must start.
    static let gridQuietAfterEvent: TimeInterval = 1

    /// How long the grid waits for a stream's lossless rendition before it measures whatever plays: after a lossy
    /// line of a track decided lossless (#124), and after the lossless line that upgrades one (#126: Down In It,
    /// AAC line first, ALAC 0.4 s later, still off the grid when a 5 s wait ran out, labeled lossy for the whole
    /// track; healthy upgrades come on the grid 4.4-4.6 s in).
    static let lossyRenditionAwait: TimeInterval = 10

    /// #124: Whether a 0.5 s measuring window counts toward the track's depth. Music played steadily through it
    /// (not paused, no switch running), it is not over 1 s long (one that spans a switch holds the old rate's
    /// tail and Music's first buffer after the rewind, both off every grid), it ends 1 s or more after measuring
    /// (re)started, and it STARTS 1 s or more after the last play/pause/track notice and the last decoder line of
    /// the playing track. Music ramps the level at a pause (~50 ms off every grid), and every seek or decoder
    /// handover gives one or two windows only 74-90% on the grid (Age of Anxiety I and Down In It, recorded while
    /// seeking): the verdict only ranks up, so one such window used to settle the track.
    /// #143: Not while a new track is held at the gate for its decoder line (`holdingForLine`): the samples are the
    /// previous track's tail and the wrong-rate resample, off every grid. The notice test used the
    /// window's end, which let a window starting 0.5 s after a notice count.
    static func gridWindowIsClean(playing: Bool, inRoutine: Bool, start: MonotonicInstant, end: MonotonicInstant, measuringSince: MonotonicInstant,
                                  lastNoticeAt: MonotonicInstant, lastDecoderLineAt: MonotonicInstant, holdingForLine: Bool = false) -> Bool {
        playing && !inRoutine && !holdingForLine
            && end.timeIntervalSince(start) <= 1
            && end.timeIntervalSince(measuringSince) >= 1
            && start.timeIntervalSince(lastNoticeAt) >= gridQuietAfterEvent
            && start.timeIntervalSince(lastDecoderLineAt) >= gridQuietAfterEvent
    }
}

/// The track's source depth from its samples: clean windows add up (each one counted once the next is clean
/// too, so the window before a pause is dropped), and from 2 s after measuring started, with as many nonzero
/// samples as the rate gives in 0.5 s, the depth they need. The verdict only ever goes up
/// (16 -> 16 near -> 24 -> 24 near -> neither). While an await is armed (a lossless decoder just took over, or a
/// stream decided lossless logged a lossy line again: Music plays its AAC rendition first), nothing is counted
/// until a clean window is on the 24-bit grid or near the 16-bit one, or the await runs out.
struct GridDepthMeter {
    enum AwaitOutcome: Equatable {
        case onGrid(after: TimeInterval) // seconds since measuring restarted
        case expired(after: TimeInterval)
    }

    struct Step: Equatable {
        var await: AwaitOutcome? = nil
        var newVerdict = false
    }

    private(set) var since: MonotonicInstant?
    private(set) var total = GridCounts.zero
    private(set) var pending: GridCounts?
    private(set) var verdict: Int? // 16, 24, or 0 = on neither grid
    private(set) var near = false  // the verdict's depth is near its grid (rounded in the playback path), not on it
    private(set) var near16 = false, near24 = false
    private(set) var provisionalVerdict = false
    /// Low-level samples (below -24 dBFS) a near-grid 24-bit verdict needs to tell it from a level change.
    static let nearGridMinLow = 2000
    private(set) var awaitUntil: MonotonicInstant?

    /// Measuring starts over at `at` (a new track or decoder), with no await.
    mutating func reset(at: MonotonicInstant) {
        self = GridDepthMeter()
        since = at
    }

    /// Waits for a clean window on the grid until `until`; an await already armed for longer is kept, so a
    /// shorter one armed after it (the take-back's lossless line) cannot cut it short.
    mutating func awaitClean(until: MonotonicInstant) {
        awaitUntil = max(awaitUntil ?? until, until)
    }

    mutating func cancelAwait() { awaitUntil = nil }

    /// One window; `minNonzero`: the nonzero samples a verdict needs (the rate's worth: 0.5 s of stereo).
    mutating func add(_ win: GridCounts, clean: Bool, at now: MonotonicInstant, minNonzero: Int) -> Step {
        guard let since else { return Step() }
        var step = Step()
        if let until = awaitUntil {
            if clean && win.nz > 0 && (win.off24 == 0 || win.far16 == 0) { // on the 24-bit grid, or near the 16-bit one
                awaitUntil = nil
                step.await = .onGrid(after: now.timeIntervalSince(since))
            } else if now < until {
                pending = nil
                return step
            } else {
                awaitUntil = nil
                step.await = .expired(after: now.timeIntervalSince(since))
            }
        }
        if clean {
            if let p = pending { total = total + p }
            pending = win
        } else {
            pending = nil
        }
        guard now.timeIntervalSince(since) >= 2, total.nz >= minNonzero else { return step }
        let t = total
        // Off every grid but all within 1/64 of a 16-bit step: a 16-bit source rounded on the way
        // (macOS 26), not a level change. Still 16 bit, just not bit-exact.
        let n16 = t.off24 > 0 && t.far16 == 0
        // The same for a 24-bit source: under 1% of the low-level samples past 3/8 of a step (a real
        // level change puts ~24% there), with enough of them to tell.
        let n24 = t.off24 > 0 && !n16 && t.low >= Self.nearGridMinLow && t.far24 * 100 < t.low
        let n = n16 || n24
        let v = n16 ? 16 : n24 ? 24 : t.off24 > 0 ? 0 : t.off16 > 0 ? 24 : 16
        // only ever up: 16 -> 16 near -> 24 -> 24 near -> neither
        let rank = { (v: Int, n: Bool) in v == 16 ? (n ? 1 : 0) : v == 24 ? (n ? 3 : 2) : 4 }
        // #143: "neither" from too few low-level samples to tell a near-grid 24-bit source from a real level change
        // (a loud master has few) is provisional: it gives way once they are in, instead of locking the track.
        let isProvisional = v == 0 && t.low < Self.nearGridMinLow
        if verdict == v, near == n { provisionalVerdict = isProvisional; return step }
        if let g = verdict, !provisionalVerdict, rank(v, n) <= rank(g, near) { return step }
        provisionalVerdict = isProvisional
        verdict = v; near = n; near16 = n16; near24 = n24
        step.newVerdict = true
        return step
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

extension DecoderInputFormat {
    /// Standard Mode (#145): whether a Core Audio log line may feed the rate parser. ALAC decoder lines always
    /// did; a lossy playback decoder line (AAC, MP3) now does too, so a lossy track switches the DAC.
    /// Encoder lines and lossless wrapper duplicates (qlac, no depth) stay out.
    static func lossyPlaybackRate(_ line: String) -> Double? {
        guard line.contains("Decoder.cpp"), !line.contains("Wrapper"),
              let f = parse(line), !f.lossless else { return nil }
        return f.rate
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
