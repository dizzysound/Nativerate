//
//  CMPlayerStats.swift
//  Nativerate
//
//  Created by Vincent Neo on 19/4/22.
//

import Foundation
import OSLog
import Sweep

struct CMPlayerStats {
    let sampleRate: Double // Hz
    let bitDepth: Int
    let date: Date
    let priority: Int
    /// For display: the source's real bit depth when the file says (nil when guessed), and whether
    /// it's lossy. bitDepth stays the value format matching uses.
    var sourceBits: Int? = nil
    var lossy = false
    /// Arrival number of the decoder line (MusicLogObserver); nil when the source cannot order lines.
    var lineOrder: UInt64? = nil
}

class CMPlayerParser {
    static func parseMusicConsoleLogs(_ entries: [SimpleConsole]) -> [CMPlayerStats] {
        let kTimeDifferenceAcceptance = 5.0 // seconds
        var lastDate: Date?
        var sampleRate: Double?
        var bitDepth: Int?
        
        var stats = [CMPlayerStats]()
        
        for entry in entries {
            // ignore useless log messages for faster switching
            if !entry.message.contains("audioCapabilities:") {
                continue
            }
            
            let date = entry.date
            let rawMessage = entry.message
            
            if let lastDate = lastDate, abs(date.timeIntervalSince(lastDate)) > kTimeDifferenceAcceptance {
                sampleRate = nil
                bitDepth = nil
            }
            
            if let subSampleRate = rawMessage.firstSubstring(between: "asbdSampleRate = ", and: " kHz") {
                let strSampleRate = String(subSampleRate).trimmingCharacters(in: .whitespacesAndNewlines)
                sampleRate = Double(strSampleRate)
            }
            
            if let subBitDepth = rawMessage.firstSubstring(between: "sdBitDepth = ", and: " bit") {
                let strBitDepth = String(subBitDepth).trimmingCharacters(in: .whitespacesAndNewlines)
                bitDepth = Int(strBitDepth)
            }
            else if rawMessage.contains("sdBitRate") { // lossy
                bitDepth = 24
            }
            
            if let sr = sampleRate, sr > 0, sr.isFinite,
               let bd = bitDepth, bd > 0 {
                let stat = CMPlayerStats(sampleRate: sr * 1000, bitDepth: bd, date: date, priority: 1)
                stats.append(stat)
                sampleRate = nil
                bitDepth = nil
                print("detected stat \(stat)")
                break
            }
            
            lastDate = date
            
        }
        return stats
    }
    
    static func parseCoreAudioConsoleLogs(_ entries: [SimpleConsole]) -> [CMPlayerStats] {
        let kTimeDifferenceAcceptance = 5.0 // seconds
        var lastDate: Date?
        var sampleRate: Double?
        var bitDepth: Int?
        var lossyFallback: CMPlayerStats?
        
        var stats = [CMPlayerStats]()
        
        for entry in entries {
            let date = entry.date
            let rawMessage = entry.message

            if let lastDate = lastDate, abs(date.timeIntervalSince(lastDate)) > kTimeDifferenceAcceptance {
                sampleRate = nil
                bitDepth = nil
                if lossyFallback != nil { break }
            }
            
            if rawMessage.contains("ACAppleLosslessDecoder.cpp") && rawMessage.contains("Input format:") {
                if let subSampleRate = rawMessage.firstSubstring(between: "ch, ", and: " Hz") {
                    let strSampleRate = String(subSampleRate).trimmingCharacters(in: .whitespacesAndNewlines)
                    sampleRate = Double(strSampleRate)
                }
                
                if let subBitDepth = rawMessage.firstSubstring(between: "from ", and: "-bit source") {
                    let strBitDepth = String(subBitDepth).trimmingCharacters(in: .whitespacesAndNewlines)
                    bitDepth = Int(strBitDepth)
                }
            }
            
            // Lossy playback decoder (AAC, MP3): no source depth in the line, 24 like the Music-log path.
            // Only a fallback: an ALAC line for the same track (within the time window) wins, since a
            // lossless stream also logs an AAC rendition line.
            if lossyFallback == nil, let lossyRate = DecoderInputFormat.lossyPlaybackRate(rawMessage), lossyRate > 0, lossyRate.isFinite {
                var stat = CMPlayerStats(sampleRate: lossyRate, bitDepth: 24, date: date, priority: 5)
                stat.lineOrder = entry.order
                stat.lossy = true
                lossyFallback = stat
            }

            if let sr = sampleRate, sr > 0, sr.isFinite,
               let bd = bitDepth, bd > 0 {
                var stat = CMPlayerStats(sampleRate: sr, bitDepth: bd, date: date, priority: 5)
                stat.lineOrder = entry.order
                stats.append(stat)
                sampleRate = nil
                bitDepth = nil
                print("detected stat \(stat)")
                break
            }
            
            lastDate = date
            
        }
        // Keep the lossy line as a second candidate behind the ALAC stat. The switcher drops a stale ALAC line
        // (one a switch already used), then the lossy line of the new track is still there. ALAC stays first.
        if let fallback = lossyFallback {
            print("detected stat \(fallback)")
            stats.append(fallback)
        }
        return stats
    }
    
    static func parseCoreMediaConsoleLogs(_ entries: [SimpleConsole]) -> [CMPlayerStats] {
        let kTimeDifferenceAcceptance = 5.0 // seconds
        var lastDate: Date?
        var sampleRate: Double?
        let bitDepth = 24 // Core Media don't provide bit depth, but I am keeping this for now, since it seems to be the first to deliver accurate bitrate data, fairly consistently.
        
        var stats = [CMPlayerStats]()
        
        for entry in entries {
            let date = entry.date
            let rawMessage = entry.message
            
            if let lastDate = lastDate, abs(date.timeIntervalSince(lastDate)) > kTimeDifferenceAcceptance {
                sampleRate = nil
            }
            
            if rawMessage.contains("Creating AudioQueue") {
                if let subSampleRate = rawMessage.firstSubstring(between: "sampleRate:", and: .end) {
                    let strSampleRate = String(subSampleRate).trimmingCharacters(in: .whitespacesAndNewlines)
                    sampleRate = Double(strSampleRate)
                }
            }
            
            if let sr = sampleRate, sr > 0, sr.isFinite, bitDepth > 0 {
                let stat = CMPlayerStats(sampleRate: sr, bitDepth: bitDepth, date: date, priority: 2)
                stats.append(stat)
                sampleRate = nil
                print("detected stat \(stat)")
                break
            }
            
            lastDate = date
            
        }
        return stats
    }
}
