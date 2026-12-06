import CoreAudio
import Foundation

// Run: scripts/tests/run.sh
var failed = 0
func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
    if got != want { print("FAIL \(name): got \(got), want \(want)"); failed += 1 } else { print("ok   \(name)") }
}
func checkTrue(_ name: String, _ cond: Bool) {
    if !cond { print("FAIL \(name)"); failed += 1 } else { print("ok   \(name)") }
}

func makeASBD(
    rate: Float64 = 44100,
    formatID: AudioFormatID = kAudioFormatLinearPCM,
    flags: AudioFormatFlags,
    bytesPerFrame: UInt32,
    channels: UInt32 = 2,
    bitsPerChannel: UInt32
) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: rate,
        mFormatID: formatID,
        mFormatFlags: flags,
        mBytesPerPacket: bytesPerFrame,
        mFramesPerPacket: 1,
        mBytesPerFrame: bytesPerFrame,
        mChannelsPerFrame: channels,
        mBitsPerChannel: bitsPerChannel,
        mReserved: 0
    )
}

func makeRanged(_ f: AudioStreamBasicDescription, min: Float64? = nil, max: Float64? = nil) -> AudioStreamRangedDescription {
    AudioStreamRangedDescription(
        mFormat: f,
        mSampleRateRange: AudioValueRange(mMinimum: min ?? f.mSampleRate, mMaximum: max ?? f.mSampleRate)
    )
}

// MARK: - #83 OutputRecovery tests

do {
    // 1. stop() timeout while this process still holds hog -> releases hog first, then sets mixable, then sets default, then clears ownsOutputKey
    var order: [String] = []
    var hog: pid_t = 4242
    let res = OutputRecovery.recover(
        myPID: 4242,
        currentDefault: 99,
        dac: 10,
        hogOwner: { hog },
        releaseHog: { order.append("releaseHog"); hog = -1; return noErr },
        setMixable: { order.append("setMixable"); return noErr },
        setDefault: { d in order.append("setDefault(\(d))"); return noErr }
    )
    check("#83 timeout: call order", order, ["releaseHog", "setMixable", "setDefault(10)"])
    check("#83 timeout: releasedHog", res.releasedHog, true)
    check("#83 timeout: finalHogOwner", res.finalHogOwner, -1)
    check("#83 timeout: mixableStatus", res.mixableStatus, noErr)
    check("#83 timeout: defaultStatus", res.defaultStatus, noErr)
    check("#83 timeout: shouldClearOwnsOutput", res.shouldClearOwnsOutput, true)
}

do {
    // 2. releaseHog fails / hog stays held by us -> skips setMixable & setDefault, keeps ownsOutputKey
    var order: [String] = []
    let res = OutputRecovery.recover(
        myPID: 4242,
        currentDefault: 99,
        dac: 10,
        hogOwner: { 4242 },
        releaseHog: { order.append("releaseHog"); return -50 },
        setMixable: { order.append("setMixable"); return noErr },
        setDefault: { d in order.append("setDefault(\(d))"); return noErr }
    )
    check("#83 failed hog release: call order", order, ["releaseHog"])
    check("#83 failed hog release: mixable skipped", res.mixableStatus, nil)
    check("#83 failed hog release: default skipped", res.defaultStatus, nil)
    check("#83 failed hog release: keeps ownsOutputKey", res.shouldClearOwnsOutput, false)
}

do {
    // 3. another process owns hog -> does not release, does not switch default onto hogged DAC, keeps ownsOutputKey
    var order: [String] = []
    let res = OutputRecovery.recover(
        myPID: 4242,
        currentDefault: 99,
        dac: 10,
        hogOwner: { 7777 },
        releaseHog: { order.append("releaseHog"); return noErr },
        setMixable: { order.append("setMixable"); return noErr },
        setDefault: { d in order.append("setDefault(\(d))"); return noErr }
    )
    check("#83 foreign hog: call order", order, [])
    check("#83 foreign hog: keeps ownsOutputKey", res.shouldClearOwnsOutput, false)
}

do {
    // 4. post-crash recovery (hog already -1) -> skips releaseHog, calls setMixable, sets default, clears ownsOutputKey
    var order: [String] = []
    let res = OutputRecovery.recover(
        myPID: 4242,
        currentDefault: 99,
        dac: 10,
        hogOwner: { -1 },
        releaseHog: { order.append("releaseHog"); return noErr },
        setMixable: { order.append("setMixable"); return noErr },
        setDefault: { d in order.append("setDefault(\(d))"); return noErr }
    )
    check("#83 post-crash: call order", order, ["setMixable", "setDefault(10)"])
    check("#83 post-crash: releasedHog", res.releasedHog, false)
    check("#83 post-crash: clears ownsOutputKey", res.shouldClearOwnsOutput, true)
}

do {
    // 5. setMixable fails -> does NOT point system default at non-mixable DAC, keeps ownsOutputKey
    var order: [String] = []
    let res = OutputRecovery.recover(
        myPID: 4242,
        currentDefault: 99,
        dac: 10,
        hogOwner: { -1 },
        releaseHog: { order.append("releaseHog"); return noErr },
        setMixable: { order.append("setMixable"); return -10851 },
        setDefault: { d in order.append("setDefault(\(d))"); return noErr }
    )
    check("#83 setMixable failure: call order", order, ["setMixable"])
    check("#83 setMixable failure: keeps ownsOutputKey", res.shouldClearOwnsOutput, false)
}

// MARK: - #85 DACFormatPolicy tests

do {
    let fFloat32 = makeASBD(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let fFloat64 = makeASBD(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 16, channels: 2, bitsPerChannel: 64)
    let fInt8 = makeASBD(flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 2, channels: 2, bitsPerChannel: 8)
    let fUnsigned16 = makeASBD(flags: kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 4, channels: 2, bitsPerChannel: 16)
    let fBigEndian24 = makeASBD(flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonMixable, bytesPerFrame: 6, channels: 2, bitsPerChannel: 24)
    let fBigEndianFloat = makeASBD(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsBigEndian, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let fMono24 = makeASBD(flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 3, channels: 1, bitsPerChannel: 24)
    let fInt16NM = makeASBD(flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 4, channels: 2, bitsPerChannel: 16)
    let fInt24PackedNM = makeASBD(flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 6, channels: 2, bitsPerChannel: 24)
    let fInt24In32NM = makeASBD(flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsAlignedHigh | kAudioFormatFlagIsNonMixable, bytesPerFrame: 8, channels: 2, bitsPerChannel: 24)
    let fInt32NM = makeASBD(flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let fFloat32NM = makeASBD(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)

    check("#85 supports Float32", DACFormatPolicy.isSupportedFormat(fFloat32), true)
    check("#85 rejects Float64", DACFormatPolicy.isSupportedFormat(fFloat64), false)
    check("#85 rejects 8-bit PCM", DACFormatPolicy.isSupportedFormat(fInt8), false)
    check("#85 rejects unsigned int", DACFormatPolicy.isSupportedFormat(fUnsigned16), false)
    check("#85 rejects big-endian int", DACFormatPolicy.isSupportedFormat(fBigEndian24), false)
    check("#85 rejects big-endian float", DACFormatPolicy.isSupportedFormat(fBigEndianFloat), false)
    check("#85 rejects mono", DACFormatPolicy.isSupportedFormat(fMono24), false)
    check("#85 supports Int16", DACFormatPolicy.isSupportedFormat(fInt16NM), true)
    check("#85 supports Int24 packed", DACFormatPolicy.isSupportedFormat(fInt24PackedNM), true)
    check("#85 supports Int24 in 32", DACFormatPolicy.isSupportedFormat(fInt24In32NM), true)
    check("#85 supports Int32", DACFormatPolicy.isSupportedFormat(fInt32NM), true)

    // Deterministic tie-breaking: non-mixable > integer > higher bits
    let badAndGood = [fFloat64, fInt8, fUnsigned16, fBigEndian24, fMono24, fFloat32, fFloat32NM, fInt24PackedNM].map { makeRanged($0) }
    let picked = DACFormatPolicy.selectFormat(from: badAndGood, rate: 44100, hogged: true, wantBits: nil)
    check("#85 tie-break: non-mixable integer beats non-mixable float32", picked?.mBitsPerChannel, 24)
    checkTrue("#85 tie-break: picked is signed int", ((picked?.mFormatFlags ?? 0) & kAudioFormatFlagIsFloat) == 0)

    let with32 = badAndGood + [makeRanged(fInt32NM)]
    let picked32 = DACFormatPolicy.selectFormat(from: with32, rate: 44100, hogged: true, wantBits: nil)
    check("#85 tie-break: Int32 beats Int24", picked32?.mBitsPerChannel, 32)

    let pickedWant16 = DACFormatPolicy.selectFormat(from: with32 + [makeRanged(fInt16NM)], rate: 44100, hogged: true, wantBits: 16)
    check("#85 wantBits=16 picks non-mixable Int16", pickedWant16?.mBitsPerChannel, 16)

    // Unhogged must filter out non-mixable and pick mixable Float32 (rejecting Float64)
    let pickedUnhogged = DACFormatPolicy.selectFormat(from: with32, rate: 44100, hogged: false, wantBits: 16)
    check("#85 unhogged picks mixable Float32", pickedUnhogged?.mBitsPerChannel, 32)
    checkTrue("#85 unhogged is mixable float", ((pickedUnhogged?.mFormatFlags ?? 0) & kAudioFormatFlagIsFloat) != 0 && ((pickedUnhogged?.mFormatFlags ?? 0) & kAudioFormatFlagIsNonMixable) == 0)

    // Only unsupported formats -> nil
    let onlyBad = [fFloat64, fInt8, fUnsigned16, fBigEndian24, fMono24].map { makeRanged($0) }
    checkTrue("#85 only unsupported formats -> nil", DACFormatPolicy.selectFormat(from: onlyBad, rate: 44100, hogged: true, wantBits: nil) == nil)
}

// MARK: - #85 DACStreamSelection tests

do {
    let streams = [
        DACStreamSelection.StreamInfo(id: 100, startingChannel: 1, channelCount: 2),
        DACStreamSelection.StreamInfo(id: 200, startingChannel: 3, channelCount: 2),
        DACStreamSelection.StreamInfo(id: 300, startingChannel: 5, channelCount: 8),
    ]
    let sel2 = DACStreamSelection.select(streams: streams, preferredStereo: (3, 4))
    check("#85 multi-stream selects stream 2 for preferred (3,4)", sel2,
          DACStreamSelection.SelectedStream(stream: 200, startChannel: 2, channelCount: 2, left: 2, right: 3))

    let sel3 = DACStreamSelection.select(streams: streams, preferredStereo: (7, 8))
    check("#85 multi-stream selects stream 3 for preferred (7,8)", sel3,
          DACStreamSelection.SelectedStream(stream: 300, startChannel: 4, channelCount: 8, left: 6, right: 7))

    // Cross-stream preferred stereo falls back safely to a single stream with clamped channels
    let selCross = DACStreamSelection.select(streams: streams, preferredStereo: (2, 3))
    check("#85 cross-stream preferred falls back safely inside stream 1", selCross,
          DACStreamSelection.SelectedStream(stream: 100, startChannel: 0, channelCount: 2, left: 0, right: 1))
}

// MARK: - #85 OutFormat packing, 8-bit OOB guard, NaN/Inf guard, multi-stream isolation, muted frame count

func withAudioBufferList(_ buffers: [AudioBuffer], _ body: (UnsafeMutableAudioBufferListPointer) -> Void) {
    let listPtr = AudioBufferList.allocate(maximumBuffers: buffers.count)
    defer { free(listPtr.unsafeMutablePointer) }
    for (i, b) in buffers.enumerated() { listPtr[i] = b }
    body(listPtr)
}

do {
    // Packing round-trip: bits=64 must NOT wrap to 0; muted & stream bounds survive pack/unpack
    let f64ASBD = makeASBD(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 16, channels: 2, bitsPerChannel: 64)
    let fmt64 = OutFormat(asbd: f64ASBD, left: 0, right: 1, streamStart: 2, streamChCount: 4)
    let unpacked64 = OutFormat(packed: fmt64.packed)
    check("#85 Float64 bits does not wrap to 0", unpacked64.bits, 64)
    check("#85 Float64 bytes is 8", unpacked64.bytes, 8)
    check("#85 Float64 marked muted (unsupported)", unpacked64.isMuted, true)
    check("#85 streamStart round-trips", unpacked64.streamStart, 2)
    check("#85 streamChCount round-trips", unpacked64.streamChCount, 4)

    // 8-bit heap overflow regression: allocate exact 8-bit buffer surrounded by guard canaries
    let frames = 4
    let ch = 2
    let payloadBytes = frames * ch * 1 // 8 bytes for 8-bit stereo
    let guardBytes = 16
    var backing = [UInt8](repeating: 0xAA, count: guardBytes + payloadBytes + guardBytes)
    let src: [Float] = [0.5, -0.5, 0.25, -0.25, 0.75, -0.75, 1.0, -1.0]
    var rng: UInt32 = 1
    // Even if someone forces muted = false with bytes = 1, write() must refuse and NOT overflow!
    let bad8 = OutFormat(isFloat: false, bytes: 1, bits: 8, alignedHigh: false, nonInterleaved: false, muted: false, left: 0, right: 1, streamStart: 0, streamChCount: 2)
    backing.withUnsafeMutableBytes { raw in
        let bufPtr = raw.baseAddress! + guardBytes
        let buf = AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(payloadBytes), mData: bufPtr)
        withAudioBufferList([buf]) { outs in
            src.withUnsafeBufferPointer { sp in
                bad8.write(outs, sp.baseAddress!, frames, &rng)
            }
        }
    }
    let headIntact = backing[0..<guardBytes].allSatisfy { $0 == 0xAA }
    let payloadZeroed = backing[guardBytes..<(guardBytes + payloadBytes)].allSatisfy { $0 == 0x00 }
    let tailIntact = backing[(guardBytes + payloadBytes)...].allSatisfy { $0 == 0xAA }
    check("#85 8-bit PCM: head canary intact", headIntact, true)
    check("#85 8-bit PCM: payload cleanly zeroed", payloadZeroed, true)
    check("#85 8-bit PCM: tail canary intact (no heap overflow)", tailIntact, true)
}

do {
    // NaN / +Inf / -Inf must produce 0, NOT -fullscale impulse, across int16 / int24 / int32 / float32
    let src: [Float] = [.nan, .infinity, -.infinity, 0.5, 0.0, -0.5]
    let frames = 3
    var rng: UInt32 = 0x1234_5678

    // Int16
    var buf16 = [Int16](repeating: 0x1234, count: frames * 2)
    let fmt16 = OutFormat(isFloat: false, bytes: 2, bits: 16, left: 0, right: 1, streamStart: 0, streamChCount: 2)
    buf16.withUnsafeMutableBytes { raw in
        let b = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
        withAudioBufferList([b]) { outs in
            src.withUnsafeBufferPointer { sp in fmt16.write(outs, sp.baseAddress!, frames, &rng) }
        }
    }
    check("#85 NaN/Inf in Int16 -> 0 (not -32768)", buf16, [0, 0, 0, 16384, 0, -16384])

    // Int24 packed (3 bytes)
    var buf24 = [UInt8](repeating: 0x55, count: frames * 2 * 3)
    let fmt24 = OutFormat(isFloat: false, bytes: 3, bits: 24, left: 0, right: 1, streamStart: 0, streamChCount: 2)
    buf24.withUnsafeMutableBytes { raw in
        let b = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
        withAudioBufferList([b]) { outs in
            src.withUnsafeBufferPointer { sp in fmt24.write(outs, sp.baseAddress!, frames, &rng) }
        }
    }
    func readI24(_ idx: Int) -> Int32 {
        let o = idx * 3
        let u = UInt32(buf24[o]) | (UInt32(buf24[o + 1]) << 8) | (UInt32(buf24[o + 2]) << 16)
        return (u & 0x80_0000 != 0) ? Int32(bitPattern: u | 0xFF00_0000) : Int32(u)
    }
    check("#85 NaN/Inf in Int24 -> 0 (not -8388608)", (0..<6).map(readI24), [0, 0, 0, 4194304, 0, -4194304])

    // Int32
    var buf32 = [Int32](repeating: 0x1234, count: frames * 2)
    let fmt32 = OutFormat(isFloat: false, bytes: 4, bits: 32, left: 0, right: 1, streamStart: 0, streamChCount: 2)
    buf32.withUnsafeMutableBytes { raw in
        let b = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
        withAudioBufferList([b]) { outs in
            src.withUnsafeBufferPointer { sp in fmt32.write(outs, sp.baseAddress!, frames, &rng) }
        }
    }
    check("#85 NaN/Inf in Int32 -> 0 (not Int32.min)", buf32, [0, 0, 0, 1_073_741_824, 0, -1_073_741_824])

    // Float32
    var bufF = [Float](repeating: 99, count: frames * 2)
    let fmtF = OutFormat(isFloat: true, bytes: 4, bits: 32, left: 0, right: 1, streamStart: 0, streamChCount: 2)
    bufF.withUnsafeMutableBytes { raw in
        let b = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
        withAudioBufferList([b]) { outs in
            src.withUnsafeBufferPointer { sp in fmtF.write(outs, sp.baseAddress!, frames, &rng) }
        }
    }
    check("#85 NaN/Inf in Float32 -> 0", bufF, [0, 0, 0, 0.5, 0, -0.5])
}

do {
    // Multi-stream isolation & muted frame count preservation on 16-bit and 24-bit packed DACs
    let frames = 128
    var stream0Float = [UInt8](repeating: 0xCC, count: frames * 2 * 4) // stream 0: float32 (4 bytes/sample, ch 0-1)
    var stream1Int24 = [UInt8](repeating: 0xDD, count: frames * 2 * 3) // stream 1: int24 packed (3 bytes/sample, ch 2-3)
    var stream1Int16 = [UInt8](repeating: 0xEE, count: frames * 2 * 2) // alt stream 1: int16 (2 bytes/sample, ch 2-3)

    let fmt24S1 = OutFormat(isFloat: false, bytes: 3, bits: 24, left: 2, right: 3, streamStart: 2, streamChCount: 2)
    let muted24S1 = OutFormat(packed: fmt24S1.asMuted.packed)
    check("#85 muted 24-bit preserves bytes=3", muted24S1.bytes, 3)
    check("#85 muted 24-bit isMuted=true", muted24S1.isMuted, true)

    let fmt16S1 = OutFormat(isFloat: false, bytes: 2, bits: 16, left: 2, right: 3, streamStart: 2, streamChCount: 2)
    let muted16S1 = OutFormat(packed: fmt16S1.asMuted.packed)
    check("#85 muted 16-bit preserves bytes=2", muted16S1.bytes, 2)

    stream0Float.withUnsafeMutableBytes { raw0 in
        stream1Int24.withUnsafeMutableBytes { raw1 in
            let b0 = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw0.count), mData: raw0.baseAddress)
            let b1 = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw1.count), mData: raw1.baseAddress)
            withAudioBufferList([b0, b1]) { outs in
                // Frame count while muted on 24-bit stream 1 must equal exact `frames` (128), NOT 96 or 170!
                check("#85 muted 24-bit multi-stream exact frameCount", muted24S1.frameCount(in: outs, maxFrames: 4096), frames)
                check("#85 unmuted 24-bit multi-stream exact frameCount", fmt24S1.frameCount(in: outs, maxFrames: 4096), frames)

                // Writing to stream 1 must zero stream 0 completely and write only to stream 1
                let src = [Float](repeating: 0.5, count: frames * 2)
                var rng: UInt32 = 1
                src.withUnsafeBufferPointer { sp in fmt24S1.write(outs, sp.baseAddress!, frames, &rng) }
            }
        }
    }
    check("#85 multi-stream write zeroes unconfirmed stream 0", stream0Float.allSatisfy { $0 == 0 }, true)
    checkTrue("#85 multi-stream write populates confirmed stream 1", stream1Int24.contains { $0 != 0 })

    // Also verify muted 16-bit frameCount = exact `frames` (128), NOT 64!
    stream0Float.withUnsafeMutableBytes { raw0 in
        stream1Int16.withUnsafeMutableBytes { raw1 in
            let b0 = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw0.count), mData: raw0.baseAddress)
            let b1 = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw1.count), mData: raw1.baseAddress)
            withAudioBufferList([b0, b1]) { outs in
                check("#85 muted 16-bit multi-stream exact frameCount", muted16S1.frameCount(in: outs, maxFrames: 4096), frames)
            }
        }
    }

    // Even if left/right accidentally point outside streamStart..<(streamStart+streamChCount), write() MUST NOT touch the other stream!
    var s0 = [UInt8](repeating: 0xBB, count: 4 * 2 * 4)
    var s1 = [UInt8](repeating: 0xBB, count: 4 * 2 * 4)
    let misrouted = OutFormat(isFloat: true, bytes: 4, bits: 32, left: 0, right: 1, streamStart: 2, streamChCount: 2)
    s0.withUnsafeMutableBytes { raw0 in
        s1.withUnsafeMutableBytes { raw1 in
            let b0 = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw0.count), mData: raw0.baseAddress)
            let b1 = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw1.count), mData: raw1.baseAddress)
            withAudioBufferList([b0, b1]) { outs in
                let src = [Float](repeating: 0.75, count: 8)
                var rng: UInt32 = 1
                src.withUnsafeBufferPointer { sp in misrouted.write(outs, sp.baseAddress!, 4, &rng) }
            }
        }
    }
    check("#85 misrouted channels outside confirmed stream never write to stream 0", s0.allSatisfy { $0 == 0 }, true)
    check("#85 misrouted channels leave stream 1 zeroed", s1.allSatisfy { $0 == 0 }, true)
}

if failed > 0 { print("\(failed) failed"); exit(1) }
print("all passed")
