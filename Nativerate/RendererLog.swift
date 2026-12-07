//
//  RendererLog.swift
//  Nativerate
//
//  Exclusive Mode rotating engine log: ~/Library/Logs/Nativerate-ExclusiveMode.log
//  Uses `MonotonicInstant` for elapsed "[seconds]" offsets (immune to NTP steps) and
//  wall-clock `Date` for the human-readable start/rotation header.
//

import Foundation

final class RendererLog {
    private static let maxLogBytes = 10 * 1024 * 1024 // 10 MiB runtime rotation cap
    private var handle: FileHandle?
    private var t0 = MonotonicInstant.now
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
        let one = logs.appendingPathComponent("Nativerate-ExclusiveMode.1.log")
        let two = logs.appendingPathComponent("Nativerate-ExclusiveMode.2.log")
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: two)
            try? fm.moveItem(at: one, to: two)
            try? fm.moveItem(at: url, to: one)
        }
        fm.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        bytesWritten = 0
        if resetClock { t0 = .now }
        let header = "[  0.000] log \(resetClock ? "started" : "rotated") \(Self.wallClock.string(from: Date())); \(appSummary); macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(LogExport.sysctl("hw.model"))\n"
        if let data = header.data(using: .utf8) {
            try? handle?.write(contentsOf: data)
            bytesWritten += data.count
        }
    }

    static let wallClock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS ZZZZZ"
        return f
    }()

    func write(_ s: String) {
        lock.lock()
        let elapsed = MonotonicInstant.now.timeIntervalSince(t0)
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
        lock.lock()
        try? handle?.close()
        handle = nil
        bytesWritten = 0
        lock.unlock()
    }
}
