import Foundation

/// Runs AppleScript in a separate `osascript` process. NSAppleScript is main-thread-only, and in-process
/// execution from a background queue crashed (EXC_BAD_ACCESS in TUASVector::_AddElement); a child process
/// is safe from any thread, can't corrupt this process, and a hung target app costs a timeout, not the UI.
enum OsascriptRunner {
    enum Outcome: Hashable {
        case output(String)
        case failed(String)
        case timedOut
    }

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    private static let activeLock = NSLock()
    private static var activeProcesses: [ObjectIdentifier: Process] = [:]

    private static func register(_ process: Process) {
        activeLock.lock()
        activeProcesses[ObjectIdentifier(process)] = process
        activeLock.unlock()
    }

    private static func unregister(_ process: Process) {
        activeLock.lock()
        activeProcesses.removeValue(forKey: ObjectIdentifier(process))
        activeLock.unlock()
    }

    /// Terminates all currently running `osascript` child processes (called during app termination).
    static func terminateAllActive() {
        activeLock.lock()
        let procs = Array(activeProcesses.values)
        activeLock.unlock()
        for p in procs {
            if p.isRunning { p.terminate() }
        }
        let deadline = MonotonicInstant.now.addingTimeInterval(0.5)
        while MonotonicInstant.now < deadline && procs.contains(where: { $0.isRunning }) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        for p in procs where p.isRunning {
            let pid = p.processIdentifier
            if pid > 0 { kill(pid, SIGKILL) }
        }
    }

    static func run(_ source: String, arguments: [String] = [], timeout: TimeInterval) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        if arguments.isEmpty {
            process.arguments = ["-e", source]
        } else {
            process.arguments = ["-e", source, "--"] + arguments
        }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            try? out.fileHandleForReading.close()
            try? out.fileHandleForWriting.close()
            try? err.fileHandleForReading.close()
            try? err.fileHandleForWriting.close()
            return .failed("osascript failed to start: \(error)")
        }
        register(process)
        defer { unregister(process) }

        // Close parent's copy of write ends so EOF is seen promptly if the child exits.
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()

        // Drain both pipes while the child runs, using throwing readToEnd() (never ObjC-throwing readDataToEndOfFile).
        let outBox = DataBox(), errBox = DataBox()
        let drained = DispatchGroup()
        for (pipe, box) in [(out, outBox), (err, errBox)] {
            drained.enter()
            DispatchQueue.global(qos: .utility).async {
                defer {
                    try? pipe.fileHandleForReading.close()
                    drained.leave()
                }
                if let data = try? pipe.fileHandleForReading.readToEnd() {
                    box.data = data
                }
            }
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 2) == .timedOut {
                let pid = process.processIdentifier
                if process.isRunning && pid > 0 { kill(pid, SIGKILL) }
                _ = exited.wait(timeout: .now() + 0.5)
            }
            // Bound pipe-drain wait so an uninterruptible child or inherited FD never hangs forever.
            if drained.wait(timeout: .now() + 1) == .timedOut {
                try? out.fileHandleForReading.close()
                try? err.fileHandleForReading.close()
            }
            return .timedOut
        }
        if drained.wait(timeout: .now() + 2) == .timedOut {
            try? out.fileHandleForReading.close()
            try? err.fileHandleForReading.close()
        }
        // osascript appends one line terminator to the result; keep any other edge whitespace (file paths).
        var stdout = String(decoding: outBox.data, as: UTF8.self)
        if stdout.hasSuffix("\n") { stdout.removeLast() }
        let stderr = String(decoding: errBox.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 ? .output(stdout) : .failed(stderr.isEmpty ? "exit \(process.terminationStatus)" : stderr)
    }
}
