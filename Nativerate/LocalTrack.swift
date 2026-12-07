//
//  LocalTrack.swift
//  Nativerate
//
//  Local (non-streaming) track detection. Asks Music for the current track's file,
//  then reads the sample rate and bit depth from the file itself.
//
//  Discussion #74 removed this because Music used to resample local files to the device
//  rate captured at launch. That no longer reproduces on macOS 26.6.2; see
//  local-file-resampling/log.md in the private Nativerate-research repo.
//

import AVFoundation
import AppKit
import AudioToolbox

enum LocalTrack {

    static var isMusicRunning: Bool {
        MusicAppleEvents.isMusicRunning
    }

    enum Lookup {
        case local(CMPlayerStats)
        case notLocal
        case unknown // Music errored, e.g. mid track change
    }

    /// Queries Music via direct timed AppleEvents for the current local file's POSIX path.
    /// Returns `""` when stopped or non-local (subscription/stream/no location), or `nil` when Music did not respond.
    private static func queryLocalPath() -> String? {
        guard let state = MusicAppleEvents.playerState() else { return nil }
        if state == "stopped" { return "" }
        guard let trackClass = MusicAppleEvents.currentTrackClass() else { return nil }
        guard trackClass == MusicAppleEvents.classFileTrack else { return "" }
        if MusicAppleEvents.currentTrackCloudStatus() == "subscription" { return "" }
        return MusicAppleEvents.currentTrackLocationPath() ?? ""
    }

    /// `attempts` > 1 retries while Music errors.
    static func lookupCurrent(attempts: Int = 1) -> Lookup {
        // Never launch Music if it isn't running
        guard isMusicRunning else { return .notLocal }
        var path = queryLocalPath()
        for _ in 1..<max(attempts, 1) where path == nil {
            Thread.sleep(forTimeInterval: 0.1)
            path = queryLocalPath()
        }
        guard let path else { return .unknown }
        guard !path.isEmpty else { return .notLocal }

        if let stats = readFormat(url: URL(fileURLWithPath: path)) {
            print("[LocalTrack] \(path) -> \(stats)")
            return .local(stats)
        }

        // file unreadable (e.g. privacy-protected folder); fall back to Music's metadata
        if let sampleRate = MusicAppleEvents.currentTrackSampleRate(), sampleRate > 0, sampleRate.isFinite {
            print("[LocalTrack] \(path) -> AppleEvent sample rate \(sampleRate)")
            return .local(CMPlayerStats(sampleRate: sampleRate, bitDepth: 24, date: Date(), priority: 100))
        }
        return .notLocal
    }

    static func currentStats(attempts: Int = 1) -> CMPlayerStats? {
        if case .local(let stats) = lookupCurrent(attempts: attempts) {
            return stats
        }
        return nil
    }

    static func readFormat(url: URL) -> CMPlayerStats? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let asbd = file.fileFormat.streamDescription.pointee
        return stats(for: asbd)
    }

    static func stats(for asbd: AudioStreamBasicDescription, date: Date = Date()) -> CMPlayerStats? {
        guard asbd.mSampleRate > 0, asbd.mSampleRate.isFinite else { return nil }
        let pcm = asbd.mFormatID == kAudioFormatLinearPCM && asbd.mBitsPerChannel > 0
        let lossless = asbd.mFormatID == kAudioFormatAppleLossless || asbd.mFormatID == kAudioFormatFLAC
        let knownSource = knownSourceBits(of: asbd)
        let depth = knownSource ?? 24 // preserve full precision for unflagged lossless and float-decoded lossy tracks
        return CMPlayerStats(sampleRate: asbd.mSampleRate, bitDepth: depth, date: date, priority: 100,
                             sourceBits: knownSource, lossy: !pcm && !lossless)
    }

    static func knownSourceBits(of asbd: AudioStreamBasicDescription) -> Int? {
        if asbd.mFormatID == kAudioFormatLinearPCM && asbd.mBitsPerChannel > 0 { // PCM: WAV, AIFF, CAF
            return Int(asbd.mBitsPerChannel)
        }
        // lossless codecs store the source bit depth in the format flags
        if asbd.mFormatID == kAudioFormatAppleLossless || asbd.mFormatID == kAudioFormatFLAC {
            switch asbd.mFormatFlags {
            case kAppleLosslessFormatFlag_16BitSourceData: return 16
            case kAppleLosslessFormatFlag_20BitSourceData: return 20
            case kAppleLosslessFormatFlag_24BitSourceData: return 24
            case kAppleLosslessFormatFlag_32BitSourceData: return 32
            default: return nil
            }
        }
        return nil
    }

    static func bitDepth(of asbd: AudioStreamBasicDescription) -> Int {
        knownSourceBits(of: asbd) ?? 24
    }
}
