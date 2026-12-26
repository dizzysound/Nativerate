import Combine
import CoreAudio
import Foundation
import Synchronization

/// Settings > Exclusive Mode > Inter-sample overshoot protection: a fixed -3.0 dB (x0.7079) on Exclusive Mode's output
/// to the DAC, for loud masters whose reconstructed waveform peaks above full scale between samples
/// (clipping in the DAC's filter). Off by default; when on, the output is no longer bit-perfect.
/// Off, nothing is multiplied. Read by both engines' IO threads.
final class OvershootProtection: @unchecked Sendable {
    static let shared = OvershootProtection()
    static let gain: Float = 0.70794578 // 10^(-3/20)
    private let on = Atomic<Int>(0)
    var isOn: Bool { on.load(ordering: .relaxed) != 0 }
    func set(_ value: Bool) { on.store(value ? 1 : 0, ordering: .relaxed) }
}

/// Settings > Exclusive Mode > TPDF dither: triangular (±1 LSB) dither when B requantizes to an integer DAC under 32
/// bits. Only a buffer that can't be written exactly gets it (the overshoot gain is on, or the source
/// has more bits than the DAC), so bit-perfect output and digital silence stay untouched. Off by
/// default. Exclusive Mode only: the process-tap engine writes float and the HAL converts.
/// `dacBits` (main thread) is the integer depth B writes, 32 for float, nil while no DAC is confirmed.
final class TPDFDither: ObservableObject, @unchecked Sendable {
    static let shared = TPDFDither()
    private let on = Atomic<Int>(0)
    var isOn: Bool { on.load(ordering: .relaxed) != 0 }
    func set(_ value: Bool) { on.store(value ? 1 : 0, ordering: .relaxed) }
    @Published var dacBits: Int?
    /// The last confirmed DAC offers at least one integer non-mixable format (Integer Mode is shown);
    /// nil until a DAC is confirmed. Kept while the DAC is released.
    @Published var dacHasInt: Bool?

    /// One TPDF sample in LSBs: the difference of two uniforms in [0, 1), range (-1, 1).
    @inline(__always)
    static func noise(_ state: inout UInt32) -> Double {
        (Double(next(&state)) - Double(next(&state))) / 4294967296.0
    }

    @inline(__always)
    private static func next(_ x: inout UInt32) -> UInt32 { // xorshift32
        x ^= x << 13; x ^= x >> 17; x ^= x << 5
        return x
    }
}

/// Pure validation and selection policy for DAC linear PCM formats.
enum DACFormatPolicy {
    /// Polls `reached` for about `timeout` seconds. CoreAudio applies a rate or format change after
    /// the setter returns (MT 48: still the old rate at once, the new one 0.13 s later).
    static func waitUntil(timeout: Double = 3, step: Double = 0.01,
                          sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) },
                          _ reached: () -> Bool) -> Bool {
        for _ in 0..<Int((timeout / step).rounded()) {
            if reached() { return true }
            sleep(step)
        }
        return reached()
    }

    /// Brings the device's nominal rate to `target`. The device's own rate decides: a rate already there is reached
    /// without a set (the caller still syncs its state), and one changed from outside is set again even when the
    /// app's last stored rate equals `target`. `force` sets even at the target.
    static func ensureNominalRate(_ target: Float64, force: Bool,
                                  current: () -> Float64?, set: (Float64) -> Bool,
                                  sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Bool {
        if !force, current() == target { return true }
        return set(target) && waitUntil(sleep: sleep) { current() == target }
    }

    /// The bit depth to publish after a switch. Only a physical-format switch reads the depth back; a nominal-rate-only
    /// switch confirms the rate alone, so its target depth was never adopted by the DAC and is not published.
    static func confirmedDepth(physicalFormatSet: Bool, target: AudioStreamBasicDescription) -> Int? {
        physicalFormatSet ? Int(target.mBitsPerChannel) : nil
    }

    /// A physical format change has landed: the rate and the bit depth match. `current` nil (unreadable) falls
    /// back to the nominal rate. Rate alone returned at once for a same-rate bit-depth change (44.1/16 to 44.1/24).
    static func settled(current: AudioStreamBasicDescription?, fallbackRate: Float64, target: AudioStreamBasicDescription) -> Bool {
        guard let current else { return fallbackRate == target.mSampleRate }
        return current.mSampleRate == target.mSampleRate && current.mBitsPerChannel == target.mBitsPerChannel
    }

    /// Full structural comparison of two linear-PCM format descriptions (replaces the broken
    /// retroactive `AudioStreamBasicDescription: Equatable` that compared only rate and bit depth).
    static func same(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate
            && a.mFormatID == b.mFormatID
            && a.mFormatFlags == b.mFormatFlags
            && a.mBitsPerChannel == b.mBitsPerChannel
            && a.mBytesPerFrame == b.mBytesPerFrame
            && a.mChannelsPerFrame == b.mChannelsPerFrame
    }

    static func bytesPerSample(_ f: AudioStreamBasicDescription) -> Int {
        let nonInterleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let ch = max(Int(f.mChannelsPerFrame), 1)
        let raw = nonInterleaved ? Int(f.mBytesPerFrame) : Int(f.mBytesPerFrame) / ch
        if raw > 0 { return raw }
        if f.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
            return f.mBitsPerChannel > 0 ? Int(f.mBitsPerChannel) / 8 : 4
        }
        return Int(f.mBitsPerChannel) / 8
    }

    /// True only for linear PCM layouts that `OutFormat.write` can safely render:
    /// - 32-bit little-endian float (`bytes == 4`, `bits == 32` or 0), or
    /// - signed little-endian integer in 2, 3, or 4 bytes per sample (`bits` in `2...(bytes * 8)` or 0),
    /// with at least 2 channels. Rejects 8-bit PCM, big-endian, unsigned integer, Float64, and mono.
    static func isSupportedFormat(_ f: AudioStreamBasicDescription) -> Bool {
        guard f.mFormatID == kAudioFormatLinearPCM, f.mChannelsPerFrame >= 2 else { return false }
        let isBigEndian = f.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        guard !isBigEndian else { return false }
        let isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isSigned = f.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let bytes = bytesPerSample(f)
        let bits = Int(f.mBitsPerChannel)
        if isFloat {
            return bytes == 4 && (bits == 0 || bits == 32)
        } else {
            guard isSigned, bytes == 2 || bytes == 3 || bytes == 4 else { return false }
            return bits == 0 || (bits >= 2 && bits <= bytes * 8)
        }
    }

    /// Selects the best supported physical format at `rate`.
    /// When `hogged` and `wantBits` is set, prefers a non-mixable integer format matching `wantBits`.
    /// Otherwise ranks deterministically: non-mixable > integer > higher `mBitsPerChannel` > higher bytes/sample.
    static func selectFormat(
        from available: [AudioStreamRangedDescription],
        rate: Float64,
        hogged: Bool,
        wantBits: Int?
    ) -> AudioStreamBasicDescription? {
        let all = available.filter {
            isSupportedFormat($0.mFormat)
                && ($0.mFormat.mSampleRate == rate || ($0.mSampleRateRange.mMinimum <= rate && rate <= $0.mSampleRateRange.mMaximum))
        }.map { r -> AudioStreamBasicDescription in
            var f = r.mFormat
            f.mSampleRate = rate
            return f
        }
        let usable = hogged ? all : all.filter { $0.mFormatFlags & kAudioFormatFlagIsNonMixable == 0 }
        if hogged, let w = wantBits, let f = usable.first(where: {
            $0.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
                && $0.mFormatFlags & kAudioFormatFlagIsFloat == 0
                && Int($0.mBitsPerChannel) == w
        }) {
            return f
        }
        return usable.max { a, b in
            let na = a.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
            let nb = b.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
            if na != nb { return !na }
            let ia = a.mFormatFlags & kAudioFormatFlagIsFloat == 0
            let ib = b.mFormatFlags & kAudioFormatFlagIsFloat == 0
            if ia != ib { return !ia }
            if a.mBitsPerChannel != b.mBitsPerChannel { return a.mBitsPerChannel < b.mBitsPerChannel }
            return bytesPerSample(a) < bytesPerSample(b)
        }
    }

    /// True if `r` matches `rate` either directly (`mFormat.mSampleRate == rate`) or via its sample-rate range.
    static func matchesRate(_ r: AudioStreamRangedDescription, rate: Float64) -> Bool {
        guard rate > 0 else { return false }
        if r.mFormat.mSampleRate == rate { return true }
        let lo = r.mSampleRateRange.mMinimum
        let hi = r.mSampleRateRange.mMaximum
        return lo > 0 && hi >= lo && lo <= rate && rate <= hi
    }

    /// True if `higher` is an exact positive integer multiple of `lower` (within floating-point epsilon).
    static func isExactIntegerMultiple(_ higher: Float64, of lower: Float64) -> Bool {
        guard higher > lower, lower > 0 else { return false }
        let ratio = higher / lower
        let rounded = ratio.rounded()
        return rounded >= 2 && abs(ratio - rounded) < 1e-6
    }

    /// Classifies a sample rate into the 44.1 kHz family (11.025, 22.05, 44.1, 88.2, 176.4, 352.8, ...)
    /// vs the 48 kHz family (8, 16, 24, 32, 48, 96, 192, 384, ...).
    static func is44kFamily(_ rate: Float64) -> Bool {
        let hz = Int(rate.rounded())
        guard hz > 0 else { return false }
        return hz % 11025 == 0
    }

    static func isSameRateFamily(_ a: Float64, _ b: Float64) -> Bool {
        if is44kFamily(a) && is44kFamily(b) { return true }
        let ia = Int(a.rounded()), ib = Int(b.rounded())
        guard ia > 0, ib > 0, !is44kFamily(a), !is44kFamily(b) else { return false }
        return ia % 8000 == 0 && ib % 8000 == 0
    }

    /// Collects all candidate discrete sample rates supported by `available` (optionally intersected
    /// with `allowedRates`), honoring `mSampleRateRange` (including `kAudioStreamAnyRate` / `mSampleRate == 0`).
    static func candidateRates(
        target: Float64,
        available: [AudioStreamRangedDescription],
        nominalRates: [Float64],
        allowedRates: Set<Float64>? = nil,
        allowNonMixable: Bool,
        requireSupportedOutput: Bool = false
    ) -> [Float64] {
        let lpcm = available.filter { r in
            guard r.mFormat.mFormatID == kAudioFormatLinearPCM else { return false }
            if !allowNonMixable, r.mFormat.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 { return false }
            if requireSupportedOutput, !isSupportedFormat(r.mFormat) { return false }
            return true
        }
        guard !lpcm.isEmpty else { return [] }

        var pool = Set<Float64>()
        for sr in nominalRates where sr > 0 { pool.insert(sr) }
        for r in lpcm {
            if r.mFormat.mSampleRate > 0 { pool.insert(r.mFormat.mSampleRate) }
            if r.mSampleRateRange.mMinimum > 0 { pool.insert(r.mSampleRateRange.mMinimum) }
            if r.mSampleRateRange.mMaximum > 0 { pool.insert(r.mSampleRateRange.mMaximum) }
        }
        if let allowed = allowedRates {
            for sr in allowed where sr > 0 { pool.insert(sr) }
        }
        if target > 0 { pool.insert(target) }

        var supported: [Float64] = []
        for sr in pool {
            if let allowed = allowedRates, !allowed.contains(sr) { continue }
            if lpcm.contains(where: { matchesRate($0, rate: sr) }) {
                supported.append(sr)
            }
        }
        return supported.sorted()
    }

    /// Selects the target sample rate from `available` (intersected with `allowedRates` when given).
    /// Priority:
    ///   1. Exact match (`target`)
    ///   2. If `preferMultiples`:
    ///      a. Smallest exact integer upsample multiple (`r > target`, e.g. 44.1 -> 88.2, 22.05 -> 44.1)
    ///      b. Highest same-family rate `< target` (e.g. 192 -> 96, 176.4 -> 88.2)
    ///      c. Nearest supported rate (preferring higher on exact tie)
    ///   3. Otherwise nearest supported rate (preferring higher on exact tie).
    /// `maxRate` (nil or <= 0: off) caps the result: a target above it gets the highest supported rate
    /// at or below the cap, from the target's own family (44.1 / 48) when the device has one.
    /// If the device has nothing at or below the cap, the cap is ignored.
    static func selectRate(
        target: Float64,
        available: [AudioStreamRangedDescription],
        nominalRates: [Float64],
        allowedRates: Set<Float64>? = nil,
        allowNonMixable: Bool,
        requireSupportedOutput: Bool = false,
        preferMultiples: Bool,
        maxRate: Float64? = nil
    ) -> Float64? {
        let allSupported = candidateRates(
            target: target,
            available: available,
            nominalRates: nominalRates,
            allowedRates: allowedRates,
            allowNonMixable: allowNonMixable,
            requireSupportedOutput: requireSupportedOutput
        )
        guard !allSupported.isEmpty else { return nil }
        // With a cap, every later step (exact match, multiples, nearest) only sees rates at or below it;
        // if the device has none, the cap is ignored.
        var supported = allSupported
        if let cap = maxRate, cap > 0 {
            let capped = allSupported.filter { $0 <= cap }
            if !capped.isEmpty { supported = capped }
        }
        if let cap = maxRate, cap > 0, target > cap {
            let capped = supported.filter { $0 <= cap }
            if let sameFamily = capped.filter({ isSameRateFamily($0, target) }).max() { return sameFamily }
            if let highest = capped.max() { return highest }
        }
        if supported.contains(target) { return target }
        if preferMultiples {
            if let upsample = supported.first(where: { isExactIntegerMultiple($0, of: target) }) {
                return upsample
            }
            if let downsample = supported.filter({ $0 < target && isSameRateFamily($0, target) }).max() {
                return downsample
            }
        }
        return supported.min { a, b in
            let da = abs(a - target), db = abs(b - target)
            if da != db { return da < db }
            return a > b
        }
    }

    /// Selects the best linear-PCM physical format for a track: picks the sample rate first, then
    /// filters formats strictly at that chosen rate and chooses the smallest `mBitsPerChannel >= sourceBitDepth`
    /// (falling back to the highest available `< sourceBitDepth`), never returning `nil` on asymmetric DACs
    /// and never truncating 20-bit sources to 16-bit when 24-bit is available.
    static func suitableFormat(
        targetRate: Float64,
        sourceBitDepth: Int,
        available: [AudioStreamRangedDescription],
        nominalRates: [Float64],
        allowedRates: Set<Float64>? = nil,
        allowNonMixable: Bool,
        preferMultiples: Bool,
        maxRate: Float64? = nil
    ) -> AudioStreamBasicDescription? {
        guard let chosenRate = selectRate(
            target: targetRate,
            available: available,
            nominalRates: nominalRates,
            allowedRates: allowedRates,
            allowNonMixable: allowNonMixable,
            requireSupportedOutput: false,
            preferMultiples: preferMultiples,
            maxRate: maxRate
        ) else { return nil }

        let atRate: [AudioStreamBasicDescription] = available.compactMap { r in
            guard r.mFormat.mFormatID == kAudioFormatLinearPCM else { return nil }
            if !allowNonMixable, r.mFormat.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 { return nil }
            guard matchesRate(r, rate: chosenRate) else { return nil }
            var f = r.mFormat
            f.mSampleRate = chosenRate
            return f
        }
        guard !atRate.isEmpty else { return nil }

        let targetBits = UInt32(max(sourceBitDepth, 0))
        let atOrAbove = atRate.filter { $0.mBitsPerChannel >= targetBits }
        let pool: [AudioStreamBasicDescription]
        if let minBits = atOrAbove.map(\.mBitsPerChannel).min() {
            pool = atOrAbove.filter { $0.mBitsPerChannel == minBits }
        } else if let maxBits = atRate.map(\.mBitsPerChannel).max() {
            pool = atRate.filter { $0.mBitsPerChannel == maxBits }
        } else {
            pool = atRate
        }
        return pool.max { a, b in
            let ia = a.mFormatFlags & kAudioFormatFlagIsFloat == 0
            let ib = b.mFormatFlags & kAudioFormatFlagIsFloat == 0
            if ia != ib { return !ia }
            if a.mChannelsPerFrame != b.mChannelsPerFrame { return a.mChannelsPerFrame < b.mChannelsPerFrame }
            return bytesPerSample(a) < bytesPerSample(b)
        }
    }

    /// What to write, in order, to make a non-mixable stream mixable: the same format without the
    /// flag; then `preferred` (the stream's earlier format, if it was mixable), at the current rate
    /// when the stream offers it there; then `mixableFormat`.
    static func mixableCandidates(
        for current: AudioStreamBasicDescription,
        preferred: AudioStreamBasicDescription?,
        available: [AudioStreamRangedDescription]
    ) -> [AudioStreamBasicDescription] {
        var cleared = current
        cleared.mFormatFlags &= ~kAudioFormatFlagIsNonMixable
        var candidates = [cleared]
        if var p = preferred, p.mFormatFlags & kAudioFormatFlagIsNonMixable == 0 {
            var atCurrent = p
            atCurrent.mSampleRate = current.mSampleRate
            if available.contains(where: { r in
                var offered = r.mFormat
                offered.mSampleRate = current.mSampleRate
                return current.mSampleRate > 0 && matchesRate(r, rate: current.mSampleRate) && same(offered, atCurrent)
            }) { p = atCurrent }
            candidates.append(p)
        }
        if let fallback = mixableFormat(for: current, available: available) { candidates.append(fallback) }
        return candidates
    }

    /// Picks a valid mixable linear PCM physical format from `available` to restore a stream that was
    /// left non-mixable (e.g. DACs whose mixable formats differ in bit depth or float/int from their
    /// non-mixable formats and reject simply clearing `kAudioFormatFlagIsNonMixable`).
    static func mixableFormat(
        for current: AudioStreamBasicDescription,
        available: [AudioStreamRangedDescription]
    ) -> AudioStreamBasicDescription? {
        let mixable = available.filter {
            $0.mFormat.mFormatID == kAudioFormatLinearPCM
                && ($0.mFormat.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
        }
        guard !mixable.isEmpty else { return nil }
        let atCurrentRate: [AudioStreamBasicDescription] = mixable.compactMap { r in
            guard current.mSampleRate > 0, matchesRate(r, rate: current.mSampleRate) else { return nil }
            var f = r.mFormat
            f.mSampleRate = current.mSampleRate
            return f
        }
        let candidates: [AudioStreamBasicDescription] = !atCurrentRate.isEmpty ? atCurrentRate : mixable.map { r in
            var f = r.mFormat
            if f.mSampleRate <= 0 { f.mSampleRate = r.mSampleRateRange.mMinimum > 0 ? r.mSampleRateRange.mMinimum : 44100 }
            return f
        }
        return candidates.max { a, b in
            let cha = a.mChannelsPerFrame == current.mChannelsPerFrame
            let chb = b.mChannelsPerFrame == current.mChannelsPerFrame
            if cha != chb { return !cha }
            let fa = a.mFormatFlags & kAudioFormatFlagIsFloat != 0
            let fb = b.mFormatFlags & kAudioFormatFlagIsFloat != 0
            if fa != fb { return !fa }
            if a.mBitsPerChannel != b.mBitsPerChannel { return a.mBitsPerChannel < b.mBitsPerChannel }
            return bytesPerSample(a) < bytesPerSample(b)
        }
    }
}

/// Pure selection logic mapping a multi-stream DAC's preferred stereo pair to its owning output stream.
enum DACStreamSelection {
    struct StreamInfo: Equatable {
        let id: AudioStreamID
        let startingChannel: UInt32 // 1-based; 0 means unknown (use cumulative offset)
        let channelCount: UInt32
    }

    struct SelectedStream: Equatable {
        let stream: AudioStreamID
        let startChannel: Int // 0-based device channel index
        let channelCount: Int
        let left: Int         // 0-based device channel index, guaranteed within [startChannel, startChannel + channelCount)
        let right: Int        // 0-based device channel index, guaranteed within [startChannel, startChannel + channelCount)
    }

    /// Locates the output stream owning `preferredStereo` (1-based channels).
    /// Falls back to the first stream with >= 2 channels (or the first stream) and clamps left/right
    /// inside that stream so the renderer never writes into an unconfirmed stream's buffers.
    static func select(streams: [StreamInfo], preferredStereo: (UInt32, UInt32)?) -> SelectedStream? {
        guard !streams.isEmpty else { return nil }
        var normalized: [(id: AudioStreamID, start1: UInt32, count: UInt32)] = []
        var cursor: UInt32 = 1
        for s in streams {
            let start1 = s.startingChannel >= 1 ? s.startingChannel : cursor
            let count = max(s.channelCount, 1)
            normalized.append((s.id, start1, count))
            cursor = start1 + count
        }
        let pref: (UInt32, UInt32) = {
            if let p = preferredStereo, p.0 >= 1, p.1 >= 1 { return p }
            return (1, 2)
        }()
        if let owner = normalized.first(where: { s in
            s.count >= 2
                && pref.0 >= s.start1 && pref.0 < s.start1 + s.count
                && pref.1 >= s.start1 && pref.1 < s.start1 + s.count
        }) {
            return SelectedStream(
                stream: owner.id,
                startChannel: Int(owner.start1 - 1),
                channelCount: Int(owner.count),
                left: Int(pref.0 - 1),
                right: Int(pref.1 - 1)
            )
        }
        let fallback = normalized.first(where: { $0.count >= 2 }) ?? normalized[0]
        let start0 = Int(fallback.start1 - 1)
        let ch = Int(fallback.count)
        return SelectedStream(
            stream: fallback.id,
            startChannel: start0,
            channelCount: ch,
            left: start0,
            right: start0 + (ch >= 2 ? 1 : 0)
        )
    }
}

/// How B writes a stereo float frame into the DAC's buffers, packed into one 64-bit Int for the IO thread.
/// Bit layout:
///   bit 0:      isFloat
///   bit 1:      nonInterleaved
///   bit 2:      alignedHigh
///   bit 3:      muted (preserves `bytes` & stream bounds so `renderB` keeps exact frame counts while muted)
///   bits 4..7:  bytes per sample (0..15)
///   bits 8..15: bits per channel (0..255; full 8 bits so 64 never wraps to 0)
///   bits 16..23: left 0-based channel (0..255)
///   bits 24..31: right 0-based channel (0..255)
///   bits 32..39: streamStart 0-based channel of confirmed output stream (0..255)
///   bits 40..47: streamChCount channel count of confirmed output stream (0..255; 0 = legacy/unbounded)
struct OutFormat: CustomStringConvertible, Equatable {
    var isFloat = true
    var bytes = 4          // per sample
    var bits = 32
    var alignedHigh = false
    var nonInterleaved = false
    var muted = false
    var left = 0, right = 1
    var streamStart = 0
    var streamChCount = 0

    var isMuted: Bool { muted || bytes == 0 }

    /// Replaces `expected` in `slot` by `fresh` muted, only while the slot still holds `expected`: a
    /// concurrent unmute or mute is never overwritten. False when the slot changed.
    static func republishMuted(_ slot: borrowing Atomic<Int>, expected: Int, fresh: OutFormat) -> Bool {
        slot.compareExchange(expected: expected, desired: fresh.asMuted.packed, ordering: .acquiringAndReleasing).exchanged
    }

    var asMuted: OutFormat {
        var copy = self
        copy.muted = true
        return copy
    }

    static func muted(bytes: Int, streamStart: Int = 0, streamChCount: Int = 0) -> OutFormat {
        OutFormat(isFloat: true, bytes: max(0, min(bytes, 15)), bits: 32, alignedHigh: false, nonInterleaved: false, muted: true, left: streamStart, right: streamStart + 1, streamStart: streamStart, streamChCount: streamChCount)
    }

    init(isFloat: Bool = true, bytes: Int = 4, bits: Int = 32, alignedHigh: Bool = false, nonInterleaved: Bool = false, muted: Bool = false, left: Int = 0, right: Int = 1, streamStart: Int = 0, streamChCount: Int = 0) {
        self.isFloat = isFloat
        self.bytes = bytes
        self.bits = bits
        self.alignedHigh = alignedHigh
        self.nonInterleaved = nonInterleaved
        self.muted = muted
        self.left = left
        self.right = right
        self.streamStart = streamStart
        self.streamChCount = streamChCount
    }

    init(asbd f: AudioStreamBasicDescription, left: Int, right: Int, streamStart: Int = 0, streamChCount: Int = 0) {
        isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0
        nonInterleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        bytes = DACFormatPolicy.bytesPerSample(f)
        bits = f.mBitsPerChannel > 0 ? Int(f.mBitsPerChannel) : bytes * 8
        alignedHigh = f.mFormatFlags & kAudioFormatFlagIsAlignedHigh != 0
        self.left = left
        self.right = right
        self.streamStart = streamStart
        self.streamChCount = streamChCount > 0 ? streamChCount : Int(f.mChannelsPerFrame)
        self.muted = !DACFormatPolicy.isSupportedFormat(f)
    }

    init(packed p: Int) {
        isFloat = p & 1 != 0
        nonInterleaved = p & 2 != 0
        alignedHigh = p & 4 != 0
        muted = p & 8 != 0
        bytes = (p >> 4) & 0xF
        bits = (p >> 8) & 0xFF
        left = (p >> 16) & 0xFF
        right = (p >> 24) & 0xFF
        streamStart = (p >> 32) & 0xFF
        streamChCount = (p >> 40) & 0xFF
    }

    var packed: Int {
        (isFloat ? 1 : 0)
            | (nonInterleaved ? 2 : 0)
            | (alignedHigh ? 4 : 0)
            | (muted ? 8 : 0)
            | ((bytes & 0xF) << 4)
            | ((bits & 0xFF) << 8)
            | ((left & 0xFF) << 16)
            | ((right & 0xFF) << 24)
            | ((streamStart & 0xFF) << 32)
            | ((streamChCount & 0xFF) << 40)
    }

    var description: String {
        "\(isFloat ? "float" : "int")\(bits) in \(bytes) bytes\(nonInterleaved ? " non-interleaved" : ""), channels \(left + 1)/\(right + 1)\(streamChCount > 0 ? " (stream ch \(streamStart + 1)-\(streamStart + streamChCount))" : "")\(isMuted ? " [muted]" : "")"
    }

    /// Computes the buffer's frame count using the confirmed output stream's buffer and preserved `bytes`
    /// even while `isMuted == true`, so the ring buffer drains at exact DAC pace during mute windows.
    @inline(__always)
    func frameCount(in outs: UnsafeMutableAudioBufferListPointer, maxFrames: Int) -> Int {
        var refBuf: AudioBuffer?
        if streamChCount > 0 {
            var base = 0
            for buf in outs {
                let ch = Int(buf.mNumberChannels)
                if ch > 0, streamStart >= base, streamStart < base + ch {
                    refBuf = buf
                    break
                }
                base += ch
            }
        }
        guard let b0 = refBuf ?? outs.first, b0.mNumberChannels > 0 else { return 0 }
        let bps = bytes > 0 ? bytes : 4
        return min(Int(b0.mDataByteSize) / bps / Int(b0.mNumberChannels), maxFrames)
    }

    @inline(__always)
    func write(_ outs: UnsafeMutableAudioBufferListPointer, _ src: UnsafePointer<Float>, _ n: Int, _ rng: inout UInt32, scaled: Bool = false) {
        // Zero every output buffer first so unconfirmed streams and unused channels stay silent.
        for buf in outs {
            if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) }
        }
        guard !isMuted, n > 0 else { return }
        if isFloat {
            guard bytes == 4, bits == 0 || bits == 32 else { return }
        } else {
            guard bytes == 2 || bytes == 3 || bytes == 4, bits >= 2, bits <= bytes * 8 else { return }
        }
        // Digital silence stays the exact zeros written above: no gain, no dither.
        var audible = false
        for i in 0..<(n * 2) where src[i] != 0 && src[i].isFinite { audible = true; break }
        guard audible else { return }
        let scale = isFloat ? 1.0 : Double(Int64(1) << (bits - 1))
        let lo = -scale, hi = scale - 1
        let reduce = OvershootProtection.shared.isOn, gain = OvershootProtection.gain
        let shift = alignedHigh ? bytes * 8 - bits : 0
        // dither the whole buffer if any finite sample lands between the DAC's steps
        var dither = false
        if !isFloat, bits < 32, TPDFDither.shared.isOn || scaled {
            dither = reduce
            if !dither {
                for i in 0..<(n * 2) {
                    let s = src[i]
                    if !s.isFinite { continue }
                    let y = Double(s) * scale
                    if y != y.rounded() { dither = true; break }
                }
            }
        }
        let streamEnd = streamStart + streamChCount
        var base = 0
        for buf in outs {
            let ch = Int(buf.mNumberChannels)
            defer { base += ch }
            guard let d = buf.mData, ch > 0 else { continue }
            let frames = min(n, Int(buf.mDataByteSize) / bytes / ch)
            guard frames > 0 else { continue }
            for c in 0..<ch {
                let g = base + c
                if streamChCount > 0, (g < streamStart || g >= streamEnd) { continue }
                guard g == left || g == right else { continue }
                let s = g == left ? 0 : 1
                if isFloat {
                    let o = d.assumingMemoryBound(to: Float.self)
                    if reduce {
                        for k in 0..<frames {
                            let raw = src[k * 2 + s]
                            o[k * ch + c] = raw.isFinite ? raw * gain : 0
                        }
                    } else {
                        for k in 0..<frames {
                            let raw = src[k * 2 + s]
                            o[k * ch + c] = raw.isFinite ? raw : 0
                        }
                    }
                } else {
                    let dGain = Double(gain)
                    for k in 0..<frames {
                        let raw = src[k * 2 + s]
                        let finite = raw.isFinite ? Double(raw) : 0.0
                        let x = reduce ? finite * dGain : finite
                        let y = dither ? x * scale + TPDFDither.noise(&rng) : x * scale
                        let clamped = y.isFinite ? min(hi, max(lo, y.rounded())) : 0
                        let v = Int64(clamped) << shift
                        let at = d + (k * ch + c) * bytes
                        switch bytes {
                        case 2:
                            at.storeBytes(of: Int16(truncatingIfNeeded: v), as: Int16.self)
                        case 3:
                            at.storeBytes(of: UInt8(truncatingIfNeeded: v), as: UInt8.self)
                            (at + 1).storeBytes(of: UInt8(truncatingIfNeeded: v >> 8), as: UInt8.self)
                            (at + 2).storeBytes(of: UInt8(truncatingIfNeeded: v >> 16), as: UInt8.self)
                        case 4:
                            at.storeBytes(of: Int32(truncatingIfNeeded: v), as: Int32.self)
                        default:
                            return
                        }
                    }
                }
            }
        }
    }
}

/// What a failed take-back does with Music. It is told to play again only if it would come out of the
/// DAC the engine was taking: the default output is that DAC and no other process holds it. Otherwise it
/// would play into the virtual device, which nothing reads by then, or on an output nobody chose for it.
/// An unreadable hog owner is not safe either.
enum FailedTakeBack: Equatable {
    case resume, heldByOther, otherOutput

    static func decide(myPID: pid_t, currentDefault: AudioObjectID, dac: AudioObjectID, hogOwner: pid_t) -> FailedTakeBack {
        if hogOwner > 0 && hogOwner != myPID { return .heldByOther }
        guard hogOwner != HogMode.unknown, dac != 0, currentDefault == dac else { return .otherOutput }
        return .resume
    }

    /// The same question after a teardown, about whatever is the default output now (`hogOwner` is that
    /// device's). Music is not played into the virtual device (nothing reads it now), into a device another process holds, or into our DAC when it was left
    /// non-mixable or hogged, nor moved to another output to keep off that DAC. Any other output is fine:
    /// a normal stop or quit resumes there.
    static func afterTeardown(myPID: pid_t, currentDefault: AudioObjectID, ls: AudioObjectID, dac: AudioObjectID,
                              dacRestored: Bool, avoidedDAC: Bool = false, hogOwner: pid_t) -> FailedTakeBack {
        if currentDefault == 0 || currentDefault == ls { return .otherOutput }
        if hogOwner > 0 && hogOwner != myPID { return .heldByOther }
        if hogOwner == HogMode.unknown || avoidedDAC || (currentDefault == dac && !dacRestored) { return .otherOutput }
        return .resume
    }
}

/// After a take-back that left Music paused, a Playing notice is either a late one from before our pause
/// or the listener's next Play. Music's live state tells which. An unreadable state counts as a Play: a
/// take-back pauses Music first, while a dropped Play would stay on whatever output is the default.
enum PausedPlay {
    static func isReal(liveState: String?) -> Bool { liveState != "paused" && liveState != "stopped" }
}

/// A Playing notice that waits to take the DAC back after a step-aside. Between willSleep and didWake it is
/// held: a take-back then leaves the DAC's IO running into sleep, and it fails from then on. A notice held
/// through a sleep may be old by the wake, so Music's live state decides whether it is still a Play, unless
/// the engine paused Music itself (sleep arrived during the take-back).
enum HeldPlay: Equatable {
    case take, hold, drop

    /// A notice from before the last wake, also one the engine reads only after it.
    static func crossedSleep<T: Comparable>(noticeAt: T, lastWakeAt: T?) -> Bool { lastWakeAt.map { noticeAt <= $0 } ?? false }

    static func decide(asleep: Bool, heldForSleep: Bool, pausedByEngine: Bool,
                       liveState: @autoclosure () -> String?) -> HeldPlay {
        if asleep { return .hold }
        return heldForSleep && !pausedByEngine && !PausedPlay.isReal(liveState: liveState()) ? .drop : .take
    }
}

/// A take-back or switch during which the Mac went to sleep: also a whole sleep and wake the engine thread
/// only sees afterwards.
enum SleepCross {
    static func happened(asleep: Bool, sleeps: Int, atStart: Int) -> Bool { asleep || sleeps != atStart }
}

/// Music paused by a set-up that sleep stopped: the set-up after the wake plays it, unless it was stopped or
/// quit since.
struct SleepPause {
    private var owed = false

    mutating func abandoned(wasPlaying: Bool) { if wasPlaying { owed = true } }

    /// Asked once by the next set-up: is Music to play when it is done?
    mutating func playAfterSetUp(playing: Bool, liveState: @autoclosure () -> String?) -> Bool {
        defer { owed = false }
        return playing || (owed && liveState() == "paused")
    }
}

/// Music posts Playing while set-up waits for a DAC another process held. No route is up, so a Play comes
/// out of whatever the default output is (the laptop speakers): paused while the DAC is still held. Once it
/// is free, set-up runs at once instead of waiting out its retry.
enum WaitingPlay: Equatable {
    case pause, setUpNow, ignore

    static func decide(dacHeld: Bool, liveState: String?) -> WaitingPlay {
        guard PausedPlay.isReal(liveState: liveState) else { return .ignore }
        return dacHeld ? .pause : .setUpNow
    }

    /// The "Music paused" notice goes out only once Music is seen stopped. False: send the pause again.
    static func tellIfPaused(_ paused: Bool, tell: () -> Void) -> Bool {
        if paused { tell() }
        return paused
    }
}

/// A driver request made while the output recovery runs: the latest one is kept and runs after it.
struct AfterRecovery {
    private var running = false
    private var held: (() -> Void)?

    mutating func begin() { running = true }

    /// False: no recovery runs, so nothing is kept.
    mutating func hold(_ request: @escaping () -> Void) -> Bool {
        if running { held = request }
        return running
    }

    mutating func end() -> (() -> Void)? {
        defer { running = false; held = nil }
        return held
    }
}

/// Which attempt a delayed notification belongs to: recovery makes the earlier ones stale.
struct NoticeAttempt {
    private(set) var current = 0
    mutating func invalidate() { current += 1 }
    func isCurrent(_ attempt: Int) -> Bool { attempt == current }
}

/// Pure output-recovery state machine used after a crash or `stop()` timeout.
/// Releases this process's own DAC hog before restoring mixable mode and default output,
/// and only permits clearing `ownsOutputKey` once unhogged + mixable are verified and the default
/// output, if it had to move, did.
enum OutputRecovery {
    struct Result: Equatable {
        let releasedHog: Bool
        let hogReleaseStatus: OSStatus?
        let finalHogOwner: pid_t
        let mixableStatus: OSStatus?
        let defaultStatus: OSStatus?
        let shouldClearOwnsOutput: Bool
    }

    /// What a stop saves when the default output stayed on the virtual device. Nil: an earlier run's
    /// state stays (no DAC in this run). Empty: no output was left to name, so the retry picks one. A DAC
    /// that was not restored is repaired from `UnrestoredDACs`, so it does not change this.
    static func pendingDefault(hasDAC: Bool, targetUID: @autoclosure () -> String?) -> String? {
        guard hasDAC else { return nil }
        return targetUID() ?? ""
    }

    /// Where a teardown puts the default output: not on a DAC it could not restore while there is
    /// another output.
    /// The DAC is matched by UID too: it can come back under a new object id.
    static func avoiding(dac: AudioObjectID, dacUID: String, dacRestored: Bool, target: AudioObjectID?,
                         uidOf: (AudioObjectID) -> String, other: (AudioObjectID) -> AudioObjectID?) -> AudioObjectID? {
        guard !dacRestored, let target, target == dac || (!dacUID.isEmpty && uidOf(target) == dacUID) else { return target }
        return other(target) ?? target
    }

    private static let queue = DispatchQueue(label: "Nativerate.outputRecovery", qos: .userInitiated)

    /// Recovery can poll for about 2 s (`confirmedDefault`): `work` runs on a worker, one at a time, and
    /// `then` on the main queue after it.
    static func offMain(_ work: @escaping () -> Void, then: @escaping () -> Void) {
        queue.async {
            work()
            DispatchQueue.main.async(execute: then)
        }
    }

    /// Quit: the process must not exit while `offMain` work still runs. Its `then` is not waited for.
    static func waitForPending() {
        queue.sync {}
    }

    /// coreaudiod can answer noErr and leave the default output where it was while a device is still changing
    /// format (DragonFly Black, right after the mixable write at launch). Reads it back and asks again; an
    /// error means it never moved.
    static func confirmedDefault(_ target: AudioObjectID, set: (AudioObjectID) -> OSStatus,
                                 read: () -> AudioObjectID, wait: () -> Void) -> OSStatus {
        for _ in 0..<4 {
            let st = set(target)
            guard st == noErr else { return st }
            for _ in 0..<5 {
                if read() == target { return noErr }
                wait()
            }
        }
        return kAudioHardwareUnspecifiedError
    }

    /// The default output did not move in the last stop: move it, and write
    /// nothing to a device. A target that another process hogs waits for a later retry.
    static func retryDefault(
        myPID: pid_t,
        currentDefault: AudioObjectID,
        target: AudioObjectID?,
        hogOwner: (AudioObjectID) -> pid_t,
        setDefault: (AudioObjectID) -> OSStatus
    ) -> (status: OSStatus?, done: Bool) {
        guard let target, target != 0 else { return (nil, false) } // 0: the HAL has no default
        if target == currentDefault { return (nil, true) }
        let owner = hogOwner(target)
        guard owner == -1 || owner == myPID else { return (nil, false) }
        let st = setDefault(target)
        return (st, st == noErr)
    }

    static func recover(
        myPID: pid_t,
        currentDefault: AudioObjectID,
        dac: AudioObjectID,
        hogOwner: () -> pid_t,
        releaseHog: () -> OSStatus,
        setMixable: () -> OSStatus,
        setDefault: (AudioObjectID) -> OSStatus
    ) -> Result {
        var owner = hogOwner()
        var releasedHog = false
        var hogStatus: OSStatus?
        if owner == myPID {
            hogStatus = releaseHog()
            releasedHog = true
            owner = hogOwner()
        }
        var mixStatus: OSStatus?
        if owner == -1 {
            mixStatus = setMixable()
        }
        let usable = owner == -1 && mixStatus == noErr
        var defStatus: OSStatus?
        if usable, currentDefault != dac {
            defStatus = setDefault(dac)
        }
        let defaultOK = defStatus == nil || defStatus == noErr
        return Result(
            releasedHog: releasedHog,
            hogReleaseStatus: hogStatus,
            finalHogOwner: owner,
            mixableStatus: mixStatus,
            defaultStatus: defStatus,
            shouldClearOwnsOutput: usable && defaultOK
        )
    }
}

/// (sample time, host time, rate scalar) from an IO thread for the control thread; a data-race-free
/// atomic seqlock so a reader never pairs one cycle's sample time with another's host time.
final class VStamp: @unchecked Sendable {
    private let seq = Atomic<UInt64>(0)
    private let v0 = Atomic<UInt64>(0)
    private let v1 = Atomic<UInt64>(0)
    private let v2 = Atomic<UInt64>(0)

    func put(_ sample: Double, _ host: Double, _ scalar: Double) {
        let q = seq.load(ordering: .relaxed)
        seq.store(q &+ 1, ordering: .relaxed)
        atomicMemoryFence(ordering: .releasing)
        v0.store(sample.bitPattern, ordering: .relaxed)
        v1.store(host.bitPattern, ordering: .relaxed)
        v2.store(scalar.bitPattern, ordering: .relaxed)
        seq.store(q &+ 2, ordering: .releasing)
    }

    func get() -> (Double, Double, Double)? {
        for _ in 0..<100 {
            let q1 = seq.load(ordering: .acquiring)
            if q1 & 1 != 0 { continue }
            let a = Double(bitPattern: v0.load(ordering: .relaxed))
            let b = Double(bitPattern: v1.load(ordering: .relaxed))
            let c = Double(bitPattern: v2.load(ordering: .relaxed))
            atomicMemoryFence(ordering: .acquiring)
            if seq.load(ordering: .relaxed) == q1 { return q1 == 0 ? nil : (a, b, c) }
        }
        return nil
    }
}

/// Atomic 32-slot ring buffer of inter-track silence gap positions written on the RT input thread
/// and queried by the engine thread (`retroGap`), with post-read wrap validation.
final class GapHistory: @unchecked Sendable {
    static let capacity = 32
    private let slots: UnsafeMutablePointer<Atomic<Int>>
    private let count = Atomic<Int>(0)

    init() {
        slots = .allocate(capacity: Self.capacity)
        for i in 0..<Self.capacity {
            (slots + i).initialize(to: Atomic<Int>(-1))
        }
    }

    deinit {
        for i in 0..<Self.capacity {
            (slots + i).deinitialize(count: 1)
        }
        slots.deallocate()
    }

    func record(_ position: Int) {
        let c = count.load(ordering: .relaxed)
        slots[c & (Self.capacity - 1)].store(position, ordering: .relaxed)
        count.store(c &+ 1, ordering: .releasing)
    }

    /// Returns the earliest recorded gap position `p` satisfying `p > readPos && p >= written - window && p <= written`,
    /// rejecting any slot overwritten by wrap-around during the read.
    func earliest(readPos: Int, written: Int, window: Int) -> Int? {
        let c1 = count.load(ordering: .acquiring)
        let start = max(0, c1 - Self.capacity)
        var best: Int?
        for k in start..<c1 {
            let p = slots[k & (Self.capacity - 1)].load(ordering: .relaxed)
            atomicMemoryFence(ordering: .acquiring)
            let c2 = count.load(ordering: .relaxed)
            // If the writer advanced >= capacity past slot k, slot k & 31 may have been overwritten.
            if c2 &- k > Self.capacity { continue }
            if p > readPos, p >= written - window, p <= written {
                best = min(best ?? p, p)
            }
        }
        return best
    }
}

/// Pre-lock DAC rate-scalar filtering and slew-limiting policy (#116).
///
/// After slow USB DAC mode switches (~2.1 s on Neumann MT 48), macOS Core Audio's `mRateScalar`
/// can transiently read 0.3–0.8% (3,000–8,000 ppm) off nominal while its internal estimator settles.
/// No real audio crystal runs that far off nominal (even worst-case USB oscillators like DragonFly
/// Black are ~400 ppm). Applying an unsettled transient directly to `'LSrs'` shocks Music's IO
/// pacing and pollutes the 4 s steady-state window.
/// The release of a ring cut marker (engine command 1), which reaches B some IO cycles after the engine issued it.
enum MarkerRelease {
    /// Clears `marker` only while it still holds `releasing`, the value it had when the release was issued;
    /// a newer cut or gate placed since is kept. False when nothing was cleared.
    static func apply(_ marker: borrowing Atomic<Int>, releasing: Int) -> Bool {
        guard releasing >= 0 else { return false }
        return marker.compareExchange(expected: releasing, desired: -1, ordering: .acquiringAndReleasing).exchanged
    }

    /// As the plain apply, for a release issued at cut generation issuedGen. B announces the release in inFlight
    /// BEFORE it reads the generation; a switch bumps the generation BEFORE it looks at inFlight (both sequentially
    /// consistent). So either B sees the bump and leaves the cut alone, or the switch sees inFlight and waits (see
    /// awaitSettled) until the marker is final: the switch never reads the marker while B holds it cleared.
    static func apply(_ marker: borrowing Atomic<Int>, releasing: Int, cutGen: borrowing Atomic<Int>, issuedGen: Int, inFlight: borrowing Atomic<Int>) -> Bool {
        guard releasing >= 0 else { return false }
        inFlight.store(releasing, ordering: .sequentiallyConsistent)
        defer { inFlight.store(-1, ordering: .sequentiallyConsistent) }
        guard cutGen.load(ordering: .sequentiallyConsistent) == issuedGen else { return false }
        return apply(marker, releasing: releasing)
    }

    /// For the switch, after it bumped the cut generation: waits until no release is between its announce and its
    /// end (a few instructions on B). Bounded so a stopped B can never hold the engine.
    static func awaitSettled(_ inFlight: borrowing Atomic<Int>) {
        var n = 0
        while inFlight.load(ordering: .sequentiallyConsistent) >= 0, n < 200_000 { sched_yield(); n += 1 }
    }

    /// Queues a release (command 1) unless a flush (command 2) is still pending: the flush clears the marker
    /// itself, after B trims the ring, and a release must not replace it. False when the flush kept the slot.
    static func queue(_ command: borrowing Atomic<Int>) -> Bool {
        let r = command.compareExchange(expected: 0, desired: 1, ordering: .acquiringAndReleasing)
        return r.exchanged || r.original == 1
    }
}

/// Which output channels B writes the stereo pair to.
enum OutputChannels {
    /// `current` kept when it lies inside the stream `[streamStart, streamStart + chCount)`, else the stream's first two channels.
    static func stereo(current: (Int, Int), streamStart: Int, chCount: Int) -> (Int, Int) {
        let end = streamStart + chCount
        if current.0 >= streamStart, current.0 < end, current.1 >= streamStart, current.1 < end { return current }
        return (streamStart, streamStart + (chCount >= 2 ? 1 : 0))
    }
}

/// What the engine does when the DAC's nominal rate is not the rate it last applied (Audio MIDI Setup,
/// a hardware clock change, a wake): the virtual device and the DAC must run at one rate.
enum DACRateSync {
    enum Action: Equatable { case none, syncVirtualDevice, adoptOnly, unsupported }
    static func action(dacNominal: Double, curRate: Double, lsNominal: Double, lsRates: [Double]) -> Action {
        guard dacNominal > 0 else { return .none }
        if lsNominal == dacNominal { return dacNominal == curRate ? .none : .adoptOnly }
        return lsRates.contains(dacNominal) ? .syncVirtualDevice : .unsupported
    }
}

/// When a DAC counts as ready after a format change, from how long it has been running at the target format
/// and what the HAL says its clock does. One value per running stretch: a stop starts a new one.
struct ClockReadinessPolicy {
    static let steadyRunning: TimeInterval = 0.5
    static let clockTolerance = 0.005 // measured rate within 0.5% of nominal
    static let unmeasuredFallback: TimeInterval = 2 // accept steady running if the HAL never reports a measurement
    static let inToleranceSettle: TimeInterval = 0.1
    /// A steady clock that stays off-rate is waited for no longer than this: the longer waits are for a DAC
    /// that keeps stopping.
    static let offRateWait: TimeInterval = 12
    /// How far past a timeout a clock that has just come into tolerance may finish settling (the settle
    /// time plus a late poll).
    static let settleGrace: TimeInterval = inToleranceSettle + 0.05

    enum Reason: Equatable { case measured(deviationPPM: Int), nominalOnly, unmeasured }
    enum Verdict: Equatable { case waiting, deviant(deviationPPM: Int), ready(Reason) }

    private var measured = false
    private var deviantPPM: Int? // the last measurement was outside the tolerance
    private var inToleranceSince: TimeInterval?

    /// `actual`: the HAL's measured rate (nil: none). `steadyFor`: how long the device has been running.
    mutating func evaluate(actual: Double?, nominal: Double, steadyFor: TimeInterval) -> Verdict {
        // right after a restart the HAL reports the nominal rate exactly, before measuring
        if let actual, actual != nominal { measured = true }
        if let actual, measured {
            let deviation = actual / nominal - 1
            let ppm = Int((deviation * 1e6).rounded())
            guard abs(deviation) <= Self.clockTolerance else {
                deviantPPM = ppm
                inToleranceSince = nil
                return .deviant(deviationPPM: ppm)
            }
            deviantPPM = nil
            let since = inToleranceSince ?? steadyFor
            inToleranceSince = since
            // the 1e-9 keeps a sum of poll intervals from falling just short
            guard steadyFor >= Self.steadyRunning - 1e-9, steadyFor - since >= Self.inToleranceSettle - 1e-9 else { return .waiting }
            return .ready(.measured(deviationPPM: ppm))
        }
        inToleranceSince = nil
        // a reading that goes away does not clear a deviant one
        if let deviantPPM { return .deviant(deviationPPM: deviantPPM) }
        guard steadyFor >= Self.unmeasuredFallback - 1e-9 else { return .waiting }
        return .ready(actual == nil ? .unmeasured : .nominalOnly)
    }

    /// Whether to poll again: before the timeout, or while an in-tolerance clock is still settling at it.
    func keepsPolling(elapsed: TimeInterval, timeout: TimeInterval) -> Bool {
        elapsed < timeout || (inToleranceSince != nil && elapsed < timeout + Self.settleGrace)
    }

    /// Whether to stop waiting for a clock that runs steadily at the wrong rate and play anyway.
    static func continuesOffRate(_ verdict: Verdict, steadyFor: TimeInterval, elapsed: TimeInterval, timeout: TimeInterval) -> Bool {
        guard case .deviant = verdict else { return false }
        return elapsed >= min(timeout, offRateWait) && steadyFor >= unmeasuredFallback
    }
}

/// Old IOProcs that must be gone before another one may write to the ring: one that CoreAudio would not
/// stop or destroy is kept and tried again.
struct RetiredIOProcs<Handle> {
    private(set) var pending: [Handle] = []
    var isClear: Bool { pending.isEmpty }

    /// Stopped, destroyed, or positive evidence that the device it was registered on is gone: its id names
    /// another device, or is no longer listed. An empty `uid` or `listed` is a failed read, not evidence.
    static func isRemoved(stop: OSStatus, destroy: OSStatus, uid: String, ourUID: String,
                          device: UInt32, listed: [UInt32]) -> Bool {
        if stop == noErr || destroy == noErr { return true }
        if !uid.isEmpty { return uid != ourUID }
        return !listed.isEmpty && !listed.contains(device)
    }

    /// The default output is still the virtual device's id: with no IOProc A, system audio goes nowhere.
    /// An empty `uid` is a failed read; a readable other UID means the id was reused.
    static func isStranded(current: UInt32, ls: UInt32, uid: String, ourUID: String) -> Bool {
        ls != 0 && current == ls && (uid.isEmpty || uid == ourUID)
    }

    /// Adds `handle` and tries every pending one; true when none is left.
    mutating func retire(_ handle: Handle, remove: (Handle) -> Bool) -> Bool {
        pending.append(handle)
        return retry(remove: remove)
    }

    mutating func retry(remove: (Handle) -> Bool) -> Bool {
        pending.removeAll(where: remove)
        return isClear
    }

    /// A restarted coreaudiod holds none of them.
    mutating func clear() { pending = [] }
}

enum ClockScalarPolicy {
    /// `'LSrs'` is written only when it moves by at least this (0.1 ppm).
    static let minPushStep = 1e-7

    static func shouldPush(_ next: Double, current: Double) -> Bool {
        abs(next - current) >= minPushStep
    }

    /// A device's sample time or host time went backwards: its clock restarted.
    static func wentBackward(from last: (sample: Double, host: Double)?, to sample: Double, host: Double) -> Bool {
        guard let last else { return false }
        return sample < last.sample || host < last.host
    }

    /// `mRateScalar` stand-in for a DAC that reports none: host ticks per frame over the nominal
    /// ticks per frame (the definition LSOutput.c and the PLL phase extrapolation use). A clock
    /// that delivered more frames than nominal in `seconds` therefore reads below 1.0.
    static func estimatedRateScalar(frames: Double, seconds: Double, nominalRate: Double) -> Double {
        (seconds * nominalRate) / frames
    }

    /// Maximum plausible real crystal offset from 1.0 (±1500 ppm = ±0.15%, ~3.7x DragonFly Black).
    static let maxRealOffset: Double = 1500e-6
    /// Maximum `'LSrs'` adjustment allowed per 0.5 s pre-lock tick (±200 ppm).
    static let maxFollowStep: Double = 200e-6
    /// Maximum half-window mean delta for steady-state lock (20 ppm).
    static let steadyTolerance: Double = 20e-6

    enum Step: Equatable {
        /// `rB` is a wild post-switch transient (> ±1500 ppm off nominal); keep `scalarHistory` clean
        /// and slew `'LSrs'` gently back toward 1.0 rather than following the transient.
        case transient(nextLS: Double)
        /// `rB` is plausible but not yet steady over the 4 s window; slew-limit `'LSrs'` toward `rB`.
        case following(nextLS: Double)
        /// Scalar is steady (or 30 s fallback elapsed); lock `dacScalarEst` to `est`.
        case locked(est: Double, timedOut: Bool, olderMean: Double, newerMean: Double)
    }

    static func isPlausible(_ rB: Double) -> Bool {
        rB.isFinite && abs(rB - 1.0) <= maxRealOffset
    }

    static func clampPlausible(_ rB: Double) -> Double {
        guard rB.isFinite else { return 1.0 }
        return max(1.0 - maxRealOffset, min(1.0 + maxRealOffset, rB))
    }

    static func slew(from current: Double, toward target: Double, maxStep: Double = maxFollowStep) -> Double {
        let cur = current.isFinite && current > 0 ? current : 1.0
        let dst = clampPlausible(target)
        let delta = dst - cur
        if abs(delta) <= maxStep { return dst }
        return cur + (delta > 0 ? maxStep : -maxStep)
    }

    static func evaluate(
        rB: Double,
        currentLS: Double,
        now t: Double,
        waitingSince: Double?,
        history: inout [(t: Double, r: Double)]
    ) -> Step {
        if !isPlausible(rB) {
            // Do not pollute the 4 s steady-state window with wild >1500 ppm transients.
            history.removeAll { t - $0.t > 4 }
            if let w = waitingSince, t - w >= 30 {
                let fallback = history.isEmpty ? clampPlausible(rB) : history.map(\.r).reduce(0, +) / Double(history.count)
                return .locked(est: clampPlausible(fallback), timedOut: true, olderMean: fallback, newerMean: rB)
            }
            return .transient(nextLS: slew(from: currentLS, toward: 1.0))
        }
        history.append((t, rB))
        history.removeAll { t - $0.t > 4 }
        if let first = history.first, t - first.t >= 3.25 {
            let mid = first.t + (t - first.t) / 2
            let older = history.filter { $0.t < mid }.map(\.r)
            let newer = history.filter { $0.t >= mid }.map(\.r)
            if !older.isEmpty, !newer.isEmpty {
                let mo = older.reduce(0, +) / Double(older.count)
                let mn = newer.reduce(0, +) / Double(newer.count)
                if abs(mn - mo) < steadyTolerance {
                    return .locked(est: mn, timedOut: false, olderMean: mo, newerMean: mn)
                } else if let w = waitingSince, t - w >= 30 {
                    return .locked(est: mn, timedOut: true, olderMean: mo, newerMean: mn)
                }
            }
        } else if let w = waitingSince, t - w >= 30 {
            let mean = history.isEmpty ? clampPlausible(rB) : history.map(\.r).reduce(0, +) / Double(history.count)
            return .locked(est: clampPlausible(mean), timedOut: true, olderMean: mean, newerMean: rB)
        }
        return .following(nextLS: slew(from: currentLS, toward: rB))
    }
}


/// Core Audio reports "nobody hogs this device" as -1. A device without kAudioDevicePropertyHogMode
/// (Bluetooth, AirPlay, virtual or aggregate devices) fails the read with an unknown-property error;
/// that also means no owner. Any other read error leaves the owner unknown: `unknown` is neither -1
/// nor a real pid, so output recovery keeps its retry flag instead of treating the DAC as free.
enum HogMode {
    static let unknown: pid_t = pid_t.min

    static func owner(status: OSStatus, value: pid_t) -> pid_t {
        if status == noErr { return value }
        if status == kAudioHardwareUnknownPropertyError { return -1 }
        return unknown
    }

    /// What `owner` folds together: a DAC without the property is not the same as a free one.
    enum Status: Equatable {
        case free
        case owned(pid_t)
        case unsupported
        case unreadable(OSStatus)

        /// No owner: nobody's device is being written to.
        var isFreeOrUnsupported: Bool { self == .free || self == .unsupported }
    }

    static func status(status: OSStatus, value: pid_t) -> Status {
        if status == kAudioHardwareUnknownPropertyError { return .unsupported }
        if status != noErr { return .unreadable(status) }
        return value == -1 ? .free : .owned(value)
    }
}

/// The parts of a stream's physical format that can change while its rate and virtual format stay the
/// same (depth, int/float, mixability), packed into one word so the HAL listener can compare it
/// without a lock. 0 = not known, which never counts as a change.
struct PhysicalFormatSignature: Equatable {
    var packed = 0

    var isValid: Bool { packed & 1 != 0 }

    init(packed: Int) { self.packed = packed }

    init(_ f: AudioStreamBasicDescription?) {
        guard let f, f.mBitsPerChannel > 0 else { return }
        packed = 1
            | (f.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? 2 : 0)
            | (f.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 ? 4 : 0)
            | (DACFormatPolicy.bytesPerSample(f) & 0xFF) << 8
            | (Int(f.mBitsPerChannel) & 0xFF) << 16
            | (Int(f.mChannelsPerFrame) & 0xFFFF) << 24
    }

    /// Takes `f`'s signature; a failed read (nothing to sign) keeps the one already held.
    mutating func note(_ f: AudioStreamBasicDescription) {
        let read = PhysicalFormatSignature(f)
        if read.isValid { self = read }
    }

    /// Both known and different.
    func differs(from other: PhysicalFormatSignature) -> Bool {
        isValid && other.isValid && packed != other.packed
    }
}

/// DACs a teardown left non-mixable or hogged, by device UID, until one reads right again.
enum UnrestoredDACs {
    struct Record: Codable, Equatable {
        let uid: String
        /// The output stream to make mixable again, by its 0-based first device channel: stream ids don't
        /// outlive a launch. Nil: only the hog was left, write no format. -1: the channel was never read.
        let startChannel: Int?
        /// That stream's format from before the engine wrote one.
        var prior: Format?
    }

    struct Format: Codable, Equatable {
        let rate: Double
        let formatID, flags, bytesPerPacket, framesPerPacket, bytesPerFrame, channels, bits: UInt32

        init(_ f: AudioStreamBasicDescription) {
            (rate, formatID, flags, bytesPerPacket) = (f.mSampleRate, f.mFormatID, f.mFormatFlags, f.mBytesPerPacket)
            (framesPerPacket, bytesPerFrame, channels, bits) = (f.mFramesPerPacket, f.mBytesPerFrame, f.mChannelsPerFrame, f.mBitsPerChannel)
        }

        var description: AudioStreamBasicDescription {
            AudioStreamBasicDescription(mSampleRate: rate, mFormatID: formatID, mFormatFlags: flags, mBytesPerPacket: bytesPerPacket,
                                        mFramesPerPacket: framesPerPacket, mBytesPerFrame: bytesPerFrame,
                                        mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0)
        }
    }

    enum Lookup: Equatable { case found(AudioObjectID), absent, unknown }

    /// The list after a teardown of `uid`. `failed`: what this teardown could not restore; an earlier record
    /// of the same stream stays, it has the older format. `reads`: the device itself now reads right.
    static func noted(_ list: [Record], uid: String, failed: Record?, reads: (Record) -> Bool) -> [Record] {
        guard !uid.isEmpty else { return list }
        if let failed { return list.contains { $0.uid == uid && $0.startChannel == failed.startChannel } ? list : list + [failed] }
        return list.filter { $0.uid != uid || !reads($0) }
    }

    /// An empty UID matches nothing: a failed UID read is "" too. A failed device list is empty, so
    /// that, or a device whose UID can't be read, does not show that `uid` is gone.
    static func lookup(uid: String, listed: [AudioObjectID], uidOf: (AudioObjectID) -> String) -> Lookup {
        guard !uid.isEmpty, !listed.isEmpty else { return .unknown }
        var unread = false
        for d in listed {
            let u = uidOf(d)
            if u == uid { return .found(d) }
            unread = unread || u.isEmpty
        }
        return unread ? .unknown : .absent
    }

    /// The record's channel from the HAL's 1-based reads of the stream we changed (0: the read failed):
    /// the one at the stop, else the one at set-up, else -1. Never the routing offset, which can be a guess.
    static func channel(now: UInt32, atSetUp: UInt32) -> Int {
        Int(now != 0 ? now : atSetUp) - 1
    }

    /// The stream that starts at the record's channel. Nil: none does, or the reads failed (they give 0).
    /// With an unknown channel, only a DAC's sole stream can be the one.
    static func stream(at startChannel: Int, of streams: [AudioStreamID], startingChannel: (AudioStreamID) -> UInt32) -> AudioStreamID? {
        if startChannel < 0 { return streams.count == 1 ? streams[0] : nil }
        return streams.first { Int(startingChannel($0)) == startChannel + 1 }
    }

    /// At launch: repairs each record and returns the ones still to repair. One whose DAC is gone is
    /// dropped; one that can't be looked up, that another process holds, whose owner can't be read, or whose
    /// stream can't be matched, waits.
    static func repair(_ list: [Record], myPID: pid_t, lookup: (String) -> Lookup, hogOwner: (AudioObjectID) -> pid_t,
                       releaseHog: (AudioObjectID) -> OSStatus, streams: (AudioObjectID) -> [AudioStreamID],
                       startingChannel: (AudioStreamID) -> UInt32,
                       setMixable: (AudioStreamID, AudioStreamBasicDescription?) -> OSStatus) -> [Record] {
        list.filter { record in
            let d: AudioObjectID
            switch lookup(record.uid) {
            case .found(let id): d = id
            case .absent: return false
            case .unknown: return true
            }
            var owner = hogOwner(d)
            if owner == myPID {
                _ = releaseHog(d)
                owner = hogOwner(d)
            }
            if owner != -1 { return true }
            guard let channel = record.startChannel else { return false }
            guard let s = stream(at: channel, of: streams(d), startingChannel: startingChannel) else { return true }
            return setMixable(s, record.prior?.description) != noErr
        }
    }
}

/// Set-up's order: Music is isolated before the device is attached, and isolated again after it.
enum MusicIsolation {
    static func attachIsolated(isolate: () -> Bool, attach: () -> Void) -> Bool {
        guard isolate() else { return false }
        attach()
        return isolate()
    }
}

/// Settings > Exclusive Mode > Software volume: for a DAC with no settable volume, B scales its
/// output by the virtual device's volume (linear in dB, 0 to -64 dB, the slider VolumeForwarder
/// maps), and mutes by writing silence (the mute works with the setting off too). At 0 dB nothing is
/// multiplied, so the output stays bit-perfect; below it the samples are scaled and dithered when
/// they're written to an integer DAC. Off by default. VolumeForwarder sets the gain (it stays 1 on a
/// DAC with a volume); B reads it.
final class SoftwareVolume: @unchecked Sendable {
    static let shared = SoftwareVolume()
    private let on = Atomic<Int>(0)
    private let gainBits = Atomic<UInt32>(Float(1).bitPattern)
    private let silent = Atomic<Int>(0)
    private let fixed = Atomic<Int>(0)
    /// The setting, and the held DAC has fixed output (no settable volume). A DAC with a volume of its own
    /// is never scaled, whatever the setting says, so its path stays bit-perfect.
    var isOn: Bool { on.load(ordering: .relaxed) != 0 && fixed.load(ordering: .relaxed) != 0 }
    func set(_ value: Bool) { on.store(value ? 1 : 0, ordering: .relaxed) }
    /// VolumeForwarder, at each DAC start: whether the DAC has fixed output.
    func set(fixedOutput value: Bool) { fixed.store(value ? 1 : 0, ordering: .relaxed) }
    func set(gain: Float, muted: Bool) {
        gainBits.store(gain.bitPattern, ordering: .relaxed)
        silent.store(muted ? 1 : 0, ordering: .relaxed)
    }
    /// A gain this close to 1 (within 0.009 dB) is not worth leaving the bit-perfect path for.
    static let unityBypassThreshold: Float = 0.999
    /// What B multiplies by: 1 is unity, 0 while muted.
    var effectiveGain: Float {
        if silent.load(ordering: .relaxed) != 0 { return 0 }
        let g = Float(bitPattern: gainBits.load(ordering: .relaxed))
        return g >= Self.unityBypassThreshold ? 1 : g
    }
}

/// The volume slider (0...1) on a DAC with no volume control. Music plays at full level unless Software volume
/// is on. While Music is idle only other apps play, through a mixer that is never bit-perfect, so the keys
/// always set their level: Music's own with Software volume on, else one kept for idle.
struct FixedOutputLevels: Equatable {
    private(set) var music: Float = 1
    private(set) var idle: Float = 1

    init(idle: Float = 1) { self.idle = min(1, max(0, idle)) }

    func level(software: Bool, idle isIdle: Bool) -> Float { software ? music : isIdle ? idle : 1 }

    /// The slider moved to `v`: the level that now applies (1 when it can't be moved from there).
    mutating func moved(to v: Float, software: Bool, idle isIdle: Bool) -> Float {
        music = software ? v : 1
        if isIdle && !software { idle = v }
        return level(software: software, idle: isIdle)
    }
}
