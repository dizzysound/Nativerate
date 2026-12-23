//
//  FormatGuardWatcher.swift
//  Nativerate
//
//  Exclusive Mode: while the engine holds the DAC, polls its nominal rate, physical format and hog
//  owner once a second. When another app changes one, shows one notification with a Restore button. It
//  never restores by itself and never repeats a notice for the same change (see FormatGuard). Restore
//  writes nothing here: it asks the engine thread, which owns the DAC.
//

import CoreAudio
import Foundation
import UserNotifications

final class FormatGuardWatcher: NSObject, UNUserNotificationCenterDelegate {
    static let shared = FormatGuardWatcher()
    private static let category = "format-guard"
    private static let restoreAction = "format-guard-restore"
    private static let pausedNoticeID = "take-back-paused"

    struct RestoreRequest {
        let generation: Int
        let dac: AudioObjectID
        let rate: Double
        let expectsHog: Bool
        /// What was reported, and the state it was reported against: the engine checks both again.
        let notice: FormatGuardNotice
        let watched: FormatGuard
    }

    private var guardState = FormatGuard(ownPid: getpid())
    private var dacStream = AudioStreamID(0)
    private var restoreHandler: ((RestoreRequest) -> Void)? // under `lock`
    private var dac = AudioObjectID(0)
    private var dacName = ""
    private var timer: Timer?
    /// Everything below is read and written under `lock`, synchronously on the calling thread, so a Restore
    /// that is already queued on main sees an engine teardown, switch or new session at once.
    private let lock = NSLock()
    private var liveDac = AudioObjectID(0)
    private var order = GuardOrder()
    /// Bumped on begin, end, suspend, expect and when a reported deviation clears: a notice made before that is stale.
    private var generation = 0
    private var pausedAttempt = NoticeAttempt() // under `lock`
    private func bump() { lock.lock(); generation += 1; lock.unlock() }
    private var currentGeneration: Int { lock.lock(); defer { lock.unlock() }; return generation }
    private var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return order.paused }

    /// Any thread: the engine takes the Restore button's requests.
    func setRestoreHandler(_ handler: ((RestoreRequest) -> Void)?) {
        lock.lock(); restoreHandler = handler; lock.unlock()
    }

    /// Any thread: nothing has changed the session or the notice since `generation`.
    func isCurrent(_ generation: Int) -> Bool { currentGeneration == generation }

    static func state(dac: AudioObjectID, stream: AudioStreamID, rate: Double, hogOwner: pid_t) -> DACState {
        let f = CA.physicalFormat(stream)
        return DACState(rate: rate, hogOwner: hogOwner, physicalBits: f?.mBitsPerChannel,
                        nonMixable: f.map { $0.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 })
    }

    /// Any thread: the engine holds `dac` (hogged or not) at `rate`. Detection waits until `expect(rate:)`.
    func begin(dac: AudioObjectID, stream: AudioStreamID, name: String, rate: Double) {
        clearMusicPaused()
        lock.lock(); liveDac = dac; let call = order.begin(); generation += 1; lock.unlock()
        DispatchQueue.main.async {
            // a later suspend() keeps this: expect() needs the DAC, and the hog owner recorded here
            self.lock.lock(); let ended = self.order.ended(since: call); self.lock.unlock()
            guard !ended else { return }
            self.dac = dac; self.dacStream = stream; self.dacName = name
            self.guardState.expect(Self.state(dac: dac, stream: stream, rate: rate, hogOwner: CA.hogOwner(dac) == getpid() ? getpid() : -1))
            guard self.timer == nil else { return }
            self.installCategory()
            let t = Timer(timeInterval: 1, repeats: true) { _ in self.poll() }
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
        }
    }

    /// Any thread: the engine is about to write to the DAC (rate switch). Detection waits until `expect(rate:)`.
    func suspend() {
        lock.lock(); order.suspend(); generation += 1; lock.unlock()
    }

    /// Any thread: the engine switched the DAC to `rate` and it settled. Not a change by another app.
    func expect(rate: Double) {
        lock.lock(); let call = order.expect(); lock.unlock()
        DispatchQueue.main.async {
            guard self.dac != 0 else { return }
            // read first, then ask: a switch that starts during the read makes it stale
            let state = Self.state(dac: self.dac, stream: self.dacStream, rate: rate, hogOwner: self.guardState.expected?.hogOwner ?? -1)
            self.lock.lock()
            let current = self.order.confirm(call)
            if current { self.generation += 1 }
            self.lock.unlock()
            guard current else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.category])
            self.guardState.expect(state)
        }
    }

    /// Any thread: the engine wrote nothing that stuck. Watch again for the state it expected before.
    func resume() {
        lock.lock(); order.resume(); generation += 1; lock.unlock()
    }

    /// Any thread: the engine lets go of the DAC.
    func end() {
        lock.lock(); liveDac = 0; order.end(); generation += 1; lock.unlock()
        DispatchQueue.main.async {
            self.timer?.invalidate(); self.timer = nil
            self.guardState.reset(); self.dac = 0; self.dacStream = 0
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.category])
        }
    }

    private func poll() {
        let gen = currentGeneration // read before the DAC: a switch that starts after this makes the notice stale
        guard dac != 0, !isPaused else { return }
        let state = CA.nominalSampleRate(dac).map { Self.state(dac: dac, stream: dacStream, rate: $0, hogOwner: CA.hogOwner(dac)) }
        guard let notice = guardState.observe(state) else {
            if !guardState.deviates(state) { bumpIfUnchanged(gen) } // the reported deviation cleared: its notice is stale
            return
        }
        post(FormatGuard.text(notice, dacName: dacName), generation: gen, notice: notice)
    }

    private func bumpIfUnchanged(_ gen: Int) {
        lock.lock(); if generation == gen { generation += 1 }; lock.unlock()
    }

    /// Any thread: a take-back failed and Music was left paused.
    func postMusicPaused(_ outcome: FailedTakeBack, dacName: String) {
        let center = UNUserNotificationCenter.current()
        lock.lock(); let attempt = pausedAttempt.current; lock.unlock()
        center.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            let c = UNMutableNotificationContent()
            c.title = "Nativerate: Music paused"
            c.body = outcome == .heldByOther
                ? "Another app has exclusive use of \(dacName). Release it there, then press Play."
                : "Nativerate couldn't take \(dacName) back. Music stays paused so it doesn't play on another output."
            // Authorization can answer after a retry or a recovery. Checked and submitted under `lock`, so
            // clearMusicPaused() comes either before (stale, not sent) or after (removes it).
            self.lock.lock(); defer { self.lock.unlock() }
            guard self.pausedAttempt.isCurrent(attempt) else { return }
            center.add(UNNotificationRequest(identifier: Self.pausedNoticeID, content: c, trigger: nil))
        }
    }

    /// Any thread: a new take-back started or the engine has the DAC again. No "Music paused" notice stays.
    func clearMusicPaused() {
        lock.lock(); defer { lock.unlock() }
        pausedAttempt.invalidate()
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.pausedNoticeID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.pausedNoticeID])
    }

    private func installCategory() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let restore = UNNotificationAction(identifier: Self.restoreAction, title: "Restore", options: [])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [restore], intentIdentifiers: [])])
    }

    private func post(_ text: String, generation gen: Int, notice: FormatGuardNotice) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            // Authorization can answer late: post only if the DAC session and state are still the ones that raised it.
            var current = false
            DispatchQueue.main.sync { current = self.currentGeneration == gen && self.dac != 0 }
            guard current else { return }
            let c = UNMutableNotificationContent()
            c.title = "Nativerate: DAC changed"
            c.body = text
            c.categoryIdentifier = Self.category
            var info: [String: Any] = ["generation": gen, "rate": notice.observedRate, "hogLost": notice.hogLost,
                                       "bitsChanged": notice.bitsChanged, "mixabilityLost": notice.mixabilityLost]
            if let owner = notice.otherOwner { info["owner"] = Int(owner) }
            if let bits = notice.physicalBits { info["bits"] = Int(bits) }
            c.userInfo = info
            center.add(UNNotificationRequest(identifier: Self.category, content: c, trigger: nil))
        }
    }

    /// The user pressed Restore: check the notice still holds, then hand the work to the engine thread.
    private func restore(generation gen: Int, notice: FormatGuardNotice) {
        lock.lock()
        let current = gen == generation && !order.paused && dac != 0 && dac == liveDac
        let handler = restoreHandler
        lock.unlock()
        guard current, let handler, let exp = guardState.expected else { return }
        // Restore only the deviation the notice reported; if it changed or cleared meanwhile, do nothing.
        let now = Self.state(dac: dac, stream: dacStream, rate: CA.nominal(dac), hogOwner: CA.hogOwner(dac))
        guard guardState.stillMatches(notice, now) else { return }
        let status = CA.hogStatus(dac)
        guard FormatGuard.mayRestore(status, ownPid: getpid()) else {
            NSLog("format guard: not restoring, DAC hog %@", String(describing: status))
            return
        }
        handler(RestoreRequest(generation: gen, dac: dac, rate: exp.rate, expectsHog: guardState.expectsHog,
                               notice: notice, watched: guardState))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == Self.restoreAction {
            let info = response.notification.request.content.userInfo
            let gen = info["generation"] as? Int ?? -1
            let notice = FormatGuardNotice(
                rateChanged: false, // not needed to match: the observed rate is compared
                hogLost: info["hogLost"] as? Bool ?? false,
                otherOwner: (info["owner"] as? Int).map { pid_t($0) },
                observedRate: info["rate"] as? Double ?? -1,
                expectedRate: 0,
                physicalBits: (info["bits"] as? Int).map { UInt32($0) },
                bitsChanged: info["bitsChanged"] as? Bool ?? false,
                mixabilityLost: info["mixabilityLost"] as? Bool ?? false)
            DispatchQueue.main.async { self.restore(generation: gen, notice: notice) }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}
