import Foundation
// Run: scripts/tests/run.sh
var failed = 0
func check(_ name: String, _ got: Bool, _ want: Bool) {
    if got != want { print("FAIL \(name): got \(got), want \(want)"); failed += 1 } else { print("ok   \(name)") }
}
let alone = { true }
let changed = { false }

// the first track after launch: no decoder line was ever seen, the source is unknown, the samples are off both grids
check("no decoder history is not lossy", SourceInference.offGridIsLossy(trackStartedLossy: false, sourceKnown: false, newestDecoderLossy: false, musicLeavesSamplesAlone: alone), false)
// Music reused a lossy decoder (AAC) for the track
check("reused lossy decoder is lossy", SourceInference.offGridIsLossy(trackStartedLossy: false, sourceKnown: false, newestDecoderLossy: true, musicLeavesSamplesAlone: alone), true)
// the reused AAC decoder, but Music's volume / Sound Check / Enhancer can change the samples
check("settings that change samples are not lossy", SourceInference.offGridIsLossy(trackStartedLossy: false, sourceKnown: false, newestDecoderLossy: true, musicLeavesSamplesAlone: changed), false)
// a stream that started on a lossy decoder stays lossy whatever else is known
check("started lossy is lossy", SourceInference.offGridIsLossy(trackStartedLossy: true, sourceKnown: true, newestDecoderLossy: false, musicLeavesSamplesAlone: changed), true)
// pastor Mac, Love In The Past Tense (24 bit, 96k): AAC start, then the lossless decoder took over. Plain 24-bit
// tracks there are off both grids too, so the start alone says nothing once the lossless decoder plays
check("lossless upgrade, settings change samples: not lossy", SourceInference.offGridIsLossy(trackStartedLossy: true, upgradedToLossless: true, sourceKnown: true, newestDecoderLossy: false, musicLeavesSamplesAlone: changed), false)
// the same, but nothing readable in Music changes samples: off every grid on the lossless decoder is still lossy
check("lossless upgrade, nothing changes samples: lossy", SourceInference.offGridIsLossy(trackStartedLossy: true, upgradedToLossless: true, sourceKnown: true, newestDecoderLossy: false, musicLeavesSamplesAlone: alone), true)
// a source a decoder line or the library already told is never turned lossy by the samples
check("known source is not guessed", SourceInference.offGridIsLossy(trackStartedLossy: false, sourceKnown: true, newestDecoderLossy: true, musicLeavesSamplesAlone: alone), false)
// the settings are only read when they can matter
var reads = 0
_ = SourceInference.offGridIsLossy(trackStartedLossy: false, sourceKnown: false, newestDecoderLossy: false, musicLeavesSamplesAlone: { reads += 1; return true })
check("settings not read without a lossy decoder", reads == 0, true)

// Dolby Atmos is only a question for an Apple Music subscription stream
check("subscription stream", SourceInference.isSubscriptionStream(cloud: "subscription", localFile: false), true)
check("downloaded subscription track", SourceInference.isSubscriptionStream(cloud: "subscription", localFile: true), true)
check("stream with empty library info", SourceInference.isSubscriptionStream(cloud: "", localFile: false), true)
check("stream with missing value status", SourceInference.isSubscriptionStream(cloud: "missing value", localFile: false), true)
check("local file, no cloud status", SourceInference.isSubscriptionStream(cloud: "", localFile: true), false)
check("matched, not downloaded", SourceInference.isSubscriptionStream(cloud: "matched", localFile: false), false)
check("matched, downloaded", SourceInference.isSubscriptionStream(cloud: "matched", localFile: true), false)
check("uploaded", SourceInference.isSubscriptionStream(cloud: "uploaded", localFile: false), false)
check("purchased", SourceInference.isSubscriptionStream(cloud: "purchased", localFile: true), false)

// Music's Sound Check line: on with a scalar below 1 scales the samples
let onLine = "2026-10-29 11:21:07.748 Df Music[37604:1d7372] [com.apple.coreaudio:aqme]        MEMixerChannel.cpp:4969  ionc@0x797c9b9400 offline false, Sound Check on, flags 0x0, err 0, scalar 0.434"
let offLine = "2026-10-29 10:59:02.100 Df Music[37604:1d7372] [com.apple.coreaudio:aqme]        MEMixerChannel.cpp:4969  ionc@0x797c9b9400 offline false, Sound Check off, flags 0x0, err 0, scalar 1.000"
check("Sound Check on line parses", SoundCheckLine.parse(onLine) == SoundCheckLine(on: true, scalar: 0.434), true)
check("Sound Check off line parses", SoundCheckLine.parse(offLine) == SoundCheckLine(on: false, scalar: 1.0), true)
check("other lines do not parse", SoundCheckLine.parse("MEMixerChannel.cpp:4476  mForceSoundCheck 0, gSoundCheckEnabled 1, mLoudnessDict {") == nil, true)
check("scalar 0.434 changes samples", SoundCheckLine(on: true, scalar: 0.434).changesSamples, true)
check("scalar 1.000 leaves samples alone", SoundCheckLine(on: true, scalar: 1.0).changesSamples, false)
let t0 = MonotonicInstant(seconds: 1000)
let scaled = SoundCheckLine(on: true, scalar: 0.434)
let unity = SoundCheckLine(on: true, scalar: 1.0)
var history = SoundCheckHistory()
check("no line: unknown", history.changesSamples() == nil, true)
history.record(scaled, at: t0)
check("a line but no track start: unknown", history.changesSamples() == nil, true)
history.trackStarted(at: t0.addingTimeInterval(2))
check("the line logged before the track started is its line", history.forTrack() == scaled, true)
// pre-roll: the next track's line (scalar 1.000) lands long before the current track ends
history.record(unity, at: t0.addingTimeInterval(200))
check("a later line is the next track's: the playing track stays scaled", history.changesSamples() == true, true)
check("the menu line stays the scaled one", history.forTrack() == scaled, true)
history.trackStarted(at: t0.addingTimeInterval(240))
check("the next track starts: its own line (pre-rolled) is unity", history.changesSamples() == false, true)
// a setup that comes after Playing
history.trackStarted(at: t0.addingTimeInterval(300))
history.record(scaled, at: t0.addingTimeInterval(302))
check("a line within the grace after the start is the track's", history.changesSamples() == true, true)
history.trackStarted(at: t0.addingTimeInterval(400))
history.record(scaled, at: t0.addingTimeInterval(410))
check("a line past the grace is the next track's, and this one has none: unknown", history.changesSamples() == nil, true)
history.trackStarted(at: t0.addingTimeInterval(500))
check("the next track's pre-rolled line (scaled, logged at 410) is its own", history.changesSamples() == true, true)
history.trackStarted(at: t0.addingTimeInterval(600))
check("a new track with no line of its own does not inherit the prior track's scalar", history.changesSamples() == nil && history.forTrack() == nil, true)
var gap = SoundCheckHistory()
gap.record(unity, at: t0)
gap.trackStarted(at: t0.addingTimeInterval(1))
gap.trackStarted(at: t0.addingTimeInterval(100))
check("unity prior track, new track with no line: unknown, not unity", gap.changesSamples() == nil, true)
var gap2 = SoundCheckHistory()
gap2.record(scaled, at: t0)
gap2.trackStarted(at: t0.addingTimeInterval(1))
gap2.trackStarted(at: t0.addingTimeInterval(100))
check("scaled prior track, new track with no line: unknown, not scaled", gap2.changesSamples() == nil, true)
var late = SoundCheckHistory()
late.record(unity, at: t0)
late.trackStarted(at: t0.addingTimeInterval(8))
late.record(scaled, at: t0.addingTimeInterval(60))
check("the first track's line is the one before it started, not a late one", late.changesSamples() == false, true)
// the engine started while an earlier track played: its line is not the first seen track's
var stale = SoundCheckHistory()
stale.record(scaled, at: t0)
stale.trackStarted(at: t0.addingTimeInterval(19))
stale.record(unity, at: t0.addingTimeInterval(20))
check("first start: a stale pre-start line is ignored, the track's own line stands", stale.forTrack() == unity && stale.changesSamples() == false, true)
var stale2 = SoundCheckHistory()
stale2.record(scaled, at: t0)
stale2.trackStarted(at: t0.addingTimeInterval(19))
check("first start: only a stale line means unknown", stale2.changesSamples() == nil, true)
var fresh = SoundCheckHistory()
fresh.record(scaled, at: t0.addingTimeInterval(10))
fresh.trackStarted(at: t0.addingTimeInterval(19))
check("first start: a line 9 s before the start is the track's", fresh.changesSamples() == true, true)
// known limit: the line carries no track name, so the unseen earlier track's late setup line inside the window is taken
var staleInside = SoundCheckHistory()
staleInside.record(scaled, at: t0)
staleInside.trackStarted(at: t0.addingTimeInterval(9))
check("first start: a line 9 s before the start is taken even if it was the earlier track's late setup (known limit)", staleInside.changesSamples() == true, true)
var both = SoundCheckHistory()
both.record(unity, at: t0)
both.trackStarted(at: t0.addingTimeInterval(1))
both.record(scaled, at: t0.addingTimeInterval(3))
check("scaled wins among the track's lines", both.changesSamples() == true, true)
check("and is the menu's line", both.forTrack() == scaled, true)
// fast skip: A starts, Music logs B's scaled line inside A's grace, B starts 1 s later
var fast = SoundCheckHistory()
fast.record(unity, at: t0)
fast.trackStarted(at: t0.addingTimeInterval(1))
fast.record(scaled, at: t0.addingTimeInterval(4))
fast.trackStarted(at: t0.addingTimeInterval(5))
check("fast skip: B's scaled line inside A's grace is B's", fast.changesSamples() == true, true)
var fast2 = SoundCheckHistory()
fast2.record(unity, at: t0)
fast2.trackStarted(at: t0.addingTimeInterval(1))
fast2.record(scaled, at: t0.addingTimeInterval(4))
fast2.trackStarted(at: t0.addingTimeInterval(20))
check("skip after the grace, A had its own line: B still scaled", fast2.changesSamples() == true, true)
var fast3 = SoundCheckHistory()
fast3.trackStarted(at: t0)
fast3.record(scaled, at: t0.addingTimeInterval(2))
fast3.trackStarted(at: t0.addingTimeInterval(4))
check("A's only line is its late setup: B does not inherit it", fast3.changesSamples() == nil, true)
var fast4 = SoundCheckHistory()
fast4.record(scaled, at: t0)
fast4.trackStarted(at: t0.addingTimeInterval(1))
fast4.record(unity, at: t0.addingTimeInterval(3))
fast4.trackStarted(at: t0.addingTimeInterval(4))
check("fast skip with a unity line: unknown, not unity", fast4.changesSamples() == nil, true)
// consecutive fast skips: A unity, B scaled in A's grace, C scaled in B's grace
var fast5 = SoundCheckHistory()
fast5.record(unity, at: t0)
fast5.trackStarted(at: t0.addingTimeInterval(1))
fast5.record(scaled, at: t0.addingTimeInterval(4))
fast5.trackStarted(at: t0.addingTimeInterval(5))
fast5.record(scaled, at: t0.addingTimeInterval(7))
fast5.trackStarted(at: t0.addingTimeInterval(8))
check("consecutive fast skips: C's scaled line inside B's grace is C's", fast5.changesSamples() == true, true)
fast5.trackStarted(at: t0.addingTimeInterval(9))
check("a fourth track with no line of its own stays unknown", fast5.changesSamples() == nil, true)
var quit = history
quit.clear()
check("after Music quits: nothing known", quit.changesSamples() == nil && quit.forTrack() == nil, true)
quit.record(unity, at: t0.addingTimeInterval(500))
check("the new process's first line, no track yet: unknown, not the old scalar", quit.changesSamples() == nil, true)
quit.trackStarted(at: t0.addingTimeInterval(501))
check("then its own line decides", quit.changesSamples() == false, true)

// a later line of another item is not the playing track's
var other = SoundCheckHistory()
other.record(unity, at: t0)
other.trackStarted(at: t0.addingTimeInterval(1))
other.record(scaled, at: t0.addingTimeInterval(60))
check("a later scaled line of another item does not scale the playing track", other.changesSamples() == false, true)

// MARK: - #98 MusicSoundCheckPref consistent parsing
check("#98 SoundCheckPref absent -> .absent & enabled", MusicSoundCheckPref.parse(nil) == .absent && MusicSoundCheckPref.parse(nil).isEnabled, true)
check("#98 SoundCheckPref Int 0 -> .off & disabled", MusicSoundCheckPref.parse(0) == .off && !MusicSoundCheckPref.parse(0).isEnabled, true)
check("#98 SoundCheckPref Bool false -> .off & disabled", MusicSoundCheckPref.parse(false) == .off && !MusicSoundCheckPref.parse(false).isEnabled, true)
check("#98 SoundCheckPref Int 1 -> .on & enabled", MusicSoundCheckPref.parse(1) == .on && MusicSoundCheckPref.parse(1).isEnabled, true)
check("#98 SoundCheckPref Bool true -> .on & enabled", MusicSoundCheckPref.parse(true) == .on && MusicSoundCheckPref.parse(true).isEnabled, true)

// MARK: - #96 / #98 DecoderInputFormat exact FourCC parsing (no broad 'lac' match)
do {
    let alac = DecoderInputFormat.parse("ACAppleLosslessDecoder.cpp:123 Input format: 2 ch, 96000 Hz, 'alac' (0x00000000) from 24-bit source, 4096 frames/packet")
    check("#98 alac parses lossless 96k/24-bit", alac == DecoderInputFormat(rate: 96000, bits: 24, lossless: true), true)

    let qlac = DecoderInputFormat.parse("Input format: 2 ch, 44100 Hz, 'qlac' (0x00000000)")
    check("#98 qlac parses lossless 44.1k nil-bits", qlac == DecoderInputFormat(rate: 44100, bits: nil, lossless: true), true)

    let flac = DecoderInputFormat.parse("Input format: 2 ch, 192000 Hz, 'flac' from 24-bit source")
    check("#98 flac parses lossless 192k/24-bit", flac == DecoderInputFormat(rate: 192000, bits: 24, lossless: true), true)

    let lpcm = DecoderInputFormat.parse("Input format: 2 ch, 44100 Hz, 'lpcm' (0x0000000C) 16-bit little-endian signed integer")
    check("#96/#98 lpcm parses lossless 44.1k/16-bit", lpcm == DecoderInputFormat(rate: 44100, bits: 16, lossless: true), true)

    // Regression: words like "playback", "black", "place" must NOT make AAC count as lossless
    let aacPlayback = DecoderInputFormat.parse("playback black place Input format: 2 ch, 44100 Hz, 'aac ' (0x00000000) 0 bits/channel, 1024 frames/packet")
    check("#98 aac with 'playback'/'black'/'place' is NOT lossless", aacPlayback == DecoderInputFormat(rate: 44100, bits: nil, lossless: false), true)

    // #145: Standard Mode follows lossy playback decoder lines
    check("#145 AAC decoder line gives a lossy rate", DecoderInputFormat.lossyPlaybackRate("ACMP4AACBaseDecoder.cpp:311   (0x74c1088e40) Input format:  2 ch,  44100 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0") == 44100, true)
    check("#145 AAC encoder line is not a playback rate", DecoderInputFormat.lossyPlaybackRate("ACMP4AACBaseEncoder.cpp:311 (0x1) Input format:  2 ch,  44100 Hz, Float32, interleaved") == nil, true)
    check("#145 ALAC line is not a lossy rate", DecoderInputFormat.lossyPlaybackRate("ACAppleLosslessDecoder.cpp:681 (0x1) Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet") == nil, true)
    check("#145 qlac wrapper line is not a lossy rate", DecoderInputFormat.lossyPlaybackRate("ACCPEDecoderWrapper.cpp:320 (0x1) Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel") == nil, true)

    check("#98 zero Hz rejected", DecoderInputFormat.parse("Input format: 2 ch, 0 Hz, 'alac'") == nil, true)
}

// MARK: - #103 SoundCheckLine scalar ordering & rapid-skip post-start precedence
do {
    let weird = "scalar 0.123 something, Sound Check off, flags 0x0, err 0, scalar 1.000"
    check("#103 SoundCheckLine parses scalar AFTER Sound Check on/off", SoundCheckLine.parse(weird) == SoundCheckLine(on: false, scalar: 1.0), true)

    var rapid = SoundCheckHistory()
    rapid.record(unity, at: t0)
    rapid.trackStarted(at: t0.addingTimeInterval(1))
    rapid.record(scaled, at: t0.addingTimeInterval(3)) // late line in Track A's grace window
    rapid.trackStarted(at: t0.addingTimeInterval(4))   // rapid skip to Track B
    rapid.record(unity, at: t0.addingTimeInterval(5))  // Track B's own post-start unity line
    check("#103 rapid skip: Track B's own post-start unity line beats Track A's ambiguous late scaled line", rapid.changesSamples() == false, true)
}

// MARK: - #120 Reject Music AAC encoder Input format lines
do {
    let encLine = "Music[42555] [com.apple.coreaudio:ac] ACMP4AACBaseEncoder.cpp:311 (0x77afceca40) Input format:  2 ch,  44100 Hz, Float32, interleaved"
    check("#120 ACMP4AACBaseEncoder line rejected", DecoderInputFormat.parse(encLine) == nil, true)
    check("#120 raw Float32 interleaved encoder input rejected", DecoderInputFormat.parse("Input format: 2 ch, 44100 Hz, Float32, interleaved") == nil, true)
    check("#120 generic Encoder.cpp component rejected", DecoderInputFormat.parse("AudioConverterEncoder.cpp:42 Input format: 2 ch, 48000 Hz, 'aac '") == nil, true)
    let decLine = "Music[42555] [com.apple.coreaudio:ac] ACMP4AACBaseDecoder.cpp:250 Input format: 2 ch, 44100 Hz, 'aac ' (0x00000000) 0 bits/channel, 1024 frames/packet"
    check("#120 genuine AAC decoder line still parses lossy", DecoderInputFormat.parse(decLine) == DecoderInputFormat(rate: 44100, bits: nil, lossless: false), true)
}

// MARK: - #121 Unverified library fallback (never silently treated as local file)
do {
    let failedLookup = SourceInference.resolveLibrarySource(expectedName: "One Slip (Remix 2019)", reported: nil)
    check("#121 nil trackSource -> streamed=true (unverified)", failedLookup.streamed && !failedLookup.lossy && failedLookup.filePath == nil, true)
    check("#121 nil trackSource logs diagnostic note", failedLookup.note.contains("unavailable"), true)

    let mismatch = SourceInference.resolveLibrarySource(
        expectedName: "One Slip (Remix 2019)",
        reported: (name: "Father, Son", kind: "Apple Lossless audio file", cloud: "", localFile: true, filePath: "/tmp/father.m4a")
    )
    check("#121 name mismatch -> streamed=true (unverified, ignores stale filePath)", mismatch.streamed && !mismatch.lossy && mismatch.filePath == nil, true)
    check("#121 name mismatch logs diagnostic note", mismatch.note.contains("mismatch"), true)

    let localALAC = SourceInference.resolveLibrarySource(
        expectedName: "Track",
        reported: (name: "Track", kind: "Apple Lossless audio file", cloud: "", localFile: true, filePath: "/tmp/t.m4a")
    )
    check("#121 confirmed local ALAC -> streamed=false, lossy=false, keeps path", !localALAC.streamed && !localALAC.lossy && localALAC.filePath == "/tmp/t.m4a", true)

    let subStream = SourceInference.resolveLibrarySource(
        expectedName: "One Slip (Remix 2019)",
        reported: (name: "One Slip (Remix 2019)", kind: "Apple Music AAC audio file", cloud: "subscription", localFile: false, filePath: nil)
    )
    check("#121 subscription stream -> streamed=true, lossy=false", subStream.streamed && !subStream.lossy, true)

    let uploadedAAC = SourceInference.resolveLibrarySource(
        expectedName: "Old MP3",
        reported: (name: "Old MP3", kind: "AAC audio file", cloud: "uploaded", localFile: false, filePath: nil)
    )
    check("#121 uploaded AAC -> streamed=false, lossy=true", !uploadedAAC.streamed && uploadedAAC.lossy, true)
}

// MARK: - #122 Defer lossy decoder lines while holding a stream at the gate
do {
    check("#122 lossy line during stream hold is deferred", SourceInference.shouldDeferLossyDuringHold(lossless: false, holdingForStream: true), true)
    check("#122 lossless line during stream hold decides immediately", SourceInference.shouldDeferLossyDuringHold(lossless: true, holdingForStream: true), false)
    check("#122 lossy line when not holding for stream decides immediately", SourceInference.shouldDeferLossyDuringHold(lossless: false, holdingForStream: false), false)
}

// MARK: - #125 Log a decoder line whenever it says something new
do {
    let aac = DecoderInputFormat(rate: 44100, bits: nil, lossless: false)
    let alac24 = DecoderInputFormat(rate: 44100, bits: 24, lossless: true)
    let alac16 = DecoderInputFormat(rate: 44100, bits: 16, lossless: true)
    let alac96 = DecoderInputFormat(rate: 96000, bits: 24, lossless: true)
    check("#125 first line is logged", SourceInference.shouldLogDecoderLine(aac, previous: nil, sincePrevious: 0), true)
    // Been Undone (Bright-Side Mix): the AAC line, then the ALAC line 0.1-0.4 s later at the same rate
    check("#125 lossless line 0.2 s after a lossy one at the same rate is logged", SourceInference.shouldLogDecoderLine(alac24, previous: aac, sincePrevious: 0.2), true)
    check("#125 lossy line 0.2 s after a lossless one at the same rate is logged", SourceInference.shouldLogDecoderLine(aac, previous: alac24, sincePrevious: 0.2), true)
    check("#125 another depth at the same rate is logged", SourceInference.shouldLogDecoderLine(alac16, previous: alac24, sincePrevious: 0.2), true)
    check("#125 another rate is logged", SourceInference.shouldLogDecoderLine(alac96, previous: alac24, sincePrevious: 0.2), true)
    check("#125 the same line within 0.5 s is not logged again", SourceInference.shouldLogDecoderLine(alac24, previous: alac24, sincePrevious: 0.2), false)
    check("#125 the same line after 0.5 s is logged", SourceInference.shouldLogDecoderLine(alac24, previous: alac24, sincePrevious: 0.6), true)
    // the qlac wrapper's line has no depth: after a line with one at the same rate it says nothing new
    let qlac = DecoderInputFormat(rate: 44100, bits: nil, lossless: true)
    check("#125 depthless line after one with a depth at the same rate is not logged", SourceInference.shouldLogDecoderLine(qlac, previous: alac16, sincePrevious: 0.001), false)
    check("#125 a depth after a depthless line is logged", SourceInference.shouldLogDecoderLine(alac16, previous: qlac, sincePrevious: 0.02), true)
    check("#125 depthless lossless line after a lossy one is logged", SourceInference.shouldLogDecoderLine(qlac, previous: aac, sincePrevious: 0.24), true)
    check("#125 depthless line at another rate is logged", SourceInference.shouldLogDecoderLine(DecoderInputFormat(rate: 96000, bits: nil, lossless: true), previous: alac16, sincePrevious: 0.1), true)
    // engineS.log, Down In It 5.079-5.525: each qlac/alac pair printed every line, alternating "(lossless)" and
    // "16-bit (lossless)"; compared with the previous LOGGED line, a pair prints once and the AAC line still shows
    let t0 = MonotonicInstant(seconds: 100)
    let seq: [(TimeInterval, DecoderInputFormat, Bool)] = [
        (5.079, aac, true), (5.319, qlac, true), (5.339, alac16, true), (5.340, qlac, false), (5.340, alac16, false),
        (5.403, aac, true), (5.525, qlac, true), (5.525, alac16, true), (5.525, qlac, false), (5.525, alac16, false),
        (19.647, qlac, true), (19.650, alac16, true), (19.653, qlac, false), (19.655, alac16, false),
    ]
    var filter = DecoderLineLog()
    let got = seq.map { filter.shouldLog($0.1, at: t0.addingTimeInterval($0.0)) }
    check("#125 Down In It's decoder lines: one line per change", got == seq.map { $0.2 }, true)
}

// MARK: - A lossy line after the track's own lossless line is Music's AAC rendition, not a lossy source
do {
    // Down In It (44.1k/16 lossless stream): decided lossless on its own qlac line, then Music set up its AAC
    // rendition again 0.08 s later at the same rate, in the track's window; it stayed labeled lossy
    check("lossy line after the track's own lossless line does not mark it lossy", SourceInference.ownLossyLineMarksLossy(sourceLossy: false, takeBackLine: false, ownLosslessLineSeen: true), false)
    // "Uniform": decided lossless for want of a line, then only a lossy line of its own came: lossy
    check("a track whose only own line is lossy is lossy", SourceInference.ownLossyLineMarksLossy(sourceLossy: false, takeBackLine: false, ownLosslessLineSeen: false), true)
    check("a take-back's lossless line keeps it lossless", SourceInference.ownLossyLineMarksLossy(sourceLossy: false, takeBackLine: true, ownLosslessLineSeen: false), false)
    check("already lossy: not marked again", SourceInference.ownLossyLineMarksLossy(sourceLossy: true, takeBackLine: false, ownLosslessLineSeen: false), false)
}

// MARK: - #142: the window for a track's own lines after a switch's play
do {
    check("a verified rate: 1 s after the play", SourceInference.ownLineWindowAfterPlay(rateUnverified: false) == 1, true)
    check("an unverified stream rate: 3 s, its line comes 1.4-2.3 s after the play", SourceInference.ownLineWindowAfterPlay(rateUnverified: true) == 3, true)
}

// MARK: - Music's rate for a track stays unverified unless a fresh line of its own or a file confirms it
do {
    func unverified(streamed: Bool = false, ownLineAge: TimeInterval?, file: Bool = false, libLossy: Bool = false) -> Bool {
        SourceInference.musicRateUnverified(streamed: streamed, ownLineAge: ownLineAge, verifiedFile: file, libraryLossy: libLossy)
    }
    // Age of Anxiety I (96k/24 stream) played by ID after seeks in Down In It: the newest 44.1k line, 12.17 s before
    // its Playing, was taken as its own; its own 96k lossless line 0.4 s later changed nothing
    check("a line 12 s before Playing leaves Music's rate unverified", unverified(ownLineAge: 12.17), true)
    check("a line 0.4 s after Playing verifies Music's rate", unverified(ownLineAge: -0.4), false)
    check("a line 2 s before Playing verifies Music's rate", unverified(ownLineAge: 2), false)
    check("#121 no own line and no file: unverified", unverified(ownLineAge: nil), true)
    check("#121 a stream is unverified", unverified(streamed: true, ownLineAge: nil), true)
    check("a local file's header verifies it", unverified(ownLineAge: nil, file: true), false)
    // #142: a stream line that replaced Music's catalog rate (#135) verifies it; the next track's pre-roll must not upgrade it
    check("#142 the stream's own line over Music's rate leaves nothing unverified", SourceInference.musicRateUnverified(streamed: true, ownLineAge: 0.2, verifiedFile: false, libraryLossy: false, lineOverMusic: true), false)
    check("#142 without the override a stream stays unverified", SourceInference.musicRateUnverified(streamed: true, ownLineAge: 0.2, verifiedFile: false, libraryLossy: false), true)
    check("a lossy library file is not unverified", unverified(ownLineAge: nil, libLossy: true), false)
}

// MARK: - #124 Grid windows next to a decoder line, and the lossy rendition after a rewind
do {
    let base = MonotonicInstant(seconds: 5000)
    func at(_ s: TimeInterval) -> MonotonicInstant { base.addingTimeInterval(s) }
    func clean(start: TimeInterval, notice: TimeInterval? = nil, line: TimeInterval? = nil, since: TimeInterval = -10) -> Bool {
        SourceInference.gridWindowIsClean(playing: true, inRoutine: false, start: at(start), end: at(start + 0.5), measuringSince: at(since),
                                          lastNoticeAt: notice.map(at) ?? .distantPast, lastDecoderLineAt: line.map(at) ?? .distantPast)
    }
    // a seek: Music logs a new decoder line, and the window that starts 0.3 s later still holds the handover
    check("#124 window starting 0.3 s after a decoder line is not clean", clean(start: 0.3, line: 0), false)
    check("#124 window starting 1.2 s after a decoder line is clean", clean(start: 1.2, line: 0), true)
    check("#124 window holding a decoder line is not clean", clean(start: 0, line: 0.2), false)
    // the notice test used the window's end: a window starting 0.8 s after a notice ended 1.3 s after it and counted
    check("#124 window starting 0.8 s after a notice is not clean", clean(start: 0.8, notice: 0), false)
    check("#124 window starting 1.1 s after a notice is clean", clean(start: 1.1, notice: 0), true)
    check("#124 no notice, no line: clean", clean(start: 0), true)
    check("#124 the first second after a reset is not clean", clean(start: 0.2, since: 0), false)
    check("#124 a window over 1 s long is not clean", SourceInference.gridWindowIsClean(playing: true, inRoutine: false, start: at(0), end: at(1.5), measuringSince: at(-10), lastNoticeAt: .distantPast, lastDecoderLineAt: .distantPast), false)
    check("#124 not playing is not clean", SourceInference.gridWindowIsClean(playing: false, inRoutine: false, start: at(0), end: at(0.5), measuringSince: at(-10), lastNoticeAt: .distantPast, lastDecoderLineAt: .distantPast), false)
    check("#124 in a switch is not clean", SourceInference.gridWindowIsClean(playing: true, inRoutine: true, start: at(0), end: at(0.5), measuringSince: at(-10), lastNoticeAt: .distantPast, lastDecoderLineAt: .distantPast), false)

    // 0.5 s windows at 96 kHz, stereo: 96000 nonzero samples each
    let aac = GridCounts(nz: 96000, off16: 96000, off24: 95900, far16: 95000, low: 3000, far24: 700) // on neither grid
    let alac24 = GridCounts(nz: 96000, off16: 95000, off24: 0, far16: 94000, low: 3000, far24: 0)  // on the 24-bit grid
    let levelChange = GridCounts(nz: 96000, off16: 96000, off24: 95900, far16: 95000, low: 3000, far24: 720) // ~24% past 3/8 of a step

    // Runs 0.5 s windows from `from` to `to`, each judged by the engine's rule; returns the meter.
    func run(_ m: inout GridDepthMeter, from: TimeInterval, to: TimeInterval, counts: GridCounts, line: TimeInterval?, notice: TimeInterval?) {
        var t = from
        while t + 0.5 <= to + 1e-9 {
            let since = m.since ?? at(t)
            let c = SourceInference.gridWindowIsClean(playing: true, inRoutine: false, start: at(t), end: at(t + 0.5), measuringSince: since,
                                                      lastNoticeAt: notice.map(at) ?? .distantPast, lastDecoderLineAt: line.map(at) ?? .distantPast)
            _ = m.add(counts, clean: c, at: at(t + 0.5), minNonzero: 96000)
            t += 0.5
        }
    }

    // Age of Anxiety I (engine-seek.log): the lossless 96k line decided the track and armed the 5 s await at 2.17;
    // the switch rewound to 0.001 and played at 4.83; Music logged a lossy 48k line at 4.99 (Paused/Playing notices
    // 4.99) and played its AAC rendition for ~3.5 s, then the ALAC one on the 24-bit grid.
    var age = GridDepthMeter()
    age.reset(at: at(2.17)); age.awaitClean(until: at(7.17))
    // #124 (b): the lossy line for a track decided lossless starts measuring over and waits 10 s
    age.reset(at: at(4.99)); age.awaitClean(until: at(14.99))
    run(&age, from: 4.99, to: 8.49, counts: aac, line: 4.99, notice: 4.99)
    check("#124 Age of Anxiety: no verdict during the AAC rendition", age.verdict == nil, true)
    run(&age, from: 8.49, to: 12.49, counts: alac24, line: 4.99, notice: 4.99)
    check("#124 Age of Anxiety: 24 bit once ALAC plays", age.verdict == 24, true)
    check("#124 Age of Anxiety: on the grid, not near it", age.near, false)

    // the same trace with only the old 5 s await armed before the rewind: it expires during the AAC rendition
    var old = GridDepthMeter()
    old.reset(at: at(2.17)); old.awaitClean(until: at(7.17))
    run(&old, from: 4.99, to: 8.49, counts: aac, line: nil, notice: 4.99)
    run(&old, from: 8.49, to: 12.49, counts: alac24, line: nil, notice: 4.99)
    check("#124 old await armed before the rewind: the AAC rendition settles it at neither", old.verdict == 0, true)

    // #126, Down In It (engine-final.log): decided lossless at the DAC's rate, so no hold. Its AAC line came first
    // (261.77), its ALAC line 0.4 s later (262.17) armed the upgrade's await, and AAC played on until about 267.7.
    // 0.5 s windows at 44.1k stereo.
    let aac44 = GridCounts(nz: 44100, off16: 44100, off24: 44050, far16: 43000, low: 1500, far24: 360)
    let alac16 = GridCounts(nz: 44100, off16: 0, off24: 0, far16: 0, low: 1500, far24: 0)
    var down = GridDepthMeter()
    down.reset(at: at(0)); down.awaitClean(until: at(SourceInference.lossyRenditionAwait))
    var t = 0.0
    while t < 9 {
        let c = SourceInference.gridWindowIsClean(playing: true, inRoutine: false, start: at(t), end: at(t + 0.5), measuringSince: at(0),
                                                  lastNoticeAt: .distantPast, lastDecoderLineAt: at(0))
        _ = down.add(t < 5.5 ? aac44 : alac16, clean: c, at: at(t + 0.5), minNonzero: 44100)
        t += 0.5
    }
    check("#126 Down In It: AAC for 5.5 s after the ALAC line does not settle the depth", down.verdict == 16, true)

    // a later await never shortens an earlier, longer one (the take-back's 5 s after the lossy line's 10 s)
    var keep = GridDepthMeter()
    keep.reset(at: at(0)); keep.awaitClean(until: at(10)); keep.awaitClean(until: at(5))
    check("#124 the longer await is kept", keep.awaitUntil == at(10), true)

    // a genuine level change: off every grid in every clean window, no decoder line: still neither
    var level = GridDepthMeter()
    level.reset(at: at(0))
    run(&level, from: 0, to: 6, counts: levelChange, line: nil, notice: nil)
    check("#124 genuine level change: neither", level.verdict == 0, true)
    check("#124 genuine level change: not near", level.near, false)

    // the verdict still only ranks up: a 24-bit track that goes off every grid later is neither
    var up = GridDepthMeter()
    up.reset(at: at(0))
    run(&up, from: 0, to: 4, counts: alac24, line: nil, notice: nil)
    check("#124 ranks: 24 first", up.verdict == 24, true)
    run(&up, from: 4, to: 8, counts: levelChange, line: nil, notice: nil)
    check("#124 ranks: then neither", up.verdict == 0, true)
}

do {
    // torture 2026-12-06: Flowers of Neptune 6 was taken back and superseded by u_44100_16_a (a 16-bit WAV). The only
    // new line was Flowers' lossy 48k one, and the file was marked lossy from it.
    typealias L = DecoderInputFormat
    let flowersAAC = L(rate: 48000, bits: nil, lossless: false)
    check("take-back: another rate's lossy line is not the track's", SourceInference.takeBackSourceLine([flowersAAC], rate: 44100) == nil, true)
    check("take-back: another rate's lossless line is not the track's", SourceInference.takeBackSourceLine([L(rate: 96000, bits: 24, lossless: true)], rate: 44100) == nil, true)
    check("take-back: a lossy line at its rate is", SourceInference.takeBackSourceLine([L(rate: 44100, bits: nil, lossless: false)], rate: 44100) == L(rate: 44100, bits: nil, lossless: false), true)
    check("take-back: its lossless line with a depth wins over a later AAC one",
          SourceInference.takeBackSourceLine([L(rate: 44100, bits: 16, lossless: true), L(rate: 44100, bits: nil, lossless: false), flowersAAC], rate: 44100) == L(rate: 44100, bits: 16, lossless: true), true)
}

do {
    // R3, bench 2026-12-07: Age of Anxiety I, a 96k/24 stream, was landed on during a take-back. Music said 44100, its
    // own 96k line came before or after the decision, and it played at 44.1 kHz (3 of 4 tries).
    typealias L = DecoderInputFormat
    let age = L(rate: 96000, bits: 24, lossless: true), aac = L(rate: 48000, bits: nil, lossless: false)
    func r(_ lines: [DecoderInputFormat], streamed: Bool = true) -> (rate: Double, unverified: Bool) {
        SourceInference.takeBackRate(musicRate: 44100, linesSinceStart: lines, streamed: streamed)
    }
    check("R3 its lossless line at another rate decides", r([aac, age]).rate == 96000, true)
    check("R3 a rate taken from its line is verified", r([aac, age]).unverified, false)
    check("R3 no line yet: Music's rate, unverified", r([]).rate == 44100 && r([]).unverified, true)
    check("R3 only a lossy line: Music's rate, unverified", r([aac]).rate == 44100 && r([aac]).unverified, true)
    // a lossless line at Music's rate confirms it: the other one is the next track's (as for a new track)
    let own = L(rate: 44100, bits: 16, lossless: true)
    check("R3 a line at Music's rate confirms it", r([own, age]).rate == 44100 && !r([own, age]).unverified, true)
    check("R3 a local file keeps Music's rate", r([age], streamed: false).rate == 44100 && !r([age], streamed: false).unverified, true)
}

do {
    // a stream that drops to its lossy rendition mid-track (a slow network) changes the label, and back again
    check("downgrade: off the grid after its lossy line is lossy",
          SourceInference.offGridIsLossy(trackStartedLossy: false, upgradedToLossless: false, sourceKnown: true, newestDecoderLossy: false, lossyRendition: true, musicLeavesSamplesAlone: { true }), true)
    check("downgrade: not when Music changes the samples",
          SourceInference.offGridIsLossy(trackStartedLossy: false, upgradedToLossless: false, sourceKnown: true, newestDecoderLossy: false, lossyRendition: true, musicLeavesSamplesAlone: { false }), false)
    check("late upgrade: a lossless line at its rate relabels",
          SourceInference.lateLineRelabelsLossless(sourceLossy: true, lossless: true, atTrackRate: true, left: 200), true)
    check("late upgrade: not the next track's pre-roll", SourceInference.lateLineRelabelsLossless(sourceLossy: true, lossless: true, atTrackRate: true, left: 11), false)
    check("late upgrade: not another rate's line", SourceInference.lateLineRelabelsLossless(sourceLossy: true, lossless: true, atTrackRate: false, left: 200), false)
    check("late upgrade: nothing to do for a lossless label", SourceInference.lateLineRelabelsLossless(sourceLossy: false, lossless: true, atTrackRate: true, left: 200), false)
}

do {
    // pastor Mac, 2026-12-07, rapid next: the new track starts inside the previous track's own window. Times in s.
    let t0 = MonotonicInstant.now
    func at(_ s: Double) -> MonotonicInstant { t0.addingTimeInterval(s) }
    func own(_ line: Double, prev: Double, until: Double, announced: Double?) -> Bool {
        SourceInference.canBeOwnLine(at(line), previousTrackAt: at(prev), previousOwnUntil: at(until), announcedAt: announced.map(at))
    }
    // Remember, O Thou Man: announced (Paused) at 1804.117, its 44.1k line 1804.464, previous window to 1805.708
    check("skip: a line after the track was announced is its own", own(1804.464, prev: 1802.708, until: 1805.708, announced: 1804.117), true)
    // Sweetwater Stride: announced 2752.095, its line 2752.457, previous window to 2753.590
    check("skip: the same for Sweetwater Stride", own(2752.457, prev: 2750.590, until: 2753.590, announced: 2752.095), true)
    check("skip: a line before the announcement stays the previous track's", own(1803.853, prev: 1802.708, until: 1805.708, announced: 1804.117), false)
    check("no earlier announcement: the previous window still holds", own(1804.464, prev: 1802.708, until: 1805.708, announced: nil), false)
    check("after the previous window", own(1806.0, prev: 1802.708, until: 1805.708, announced: nil), true)
    check("a line from before the previous track began is never its own", own(1802.0, prev: 1802.708, until: 1805.708, announced: 1801.0), false)
}

do {
    // #135, pastor Mac, 2026-12-07, rapid next: Music's catalog rate (44100) is wrong, the stream's own line comes
    // before the deciding Playing, and the DAC is already at 44100, so nothing holds. Times in s from the engine log.
    typealias L = DecoderInputFormat
    let t0 = MonotonicInstant.now
    func at(_ s: Double) -> MonotonicInstant { t0.addingTimeInterval(s) }
    func line(_ s: Double, _ rate: Double, _ bits: Int? = nil, lossless: Bool = true) -> (at: MonotonicInstant, format: DecoderInputFormat) {
        (at(s), L(rate: rate, bits: bits, lossless: lossless))
    }
    func pick(_ lines: [(at: MonotonicInstant, format: DecoderInputFormat)], previousRate: Double? = 44100, prev: Double, announced: Double?, playing: Double) -> DecoderInputFormat? {
        SourceInference.streamLineOverMusicRate(lines, musicRate: 44100, previousRate: previousRate, previousTrackAt: at(prev),
                                                announcedAt: announced.map(at), playingAt: at(playing))?.format
    }
    check("#135 One Slip: its line after Music announced it decides",
          pick([line(636.407, 48000), line(636.408, 48000, 24)], previousRate: 32000, prev: 633.757, announced: 636.090, playing: 636.628) == L(rate: 48000, bits: 24, lossless: true), true)
    check("#135 Age of Anxiety I: its line just before the Playing that announced it decides",
          pick([line(897.808, 96000), line(897.808, 96000, 24)], prev: 897.114, announced: 898.026, playing: 898.026) == L(rate: 96000, bits: 24, lossless: true), true)
    // same bench: the other track's line (the next one's, logged ~1 s after the skip before) was 1.1 s old or more
    check("#135 not a line 1.128 s old (760 What God ordains, 44.1k)",
          pick([line(303.224, 96000, 24)], prev: 301.942, announced: 303.553, playing: 304.352) == nil, true)
    check("#135 not a line 24.9 s old (Trade Winds, 44.1k)",
          pick([line(1404.043, 96000, 24)], prev: 1403.697, announced: 1428.969, playing: 1428.969) == nil, true)
    check("#135 not a line from before the previous track began",
          pick([line(9.9, 96000, 24)], prev: 10, announced: 9.8, playing: 10.1) == nil, true)
    check("#135 not a line after the deciding Playing", pick([line(10.6, 96000, 24)], prev: 9, announced: 10, playing: 10.5) == nil, true)
    check("#135 not a lossy line", pick([line(10.3, 48000, lossless: false)], prev: 9, announced: 10, playing: 10.5) == nil, true)
    check("#135 not a line at the previous track's rate (its seek or handover on the way out)",
          pick([line(10.3, 96000, 24)], previousRate: 96000, prev: 9, announced: 10, playing: 10.5) == nil, true)
    check("#135 after the announcement the first line is its own, a later one the next track's",
          pick([line(10.3, 48000, 24), line(11.3, 96000, 24)], prev: 9, announced: 10, playing: 11.4)?.rate == 48000, true)
    check("#135 a first line at Music's rate after the announcement keeps it",
          pick([line(10.3, 44100, 16), line(11.3, 96000, 24)], prev: 9, announced: 10, playing: 11.4) == nil, true)
    check("#135 an older line at Music's rate does not hide the one just before the Playing",
          pick([line(9.2, 44100, 16), line(10.3, 96000, 24)], prev: 9, announced: 10.5, playing: 10.5)?.rate == 96000, true)
    check("#135 no lines: Music's rate", pick([], prev: 9, announced: 10, playing: 10.5) == nil, true)
}

do {
    // #143: the depth line right after the depthless 'qlac' line of an upgrade completes it
    check("#143 depth line 20 ms after the depthless line, same rate", SourceInference.depthCompletesUpgrade(pendingRate: 44100, pendingBits: nil, rate: 44100, bits: 24, sincePending: 0.02), true)
    check("#143 not a depthless line", SourceInference.depthCompletesUpgrade(pendingRate: 44100, pendingBits: nil, rate: 44100, bits: nil, sincePending: 0.02), false)
    check("#143 not when the upgrade has a depth", SourceInference.depthCompletesUpgrade(pendingRate: 44100, pendingBits: 16, rate: 44100, bits: 24, sincePending: 0.02), false)
    check("#143 not another rate", SourceInference.depthCompletesUpgrade(pendingRate: 44100, pendingBits: nil, rate: 96000, bits: 24, sincePending: 0.02), false)
    check("#143 not seconds later (the next track's pre-roll)", SourceInference.depthCompletesUpgrade(pendingRate: 44100, pendingBits: nil, rate: 44100, bits: 24, sincePending: 2), false)
    // #143: a track relabeled lossless late is lossless: off the grids under Sound Check or volume is not lossy
    check("#143 late relabel without the upgraded flag reads off-grid as lossy (the defect)",
          SourceInference.offGridIsLossy(trackStartedLossy: true, upgradedToLossless: false, sourceKnown: true, newestDecoderLossy: false, musicLeavesSamplesAlone: { false }), true)
    check("#143 late relabel with the upgraded flag defers to Music's samples-alone check",
          SourceInference.offGridIsLossy(trackStartedLossy: true, upgradedToLossless: true, sourceKnown: true, newestDecoderLossy: false, musicLeavesSamplesAlone: { false }), false)
}

do {
    // #143: a loud 24-bit master near its grid with too few low-level samples in the first windows to tell
    // must not lock "neither": the verdict from too little evidence gives way once enough low samples are in.
    func at(_ s: TimeInterval) -> MonotonicInstant { MonotonicInstant.now.addingTimeInterval(s - 1000) }
    let loud = GridCounts(nz: 96000, off16: 96000, off24: 500, far16: 95000, low: 500, far24: 0)
    var m = GridDepthMeter()
    m.reset(at: at(0))
    var t = 0.5
    while t <= 2.0 { _ = m.add(loud, clean: true, at: at(t), minNonzero: 96000); t += 0.5 }
    check("#143 too few low-level samples: a provisional verdict", m.verdict == 0, true)
    while t <= 6 { _ = m.add(loud, clean: true, at: at(t), minNonzero: 96000); t += 0.5 }
    check("#143 24 bit near its grid once 2000 low-level samples are in", m.verdict == 24 && m.near, true)
    // enough low-level samples and far from the grid: neither, and it stays
    let aacLow = GridCounts(nz: 96000, off16: 96000, off24: 95900, far16: 95000, low: 3000, far24: 700)
    var n = GridDepthMeter()
    n.reset(at: at(0))
    t = 0.5
    while t <= 4 { _ = n.add(aacLow, clean: true, at: at(t), minNonzero: 96000); t += 0.5 }
    check("#143 enough evidence off every grid: neither", n.verdict == 0, true)
}

do {
    // #143: a lossy 48k line of a 96k stream past the own-line window, mid-track
    check("#143 cross-rate lossy line past the window, 200 s left: the playing track's", SourceInference.isPlayingTracksLine(preRoll: false, lossless: false, atTrackRate: false, inOwnWindow: false, left: 200), true)
    check("#143 cross-rate lossy line in the last 13 s: the next track's", SourceInference.isPlayingTracksLine(preRoll: false, lossless: false, atTrackRate: false, inOwnWindow: false, left: 11), false)
    check("#143 cross-rate lossless line past the window: not counted", SourceInference.isPlayingTracksLine(preRoll: false, lossless: true, atTrackRate: false, inOwnWindow: false, left: 200), false)
    check("#143 a pre-roll line is never the playing track's", SourceInference.isPlayingTracksLine(preRoll: true, lossless: false, atTrackRate: false, inOwnWindow: false, left: 200), false)
    var asked = false
    _ = SourceInference.isPlayingTracksLine(preRoll: false, lossless: true, atTrackRate: false, inOwnWindow: false, left: { asked = true; return 0 }())
    _ = SourceInference.isPlayingTracksLine(preRoll: false, lossless: false, atTrackRate: true, inOwnWindow: false, left: { asked = true; return 0 }())
    check("#143 Music is not asked for the position unless a cross-rate lossy line needs it", asked, false)
    check("#143 a line at the track's rate counts", SourceInference.isPlayingTracksLine(preRoll: false, lossless: true, atTrackRate: true, inOwnWindow: false, left: 5), true)
}

do {
    func at(_ s: TimeInterval) -> MonotonicInstant { MonotonicInstant.now.addingTimeInterval(s - 1000) }
    func clean(holding: Bool) -> Bool {
        SourceInference.gridWindowIsClean(playing: true, inRoutine: false, start: at(10), end: at(10.5), measuringSince: at(0), lastNoticeAt: .distantPast, lastDecoderLineAt: .distantPast, holdingForLine: holding)
    }
    check("#143 a window while the track is held for its decoder line is not clean", clean(holding: true), false)
    check("#143 the same window with no hold is clean", clean(holding: false), true)
}

if failed > 0 { print("\(failed) failed"); exit(1) }
print("all passed")
