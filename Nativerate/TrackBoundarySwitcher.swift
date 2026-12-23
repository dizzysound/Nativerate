//
//  TrackBoundarySwitcher.swift
//  Nativerate
//
//  Opt-in "Pause While Switching": when Music starts a local track that needs a different
//  device format, pause Music, switch the device, wait until the device is running steadily
//  at the new rate, add the chosen gap, then restart the track from 0:00. Music stays paused
//  if the device never gets there, rather than playing through a rate change.
//
//  Music's com.apple.Music.playerInfo notification arrives the moment a track starts, but it
//  carries no file location, so a fraction of a second of the new track still plays at the
//  old rate before the pause.
//

import AudioToolbox
import Combine
import CoreAudio
import Foundation

class TrackBoundarySwitcher {

    static let readyTimeout: TimeInterval = 8

    enum TrackKind {
        case unknown, local, notLocal
    }

    /// What the switcher found for Music's current track. In pause mode the regular detection path
    /// reads this instead of asking Music itself: its timer asked ~29 times per track change, and
    /// Music answers Apple events on the same thread as its playback controls.
    static var currentTrackKind: TrackKind {
        lock.lock(); defer { lock.unlock() }
        return _currentTrackKind
    }
    private static var _currentTrackKind = TrackKind.unknown
    private static let lock = NSLock()
    private static func setCurrentTrackKind(_ kind: TrackKind) {
        lock.lock(); _currentTrackKind = kind; lock.unlock()
    }

    /// Tracks our own pause so the user's actions during the wait cancel the resume.
    private enum Wait {
        case idle
        case pausing(Int64) // pause sent; Music may still repeat the track's "Playing" notification
        case paused(Int64) // Music confirmed; any "Playing" from here on is the user
        case cancelled
    }
    private var wait = Wait.idle // guarded by waitLock
    private let waitLock = NSLock()
    private func setWait(_ new: Wait) {
        waitLock.lock(); wait = new; waitLock.unlock()
    }
    private var isCancelled: Bool {
        waitLock.lock(); defer { waitLock.unlock() }
        if case .cancelled = wait { return true }
        return false
    }

    private unowned let outputDevices: OutputDevices
    // Own queue: the regular detection path's AppleScript calls can block for seconds while Music is busy.
    private let queue = DispatchQueue(label: "trackBoundaryQueue", qos: .userInitiated)
    private var observer: NSObjectProtocol?
    private var toggleCancellable: AnyCancellable?
    private var lastPersistentID: Int64? // main thread only
    private let latestLock = NSLock()
    private var latestGeneration = 0
    private var latestPersistentID: Int64?
    private var pendingKeepAlive: SilentOutput? // queue only
    // Compiled once and only used on `queue`: compiling on every track change delayed the pause.
    private let scripts = MusicPlayer.CompiledScripts()

    private func isSuperseded(_ gen: Int?) -> Bool {
        guard let gen else { return false }
        latestLock.lock(); defer { latestLock.unlock() }
        return latestGeneration != gen
    }

    init(outputDevices: OutputDevices) {
        self.outputDevices = outputDevices
        observer = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] note in
            self?.playerInfoDidChange(note.userInfo ?? [:])
        }
        // currentTrackKind is only maintained while the toggle is on, and a track already playing
        // sends no notification. So whenever the toggle turns on (including at launch), look up the
        // current track and switch it without pausing.
        toggleCancellable = Defaults.shared.$userPreferPauseWhileSwitching
            .removeDuplicates()
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard !Defaults.preferRendererEngine else { return }
                Self.setCurrentTrackKind(.unknown)
                self?.queue.async {
                    guard !Defaults.preferRendererEngine else { return }
                    self?.switchCurrentTrack(pauseMusic: false, persistentID: nil, received: .now, generation: nil)
                }
            }
    }

    deinit {
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    private func playerInfoDidChange(_ info: [AnyHashable : Any]) {
        let state = info["Player State"] as? String
        let persistentID = (info["PersistentID"] as? NSNumber)?.int64Value
        noteUserAction(state: state, persistentID: persistentID)

        guard state == "Playing" else { return }
        guard let persistentID else {
            // Apple Music streams that aren't in the library (stations, Browse) have no PersistentID.
            // Local files are always library tracks, so this is a stream: leave it to the regular path.
            if lastPersistentID != nil || Self.currentTrackKind != .notLocal {
                print("[TrackBoundary] stream without PersistentID; leaving it to the regular path")
            }
            lastPersistentID = nil
            Self.setCurrentTrackKind(.notLocal)
            return
        }
        // the notification repeats for the same track, and fires again when we resume
        guard persistentID != lastPersistentID else { return }
        lastPersistentID = persistentID
        // RendererEngine does its own pause-while-switching when it is on
        guard Defaults.shared.userPreferPauseWhileSwitching, !Defaults.shared.userPreferRendererEngine else { return }
        // until the switcher has asked Music, keep the regular path away from this track
        Self.setCurrentTrackKind(.unknown)

        latestLock.lock()
        latestGeneration += 1
        let gen = latestGeneration
        latestPersistentID = persistentID
        latestLock.unlock()

        let received = MonotonicInstant.now
        queue.async { [weak self] in
            self?.switchCurrentTrack(pauseMusic: true, persistentID: MusicPlayer.hexPersistentID(persistentID), received: received, generation: gen)
        }
    }

    private func noteUserAction(state: String?, persistentID: Int64?) {
        waitLock.lock(); defer { waitLock.unlock() }
        switch wait {
        case .pausing(let id) where state == "Paused" && persistentID == id:
            wait = .paused(id)
        case .pausing(let id) where state == "Playing" && persistentID != id:
            // the user moved to another track before Music confirmed our pause
            wait = .cancelled
        case .paused where state == "Playing":
            // the user pressed play or moved to another track while we waited
            wait = .cancelled
        default:
            break
        }
    }

    private func switchCurrentTrack(pauseMusic: Bool, persistentID: String?, received: MonotonicInstant, generation: Int?) {
        guard !Defaults.preferRendererEngine, !isSuperseded(generation), !SwitchGate.isBlocked else { return }
        // Stop any previous switch's keepAlive before starting a new switch (never stacked on `queue`).
        pendingKeepAlive?.stop()
        pendingKeepAlive = nil

        let lookup = lookupCurrentTrack()
        guard !isSuperseded(generation) else { return }
        switch lookup {
        case .local: Self.setCurrentTrackKind(.local)
        case .notLocal: Self.setCurrentTrackKind(.notLocal)
        case .unknown: Self.setCurrentTrackKind(.unknown)
        }
        guard case .local(let stats) = lookup,
              let device = outputDevices.activeOutputDevice,
              let format = outputDevices.suitableFormat(for: stats, device: device) else { return }

        let checkBitDepth = Defaults.preferBitDepthDetection
        if DeviceFormat.matches(device.id, format: format, checkBitDepth: checkBitDepth) {
            // Output already runs at the chosen rate: refresh the label for this track without switching.
            outputDevices.publishResampled(source: Float64(stats.sampleRate), output: format.mSampleRate)
            return
        }

        guard pauseMusic, let persistentID else {
            outputDevices.applySerialized(format, device: device, force: true)
            return
        }

        guard !isSuperseded(generation), let signedID = MusicPlayer.signedPersistentID(persistentID) else { return }
        setWait(.pausing(signedID))
        defer { setWait(.idle) }
        let pausedAt = MonotonicInstant.now
        let firstStatus = scripts.pauseStatus()
        guard firstStatus == noErr else {
            print("[TrackBoundary] could not pause Music (AppleEvent status \(firstStatus)); switching during playback")
            outputDevices.applySerialized(format, device: device, force: true)
            return
        }
        // #123: Music can ignore a pause sent right after Playing and still return noErr. Confirm it;
        // when Music still plays, a switch made under a playing Music would make restartIfPaused abort the rewind.
        let confirmation = StallPolicy.PauseConfirmation.confirm(
            firstStatus: firstStatus, sentAt: pausedAt,
            now: { MonotonicInstant.now },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            state: { MusicAppleEvents.playerState() },
            // No retry: a pause carries no track id, so a resend could stop the next track. An unconfirmed pause
            // falls back to switching during playback below.
            maxSends: 1,
            resend: { self.scripts.pauseStatus() },
            cancelled: { self.isCancelled || self.isSuperseded(generation) || Defaults.preferRendererEngine })
        if confirmation.cancelled {
            print("[TrackBoundary] user took over or superseded while confirming the pause; not switching")
            return
        }
        if confirmation.sends > 1 || !confirmation.paused {
            print("[TrackBoundary] pause \(confirmation.paused ? "confirmed" : "NOT confirmed: Music still playing"); sent \(confirmation.sends) time(s), AppleEvent status \(confirmation.statuses.map { String($0) }.joined(separator: ", "))")
        }
        guard confirmation.paused else {
            print("[TrackBoundary] Music did not pause; switching during playback")
            outputDevices.applySerialized(format, device: device, force: true)
            return
        }
        print("[TrackBoundary] paused \(persistentID) \(Self.ms(since: received)) after track start, switching to \(format.mSampleRate) Hz / \(format.mBitsPerChannel) bit")

        // With Music paused nothing runs the device, and only a running device reports its clock.
        let keepAlive = SilentOutput(device: device.id)
        outputDevices.applySerialized(format, device: device, force: true)

        let cancelledCheck: () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.isCancelled || self.isSuperseded(generation) || Defaults.preferRendererEngine
        }

        let switched = MonotonicInstant.now
        let ready: Bool
        if let keepAlive {
            ready = DeviceFormat.waitUntilReady(device.id, format: format, checkBitDepth: checkBitDepth,
                                                cancelled: cancelledCheck,
                                                stalled: { keepAlive.restart() })
        } else {
            // e.g. another app has the device in hog mode: nothing runs it while Music is paused, so it
            // can never report running. Fall back to the format change plus the gap.
            print("[TrackBoundary] no silent output; waiting for the format change only")
            ready = DeviceFormat.waitUntilFormatMatches(device.id, format: format, checkBitDepth: checkBitDepth,
                                                        cancelled: cancelledCheck)
        }
        if cancelledCheck() {
            print("[TrackBoundary] user took over or superseded while waiting; not resuming")
            keepAlive?.stop()
            return
        }
        guard ready else {
            print("[TrackBoundary] device not ready within \(Self.readyTimeout)s; leaving Music paused")
            keepAlive?.stop()
            return
        }
        let gap = Defaults.switchGapValue
        print("[TrackBoundary] device ready \(Self.ms(since: switched)) after switching; \(gap.rawValue) gap \(Int(gap.extraWait * 1000)) ms")
        let gapEnd = MonotonicInstant.now.addingTimeInterval(gap.extraWait)
        while MonotonicInstant.now < gapEnd, !cancelledCheck() {
            Thread.sleep(forTimeInterval: 0.01)
        }

        // Single atomic AppleScript checks paused + persistentID and restarts if unchanged (no TOCTOU race).
        if !cancelledCheck(), MusicPlayer.restartIfPaused(on: persistentID) {
            print("[TrackBoundary] resumed \(Self.ms(since: received)) after track start")
        }
        // Keep the device running briefly off the serial switching queue so it doesn't stall queued switches.
        if let keepAlive {
            pendingKeepAlive = keepAlive
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                keepAlive.stop()
            }
        }
    }

    /// Music's own sample rate for the current local track is one round trip and no file I/O.
    /// The file header is only read when bit depth matters.
    private func lookupCurrentTrack() -> LocalTrack.Lookup {
        if Defaults.preferBitDepthDetection {
            return LocalTrack.lookupCurrent(attempts: 5)
        }
        return scripts.lookupLocalTrack(attempts: 5)
    }

    private static func ms(since instant: MonotonicInstant) -> String {
        String(format: "%.0f ms", MonotonicInstant.now.timeIntervalSince(instant) * 1000)
    }
}

enum DeviceFormat {

    static func nominalSampleRate(_ device: AudioObjectID) -> Float64? {
        CA.nominalSampleRate(device)
    }

    static func physicalFormat(_ device: AudioObjectID) -> AudioStreamBasicDescription? {
        guard let stream = CA.selectPreferredOutputStream(device)?.stream ?? CA.streams(device, kAudioObjectPropertyScopeOutput).first else {
            return nil
        }
        return CA.physicalFormat(stream)
    }

    /// Both the device's nominal rate and its output stream's physical format report the target.
    static func matches(_ device: AudioObjectID, format: AudioStreamBasicDescription, checkBitDepth: Bool) -> Bool {
        guard nominalSampleRate(device) == format.mSampleRate,
              let physical = physicalFormat(device),
              physical.mSampleRate == format.mSampleRate else { return false }
        if !checkBitDepth { return true }
        if format.mFormatID != 0 && format.mBytesPerFrame != 0 {
            return DACFormatPolicy.same(physical, format)
        }
        return physical.mBitsPerChannel == format.mBitsPerChannel
    }

    static func isRunning(_ device: AudioObjectID) -> Bool {
        CA.isRunning(device)
    }

    /// The HAL's measurement of the device clock; only meaningful while the device runs.
    static func actualSampleRate(_ device: AudioObjectID) -> Float64? {
        CA.actualSampleRate(device)
    }

    // Measured on a Neumann MT 48 (track-boundary-switch/log.md in the private Nativerate-research repo): nominal rate and physical
    // format change ~60 ms after the switch, but the device stops, restarts (sometimes several
    // times) 1.1-1.7 s later, and the measured clock can start 6% off and converge over seconds.
    static let stallAfter: TimeInterval = 2.5
    static let stallStopped: TimeInterval = 0.25
    static let stallRestartInterval: TimeInterval = 1.5

    static func waitUntilFormatMatches(_ device: AudioObjectID, format: AudioStreamBasicDescription, checkBitDepth: Bool,
                                       timeout: TimeInterval = TrackBoundarySwitcher.readyTimeout,
                                       cancelled: () -> Bool = { false }) -> Bool {
        let deadline = MonotonicInstant.now.addingTimeInterval(timeout)
        while MonotonicInstant.now < deadline, !cancelled() {
            if matches(device, format: format, checkBitDepth: checkBitDepth) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    private static func continueOffRate(_ ppm: Int?, after elapsed: TimeInterval, note: (String) -> Void) -> Bool {
        note("[TrackBoundary] clock steady but off-rate (\(ppm.map { String($0) } ?? "?") ppm) after \(String(format: "%.1f", elapsed)) s; continuing")
        return true
    }

    /// Needs the device running (see SilentOutput) to ever return true.
    static func waitUntilReady(_ device: AudioObjectID, format: AudioStreamBasicDescription, checkBitDepth: Bool,
                               timeout: TimeInterval = TrackBoundarySwitcher.readyTimeout,
                               cancelled: () -> Bool = { false },
                               stalled: () -> Void = {},
                               note: (String) -> Void = { print($0) }) -> Bool {
        let start = MonotonicInstant.now
        var runningSince: MonotonicInstant?
        var stoppedSince: MonotonicInstant?
        var clock = ClockReadinessPolicy()
        var verdict = ClockReadinessPolicy.Verdict.waiting
        var lastDeviantPPM: Int?
        var starts = 0, restarts = 0
        var lastRestart = start
        var wasRunning = true // the device is usually running (our silent output) when the switch begins
        while clock.keepsPolling(elapsed: MonotonicInstant.now.timeIntervalSince(start), timeout: timeout), !cancelled() {
            let now = MonotonicInstant.now
            let running = isRunning(device)
            if running, !wasRunning { starts += 1 }
            wasRunning = running
            stoppedSince = running ? nil : (stoppedSince ?? now)
            // The MT 48 sometimes keeps stopping and restarting for seconds after a switch.
            // Normal start-up flapping ends by ~1.5 s, so only restart the keep-alive after that.
            if let stoppedSince, now.timeIntervalSince(start) >= stallAfter,
               now.timeIntervalSince(stoppedSince) >= stallStopped,
               now.timeIntervalSince(lastRestart) >= stallRestartInterval {
                restarts += 1
                lastRestart = now
                print("[TrackBoundary] device keeps stopping (\(starts) starts); restarting silent output")
                stalled()
            }
            if matches(device, format: format, checkBitDepth: checkBitDepth), running {
                let since = runningSince ?? now
                runningSince = since
                let steadyFor = now.timeIntervalSince(since)
                verdict = clock.evaluate(actual: actualSampleRate(device), nominal: format.mSampleRate, steadyFor: steadyFor)
                if case .deviant(let ppm) = verdict { lastDeviantPPM = ppm }
                if case .ready(let reason) = verdict {
                    if restarts > 0 || starts > 3 {
                        print("[TrackBoundary] ready (\(reason)) after \(starts) starts, \(restarts) keep-alive restarts")
                    }
                    return true
                }
                if ClockReadinessPolicy.continuesOffRate(verdict, steadyFor: steadyFor, elapsed: now.timeIntervalSince(start), timeout: timeout) {
                    return continueOffRate(lastDeviantPPM, after: now.timeIntervalSince(start), note: note)
                }
            } else {
                runningSince = nil
                clock = ClockReadinessPolicy()
                verdict = .waiting
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // the deadline itself: a timeout under `offRateWait` ends here, not in the loop
        if !cancelled(), let runningSince, isRunning(device),
           ClockReadinessPolicy.continuesOffRate(verdict, steadyFor: MonotonicInstant.now.timeIntervalSince(runningSince), elapsed: timeout, timeout: timeout) {
            return continueOffRate(lastDeviantPPM, after: MonotonicInstant.now.timeIntervalSince(start), note: note)
        }
        note("[TrackBoundary] not ready: matches=\(matches(device, format: format, checkBitDepth: checkBitDepth)) running=\(isRunning(device)) nominal=\(nominalSampleRate(device) ?? 0) actual=\(actualSampleRate(device) ?? 0) lastDeviantPPM=\(lastDeviantPPM.map { String($0) } ?? "none") starts=\(starts) restarts=\(restarts) steadyFor=\(runningSince.map { String(format: "%.2f s", MonotonicInstant.now.timeIntervalSince($0)) } ?? "not running")")
        return false
    }
}

/// Runs the device with silence while Music is paused, so the HAL restarts it at the new rate
/// and measures its clock.
final class SilentOutput {
    private let lock = NSLock()
    private let device: AudioObjectID
    private var procID: AudioDeviceIOProcID?

    init?(device: AudioObjectID) {
        self.device = device
        guard start() else { return nil }
    }

    private func start() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return startLocked()
    }

    func restart() {
        lock.lock(); defer { lock.unlock() }
        stopLocked()
        _ = startLocked()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopLocked()
    }

    private func startLocked() -> Bool {
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { _, _, _, outData, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(outData) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
        }
        guard status == noErr, let procID else {
            print("[TrackBoundary] could not create silent output (\(status))")
            return false
        }
        let startStatus = AudioDeviceStart(device, procID)
        guard startStatus == noErr else {
            print("[TrackBoundary] could not start silent output (\(startStatus))")
            stopLocked()
            return false
        }
        return true
    }

    private func stopLocked() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    deinit {
        stop()
    }
}

/// Extra wait after the device is ready, for DACs whose clock lock lags what the HAL reports.
enum SwitchGap: String, CaseIterable {
    case short = "Short"
    case normal = "Normal"
    case long = "Long"

    var extraWait: TimeInterval {
        switch self {
        case .short: return 0
        case .normal: return 0.25
        case .long: return 1
        }
    }

    /// Exclusive Mode's Switch Margin: how far the DAC trails Music, in seconds. Music reports a skip
    /// ~0.25-0.3 s after the new track began; at 0.35 s the gap was caught with 2.6-85 ms to spare
    /// (pastor Mac, 2026-09-29).
    var margin: Double {
        switch self {
        case .short: return 0.35
        case .normal: return 0.5
        case .long: return 0.75
        }
    }
}

enum MusicPlayer {

    /// AppleScript's persistent ID is the notification's signed 64-bit value as 16 hex digits.
    static func hexPersistentID(_ id: Int64) -> String {
        String(format: "%016llX", UInt64(bitPattern: id))
    }

    static func signedPersistentID(_ hex: String) -> Int64? {
        UInt64(hex, radix: 16).map { Int64(bitPattern: $0) }
    }

    /// Direct timed AppleEvent commands for Music, safe from any background queue without subprocess forks.
    final class CompiledScripts {
        func pause() -> Bool {
            MusicAppleEvents.pause()
        }

        func pauseStatus() -> OSStatus {
            MusicAppleEvents.pauseStatus()
        }

        private func queryLocalSampleRate() -> LocalTrack.Lookup {
            guard let state = MusicAppleEvents.playerState() else { return .unknown }
            if state == "stopped" { return .notLocal }
            guard let trackClass = MusicAppleEvents.currentTrackClass() else { return .unknown }
            guard trackClass == MusicAppleEvents.classFileTrack else { return .notLocal }
            if MusicAppleEvents.currentTrackCloudStatus() == "subscription" { return .notLocal }
            guard let path = MusicAppleEvents.currentTrackLocationPath(), !path.isEmpty else { return .notLocal }
            guard let sampleRate = MusicAppleEvents.currentTrackSampleRate(), sampleRate > 0 else { return .notLocal }
            return .local(CMPlayerStats(sampleRate: sampleRate, bitDepth: 24, date: Date(), priority: 100))
        }

        func lookupLocalTrack(attempts: Int) -> LocalTrack.Lookup {
            guard MusicAppleEvents.isMusicRunning else { return .notLocal }
            var result = queryLocalSampleRate()
            for _ in 1..<max(attempts, 1) {
                guard case .unknown = result, MusicAppleEvents.isMusicRunning else { break }
                Thread.sleep(forTimeInterval: 0.1)
                result = queryLocalSampleRate()
            }
            return result
        }
    }

    /// Checks via direct timed AppleEvents that Music is still paused on `persistentID`, then rewinds
    /// to 0 and plays. Never launches Music if it isn't running.
    static func restartIfPaused(on persistentID: String) -> Bool {
        guard MusicAppleEvents.isMusicRunning else { return false }
        let safeID = persistentID.filter { $0.isHexDigit }
        guard !safeID.isEmpty else { return false }
        guard let state = MusicAppleEvents.playerState(),
              let pid = MusicAppleEvents.currentTrackPersistentID() else {
            print("[TrackBoundary] not resuming: Music did not respond")
            return false
        }
        guard state == "paused", pid.caseInsensitiveCompare(safeID) == .orderedSame else {
            print("[TrackBoundary] not resuming: Music reports \(state) \(pid)")
            return false
        }
        guard MusicAppleEvents.setPlayerPosition(0), MusicAppleEvents.play() else {
            print("[TrackBoundary] not resuming: rewind/play AppleEvent failed")
            return false
        }
        return true
    }
}
