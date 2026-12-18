//
//  FormatGuardWatcher.swift
//  Nativerate
//
//  Exclusive Mode: while the engine holds the DAC, polls its nominal rate and hog owner once a second.
//  When another app changes either, shows one notification with a Restore button. It never restores
//  by itself and never repeats a notice for the same change (see FormatGuard).
//

import CoreAudio
import Foundation
import UserNotifications

final class FormatGuardWatcher: NSObject, UNUserNotificationCenterDelegate {
    static let shared = FormatGuardWatcher()
    private static let category = "format-guard"
    private static let restoreAction = "format-guard-restore"

    private var guardState = FormatGuard(ownPid: getpid())
    private var dac = AudioObjectID(0)
    private var dacName = ""
    private var timer: Timer?
    private var paused = false
    /// Bumped when the DAC session ends or the expected state changes: a notice made before that is stale.
    private var generation = 0
    /// The DAC the engine holds right now. Set and cleared synchronously on the engine thread, under `lock`,
    /// so Restore (main thread) never writes to a DAC the engine has already released.
    private let lock = NSLock()
    private var liveDac = AudioObjectID(0)

    /// Any thread: the engine holds `dac` (hogged or not) at `rate`.
    func begin(dac: AudioObjectID, name: String, rate: Double) {
        lock.lock(); liveDac = dac; lock.unlock()
        DispatchQueue.main.async {
            self.dac = dac; self.dacName = name; self.paused = false; self.generation += 1
            self.guardState.expect(DACState(rate: rate, hogOwner: CA.hogOwner(dac) == getpid() ? getpid() : -1))
            guard self.timer == nil else { return }
            self.installCategory()
            let t = Timer(timeInterval: 1, repeats: true) { _ in self.poll() }
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
        }
    }

    /// Any thread: the engine is about to write to the DAC (rate switch). Detection waits until `expect(rate:)`.
    func suspend() {
        DispatchQueue.main.async { self.paused = true; self.generation += 1 }
    }

    /// Any thread: the engine switched the DAC to `rate` and it settled. Not a change by another app.
    func expect(rate: Double) {
        DispatchQueue.main.async {
            guard self.dac != 0 else { return }
            self.paused = false; self.generation += 1
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.category])
            self.guardState.expect(DACState(rate: rate, hogOwner: self.guardState.expected?.hogOwner ?? -1))
        }
    }

    /// Any thread: the engine lets go of the DAC.
    func end() {
        lock.lock(); liveDac = 0; lock.unlock()
        DispatchQueue.main.async {
            self.timer?.invalidate(); self.timer = nil
            self.guardState.reset(); self.dac = 0; self.paused = false; self.generation += 1
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.category])
        }
    }

    private func poll() {
        guard dac != 0, !paused else { return }
        let state = CA.nominalSampleRate(dac).map { DACState(rate: $0, hogOwner: CA.hogOwner(dac)) }
        guard let notice = guardState.observe(state) else { return }
        post(FormatGuard.text(notice, dacName: dacName), generation: generation, notice: notice)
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
            DispatchQueue.main.sync { current = self.generation == gen && self.dac != 0 }
            guard current else { return }
            let c = UNMutableNotificationContent()
            c.title = "Nativerate: DAC changed"
            c.body = text
            c.categoryIdentifier = Self.category
            c.userInfo = ["generation": gen, "rate": notice.observedRate, "hogLost": notice.hogLost]
            center.add(UNNotificationRequest(identifier: Self.category, content: c, trigger: nil))
        }
    }

    /// The user pressed Restore: set the rate back and take the hog again if it is free.
    private func restore(generation gen: Int, rate seenRate: Double, hogLost: Bool) {
        // Hold the lock from the checks to the writes: end() cannot clear liveDac in between.
        lock.lock(); defer { lock.unlock() }
        guard gen == generation, dac != 0, dac == liveDac, let exp = guardState.expected else { return }
        // Restore only the deviation the notice reported; if it changed or cleared meanwhile, do nothing.
        let nowRate = CA.nominal(dac)
        guard abs(nowRate - seenRate) <= FormatGuard.rateTolerance else { return }
        let hogNow = CA.hogOwner(dac)
        if hogLost != (guardState.expectsHog && hogNow != HogMode.unknown && hogNow != getpid()) { return }
        var log = "format guard: restore to \(Int(exp.rate)) Hz"
        if abs(CA.nominal(dac) - exp.rate) > FormatGuard.rateTolerance {
            log += ", rate \(CA.setNominal(dac, exp.rate))"
        }
        if guardState.expectsHog, CA.hogOwner(dac) == -1 {
            var me = getpid()
            var a = CA.addr(kAudioDevicePropertyHogMode)
            log += ", hog \(AudioObjectSetPropertyData(dac, &a, 0, nil, 4, &me))"
        }
        NSLog("%@", log)
        // No expect() here: a failed restore keeps the same deviation reported until the DAC changes again.
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == Self.restoreAction {
            let info = response.notification.request.content.userInfo
            let gen = info["generation"] as? Int ?? -1
            let rate = info["rate"] as? Double ?? -1
            let hogLost = info["hogLost"] as? Bool ?? false
            DispatchQueue.main.async { self.restore(generation: gen, rate: rate, hogLost: hogLost) }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}
