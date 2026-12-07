//
//  LogExport.swift
//  Nativerate
//
//  About Nativerate > Export logs…: one zip with what the Exclusive Mode benches (MT 48, DragonFly Black) needed
//  to find a fault: the engine logs, every output device's formats, hog owner, running state and
//  volume, the app's and Music's settings, the plug-in version, filtered unified-log extracts (this
//  process's HAL client IO context: pause/resume, start, "IO is still disabled"; coreaudiod's config
//  changes, starts, stops and errors; Music's decoder lines and output selection; USB audio kernel
//  lines), sleep/wake history and recent crash reports.
//

import AppKit
import CoreAudio
import Foundation

final class LogExport: ObservableObject {
    static let shared = LogExport()
    @Published private(set) var busy = false
    private var panelOpen = false

    /// Hours of unified log to search (the coffee failure needed 40 min of context; the overnight
    /// clock problem, hours).
    static let hours = 4

    func export() {
        guard !busy, !panelOpen else { return }
        panelOpen = true
        defer { panelOpen = false }
        let stamp = Self.fileStamp.string(from: Date())
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Nativerate-Logs-\(stamp).zip"
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.message = "The zip holds the engine logs, audio device details, settings, and the last \(Self.hours) hours of audio-related system log. Track names appear in it."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        export(to: dest, stamp: stamp) { error in
            if let error {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Export logs failed"
                alert.informativeText = "\(error)"
                alert.runModal()
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            }
        }
    }

    /// Main thread. `done` runs on the main thread with nil or the failure.
    func export(to dest: URL, stamp: String = fileStamp.string(from: Date()), done: @escaping (Error?) -> Void) {
        guard !busy else { done(NSError(domain: "LogExport", code: 2, userInfo: [NSLocalizedDescriptionKey: "an export is already running"])); return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Self.build(to: dest, stamp: stamp) }
            DispatchQueue.main.async {
                self.busy = false
                if case .failure(let error) = result { done(error) } else { done(nil) }
            }
        }
    }

    static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    private static let maxUnifiedLogBytes = 25 * 1024 * 1024
    private static let maxCommandOutputBytes = 8 * 1024 * 1024

    private static func build(to dest: URL, stamp: String) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Nativerate-Logs-\(stamp)-\(UUID().uuidString.prefix(8))")
        try? fm.removeItem(at: root)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func write(_ name: String, _ text: String) throws {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        // Stream unified-log queries directly to staging files, capped at 2 concurrent jobs and 25 MiB each.
        let me = ProcessInfo.processInfo.processName
        let queries: [(String, String)] = [
            ("unified-hal-client.log", "process == \"\(me)\" AND (eventMessage CONTAINS \"PauseIO\" OR eventMessage CONTAINS \"ResumeIO\" OR eventMessage CONTAINS \"IOThread\" OR eventMessage CONTAINS \"StartAndWait\" OR eventMessage CONTAINS \"StartIO\" OR eventMessage CONTAINS \"StopIO\" OR eventMessage CONTAINS \"IOWorkLoop\" OR eventMessage CONTAINS \"setPlayState\" OR eventMessage CONTAINS \"HALDefaultDevice\" OR messageType == error OR messageType == fault)"),
            ("unified-coreaudiod.log", "process == \"coreaudiod\" AND (eventMessage CONTAINS \"RequestConfigChange\" OR eventMessage CONTAINS \"StartIO\" OR eventMessage CONTAINS \"StopIO\" OR eventMessage CONTAINS \"IO Stopped\" OR eventMessage CONTAINS \"IOWorkLoop\" OR eventMessage CONTAINS[c] \"hog\" OR eventMessage CONTAINS[c] \"overload\" OR eventMessage CONTAINS \"SetDefaultDevice\" OR eventMessage CONTAINS \"_Deactivate\" OR eventMessage CONTAINS \"Activate: activating\" OR messageType == error OR messageType == fault)"),
            ("unified-music.log", "process == \"Music\" AND (eventMessage CONTAINS \"Input format:\" OR eventMessage CONTAINS \"ACAppleLosslessDecoder\" OR eventMessage CONTAINS \"SelectDevice\" OR eventMessage CONTAINS \"play> mpc> cmd>\" OR eventMessage CONTAINS \"setAudioOutputContext\")"),
            ("unified-audio-errors.log", "(process == \"coreaudiod\" OR process == \"kernel\" OR subsystem BEGINSWITH \"com.apple.coreaudio\" OR subsystem BEGINSWITH \"com.apple.audio\") AND (messageType == error OR messageType == fault)"),
        ]
        let group = DispatchGroup()
        let concurrencyLimit = DispatchSemaphore(value: 2)
        for (name, predicate) in queries {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                concurrencyLimit.wait()
                defer { concurrencyLimit.signal(); group.leave() }
                let fileURL = root.appendingPathComponent(name)
                runToFile("/usr/bin/log", ["show", "--last", "\(hours)h", "--info", "--style", "compact", "--predicate", predicate], to: fileURL, timeout: 180, maxBytes: maxUnifiedLogBytes)
            }
        }

        try write("README.txt", readme())
        try write("audio-devices.txt", AudioSnapshot.text())
        try write("settings.txt", settings())
        try write("system.txt", system())

        let logs = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        for f in (try? fm.contentsOfDirectory(atPath: logs.path)) ?? [] where f.hasPrefix("Nativerate-") && f.hasSuffix(".log") {
            try? fm.copyItem(at: logs.appendingPathComponent(f), to: root.appendingPathComponent(f))
        }
        // Collect crash reports from both user and system DiagnosticReports (_coreaudiod crashes live in /Library/Logs/DiagnosticReports).
        let reportDirs = [
            logs.appendingPathComponent("DiagnosticReports"),
            URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")
        ]
        let recent = reportDirs.flatMap { dir in
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
        }
            .filter { $0.lastPathComponent.hasPrefix("Nativerate") || $0.lastPathComponent.hasPrefix("coreaudiod") }
            .compactMap { u -> (URL, Date)? in (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { (u, $0) } }
            .filter { Date().timeIntervalSince($0.1) < 14 * 86400 }
            .sorted { $0.1 > $1.1 }.prefix(10)
        if !recent.isEmpty {
            let dir = root.appendingPathComponent("DiagnosticReports")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for (u, _) in recent {
                let destURL = dir.appendingPathComponent(u.lastPathComponent)
                if !fm.fileExists(atPath: destURL.path) {
                    try? fm.copyItem(at: u, to: destURL)
                }
            }
        }

        group.wait()

        // Stage the zip to a temporary file and atomically replace `dest` only after `ditto` succeeds.
        let tempZip = dest.deletingLastPathComponent().appendingPathComponent(".Nativerate-Logs-\(UUID().uuidString).zip")
        defer { try? fm.removeItem(at: tempZip) }
        let (zipStatus, zipOut) = runWithStatus("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", root.path, tempZip.path], timeout: 120)
        guard zipStatus == 0, fm.fileExists(atPath: tempZip.path) else {
            throw NSError(domain: "LogExport", code: 1, userInfo: [NSLocalizedDescriptionKey: "ditto (exit \(zipStatus)): \(zipOut)"])
        }
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: tempZip)
        } else {
            try fm.moveItem(at: tempZip, to: dest)
        }
    }

    private static func readme() -> String {
        """
        Nativerate log export, \(RendererLog.wallClock.string(from: Date()))
        \(appSummary)
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(sysctl("hw.model")), up \(Int(ProcessInfo.processInfo.systemUptime / 60)) min

        Files
          Nativerate-ExclusiveMode.log     engine log of the current (or last) run; seconds since the
                                                 engine started, wall clock in the first line and every 30 s
          Nativerate-ExclusiveMode.1/.2.log  the two runs before it (a relaunch starts a new run)
          audio-devices.txt                      every device: default flags, rates, hog owner, running,
                                                 stream formats (physical, virtual, available), volume, latency
          settings.txt                           this app's settings, Music's settings and state, the plug-in
          system.txt                             processes, sleep/wake history
          unified-*.log                          the last \(hours) h of the system log, filtered: this process's
                                                 HAL client (IO context pause/resume, start), coreaudiod (config
                                                 changes, starts, stops, errors), Music (decoder formats, output
                                                 device), audio errors and faults from any process
          DiagnosticReports/                     crash reports of this app or coreaudiod from the last 14 days
        """
    }

    private static func settings() -> String {
        var s = "== \(Bundle.main.bundleIdentifier ?? "?") settings\n"
        let domain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        for k in domain.keys.sorted() {
            if let v = domain[k] { s += "\(k) = \(v)\n" }
        }
        s += "\n== Music settings (preferences)\n"
        let app = "com.apple.Music" as CFString
        CFPreferencesAppSynchronize(app)
        for k in ["TransitionsEnabled", "optimizeSongVolume", "losslessEnabled", "losslessAudioQualityStreaming", "losslessAudioQualityDownload", "dolbyAtmosEnabled"] {
            s += "\(k) = \(CFPreferencesCopyAppValue(k as CFString, app).map { "\($0)" } ?? "(unset)")\n"
        }
        s += "\n== Music state\n"
        s += run("/usr/bin/osascript", ["-e", """
            if application "Music" is running then
              tell application "Music"
                set out to "player state: " & (player state as text) & linefeed & "sound volume: " & sound volume & linefeed & "EQ enabled: " & (EQ enabled as text) & linefeed & "shuffle: " & (shuffle enabled as text)
                try
                  set out to out & linefeed & "current track: " & name of current track & " / " & artist of current track & ", " & (sample rate of current track as text) & " Hz, " & (bit rate of current track as text) & " kbps, kind " & kind of current track & linefeed & "position: " & (player position as text)
                end try
                return out
              end tell
            else
              return "Music is not running"
            end if
            """], timeout: 15)
        s += "\n== Virtual output plug-in\n\(VirtualOutputPlugin.installPath): "
        let installed = VirtualOutputPlugin.version(of: URL(fileURLWithPath: VirtualOutputPlugin.installPath))
        s += installed.map { "\($0.short) (\($0.build))\n" } ?? "not installed\n"
        let bundled = VirtualOutputPlugin.shared.bundledURL.flatMap { VirtualOutputPlugin.version(of: $0) }
        s += "bundled with this app: " + (bundled.map { "\($0.short) (\($0.build))" } ?? "none") + "\n"
        s += run("/bin/ls", ["-l", "/Library/Audio/Plug-Ins/HAL"], timeout: 10)
        return s
    }

    private static func system() -> String {
        var s = "== processes\n"
        s += run("/bin/ps", ["-axo", "pid,etime,%cpu,rss,command"], timeout: 10)
            .split(separator: "\n").filter { $0.contains("PID") || $0.contains("Nativerate") || $0.contains("run.pl") || $0.contains("Music.app") || $0.contains("coreaudiod") }
            .joined(separator: "\n")
        s += "\n\n== sleep and wake (pmset -g log, last 100)\n"
        // the event type is the column after the time zone; "Wake Lock" assertions aren't wakes
        let events = run("/usr/bin/pmset", ["-g", "log"], timeout: 60)
            .split(separator: "\n").filter { line in
                let f = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
                return f.count > 3 && ["Sleep", "Wake", "DarkWake"].contains(f[3].trimmingCharacters(in: .whitespaces))
            }.suffix(100)
        s += events.isEmpty ? "(none in pmset's log)" : events.joined(separator: "\n")
        return s + "\n"
    }

    /// Streams a tool's combined stdout+stderr directly to `fileURL`, enforcing a byte cap, bounded timeout,
    /// `SIGTERM -> 2 s -> SIGKILL` escalation, and clean process reaping.
    @discardableResult
    private static func runToFile(_ exe: String, _ args: [String], to fileURL: URL, timeout: TimeInterval, maxBytes: Int) -> Int32 {
        let fm = FileManager.default
        fm.createFile(atPath: fileURL.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: fileURL) else { return -1 }
        defer { try? fh.close() }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do {
            try p.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            let msg = "(\(exe) failed to start: \(error))\n"
            try? fh.write(contentsOf: Data(msg.utf8))
            return -1
        }
        try? pipe.fileHandleForWriting.close()

        let drained = DispatchGroup()
        let truncatedLock = NSLock()
        var wasTruncated = false
        drained.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? pipe.fileHandleForReading.close()
                drained.leave()
            }
            let r = pipe.fileHandleForReading
            var written = 0
            while true {
                guard let chunk = try? r.read(upToCount: 65536), !chunk.isEmpty else { break }
                if written < maxBytes {
                    let take = min(chunk.count, maxBytes - written)
                    try? fh.write(contentsOf: chunk.prefix(take))
                    written += take
                    if take < chunk.count {
                        truncatedLock.lock(); wasTruncated = true; truncatedLock.unlock()
                    }
                } else {
                    truncatedLock.lock(); wasTruncated = true; truncatedLock.unlock()
                }
            }
        }

        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            if p.isRunning { p.terminate() }
            if exited.wait(timeout: .now() + 2) == .timedOut {
                let pid = p.processIdentifier
                if p.isRunning && pid > 0 { kill(pid, SIGKILL) }
                _ = exited.wait(timeout: .now() + 1)
            }
        }
        if !p.isRunning { p.waitUntilExit() }
        if drained.wait(timeout: .now() + 2) == .timedOut {
            try? pipe.fileHandleForReading.close()
        }
        truncatedLock.lock(); let trunc = wasTruncated; truncatedLock.unlock()
        if trunc { try? fh.write(contentsOf: Data("\n(truncated at \(maxBytes / (1024 * 1024)) MiB)\n".utf8)) }
        if timedOut { try? fh.write(contentsOf: Data("\n(stopped after \(Int(timeout)) s)\n".utf8)) }
        return timedOut ? -2 : p.terminationStatus
    }

    private static func runWithStatus(_ exe: String, _ args: [String], timeout: TimeInterval, maxBytes: Int = maxCommandOutputBytes) -> (Int32, String) {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("lsx-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: out) }
        let status = runToFile(exe, args, to: out, timeout: timeout, maxBytes: maxBytes)
        let data = (try? Data(contentsOf: out)) ?? Data()
        return (status, String(decoding: data, as: UTF8.self))
    }

    /// Runs a tool and returns its output (stdout and stderr), or why it couldn't.
    @discardableResult
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval) -> String {
        runWithStatus(exe, args, timeout: timeout).1
    }

    static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "?" }
        return String(cString: buf)
    }
}

/// Every audio device, as the benches needed to see it.
enum AudioSnapshot {
    static func text() -> String {
        let defOut = CA.defaultOutput()
        let sysOut = get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, AudioObjectID(0))
        let defIn = get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
        var s = "Audio devices, \(RendererLog.wallClock.string(from: Date())); this process pid \(getpid())\n"
        for d in CA.devices() {
            let out = CA.streams(d, kAudioObjectPropertyScopeOutput), inp = CA.streams(d, kAudioObjectPropertyScopeInput)
            var flags: [String] = []
            if d == defOut { flags.append("DEFAULT OUTPUT") }
            if d == sysOut { flags.append("SYSTEM OUTPUT") }
            if d == defIn { flags.append("DEFAULT INPUT") }
            s += "\n== \(CA.string(d, kAudioObjectPropertyName)) (id \(d)) \(flags.joined(separator: ", "))\n"
            s += "uid \(CA.string(d, kAudioDevicePropertyDeviceUID)); model \(CA.string(d, kAudioDevicePropertyModelUID)); maker \(CA.string(d, kAudioObjectPropertyManufacturer))\n"
            s += "transport \(fourCC(CA.transport(d))); alive \(get(d, kAudioDevicePropertyDeviceIsAlive, UInt32(0))); running \(get(d, kAudioDevicePropertyDeviceIsRunning, UInt32(0))); running somewhere \(CA.runningSomewhere(d) ? 1 : 0); hog owner \(CA.hogOwner(d))\n"
            s += "nominal \(CA.nominal(d)) Hz; available \(CA.nominalRates(d).map { "\(Int($0))" }.joined(separator: " ")); clock domain \(get(d, kAudioDevicePropertyClockDomain, UInt32(0))); io workgroup \(CA.ioThreadWorkgroup(d) != nil ? "present" : "none")\n"
            for (scope, streams, label) in [(kAudioObjectPropertyScopeOutput, out, "output"), (kAudioObjectPropertyScopeInput, inp, "input")] where !streams.isEmpty {
                s += "\(label): latency \(get(d, kAudioDevicePropertyLatency, UInt32(0), scope)), safety offset \(get(d, kAudioDevicePropertySafetyOffset, UInt32(0), scope)), buffer \(get(d, kAudioDevicePropertyBufferFrameSize, UInt32(0))) frames\n"
                for st in streams {
                    s += "  stream \(st): \(CA.formats(st)); latency \(get(st, kAudioStreamPropertyLatency, UInt32(0)))\n"
                    let avail = CA.availablePhysicalFormats(st).map { r -> String in
                        let f = r.mFormat
                        let range = r.mSampleRateRange.mMinimum == r.mSampleRateRange.mMaximum ? "\(Int(r.mSampleRateRange.mMinimum))" : "\(Int(r.mSampleRateRange.mMinimum))-\(Int(r.mSampleRateRange.mMaximum))"
                        return "\(range) Hz \(f.mChannelsPerFrame) ch \(f.mBitsPerChannel) bit flags \(f.mFormatFlags)\(f.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 ? " non-mixable" : "")"
                    }
                    s += "    physical formats: \(avail.joined(separator: "; "))\n"
                }
                s += "  volume: \(volume(d, scope))\n"
            }
        }
        return s
    }

    private static func volume(_ d: AudioObjectID, _ scope: AudioObjectPropertyScope) -> String {
        var parts: [String] = []
        for e in UInt32(0)...2 {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: scope, mElement: e)
            guard AudioObjectHasProperty(d, &a) else { continue }
            var settable = DarwinBoolean(false)
            AudioObjectIsPropertySettable(d, &a, &settable)
            var v = Float32(0), z = UInt32(4)
            AudioObjectGetPropertyData(d, &a, 0, nil, &z, &v)
            var p = "e\(e) scalar \(String(format: "%.4f", v))\(settable.boolValue ? "" : " (read-only)")"
            a.mSelector = kAudioDevicePropertyVolumeDecibels
            if AudioObjectHasProperty(d, &a) {
                var db = Float32(0); z = 4
                AudioObjectGetPropertyData(d, &a, 0, nil, &z, &db)
                p += " \(String(format: "%.1f", db)) dB"
            }
            a.mSelector = kAudioDevicePropertyVolumeRangeDecibels
            if AudioObjectHasProperty(d, &a) {
                var r = AudioValueRange(); z = UInt32(MemoryLayout<AudioValueRange>.size)
                AudioObjectGetPropertyData(d, &a, 0, nil, &z, &r)
                p += " (range \(String(format: "%.1f", r.mMinimum))..\(String(format: "%.1f", r.mMaximum)) dB)"
            }
            a.mSelector = kAudioDevicePropertyMute
            if AudioObjectHasProperty(d, &a) {
                var m = UInt32(0); z = 4
                AudioObjectGetPropertyData(d, &a, 0, nil, &z, &m)
                p += " mute \(m)"
            }
            parts.append(p)
        }
        return parts.isEmpty ? "none" : parts.joined(separator: "; ")
    }

    private static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T {
        var v = initial
        var a = CA.addr(sel, scope)
        var z = UInt32(MemoryLayout<T>.size)
        guard AudioObjectHasProperty(obj, &a) else { return initial }
        _ = withUnsafeMutableBytes(of: &v) { ptr in
            guard let base = ptr.baseAddress else { return OSStatus(kAudioHardwareBadObjectError) }
            return AudioObjectGetPropertyData(obj, &a, 0, nil, &z, base)
        }
        return v
    }

    private static func fourCC(_ v: UInt32) -> String {
        let b = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xFF) }
        if b.allSatisfy({ $0 >= 32 && $0 < 127 }), let s = String(bytes: b, encoding: .ascii) { return s }
        return "\(v)"
    }
}

/// AppleScript: `tell application id "<bundle id>" to export logs to "~/Desktop"` (with a timeout of a
/// few minutes). Lets a bench export over SSH when the menu-bar icon is out of reach (on a notched
/// MacBook it can sit under the notch).
final class ExportLogsCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        let fm = FileManager.default
        let given = (evaluatedArguments?["destination"] as? String).map { ($0 as NSString).expandingTildeInPath }
        let defaultDir = fm.urls(for: .desktopDirectory, in: .userDomainMask).first?.path
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop").path
        var dest = URL(fileURLWithPath: given ?? defaultDir)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue {
            dest.appendPathComponent("Nativerate-Logs-\(LogExport.fileStamp.string(from: Date())).zip")
        }
        suspendExecution()
        DispatchQueue.main.async {
            LogExport.shared.export(to: dest) { error in
                self.resumeExecution(withResult: error.map { "error: \($0.localizedDescription)" } ?? dest.path)
            }
        }
        return nil
    }
}
