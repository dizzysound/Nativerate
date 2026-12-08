//
//  MusicLogObserver.swift
//  Nativerate
//
//  Single shared unified-log observer for Music's Core Audio decoder (`Input format:`) and
//  Sound Check (`Sound Check o`) lines. Replaces duplicate `OSLogStore.local()` polling and
//  per-engine `/usr/bin/log stream` subprocesses with one bounded, properly reaped stream
//  featuring raw-byte line framing, EOF cleanup, and exponential backoff.
//

import Foundation

final class MusicLogObserver: @unchecked Sendable {
    static let shared = MusicLogObserver()

    static let predicate = "process == \"Music\" AND ((eventMessage CONTAINS \"Input format:\" AND NOT eventMessage CONTAINS \"Encoder.cpp\") OR eventMessage CONTAINS \"Sound Check o\")"
    private static let maxPartialBytes = 65_536
    private static let maxRecentEntries = 200
    private static let maxQuickDeaths = 5

    struct RecentEntry: Sendable {
        let monotonic: MonotonicInstant
        let wallClock: Date
        /// Arrival number: grows with every entry, unlike the wall clock, which can be set back.
        let sequence: UInt64
        let message: String
    }

    private struct Subscriber {
        let id: UUID
        let onLines: @Sendable (MonotonicInstant, [String]) -> Void
        let onNote: @Sendable (String) -> Void
    }

    private let lock = NSLock()
    private let spawnLock = NSLock() // serializes whole launches (publish, run, rollback)
    private var process: Process?
    private var pipe: Pipe?
    private var startedAt = MonotonicInstant.now
    private var lastLineAt: MonotonicInstant?
    private var quickDeaths = 0
    private var active = false
    private var retryPending = false // a backoff respawn is scheduled
    private var retryToken = 0 // identifies the scheduled retry; a timer from an older one does nothing
    private var outgoing: (process: Process, pipe: Pipe?)? // the stream being replaced while its replacement launches; stop() must reach it
    private var launching = 0 // starts that reserved a slot and have not finished run()
    private var stoppedForTermination = false
    private var subscribers: [Subscriber] = []
    private var recentEntries: [RecentEntry] = []
    private var nextSequence: UInt64 = 0

    private init() {}

    /// Ensures the shared `/usr/bin/log stream` process is running (used by standard mode and Exclusive Mode).
    func ensureStarted() {
        lock.lock()
        guard !stoppedForTermination else { lock.unlock(); return }
        let needsSpawn = Self.shouldSpawn(active: active, processRunning: process?.isRunning == true, retryPending: retryPending, quickDeaths: quickDeaths, launching: launching > 0)
        active = true
        if needsSpawn { launching += 1 }
        lock.unlock()
        if needsSpawn {
            spawnStream(reserved: true)
        }
    }

    /// Attaches a real-time subscriber (e.g. `VirtualDeviceEngine`) and starts the stream if not running.
    /// Returns a token to pass to `unsubscribe(_:)`.
    func subscribe(
        onLines: @escaping @Sendable (MonotonicInstant, [String]) -> Void,
        onNote: @escaping @Sendable (String) -> Void
    ) -> UUID {
        let id = UUID()
        lock.lock()
        subscribers.append(Subscriber(id: id, onLines: onLines, onNote: onNote))
        let shouldStart = !stoppedForTermination && Self.shouldSpawn(active: active, processRunning: process?.isRunning == true, retryPending: retryPending, quickDeaths: quickDeaths, launching: launching > 0)
        active = true
        if shouldStart { launching += 1 }
        lock.unlock()
        if shouldStart {
            spawnStream(reserved: true)
        }
        return id
    }

    func unsubscribe(_ id: UUID) {
        lock.lock()
        subscribers.removeAll { $0.id == id }
        lock.unlock()
    }

    /// Replaces the running `/usr/bin/log stream` (e.g. on idle step-aside or when no line arrived on take-back).
    func restart(reason: String) {
        lock.lock()
        guard !stoppedForTermination else { lock.unlock(); return }
        quickDeaths = 0
        retryPending = false
        active = true
        let subs = subscribers
        launching += 1
        lock.unlock()
        for s in subs { s.onNote("decoder log stream restarted: \(reason)") }
        spawnStream(reserved: true)
    }

    /// Stops and reaps the stream cleanly (called on app termination).
    func stop(forTermination: Bool = true) {
        lock.lock()
        active = false
        retryPending = false
        if forTermination { stoppedForTermination = true }
        let old = process; process = nil
        let oldPipe = pipe; pipe = nil
        let replaced = outgoing; outgoing = nil
        lock.unlock()
        terminateProcess(old, pipe: oldPipe)
        terminateProcess(replaced?.process, pipe: replaced?.pipe)
    }

    /// Returns recent entries captured within `maxAge` seconds (most recent first) for standard-mode detection.
    func recentEntries(within maxAge: TimeInterval = 10.0) -> [RecentEntry] {
        let cutoff = MonotonicInstant.now.addingTimeInterval(-maxAge)
        lock.lock()
        let matches = recentEntries.filter { $0.monotonic >= cutoff }
        lock.unlock()
        return matches.reversed()
    }

    /// Diagnostic summary matching the engine log format.
    func statusSummary() -> String {
        lock.lock()
        let running = process?.isRunning == true
        let started = startedAt
        let last = lastLineAt
        lock.unlock()
        let lastStr = last.map { "last line \(Int(MonotonicInstant.now.timeIntervalSince($0))) s ago" } ?? "no line yet this run"
        return "decoder log stream \(running ? "running, started \(Int(MonotonicInstant.now.timeIntervalSince(started))) s ago" : "NOT running"), \(lastStr)"
    }

    /// Whether `ensureStarted()`/`subscribe()` may spawn now. A scheduled backoff respawn and the
    /// `maxQuickDeaths` circuit breaker both hold it off; only `restart(reason:)` clears them.
    static func shouldSpawn(active: Bool, processRunning: Bool, retryPending: Bool, quickDeaths: Int, launching: Bool = false) -> Bool {
        if retryPending || launching || quickDeaths > maxQuickDeaths { return false }
        return !active || !processRunning
    }

    /// Computes exponential backoff delay (1 s, 2 s, 4 s, 8 s, 16 s, capped at 30 s) for consecutive quick exits.
    static func backoffDelay(quickDeaths: Int, livedSeconds: TimeInterval) -> TimeInterval {
        guard livedSeconds < 30 else { return 1.0 }
        let exponent = max(0, min(quickDeaths - 1, 5))
        return min(30.0, pow(2.0, Double(exponent)))
    }

    /// Reads what is available (at most `maxPartialBytes`) with read(2) on a descriptor.
    /// The legacy `availableData` (and `fileDescriptor`) raise an Objective-C exception (SIGABRT)
    /// on a closed handle, and `read(upToCount:)` blocks until the full count or EOF.
    /// Returns nil on a read error such as EBADF, empty Data at EOF.
    static func readChunk(fd: Int32) -> Data? {
        var buf = [UInt8](repeating: 0, count: maxPartialBytes)
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n < 0 { return nil }
        return Data(buf[0..<n])
    }

    // MARK: - Process lifecycle

    /// `reserved`: the caller already counted this start in `launching` under the same lock as its
    /// gate check, so no second start can pass the gate while this one is being published.
    private func spawnStream(reserved: Bool = false) {
        // One launch at a time: a concurrent launch can then never see another's half-done state,
        // so a rollback restores exactly the stream it replaced.
        spawnLock.lock()
        defer { spawnLock.unlock() }
        lock.lock()
        if !reserved { launching += 1 }
        let canRun = active && !stoppedForTermination
        if !canRun { launching -= 1 }
        lock.unlock()
        guard canRun else { return }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--style", "compact", "--predicate", Self.predicate]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice

        var partial = Data() // touched only on this pipe's serial readability handler
        // Read through the raw descriptor, captured before any close can happen. The handler keeps
        // `out` alive for the whole read, so the descriptor cannot be closed (and its number reused)
        // under an in-flight callback. Clearing `readabilityHandler` drops this reference.
        let readFD = out.fileHandleForReading.fileDescriptor
        out.fileHandleForReading.readabilityHandler = { [weak self, out] h in
            guard let chunk = withExtendedLifetime(out, { Self.readChunk(fd: readFD) }), !chunk.isEmpty else {
                h.readabilityHandler = nil
                return
            }
            guard let self else {
                h.readabilityHandler = nil
                return
            }
            partial.append(chunk)
            if partial.count > Self.maxPartialBytes {
                partial.removeAll(keepingCapacity: false)
                return
            }
            var lines: [String] = []
            while let nl = partial.firstIndex(of: 0x0A) {
                lines.append(String(decoding: partial[partial.startIndex..<nl], as: UTF8.self))
                partial.removeSubrange(partial.startIndex...nl)
            }
            guard !lines.isEmpty else { return }
            self.deliver(lines: lines)
        }

        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.lock.lock()
            let current = self.process === proc && self.active && !self.stoppedForTermination
            let lived = MonotonicInstant.now.timeIntervalSince(self.startedAt)
            if current {
                self.quickDeaths = lived < 30 ? self.quickDeaths + 1 : 0
            }
            let deaths = self.quickDeaths
            let giveUp = deaths > Self.maxQuickDeaths
            if current && !giveUp { self.retryPending = true; self.retryToken += 1 }
            let token = self.retryToken
            let subs = self.subscribers
            self.lock.unlock()

            guard current else { return }
            let note = giveUp
                ? "decoder log stream keeps ending quickly (status \(proc.terminationStatus)); not starting it again until the next step-aside or a take-back without a decoder line of its own"
                : "decoder log stream ended (status \(proc.terminationStatus), after \(Int(lived)) s); starting it again"
            for s in subs { s.onNote(note) }
            guard !giveUp else { return }

            self.scheduleRetry(after: Self.backoffDelay(quickDeaths: deaths, livedSeconds: lived), owner: proc, token: token)
        }

        // Publish before run(): a child that exits at once is then current in its termination
        // handler, and the publish clears any retry left by the previous process.
        lock.lock()
        let old = process
        let oldPipe = pipe
        process = p
        pipe = out
        let oldStartedAt = startedAt
        if let old { outgoing = (old, oldPipe) }
        startedAt = .now
        retryPending = false
        lock.unlock()
        // The old stream is stopped only after the new one has launched (below), so a failed
        // launch leaves a working stream in place. Its termination handler ignores it now
        // because it is no longer current.

        var runError: Error?
        do {
            try p.run()
        } catch {
            runError = error
        }
        try? out.fileHandleForWriting.close()

        lock.lock()
        launching -= 1
        // A stop() during the launch already took and ended the outgoing stream.
        let outgoingTaken = old != nil && outgoing == nil
        outgoing = nil
        let stillCurrent = process === p
        let subs = subscribers
        var kept: Process?
        var retryDelay: TimeInterval?
        var retryTok = 0
        if runError != nil, stillCurrent {
            if let old, !outgoingTaken, old.isRunning {
                // Launch failed: put the working stream back.
                process = old
                pipe = oldPipe
                startedAt = oldStartedAt
                kept = old
            } else {
                // Nothing left running (the old stream may have ended while this launch was in
                // flight, and its handler skipped the retry): treat as a quick death and retry.
                process = nil
                pipe = nil
                quickDeaths += 1
                if active, !stoppedForTermination, quickDeaths <= Self.maxQuickDeaths {
                    retryPending = true
                    retryToken += 1
                    retryDelay = Self.backoffDelay(quickDeaths: quickDeaths, livedSeconds: 0)
                    retryTok = retryToken
                }
            }
        }
        let stale = !stillCurrent || !active || stoppedForTermination
        lock.unlock()

        // stop() that took the outgoing stream owns its teardown; do not tear it down twice.
        if kept == nil, !outgoingTaken { terminateProcess(old, pipe: oldPipe) }
        if let runError {
            out.fileHandleForReading.readabilityHandler = nil
            for s in subs { s.onNote("could not start the decoder log stream: \(runError)") }
            if let retryDelay { scheduleRetry(after: retryDelay, owner: nil, token: retryTok) }
            return
        }
        // If stop() took the new stream (stillCurrent is false) it ends it; only a stream still
        // published here is ours to end.
        if stale, stillCurrent { terminateProcess(p, pipe: out) }
    }

    /// Starts the stream again after `delay` if `owner` is still the current process (nil: none)
    /// and nothing else has taken the retry. The caller has set `retryPending`.
    private func scheduleRetry(after delay: TimeInterval, owner: Process?, token: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            // Consume the retry and reserve the launch under one lock hold, so a poll cannot
            // start a replacement in between and this timer cannot start a second one.
            self.lock.lock()
            let still = self.process === owner && self.retryPending && self.retryToken == token && self.active && !self.stoppedForTermination
            if still {
                self.retryPending = false
                self.launching += 1
            }
            self.lock.unlock()
            if still { self.spawnStream(reserved: true) }
        }
    }

    private func deliver(lines: [String]) {
        let now = MonotonicInstant.now
        let wall = Date()
        lock.lock()
        lastLineAt = now
        for line in lines where line.contains("Input format:") {
            nextSequence += 1
            recentEntries.append(RecentEntry(monotonic: now, wallClock: wall, sequence: nextSequence, message: line))
        }
        if recentEntries.count > Self.maxRecentEntries {
            recentEntries.removeFirst(recentEntries.count - Self.maxRecentEntries)
        }
        let subs = subscribers
        lock.unlock()

        for s in subs {
            s.onLines(now, lines)
        }
    }

    private func terminateProcess(_ proc: Process?, pipe: Pipe?) {
        // No explicit close of the read end: an in-flight readabilityHandler may still read it
        // (#145). Dropping the Pipe closes it once that callback has returned.
        pipe?.fileHandleForReading.readabilityHandler = nil
        proc?.terminationHandler = nil
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}
