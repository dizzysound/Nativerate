//
//  OutputDevices.swift
//  Nativerate
//
//  Created by Vincent Neo on 20/4/22.
//

import Combine
import CoreAudio
import Foundation
import SimplyCoreAudio
import CoreAudioTypes
import MediaRemoteAdapter

class OutputDevices: ObservableObject {
    @Published var selectedOutputDevice: AudioDevice? // auto if nil
    @Published var defaultOutputDevice: AudioDevice?
    @Published var outputDevices = [AudioDevice]()
    @Published var currentSampleRate: Float64?
    @Published var currentBitDepth: Int?
    @Published var enableBitDepthDetection = Defaults.shared.userPreferBitDepthDetection
    
    private var enableBitDepthDetectionCancellable: AnyCancellable?
    
    private let coreAudio = SimplyCoreAudio()
    
    private var changesCancellable: AnyCancellable?
    private var defaultChangesCancellable: AnyCancellable?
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
    private var cachedSelectedDevice: AudioDevice?
    private var cachedDefaultDevice: AudioDevice?

    /// Thread-safe snapshot of the active output device (selected device, or default output).
    var activeOutputDevice: AudioDevice? {
        stateLock.lock(); defer { stateLock.unlock() }
        return cachedSelectedDevice ?? cachedDefaultDevice
    }

    var timerActive = false
    var timerCalls = 0
    
    /// Not the engine's own devices: the "Nativerate" virtual output (LSOutput_UID; "LosslessSwitcher" before plug-in 1.2) and the
    /// process-tap engine's private aggregate "Nativerate renderer" (visible to this process
    /// only). Selecting either would point the app at itself.
    static func selectable(_ devices: [AudioDevice]) -> [AudioDevice] {
        devices.filter { $0.uid != VirtualDeviceEngine.deviceUID && !$0.name.hasPrefix("Nativerate") && !$0.name.hasPrefix("LosslessSwitcher") && !VirtualDeviceEngine.isPrivateAggregate($0.name) }
    }

    init() {
        self.outputDevices = Self.selectable(self.coreAudio.allOutputDevices)
        // the saved Selected Device (AppDelegate.handleDevicesMenu restored it before the SwiftUI menu)
        if let uid = Defaults.shared.selectedDeviceUID {
            self.selectedOutputDevice = self.outputDevices.first { $0.uid == uid }
        }
        self.defaultOutputDevice = self.coreAudio.defaultOutputDevice
        stateLock.lock()
        cachedSelectedDevice = self.selectedOutputDevice
        cachedDefaultDevice = self.defaultOutputDevice
        stateLock.unlock()
        self.getDeviceSampleRate()
        
        changesCancellable =
            NotificationCenter.default.publisher(for: .deviceListChanged)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    let updated = Self.selectable(self.coreAudio.allOutputDevices)
                    self.outputDevices = updated
                    // Re-resolve selectedOutputDevice by UID on hotplug so an unplugged DAC clears its
                    // stale AudioObjectID and a replugged DAC re-binds to its new AudioObjectID.
                    let uid = Defaults.shared.selectedDeviceUID
                    let resolved = uid.flatMap { target in updated.first { $0.uid == target } }
                    if self.selectedOutputDevice?.id != resolved?.id {
                        self.selectedOutputDevice = resolved
                        self.stateLock.lock(); self.cachedSelectedDevice = resolved; self.stateLock.unlock()
                    }
                }
        
        defaultChangesCancellable =
            NotificationCenter.default.publisher(for: .defaultOutputDeviceChanged)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    let def = self.coreAudio.defaultOutputDevice
                    self.defaultOutputDevice = def
                    self.stateLock.lock(); self.cachedDefaultDevice = def; self.stateLock.unlock()
                    self.getDeviceSampleRate()
                }
        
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
        changesCancellable?.cancel()
        defaultChangesCancellable?.cancel()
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

    func getDeviceSampleRate(of device: AudioDevice?) {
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
        let allStats = self.getAllStats()
        guard let defaultDevice = self.activeOutputDevice else { return }

        if let first = allStats.first, defaultDevice.nominalSampleRates != nil {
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
                stateLock.lock(); switchedCurrentTrack = true; stateLock.unlock()
            }
        }
        else if !recursion {
            processQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.switchLatestSampleRate(recursion: true)
            }
        }
    }

    /// The device format closest to what the track needs, honoring the sample-rate-multiples preference.
    func suitableFormat(for stat: CMPlayerStats, device: AudioDevice) -> AudioStreamBasicDescription? {
        guard let available = self.getRangedFormats(device: device) else { return nil }
        let nominal = device.nominalSampleRates ?? []
        let chosen = DACFormatPolicy.suitableFormat(
            targetRate: Float64(stat.sampleRate),
            sourceBitDepth: stat.bitDepth,
            available: available,
            nominalRates: nominal,
            allowNonMixable: false,
            preferMultiples: Defaults.preferSampleRateMultiples
        )
        print("NEAREST FORMAT \(chosen.map { [$0] } ?? [])")
        return chosen
    }
    
    /// Runs `apply` on processQueue, serialized with the regular detection path. For callers on other queues.
    func applySerialized(_ suitableFormat: AudioStreamBasicDescription, device: AudioDevice?, force: Bool = false) {
        processQueue.sync {
            self.apply(suitableFormat, device: device, force: force)
        }
    }

    /// `force` sets the rate even when `previousSampleRate` already matches, for callers that checked the device itself.
    func apply(_ suitableFormat: AudioStreamBasicDescription, device: AudioDevice?, force: Bool = false) {
        guard let device else { return }
        let bitDepthEnabled = Defaults.preferBitDepthDetection
        stateLock.lock(); let prev = previousSampleRate; stateLock.unlock()
        var applied = false
        if bitDepthEnabled {
            applied = self.setFormats(device: device, format: suitableFormat)
        }
        else if force || suitableFormat.mSampleRate != prev { // bit depth disabled
            if device.nominalSampleRate != suitableFormat.mSampleRate || force {
                device.setNominalSampleRate(suitableFormat.mSampleRate)
                applied = (device.nominalSampleRate == suitableFormat.mSampleRate) || (CA.nominal(device.id) == suitableFormat.mSampleRate)
            }
        }
        guard applied else { return }
        self.updateSampleRate(suitableFormat.mSampleRate, bitDepth: Int(suitableFormat.mBitsPerChannel))
    }
    
    private func preferredOutputStream(for device: AudioDevice) -> AudioStream? {
        let streams = device.streams(scope: .output)
        if let targetID = CA.selectPreferredOutputStream(device.id)?.stream,
           let matched = streams?.first(where: { $0.id == targetID }) {
            return matched
        }
        return streams?.first
    }

    func getRangedFormats(device: AudioDevice) -> [AudioStreamRangedDescription]? {
        // Non-mixable formats are meant for a single client with exclusive (hog mode) access, as
        // "integer mode" players use them; Music plays through the mixer, so only mixable linear PCM
        // formats are candidates here.
        preferredOutputStream(for: device)?.availablePhysicalFormats?
            .filter { $0.mFormat.mFormatID == kAudioFormatLinearPCM && $0.mFormat.mFormatFlags & kAudioFormatFlagIsNonMixable == 0 }
    }

    func getFormats(bestStat: CMPlayerStats, device: AudioDevice) -> [AudioStreamBasicDescription]? {
        getRangedFormats(device: device)?.map(\.mFormat)
    }
    
    @discardableResult
    func setFormats(device: AudioDevice?, format: AudioStreamBasicDescription?) -> Bool {
        guard let device, let format else { return false }
        guard let stream = preferredOutputStream(for: device) else { return false }
        if let current = stream.physicalFormat, DACFormatPolicy.same(current, format) { return false }
        stream.physicalFormat = format
        if let updated = stream.physicalFormat {
            return updated.mSampleRate == format.mSampleRate
        }
        return CA.nominal(device.id) == format.mSampleRate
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
