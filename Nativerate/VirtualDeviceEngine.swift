//
//  VirtualDeviceEngine.swift
//  Nativerate
//
//  Exclusive Mode, virtual-device path. Music plays to "Nativerate" (the virtual device), a HAL plug-in
//  (LSOutput.driver in /Library/Audio/Plug-Ins/HAL) that loops its output mix back to its input.
//  IOProc A reads that input into a ring; IOProc B plays the ring directly on the DAC, which this
//  engine hogs and puts in a non-mixable (integer) format. The virtual device's clock is steered to
//  the DAC's through the plug-in's rate scalar property ('LSrs'), so nothing is resampled and the
//  ring's fill stays put. While the engine runs the virtual device is the default output; the DAC
//  is the device that was the default before (restored on stop, never to the virtual device).
//
//  Rate switches (Music can't be made to wait from the device side, so it is paused and rewound):
//  - Music sets up a local next track's decoder 8-12 s early and logs its rate. If it differs, the
//    "boundary latch" is armed 1.5 s before the current track's end: A marks the ring at the first
//    10 ms of exact zeros (Music's inter-track zeros) and B stops there.
//  - On the new track's Playing: pause Music, switch the virtual device (~0.02 s) and the DAC (B
//    keeps it running with silence; waitUntilReady), drop everything in the ring (the new track's
//    wrong-rate start and the pause fade), rewind Music to where the play started, play.
//  - A play from paused/stopped waits at the ring's "gate" (A marks the first nonzero frame) until
//    the new track's rate is known, so a wrong-rate start never reaches the DAC.
//  Same-rate changes, gapless albums and pause/resume pass through untouched.
//  Volume keys: the virtual device's volume and mute drive the DAC's own controls (VolumeForwarder). A DAC
//  with no volume gets silence for mute, and, if Settings > Exclusive Mode > Software volume is on, a gain in B (SoftwareVolume).
//  Music only (plug-in 1.1.4, 'LSmx' = Music's pid): the plug-in moves every other app's output to the
//  loopback's channels 3-4, so the DAC gets Music alone; OthersPlayer plays those on the built-in
//  speakers, and alert sounds move there too (restored on stop and at launch after an unclean exit).
//  Research and measurements: github.com/dizzysound/music-tap-spike (branch vdevice), log.md.
//
//  Needs Microphone (reading the virtual device's input) and Automation (Music) permissions.
//

import AppKit
import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import SwiftUI
import UserNotifications

final class VirtualDeviceEngine {

    static let deviceUID = "LSOutput_UID" // shown as "Nativerate" (plug-in 1.2+; 1.1: "LosslessSwitcher", 1.0: "LosslessSwitcher Output")
    static let pluginPath = "/Library/Audio/Plug-Ins/HAL/LSOutput.driver"
    private static let dacUIDKey = "RendererDACUID"
    private static let kRateScalar: AudioObjectPropertySelector = 0x4C53_7273 // 'LSrs'
    /// 'LSac': the renderer's pid while it plays the device out (0 = none). Plug-in 1.1+ can be the
    /// default output only while it is set, and clears it when that process stops being a client.
    private static let kAttached: AudioObjectPropertySelector = 0x4C53_6163
    /// 'LSmx' (plug-in 1.1.4): Music's pid (0 = off). Every other client's output then goes to the
    /// loopback's channels 3-4 instead of into the mix, and the engine plays it on the built-in
    /// speakers (OthersPlayer); channels 1-2 carry Music alone.
    private static let kMusicOnly: AudioObjectPropertySelector = 0x4C53_6D78
    private static let kStatus: AudioObjectPropertySelector = 0x4C53_7374 // 'LSst'
    /// The alert-sound device before the engine moved it to the speakers, and where it moved it
    /// (two device UIDs); restored on stop and, after an unclean exit, at launch.
    private static let alertsMovedKey = "RendererAlertsMoved"

    /// The plug-in's device, if the HAL has it.
    static func findDevice() -> AudioObjectID? {
        CA.devices().first { CA.string($0, kAudioDevicePropertyDeviceUID) == deviceUID }
    }

    /// Set while the engine owns the output (virtual device default, DAC hogged non-mixable),
    /// cleared on a clean stop: still set at launch = the last run died.
    private static let ownsOutputKey = "RendererEngineOwnsOutput"
    private static let recoveryNoteKey = "RendererRecoveryNote"
    /// Set with `ownsOutputKey` when a stop's default output did not move: the UID of the device it
    /// belongs on (empty: none was left). Recovery then moves the default and writes no device format
    /// here (a DAC the stop could not restore is in `unrestoredDACsKey`).
    private static let pendingDefaultKey = "RendererPendingDefault"

    /// UIDs of DACs a teardown left non-mixable or hogged. Kept apart from `ownsOutputKey`: repairing
    /// one writes only that DAC and never moves the default output.
    private static let unrestoredDACsKey = "RendererUnrestoredDACs"
    private static var unrestoredDACs: [UnrestoredDACs.Record] {
        get {
            UserDefaults.standard.data(forKey: unrestoredDACsKey)
                .flatMap { try? JSONDecoder().decode([UnrestoredDACs.Record].self, from: $0) } ?? []
        }
        set {
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: unrestoredDACsKey) }
            else { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: unrestoredDACsKey) }
        }
    }

    private static func lookup(uid: String) -> UnrestoredDACs.Lookup {
        UnrestoredDACs.lookup(uid: uid, listed: CA.devices(), uidOf: { CA.string($0, kAudioDevicePropertyDeviceUID) })
    }

    private static func device(uid: String) -> AudioObjectID? {
        if case .found(let d) = lookup(uid: uid) { d } else { nil }
    }

    private static func startingChannel(_ s: AudioStreamID) -> UInt32 {
        CA.uint32(s, kAudioStreamPropertyStartingChannel, kAudioObjectPropertyScopeGlobal)
    }

    /// Nil when nothing is on record. A DAC that is gone is dropped.
    private static func repairUnrestoredDACs() -> String? {
        let before = unrestoredDACs
        guard !before.isEmpty else { return nil }
        let left = UnrestoredDACs.repair(before, myPID: getpid(), lookup: { lookup(uid: $0) }, hogOwner: CA.hogOwner,
                                         releaseHog: CA.releaseHog, streams: { CA.streams($0, kAudioObjectPropertyScopeOutput) },
                                         startingChannel: startingChannel,
                                         setMixable: { CA.setStreamMixable($0, preferredFormat: $1) })
        unrestoredDACs = left
        return "DAC left unrestored by an earlier stop: \(before.count - left.count) cleared, \(left.count) still to repair"
    }

    /// After a crash or a kill: the HAL releases the hog, but the DAC stays in its non-mixable format
    /// (unusable for everything else) and the default output is the virtual device (plug-in 1.0) or
    /// whatever coreaudiod fell back to (1.1: MacBook Pro Speakers in the kill test). Give the DAC its
    /// mixable format back and make it the default again. Harmless when the engine starts next.
    static func recoverOutput() {
        let notes = [VolumeForwarder.recover(), restoreAlerts(), repairUnrestoredDACs()].compactMap { $0 }.joined(separator: "; ")
        let volumeNote = notes.isEmpty ? nil : notes
        let unclean = UserDefaults.standard.bool(forKey: ownsOutputKey)
        let ls = findDevice()
        let current = CA.defaultOutput()
        guard unclean || (ls != nil && current == ls) else {
            if let volumeNote { UserDefaults.standard.set("[Exclusive Mode] " + volumeNote, forKey: recoveryNoteKey) }
            return
        }
        let saved = UserDefaults.standard.string(forKey: dacUIDKey).flatMap { device(uid: $0) }
        if unclean, let uid = UserDefaults.standard.string(forKey: pendingDefaultKey) {
            let intended = device(uid: uid).flatMap { CA.hasOutput($0) ? $0 : nil }
            // gone: leave a default that is not the virtual device where it is
            let target = intended ?? (current == ls || current == 0 ? fallbackOutput(excluding: ls ?? 0) : current)
            let res = OutputRecovery.retryDefault(myPID: getpid(), currentDefault: current, target: target,
                                                  hogOwner: CA.hogOwner, setDefault: setDefaultConfirmed)
            var msg = "[Exclusive Mode] retrying the default output"
            if let target { msg += " -> \(CA.string(target, kAudioObjectPropertyName))" }
            if let st = res.status { msg += " \(st)" }
            if res.done {
                UserDefaults.standard.removeObject(forKey: ownsOutputKey)
                UserDefaults.standard.removeObject(forKey: pendingDefaultKey)
            } else {
                msg += "; keeping \(ownsOutputKey) for retry"
            }
            if let volumeNote { msg += "; " + volumeNote }
            print(msg)
            UserDefaults.standard.set(msg, forKey: recoveryNoteKey)
            return
        }
        guard let dac = saved ?? ls.flatMap({ fallbackOutput(excluding: $0) }) else { return }
        var msg = "[Exclusive Mode] recovering the output after \(unclean ? "an unclean exit" : "a default left on the virtual device"): DAC \(CA.string(dac, kAudioObjectPropertyName))"
        let res = OutputRecovery.recover(
            myPID: getpid(),
            currentDefault: current,
            dac: dac,
            hogOwner: { CA.hogOwner(dac) },
            releaseHog: { CA.releaseHog(dac) },
            setMixable: { CA.setMixable(dac) },
            setDefault: setDefaultConfirmed
        )
        if res.releasedHog, let st = res.hogReleaseStatus {
            msg += ", hog released \(st) (owner \(res.finalHogOwner))"
        }
        if let st = res.mixableStatus {
            msg += ", mixable \(st)"
        } else {
            msg += ", DAC still hogged by pid \(res.finalHogOwner) (skipped mixable)"
        }
        if let st = res.defaultStatus {
            msg += ", default output (was \(CA.string(current, kAudioObjectPropertyName))) \(st)"
        } else if !res.shouldClearOwnsOutput, let ls, current == ls {
            // Do not point the system at a still-hogged/non-mixable DAC, and try another output if stuck on LSOutput.
            if let alt = fallbackOutput(excluding: ls, and: dac) {
                msg += ", fallback default output -> \(CA.string(alt, kAudioObjectPropertyName)) \(CA.setDefaultOutput(alt))"
            }
        }
        if res.mixableStatus == noErr, let st = res.defaultStatus, st != noErr {
            UserDefaults.standard.set(CA.string(dac, kAudioDevicePropertyDeviceUID), forKey: pendingDefaultKey)
        }
        if !res.shouldClearOwnsOutput {
            msg += "; keeping \(ownsOutputKey) for retry"
        }
        if let volumeNote { msg += "; " + volumeNote }
        print(msg)
        UserDefaults.standard.set(msg, forKey: recoveryNoteKey) // the next engine run logs it
        if res.shouldClearOwnsOutput {
            UserDefaults.standard.removeObject(forKey: ownsOutputKey)
        }
    }

    private static func setDefaultConfirmed(_ d: AudioObjectID) -> OSStatus {
        OutputRecovery.confirmedDefault(d, set: CA.setDefaultOutput, read: CA.defaultOutput, wait: { Thread.sleep(forTimeInterval: 0.1) })
    }

    /// Puts the alert-sound device back where it was before the engine moved it, if it is still where
    /// the engine put it (a later choice of the user's stays). Nil when there is nothing to say.
    static func restoreAlerts() -> String? {
        guard let moved = UserDefaults.standard.stringArray(forKey: alertsMovedKey), moved.count == 2 else { return nil }
        UserDefaults.standard.removeObject(forKey: alertsMovedKey)
        func find(_ uid: String) -> AudioObjectID? { CA.devices().first { CA.string($0, kAudioDevicePropertyDeviceUID) == uid } }
        let cur = CA.systemOutput()
        guard let back = find(moved[0]) else { return "alert sounds: \(moved[0]) is gone; left on \(CA.string(cur, kAudioObjectPropertyName))" }
        // macOS itself moves them back once the DAC's hog is released (pastor Mac, Babyface)
        if cur == back { return "alert sounds on \(CA.string(back, kAudioObjectPropertyName)) again (as before)" }
        guard let to = find(moved[1]), cur == to else { return "alert sounds: left on \(CA.string(cur, kAudioObjectPropertyName)) (changed since the engine moved them)" }
        return "alert sounds back to \(CA.string(back, kAudioObjectPropertyName)): \(CA.setSystemOutput(back))"
    }

    /// The aggregate Core Audio makes for one process's AVAudioEngine ("CADefaultDeviceAggregate-<pid>-N":
    /// ours, for the other-apps player). Private to that process; never an output to offer or pick.
    static func isPrivateAggregate(_ name: String) -> Bool { name.hasPrefix("CADefaultDeviceAggregate") }

    /// The Mac's built-in output (speakers), if it isn't `dac`: where other apps play while the engine
    /// holds the DAC for Music.
    static func builtInSpeakers(excluding dac: AudioObjectID) -> AudioObjectID? {
        CA.devices().first { $0 != dac && CA.transport($0) == kAudioDeviceTransportTypeBuiltIn && CA.hasOutput($0) && CA.string($0, kAudioDevicePropertyDeviceUID) != deviceUID }
    }

    /// The device the system would pick: built-in output first, else any other output.
    static func fallbackOutput(excluding ls: AudioObjectID, and extra: AudioObjectID = 0) -> AudioObjectID? {
        let outs = CA.devices().filter { $0 != ls && $0 != extra && CA.hasOutput($0) && CA.string($0, kAudioDevicePropertyDeviceUID) != deviceUID && !isPrivateAggregate(CA.string($0, kAudioObjectPropertyName)) }
        return outs.first { CA.transport($0) == kAudioDeviceTransportTypeBuiltIn } ?? outs.first
    }

    /// Where tearDown puts the default output back: the one the user had, else the DAC, else the
    /// device the system would pick. Each only while the HAL still lists it with an output: a USB DAC
    /// that dropped out (or came back under a new id) leaves a stale id that setDefaultOutput accepts
    /// and coreaudiod then ignores. Nil when no output is left.
    static func restoreTarget(before: AudioObjectID, dac: AudioObjectID, dacUID: String, ls: AudioObjectID,
                              listed: [AudioObjectID], hasOutput: (AudioObjectID) -> Bool,
                              uid: (AudioObjectID) -> String, fallback: () -> AudioObjectID?) -> AudioObjectID? {
        func usable(_ d: AudioObjectID) -> Bool { d != 0 && d != ls && listed.contains(d) && hasOutput(d) }
        if usable(before) { return before }
        if usable(dac) { return dac }
        if !dacUID.isEmpty, let again = listed.first(where: { usable($0) && uid($0) == dacUID }) { return again }
        return fallback()
    }

    private unowned let outputDevices: OutputDevices

    // main thread
    private var observer: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var serviceRestartListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var slot = EngineSlot()        // taken from start() until the engine thread's end is seen
    private var finished: DispatchGroup?   // left when the engine thread ends; can be waited on more than once
    private var generation = 0             // which start() a thread belongs to

    // inbox, under inboxLock (NSCondition so the engine loop wakes immediately on events without 100 Hz polling)
    private let inboxLock = NSCondition()
    private var infoInbox: [(MonotonicInstant, [AnyHashable: Any])] = []
    private var lineInbox: [(MonotonicInstant, String)] = []
    private var soundChecks = SoundCheckHistory()  // Music's Sound Check lines from the same stream
    private var stopRequested = false
    private var stopAbandoned = false     // stop() gave up waiting for the thread and restored the output itself
    private var quickQuit = false         // app termination: skip long teardown holds and play retries
    private var sleepRequested = false
    private var wakeRequested = false
    /// Under `inboxLock`. Set by the observers themselves, so it holds even before the engine loop runs.
    private var systemAsleep = false
    private var lastWakeAt: MonotonicInstant? // under inboxLock: a notice from before it crossed a sleep
    private var sleepAborted = false          // engine thread: set-up stopped because the Mac goes to sleep
    private var sleepCount = 0                // under inboxLock: willSleeps seen
    private var sleepPause = SleepPause()     // engine thread
    private var serviceRestarted = false
    private var restoreRequest: FormatGuardWatcher.RestoreRequest?   // under inboxLock: the guard's Restore button
    private var devicesChanged = false
    private var pausedBySwitchAtStop = false  // engine thread only: a switch left Music paused when stop() came
    private var logSubscriptionID: UUID?   // subscription to the shared MusicLogObserver
    private var feedNotes: [String] = []   // what the stream's supervisor wants in the engine log

    private func wakeEngineLoopLocked() {
        inboxLock.signal()
    }

    private func stopDecoderLogProcess() {
        inboxLock.lock()
        let sub = logSubscriptionID; logSubscriptionID = nil
        inboxLock.unlock()
        if let sub {
            MusicLogObserver.shared.unsubscribe(sub)
        }
    }

    // engine thread
    private var ls = AudioObjectID(0)
    private var dac = AudioObjectID(0)
    private var dacUID = ""
    private var defaultBefore = AudioObjectID(0) // the default output before the engine took it; restored on stop
    private var dacOut = AudioStreamID(0)
    private var dacStreamStart = 0
    /// The HAL's own starting channel of `dacOut` at set-up (1-based, 0: unread), for the repair record.
    private var dacOutStartingChannel = UInt32(0)
    private var dacStreamChCount = 0
    private var dacStereo = (0, 1)
    private var procA: AudioDeviceIOProcID?
    private var retiredA = RetiredIOProcs<(device: AudioObjectID, proc: AudioDeviceIOProcID)>()
    private var retiredRetryAt = MonotonicInstant.distantPast
    private var procB: AudioDeviceIOProcID?
    private var hogged = false
    private var nonMixable = false
    /// `dacOut`'s format before the engine first wrote one, for the teardown.
    private var priorPhysicalFormat: (stream: AudioStreamID, format: AudioStreamBasicDescription)?
    private var curRate: Float64 = 0 {
        didSet { curRateA.store(max(Int(curRate.rounded()), 44100), ordering: .relaxed) }
    }
    private let curRateA = Atomic<Int>(44100)
    private var playing = false
    private var lastTrackID: Int64?
    /// The track Music last announced (any state, also during a switch) and when it first did: a skip can start it
    /// well before the Playing the engine decides on.
    private var announcedTrack: (pid: Int64, at: MonotonicInstant)?
    private typealias DecoderLine = (date: MonotonicInstant, rate: Float64, bits: Int?, lossless: Bool)
    private var decoderRates: [DecoderLine] = []
    private var decoderLineLog = DecoderLineLog() // #125: which decoder lines go to the log
    /// Lossless lines with a depth that came while a track played and are not its own setup: the next
    /// track's pre-roll (local files 8-12 s before the end, streams up to ~265 s), so their depth is that
    /// track's. A lossless line at the rate of a still-lossy track is its own late upgrade, not a
    /// pre-roll (Coffee bench: Hey Jack Kerouac's 16-bit upgrade, 15 s before the 24-bit Mountains).
    private var preRollLines: [MonotonicInstant] = []
    private var lossyTrackAt: MonotonicInstant?
    private var lossyStartAt: MonotonicInstant? // like lossyTrackAt, but the first lossless line does not clear it
    private var pendingUpgrade: (rate: Float64, bits: Int?, lineAt: MonotonicInstant)?
    private var armAt: MonotonicInstant?
    private var armedAt: MonotonicInstant?
    private var lateArmAt: MonotonicInstant? // a pre-roll line that came early: arm again 1.5 s before the end
    private var armForSkip = false
    // Source depth from the samples themselves (A counts Music's nonzero samples off the 16- and 24-bit
    // grids; Music at volume 100 hands its decoder's samples through unchanged, so a 16-bit source sits
    // on multiples of 2^-15 and a 24-bit one on 2^-23). The log's depth shows until this has 2 s.
    private let gridNZ = Atomic<Int>(0), gridOff16 = Atomic<Int>(0), gridOff24 = Atomic<Int>(0)
    // off the 16-bit grid by more than 1/64 of a step (macOS 26 rounds local 16-bit ALAC to within
    // 0.003 of a step: Executor, 2026-09-30, Flambe recorded against the file, residual -166 dBFS)
    private let gridFar16 = Atomic<Int>(0)
    // Nonzero samples under 1/16 FS, and those more than 3/8 of a 24-bit step off its grid. macOS 26
    // moves 24-bit ALAC too (Executor, 2026-10-04, Hang 'em High recorded against the file: gain
    // 0.999999967, 62% off the 24-bit grid), but at low level by little: 0.00% of them past 3/8 of a
    // step, against 23-25% for any real level change down to -0.01 dB (simulated on the same file).
    private let gridLow = Atomic<Int>(0), gridFar24 = Atomic<Int>(0)
    private var gridLast = GridCounts.zero     // A's counters at the last check
    private var gridLastAt = MonotonicInstant.distantPast     // and when (the next window starts here)
    // the clean windows of this track, their verdict, and the await after a lossless decoder (#124: pure, tested)
    private var gridMeter = GridDepthMeter()
    private var gridVerdict: Int? { gridMeter.verdict } // 16, 24, or 0 = on neither grid
    private var gridNear: Bool { gridMeter.near } // the verdict's depth is near its grid (rounded in the playback path), not on it
    private var lastInfoAt = MonotonicInstant.distantPast
    // #124: the last decoder line of the playing track (a seek, a rewind or a decoder handover): a measuring
    // window that starts within 1 s of it holds the handover, which is off the grid
    private var lastDecoderLineAt = MonotonicInstant.distantPast
    /// Music's play/pause notices in arrival order, collected while a switch waits for the DAC.
    private var noticeTap: [(playing: Bool, at: MonotonicInstant)]?
    private var logBits: Int?     // the depth Music's log gave for the track
    private var depthFromLine = false // the track's depth came from a decoder line of its own: later lines in its window are the next track's
    private var depthAdopted = false // that line came in the track's window, not right after the line the decision was taken on: it may be the next track's, so the grid can still correct it
    private var decisionLineAt: MonotonicInstant? // the decoder line the decision was taken on, when it was
    private var takeBackLine = false  // a take-back took the track's lossless line: a lossy line later in its window doesn't mark it lossy
    private var ownLosslessLine = false // the track's own lossless line came (its decision's, or one at its rate in its window): a lossy one after it is Music's AAC rendition
    private var takeBackLossyAt: MonotonicInstant? // such a lossy line was skipped: the next lossless one restarts the grid, as the upgrade after a lossy start does
    private var wantBits: Int?    // 16/24/32: the track plays in the DAC's non-mixable integer format of that depth (Integer Mode)
    private var appliedWant: Int? // wantBits when the DAC's format was last set (nil: the option's format isn't on the DAC)
    private var sourceLossy = false // armAt is for a skip (the gap already went through A)
    // false: no decoder line of the track's own or file header said what the source is (coffee,
    // 2026-09-29: 12 iTunes Match AAC uploads logged none, were taken as lossless, and the Bit-Perfect
    // Check blamed Music for their off-grid samples)
    private var sourceKnown = true
    private var trackStartedLossy = false // this track had a lossy decoder of its own (a stream's start)
    private var upgradedToLossless = false // ... and its lossless decoder took over (the lossless upgrade ran)
    private var newestDecoderLossy = false // when the track was decided, the newest decoder line (the one Music may have reused) was lossy
    private var lossyRendition = false // decided lossless, then a lossy line and no lossless one since
    private var skipLineAt: MonotonicInstant? // another rate's line mid-track: latched only if a new track's Playing comes with it
    private var gridInferredLossy = false // off every grid with nothing in Music changing samples: lossy
    private var latchedAt: MonotonicInstant?
    private var gatePending = false
    private var lastNewTrackAt: MonotonicInstant?
    // Decoder lines up to this time belong to the playing track: its own setup just after Playing
    // (streams and skips, ~0.4 s late) or the decoder a switch's rewind re-creates.
    private var ownLinesUntil: MonotonicInstant?
    private var trackRate: Float64? { // the decoder rate decided for the playing track
        didSet { RendererOutput.shared.set(trackRate: trackRate) }
    }
    // trackRate came from Music alone for a streamed track, with no decoder line of its own yet. Music's
    // rate for a stream is its catalog AAC's, not the lossless stream's (GitHub #41: 44.1 for 48 and
    // 96 kHz ALAC), so the track's own lossless line at another rate overrides it.
    private var musicRateUnverified = false
    // a new track whose decoder line hasn't come yet; fallback: the line to use if none comes
    // `musicRate`: the fallback is Music's rate for a streamed track, held back for the stream's own line
    private struct AwaitingTrack {
        let name: String
        let tPlay: MonotonicInstant
        let until: MonotonicInstant
        let fallback: DecoderLine?
        let musicRate: Bool
        let holdForLossless: Bool
        var lossyFallback: DecoderLine?
    }
    private var awaiting: AwaitingTrack?
    private var gateMarkedAt: MonotonicInstant?
    private var gateWaitsForMusic = false // after Music quit: the gate waits longer for its Playing
    private var regateOnSilence = false   // the gate let another sound through: close it when that ends
    private var musicPID: pid_t = 0
    // idle step-aside: Music not playing for RendererIdleSeconds -> DAC and default output given back
    private var steppedAside = false
    private var probeOwed = false             // a step-aside during sleep skipped its DAC probe and other-app route
    private var steppedAsideForSleep = false
    private var resumeHeldForSleep = false
    private var idleSince: MonotonicInstant?
    private var resumeInfo: (info: [AnyHashable: Any], at: MonotonicInstant, pausedByEngine: Bool)?
    private var resumeRetryAt: MonotonicInstant? // after a failed take-back: Music plays to the DAC; no retry before this
    private var leftPaused = false // a failed take-back left Music paused: a Playing notice counts only if Music is playing
    private var musicListWrong = false
    private var mutedRetryAt = MonotonicInstant.distantPast
    private var guardAwaitsFormat = false // the DAC settled but B stayed muted: rearm the guard once it is confirmed
    /// B writes zeros: no DAC format is confirmed.
    private var isOutMuted: Bool { OutFormat(packed: outFormat.load(ordering: .acquiring)).isMuted }
    private var dacBusyAtSetUp = false // set when setUp gave up because another client plays to the DAC
    private var dacHeldAtSetUp = false // set-up refused a DAC another process holds: a Play until it succeeds is checked
    private var waitingPauseRetryAt: MonotonicInstant? // that Play's pause did not take: sent again then
    private var missingDACUntil = MonotonicInstant.distantPast
    private var dacMissingLogged = false
    private var missingLSUntil = MonotonicInstant.distantPast
    // Music only (plug-in 1.1.4): what 'LSmx' holds (0 = off), the other apps' player
    private var musicOnlyPID: pid_t = 0
    private var alertsBefore = AudioObjectID(0) // the alert-sound device before this DAC was hogged
    private var musicOnlyMissingLogged = false
    private let others = OthersPlayer()
    private var othersDevice = AudioObjectID(0) // where other apps should play (0: nowhere); kept while the player is down
    private var othersChoice: String? // the Other apps and alerts choice startOthers followed
    private var othersRestartAt = MonotonicInstant.distantPast
    private let othersFeed = Atomic<Int>(0) // 1: A writes loopback channels 3-4 into others.ring
    private let othersBuild = BackgroundStart<OthersPlayer.Built>() // the player is built off the engine thread: a stalled coreaudiod must not hold a rate switch
    private var othersDone: ((Bool) -> Void)? // what to do when the player is up (or isn't); nil: nobody waits for it
    private var othersLaunched: (device: AudioObjectID, rate: Double)?
    private var othersLaunchedAt = MonotonicInstant.now
    private var othersSlowLogged = false
    private let othersPeakA = Atomic<UInt32>(0) // A: peak |sample| on channels 3-4 since the last meter line (Float bits)
    private var othersMeterAt = MonotonicInstant.now

    /// NSRunningApplication once said Music wasn't running while it played on as the same process
    /// (Babyface bench, twice; the "quit" held its audio at the gate for 4 s and dropped the next
    /// track's decoder line). Its pid decides: Music quit only when that process is gone.
    private func musicRunning() -> Bool {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first {
            musicPID = app.processIdentifier; musicListWrong = false
            return true
        }
        guard musicPID > 0, kill(musicPID, 0) == 0 || errno == EPERM else { musicPID = 0; return false }
        if !musicListWrong { musicListWrong = true; log("NSRunningApplication lists no Music, but pid \(musicPID) is alive: still running") }
        return true
    }
    private var strayMarkerAt: MonotonicInstant?
    private var setUpAt: MonotonicInstant?
    private var inputSeen = false
    private var inRoutine = false
    private var deferredTrackNotice: (info: [AnyHashable: Any], at: MonotonicInstant)?
    private var deferredPausedAt: MonotonicInstant?
    private var switches = 0
    private var scripts: RendererScripts!
    private let log = RendererLog()
    /// Frames B trails A by: ~0.35 s at the current rate (RendererTargetFrames overrides). A skip is
    /// reported ~0.25-0.3 s after the new track's audio started (Music's log line and Playing; pastor
    /// Mac, data/2026-09-29-pastor-skips): with 2048 frames (~46 ms) its start had already played at the
    /// old rate by then (5-260 ms leaked). 0.35 s keeps the gap between the tracks ahead of B.
    private let fixedTarget: Int?
    private let targetFillA = Atomic<Int>(2048)
    private var targetFill: Int { targetFillA.load(ordering: .relaxed) }
    // A's history of gaps (>= 10 ms of exact zeros): the ring position where each gap reached 10 ms
    private let gapHist = GapHistory()
    private let gapLen = Atomic<Int>(441)
    private var gapRun = 0 // A only
    // clock lock (PLL on the phase between the two devices' time lines)
    private let tau = 5.0
    private var phase0: Double?
    private var dacScalarEst = 0.0, integ = 0.0, lsScalar = 1.0
    private var lastStampA: (sample: Double, host: Double)?, lastStampB: (sample: Double, host: Double)?
    private var loggedUnderruns = 0, loggedOverruns = 0
    private var prevStampB: (s: Double, h: Double)?
    private var lockAfterCycles = (0, 0)
    private var waitingForScalar = false
    private var transientScalarLogged = false
    private var scalarHistory: [(t: Double, r: Double)] = [] // the DAC's HAL scalar at each pll() since the last reset
    private var waitingSince: Double?
    private var refillAsked = false
    private var scriptRate: Float64 = 0 // the rate the user's script (Scripting menu) last heard
    private var overshootLogged: Bool?
    private var ditherLogged: Bool?
    private var softwareVolumeLogged: Bool?
    private var ticksPerSec = 0.0

    // shared with the IO threads
    private let ring = VRing(frames: 1 << 20)
    private let stampA = VStamp(), stampB = VStamp()
    private let marker = Atomic<Int>(-1)      // ring position B doesn't read past; -1 none
    private let atBoundary = Atomic<Int>(0)   // B reached the marker
    private let command = Atomic<Int>(0)      // engine -> B: 1 go on past the marker, 2 flush and refill
    private let releaseOf = Atomic<Int>(-1)    // the marker value command 1 releases (-1: none); a newer marker stays
    private let releaseGen = Atomic<Int>(-1)   // cutGen when command 1 was issued
    private let releaseInFlight = Atomic<Int>(-1) // the marker B is releasing right now (-1: none); a switch waits for it
    private let cutGen = Atomic<Int>(0)        // bumped when a switch takes a cut over: releases issued before it are void
    private let latchZeros = Atomic<Int>(0)   // > 0: latch armed, zero run (frames) that marks the boundary
    private let gate = Atomic<Int>(0)         // 1: A marks the ring at the first nonzero frame
    private let trimIdle = Atomic<Int>(0)     // 1: Music isn't playing; B keeps the ring at the target
    private let lastNZ = Atomic<Int>(0)       // ring position after the last nonzero frame A wrote
    private let outFormat = Atomic<Int>(0)    // packed OutFormat for B; 0 = mute
    private let formatDirty = Atomic<Int>(0)
    private let refill = Atomic<Int>(0)       // engine -> B: output silence until the ring is back at the target
    private let trimToTarget = Atomic<Int>(0) // engine -> B: drop the oldest frames down to the target (the ring filled while the DAC stalled)
    private let inputHeld = Atomic<Int>(0)    // 1: an old IOProc A may still be registered; A touches no buffer or ring
    private let dropInput = Atomic<Int>(0)    // 1: A doesn't fill the ring (inside a switch; Music is paused)  // listener -> engine: the DAC's format changed
    private var writtenFormat = AudioStreamBasicDescription()
    /// The DAC's physical format as last read by updateOutFormat() (PhysicalFormatSignature): 0 while
    /// the engine is changing it. A depth or mixability change can leave the virtual format as it was.
    private let physicalSig = Atomic<Int>(0)
    private var formatListener: AudioObjectPropertyListenerBlock?
    private var listenedStream = AudioStreamID(0)
    private let listenerQueue = DispatchQueue(label: "RendererEngine.formatListener")
    private lazy var volume = VolumeForwarder(log: { [unowned self] in self.log($0) })
    private var settingsCheckDue = true
    private let aCycles = Atomic<Int>(0), bCycles = Atomic<Int>(0)
    private let bMutedCycles = Atomic<Int>(0) // B cycles that wrote zeros because the output was muted
    private var loggedMutedCycles = 0, mutedLoggedAt = MonotonicInstant.distantPast
    private let inFrames = Atomic<Int>(0), outFrames = Atomic<Int>(0)
    private let outSegmentAt = Atomic<Int>(-1) // B: outFrames where a flush took effect
    // IO-thread-only
    private var zeroRun = 0
    private var bPlaying = false
    private var ditherRNG: UInt32 = 0x9E3779B9 // TPDF dither state (xorshift32, never 0)
    private var softGain: Float = 1 // B: the software volume applied to the previous frame (0 while muted)
    private var cutFadeGain: Float = 1 // B: 5 ms fade-out/in envelope only during refill/trimToTarget cuts (1.0 in normal bit-perfect play)
    private var cutFadeAction = 0      // B: 0 none, 1 refill after fade-out, 2 trimToTarget after fade-out, 3 fading back in
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: VirtualDeviceEngine.maxFrames * 2)
    private let scratchA = UnsafeMutablePointer<Float>.allocate(capacity: VirtualDeviceEngine.maxFrames * 2)  // A: Music (ch 1-2)
    private let scratchO = UnsafeMutablePointer<Float>.allocate(capacity: VirtualDeviceEngine.maxFrames * 2)  // A: the others (ch 3-4)
    private static let maxFrames = 16384
    private var recorder: VRecorder?
    private let activeRecorder = Atomic<UInt>(0) // unretained pointer to `recorder` published only while IOProcs may run

    init(outputDevices: OutputDevices) {
        self.outputDevices = outputDevices
        let t = UserDefaults.standard.integer(forKey: "RendererTargetFrames")
        fixedTarget = t > 0 ? t : nil
        targetFillA.store(t > 0 ? t : 2048, ordering: .relaxed)
        scratch.initialize(repeating: 0, count: Self.maxFrames * 2)
        scratchA.initialize(repeating: 0, count: Self.maxFrames * 2)
        scratchO.initialize(repeating: 0, count: Self.maxFrames * 2)
    }

    deinit { scratch.deallocate(); scratchA.deallocate(); scratchO.deallocate() }

    // MARK: - Lifecycle (main thread)

    var isRunning: Bool { slot.occupied }

    func start() {
        if slot.occupied, finished?.wait(timeout: .now()) == .success { _ = slot.ended(); finished = nil }
        switch slot.requestStart() {
        case .running: return
        case .deferred:
            print("[Exclusive Mode] virtual-device engine: the previous engine thread is still ending; the start waits for it")
            return
        case .begin: break
        }
        print("[Exclusive Mode] virtual-device engine: start requested")
        inboxLock.lock()
        stopRequested = false; stopAbandoned = false; quickQuit = false
        sleepRequested = false; wakeRequested = false; systemAsleep = false; lastWakeAt = nil; serviceRestarted = false; devicesChanged = false
        infoInbox = []; lineInbox = []; soundChecks.clear(); feedNotes = []
        inboxLock.unlock()
        RendererOutput.shared.set(soundCheck: nil)
        observer = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            self.inboxLock.lock()
            self.infoInbox.append((MonotonicInstant.now, note.userInfo ?? [:]))
            if self.infoInbox.count > 500 { self.infoInbox.removeFirst(self.infoInbox.count - 500) }
            self.wakeEngineLoopLocked()
            self.inboxLock.unlock()
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.inboxLock.lock(); self.sleepRequested = true; self.systemAsleep = true; self.sleepCount += 1; self.wakeEngineLoopLocked(); self.inboxLock.unlock()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.inboxLock.lock(); self.wakeRequested = true; self.systemAsleep = false; self.lastWakeAt = MonotonicInstant.now; self.wakeEngineLoopLocked(); self.inboxLock.unlock()
        }
        var restartAddr = CA.addr(kAudioHardwarePropertyServiceRestarted)
        let restartBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.inboxLock.lock(); self.serviceRestarted = true; self.wakeEngineLoopLocked(); self.inboxLock.unlock()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &restartAddr, listenerQueue, restartBlock) == noErr {
            serviceRestartListener = restartBlock
        }
        var devicesAddr = CA.addr(kAudioHardwarePropertyDevices)
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.inboxLock.lock(); self.devicesChanged = true; self.wakeEngineLoopLocked(); self.inboxLock.unlock()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, listenerQueue, devicesBlock) == noErr {
            devicesListener = devicesBlock
        }
        startDecoderLog()
        let done = DispatchGroup()
        done.enter()
        finished = done
        generation += 1
        let gen = generation
        let t = Thread { [weak self] in
            self?.run()
            done.leave()
            DispatchQueue.main.async { self?.threadEnded(gen) }
        }
        t.name = "RendererEngine (virtual device)"
        t.qualityOfService = .userInitiated
        t.start()
    }

    private func teardownLifecycleObservers() {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        observer = nil
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        sleepObserver = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        if let block = serviceRestartListener {
            var a = CA.addr(kAudioHardwarePropertyServiceRestarted)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, listenerQueue, block)
            serviceRestartListener = nil
        }
        if let block = devicesListener {
            var a = CA.addr(kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, listenerQueue, block)
            devicesListener = nil
        }
        stopDecoderLogProcess()
    }

    /// Main thread: a thread that ended after its stop() gave up waiting frees the slot, and runs the start
    /// that was refused meanwhile. A stop() that did see the end, or a newer start(), has already moved on.
    private func threadEnded(_ gen: Int) {
        guard gen == generation, slot.occupied else { return }
        finished = nil
        if slot.ended() { start() }
    }

    /// Main thread: stops the engine asynchronously so UI toggles never freeze the main thread for 4-20 s.
    func stopAsync(completion: (() -> Void)? = nil) {
        guard slot.occupied else { completion?(); return }
        let wait = slot.requestStop()
        let gen = generation
        let doneGroup = finished
        inboxLock.lock(); stopRequested = true; quickQuit = false; wakeEngineLoopLocked(); inboxLock.unlock()
        teardownLifecycleObservers()
        guard wait, let doneGroup else {
            if doneGroup?.wait(timeout: .now()) == .success {
                _ = slot.ended()
                finished = nil
            }
            completion?()
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = doneGroup.wait(timeout: .now() + 20)
            DispatchQueue.main.async {
                guard let self else { completion?(); return }
                if self.generation == gen, self.slot.occupied {
                    if res == .success {
                        self.finished = nil
                        let restart = self.slot.ended()
                        completion?()
                        if restart { self.start() }
                        return
                    } else {
                        print("[Exclusive Mode] engine thread did not stop within 20 s; a new start waits for it")
                        self.slot.stopTimedOut()
                        self.inboxLock.lock(); self.stopAbandoned = true; self.inboxLock.unlock()
                        Self.recoverOutput()
                    }
                }
                completion?()
            }
        }
    }

    /// Synchronous stop (used on app termination with `forTermination: true` and a short bounded teardown).
    func stop(forTermination: Bool = false) {
        guard slot.occupied else { return }
        let wait = slot.requestStop()
        inboxLock.lock(); stopRequested = true; quickQuit = forTermination; wakeEngineLoopLocked(); inboxLock.unlock()
        let limit: DispatchTime = wait ? .now() + (forTermination ? 3 : 20) : .now()
        if finished?.wait(timeout: limit) == .success {
            _ = slot.ended()
            finished = nil
        } else if wait {
            print("[Exclusive Mode] engine thread did not stop within \(forTermination ? 3 : 20) s; recovering output")
            slot.stopTimedOut()
            inboxLock.lock(); stopAbandoned = true; inboxLock.unlock()
            Self.recoverOutput()
        }
        teardownLifecycleObservers()
    }

    private func startDecoderLog() {
        stopDecoderLogProcess()
        let subID = MusicLogObserver.shared.subscribe(
            onLines: { [weak self] now, lines in
                guard let self else { return }
                var sawSoundCheck = false
                self.inboxLock.lock()
                let scaledBefore = self.soundChecks.changesSamples()
                for line in lines {
                    if let sc = SoundCheckLine.parse(line) {
                        self.soundChecks.record(sc, at: now)
                        sawSoundCheck = true
                    } else {
                        self.lineInbox.append((now, line))
                    }
                }
                if self.lineInbox.count > 1000 { self.lineInbox.removeFirst(self.lineInbox.count - 1000) }
                let scaledAfter = self.soundChecks.changesSamples()
                self.wakeEngineLoopLocked()
                self.inboxLock.unlock()
                if sawSoundCheck {
                    self.publishSoundCheck()
                    // the switch may read off in the preferences and only show here, after the check for the track ran
                    if scaledAfter != scaledBefore { MusicSettingsCheck.shared.recheck.store(1, ordering: .releasing) }
                }
            },
            onNote: { [weak self] note in
                guard let self else { return }
                self.inboxLock.lock()
                self.feedNotes.append(note)
                if self.feedNotes.count > 100 { self.feedNotes.removeFirst(self.feedNotes.count - 100) }
                self.wakeEngineLoopLocked()
                self.inboxLock.unlock()
            }
        )
        inboxLock.lock()
        if stopRequested {
            inboxLock.unlock()
            MusicLogObserver.shared.unsubscribe(subID)
            return
        }
        logSubscriptionID = subID
        inboxLock.unlock()
    }

    /// Replaces the shared `log stream` that feeds decoder lines (engine thread).
    private func restartDecoderLog(_ why: String) {
        MusicLogObserver.shared.restart(reason: why)
    }

    /// For the engine log: whether the shared stream runs and how long ago it last delivered a line.
    private func decoderFeedStatus() -> String {
        MusicLogObserver.shared.statusSummary()
    }

    // MARK: - Engine thread

    private var shouldStop: Bool { inboxLock.lock(); defer { inboxLock.unlock() }; return stopRequested }
    private var isSystemAsleep: Bool { inboxLock.lock(); defer { inboxLock.unlock() }; return systemAsleep }
    private var lastWake: MonotonicInstant? { inboxLock.lock(); defer { inboxLock.unlock() }; return lastWakeAt }
    private var sleeps: Int { inboxLock.lock(); defer { inboxLock.unlock() }; return sleepCount }
    private func slept(since start: Int) -> Bool { SleepCross.happened(asleep: isSystemAsleep, sleeps: sleeps, atStart: start) }

    /// Asked before the DAC is taken or started: true stops that, and marks the failure as sleep's.
    private func stopForSleep(_ what: String) -> Bool {
        guard isSystemAsleep else { return false }
        log("the Mac is going to sleep; not \(what)")
        sleepAborted = true
        return true
    }

    /// Resets every piece of per-run engine state so a stop()/start() cycle never inherits stale state.
    private func resetRunState() {
        ls = 0; dac = 0; dacUID = ""; defaultBefore = 0; dacOut = 0
        dacStreamStart = 0; dacStreamChCount = 0; dacStereo = (0, 1)
        procA = nil; procB = nil; hogged = false; nonMixable = false; priorPhysicalFormat = nil
        curRate = 0; playing = false; lastTrackID = nil
        decoderRates = []; preRollLines = []
        lossyTrackAt = nil; lossyStartAt = nil; pendingUpgrade = nil
        armAt = nil; armedAt = nil; lateArmAt = nil; armForSkip = false
        gridLast = .zero; gridLastAt = .distantPast
        gridMeter = GridDepthMeter(); lastDecoderLineAt = .distantPast
        lastInfoAt = .distantPast; noticeTap = nil
        logBits = nil
        depthFromLine = false; depthAdopted = false; decisionLineAt = nil
        takeBackLine = false; takeBackLossyAt = nil; ownLosslessLine = false; wantBits = nil; appliedWant = nil
        sourceLossy = false; sourceKnown = true; trackStartedLossy = false
        upgradedToLossless = false; newestDecoderLossy = false; gridInferredLossy = false; lossyRendition = false; skipLineAt = nil
        latchedAt = nil; gatePending = false; lastNewTrackAt = nil; ownLinesUntil = nil
        trackRate = nil; musicRateUnverified = false; awaiting = nil
        gateMarkedAt = nil; gateWaitsForMusic = false; regateOnSilence = false
        steppedAside = false; steppedAsideForSleep = false; idleSince = nil
        resumeInfo = nil; resumeHeldForSleep = false; resumeRetryAt = nil; leftPaused = false; musicListWrong = false
        sleepPause = SleepPause()
        mutedRetryAt = .distantPast; missingDACUntil = .distantPast
        guardAwaitsFormat = false
        bMutedCycles.store(0, ordering: .relaxed); loggedMutedCycles = 0; mutedLoggedAt = .distantPast
        dacMissingLogged = false; missingLSUntil = .distantPast
        musicOnlyPID = 0; alertsBefore = 0; musicOnlyMissingLogged = false
        othersDevice = 0; othersChoice = nil; othersDone = nil; othersLaunched = nil
        strayMarkerAt = nil; setUpAt = nil; inputSeen = false; inRoutine = false
        deferredTrackNotice = nil; deferredPausedAt = nil; transientScalarLogged = false
        switches = 0; scriptRate = 0; reportedLatency = -1
        overshootLogged = nil; ditherLogged = nil; softwareVolumeLogged = nil
        settingsCheckDue = true
        // #142: the engine is reused across stop() and start(): audio left in the ring, its last nonzero frame and the
        // announced track belong to the run before
        ring.trim(keep: 0); lastNZ.store(0, ordering: .releasing); announcedTrack = nil
        softGain = 1; cutFadeGain = 1; cutFadeAction = 0; bPlaying = false; zeroRun = 0; gapRun = 0
        dropInput.store(0, ordering: .releasing)
        marker.store(-1, ordering: .releasing); atBoundary.store(0, ordering: .releasing)
        command.store(0, ordering: .releasing); releaseOf.store(-1, ordering: .releasing); latchZeros.store(0, ordering: .releasing)
        gate.store(0, ordering: .releasing); trimIdle.store(0, ordering: .releasing)
        refill.store(0, ordering: .releasing); trimToTarget.store(0, ordering: .releasing)
        formatDirty.store(0, ordering: .releasing)
        physicalSig.store(0, ordering: .releasing)
        outFormat.store(0, ordering: .releasing)
        inboxLock.lock(); restoreRequest = nil; inboxLock.unlock()
    }

    private func waitWhileIdleUntilStop() {
        stopDecoderLogProcess()
        inboxLock.lock()
        infoInbox = []; lineInbox = []; feedNotes = []
        while !stopRequested {
            inboxLock.wait(until: Date().addingTimeInterval(0.5))
            if !infoInbox.isEmpty || !lineInbox.isEmpty || !feedNotes.isEmpty {
                infoInbox = []; lineInbox = []; feedNotes = []
            }
        }
        inboxLock.unlock()
    }

    private func run() {
        defer { othersBuild.abandon() } // every exit: a player still being built has no loop left to take it
        resetRunState()
        // turned off, also before set-up succeeded: a "Music paused" notice from a failed take-back no longer applies
        defer { leftPaused = false; FormatGuardWatcher.shared.clearMusicPaused() }
        FormatGuardWatcher.shared.setRestoreHandler { [weak self] request in
            guard let self else { return }
            self.inboxLock.lock(); self.restoreRequest = request; self.wakeEngineLoopLocked(); self.inboxLock.unlock()
        }
        defer { FormatGuardWatcher.shared.setRestoreHandler(nil) }
        log.start()
        log("engine started (virtual device)")
        if let note = UserDefaults.standard.string(forKey: Self.recoveryNoteKey) {
            log(note.replacingOccurrences(of: "[Exclusive Mode] ", with: "at launch: "))
            UserDefaults.standard.removeObject(forKey: Self.recoveryNoteKey)
        }
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        ticksPerSec = 1e9 * Double(tb.denom) / Double(tb.numer)
        scripts = RendererScripts()
        let rec = VRecorder.fromDefaults(log: { [unowned self] in self.log($0) })
        recorder = rec
        activeRecorder.store(rec.map { UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) } ?? 0, ordering: .releasing)
        guard checkMicrophone() else {
            activeRecorder.store(0, ordering: .releasing)
            recorder = nil
            log("engine idle until it is turned off; the output is unchanged")
            waitWhileIdleUntilStop()
            log.close()
            return
        }
        // Music's notices from before setup are stale (pastor Mac: queued while the Microphone prompt
        // waited ~5 min, then taken as a new track after setup: a switch for a track no longer playing).
        // setUp reads Music's state itself.
        inboxLock.lock(); let stale = infoInbox.count; infoInbox = []; inboxLock.unlock()
        if stale > 0 { log("dropped \(stale) Music notices from before setup") }
        // #119: Never strand Exclusive Mode silently idle if initial setUp() hits a transient window
        // (such as LSOutput.driver's 2 s LS_BlinkDevice withdrawal after an unclean previous exit, or
        // a DAC plugged in moments later). Retry immediately on kAudioHardwarePropertyDevices or every 5 s.
        while !shouldStop && !{ dacBusyAtSetUp = false; return setUp() }() {
            othersBuild.abandon()
            // another client plays to the DAC: each try moves the default output and pauses Music, so retry rarely
            let retryDelay: TimeInterval = dacBusyAtSetUp ? 60 : 5
            log("setup failed; waiting for audio devices to change or retrying in \(Int(retryDelay)) s")
            let retryAt = MonotonicInstant.now.addingTimeInterval(retryDelay)
            while !shouldStop && MonotonicInstant.now < retryAt {
                inboxLock.lock()
                let changed = devicesChanged; devicesChanged = false
                let infos = infoInbox
                infoInbox = []; lineInbox = []; feedNotes = []
                if changed {
                    inboxLock.unlock()
                    break
                }
                if !infos.isEmpty {
                    inboxLock.unlock()
                    if infos.contains(where: { playWhileWaiting($0.1) }) { break }
                    continue
                }
                if waitingPauseRetryAt.map({ MonotonicInstant.now >= $0 }) == true {
                    inboxLock.unlock()
                    if retryWaitingPause() { break }
                    continue
                }
                let rem = max(0, retryAt.timeIntervalSince(.now))
                inboxLock.wait(until: Date().addingTimeInterval(min(rem, 0.5)))
                inboxLock.unlock()
            }
            if !shouldStop {
                inboxLock.lock(); infoInbox = []; inboxLock.unlock()
            }
        }
        if shouldStop {
            othersBuild.abandon()
            activeRecorder.store(0, ordering: .releasing)
            recorder?.finish(); recorder = nil
            log("engine stopped before setup succeeded")
            log.close()
            return
        }
        var lastCheck = MonotonicInstant.now, lastPLL = MonotonicInstant.now, lastStatus = MonotonicInstant.now, lastFormatCheck = MonotonicInstant.now, lastMusicOnly = MonotonicInstant.now
        var releaseWhenIdleCached = UserDefaults.standard.bool(forKey: Defaults.kRendererReleaseWhenIdle)
        var idleLimitCached: TimeInterval = {
            let v = UserDefaults.standard.double(forKey: "RendererIdleSeconds")
            return v > 0 ? v : 60
        }()
        var lastWatchdogUptime = ProcessInfo.processInfo.systemUptime
        var lastWatchA = aCycles.load(ordering: .relaxed), lastWatchB = bCycles.load(ordering: .relaxed)
        var stallCountA = 0, stallCountB = 0
        while !shouldStop {
            pump()
            if !inRoutine, !steppedAside, let def = deferredTrackNotice {
                deferredTrackNotice = nil
                let pAt = deferredPausedAt; deferredPausedAt = nil
                handleInfo(def.info, at: def.at, alreadyPausedAt: pAt)
            }
            // Handle macOS sleep/wake and coreaudiod restart notifications cleanly
            inboxLock.lock()
            let doSleep = sleepRequested; sleepRequested = false
            let doWake = wakeRequested; wakeRequested = false
            let doRestart = serviceRestarted; serviceRestarted = false
            let restore = restoreRequest; restoreRequest = nil
            inboxLock.unlock()
            if doRestart, !inRoutine {
                log("coreaudiod restarted; rebuilding virtual device and DAC")
                removeFormatListener()
                procA = nil; procB = nil; hogged = false; nonMixable = false
                retiredA.clear(); inputHeld.store(0, ordering: .releasing)
                tearDownDAC()
                if isSystemAsleep { // no DAC set-up during sleep: the wake does it (procA is nil)
                    steppedAside = true; steppedAsideForSleep = true
                    continue
                }
                steppedAside = false; steppedAsideForSleep = false
                // before setUp(): a notice it posts stays
                leftPaused = false
                FormatGuardWatcher.shared.clearMusicPaused()
                _ = waitPlain(5) { Self.findDevice() != nil || self.shouldStop }
                if !shouldStop, !setUp() {
                    if sleepAborted { steppedAside = true; steppedAsideForSleep = true } // the wake sets up
                    else { missingLSUntil = MonotonicInstant.now.addingTimeInterval(5) }
                }
                lastWatchdogUptime = ProcessInfo.processInfo.systemUptime
                lastWatchA = aCycles.load(ordering: .relaxed); lastWatchB = bCycles.load(ordering: .relaxed)
                stallCountA = 0; stallCountB = 0
                continue
            }
            if doSleep, !inRoutine, !steppedAside {
                log("system going to sleep; stepping aside to release DAC")
                steppedAsideForSleep = true
                stepAside(after: 0)
                // both pending (the engine was busy across the whole sleep): the wake is still to be handled
                if doWake { inboxLock.lock(); wakeRequested = true; inboxLock.unlock() }
                continue
            }
            // a wake left over from before a newer willSleep is not one
            if doWake, !inRoutine, !isSystemAsleep {
                log("system woke from sleep; verifying audio devices")
                resetLock()
                lastWatchdogUptime = ProcessInfo.processInfo.systemUptime
                lastWatchA = aCycles.load(ordering: .relaxed); lastWatchB = bCycles.load(ordering: .relaxed)
                stallCountA = 0; stallCountB = 0
                if steppedAsideForSleep {
                    steppedAsideForSleep = false
                    if procA == nil || CA.string(ls, kAudioDevicePropertyDeviceUID) != Self.deviceUID {
                        // before setUp(), which can find the device under a new id: the old callback is
                        // registered on this one. While it can't be removed, setUp() gives the output back.
                        retireA()
                        if !setUp() {
                            steppedAside = false // or checkDevicesAndMusic never retries
                            missingLSUntil = MonotonicInstant.now.addingTimeInterval(5)
                        }
                    }
                } else if procB != nil {
                    checkFormat()
                }
                if probeOwed {
                    probeOwed = false
                    if steppedAside, procA != nil {
                        probeAfterStepAside()
                        if resumeInfo == nil { othersToDACWhileIdle() } // else the take-back is next
                    }
                }
            }
            if let restore { handleFormatGuardRestore(restore) }
            recorder?.drain()
            let now = MonotonicInstant.now
            let uptime = ProcessInfo.processInfo.systemUptime
            if uptime - lastWatchdogUptime >= 2 {
                lastWatchdogUptime = uptime
                let curA = aCycles.load(ordering: .relaxed), curB = bCycles.load(ordering: .relaxed)
                if !steppedAside && !inRoutine && !dacMissingLogged {
                    if let pB = procB, mayUse(dac) { // never restart B on a DAC another process holds
                        if curB == lastWatchB {
                            stallCountB += 1
                            if stallCountB >= 2 {
                                stallCountB = 0
                                log("IOProc B stalled (cycles stuck at \(curB)); restarting B")
                                var bst = noErr
                                let asked = FormatGuard.restart(mayStart: { self.mayUse(self.dac) }, stop: { AudioDeviceStop(self.dac, pB) },
                                                                start: { bst = AudioDeviceStart(self.dac, pB) })
                                log("IOProc B restart: \(asked ? "\(bst)" : "refused, another process holds the DAC")")
                                resetLock()
                                if bst != noErr { follow(dac) }
                            }
                        } else {
                            stallCountB = 0
                        }
                    } else { stallCountB = 0 }
                    if let pA = procA, inputSeen {
                        if curA == lastWatchA {
                            stallCountA += 1
                            if stallCountA >= 2 {
                                stallCountA = 0
                                log("IOProc A stalled (cycles stuck at \(curA)); restarting A")
                                AudioDeviceStop(ls, pA)
                                let ast = AudioDeviceStart(ls, pA)
                                log("IOProc A restart: \(ast)")
                                if ast != noErr {
                                    log("IOProc A did not restart; rebuilding it")
                                    retireA()
                                    if !startLS() {
                                        retireA() // created but not started
                                        missingLSUntil = .distantPast // checkDevicesAndMusic sets up again
                                    }
                                }
                                resetLock()
                            }
                        } else {
                            stallCountA = 0
                        }
                    } else { stallCountA = 0 }
                } else {
                    stallCountA = 0; stallCountB = 0
                }
                lastWatchA = curA; lastWatchB = curB
            }
            if now.timeIntervalSince(lastCheck) >= 1 {
                lastCheck = now
                releaseWhenIdleCached = UserDefaults.standard.bool(forKey: Defaults.kRendererReleaseWhenIdle)
                let v = UserDefaults.standard.double(forKey: "RendererIdleSeconds")
                idleLimitCached = v > 0 ? v : 60
                checkDevicesAndMusic()
                followOthersChoice()
            }
            // Music relaunched (new pid): its first audio must not go to the speakers for long
            if now.timeIntervalSince(lastMusicOnly) >= 0.25 { lastMusicOnly = now; if !inRoutine { syncMusicOnly() } }
            tickLatchAndGate()
            if formatDirty.load(ordering: .acquiring) != 0 || now.timeIntervalSince(lastFormatCheck) >= 1 { lastFormatCheck = now; checkFormat() }
            // not while a skip made during a switch waits for its turn: the upgrade is the skipped track's, and its
            // switch took the engine's own pause for the listener's and left Music paused at the wrong rate
            if let up = pendingUpgrade, playing, !inRoutine, deferredTrackNotice == nil {
                pendingUpgrade = nil
                restartGridAwaiting(SourceInference.lossyRenditionAwait)
                adoptUpgrade(up)
                if let r = neededRate(up.rate) {
                    log("lossless decoder at \(up.rate) Hz after a lossy start or Music's rate for a stream; switching again")
                    switchRate(r, name: "(lossless upgrade)", tPlay: MonotonicInstant.now)
                }
            }
            if now.timeIntervalSince(lastPLL) >= 0.5 { lastPLL = now; pll(); steerOthers(); checkGrid() }
            else if steppedAside { others.setGain(othersGain) } // a volume key: sooner than the next steer
            if playing { idleSince = nil } else if idleSince == nil { idleSince = now }
            let isp = OvershootProtection.shared.isOn
            if isp != overshootLogged {
                if overshootLogged != nil || isp { log("inter-sample overshoot protection \(isp ? "on: output -3.0 dB, not bit-perfect" : "off: output unchanged")") }
                overshootLogged = isp
            }
            let dth = TPDFDither.shared.isOn
            if dth != ditherLogged {
                if ditherLogged != nil || dth { log("TPDF dither \(dth ? "on: integer output under 32 bits is dithered when it can't be written exactly" : "off")") }
                ditherLogged = dth
            }
            let swv = SoftwareVolume.shared.isOn
            if swv != softwareVolumeLogged {
                if softwareVolumeLogged != nil || swv { log("software volume \(swv ? "on: a DAC with no volume control follows the volume keys; below 0 dB the output is not bit-perfect" : "off: output unchanged")") }
                softwareVolumeLogged = swv
                volume.softwareVolumeChanged()
            }
            if resumeHeldForSleep, !steppedAside { resumeInfo = nil; resumeHeldForSleep = false } // set up at wake
            if let r = resumeInfo {
                let crossed = resumeHeldForSleep || HeldPlay.crossedSleep(noticeAt: r.at, lastWakeAt: lastWake)
                switch HeldPlay.decide(asleep: isSystemAsleep, heldForSleep: crossed, pausedByEngine: r.pausedByEngine,
                                       liveState: scripts.playerState()) {
                case .hold:
                    if !resumeHeldForSleep { log("playback began while the Mac goes to sleep; the take-back waits for the wake") }
                    resumeHeldForSleep = true
                case .drop:
                    log("Music is not playing after the wake; staying stepped aside")
                    resumeInfo = nil; resumeHeldForSleep = false
                case .take:
                    // a held notice's time is from before the sleep
                    let at = crossed ? MonotonicInstant.now : r.at
                    resumeInfo = nil; resumeHeldForSleep = false
                    resumeFromIdle(r.info, at: at)
                }
            }
            if !steppedAside, !inRoutine, !playing, let since = idleSince, releaseWhenIdleCached {
                if now.timeIntervalSince(since) >= idleLimitCached { stepAside(after: idleLimitCached) }
            }
            if !inRoutine, settingsCheckDue || MusicSettingsCheck.shared.recheck.exchange(0, ordering: .acquiringAndReleasing) != 0 {
                settingsCheckDue = false
                MusicSettingsCheck.shared.check(scripts, musicRunning: musicRunning(), log: { [unowned self] in self.log($0) })
            }
            if now.timeIntervalSince(lastStatus) >= 30 {
                lastStatus = now
                // wall clock and clock-lock state: the overnight coffee log needed both
                let dacScalar = stampB.get().map { String(format: "%.6f", $0.2) } ?? "-"
                let mutedCount = bMutedCycles.load(ordering: .relaxed)
                let clock = procB == nil ? "stepped aside" : phase0 != nil ? "locked" : waitingForScalar ? "waiting (DAC scalar not steady, following it)" : "not locked"
                log("\(Int(curRate)) Hz fill \(ring.fill) scalar \(String(format: "%.9f", lsScalar)) under \(ring.underruns.load(ordering: .relaxed)) over \(ring.overruns.load(ordering: .relaxed))\(mutedCount > 0 ? " muted \(mutedCount)" : ""); clock \(clock), DAC scalar \(dacScalar); \(RendererLog.wallClock.string(from: Date()))")
                if musicOnlyPID != 0 { log("music only: \(musicOnlyStatus())") }
            }
            // Adaptive condition wait: wakes immediately on inbox/stop/sleep/format events without 100 Hz idle polling.
            let urgent = gatePending || awaiting != nil || armAt != nil || armedAt != nil || latchedAt != nil
                || pendingUpgrade != nil || (resumeInfo != nil && !resumeHeldForSleep) || deferredTrackNotice != nil || marker.load(ordering: .relaxed) >= 0
                || formatDirty.load(ordering: .relaxed) != 0 || recorder != nil
            let sleepInterval: TimeInterval = urgent ? 0.01 : (steppedAside || !playing ? 0.25 : 0.05)
            inboxLock.lock()
            if !stopRequested && infoInbox.isEmpty && lineInbox.isEmpty && feedNotes.isEmpty
                && !sleepRequested && !wakeRequested && !serviceRestarted && restoreRequest == nil {
                inboxLock.wait(until: Date().addingTimeInterval(sleepInterval))
            }
            inboxLock.unlock()
        }
        tearDown(restoreDefault: true, resumeMusic: true)
        // Both IOProcs are stopped and destroyed by tearDown(); safe to detach and finalize recorder.
        activeRecorder.store(0, ordering: .releasing)
        MusicSettingsCheck.shared.clear()
        recorder?.finish()
        recorder = nil
        log("engine stopped")
        log.close()
    }

    /// Reading the virtual device's input needs the Microphone permission. Nothing is touched until
    /// it is answered: on the first launch of a new copy (Babyface bench) the default was already the
    /// virtual device while the prompt was open, each HAL call on its input blocked ~60 s, and setup
    /// failed after 3.5 min of silence. Without the permission the engine stays idle and the output
    /// is left as it was.
    private func checkMicrophone() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            log("microphone permission: granted")
            return true
        case .notDetermined:
            log("microphone permission: not determined; asking, and leaving the output alone until it is answered")
            final class Answer: @unchecked Sendable { var granted = false }
            let answer = Answer(), done = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { ok in answer.granted = ok; done.signal() }
            while done.wait(timeout: .now() + 0.2) == .timedOut {
                if shouldStop { log("turned off while the microphone prompt was open"); return false }
            }
            log("microphone permission \(answer.granted ? "granted" : "denied")")
            return answer.granted
        default:
            log("microphone permission DENIED: the engine can't read the virtual device. Allow Nativerate in System Settings > Privacy & Security > Microphone, then turn the engine off and on.")
            return false
        }
    }

    /// Drains the inbox; call instead of sleeping while waiting for Music's notifications.
    private func pump() {
        inboxLock.lock()
        let infos = infoInbox, lines = lineInbox, notes = feedNotes
        infoInbox = []; lineInbox = []; feedNotes = []
        inboxLock.unlock()
        for n in notes { log(n) }
        // in arrival order: a track's decoder line usually comes just before its Playing
        var events = infos.map { (at: $0.0, info: Optional($0.1), line: String?.none) } + lines.map { (at: $0.0, info: nil, line: Optional($0.1)) }
        events.sort { $0.at < $1.at }
        for e in events {
            if let info = e.info { handleInfo(info, at: e.at) } else if let line = e.line { handleLine(line, at: e.at) }
        }
    }

    private func wait(_ seconds: TimeInterval, until done: () -> Bool = { false }) -> Bool {
        let end = MonotonicInstant.now.addingTimeInterval(seconds)
        while MonotonicInstant.now < end {
            if done() { return true }
            pump()
            recorder?.drain()
            inboxLock.lock()
            if !stopRequested && infoInbox.isEmpty && lineInbox.isEmpty {
                let rem = max(0, end.timeIntervalSince(.now))
                inboxLock.wait(until: Date().addingTimeInterval(min(rem, 0.015)))
            }
            inboxLock.unlock()
        }
        return done()
    }

    // MARK: - Setup and teardown

    /// `managePlayback` false: the caller paused Music and decides whether it plays again.
    private func setUp(skipIfDACBusy: Bool = false, managePlayback: Bool = true) -> Bool {
        let prev = inRoutine
        inRoutine = true
        dacHeldAtSetUp = false
        sleepAborted = false
        defer { inRoutine = prev }
        if stopForSleep("setting up") { return false }
        // #119: LSOutput.driver blinks offline for 2 s (LS_BlinkDevice) 3 s after a crashed prior renderer
        // exits. Wait up to 6 s for it to reappear before declaring setup failed.
        var foundDevice = Self.findDevice()
        if foundDevice == nil {
            let tWait = MonotonicInstant.now
            log("virtual device not found; waiting up to 6 s for it to appear")
            _ = waitPlain(6) {
                if self.shouldStop { return true }
                foundDevice = Self.findDevice()
                return foundDevice != nil
            }
            if foundDevice != nil {
                log("virtual device appeared after \(ms(tWait))")
            }
        }
        guard let l = foundDevice else {
            log("virtual device not found after 6 s")
            restoreIfStranded() // discovery reads the UID; the default can still be on the device
            return false
        }
        ls = l
        // hands the output back after a failure; Music is paused around it, and resumed only if that is ours to do
        func giveBack(resume: Bool) {
            if !managePlayback { _ = scripts.pauseIfPlaying() } // a Play made during set-up
            tearDown(restoreDefault: true, resumeMusic: managePlayback && resume)
        }
        // no new IOProc A while an old one is left, so the output must not stay on a device nothing plays out
        guard retryRetiredA() else {
            log("old IOProc A still registered; not moving the default output")
            giveBack(resume: CA.defaultOutput() == ls)
            return false
        }
        guard let d = chooseDAC() else { log("no output device to play to"); return false }
        // before the default output moves: nothing is written to a DAC another process holds
        if !mayUse(d) {
            log("DAC held by another process (\(CA.hogStatus(d))); not taking it")
            dacBusyAtSetUp = true
            dacHeldAtSetUp = true
            dac = d; dacUID = CA.string(d, kAudioDevicePropertyDeviceUID)
            if CA.defaultOutput() == ls { giveBack(resume: true) }
            return false
        }
        // periodic retry: the DAC may have become busy while we waited for the virtual device; check again
        // before the default output moves, so system audio keeps its working route
        if skipIfDACBusy, CA.runningSomewhere(d) {
            log("DAC in use by another client; not moving the default output")
            dacBusyAtSetUp = true
            return false
        }
        // read before attaching: coreaudiod may move the default as soon as the device is eligible
        if CA.defaultOutput() != ls { defaultBefore = CA.defaultOutput() }
        // Music is isolated before the attach makes the device eligible as the default (no other app's audio
        // may reach Music's channels), and checked again after it: the attach cancels the plug-in's pending
        // detach of a crashed run, which clears 'LSmx'. Before Music is touched: a failed check, retried
        // every 5 s, leaves playback alone
        guard MusicIsolation.attachIsolated(isolate: { syncMusicOnly(allowBeforeStart: true) }, attach: { attach(true) }) else {
            log("music only: couldn't isolate Music; not moving the default output")
            // a crash or rebuild can have left the default on the virtual device, which nothing reads now:
            // hand it back, pausing and resuming Music only in that case
            giveBack(resume: CA.defaultOutput() == ls)
            return false
        }
        let playingNow = musicPlaying()
        // a take-back (managePlayback false) has its own held Play
        let wasPlaying = managePlayback ? sleepPause.playAfterSetUp(playing: playingNow, liveState: scripts.playerState()) : playingNow
        if wasPlaying {
            _ = scripts.pause()
            _ = wait(1) { !self.playing || self.shouldStop }
        }
        // a play while the DAC comes up (up to 12 s) waits at the gate
        playing = false
        gatePending = true; gateMarkedAt = nil; gate.store(1, ordering: .releasing); trimIdle.store(1, ordering: .releasing)
        UserDefaults.standard.removeObject(forKey: Self.pendingDefaultKey) // a crash from here needs the full recovery
        UserDefaults.standard.set(true, forKey: Self.ownsOutputKey)
        if CA.defaultOutput() != ls { log("default output -> virtual device: \(CA.setDefaultOutput(ls))") }
        guard startLS(), setUpDAC(d) else {
            if sleepAborted && managePlayback { sleepPause.abandoned(wasPlaying: wasPlaying) }
            giveBack(resume: wasPlaying && !sleepAborted) // no Play into a Mac going to sleep
            return false
        }
        // a rebuilt route is live: a drop or step-aside left from before the rebuild would keep it silent
        dropInput.store(0, ordering: .releasing)
        steppedAside = false; steppedAsideForSleep = false
        if wasPlaying && managePlayback {
            if isOutMuted {
                log("set-up: the output is muted; Music stays paused")
            } else {
                playChecked()
            }
        }
        return true
    }

    /// The device chosen in the menu's Selected Device, if one is chosen and present (never the
    /// virtual device). The engine plays to it instead of the default output.
    private func selectedDAC() -> AudioObjectID? {
        guard let uid = Defaults.selectedDeviceUIDValue, uid != Self.deviceUID else { return nil }
        return CA.devices().first { CA.string($0, kAudioDevicePropertyDeviceUID) == uid && CA.hasOutput($0) }
    }

    /// The Selected Device, else the device Music played to before: the default output, or the saved
    /// DAC if the default is already the virtual device (an earlier run didn't restore it), or the
    /// system's fallback.
    private func chooseDAC() -> AudioObjectID? {
        if let s = selectedDAC() { return s }
        let d = CA.defaultOutput()
        if d != ls, d != 0 { return d }
        if let uid = UserDefaults.standard.string(forKey: Self.dacUIDKey),
           let saved = CA.devices().first(where: { CA.string($0, kAudioDevicePropertyDeviceUID) == uid }) { return saved }
        return Self.fallbackOutput(excluding: ls)
    }

    /// False while another process holds `d` or its owner can't be read: no write to it, no play into it.
    private func mayUse(_ d: AudioObjectID) -> Bool { FormatGuard.mayRestore(CA.hogStatus(d), ownPid: getpid()) }

    private func tellMusicPaused(_ outcome: FailedTakeBack, _ d: AudioObjectID) {
        FormatGuardWatcher.shared.postMusicPaused(outcome, dacName: d != 0 ? CA.string(d, kAudioObjectPropertyName) : "the DAC")
    }

    /// Every Play the engine sends: asks right now who holds the device it would be heard on. nil when
    /// refused (Music stays paused, and the user is told), else whether Music took the command.
    private func playIfAllowed() -> Bool? {
        let heard = FormatGuard.heardOn(currentDefault: CA.defaultOutput(), ls: ls, dac: dac)
        guard heard != 0, mayUse(heard) else {
            log("  not playing Music: another process holds the output, or its owner can't be read")
            if !shouldStop { tellMusicPaused(heard != 0 && CA.hogOwner(heard) > 0 ? .heldByOther : .otherOutput, heard) }
            return nil
        }
        return scripts.play()
    }

    /// A Music notice while set-up waits for a held DAC (see `WaitingPlay`). True: the DAC is free, set up now.
    private func playWhileWaiting(_ info: [AnyHashable: Any]) -> Bool {
        guard dacHeldAtSetUp, info["Player State"] as? String == "Playing", let d = chooseDAC() else { return false }
        waitingPauseRetryAt = nil
        switch WaitingPlay.decide(dacHeld: !mayUse(d), liveState: scripts.playerState()) {
        case .ignore:
            return false
        case .setUpNow:
            log("playback began and the DAC is free again; setting up now")
            dacHeldAtSetUp = false
            FormatGuardWatcher.shared.clearMusicPaused()
            return true
        case .pause:
            log("playback began while another process holds the DAC; pausing Music")
            let sent = scripts.pauseIfPlayingStatus()
            // not `confirmPause`: it pumps, and a queued Playing notice handled inside it sends a second pause
            let confirmation = StallPolicy.PauseConfirmation.confirm(
                firstStatus: sent.status ?? noErr, sentAt: MonotonicInstant.now, now: { MonotonicInstant.now },
                sleep: { Thread.sleep(forTimeInterval: $0) }, state: { self.scripts.playerState() },
                resend: { self.scripts.pauseStatus() }, cancelled: { self.shouldStop })
            if !WaitingPlay.tellIfPaused(confirmation.paused, tell: { tellMusicPaused(CA.hogOwner(d) > 0 ? .heldByOther : .otherOutput, d) }) {
                log("  pause NOT confirmed (AppleEvent status \(confirmation.statuses)); sending it again while the DAC is held")
                waitingPauseRetryAt = MonotonicInstant.now.addingTimeInterval(5)
            }
            return false
        }
    }

    /// Music posts no second Playing after a pause that failed: it is sent again while the DAC is held.
    /// True: the DAC is free, set up now.
    private func retryWaitingPause() -> Bool {
        guard let at = waitingPauseRetryAt, MonotonicInstant.now >= at else { return false }
        waitingPauseRetryAt = nil
        return playWhileWaiting(["Player State": "Playing"])
    }

    /// Play again after the engine's own pause, unless B is muted or the DAC is not ours to play to.
    private func playAgain() {
        if isOutMuted { updateOutFormat() }
        guard !isOutMuted else {
            log("  not playing Music again: the output is muted")
            return
        }
        _ = playIfAllowed()
    }

    /// True when the DAC setUp would use is playing for, or held by, another client. The periodic retry checks this
    /// before setUp(), which moves the default output to the virtual device before it sees the busy DAC.
    private func dacBusyForOthers() -> Bool {
        guard procB == nil, let d = chooseDAC() else { return false }
        return FormatGuard.isBusy(CA.hogStatus(d), running: CA.runningSomewhere(d), ownPid: getpid())
    }

    /// IOProc A: the virtual device's loopback input -> ring.
    private func startLS() -> Bool {
        guard retryRetiredA() else { log("IOProc A not started: the old one is still registered"); return false }
        var st = CA.setScalar(ls, 1.0, Self.kRateScalar)
        lsScalar = 1
        log("virtual device \(ls) @ \(CA.nominal(ls)) Hz; scalar reset \(st)")
        var proc: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&proc, ls, nil) { [unowned self] _, inInput, inTime, _, _ in
            self.renderA(inInput, inTime)
        }
        guard st == noErr, let proc else { log("IOProc A: \(st)"); return false }
        procA = proc
        log("A: output streams off: \(CA.streamUsageOff(ls, proc, kAudioObjectPropertyScopeOutput))")
        st = AudioDeviceStart(ls, proc)
        log("start A: \(st)")
        return st == noErr
    }

    /// Gives the output back while it is left on the virtual device with no IOProc A to play it out.
    private func restoreIfStranded() {
        guard RetiredIOProcs<AudioDeviceIOProcID>.isStranded(current: CA.defaultOutput(), ls: ls,
                                                              uid: CA.string(ls, kAudioDevicePropertyDeviceUID),
                                                              ourUID: Self.deviceUID) else { return }
        log("the default output is left on the virtual device; giving it back")
        tearDown(restoreDefault: true, resumeMusic: false)
    }

    // MARK: Retiring IOProc A

    private func retireA() {
        guard let p = procA else { return }
        procA = nil
        // the one way an IOProc A is removed: input stays closed until every retired one is gone
        inputHeld.store(1, ordering: .releasing)
        releaseInput(if: retiredA.retire((ls, p), remove: removeIOProcA))
    }

    /// True when no old IOProc A is left.
    private func retryRetiredA() -> Bool {
        if retiredA.isClear { return true }
        let clear = retiredA.retry(remove: removeIOProcA)
        if clear { log("old IOProc A removed") }
        releaseInput(if: clear)
        return clear
    }

    private func releaseInput(if clear: Bool) {
        if clear { inputHeld.store(0, ordering: .releasing) }
    }

    private func removeIOProcA(_ old: (device: AudioObjectID, proc: AudioDeviceIOProcID)) -> Bool {
        let stop = AudioDeviceStop(old.device, old.proc), destroy = AudioDeviceDestroyIOProcID(old.device, old.proc)
        let removed = RetiredIOProcs<AudioDeviceIOProcID>.isRemoved(stop: stop, destroy: destroy,
                                                                    uid: CA.string(old.device, kAudioDevicePropertyDeviceUID),
                                                                    ourUID: Self.deviceUID, device: old.device, listed: CA.devices())
        if !removed { log("old IOProc A not removed: stop \(stop), destroy \(destroy); input stays closed") }
        return removed
    }

    /// Hog + non-mixable on the DAC, virtual device at the DAC's rate, IOProc B on the DAC.
    private func setUpDAC(_ d: AudioObjectID) -> Bool {
        // before the hog: macOS moves alert sounds off a hogged device by itself (pastor Mac: to the
        // speakers, and back on release), so what the user had is only visible now
        alertsBefore = CA.systemOutput()
        dac = d
        dacUID = CA.string(d, kAudioDevicePropertyDeviceUID)
        UserDefaults.standard.set(dacUID, forKey: Self.dacUIDKey)
        guard let selected = CA.selectPreferredOutputStream(d) else { log("DAC has no output stream"); return false }
        dacOut = selected.stream
        dacStreamStart = selected.startChannel
        dacOutStartingChannel = Self.startingChannel(dacOut)
        dacStreamChCount = selected.channelCount
        dacStereo = (selected.left, selected.right)
        let wgNote = CA.ioThreadWorkgroup(d) != nil ? "os_workgroup active" : "no os_workgroup"
        log("DAC \(CA.string(d, kAudioObjectPropertyName)) (\(dacUID)) @ \(CA.nominal(d)) Hz, stream \(dacOut) (ch \(dacStreamStart + 1)-\(dacStreamStart + dacStreamChCount), stereo \(dacStereo.0 + 1)/\(dacStereo.1 + 1)), hog owner \(CA.hogOwner(d)), my pid \(getpid()), \(wgNote)")
        // Coffee bench (DragonFly Black): taken right after Music had played to it directly (the
        // idle step-aside's resume), start B blocked 7.3 s and failed (35), every time. Let another
        // client's IO wind down first.
        if CA.runningSomewhere(d) {
            let t = MonotonicInstant.now
            var stopped = waitPlain(2) { !CA.runningSomewhere(d) }
            log("DAC was still running for another client; \(stopped ? "stopped" : "STILL running") after \(ms(t))")
            // Coffee, 08:13:59 (take-back) and 08:17:13 (Exclusive Mode turned on): Music's stream to
            // the DAC was still running after 2 s; hog and the non-mixable format went ahead and the
            // left channel was distorted for as long as the engine held the DAC (clean with Exclusive
            // Mode off). Pause Music again and wait; never take a DAC another client still plays to.
            if !stopped {
                _ = scripts.pause()
                let t2 = MonotonicInstant.now
                stopped = waitPlain(3) { !CA.runningSomewhere(d) }
                log("paused Music again: DAC \(stopped ? "stopped" : "STILL running") after \(ms(t2))")
                if !stopped {
                    log("not taking the DAC while another client plays to it")
                    dacBusyAtSetUp = true
                    return false
                }
            }
        }
        if stopForSleep("taking the DAC") { return false }
        let hog = CA.acquireHog(d, pid: getpid())
        hogged = hog.after == .owned(getpid())
        // shared mode is for a free DAC or one without hog mode (Bluetooth, AirPlay), never another's
        guard FormatGuard.mayRestore(hog.after, ownPid: getpid()) else {
            log("hog DAC: \(hog.status); not taking a DAC another process holds (\(hog.after)), nothing written to it")
            dacBusyAtSetUp = true
            dacHeldAtSetUp = true
            return false
        }
        log("hog DAC: \(hog.status), \(hogged ? "hogged" : "NOT hogged (shared mode, mixable; \(hog.after))")")
        RendererOutput.shared.set(dacName: CA.string(d, kAudioObjectPropertyName), id: d)
        RendererOutput.shared.set(exclusive: hogged, nonMixable: nonMixable)
        FormatGuardWatcher.shared.begin(dac: d, stream: dacOut, name: CA.string(d, kAudioObjectPropertyName), rate: CA.nominal(d))
        mutedRetryAt = .distantPast
        dacMissingLogged = false
        let dacNominal = CA.nominal(d)
        let lsRates = CA.nominalRates(ls)
        let rate: Float64
        if lsRates.contains(dacNominal), dacFormat(dacNominal) != nil {
            rate = dacNominal
        } else if let common = DACFormatPolicy.selectRate(
            target: dacNominal > 0 ? dacNominal : 44100,
            available: CA.availablePhysicalFormats(dacOut),
            nominalRates: CA.nominalRates(d),
            allowedRates: Set(lsRates),
            allowNonMixable: hogged,
            requireSupportedOutput: true,
            preferMultiples: Defaults.preferSampleRateMultiples
        ) {
            log("DAC started at \(Int(dacNominal)) Hz (unsupported by virtual device or stream); switching both to common rate \(Int(common)) Hz")
            rate = common
        } else {
            log("DAC has no supported sample rate in common with virtual device (DAC @ \(Int(dacNominal)) Hz, virtual rates \(lsRates.map { Int($0) }))")
            FormatGuardWatcher.shared.end()
            return false
        }
        priorPhysicalFormat = CA.physicalFormat(dacOut).map { (dacOut, $0) }
        // a DAC that is not hogged can be taken at any moment: ask again before each write and start
        let mayWrite = { [unowned self] in self.mayUse(d) }
        applyRate(rate, mayWriteDAC: { !self.isSystemAsleep && mayWrite() })
        var restartRefused = false // B stays stopped then, even if the owner lets go again
        func takenByAnother() -> Bool {
            if !restartRefused && mayWrite() { return false }
            log("another process took the DAC during set-up; not playing to it")
            dacBusyAtSetUp = true
            FormatGuardWatcher.shared.end()
            return true
        }
        if takenByAnother() { return false }
        var proc: AudioDeviceIOProcID?
        let cst = AudioDeviceCreateIOProcIDWithBlock(&proc, d, nil) { [unowned self] _, _, _, outOutput, outTime in
            self.renderB(outOutput, outTime)
        }
        guard cst == noErr, let proc else { log("IOProc B: \(cst)"); FormatGuardWatcher.shared.end(); return false }
        procB = proc // the caller's tearDownDAC() removes it if we stop here
        if takenByAnother() { return false }
        log("B: DAC inputs off: \(CA.streamUsageOff(d, proc, kAudioObjectPropertyScopeInput))")
        bPlaying = false
        muteOutFormat() // muted until the format is confirmed, preserving current bytes/sample
        if takenByAnother() { return false }
        if stopForSleep("starting the DAC") { FormatGuardWatcher.shared.end(); return false }
        let bst = AudioDeviceStart(d, proc)
        log("start B: \(bst)")
        var settled = true
        if bst == noErr, let target = dacFormat(curRate) {
            let t = MonotonicInstant.now
            let ready = DeviceFormat.waitUntilReady(d, format: target, checkBitDepth: true, timeout: 12, cancelled: { restartRefused || self.isSystemAsleep }, stalled: {
                let asked = FormatGuard.restart(mayStart: { !self.isSystemAsleep && mayWrite() }, stop: { AudioDeviceStop(d, proc) }, start: { AudioDeviceStart(d, proc) })
                if !asked && !self.isSystemAsleep { restartRefused = true }
            }, note: { self.log($0) })
            log("DAC \(ready ? "ready" : "NOT ready") after \(ms(t)): \(CA.formats(dacOut))")
            settled = ready
        }
        if stopForSleep("finishing the DAC set-up") { FormatGuardWatcher.shared.end(); return false }
        if takenByAnother() { return false }
        volume.start(virtual: ls, dac: d) // the gain is published while B is still muted (outFormat 0)
        updateOutFormat()
        // Rearm only from a verified settled rate and a confirmed format. On a readiness timeout our own switch
        // may still complete, so the watcher stays suspended until the next switch rearms it (or the DAC is
        // released). A settled DAC with a muted B rearms when updateOutFormat() confirms the format.
        if bst != noErr {
            FormatGuardWatcher.shared.end()
        } else if settled {
            if isOutMuted {
                guardAwaitsFormat = true
            } else {
                FormatGuardWatcher.shared.expect(rate: CA.nominal(d) > 0 ? CA.nominal(d) : rate)
            }
        }
        listenForFormatChanges()
        startOthers()
        setUpAt = MonotonicInstant.now; inputSeen = false
        recorder?.segmentOut(outFrames.load(ordering: .acquiring), curRate)
        recorder?.segmentIn(inFrames.load(ordering: .acquiring), curRate)
        resetLock()
        return bst == noErr
    }

    /// Sets both devices to `rate` (the DAC in its best format for it) without waiting for the DAC.
    /// Never lets `ls` and `dac` diverge to mismatched sample rates.
    /// `mayWriteDAC` is asked right before each DAC write; a refused one is handled like a DAC error.
    private func applyRate(_ requestedRate: Float64, mayWriteDAC: () -> Bool = { true }) {
        FormatGuardWatcher.shared.suspend() // our own switch: no notice until the caller rearms with the settled rate
        guardAwaitsFormat = false
        physicalSig.store(0, ordering: .releasing) // our own format write: not a change to react to
        let lsRates = CA.nominalRates(ls)
        let rate: Float64
        if lsRates.contains(requestedRate) {
            rate = requestedRate
        } else if let common = DACFormatPolicy.selectRate(
            target: requestedRate,
            available: CA.availablePhysicalFormats(dacOut),
            nominalRates: CA.nominalRates(dac),
            allowedRates: Set(lsRates),
            allowNonMixable: hogged,
            requireSupportedOutput: true,
            preferMultiples: Defaults.preferSampleRateMultiples
        ) {
            log("requested \(Int(requestedRate)) Hz is unsupported by virtual device; using common rate \(Int(common)) Hz")
            rate = common
        } else {
            log("refusing to mismatch virtual device and DAC at \(Int(requestedRate)) Hz")
            return
        }
        if CA.nominal(ls) != rate {
            let st = CA.setNominal(ls, rate)
            let ok = waitPlain(2) { CA.nominal(self.ls) == rate }
            log("virtual device -> \(Int(rate)): \(st)\(ok ? "" : " (NOT confirmed)")")
        }
        var effectiveRate = rate
        if let f = dacFormat(rate) {
            var pf = f
            var a = CA.addr(kAudioStreamPropertyPhysicalFormat)
            let st = mayWriteDAC()
                ? AudioObjectSetPropertyData(dacOut, &a, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &pf)
                : kAudioDevicePermissionsError
            log("DAC format -> \(CA.fmt(f)): \(st)")
            if st == noErr {
                nonMixable = f.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
                appliedWant = wantBits   // a refused format is not applied
                runUserScript(rate, bits: Int(f.mBitsPerChannel))
            } else {
                let (actualPhys, _) = CA.physicalAndVirtual(dacOut)
                nonMixable = actualPhys.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
                let actualRate = CA.nominal(dac)
                if actualRate > 0 {
                    effectiveRate = actualRate
                    if CA.nominal(ls) != actualRate, lsRates.contains(actualRate) {
                        log("DAC refused \(Int(rate)) Hz; syncing virtual device back to \(Int(actualRate)) Hz: \(CA.setNominal(ls, actualRate))")
                    }
                }
            }
        } else if CA.nominal(dac) != rate {
            let nst = mayWriteDAC() ? CA.setNominal(dac, rate) : kAudioDevicePermissionsError
            log("DAC has no listed format at \(rate) Hz; nominal rate -> \(nst)")
            if nst == noErr {
                runUserScript(rate, bits: nil)
            } else {
                let actualRate = CA.nominal(dac)
                if actualRate > 0 {
                    effectiveRate = actualRate
                    if CA.nominal(ls) != actualRate, lsRates.contains(actualRate) {
                        _ = CA.setNominal(ls, actualRate)
                    }
                }
            }
        }
        RendererOutput.shared.set(exclusive: hogged, nonMixable: nonMixable)
        // the menu's DAC format is cleared here and published again by updateOutFormat once the stream is confirmed
        RendererOutput.shared.set(dacFormat: nil, bits: nil, isFloat: false)
        mutedRetryAt = .distantPast
        adoptRate(effectiveRate)
    }

    /// The state that follows the rate the DAC and the virtual device now share: shared by `applyRate`
    /// and by `checkFormat` when the DAC's rate changed outside the engine.
    /// Sets the menu's "resampled from" label from the track rate and the DAC rate that is confirmed now.
    private func publishResampled(_ effectiveRate: Float64) {
        RendererOutput.shared.set(resampledFrom: Defaults.maxSampleRate != nil ? trackRate.flatMap { $0 > effectiveRate ? $0 : nil } : nil)
    }

    private func adoptRate(_ effectiveRate: Float64) {
        curRate = effectiveRate
        publishResampled(effectiveRate)
        let margin = (SwitchGap(rawValue: UserDefaults.standard.string(forKey: Defaults.kSwitchMargin) ?? "") ?? .normal).margin
        targetFillA.store(fixedTarget ?? Int(effectiveRate * margin), ordering: .releasing)
        gapLen.store(max(Int(0.01 * effectiveRate), 1), ordering: .releasing)
        // the menu bar's rate: with Exclusive Mode on, OutputDevices' own detection is off and it only
        // re-reads a device when the default output changes, so a switch mid-session never reached it
        // (pastor Mac: "it's clearly switching but the taskbar is not")
        outputDevices.updateSampleRate(effectiveRate, bitDepth: nil)
        if others.isRunning, others.rate != effectiveRate { restartOthers("the virtual device's rate is now \(Int(effectiveRate)) Hz") }
        refreshReportedLatency()
    }

    /// Scripting menu: the regular path runs the user's script (rate, bit depth) when it sets a new
    /// rate; the engine owns rate changes while it runs, so it does the same, once per new rate.
    private func runUserScript(_ rate: Float64, bits: Int?) {
        guard rate != scriptRate else { return }
        scriptRate = rate
        guard let path = Defaults.shellScriptPathValue else { return }
        log("script: \(path) \(Int(rate))\(bits.map { " \($0)" } ?? "")")
        let devices = outputDevices
        DispatchQueue.main.async { devices.runUserScript(rate, bitDepth: bits) }
    }

    /// Non-mixable first when hogged (exclusive integer output), then the most bits. With `wantBits`
    /// set, a non-mixable format of exactly that depth comes first.
    private func dacFormat(_ rate: Float64) -> AudioStreamBasicDescription? { dacFormat(rate, want: wantBits) }

    private func dacFormat(_ rate: Float64, want: Int?) -> AudioStreamBasicDescription? {
        DACFormatPolicy.selectFormat(from: CA.availablePhysicalFormats(dacOut), rate: rate, hogged: hogged, wantBits: want)
    }

    /// Mutes B while preserving `bytes` and confirmed stream bounds so `renderB` keeps exact frame counts.
    private func muteOutFormat() {
        let cur = outFormat.load(ordering: .acquiring)
        if cur != 0 {
            let f = OutFormat(packed: cur)
            if f.bytes > 0 {
                outFormat.store(f.asMuted.packed, ordering: .releasing)
                return
            }
        }
        let bps = dacOut != 0 ? DACFormatPolicy.bytesPerSample(CA.physicalAndVirtual(dacOut).1) : 4
        let muted = OutFormat.muted(bytes: bps > 0 ? bps : 4, streamStart: dacStreamStart, streamChCount: dacStreamChCount)
        outFormat.store(muted.packed, ordering: .releasing)
    }

    /// What B writes: the IOProc sees the stream's virtual format. Right after a physical format
    /// change the virtual format can still be the old one (in the first build it read float32 while
    /// the MT 48 already ran int32 non-mixable, and B wrote float bits into an integer stream), so B
    /// stays muted until the virtual format agrees with the physical one: equal when
    /// non-mixable, float32 at the same rate when mixable.
    private func updateOutFormat() {
        muteOutFormat()
        formatDirty.store(0, ordering: .releasing)
        // the last good read, for a confirmation that fails; 0 after applyRate(), whose write is no baseline
        var seen = PhysicalFormatSignature(packed: physicalSig.exchange(0, ordering: .acquiringAndReleasing))
        syncHog()
        var pf = AudioStreamBasicDescription(), vf = AudioStreamBasicDescription()
        let end = MonotonicInstant.now.addingTimeInterval(3)
        var confirmed = false
        while MonotonicInstant.now < end {
            (pf, vf) = CA.physicalAndVirtual(dacOut)
            seen.note(pf)
            let nm = pf.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
            confirmed = pf.mSampleRate == vf.mSampleRate
                && pf.mSampleRate == curRate
                && CA.nominal(ls) == curRate // B never runs against a virtual device that is still at another rate
                && DACFormatPolicy.isSupportedFormat(vf)
                && (nm
                    ? vf.mFormatFlags == pf.mFormatFlags && vf.mBitsPerChannel == pf.mBitsPerChannel && vf.mBytesPerFrame == pf.mBytesPerFrame
                    : vf.mFormatFlags & kAudioFormatFlagIsFloat != 0 && vf.mBitsPerChannel == 32)
            if confirmed { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard confirmed else {
            let bps = DACFormatPolicy.bytesPerSample(vf)
            if bps > 0 {
                outFormat.store(OutFormat.muted(bytes: bps, streamStart: dacStreamStart, streamChCount: dacStreamChCount).packed, ordering: .releasing)
            }
            RendererOutput.shared.set(dacFormat: nil, bits: nil, isFloat: false)   // no confirmed path: the menu says nothing
            physicalSig.store(seen.packed, ordering: .releasing) // still notice a later change
            RendererOutput.shared.set(outputMutedReason: "the DAC's format couldn't be confirmed")
            log("B MUTED: DAC format not settled (phys \(CA.fmt(pf)) / virt \(CA.fmt(vf)), expected \(Int(curRate)) Hz)")
            return
        }
        let chCount = Int(vf.mChannelsPerFrame)
        var stereo = dacStereo
        if let sel = CA.selectPreferredOutputStream(dac), sel.stream == dacOut {
            dacStreamStart = sel.startChannel
            dacStreamChCount = chCount
            stereo = (sel.left, sel.right)
        }
        // checked against the stream's new start: its channel count can shift with the rate (ADAT SMUX)
        stereo = OutputChannels.stereo(current: stereo, streamStart: dacStreamStart, chCount: chCount)
        dacStereo = stereo
        dacStreamChCount = chCount
        let f = OutFormat(asbd: vf, left: stereo.0, right: stereo.1, streamStart: dacStreamStart, streamChCount: chCount)
        guard !f.isMuted else {
            outFormat.store(f.asMuted.packed, ordering: .releasing)
            RendererOutput.shared.set(dacFormat: nil, bits: nil, isFloat: false)
            physicalSig.store(PhysicalFormatSignature(pf).packed, ordering: .releasing)
            RendererOutput.shared.set(outputMutedReason: "the DAC's format isn't supported")
            log("B MUTED: unsupported DAC virtual format (\(CA.fmt(vf)))")
            return
        }
        writtenFormat = vf
        nonMixable = pf.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 // teardown goes by this
        physicalSig.store(PhysicalFormatSignature(pf).packed, ordering: .releasing)
        outFormat.store(f.packed, ordering: .releasing)
        // the menu's DAC format comes from the confirmed stream: rate, depth and flags together
        RendererOutput.shared.set(dacFormat: pf.mSampleRate, bits: Int(pf.mBitsPerChannel),
                                  isFloat: pf.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                                  nonMixable: pf.mFormatFlags & kAudioFormatFlagIsNonMixable != 0)
        RendererOutput.shared.set(exclusive: hogged, nonMixable: pf.mFormatFlags & kAudioFormatFlagIsNonMixable != 0)
        let bits = f.isFloat ? 32 : f.bits
        let hasInt = CA.availablePhysicalFormats(dacOut).contains {
            DACFormatPolicy.isSupportedFormat($0.mFormat)
                && $0.mFormat.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
                && $0.mFormat.mFormatFlags & kAudioFormatFlagIsFloat == 0
        }
        DispatchQueue.main.async { TPDFDither.shared.dacBits = bits; TPDFDither.shared.dacHasInt = hasInt }
        log("B writes \(f) (virtual format \(CA.fmt(vf)))")
        RendererOutput.shared.set(outputMutedReason: nil)
        if guardAwaitsFormat {
            guardAwaitsFormat = false
            FormatGuardWatcher.shared.expect(rate: CA.nominal(dac) > 0 ? CA.nominal(dac) : curRate)
        }
    }

    /// Any change of the DAC stream's format mutes B at once; the engine thread re-confirms it.
    private func listenForFormatChanges() {
        var a = CA.addr(kAudioStreamPropertyVirtualFormat)
        let stream = dacOut
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            func wakeEngine() {
                self.formatDirty.store(1, ordering: .releasing)
                self.inboxLock.lock(); self.wakeEngineLoopLocked(); self.inboxLock.unlock()
            }
            // The HAL read can take long: updateOutFormat() may publish a new slot meanwhile. A failed
            // compare-and-exchange drops everything read so far (slot and HAL snapshot) and starts again,
            // so a mute is never built from a stale slot.
            for _ in 0..<8 {
                let cur = self.outFormat.load(ordering: .acquiring)
                let now = OutFormat(packed: cur)
                let (pf, vf) = CA.physicalAndVirtual(stream)
                let fresh = OutFormat(asbd: vf, left: now.left, right: now.right, streamStart: now.streamStart, streamChCount: now.streamChCount)
                // depth or mixability can change under an unchanged virtual format
                let drifted = PhysicalFormatSignature(pf).differs(from: PhysicalFormatSignature(packed: self.physicalSig.load(ordering: .acquiring)))
                if now.isMuted {
                    // Keep bytes/sample accurate even while muted if the virtual format transitions.
                    guard fresh.bytes > 0, fresh.bytes != now.bytes else {
                        if drifted { wakeEngine() }
                        return
                    }
                    // the format changed under a muted B: the engine thread re-confirms it
                    if OutFormat.republishMuted(self.outFormat, expected: cur, fresh: fresh) { wakeEngine(); return }
                    continue
                }
                // B's format still describes the buffers (and the physical side agrees): nothing to do
                if fresh.packed == cur && pf.mSampleRate == vf.mSampleRate && !drifted { return }
                let mutedPacked = fresh.bytes > 0 ? fresh.asMuted.packed : now.asMuted.packed
                if self.outFormat.compareExchange(expected: cur, desired: mutedPacked, ordering: .acquiringAndReleasing).exchanged {
                    wakeEngine(); return
                }
            }
            // the slot kept changing: let the engine thread re-confirm
            wakeEngine()
        }
        formatListener = block
        listenedStream = dacOut
        let st = AudioObjectAddPropertyListenerBlock(dacOut, &a, listenerQueue, block)
        a = CA.addr(kAudioStreamPropertyPhysicalFormat)
        let st2 = AudioObjectAddPropertyListenerBlock(dacOut, &a, listenerQueue, block)
        log("format listeners: \(st) \(st2)")
    }

    private func removeFormatListener() {
        guard let block = formatListener else { return }
        var a = CA.addr(kAudioStreamPropertyVirtualFormat)
        AudioObjectRemovePropertyListenerBlock(listenedStream, &a, listenerQueue, block)
        a = CA.addr(kAudioStreamPropertyPhysicalFormat)
        AudioObjectRemovePropertyListenerBlock(listenedStream, &a, listenerQueue, block)
        // Drain any already-enqueued callbacks on listenerQueue so a stale callback cannot mute a new DAC.
        listenerQueue.sync {}
        formatListener = nil
    }

    /// Engine thread: a format change seen by the listener (or the periodic check) is re-confirmed,
    /// including recovering when B stayed muted after an earlier `updateOutFormat()` timeout.
    private func checkFormat() {
        guard procB != nil, !inRoutine else { return }
        syncHog()
        let curFmt = OutFormat(packed: outFormat.load(ordering: .acquiring))
        let (pf, vf) = CA.physicalAndVirtual(dacOut)
        let changed = formatDirty.load(ordering: .acquiring) != 0 || !CA.same(vf, writtenFormat)
            || PhysicalFormatSignature(pf).differs(from: PhysicalFormatSignature(packed: physicalSig.load(ordering: .acquiring)))
        if !changed {
            guard curFmt.isMuted, MonotonicInstant.now >= mutedRetryAt else { return }
            log("B is still muted; re-confirming DAC format (virt \(CA.fmt(vf)))")
        } else {
            log("DAC format changed (phys \(CA.fmt(pf)) / virt \(CA.fmt(vf))); B muted, re-confirming")
        }
        muteOutFormat()
        let nom = CA.nominal(dac)
        switch DACRateSync.action(dacNominal: nom, curRate: curRate, lsNominal: CA.nominal(ls), lsRates: CA.nominalRates(ls)) {
        case .none:
            break
        case .syncVirtualDevice:
            let st = CA.setNominal(ls, nom)
            let ok = waitPlain(2) { CA.nominal(self.ls) == nom }
            log("DAC rate is now \(Int(nom)) Hz; virtual device -> \(Int(nom)): \(st)\(ok ? "" : " (NOT confirmed)")")
            if ok {
                adoptRate(nom)
                resetLock()
            } else {
                log("virtual device did not take \(Int(nom)) Hz; B stays muted and the check retries")
            }
        case .adoptOnly:
            log("DAC rate is now \(Int(nom)) Hz")
            adoptRate(nom)
            resetLock()
        case .unsupported:
            // B stays muted: updateOutFormat() cannot confirm a DAC rate that differs from curRate
            log("DAC rate is now \(Int(nom)) Hz, which the virtual device does not offer; B stays muted")
        }
        updateOutFormat()
        if isOutMuted {
            mutedRetryAt = MonotonicInstant.now.addingTimeInterval(2)
        } else {
            mutedRetryAt = .distantPast
        }
    }

    /// `hogged` and the menu's lock state follow the device, not what set-up saw: another process can
    /// take or drop the hog at any time. An unreadable owner changes nothing.
    private func syncHog() {
        let live: Bool
        switch CA.hogStatus(dac) {
        case .owned(let pid): live = pid == getpid()
        case .free, .unsupported: live = false
        case .unreadable: return
        }
        guard live != hogged else { return }
        hogged = live
        log(live ? "DAC hog is held again" : "DAC hog is no longer held (owner \(CA.hogOwner(dac)))")
        let pf = CA.physicalFormat(dacOut)
        RendererOutput.shared.set(exclusive: hogged, nonMixable: pf.map { $0.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 } ?? nonMixable)
    }

    /// The guard notice's Restore button, on the engine thread: put the DAC back to the rate and format
    /// the engine set. Nothing is written to a DAC another process holds or whose owner can't be read.
    private func handleFormatGuardRestore(_ request: FormatGuardWatcher.RestoreRequest) {
        guard FormatGuardWatcher.shared.isCurrent(request.generation), procB != nil, !inRoutine, !steppedAside,
              dac == request.dac, CA.string(dac, kAudioDevicePropertyDeviceUID) == dacUID,
              CA.streams(dac, kAudioObjectPropertyScopeOutput).contains(dacOut) else {
            log("format guard: restore dropped, the DAC or its state changed")
            return
        }
        // the DAC can change between the button and here: act only on what is still there
        let live = FormatGuardWatcher.state(dac: dac, stream: dacOut, rate: CA.nominal(dac), hogOwner: CA.hogOwner(dac))
        guard request.watched.stillMatches(request.notice, live) else {
            log("format guard: restore dropped, the reported change is gone or has changed")
            return
        }
        var status = CA.hogStatus(dac)
        guard FormatGuard.mayRestore(status, ownPid: getpid()) else {
            log("format guard: not restoring, DAC hog \(status)")
            return
        }
        if request.expectsHog, status == .free {
            let hog = CA.acquireHog(dac, pid: getpid())
            status = hog.after
            guard status == .owned(getpid()) else {
                log("format guard: not restoring, hog not reacquired (\(hog.status), \(status))")
                return
            }
        }
        let prev = inRoutine
        inRoutine = true
        defer { inRoutine = prev }
        log("format guard: restore to \(Int(request.rate)) Hz")
        muteOutFormat()
        syncHog()
        // A DAC that was not hogged can be taken during the waits below: ask again before each write.
        let mayWrite = { [unowned self] in FormatGuard.mayRestore(CA.hogStatus(self.dac), ownPid: getpid()) }
        applyRate(request.rate, mayWriteDAC: mayWrite)
        var settled = false
        if let target = dacFormat(curRate) {
            let t = MonotonicInstant.now
            settled = DeviceFormat.waitUntilReady(dac, format: target, checkBitDepth: true, timeout: 12, cancelled: { [unowned self] in
                self.pump()
                return self.shouldStop
            }, stalled: { [unowned self] in
                guard let p = self.procB else { return }
                _ = FormatGuard.restart(mayStart: mayWrite, stop: { AudioDeviceStop(self.dac, p) }, start: { AudioDeviceStart(self.dac, p) })
            }, note: { self.log($0) })
            log("  DAC \(settled ? "ready" : "NOT ready") after \(ms(t)): \(CA.formats(dacOut))")
        }
        if shouldStop { return }
        updateOutFormat()
        resetLock()
        // A restore that did not take keeps the old expectation, so the guard does not accept the drift.
        if settled, curRate == request.rate, !isOutMuted {
            FormatGuardWatcher.shared.expect(rate: request.rate)
        } else {
            FormatGuardWatcher.shared.resume()
        }
    }

    /// False when the DAC was left non-mixable or hogged, by this call or an earlier one. Stepping aside
    /// keeps the other apps' player and the volume forwarder: the default output stays on the virtual device,
    /// so the volume keys still need somewhere to go.
    @discardableResult
    private func tearDownDAC(steppingAside: Bool = false) -> Bool {
        if !steppingAside { stopOthers() }
        muteOutFormat() // B silent before the volume forwarder lets go
        if !steppingAside { volume.stop() }
        removeFormatListener()
        FormatGuardWatcher.shared.end()
        guardAwaitsFormat = false
        RendererOutput.shared.set(outputMutedReason: nil)
        DispatchQueue.main.async { TPDFDither.shared.dacBits = nil }
        if let p = procB {
            AudioDeviceStop(dac, p)
            AudioDeviceDestroyIOProcID(dac, p)
            procB = nil
        }
        // The owner now, not at set-up: another process can have taken the DAC since.
        var restored = true
        var leftNonMixable = false
        let prior = priorPhysicalFormat.flatMap { $0.stream == dacOut ? $0.format : nil }
        if nonMixable || hogged {
            let liveHog = CA.hogStatus(dac)
            let ownHog = liveHog == .owned(getpid())
            if nonMixable {
                if ownHog || liveHog.isFreeOrUnsupported {
                    let st = CA.setStreamMixable(dacOut, preferredFormat: prior)
                    log("DAC mixable again: \(st)")
                    restored = st == noErr
                    leftNonMixable = !restored
                } else {
                    restored = false
                    leftNonMixable = true
                    log("DAC left non-mixable: hog \(liveHog)")
                }
            }
            if ownHog {
                let st = CA.releaseHog(dac)
                log("hog released: \(st), owner \(CA.hogOwner(dac))")
                restored = restored && st == noErr
            } else if hogged {
                log("hog not released, it is not ours: \(liveHog)")
            }
        }
        // a later call has nothing left to restore: the record, not the flags, says it is still broken
        let uid = dacUID
        let failed = restored ? nil : UnrestoredDACs.Record(uid: uid, startChannel: leftNonMixable ? UnrestoredDACs.channel(now: Self.startingChannel(dacOut), atSetUp: dacOutStartingChannel) : nil,
                                                            prior: leftNonMixable ? prior.map(UnrestoredDACs.Format.init) : nil)
        Self.unrestoredDACs = UnrestoredDACs.noted(Self.unrestoredDACs, uid: uid, failed: failed, reads: dacReadsRestored)
        restored = restored && !Self.unrestoredDACs.contains { $0.uid == uid }
        nonMixable = false
        hogged = false
        priorPhysicalFormat = nil
        RendererOutput.shared.set(dacName: nil, id: nil)
        RendererOutput.shared.set(dacFormat: nil, bits: nil, isFloat: false)
        RendererOutput.shared.set(resampledFrom: nil)
        RendererOutput.shared.set(exclusive: nil, nonMixable: nil)
        return restored
    }

    /// The DAC is still the one in `dacUID`, we don't hold it, and the record's stream reads mixable.
    private func dacReadsRestored(_ record: UnrestoredDACs.Record) -> Bool {
        guard dac != 0, CA.string(dac, kAudioDevicePropertyDeviceUID) == record.uid, CA.hogOwner(dac) != getpid() else { return false }
        guard let channel = record.startChannel else { return true }
        guard let stream = UnrestoredDACs.stream(at: channel, of: CA.streams(dac, kAudioObjectPropertyScopeOutput),
                                                 startingChannel: Self.startingChannel),
              let format = CA.physicalFormat(stream) else { return false }
        return format.mFormatFlags & kAudioFormatFlagIsNonMixable == 0
    }

    /// Every exit path: IO stopped, DAC mixable and released, scalar reset, default output restored.
    private func tearDown(restoreDefault: Bool, resumeMusic: Bool) {
        let prev = inRoutine
        inRoutine = true
        defer { inRoutine = prev }
        // a switch's pause is resumed only while Music is still paused: stopped or quit since means the listener ended it
        let pausedBySwitch = pausedBySwitchAtStop && musicRunning() && scripts.playerState() == "paused"
        let playingAtEntry = musicPlaying()
        let wasPlaying = resumeMusic && (playingAtEntry || pausedBySwitch)
        // Music was already paused here, only the switch's pause is ours: re-check right before the play
        let resumeOnlyIfPaused = !playingAtEntry && pausedBySwitch
        pausedBySwitchAtStop = false
        if wasPlaying { _ = scripts.pause(); _ = waitPlain(1) { !self.musicPlaying() } }
        retireA()
        let dacRestored = tearDownDAC()
        clearMusicOnly()
        setReportedLatency(0)
        if ls != 0 { log("virtual device scalar reset: \(CA.setScalar(ls, 1.0, Self.kRateScalar))") }
        // the default the user had (with a Selected Device the DAC can be another device)
        // the DAC may have dropped out (USB hiccup, unplug): then another output, never a stale id
        // a DAC we could not give back is the last choice
        var avoidedDAC = false
        func target() -> AudioObjectID? {
            let usual = Self.restoreTarget(before: defaultBefore, dac: dac, dacUID: dacUID, ls: ls, listed: CA.devices(), hasOutput: CA.hasOutput,
                                           uid: { CA.string($0, kAudioDevicePropertyDeviceUID) }, fallback: { Self.fallbackOutput(excluding: self.ls) })
            let chosen = OutputRecovery.avoiding(dac: dac, dacUID: dacUID, dacRestored: dacRestored, target: usual,
                                                 uidOf: { CA.string($0, kAudioDevicePropertyDeviceUID) },
                                                 other: { Self.fallbackOutput(excluding: self.ls, and: $0) })
            if chosen != usual { avoidedDAC = true }
            return chosen
        }
        let isQuickQuit: Bool = { inboxLock.lock(); defer { inboxLock.unlock() }; return quickQuit }()
        if restoreDefault, CA.defaultOutput() == ls, var back = target() {
            if defaultBefore != 0, back != defaultBefore { log("the output the user had isn't available; \(CA.string(back, kAudioObjectPropertyName)) instead") }
            log("default output restored to \(CA.string(back, kAudioObjectPropertyName)): \(CA.setDefaultOutput(back))")
            // coreaudiod re-evaluates its preferred default after the hog release and format change,
            // with the virtual device still first in its list (the update is asynchronous): in trial
            // m3 it put the virtual device back 48 ms after the restore. Hold the restore for 3 s
            // (shortened to 0.2 s on app termination so quit stays responsive).
            var resets = 0
            let holdDuration: TimeInterval = isQuickQuit ? 0.2 : 3.0
            let end = MonotonicInstant.now.addingTimeInterval(holdDuration)
            while MonotonicInstant.now < end {
                Thread.sleep(forTimeInterval: 0.05)
                if CA.defaultOutput() == ls {
                    resets += 1
                    // the target can drop out (or come back under a new id) during the hold
                    guard let now = target() else { log("default output: every output went away during the hold; leaving it on the virtual device"); break }
                    if now != back { log("restore target changed to \(CA.string(now, kAudioObjectPropertyName))"); back = now }
                    log("coreaudiod put the virtual device back as the default; restoring again: \(CA.setDefaultOutput(back))")
                }
            }
            log("default output after \(String(format: "%.1f", holdDuration)) s: \(CA.string(CA.defaultOutput(), kAudioObjectPropertyName))\(resets > 0 ? " (\(resets) re-restores)" : "")")
        } else if restoreDefault, CA.defaultOutput() == ls {
            log("default output: left on the virtual device; no output device to give it to")
        }
        var stranded = false
        if restoreDefault {
            if let note = Self.restoreAlerts() { log(note) }
            // read before the detach, which moves the default off the virtual device by itself
            stranded = ls != 0 && CA.defaultOutput() == ls
            attach(false)
            if stranded {
                if let uid = OutputRecovery.pendingDefault(hasDAC: dac != 0,
                                                          targetUID: target().map { CA.string($0, kAudioDevicePropertyDeviceUID) }) {
                    UserDefaults.standard.set(uid, forKey: Self.pendingDefaultKey)
                }
                log("default output was not restored; keeping \(Self.ownsOutputKey) for recovery")
            } else {
                UserDefaults.standard.removeObject(forKey: Self.ownsOutputKey)
                UserDefaults.standard.removeObject(forKey: Self.pendingDefaultKey)
            }
        }
        if wasPlaying {
            // the detach moves a default left on the virtual device, but says so asynchronously
            if ls != 0 { _ = waitPlain(isQuickQuit ? 0.5 : 2) { CA.defaultOutput() != self.ls } }
            // the restore above takes seconds: a listener Stop or quit meanwhile is not overridden
            let now = CA.defaultOutput()
            let outcome = FailedTakeBack.afterTeardown(myPID: getpid(), currentDefault: now, ls: ls, dac: Self.device(uid: dacUID) ?? dac, dacRestored: dacRestored,
                                                       avoidedDAC: avoidedDAC, hogOwner: now != 0 ? CA.hogOwner(now) : -1)
            if outcome != .resume {
                log("Music stays paused: no usable output after the teardown (\(outcome))")
                if !shouldStop { tellMusicPaused(outcome, now) }
            } else if isQuickQuit {
                _ = playIfAllowed()
            } else if resumeOnlyIfPaused, !(musicRunning() && scripts.playerState() == "paused") {
                log("Music was stopped during the teardown; not playing it again")
            } else { playChecked(onlyIfPaused: resumeOnlyIfPaused, pumpEvents: false, allowDuringStop: true) }
        }
    }

    /// True with plug-in 1.0 (no 'LSac': nothing to lose).
    private func isAttached() -> Bool {
        var a = CA.addr(Self.kAttached)
        guard ls != 0, AudioObjectHasProperty(ls, &a) else { return true }
        var v: Unmanaged<CFPropertyList>?; var z = UInt32(MemoryLayout<CFPropertyList?>.size)
        guard AudioObjectGetPropertyData(ls, &a, 0, nil, &z, &v) == noErr, let n = v?.takeRetainedValue() as? NSNumber else { return false }
        return n.int32Value == getpid()
    }

    /// Attached, and the virtual device is the default output (before Music plays again).
    private func reclaimDefault() {
        if !isAttached() { attach(true) }
        if CA.defaultOutput() != ls { log("default output was \(CA.string(CA.defaultOutput(), kAudioObjectPropertyName)); back to the virtual device: \(CA.setDefaultOutput(ls))") }
    }

    /// Plug-in 1.1+: the device can be the default output only while attached.
    private func attach(_ on: Bool) {
        var a = CA.addr(Self.kAttached)
        guard ls != 0, AudioObjectHasProperty(ls, &a) else {
            if on { log("virtual device has no 'LSac' (plug-in older than 1.1): it stays eligible as the default output after the engine stops; update it from the menu") }
            return
        }
        log("\(on ? "attached" : "detached") (pid \(on ? getpid() : 0)): \(CA.setCFNumber(ls, Self.kAttached, NSNumber(value: on ? Int32(getpid()) : 0)))")
    }

    /// Music may not start when told to play right after the default output changed: check, retry.
    /// Asks Music, not the notices: they can arrive seconds late and in a burst (Executor,
    /// 2026-10-03), so `playing` still read false after Music had started, the retries went on, and
    /// the next one undid the listener's pause. Polls at ~5 Hz (200 ms) to avoid flooding Music.app.
    private func playChecked(onlyIfPaused: Bool = false, pumpEvents: Bool = true, allowDuringStop: Bool = false) {
        for attempt in 1...4 {
            if !allowDuringStop && shouldStop { return }
            // a retry must not override a listener Stop or quit that came during the wait
            if onlyIfPaused, attempt > 1, !(musicRunning() && scripts.playerState() == "paused") {
                log("Music was stopped during the play retries; not playing it again")
                return
            }
            if playIfAllowed() == nil { return }
            var nextPoll = MonotonicInstant.distantPast
            var isPlayingNow = false
            let check: () -> Bool = {
                if !allowDuringStop && self.shouldStop { return true }
                let now = MonotonicInstant.now
                guard now >= nextPoll else { return false }
                nextPoll = now.addingTimeInterval(0.2)
                isPlayingNow = self.scripts.playerState() == "playing"
                return isPlayingNow
            }
            _ = pumpEvents ? wait(2, until: check) : waitPlain(2, check)
            if !allowDuringStop && shouldStop { return }
            if isPlayingNow { return }
            log("play attempt \(attempt): Music isn't playing")
        }
    }

    // MARK: - Music only: other apps to the built-in speakers (plug-in 1.1.4)

    /// 'LSmx' = Music's pid while the engine plays; our own pid while Music isn't running (no client
    /// of ours plays into the device, so every app goes to the speakers). Plug-in older than 1.1.4:
    /// other apps still mix into Music (logged once; the Bit-perfect check says so).
    /// `allowBeforeStart`: set-up calls this before IOProc A exists, and writes even if the cached
    /// value matches (a restarted coreaudiod or plug-in holds 0 again).
    /// False when the plug-in has 'LSmx' but the value couldn't be set and read back.
    @discardableResult
    private func syncMusicOnly(allowBeforeStart: Bool = false) -> Bool {
        guard ls != 0, allowBeforeStart || procA != nil else { return false }
        var a = CA.addr(Self.kMusicOnly)
        guard AudioObjectHasProperty(ls, &a) else {
            if !musicOnlyMissingLogged {
                musicOnlyMissingLogged = true
                log("virtual device has no 'LSmx' (plug-in older than 1.1.4): other apps mix into Music; update it from the menu")
            }
            return true
        }
        let want: pid_t = musicRunning() && musicPID > 0 ? musicPID : getpid()
        guard allowBeforeStart || want != musicOnlyPID else { return true }
        let st = CA.setCFNumber(ls, Self.kMusicOnly, NSNumber(value: want))
        var readback = CA.cfNumberInt32(ls, Self.kMusicOnly)
        // the HAL may hand the write to coreaudiod after the call returns: allow up to 100 ms
        for _ in 0..<10 where st == noErr && readback != want {
            Thread.sleep(forTimeInterval: 0.01)
            readback = CA.cfNumberInt32(ls, Self.kMusicOnly)
        }
        log("music only: 'LSmx' = \(want) (\(want == getpid() ? "Music isn't running: every app goes to the other-apps path" : "Music"); was \(musicOnlyPID)): \(st), reads \(readback.map(String.init) ?? "nothing")")
        guard st == noErr, readback == want else {
            if st == noErr { musicOnlyPID = -1 } // the write may have landed: don't trust the cache, write again
            return false
        }
        musicOnlyPID = want
        return true
    }

    private func clearMusicOnly() {
        guard musicOnlyPID != 0, ls != 0 else { return }
        log("music only off ('LSmx' = 0): \(CA.setCFNumber(ls, Self.kMusicOnly, NSNumber(value: Int32(0))))")
        musicOnlyPID = 0
    }

    /// The plug-in's per-client counters (ProcessOutput calls, Music's share, frames moved) and the
    /// others path: the bench's proof that coreaudiod hands each client's buffer to the plug-in.
    private func musicOnlyStatus() -> String {
        var a = CA.addr(Self.kStatus)
        var v: Unmanaged<CFPropertyList>?; var z = UInt32(MemoryLayout<CFPropertyList?>.size)
        var plug = "plug-in status unreadable"
        if AudioObjectGetPropertyData(ls, &a, 0, nil, &z, &v) == noErr, let d = v?.takeRetainedValue() as? [String: NSNumber], let calls = d["processOutputCalls"] {
            plug = "ProcessOutput calls \(calls.int64Value), Music's \(d["musicClientCalls"]?.int64Value ?? -1), other apps' frames \(d["othersFramesMoved"]?.int64Value ?? -1), pid \(d["musicPID"]?.int32Value ?? -1)"
            // 1.1.5: peaks since the last read (handed in by other apps / read back on ch 3-4) and how far
            // a ProcessOutput's sample time was from its cycle's WriteMix
            if let pin = d["othersPeakIn"]?.doubleValue, let pr = d["othersPeakRead"]?.doubleValue {
                plug += String(format: "; peak in %.4f, read back %.4f; time delta max %.0f frames in %lld cycles", pin, pr, d["othersMaxTimeDelta"]?.doubleValue ?? -1, d["othersTimeDeltaCycles"]?.int64Value ?? -1)
            }
        }
        return plug + "; " + others.status
    }

    /// With the DAC set up: other apps' audio to the built-in speakers, alert sounds there too. No
    /// speakers besides the DAC: other apps are muted ('LSmx' keeps them out of Music).
    private func startOthers() {
        var a = CA.addr(Self.kMusicOnly)
        guard ls != 0, AudioObjectHasProperty(ls, &a), CA.streams(ls, kAudioObjectPropertyScopeInput).first.map({ CA.channels($0) == 4 }) ?? false else {
            RendererOutput.shared.set(othersRoute: "Other apps mix into Music (update the Exclusive Mode driver)", ok: false)
            return
        }
        let (target, note) = OtherAppsOutput.resolve(dac: dac)
        othersChoice = UserDefaults.standard.string(forKey: OtherAppsOutput.choiceKey)
        if let t = target, t == othersDevice, others.isRunning {
            othersFeed.store(1, ordering: .releasing)
            moveAlerts(to: t)
            refreshReportedLatency()
            return
        }
        guard let sp = target else {
            log("other apps: MUTED (\(note)); Music alone reaches the DAC")
            RendererOutput.shared.set(othersRoute: "Other apps muted", ok: true)
            refreshReportedLatency()
            // alert sounds still leave the DAC: to the built-in speakers if there are any
            if let b = Self.builtInSpeakers(excluding: dac) { moveAlerts(to: b) }
            return
        }
        let name = CA.string(sp, kAudioObjectPropertyName)
        othersDevice = sp
        othersRestartAt = MonotonicInstant.now
        log("other apps and alert sounds: \(name) (\(note))")
        beginOthers { [unowned self] ok in
            if ok {
                othersFeed.store(1, ordering: .releasing)
                RendererOutput.shared.set(othersRoute: "Other apps play on \(name)", ok: true)
            } else {
                log("other apps: MUTED (the player on \(name) didn't start)")
                RendererOutput.shared.set(othersRoute: "Other apps muted (\(name) didn't start)", ok: true)
            }
            refreshReportedLatency()
        }
        OtherAppsOutput.shared.setActive(sp)
        moveAlerts(to: sp)
    }

    /// Engine thread, each second: the Other apps and alerts choice changed, or the chosen device came
    /// back or went away: play other apps (and alerts) where it now says.
    private func followOthersChoice() {
        guard procB != nil, !inRoutine else { return }
        var a = CA.addr(Self.kMusicOnly)
        guard ls != 0, AudioObjectHasProperty(ls, &a) else { return }
        let choice = UserDefaults.standard.string(forKey: OtherAppsOutput.choiceKey)
        let target = OtherAppsOutput.resolve(dac: dac).device ?? 0
        guard choice != othersChoice || target != othersDevice else { return }
        log("other apps: the choice is now \(choice ?? "automatic"); moving")
        stopOthers()
        startOthers()
    }

    private func stopOthers() {
        othersDevice = 0
        othersDone = nil
        // Abandon any in-flight prepare() so its late result is stopped via discardLate instead of
        // remaining active on the DAC or racing with others.stop()/ring.trim().
        othersBuild.abandon()
        OtherAppsOutput.shared.setActive(0)
        othersFeed.store(0, ordering: .releasing)
        if others.isRunning { log("other apps: player stopped (\(others.status))") }
        others.stop()
        RendererOutput.shared.set(othersRoute: nil, ok: true)
    }

    private func restartOthers(_ why: String) {
        let d = othersDevice
        guard d != 0 else { return }
        othersRestartAt = MonotonicInstant.now
        log("other apps: restarting the player (\(why))")
        othersFeed.store(0, ordering: .releasing)
        beginOthers { [unowned self] ok in
            if ok { othersFeed.store(1, ordering: .releasing); refreshReportedLatency() }
        }
    }

    /// Engine thread: starts the player for `othersDevice` at `curRate` in the background; `done` runs here,
    /// from `collectOthers`, when it is up (true) or couldn't start (false). A start still running (or hung)
    /// is not doubled: its result is kept if it still matches `othersDevice` and `curRate`, else rebuilt.
    private func beginOthers(_ done: @escaping (Bool) -> Void) {
        othersDone = done
        othersFeed.store(0, ordering: .releasing)
        guard !othersBuild.isBusy else { return }
        launchOthers()
    }

    private func launchOthers() {
        let d = othersDevice, r = curRate
        others.stop()
        let player = others
        // refused while an abandoned start is still hung in CoreAudio (see BackgroundStart.begin); collectOthers asks again
        guard othersBuild.begin({ [weak self] in
            player.prepare(device: d, rate: r, log: { self?.log($0) })
        }, orphan: { player.discardLate($0) }) else { return }
        othersLaunched = (d, r)
        othersLaunchedAt = MonotonicInstant.now; othersSlowLogged = false
    }

    /// Engine thread, every 0.5 s: takes over the player the background start built.
    private func collectOthers() {
        guard let built = othersBuild.take() else {
            if othersBuild.isBusy {
                if !othersSlowLogged, MonotonicInstant.now.timeIntervalSince(othersLaunchedAt) >= 10 {
                    othersSlowLogged = true
                    log("other apps: the player is still starting after 10 s (CoreAudio isn't answering); Music does not wait for it")
                }
            } else if othersDone != nil, othersDevice != 0 {
                launchOthers() // the start asked for was refused: an earlier run's start is still hung
            }
            return
        }
        let wanted = othersDevice != 0 ? othersDone : nil
        let stale = othersLaunched.map { $0.device != othersDevice || $0.rate != curRate } ?? true
        if wanted != nil, stale {
            if let b = built { others.discard(b) }
            launchOthers()
            return
        }
        othersDone = nil
        guard let done = wanted else { if let b = built { others.discard(b) }; return }
        if let b = built {
            others.adopt(b, log: { [unowned self] in self.log($0) })
            others.setGain(othersGain) // before `done` lets audio in
        }
        done(built != nil)
    }

    /// The other apps' level. On the DAC (only while Music is idle) the volume keys count too; on any other device
    /// they are Music's and only the Other apps and alerts slider does.
    private var othersGain: Float {
        OtherAppsOutput.shared.softwareGain * (othersDevice == dac ? SoftwareVolume.shared.effectiveGain : 1)
    }

    /// Every 0.5 s: the speakers' varispeed follows the others ring's fill (the two clocks drift).
    /// The player is rebuilt only when it stopped or left the speakers, at most every 2 s: AVAudioEngine
    /// posts a configuration change right after every start while it keeps running (pastor Mac, 48k:
    /// restarting on each notice looped 19 times and left it stopped; other apps were silent).
    private func steerOthers() {
        collectOthers()
        guard othersDevice != 0 else { return }
        if othersBuild.isBusy || othersDone != nil { return } // a start is under way
        // meter: where other apps' audio is lost, if it is (pastor: YouTube silent on the speakers)
        if MonotonicInstant.now.timeIntervalSince(othersMeterAt) >= 10 {
            othersMeterAt = MonotonicInstant.now
            let a = Float(bitPattern: othersPeakA.exchange(0, ordering: .relaxed)), p = others.takePeak()
            func db(_ x: Float) -> String { x > 0 ? String(format: "%.1f dBFS", 20 * log10(x)) : "silent" }
            log("other apps meter (10 s): loopback ch 3-4 peak \(db(a)), player out peak \(db(p)); \(others.status); plug-in: \(musicOnlyStatus().components(separatedBy: "; other apps:").first ?? "")")
        }
        if let why = others.problem() {
            if MonotonicInstant.now.timeIntervalSince(othersRestartAt) >= 2 { restartOthers(why) }
            return
        }
        others.setGain(othersGain)
        others.steer()
    }

    /// Alert sounds to the speakers while the engine holds the DAC; the device before is saved (for
    /// the restore and the unclean-exit recovery) unless an earlier move is still unrestored.
    private func moveAlerts(to sp: AudioObjectID) {
        let cur = CA.systemOutput()
        let before = alertsBefore != 0 ? alertsBefore : cur
        let saved = UserDefaults.standard.stringArray(forKey: Self.alertsMovedKey)
        let record = AlertsMove.record(saved: saved,
                                       before: CA.string(before, kAudioDevicePropertyDeviceUID),
                                       target: CA.string(sp, kAudioDevicePropertyDeviceUID))
        // The first move is journalled before the Core Audio call (crash recovery needs it). A later move
        // keeps the last confirmed target until Core Audio accepts the new one.
        let journalFirst = saved == nil
        if journalFirst, let record { UserDefaults.standard.set(record, forKey: Self.alertsMovedKey) }
        if cur != sp {
            let st = CA.setSystemOutput(sp)
            log("alert sounds -> \(CA.string(sp, kAudioObjectPropertyName)) (were on \(CA.string(cur, kAudioObjectPropertyName))): \(st)")
            if !journalFirst, st == 0, let record { UserDefaults.standard.set(record, forKey: Self.alertsMovedKey) }
        } else {
            if !journalFirst, let record { UserDefaults.standard.set(record, forKey: Self.alertsMovedKey) }
            if before != sp {
                log("alert sounds on \(CA.string(sp, kAudioObjectPropertyName)) (macOS moved them off the hogged DAC; were on \(CA.string(before, kAudioObjectPropertyName)))")
            }
        }
    }

    // MARK: - Music events

    private func handleInfo(_ info: [AnyHashable: Any], at: MonotonicInstant, alreadyPausedAt: MonotonicInstant? = nil) {
        guard !shouldStop else { return }
        lastInfoAt = at
        let state = info["Player State"] as? String ?? "?"
        let name = info["Name"] as? String ?? ""
        // stations and Browse streams have no PersistentID: tell tracks apart by name
        let pid = (info["PersistentID"] as? NSNumber)?.int64Value ?? (name.isEmpty ? nil : Int64(truncatingIfNeeded: name.hashValue))
        log("playerInfo: \(state) \(name)")
        playing = state == "Playing"
        noticeTap?.append((playing, at))
        if let pid, announcedTrack?.pid != pid { announcedTrack = (pid, at) }
        if inRoutine {
            // Do not lose a skip to a different track while switchRate or resumeFromIdle is running (#111/#112).
            if playing, let pid {
                if pid != lastTrackID { deferredTrackNotice = (info, at) }
                else if deferredTrackNotice != nil { deferredTrackNotice = nil }
            }
            return // our own pause/play
        }
        if !steppedAside, procA == nil, dacHeldAtSetUp {
            if playWhileWaiting(info) { missingLSUntil = .distantPast } // checkDevicesAndMusic sets up now
            return
        }
        if steppedAside {
            // Music plays straight to the DAC now; the run loop takes the output back.
            // Keep the latest Playing notice so rapid skips while stepped aside evaluate the landed track (#112).
            if playing {
                if let r = resumeRetryAt, MonotonicInstant.now < r { return } // our own play after a failed take-back
                if leftPaused, !PausedPlay.isReal(liveState: scripts.playerState()) { return } // late, from before our pause
                resumeInfo = (info, at, false)
            }
            return
        }
        // Music can post Playing with no name and no PersistentID just before the real track's
        // (Babyface bench, before YYZ). It is not a track: taking a decoder line for it released the
        // gate, and the real track played at the old rate until its own line came. If no real one
        // follows, the next decoder line (or 3 s) decides for it.
        if playing, name.isEmpty, info["PersistentID"] == nil {
            if gatePending, awaiting == nil {
                awaiting = AwaitingTrack(name: "(no name)", tPlay: at, until: MonotonicInstant.now.addingTimeInterval(3), fallback: nil, musicRate: false, holdForLossless: true, lossyFallback: nil)
                setSource(nil, lossy: false, known: false)
            }
            if alreadyPausedAt != nil { playAgain() }
            log("playerInfo without a name or PersistentID: not a track; gate \(gatePending ? "held" : "open")")
            return
        }
        // A Playing that overtook the one a switch deferred: it takes that one's place, and the engine's pause with it
        var alreadyPausedAt = alreadyPausedAt
        if playing, pid != nil, let def = deferredTrackNotice {
            switch StallPolicy.playingWhileDeferred(at: at, deferredAt: def.at, deferredPausedAt: deferredPausedAt) {
            case .stale:
                log("older than the Playing waiting since the switch: dropped")
                return
            case .replaces(let pAt):
                alreadyPausedAt = alreadyPausedAt ?? pAt
                deferredTrackNotice = nil
                deferredPausedAt = nil
            }
        }
        if playing { gateWaitsForMusic = false; regateOnSilence = false }
        let armedOrLatched = armAt != nil || latchZeros.load(ordering: .acquiring) > 0 || latchedAt != nil
        if !playing {
            // a stream's wait for its line owns the marker it latched (#142): disarming would release it onto buffered frames of the old rate
            if pid == lastTrackID, armedOrLatched, awaiting == nil { disarm("\(state) on the same track") }
            // the next play waits at the gate until its track's rate is known
            if !gatePending { gatePending = true; gateMarkedAt = nil; gate.store(1, ordering: .releasing) }
            trimIdle.store(1, ordering: .releasing)
            return
        }
        trimIdle.store(0, ordering: .releasing)
        if pid == lastTrackID { // resume or seek
            // held for the track's own decoder line: a Playing for it again (Music's answer to our play, or a duplicate)
            // changes nothing; the line, or the end of the wait, decides and releases the gate
            if !StallPolicy.sameTrackPlayingReleasesGate(waitingForLine: awaiting != nil) {
                log("Playing again for \(name) while it waits for its decoder line; the gate stays")
                return
            }
            let late = lateArmAt != nil
            if armedOrLatched { disarm("seek on the same track") }
            // the second arm's time moved with the pause or seek: take it from Music again
            if late, let left = scripts.remaining(), left > 1.5 { lateArmAt = MonotonicInstant.now.addingTimeInterval(left - 1.5); log("boundary latch re-timed: \(String(format: "%.2f", left - 1.5)) s") }
            if alreadyPausedAt != nil { playAgain() }
            releaseGate("same track")
            return
        }
        // Pre-latch at the inter-track silence gap immediately BEFORE running AppleScript (~100-250 ms)
        // so B cannot leak the new track's resampled opening to the DAC while Music is queried (#113).
        var preLatchedAtGap = false
        if !gatePending, marker.load(ordering: .acquiring) < 0, let g = retroGap() {
            atBoundary.store(0, ordering: .releasing)
            marker.store(g, ordering: .releasing)
            preLatchedAtGap = true
        }
        // the skip a line announced: arm the boundary latch now that its Playing is here
        if let l = skipLineAt, StallPolicy.playingConfirmsSkip(lineAt: l, playingAt: at), !gatePending, latchedAt == nil, armedAt == nil {
            armAt = MonotonicInstant.now; armForSkip = true
        }
        skipLineAt = nil
        lastTrackID = pid
        soundCheckTrackStarted(at: at)
        settingsCheckDue = true // after the rate decision below: the loop runs it
        lateArmAt = nil
        lossyTrackAt = nil; lossyStartAt = nil
        pendingUpgrade = nil
        awaiting = nil
        // Only a decoder line that came after the previous track began can be this track's (its
        // pre-roll, or its own setup). In trial m1 an Apple Music stream reported Playing before its
        // decoder line, and the previous track's 20 s old line was taken for it.
        let prev = lastNewTrackAt
        let prevOwnUntil = ownLinesUntil
        lastNewTrackAt = at
        ownLinesUntil = max(at.addingTimeInterval(2), prevOwnUntil ?? .distantPast)
        let prevRate = trackRate
        trackRate = nil
        ownLosslessLine = false
        musicRateUnverified = false
        // Music's own rate for the track decides when it gives one: on skips forward and back Music logs
        // decoder lines for the track it leaves, the one it goes to and its pre-roll, and the newest
        // line was another track's (pastor Mac, 2026-09-29: As Alive As You Need Me To Be, 48k, played
        // at 44.1k on a line 15.5 s old; Afraid of Time, 44.1k, switched to 48k on a line 0.4 s after
        // its Playing). Polled every 0.3 s over 3 min of skipping, Music's rate for the current track
        // was right at once for every track; once "missing value" right at the change.
        if var r = musicTrackRate(name: name) {
            let newest = decoderRates.last(where: { prev == nil || $0.date > prev! })
            // not a line from the previous track's own window: that's its setup or lossless upgrade
            // (coffee: Little Martha took the line of the track before, 203 s old, as its own 24 bit)
            let announced = announcedTrack.flatMap { $0.pid == pid ? $0.at : nil }
            var own = decoderRates.last(where: { $0.rate == r && SourceInference.canBeOwnLine($0.date, previousTrackAt: prev, previousOwnUntil: prevOwnUntil, announcedAt: announced) })
            let lib = own == nil ? librarySource(name: name) : (lossy: false, streamed: false, filePath: nil)
            // #135: Music's catalog rate for a stream can be wrong, with its own line already here
            var lineOverMusic = false
            if own == nil, lib.streamed, !lib.lossy,
               let line = SourceInference.streamLineOverMusicRate(decoderRates.map { (at: $0.date, format: DecoderInputFormat(rate: $0.rate, bits: $0.bits, lossless: $0.lossless)) },
                                                                  musicRate: r, previousRate: prevRate, previousTrackAt: prev, announcedAt: announced, playingAt: at) {
                log("new track \(name): Music says \(Int(r)) Hz for the stream, but its decoder line \(String(format: "%.3f", at.timeIntervalSince(line.at))) s before its Playing is lossless at \(Int(line.format.rate)) Hz; the line decides")
                r = line.format.rate
                own = (line.at, line.format.rate, line.format.bits, line.format.lossless)
                lineOverMusic = true
            }
            if !lineOverMusic, let n = newest, n.rate != r { log("new track \(name): the newest decoder line says \(Int(n.rate)) Hz, Music says \(Int(r)) Hz for the track; Music's decides") }
            if let o = own, let until = prevOwnUntil, o.date <= until, announced.map({ o.date >= $0 }) ?? false {
                log("new track \(name): its line at \(Int(r)) Hz came \(String(format: "%.3f", at.timeIntervalSince(o.date))) s before its Playing, inside the previous track's window but after Music announced it")
            }
            let libLossy = lib.lossy
            // Local lossless file with no decoder line (e.g., WAV on macOS 27.2.1): read bit depth directly
            // from the file header so Integer Mode engages on the new-track path as well as resume (#114).
            let fileStats: CMPlayerStats? = (own == nil && !lib.streamed && !libLossy)
                ? lib.filePath.flatMap { LocalTrack.readFormat(url: URL(fileURLWithPath: $0)) }
                : nil
            // #121: Treat any track decided from Music's catalog rate with neither its own decoder line
            // nor a verified local file on disk as unverified, so a lossless decoder line at another rate
            // inside the track's window always triggers the upgrade path (even if it matches the previous track).
            // A line taken as its own but older than its Playing by more than a short grace (a seek's in the
            // previous track, or a pre-roll) verifies nothing: its own line can still change the rate.
            let ownLineAge = own.map { at.timeIntervalSince($0.date) }
            musicRateUnverified = SourceInference.musicRateUnverified(streamed: lib.streamed, ownLineAge: ownLineAge, verifiedFile: fileStats != nil, libraryLossy: libLossy, lineOverMusic: lineOverMusic)
            if let age = ownLineAge, age > SourceInference.ownLineGrace {
                log("new track \(name): its newest line at \(Int(r)) Hz is \(String(format: "%.3f", age)) s older than its Playing; Music's rate stays unverified until its own line comes")
            }
            // the stream's own line came 1.8 s after Playing (pastor, 2026-10-18), 0.2 s inside the 2 s window
            if musicRateUnverified { ownLinesUntil = max(ownLinesUntil ?? .distantPast, at.addingTimeInterval(3)) }
            // No line of its own because Music reused the decoder in use (it logs one per decoder, and a
            // lossy track needs an AAC one): the newest line, at this rate and lossless, is this track's
            // too (pastor, 2026-10-16: "Five Stop Mother Superior Rain" after an ALAC 16-bit 44.1k stream).
            let reused = own == nil && !libLossy ? decoderRates.last.flatMap { $0.rate == r && $0.lossless ? $0 : nil } : nil
            if let re = reused { log("new track \(name): no decoder line of its own; the decoder in use is lossless at \(Int(r)) Hz\(re.bits.map { ", \($0) bit" } ?? ""), so Music reused it") }
            // A stream's Music rate is read before its decoder exists and can be wrong (pastor, 2026-10-18: 48000
            // for a 44.1k ALAC stream, the DAC went 44.1 -> 48 -> 44.1): switching to it costs two switches and
            // seconds of a wrong label, so hold the gate for the stream's own line (it came 1.4-2.3 s after Playing).
            if own == nil, reused == nil, lib.streamed, !libLossy, neededRate(r) != nil {
                awaiting = AwaitingTrack(name: name, tPlay: at, until: MonotonicInstant.now.addingTimeInterval(3), fallback: (date: at, rate: r, bits: nil, lossless: true), musicRate: true, holdForLossless: true, lossyFallback: nil)
                // #122: Show "? bit" while holding for the stream's own lossless line.
                setSource(nil, lossy: false, known: false)
                // Not held anywhere (a skip or an advance while playing): B would play the new track at the old
                // rate for the whole wait, then rewind (GitHub #57). Close the gate: B holds at the track's first
                // sample, and the play restarts from there at the right rate once the line decides.
                let held = gatePending || latchedAt != nil || marker.load(ordering: .acquiring) >= 0 || latchZeros.load(ordering: .acquiring) > 0
                if !held {
                    armAt = nil; lateArmAt = nil
                    gatePending = true; gateMarkedAt = nil; gate.store(1, ordering: .releasing)
                } else if preLatchedAtGap, !gatePending, latchedAt == nil {
                    // #142: the pre-latch set the marker with no owner; the hold owns it now, so the stray-marker
                    // check does not let B go on 0.5 s into the 3 s wait. The wait's end or the line releases it.
                    latchedAt = MonotonicInstant.now
                }
                if alreadyPausedAt != nil { playAgain() }
                log("new track \(name): Music says \(Int(r)) Hz for a streamed track with no decoder line of its own yet; \(held ? "holding at the gate or the old track's end" : "closing the gate") for its line (3 s)")
                return
            }
            let trustedBits = own.flatMap { depthTrusted($0.date, tPlay: at) ? $0.bits : nil } ?? fileStats?.sourceBits
            let isLossless = own?.lossless ?? !(libLossy || (fileStats?.lossy ?? false))
            let lossyWhy: String? = isLossless ? nil
                : own != nil ? "track's own decoder line \(Int(r)) Hz (lossy)"
                : libLossy ? "library metadata (lossy AAC/MP3 local file or upload)"
                : "local file header (lossy codec)"
            let suffix = lineOverMusic ? " (its decoder line, not Music's rate)"
                : own != nil ? " (Music's rate for the track)"
                : fileStats != nil ? " (Music's rate for the track; file header\(fileStats?.sourceBits.map { " \($0)-bit" } ?? ""))"
                : " (Music's rate for the track; no decoder line at it yet)"
            decide(r, bits: trustedBits, lossless: isLossless, seenAgo: own.map { at.timeIntervalSince($0.date) } ?? 0,
                   name: name + suffix, tPlay: at,
                   sourceKnown: own != nil || libLossy || reused != nil || fileStats != nil, menuBits: reused?.bits, lineAt: own?.date,
                   alreadyPausedAt: alreadyPausedAt, lossyReason: lossyWhy)
            return
        }
        guard let line = decoderRates.last(where: { prev == nil || $0.date > prev! }) else {
            // A gapless successor can have its decoder set up before the previous track began (trial
            // m2: none logged for Wish You Were Here after Have a Cigar). A local file's own header
            // decides; a stream waits for its line.
            if let st = LocalTrack.currentStats(attempts: 3) {
                // lossless: true as before (a lossy mark would arm the stream upgrade path); the menu
                // still learns the file is lossy
                decide(st.sampleRate, bits: st.sourceBits, lossless: true, seenAgo: 0, name: name + " (file header, no decoder line)", tPlay: at, alreadyPausedAt: alreadyPausedAt)
                if st.lossy { setSource(nil, lossy: true, reason: "local file header (lossy codec)") }
                return
            }
            if preLatchedAtGap && !gatePending { disarm("no decoder line yet; releasing pre-latch") }
            if alreadyPausedAt != nil { playAgain() }
            awaiting = AwaitingTrack(name: name, tPlay: at, until: MonotonicInstant.now.addingTimeInterval(3), fallback: nil, musicRate: false, holdForLossless: true, lossyFallback: nil)
            setSource(nil, lossy: false, known: false)
            log("new track \(name): no decoder line for it yet; \(gatePending ? "holding at the gate" : "playing on at \(Int(curRate)) Hz") until one comes (3 s)")
            return
        }
        // A line from the previous track's own window may be that track's late setup, not this one's
        // (Executor bench: two skips ~12 s apart each took the track before's line, so Deadbeat Drag
        // played at 48k and Earth was switched to 44.1k; each track's own line came ~0.4 s after its
        // Playing). Wait briefly for a newer line; if none comes, this one decides.
        if let own = prevOwnUntil, line.date <= own {
            if preLatchedAtGap && !gatePending { disarm("waiting 1 s for track's own decoder line; releasing pre-latch") }
            if alreadyPausedAt != nil { playAgain() }
            awaiting = AwaitingTrack(name: name, tPlay: at, until: MonotonicInstant.now.addingTimeInterval(1), fallback: line, musicRate: false, holdForLossless: false, lossyFallback: nil)
            log("new track \(name): the newest decoder line (\(Int(line.rate)) Hz, \(String(format: "%.3f", at.timeIntervalSince(line.date))) s before Playing) may be the previous track's; waiting 1 s for its own")
            return
        }
        decide(line.rate, bits: depthTrusted(line.date, tPlay: at) ? line.bits : nil, lossless: line.lossless, seenAgo: at.timeIntervalSince(line.date), name: name, tPlay: at, lineAt: line.date, alreadyPausedAt: alreadyPausedAt, lossyReason: line.lossless ? nil : "decoder line \(Int(line.rate)) Hz (lossy)")
    }

    /// A line's depth is the new track's if it came within 3 s of its Playing, or as a pre-roll while the
    /// track before played. Else Integer Mode asks for nothing (widest format). The latch arm in
    /// handleLine uses the same pre-roll test, so it and decide() agree on the wanted format.
    private func depthTrusted(_ date: MonotonicInstant, tPlay: MonotonicInstant) -> Bool {
        tPlay.timeIntervalSince(date) <= 3 || preRollLines.contains(date)
    }

    /// Music's sample rate for the current track, if the current track is `name` (up to ~1 s of retries:
    /// it can read "missing value", or still the previous track, right at a change). Nil: Music didn't
    /// say; the decoder lines decide.
    private func musicTrackRate(name: String) -> Double? {
        let t0 = MonotonicInstant.now
        var mismatchCount = 0
        for attempt in 0..<6 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.15) }
            guard let t = scripts.trackRate() else { continue }
            if !name.isEmpty, t.name != name {
                mismatchCount += 1
                // Music has already moved on to another track (e.g., rapid skips); don't burn 2 s polling a stale name.
                if mismatchCount >= 2 { break }
                continue
            }
            if let r = t.rate { return r }
        }
        log("new track \(name): Music gave no sample rate for it within \(ms(t0)); using the decoder lines")
        return nil
    }

    /// The menu's source depth: measured from the samples once known, else Music's log.
    /// #122: Logs every `lossy: true` transition with its reason so any reported "lossy" label is traceable.
    private func setSource(_ bits: Int?, lossy: Bool, known: Bool = true, reason: String? = nil) {
        let newlyLossy = lossy && !sourceLossy
        logBits = bits; sourceLossy = lossy; sourceKnown = known
        if lossy { trackStartedLossy = true }
        if lossy, newlyLossy || reason != nil {
            log("source marked lossy: \(reason ?? "unspecified")")
        }
        publishSource()
    }

    /// Samples all on the 16-bit grid in a track whose own decoder line says a wider source: a 16-bit
    /// master in a 24-bit file (pastor, 2026-10-18: Road To Reno, the same 48127 samples on the grid on
    /// both plays and nothing off it for 36 s). The label keeps the depth Music's decoder reports. Not
    /// for a line that came 0.5 s or more after the line the decision was taken on (the next track's may arrive
    /// first; a stream's depth line follows its depthless 'qlac' line by milliseconds and is its own), nor for a
    /// near-grid verdict, which the Bit-perfect check words with the grid's depth.
    private var keepsLineDepth: Bool { gridVerdict == 16 && !gridNear && depthFromLine && !depthAdopted && (logBits ?? 0) > 16 }

    private var publishedDepth: Int? {
        keepsLineDepth ? logBits : gridVerdict.flatMap { $0 == 0 ? nil : $0 } ?? logBits
    }

    private func publishSource() {
        let shown = publishedDepth
        let lossy = sourceLossy || (gridVerdict == 0 && gridInferredLossy)
        RendererOutput.shared.set(sourceBits: lossy ? nil : shown, lossy: lossy)
        // only a source known to be lossless on no grid means Music changes the samples
        RendererOutput.shared.set(offGrid: !lossy && sourceKnown && gridVerdict == 0)
        RendererOutput.shared.set(nearGrid: !sourceLossy && gridNear ? gridVerdict ?? 0 : 0)
    }

    private func gridCounters() -> GridCounts {
        GridCounts(nz: gridNZ.load(ordering: .acquiring), off16: gridOff16.load(ordering: .acquiring), off24: gridOff24.load(ordering: .acquiring),
                   far16: gridFar16.load(ordering: .acquiring), low: gridLow.load(ordering: .acquiring), far24: gridFar24.load(ordering: .acquiring))
    }

    /// A new track (or decoder): measure its depth from here.
    private func resetGrid() {
        gridLast = gridCounters(); gridLastAt = MonotonicInstant.now
        gridMeter.reset(at: MonotonicInstant.now); gridInferredLossy = false
        RendererOutput.shared.set(offGrid: false)
        RendererOutput.shared.set(nearGrid: 0)
    }

    /// A lossless decoder took over, or a stream decided lossless went back to its lossy rendition: measure from
    /// here, skipping windows until one is on the 24-bit grid (or near the 16-bit one), at most `seconds`. An await
    /// armed before for longer is kept (#124: the take-back's lossless line must not cut the lossy line's 10 s short).
    private func restartGridAwaiting(_ seconds: TimeInterval) {
        let prior = gridMeter.awaitUntil
        resetGrid()
        if let prior { gridMeter.awaitClean(until: prior) }
        gridMeter.awaitClean(until: MonotonicInstant.now.addingTimeInterval(seconds))
    }

    /// No decoder line of its own: Music's library can still say the track is lossy, when it's an AAC or
    /// MP3 file on disk or an iCloud upload (pastor, 2026-09-30: 5 of 8 "? bit" tracks were uploaded AAC).
    /// Matched and Apple Music tracks stream lossless or AAC, so they stay unknown.
    private func libraryLossy(name: String) -> Bool { librarySource(name: name).lossy }

    /// `streamed`: a track with no file on disk that is not an iCloud upload: an Apple Music subscription
    /// track, or a stream whose library info Music leaves empty (pastor, 2026-10-18: kind "", cloud status
    /// missing value for the whole stream, a 48k one). Music's sample rate for it is the catalog AAC's, or
    /// the previous track's, whatever the stream plays.
    /// #121: Retries briefly if `trackSource()` fails or still reports the previous track's name; if still
    /// unavailable/mismatched, logs explicitly and treats the track as an unverified stream (`streamed: true`),
    /// never as a verified local file.
    private func librarySource(name: String) -> (lossy: Bool, streamed: Bool, filePath: String?) {
        var reported = scripts.trackSource()
        if reported == nil || (!name.isEmpty && reported?.name != name) {
            Thread.sleep(forTimeInterval: 0.05)
            reported = scripts.trackSource()
        }
        let res = SourceInference.resolveLibrarySource(expectedName: name, reported: reported)
        log(res.note)
        return (res.lossy, res.streamed, res.filePath)
    }

    /// Every 0.5 s: counts the window if Music played steadily through it (Music ramps the level at a
    /// pause, ~50 ms off every grid on the pastor Mac: a window starting within 1 s of a play, pause or
    /// track notice, or of a decoder line of the track (#124), is dropped, and so is the window before a pause). From 2 s into the track, with 0.5 s of
    /// nonzero samples counted, the depth the samples need; only ever up (16 -> 24 -> neither).
    private func checkGrid() {
        let snap = gridCounters()
        let win = GridCounts.window(from: gridLast, to: snap)
        let now = MonotonicInstant.now
        let start = gridLastAt
        gridLast = snap; gridLastAt = now
        guard let since = gridMeter.since else { return }
        // A window over 1 s long spans a switch (the routine blocks this loop, then watches Music for
        // 1 s while its notices still come in, so the notice test alone passes). It holds the track's
        // first ~0.07 s played into the old rate and Music's first buffer after the rewind, both off
        // every grid (Executor, 2026-10-04, Kind & Generous after a 96k track: 9368 and 706 samples past
        // 1/64 of a 16-bit step, every later buffer within 0.002 of one): "neither", not 16 bit.
        // #124: a window that starts within 1 s of a notice or a decoder line of the track (a seek, a rewind,
        // a decoder handover) is dropped too: those windows were 74-90% on the grid.
        let clean = SourceInference.gridWindowIsClean(playing: playing, inRoutine: inRoutine, start: start, end: now, measuringSince: since,
                                                      lastNoticeAt: lastInfoAt, lastDecoderLineAt: lastDecoderLineAt, holdingForLine: awaiting != nil)
        let step = gridMeter.add(win, clean: clean, at: now, minNonzero: Int(curRate))
        switch step.await {
        case .onGrid(let after)?: log("source depth: on the 24-bit grid \(String(format: "%.1f", after)) s after the lossless decoder; measuring")
        case .expired(let after)?: log("source depth: no window on the 24-bit grid within \(String(format: "%.1f", after)) s of the lossless decoder; measuring anyway")
        case nil: break
        }
        guard step.newVerdict, let v = gridMeter.verdict else { return }
        let t = gridMeter.total
        let (nz, o16, o24, low, f24) = (t.nz, t.off16, t.off24, t.low, t.far24)
        let near16 = gridMeter.near16, near24 = gridMeter.near24
        // Off every grid, and it's not known to be lossless: lossy if the track started on a lossy
        // decoder (it can stay on it after a lossless line: coffee, "Me and My Nothin'"), or if it has no
        // decoder line of its own, nothing readable in Music changes samples and the newest decoder line
        // was lossy (Music reuses a decoder across same-format tracks and logs no line: coffee, "Get
        // Behind the Mule" on Another Day's AAC decoder). With no such line it stays "? bit".
        if v == 0, !sourceLossy {
            gridInferredLossy = SourceInference.offGridIsLossy(trackStartedLossy: trackStartedLossy, upgradedToLossless: upgradedToLossless, sourceKnown: sourceKnown, newestDecoderLossy: newestDecoderLossy, lossyRendition: lossyRendition, musicLeavesSamplesAlone: musicLeavesSamplesAlone)
        }
        let why = v == 0 ? "on neither the 16- nor the 24-bit grid (\(o24) of \(nz) samples): \(sourceLossy ? "lossy" : gridInferredLossy ? (lossyRendition ? "lossy (on its lossy rendition since a lossy decoder line)" : trackStartedLossy ? "lossy (it started on a lossy decoder)" : "lossy (no decoder line of its own, the decoder it reused is lossy; Music's volume 100, Sound Check and Sound Enhancer off)") : !sourceKnown ? "no decoder line of its own, so lossy or changed by Music" : "Music changes them (volume, Sound Check, EQ) or the source is float")"
            : near16 ? "\(o24) of \(nz) samples within 1/64 of a 16-bit step but not on it: rounded in the playback path, not bit-exact"
            : near24 ? "\(o24) of \(nz) samples off the 24-bit grid, \(f24) of \(low) low-level ones past 3/8 of a step: rounded in the playback path, not bit-exact"
            : v == 24 ? "\(o16) of \(nz) samples off the 16-bit grid, all on the 24-bit grid" : "all \(nz) on the 16-bit grid"
        log("source depth from the samples: \(v == 0 ? "neither 16 nor 24 bit" : "\(v) bit") (\(why))\(logBits.map { $0 != v ? "; Music's log said \($0) bit" : "" } ?? "")\(keepsLineDepth ? "; the label keeps Music's \(logBits ?? 0) bit" : "")")
        publishSource()
    }

    /// Any thread: the playing track's Sound Check line (not the newest, which may be the next track's) to the menu.
    private func publishSoundCheck() {
        inboxLock.lock(); let line = soundChecks.forTrack(); inboxLock.unlock()
        RendererOutput.shared.set(soundCheck: line)
    }

    /// A new track began playing: lines logged from here on (past a short grace) are the next track's.
    private func soundCheckTrackStarted(at: MonotonicInstant) {
        inboxLock.lock(); soundChecks.trackStarted(at: at); inboxLock.unlock()
        publishSoundCheck()
    }

    /// Music quit: its lines and scalars are the old process's.
    private func forgetSoundChecks() {
        inboxLock.lock(); soundChecks.clear(); inboxLock.unlock()
        RendererOutput.shared.set(soundCheck: nil)
    }

    /// Music's readable settings that change samples are all off: volume 100, Sound Check and Sound
    /// Enhancer off (EQ can't be read; the Bit-perfect check asks to check it).
    private func musicLeavesSamplesAlone() -> Bool {
        let app = "com.apple.Music" as CFString
        CFPreferencesAppSynchronize(app)
        let scPref = MusicSoundCheckPref.parse(CFPreferencesCopyAppValue("optimizeSongVolume" as CFString, app))
        let en = CFPreferencesCopyAppValue("soundEnhancerEnabled" as CFString, app) as? NSNumber
        let vol = scripts.volume()
        // Music's own log line, with the scalar, is what counts: the preference can read off while Music
        // still scales (until Music restarts after the preference changes)
        inboxLock.lock(); let scLog = soundChecks.changesSamples(); let scLatest = soundChecks.forTrack(); inboxLock.unlock()
        let alone = !scPref.isEnabled && (en?.intValue ?? 0) == 0 && vol == 100 && scLog != true
        let scPrefText = scPref == .off ? "off" : scPref == .on ? "on" : "absent (on)"
        let scText = scLatest.map { "Music's log for the track: Sound Check \($0.on ? "on" : "off"), scalar \(String(format: "%.3f", $0.scalar))" } ?? "no Sound Check line in Music's log"
        log("source depth: Music's settings: Sound Check \(scPrefText), Sound Enhancer \(en.map { "\($0)" } ?? "absent (off)"), volume \(vol.map(String.init) ?? "?"), \(scText): \(alone ? "nothing readable changes the samples" : "may change them")")
        return alone
    }

    /// `menuBits`: a depth for the menu only (a reused decoder's); the DAC's format stays on `bits`.
    private func decide(_ rate: Float64, bits: Int?, lossless: Bool, seenAgo: TimeInterval, name: String, tPlay: MonotonicInstant, sourceKnown: Bool = true, menuBits: Int? = nil, lineAt: MonotonicInstant? = nil, alreadyPausedAt: MonotonicInstant? = nil, lossyReason: String? = nil) {
        resetGrid()
        trackStartedLossy = false; upgradedToLossless = false
        newestDecoderLossy = decoderRates.last.map { !$0.lossless } ?? false
        takeBackLine = false; takeBackLossyAt = nil; lossyRendition = false
        // decided on a lossless line of its own (one after its Playing, or within 3 s before it, as depthTrusted)
        ownLosslessLine = lossless && (lineAt.map { tPlay.timeIntervalSince($0) <= 3 } ?? false)
        trackRate = rate
        // a pre-roll line (the track before was playing) may be another track's: its own line can still correct it
        depthFromLine = bits != nil && !(lineAt.map { preRollLines.contains($0) } ?? false)
        depthAdopted = false
        decisionLineAt = lineAt
        setSource(bits ?? menuBits, lossy: !lossless, known: sourceKnown, reason: lossless ? nil : (lossyReason ?? "decide(\(Int(rate)) Hz, lossy)"))
        setWantBits(bits, lossless: lossless)
        if !lossless { lossyTrackAt = MonotonicInstant.now }
        lossyStartAt = lossless ? nil : MonotonicInstant.now
        let need = neededRate(rate)
        log("new track \(name): decoder \(rate) Hz \(lossless ? "lossless" : "lossy") (seen \(String(format: "%.3f", seenAgo)) s before Playing), DAC \(Int(curRate)) Hz\(need.map { " -> switch to \(Int($0))" } ?? "")")
        if let r = need {
            switchRate(r, name: name, tPlay: tPlay, pausedAt: alreadyPausedAt, newTrack: true)
        } else if let pAt = alreadyPausedAt {
            // Prior switch left Music paused because the user skipped mid-switch; landed track needs the
            // current DAC rate, so restart it cleanly from 0.001 s (#111).
            switchRate(curRate, name: name, tPlay: tPlay, pausedAt: pAt, newTrack: true)
        } else {
            if !gatePending, latchedAt != nil || latchZeros.load(ordering: .acquiring) > 0 || armAt != nil || marker.load(ordering: .acquiring) >= 0 { disarm("same rate after all") }
            publishResampled(curRate)
            releaseGate("same rate", name: name, tPlay: tPlay)
        }
    }

    private func handleLine(_ line: String, at: MonotonicInstant) {
        guard let parsed = DecoderInputFormat.parse(line) else { return }
        let rate = parsed.rate
        let lossless = parsed.lossless
        let bits = parsed.bits
        if decoderLineLog.shouldLog(parsed, at: at) {
            log("decoder: \(rate) Hz \(bits.map { "\($0)-bit " } ?? "")(\(lossless ? "lossless" : "lossy"))")
        }
        // Apple Music streams can start on a lossy 48k decoder and set up the lossless one seconds later.
        // #122: Allow late lossless upgrades up to 30 s (if not inside the next-track pre-roll window).
        let lossyElapsed = lossyTrackAt.map { at.timeIntervalSince($0) }
        let withinUpgradeWindow = lossyElapsed.map { $0 < 10 || ($0 < 30 && (scripts.remaining() ?? 0) > 13) } ?? false
        // The stream's depthless 'qlac' line took the upgrade and cleared lossyTrackAt; its 'alac ... from N-bit
        // source' line milliseconds later is the same upgrade's depth, not a new line (#143).
        let completesUpgrade = lossless && (pendingUpgrade.map {
            SourceInference.depthCompletesUpgrade(pendingRate: $0.rate, pendingBits: $0.bits, rate: rate, bits: bits, sincePending: at.timeIntervalSince($0.lineAt))
        } ?? false)
        let ownUpgrade = completesUpgrade || (lossless && (lossyStartAt.map { at.timeIntervalSince($0) < 30 } ?? false) && withinUpgradeWindow)
        if completesUpgrade, let up = pendingUpgrade { pendingUpgrade = (rate, bits, up.lineAt) }
        else if lossless, withinUpgradeWindow { pendingUpgrade = (rate, bits, at); lossyTrackAt = nil }
        decoderRates.append((at, rate, bits, lossless))
        let preRoll = bits != nil && lossless && !ownUpgrade && playing && !inRoutine && awaiting == nil && at > (ownLinesUntil ?? .distantPast)
        if preRoll {
            preRollLines.removeAll { at.timeIntervalSince($0) > 600 }
            preRollLines.append(at)
        }
        if decoderRates.count > 200 { decoderRates.removeFirst(100) }
        // #124: a line of the playing track (in its own window, or at its rate: a seek or a decoder handover; not
        // the next track's pre-roll) starts a handover the next measuring windows must not see
        let playingTracksLine = SourceInference.isPlayingTracksLine(preRoll: preRoll, lossless: lossless, atTrackRate: rate == trackRate, inOwnWindow: at <= (ownLinesUntil ?? .distantPast), left: awaiting == nil ? (scripts.remaining() ?? 0) : 0) // asked only for a cross-rate lossy line, never while a hold owns the line (the hold branch below records it; Music may answer slowly)
        if playingTracksLine { lastDecoderLineAt = at }
        // ALAC logs a 'qlac' line without the depth, then 'alac ... from N-bit source': a line in the
        // track's own window at its rate fills in the depth the menu shows
        // Music logs the next track's decoder within ~1 s of a skip (pastor, 2026-10-17: Old Brown Shoe, 16 bit,
        // then a 24-bit line 1.1 s later for the track after it), so only the first depth in the window counts.
        if let b = bits, lossless, rate == trackRate, let own = ownLinesUntil, at <= own {
            if depthFromLine {
                if b != logBits { log("decoder line at \(b) bit in the track's window ignored: its depth came from an earlier line (probably the next track's)") }
            } else {
                depthFromLine = true
                // a stream's depthless 'qlac' line and its 'alac ... from N-bit source' line come within milliseconds
                depthAdopted = !(decisionLineAt.map { at.timeIntervalSince($0) < 0.5 } ?? false)
                setSource(b, lossy: false)
                if wantBits == nil { setWantBits(b, lossless: true) }
            }
        }
        // The track's own decoder can come just after the decision, which took it as lossless for want
        // of a line (pastor: "Uniform", lossy line 18 ms later; its samples fit no grid and the
        // Bit-perfect check blamed Music). A lossy line at its rate in its own window says otherwise;
        // a later lossless line upgrades it as usual (lossyTrackAt). Not after the track's own lossless line:
        // that lossy line is Music setting up the stream's AAC rendition again (Down In It, labeled lossy for
        // the whole track); the #124 await below waits out the AAC samples instead.
        if lossless, rate == trackRate, let own = ownLinesUntil, at <= own { ownLosslessLine = true }
        if !lossless, SourceInference.ownLossyLineMarksLossy(sourceLossy: sourceLossy, takeBackLine: takeBackLine, ownLosslessLineSeen: ownLosslessLine),
           rate == trackRate, let own = ownLinesUntil, at <= own {
            log("the track's own decoder is lossy (\(Int(rate)) Hz)")
            lossyTrackAt = at; lossyStartAt = at
            setSource(nil, lossy: true, reason: "track's own decoder line \(Int(rate)) Hz (lossy) within window")
        }
        // After a take-back the stream sets up its AAC decoder again and plays the first part through it
        // (off every grid); the lossless decoder after it gets the grid a fresh start, as the upgrade does.
        if !lossless, takeBackLine, rate == trackRate, let own = ownLinesUntil, at <= own { takeBackLossyAt = at }
        else if lossless, takeBackLossyAt != nil, rate == trackRate, let own = ownLinesUntil, at <= own {
            takeBackLossyAt = nil
            restartGridAwaiting(5)
        }
        // #124: a stream decided lossless that logs a lossy line again (after the engine's rewind, or a seek) plays
        // its AAC rendition first: Age of Anxiety I, 96k/24, rewound to 0.001, played ~3.5 s of the 48k AAC (on
        // neither grid) before the ALAC, and the 5 s await armed before the rewind ran out 1 s before ALAC took
        // over, so the AAC samples settled the track at "neither". Measure over, and wait up to 10 s for the
        // lossless rendition back on the grid. The line's rate need not be the track's (the AAC one was 48k).
        if !lossless, !sourceLossy, sourceKnown, awaiting == nil, playingTracksLine {
            if gridMeter.awaitUntil == nil { log("lossy decoder line (\(Int(rate)) Hz) for a track decided lossless: measuring the depth again once the lossless rendition is back on the grid (up to 10 s)") }
            restartGridAwaiting(SourceInference.lossyRenditionAwait)
            lossyRendition = true
        }
        // the lossless decoder is back: measure again, so a label the lossy rendition turned lossy follows it
        if lossless, playingTracksLine || (lossyRendition && rate == trackRate && (scripts.remaining() ?? 0) > 13) {
            if gridInferredLossy, lossyRendition { restartGridAwaiting(SourceInference.lossyRenditionAwait) }
            lossyRendition = false
        }
        // A lossy label too late for the upgrade below to switch: the label alone follows the lossless line
        if lossless, sourceLossy, pendingUpgrade == nil, awaiting == nil, !inRoutine, playing,
           SourceInference.lateLineRelabelsLossless(sourceLossy: sourceLossy, lossless: lossless, atTrackRate: rate == trackRate, left: scripts.remaining() ?? 0) {
            log("a late lossless line at \(Int(rate)) Hz: the label follows it; playback is left alone")
            setSource(bits, lossy: false)
            // the lossless decoder plays now: off the grids can be Sound Check or volume, as after an upgrade (#143)
            upgradedToLossless = true
            restartGridAwaiting(SourceInference.lossyRenditionAwait)
        }
        // A stream's own line, in its window after Playing: it confirms Music's rate, or replaces it when the
        // lossless stream runs at another one. The upgrade switches again, as for a lossy start. Not gated on
        // `playing`: our own pause in the track-start switch puts it false, and the upgrade waits for the play.
        // The flag stays set after an upgrade; the line the switch's rewind creates, at the new rate, clears it.
        if musicRateUnverified, awaiting == nil, let own = ownLinesUntil, at <= own, at > (lastNewTrackAt ?? .distantPast) {
            if rate == trackRate {
                musicRateUnverified = false
                if let up = pendingUpgrade, up.rate != rate { pendingUpgrade = nil }
            } else if lossless {
                if pendingUpgrade?.rate != rate { log("the stream's own decoder is lossless at \(Int(rate)) Hz; Music said \(trackRate.map { "\(Int($0))" } ?? "?") Hz for the track") }
                if let up = pendingUpgrade, up.rate == rate {
                    pendingUpgrade = (rate, bits ?? up.bits, up.lineAt)
                } else {
                    pendingUpgrade = (rate, bits, at)
                }
            }
        }
        if var aw = awaiting, !inRoutine {
            // #122: While a stream is held at the gate for its own line, defer a lossy decoder line
            // (keep showing "? bit" and keep waiting for the ALAC line until the 3 s hold expires).
            if SourceInference.shouldDeferLossyDuringHold(lossless: lossless, holdingForStream: aw.holdForLossless) {
                aw.lossyFallback = (at, rate, bits, false)
                awaiting = aw
                log("holding \(aw.name): saw lossy decoder \(Int(rate)) Hz while waiting for lossless line (keeping ? bit until timeout)")
                return
            }
            awaiting = nil
            // the held track's own lossless line verifies its rate: no later pre-roll may take it over, no longer window for it (#142)
            if lossless { musicRateUnverified = false }
            decide(rate, bits: bits, lossless: lossless, seenAgo: -at.timeIntervalSince(aw.tPlay), name: aw.name, tPlay: aw.tPlay, lineAt: at, lossyReason: lossless ? nil : "decoder line \(Int(rate)) Hz (lossy) while awaiting")
            return
        }
        // A decoder for another rate while playing: the next track's pre-roll (8-12 s before the end:
        // arm the latch 1.5 s before it) or a user skip (arm now; Music leaves zeros between tracks).
        // Lines right after a track began are its own decoder (streams set it up after Playing).
        guard !inRoutine, playing, awaiting == nil, pendingUpgrade == nil, armAt == nil, latchedAt == nil,
              latchZeros.load(ordering: .acquiring) == 0, marker.load(ordering: .acquiring) < 0,
              at.timeIntervalSince(lastNewTrackAt ?? .distantPast) > 2,
              neededRate(rate) != nil || (rate == curRate && !(lossless && bits == nil) && formatDiffers(curRate, want: wantInt(preRoll ? bits : nil, lossless: lossless))) else { return }
        let left = scripts.remaining() ?? 0
        // More than 13 s left: a skip, a pre-roll set up early (Babyface bench: 105 s before the end of a streamed
        // track), or the playing track's own line, late. Nothing playing is interrupted on the line alone: a skip is
        // latched when its Playing comes, a pre-roll 1.5 s before the end.
        guard StallPolicy.armsLatchAtLine(left: left) else {
            skipLineAt = at
            lateArmAt = MonotonicInstant.now.addingTimeInterval(left - 1.5)
            log("decoder line for \(Int(rate)) Hz mid-track (\(String(format: "%.2f", left)) s left): playback is left alone; arming the boundary latch in \(String(format: "%.2f", left - 1.5)) s, or when a new track's Playing comes with it")
            return
        }
        let delay = max(0, left - 1.5)
        armAt = MonotonicInstant.now.addingTimeInterval(delay)
        armForSkip = false
        lateArmAt = nil
        log("next track needs \(Int(rate)) Hz; \(String(format: "%.2f", left)) s left, arming the boundary latch in \(String(format: "%.2f", delay)) s")
    }

    private func tickLatchAndGate() {
        if let aw = awaiting, MonotonicInstant.now > aw.until {
            awaiting = nil
            if let lf = aw.lossyFallback {
                log("no lossless decoder line for \(aw.name) within hold; deferred lossy \(Int(lf.rate)) Hz decides")
                decide(lf.rate, bits: nil, lossless: false, seenAgo: -lf.date.timeIntervalSince(aw.tPlay), name: aw.name, tPlay: aw.tPlay, lineAt: lf.date, lossyReason: "deferred lossy decoder \(Int(lf.rate)) Hz after stream hold timeout")
            } else if let f = aw.fallback, aw.musicRate {
                log("no decoder line of its own for \(aw.name) within 3 s; Music's \(Int(f.rate)) Hz decides")
                musicRateUnverified = true
                decide(f.rate, bits: nil, lossless: true, seenAgo: 0, name: aw.name + " (Music's rate for the track; no decoder line at it yet)", tPlay: aw.tPlay, sourceKnown: false)
            } else if let f = aw.fallback {
                log("no newer decoder line for \(aw.name) within 1 s; the earlier one decides")
                // the fallback line is from the previous track's window: its depth may be that track's
                decide(f.rate, bits: nil, lossless: f.lossless, seenAgo: aw.tPlay.timeIntervalSince(f.date), name: aw.name, tPlay: aw.tPlay, lossyReason: f.lossless ? nil : "fallback earlier lossy decoder \(Int(f.rate)) Hz")
            } else {
                log("no decoder line for \(aw.name) within 3 s; playing at \(Int(curRate)) Hz")
                resetGrid() // measure the new track afresh, and publish no old grid flags with the fallback (#143)
                let ll = libraryLossy(name: aw.name)
                setSource(nil, lossy: ll, known: ll, reason: ll ? "library metadata marked lossy after 3 s without decoder line" : nil)
                newestDecoderLossy = decoderRates.last.map { !$0.lossless } ?? false
                if latchedAt != nil || armAt != nil || latchZeros.load(ordering: .acquiring) > 0 { disarm("no rate") }
                releaseGate("no decoder line")
            }
        }
        regateIfSilent()
        if let l = lateArmAt, MonotonicInstant.now >= l, armAt == nil, armedAt == nil, latchedAt == nil, !inRoutine {
            lateArmAt = nil
            armAt = MonotonicInstant.now
            log("pre-roll came early; arming the boundary latch again")
        }
        if let a = armAt, MonotonicInstant.now >= a {
            armAt = nil
            armedAt = MonotonicInstant.now
            // a skip is reported after its gap went through A: stop at that gap if B hasn't played it
            if armForSkip, marker.load(ordering: .acquiring) < 0, let g = retroGap() {
                atBoundary.store(0, ordering: .relaxed)
                marker.store(g, ordering: .releasing)
                log("boundary latch: the skip's gap is \(ring.written - g) frames back, B \(g - ring.readPos) frames before it; latched there")
            } else {
                latchZeros.store(max(Int(0.01 * curRate), 1), ordering: .releasing)
                log("boundary latch armed at in frame \(inFrames.load(ordering: .relaxed))")
            }
            armForSkip = false
        }
        let m = marker.load(ordering: .acquiring)
        if let a = armedAt, m < 0, MonotonicInstant.now.timeIntervalSince(a) > 5 {
            latchZeros.store(0, ordering: .releasing); armedAt = nil
            log("no boundary within 5 s; disarmed")
        }
        if m >= 0, armedAt != nil, latchedAt == nil, !gatePending {
            armedAt = nil; latchedAt = MonotonicInstant.now
            log("latched at ring \(m) (fill \(ring.fill))")
        }
        if let l = latchedAt, MonotonicInstant.now.timeIntervalSince(l) > 4 { disarm("latched 4 s without a new track") }
        // a marker nobody owns (A set it just as the gate or latch was released): let B go on
        if StallPolicy.markerIsStray(markerSet: m >= 0, gatePending: gatePending, latched: latchedAt != nil, armed: armedAt != nil) {
            if let s = strayMarkerAt { if MonotonicInstant.now.timeIntervalSince(s) > 0.5 { strayMarkerAt = nil; releaseMarker(); log("stray marker at ring \(m); released") } }
            else { strayMarkerAt = MonotonicInstant.now }
        } else { strayMarkerAt = nil }
        if procA != nil, !inputSeen, let s = setUpAt, MonotonicInstant.now.timeIntervalSince(s) > 3 {
            inputSeen = true
            if aCycles.load(ordering: .relaxed) == 0 { log("no input IO from the virtual device 3 s after setup (Microphone permission prompt pending?)") }
        }
        if gatePending, m >= 0 {
            if gateMarkedAt == nil { gateMarkedAt = MonotonicInstant.now; log("gate: output started at ring \(m); waiting for the track's rate") }
            if let g = gateMarkedAt {
                let held = MonotonicInstant.now.timeIntervalSince(g)
                if !playing {
                    // another app's sound, or Music never reported Playing (or paused again since)
                    // a stream wait owns its marker (#142): its decision or its own 3 s end resolves it
                    if awaiting == nil, held > (gateWaitsForMusic ? 4.0 : 1.5) { releaseGate("Music not playing"); regateOnSilence = true }
                } else if awaiting == nil, held > 5 {
                    // Music says Playing, but no track decision is under way (its notices were dropped, or
                    // its decoder line never came): the 3 s waits end in a release, so this is a stuck gate
                    releaseGate("Music playing, no rate decision within 5 s")
                }
            }
        }
    }

    /// Another app's sound (or Music's tail after a quit) opened the gate while Music wasn't playing:
    /// Babyface bench, Kashmir then started ungated. Close the gate after 0.3 s of silence.
    private func regateIfSilent() {
        guard regateOnSilence, !gatePending, !playing, !inRoutine else { return }
        let silent = ring.written - lastNZ.load(ordering: .acquiring)
        guard silent >= Int(0.3 * curRate) else { return }
        regateOnSilence = false
        gatePending = true; gateMarkedAt = nil; gate.store(1, ordering: .releasing)
        log("gate closed again after \(silent * 1000 / max(Int(curRate), 1)) ms of silence")
    }

    /// The lossless decoder's rate and depth become the playing track's.
    private func adoptUpgrade(_ up: (rate: Float64, bits: Int?, lineAt: MonotonicInstant)) {
        trackRate = up.rate
        depthFromLine = up.bits != nil
        depthAdopted = false
        decisionLineAt = up.lineAt
        setSource(up.bits, lossy: false)
        upgradedToLossless = true
        setWantBits(up.bits, lossless: true)
    }

    /// Music idle for `after` seconds: release the DAC (hog released, mixable, emulated mute undone), so
    /// it's free for other apps that pick it, and the Sound menu works (picking a hogged DAC there
    /// hangs Control Center). The default output stays on the virtual device, A keeps reading it and
    /// other apps keep playing where Other apps and alerts says. It used to give the default back too:
    /// then a play started Music on that device until the take-back paused it (pastor Mac, 2026-09-30:
    /// ~1 s of Music on the MacBook Pro speakers, the default from before). Now Music's first moments
    /// go into the virtual device, where A drops them, and the take-back rewinds.
    private func stepAside(after: TimeInterval) {
        if armAt != nil || armedAt != nil || latchedAt != nil || latchZeros.load(ordering: .acquiring) > 0 { disarm("stepping aside") }
        // An upgrade still waiting for Music to play (paused right after the track began) is the track's rate and
        // source: the take-back keeps them. Dropped, the track resumed at Music's wrong rate and read lossy.
        if let up = pendingUpgrade {
            log("the track's lossless decoder is at \(Int(up.rate)) Hz; kept for the take-back")
            adoptUpgrade(up)
            resetGrid()
        }
        lateArmAt = nil; awaiting = nil; pendingUpgrade = nil; musicRateUnverified = false
        log("Music idle \(Int(after)) s: stepping aside (DAC released; the default output stays on the virtual device)")
        // the hours of idle ahead are when a stream goes stale unnoticed
        restartDecoderLog("stepping aside (\(decoderFeedStatus()))")
        dropInput.store(1, ordering: .releasing) // nothing reads the ring until the take-back
        tearDownDAC(steppingAside: true)
        if ls != 0 { log("virtual device scalar reset: \(CA.setScalar(ls, 1.0, Self.kRateScalar))"); lsScalar = 1 }
        resetLock()
        steppedAside = true
        // both start IO on the DAC: not while the Mac goes to sleep, the wake does them
        probeOwed = isSystemAsleep
        if !probeOwed { probeAfterStepAside(); othersToDACWhileIdle() }
        refreshReportedLatency()
    }

    /// While stepped aside the DAC is free and Music is idle: other apps play on it (shared, mixable),
    /// as before the release-only step-aside (owner, coffee 2026-10-01: YouTube while Music is idle
    /// belongs on the DAC). "Mute other apps" stays muted. The take-back moves them off it first.
    private func othersToDACWhileIdle() {
        guard dac != 0, CA.string(dac, kAudioDevicePropertyDeviceUID) == dacUID else { return }
        volume.start(virtual: ls, dac: dac, idle: true) // before the player: it starts at this level
        guard UserDefaults.standard.string(forKey: OtherAppsOutput.choiceKey) != OtherAppsOutput.mute else { return }
        var a = CA.addr(Self.kMusicOnly)
        guard ls != 0, AudioObjectHasProperty(ls, &a) else { return }
        let name = CA.string(dac, kAudioObjectPropertyName)
        othersFeed.store(0, ordering: .releasing)
        othersDevice = dac
        othersRestartAt = MonotonicInstant.now
        beginOthers { [unowned self] ok in
            if ok {
                othersFeed.store(1, ordering: .releasing)
                OtherAppsOutput.shared.setActive(dac)
                RendererOutput.shared.set(othersRoute: "Other apps play on \(name) (Music idle)", ok: true)
                log("other apps -> \(name) while Music is idle")
                refreshReportedLatency()
            } else {
                log("other apps: couldn't play on \(name) while idle; staying where they were")
                othersDevice = 0
            }
        }
    }

    /// The take-back after a release-only step-aside: A still runs and the default is still the virtual
    /// device (unless the user picked another output meanwhile: that one becomes the DAC, as when the
    /// engine runs). False if the DAC can't be set up.
    private func takeBackDAC() -> Bool {
        if !isAttached() { attach(true) }
        let d0 = CA.defaultOutput()
        let picked = d0 != ls && d0 != 0 ? d0 : nil
        if let p = picked { defaultBefore = p; log("default output was set to \(CA.string(p, kAudioObjectPropertyName)) while stepped aside") }
        let dacOK = dac != 0 && CA.string(dac, kAudioDevicePropertyDeviceUID) == dacUID
        guard let d = selectedDAC() ?? picked ?? (dacOK ? dac : chooseDAC()) else { log("no output device to play to"); return false }
        _ = syncMusicOnly()
        reclaimDefault()
        // other apps were on the DAC while idle: off it before it's taken (setUpDAC refuses a DAC
        // another client still plays to); setUpDAC puts them back where Other apps and alerts says
        if othersDevice == d || othersDevice == dac || othersLaunched?.device == d || othersLaunched?.device == dac {
            stopOthers()
            if othersBuild.isWorkerBusy {
                let t = MonotonicInstant.now
                let done = waitPlain(2) { !self.othersBuild.isWorkerBusy || self.shouldStop }
                log("other apps: waited \(ms(t)) for abandoned prepare on DAC (\(done ? "finished" : "still busy"))")
            }
        }
        // a gate or latch from before the step-aside can't be reached (A dropped everything since):
        // the switch would wait 1 s for it (pastor, 2026-09-30: "boundary NOT reached 1.009 s")
        gatePending = false; gateMarkedAt = nil
        gate.store(0, ordering: .releasing); latchZeros.store(0, ordering: .releasing)
        marker.store(-1, ordering: .releasing); atBoundary.store(0, ordering: .releasing)
        return setUpDAC(d)
    }

    /// Coffee bench (DragonFly Black, data/2026-09-28-coffee-5d75e9a): the step-aside's config changes
    /// on the DAC (mixable format, hog released) make coreaudiod pause and resume this process's IO
    /// context for the DAC, and the HAL client handles those on several threads. A resume handled
    /// before its pause is clamped at 0 and the pause stays. The context outlives the IOProcs, so every
    /// later start on that DAC in this process blocks 7.5 s and fails (35, "IO is still disabled
    /// after waiting"). Nothing in the process clears it (stop+start, setting up again,
    /// AudioHardwareUnload); a new process does. A short silent start here, while Music is paused and
    /// after tearDown's 3 s hold, finds it before a take-back would; then the app relaunches.
    private func probeAfterStepAside() {
        let d = dac
        guard d != 0, CA.devices().contains(d) else { return }
        var proc: AudioDeviceIOProcID?
        let cst = AudioDeviceCreateIOProcIDWithBlock(&proc, d, nil) { _, _, _, out, _ in
            for b in UnsafeMutableAudioBufferListPointer(out) { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
        }
        guard cst == noErr, let proc else { log("DAC probe: IOProc \(cst)"); return }
        let t = MonotonicInstant.now
        var st = AudioDeviceStart(d, proc)
        let took = ms(t)
        AudioDeviceStop(d, proc)
        AudioDeviceDestroyIOProcID(d, proc)
        // bench hook (one shot): `defaults write <bundle id> RendererProbeForceStuck -bool true` makes
        // this probe act as if it got 35, to test the relaunch
        if UserDefaults.standard.bool(forKey: "RendererProbeForceStuck") {
            UserDefaults.standard.removeObject(forKey: "RendererProbeForceStuck")
            log("DAC probe: start \(st) after \(took); RendererProbeForceStuck set: acting as if it were 35 (once)")
            st = 35
        }
        guard st == 35 else {
            log("DAC probe: start \(st) after \(took)\(st == noErr ? "" : " (not the stuck context; no relaunch)")")
            return
        }
        let last = UserDefaults.standard.object(forKey: Self.lastRelaunchKey) as? Date
        if let last, Date().timeIntervalSince(last) < 600 {
            log("DAC probe: start 35 after \(took): the DAC's IO context is stuck, but the app relaunched \(Int(Date().timeIntervalSince(last))) s ago; not again within 10 min (a take-back will fail)")
            return
        }
        log("DAC probe: start 35 after \(took): the DAC's IO context is stuck in this process; relaunching the app")
        UserDefaults.standard.set(Date(), forKey: Self.lastRelaunchKey)
        UserDefaults.standard.set("[Exclusive Mode] relaunched after a step-aside left the DAC's IO context paused (probe: start 35 after \(took)); the run before it is Nativerate-ExclusiveMode.1.log", forKey: Self.recoveryNoteKey)
        DispatchQueue.main.async { Self.relaunch() }
    }

    private static let lastRelaunchKey = "RendererLastRelaunch"

    /// A detached shell waits for this process to exit and opens the app again (the new run's log
    /// start keeps this run's as .1); the quit itself is the normal one (the engine stops and
    /// restores the output).
    private static func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Cap the wait loop at 60 s (300 x 0.2 s) so a stalled terminate() never leaves an infinite shell.
        p.arguments = ["-c", "i=0; while kill -0 \(getpid()) 2>/dev/null && [ $i -lt 300 ]; do sleep 0.2; i=$((i+1)); done; kill -0 \(getpid()) 2>/dev/null || /usr/bin/open \"$1\"", "relaunch", Bundle.main.bundlePath]
        do { try p.run() } catch { print("[Exclusive Mode] relaunch failed: \(error)"); return }
        NSApp.terminate(nil)
    }

    /// Music started playing while stepped aside (straight to the DAC): pause it, take the output
    /// back, then the switch routine sets the track's rate, rewinds to where the play began and plays.
    private func resumeFromIdle(_ info: [AnyHashable: Any], at: MonotonicInstant) {
        var activeInfo = info
        var activeAt = at
        var name = activeInfo["Name"] as? String ?? "(current track)"
        log("playback began while stepped aside (\(name)); taking the output back")
        inRoutine = true
        leftPaused = false
        FormatGuardWatcher.shared.clearMusicPaused()
        // #123: where the listener is, read before the pause: the switch below rewinds to it. The position after
        // the take-back is no measure of it: a pause Music missed kept it playing for seconds the rewind never
        // subtracted (bench: paused 4.010, rewound to 5.613).
        let positionAtTakeBack = scripts.position()
        var pausedAt = confirmPause("resume", firstStatus: scripts.pauseStatus(), sentAt: MonotonicInstant.now, alwaysLog: true).lastSendAt
        // Music's notices stay ignored through the setup and the rate decision: they echo our own
        // pause, which can take over 1 s (pastor Mac: Badlands' late Playing came after the wait, was
        // taken as a new track, and switched before the DAC was set up: NOT ready after 12 s).
        // switchRate below pauses, rewinds and plays anyway.
        sleepAborted = false
        let sleepsAtStart = sleeps
        steppedAside = false
        let aliveA = procA != nil && CA.string(ls, kAudioDevicePropertyDeviceUID) == Self.deviceUID
        if !aliveA, procA != nil { log("virtual device gone while stepped aside; setting up again"); tearDown(restoreDefault: false, resumeMusic: false) }
        let ok = !stopForSleep("taking the output back") && (aliveA ? takeBackDAC() : setUp(managePlayback: false))
        // willSleep arrived during the take-back (and didWake may have too): let go of the DAC and do it again
        // once awake. Music stays paused by us until then.
        if sleepAborted || slept(since: sleepsAtStart) {
            dropInput.store(1, ordering: .releasing)
            tearDownDAC(steppingAside: true)
            resetLock()
            if procA != nil && !aliveA && !ok { procA = nil }
            inRoutine = false
            steppedAside = true
            let kept = deferredTrackNotice.map { ($0.info, $0.at) } ?? (activeInfo, activeAt)
            deferredTrackNotice = nil; deferredPausedAt = nil
            resumeInfo = (kept.0, kept.1, true)
            resumeHeldForSleep = true
            resumeRetryAt = nil
            log("the take-back waits for the wake")
            return
        }
        if !ok, aliveA {
            // Music would play into a virtual device nobody plays out: give everything back instead
            log("taking the DAC back failed; giving the default output back as well")
            tearDownDAC()
            tearDown(restoreDefault: true, resumeMusic: false)
        }
        if !ok { procA = nil }
        guard ok else {
            inRoutine = false
            steppedAside = true
            // a skip made during this failed take-back must not replace the track of a later one
            deferredTrackNotice = nil; deferredPausedAt = nil
            let outcome = FailedTakeBack.decide(myPID: getpid(), currentDefault: CA.defaultOutput(), dac: dac,
                                                hogOwner: dac != 0 ? CA.hogOwner(dac) : -1)
            guard outcome == .resume else {
                // Music stays paused, so there is no play of our own to loop on: the listener's next Play,
                // however soon, tries again
                resumeRetryAt = nil
                leftPaused = true
                _ = scripts.pauseIfPlaying() // a Play made during the take-back
                log("setup failed (\(outcome)); staying stepped aside, Music stays paused")
                tellMusicPaused(outcome, dac)
                return
            }
            // Music plays to the DAC directly. Its Playing must not start another take-back: on the
            // coffee bench that looped every 11 s (and Music's pause didn't stop it, the play did).
            resumeRetryAt = MonotonicInstant.now.addingTimeInterval(30)
            log("setup failed; staying stepped aside, Music plays to the DAC directly; no take-back for 30 s")
            _ = playIfAllowed()
            return
        }
        resumeRetryAt = nil
        // the setup above did not drain the inbox: the track's own lines (a stream's AAC decoder, then its ALAC one) are still
        // queued and the decision below would see only the first (pastor, 2026-10-18: Old Brown Shoe read lossy for 27 s)
        pump()
        // If the listener skipped through tracks while we were taking the DAC back (#112), adopt the
        // latest track, pause it immediately (stopping wrong-rate playback), and treat it as a new track.
        var trackChangedDuringTakeBack = false
        if let def = deferredTrackNotice {
            deferredTrackNotice = nil
            deferredPausedAt = nil
            activeInfo = def.info
            activeAt = def.at
            name = activeInfo["Name"] as? String ?? "(current track)"
            trackChangedDuringTakeBack = true
            log("resume: track changed during take-back -> \(name); pausing and evaluating landed track")
            pausedAt = confirmPause("resume (landed track)", firstStatus: scripts.pauseStatus(), sentAt: MonotonicInstant.now, alwaysLog: false).lastSendAt
            pump()
            if let def2 = deferredTrackNotice {
                deferredTrackNotice = nil
                deferredPausedAt = nil
                activeInfo = def2.info
                activeAt = def2.at
                name = activeInfo["Name"] as? String ?? "(current track)"
            }
        }
        // the rate this track needs: the rate decided for it if it's the track that was playing (the
        // newest line can be the next track's pre-roll: Executor bench, Earth resumed on the next
        // track's 48k line), else its newest decoder line (Music decoded it before pausing), else the
        // local file's header; the DAC's current rate if none says
        var pid = (activeInfo["PersistentID"] as? NSNumber)?.int64Value ?? (name.isEmpty ? nil : Int64(truncatingIfNeeded: name.hashValue))
        // Double-check Music's actual current track in case a skip landed before its distributed notice arrived (#112).
        // #142: the live name sits between two id reads; the id counts only if both agree, so name and id belong to one track
        let liveIDBefore = MusicAppleEvents.currentTrackPersistentID()
        if let live = scripts.trackRate(), !live.name.isEmpty, live.name != name {
            log("resume: Music is already on \(live.name) (take-back started for \(name)); adopting current track")
            name = live.name
            // #142: the id Music's own notice will carry, or that notice would look like another track's (a station has none: the name's hash, as handleInfo gives it)
            // a skip during the reads makes the two ids differ; then the name hash stands in
            let liveIDAfter = MusicAppleEvents.currentTrackPersistentID()
            let liveID = liveIDBefore == liveIDAfter ? liveIDAfter.flatMap { StallPolicy.persistentID(fromHex: $0) } : nil
            pid = liveID ?? Int64(truncatingIfNeeded: name.hashValue)
            activeAt = MonotonicInstant.now
            trackChangedDuringTakeBack = true
            pausedAt = confirmPause("resume (current track)", firstStatus: scripts.pauseStatus(), sentAt: MonotonicInstant.now, alwaysLog: false).lastSendAt
        }
        let isNewTrack = trackChangedDuringTakeBack || (pid == nil || pid != lastTrackID)
        let recent = decoderRates.last.flatMap { MonotonicInstant.now.timeIntervalSince($0.date) < 30 ? $0.rate : nil }
        let rate: Float64?
        if !isNewTrack, let r = trackRate {
            rate = r
            log("resume: \(name) is the track that was playing; keeping its rate \(Int(r)) Hz; \(resumeSourceStatus())")
        } else if !isNewTrack {
            rate = recent ?? LocalTrack.currentStats(attempts: 2)?.sampleRate
            log("resume: \(name) is the track that was playing, with no rate decided for it; \(rate.map { "\(Int($0)) Hz" } ?? "the DAC's rate") (\(recent != nil ? "newest decoder line" : rate != nil ? "file header" : "nothing says")); \(resumeSourceStatus())")
        } else {
            // Another track: its own line can come after the take-back's setup (pastor Mac: Badlands'
            // 44.1k line 1.1 s after its Playing, after the rate was chosen; it played at the hymn's
            // 96k). Take a line from its Playing on (or just before), waiting up to 2 s for one.
            let since = activeAt.addingTimeInterval(-2)
            // Music's own rate for the track answers at once (as for a new track); the decoder-line
            // wait below cost 2 s on a take-back where Music logged none (pastor, 2026-09-30)
            let musicRate = musicTrackRate(name: name)
            var fileStats: CMPlayerStats? = nil
            // For local files without a Music rate or decoder line, read the file header immediately
            // instead of burning 2 s waiting for a decoder line that macOS 27 never logs for WAVs (#112/#114).
            if musicRate == nil, decoderRates.last.map({ $0.date <= since }) ?? true {
                fileStats = LocalTrack.currentStats(attempts: 2)
                if fileStats == nil {
                    let t0 = MonotonicInstant.now
                    _ = wait(2) { self.decoderRates.last.map { $0.date > since } ?? false }
                    log("resume: \(decoderRates.last.map { $0.date > since } ?? false ? "decoder line after \(String(format: "%.2f", MonotonicInstant.now.timeIntervalSince(t0))) s" : "no decoder line within 2 s")")
                }
            }
            let ownLine = decoderRates.last.flatMap { $0.date > since ? $0 : nil }
            let own = ownLine?.rate
            if fileStats == nil, own == nil {
                fileStats = LocalTrack.currentStats(attempts: 1)
            }
            let file = fileStats?.sampleRate
            // Music's rate for a stream can be another track's: its lines since its Playing can say so, now or later
            let streamRate = musicRate.map { r in
                SourceInference.takeBackRate(musicRate: r, linesSinceStart: decoderRates.filter { $0.date > activeAt }.map { DecoderInputFormat(rate: $0.rate, bits: $0.bits, lossless: $0.lossless) },
                                             streamed: librarySource(name: name).streamed)
            }
            if let m = musicRate, let s = streamRate, s.rate != m { log("resume: the stream's own decoder is lossless at \(Int(s.rate)) Hz; Music said \(Int(m)) Hz for the track") }
            musicRateUnverified = streamRate?.unverified ?? false
            rate = streamRate?.rate ?? own ?? file ?? recent
            resetGrid()
            trackStartedLossy = false; upgradedToLossless = false
            takeBackLossyAt = nil; lossyRendition = false
            // only a line at the rate the track plays at: another rate's is another track's or decoder's
            let trackLine = rate.flatMap { r in
                SourceInference.takeBackSourceLine(decoderRates.filter { $0.date > since }.map { DecoderInputFormat(rate: $0.rate, bits: $0.bits, lossless: $0.lossless) }, rate: r)
            }
            let losslessLine = decoderRates.last(where: { $0.date > since && $0.lossless && $0.bits != nil && $0.rate == rate })
            // a local file with only other tracks' lines (the header was not read above): its header says
            if trackLine == nil, fileStats == nil { fileStats = LocalTrack.currentStats(attempts: 1) }
            // the source comes from the same line the depth is pinned from
            if let l = trackLine {
                setSource(l.bits, lossy: !l.lossless, reason: l.lossless ? nil : "resume from idle on lossy decoder \(Int(l.rate)) Hz")
            } else {
                let fLossy = fileStats?.lossy ?? false
                setSource(fileStats?.sourceBits, lossy: fLossy, known: fileStats != nil, reason: fLossy ? "resume from idle on lossy local file" : nil)
            }
            // #125: one line with the source this branch decided, as handleInfo's "new track" line gives it: the
            // decoder lines it was taken from may not all be in the log, so a reader can't rebuild it from them
            let srcLine = trackLine
            let srcFrom = losslessLine != nil ? "its lossless decoder line" : trackLine != nil ? "its decoder line" : fileStats != nil ? "file header" : "nothing (unknown)"
            let srcRate = srcLine?.rate ?? fileStats?.sampleRate
            let srcBits = srcLine?.bits ?? (srcLine == nil ? fileStats?.sourceBits : nil)
            log("resume: new track \(name): source \(srcRate.map { "\(Int($0)) Hz " } ?? "")\(sourceKnown ? (sourceLossy ? "lossy" : "lossless") : "unknown")\(srcBits.map { ", \($0) bit" } ?? "") (from \(srcFrom))")
            newestDecoderLossy = decoderRates.last.map { !$0.lossless } ?? false
            // As for a new track, the track's own decoder lines can still come after the decision, also the
            // ones its rewind makes: they fill in the depth. Once its lossless line is in, the AAC decoder a
            // stream sets up again after the rewind is no verdict on the source.
            ownLinesUntil = max(ownLinesUntil ?? .distantPast, MonotonicInstant.now.addingTimeInterval(3))
            depthFromLine = losslessLine.map { !preRollLines.contains($0.date) } ?? false
            depthAdopted = false
            decisionLineAt = nil
            takeBackLine = losslessLine != nil
            if ownLine == nil && fileStats == nil { restartDecoderLog("take-back without a decoder line of its own (\(decoderFeedStatus()))") }
            log("resume: \(name) at \(rate.map { "\(Int($0)) Hz" } ?? "the DAC's rate") (\(musicRate != nil ? (musicRate == rate ? "Music's rate for the track\(musicRateUnverified ? ", unverified" : "")" : "its lossless decoder line") : own != nil ? "its decoder line" : file != nil ? "file header" : recent != nil ? "newest decoder line, may be another track's" : "nothing says")); \(ownLine == nil ? "no decoder line of its own yet; " : "")\(decoderFeedStatus())")
        }
        setWantBits(logBits, lossless: !sourceLossy)
        let target = rate.flatMap { neededRate($0) } ?? curRate
        if isNewTrack { trackRate = rate; soundCheckTrackStarted(at: activeAt) }
        lastTrackID = pid
        lastNewTrackAt = activeAt
        inRoutine = false
        switchRate(target, name: name, tPlay: activeAt, pausedAt: pausedAt, newTrack: isNewTrack, resumeAt: positionAtTakeBack, sleepsAtStart: sleepsAtStart)
    }

    /// #123: Confirms a pause just sent (`firstStatus`, its AppleEvent status, returned at `sentAt`): polls Music's
    /// player state every 0.1 s and sends pause again while Music still plays 0.25 s after the last send, up to
    /// three sends (StallPolicy.PauseConfirmation). `resent` is told of each resend with the state that called for
    /// it. Logs the AppleEvent statuses and the number of sends when more than one was needed, a status was an
    /// error, or the pause was not confirmed; always with `alwaysLog`. `lastSendAt`: when the last pause returned.
    @discardableResult
    private func confirmPause(_ what: String, firstStatus: OSStatus, sentAt: MonotonicInstant, alwaysLog: Bool,
                              resent: (String?) -> Void = { _ in }) -> (paused: Bool, lastSendAt: MonotonicInstant) {
        var confirm = StallPolicy.PauseConfirmation(sentAt: sentAt)
        var statuses = [firstStatus]
        var lastSendAt = sentAt
        var decision = StallPolicy.PauseConfirmation.Decision.wait
        while decision != .done && decision != .giveUp {
            _ = wait(StallPolicy.PauseConfirmation.pollInterval) { self.shouldStop }
            if shouldStop { break }
            let state = scripts.playerState()
            decision = confirm.observe(state: state, at: MonotonicInstant.now)
            if decision == .resend {
                statuses.append(scripts.pauseStatus())
                lastSendAt = MonotonicInstant.now
                resent(state)
            }
        }
        let paused = decision == .done
        if alwaysLog || confirm.sends > 1 || !paused || statuses.contains(where: { $0 != noErr }) {
            let outcome = paused ? "confirmed" : shouldStop ? "not confirmed (turned off)" : "NOT confirmed: Music still playing"
            log("\(what): pause \(outcome) \(ms(sentAt)) after the first send; sent \(confirm.sends == 1 ? "once" : "\(confirm.sends) times"), AppleEvent status \(statuses.map { String($0) }.joined(separator: ", "))")
        }
        return (paused, lastSendAt)
    }

    private func resumeSourceStatus() -> String {
        "source depth kept: \(sourceLossy ? "lossy" : publishedDepth.map { "\($0) bit" } ?? "unknown")"
    }

    /// Asks B to go on past the current marker. The release names that marker: B runs it some cycles
    /// later, and a cut or gate placed in between must stay.
    private func releaseMarker() {
        releaseOf.store(marker.load(ordering: .acquiring), ordering: .releasing)
        releaseGen.store(cutGen.load(ordering: .acquiring), ordering: .releasing)
        _ = MarkerRelease.queue(command)
    }

    private func disarm(_ why: String) {
        let wasLatched = latchedAt != nil || marker.load(ordering: .acquiring) >= 0
        armAt = nil; armedAt = nil; latchedAt = nil; lateArmAt = nil
        latchZeros.store(0, ordering: .releasing)
        if wasLatched || marker.load(ordering: .acquiring) >= 0 { releaseMarker() }
        log("\(why); \(wasLatched ? "latch released" : "disarmed")")
    }

    private func releaseGate(_ why: String, name: String = "(current track)", tPlay: MonotonicInstant? = nil) {
        guard gatePending else { return }
        if playing, marker.load(ordering: .acquiring) >= 0, let g = gateMarkedAt, MonotonicInstant.now.timeIntervalSince(g) > 0.5 {
            // held long (the DAC coming up, a stream's late decoder line): continuing would keep that
            // much latency until the next pause, so start over from where the play began
            log("gate held \(String(format: "%.0f", MonotonicInstant.now.timeIntervalSince(g) * 1000)) ms (\(why)); restarting the play")
            switchRate(curRate, name: name, tPlay: tPlay ?? g)
            return
        }
        gatePending = false
        gate.store(0, ordering: .releasing)
        if marker.load(ordering: .acquiring) >= 0 {
            releaseMarker()
            let held = gateMarkedAt.map { String(format: "%.0f ms", MonotonicInstant.now.timeIntervalSince($0) * 1000) } ?? "< 10 ms"
            log("gate released (\(why)) \(held) after the output started")
        }
        gateMarkedAt = nil
    }

    /// The DAC rate the track needs (computed directly from the DAC stream's available physical
    /// formats — including non-mixable formats when hogged — intersected with the virtual device's
    /// supported rates), or nil if the devices already run at it.
    private func neededRate(_ rate: Float64) -> Float64? {
        let lsRates = CA.nominalRates(ls)
        guard let chosen = DACFormatPolicy.selectRate(
            target: rate,
            available: CA.availablePhysicalFormats(dacOut),
            nominalRates: CA.nominalRates(dac),
            allowedRates: Set(lsRates),
            allowNonMixable: hogged,
            requireSupportedOutput: true,
            preferMultiples: Defaults.preferSampleRateMultiples,
            maxRate: Defaults.maxSampleRate
        ) else { return nil }
        guard chosen != curRate || formatDiffers(curRate, want: wantBits) else { return nil }
        return chosen
    }

    /// Integer Mode changes the DAC's depth at `rate`: a track that wants an integer depth and the DAC isn't
    /// at the format picked for it, or the DAC is at a format the option set and this track
    /// doesn't want it. False whenever the option plays no part (only depth and int/float compared:
    /// a DAC that reads its format back with other flags must not restart every same-rate track).
    private func formatDiffers(_ rate: Float64, want: Int?) -> Bool {
        guard hogged, want != nil || appliedWant != nil, let f = dacFormat(rate, want: want) else { return false }
        let p = CA.physicalAndVirtual(dacOut).0
        return f.mBitsPerChannel != p.mBitsPerChannel || (f.mFormatFlags ^ p.mFormatFlags) & kAudioFormatFlagIsFloat != 0
    }

    /// The track's depth (16, 24 or 32; 20-bit ALAC maps to 24) if Integer Mode is on and the track is lossless, else nil.
    private func wantInt(_ bits: Int?, lossless: Bool) -> Int? {
        guard UserDefaults.standard.bool(forKey: Defaults.kIntegerMode), lossless, let raw = bits else { return nil }
        let b = raw == 20 ? 24 : raw
        guard [16, 24, 32].contains(b) else { return nil }
        return b
    }

    private func setWantBits(_ bits: Int?, lossless: Bool) {
        let w = wantInt(bits, lossless: lossless)
        if w != wantBits {
            let has = w.map { w in dacFormat(trackRate ?? curRate, want: w).map { Int($0.mBitsPerChannel) == w } ?? false } ?? false
            log("Integer Mode: \(w.map { w in has ? "\(w)-bit integer for this track" : "\(w)-bit asked for, but the DAC has no \(w)-bit integer format; current format" } ?? "off")")
        }
        wantBits = w
    }

    /// Where B should stop for a skip reported late: the earliest gap A saw within the ring window
    /// that B hasn't played yet (nil: none; B then stops immediately at ring.readPos).
    private func retroGap() -> Int? {
        gapHist.earliest(readPos: ring.readPos, written: ring.written, window: max(Int(1.0 * curRate), targetFill * 2))
    }

    /// Plug-in 1.1.6: the device reports B's trail as its output latency, so video stays in sync.
    private static let kLatency: AudioObjectPropertySelector = 0x4C53_6C74 // 'LSlt'
    private var reportedLatency = -1
    /// What video apps playing to the virtual device should assume: Music's switch margin when other apps
    /// share Music's path (old driver), else the way other apps really go: the loopback read, the
    /// player's ring, and the output device's own presentation delay (the app can't know that one).
    /// `LipSyncTrimMs` (hidden) shifts it for a bench.
    private func refreshReportedLatency() {
        guard others.isRunning, othersDevice != 0, othersFeed.load(ordering: .relaxed) != 0, curRate > 0 else {
            setReportedLatency(isMusicOnlyDriver ? 0 : targetFill)
            return
        }
        let rate = curRate
        let destRate = max(CA.nominal(othersDevice), 1)
        let dest = Int(Double(CA.presentationFrames(othersDevice, kAudioObjectPropertyScopeOutput)) * rate / destRate)
        let loop = Int(Double(CA.presentationFrames(ls, kAudioObjectPropertyScopeInput)) * rate / max(CA.nominal(ls), 1))
        let trim = Int(UserDefaults.standard.double(forKey: "LipSyncTrimMs") * rate / 1000)
        let total = max(0, others.latencyFrames + dest + loop + trim)
        if total != reportedLatency {
            log("lip sync: other apps' delay \(total) frames = player ring \(others.latencyFrames) + \(CA.string(othersDevice, kAudioObjectPropertyName)) \(dest) + loopback read \(loop)\(trim != 0 ? " + trim \(trim)" : "")")
        }
        setReportedLatency(total)
    }

    private var isMusicOnlyDriver: Bool {
        var a = CA.addr(Self.kMusicOnly)
        return ls != 0 && AudioObjectHasProperty(ls, &a)
    }

    private func setReportedLatency(_ frames: Int) {
        guard ls != 0, frames != reportedLatency else { return }
        var a = CA.addr(Self.kLatency)
        guard AudioObjectHasProperty(ls, &a) else { return }
        let st = CA.setCFNumber(ls, Self.kLatency, NSNumber(value: Int32(frames)))
        if st == noErr { reportedLatency = frames }
        log("virtual device latency -> \(frames) frames: \(st)")
    }

    // MARK: - The switch routine

    /// Music's notices since the last look go to the watch; when it asks, the pause script runs (a play is
    /// paused again) and its result goes back.
    private func holdMusicPaused(_ watch: inout StallPolicy.ListenerWatch, final: Bool = false) {
        let notices = noticeTap ?? []
        noticeTap = []
        guard watch.observe(notices: notices, now: MonotonicInstant.now, final: final) else { return }
        let prior = scripts.pauseIfPlaying()
        watch.pauseSent(prior: prior, to: MonotonicInstant.now)
        if let prior, StallPolicy.ListenerWatch.wasPlaying(prior) { log("  Music playing during the switch; paused again") }
    }

    /// `pausedAt`: when Music was paused, if a caller paused it already (resume from idle).
    /// `resumeAt`: Music's position when a resume from idle began its take-back (#123): a resumed same track
    /// rewinds to it (StallPolicy.resumePosition).
    private func switchRate(_ r: Float64, name: String, tPlay: MonotonicInstant, pausedAt: MonotonicInstant? = nil, newTrack: Bool = false, resumeAt: Double? = nil, sleepsAtStart: Int? = nil) {
        guard !shouldStop else { return }
        // sleep during the switch: nothing more is written to or started on the DAC
        let sleepMark = sleepsAtStart ?? sleeps
        let slept = { [unowned self] in self.slept(since: sleepMark) }
        let prev = inRoutine
        inRoutine = true
        defer { inRoutine = prev }
        switches += 1
        let t = MonotonicInstant.now
        let pauseTime = pausedAt ?? t // Music's position stops here; what it played is measured to here
        // Music can start playing before it posts Playing (after a relaunch): the gate saw the first
        // frame earlier, and that is where the play began
        let tPlay = gatePending ? min(tPlay, gateMarkedAt ?? tPlay) : tPlay
        // Music's notices from the start of the switch to the play decision (the boundary wait, the rate
        // change, the DAC wait, the command wait): the listener's play and pause in any of them decide
        // whether Music is played again
        noticeTap = []
        defer { noticeTap = nil }
        // Place the ring cut marker BEFORE running pauseIfPlaying() (~100-200 ms AppleScript) so B
        // stops at the inter-track gap (or current readPos) immediately instead of leaking resampled
        // next-track audio to the DAC while Music is being paused (#113).
        cutGen.wrappingAdd(1, ordering: .sequentiallyConsistent); MarkerRelease.awaitSettled(releaseInFlight) // a release still on its way to B must not clear the cut taken over here
        var m = marker.load(ordering: .acquiring)
        let retro = m < 0 && newTrack ? retroGap() : nil
        let how = m >= 0 ? (gatePending ? "held at the gate" : "latched at the old track's end")
            : retro.map { "latched at the gap before it (after the fact, \(ring.written - $0) frames back; B \($0 - ring.readPos) frames before it)" } ?? "not latched: cut at the play position"
        if m < 0 { atBoundary.store(0, ordering: .releasing); m = retro ?? ring.readPos; marker.store(m, ordering: .releasing) }
        latchZeros.store(0, ordering: .releasing); gate.store(0, ordering: .releasing)
        gatePending = false; gateMarkedAt = nil; armAt = nil; armedAt = nil; latchedAt = nil
        // one script reads Music's state and pauses it: paused already, and not by a caller, means the
        // listener paused after the Playing that brought us here. The rate still switches; Music stays
        // paused (it used to play again here).
        var watch = StallPolicy.ListenerWatch()
        let firstPause = scripts.pauseIfPlayingStatus()
        let firstPauseAt = MonotonicInstant.now
        watch.pauseSent(prior: firstPause.prior, to: firstPauseAt, byCaller: pausedAt != nil)
        // #123: a pause sent here is confirmed from Music's state and sent again while it still plays (each resend
        // goes to the watch as a pause that found Music playing); "paused again" below stays the safety net
        if let st = firstPause.status {
            confirmPause("switch \(switches)", firstStatus: st, sentAt: firstPauseAt, alwaysLog: false) { state in
                watch.pauseSent(prior: state, to: MonotonicInstant.now, byCaller: pausedAt != nil)
            }
        }
        let reached = wait(1) { self.atBoundary.load(ordering: .acquiring) != 0 || self.shouldStop }
        if shouldStop {
            holdMusicPaused(&watch, final: true)
            pausedBySwitchAtStop = !watch.listenerPaused
            return
        }
        if slept() { leaveSwitchForWake(&watch); return }
        let change = r != curRate || CA.nominal(dac) != r || CA.nominal(ls) != r || formatDiffers(r, want: wantBits)
        log("switch \(switches): \(name) \(change ? "needs \(Int(r)) Hz (DAC \(Int(curRate)))" : "restarts at \(Int(r)) Hz (no rate change)"); \(how); paused; boundary \(reached ? "reached" : "NOT reached") \(ms(t))")
        dropInput.store(1, ordering: .releasing) // the DAC can take seconds; don't let the ring overflow with zeros
        // another process can hold the DAC by now: asked before each write, restart and play
        // also false once the Mac goes to sleep, so a sleep during the waits below stops the next write or start
        let mayWrite = { [unowned self] in !slept() && self.mayUse(self.dac) }
        if change && !slept() { muteOutFormat(); syncHog(); applyRate(r, mayWriteDAC: mayWrite) }
        recorder?.segmentIn(inFrames.load(ordering: .acquiring), r)
        let td = MonotonicInstant.now
        if change && mayWrite() { // a refused rate never comes: no settle wait
            let target = dacFormat(r) ?? AudioStreamBasicDescription(mSampleRate: r, mFormatID: kAudioFormatLinearPCM, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0, mChannelsPerFrame: 0, mBitsPerChannel: 0, mReserved: 0)
            // A DAC stuck in a restart loop (MT 48: 45-55 s after a 44.1 -> 96 kHz switch) runs at ~36% of real
            // time: playing into it dropped audio and left the ring full. Music stays paused until it settles.
            let ready = StallPolicy.settle(first: 12, cancelled: { [unowned self] in self.shouldStop || slept() || !mayWrite() }, attempt: { [unowned self] timeout in
                DeviceFormat.waitUntilReady(self.dac, format: target, checkBitDepth: target.mBitsPerChannel != 0, timeout: timeout, cancelled: {
                    self.pump() // Music's notices: the listener's play and pause during the wait
                    self.holdMusicPaused(&watch)
                    return self.shouldStop || slept() || !mayWrite()
                }, stalled: {
                    guard let p = self.procB, mayWrite() else { return }
                    self.log("  DAC keeps stopping; restarting B")
                    _ = FormatGuard.restart(mayStart: mayWrite, stop: { AudioDeviceStop(self.dac, p) }, start: { AudioDeviceStart(self.dac, p) })
                }, note: { self.log($0) })
            }, stillWaiting: { [unowned self] in
                self.log("  DAC NOT ready after \(self.ms(td)): \(CA.formats(self.dacOut)); Music stays paused, waiting up to \(Int(StallPolicy.dacSettleExtraWait)) s more")
            })
            if shouldStop {
                holdMusicPaused(&watch, final: true)
                // this switch paused Music; the teardown plays it again unless the listener wanted it paused
                pausedBySwitchAtStop = !watch.listenerPaused
                log("  turned off during the DAC wait; switch abandoned\(pausedBySwitchAtStop ? "; Music plays again after the stop" : "")")
                return
            }
            if slept() { leaveSwitchForWake(&watch); return }
            log("  DAC \(ready ? "ready" : "NOT ready") after \(ms(td)): \(CA.formats(dacOut))")
            updateOutFormat()
            if ready {
                if isOutMuted {
                    guardAwaitsFormat = true
                } else {
                    FormatGuardWatcher.shared.expect(rate: CA.nominal(dac) > 0 ? CA.nominal(dac) : r)
                }
            }
        }
        command.store(2, ordering: .releasing)
        var flushed = mayWrite() && wait(1) { self.command.load(ordering: .acquiring) == 0 || self.shouldStop }
        if !flushed && mayWrite() {
            // One recovery. The flush stays queued either way: B alone moves the ring's read position and clears
            // the cut, so it does both when it next runs. Clearing them here would race a B that has just started.
            var restart = noErr
            if let p = procB {
                log("  B did not flush within 1 s; restarting B")
                AudioDeviceStop(dac, p)
                // B may have run after the wait gave up and before the stop: queue the flush again, so only
                // the restarted B can acknowledge it
                command.store(2, ordering: .releasing)
                restart = mayWrite() ? AudioDeviceStart(dac, p) : kAudioDevicePermissionsError
                log("  B restart: \(restart)")
            }
            flushed = restart == noErr && wait(2) { self.command.load(ordering: .acquiring) == 0 || self.shouldStop }
        }
        if !shouldStop && slept() { leaveSwitchForWake(&watch); return }
        if !shouldStop && isOutMuted { updateOutFormat() }
        dropInput.store(0, ordering: .releasing)
        let seg = outSegmentAt.exchange(-1, ordering: .acquiringAndReleasing)
        recorder?.segmentOut(seg >= 0 ? seg : outFrames.load(ordering: .acquiring), r)
        resetLock()
        pump()
        holdMusicPaused(&watch, final: true)
        let listenerPaused = watch.listenerPaused
        let held = !mayUse(dac) // not mayWrite(): a sleep is not another process's hold
        // stop() waits 20 s for this thread and then restores the output itself; a switch that was
        // blocked in CoreAudio past that must not pick the virtual output and play Music again
        if stoppedDuringSwitch(musicPaused: !listenerPaused) { return }
        if !listenerPaused && !musicRunning() {
            // the engine's own quit check is off during a switch; Music asked to play now would be relaunched
            _ = reclaimDefaultUnlessStopped(musicPaused: false)
            log("  Music quit during the switch: not played again; switch \(switches) done \(ms(t)) after the request")
            return
        }
        if listenerPaused {
            // as the play path does: the device poll would take a default moved during the switch
            // for the listener's pick and follow it
            if deferredTrackNotice != nil {
                // Stay paused as the listener requested, but clear lastTrackID so resuming evaluates the landed track (#111).
                deferredTrackNotice = nil
                deferredPausedAt = nil
                lastTrackID = nil
            }
            if held { lastTrackID = nil } // the next Play runs the switch again
            if !reclaimDefaultUnlessStopped(musicPaused: false) { return }
            log("  Music was paused by the listener (before or during the switch): stays paused; switch \(switches) done \(ms(t)) after the request")
            return
        }
        // If the listener skipped to another track while this switch ran (#111), do NOT play the
        // superseded track or burn 1 s in confirmPlaying(); hand straight off to the latest track
        // while keeping Music paused so zero wrong-rate audio plays.
        if deferredTrackNotice != nil {
            if !reclaimDefaultUnlessStopped(musicPaused: true) { return }
            deferredPausedAt = pauseTime
            log("  track changed during switch \(switches); keeping Music paused to evaluate latest track (\(ms(t)))")
            return
        }
        let rawPos = scripts.position()
        let played = pauseTime.timeIntervalSince(tPlay) + 0.05
        // measured to the pause, not to now: the paused position doesn't advance during the switch. A resume from
        // idle rewinds to the position read when its take-back began (#123). A new track always restarts at 0.001
        // (0.001 is a real seek when position reads 0.000); a resumed same track rewinds to the start if within
        // 2 s of it (#112).
        let startPos = StallPolicy.resumePosition(positionAtTakeBack: resumeAt, current: rawPos, played: played, newTrack: newTrack)
        if let s = startPos, !scripts.setPosition(s) { log("  could not rewind Music to \(String(format: "%.3f", s))") }
        // never let Music start on whatever coreaudiod fell back to
        if !reclaimDefaultUnlessStopped(musicPaused: true) { return }
        if slept() { leaveSwitchForWake(&watch); return } // no Play into a Mac going to sleep
        if held {
            lastTrackID = nil // the next Play runs the switch again, which asks who holds the DAC
            log("  switch \(switches) failed: another process holds the DAC; Music stays paused (\(ms(t)) after the request)")
            tellMusicPaused(FailedTakeBack.decide(myPID: getpid(), currentDefault: dac, dac: dac, hogOwner: CA.hogOwner(dac)), dac)
            return
        }
        if !flushed || isOutMuted {
            log("  switch \(switches) failed: \(flushed ? "the output is muted" : "B did not flush"); Music stays paused (\(ms(t)) after the request)")
            return
        }
        FormatGuardWatcher.shared.clearMusicPaused()
        guard let taken = playIfAllowed() else {
            lastTrackID = nil // the next Play runs the switch again
            return
        }
        if !taken { log("  warning: Music did not take the play command") }
        // the play re-creates this track's decoder: that line is its own, not a next track's
        ownLinesUntil = max(ownLinesUntil ?? .distantPast, MonotonicInstant.now.addingTimeInterval(SourceInference.ownLineWindowAfterPlay(rateUnverified: musicRateUnverified)))
        let fromTakeBack = resumeAt.map { !newTrack ? ", take-back began at \(String(format: "%.3f", $0))" : "" } ?? ""
        let posDesc = startPos.map { "rewound to \(String(format: "%.3f", $0)) (was \(rawPos.map { String(format: "%.3f", $0) } ?? "unreadable"), played ~\(String(format: "%.3f", played)) s\(fromTakeBack))" } ?? "position unreadable (not rewound)"
        log("  \(posDesc), play; switch \(switches) done \(ms(t)) after the request")
        confirmPlaying()
    }

    /// Sleep arrived during a switch: the DAC is let go, and the wake takes it back and runs the switch again.
    /// Music stays paused by us until then, unless the listener paused it.
    private func leaveSwitchForWake(_ watch: inout StallPolicy.ListenerWatch) {
        pump()
        holdMusicPaused(&watch, final: true)
        // the take-back reads the track from this: the same one resumes where it is, not from its start
        var kept: [AnyHashable: Any] = deferredTrackNotice?.info ?? [:]
        if deferredTrackNotice == nil {
            kept["Name"] = scripts.trackRate()?.name
            kept["PersistentID"] = lastTrackID.map { NSNumber(value: $0) }
        }
        deferredTrackNotice = nil; deferredPausedAt = nil
        command.store(2, ordering: .releasing) // B drops the cut and the old audio when it next runs
        steppedAsideForSleep = true
        stepAside(after: 0)
        if !watch.listenerPaused {
            resumeInfo = (kept, MonotonicInstant.now, true)
            resumeHeldForSleep = true
            resumeRetryAt = nil
        }
        log("switch \(switches): the Mac is going to sleep; \(watch.listenerPaused ? "Music was paused by the listener" : "the take-back waits for the wake")")
    }

    /// The engine was turned off while a switch ran. Music was paused by the switch: the teardown plays it again.
    private func stoppedDuringSwitch(musicPaused: Bool) -> Bool {
        guard shouldStop else { return false }
        if musicPaused { pausedBySwitchAtStop = true }
        log("  turned off during the switch; not selecting the virtual device or playing Music again")
        return true
    }

    /// reclaimDefault() for a switch; false when the engine was turned off before or during it. The check cannot
    /// cover a CoreAudio call already in flight: if stop() gave up on this thread and restored the output, a
    /// selection that lands after that is undone here (otherwise the teardown does it, once it runs).
    private func reclaimDefaultUnlessStopped(musicPaused: Bool) -> Bool {
        if stoppedDuringSwitch(musicPaused: musicPaused) { return false }
        reclaimDefault()
        guard shouldStop else { return true }
        if musicPaused { pausedBySwitchAtStop = true }
        inboxLock.lock(); let abandoned = stopAbandoned; inboxLock.unlock()
        log("  turned off while the virtual device was being selected; \(abandoned ? "restoring the output" : "the teardown restores it")")
        if abandoned { Self.recoverOutput() }
        return false
    }

    /// Music can end up paused after the switch's play: its late notices from our own pause arrive after
    /// the play (pastor Mac, 2026-09-30, a take-back: Paused 44 ms after the play; the owner had to
    /// press play). Watch Music's state for 1 s; play again, up to 3 times, but only if it never got
    /// going: paused after playing 0.3 s or more is the listener's pause, and stays.
    private func confirmPlaying() {
        for attempt in 1...4 {
            if shouldStop { return }
            var since: MonotonicInstant?
            let end = MonotonicInstant.now.addingTimeInterval(1)
            var state = "?"
            while MonotonicInstant.now < end {
                if shouldStop { return }
                state = scripts.playerState() ?? "?"
                if state == "playing" {
                    if since == nil { since = MonotonicInstant.now }
                } else if let s = since, MonotonicInstant.now.timeIntervalSince(s) >= 0.3 {
                    log("  Music played \(String(format: "%.1f", MonotonicInstant.now.timeIntervalSince(s))) s after the switch, then \(state): the listener's pause; not playing again")
                    return
                } else {
                    since = nil
                }
                _ = wait(0.2) { self.shouldStop }
            }
            if shouldStop { return }
            if state == "playing" { return }
            if attempt == 4 { log("  Music still isn't playing after 3 plays"); return }
            log("  Music is \(state) after the switch's play (check \(attempt)); play again")
            if playIfAllowed() == nil { return }
        }
    }

    // MARK: - Devices

    private func checkDevicesAndMusic() {
        guard !inRoutine else { return }
        if !retiredA.isClear, MonotonicInstant.now >= retiredRetryAt {
            retiredRetryAt = MonotonicInstant.now.addingTimeInterval(5)
            if retryRetiredA() { resetLock(); missingLSUntil = .distantPast }
        }
        if steppedAside {
            if lastTrackID != nil, !musicRunning() { log("Music quit (engine stepped aside)"); lastTrackID = nil; forgetSoundChecks() }
            return
        }
        if lastTrackID != nil, !musicRunning() {
            log("Music quit; the next play waits at the gate for its own decoder line")
            lastTrackID = nil
            forgetSoundChecks()
            playing = false
            // Relaunched Music played ~1.6 s before posting Playing (Babyface bench), and the last
            // decoder lines belong to the old session (one was taken 264 s later): gate the next
            // play, wait longer than usual for its Playing, and forget the old lines.
            if armAt != nil || armedAt != nil || latchedAt != nil || latchZeros.load(ordering: .acquiring) > 0 { disarm("Music quit") }
            awaiting = nil; pendingUpgrade = nil; musicRateUnverified = false; lossyTrackAt = nil; lossyStartAt = nil
            decoderRates = []; preRollLines = []; lastNewTrackAt = nil; ownLinesUntil = nil; trackRate = nil
            if !gatePending { gatePending = true; gateMarkedAt = nil; gate.store(1, ordering: .releasing) }
            gateWaitsForMusic = true
            trimIdle.store(1, ordering: .releasing)
        }
        // ahead of every backoff below: nothing plays the virtual device out without an IOProc A
        if procA == nil { restoreIfStranded() }
        if procA == nil, retryWaitingPause() { missingLSUntil = .distantPast }
        // the plug-in's device vanished (coreaudiod restarted?): start over with backoff
        if CA.string(ls, kAudioDevicePropertyDeviceUID) != Self.deviceUID {
            guard MonotonicInstant.now >= missingLSUntil else { return }
            log("virtual device gone; setting up again")
            tearDown(restoreDefault: false, resumeMusic: false)
            dacBusyAtSetUp = false
            if dacBusyForOthers() {
                log("DAC in use by another client; retrying in 60 s")
                missingLSUntil = MonotonicInstant.now.addingTimeInterval(60)
                return
            }
            if !setUp(skipIfDACBusy: true) {
                // another client plays to the DAC: each try moves the default output, so retry rarely
                let retryDelay: TimeInterval = dacBusyAtSetUp ? 60 : 5
                log("setup failed; retrying in \(Int(retryDelay)) s")
                missingLSUntil = MonotonicInstant.now.addingTimeInterval(retryDelay)
            }
            return
        }
        // The plug-in drops the attachment if it thinks we went away (it can misjudge a
        // reconfiguration); coreaudiod then moves the default off the virtual device. That move is
        // ours, not the user's: re-attach and take the default back instead of following it.
        if procA == nil {
            // A failed set-up left no callback: reclaiming the default now would route all system audio
            // to a virtual device nobody plays out. Set up again, with the same backoff.
            guard retiredA.isClear else { return } // no new callback until the old one is gone
            guard MonotonicInstant.now >= missingLSUntil else { return }
            log("engine not running; setting up again")
            tearDown(restoreDefault: false, resumeMusic: false)
            dacBusyAtSetUp = false
            if dacBusyForOthers() {
                log("DAC in use by another client; retrying in 60 s")
                missingLSUntil = MonotonicInstant.now.addingTimeInterval(60)
                return
            }
            if !setUp(skipIfDACBusy: true) {
                let retryDelay: TimeInterval = dacBusyAtSetUp ? 60 : 5
                log("setup failed; retrying in \(Int(retryDelay)) s")
                missingLSUntil = MonotonicInstant.now.addingTimeInterval(retryDelay)
            }
            return
        }
        if !isAttached() {
            log("attachment lost; re-attaching")
            reclaimDefault()
            return
        }
        let dacPresent = dac != 0 && CA.string(dac, kAudioDevicePropertyDeviceUID) == dacUID
        let d = CA.defaultOutput()
        if !dacPresent {
            if procB != nil || formatListener != nil || othersDevice != 0 {
                // Clean up listeners, volume forwarder, others player, and published state for the gone DAC.
                tearDownDAC()
            }
            if let f = Self.fallbackOutput(excluding: ls) {
                dacMissingLogged = false
                dropInput.store(0, ordering: .releasing)
                log("DAC gone; playing to \(CA.string(f, kAudioObjectPropertyName)) instead")
                follow(f)
                return
            }
            guard MonotonicInstant.now >= missingDACUntil else { return }
            if !dacMissingLogged {
                dacMissingLogged = true
                dropInput.store(1, ordering: .releasing)
                log("DAC gone; no fallback output available (waiting for an output device to return)")
            }
            missingDACUntil = MonotonicInstant.now.addingTimeInterval(5)
            return
        }
        if let s = selectedDAC() {
            // Selected Device decides: follow a new selection; a new default output doesn't move the
            // engine, it only gets the default back (the audio keeps going to the selection)
            if s != dac {
                log("Selected Device changed to \(CA.string(s, kAudioObjectPropertyName)); following it")
                follow(s)
            } else if d != ls, d != 0, procB != nil {
                defaultBefore = d
                log("default output changed to \(CA.string(d, kAudioObjectPropertyName)); Selected Device \(CA.string(dac, kAudioObjectPropertyName)) stays the DAC; default -> virtual device: \(CA.setDefaultOutput(ls))")
            }
        } else if d != ls, d != 0, procB != nil || d != dac {
            defaultBefore = d
            if d == dac {
                // the DAC itself was picked (it stays listed in the Sound menu while hogged): it's
                // already where the audio goes; setting it up again would only cost a gap
                log("default output set to the DAC \(CA.string(d, kAudioObjectPropertyName)); default -> virtual device: \(CA.setDefaultOutput(ls))")
            } else {
                // the user (or the system) picked another output: play to it through the virtual device
                log("default output changed to \(CA.string(d, kAudioObjectPropertyName)); following it")
                follow(d)
            }
        }
    }

    /// Plays to `d` from now on: pause, give the old DAC back, set up the new one, play.
    private func follow(_ d: AudioObjectID) {
        let prev = inRoutine
        inRoutine = true
        defer { inRoutine = prev }
        let wasPlaying = musicPlaying()
        if wasPlaying { _ = scripts.pause(); _ = wait(1) { !self.playing || self.shouldStop } }
        tearDownDAC()
        dacBusyAtSetUp = false
        dacHeldAtSetUp = false
        let taken = setUpDAC(d)
        var outcome = FailedTakeBack.resume
        if taken {
            log("default output -> virtual device: \(CA.setDefaultOutput(ls))")
            if !waitPlain(2, { CA.defaultOutput() == self.ls }) { outcome = .otherOutput }
        } else {
            // never leave the system on a virtual device nobody plays out
            tearDownDAC()
            log("DAC setup failed; default output stays \(CA.string(d, kAudioObjectPropertyName)): \(CA.setDefaultOutput(d))")
            _ = waitPlain(2) { CA.defaultOutput() == d }
            outcome = FailedTakeBack.decide(myPID: getpid(), currentDefault: CA.defaultOutput(), dac: d, hogOwner: CA.hogOwner(d))
            // the attempt's own result counts too: the owner may have let go since
            if dacBusyAtSetUp || !mayUse(d) {
                // nothing would try again with the route half up: take it down; set up again once the DAC is free
                tearDown(restoreDefault: true, resumeMusic: false)
                missingLSUntil = MonotonicInstant.now.addingTimeInterval(60)
            }
        }
        if wasPlaying {
            // a failed set-up leaves Music on the device itself, where our muted B does not matter
            if outcome != .resume {
                log("Music stays paused: no usable output (\(outcome))")
                tellMusicPaused(outcome, d)
            } else if taken && isOutMuted {
                log("the output is muted; Music stays paused")
            } else {
                playChecked()
            }
        }
    }

    // MARK: - Clock lock

    private func resetLock() {
        phase0 = nil; integ = 0; dacScalarEst = 0; refillAsked = false
        prevStampB = nil
        lastStampA = nil; lastStampB = nil
        scalarHistory.removeAll(); waitingSince = nil; transientScalarLogged = false
        lockAfterCycles = (aCycles.load(ordering: .relaxed) + 8, bCycles.load(ordering: .relaxed) + 8)
    }

    /// Every 0.5 s: phase = virtual sample time now - DAC sample time now, error vs the phase at lock;
    /// virtual scalar = DAC's HAL scalar (EMA) * (1 + P + I), within +-300 ppm.
    /// Ring drops and gaps since the last control tick (the IO threads only count them).
    private func logRingFaults() {
        let under = ring.underruns.load(ordering: .relaxed), over = ring.overruns.load(ordering: .relaxed)
        if under > loggedUnderruns || over > loggedOverruns {
            log("ring: underrun +\(under - loggedUnderruns), overrun +\(over - loggedOverruns) frames; fill \(ring.fill)")
        }
        loggedUnderruns = under; loggedOverruns = over
    }

    /// At most every 10 s while B still writes zeros for an unconfirmed format.
    private func logMutedCycles() {
        let n = bMutedCycles.load(ordering: .relaxed)
        guard procB != nil, n > loggedMutedCycles, isOutMuted, MonotonicInstant.now.timeIntervalSince(mutedLoggedAt) >= 10 else { return }
        log("B still muted: \(n - loggedMutedCycles) silent cycles since the last report, \(n) in total")
        loggedMutedCycles = n
        mutedLoggedAt = MonotonicInstant.now
    }

    private func pll() {
        logRingFaults()
        logMutedCycles()
        guard procB != nil, !inRoutine, curRate > 0, retiredA.isClear,
              aCycles.load(ordering: .relaxed) >= lockAfterCycles.0,
              bCycles.load(ordering: .relaxed) >= lockAfterCycles.1,
              let (sA, hA, _) = stampA.get(), let (sB, hB, rawRB) = stampB.get() else { return }
        let backA = ClockScalarPolicy.wentBackward(from: lastStampA, to: sA, host: hA)
        let backB = ClockScalarPolicy.wentBackward(from: lastStampB, to: sB, host: hB)
        if backA || backB {
            log("clock: discontinuity, \(backA ? "virtual device" : "DAC") time went backwards (A \(lastStampA?.sample ?? 0) -> \(sA), B \(lastStampB?.sample ?? 0) -> \(sB)); re-locking")
            resetLock()
            return
        }
        lastStampA = (sA, hA); lastStampB = (sB, hB)
        let rB: Double
        if rawRB > 0.9 && rawRB < 1.1 {
            rB = rawRB
            prevStampB = (sB, hB)
        } else {
            // Driver does not report a usable mRateScalar (e.g. 0.0): estimate it from successive B timestamps.
            guard let prev = prevStampB else { prevStampB = (sB, hB); return }
            let dt = (hB - prev.h) / ticksPerSec
            guard dt >= 0.4 else { return }
            prevStampB = (sB, hB)
            let est = ClockScalarPolicy.estimatedRateScalar(frames: sB - prev.s, seconds: dt, nominalRate: curRate)
            guard est.isFinite, est > 0.9, est < 1.1 else { return }
            rB = est
        }
        let tpf = ticksPerSec / curRate
        let h = Double(mach_absolute_time())
        let phase = (sA + (h - hA) / (tpf * lsScalar)) - (sB + (h - hB) / (tpf * rB))
        // After a switch the DAC's HAL scalar converges for seconds (1.00115 at 88.2k in trial s2, and
        // seeding on it walked the phase to -285 frames), so the lock waits until it is steady: the
        // means of the older and newer halves of the last 4 s within 20 ppm. Steady, not near 1: the
        // DragonFly Black runs ~400 ppm fast at 44.1k and a 100 ppm gate never locked (the ring drained,
        // ~12 ms dropout every 30 s). Replayed on the MT 48 recordings: passes 3.3-5 s after the old
        // lock point, never fails once settled (worst 19 ppm at 192k). While waiting the virtual device
        // follows the DAC's scalar so the ring doesn't drain; after 30 s it locks on the 4 s mean anyway.
        if phase0 == nil {
            let t = h / ticksPerSec
            if waitingSince == nil { waitingSince = t }
            switch ClockScalarPolicy.evaluate(rB: rB, currentLS: lsScalar, now: t, waitingSince: waitingSince, history: &scalarHistory) {
            case .transient(let nextLS):
                if !transientScalarLogged {
                    transientScalarLogged = true
                    waitingForScalar = true
                    log("clock: ignoring transient DAC scalar \(String(format: "%.6f", rB)) (>1500 ppm off nominal); holding virtual clock near 1.0 until settled")
                }
                if ClockScalarPolicy.shouldPush(nextLS, current: lsScalar), CA.setScalar(ls, nextLS, Self.kRateScalar) == noErr { lsScalar = nextLS }
                return
            case .following(let nextLS):
                if !waitingForScalar {
                    waitingForScalar = true
                    log("clock: DAC scalar \(String(format: "%.6f", rB)) not steady yet; following it until the lock")
                }
                if ClockScalarPolicy.shouldPush(nextLS, current: lsScalar), CA.setScalar(ls, nextLS, Self.kRateScalar) == noErr { lsScalar = nextLS }
                return
            case .locked(let est, let timedOut, let mo, let mn):
                if timedOut, waitingForScalar {
                    log("clock: DAC scalar still moving after 30 s (\(String(format: "%.6f", mo)) -> \(String(format: "%.6f", mn)) over 4 s); locking on it")
                } else if waitingForScalar, let w = waitingSince {
                    log("clock: DAC scalar steady at \(String(format: "%.6f", est)) after \(String(format: "%.1f", t - w)) s")
                }
                dacScalarEst = est
            }
        }
        waitingForScalar = false
        // The lock holds the phase it starts from, so it holds the ring's fill too. After the follow to
        // the MacBook speakers the ring had drained (6656 frames under) and it locked at fill 0: no
        // margin, for good. Below half the target, refill first (B plays silence until it's back).
        if phase0 == nil && ring.fill < targetFill / 2 {
            if !refillAsked {
                refillAsked = true
                refill.store(1, ordering: .releasing)
                log("clock: ring at \(ring.fill) frames before the lock (target \(targetFill)); refilling first")
            }
            return
        }
        refillAsked = false
        // Above twice the target the ring filled while the DAC stalled: locking on it would keep seconds of
        // latency for good (and cut the end of the next track short), so B drops the oldest frames first.
        if phase0 == nil, StallPolicy.shouldTrimBeforeLock(fill: ring.fill, target: targetFill, boundaryPending: marker.load(ordering: .acquiring) >= 0) {
            log("clock: ring at \(ring.fill) frames before the lock (target \(targetFill)); dropping the oldest down to the target")
            trimToTarget.store(1, ordering: .releasing)
        }
        dacScalarEst = dacScalarEst == 0 ? rB : dacScalarEst + 0.1 * (rB - dacScalarEst)
        if phase0 == nil { phase0 = phase; log("clock lock: phase0 \(String(format: "%.3f", phase)), fill \(ring.fill), cycles A \(aCycles.load(ordering: .relaxed)) B \(bCycles.load(ordering: .relaxed))") }
        let err = phase - phase0!
        if abs(err) > 1000 {
            log("clock: phase jumped \(String(format: "%.0f", err)) frames (a device restarted?); re-locking")
            resetLock()
            return
        }
        let kp = 1 / (tau * curRate)
        integ = max(-300e-6, min(300e-6, integ + kp * err * 0.5 / (4 * tau)))
        let corr = max(-300e-6, min(300e-6, kp * err + integ))
        let s = dacScalarEst * (1 + corr)
        if ClockScalarPolicy.shouldPush(s, current: lsScalar), CA.setScalar(ls, s, Self.kRateScalar) == noErr { lsScalar = s }
        recorder?.clock(fill: ring.fill, phase: phase, err: err, dac: rB, lsSet: lsScalar,
                        over: ring.overruns.load(ordering: .relaxed), under: ring.underruns.load(ordering: .relaxed),
                        a: aCycles.load(ordering: .relaxed), b: bCycles.load(ordering: .relaxed), rate: curRate)
    }

    // MARK: - IO threads

    /// A: the virtual device's loopback input (float32; plug-in 1.1.4: 4 ch, 1-2 Music, 3-4 the other
    /// apps; older: 2 ch) -> ring, and the other apps -> others.ring.
    private func renderA(_ inInput: UnsafePointer<AudioBufferList>, _ inTime: UnsafePointer<AudioTimeStamp>) {
        // an old callback may still be registered: two would share the scratch buffers and both rings
        if inputHeld.load(ordering: .acquiring) != 0 {
            aCycles.wrappingAdd(1, ordering: .relaxed)
            return
        }
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
        guard let b = ins.first, let d = b.mData, b.mNumberChannels == 2 || b.mNumberChannels == 4 else { return }
        let n: Int
        let f: UnsafePointer<Float>
        if b.mNumberChannels == 4 {
            n = min(Int(b.mDataByteSize) / 16, Self.maxFrames)
            let src = d.assumingMemoryBound(to: Float.self)
            for i in 0..<n {
                scratchA[i * 2] = src[i * 4]; scratchA[i * 2 + 1] = src[i * 4 + 1]
                scratchO[i * 2] = src[i * 4 + 2]; scratchO[i * 2 + 1] = src[i * 4 + 3]
            }
            var pk: Float = 0
            for i in 0..<(n * 2) { pk = max(pk, abs(scratchO[i])) }
            if pk > Float(bitPattern: othersPeakA.load(ordering: .relaxed)) { othersPeakA.store(pk.bitPattern, ordering: .relaxed) }
            if othersFeed.load(ordering: .relaxed) != 0 { others.ring.write(scratchO, n) }
            f = UnsafePointer(scratchA)
        } else {
            n = Int(b.mDataByteSize) / 8
            f = UnsafePointer(d.assumingMemoryBound(to: Float.self))
        }
        // While dropInput != 0 (stepping aside or mid-switch), ch 3-4 still feed others.ring above,
        // and timestamps/cycles keep advancing, but ring-position state must NOT advance past ring.written.
        if dropInput.load(ordering: .acquiring) != 0 {
            gapRun = 0
            zeroRun = 0
            let t = inTime.pointee
            stampA.put(t.mSampleTime + Double(n), Double(t.mHostTime), t.mRateScalar)
            aCycles.wrappingAdd(1, ordering: .relaxed)
            return
        }
        let w0 = ring.written
        var cnz = 0, c16 = 0, c24 = 0, f16 = 0, low = 0, f24 = 0
        for i in 0..<(n * 2) {
            let x = f[i]
            if x != 0 {
                cnz += 1
                let isLow = abs(x) < 1.0 / 16
                if isLow { low += 1 }
                let a = x * 32768
                if a != a.rounded() {
                    c16 += 1
                    if abs(a - a.rounded()) > 1.0 / 64 { f16 += 1 }
                    let b = x * 8388608
                    if b != b.rounded() {
                        c24 += 1
                        if isLow && abs(b - b.rounded()) > 0.375 { f24 += 1 }
                    }
                }
            }
        }
        if cnz > 0 {
            gridNZ.wrappingAdd(cnz, ordering: .releasing); gridOff16.wrappingAdd(c16, ordering: .releasing)
            gridOff24.wrappingAdd(c24, ordering: .releasing); gridFar16.wrappingAdd(f16, ordering: .releasing)
            gridLow.wrappingAdd(low, ordering: .releasing); gridFar24.wrappingAdd(f24, ordering: .releasing)
        }
        let gl = gapLen.load(ordering: .relaxed)
        for i in 0..<n {
            if f[i * 2] == 0 && f[i * 2 + 1] == 0 {
                gapRun += 1
                if gapRun == gl {
                    gapHist.record(w0 + i + 1)
                }
            } else { gapRun = 0 }
        }
        if marker.load(ordering: .acquiring) < 0 {
            let lz = latchZeros.load(ordering: .acquiring)
            if lz > 0 {
                for i in 0..<n {
                    if f[i * 2] == 0 && f[i * 2 + 1] == 0 { zeroRun += 1 } else { zeroRun = 0 }
                    if zeroRun >= lz {
                        zeroRun = 0
                        if latchZeros.compareExchange(expected: lz, desired: 0, ordering: .acquiringAndReleasing).exchanged {
                            atBoundary.store(0, ordering: .relaxed)
                            marker.store(w0 + i + 1, ordering: .releasing)
                        }
                        break
                    }
                }
            } else if gate.load(ordering: .acquiring) != 0 {
                zeroRun = 0
                for i in 0..<n where f[i * 2] != 0 || f[i * 2 + 1] != 0 {
                    if gate.compareExchange(expected: 1, desired: 0, ordering: .acquiringAndReleasing).exchanged {
                        atBoundary.store(0, ordering: .relaxed)
                        marker.store(w0 + i, ordering: .releasing)
                    }
                    break
                }
            } else { zeroRun = 0 }
        }
        var i = n - 1
        while i >= 0 && f[i * 2] == 0 && f[i * 2 + 1] == 0 { i -= 1 }
        if i >= 0 { lastNZ.store(w0 + i + 1, ordering: .releasing) }
        ring.write(f, n)
        let t = inTime.pointee
        stampA.put(t.mSampleTime + Double(n), Double(t.mHostTime), t.mRateScalar) // end of this buffer
        let recPtr = activeRecorder.load(ordering: .acquiring)
        if recPtr != 0, let raw = UnsafeRawPointer(bitPattern: recPtr) {
            Unmanaged<VRecorder>.fromOpaque(raw).takeUnretainedValue().input(f, n, sample: t.mSampleTime, host: t.mHostTime)
        }
        inFrames.wrappingAdd(n, ordering: .releasing)
        aCycles.wrappingAdd(1, ordering: .relaxed)
    }

    /// B: ring -> the DAC's stereo pair, in its virtual format.
    private func renderB(_ outOutput: UnsafeMutablePointer<AudioBufferList>, _ outTime: UnsafePointer<AudioTimeStamp>) {
        let t = outTime.pointee
        stampB.put(t.mSampleTime, Double(t.mHostTime), t.mRateScalar)
        let outs = UnsafeMutableAudioBufferListPointer(outOutput)
        let fmt = OutFormat(packed: outFormat.load(ordering: .acquiring))
        let muted = fmt.isMuted // format not confirmed: run the ring as usual, write zeros
        let n = fmt.frameCount(in: outs, maxFrames: Self.maxFrames)
        guard n > 0 else {
            for b in outs { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            return
        }
        switch command.exchange(0, ordering: .acquiringAndReleasing) {
        case 1: // go on past the marker it was issued for; a newer one stays
            let releasing = releaseOf.exchange(-1, ordering: .acquiringAndReleasing)
            if MarkerRelease.apply(marker, releasing: releasing, cutGen: cutGen, issuedGen: releaseGen.load(ordering: .acquiring), inFlight: releaseInFlight) { atBoundary.store(0, ordering: .releasing) }
        case 2: // the DAC runs at the new rate: drop the wrong-rate start and the pause fade, refill
            releaseOf.store(-1, ordering: .releasing)
            marker.store(-1, ordering: .releasing); atBoundary.store(0, ordering: .releasing)
            ring.trim(keep: 0); bPlaying = false
            cutFadeGain = 1; cutFadeAction = 0
            outSegmentAt.store(outFrames.load(ordering: .relaxed), ordering: .releasing)
        default: break
        }
        let rampFrames = max(64, Int(Double(curRateA.load(ordering: .relaxed)) * 0.005)) // ~5 ms regardless of rate/buffer size
        let rampStep: Float = 1.0 / Float(rampFrames)
        if refill.exchange(0, ordering: .acquiringAndReleasing) != 0 {
            if bPlaying && cutFadeGain > 0 {
                cutFadeAction = 1 // fade out over 5 ms, then pause for refill
            } else {
                bPlaying = false; cutFadeGain = 0; cutFadeAction = 3
            }
        }
        if trimToTarget.exchange(0, ordering: .acquiringAndReleasing) != 0, marker.load(ordering: .acquiring) < 0 {
            if bPlaying && cutFadeGain > 0 {
                cutFadeAction = 2 // fade out over 5 ms, then trim and fade back in
            } else {
                ring.trim(keep: targetFill)
            }
        }
        let m = marker.load(ordering: .acquiring)
        // Snapshot ring.written BEFORE checking lastNZ so a concurrent renderA write of a new track's
        // first samples can never be trimmed past (idle-trim race fix).
        let wiSnap = ring.written
        if (!bPlaying || trimIdle.load(ordering: .relaxed) != 0), m < 0, lastNZ.load(ordering: .acquiring) <= ring.readPos, wiSnap - ring.readPos > targetFill {
            ring.trim(upTo: wiSnap, keep: targetFill)
        }
        if !bPlaying && ring.fill >= targetFill { bPlaying = true }
        if bPlaying {
            ring.read(scratch, n, limit: m)
            if m >= 0 && ring.readPos >= m { atBoundary.store(1, ordering: .releasing) }
        } else {
            scratch.update(repeating: 0, count: n * 2)
            // not playing: nothing past the marker can reach the DAC, so B is at it (a take-back after the
            // release-only step-aside waited out the switch's 1 s for this: "boundary NOT reached")
            if m >= 0 && ring.readPos >= m { atBoundary.store(1, ordering: .releasing) }
        }
        var cutScaled = false
        if cutFadeAction != 0 || cutFadeGain < 1 {
            if cutFadeAction == 1 || cutFadeAction == 2 {
                for k in 0..<n {
                    cutFadeGain = max(0, cutFadeGain - rampStep)
                    scratch[k * 2] *= cutFadeGain; scratch[k * 2 + 1] *= cutFadeGain
                }
                cutScaled = true
                if cutFadeGain <= 0 {
                    if cutFadeAction == 1 {
                        bPlaying = false
                        cutFadeAction = 3 // fade back in once refilled
                    } else {
                        if marker.load(ordering: .acquiring) < 0 { ring.trim(keep: targetFill) }
                        cutFadeAction = 3 // fade back in immediately on next buffer
                    }
                }
            } else if cutFadeAction == 3 && bPlaying {
                for k in 0..<n {
                    cutFadeGain = min(1, cutFadeGain + rampStep)
                    scratch[k * 2] *= cutFadeGain; scratch[k * 2 + 1] *= cutFadeGain
                }
                cutScaled = true
                if cutFadeGain >= 1 { cutFadeAction = 0 }
            }
        }
        if muted {
            for b in outs { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        } else {
            // software volume / mute (a DAC with no volume control): rate-scaled ~5 ms ramp across
            // buffers so high sample rates (192/384 kHz) with small buffers never click.
            let target = SoftwareVolume.shared.effectiveGain
            var scaled = cutScaled
            if target != 1 || softGain != 1 {
                let startedNonZero = softGain > 0
                var g = softGain
                for k in 0..<n {
                    if g < target { g = min(target, g + rampStep) }
                    else if g > target { g = max(target, g - rampStep) }
                    scratch[k * 2] *= g; scratch[k * 2 + 1] *= g
                }
                softGain = g
                if target > 0 || startedNonZero || g > 0 { scaled = true }
            }
            fmt.write(outs, scratch, n, &ditherRNG, scaled: scaled)
        }
        let recPtr = activeRecorder.load(ordering: .acquiring)
        if recPtr != 0, let raw = UnsafeRawPointer(bitPattern: recPtr) {
            if muted { scratch.update(repeating: 0, count: n * 2) } // record what the DAC got
            Unmanaged<VRecorder>.fromOpaque(raw).takeUnretainedValue().output(scratch, n, sample: t.mSampleTime, host: t.mHostTime)
        }
        outFrames.wrappingAdd(n, ordering: .releasing)
        bCycles.wrappingAdd(1, ordering: .relaxed)
        if muted { bMutedCycles.wrappingAdd(1, ordering: .relaxed) }
    }

    // MARK: - Helpers

    private func musicPlaying() -> Bool {
        musicRunning() && scripts.playerState() == "playing"
    }

    private func waitPlain(_ seconds: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = MonotonicInstant.now.addingTimeInterval(seconds)
        while MonotonicInstant.now < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.015) }
        return cond()
    }

    private func ms(_ t: MonotonicInstant) -> String { String(format: "%.3f s", MonotonicInstant.now.timeIntervalSince(t)) }

    private func log(_ s: String) { log.write(s) }
}

// MARK: - Output format for B

// SoftwareVolume, OutFormat, OvershootProtection, TPDFDither, DACFormatPolicy, DACStreamSelection, and OutputRecovery
// live in OutputFormat.swift so pure-logic tests compile them directly.

// MARK: - Other apps on the built-in speakers

/// Music only (plug-in 1.1.4): what every app but Music played into the virtual device (loopback
/// channels 3-4, written by A into `ring`) plays on the built-in speakers. Not bit-perfect and not
/// meant to be: AVAudioEngine converts the virtual device's rate to the speakers', and a varispeed
/// absorbs the drift between the two clocks (the virtual clock follows the DAC, the speakers have
/// their own), steered from the ring's fill by a slow P loop.
final class OthersPlayer {
    let ring = VRing(frames: 1 << 17)
    private(set) var device = AudioObjectID(0)
    private(set) var rate: Double = 0
    let configChanged = Atomic<Int>(0) // AVAudioEngine stopped itself (the speakers' configuration changed)
    private var engine: AVAudioEngine?
    private var varispeed: AVAudioUnitVarispeed?
    private var activeReader: ReaderGate?
    private var observer: NSObjectProtocol?
    private var target = 2048
    private var fillAvg = -1.0
    private var lastRate: Float = 1
    final class ReaderGate: @unchecked Sendable {
        let active = Atomic<Int>(0)
    }
    private final class RenderState: @unchecked Sendable {
        let started = Atomic<Int>(0)  // 1 once the ring reached the target
        let restarts = Atomic<Int>(0) // pre-rolls after running dry
        let peak = Atomic<UInt32>(0)  // peak |sample| played since the last takePeak (Float bits)
    }

    func takePeak() -> Float { Float(bitPattern: rs.peak.exchange(0, ordering: .relaxed)) }
    private let rs = RenderState()
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 16384 * 2)

    init() { scratch.initialize(repeating: 0, count: 16384 * 2) }
    deinit { stop(); scratch.deallocate() }

    var isRunning: Bool { engine?.isRunning ?? false }
    var latencyFrames: Int { engine == nil ? 0 : target }
    var status: String {
        guard engine != nil else { return "other apps: no player" }
        return "other apps: fill \(ring.fill) (target \(target)), varispeed \(String(format: "%.6f", lastRate)), dry \(rs.restarts.load(ordering: .relaxed))x, over \(ring.overruns.load(ordering: .relaxed))"
    }

    /// A started player, not yet adopted: `prepare` builds it on a background thread with its RT reader
    /// gated off (`readerGate.active == 0`), and `adopt` enables the reader on the engine thread after stopping
    /// any previous player so SPSC `VRing` access never races.
    final class Built: @unchecked Sendable {
        let engine: AVAudioEngine, varispeed: AVAudioUnitVarispeed
        let device: AudioObjectID, rate: Double, target: Int
        let readerGate: ReaderGate
        init(engine: AVAudioEngine, varispeed: AVAudioUnitVarispeed, device: AudioObjectID, rate: Double, target: Int, readerGate: ReaderGate) {
            self.engine = engine; self.varispeed = varispeed; self.device = device; self.rate = rate; self.target = target; self.readerGate = readerGate
        }
    }

    /// Builds and starts a player of `ring` (stereo at `rate`) on `device`. Nil (and stopped) if it can't,
    /// or if the output isn't `device`: playing into the virtual device would feed the other apps back into
    /// themselves. Blocking CoreAudio calls: never on the engine thread. The RT callback stays silent until
    /// `adopt` enables `readerGate`, so it never races with `stop()` or another consumer on `ring`.
    func prepare(device d: AudioObjectID, rate r: Double, log: (String) -> Void) -> Built? {
        guard r > 0, let fmt = AVAudioFormat(standardFormatWithSampleRate: r, channels: 2) else { log("other apps: no format at \(r) Hz"); return nil }
        let e = AVAudioEngine()
        guard let au = e.outputNode.audioUnit else { log("other apps: no output unit"); return nil }
        var dev = d
        var st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, 4)
        guard st == noErr else { log("other apps: output device -> \(CA.string(d, kAudioObjectPropertyName)): \(st)"); return nil }
        let target = max(2048, Int(r * 0.05))
        let readerGate = ReaderGate()
        let ring = self.ring, rs = self.rs, scratch = self.scratch
        let src = AVAudioSourceNode(format: fmt) { _, _, frameCount, abl -> OSStatus in
            let bufs = UnsafeMutableAudioBufferListPointer(abl)
            let n = min(Int(frameCount), 16384)
            guard bufs.count >= 2, let l = bufs[0].mData?.assumingMemoryBound(to: Float.self), let rt = bufs[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            guard readerGate.active.load(ordering: .acquiring) != 0 else {
                l.update(repeating: 0, count: n); rt.update(repeating: 0, count: n)
                return noErr
            }
            if rs.started.load(ordering: .relaxed) == 0 {
                // pre-roll (at start and after running dry): wait for the target, then drop any excess
                if ring.fill < target { l.update(repeating: 0, count: n); rt.update(repeating: 0, count: n); return noErr }
                ring.trim(keep: target)
                rs.started.store(1, ordering: .relaxed)
            }
            let got = ring.read(scratch, n)
            if got < n { rs.started.store(0, ordering: .relaxed); rs.restarts.wrappingAdd(1, ordering: .relaxed) }
            var pk: Float = 0
            for i in 0..<n { l[i] = scratch[i * 2]; rt[i] = scratch[i * 2 + 1]; pk = max(pk, abs(l[i]), abs(rt[i])) }
            if pk > Float(bitPattern: rs.peak.load(ordering: .relaxed)) { rs.peak.store(pk.bitPattern, ordering: .relaxed) }
            return noErr
        }
        let vs = AVAudioUnitVarispeed()
        e.attach(src); e.attach(vs)
        e.connect(src, to: vs, format: fmt)
        e.connect(vs, to: e.mainMixerNode, format: fmt)
        e.prepare()
        do { try e.start() } catch { log("other apps: player start failed: \(error)"); e.stop(); return nil }
        var cur = AudioObjectID(0); var z = UInt32(4)
        st = AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &cur, &z)
        guard st == noErr, cur == d else {
            log("other apps: player output is \(CA.string(cur, kAudioObjectPropertyName)), not \(CA.string(d, kAudioObjectPropertyName)); stopped")
            e.stop(); return nil
        }
        return Built(engine: e, varispeed: vs, device: d, rate: r, target: target, readerGate: readerGate)
    }

    /// Engine thread: the player `prepare` built becomes this one.
    func adopt(_ b: Built, log: (String) -> Void) {
        if engine != nil { stop() }
        rs.started.store(0, ordering: .releasing)
        ring.trim(keep: 0) // safe: no active RT consumer while readerGate.active == 0 and prior engine stopped
        engine = b.engine; varispeed = b.varispeed; activeReader = b.readerGate; device = b.device; rate = b.rate; target = b.target; fillAvg = -1; lastRate = 1
        configChanged.store(0, ordering: .releasing)
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: b.engine, queue: nil) { [weak self] _ in
            self?.configChanged.store(1, ordering: .releasing)
        }
        b.readerGate.active.store(1, ordering: .releasing)
        log("other apps -> \(CA.string(b.device, kAudioObjectPropertyName)) at \(Int(b.rate)) Hz (AVAudioEngine + varispeed; target fill \(b.target) frames)")
    }

    /// Any thread: a player that finished building after the engine loop ended or was abandoned.
    func discardLate(_ b: Built) {
        b.readerGate.active.store(0, ordering: .releasing)
        b.engine.stop()
    }

    /// Engine thread: a built player nobody wants any more.
    func discard(_ b: Built) {
        b.readerGate.active.store(0, ordering: .releasing)
        b.engine.stop()
    }

    /// Why the player needs a rebuild, if it does: stopped, or its output isn't `device` any more. A
    /// configuration-change notice alone isn't a reason (one comes after every start).
    func problem() -> String? {
        let notice = configChanged.exchange(0, ordering: .acquiringAndReleasing) != 0
        guard let e = engine else { return "the player isn't running" }
        guard e.isRunning else { return notice ? "the speakers' configuration changed; the player stopped" : "the player stopped" }
        var cur = AudioObjectID(0); var z = UInt32(4)
        if let au = e.outputNode.audioUnit, AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &cur, &z) == noErr, cur != device {
            activeReader?.active.store(0, ordering: .releasing)
            e.stop() // never play into another device (the virtual one would feed back)
            return "its output moved to \(CA.string(cur, kAudioObjectPropertyName))"
        }
        return nil
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        activeReader?.active.store(0, ordering: .releasing)
        engine?.stop()
        activeReader = nil; engine = nil; varispeed = nil; device = 0; rate = 0
        rs.started.store(0, ordering: .releasing)
        ring.trim(keep: 0) // the reader is stopped: the consumer side is ours
    }

    func setGain(_ gain: Float) {
        if let e = engine, e.mainMixerNode.outputVolume != gain { e.mainMixerNode.outputVolume = gain }
    }

    /// Every 0.5 s: varispeed = 1 + k (fill - target), smoothed, within +-2000 ppm (a few cents; the
    /// clocks differ by a few hundred ppm). Fill above target -> play faster.
    func steer() {
        guard let vs = varispeed, rs.started.load(ordering: .relaxed) != 0 else { return }
        let f = Double(ring.fill)
        fillAvg = fillAvg < 0 ? f : fillAvg + 0.2 * (f - fillAvg)
        let r = 1 + max(-0.002, min(0.002, 5e-7 * (fillAvg - Double(target))))
        lastRate = Float(r)
        vs.rate = lastRate
    }
}

// MARK: - Ring and time stamps

/// Single-producer single-consumer stereo float ring (A writes, B reads; the consumer alone trims).
final class VRing: @unchecked Sendable {
    let size: Int
    private let data: UnsafeMutablePointer<Float>
    private let w = Atomic<Int>(0), r = Atomic<Int>(0)
    let overruns = Atomic<Int>(0), underruns = Atomic<Int>(0)

    init(frames: Int) {
        size = frames
        data = .allocate(capacity: frames * 2)
        data.initialize(repeating: 0, count: frames * 2)
    }

    deinit { data.deallocate() }

    var written: Int { w.load(ordering: .acquiring) }
    var readPos: Int { r.load(ordering: .acquiring) }
    var fill: Int { written - readPos }

    func write(_ src: UnsafePointer<Float>, _ count: Int) {
        let wi = w.load(ordering: .relaxed), rd = r.load(ordering: .acquiring)
        var n = count
        let space = size - (wi - rd)
        if n > space { overruns.wrappingAdd(n - space, ordering: .relaxed); n = space }
        let mask = size - 1
        for i in 0..<n { let k = ((wi + i) & mask) * 2; data[k] = src[i * 2]; data[k + 1] = src[i * 2 + 1] }
        w.store(wi + n, ordering: .releasing)
    }

    /// Reads n frames, never at or past `limit` (>= 0); zeros for the rest. Underruns count only
    /// frames missing below the limit.
    @discardableResult
    func read(_ dst: UnsafeMutablePointer<Float>, _ n: Int, limit: Int = -1) -> Int {
        let rd = r.load(ordering: .relaxed), wi = w.load(ordering: .acquiring)
        let allowed = limit >= 0 ? max(0, min(n, limit - rd)) : n
        let take = min(allowed, wi - rd)
        let mask = size - 1
        for i in 0..<take { let k = ((rd + i) & mask) * 2; dst[i * 2] = data[k]; dst[i * 2 + 1] = data[k + 1] }
        if take < n { (dst + take * 2).update(repeating: 0, count: (n - take) * 2) }
        if take < allowed { underruns.wrappingAdd(allowed - take, ordering: .relaxed) }
        r.store(rd + take, ordering: .releasing)
        return take
    }

    /// Consumer side: drop the oldest frames so at most `keep` remain.
    func trim(keep: Int) {
        trim(upTo: w.load(ordering: .acquiring), keep: keep)
    }

    /// Consumer side: drop the oldest frames up to a snapshotted write position `wi` so at most
    /// `keep` frames prior to `wi` remain (never advances past audio written after `wi`).
    func trim(upTo wi: Int, keep: Int) {
        let rd = r.load(ordering: .relaxed)
        let target = wi - keep
        if target > rd { r.store(target, ordering: .releasing) }
    }
}

// VStamp and GapHistory live in OutputFormat.swift so pure-logic tests compile them directly.

// MARK: - Debug recording

/// vrender's format (research repo: vcheck.py, outcheck.py): <prefix>.in.f32 (what A read),
/// .out.f32 (what B played, as float), .cycles.txt / .in.cycles.txt (sample frames 0 host),
/// .segments.txt / .in.segments.txt (first frame, rate), .clock.csv. Streams to disk; enabled with
/// `defaults write <bundle id> RendererDebugRecord <prefix>` (+ RendererDebugRecordSeconds, 330).
final class VRecorder {
    private let prefix: String
    private let maxFrames: Int
    private let inRing = VRing(frames: 1 << 21), outRing = VRing(frames: 1 << 21)
    private let fIn: FileHandle, fOut: FileHandle, csv: FileHandle
    private let buf = UnsafeMutablePointer<Float>.allocate(capacity: (1 << 21) * 2)
    private let maxCycles: Int
    private let cycA: UnsafeMutablePointer<Double>, cycB: UnsafeMutablePointer<Double>
    private var nA = 0, nB = 0          // IO threads
    private var framesIn = 0, framesOut = 0
    private var segIn: [String] = [], segOut: [String] = []
    private let t0 = MonotonicInstant.now

    static func fromDefaults(log: (String) -> Void) -> VRecorder? {
        guard let prefix = UserDefaults.standard.string(forKey: "RendererDebugRecord"), !prefix.isEmpty else { return nil }
        let seconds = UserDefaults.standard.object(forKey: "RendererDebugRecordSeconds") as? Double ?? 330
        log("debug recording to \(prefix).* (\(Int(seconds)) s)")
        return VRecorder(prefix: prefix, seconds: seconds)
    }

    private init?(prefix: String, seconds: Double) {
        self.prefix = prefix
        maxFrames = Int(seconds * 192_000)
        maxCycles = Int(seconds * 192_000 / 64)
        for ext in ["in.f32", "out.f32"] { FileManager.default.createFile(atPath: "\(prefix).\(ext)", contents: nil) }
        FileManager.default.createFile(atPath: prefix + ".clock.csv", contents: "t,fill,phase,err,dacScalarHAL,lsScalarHAL,lsScalarSet,overruns,underruns,aCycles,bCycles,rate\n".data(using: .utf8))
        guard let a = FileHandle(forWritingAtPath: prefix + ".in.f32"), let b = FileHandle(forWritingAtPath: prefix + ".out.f32"),
              let c = FileHandle(forWritingAtPath: prefix + ".clock.csv") else { return nil }
        fIn = a; fOut = b; csv = c; _ = try? csv.seekToEnd()
        cycA = .allocate(capacity: maxCycles * 3); cycB = .allocate(capacity: maxCycles * 3)
    }

    @inline(__always) func input(_ f: UnsafePointer<Float>, _ n: Int, sample: Double, host: UInt64) {
        inRing.write(f, n)
        if nA < maxCycles { cycA[nA * 3] = sample; cycA[nA * 3 + 1] = Double(n); cycA[nA * 3 + 2] = Double(host); nA += 1 }
    }

    @inline(__always) func output(_ f: UnsafePointer<Float>, _ n: Int, sample: Double, host: UInt64) {
        outRing.write(f, n)
        if nB < maxCycles { cycB[nB * 3] = sample; cycB[nB * 3 + 1] = Double(n); cycB[nB * 3 + 2] = Double(host); nB += 1 }
    }

    deinit { buf.deallocate(); cycA.deallocate(); cycB.deallocate() }

    func segmentIn(_ frame: Int, _ rate: Double) { segIn.append("\(frame) \(rate)") }
    func segmentOut(_ frame: Int, _ rate: Double) { segOut.append("\(frame) \(rate)") }

    func clock(fill: Int, phase: Double, err: Double, dac: Double, lsSet: Double, over: Int, under: Int, a: Int, b: Int, rate: Double) {
        let line = String(format: "%.2f,%d,%.2f,%.3f,%.9f,%.9f,%.9f,%d,%d,%d,%d,%.0f\n", MonotonicInstant.now.timeIntervalSince(t0), fill, phase, err, dac, lsSet, lsSet, over, under, a, b, rate)
        if let data = line.data(using: .utf8) { try? csv.write(contentsOf: data) }
    }

    func drain() {
        for (r, f, isIn) in [(inRing, fIn, true), (outRing, fOut, false)] {
            let n = r.fill
            guard n > 0 else { continue }
            r.read(buf, n)
            let done = isIn ? framesIn : framesOut
            let keep = max(0, min(n, maxFrames - done))
            if keep > 0 { try? f.write(contentsOf: Data(bytes: buf, count: keep * 8)) }
            if isIn { framesIn += n } else { framesOut += n }
        }
    }

    func finish() {
        drain()
        func cycles(_ c: UnsafeMutablePointer<Double>, _ n: Int, _ path: String) {
            var s = ""
            for i in 0..<n { s += String(format: "%.0f %.0f 0 %.0f\n", c[i * 3], c[i * 3 + 1], c[i * 3 + 2]) }
            FileManager.default.createFile(atPath: path, contents: s.data(using: .utf8))
        }
        cycles(cycB, nB, prefix + ".cycles.txt")
        cycles(cycA, nA, prefix + ".in.cycles.txt")
        FileManager.default.createFile(atPath: prefix + ".segments.txt", contents: (segOut.joined(separator: "\n") + "\n").data(using: .utf8))
        FileManager.default.createFile(atPath: prefix + ".in.segments.txt", contents: (segIn.joined(separator: "\n") + "\n").data(using: .utf8))
        try? fIn.close(); try? fOut.close(); try? csv.close()
    }
}

// Core Audio HAL helpers (CA, HALAudioDevice, CoreAudioDeviceObserver) live in CoreAudioHAL.swift.

// MARK: - Volume forwarding

/// The volume keys and the sound menu change the default output's volume and mute: while the
/// engine runs that is the virtual device, which passes audio at unity. Its volume and mute are
/// forwarded to the DAC's own controls, so the stream to the DAC stays bit-perfect. The DAC's master
/// element (0) if it has a volume there, else the stereo pair's channel elements (Babyface Pro:
/// channels 1/2, no master, no mute).
/// Mapping: the slider is linear in dB from 0 dB down to -64 dB (4 dB per key step, 1 dB per
/// Option+Shift step), the same mapping plug-in 1.1.3 reports, so the virtual device reads the DAC's
/// own level and never above 0 dB; the bottom is the DAC's minimum. The DAC's own taper made one step
/// 8-9.5 dB on the Babyface. A DAC without dB controls gets the slider's value as its scalar.
/// A DAC with no settable volume: mute outputs silence (SoftwareVolume, B). With Settings > Exclusive Mode > Software
/// volume on, the slider scales B's output by the same mapping (0 dB is unity and untouched); with it
/// off, the virtual device is held at 0 dB, nothing attenuates, and the first volume key press that changes
/// the volume or the mute shows a notice that says so. Stop leaves the virtual device at 0 dB, unmuted.
/// While Music is idle (the DAC released, the virtual device still the default output) forwarding goes on: to
/// the DAC's own controls, or, on a DAC with none, to the other apps' player, whatever Software volume says
/// (FixedOutputLevels).
/// A DAC without a mute is muted by setting its volume to the minimum; unmute and stop restore the
/// level it had. A change made on the DAC itself (Audio MIDI Setup, TotalMix) moves the slider to
/// match. Comparisons are in slider units, so the DAC's own rounding (0.5 dB on the RME) doesn't echo.
/// Listeners run on their own queue: the keys keep working while a rate switch holds the engine thread.
final class VolumeForwarder {
    /// Set while a DAC without a mute is at its minimum for a mute: [UID, DAC scalar to restore].
    private static let mutedKey = "RendererDACMutedByVolume"
    private static let tolerance: Float32 = 0.01 // slider units (1/16 per key step)
    private static let noticeKey = "VolumeNoticeDACs" // UIDs of DACs without volume that have had the notice

    private let queue = DispatchQueue(label: "RendererEngine.volume")
    private let log: (String) -> Void
    private let activeFlag = Atomic<Int>(0)
    // on the queue
    private var active = false
    private var ls = AudioObjectID(0), dac = AudioObjectID(0), dacUID = ""
    private var volumeEls: [UInt32] = [], muteEls: [UInt32] = []
    private var emulatedMute = false
    private var mutedLevel: Float32 = 0 // DAC scalar before an emulated mute
    private static let topDB: Float32 = 0, rangeDB: Float32 = 64 // LSOutput.driver's kVolume_MaxDB, -kVolume_MinDB
    private var topDB: Float32 { Self.topDB }
    private var rangeDB: Float32 { Self.rangeDB }
    private var useDB = false
    private var dbDirect = false // the DAC has a dB range but no dB -> scalar conversion (DragonFly Black): set its dB
    private var idle = false // Music is idle: the DAC is released and only other apps play on it
    private var pinned = false // the DAC has no volume: mute is silence; the slider scales B's output only with Software Volume on, else it's held at 0 dB (but not while idle)
    private var levels = FixedOutputLevels() // slider, kept across engine restarts
    private var pinnedMuted = false
    private var pinnedUID = "" // the DAC levels and pinnedMuted belong to
    private static let idleLevelsKey = "IdleVolumeLevels" // [UID: slider] of DACs without volume, for other apps while Music is idle
    private var noticePending = false
    // engine thread
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init(log: @escaping (String) -> Void) { self.log = log }

    /// Engine thread, after the DAC is set up, and (`idle`) after it is released while Music is idle.
    func start(virtual ls: AudioObjectID, dac: AudioObjectID, idle: Bool = false) {
        let vols = Self.elements(dac, kAudioDevicePropertyVolumeScalar)
        let mutes = Self.elements(dac, kAudioDevicePropertyMute)
        if carryOn(virtual: ls, dac: dac, volumeEls: vols, muteEls: mutes, idle: idle) { return }
        stop()
        queue.sync {
            self.idle = idle
            self.ls = ls; self.dac = dac; self.dacUID = CA.string(dac, kAudioDevicePropertyDeviceUID)
            volumeEls = vols; muteEls = mutes; emulatedMute = false
            pinned = vols.isEmpty
            SoftwareVolume.shared.set(fixedOutput: pinned)
            RendererOutput.shared.set(fixedOutput: pinned)
            let owner = vols.isEmpty ? dacUID : ""
            if pinnedUID != owner {
                levels = FixedOutputLevels(idle: (Self.idleLevels[owner] as? NSNumber)?.floatValue ?? 1)
                pinnedMuted = false; pinnedUID = owner
            }
            guard !vols.isEmpty else {
                showPinned()
                active = true
                activeFlag.store(1, ordering: .releasing)
                return
            }
            applySoftware(level: 1, muted: false)
            let hasRange = Self.dbRange(dac, vols[0]) != nil
            dbDirect = hasRange && Self.dbToScalar(dac, vols[0], topDB) == nil && Self.settable(dac, kAudioDevicePropertyVolumeDecibels, vols[0])
            useDB = hasRange && (dbDirect || Self.dbToScalar(dac, vols[0], topDB) != nil)
            // start from the DAC's level, so nothing jumps
            let level = currentSlider() ?? 1
            let muted = mutes.first.flatMap { Self.get(dac, kAudioDevicePropertyMute, $0) }.map { $0 != 0 } ?? false
            let st = Self.set(ls, kAudioDevicePropertyVolumeScalar, 0, level)
            let mst = Self.set(ls, kAudioDevicePropertyMute, 0, muted ? 1 : 0)
            let map = useDB ? "linear in dB, \(Int(topDB)) to \(Int(topDB - rangeDB)) dB (\(String(format: "%.1f", rangeDB / 16)) dB per key step)\(dbDirect ? ", set in dB (no dB -> scalar on the DAC)" : "")" : "DAC scalar (no dB controls)"
            log("volume: forwarding to DAC element\(vols.count > 1 ? "s" : "") \(vols.map(String.init).joined(separator: ",")) (\(Self.db(dac, vols[0])) dB), \(map); mute \(mutes.isEmpty ? "emulated (DAC has none)" : "to element\(mutes.count > 1 ? "s" : "") \(mutes.map(String.init).joined(separator: ","))"); slider -> \(String(format: "%.4f", level)): \(st), mute -> \(muted ? 1 : 0): \(mst)")
            active = true
            activeFlag.store(1, ordering: .releasing)
        }
        for sel in [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute] {
            listen(ls, AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)) { $0.push() }
        }
        guard !vols.isEmpty else { return }
        for e in vols {
            listen(dac, AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: e)) { $0.pull() }
        }
    }

    /// The same devices again (stepping aside, the take-back): the listeners stay, so the level and an
    /// emulated mute carry over. False if there is anything to set up.
    private func carryOn(virtual ls: AudioObjectID, dac: AudioObjectID, volumeEls vols: [UInt32], muteEls mutes: [UInt32], idle: Bool) -> Bool {
        guard activeFlag.load(ordering: .acquiring) != 0 else { return false }
        return queue.sync {
            guard active, self.ls == ls, self.dac == dac, dacUID == CA.string(dac, kAudioDevicePropertyDeviceUID),
                  volumeEls == vols, muteEls == mutes else { return false }
            self.idle = idle
            if pinned { showPinned(); return true }
            // what changed on the DAC itself meanwhile
            if let e = mutes.first, let m = Self.get(dac, kAudioDevicePropertyMute, e) { _ = Self.set(ls, kAudioDevicePropertyMute, 0, m) }
            pull()
            log("volume: still forwarding to the DAC\(idle ? " while Music is idle" : "") (\(Self.db(dac, vols[0])) dB)")
            return true
        }
    }

    /// On the queue, a DAC with no volume: the slider and the gain go to the level that applies now.
    private func showPinned() {
        let soft = SoftwareVolume.shared.isOn
        let level = levels.level(software: soft, idle: idle)
        let keys = soft ? "software volume on (the keys scale the output)" : idle ? "Music is idle: the volume keys scale the other apps" : "the volume keys change nothing (audio stays at unity)"
        // the gain first: the slider's listener compares against it
        applySoftware(level: level, muted: pinnedMuted)
        log("volume: DAC has no settable output volume; \(keys); mute outputs silence; slider -> \(String(format: "%.4f", level)): \(Self.set(ls, kAudioDevicePropertyVolumeScalar, 0, level)), mute -> \(pinnedMuted ? 1 : 0): \(Self.set(ls, kAudioDevicePropertyMute, 0, pinnedMuted ? 1 : 0))")
    }

    private static var idleLevels: [String: Any] { UserDefaults.standard.dictionary(forKey: idleLevelsKey) ?? [:] }

    /// Engine thread: listeners off; a DAC muted by volume gets its level back.
    /// Uses an atomic flag + bounded wait so a stalled Core Audio volume call on `queue` cannot wedge teardown.
    func stop() {
        activeFlag.store(0, ordering: .releasing)
        for (obj, a, block) in listeners { var a = a; AudioObjectRemovePropertyListenerBlock(obj, &a, queue, block) }
        listeners = []
        let done = DispatchSemaphore(value: 0)
        queue.async { [weak self] in
            defer { done.signal() }
            guard let self, self.active else { return }
            self.active = false
            if self.emulatedMute {
                self.log("volume: unmuting the DAC as the engine lets go (\(String(format: "%.4f", self.mutedLevel))): \(self.setDACScalar(self.mutedLevel))")
                self.emulatedMute = false
                UserDefaults.standard.removeObject(forKey: Self.mutedKey)
            }
            // nothing drives it now: leave it reading unity, which is what it passes
            _ = Self.set(self.ls, kAudioDevicePropertyVolumeScalar, 0, 1); _ = Self.set(self.ls, kAudioDevicePropertyMute, 0, 0)
            RendererOutput.shared.set(softwareVolume: nil) // B's gain is left as it is: the next start() publishes the new one while B is muted
            self.pinned = false
        }
        _ = done.wait(timeout: .now() + 2)
    }

    /// Engine thread, when Settings > Exclusive Mode > Software volume changes: a DAC with no volume starts or stops scaling.
    func softwareVolumeChanged() {
        queue.async { if self.active && self.pinned { self.pushPinned(fromKey: false) } }
    }

    /// At launch after an unclean exit: a DAC left at its minimum by an emulated mute gets its level back.
    static func recover() -> String? {
        guard let saved = UserDefaults.standard.array(forKey: mutedKey), saved.count == 2,
              let uid = saved[0] as? String, let level = (saved[1] as? NSNumber)?.floatValue else { return nil }
        UserDefaults.standard.removeObject(forKey: mutedKey)
        guard let d = CA.devices().first(where: { CA.string($0, kAudioDevicePropertyDeviceUID) == uid }) else { return nil }
        let st = elements(d, kAudioDevicePropertyVolumeScalar).map { set(d, kAudioDevicePropertyVolumeScalar, $0, level) }
        return "DAC volume restored from an emulated mute to \(String(format: "%.4f", level)): \(st)"
    }

    private func listen(_ obj: AudioObjectID, _ a: AudioObjectPropertyAddress, _ body: @escaping (VolumeForwarder) -> Void) {
        var a = a
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            if let self, self.activeFlag.load(ordering: .acquiring) != 0, self.active { body(self) }
        }
        let st = AudioObjectAddPropertyListenerBlock(obj, &a, queue, block)
        if st == noErr { listeners.append((obj, a, block)) } else { log("volume: listener on \(obj) el \(a.mElement): \(st)") }
    }

    // MARK: mapping (on the queue)

    /// Slider (0...1) -> DAC scalar: linear in dB over the window; 0 is the DAC's minimum.
    private func dacScalar(forSlider v: Float32) -> Float32 {
        guard useDB else { return v }
        if v <= 0.001 { return 0 }
        let dB = topDB - (1 - v) * rangeDB
        return Self.dbToScalar(dac, volumeEls[0], dB) ?? v
    }

    /// The DAC's level in slider units (the loudest of its elements).
    private func currentSlider() -> Float32? {
        guard useDB else { return volumeEls.compactMap { Self.get(dac, kAudioDevicePropertyVolumeScalar, $0) }.max() }
        guard let dB = volumeEls.compactMap({ Self.get(dac, kAudioDevicePropertyVolumeDecibels, $0) }).max() else { return nil }
        return min(1, max(0, 1 + (dB - topDB) / rangeDB))
    }

    /// Virtual device -> DAC (a volume key, the sound menu).
    private func push() {
        if pinned { pushPinned(fromKey: true); return }
        guard let v = Self.get(ls, kAudioDevicePropertyVolumeScalar, 0) else { return }
        let m = (Self.get(ls, kAudioDevicePropertyMute, 0) ?? 0) != 0
        var did: [String] = []
        if !muteEls.isEmpty {
            for e in muteEls where (Self.get(dac, kAudioDevicePropertyMute, e) ?? 0) != (m ? 1 : 0) {
                did.append("mute el\(e) -> \(m ? 1 : 0): \(Self.set(dac, kAudioDevicePropertyMute, e, m ? 1 : 0))")
            }
        } else if m != emulatedMute {
            if m {
                mutedLevel = volumeEls.compactMap { Self.get(dac, kAudioDevicePropertyVolumeScalar, $0) }.max() ?? dacScalar(forSlider: v)
                UserDefaults.standard.set([dacUID, NSNumber(value: mutedLevel)], forKey: Self.mutedKey)
                did.append("mute (DAC to its minimum): \(setDACScalar(0))")
            } else {
                UserDefaults.standard.removeObject(forKey: Self.mutedKey)
                did.append("unmute")
            }
            emulatedMute = m
        }
        if !(muteEls.isEmpty && m), let cur = currentSlider(), abs(cur - v) > Self.tolerance || did.contains("unmute") {
            if dbDirect {
                let dB = v <= 0.001 ? (Self.dbRange(dac, volumeEls[0])?.min ?? topDB - rangeDB) : topDB - (1 - v) * rangeDB
                did.append("DAC \(volumeEls.map { Self.set(dac, kAudioDevicePropertyVolumeDecibels, $0, dB) }) -> \(Self.db(dac, volumeEls[0])) dB")
            } else {
                did.append("DAC \(setDACScalar(dacScalar(forSlider: v))) -> \(Self.db(dac, volumeEls[0])) dB")
            }
        }
        if !did.isEmpty { log("volume \(String(format: "%.4f", v))\(m ? " muted" : ""): " + did.joined(separator: ", ")) }
    }

    /// A DAC with no volume: mute is silence; the level scales B's output if Software Volume is on, and the
    /// other apps' player while Music is idle; else the slider goes back to 0 dB (and a lower or mute key
    /// press gets the notice, once per DAC).
    private func pushPinned(fromKey: Bool) {
        let v = Self.get(ls, kAudioDevicePropertyVolumeScalar, 0) ?? 1
        let m = (Self.get(ls, kAudioDevicePropertyMute, 0) ?? 0) != 0
        let soft = SoftwareVolume.shared.isOn
        let scales = soft || idle
        let before = levels
        let level = levels.moved(to: v, software: soft, idle: idle)
        if m != pinnedMuted || levels != before {
            log("volume \(String(format: "%.4f", v))\(m ? " muted" : ""): \(scales ? "\(soft ? "software" : "other apps while Music is idle"), \(Self.softwareText(level) ?? "0 dB")" : "DAC has no volume control")\(m ? ", output silent" : "")")
        }
        if levels.idle != before.idle {
            var saved = Self.idleLevels
            saved[pinnedUID] = NSNumber(value: levels.idle)
            UserDefaults.standard.set(saved, forKey: Self.idleLevelsKey)
        }
        let muteChanged = m != pinnedMuted
        pinnedMuted = m
        applySoftware(level: level, muted: m)
        if !scales {
            if v < 1 { log("volume: DAC has no volume control; virtual device back to 0 dB: \(Self.set(ls, kAudioDevicePropertyVolumeScalar, 0, 1))") }
            if fromKey && (v < 1 || muteChanged) { noticeOnce() }
        }
    }

    /// Hands B the gain for a slider position (1 at the top, so nothing is multiplied) and the Bit-perfect check its line.
    private func applySoftware(level: Float32, muted: Bool) {
        let unity = level >= 1 - Self.tolerance
        let gain: Float = unity ? 1 : level <= 0.001 ? 0 : Float(pow(10, Double(topDB - (1 - level) * rangeDB) / 20))
        SoftwareVolume.shared.set(gain: gain, muted: muted)
        RendererOutput.shared.set(softwareVolume: unity || !SoftwareVolume.shared.isOn ? nil : Self.softwareText(level)) // idle alone doesn't scale Music
    }

    private static func softwareText(_ level: Float32) -> String? {
        if level >= 1 - tolerance { return nil }
        if level <= 0.001 { return "Software volume at its minimum (silent; scales the samples)" }
        return "Software volume \(Int((topDB - (1 - level) * rangeDB).rounded())) dB (scales the samples)"
    }

    private func noticeOnce() {
        let shown = UserDefaults.standard.stringArray(forKey: Self.noticeKey) ?? []
        guard !shown.contains(dacUID), !noticePending else { return }
        noticePending = true
        let uid = dacUID
        let name = CA.string(dac, kAudioObjectPropertyName)
        let text = "\(name.isEmpty ? "This DAC" : name) has no volume control. Turn on Software volume under Settings, or use the DAC's knob or your amplifier."
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { [weak self] ok, _ in
            self?.queue.async {
                self?.noticePending = false
                guard ok else { return }
                var shown = UserDefaults.standard.stringArray(forKey: Self.noticeKey) ?? []
                guard !shown.contains(uid) else { return }
                self?.log("volume: notice: " + text)
                shown.append(uid)
                UserDefaults.standard.set(shown, forKey: Self.noticeKey)
                let c = UNMutableNotificationContent()
                c.title = "Nativerate: volume"
                c.body = text
                center.add(UNNotificationRequest(identifier: "volume-notice", content: c, trigger: nil))
            }
        }
    }

    /// DAC -> virtual device (changed on the DAC itself); not while an emulated mute holds it down.
    private func pull() {
        guard !emulatedMute, let v = Self.get(ls, kAudioDevicePropertyVolumeScalar, 0),
              let d = currentSlider(), abs(d - v) > Self.tolerance else { return }
        log("volume: DAC changed to \(Self.db(dac, volumeEls[0])) dB; slider follows to \(String(format: "%.4f", d)): \(Self.set(ls, kAudioDevicePropertyVolumeScalar, 0, d))")
    }

    private func setDACScalar(_ level: Float32) -> [OSStatus] {
        volumeEls.map { Self.set(dac, kAudioDevicePropertyVolumeScalar, $0, level) }
    }

    // MARK: Core Audio

    /// Settable output elements for `sel`: the master, else the stereo pair's channels.
    private static func elements(_ d: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [UInt32] {
        func settable(_ e: UInt32) -> Bool {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeOutput, mElement: e)
            var s: DarwinBoolean = false
            return AudioObjectHasProperty(d, &a) && AudioObjectIsPropertySettable(d, &a, &s) == noErr && s.boolValue
        }
        if settable(0) { return [0] }
        var ch = [UInt32](repeating: 0, count: 2)
        var a = CA.addr(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput)
        var z = UInt32(8)
        let pair: [UInt32] = AudioObjectGetPropertyData(d, &a, 0, nil, &z, &ch) == noErr && ch[0] >= 1 && ch[1] >= 1 ? ch : [1, 2]
        return Array(Set(pair)).sorted().filter(settable)
    }

    private static func dbRange(_ d: AudioObjectID, _ e: UInt32) -> (min: Float32, max: Float32)? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeRangeDecibels, mScope: kAudioObjectPropertyScopeOutput, mElement: e)
        var r = AudioValueRange(); var z = UInt32(MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &z, &r) == noErr, r.mMaximum > r.mMinimum else { return nil }
        return (Float32(r.mMinimum), Float32(r.mMaximum))
    }

    /// The DAC's own dB -> scalar translation (its taper), clamped to its range.
    private static func dbToScalar(_ d: AudioObjectID, _ e: UInt32, _ dB: Float32) -> Float32? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeDecibelsToScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: e)
        var v = dB; if let r = dbRange(d, e) { v = min(r.max, max(r.min, v)) }
        var z = UInt32(4)
        return AudioObjectGetPropertyData(d, &a, 0, nil, &z, &v) == noErr ? v : nil
    }

    private static func get(_ d: AudioObjectID, _ sel: AudioObjectPropertySelector, _ e: UInt32) -> Float32? {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeOutput, mElement: e)
        if sel == kAudioDevicePropertyMute {
            var u = UInt32(0); var z = UInt32(4)
            return AudioObjectGetPropertyData(d, &a, 0, nil, &z, &u) == noErr ? Float32(u) : nil
        }
        var f = Float32(0); var z = UInt32(4)
        return AudioObjectGetPropertyData(d, &a, 0, nil, &z, &f) == noErr ? f : nil
    }

    private static func set(_ d: AudioObjectID, _ sel: AudioObjectPropertySelector, _ e: UInt32, _ v: Float32) -> OSStatus {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeOutput, mElement: e)
        if sel == kAudioDevicePropertyMute { var u = UInt32(v != 0 ? 1 : 0); return AudioObjectSetPropertyData(d, &a, 0, nil, 4, &u) }
        var f = v; return AudioObjectSetPropertyData(d, &a, 0, nil, 4, &f)
    }

    private static func settable(_ d: AudioObjectID, _ sel: AudioObjectPropertySelector, _ e: UInt32) -> Bool {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeOutput, mElement: e)
        var b: DarwinBoolean = false
        return AudioObjectHasProperty(d, &a) && AudioObjectIsPropertySettable(d, &a, &b) == noErr && b.boolValue
    }

    private static func db(_ d: AudioObjectID, _ e: UInt32) -> String {
        get(d, kAudioDevicePropertyVolumeDecibels, e).map { String(format: "%.1f", $0) } ?? "?"
    }
}

// MARK: - Music settings check

/// Music settings that defeat the engine: AutoMix or crossfade (tracks blend, so a switch can't be
/// clean), Sound Check, EQ and a Music volume below 100 (not bit-perfect), Lossless off. Read at
/// engine start, at each new track and on "Check Again" only (no timer: minimal CPU; a change
/// mid-track shows at the next track). Music's preferences (keys confirmed on the Babyface bench by
/// toggling: TransitionsEnabled 0/1; optimizeSongVolume 1, absent when off) and, for EQ and volume,
/// AppleScript (the "eqEnabled" preference disagreed with Music's own "EQ enabled"). A change in the
/// set of problems is logged, shown at the top of the menu, posted as one notification, and opens a
/// window with the fixes that stays until they're done (it closes itself when a check comes back clean).
/// Only what the user can fix in Music counts: a gain Music applies with Sound Check off shows in the Bit-perfect check.
final class MusicSettingsCheck: ObservableObject {
    struct Problem: Equatable, Identifiable {
        let id: String, what: String, fix: String
    }

    static let shared = MusicSettingsCheck()
    @Published private(set) var problems: [Problem] = []
    @Published private(set) var checkedAt: Date?
    /// Main thread -> engine thread: "Check Again".
    let recheck = Atomic<Int>(0)
    private var last: [Problem] = []
    private var askedForNotifications = false
    private var window: NSWindow?

    /// Engine thread.
    func check(_ scripts: RendererScripts, musicRunning: Bool, log: (String) -> Void) {
        guard musicRunning else { return }
        let app = "com.apple.Music" as CFString
        CFPreferencesAppSynchronize(app)
        func pref(_ k: String) -> Int? { (CFPreferencesCopyAppValue(k as CFString, app) as? NSNumber)?.intValue }
        var found: [Problem] = []
        if let t = pref("TransitionsEnabled"), t != 0 {
            found.append(.init(id: "transitions", what: "AutoMix or Crossfade is on",
                               fix: "Music > Settings > Playback: turn off AutoMix and Crossfade. They blend one track into the next, so a sample-rate switch can't happen cleanly."))
        }
        let scPref = MusicSoundCheckPref.parse(CFPreferencesCopyAppValue("optimizeSongVolume" as CFString, app))
        if scPref.isEnabled {
            found.append(.init(id: "soundcheck", what: scPref == .on ? "Sound Check is on" : "Sound Check may be on",
                               fix: "Music > Settings > Playback: turn off Sound Check. It changes each track's level, so the output isn't bit-perfect."))
        }
        if let l = pref("losslessEnabled"), l == 0 {
            found.append(.init(id: "lossless", what: "Lossless Audio is off",
                               fix: "Music > Settings > Playback: turn on Lossless Audio and choose Hi-Res Lossless for streaming. Otherwise Apple Music plays lossy AAC."))
        }
        if scripts.eqEnabled() == true {
            found.append(.init(id: "eq", what: "The Equalizer is on",
                               fix: "Music > Window > Equalizer: uncheck On. EQ changes the samples, so the output isn't bit-perfect."))
        }
        if let v = scripts.volume(), v < 100 {
            found.append(.init(id: "volume", what: "Music's volume is \(v), not 100",
                               fix: "Drag Music's volume slider all the way up, or click Set to 100 below. Use the keyboard's volume keys instead: they now change the DAC's own volume."))
        }
        let changed = found != last
        last = found
        DispatchQueue.main.async {
            self.checkedAt = Date()
            self.problems = found
            if found.isEmpty { self.window?.close() } else if changed { self.showWindow() }
        }
        guard changed else { return }
        log(found.isEmpty ? "Music settings: OK" : "Music settings: " + found.map(\.what).joined(separator: "; "))
        guard !found.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let post = {
            let c = UNMutableNotificationContent()
            c.title = "Nativerate: Music settings"
            c.body = found.map(\.what).joined(separator: "\n") + "\nPlayback isn't bit-perfect until this is fixed."
            center.add(UNNotificationRequest(identifier: "music-settings", content: c, trigger: nil))
        }
        if askedForNotifications { post(); return }
        askedForNotifications = true
        center.requestAuthorization(options: [.alert]) { ok, _ in if ok { post() } }
    }

    func clear() {
        last = []
        DispatchQueue.main.async { self.problems = []; self.window?.close() }
    }

    /// Main thread.
    func checkAgain() { recheck.store(1, ordering: .releasing) }

    /// Main thread; the AppleEvent runs off it.
    func setMusicVolumeTo100() {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = MusicAppleEvents.setSoundVolume(100, timeout: 5)
            self.recheck.store(1, ordering: .releasing)
        }
    }

    /// Main thread.
    private func showWindow() {
        if window == nil {
            // sized by the view, and resized as problems come and go (a fixed 460 x 300 would clip
            // four or five of them, as the driver update window's 260 did on Executor)
            let host = NSHostingController(rootView: MusicSettingsView(check: self))
            host.sizingOptions = [.preferredContentSize]
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable]
            w.title = "Music settings for bit-perfect playback"
            w.isReleasedWhenClosed = false
            w.setContentSize(host.view.fittingSize) // before center(): unshown, the window is 1 x 32
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct MusicSettingsView: View {
    @ObservedObject var check: MusicSettingsCheck

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Exclusive Mode plays Music's output bit-perfect only when Music doesn't change it. Fix these in Music:")
                .fixedSize(horizontal: false, vertical: true)
            ForEach(check.problems) { p in
                VStack(alignment: .leading, spacing: 4) {
                    Text(p.what).bold()
                    Text(p.fix).fixedSize(horizontal: false, vertical: true)
                    if p.id == "volume" {
                        Button("Set to 100") { check.setMusicVolumeTo100() }
                    }
                }
            }
            if check.problems.isEmpty { Text("All set.") }
            HStack {
                Button("Check Again") { check.checkAgain() }
                if let t = check.checkedAt {
                    Text("Checked \(t.formatted(date: .omitted, time: .standard))").foregroundStyle(.secondary)
                }
                Spacer()
                Text("Also checked at each new track.").foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true) // height = the problems listed + the buttons
    }
}

// MARK: - The DAC, for the menu

/// While the engine plays to a DAC the default output is its virtual device, so the menu would name
/// "Nativerate". The engine publishes the DAC it holds; the menu shows that, and goes back to
/// the default output's name when the engine lets the DAC go.
final class RendererOutput: ObservableObject {
    static let shared = RendererOutput()
    @Published private(set) var dacName: String?
    /// The held DAC has no settable volume (fixed output): the only case Settings > Software volume applies to.
    /// Kept after the DAC is released, until the next DAC is held; nil before any.
    @Published private(set) var dacFixedOutput: Bool?
    /// The held DAC's device ID, for Settings > Advanced > DAC info (the default output is then the virtual device).
    @Published private(set) var dacID: AudioObjectID?
    /// The playing track's source, as the engine decided it: its bit depth (nil: not known) and
    /// whether it's lossy (AAC has no bit depth). The menu shows it while the engine holds a DAC.
    @Published private(set) var sourceBits: Int?
    @Published private(set) var sourceLossy = false
    @Published private(set) var resampledFromRate: Float64?
    /// Music's samples fit neither the 16- nor the 24-bit grid on a lossless track: Music changes them.
    @Published private(set) var offGrid = false
    /// Music's newest Sound Check line (its scalar scales the samples); nil until one is seen. The preference
    /// can read off while Music still scales, until Music restarts.
    @Published private(set) var soundCheck: SoundCheckLine?

    /// Any thread.
    /// The depth (16 or 24) the track measured near rather than on its grid: rounded in the playback
    /// path (macOS 26), not bit-exact, not a level change. 0 otherwise.
    @Published private(set) var nearGrid = 0

    /// Any thread.
    func set(nearGrid v: Int) {
        DispatchQueue.main.async { if self.nearGrid != v { self.nearGrid = v } }
    }

    func set(soundCheck v: SoundCheckLine?) {
        DispatchQueue.main.async { if self.soundCheck != v { self.soundCheck = v } }
    }

    func set(offGrid v: Bool) {
        DispatchQueue.main.async { if self.offGrid != v { self.offGrid = v } }
    }

    /// Where other apps' audio goes while the engine holds the DAC (Bit-perfect check); nil otherwise.
    @Published private(set) var othersRoute: (text: String, ok: Bool)?

    /// Any thread.
    func set(othersRoute text: String?, ok: Bool) {
        DispatchQueue.main.async { if self.othersRoute?.text != text { self.othersRoute = text.map { ($0, ok) } } }
    }

    /// Exclusive Mode's software volume while it scales the output (Bit-perfect check); nil at 0 dB.
    @Published private(set) var softwareVolume: String?
    /// The rate the engine decided for the playing track (nil between tracks); for the menu's signal-path line.
    @Published private(set) var trackRate: Double?
    /// The held DAC's rate and physical format as the engine last set or read it; nil while no DAC is held.
    @Published private(set) var dacFormat: (rate: Double, bits: Int, isFloat: Bool, nonMixable: Bool)?

    /// Any thread.
    func set(trackRate v: Double?) {
        DispatchQueue.main.async { if self.trackRate != v { self.trackRate = v } }
    }

    /// Any thread. A nil rate clears it.
    func set(dacFormat rate: Double?, bits: Int?, isFloat: Bool, nonMixable: Bool = false) {
        DispatchQueue.main.async {
            let v = rate.map { (rate: $0, bits: bits ?? 0, isFloat: isFloat, nonMixable: nonMixable) }
            if self.dacFormat?.rate != v?.rate || self.dacFormat?.bits != v?.bits || self.dacFormat?.isFloat != v?.isFloat
                || self.dacFormat?.nonMixable != v?.nonMixable { self.dacFormat = v }
        }
    }

    /// What the menu bar says about the path. `overshoot`: Defaults' overshoot protection (observed by the caller).
    func signalPath(overshoot: Bool) -> SignalPath {
        SignalPath(.init(dacHeld: dacID != nil, trackRate: trackRate, trackBits: sourceBits, lossy: sourceLossy,
                         dacRate: dacFormat?.rate, dacBits: dacFormat.flatMap { $0.bits > 0 ? $0.bits : nil },
                         dacFloat: dacFormat?.isFloat ?? false, hogged: exclusiveStatus?.hogged ?? false,
                         nonMixable: dacFormat?.nonMixable ?? false,
                         samplesChanged: offGrid || nearGrid != 0 || soundCheck?.changesSamples == true || softwareVolume != nil || overshoot))
    }

    /// Exclusive Mode's DAC lock state (hogged + nonMixable); nil while no DAC is held.
    @Published private(set) var exclusiveStatus: (hogged: Bool, nonMixable: Bool)?

    /// Any thread.
    func set(exclusive hogged: Bool?, nonMixable: Bool?) {
        DispatchQueue.main.async {
            if let hogged, let nonMixable {
                if self.exclusiveStatus?.hogged != hogged || self.exclusiveStatus?.nonMixable != nonMixable {
                    self.exclusiveStatus = (hogged, nonMixable)
                }
            } else if self.exclusiveStatus != nil {
                self.exclusiveStatus = nil
            }
        }
    }

    /// Why the engine writes silence to the held DAC (Bit-perfect check); nil while its format is confirmed.
    @Published private(set) var outputMutedReason: String?

    /// Any thread.
    func set(outputMutedReason reason: String?) {
        DispatchQueue.main.async { if self.outputMutedReason != reason { self.outputMutedReason = reason } }
    }

    /// Any thread.
    func set(fixedOutput value: Bool) {
        DispatchQueue.main.async { if self.dacFixedOutput != value { self.dacFixedOutput = value } }
    }

    /// Any thread.
    func set(softwareVolume text: String?) {
        DispatchQueue.main.async { if self.softwareVolume != text { self.softwareVolume = text } }
    }

    /// Any thread.
    func set(dacName name: String?, id: AudioObjectID?) {
        DispatchQueue.main.async {
            if self.dacName != name { self.dacName = name }
            if self.dacID != id { self.dacID = id }
        }
    }

    /// Any thread. The track rate the cap lowered, once the DAC runs at the lower rate; nil otherwise.
    func set(resampledFrom rate: Float64?) {
        DispatchQueue.main.async { if self.resampledFromRate != rate { self.resampledFromRate = rate } }
    }

    /// Any thread.
    func set(sourceBits bits: Int?, lossy: Bool) {
        DispatchQueue.main.async {
            if self.sourceBits != bits { self.sourceBits = bits }
            if self.sourceLossy != lossy { self.sourceLossy = lossy }
        }
    }

    /// "24 bit", "lossy" or "? bit".
    var sourceText: String { sourceLossy ? "lossy" : sourceBits.map { "\($0) bit" } ?? "? bit" }
}
