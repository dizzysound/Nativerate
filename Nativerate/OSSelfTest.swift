//
//  OSSelfTest.swift
//  Nativerate
//
//  Self-test after a macOS update. Nativerate reads Music's decoder log lines to learn each track's
//  sample rate. A macOS update can change those lines. If they no longer parse, switching would use
//  a wrong rate. On the first launch with a new OS build this test checks that the lines still parse
//  and that an installed driver is listed by Core Audio. If a check fails, switching stops
//  until the next launch and the user gets a plain warning.
//
//  This file holds the logic only (no AppKit), so scripts/tests can compile it alone with
//  SourceInference.swift and MonotonicClock.swift.
//

import Foundation

enum OSSelfTest {
    static let kLastCheckedOSBuild = "LastCheckedOSBuild"
    /// Decoder lines that must arrive with none parsing before the log check fails.
    static let failAfterUnparsed = 3

    /// The OS build string (for example "24G84"), from `kern.osversion`. Nil if the system gives none.
    static func currentOSBuild() -> String? {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buf, &size, nil, 0) == 0 else { return nil }
        let s = String(cString: buf)
        return s.isEmpty ? nil : s
    }

    /// The test runs when no OS build was stored (first install) or the stored one differs from now.
    static func isDue(lastChecked: String?, current: String) -> Bool {
        lastChecked != current
    }

    /// A Music decoder line that should parse as a playback format. Encoder lines and raw float
    /// lines are not playback decoders (they never feed the rate parser), so they do not count.
    static func isDecoderCandidate(_ line: String) -> Bool {
        guard line.contains("Input format:"), line.contains("Decoder.cpp"), !line.contains("Encoder") else { return false }
        return line.range(of: #"\bFloat(?:32|64)\b"#, options: .regularExpression) == nil
    }
}

struct OSSelfTestState {
    enum Log: Equatable { case pending, passed, failed }
    enum Driver: Equatable { case unchecked, notInstalled, loaded, notListed }
    enum Outcome: Equatable { case waiting, passed, failed(logFailed: Bool, driverFailed: Bool) }

    private(set) var candidates = 0
    private(set) var parsed = 0
    private(set) var log: Log = .pending
    private(set) var driver: Driver = .unchecked

    /// Feeds Music log lines. A failure stays: a later parsable line does not undo it in this launch.
    mutating func note(lines: [String]) {
        for line in lines where OSSelfTest.isDecoderCandidate(line) {
            candidates += 1
            if DecoderInputFormat.parse(line) != nil { parsed += 1 }
        }
        guard log == .pending else { return }
        if parsed > 0 {
            log = .passed
        } else if candidates >= OSSelfTest.failAfterUnparsed {
            log = .failed
        }
    }

    /// `installedOnDisk`: the driver bundle is in the HAL folder. `listed`: Core Audio lists its device.
    mutating func noteDriver(installedOnDisk: Bool, listed: Bool) {
        driver = !installedOnDisk ? .notInstalled : (listed ? .loaded : .notListed)
    }

    /// True when the driver is installed but Core Audio does not list it.
    var driverFailed: Bool { driver == .notListed }

    /// The run ends only once the log check has its own result. A driver failure alone keeps it
    /// waiting, so later unparsable playback lines can still stop switching.
    var outcome: Outcome {
        if log == .pending { return .waiting }
        if log == .failed || driverFailed { return .failed(logFailed: log == .failed, driverFailed: driverFailed) }
        return driver == .unchecked ? .waiting : .passed
    }

    /// Plain warning for a failed outcome, or nil. No claim about sound.
    static func warning(logFailed: Bool, driverFailed: Bool, osBuild: String) -> (title: String, text: String)? {
        guard logFailed || driverFailed else { return nil }
        var parts: [String] = []
        if logFailed {
            parts.append("Nativerate cannot read the sample rate from Music's log on this macOS version (\(osBuild)). It has stopped switching your DAC so it does not set a wrong rate.")
        }
        if driverFailed {
            parts.append("The Exclusive Mode driver is installed but macOS does not list it. Exclusive Mode stays off. Restarting your Mac or installing the driver again may fix this.")
        }
        parts.append("Check for a Nativerate update. Nativerate tests again at its next launch.")
        return ("Nativerate paused after a macOS update", parts.joined(separator: "\n\n"))
    }
}

extension Notification.Name {
    /// Posted (main thread) when the log check fails, so the Exclusive Mode engine stops.
    static let osSelfTestLogFailed = Notification.Name("OSSelfTestLogFailed")
}

/// Switching stops while this holds a reason. Checked before every rate switch.
enum SwitchGate {
    private static let lock = NSLock()
    private static var reason: String?

    static var isBlocked: Bool {
        lock.lock(); defer { lock.unlock() }
        return reason != nil
    }

    static var blockedReason: String? {
        lock.lock(); defer { lock.unlock() }
        return reason
    }

    static func block(reason r: String) {
        lock.lock(); reason = r; lock.unlock()
    }

    static func clear() {
        lock.lock(); reason = nil; lock.unlock()
    }
}
