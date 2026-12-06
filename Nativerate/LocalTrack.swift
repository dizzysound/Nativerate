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

    // Returns "" unless the current track is a local file with a location on disk.
    // Apple Music tracks (streamed or downloaded) are left to the log-based detection.
    private static let locationScript = """
    tell application "Music"
        if player state is stopped then return ""
        set t to current track
        if class of t is not file track then return ""
        try
            if cloud status of t is subscription then return ""
        end try
        set loc to location of t
    end tell
    if loc is missing value then return ""
    return POSIX path of loc
    """

    private static let sampleRateScript = "tell application \"Music\" to get sample rate of current track"

    static var isMusicRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty
    }

    enum Lookup {
        case local(CMPlayerStats)
        case notLocal
        case unknown // Music errored, e.g. "Can't get current track" mid track change
    }

    /// `attempts` > 1 retries while Music errors.
    static func lookupCurrent(attempts: Int = 1) -> Lookup {
        // "tell application" would launch Music if it isn't running
        guard isMusicRunning else { return .notLocal }
        var path = runScript(locationScript)
        for _ in 1..<max(attempts, 1) where path == nil {
            Thread.sleep(forTimeInterval: 0.1)
            path = runScript(locationScript)
        }
        guard let path else { return .unknown }
        guard !path.isEmpty else { return .notLocal }

        if let stats = readFormat(url: URL(fileURLWithPath: path)) {
            print("[LocalTrack] \(path) -> \(stats)")
            return .local(stats)
        }

        // file unreadable (e.g. privacy-protected folder); fall back to Music's metadata
        if let output = runScript(sampleRateScript), let sampleRate = Double(output), sampleRate > 0, sampleRate.isFinite {
            print("[LocalTrack] \(path) -> AppleScript sample rate \(sampleRate)")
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

    /// nil on error; "" when the script succeeded without returning text (e.g. "pause").
    static func runScript(_ source: String) -> String? {
        let output: String
        switch OsascriptRunner.run(source, timeout: 10) {
        case .output(let text):
            output = text
        case .failed(let message):
            print("[APPLESCRIPT] - \(message)")
            return nil
        case .timedOut:
            print("[APPLESCRIPT] - timed out")
            return nil
        }
        return output == "missing value" ? nil : output
    }
}
