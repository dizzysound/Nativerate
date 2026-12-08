import Foundation

/// Standard Mode: which Core Audio decoder lines may still describe the current track.
/// MusicLogObserver keeps 10 s of lines, so right after a track change the newest line can still be the
/// previous track's; applying it made a no-op switch and set `switchedCurrentTrack`, which then blocked the
/// real (lower) rate of the new track. A line the previous track's switch already used is stale until a newer one arrives.
struct StatFreshness {
    /// Log date of the last decoder line a switch acted on.
    private(set) var lastAppliedLine: Date?

    /// `alreadySwitched`: this track was already switched; its repeated reads stay allowed (they repair a DAC rate
    /// changed from outside).
    func isFresh(lineDate: Date, alreadySwitched: Bool) -> Bool {
        if alreadySwitched { return true }
        guard let last = lastAppliedLine else { return true }
        return lineDate > last
    }

    mutating func noteApplied(lineDate: Date) {
        if let last = lastAppliedLine, last >= lineDate { return }
        lastAppliedLine = lineDate
    }
}
