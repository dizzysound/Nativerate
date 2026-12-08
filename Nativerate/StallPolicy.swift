//
//  StallPolicy.swift
//  Nativerate
//

import Foundation

/// What Exclusive Mode does when the DAC stalls instead of settling after a rate switch (a Neumann MT 48
/// went into a restart loop for 45-55 s after 44.1 -> 88.2/96 kHz switches: the DAC ran at ~36% of real
/// time, the ring filled and dropped 18 s of audio, and the clock lock then held the full ring for good).
enum StallPolicy {
    /// Music stays paused this much longer after the first wait times out, before playing into the DAC anyway.
    static let dacSettleExtraWait: TimeInterval = 90

    /// Waits `first` seconds for the DAC; if it isn't ready, says so and waits `extra` more with Music still paused.
    /// Turning Exclusive Mode off (`cancelled`) ends the wait at once and skips the extra one.
    static func settle(first: TimeInterval, extra: TimeInterval = dacSettleExtraWait, cancelled: () -> Bool = { false }, attempt: (TimeInterval) -> Bool, stillWaiting: () -> Void) -> Bool {
        if attempt(first) { return true }
        if cancelled() { return false }
        stillWaiting()
        return attempt(extra)
    }

    /// Music's state while a switch holds it paused: the wait is up to 102 s now, so the listener can press
    /// play and pause meanwhile. A play is paused again (it would play into the stalled DAC and move the
    /// position the rewind is measured from); a pause after a play means the listener wants it paused.
    ///
    /// Music's Paused notices come in twos and threes and late, so none is read here. Only a Playing is
    /// news (the engine never plays Music during a switch), and what the listener did is read from Music's
    /// state instead: each pause the engine sends is one script that reads the state and pauses in one
    /// step (`pauseSent`), so the state it reports cannot change between the read and the pause. State
    /// "playing": the listener wants it playing and the pause held it. Not playing, after a Playing
    /// notice: the listener paused it again (or it was never played; see the residual windows below).
    ///
    /// Music posts a Playing of its own up to ~0.4 s after our pause command (it was starting the track
    /// when the pause landed), then the Paused for our pause (0.8 s after the command, Nativerate 0.1.10
    /// log on the coffee Mac): a Playing within `echoWindow` of the command's end still gets the state
    /// looked at and a play re-paused, but a paused state does not make it the listener's pause. Without
    /// that, two switches in three left Music paused until the listener pressed play. Only a pause that
    /// found Music playing starts the window: a poll that finds it paused changes nothing, so it makes no echo.
    ///
    /// Residual windows: a Playing delivered later than `echoWindow` after the pause command that
    /// already covered it counts as a new play (Music then stays paused); a listener who plays and pauses
    /// again inside the window of a pause that landed is not seen; a listener Pause on a Music we already paused posts nothing
    /// and cannot be seen.
    struct ListenerWatch {
        static let repauseInterval: TimeInterval = 1.5 // a failed re-pause is asked again after this
        static let pollInterval: TimeInterval = 1.5 // Music is looked at this often even without a Playing notice
        static let echoWindow: TimeInterval = 2 // a Playing this soon after a pause command is Music's own, not a listener's play
        private var commandEnd = MonotonicInstant.distantPast // a Playing from before this was covered by the last pause command
        private var pauseLanded = MonotonicInstant.distantPast // the last pause command that found Music playing: Music's own Playing can follow it
        private var playPending = false
        private var playFromListener = false // a pending Playing came after the echo window
        private var commanded = false // a pause script has run
        private var callerPaused = false // a caller of the switch paused Music before it started
        private var nextRepause = MonotonicInstant.distantPast
        private var nextPoll = MonotonicInstant.distantPast
        private(set) var listenerPaused = false

        /// `notices`: every Music notice since the last call. True when the engine must run its pause
        /// script now (a Playing arrived, or it is time to look), then report it with `pauseSent`.
        /// `final`: the last look before Music is played again: always asks, so a play whose Playing notice
        /// was missed (the engine waits without looking) is found from the state.
        mutating func observe(notices: [(playing: Bool, at: MonotonicInstant)], now: MonotonicInstant, final: Bool = false) -> Bool {
            for n in notices where n.playing && n.at > commandEnd {
                playPending = true
                if n.at > pauseLanded.addingTimeInterval(Self.echoWindow) { playFromListener = true }
            }
            let due = final || (playPending ? now >= nextRepause : now >= nextPoll)
            if due {
                nextRepause = now.addingTimeInterval(Self.repauseInterval)
                nextPoll = now.addingTimeInterval(Self.pollInterval)
            }
            return due
        }

        /// The result of the pause script: `prior` is Music's state when it ran (nil: the script failed),
        /// `to` when it returned. `byCaller`: a caller of the switch had paused Music already, so a paused
        /// state at the first command is not the listener's.
        mutating func pauseSent(prior: String?, to: MonotonicInstant, byCaller: Bool = false) {
            if byCaller { callerPaused = true } // kept if this script failed: a later first look must not blame the listener
            guard let prior else { return } // no news: a pending Playing stays pending
            commandEnd = to
            if Self.wasPlaying(prior) {
                pauseLanded = to
                listenerPaused = false
            } else if playFromListener || !commanded && !callerPaused {
                listenerPaused = true
            }
            playPending = false
            playFromListener = false
            commanded = true
        }

        /// Music's states while it is not playing; anything else (fast forwarding, rewinding) is playing.
        static func wasPlaying(_ state: String) -> Bool { state != "paused" && state != "stopped" }
    }

    /// A track's Playing handled outside a switch while one a switch deferred (#111) still waits its turn.
    enum LaterPlaying: Equatable {
        case stale // older than the deferred one: dropped
        case replaces(pausedAt: MonotonicInstant?) // newer: decided instead, with the engine's pause
    }

    /// Music posts another Playing for the new track just after the switch ends, and the engine loop reads its inbox
    /// before it gets to the deferred one. Decided without `deferredPausedAt`, the switch it started found Music paused,
    /// took the engine's own pause for the listener's and left it paused.
    static func playingWhileDeferred(at: MonotonicInstant, deferredAt: MonotonicInstant, deferredPausedAt: MonotonicInstant?) -> LaterPlaying {
        at < deferredAt ? .stale : .replaces(pausedAt: deferredPausedAt)
    }

    /// Whether a decoder line for another rate, `left` s before the playing track ends (0: unreadable), arms the
    /// boundary latch at once. Not mid-track: the line can be the playing track's own, arriving late, and the latch
    /// took the next quiet moment for a track boundary and held the output for 4 s. Audio that is playing is never
    /// interrupted on a decoder line alone; a skip is latched when its Playing comes (`playingConfirmsSkip`).
    static func armsLatchAtLine(left: TimeInterval) -> Bool { left <= 13 }

    /// A skip's Playing comes with its decoder line (within 0.01 s in the bench logs).
    static func playingConfirmsSkip(lineAt: MonotonicInstant, playingAt: MonotonicInstant) -> Bool {
        abs(playingAt.timeIntervalSince(lineAt)) <= 1
    }

    /// A Playing for the track already on (a duplicate, a seek, or Music's answer to our own play) lets the gate go,
    /// unless the track is held for its own decoder line (the 3 s stream hold or the 1 s wait): that line, or the
    /// wait's end, decides the rate, and a release before it leaks the old rate's audio to the DAC.
    static func sameTrackPlayingReleasesGate(waitingForLine: Bool) -> Bool { !waitingForLine }

    /// A marker B stops at that no gate, latch or arm owns was set by A just as one of them ended: B goes on after 0.5 s.
    /// A pre-latch at the inter-track gap that enters a stream's hold owns itself through `latchedAt` (#142).
    static func markerIsStray(markerSet: Bool, gatePending: Bool, latched: Bool, armed: Bool) -> Bool {
        markerSet && !gatePending && !latched && !armed
    }

    /// A track's PersistentID as Music's playerInfo notice gives it (a signed 64-bit number), from the hex string a
    /// script reads (checked on the m5, 8 Dec 2026: 1B218978804A7F01 is 1954994863896952577); nil for anything else.
    static func persistentID(fromHex hex: String) -> Int64? {
        UInt64(hex.trimmingCharacters(in: .whitespacesAndNewlines), radix: 16).map { Int64(bitPattern: $0) }
    }

    /// #123: Where a switch rewinds Music before playing it again; nil: no position readable, not rewound.
    /// `positionAtTakeBack`: Music's position read when a resume from idle began taking the DAC back, before
    /// its pause; for a resumed same track that is where the listener stopped hearing it, minus 0.1 s of overlap.
    /// The old rule measured it from the position after the take-back: `current - played - 0.1`, with `played`
    /// the time from the Playing to the pause stamp. A pause Music missed kept it playing for seconds the formula
    /// never subtracted (bench: paused at 4.010, read 5.764 after the take-back, rewound to 5.613, 1.6 s skipped).
    /// That formula stays the fallback when the take-back position is unreadable and for every other switch.
    /// A new track restarts at 0.001 (a real seek when the position reads 0.000), and so does a resumed same
    /// track within 2 s of its start (#112). A new track whose position is `seekMargin` past anything it can have
    /// played was sought by the listener while the switch held Music paused, and stays there.
    static let seekMargin: TimeInterval = 10 // well past a missed pause's run-on (1.6 s on the bench)

    static func resumePosition(positionAtTakeBack: Double?, current: Double?, played: TimeInterval, newTrack: Bool) -> Double? {
        if newTrack, let c = current, c > max(played, 0) + seekMargin { return c }
        let s: Double
        if let p = positionAtTakeBack {
            s = p - 0.1
        } else if let c = current {
            s = c - played - 0.1
        } else {
            return nil
        }
        return newTrack || s < 2 ? 0.001 : s
    }

    /// #123: Confirms a pause the engine sent by polling Music's player state every `pollInterval`: a pause Music
    /// misses (0.21's direct AppleEvent pause right after Music's own Playing: "paused again" at 8 of 12 switches on
    /// the bench) is sent again once Music still plays `resendAfter` after the last send, up to `maxSends` sends in
    /// all, then given up on (the switch's own "paused again" watch is still the safety net). An unreadable state
    /// is treated as still playing: sending pause to a paused Music changes nothing.
    struct PauseConfirmation {
        static let pollInterval: TimeInterval = 0.1
        static let resendAfter: TimeInterval = 0.25
        static let maxSends = 3

        enum Decision: Equatable { case done, wait, resend, giveUp }

        private(set) var sends = 1
        private var lastSendAt: MonotonicInstant

        init(sentAt: MonotonicInstant) { lastSendAt = sentAt }

        /// `state`: Music's player state at this poll (nil: unreadable). `.resend` counts the send it asks for.
        mutating func observe(state: String?, at now: MonotonicInstant) -> Decision {
            if let state, !ListenerWatch.wasPlaying(state) { return .done }
            guard now.timeIntervalSince(lastSendAt) >= Self.resendAfter - 1e-9 else { return .wait }
            guard sends < Self.maxSends else { return .giveUp }
            sends += 1
            lastSendAt = now
            return .resend
        }

        /// Result of `confirm`: `paused` Music left the playing state; `sends` pause sends in all; `statuses`
        /// the AppleEvent status of each send; `cancelled` the caller stopped the wait first.
        struct Outcome: Equatable {
            var paused: Bool
            var sends: Int
            var statuses: [Int32]
            var cancelled: Bool
        }

        /// Confirms a pause sent at `sentAt` with `firstStatus`: polls `state` every `pollInterval` and calls
        /// `resend` (returns its AppleEvent status) while Music still plays, as `observe` decides.
        /// `cancelled` ends the wait at once (the caller's own stop rule).
        static func confirm(firstStatus: Int32, sentAt: MonotonicInstant,
                            now: () -> MonotonicInstant,
                            sleep: (TimeInterval) -> Void,
                            state: () -> String?,
                            resend: () -> Int32,
                            onSameTrack: () -> Bool,
                            cancelled: () -> Bool) -> Outcome {
            var c = PauseConfirmation(sentAt: sentAt)
            var statuses = [firstStatus]
            while true {
                sleep(pollInterval)
                if cancelled() { return Outcome(paused: false, sends: c.sends, statuses: statuses, cancelled: true) }
                let current = state()
                // The state query can take a while: a stop that came in during it ends the wait before any
                // resend, so a pause for a track the listener already left is never sent.
                if cancelled() { return Outcome(paused: false, sends: c.sends, statuses: statuses, cancelled: true) }
                switch c.observe(state: current, at: now()) {
                case .done: return Outcome(paused: true, sends: c.sends, statuses: statuses, cancelled: false)
                case .giveUp: return Outcome(paused: false, sends: c.sends, statuses: statuses, cancelled: false)
                case .resend:
                    // A pause command is app-wide: it would stop whatever Music plays now. Music may have moved
                    // on (skip, stream start) before Nativerate saw the notice, so the retry goes out only while
                    // the track is still the one the first pause was for (an unreadable id counts as moved).
                    guard onSameTrack() else {
                        return Outcome(paused: false, sends: statuses.count, statuses: statuses, cancelled: true)
                    }
                    statuses.append(resend())
                case .wait: break
                }
            }
        }
    }

    /// The clock lock holds the ring's fill for good, so a ring that filled up while the DAC stalled is cut
    /// back to the target first. Not while a track boundary is pending: the marker is a ring position.
    static func shouldTrimBeforeLock(fill: Int, target: Int, boundaryPending: Bool) -> Bool {
        !boundaryPending && target > 0 && fill > 2 * target
    }
}

/// Runs one blocking start off the engine thread. A CoreAudio call that never returns (coreaudiod
/// stalled on the other-apps player under saturated CPU, 3+ min) then costs that start, not the rate
/// switch: the engine thread only looks for the result and never waits for it.
final class BackgroundStart<Output>: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var worker = false // a `work` call has not returned (and its orphan hand-over has not finished)
    private var output: Output??
    private var generation = 0
    private var orphan: ((Output) -> Void)?

    /// A start is running, or its result has not been taken yet.
    var isBusy: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// True while a background `work` call (or its orphan cleanup) is still executing.
    var isWorkerBusy: Bool { lock.lock(); defer { lock.unlock() }; return worker }

    /// False (and `work` not run) if a start is already busy, or an abandoned start's `work` is still hung:
    /// two `work` calls never overlap, so the player they share (ring, render state) has one live reader.
    /// `orphan` gets the result if nobody takes it (see `abandon`), so a late success is shut down instead
    /// of left running.
    @discardableResult
    func begin(_ work: @escaping () -> Output?, orphan: @escaping (Output) -> Void = { _ in }) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !running, !worker else { return false }
        running = true; worker = true; output = nil; generation += 1; self.orphan = orphan
        let mine = generation
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let r = work()
            lock.lock()
            let wanted = mine == generation
            if wanted { output = .some(r) } // `worker` stays set until `take` or `abandon` finishes with the result
            let handler = orphan
            lock.unlock()
            guard !wanted else { return }
            if let r { handler(r) }
            lock.lock(); worker = false; lock.unlock()
        }
        return true
    }

    /// nil while the work is still running; else its result (nil inside: it failed) and the start is free again.
    func take() -> Output?? {
        lock.lock(); defer { lock.unlock() }
        guard let o = output else { return nil }
        output = nil; running = false; worker = false
        return o
    }

    /// Nobody will take the current start's result (the engine loop is ending): a result already waiting,
    /// or one that arrives later, goes to `orphan`. `isBusy` is false at once; `begin` is accepted again
    /// once the abandoned `work` has returned.
    func abandon() {
        lock.lock()
        guard running else { lock.unlock(); return }
        generation += 1; running = false
        let waiting = output.flatMap { $0 }
        let waited = output != nil
        output = nil
        let handler = orphan
        lock.unlock()
        if let waiting { handler?(waiting) }
        if waited { lock.lock(); worker = false; lock.unlock() } // `begin` was refused throughout, so this cannot clear a newer start's flag
    }
}
