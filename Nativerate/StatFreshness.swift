import Foundation

/// Standard Mode: which Core Audio decoder lines may still describe the current track.
/// MusicLogObserver keeps 10 s of lines, so right after a track change the newest line can still be the
/// previous track's; applying it made a no-op switch and set `switchedCurrentTrack`, which then blocked the
/// real (lower) rate of the new track. A line the previous track's switch already used is stale until a newer one arrives.
///
/// Lines are ordered by the observer's arrival number, not by wall-clock date: setting the Mac clock back
/// must not make later lines look older. A line without a number (the OSLogStore fallback) cannot be ordered
/// and counts as fresh.
struct StatFreshness {
    /// Arrival number of the last decoder line a switch acted on.
    private(set) var lastAppliedLine: UInt64?

    /// `alreadySwitched`: this track was already switched; its repeated reads stay allowed (they repair a DAC rate
    /// changed from outside).
    func isFresh(lineOrder: UInt64?, alreadySwitched: Bool) -> Bool {
        if alreadySwitched { return true }
        guard let last = lastAppliedLine, let order = lineOrder else { return true }
        return order > last
    }

    mutating func noteApplied(lineOrder: UInt64?) {
        guard let order = lineOrder else { return }
        if let last = lastAppliedLine, last >= order { return }
        lastAppliedLine = order
    }
}
