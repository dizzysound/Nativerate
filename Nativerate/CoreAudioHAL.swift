//
//  CoreAudioHAL.swift
//  Nativerate
//
//  Thin, Swift-6-Sendable native Core Audio HAL wrapper replacing SimplyCoreAudio.
//  Provides safe AudioObject property access, HAL device snapshots, serial-queue
//  property observation delivering onto the main thread, and Apple Silicon
//  kAudioDevicePropertyIOThreadOSWorkgroup helpers.
//

import CoreAudio
import CoreAudioTypes
import Foundation
import os

/// Immutable value snapshot of an audio device's identity, safe to pass across actor/thread boundaries.
struct HALAudioDevice: Identifiable, Hashable, Sendable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let transportType: UInt32

    static func lookup(id: AudioObjectID) -> HALAudioDevice? {
        guard id != kAudioObjectUnknown else { return nil }
        let uid = CA.string(id, kAudioDevicePropertyDeviceUID)
        let name = CA.string(id, kAudioObjectPropertyName)
        guard !uid.isEmpty || !name.isEmpty else { return nil }
        return HALAudioDevice(
            id: id,
            uid: uid,
            name: name.isEmpty ? uid : name,
            transportType: CA.transport(id)
        )
    }

    static func allOutputDevices() -> [HALAudioDevice] {
        CA.devices().compactMap { id -> HALAudioDevice? in
            guard CA.hasOutput(id) else { return nil }
            return lookup(id: id)
        }
    }

    static func defaultOutputDevice() -> HALAudioDevice? {
        lookup(id: CA.defaultOutput())
    }

    var nominalSampleRate: Float64? { CA.nominalSampleRate(id) }
    var nominalSampleRates: [Float64] { CA.nominalRates(id) }
    var outputStreams: [AudioStreamID] { CA.streams(id, kAudioObjectPropertyScopeOutput) }

    var preferredOutputStream: AudioStreamID? {
        CA.selectPreferredOutputStream(id)?.stream ?? outputStreams.first
    }

    @discardableResult
    func setNominalSampleRate(_ hz: Float64) -> Bool {
        CA.setNominal(id, hz) == noErr
    }

    func availablePhysicalFormats(on stream: AudioStreamID? = nil) -> [AudioStreamRangedDescription] {
        guard let target = stream ?? preferredOutputStream else { return [] }
        return CA.availablePhysicalFormats(target)
    }

    func physicalFormat(on stream: AudioStreamID? = nil) -> AudioStreamBasicDescription? {
        guard let target = stream ?? preferredOutputStream else { return nil }
        return CA.physicalFormat(target)
    }

    @discardableResult
    func setPhysicalFormat(_ format: AudioStreamBasicDescription, on stream: AudioStreamID? = nil) -> OSStatus {
        guard let target = stream ?? preferredOutputStream else { return kAudioHardwareBadObjectError }
        return CA.setPhysicalFormat(target, format)
    }
}

/// Thread-safe, low-level Core Audio HAL helpers used by both standard mode and Exclusive Mode.
enum CA {
    static func addr(
        _ s: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: element)
    }

    static func array<T>(_ obj: AudioObjectID, _ a: AudioObjectPropertyAddress, _: T.Type) -> [T] {
        guard obj != kAudioObjectUnknown else { return [] }
        let stride = MemoryLayout<T>.stride
        guard stride > 0 else { return [] }
        var a = a
        var z: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &z) == noErr, z >= UInt32(stride) else { return [] }
        let n = Int(z) / stride
        guard n > 0 else { return [] }
        let p = UnsafeMutablePointer<T>.allocate(capacity: n)
        defer { p.deallocate() }
        var actualBytes = UInt32(n * stride)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &actualBytes, p) == noErr else { return [] }
        let actualCount = min(n, Int(actualBytes) / stride)
        guard actualCount > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: actualCount))
    }

    static func string(_ obj: AudioObjectID, _ s: AudioObjectPropertySelector) -> String {
        guard obj != kAudioObjectUnknown else { return "" }
        var a = addr(s)
        var v: Unmanaged<CFString>?
        var z = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &z, &v) == noErr else { return "" }
        return (v?.takeRetainedValue() as String?) ?? ""
    }

    static func devices() -> [AudioObjectID] {
        array(AudioObjectID(kAudioObjectSystemObject), addr(kAudioHardwarePropertyDevices), AudioObjectID.self)
    }

    static func streams(_ d: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [AudioStreamID] {
        array(d, addr(kAudioDevicePropertyStreams, scope), AudioStreamID.self)
    }

    static func hasOutput(_ d: AudioObjectID) -> Bool {
        !streams(d, kAudioObjectPropertyScopeOutput).isEmpty
    }

    static func transport(_ d: AudioObjectID) -> UInt32 {
        var t = UInt32(0)
        var a = addr(kAudioDevicePropertyTransportType)
        var z = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(d, &a, 0, nil, &z, &t)
        return t
    }

    static func defaultOutput() -> AudioObjectID {
        var d = AudioObjectID(0)
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        var z = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &z, &d)
        return d
    }

    static func setDefaultOutput(_ d: AudioObjectID) -> OSStatus {
        var d = d
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &d)
    }

    /// The alert-sound device.
    static func systemOutput() -> AudioObjectID {
        var d = AudioObjectID(0)
        var a = addr(kAudioHardwarePropertyDefaultSystemOutputDevice)
        var z = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &z, &d)
        return d
    }

    static func setSystemOutput(_ d: AudioObjectID) -> OSStatus {
        var d = d
        var a = addr(kAudioHardwarePropertyDefaultSystemOutputDevice)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &d)
    }

    /// A stream's channel count (its virtual format).
    static func channels(_ s: AudioStreamID) -> UInt32 {
        var f = AudioStreamBasicDescription()
        var z = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var a = addr(kAudioStreamPropertyVirtualFormat)
        return AudioObjectGetPropertyData(s, &a, 0, nil, &z, &f) == noErr ? f.mChannelsPerFrame : 0
    }

    static func nominalSampleRate(_ d: AudioObjectID) -> Float64? {
        guard d != kAudioObjectUnknown else { return nil }
        var a = addr(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &rate) == noErr, rate.isFinite, rate > 0 else { return nil }
        return rate
    }

    static func nominal(_ d: AudioObjectID) -> Float64 {
        nominalSampleRate(d) ?? 0
    }

    static func actualSampleRate(_ d: AudioObjectID) -> Float64? {
        guard d != kAudioObjectUnknown else { return nil }
        var a = addr(kAudioDevicePropertyActualSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &rate) == noErr, rate.isFinite, rate > 0 else { return nil }
        return rate
    }

    static func isRunning(_ d: AudioObjectID) -> Bool {
        uint32(d, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) != 0
    }

    static func isAlive(_ d: AudioObjectID) -> Bool {
        uint32(d, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal) != 0
    }

    static func uint32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
        var v = UInt32(0)
        var a = addr(sel, scope)
        var z = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &z, &v) == noErr ? v : 0
    }

    /// What an app playing to `d` assumes of it: latency + safety offset + stream latency + buffer (frames).
    static func presentationFrames(_ d: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        let st = streams(d, scope).first.map { uint32($0, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) } ?? 0
        return Int(
            uint32(d, kAudioDevicePropertyLatency, scope)
                + uint32(d, kAudioDevicePropertySafetyOffset, scope)
                + st
                + uint32(d, kAudioDevicePropertyBufferFrameSize, scope)
        )
    }

    static func setNominal(_ d: AudioObjectID, _ hz: Float64) -> OSStatus {
        var r = hz
        var a = addr(kAudioDevicePropertyNominalSampleRate)
        return AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
    }

    static func nominalRates(_ d: AudioObjectID) -> [Float64] {
        array(d, addr(kAudioDevicePropertyAvailableNominalSampleRates), AudioValueRange.self).map(\.mMinimum)
    }

    static func hogOwner(_ d: AudioObjectID) -> pid_t {
        var h = pid_t(-1)
        var a = addr(kAudioDevicePropertyHogMode)
        var z = UInt32(MemoryLayout<pid_t>.size)
        let st = AudioObjectGetPropertyData(d, &a, 0, nil, &z, &h)
        return HogMode.owner(status: st, value: h)
    }

    static func hogStatus(_ d: AudioObjectID) -> HogMode.Status {
        var h = pid_t(-1)
        var a = addr(kAudioDevicePropertyHogMode)
        var z = UInt32(MemoryLayout<pid_t>.size)
        let st = AudioObjectGetPropertyData(d, &a, 0, nil, &z, &h)
        return HogMode.status(status: st, value: h)
    }

    /// Takes the hog only when the DAC reads as free: setting the property while this process already
    /// holds it releases it. `after` is read back from the device.
    static func acquireHog(_ d: AudioObjectID, pid: pid_t) -> (status: OSStatus, after: HogMode.Status) {
        let before = hogStatus(d)
        guard before == .free else { return (noErr, before) }
        var me = pid
        var a = addr(kAudioDevicePropertyHogMode)
        let st = AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<pid_t>.size), &me)
        return (st, hogStatus(d))
    }

    static func releaseHog(_ d: AudioObjectID) -> OSStatus {
        var none = pid_t(-1)
        var a = addr(kAudioDevicePropertyHogMode)
        return AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<pid_t>.size), &none)
    }

    /// Selects the output stream owning `kAudioDevicePropertyPreferredChannelsForStereo`.
    static func selectPreferredOutputStream(_ d: AudioObjectID) -> DACStreamSelection.SelectedStream? {
        let outStreams = streams(d, kAudioObjectPropertyScopeOutput)
        guard !outStreams.isEmpty else { return nil }
        let infos: [DACStreamSelection.StreamInfo] = outStreams.map { s in
            let start = uint32(s, kAudioStreamPropertyStartingChannel, kAudioObjectPropertyScopeGlobal)
            let vch = channels(s)
            let ch = vch > 0 ? vch : physicalAndVirtual(s).0.mChannelsPerFrame
            return DACStreamSelection.StreamInfo(id: s, startingChannel: start, channelCount: ch)
        }
        var pref = [UInt32](repeating: 0, count: 2)
        var a = addr(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput)
        var z = UInt32(MemoryLayout<UInt32>.size * 2)
        let stereo: (UInt32, UInt32)? = AudioObjectGetPropertyData(d, &a, 0, nil, &z, &pref) == noErr && pref[0] >= 1 && pref[1] >= 1
            ? (pref[0], pref[1])
            : nil
        return DACStreamSelection.select(streams: infos, preferredStereo: stereo)
    }

    /// Some process (Music, stepped aside) still has IO running on the device.
    static func runningSomewhere(_ d: AudioObjectID) -> Bool {
        var v = UInt32(0)
        var a = addr(kAudioDevicePropertyDeviceIsRunningSomewhere)
        var z = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(d, &a, 0, nil, &z, &v) == noErr && v != 0
    }

    static func availablePhysicalFormats(_ s: AudioStreamID) -> [AudioStreamRangedDescription] {
        array(s, addr(kAudioStreamPropertyAvailablePhysicalFormats), AudioStreamRangedDescription.self)
    }

    static func physicalFormat(_ s: AudioStreamID) -> AudioStreamBasicDescription? {
        guard s != kAudioObjectUnknown else { return nil }
        var f = AudioStreamBasicDescription()
        var z = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var a = addr(kAudioStreamPropertyPhysicalFormat)
        guard AudioObjectGetPropertyData(s, &a, 0, nil, &z, &f) == noErr else { return nil }
        return f
    }

    static func setPhysicalFormat(_ s: AudioStreamID, _ format: AudioStreamBasicDescription) -> OSStatus {
        guard s != kAudioObjectUnknown else { return kAudioHardwareBadObjectError }
        var f = format
        var a = addr(kAudioStreamPropertyPhysicalFormat)
        return AudioObjectSetPropertyData(s, &a, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &f)
    }

    static func fmt(_ f: AudioStreamBasicDescription) -> String {
        "\(f.mSampleRate) Hz \(f.mChannelsPerFrame) ch \(f.mBitsPerChannel) bit flags \(f.mFormatFlags)"
    }

    static func formats(_ s: AudioStreamID) -> String {
        let (pf, vf) = physicalAndVirtual(s)
        return "phys \(fmt(pf)) / virt \(fmt(vf))"
    }

    static func physicalAndVirtual(_ s: AudioStreamID) -> (AudioStreamBasicDescription, AudioStreamBasicDescription) {
        var pf = AudioStreamBasicDescription()
        var vf = AudioStreamBasicDescription()
        var z = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var a = addr(kAudioStreamPropertyPhysicalFormat)
        AudioObjectGetPropertyData(s, &a, 0, nil, &z, &pf)
        a = addr(kAudioStreamPropertyVirtualFormat)
        z = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioObjectGetPropertyData(s, &a, 0, nil, &z, &vf)
        return (pf, vf)
    }

    static func same(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        DACFormatPolicy.same(a, b)
    }

    /// Gives one stream a mixable format again; does nothing to a stream that is mixable. The
    /// formats tried, in order, are `DACFormatPolicy.mixableCandidates`.
    static func setStreamMixable(_ s: AudioStreamID, preferredFormat: AudioStreamBasicDescription? = nil) -> OSStatus {
        var f = AudioStreamBasicDescription()
        var z = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var a = addr(kAudioStreamPropertyPhysicalFormat)
        let gst = AudioObjectGetPropertyData(s, &a, 0, nil, &z, &f)
        guard gst == noErr else { return gst }
        guard f.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 else { return noErr }
        var st = OSStatus(kAudioHardwareUnsupportedOperationError)
        for var candidate in DACFormatPolicy.mixableCandidates(for: f, preferred: preferredFormat, available: availablePhysicalFormats(s)) {
            st = AudioObjectSetPropertyData(s, &a, 0, nil, z, &candidate)
            if st == noErr { break }
        }
        return st
    }

    /// Every output stream of `d`, for crash recovery, which does not know the stream that was changed.
    static func setMixable(_ d: AudioObjectID) -> OSStatus {
        let outStreams = streams(d, kAudioObjectPropertyScopeOutput)
        guard !outStreams.isEmpty else { return -1 }
        var firstErr: OSStatus = noErr
        for s in outStreams {
            let st = setStreamMixable(s)
            if st != noErr, firstErr == noErr { firstErr = st }
        }
        return firstErr
    }

    static func setCFNumber(_ d: AudioObjectID, _ sel: AudioObjectPropertySelector, _ n: NSNumber) -> OSStatus {
        var a = addr(sel)
        let num: CFNumber = n
        var ref = Unmanaged.passUnretained(num)
        return withExtendedLifetime(num) {
            AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<Unmanaged<CFNumber>>.size), &ref)
        }
    }

    /// Reads a CFNumber custom property back; nil if the read fails or the value isn't a number.
    static func cfNumberInt32(_ d: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Int32? {
        var a = addr(sel)
        var v: Unmanaged<CFPropertyList>?
        var z = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &z, &v) == noErr, let n = v?.takeRetainedValue() as? NSNumber else { return nil }
        return n.int32Value
    }

    /// The plug-in's custom properties take a CFPropertyListRef.
    static func setScalar(_ d: AudioObjectID, _ s: Double, _ sel: AudioObjectPropertySelector) -> OSStatus {
        setCFNumber(d, sel, s as NSNumber)
    }

    /// Turns a scope's streams off for one IOProc (so it isn't a client of them).
    static func streamUsageOff(_ dev: AudioObjectID, _ proc: AudioDeviceIOProcID, _ scope: AudioObjectPropertyScope) -> OSStatus {
        var a = addr(kAudioDevicePropertyIOProcStreamUsage, scope)
        var z: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &z) == noErr, z > 0 else { return -1 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(z), alignment: 8)
        defer { raw.deallocate() }
        let u = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        u.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        var st = AudioObjectGetPropertyData(dev, &a, 0, nil, &z, raw)
        guard st == noErr else { return st }
        let flags = (raw + MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!).assumingMemoryBound(to: UInt32.self)
        for i in 0..<Int(u.pointee.mNumberStreams) { flags[i] = 0 }
        st = AudioObjectSetPropertyData(dev, &a, 0, nil, z, raw)
        return st
    }

    // MARK: - Apple Silicon Real-Time Audio Workgroups

    /// Queries the Core Audio device's primary IO thread `os_workgroup_t` (`kAudioDevicePropertyIOThreadOSWorkgroup`).
    /// Core Audio returns a +1 retained `os_workgroup_t` object, transferred to ARC via `takeRetainedValue()`.
    static func ioThreadWorkgroup(_ d: AudioObjectID) -> os_workgroup_t? {
        guard d != kAudioObjectUnknown else { return nil }
        var a = addr(kAudioDevicePropertyIOThreadOSWorkgroup)
        guard AudioObjectHasProperty(d, &a) else { return nil }
        var wg: Unmanaged<os_workgroup_t>?
        var z = UInt32(MemoryLayout<Unmanaged<os_workgroup_t>?>.size)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &z, &wg) == noErr else { return nil }
        return wg?.takeRetainedValue()
    }

    /// Runs `body` on the current auxiliary audio thread while joined to `workgroup` via `os_workgroup_join` /
    /// `os_workgroup_leave`. Never call this from inside Core Audio's own primary IOProc (which is already a
    /// member of its device's workgroup) or from non-real-time control threads.
    static func withJoinedWorkgroup<R>(_ workgroup: os_workgroup_t, _ body: () -> R) -> R {
        guard !workgroup.isCancelled else { return body() }
        var token = __os_workgroup_join_token_s()
        let joined = __os_workgroup_join(workgroup, &token) == 0
        defer {
            if joined {
                __os_workgroup_leave(workgroup, &token)
            }
        }
        return body()
    }
}

/// Observes Core Audio system device-list and default-output changes on a dedicated serial queue and
/// delivers immutable `HALAudioDevice` snapshots to the main thread (zero off-main `@Published` races).
final class CoreAudioDeviceObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Nativerate.coreAudioHALObserver", qos: .userInitiated)
    private let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var serviceRestartListener: AudioObjectPropertyListenerBlock?
    private let lock = NSLock()
    private var stopped = false

    init(
        onDevicesChanged: @escaping @Sendable ([HALAudioDevice]) -> Void,
        onDefaultOutputChanged: @escaping @Sendable (HALAudioDevice?) -> Void
    ) {
        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.isStopped else { return }
            let snapshot = HALAudioDevice.allOutputDevices()
            DispatchQueue.main.async { onDevicesChanged(snapshot) }
        }
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.isStopped else { return }
            let snapshot = HALAudioDevice.defaultOutputDevice()
            DispatchQueue.main.async { onDefaultOutputChanged(snapshot) }
        }
        let restartBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.isStopped else { return }
            let devices = HALAudioDevice.allOutputDevices()
            let def = HALAudioDevice.defaultOutputDevice()
            DispatchQueue.main.async {
                onDevicesChanged(devices)
                onDefaultOutputChanged(def)
            }
        }

        devicesListener = devBlock
        defaultOutputListener = defBlock
        serviceRestartListener = restartBlock

        var devAddr = CA.addr(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(systemObject, &devAddr, queue, devBlock)

        var defAddr = CA.addr(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(systemObject, &defAddr, queue, defBlock)

        var restartAddr = CA.addr(kAudioHardwarePropertyServiceRestarted)
        AudioObjectAddPropertyListenerBlock(systemObject, &restartAddr, queue, restartBlock)
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let dBlock = devicesListener; devicesListener = nil
        let oBlock = defaultOutputListener; defaultOutputListener = nil
        let rBlock = serviceRestartListener; serviceRestartListener = nil
        lock.unlock()

        if let dBlock {
            var a = CA.addr(kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(systemObject, &a, queue, dBlock)
        }
        if let oBlock {
            var a = CA.addr(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(systemObject, &a, queue, oBlock)
        }
        if let rBlock {
            var a = CA.addr(kAudioHardwarePropertyServiceRestarted)
            AudioObjectRemovePropertyListenerBlock(systemObject, &a, queue, rBlock)
        }
    }

    deinit {
        stop()
    }
}
