//
//  Console.swift
//  Nativerate
//
//  Created by Vincent Neo on 19/4/22.
//
// https://developer.apple.com/forums/thread/677068

import OSLog
import Cocoa

struct SimpleConsole {
    let date: Date
    let message: String
    /// Arrival number from MusicLogObserver; nil for lines from the OSLogStore fallback.
    var order: UInt64? = nil
}

enum EntryType: String {
    case music = "com.apple.Music"
    case coreAudio = "com.apple.coreaudio"
    case coreMedia = "com.apple.coremedia"
    
    var predicate: NSPredicate {
        switch self {
        case .coreAudio:
            return NSPredicate(
                format: "(subsystem == %@) AND (process == %@) AND (composedMessage CONTAINS %@) AND (composedMessage CONTAINS %@) AND NOT (composedMessage CONTAINS %@)",
                argumentArray: [rawValue, "Music", "Decoder.cpp", "Input format:", "Encoder.cpp"]
            )
        case .music:
            return NSPredicate(
                format: "(subsystem == %@) AND (process == %@) AND (composedMessage CONTAINS %@)",
                argumentArray: [rawValue, "Music", "audioCapabilities:"]
            )
        case .coreMedia:
            return NSPredicate(
                format: "(subsystem == %@) AND (process == %@) AND (composedMessage CONTAINS %@)",
                argumentArray: [rawValue, "Music", "Creating AudioQueue"]
            )
        }
    }
}

class Console {
    private static let storeLock = NSLock()
    private static var cachedStore: OSLogStore?

    private static func logStore() throws -> OSLogStore {
        storeLock.lock(); defer { storeLock.unlock() }
        if let existing = cachedStore { return existing }
        let created = try OSLogStore.local()
        cachedStore = created
        return created
    }

    static func getRecentEntries(type: EntryType) throws -> [SimpleConsole] {
        // Prefer the single shared `/usr/bin/log stream` observer for Core Audio decoder lines so
        // standard mode and Exclusive Mode never duplicate `OSLogStore.local()` polling alongside `log stream`.
        if type == .coreAudio {
            MusicLogObserver.shared.ensureStarted()
            let streamed = MusicLogObserver.shared.recentEntries(within: 10.0)
                .filter { ($0.message.contains("ACAppleLosslessDecoder.cpp") && $0.message.contains("Input format:")) || DecoderInputFormat.lossyPlaybackRate($0.message) != nil }
                .map { SimpleConsole(date: $0.wallClock, message: $0.message, order: $0.sequence) }
            if !streamed.isEmpty {
                return streamed
            }
        }
        var messages = [SimpleConsole]()
        let store: OSLogStore
        do {
            store = try logStore()
        } catch {
            storeLock.lock(); cachedStore = nil; storeLock.unlock()
            throw error
        }
        let duration = store.position(timeIntervalSinceEnd: -5.0)
        let entries: AnySequence<OSLogEntry>
        do {
            entries = try store.getEntries(with: [], at: duration, matching: type.predicate)
        } catch {
            storeLock.lock(); cachedStore = nil; storeLock.unlock()
            throw error
        }
        for entry in entries {
            messages.append(SimpleConsole(date: entry.date, message: entry.composedMessage))
        }
        return messages.reversed()
    }
}
