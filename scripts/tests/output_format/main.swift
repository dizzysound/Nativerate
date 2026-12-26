import CoreAudio
import Foundation
import Synchronization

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

// MARK: - Default-only retry after a clean DAC restore

do {
    func retry(current: AudioObjectID, target: AudioObjectID?, owner: pid_t = -1, result: OSStatus = noErr) -> (OSStatus?, Bool, [AudioObjectID]) {
        var moved: [AudioObjectID] = []
        let r = OutputRecovery.retryDefault(myPID: 4242, currentDefault: current, target: target,
                                            hogOwner: { _ in owner }, setDefault: { moved.append($0); return result })
        return (r.status, r.done, moved)
    }
    let ok = retry(current: 99, target: 20)
    check("default retry: moves to the intended device", ok.2, [20])
    check("default retry: done", ok.1, true)
    check("default retry: failure is retried", retry(current: 99, target: 20, result: -50).1, false)
    check("default retry: already there", retry(current: 20, target: 20).2, [])
    let busy = retry(current: 99, target: 20, owner: 7777)
    check("default retry: foreign hog is not selected", busy.2, [])
    check("default retry: foreign hog is retried", busy.1, false)
    check("default retry: no device is retried", retry(current: 99, target: nil).1, false)
    check("default retry: an absent default is not a target", retry(current: 0, target: 0).1, false)
    check("pending default: saves the target", OutputRecovery.pendingDefault(hasDAC: true, targetUID: "dac"), "dac")
    check("pending default: kept with no output left", OutputRecovery.pendingDefault(hasDAC: true, targetUID: nil), "")
    check("pending default: no DAC in this run", OutputRecovery.pendingDefault(hasDAC: false, targetUID: "dac"), nil)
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

do {
    // 6. hog owner unknown (read error) -> no mixable write, no default change, keeps ownsOutputKey
    var order: [String] = []
    let res = OutputRecovery.recover(
        myPID: 4242,
        currentDefault: 99,
        dac: 10,
        hogOwner: { HogMode.unknown },
        releaseHog: { order.append("releaseHog"); return noErr },
        setMixable: { order.append("setMixable"); return noErr },
        setDefault: { d in order.append("setDefault(\(d))"); return noErr }
    )
    check("#140 unknown hog owner: no calls", order, [])
    check("#140 unknown hog owner: keeps ownsOutputKey", res.shouldClearOwnsOutput, false)
}

do {
    // 7. setDefault fails -> keeps ownsOutputKey for the next try
    let res = OutputRecovery.recover(
        myPID: 4242,
        currentDefault: 99,
        dac: 10,
        hogOwner: { -1 },
        releaseHog: { noErr },
        setMixable: { noErr },
        setDefault: { _ in -50 }
    )
    check("teardown: setDefault failure is reported", res.defaultStatus, -50)
    check("teardown: setDefault failure keeps ownsOutputKey", res.shouldClearOwnsOutput, false)
}

do {
    check("teardown: free and unsupported have no owner",
          [HogMode.Status.free, .unsupported, .owned(7), .unreadable(-50)].map(\.isFreeOrUnsupported), [true, true, false, false])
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

// MARK: - #86 DACFormatPolicy rate selection, asymmetric/ranged/non-mixable DACs, and full ASBD comparison

do {
    // 1. Asymmetric DAC: 16-bit at 44.1/48k, 24/32-bit ONLY at 96/192k -> 96k/16-bit track must pick 96k/24-bit, NOT nil
    let f44_16 = makeASBD(rate: 44100, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 4, channels: 2, bitsPerChannel: 16)
    let f48_16 = makeASBD(rate: 48000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 4, channels: 2, bitsPerChannel: 16)
    let f96_24 = makeASBD(rate: 96000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 6, channels: 2, bitsPerChannel: 24)
    let f96_32 = makeASBD(rate: 96000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let asym = [f44_16, f48_16, f96_24, f96_32].map { makeRanged($0) }
    let picked = DACFormatPolicy.suitableFormat(targetRate: 96000, sourceBitDepth: 16, available: asym, nominalRates: [44100, 48000, 96000], allowNonMixable: false, preferMultiples: true)
    check("#86 asymmetric DAC: picks 96kHz (not nil)", picked?.mSampleRate, 96000)
    check("#86 asymmetric DAC: picks smallest bits >= 16 at 96kHz (24-bit)", picked?.mBitsPerChannel, 24)

    // 2. Continuous/ranged format (mSampleRate == 0, range 44.1k..192k)
    let rangedFmt = makeASBD(rate: 0, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let ranged = [makeRanged(rangedFmt, min: 44100, max: 192000)]
    let pickedRanged = DACFormatPolicy.suitableFormat(targetRate: 88200, sourceBitDepth: 24, available: ranged, nominalRates: [], allowNonMixable: false, preferMultiples: true)
    check("#86 ranged DAC (mSampleRate==0): substitutes target rate 88200", pickedRanged?.mSampleRate, 88200)

    // 3. Non-mixable-only high rate (192 kHz only non-mixable): Exclusive Mode includes it, standard mode skips it
    let f44Mix = makeASBD(rate: 44100, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let f192NM = makeASBD(rate: 192000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 8, channels: 2, bitsPerChannel: 24)
    let nmAvail = [makeRanged(f44Mix), makeRanged(f192NM)]
    let lsRates: Set<Float64> = [44100, 48000, 88200, 96000, 176400, 192000]
    check("#86 Exclusive Mode neededRate sees non-mixable-only 192kHz",
          DACFormatPolicy.selectRate(target: 192000, available: nmAvail, nominalRates: [44100, 192000], allowedRates: lsRates, allowNonMixable: true, requireSupportedOutput: true, preferMultiples: true),
          192000)
    check("#86 standard mode skips non-mixable-only 192kHz",
          DACFormatPolicy.selectRate(target: 192000, available: nmAvail, nominalRates: [44100, 192000], allowNonMixable: false, preferMultiples: true),
          44100)

    // 4. 20-bit ALAC must NOT truncate to 16-bit when 24-bit is listed after 16-bit; non-PCM ignored
    let f44_24 = makeASBD(rate: 44100, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 6, channels: 2, bitsPerChannel: 24)
    let fAC3 = makeASBD(rate: 44100, formatID: kAudioFormatAC3, flags: 0, bytesPerFrame: 4, channels: 2, bitsPerChannel: 20)
    let bitPool = [fAC3, f44_16, f44_24].map { makeRanged($0) }
    let picked20 = DACFormatPolicy.suitableFormat(targetRate: 44100, sourceBitDepth: 20, available: bitPool, nominalRates: [44100], allowNonMixable: false, preferMultiples: false)
    check("#86 20-bit ALAC picks 24-bit (not 16-bit)", picked20?.mBitsPerChannel, 24)
    check("#86 ignores non-PCM (AC3)", picked20?.mFormatID, kAudioFormatLinearPCM)

    // 5. Multiples preference edge cases: 22.05k/11.025k family & exact integer upsampling (44.1 -> 88.2)
    func ratesAvail(_ rates: [Float64]) -> [AudioStreamRangedDescription] {
        rates.map { makeRanged(makeASBD(rate: $0, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)) }
    }
    check("#86 multiples: 22.05kHz upsamples to 44.1kHz (not 48kHz)",
          DACFormatPolicy.selectRate(target: 22050, available: ratesAvail([44100, 48000, 88200, 96000]), nominalRates: [44100, 48000, 88200, 96000], allowNonMixable: false, preferMultiples: true),
          44100)
    check("#86 multiples: 11.025kHz upsamples to 44.1kHz (not 48kHz)",
          DACFormatPolicy.selectRate(target: 11025, available: ratesAvail([44100, 48000]), nominalRates: [44100, 48000], allowNonMixable: false, preferMultiples: true),
          44100)
    check("#86 multiples: 44.1kHz on [48k, 88.2k, 96k] upsamples to 88.2kHz (not 48kHz)",
          DACFormatPolicy.selectRate(target: 44100, available: ratesAvail([48000, 88200, 96000]), nominalRates: [48000, 88200, 96000], allowNonMixable: false, preferMultiples: true),
          88200)
    check("#86 multiples: 192kHz on [44.1k, 48k, 88.2k, 96k] downsamples to 96kHz",
          DACFormatPolicy.selectRate(target: 192000, available: ratesAvail([44100, 48000, 88200, 96000]), nominalRates: [44100, 48000, 88200, 96000], allowNonMixable: false, preferMultiples: true),
          96000)


    // Highest rate cap (maxRate)
    let capAll = ratesAvail([44100, 48000, 88200, 96000, 176400, 192000])
    let capNom: [Float64] = [44100, 48000, 88200, 96000, 176400, 192000]
    func capped(_ target: Float64, _ cap: Float64?, avail: [AudioStreamRangedDescription]? = nil, nom: [Float64]? = nil) -> Float64? {
        DACFormatPolicy.selectRate(target: target, available: avail ?? capAll, nominalRates: nom ?? capNom, allowNonMixable: false, preferMultiples: false, maxRate: cap)
    }
    check("cap: off (nil) keeps 192k", capped(192000, nil), 192000)
    check("cap: 0 means off", capped(192000, 0), 192000)
    check("cap 96k: 192k -> 96k", capped(192000, 96000), 96000)
    check("cap 96k: 176.4k -> 88.2k (same family)", capped(176400, 96000), 88200)
    check("cap 48k: 176.4k -> 44.1k", capped(176400, 48000), 44100)
    check("cap 48k: 96k -> 48k", capped(96000, 48000), 48000)
    check("cap 96k: 96k stays (at cap)", capped(96000, 96000), 96000)
    check("cap 96k: 44.1k stays", capped(44100, 96000), 44100)
    check("cap 96k: 88.2k stays", capped(88200, 96000), 88200)
    check("cap 96k, no 44.1 family at or below: 176.4k -> 96k (other family)",
          capped(176400, 96000, avail: ratesAvail([48000, 96000, 192000]), nom: [48000, 96000, 192000]), 96000)
    check("cap 48k, device only has 96k/192k: cap ignored, 192k stays",
          capped(192000, 48000, avail: ratesAvail([96000, 192000]), nom: [96000, 192000]), 192000)
    check("cap 192k: 384k -> 192k",
          capped(384000, 192000, avail: ratesAvail([44100, 192000, 384000]), nom: [44100, 192000, 384000]), 192000)
    check("cap applies with preferMultiples",
          DACFormatPolicy.selectRate(target: 192000, available: capAll, nominalRates: capNom, allowNonMixable: false, preferMultiples: true, maxRate: 96000), 96000)
    check("cap 96k + multiples: 96k track on [48k, 192k] stays at or below the cap (48k, not 192k)",
          DACFormatPolicy.selectRate(target: 96000, available: ratesAvail([48000, 192000]), nominalRates: [48000, 192000], allowNonMixable: false, preferMultiples: true, maxRate: 96000), 48000)
    check("cap 96k + multiples: 44.1k track on [44.1k, 48k, 192k] stays 44.1k",
          DACFormatPolicy.selectRate(target: 44100, available: ratesAvail([44100, 48000, 192000]), nominalRates: [44100, 48000, 192000], allowNonMixable: false, preferMultiples: true, maxRate: 96000), 44100)
    check("cap flows through suitableFormat",
          DACFormatPolicy.suitableFormat(targetRate: 192000, sourceBitDepth: 24, available: capAll, nominalRates: capNom, allowNonMixable: false, preferMultiples: false, maxRate: 96000)?.mSampleRate, 96000)

    // 6. Full ASBD comparison distinguishes mixable vs non-mixable, float vs int, formatID, channels
    let fInt24Mix = makeASBD(rate: 96000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 6, channels: 2, bitsPerChannel: 24)
    let fInt24NM = makeASBD(rate: 96000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 6, channels: 2, bitsPerChannel: 24)
    let fFloat32_2ch = makeASBD(rate: 96000, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let fInt32_2ch = makeASBD(rate: 96000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    check("#86 DACFormatPolicy.same distinguishes mixable vs non-mixable", DACFormatPolicy.same(fInt24Mix, fInt24NM), false)
    check("#86 DACFormatPolicy.same distinguishes float vs int at same rate/bits", DACFormatPolicy.same(fFloat32_2ch, fInt32_2ch), false)
    check("#86 DACFormatPolicy.same matches identical formats", DACFormatPolicy.same(fInt24Mix, fInt24Mix), true)

    // 7. ls/dac rate intersection: DAC at 384kHz or 32kHz snaps to common rate in lsRates
    let wideDAC = ratesAvail([32000, 44100, 48000, 96000, 192000, 384000])
    check("#86 ls/dac intersection: 384kHz DAC snaps to 192kHz",
          DACFormatPolicy.selectRate(target: 384000, available: wideDAC, nominalRates: [32000, 44100, 48000, 96000, 192000, 384000], allowedRates: lsRates, allowNonMixable: true, requireSupportedOutput: true, preferMultiples: true),
          192000)
    check("#86 ls/dac intersection: 32kHz DAC with preferMultiples picks exact 3x multiple 96kHz",
          DACFormatPolicy.selectRate(target: 32000, available: wideDAC, nominalRates: [32000, 44100, 48000, 96000, 192000, 384000], allowedRates: lsRates, allowNonMixable: true, requireSupportedOutput: true, preferMultiples: true),
          96000)
    check("#86 ls/dac intersection: 32kHz DAC without preferMultiples picks nearest common rate 44.1kHz",
          DACFormatPolicy.selectRate(target: 32000, available: wideDAC, nominalRates: [32000, 44100, 48000, 96000, 192000, 384000], allowedRates: lsRates, allowNonMixable: true, requireSupportedOutput: true, preferMultiples: false),
          44100)
}

// MARK: - #92 VStamp atomic seqlock & GapHistory wrap-validated ring

do {
    let stamp = VStamp()
    checkTrue("#92 VStamp initially nil", stamp.get() == nil)
    stamp.put(44100.0, 123456789.0, 1.0001)
    if let got = stamp.get() {
        check("#92 VStamp sample round-trip", got.0, 44100.0)
        check("#92 VStamp host round-trip", got.1, 123456789.0)
        check("#92 VStamp scalar round-trip", got.2, 1.0001)
    } else {
        checkTrue("#92 VStamp non-nil after put", false)
    }

    // Concurrent stress test: writer writes coherent (k, k*10, 1 + k*1e-6); reader must never see torn tuples.
    let stress = VStamp()
    let done = DispatchGroup()
    var torn = false
    done.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        for k in 1...50_000 {
            let dk = Double(k)
            stress.put(dk, dk * 10.0, 1.0 + dk * 1e-6)
        }
        done.leave()
    }
    for _ in 0..<25_000 {
        if let (s, h, r) = stress.get() {
            if abs(h - s * 10.0) > 1e-6 || abs(r - (1.0 + s * 1e-6)) > 1e-9 {
                torn = true
                break
            }
        }
    }
    done.wait()
    check("#92 VStamp concurrent seqlock never tears tuple", torn, false)
}

do {
    let hist = GapHistory()
    check("#92 GapHistory empty -> nil", hist.earliest(readPos: 0, written: 10_000, window: 5_000), nil)
    // Record > 32 gaps so ring wraps cleanly
    for i in 1...40 {
        hist.record(i * 1000)
    }
    // Latest 32 entries are 9000..40000. Window [34000, 40000], readPos 35000 -> earliest > 35000 is 36000.
    check("#92 GapHistory earliest after wrap", hist.earliest(readPos: 35_000, written: 40_000, window: 6_000), 36_000)
    // Gaps <= readPos or > written are ignored
    check("#92 GapHistory ignores gaps <= readPos", hist.earliest(readPos: 40_000, written: 40_000, window: 6_000), nil)
}

// MARK: - #93 DACFormatPolicy.mixableFormat fallback

do {
    // DAC where 96k non-mixable is Int24 packed, and the ONLY mixable format at 96k is Float32
    let currentNM = makeASBD(rate: 96000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable, bytesPerFrame: 6, channels: 2, bitsPerChannel: 24)
    let mixFloat96 = makeASBD(rate: 96000, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let mixFloat44 = makeASBD(rate: 44100, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32)
    let avail = [makeRanged(currentNM), makeRanged(mixFloat44), makeRanged(mixFloat96)]
    let chosen = DACFormatPolicy.mixableFormat(for: currentNM, available: avail)
    check("#93 mixableFormat picks Float32 at current 96kHz", chosen?.mSampleRate, 96000)
    checkTrue("#93 mixableFormat clears non-mixable flag", ((chosen?.mFormatFlags ?? kAudioFormatFlagIsNonMixable) & kAudioFormatFlagIsNonMixable) == 0)
    checkTrue("#93 mixableFormat picks float32", ((chosen?.mFormatFlags ?? 0) & kAudioFormatFlagIsFloat) != 0)

    // Ranged mixable format substitutes current rate
    let rangedMix = makeRanged(makeASBD(rate: 0, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bytesPerFrame: 8, channels: 2, bitsPerChannel: 32), min: 44100, max: 192000)
    let chosenRanged = DACFormatPolicy.mixableFormat(for: currentNM, available: [makeRanged(currentNM), rangedMix])
    check("#93 mixableFormat substitutes current rate for ranged mixable format", chosenRanged?.mSampleRate, 96000)

    // Only non-mixable available -> nil
    checkTrue("#93 mixableFormat returns nil if no mixable formats exist", DACFormatPolicy.mixableFormat(for: currentNM, available: [makeRanged(currentNM)]) == nil)
}

do {
    // order of the writes that make a non-mixable stream mixable again
    func asbd(_ rate: Float64, bits: UInt32, flags: AudioFormatFlags) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
                                    mBytesPerPacket: bits / 4, mFramesPerPacket: 1, mBytesPerFrame: bits / 4,
                                    mChannelsPerFrame: 2, mBitsPerChannel: bits, mReserved: 0)
    }
    func ranged(_ f: AudioStreamBasicDescription) -> AudioStreamRangedDescription {
        AudioStreamRangedDescription(mFormat: f, mSampleRateRange: AudioValueRange(mMinimum: f.mSampleRate, mMaximum: f.mSampleRate))
    }
    let int = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
    let float = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
    let current = asbd(96000, bits: 24, flags: int | kAudioFormatFlagIsNonMixable)
    let prior = asbd(44100, bits: 16, flags: int)
    let both = DACFormatPolicy.mixableCandidates(for: current, preferred: prior,
                                                 available: [ranged(asbd(96000, bits: 16, flags: int)), ranged(asbd(96000, bits: 32, flags: float))])
    check("teardown: clear the flag, then the prior format, then any mixable", both.map(\.mBitsPerChannel), [24, 16, 32])
    check("teardown: first write keeps rate, drops the flag", both.first?.mFormatFlags, int)
    check("teardown: prior format at the current rate", both.map(\.mSampleRate), [96000, 96000, 96000])
    let away = DACFormatPolicy.mixableCandidates(for: current, preferred: prior, available: [ranged(prior)])
    check("teardown: prior format keeps its rate when not offered at the current one", away[1].mSampleRate, 44100)
    check("teardown: a non-mixable prior format is not used",
          DACFormatPolicy.mixableCandidates(for: current, preferred: current, available: []).count, 1)
}

// MARK: - #116 ClockScalarPolicy transient outlier rejection & slew limiting

do {
    var hist: [(t: Double, r: Double)] = []
    var ls = 1.0
    // 1. MT 48 2.1 s switch wild transient (0.991675 = -8325 ppm) must NOT slam LSrs or pollute history
    let s0 = ClockScalarPolicy.evaluate(rB: 0.991675, currentLS: ls, now: 10.0, waitingSince: 10.0, history: &hist)
    check("#116 wild transient 0.991675 rejected (holds LSrs at 1.0)", s0, .transient(nextLS: 1.0))
    check("#116 wild transient does not pollute scalarHistory", hist.count, 0)

    let s1 = ClockScalarPolicy.evaluate(rB: 0.995628, currentLS: ls, now: 10.5, waitingSince: 10.0, history: &hist)
    check("#116 transient 0.995628 still rejected (>1500 ppm)", s1, .transient(nextLS: 1.0))
    check("#116 scalarHistory remains clean during transient", hist.count, 0)

    // 2. Once DAC scalar settles inside ±1500 ppm at 0.999995, locks cleanly in 3.5 s
    var lockedEst: Double?
    for i in 0..<10 {
        let t = 11.0 + Double(i) * 0.5
        let step = ClockScalarPolicy.evaluate(rB: 0.999995, currentLS: ls, now: t, waitingSince: 10.0, history: &hist)
        switch step {
        case .following(let next): ls = next
        case .locked(let est, let timedOut, _, _):
            checkTrue("#116 post-transient lock did not time out", !timedOut)
            lockedEst = est
        case .transient:
            checkTrue("#116 plausible scalar 0.999995 not treated as transient", false)
        }
        if lockedEst != nil { break }
    }
    checkTrue("#116 locked cleanly near 0.999995", lockedEst.map { abs($0 - 0.999995) < 1e-6 } ?? false)

    // 3. DragonFly Black (+400 ppm = 1.0004): slew-limited to <= 200 ppm/tick, then locks cleanly
    var dfHist: [(t: Double, r: Double)] = []
    var dfLS = 1.0
    let dfStep1 = ClockScalarPolicy.evaluate(rB: 1.0004, currentLS: dfLS, now: 0.0, waitingSince: 0.0, history: &dfHist)
    if case .following(let n1) = dfStep1 {
        checkTrue("#116 DragonFly +400 ppm slewed by <=200 ppm on tick 1", abs(n1 - 1.0002) < 1e-9)
        dfLS = n1
    } else {
        checkTrue("#116 DragonFly tick 1 returns .following", false)
    }
    let dfStep2 = ClockScalarPolicy.evaluate(rB: 1.0004, currentLS: dfLS, now: 0.5, waitingSince: 0.0, history: &dfHist)
    if case .following(let n2) = dfStep2 {
        checkTrue("#116 DragonFly reaches 1.0004 smoothly on tick 2", abs(n2 - 1.0004) < 1e-9)
        dfLS = n2
    } else {
        checkTrue("#116 DragonFly tick 2 returns .following", false)
    }
    var dfLocked: Double?
    for i in 2..<10 {
        let step = ClockScalarPolicy.evaluate(rB: 1.0004, currentLS: dfLS, now: Double(i) * 0.5, waitingSince: 0.0, history: &dfHist)
        if case .locked(let est, let timedOut, _, _) = step {
            checkTrue("#116 DragonFly locks without timeout", !timedOut)
            dfLocked = est; break
        }
    }
    checkTrue("#116 DragonFly locks at 1.0004", dfLocked.map { abs($0 - 1.0004) < 1e-6 } ?? false)

    // 4. 30 s timeout while scalar stays wildly out of range clamps fallback to ±1500 ppm
    var toHist: [(t: Double, r: Double)] = []
    let toStep = ClockScalarPolicy.evaluate(rB: 0.990, currentLS: 1.0, now: 30.5, waitingSince: 0.0, history: &toHist)
    if case .locked(let est, let timedOut, _, _) = toStep {
        checkTrue("#116 30 s fallback locks with timedOut=true and clamped est=0.9985", timedOut && abs(est - 0.9985) < 1e-9)
    } else {
        checkTrue("#116 30 s fallback returns .locked", false)
    }
}

// Standard mode: CoreAudio applies a rate change after the setter returns (MT 48: old rate at once,
// new one 0.13 s later), so reading back at once called a good switch failed.
do {
    var reads = 0, slept = 0.0
    let late = DACFormatPolicy.waitUntil(sleep: { slept += $0 }) { reads += 1; return reads > 13 }
    checkTrue("read-back: a rate that arrives 0.13 s later counts as reached", late && abs(slept - 0.13) < 0.001)
    slept = 0
    let atOnce = DACFormatPolicy.waitUntil(sleep: { slept += $0 }) { true }
    checkTrue("read-back: no wait when already there", atOnce && slept == 0)
    slept = 0
    let never = DACFormatPolicy.waitUntil(sleep: { slept += $0 }) { false }
    checkTrue("read-back: gives up after about 3 s", !never && abs(slept - 3) < 0.05)
}

do {
    // #140: a failed hog-mode read (device without the property) means "no owner" (-1), never 0
    check("#140 hog read failed: no owner", HogMode.owner(status: kAudioHardwareUnknownPropertyError, value: 0), -1)
    check("#140 hog read other error: unknown, not free", HogMode.owner(status: kAudioHardwareIllegalOperationError, value: 0), HogMode.unknown)
    check("#140 hog read ok: owner kept", HogMode.owner(status: noErr, value: 4242), 4242)
    check("#140 hog read ok: free", HogMode.owner(status: noErr, value: -1), -1)
}

do {
    check("hog status: free", HogMode.status(status: noErr, value: -1) == .free, true)
    check("hog status: owned", HogMode.status(status: noErr, value: 4242) == .owned(4242), true)
    check("hog status: unsupported is not free", HogMode.status(status: kAudioHardwareUnknownPropertyError, value: 0) == .unsupported, true)
    check("hog status: read error", HogMode.status(status: kAudioHardwareIllegalOperationError, value: 0) == .unreadable(kAudioHardwareIllegalOperationError), true)

    func phys(_ bits: UInt32, _ bytes: UInt32, _ flags: AudioFormatFlags, ch: UInt32 = 2) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: 96000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags, mBytesPerPacket: bytes * ch,
                                    mFramesPerPacket: 1, mBytesPerFrame: bytes * ch, mChannelsPerFrame: ch, mBitsPerChannel: bits, mReserved: 0)
    }
    let int = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
    let base = PhysicalFormatSignature(phys(24, 3, int | kAudioFormatFlagIsNonMixable))
    check("physical signature: same format", base.differs(from: PhysicalFormatSignature(phys(24, 3, int | kAudioFormatFlagIsNonMixable))), false)
    check("physical signature: depth", base.differs(from: PhysicalFormatSignature(phys(16, 2, int | kAudioFormatFlagIsNonMixable))), true)
    check("physical signature: mixability", base.differs(from: PhysicalFormatSignature(phys(24, 3, int))), true)
    check("physical signature: container bytes", base.differs(from: PhysicalFormatSignature(phys(24, 4, int | kAudioFormatFlagIsNonMixable))), true)
    check("physical signature: channels", base.differs(from: PhysicalFormatSignature(phys(24, 3, int | kAudioFormatFlagIsNonMixable, ch: 8))), true)
    check("physical signature: an unread format never differs", base.differs(from: PhysicalFormatSignature(nil)), false)
    var held = base
    held.note(AudioStreamBasicDescription())   // a failed HAL read leaves the description zeroed
    check("physical signature: a failed read keeps the last one", held, base)
    held.note(phys(16, 2, int))
    check("physical signature: a good read replaces it", held, PhysicalFormatSignature(phys(16, 2, int)))
}

do {
    // #141: the fallback estimate of mRateScalar is host time per frame over nominal, so a DAC whose
    // clock runs fast (more frames than nominal in dt) reads below 1.0
    let fast = ClockScalarPolicy.estimatedRateScalar(frames: 48_000 * 1.0004, seconds: 1, nominalRate: 48_000)
    checkTrue("#141 fast DAC clock: scalar below 1", abs(fast - 1 / 1.0004) < 1e-9)
    let slow = ClockScalarPolicy.estimatedRateScalar(frames: 48_000 * 0.9996, seconds: 1, nominalRate: 48_000)
    checkTrue("#141 slow DAC clock: scalar above 1", abs(slow - 1 / 0.9996) < 1e-9)
    checkTrue("#141 nominal clock: scalar 1", ClockScalarPolicy.estimatedRateScalar(frames: 96_000, seconds: 2, nominalRate: 48_000) == 1)
    checkTrue("#141 no frames: not finite", !ClockScalarPolicy.estimatedRateScalar(frames: 0, seconds: 1, nominalRate: 48_000).isFinite)
}

do {
    // #141: an external DAC rate change must bring the virtual device along, or they run at different rates
    check("#141 rate unchanged, ls agrees: nothing", DACRateSync.action(dacNominal: 48_000, curRate: 48_000, lsNominal: 48_000, lsRates: [44_100, 48_000]), .none)
    check("#141 rate unchanged, ls differs: sync ls", DACRateSync.action(dacNominal: 48_000, curRate: 48_000, lsNominal: 44_100, lsRates: [44_100, 48_000]), .syncVirtualDevice)
    check("#141 DAC moved, ls behind: sync ls", DACRateSync.action(dacNominal: 96_000, curRate: 48_000, lsNominal: 48_000, lsRates: [48_000, 96_000]), .syncVirtualDevice)
    check("#141 DAC moved, ls already there: adopt only", DACRateSync.action(dacNominal: 96_000, curRate: 48_000, lsNominal: 96_000, lsRates: [48_000, 96_000]), .adoptOnly)
    check("#141 DAC moved to a rate ls lacks: keep B muted", DACRateSync.action(dacNominal: 352_800, curRate: 48_000, lsNominal: 48_000, lsRates: [48_000, 96_000]), .unsupported)
    check("#141 DAC rate unreadable: nothing", DACRateSync.action(dacNominal: 0, curRate: 48_000, lsNominal: 48_000, lsRates: [48_000]), .none)
}

do {
    // #141: the stereo pair is checked against the stream's NEW start, not the one from before the rate change
    let r1 = OutputChannels.stereo(current: (2, 3), streamStart: 0, chCount: 2)
    check("#141 pair outside the old-start stream: reset to its start", r1.0 == 0 && r1.1 == 1 ? 1 : 0, 1)
    let r2 = OutputChannels.stereo(current: (2, 3), streamStart: 2, chCount: 2)
    check("#141 pair inside the new stream: kept", r2.0 == 2 && r2.1 == 3 ? 1 : 0, 1)
    let r3 = OutputChannels.stereo(current: (2, 3), streamStart: 8, chCount: 4)
    check("#141 pair below the new stream: reset to its start", r3.0 == 8 && r3.1 == 9 ? 1 : 0, 1)
    let r4 = OutputChannels.stereo(current: (8, 9), streamStart: 0, chCount: 2)
    check("#141 pair above the new stream: reset to its start", r4.0 == 0 && r4.1 == 1 ? 1 : 0, 1)
    let r5 = OutputChannels.stereo(current: (3, 4), streamStart: 3, chCount: 1)
    check("#141 mono stream: both channels the one", r5.0 == 3 && r5.1 == 3 ? 1 : 0, 1)
    // #141: the listener's muted re-publish must not overwrite an unmute that landed after it read the slot
    let slot = Atomic<Int>(0)
    let mutedOld = OutFormat.muted(bytes: 2, streamStart: 0, streamChCount: 2)
    let mutedNew = OutFormat.muted(bytes: 4, streamStart: 0, streamChCount: 2)
    slot.store(mutedOld.packed, ordering: .releasing)
    check("#141 republish while still the same: stored", OutFormat.republishMuted(slot, expected: mutedOld.packed, fresh: mutedNew), true)
    check("#141 republish: slot holds the new muted bytes", slot.load(ordering: .acquiring), mutedNew.asMuted.packed)
    let unmuted = OutFormat(asbd: AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0), left: 0, right: 1, streamStart: 0, streamChCount: 2)
    slot.store(unmuted.packed, ordering: .releasing)
    check("#141 republish after an unmute: refused", OutFormat.republishMuted(slot, expected: mutedOld.packed, fresh: mutedNew), false)
    check("#141 republish after an unmute: slot untouched", slot.load(ordering: .acquiring), unmuted.packed)
}

do {
    // #141: a release (command 1) clears only the marker it was issued for, never a newer one
    let mk = Atomic<Int>(500)
    check("#141 release of the marker still there: cleared", MarkerRelease.apply(mk, releasing: 500), true)
    check("#141 release: marker is -1", mk.load(ordering: .acquiring), -1)
    mk.store(900, ordering: .releasing) // a new cut placed after the release was issued
    check("#141 stale release: new marker kept", MarkerRelease.apply(mk, releasing: 500), false)
    check("#141 stale release: marker unchanged", mk.load(ordering: .acquiring), 900)
    check("#141 release without a marker: new marker kept", MarkerRelease.apply(mk, releasing: -1), false)
    check("#141 release without a marker: marker unchanged", mk.load(ordering: .acquiring), 900)
    // a switch that bumped the cut generation voids the release; one that bumps between the clear and the recheck gets the cut back
    let gen = Atomic<Int>(3)
    let fl = Atomic<Int>(-1)
    mk.store(500, ordering: .releasing)
    check("#141 release at a bumped generation: refused", MarkerRelease.apply(mk, releasing: 500, cutGen: gen, issuedGen: 2, inFlight: fl), false)
    check("#141 release at a bumped generation: cut kept", mk.load(ordering: .acquiring), 500)
    check("#141 release at the current generation: cleared", MarkerRelease.apply(mk, releasing: 500, cutGen: gen, issuedGen: 3, inFlight: fl), true)
    check("#141 release ends: nothing left in flight", fl.load(ordering: .acquiring), -1)
    // a pending flush is not replaced by a release
    let cmd = Atomic<Int>(2)
    check("#141 release queued over a flush: refused", MarkerRelease.queue(cmd), false)
    check("#141 release queued over a flush: flush kept", cmd.load(ordering: .acquiring), 2)
    cmd.store(0, ordering: .releasing)
    check("#141 release queued on an idle command", MarkerRelease.queue(cmd), true)
    check("#141 release queued: command is 1", cmd.load(ordering: .acquiring), 1)
}

do {
    // #131 gaps: the DAC's own rate and bit depth decide, not the last value the app stored.
    var rate: Float64? = 44100
    var sets: [Float64] = []
    func ensure(_ target: Float64, force: Bool = false, setOK: Bool = true, settles: Bool = true) -> Bool {
        DACFormatPolicy.ensureNominalRate(target, force: force, current: { rate }, set: { r in sets.append(r); if setOK && settles { rate = r }; return setOK }, sleep: { _ in })
    }
    checkTrue("rate: device already at target needs no set but counts as reached", ensure(44100))
    check("rate: no set sent when already there", sets, [])
    checkTrue("rate: device elsewhere is set and awaited", ensure(96000))
    check("rate: set sent once", sets, [96000])
    sets = []
    checkTrue("rate: force sets again even at the target", ensure(96000, force: true))
    check("rate: forced set sent", sets, [96000])
    sets = []; rate = 44100
    checkTrue("rate: set that never lands is not reached", !ensure(96000, settles: false))
    checkTrue("rate: rejected set is not reached", !ensure(96000, setOK: false))
    rate = nil
    checkTrue("rate: unreadable device is set", { sets = []; _ = ensure(48000); return sets == [48000] }())

    let f16 = makeASBD(rate: 44100, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 4, bitsPerChannel: 16)
    let f24 = makeASBD(rate: 44100, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 6, bitsPerChannel: 24)
    let f24x96 = makeASBD(rate: 96000, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytesPerFrame: 6, bitsPerChannel: 24)
    checkTrue("format: same rate, other bit depth is not settled", !DACFormatPolicy.settled(current: f16, fallbackRate: 44100, target: f24))
    checkTrue("format: same rate and depth is settled", DACFormatPolicy.settled(current: f24, fallbackRate: 44100, target: f24))
    checkTrue("format: other rate is not settled", !DACFormatPolicy.settled(current: f24, fallbackRate: 44100, target: f24x96))
    checkTrue("format: unreadable format falls back to the nominal rate", DACFormatPolicy.settled(current: nil, fallbackRate: 44100, target: f24))
    checkTrue("format: unreadable format and other rate is not settled", !DACFormatPolicy.settled(current: nil, fallbackRate: 96000, target: f24))
    // A nominal-rate-only switch reads back the rate alone: it must not publish a depth the DAC never adopted.
    check("depth: physical format switch publishes the format's depth", DACFormatPolicy.confirmedDepth(physicalFormatSet: true, target: f24), 24)
    check("depth: nominal-only switch publishes no depth", DACFormatPolicy.confirmedDepth(physicalFormatSet: false, target: f24), nil)
}

do {
    // Exact digital silence stays exact zeros with overshoot protection and TPDF dither both on
    OvershootProtection.shared.set(true)
    TPDFDither.shared.set(true)
    defer {
        OvershootProtection.shared.set(false)
        TPDFDither.shared.set(false)
    }
    let frames = 512
    func render<T: FixedWidthInteger>(_ fmt: OutFormat, _ src: [Float], _ type: T.Type, _ count: Int, _ rng: inout UInt32) -> [T] {
        var buf = [T](repeating: 0x55, count: count)
        buf.withUnsafeMutableBytes { raw in
            let b = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            withAudioBufferList([b]) { outs in
                src.withUnsafeBufferPointer { sp in fmt.write(outs, sp.baseAddress!, frames, &rng, scaled: true) }
            }
        }
        return buf
    }
    let fmt16 = OutFormat(isFloat: false, bytes: 2, bits: 16, left: 0, right: 1, streamStart: 0, streamChCount: 2)
    let fmt24 = OutFormat(isFloat: false, bytes: 3, bits: 24, left: 0, right: 1, streamStart: 0, streamChCount: 2)
    var rng: UInt32 = 0x1234_5678

    // negative zero and non-finite samples count as silence too
    for (name, fill) in [("zeros", Float(0)), ("negative zeros", -0.0), ("NaN", .nan), ("infinity", .infinity), ("negative infinity", -.infinity)] {
        let silence = [Float](repeating: fill, count: frames * 2)
        let o16 = render(fmt16, silence, Int16.self, frames * 2, &rng)
        checkTrue("silence: Int16 \(name) stays exact zeros with overshoot + dither", o16.allSatisfy { $0 == 0 })
        let o24 = render(fmt24, silence, UInt8.self, frames * 2 * 3, &rng)
        checkTrue("silence: Int24 \(name) stays exact zeros with overshoot + dither", o24.allSatisfy { $0 == 0 })
    }

    // audio is still attenuated and dithered, including a buffer whose only nonzero sample is the last one
    let dc = [Float](repeating: 0.5, count: frames * 2)
    let o16 = render(fmt16, dc, Int16.self, frames * 2, &rng)
    let target = 0.5 * Double(OvershootProtection.gain) * 32768
    checkTrue("silence: nonzero Int16 is attenuated", o16.allSatisfy { abs(Double($0) - target) <= 1.5 })
    checkTrue("silence: nonzero Int16 is dithered", Set(o16).count > 1)
    var tail = [Float](repeating: 0, count: frames * 2)
    tail[frames * 2 - 1] = 0.5
    let t16 = render(fmt16, tail, Int16.self, frames * 2, &rng)
    checkTrue("silence: one nonzero sample keeps the buffer dithered", t16.dropLast().contains { $0 != 0 })
}

// clock readiness: polls every 10 ms, as waitUntilReady does
do {
    typealias P = ClockReadinessPolicy
    let nominal = 96000.0
    /// The first ready verdict within `seconds` of steady running, and when it came.
    func firstReady(_ seconds: Double, _ actual: (Double) -> Double?) -> (at: Double, reason: P.Reason)? {
        var p = P()
        for i in 0...Int((seconds * 100).rounded()) {
            let t = Double(i) / 100
            if case .ready(let r) = p.evaluate(actual: actual(t), nominal: nominal, steadyFor: t) { return (t, r) }
        }
        return nil
    }
    let none = firstReady(3) { _ in nil }
    check("clock: no measurement is ready at 2 s", none?.at, 2.0)
    check("clock: no measurement reason", none?.reason, .unmeasured)
    let exact = firstReady(3) { _ in nominal }
    check("clock: nominal-only is ready at 2 s", exact?.at, 2.0)
    check("clock: nominal-only reason", exact?.reason, .nominalOnly)
    let good = firstReady(3) { _ in nominal * 1.0002 }
    check("clock: a good measurement is ready at 0.5 s", good?.at, 0.5)
    check("clock: a good measurement reason", good?.reason, .measured(deviationPPM: 200))
    check("clock: in tolerance from 0.7 s settles 0.1 s more", firstReady(3) { $0 < 0.695 ? nominal * 1.02 : nominal * 1.0002 }?.at, 0.8)
    for (name, factor) in [("+6%", 1.06), ("+1%", 1.01)] {
        check("clock: \(name) is never ready in 2 s", firstReady(2) { _ in nominal * factor }?.at, nil)
        check("clock: \(name) is never ready in 5 s", firstReady(5) { _ in nominal * factor }?.at, nil)
    }
    // -6% closing linearly on +200 ppm over 3 s
    let converging = firstReady(6) { t in nominal * (t < 3 ? 0.94 + (0.0602 * t / 3) : 1.0002) }
    checkTrue("clock: a converging clock is ready only once in tolerance", converging.map { $0.at > 2.7 && $0.at < 3.2 } ?? false)
    /// Polls as waitUntilReady does around its deadline: when it became ready and when polling ended.
    func polled(timeout: Double, _ actual: (Double) -> Double) -> (ready: Double?, end: Double) {
        var p = P()
        var i = 0
        while p.keepsPolling(elapsed: Double(i) / 100, timeout: timeout) {
            let t = Double(i) / 100
            if case .ready = p.evaluate(actual: actual(t), nominal: nominal, steadyFor: t) { return (t, t) }
            i += 1
        }
        return (nil, Double(i) / 100)
    }
    check("deadline: in tolerance 50 ms before it still settles", polled(timeout: 8) { $0 < 7.945 ? nominal * 1.02 : nominal * 1.0002 }.ready, 8.05)
    check("deadline: an off-rate clock is not waited for past it", polled(timeout: 8) { _ in nominal * 1.02 }.end, 8.0)
    check("deadline: a clock that leaves tolerance again stops", polled(timeout: 8) { $0 < 7.945 || $0 > 8.015 ? nominal * 1.02 : nominal * 1.0002 }.end, 8.03)
    var p = P()
    _ = p.evaluate(actual: nominal * 1.01, nominal: nominal, steadyFor: 1)
    check("clock: a reading that goes away stays deviant", p.evaluate(actual: nil, nominal: nominal, steadyFor: 5), .deviant(deviationPPM: 10000))

    let off = P.Verdict.deviant(deviationPPM: 10000)
    check("off-rate: steady, not before 12 s", P.continuesOffRate(off, steadyFor: 11.9, elapsed: 11.9, timeout: 12), false)
    check("off-rate: steady, continues at the first 12 s timeout", P.continuesOffRate(off, steadyFor: 11.9, elapsed: 12, timeout: 12), true)
    check("off-rate: a shorter timeout continues at its end", P.continuesOffRate(off, steadyFor: 7, elapsed: 8, timeout: 8), true)
    check("off-rate: in the 90 s wait, continues once steady and 12 s in", P.continuesOffRate(off, steadyFor: 2, elapsed: 12, timeout: 90), true)
    check("off-rate: a DAC that keeps stopping goes on waiting", P.continuesOffRate(off, steadyFor: 1.2, elapsed: 12, timeout: 12), false)
    check("off-rate: waiting is not off-rate", P.continuesOffRate(.waiting, steadyFor: 12, elapsed: 12, timeout: 12), false)
}

// retired IOProcs: nothing else may write while one is left
do {
    typealias R = RetiredIOProcs<Int>
    func removed(_ stop: OSStatus, _ destroy: OSStatus, uid: String, listed: [UInt32]) -> Bool {
        R.isRemoved(stop: stop, destroy: destroy, uid: uid, ourUID: "ours", device: 7, listed: listed)
    }
    check("retire: stopped is removed", removed(noErr, -1, uid: "ours", listed: [7]), true)
    check("retire: destroyed is removed", removed(-1, noErr, uid: "ours", listed: [7]), true)
    check("retire: the id now names another device", removed(-1, -1, uid: "other", listed: [7]), true)
    check("retire: a device that is no longer listed is removed", removed(-1, -1, uid: "", listed: [8]), true)
    check("retire: a failed UID read on a listed device stays", removed(-1, -1, uid: "", listed: [7]), false)
    check("retire: a failed UID read and a failed list read stays", removed(-1, -1, uid: "", listed: []), false)
    check("retire: both failed on our device stays", removed(-1, -1, uid: "ours", listed: [7]), false)
    func stranded(_ current: UInt32, ls: UInt32 = 7, uid: String) -> Bool {
        R.isStranded(current: current, ls: ls, uid: uid, ourUID: "ours")
    }
    check("stranded: the default is on our device", stranded(7, uid: "ours"), true)
    check("stranded: the default is on it and its UID read fails", stranded(7, uid: ""), true)
    check("stranded: the id now names another device", stranded(7, uid: "other"), false)
    check("stranded: the default is elsewhere", stranded(8, uid: "ours"), false)
    check("stranded: no device yet", stranded(0, ls: 0, uid: ""), false)
    var r = R()
    check("retire: a failure is kept", r.retire(1) { _ in false }, false)
    check("retire: a second one joins it", r.retire(2) { $0 == 2 }, false)
    check("retire: only the stuck one is left", r.pending, [1])
    check("retire: the retry clears it", r.retry { _ in true }, true)
    _ = r.retire(3) { _ in false }
    r.clear()
    check("retire: a coreaudiod restart clears", r.isClear, true)
}

// clock steering
check("LSrs: unchanged is not pushed", ClockScalarPolicy.shouldPush(1.0001, current: 1.0001), false)
check("LSrs: under 0.1 ppm is not pushed", ClockScalarPolicy.shouldPush(1.00000005, current: 1), false)
check("LSrs: 0.2 ppm is pushed", ClockScalarPolicy.shouldPush(1.0000002, current: 1), true)
check("stamps: first is not a jump", ClockScalarPolicy.wentBackward(from: nil, to: 0, host: 0), false)
check("stamps: forward or equal is fine", ClockScalarPolicy.wentBackward(from: (100, 100), to: 100, host: 101), false)
check("stamps: sample time back", ClockScalarPolicy.wentBackward(from: (100, 100), to: 99, host: 101), true)
check("stamps: host time back", ClockScalarPolicy.wentBackward(from: (100, 100), to: 101, host: 99), true)

// MARK: - After a teardown: does Music play again?
do {
    // ls = 3, our DAC = 7
    func after(_ def: AudioObjectID, restored: Bool = true, _ owner: pid_t = -1) -> FailedTakeBack {
        FailedTakeBack.afterTeardown(myPID: 100, currentDefault: def, ls: 3, dac: 7, dacRestored: restored, hogOwner: owner)
    }
    check("teardown: the DAC is restored and the default: resume", after(7), .resume)
    check("teardown: another usable default (normal stop, quit): resume", after(9), .resume)
    check("teardown: the DAC left non-mixable is not the default: resume", after(9, restored: false), .resume)
    check("teardown: the DAC left non-mixable is the default: stay paused", after(7, restored: false), .otherOutput)
    check("teardown: the detach moved a default left on the virtual device to free speakers: resume", after(9), .resume)
    check("teardown: the default is still the virtual device: stay paused", after(3), .otherOutput)
    check("teardown: no output left: stay paused", after(0), .otherOutput)
    check("teardown: the default is held by another process: stay paused", after(7, 555), .heldByOther)
    check("teardown: unreadable owner: stay paused", after(7, HogMode.unknown), .otherOutput)
}

// MARK: - Failed take-back: does Music play again?
do {
    func decide(_ def: AudioObjectID, _ dac: AudioObjectID, _ owner: pid_t) -> FailedTakeBack {
        FailedTakeBack.decide(myPID: 100, currentDefault: def, dac: dac, hogOwner: owner)
    }
    check("take-back: DAC free and the default again: resume", decide(7, 7, -1), .resume)
    check("take-back: our own hog is not another's", decide(7, 7, 100), .resume)
    check("take-back: another process holds the DAC: stay paused", decide(7, 7, 200), .heldByOther)
    check("take-back: held, default still on the virtual device", decide(3, 7, 200), .heldByOther)
    check("take-back: held, default moved to the speakers", decide(9, 7, 200), .heldByOther)
    check("take-back: default left on the virtual device", decide(3, 7, -1), .otherOutput)
    check("take-back: default is another output", decide(9, 7, -1), .otherOutput)
    check("take-back: no DAC", decide(0, 0, -1), .otherOutput)
    check("take-back: hog owner unreadable", decide(7, 7, HogMode.unknown), .otherOutput)
}

// MARK: - Music left paused: a later Playing notice, and the "Music paused" notification
do {
    check("left paused: Music is playing: a real Play", PausedPlay.isReal(liveState: "playing"), true)
    check("left paused: Music is paused: a late notice", PausedPlay.isReal(liveState: "paused"), false)
    check("left paused: Music is stopped: a late notice", PausedPlay.isReal(liveState: "stopped"), false)
    check("left paused: state unreadable: take back, don't let it play elsewhere", PausedPlay.isReal(liveState: nil), true)
    var notice = NoticeAttempt()
    let first = notice.current
    check("notice: the attempt that raised it is current", notice.isCurrent(first), true)
    notice.invalidate()
    check("notice: stale after recovery", notice.isCurrent(first), false)
    check("notice: the next attempt's is current", notice.isCurrent(notice.current), true)
}

// MARK: - DACs a teardown could not restore

do {
    typealias Record = UnrestoredDACs.Record
    let prior = makeASBD(rate: 96000, flags: kAudioFormatFlagIsSignedInteger, bytesPerFrame: 8, bitsPerChannel: 24)
    let a = Record(uid: "a", startChannel: 2, prior: UnrestoredDACs.Format(prior))
    check("unrestored: the format survives a save", try? JSONDecoder().decode(Record.self, from: JSONEncoder().encode(a)), a)
    check("unrestored: the format reads back", a.prior?.description.mSampleRate, 96000)
    var list = UnrestoredDACs.noted([], uid: "a", failed: a, reads: { _ in false })
    check("unrestored: recorded", list, [a])
    // a second teardown has nothing left to restore, and the device still reads wrong
    list = UnrestoredDACs.noted(list, uid: "a", failed: nil, reads: { _ in false })
    check("unrestored: survives a second teardown", list, [a])
    check("unrestored: the first format is kept",
          UnrestoredDACs.noted(list, uid: "a", failed: Record(uid: "a", startChannel: 2), reads: { _ in false }), [a])
    check("unrestored: another stream is recorded too",
          UnrestoredDACs.noted(list, uid: "a", failed: Record(uid: "a", startChannel: 0), reads: { _ in false }).count, 2)
    check("unrestored: another DAC's teardown keeps it", UnrestoredDACs.noted(list, uid: "b", failed: nil, reads: { _ in true }), [a])
    check("unrestored: cleared once it reads right", UnrestoredDACs.noted(list, uid: "a", failed: nil, reads: { _ in true }), [])
    check("unrestored: no UID, no record", UnrestoredDACs.noted([], uid: "", failed: a, reads: { _ in false }), [])

    let uids: [AudioObjectID: String] = [5: "", 7: "a", 8: "c"]
    func lookup(_ uid: String, _ listed: [AudioObjectID]) -> UnrestoredDACs.Lookup {
        UnrestoredDACs.lookup(uid: uid, listed: listed, uidOf: { uids[$0]! })
    }
    check("saved device: found by UID", lookup("a", [5, 7]), .found(7))
    check("saved device: an empty UID matches nothing", lookup("", [5, 7]), .unknown)
    check("saved device: absent from a readable list", lookup("b", [7, 8]), .absent)
    check("saved device: a failed device list proves nothing", lookup("a", []), .unknown)
    check("saved device: a failed UID read proves nothing", lookup("b", [5, 7]), .unknown)

    func repair(owner: pid_t, released: pid_t = -1, mixable: OSStatus = noErr, record: Record = a,
                found: UnrestoredDACs.Lookup = .found(7), streams: [AudioStreamID] = [20, 21],
                starts: [AudioStreamID: UInt32] = [20: 1, 21: 3])
        -> (left: [Record], writes: [AudioStreamID]) {
        var live = owner, writes: [AudioStreamID] = []
        let left = UnrestoredDACs.repair([record], myPID: 100, lookup: { _ in found }, hogOwner: { _ in live },
                                         releaseHog: { _ in live = released; return noErr }, streams: { _ in streams },
                                         startingChannel: { starts[$0] ?? 0 },
                                         setMixable: { s, _ in writes.append(s); return mixable })
        return (left, writes)
    }
    check("repair: free DAC made mixable and dropped", repair(owner: -1).left, [])
    check("repair: only the recorded stream is written", repair(owner: -1).writes, [21])
    check("repair: our own hog released first", repair(owner: 100).left, [])
    check("repair: held by another waits", repair(owner: 555).left, [a])
    check("repair: held by another is not written", repair(owner: 555).writes, [])
    check("repair: unreadable owner waits", repair(owner: HogMode.unknown).left, [a])
    check("repair: hog that stays waits", repair(owner: 100, released: 100).left, [a])
    check("repair: a failed write is retried", repair(owner: -1, mixable: -50).left, [a])
    check("repair: a DAC that is gone is dropped", repair(owner: -1, found: .absent).left, [])
    check("repair: a failed lookup waits", repair(owner: -1, found: .unknown).left, [a])
    check("repair: a failed stream read waits", repair(owner: -1, streams: []).left, [a])
    check("repair: the stream is matched by channel, not position", repair(owner: -1, streams: [21, 20]).writes, [21])
    check("repair: no stream at the channel waits", repair(owner: -1, streams: [20]).left, [a])
    check("repair: no stream at the channel writes nothing", repair(owner: -1, streams: [20]).writes, [])
    check("repair: failed channel reads wait", repair(owner: -1, starts: [:]).left, [a])
    check("repair: failed channel reads write nothing", repair(owner: -1, starts: [:]).writes, [])
    check("channel: the read at the stop", UnrestoredDACs.channel(now: 3, atSetUp: 1), 2)
    check("channel: else the read at set-up", UnrestoredDACs.channel(now: 0, atSetUp: 3), 2)
    check("channel: both reads failed is unknown", UnrestoredDACs.channel(now: 0, atSetUp: 0), -1)
    let unread = Record(uid: "a", startChannel: -1)
    check("repair: unknown channel writes a sole stream", repair(owner: -1, record: unread, streams: [21]).writes, [21])
    check("repair: unknown channel writes nothing among several", repair(owner: -1, record: unread).writes, [])
    check("repair: unknown channel among several waits", repair(owner: -1, record: unread).left, [unread])
    let hogOnly = Record(uid: "a", startChannel: nil)
    check("repair: a hog alone writes no format", repair(owner: 100, record: hogOnly).writes, [])
    check("repair: a hog alone is cleared", repair(owner: 100, record: hogOnly).left, [])

    func avoid(restored: Bool = false, target: AudioObjectID, other: AudioObjectID? = 9) -> AudioObjectID? {
        OutputRecovery.avoiding(dac: 7, dacUID: "a", dacRestored: restored, target: target,
                                uidOf: { [7: "a", 11: "a", 4: "d"][$0] ?? "" }, other: { _ in other })
    }
    check("default: keeps off the unrestored DAC", avoid(target: 7), 9)
    check("default: keeps off it under a new object id", avoid(target: 11), 9)
    check("default: the DAC when there is nothing else", avoid(target: 7, other: nil), 7)
    check("default: a restored DAC", avoid(restored: true, target: 7), 7)
    check("default: the user's other output stays", avoid(target: 4), 4)
    check("teardown: no resume after keeping off the DAC",
          FailedTakeBack.afterTeardown(myPID: 100, currentDefault: 9, ls: 3, dac: 7, dacRestored: false, avoidedDAC: true, hogOwner: -1), .otherOutput)
}

// MARK: - Set-up isolates Music around the attach

do {
    func run(_ results: [Bool]) -> (ok: Bool, order: [String]) {
        var left = results, order: [String] = []
        let ok = MusicIsolation.attachIsolated(isolate: { order.append("isolate"); return left.removeFirst() }, attach: { order.append("attach") })
        return (ok, order)
    }
    check("isolation: before and after the attach", run([true, true]).order, ["isolate", "attach", "isolate"])
    check("isolation: no attach when it fails first", run([false]).order, ["isolate"])
    check("isolation: lost at the attach fails set-up", run([true, false]).ok, false)
}

// MARK: - Play while set-up waits for a held DAC, and a default output that does not move

do {
    check("waiting: held DAC, Music playing: paused", WaitingPlay.decide(dacHeld: true, liveState: "playing"), .pause)
    check("waiting: held DAC, unreadable state: paused", WaitingPlay.decide(dacHeld: true, liveState: nil), .pause)
    check("waiting: late notice, Music already paused: ignored", WaitingPlay.decide(dacHeld: true, liveState: "paused"), .ignore)
    check("waiting: DAC free again: set up now", WaitingPlay.decide(dacHeld: false, liveState: "playing"), .setUpNow)

    var current = AudioObjectID(3), sets = 0, drop = 1
    func set(_ d: AudioObjectID) -> OSStatus { sets += 1; if sets > drop { current = d }; return noErr }
    check("default: first set ignored: asked again", OutputRecovery.confirmedDefault(7, set: set, read: { current }, wait: {}), noErr)
    check("default: first set ignored: moved", current, 7)
    current = 3; sets = 0; drop = 100
    let res = OutputRecovery.recover(myPID: 100, currentDefault: 3, dac: 7, hogOwner: { -1 }, releaseHog: { noErr }, setMixable: { noErr },
                                     setDefault: { OutputRecovery.confirmedDefault($0, set: set, read: { current }, wait: {}) })
    check("default: never moves: recovery keeps its marker", res.shouldClearOwnsOutput, false)
    check("default: a refused set is returned", OutputRecovery.confirmedDefault(7, set: { _ in -1 }, read: { 3 }, wait: {}), -1)
}

// MARK: - Recovery off the main thread, and "Music paused" only for a pause that took

do {
    var order: [String] = [], workOnMain = true, thenOnMain = false, done = false
    let gate = DispatchSemaphore(value: 0)
    OutputRecovery.offMain({ workOnMain = Thread.isMainThread; gate.wait(); order.append("recover") },
                           then: { thenOnMain = Thread.isMainThread; order.append("start"); done = true })
    order.append("returned") // the caller is not held while the work waits
    gate.signal()
    let end = Date().addingTimeInterval(5)
    while !done && Date() < end { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    check("recovery: runs off the main thread", workOnMain, false)
    check("recovery: continues on the main thread", thenOnMain, true)
    check("recovery: caller returns, renderer starts after it", order, ["returned", "recover", "start"])

    var told = 0
    check("waiting: pause not confirmed: send again", WaitingPlay.tellIfPaused(false, tell: { told += 1 }), false)
    check("waiting: pause not confirmed: no notice", told, 0)
    check("waiting: pause confirmed", WaitingPlay.tellIfPaused(true, tell: { told += 1 }), true)
    check("waiting: pause confirmed: one notice", told, 1)
}

// MARK: - Quit and driver requests while the output recovery runs

do {
    var recovered = false
    OutputRecovery.offMain({ Thread.sleep(forTimeInterval: 0.2); recovered = true }, then: {})
    OutputRecovery.waitForPending()
    check("recovery: quit waits for the one in flight", recovered, true)

    var ran: [String] = []
    var requests = AfterRecovery()
    check("request: nothing runs: not held", requests.hold { ran.append("x") }, false)
    requests.begin()
    check("request: during recovery: held", requests.hold { ran.append("install") }, true)
    _ = requests.hold { ran.append("remove") }
    requests.end()?()
    check("request: the latest runs after it", ran, ["remove"])
    check("request: nothing left", requests.end() == nil, true)
    check("request: not held afterwards", requests.hold {}, false)
}

// MARK: - A Playing notice and sleep: no take-back between willSleep and didWake
do {
    func decide(_ asleep: Bool, _ held: Bool, _ live: String?, ours: Bool = false) -> HeldPlay {
        HeldPlay.decide(asleep: asleep, heldForSleep: held, pausedByEngine: ours, liveState: live)
    }
    check("sleep: a Playing notice while asleep takes nothing back", decide(true, false, "playing"), .hold)
    check("sleep: a held notice stays held while asleep", decide(true, true, "paused"), .hold)
    check("sleep: after wake Music plays: take the DAC back", decide(false, true, "playing"), .take)
    check("sleep: after wake Music is paused: the held notice is old", decide(false, true, "paused"), .drop)
    check("sleep: after wake Music is stopped: the held notice is old", decide(false, true, "stopped"), .drop)
    check("sleep: after wake the state is unreadable: take back", decide(false, true, nil), .take)
    check("sleep: awake, a new Playing notice takes back", decide(false, false, "paused"), .take)
    // sleep arrived mid take-back: Music is paused by the engine, so that pause is not the listener's
    check("sleep: held after our own pause: take back at the wake", decide(false, true, "paused", ours: true), .take)
    check("sleep: our own pause, still asleep: hold", decide(true, true, "paused", ours: true), .hold)
    // willSleep and didWake both passed before the engine read the notice
    check("sleep: a notice from before the wake crossed a sleep", HeldPlay.crossedSleep(noticeAt: 5, lastWakeAt: 9), true)
    check("sleep: a notice after the wake did not", HeldPlay.crossedSleep(noticeAt: 12, lastWakeAt: 9), false)
    check("sleep: no wake yet in this run", HeldPlay.crossedSleep(noticeAt: 5, lastWakeAt: nil as Int?), false)

    check("sleep: asleep now", SleepCross.happened(asleep: true, sleeps: 1, atStart: 1), true)
    check("sleep: a whole sleep and wake during a switch", SleepCross.happened(asleep: false, sleeps: 2, atStart: 1), true)
    check("sleep: none during the switch", SleepCross.happened(asleep: false, sleeps: 1, atStart: 1), false)

    func played(afterAbandoned wasPlaying: Bool?, playing: Bool = false, live: String?) -> Bool {
        var p = SleepPause()
        if let w = wasPlaying { p.abandoned(wasPlaying: w) }
        return p.playAfterSetUp(playing: playing, liveState: live)
    }
    check("sleep: a set-up sleep stopped plays Music after the wake", played(afterAbandoned: true, live: "paused"), true)
    check("sleep: not when Music was stopped since", played(afterAbandoned: true, live: "stopped"), false)
    check("sleep: not when Music quit since", played(afterAbandoned: true, live: nil), false)
    check("sleep: not when Music wasn't playing before", played(afterAbandoned: false, live: "paused"), false)
    check("sleep: an ordinary set-up leaves a paused Music", played(afterAbandoned: nil, live: "paused"), false)
    var once = SleepPause()
    once.abandoned(wasPlaying: true)
    _ = once.playAfterSetUp(playing: false, liveState: "paused")
    check("sleep: the pause is owed once", once.playAfterSetUp(playing: false, liveState: "paused"), false)
}

// MARK: - Software volume gain

do {
    let v = SoftwareVolume()
    func gain(_ g: Float, muted: Bool = false) -> Float { v.set(gain: g, muted: muted); return v.effectiveGain }
    check("software gain: at the threshold is unity", gain(0.999), 1)
    check("software gain: just above is unity", gain(0.9995), 1)
    check("software gain: just below is applied", gain(0.9989), 0.9989)
    check("software gain: muted", gain(1, muted: true), 0)
}

// MARK: - Volume keys on a DAC with no volume control

do {
    var l = FixedOutputLevels()
    check("fixed output: Music stays at full level", l.moved(to: 0.5, software: false, idle: false), 1)
    check("fixed output: idle, the keys set the other apps' level", l.moved(to: 0.5, software: false, idle: true), 0.5)
    check("fixed output: the take-back puts Music back at full level", l.level(software: false, idle: false), 1)
    _ = l.moved(to: 0.8, software: false, idle: false)
    check("fixed output: the next idle has its level again", l.level(software: false, idle: true), 0.5)
    check("fixed output: Software volume on, Music follows the keys", l.moved(to: 0.75, software: true, idle: false), 0.75)
    check("fixed output: and idle keeps that level", l.level(software: true, idle: true), 0.75)
    check("fixed output: a key press while idle carries to Music", l.moved(to: 0.25, software: true, idle: true), 0.25)
    check("fixed output: Music at the level set while idle", l.level(software: true, idle: false), 0.25)
    check("fixed output: Software volume off again, full level", l.moved(to: 0.25, software: false, idle: false), 1)
    check("fixed output: a saved level out of range is clamped", FixedOutputLevels(idle: 3).level(software: false, idle: true), 1)
}

if failed > 0 { print("\(failed) failed"); exit(1) }
print("all passed")
