//
//  MusicAppleEvents.swift
//  Nativerate
//
//  Direct, thread-safe, kernel-timed AppleEvents to com.apple.Music via CoreServices
//  `AESendMessage`. Eliminates both in-process `NSAppleScript` thread-safety crashes
//  and per-query `/usr/bin/osascript` subprocess fork/compile overhead.
//

import AppKit
import CoreServices
import Foundation

enum MusicAppleEvents {
    static let musicBundleID = "com.apple.Music"

    // Music.app sdef FourCC codes (verified against /System/Applications/Music.app sdef).
    static let suiteMusic: AEEventClass = fourCC("hook")
    static let eventPlay: AEEventID = fourCC("Play")
    static let eventPause: AEEventID = fourCC("Paus")

    static let propPlayerState: OSType = fourCC("pPlS")
    static let propPlayerPosition: OSType = fourCC("pPos")
    static let propSoundVolume: OSType = fourCC("pVol")
    static let propEQEnabled: OSType = fourCC("pEQ ")
    static let propCurrentTrack: OSType = fourCC("pTrk")

    static let propName: OSType = fourCC("pnam")
    static let propSampleRate: OSType = fourCC("pSRt")
    static let propDuration: OSType = fourCC("pDur")
    static let propPersistentID: OSType = fourCC("pPIS")
    static let propKind: OSType = fourCC("pKnd")
    static let propCloudStatus: OSType = fourCC("pClS")
    static let propClass: OSType = fourCC("pcls")
    static let propLocation: OSType = fourCC("pLoc")

    static let classFileTrack: OSType = fourCC("cFlT")
    static let missingValueCode: OSType = fourCC("msng")

    // Player state enum codes (ePlS)
    static let stateStopped: OSType = fourCC("kPSS")
    static let statePlaying: OSType = fourCC("kPSP")
    static let statePaused: OSType = fourCC("kPSp")
    static let stateFastForwarding: OSType = fourCC("kPSF")
    static let stateRewinding: OSType = fourCC("kPSR")

    // Cloud status enum codes (eClS)
    static let cloudUnknown: OSType = fourCC("kUnk")
    static let cloudPurchased: OSType = fourCC("kPur")
    static let cloudMatched: OSType = fourCC("kMat")
    static let cloudUploaded: OSType = fourCC("kUpl")
    static let cloudIneligible: OSType = fourCC("kRej")
    static let cloudRemoved: OSType = fourCC("kRem")
    static let cloudError: OSType = fourCC("kErr")
    static let cloudDuplicate: OSType = fourCC("kDup")
    static let cloudSubscription: OSType = fourCC("kSub")
    static let cloudPrerelease: OSType = fourCC("kPrR")
    static let cloudNoLongerAvailable: OSType = fourCC("kRev")
    static let cloudNotUploaded: OSType = fourCC("kUpP")

    /// Encodes a 4-character ASCII string into a big-endian `OSType`.
    static func fourCC(_ s: String) -> OSType {
        let bytes = Array(s.utf8)
        precondition(bytes.count == 4, "FourCC must be 4 ASCII bytes: \(s)")
        return (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
    }

    static func decodePlayerState(_ code: OSType) -> String? {
        switch code {
        case stateStopped: return "stopped"
        case statePlaying: return "playing"
        case statePaused: return "paused"
        case stateFastForwarding: return "fast forwarding"
        case stateRewinding: return "rewinding"
        default: return nil
        }
    }

    static func decodeCloudStatus(_ code: OSType) -> String {
        switch code {
        case cloudUnknown: return "unknown"
        case cloudPurchased: return "purchased"
        case cloudMatched: return "matched"
        case cloudUploaded: return "uploaded"
        case cloudIneligible: return "ineligible"
        case cloudRemoved: return "removed"
        case cloudError: return "error"
        case cloudDuplicate: return "duplicate"
        case cloudSubscription: return "subscription"
        case cloudPrerelease: return "prerelease"
        case cloudNoLongerAvailable: return "no longer available"
        case cloudNotUploaded: return "not uploaded"
        default: return ""
        }
    }

    static var isMusicRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleID).isEmpty
    }

    enum Result<Value> {
        case success(Value)
        case missingValue
        case failed(OSStatus)
    }

    // MARK: - High-level Music commands & queries

    @discardableResult
    static func play(timeout: TimeInterval = 2.0) -> Bool {
        sendCommand(suiteMusic, eventPlay, timeout: timeout) == noErr
    }

    @discardableResult
    static func pause(timeout: TimeInterval = 2.0) -> Bool {
        pauseStatus(timeout: timeout) == noErr
    }

    /// The pause command's AppleEvent status (noErr, a timeout, procNotFound, or Music's own error), so a pause
    /// Music did not act on can be told from one it never got (#123).
    static func pauseStatus(timeout: TimeInterval = 2.0) -> OSStatus {
        sendCommand(suiteMusic, eventPause, timeout: timeout)
    }

    static func playerState(timeout: TimeInterval = 2.0) -> String? {
        guard case .success(let code) = getAppEnum(propPlayerState, timeout: timeout) else { return nil }
        return decodePlayerState(code)
    }

    static func playerPosition(timeout: TimeInterval = 2.0) -> Double? {
        guard case .success(let pos) = getAppDouble(propPlayerPosition, timeout: timeout), pos.isFinite else { return nil }
        return pos
    }

    @discardableResult
    static func setPlayerPosition(_ seconds: Double, timeout: TimeInterval = 2.0) -> Bool {
        guard seconds.isFinite else { return false }
        var val = max(0, seconds)
        var dataDesc = AEDesc()
        guard AECreateDesc(DescType(typeIEEE64BitFloatingPoint), &val, MemoryLayout<Double>.size, &dataDesc) == noErr else { return false }
        defer { AEDisposeDesc(&dataDesc) }
        return setAppProperty(propPlayerPosition, value: &dataDesc, timeout: timeout) == noErr
    }

    static func soundVolume(timeout: TimeInterval = 2.0) -> Int? {
        guard case .success(let vol) = getAppInt(propSoundVolume, timeout: timeout) else { return nil }
        return vol
    }

    @discardableResult
    static func setSoundVolume(_ volume: Int, timeout: TimeInterval = 2.0) -> Bool {
        var val = Int32(max(0, min(100, volume)))
        var dataDesc = AEDesc()
        guard AECreateDesc(DescType(typeSInt32), &val, MemoryLayout<Int32>.size, &dataDesc) == noErr else { return false }
        defer { AEDisposeDesc(&dataDesc) }
        return setAppProperty(propSoundVolume, value: &dataDesc, timeout: timeout) == noErr
    }

    static func eqEnabled(timeout: TimeInterval = 2.0) -> Bool? {
        guard case .success(let on) = getAppBool(propEQEnabled, timeout: timeout) else { return nil }
        return on
    }

    static func currentTrackName(timeout: TimeInterval = 2.0) -> String? {
        guard case .success(let s) = getTrackString(propName, timeout: timeout) else { return nil }
        return s
    }

    static func currentTrackSampleRate(timeout: TimeInterval = 2.0) -> Double? {
        switch getTrackDouble(propSampleRate, timeout: timeout) {
        case .success(let hz) where hz.isFinite && hz > 0: return hz
        default: return nil
        }
    }

    static func currentTrackDuration(timeout: TimeInterval = 2.0) -> Double? {
        switch getTrackDouble(propDuration, timeout: timeout) {
        case .success(let dur) where dur.isFinite && dur >= 0: return dur
        default: return nil
        }
    }

    static func currentTrackPersistentID(timeout: TimeInterval = 2.0) -> String? {
        guard case .success(let s) = getTrackString(propPersistentID, timeout: timeout) else { return nil }
        return s
    }

    static func currentTrackKind(timeout: TimeInterval = 2.0) -> String? {
        guard case .success(let s) = getTrackString(propKind, timeout: timeout) else { return nil }
        return s
    }

    static func currentTrackCloudStatus(timeout: TimeInterval = 2.0) -> String? {
        guard case .success(let code) = getTrackEnum(propCloudStatus, timeout: timeout) else { return nil }
        return decodeCloudStatus(code)
    }

    static func currentTrackClass(timeout: TimeInterval = 2.0) -> OSType? {
        guard case .success(let code) = getTrackType(propClass, timeout: timeout) else { return nil }
        return code
    }

    static func currentTrackLocationPath(timeout: TimeInterval = 2.0) -> String? {
        guard case .success(let path) = getTrackFilePath(propLocation, timeout: timeout) else { return nil }
        return path
    }

    // MARK: - Low-level AppleEvent plumbing

    private static func timeoutTicks(_ seconds: TimeInterval) -> Int {
        // AppleEvent ticks are 1/60 s; enforce a sane positive kernel timeout.
        max(60, Int((seconds * 60.0).rounded()))
    }

    private static func makeTarget() -> AEAddressDesc? {
        guard isMusicRunning else { return nil }
        var target = AEAddressDesc()
        let st = musicBundleID.withCString { cstr in
            AECreateDesc(DescType(typeApplicationBundleID), cstr, strlen(cstr), &target)
        }
        guard st == noErr else { return nil }
        return target
    }

    private static func makePropertySpecifier(property: OSType, container: inout AEDesc) -> AEDesc? {
        var code = property
        var keyData = AEDesc()
        guard AECreateDesc(DescType(typeType), &code, MemoryLayout<OSType>.size, &keyData) == noErr else { return nil }
        defer { AEDisposeDesc(&keyData) }
        var objSpec = AEDesc()
        guard CreateObjSpecifier(DescType(cProperty), &container, DescType(formPropertyID), &keyData, false, &objSpec) == noErr else {
            return nil
        }
        return objSpec
    }

    private static func makeAppPropertySpecifier(_ property: OSType) -> AEDesc? {
        var nullDesc = AEDesc()
        guard AECreateDesc(DescType(typeNull), nil, 0, &nullDesc) == noErr else { return nil }
        defer { AEDisposeDesc(&nullDesc) }
        return makePropertySpecifier(property: property, container: &nullDesc)
    }

    private static func makeCurrentTrackPropertySpecifier(_ property: OSType) -> AEDesc? {
        guard var trackSpec = makeAppPropertySpecifier(propCurrentTrack) else { return nil }
        defer { AEDisposeDesc(&trackSpec) }
        return makePropertySpecifier(property: property, container: &trackSpec)
    }

    private static func send(_ event: inout AppleEvent, timeout: TimeInterval) -> (OSStatus, AppleEvent) {
        var reply = AppleEvent()
        let mode = AESendMode(kAEWaitReply | kAENeverInteract)
        let st = AESendMessage(&event, &reply, mode, timeoutTicks(timeout))
        guard st == noErr else {
            AEDisposeDesc(&reply)
            return (st, AppleEvent())
        }
        // Check reply error number if present.
        var errNum: OSStatus = noErr
        var errDesc = AEDesc()
        if AEGetParamDesc(&reply, AEKeyword(keyErrorNumber), DescType(typeSInt32), &errDesc) == noErr {
            defer { AEDisposeDesc(&errDesc) }
            if AEGetDescData(&errDesc, &errNum, MemoryLayout<OSStatus>.size) == noErr, errNum != noErr {
                AEDisposeDesc(&reply)
                return (errNum, AppleEvent())
            }
        }
        return (noErr, reply)
    }

    private static func sendCommand(_ eventClass: AEEventClass, _ eventID: AEEventID, timeout: TimeInterval) -> OSStatus {
        guard var target = makeTarget() else { return OSStatus(procNotFound) }
        defer { AEDisposeDesc(&target) }
        var event = AppleEvent()
        let createSt = AECreateAppleEvent(
            eventClass,
            eventID,
            &target,
            AEReturnID(kAutoGenerateReturnID),
            AETransactionID(kAnyTransactionID),
            &event
        )
        guard createSt == noErr else { return OSStatus(createSt) }
        defer { AEDisposeDesc(&event) }
        var (st, reply) = send(&event, timeout: timeout)
        AEDisposeDesc(&reply)
        return st
    }

    private static func getProperty(specifier: inout AEDesc, timeout: TimeInterval) -> (OSStatus, AEDesc) {
        guard var target = makeTarget() else { return (OSStatus(procNotFound), AEDesc()) }
        defer { AEDisposeDesc(&target) }
        var event = AppleEvent()
        let createSt = AECreateAppleEvent(
            AEEventClass(kAECoreSuite),
            AEEventID(kAEGetData),
            &target,
            AEReturnID(kAutoGenerateReturnID),
            AETransactionID(kAnyTransactionID),
            &event
        )
        guard createSt == noErr else { return (OSStatus(createSt), AEDesc()) }
        defer { AEDisposeDesc(&event) }
        let putSt = AEPutParamDesc(&event, AEKeyword(keyDirectObject), &specifier)
        guard putSt == noErr else { return (OSStatus(putSt), AEDesc()) }
        var (st, reply) = send(&event, timeout: timeout)
        defer { AEDisposeDesc(&reply) }
        guard st == noErr else { return (st, AEDesc()) }
        var direct = AEDesc()
        let getSt = AEGetParamDesc(&reply, AEKeyword(keyDirectObject), DescType(typeWildCard), &direct)
        guard getSt == noErr else { return (OSStatus(getSt), AEDesc()) }
        return (noErr, direct)
    }

    private static func setAppProperty(_ property: OSType, value: inout AEDesc, timeout: TimeInterval) -> OSStatus {
        guard var target = makeTarget() else { return OSStatus(procNotFound) }
        defer { AEDisposeDesc(&target) }
        guard var spec = makeAppPropertySpecifier(property) else { return OSStatus(paramErr) }
        defer { AEDisposeDesc(&spec) }
        var event = AppleEvent()
        let createSt = AECreateAppleEvent(
            AEEventClass(kAECoreSuite),
            AEEventID(kAESetData),
            &target,
            AEReturnID(kAutoGenerateReturnID),
            AETransactionID(kAnyTransactionID),
            &event
        )
        guard createSt == noErr else { return OSStatus(createSt) }
        defer { AEDisposeDesc(&event) }
        guard AEPutParamDesc(&event, AEKeyword(keyDirectObject), &spec) == noErr,
              AEPutParamDesc(&event, AEKeyword(keyAEData), &value) == noErr else {
            return OSStatus(paramErr)
        }
        var (st, reply) = send(&event, timeout: timeout)
        AEDisposeDesc(&reply)
        return st
    }

    // MARK: - Descriptor decoding helpers

    private static func isMissingValue(_ desc: inout AEDesc) -> Bool {
        if desc.descriptorType == DescType(typeNull) { return true }
        if desc.descriptorType == DescType(typeType), AEGetDescDataSize(&desc) == MemoryLayout<OSType>.size {
            var code: OSType = 0
            if AEGetDescData(&desc, &code, MemoryLayout<OSType>.size) == noErr, code == missingValueCode {
                return true
            }
        }
        return false
    }

    private static func decodeOSType(_ desc: inout AEDesc, coerceTo targetType: DescType) -> Result<OSType> {
        if isMissingValue(&desc) { return .missingValue }
        var coerced = AEDesc()
        let st = AECoerceDesc(&desc, targetType, &coerced)
        guard st == noErr else { return .failed(OSStatus(st)) }
        defer { AEDisposeDesc(&coerced) }
        var code: OSType = 0
        guard AEGetDescData(&coerced, &code, MemoryLayout<OSType>.size) == noErr else { return .failed(OSStatus(errAECoercionFail)) }
        return .success(code)
    }

    private static func decodeInt(_ desc: inout AEDesc) -> Result<Int> {
        if isMissingValue(&desc) { return .missingValue }
        var coerced = AEDesc()
        let st = AECoerceDesc(&desc, DescType(typeSInt32), &coerced)
        guard st == noErr else { return .failed(OSStatus(st)) }
        defer { AEDisposeDesc(&coerced) }
        var val: Int32 = 0
        guard AEGetDescData(&coerced, &val, MemoryLayout<Int32>.size) == noErr else { return .failed(OSStatus(errAECoercionFail)) }
        return .success(Int(val))
    }

    private static func decodeDouble(_ desc: inout AEDesc) -> Result<Double> {
        if isMissingValue(&desc) { return .missingValue }
        var coerced = AEDesc()
        let st = AECoerceDesc(&desc, DescType(typeIEEE64BitFloatingPoint), &coerced)
        guard st == noErr else { return .failed(OSStatus(st)) }
        defer { AEDisposeDesc(&coerced) }
        var val: Double = 0
        guard AEGetDescData(&coerced, &val, MemoryLayout<Double>.size) == noErr else { return .failed(OSStatus(errAECoercionFail)) }
        return .success(val)
    }

    private static func decodeBool(_ desc: inout AEDesc) -> Result<Bool> {
        if isMissingValue(&desc) { return .missingValue }
        if desc.descriptorType == DescType(typeTrue) { return .success(true) }
        if desc.descriptorType == DescType(typeFalse) { return .success(false) }
        var coerced = AEDesc()
        let st = AECoerceDesc(&desc, DescType(typeBoolean), &coerced)
        guard st == noErr else { return .failed(OSStatus(st)) }
        defer { AEDisposeDesc(&coerced) }
        var val: UInt8 = 0
        guard AEGetDescData(&coerced, &val, MemoryLayout<UInt8>.size) == noErr else { return .failed(OSStatus(errAECoercionFail)) }
        return .success(val != 0)
    }

    private static func decodeString(_ desc: inout AEDesc) -> Result<String> {
        if isMissingValue(&desc) { return .missingValue }
        var coerced = AEDesc()
        let st = AECoerceDesc(&desc, DescType(typeUTF8Text), &coerced)
        guard st == noErr else { return .failed(OSStatus(st)) }
        defer { AEDisposeDesc(&coerced) }
        let size = AEGetDescDataSize(&coerced)
        guard size >= 0 else { return .failed(OSStatus(errAECoercionFail)) }
        if size == 0 { return .success("") }
        var buf = Data(count: size)
        let readSt = buf.withUnsafeMutableBytes { raw in
            AEGetDescData(&coerced, raw.baseAddress, size)
        }
        guard readSt == noErr else { return .failed(OSStatus(readSt)) }
        return .success(String(decoding: buf, as: UTF8.self))
    }

    private static func decodeFilePath(_ desc: inout AEDesc) -> Result<String> {
        if isMissingValue(&desc) { return .missingValue }
        var coerced = AEDesc()
        let st = AECoerceDesc(&desc, DescType(typeFileURL), &coerced)
        guard st == noErr else { return .failed(OSStatus(st)) }
        defer { AEDisposeDesc(&coerced) }
        let size = AEGetDescDataSize(&coerced)
        guard size > 0 else { return .missingValue }
        var buf = Data(count: size)
        let readSt = buf.withUnsafeMutableBytes { raw in
            AEGetDescData(&coerced, raw.baseAddress, size)
        }
        guard readSt == noErr else { return .failed(OSStatus(readSt)) }
        let urlStr = String(decoding: buf, as: UTF8.self)
        guard let url = URL(string: urlStr), url.isFileURL else { return .failed(OSStatus(errAECoercionFail)) }
        return .success(url.path)
    }

    // MARK: - Typed property fetch wrappers

    private static func getAppEnum(_ prop: OSType, timeout: TimeInterval) -> Result<OSType> {
        guard var spec = makeAppPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeOSType(&desc, coerceTo: DescType(typeEnumerated))
    }

    private static func getAppInt(_ prop: OSType, timeout: TimeInterval) -> Result<Int> {
        guard var spec = makeAppPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeInt(&desc)
    }

    private static func getAppDouble(_ prop: OSType, timeout: TimeInterval) -> Result<Double> {
        guard var spec = makeAppPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeDouble(&desc)
    }

    private static func getAppBool(_ prop: OSType, timeout: TimeInterval) -> Result<Bool> {
        guard var spec = makeAppPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeBool(&desc)
    }

    private static func getTrackString(_ prop: OSType, timeout: TimeInterval) -> Result<String> {
        guard var spec = makeCurrentTrackPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeString(&desc)
    }

    private static func getTrackDouble(_ prop: OSType, timeout: TimeInterval) -> Result<Double> {
        guard var spec = makeCurrentTrackPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeDouble(&desc)
    }

    private static func getTrackEnum(_ prop: OSType, timeout: TimeInterval) -> Result<OSType> {
        guard var spec = makeCurrentTrackPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeOSType(&desc, coerceTo: DescType(typeEnumerated))
    }

    private static func getTrackType(_ prop: OSType, timeout: TimeInterval) -> Result<OSType> {
        guard var spec = makeCurrentTrackPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeOSType(&desc, coerceTo: DescType(typeType))
    }

    private static func getTrackFilePath(_ prop: OSType, timeout: TimeInterval) -> Result<String> {
        guard var spec = makeCurrentTrackPropertySpecifier(prop) else { return .failed(OSStatus(paramErr)) }
        defer { AEDisposeDesc(&spec) }
        var (st, desc) = getProperty(specifier: &spec, timeout: timeout)
        defer { AEDisposeDesc(&desc) }
        guard st == noErr else { return .failed(st) }
        return decodeFilePath(&desc)
    }
}

/// Typed Music controller backed by direct timed AppleEvents (`MusicAppleEvents`).
/// Thread-safe, zero subprocess forks, sub-millisecond latency, and kernel-enforced timeouts.
final class RendererScripts {
    private let timeout: TimeInterval
    init(timeout: TimeInterval = 2.0) { self.timeout = timeout }

    func pause() -> Bool {
        MusicAppleEvents.pause(timeout: timeout)
    }

    /// The pause command's AppleEvent status (#123).
    func pauseStatus() -> OSStatus {
        MusicAppleEvents.pauseStatus(timeout: timeout)
    }

    /// Pauses Music unless it is paused or stopped; returns the state it had just before the pause
    /// (nil if Music isn't running or didn't respond within the kernel timeout).
    func pauseIfPlaying() -> String? {
        pauseIfPlayingStatus().prior
    }

    /// As `pauseIfPlaying`, with the pause command's AppleEvent status (nil: no pause was sent).
    func pauseIfPlayingStatus() -> (prior: String?, status: OSStatus?) {
        guard let state = MusicAppleEvents.playerState(timeout: timeout) else { return (nil, nil) }
        guard StallPolicy.ListenerWatch.wasPlaying(state) else { return (state, nil) }
        return (state, MusicAppleEvents.pauseStatus(timeout: timeout))
    }

    func play() -> Bool {
        MusicAppleEvents.play(timeout: timeout)
    }

    func position() -> Double? {
        MusicAppleEvents.playerPosition(timeout: timeout)
    }

    func remaining() -> Double? {
        guard let dur = MusicAppleEvents.currentTrackDuration(timeout: timeout),
              let pos = MusicAppleEvents.playerPosition(timeout: timeout) else { return nil }
        return dur - pos
    }

    func volume() -> Int? {
        MusicAppleEvents.soundVolume(timeout: timeout)
    }

    func playerState() -> String? {
        MusicAppleEvents.playerState(timeout: timeout)
    }

    func eqEnabled() -> Bool? {
        MusicAppleEvents.eqEnabled(timeout: timeout)
    }

    /// The current track's name and sample rate as Music reports them (rate nil when missing/unavailable).
    func trackRate() -> (name: String, rate: Double?)? {
        guard let name = MusicAppleEvents.currentTrackName(timeout: timeout) else { return nil }
        let rate = MusicAppleEvents.currentTrackSampleRate(timeout: timeout)
        return (name, rate)
    }

    /// The current track's name, kind ("AAC audio file", "Apple Lossless audio file", ...), cloud status
    /// ("uploaded", "matched", "subscription", ... or "" when none), whether it's a file on disk,
    /// and its POSIX file path when local.
    func trackSource() -> (name: String, kind: String, cloud: String, localFile: Bool, filePath: String?)? {
        guard let name = MusicAppleEvents.currentTrackName(timeout: timeout) else { return nil }
        let kind = MusicAppleEvents.currentTrackKind(timeout: timeout) ?? ""
        let cloud = MusicAppleEvents.currentTrackCloudStatus(timeout: timeout) ?? ""
        let isFileTrack = MusicAppleEvents.currentTrackClass(timeout: timeout) == MusicAppleEvents.classFileTrack
        let path = isFileTrack ? MusicAppleEvents.currentTrackLocationPath(timeout: timeout) : nil
        let localFile = isFileTrack && path != nil && !(path?.isEmpty ?? true)
        return (name, kind, cloud, localFile, localFile ? path : nil)
    }

    func setVolume(_ v: Int) -> Bool {
        MusicAppleEvents.setSoundVolume(v, timeout: timeout)
    }

    func setPosition(_ p: Double) -> Bool {
        MusicAppleEvents.setPlayerPosition(p, timeout: timeout)
    }
}
