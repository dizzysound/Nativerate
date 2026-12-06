//
//  RendererEngine.swift
//  Nativerate
//
//  The "Renderer" output engine. Music keeps decoding; a Core Audio process tap takes its
//  audio off the output device (muting Music's own output) and plays it back to the same device
//  inside a private aggregate on the device's clock, bit-exact, through a 200 ms delay line. Owning
//  the output lets a rate switch happen without wrong-rate audio reaching the DAC and without
//  cutting the end of the old track:
//  - Music sets up a local next track's decoder 8-12 s early and logs its rate. Near the boundary
//    the input to the delay line is cut at the zeros Music leaves between tracks at a rate change
//    (the "boundary latch"); the old track's tail still plays out of the delay line.
//  - On the new track: pause Music, switch the device (SilentOutput + waitUntilReady, as Pause While
//    Switching does), play Music silently (volume 0) until its output is steady, build the tap, then
//    rewind to where the track started and unmute. The delay line's 200 ms falls inside the pause.
//  Same-rate track changes, gapless albums and pause/resume pass through untouched.
//  Research and measurements: github.com/dizzysound/music-tap-spike (branch renderer), log.md.
//
//  Threads: the engine runs on its own thread (a switch blocks for seconds); playerInfo
//  notifications (main thread) and decoder log lines (`log stream` reader) reach it through a locked
//  inbox. The IO thread shares a few plain flags with the engine thread, as in the prototype.
//  Needs the System Audio Recording permission (NSAudioCaptureUsageDescription) and Automation
//  permission for Music.
//

import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import SimplyCoreAudio
import Synchronization

final class RendererEngine {

    static let delay: TimeInterval = 0.2 // output delay line
    static let settle: TimeInterval = 0.12 // Music's output steady this long before the tap is built
    static let quiet: TimeInterval = 0.04 // tap silent this long after the rewind's pause before unmuting
    static let tapSilentLimit: TimeInterval = 8 // tap all zeros this long while Music plays: rebuild (watchdog)
    private static let savedVolumeKey = "RendererSavedMusicVolume"

    private unowned let outputDevices: OutputDevices

    // main thread
    private var observer: NSObjectProtocol?
    private var slot = EngineSlot()
    private var finished: DispatchGroup?
    private var runGeneration = 0

    // inbox, under inboxLock: main thread / log reader -> engine thread
    private let inboxLock = NSLock()
    private var infoInbox: [(Date, [AnyHashable: Any])] = []
    private var lineInbox: [(Date, String)] = []
    private var stopRequested = false
    private var logProcess: Process?
    private var logPipe: Pipe?
    private var logProcessStart = Date()
    private var feedQuickDeaths = 0

    // engine thread
    private var dev = AudioObjectID(0)
    private var devUID = ""
    private var pipe: Pipeline?
    private var pipeBuiltPlaying = false
    private var pipeBuiltAt = Date.distantPast
    private var watchdogNZ: Int? // lastTapNZ when the watchdog last rebuilt: once per silent stretch
    private var pipeRate: Float64 = 0
    private var generation = 0
    private var playing = false
    private var lastInfo = Date.distantPast
    private var lastTrackID: Int64?
    private var lastNewTrackAt: Date?
    private var ownLinesUntil: Date?
    private var decoderRates: [(date: Date, rate: Float64, bits: Int?, lossless: Bool)] = []
    private var lossyTrackAt: Date?
    private var pendingUpgrade: (rate: Float64, bits: Int?)?
    private var armAt: Date?
    private var armedAt = Date.distantPast
    private var request: SwitchRequest?
    private var inRoutine = false
    private var switches = 0
    private var savedVolume = 100
    private var volumeHeld = false
    private var scripts: RendererScripts!
    private let log = RendererLog()

    // shared with the IO thread (Synchronization.Atomic; zero unsynchronized plain-var sharing)
    private let framesA = Atomic<Int>(0)
    private let cyclesA = Atomic<Int>(0)
    private let lastTapNZA = Atomic<Int>(0)
    private let muteOutA = Atomic<Int>(0)        // 0/1
    private let clearDelayGen = Atomic<Int>(1)   // incremented by engine thread; O(1) logical reset in IOProc
    private let armedA = Atomic<Int>(0)          // 0/1
    private let muteInA = Atomic<Int>(0)         // 0/1
    private let armZeroA = Atomic<Int>(441)
    private let latchFrameA = Atomic<Int>(0)
    private let delayFramesA = Atomic<Int>(0)
    private let stereoPacked = Atomic<Int>(1)    // (left << 16) | (right & 0xFFFF)
    // IO-thread-only state
    private var zeroRun = 0
    private var ringW = 0
    private var seenClearGen = 0
    private var validFrames = 0
    private static let ringSize = 1 << 19 // frames; > 1 s at 384 kHz
    private let ring: UnsafeMutablePointer<Float>
    private let recorder: RendererRecorder?
    private let recorderPtr: UnsafeRawPointer?

    private var frames: Int { framesA.load(ordering: .acquiring) }
    private var cycles: Int { cyclesA.load(ordering: .acquiring) }
    private var lastTapNZ: Int { lastTapNZA.load(ordering: .acquiring) }
    private var muteOut: Bool {
        get { muteOutA.load(ordering: .acquiring) != 0 }
        set { muteOutA.store(newValue ? 1 : 0, ordering: .releasing) }
    }
    private var armed: Bool {
        get { armedA.load(ordering: .acquiring) != 0 }
        set { armedA.store(newValue ? 1 : 0, ordering: .releasing) }
    }
    private var muteIn: Bool {
        get { muteInA.load(ordering: .acquiring) != 0 }
        set { muteInA.store(newValue ? 1 : 0, ordering: .releasing) }
    }
    private var armZero: Int {
        get { armZeroA.load(ordering: .acquiring) }
        set { armZeroA.store(newValue, ordering: .releasing) }
    }
    private var latchFrame: Int {
        get { latchFrameA.load(ordering: .acquiring) }
        set { latchFrameA.store(newValue, ordering: .releasing) }
    }
    private var delayFrames: Int {
        get { delayFramesA.load(ordering: .acquiring) }
        set { delayFramesA.store(newValue, ordering: .releasing) }
    }
    private var stereo: (Int, Int) {
        get {
            let p = stereoPacked.load(ordering: .acquiring)
            return ((p >> 16) & 0xFFFF, p & 0xFFFF)
        }
        set {
            let l = max(0, min(newValue.0, 0xFFFF))
            let r = max(0, min(newValue.1, 0xFFFF))
            stereoPacked.store((l << 16) | r, ordering: .releasing)
        }
    }
    private func requestClearDelay() {
        clearDelayGen.wrappingAdd(1, ordering: .releasing)
    }

    private struct Pipeline {
        var tap: AudioObjectID
        var agg: AudioObjectID
        var proc: AudioDeviceIOProcID
    }

    private struct SwitchRequest {
        var format: AudioStreamBasicDescription? // nil: rebuild only, no rate change
        var name: String
        var reason: String
        var tPlay: Date
    }

    init(outputDevices: OutputDevices) {
        self.outputDevices = outputDevices
        ring = .allocate(capacity: Self.ringSize * 2)
        ring.initialize(repeating: 0, count: Self.ringSize * 2)
        let rec = RendererRecorder.fromDefaults()
        recorder = rec
        recorderPtr = rec.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
    }

    deinit {
        ring.deallocate()
    }

    // MARK: - Lifecycle (main thread)

    var isRunning: Bool { slot.occupied }

    /// Logged when the engine starts (why the tap engine is used instead of the virtual device).
    var startupNote: String?

    func start() {
        if slot.occupied, finished?.wait(timeout: .now()) == .success { _ = slot.ended(); finished = nil }
        switch slot.requestStart() {
        case .running: return
        case .deferred:
            print("[Exclusive Mode] process-tap engine: the previous engine thread is still ending; start deferred")
            return
        case .begin: break
        }
        print("[Exclusive Mode] start requested")
        inboxLock.lock(); stopRequested = false; infoInbox = []; lineInbox = []; feedQuickDeaths = 0; inboxLock.unlock()
        observer = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            self.inboxLock.lock(); self.infoInbox.append((Date(), note.userInfo ?? [:])); self.inboxLock.unlock()
        }
        startDecoderLog()
        let done = DispatchGroup()
        done.enter()
        finished = done
        runGeneration += 1
        let gen = runGeneration
        let t = Thread { [weak self] in
            self?.run()
            done.leave()
            DispatchQueue.main.async { self?.threadEnded(gen) }
        }
        t.name = "RendererEngine"
        t.qualityOfService = .userInitiated
        t.start()
    }

    private func threadEnded(_ gen: Int) {
        guard gen == runGeneration, slot.occupied else { return }
        finished = nil
        if slot.ended() { start() }
    }

    private func stopDecoderLogProcess() {
        inboxLock.lock()
        let oldProc = logProcess
        let oldPipe = logPipe
        logProcess = nil
        logPipe = nil
        inboxLock.unlock()
        oldPipe?.fileHandleForReading.readabilityHandler = nil
        try? oldPipe?.fileHandleForReading.close()
        oldProc?.terminationHandler = nil
        if let oldProc, oldProc.isRunning {
            oldProc.terminate()
            DispatchQueue.global(qos: .utility).async {
                let end = Date().addingTimeInterval(1)
                while oldProc.isRunning && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
                let pid = oldProc.processIdentifier
                if oldProc.isRunning && pid > 0 { kill(pid, SIGKILL) }
                if !oldProc.isRunning { oldProc.waitUntilExit() }
            }
        }
    }

    private static func recoverHeldVolumeIfNeeded() {
        if let v = UserDefaults.standard.object(forKey: savedVolumeKey) as? Int {
            if LocalTrack.isMusicRunning {
                let clamped = max(0, min(100, v))
                _ = OsascriptRunner.run("tell application \"Music\" to set sound volume to \(clamped)", timeout: 5)
            }
            UserDefaults.standard.removeObject(forKey: savedVolumeKey)
        }
    }

    /// Main thread: asynchronous stop so UI toggles don't block the main thread.
    func stopAsync(completion: (() -> Void)? = nil) {
        guard slot.occupied else { completion?(); return }
        let wait = slot.requestStop()
        let gen = runGeneration
        let doneGroup = finished
        inboxLock.lock(); stopRequested = true; inboxLock.unlock()
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        observer = nil
        stopDecoderLogProcess()
        guard wait, let doneGroup else {
            if doneGroup?.wait(timeout: .now()) == .success { _ = slot.ended(); finished = nil }
            completion?()
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = doneGroup.wait(timeout: .now() + 15)
            if res == .timedOut {
                Self.recoverHeldVolumeIfNeeded()
                print("[Exclusive Mode] engine thread did not stop within 15 s; slot stays held until it exits")
            }
            DispatchQueue.main.async {
                guard let self else { completion?(); return }
                if self.runGeneration == gen, self.slot.occupied {
                    if res == .success {
                        self.finished = nil
                        let restart = self.slot.ended()
                        completion?()
                        if restart { self.start() }
                        return
                    } else {
                        self.slot.stopTimedOut()
                    }
                }
                completion?()
            }
        }
    }

    /// Synchronous stop (bounded for app termination; keeps `slot` held on timeout to prevent UAF/double-start).
    func stop(forTermination: Bool = false) {
        guard slot.occupied else { return }
        let wait = slot.requestStop()
        inboxLock.lock(); stopRequested = true; inboxLock.unlock()
        let timeout: DispatchTime = wait ? .now() + (forTermination ? 3 : 15) : .now()
        if finished?.wait(timeout: timeout) == .success {
            _ = slot.ended()
            finished = nil
        } else if wait {
            Self.recoverHeldVolumeIfNeeded()
            print("[Exclusive Mode] engine thread did not stop within \(forTermination ? 3 : 15) s; slot stays held")
            slot.stopTimedOut()
        }
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        observer = nil
        stopDecoderLogProcess()
    }

    /// Music logs "Input format: 2 ch, <rate> Hz, ..." (com.apple.coreaudio) each time it sets up a
    /// decoder, including the real rate of Apple Music streams, and ~8-12 s ahead for a local next track.
    private func startDecoderLog() {
        inboxLock.lock(); let stopped = stopRequested; inboxLock.unlock()
        if stopped { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--style", "compact", "--predicate", "process == \"Music\" AND eventMessage CONTAINS \"Input format:\""]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        var partial = Data() // only touched by the serial readability handler; raw bytes preserve split UTF-8
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil // EOF: clear handler to prevent 100% CPU spin
                return
            }
            guard let self else { return }
            partial.append(chunk)
            if partial.count > 65_536 {
                partial.removeAll(keepingCapacity: false)
                return
            }
            var lines: [String] = []
            while let nl = partial.firstIndex(of: 0x0A) {
                lines.append(String(decoding: partial[partial.startIndex..<nl], as: UTF8.self))
                partial.removeSubrange(partial.startIndex...nl)
            }
            guard !lines.isEmpty else { return }
            let now = Date()
            self.inboxLock.lock()
            self.lineInbox += lines.map { (now, $0) }
            if self.lineInbox.count > 1000 { self.lineInbox.removeFirst(self.lineInbox.count - 1000) }
            self.inboxLock.unlock()
        }
        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            try? out.fileHandleForReading.close()
            guard let self else { return }
            self.inboxLock.lock()
            let current = self.logProcess === proc && !self.stopRequested
            let lived = Date().timeIntervalSince(self.logProcessStart)
            if current { self.feedQuickDeaths = lived < 30 ? self.feedQuickDeaths + 1 : 0 }
            let giveUp = self.feedQuickDeaths > 5
            self.inboxLock.unlock()
            guard current, !giveUp else { return }
            let delay: TimeInterval = lived < 30 ? 30 : 1
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.inboxLock.lock(); let still = self.logProcess === proc && !self.stopRequested; self.inboxLock.unlock()
                if still { self.startDecoderLog() }
            }
        }
        do {
            try p.run()
        } catch {
            out.fileHandleForReading.readabilityHandler = nil
            try? out.fileHandleForReading.close()
            try? out.fileHandleForWriting.close()
            print("[Exclusive Mode] could not start log stream: \(error)")
            return
        }
        try? out.fileHandleForWriting.close()
        inboxLock.lock()
        if stopRequested {
            inboxLock.unlock()
            out.fileHandleForReading.readabilityHandler = nil
            try? out.fileHandleForReading.close()
            p.terminationHandler = nil
            if p.isRunning { p.terminate() }
            return
        }
        let oldProc = logProcess
        let oldPipe = logPipe
        logProcess = p
        logPipe = out
        logProcessStart = Date()
        inboxLock.unlock()
        oldPipe?.fileHandleForReading.readabilityHandler = nil
        try? oldPipe?.fileHandleForReading.close()
        oldProc?.terminationHandler = nil
        if let oldProc, oldProc.isRunning { oldProc.terminate() }
    }

    // MARK: - Engine thread

    private var shouldStop: Bool { inboxLock.lock(); defer { inboxLock.unlock() }; return stopRequested }

    private func run() {
        log.start()
        log("engine started (process tap)")
        if let n = startupNote { log(n) }
        scripts = RendererScripts()
        log("scripts compiled")
        resolveDevice()
        recoverVolume()
        if scripts.playerState() == "playing" {
            muteOut = true
            request = SwitchRequest(format: nil, name: "(current track)", reason: "engine started while Music plays", tPlay: Date())
        } else {
            holdVolume() // the first play is silent until the routine has a pipeline
        }
        var lastCheck = Date()
        while !shouldStop {
            pump()
            if Date().timeIntervalSince(lastCheck) >= 1 { lastCheck = Date(); checkDeviceAndMusic(); checkTapSilence() }
            if let a = armAt, Date() >= a, !armed, !muteIn, pipe != nil {
                let r = nominal(dev)
                if r > 0 {
                    armAt = nil; armZero = max(Int(0.01 * r), 1); armedAt = Date(); armed = true
                    log("boundary latch armed at frame \(frames)")
                }
            }
            if armed && Date().timeIntervalSince(armedAt) > 5 { armed = false; log("no boundary within 5 s; disarmed") }
            let curNominal = nominal(dev)
            if muteIn && !inRoutine && request == nil && curNominal > 0 && Double(frames - latchFrame) > 4 * curNominal {
                muteIn = false; log("latched 4 s without a track change; released")
            }
            if let rq = request { request = nil; runSwitch(rq) }
            if let up = pendingUpgrade, playing, request == nil {
                pendingUpgrade = nil
                if let fmt = neededFormat(rate: up.rate, bits: up.bits) {
                    log("lossless decoder at \(up.rate) Hz after a lossy start; switching again")
                    muteOut = true; requestClearDelay()
                    runSwitch(SwitchRequest(format: fmt, name: "(lossless upgrade)", reason: "rate \(fmt.mSampleRate)", tPlay: Date()))
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        if let p = pipe { teardown(p); pipe = nil }
        releaseVolume()
        recorder?.write(frames: frames)
        log("engine stopped")
        log.close()
    }

    /// Drains the inbox; call instead of sleeping while waiting for Music's notifications.
    private func pump() {
        inboxLock.lock()
        let infos = infoInbox, lines = lineInbox
        infoInbox = []; lineInbox = []
        inboxLock.unlock()
        for (at, info) in infos { handleInfo(info, at: at) }
        for (at, line) in lines { handleLine(line, at: at) }
    }

    private func wait(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() {
            pump()
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    private func handleInfo(_ info: [AnyHashable: Any], at: Date) {
        let state = info["Player State"] as? String ?? "?"
        let name = info["Name"] as? String ?? ""
        // stations and Browse streams have no PersistentID: tell tracks apart by name
        let pid = (info["PersistentID"] as? NSNumber)?.int64Value ?? (name.isEmpty ? nil : Int64(truncatingIfNeeded: name.hashValue))
        log("playerInfo: \(state) \(name)")
        playing = state == "Playing"
        lastInfo = at
        // a notification for the same track (pause, seek) while armed/latched: the boundary moved
        if !inRoutine, pid == lastTrackID, armed || muteIn || armAt != nil {
            armed = false; armAt = nil
            if muteIn { muteIn = false; log("\(state) on the same track; latch released") } else { log("\(state) on the same track; disarmed") }
        }
        guard playing, !inRoutine, request == nil else { return }
        var fmt: AudioStreamBasicDescription?
        if let id = pid, id != lastTrackID {
            let prevTrackAt = lastNewTrackAt
            lastTrackID = id
            lastNewTrackAt = at
            ownLinesUntil = at.addingTimeInterval(2.5)
            lossyTrackAt = nil
            if let last = decoderRates.last(where: { prevTrackAt == nil || $0.date > prevTrackAt! }) {
                if !last.lossless { lossyTrackAt = Date() }
                fmt = neededFormat(rate: last.rate, bits: last.bits)
                log("new track \(name): decoder \(last.rate) Hz (seen \(String(format: "%.3f", at.timeIntervalSince(last.date))) s before), device \(nominal(dev)) Hz\(fmt.map { " -> switch to \($0.mSampleRate)" } ?? "")")
            } else {
                log("new track \(name): no decoder rate seen yet (waiting for track's own decoder line)")
            }
        }
        if fmt != nil || needsRebuild() {
            let r = nominal(dev)
            if muteIn && fmt != nil && r > 0 {
                log("boundary latched \(String(format: "%.0f", Double(frames - latchFrame) / r * 1000)) ms before Playing; keeping the old track's tail")
            } else {
                muteOut = true; requestClearDelay() // a wrong-rate start may be in the delay line: drop it
            }
            request = SwitchRequest(format: fmt, name: name, reason: fmt.map { "rate \($0.mSampleRate)" } ?? "no pipeline built while playing", tPlay: at)
        }
    }

    private func handleLine(_ line: String, at: Date) {
        guard let parsed = DecoderInputFormat.parse(line) else { return }
        let rate = parsed.rate
        let lossless = parsed.lossless
        let bits = parsed.bits
        if decoderRates.last?.rate != rate || at.timeIntervalSince(decoderRates.last!.date) > 0.5 {
            log("decoder: \(rate) Hz \(bits.map { "\($0)-bit " } ?? "")(\(lossless ? "lossless" : "lossy"))")
        }
        // Apple Music streams can start on a lossy 48k decoder and set up the lossless one seconds later.
        if lossless, let t = lossyTrackAt, at.timeIntervalSince(t) < 10 { pendingUpgrade = (rate, bits); lossyTrackAt = nil }
        decoderRates.append((at, rate, bits, lossless))
        if decoderRates.count > 200 { decoderRates.removeFirst(100) }
        guard !inRoutine, playing, let fmt = neededFormat(rate: rate, bits: bits) else { return }
        // Distinguish a fresh start-of-track decoder line (arriving right after Playing on a skip or stream)
        // from a pre-rolled next-track line: switch immediately instead of playing the whole track resampled.
        if let own = ownLinesUntil, at <= own, request == nil {
            if !lossless { lossyTrackAt = at }
            log("late start-of-track decoder at \(rate) Hz; switching immediately")
            muteOut = true; requestClearDelay()
            request = SwitchRequest(format: fmt, name: "(current track)", reason: "rate \(fmt.mSampleRate)", tPlay: lastNewTrackAt ?? at)
            return
        }
        // A decoder for another rate well after track start is the next track's pre-roll: arm near the end.
        if pipe != nil, !armed, !muteIn, armAt == nil, at.timeIntervalSince(lastNewTrackAt ?? .distantPast) > 2.5 {
            let left = scripts.remaining() ?? 0
            armAt = Date().addingTimeInterval(max(0, left - 1.5))
            log("next track needs \(rate) Hz; \(String(format: "%.2f", left)) s left, arming the boundary latch in \(String(format: "%.2f", max(0, left - 1.5))) s")
        }
    }

    // MARK: - The switch routine

    private func runSwitch(_ rq: SwitchRequest) {
        inRoutine = true
        defer { inRoutine = false }
        armed = false; armAt = nil
        switches += 1
        let t = Date()
        log("switch \(switches): \(rq.name): \(rq.reason); \(muteIn ? "latched" : "output muted") at frame \(frames); pausing Music")
        _ = scripts.pause()
        wait(1) { !playing }
        if muteIn { // let the old track's tail play out of the delay line before tearing down
            let r0 = nominal(dev)
            if r0 > 0 {
                wait(0.5) { Double(self.frames - self.latchFrame) >= Double(self.delayFrames) + 0.02 * r0 || self.shouldStop }
            }
        }
        muteOut = true; muteIn = false
        let rawPos = scripts.position()
        let startPos: Double? = rawPos.map { pos in
            // where this play started: position now minus what played since Playing (+ ~50 ms before it)
            let played = Date().timeIntervalSince(rq.tPlay) + 0.05
            let s = pos - played - 0.1
            return s < 0.5 ? 0 : s
        }
        holdVolume()
        if let p = pipe { teardown(p); pipe = nil }
        log("switch: paused after \(ms(t)) at position \(rawPos.map { String(format: "%.3f", $0) } ?? "?") -> resume at \(startPos.map { String(format: "%.3f", $0) } ?? "(unchanged)"); volume 0, torn down")

        // With Music paused nothing runs the device, and only a running device restarts at the new
        // rate and reports its clock: run it with silence until it's ready.
        let keepAlive = SilentOutput(device: dev)
        if let fmt = rq.format, let device = AudioDevice.lookup(by: dev) {
            let t0 = Date()
            outputDevices.applySerialized(fmt, device: device, force: true)
            let checkBitDepth = outputDevices.enableBitDepthDetection
            let ready = keepAlive.map { ka in
                DeviceFormat.waitUntilReady(dev, format: fmt, checkBitDepth: checkBitDepth, stalled: { ka.restart() })
            } ?? DeviceFormat.waitUntilFormatMatches(dev, format: fmt, checkBitDepth: checkBitDepth)
            log("switch: device \(ready ? "ready" : "NOT ready") at \(nominal(dev)) Hz \(ms(t0)) after the set (actual \(String(format: "%.1f", DeviceFormat.actualSampleRate(dev) ?? 0)))")
        }
        pump()
        _ = scripts.play()
        var playSent = Date()
        // hold: Music plays silently until it reports Playing and its output has been steady
        var run = musicRunningOutput(), since = Date(), replays = 0
        let th = Date()
        while Date().timeIntervalSince(th) < 10 {
            pump()
            let r = musicRunningOutput()
            if r != run { run = r; since = Date() }
            // Music gives up and pauses itself if the device doesn't come up
            // (counted from our play: the inbox isn't drained during waitUntilReady, so lastInfo can be old)
            if !playing && Date().timeIntervalSince(max(lastInfo, playSent)) > 0.5 && replays < 3 {
                replays += 1
                playSent = Date()
                log("switch: Music paused itself during the hold; play again (\(replays))")
                _ = scripts.play()
            }
            if playing && run && Date().timeIntervalSince(since) >= Self.settle && Date().timeIntervalSince(lastInfo) >= Self.settle { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        log("switch: Music \(playing ? "playing" : "NOT playing"), output \(run ? "steady" : "not running") after \(ms(th)) of hold; building")
        pipe = buildPipeline()
        pipeBuiltPlaying = pipe != nil
        pipeBuiltAt = Date()
        pipeRate = nominal(dev)
        keepAlive?.stop()
        guard pipe != nil else {
            log("switch: no pipeline; Music plays directly")
            releaseVolume()
            muteOut = false
            return
        }
        _ = scripts.pause()
        wait(1) { !playing }
        releaseVolume() // while paused: the muted tap and our muted output keep it silent
        if let startPos {
            _ = scripts.setPosition(startPos)
        }
        let rate = nominal(dev)
        let tq = Date()
        if rate > 0 {
            while Double(frames - lastTapNZ) < Self.quiet * rate && Date().timeIntervalSince(tq) < 1 && !shouldStop {
                pump(); Thread.sleep(forTimeInterval: 0.005)
            }
        }
        let quietMs = rate > 0 ? String(format: "%.0f", Double(frames - lastTapNZ) / rate * 1000) : "?"
        log("switch: paused, rewound; tap quiet \(quietMs) ms at frame \(frames); unmuting, play")
        requestClearDelay()
        muteOut = false
        _ = scripts.play()
        log("switch \(switches) done \(ms(t)) after the request (frame \(frames))")
    }

    private func needsRebuild() -> Bool {
        pipe == nil || !pipeBuiltPlaying || nominal(dev) != pipeRate
    }

    /// The device format the track needs, or nil if the device already has it.
    private func neededFormat(rate: Float64, bits: Int?) -> AudioStreamBasicDescription? {
        guard let device = AudioDevice.lookup(by: dev),
              let fmt = outputDevices.suitableFormat(for: CMPlayerStats(sampleRate: rate, bitDepth: bits ?? 24, date: Date(), priority: 5), device: device) else { return nil }
        return DeviceFormat.matches(dev, format: fmt, checkBitDepth: outputDevices.enableBitDepthDetection) ? nil : fmt
    }

    /// Music plays to the default output device; the tap has to be on that device.
    private func resolveDevice() {
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        var d = AudioObjectID(0), z = UInt32(4)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &z, &d)
        dev = d
        devUID = stringProp(d, kAudioDevicePropertyDeviceUID)
        var ch = [UInt32](repeating: 0, count: 2)
        a = addr(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput)
        z = 8
        if AudioObjectGetPropertyData(d, &a, 0, nil, &z, &ch) == noErr, ch[0] >= 1, ch[1] >= 1 {
            stereo = (Int(ch[0]) - 1, Int(ch[1]) - 1)
        } else {
            stereo = (0, 1)
        }
        log("device \(stringProp(d, kAudioObjectPropertyName)) @ \(nominal(d)) Hz, stereo channels \(stereo.0 + 1)/\(stereo.1 + 1)")
    }

    private func checkDeviceAndMusic() {
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        var d = AudioObjectID(0), z = UInt32(4)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &z, &d)
        let musicRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty
        if d != dev {
            log("default output device changed")
            if let p = pipe { teardown(p); pipe = nil }
            resolveDevice()
            if musicRunning { holdVolume() }
            if playing && musicRunning && request == nil {
                muteOut = true
                request = SwitchRequest(format: nil, name: "(current track)", reason: "output device changed", tPlay: Date())
            }
        } else if !musicRunning, let p = pipe {
            log("Music quit; pipeline torn down")
            teardown(p); pipe = nil
            lastTrackID = nil
            volumeHeld = false // Music's volume went with it; it restores its own on launch
        }
    }

    /// Watchdog: a process tap can keep delivering all-zero buffers (MacEQ reports it after long uptime),
    /// and since the tap also mutes Music that is plain silence. When the tap has been exact zeros for
    /// `tapSilentLimit` while Music plays, rebuild and rewind to where the silence began. Once per silent
    /// stretch: a track that really is that silent costs one rebuild, not one every 8 s.
    private func checkTapSilence() {
        guard pipe != nil, pipeBuiltPlaying, playing, !inRoutine, request == nil, !armed, !muteIn else { return }
        let nz = lastTapNZ
        if watchdogNZ == nz { return }
        let rate = nominal(dev)
        guard rate > 0 else { return }
        // silent since the last nonzero sample, but only counting since this play began
        let silent = min(Double(frames - nz) / rate, Date().timeIntervalSince(max(lastInfo, pipeBuiltAt)))
        guard silent >= Self.tapSilentLimit else { return }
        watchdogNZ = nz
        log("watchdog: tap all zeros for \(String(format: "%.1f", silent)) s while Music plays (frame \(frames)); rebuilding")
        muteOut = true
        request = SwitchRequest(format: nil, name: "(current track)", reason: "tap silent while playing", tPlay: Date().addingTimeInterval(-silent))
    }

    // MARK: - Pipeline

    private func buildPipeline() -> Pipeline? {
        guard let music = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first else {
            log("Music isn't running"); return nil
        }
        var pid = music.processIdentifier
        var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var musicObj = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &musicObj) == noErr, musicObj != 0 else {
            log("no process object for Music"); return nil
        }
        let desc = CATapDescription(processes: [musicObj], deviceUID: devUID, stream: 0)
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.name = "Nativerate renderer"
        desc.muteBehavior = .muted
        var tap = AudioObjectID(0)
        var st = AudioHardwareCreateProcessTap(desc, &tap)
        guard st == noErr else { log("create tap failed \(st) (System Audio Recording permission?)"); return nil }
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceNameKey: "Nativerate renderer",
            kAudioAggregateDeviceIsPrivateKey: 1, kAudioAggregateDeviceMainSubDeviceKey: devUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: devUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: 0]],
            kAudioAggregateDeviceTapAutoStartKey: 1,
        ]
        var agg = AudioObjectID(0)
        st = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg)
        guard st == noErr else { log("create aggregate failed \(st)"); AudioHardwareDestroyProcessTap(tap); return nil }

        generation += 1
        let gen = Int32(generation)
        var procID: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&procID, agg, nil) { [unowned self] _, inInput, inTime, outOutput, _ in
            self.render(inInput, inTime, outOutput, gen)
        }
        guard st == noErr, let procID else {
            log("IOProc failed \(st)"); AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tap); return nil
        }
        disableDeviceInputs(agg, procID)
        let rate = nominal(agg)
        guard rate > 0 else {
            log("pipeline \(generation): aggregate reported 0 Hz; destroying")
            AudioDeviceDestroyIOProcID(agg, procID)
            AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tap)
            return nil
        }
        recorder?.segment(frame: frames, rate: rate)
        delayFrames = max(0, min(Int(Self.delay * rate), Self.ringSize - 1))
        requestClearDelay()
        let c0 = cycles, tStart = Date()
        st = AudioDeviceStart(agg, procID)
        guard st == noErr else {
            log("pipeline \(generation): AudioDeviceStart failed \(st); destroying immediately")
            AudioDeviceDestroyIOProcID(agg, procID)
            AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tap)
            return nil
        }
        while cycles == c0 && Date().timeIntervalSince(tStart) < 15 && !shouldStop { pump(); Thread.sleep(forTimeInterval: 0.002) }
        log("pipeline \(generation): aggregate @ \(rate) Hz; start \(st); first IO cycle after \(ms(tStart))")
        if cycles == c0 {
            // no IO in 15 s (a permission prompt waiting, in trial ls2): stopping it hung for ~105 s
            // there, so destroy without AudioDeviceStop, and time it
            let td = Date()
            AudioDeviceDestroyIOProcID(agg, procID)
            AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tap)
            log("pipeline without IO destroyed in \(ms(td))")
            return nil
        }
        return Pipeline(tap: tap, agg: agg, proc: procID)
    }

    /// The aggregate's input streams are the device's own inputs followed by the tap. Only the tap is
    /// read, so the device's inputs are switched off for our IOProc: an IOProc that reads a device's
    /// inputs needs the Microphone permission (tccd prompted for it in trial ls2).
    private func disableDeviceInputs(_ agg: AudioObjectID, _ proc: AudioDeviceIOProcID) {
        var a = addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(agg, &a, 0, nil, &size) == noErr else { return }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 1 else { return }
        let bytes = MemoryLayout<AudioHardwareIOProcStreamUsage>.size + (count - 1) * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        let flags = UnsafeMutableRawPointer(raw + MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!).bindMemory(to: UInt32.self, capacity: count)
        for i in 0..<count { flags[i] = i == count - 1 ? 1 : 0 }
        a = addr(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let st = AudioObjectSetPropertyData(agg, &a, 0, nil, UInt32(bytes), raw)
        log("input streams: \(count), device inputs off for our IOProc: \(st)")
    }

    private func teardown(_ p: Pipeline) {
        AudioDeviceStop(p.agg, p.proc)
        AudioDeviceDestroyIOProcID(p.agg, p.proc)
        AudioHardwareDestroyAggregateDevice(p.agg)
        AudioHardwareDestroyProcessTap(p.tap)
    }

    /// IO thread. Input buffers: [device inputs..., Music tap]; output: the device's stream(s).
    /// Supports both interleaved and non-interleaved output layouts and uses O(1) logical delay clearing
    /// (zero RT memset) with Synchronization.Atomic shared state.
    private func render(_ inInput: UnsafePointer<AudioBufferList>, _ inTime: UnsafePointer<AudioTimeStamp>, _ outOutput: UnsafeMutablePointer<AudioBufferList>, _ gen: Int32) {
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
        let outs = UnsafeMutableAudioBufferListPointer(outOutput)
        for b in outs { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        guard let ob = outs.first, let od = ob.mData, ob.mNumberChannels > 0 else { return }
        let och = Int(ob.mNumberChannels)
        let n = Int(ob.mDataByteSize) / 4 / och
        guard n > 0 else { return }

        let tb = ins.last
        let tch = max(Int(tb?.mNumberChannels ?? 1), 1)
        let td = tb?.mData?.assumingMemoryBound(to: Float.self)
        let tn = td == nil ? 0 : min(n, Int(tb!.mDataByteSize) / 4 / tch)

        let sp = stereoPacked.load(ordering: .relaxed)
        let cl = (sp >> 16) & 0xFFFF, cr = sp & 0xFFFF
        let tl = cl < tch ? cl : 0, tr = cr < tch ? cr : min(1, tch - 1)

        // Detect non-interleaved (multiple 1-ch buffers) vs interleaved (single >=2-ch buffer) vs mono.
        let nonInterleavedOut = outs.count >= 2 && och == 1
        var outL: UnsafeMutablePointer<Float>?
        var outR: UnsafeMutablePointer<Float>?
        var outLFrames = 0, outRFrames = 0
        let ol = nonInterleavedOut ? (cl < outs.count ? cl : 0) : (cl < och ? cl : 0)
        let orr = nonInterleavedOut ? (cr < outs.count ? cr : min(1, outs.count - 1)) : (cr < och ? cr : min(1, och - 1))
        if nonInterleavedOut {
            if ol < outs.count, let dl = outs[ol].mData {
                outL = dl.assumingMemoryBound(to: Float.self)
                outLFrames = Int(outs[ol].mDataByteSize) / 4
            }
            if orr < outs.count, let dr = outs[orr].mData {
                outR = dr.assumingMemoryBound(to: Float.self)
                outRFrames = Int(outs[orr].mDataByteSize) / 4
            }
        }
        let o = od.assumingMemoryBound(to: Float.self)

        // O(1) logical delay-line clear: avoids 4 MiB memset on the real-time IO thread.
        let cGen = clearDelayGen.load(ordering: .acquiring)
        if cGen != seenClearGen {
            seenClearGen = cGen
            validFrames = 0
            zeroRun = 0
        }

        let mute = muteOutA.load(ordering: .acquiring) != 0
        let dFrames = max(0, min(delayFramesA.load(ordering: .acquiring), Self.ringSize - 1))
        let g: Float = OvershootProtection.shared.isOn ? OvershootProtection.gain : 1
        var latched = muteInA.load(ordering: .acquiring) != 0
        var isArmed = armedA.load(ordering: .acquiring) != 0
        let aZero = max(1, armZeroA.load(ordering: .relaxed))
        let baseFrame = framesA.load(ordering: .relaxed)
        var lastNZ = -1
        let rec: RendererRecorder? = recorderPtr.map { Unmanaged<RendererRecorder>.fromOpaque($0).takeUnretainedValue() }

        for f in 0..<n {
            let l: Float = f < tn ? td![f * tch + tl] : 0
            let r: Float = f < tn ? td![f * tch + tr] : 0
            if l != 0 || r != 0 { lastNZ = baseFrame + f }
            if isArmed && !latched {
                if l == 0 && r == 0 {
                    zeroRun += 1
                    if zeroRun >= aZero {
                        latched = true
                        isArmed = false
                        muteInA.store(1, ordering: .releasing)
                        armedA.store(0, ordering: .releasing)
                        latchFrameA.store(baseFrame + f, ordering: .releasing)
                    }
                } else { zeroRun = 0 }
            }
            // delay line: write tap in (zeros while muted or latched), read delayFrames behind
            // until validFrames >= dFrames, output silence instead of stale ring contents.
            let wi = (ringW & (Self.ringSize - 1)) * 2
            let zin = mute || latched
            ring[wi] = zin ? 0 : l
            ring[wi + 1] = zin ? 0 : r
            let vl: Float
            let vr: Float
            if mute || validFrames < dFrames {
                vl = 0; vr = 0
            } else {
                let ri = ((ringW &- dFrames) & (Self.ringSize - 1)) * 2
                vl = ring[ri]; vr = ring[ri + 1]
            }
            ringW &+= 1
            if validFrames < Self.ringSize { validFrames += 1 }

            let sl = g != 1 ? vl * g : vl
            let sr = g != 1 ? vr * g : vr
            if nonInterleavedOut {
                if f < outLFrames { outL?[f] = sl }
                if f < outRFrames { outR?[f] = sr }
            } else if och >= 2 {
                o[f * och + ol] = sl
                o[f * och + orr] = sr
            } else {
                // Single mono buffer: mix down instead of overwriting Left with Right.
                o[f] = (sl + sr) * 0.5
            }
            rec?.frame(baseFrame + f, l, r, vl, vr)
        }
        if lastNZ >= 0 { lastTapNZA.store(lastNZ, ordering: .releasing) }
        let cyc = cyclesA.load(ordering: .relaxed)
        rec?.cycle(cyc, frames: n, gen: gen, host: inTime.pointee.mHostTime)
        cyclesA.store(cyc &+ 1, ordering: .releasing)
        framesA.store(baseFrame &+ n, ordering: .releasing)
    }

    // MARK: - Music's volume

    /// Music at volume 0 while there's no pipeline built while it plays, so nothing reaches the DAC
    /// directly; the value to restore is also kept in defaults in case the app dies holding it.
    private func holdVolume() {
        guard !volumeHeld else { return }
        let v = scripts.volume() ?? 100
        savedVolume = v > 0 ? v : (UserDefaults.standard.object(forKey: Self.savedVolumeKey) as? Int ?? 100)
        UserDefaults.standard.set(savedVolume, forKey: Self.savedVolumeKey)
        _ = scripts.setVolume(0)
        volumeHeld = true
    }

    private func releaseVolume() {
        guard volumeHeld else { return }
        _ = scripts.setVolume(savedVolume)
        volumeHeld = false
        UserDefaults.standard.removeObject(forKey: Self.savedVolumeKey)
    }

    private func recoverVolume() {
        guard let v = UserDefaults.standard.object(forKey: Self.savedVolumeKey) as? Int else { return }
        if scripts.volume() == 0 {
            log("restoring Music's volume \(v) held by an earlier run")
            _ = scripts.setVolume(v)
        }
        UserDefaults.standard.removeObject(forKey: Self.savedVolumeKey)
    }

    // MARK: - Helpers

    private func musicRunningOutput() -> Bool {
        guard let music = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first else { return false }
        var pid = music.processIdentifier
        var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var obj = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj) == noErr else { return false }
        var r = UInt32(0), z = UInt32(4)
        a = addr(kAudioProcessPropertyIsRunningOutput)
        AudioObjectGetPropertyData(obj, &a, 0, nil, &z, &r)
        return r != 0
    }

    private func nominal(_ d: AudioObjectID) -> Float64 {
        DeviceFormat.nominalSampleRate(d) ?? 0
    }

    private func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func stringProp(_ obj: AudioObjectID, _ s: AudioObjectPropertySelector) -> String {
        var a = addr(s); var v: Unmanaged<CFString>?; var z = UInt32(MemoryLayout<CFString?>.size)
        AudioObjectGetPropertyData(obj, &a, 0, nil, &z, &v)
        return (v?.takeRetainedValue() as String?) ?? ""
    }

    private func ms(_ t: Date) -> String { String(format: "%.3f s", Date().timeIntervalSince(t)) }

    private func log(_ s: String) { log.write(s) }
}

/// Out-of-process AppleScript queries/commands for Music, safe from background engine threads
/// with bounded timeouts and `LocalTrack.isMusicRunning` guards so a quit Music.app is never launched.
final class RendererScripts {
    private static let sep = "\u{1F}"
    private static let pauseSource = "tell application \"Music\" to pause"
    private static let pauseIfPlayingSource = """
        tell application "Music"
            set s to player state as string
            if s is not "paused" and s is not "stopped" then pause
            return s
        end tell
        """
    private static let playSource = "tell application \"Music\" to play"
    private static let positionSource = "tell application \"Music\" to get player position"
    private static let remainingSource = "tell application \"Music\" to get (duration of current track) - player position"
    private static let volumeSource = "tell application \"Music\" to get sound volume"
    private static let stateSource = "tell application \"Music\" to get player state as string"
    private static let eqSource = "tell application \"Music\" to get EQ enabled"
    private static let trackRateSource = """
        tell application "Music"
            set t to current track
            set n to name of t
            set r to ""
            try
                set sr to sample rate of t
                if sr is not missing value then set r to sr as string
            end try
            return n & (character id 31) & r
        end tell
        """
    private static let trackSourceSource = """
        tell application "Music"
            set t to current track
            set n to name of t
            set k to ""
            try
                set k to kind of t as string
            end try
            set c to ""
            try
                set c to cloud status of t as string
            end try
            set f to "false"
            set p to ""
            try
                if class of t is file track then
                    set loc to location of t
                    if loc is not missing value then
                        set f to "true"
                        set p to POSIX path of loc
                    end if
                end if
            end try
            return n & (character id 31) & k & (character id 31) & c & (character id 31) & f & (character id 31) & p
        end tell
        """

    private let timeout: TimeInterval
    init(timeout: TimeInterval = 5) { self.timeout = timeout }

    private func run(_ source: String) -> String? {
        guard LocalTrack.isMusicRunning else { return nil }
        switch OsascriptRunner.run(source, timeout: timeout) {
        case .output(let text):
            return text
        case .failed(let message):
            print("[Exclusive Mode] AppleScript: \(message)")
            return nil
        case .timedOut:
            print("[Exclusive Mode] AppleScript: timed out after \(Int(timeout)) s")
            return nil
        }
    }

    func pause() -> Bool { run(Self.pauseSource) != nil }
    /// Pauses Music unless it is paused or stopped; returns the state it had when the script ran, read by
    /// the same script just before the pause (nil: the script failed or Music is not running).
    func pauseIfPlaying() -> String? { run(Self.pauseIfPlayingSource)?.trimmingCharacters(in: .whitespacesAndNewlines) }
    func play() -> Bool { run(Self.playSource) != nil }
    func position() -> Double? { run(Self.positionSource).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
    func remaining() -> Double? { run(Self.remainingSource).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
    func volume() -> Int? {
        run(Self.volumeSource).flatMap { s in
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return Int(t) ?? Double(t).map { Int($0.rounded()) }
        }
    }
    func playerState() -> String? { run(Self.stateSource)?.trimmingCharacters(in: .whitespacesAndNewlines) }
    func eqEnabled() -> Bool? {
        switch run(Self.eqSource)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }
    /// The current track's name and sample rate as Music reports them (rate nil: "missing value", as
    /// right at a track change).
    func trackRate() -> (name: String, rate: Double?)? {
        guard let out = run(Self.trackRateSource) else { return nil }
        let parts = out.split(separator: Character(Self.sep), maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let r = Double(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        return (String(parts[0]), r > 0 ? r : nil)
    }
    /// The current track's name, kind ("AAC audio file", "Apple Lossless audio file", ...), cloud status
    /// ("uploaded", "matched", "subscription", ... or "" when there's none), whether it's a file on disk,
    /// and its POSIX file path when local.
    func trackSource() -> (name: String, kind: String, cloud: String, localFile: Bool, filePath: String?)? {
        guard let out = run(Self.trackSourceSource) else { return nil }
        let parts = out.split(separator: Character(Self.sep), maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 4 else { return nil }
        let path = parts.count >= 5 ? String(parts[4]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (String(parts[0]), String(parts[1]), String(parts[2]), parts[3].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true", path.isEmpty ? nil : path)
    }
    func setVolume(_ v: Int) -> Bool {
        let clamped = max(0, min(100, v))
        return run("tell application \"Music\" to set sound volume to \(clamped)") != nil
    }
    func setPosition(_ p: Double) -> Bool {
        guard p.isFinite else { return false }
        let clamped = max(0, p)
        return run("tell application \"Music\" to set player position to \(String(format: "%.6f", clamped))") != nil
    }
}

/// Engine log: ~/Library/Logs/Nativerate-Renderer.log, one "[seconds] message" line each,
/// seconds since the engine started (the prototype's format, which its analysis scripts read).
final class RendererLog {
    private static let maxLogBytes = 10 * 1024 * 1024 // 10 MiB runtime rotation cap
    private var handle: FileHandle?
    private var t0 = Date()
    private var bytesWritten = 0
    private let lock = NSLock()

    /// Keeps the two runs before this one as .1 and .2: on the coffee bench a relaunch would have
    /// overwritten the run that showed the failure.
    func start() {
        lock.lock(); defer { lock.unlock() }
        rotateAndOpenLocked(resetClock: true)
    }

    private func rotateAndOpenLocked(resetClock: Bool) {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        let logs = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        let url = logs.appendingPathComponent("Nativerate-ExclusiveMode.log")
        let one = logs.appendingPathComponent("Nativerate-ExclusiveMode.1.log"), two = logs.appendingPathComponent("Nativerate-ExclusiveMode.2.log")
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: two)
            try? fm.moveItem(at: one, to: two)
            try? fm.moveItem(at: url, to: one)
        }
        fm.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        bytesWritten = 0
        if resetClock { t0 = Date() }
        let header = "[  0.000] log \(resetClock ? "started" : "rotated") \(Self.wallClock.string(from: Date())); \(appSummary); macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(LogExport.sysctl("hw.model"))\n"
        if let data = header.data(using: .utf8) {
            try? handle?.write(contentsOf: data)
            bytesWritten += data.count
        }
    }

    static let wallClock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS ZZZZZ"; return f }()

    func write(_ s: String) {
        lock.lock()
        let elapsed = Date().timeIntervalSince(t0)
        let line = String(format: "[%7.3f] ", elapsed) + s
        if let data = (line + "\n").data(using: .utf8) {
            if bytesWritten + data.count > Self.maxLogBytes {
                rotateAndOpenLocked(resetClock: false)
            }
            if (try? handle?.write(contentsOf: data)) != nil {
                bytesWritten += data.count
            }
        }
        lock.unlock()
        print("[Exclusive Mode] \(line)")
    }

    func close() {
        lock.lock(); try? handle?.close(); handle = nil; bytesWritten = 0; lock.unlock()
    }
}

/// Debug recording in the prototype's format (research repo: outcheck.py, gapparts.py, leakcheck.py).
/// Enabled with `defaults write <bundle id> RendererDebugRecord <path prefix>` (and optionally
/// RendererDebugRecordSeconds, default 330); written when the engine stops. Memory: 16 bytes per frame.
final class RendererRecorder {
    private let prefix: String
    private let maxFrames: Int
    private let tap: UnsafeMutablePointer<Float>
    private let out: UnsafeMutablePointer<Float>
    private let maxCycles = 400_000
    private let cycFrames: UnsafeMutablePointer<Int32>
    private let cycGen: UnsafeMutablePointer<Int32>
    private let cycHost: UnsafeMutablePointer<UInt64>
    private var cycles = 0
    private var segments: [String] = []

    static func fromDefaults() -> RendererRecorder? {
        guard let prefix = UserDefaults.standard.string(forKey: "RendererDebugRecord"), !prefix.isEmpty else { return nil }
        let rawSeconds = UserDefaults.standard.object(forKey: "RendererDebugRecordSeconds") as? Double ?? 330
        guard rawSeconds.isFinite, rawSeconds > 0 else { return nil }
        let seconds = min(rawSeconds, 3600)
        return RendererRecorder(prefix: prefix, seconds: seconds)
    }

    private init(prefix: String, seconds: Double) {
        self.prefix = prefix
        maxFrames = max(1, Int(seconds * 200_000))
        tap = .allocate(capacity: maxFrames * 2); tap.initialize(repeating: 0, count: maxFrames * 2)
        out = .allocate(capacity: maxFrames * 2); out.initialize(repeating: 0, count: maxFrames * 2)
        cycFrames = .allocate(capacity: maxCycles)
        cycGen = .allocate(capacity: maxCycles)
        cycHost = .allocate(capacity: maxCycles)
    }

    deinit {
        tap.deallocate()
        out.deallocate()
        cycFrames.deallocate()
        cycGen.deallocate()
        cycHost.deallocate()
    }

    func segment(frame: Int, rate: Float64) { segments.append("\(frame) \(rate)") }

    @inline(__always) func frame(_ k: Int, _ l: Float, _ r: Float, _ ol: Float, _ or: Float) {
        guard k >= 0, k < maxFrames else { return }
        tap[k * 2] = l; tap[k * 2 + 1] = r; out[k * 2] = ol; out[k * 2 + 1] = or
    }

    @inline(__always) func cycle(_ i: Int, frames: Int, gen: Int32, host: UInt64) {
        guard i >= 0, i < maxCycles else { return }
        cycFrames[i] = Int32(frames); cycGen[i] = gen; cycHost[i] = host
        cycles = max(cycles, i + 1)
    }

    func write(frames: Int) {
        let nf = max(0, min(frames, maxFrames))
        FileManager.default.createFile(atPath: prefix + ".tap.f32", contents: Data(bytes: tap, count: nf * 8))
        FileManager.default.createFile(atPath: prefix + ".out.f32", contents: Data(bytes: out, count: nf * 8))
        var cyc = ""
        for i in 0..<min(cycles, maxCycles) { cyc += "0 \(cycFrames[i]) \(cycGen[i]) \(cycHost[i])\n" }
        try? cyc.write(toFile: prefix + ".cycles.txt", atomically: true, encoding: .utf8)
        try? (segments.joined(separator: "\n") + "\n").write(toFile: prefix + ".segments.txt", atomically: true, encoding: .utf8)
    }
}
