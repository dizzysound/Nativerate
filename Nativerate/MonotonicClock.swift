//
//  MonotonicClock.swift
//  Nativerate
//
//  Monotonic elapsed-time instant backed by Swift's `ContinuousClock` (mach_continuous_time on macOS).
//  Immune to NTP clock steps and wall-clock jumps while advancing smoothly across system sleep/wake.
//

import Foundation

struct MonotonicInstant: Comparable, Hashable, Sendable {
    let seconds: TimeInterval

    private static let epoch = ContinuousClock.now

    static var now: MonotonicInstant {
        MonotonicInstant(seconds: durationSeconds(ContinuousClock.now - epoch))
    }

    static let distantPast = MonotonicInstant(seconds: -1e12)
    static let distantFuture = MonotonicInstant(seconds: 1e12)

    private static func durationSeconds(_ d: Duration) -> TimeInterval {
        let (sec, atto) = d.components
        return Double(sec) + Double(atto) * 1e-18
    }

    init(seconds: TimeInterval) {
        self.seconds = seconds
    }

    func addingTimeInterval(_ interval: TimeInterval) -> MonotonicInstant {
        MonotonicInstant(seconds: seconds + interval)
    }

    func timeIntervalSince(_ earlier: MonotonicInstant) -> TimeInterval {
        seconds - earlier.seconds
    }

    var elapsed: TimeInterval {
        MonotonicInstant.now.seconds - seconds
    }

    static func < (lhs: MonotonicInstant, rhs: MonotonicInstant) -> Bool {
        lhs.seconds < rhs.seconds
    }
}
