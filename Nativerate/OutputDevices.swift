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
    
    private var previousSampleRate: Float64?
    private var previousBitDepth: Int?
    var trackAndSample = [MediaTrack : Float64]()
    var trackAndBitDepth = [MediaTrack : Int]()
    var previousTrack: MediaTrack?
    var currentTrack: MediaTrack?
    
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
        self.getDeviceSampleRate()
        
        changesCancellable =
            NotificationCenter.default.publisher(for: .deviceListChanged).sink(receiveValue: { _ in
                self.outputDevices = Self.selectable(self.coreAudio.allOutputDevices)
            })
        
        defaultChangesCancellable =
            NotificationCenter.default.publisher(for: .defaultOutputDeviceChanged).sink(receiveValue: { _ in
                self.defaultOutputDevice = self.coreAudio.defaultOutputDevice
                self.getDeviceSampleRate()
            })
        
        // @Published emits before the property changes, so read the new device from the value,
        // not self.selectedOutputDevice (still the old one here)
        outputSelectionCancellable = $selectedOutputDevice.sink(receiveValue: { device in
            self.getDeviceSampleRate(of: device ?? self.defaultOutputDevice)
        })
        
        enableBitDepthDetectionCancellable = Defaults.shared.$userPreferBitDepthDetection.sink(receiveValue: { newValue in
            self.enableBitDepthDetection = newValue
        })

        
    }
    
    deinit {
        changesCancellable?.cancel()
        defaultChangesCancellable?.cancel()
        timerCancellable?.cancel()
        enableBitDepthDetectionCancellable?.cancel()
        //timer.upstream.connect().cancel()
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
        if Defaults.shared.userPreferRendererEngine {
            return []
        }
        if Defaults.shared.userPreferPauseWhileSwitching {
            // TrackBoundarySwitcher owns local tracks (switching here would change the rate mid-track)
            // and has already asked Music; asking again from this timer competes with Music's controls.
            if TrackBoundarySwitcher.currentTrackKind != .notLocal {
                return []
            }
        }
        // A local file's own header is authoritative; recent log lines may still describe the previous track.
        else if Defaults.shared.userPreferLocalFileDetection, let localStats = LocalTrack.currentStats() {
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
        let defaultDevice = self.selectedOutputDevice ?? self.defaultOutputDevice
        
        if let first = allStats.first, defaultDevice?.nominalSampleRates != nil {
            let sampleRate = Float64(first.sampleRate)
            
            // previousSampleRate is in Hz like sampleRate (currentSampleRate is the menu's kHz)
            if self.currentTrack == self.previousTrack, let prevSampleRate = previousSampleRate, prevSampleRate > sampleRate {
                print("same track, prev sample rate is higher")
                return
            }
            
            if sampleRate == 48000 && !recursion {
                processQueue.asyncAfter(deadline: .now() + 1) {
                    self.switchLatestSampleRate(recursion: true)
                }
            }
            
            if let suitableFormat = self.suitableFormat(for: first, device: defaultDevice!) {
                // The track may have changed while the logs were read; if TrackBoundarySwitcher now
                // owns it, a stale rate applied here would land in the middle of its wait.
                if Defaults.shared.userPreferPauseWhileSwitching, TrackBoundarySwitcher.currentTrackKind != .notLocal {
                    return
                }
                if Defaults.shared.userPreferRendererEngine {
                    return
                }
                self.apply(suitableFormat, device: defaultDevice)
            }

//            if let nearest = nearest {
//                let nearestSampleRate = nearest.element
//                if nearestSampleRate != previousSampleRate {
//                    defaultDevice?.setNominalSampleRate(nearestSampleRate)
//                    self.updateSampleRate(nearestSampleRate)
//                    if let currentTrack = currentTrack {
//                        self.trackAndSample[currentTrack] = nearestSampleRate
//                    }
//                }
//            }
        }
        else if !recursion {
            processQueue.asyncAfter(deadline: .now() + 1) {
                self.switchLatestSampleRate(recursion: true)
            }
        }
        else {
//                print("cache \(self.trackAndSample)")
            if self.currentTrack == self.previousTrack {
                print("same track, ignore cache")
                return
            }
//            if let currentTrack = currentTrack, let cachedSampleRate = trackAndSample[currentTrack] {
//                print("using cached data")
//                if cachedSampleRate != previousSampleRate {
//                    defaultDevice?.setNominalSampleRate(cachedSampleRate)
//                    self.updateSampleRate(cachedSampleRate)
//                }
//            }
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
            preferMultiples: Defaults.shared.userPreferSampleRateMultiples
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
        if enableBitDepthDetection {
            self.setFormats(device: device, format: suitableFormat)
        }
        else if force || suitableFormat.mSampleRate != previousSampleRate { // bit depth disabled
            device?.setNominalSampleRate(suitableFormat.mSampleRate)
        }
        self.updateSampleRate(suitableFormat.mSampleRate, bitDepth: Int(suitableFormat.mBitsPerChannel))
        if let currentTrack = currentTrack {
            self.trackAndSample[currentTrack] = suitableFormat.mSampleRate
            self.trackAndBitDepth[currentTrack] = Int(suitableFormat.mBitsPerChannel)
        }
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
    
    func setFormats(device: AudioDevice?, format: AudioStreamBasicDescription?) {
        guard let device, let format else { return }
        guard let stream = preferredOutputStream(for: device) else { return }
        if let current = stream.physicalFormat, DACFormatPolicy.same(current, format) { return }
        stream.physicalFormat = format
    }
    
    func updateSampleRate(_ sampleRate: Float64, bitDepth: Int?) {
        self.previousSampleRate = sampleRate
        self.previousBitDepth = bitDepth
        DispatchQueue.main.async { [self] in
            let readableSampleRate = sampleRate / 1000
            self.currentSampleRate = readableSampleRate
            self.currentBitDepth = bitDepth
            
            let delegate = AppDelegate.instance
            
            if enableBitDepthDetection {
                if let bitDepth = bitDepth {
                    delegate?.statusItemTitle = String(format: "%.1f kHz / %d bit", readableSampleRate, bitDepth)
                } else {
                    delegate?.statusItemTitle = String(format: "%.1f kHz / ? bit", readableSampleRate)
                }
            } else {
                delegate?.statusItemTitle = String(format: "%.1f kHz", readableSampleRate)
            }
        }
        // With Exclusive Mode on the default output is its virtual device, and the engine runs
        // the script itself with the DAC's rate and bit depth (VirtualDeviceEngine.runUserScript).
        if !Defaults.shared.userPreferRendererEngine {
            self.runUserScript(sampleRate, bitDepth: bitDepth)
        }
    }
    
    func runUserScript(_ sampleRate: Float64, bitDepth: Int?) {
        guard let scriptPath = Defaults.shared.shellScriptPath else { return }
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
        self.previousTrack = self.currentTrack
        self.currentTrack = MediaTrack(trackInfo: newTrack)
        // Music also posts now-playing updates mid-track, e.g. when a station queues its next item.
        // By then the newest decoder log line can belong to that prefetched next track, so only a
        // real track change (and the timer it starts) triggers detection.
        guard self.previousTrack != self.currentTrack else { return }
        self.renewTimer()
        processQueue.async { [unowned self] in
            self.switchLatestSampleRate()
        }
    }
}
