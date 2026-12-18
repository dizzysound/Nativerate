//
//  OutputDevices.swift
//  Nativerate
//
//  Created by Vincent Neo on 20/4/22.
//

import Combine
import CoreAudio
import Foundation
import CoreAudioTypes
import MediaRemoteAdapter

class OutputDevices: ObservableObject {
    @Published var selectedOutputDevice: HALAudioDevice? // auto if nil
    @Published var defaultOutputDevice: HALAudioDevice?
    @Published var outputDevices = [HALAudioDevice]()
    @Published var currentSampleRate: Float64?
    @Published var currentBitDepth: Int?
    /// The track's rate when the Highest rate setting lowered the device rate below it; nil otherwise.
    @Published var resampledFromRate: Float64?
    /// Sets the "resampled from" label from the track rate and the confirmed output rate; clears it when the cap did not lower the rate.
    func publishResampled(source: Float64?, output: Float64) {
        let lowered = Defaults.maxSampleRate != nil && source.map { output < $0 } == true
        DispatchQueue.main.async { self.resampledFromRate = lowered ? source : nil }
    }
    /// The track rate `suitableFormat` last chose for; read by `apply` once the switch is confirmed.
    private var pendingSourceRate: Float64?
    @Published var enableBitDepthDetection = Defaults.shared.userPreferBitDepthDetection
    
    private var enableBitDepthDetectionCancellable: AnyCancellable?
    
    private var halObserver: CoreAudioDeviceObserver?
    private var timerCancellable: AnyCancellable?
    private var outputSelectionCancellable: AnyCancellable?
    
    private var consoleQueue = DispatchQueue(label: "consoleQueue", qos: .userInteractive)
    
    private var processQueue = DispatchQueue(label: "processQueue", qos: .userInitiated)
    
    private let stateLock = NSLock()
    private var previousSampleRate: Float64?
    private var previousBitDepth: Int?
    private var lastScriptRate: Float64 = 0
    private var lastScriptBits: Int?
    private var previousTrack: MediaTrack?
    private var currentTrack: MediaTrack?
    private var switchedCurrentTrack = false
    private var statFreshness = StatFreshness()
    private var cachedSelectedDevice: HALAudioDevice?
    private var cachedDefaultDevice: HALAudioDevice?

    /// Thread-safe snapshot of the active output device (selected device, or default output).
    var activeOutputDevice: HALAudioDevice? {
        stateLock.lock(); defer { stateLock.unlock() }
        return cachedSelectedDevice ?? cachedDefaultDevice
    }

    var timerActive = false
    var timerCalls = 0
    
    /// Not the engine's own devices: the "Nativerate" virtual output (LSOutput_UID; "LosslessSwitcher" before plug-in 1.2)
    /// or any private aggregate created by Nativerate. Selecting either would point the app at itself.
    static func selectable(_ devices: [HALAudioDevice]) -> [HALAudioDevice] {
        devices.filter { $0.uid != VirtualDeviceEngine.deviceUID && !$0.name.hasPrefix("Nativerate") && !$0.name.hasPrefix("LosslessSwitcher") && !VirtualDeviceEngine.isPrivateAggregate($0.name) }
    }

    init() {
        self.outputDevices = Self.selectable(HALAudioDevice.allOutputDevices())
        // the saved Selected Device (AppDelegate.handleDevicesMenu restored it before the SwiftUI menu)
        if let uid = Defaults.shared.selectedDeviceUID {
            self.selectedOutputDevice = self.outputDevices.first { $0.uid == uid }
        }
        self.defaultOutputDevice = HALAudioDevice.defaultOutputDevice()
        stateLock.lock()
        cachedSelectedDevice = self.selectedOutputDevice
        cachedDefaultDevice = self.defaultOutputDevice
        stateLock.unlock()
        self.getDeviceSampleRate()
        
        self.halObserver = CoreAudioDeviceObserver(
            onDevicesChanged: { [weak self] allDevices in
                guard let self else { return }
                let updated = Self.selectable(allDevices)
                self.outputDevices = updated
                // Re-resolve selectedOutputDevice by UID on hotplug so an unplugged DAC clears its
                // stale AudioObjectID and a replugged DAC re-binds to its new AudioObjectID.
                let uid = Defaults.shared.selectedDeviceUID
                let resolved = uid.flatMap { target in updated.first { $0.uid == target } }
                if self.selectedOutputDevice?.id != resolved?.id {
                    self.selectedOutputDevice = resolved
                    self.stateLock.lock(); self.cachedSelectedDevice = resolved; self.stateLock.unlock()
                }
            },
            onDefaultOutputChanged: { [weak self] def in
                guard let self else { return }
                self.defaultOutputDevice = def
                self.stateLock.lock(); self.cachedDefaultDevice = def; self.stateLock.unlock()
                self.getDeviceSampleRate()
            }
        )
        
        // @Published emits before the property changes, so read the new device from the value,
        // not self.selectedOutputDevice (still the old one here)
        outputSelectionCancellable = $selectedOutputDevice
            .receive(on: DispatchQueue.main)
            .sink { [weak self] device in
                guard let self else { return }
                self.stateLock.lock(); self.cachedSelectedDevice = device; self.stateLock.unlock()
                self.getDeviceSampleRate(of: device ?? self.defaultOutputDevice)
            }
        
        enableBitDepthDetectionCancellable = Defaults.shared.$userPreferBitDepthDetection
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newValue in
                self?.enableBitDepthDetection = newValue
            }

        
    }
    
    deinit {
        halObserver?.stop()
        outputSelectionCancellable?.cancel()
        timerCancellable?.cancel()
        enableBitDepthDetectionCancellable?.cancel()
    }
    
    func renewTimer() {
        if timerCancellable != nil { return }
        timerCancellable = Timer
            .publish(every: 2, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.timerCalls += 1
                if self.timerCalls >= 5 {
                    self.timerCalls = 0
                    self.timerCancellable?.cancel()
                    self.timerCancellable = nil
                }
                else {
                    self.processQueue.async {
                        self.switchLatestSampleRate()
                    }
                }
            }
    }
    
    func getDeviceSampleRate() {
        getDeviceSampleRate(of: self.selectedOutputDevice ?? self.defaultOutputDevice)
    }

    func getDeviceSampleRate(of device: HALAudioDevice?) {
        guard let sampleRate = device?.nominalSampleRate else { return }
        self.updateSampleRate(sampleRate, bitDepth: nil)
    }
    
    func getAllStats() -> [CMPlayerStats] {
        var allStats = [CMPlayerStats]()

        // RendererEngine owns rate switching; a rate set from here would land mid-track.
        if Defaults.preferRendererEngine {
            return []
        }
        if Defaults.preferPauseWhileSwitching {
            // TrackBoundarySwitcher owns local tracks (switching here would change the rate mid-track)
            // and has already asked Music; asking again from this timer competes with Music's controls.
            if TrackBoundarySwitcher.currentTrackKind != .notLocal {
                return []
            }
        }
        // A local file's own header is authoritative; recent log lines may still describe the previous track.
        else if Defaults.preferLocalFileDetection, let localStats = LocalTrack.currentStats() {
            return [localStats]
        }
        
        do {
//            let musicLogs = try Console.getRecentEntries(type: .music)
            let coreAudioLogs = try Console.getRecentEntries(type: .coreAudio)
//            let coreMediaLogs = try Console.getRecentEntries(type: .coreMedia)
            
//            allStats.append(contentsOf: CMPlayerParser.parseMusicConsoleLogs(musicLogs))
//            if enableBitDepthDetection {
                allStats.append(contentsOf: CMPlayerParser.parseCoreAudioConsoleLogs(coreAudioLogs))
//            }
//            else {
//                allStats.append(contentsOf: CMPlayerParser.parseCoreMediaConsoleLogs(coreMediaLogs))
//            }

//            allStats.sort(by: {$0.priority > $1.priority})
            print("[getAllStats] \(allStats)")
        }
        catch {
            print("[getAllStats, error] \(error)")
        }
        
        return allStats
    }
    
    func switchLatestSampleRate(recursion: Bool = false) {
        guard !SwitchGate.isBlocked else { return }
        stateLock.lock()
        let freshness = statFreshness
        let switchedBefore = switchedCurrentTrack
        stateLock.unlock()
        // The log keeps 10 s of lines: right after a track change the newest may still be the previous track's.
        let rawStats = self.getAllStats()
        // Every line in the buffer now belongs to the current track or an earlier one. Once this track is
        // switched, mark them all as seen, so a late line of this track (for example an AAC rendition of a
        // lossless stream) cannot pass as the next track's line after a track change.
        if switchedBefore, let seenMax = rawStats.filter({ $0.priority < 100 }).compactMap({ $0.lineOrder }).max() {
            stateLock.lock()
            statFreshness.noteApplied(lineOrder: seenMax)
            stateLock.unlock()
        }
        let allStats = rawStats.filter {
            $0.priority >= 100 || freshness.isFresh(lineOrder: $0.lineOrder, alreadySwitched: switchedBefore)
        }
        guard let defaultDevice = self.activeOutputDevice else { return }

        if let first = allStats.first, !defaultDevice.nominalSampleRates.isEmpty {
            let sampleRate = Float64(first.sampleRate)

            // Only prevent a downward oscillation *after* we already switched this same track once
            // (never block a legitimate downgrade on a new track, e.g. 96 kHz -> 44.1 kHz).
            stateLock.lock()
            let alreadySwitched = switchedCurrentTrack
            let prevSampleRate = previousSampleRate
            stateLock.unlock()
            if alreadySwitched, let prevSampleRate, prevSampleRate > sampleRate {
                print("same track already switched to higher rate; skipping downgrade")
                return
            }

            if sampleRate == 48000 && !recursion {
                processQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.switchLatestSampleRate(recursion: true)
                }
            }

            if let suitableFormat = self.suitableFormat(for: first, device: defaultDevice) {
                // The track may have changed while the logs were read; if TrackBoundarySwitcher now
                // owns it, a stale rate applied here would land in the middle of its wait.
                if Defaults.preferPauseWhileSwitching, TrackBoundarySwitcher.currentTrackKind != .notLocal {
                    return
                }
                if Defaults.preferRendererEngine {
                    return
                }
                self.apply(suitableFormat, device: defaultDevice)
                stateLock.lock()
                switchedCurrentTrack = true
                if first.priority < 100 {
                    statFreshness.noteApplied(lineOrder: first.lineOrder)
                    // Lines already in the buffer (a lossy rendition of this same track) are this track's too.
                    if let seenMax = rawStats.filter({ $0.priority < 100 }).compactMap({ $0.lineOrder }).max() {
                        statFreshness.noteApplied(lineOrder: seenMax)
                    }
                }
                stateLock.unlock()
            }
        }
        else if !recursion {
            processQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.switchLatestSampleRate(recursion: true)
            }
        }
    }

    /// The device format closest to what the track needs, honoring the sample-rate-multiples preference.
    func suitableFormat(for stat: CMPlayerStats, device: HALAudioDevice) -> AudioStreamBasicDescription? {
        guard let available = self.getRangedFormats(device: device) else { return nil }
        let nominal = device.nominalSampleRates
        let chosen = DACFormatPolicy.suitableFormat(
            targetRate: Float64(stat.sampleRate),
            sourceBitDepth: stat.bitDepth,
            available: available,
            nominalRates: nominal,
            allowNonMixable: false,
            preferMultiples: Defaults.preferSampleRateMultiples,
            maxRate: Defaults.maxSampleRate
        )
        pendingSourceRate = Float64(stat.sampleRate)
        print("NEAREST FORMAT \(chosen.map { [$0] } ?? [])")
        return chosen
    }
    
    /// Runs `apply` on processQueue, serialized with the regular detection path. For callers on other queues.
    func applySerialized(_ suitableFormat: AudioStreamBasicDescription, device: HALAudioDevice?, force: Bool = false) {
        processQueue.sync {
            self.apply(suitableFormat, device: device, force: force)
        }
    }

    /// `force` sets the rate even when `previousSampleRate` already matches, for callers that checked the device itself.
    func apply(_ suitableFormat: AudioStreamBasicDescription, device: HALAudioDevice?, force: Bool = false) {
        guard let device else { return }
        let bitDepthEnabled = Defaults.preferBitDepthDetection
        var applied = false
        if bitDepthEnabled {
            applied = self.setFormats(device: device, format: suitableFormat)
        }
        else { // bit depth disabled: the device's own rate decides, not the last stored one
            applied = DACFormatPolicy.ensureNominalRate(suitableFormat.mSampleRate, force: force,
                                                        current: { CA.nominal(device.id) },
                                                        set: { device.setNominalSampleRate($0) })
        }
        guard applied else { return }
        // Published only now that the output rate is confirmed, so a failed switch keeps the old label.
        publishResampled(source: pendingSourceRate, output: suitableFormat.mSampleRate)
        self.updateSampleRate(suitableFormat.mSampleRate,
                              bitDepth: DACFormatPolicy.confirmedDepth(physicalFormatSet: bitDepthEnabled, target: suitableFormat))
    }
    
    private func preferredOutputStream(for device: HALAudioDevice) -> AudioStreamID? {
        device.preferredOutputStream
    }

    func getRangedFormats(device: HALAudioDevice) -> [AudioStreamRangedDescription]? {
        // Non-mixable formats are meant for a single client with exclusive (hog mode) access, as
        // "integer mode" players use them; Music plays through the mixer, so only mixable linear PCM
        // formats are candidates here.
        guard let stream = preferredOutputStream(for: device) else { return nil }
        let formats = CA.availablePhysicalFormats(stream)
            .filter { $0.mFormat.mFormatID == kAudioFormatLinearPCM && $0.mFormat.mFormatFlags & kAudioFormatFlagIsNonMixable == 0 }
        return formats.isEmpty ? nil : formats
    }

    func getFormats(bestStat: CMPlayerStats, device: HALAudioDevice) -> [AudioStreamBasicDescription]? {
        getRangedFormats(device: device)?.map(\.mFormat)
    }
    
    @discardableResult
    func setFormats(device: HALAudioDevice?, format: AudioStreamBasicDescription?) -> Bool {
        guard let device, let format else { return false }
        guard let stream = preferredOutputStream(for: device) else { return false }
        if let current = CA.physicalFormat(stream), DACFormatPolicy.same(current, format) { return true } // already there: the caller syncs its state
        guard CA.setPhysicalFormat(stream, format) == noErr else { return false }
        return DACFormatPolicy.waitUntil {
            DACFormatPolicy.settled(current: CA.physicalFormat(stream), fallbackRate: CA.nominal(device.id), target: format)
        }
    }
    
    func updateSampleRate(_ sampleRate: Float64, bitDepth: Int?) {
        stateLock.lock()
        self.previousSampleRate = sampleRate
        self.previousBitDepth = bitDepth
        let scriptChanged = (sampleRate != lastScriptRate) || (bitDepth != nil && bitDepth != lastScriptBits)
        if scriptChanged {
            lastScriptRate = sampleRate
            if let bitDepth { lastScriptBits = bitDepth }
        }
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let readableSampleRate = sampleRate / 1000
            self.currentSampleRate = readableSampleRate
            self.currentBitDepth = bitDepth
        }
        // With Exclusive Mode on the default output is its virtual device, and the engine runs
        // the script itself with the DAC's rate and bit depth (VirtualDeviceEngine.runUserScript).
        if scriptChanged, !Defaults.preferRendererEngine {
            self.runUserScript(sampleRate, bitDepth: bitDepth)
        }
    }
    
    func runUserScript(_ sampleRate: Float64, bitDepth: Int?) {
        guard let scriptPath = Defaults.shellScriptPathValue else { return }
        let argumentSampleRate = String(Int(sampleRate))
        var arguments = [argumentSampleRate]
        
        // Add bit depth as second argument if available
        if let bitDepth = bitDepth {
            arguments.append(String(bitDepth))
        }
        
        Task.detached {
            let scriptURL = URL(fileURLWithPath: scriptPath)
            do {
                let task = try NSUserUnixTask(url: scriptURL)
                try await task.execute(withArguments: arguments)
            }
            catch {
                print("TASK ERR \(error)")
            }
        }
    }
    
    func trackDidChange(_ newTrack: TrackInfo) {
        let next = MediaTrack(trackInfo: newTrack)
        guard next.isMusicApp else { return }
        // Check next != currentTrack BEFORE updating previousTrack so duplicate mid-track metadata
        // updates never collapse previousTrack == currentTrack and block sample-rate downgrades.
        stateLock.lock()
        guard next != self.currentTrack else {
            stateLock.unlock()
            return
        }
        self.previousTrack = self.currentTrack
        self.currentTrack = next
        self.switchedCurrentTrack = false
        stateLock.unlock()
        self.renewTimer()
        processQueue.async { [weak self] in
            self?.switchLatestSampleRate()
        }
    }
}
